//! Transport-neutral client session controller, 100% revocation-tracked RPC spawning
//! (`SessionContext` / `SessionTaskTracker` / `SessionCleanupGuard`), wire frame codec
//! (offloading >64 KiB zstd compression to `spawn_blocking`), and terminal/bridge/tunnel multiplexers.

use std::collections::{HashMap, HashSet, VecDeque};
use std::future::Future;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex as StdMutex};

use axum::extract::ws::Message as AxumWsMsg;
use futures_util::{SinkExt, StreamExt};
use orbit_protocol::{MediaBinaryFrame, MeshScope, TerminalBinaryFrame, WireMessage};
use orbit_store::OrbitStore;
use tokio::sync::{broadcast, mpsc};
use tokio_tungstenite::tungstenite::Message as TungMsg;
use tracing::warn;
use uuid::Uuid;

use crate::DaemonRuntime;
use crate::manager::{AgentOrchestrator, DaemonBroadcast, PtyBroadcast, SharedBroadcast};
use crate::server::auth::{SessionAuth, wait_for_session_revocation};
use crate::server::policy::{
    PolicyEnforcement, enforce_wire_security_policy, is_agent_id_visible_to_session_async,
    is_agent_visible_to_session, is_schedule_visible_to_session,
};
use crate::server::{
    DIRECT_BIN_ZSTD_WIRE, rpc_agents, rpc_collab, rpc_fleet, rpc_tools, rpc_workspace,
};

/// Payload size threshold above which `encode_zstd` / `encode_e2ee(true)` is offloaded to
/// `tokio::task::spawn_blocking` so Tokio worker threads never stall on large compressions.
pub(crate) const ZSTD_BLOCKING_THRESHOLD_BYTES: usize = 64 * 1024;

pub(crate) fn format_concise_wire_decode_error(err: &impl std::fmt::Display) -> String {
    const MAX_LEN: usize = 240;
    let raw = err.to_string();
    let condensed = if let Some(idx) = raw.find(", expected one of") {
        format!("{}, expected known WireMessage variant", &raw[..idx])
    } else {
        raw
    };
    if condensed.len() <= MAX_LEN {
        return condensed;
    }
    let ellipsis = "…";
    let mut cut = MAX_LEN.saturating_sub(ellipsis.len());
    while cut > 0 && !condensed.is_char_boundary(cut) {
        cut -= 1;
    }
    format!("{}{}", &condensed[..cut], ellipsis)
}

/// Best-effort extraction of `"request_id"` from a malformed JSON `WireMessage` text payload
/// so clients receive a correlated structured `WireMessage::RpcError` instead of hanging until timeout.
pub(crate) fn extract_request_id_from_malformed_json(raw: &str) -> Option<Uuid> {
    let val: serde_json::Value = serde_json::from_str(raw).ok()?;
    let id_str = val.get("request_id")?.as_str()?;
    Uuid::parse_str(id_str).ok()
}

/// Best-effort extraction of `"request_id"` from a malformed Zstd-compressed JSON `WireMessage`
/// so forward-incompatible requests receive an immediate correlated `RpcError` instead of timing out.
pub(crate) fn extract_request_id_from_malformed_zstd(compressed: &[u8]) -> Option<Uuid> {
    let raw = WireMessage::decompress_zstd_raw(compressed).ok()?;
    let text = std::str::from_utf8(&raw).ok()?;
    extract_request_id_from_malformed_json(text)
}

/// Fast, zero-allocation estimate of serialized JSON size for a `WireMessage` used to decide
/// whether zstd compression should be offloaded to `tokio::task::spawn_blocking`.
pub(crate) fn should_offload_zstd_encode(msg: &WireMessage) -> bool {
    let est: usize = match msg {
        WireMessage::TimelineCatchup { events, .. }
        | WireMessage::TimelineHistoryPage { events, .. } => events.len().saturating_mul(1024),
        WireMessage::ProviderSubagentTimelineCatchup { events, .. } => {
            events.len().saturating_mul(1024)
        }
        WireMessage::WorkspaceFileContentResponse(resp) => resp.content.len(),
        WireMessage::GitDiffResponse { unified_diff, .. } => unified_diff.len(),
        WireMessage::ArtifactContent { artifact, .. } => artifact.content.len(),
        WireMessage::McpResourceResponse { content, .. } => {
            content.text.as_ref().map_or(0, String::len)
                + content.blob_base64.as_ref().map_or(0, String::len)
        }
        WireMessage::DiagnosticBundleReady { .. } => ZSTD_BLOCKING_THRESHOLD_BYTES,
        WireMessage::AuditChainExport { jsonl, .. } => jsonl.len(),
        WireMessage::BrowserActionResponse {
            text_excerpt,
            screenshot_base64,
            ..
        } => {
            text_excerpt.as_ref().map_or(0, String::len)
                + screenshot_base64.as_ref().map_or(0, String::len)
        }
        WireMessage::WorkspaceBoardSnapshot { board, .. }
        | WireMessage::WorkspaceBoardUpdated { board } => board.content.len(),
        WireMessage::TerminalCaptured { text, .. } => text.len(),
        WireMessage::AgentsSnapshot { agents, .. } => agents.len().saturating_mul(1536),
        WireMessage::WorkspacesSnapshot { workspaces, .. } => workspaces.len().saturating_mul(768),
        WireMessage::WorkspaceFilesResponse { files, .. } => files.len().saturating_mul(128),
        WireMessage::WorkspaceSymbolsResponse { symbols, .. } => symbols.len().saturating_mul(256),
        WireMessage::SearchMessagesResult { hits, .. } => hits.len().saturating_mul(512),
        WireMessage::ProviderModelsSnapshot { catalogs, .. } => {
            catalogs.len().saturating_mul(16 * 1024)
        }
        WireMessage::InstructionFileContentResponse { content, .. }
        | WireMessage::ManagedSkillContentResponse { content, .. } => content.len(),
        WireMessage::LspSymbolsResponse { symbols, .. } => symbols.len().saturating_mul(256),
        WireMessage::LspDiagnosticsResponse { diagnostics, .. } => {
            diagnostics.len().saturating_mul(256)
        }
        WireMessage::SideQuestionThreadLoaded {
            thread: Some(t), ..
        } => t.entries.len().saturating_mul(2048),
        WireMessage::WorkflowRunsSnapshot { runs, .. } => runs.len().saturating_mul(2048),
        WireMessage::GoalRunsSnapshot { goals, .. } => goals.len().saturating_mul(1024),
        WireMessage::ExternalIdeMigrationResult { items, .. } => items
            .as_array()
            .map_or(0, |arr| arr.len().saturating_mul(512)),
        _ => 0,
    };
    est >= ZSTD_BLOCKING_THRESHOLD_BYTES
}

/// Fast, zero-allocation estimate of serialized JSON size for a `TimelinePayload`.
pub(crate) fn estimate_timeline_payload_bytes(payload: &orbit_protocol::TimelinePayload) -> usize {
    use orbit_protocol::{TimelinePayload, ToolCallDetail};
    match payload {
        TimelinePayload::UserPrompt { text, .. }
        | TimelinePayload::AssistantMessage { text, .. }
        | TimelinePayload::AssistantThinking { text, .. }
        | TimelinePayload::AgentMessage { text, .. } => text.len(),
        TimelinePayload::Notice { message, .. } => message.len(),
        TimelinePayload::ToolCall { detail, .. } => match detail {
            ToolCallDetail::Shell {
                command,
                output_preview,
                ..
            } => command.len() + output_preview.as_ref().map_or(0, String::len),
            ToolCallDetail::FileEdit {
                path, unified_diff, ..
            } => path.len() + unified_diff.as_ref().map_or(0, String::len),
            ToolCallDetail::Generic { arguments_json, .. } => arguments_json.len(),
            _ => 256,
        },
        _ => 256,
    }
}

/// Encode a direct WebSocket `WireMessage` frame, offloading zstd compression >64 KiB off Tokio workers.
pub(crate) async fn encode_wire_frame_direct(msg: WireMessage, zstd: bool) -> Option<AxumWsMsg> {
    if zstd {
        let prefixed = if should_offload_zstd_encode(&msg) {
            tokio::task::spawn_blocking(move || msg.encode_zstd_prefixed(3, DIRECT_BIN_ZSTD_WIRE))
                .await
                .ok()?
                .ok()?
        } else {
            msg.encode_zstd_prefixed(3, DIRECT_BIN_ZSTD_WIRE).ok()?
        };
        Some(AxumWsMsg::Binary(prefixed.into()))
    } else {
        let txt = msg.to_json_string().ok()?;
        Some(AxumWsMsg::Text(txt.into()))
    }
}

/// Encode an E2EE `WireMessage` plaintext frame, offloading zstd compression >64 KiB off Tokio workers.
pub(crate) async fn encode_wire_frame_e2ee(msg: WireMessage, zstd: bool) -> Option<Vec<u8>> {
    if zstd && should_offload_zstd_encode(&msg) {
        tokio::task::spawn_blocking(move || msg.encode_e2ee(true))
            .await
            .ok()?
            .ok()
    } else {
        msg.encode_e2ee(zstd).ok()
    }
}

/// Offload a synchronous `OrbitStore` read/write closure off Tokio worker threads.
pub(crate) async fn run_blocking_store<T, E, F>(store: &Arc<OrbitStore>, f: F) -> Result<T, String>
where
    T: Send + 'static,
    E: std::fmt::Display + Send + 'static,
    F: FnOnce(&OrbitStore) -> Result<T, E> + Send + 'static,
{
    let store = Arc::clone(store);
    tokio::task::spawn_blocking(move || f(&store))
        .await
        .map_err(|e| format!("store worker task failed: {e}"))?
        .map_err(|e| e.to_string())
}

/// Offload any synchronous blocking RPC helper closure off Tokio worker threads.
pub(crate) async fn run_blocking_rpc<T, E, F>(f: F) -> Result<T, String>
where
    T: Send + 'static,
    E: std::fmt::Display + Send + 'static,
    F: FnOnce() -> Result<T, E> + Send + 'static,
{
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| format!("RPC worker task failed: {e}"))?
        .map_err(|e| e.to_string())
}

/// Offload a synchronous infallible closure off Tokio worker threads.
pub(crate) async fn run_blocking_ok<T: Send + 'static>(
    f: impl FnOnce() -> T + Send + 'static,
) -> Result<T, String> {
    tokio::task::spawn_blocking(f)
        .await
        .map_err(|e| format!("RPC worker task failed: {e}"))
}

/// Compact per-RPC execution context bundling the runtime, tracked session, reply channel,
/// and compression flag. Every `spawn_*` method uses [`SessionContext::spawn_tracked`] so
/// credential rotation, MeshToken revocation, or disconnect immediately aborts in-flight RPCs.
pub(crate) struct RpcCtx<'a> {
    pub(crate) runtime: &'a Arc<DaemonRuntime>,
    pub(crate) session: &'a SessionContext,
    pub(crate) out_tx: &'a mpsc::Sender<SessionFrame>,
    pub(crate) zstd: bool,
}

impl<'a> RpcCtx<'a> {
    pub(crate) fn new(
        runtime: &'a Arc<DaemonRuntime>,
        session: &'a SessionContext,
        out_tx: &'a mpsc::Sender<SessionFrame>,
        zstd: bool,
    ) -> Self {
        Self {
            runtime,
            session,
            out_tx,
            zstd,
        }
    }

    pub(crate) fn spawn_wire<F: Future<Output = WireMessage> + Send + 'static>(
        &self,
        fut: F,
    ) -> Option<WireMessage> {
        let (tx, zstd) = (self.out_tx.clone(), self.zstd);
        self.session.spawn_tracked(async move {
            let msg = fut.await;
            let _ = tx.send(SessionFrame::Wire { msg, zstd }).await;
        });
        None
    }

    pub(crate) fn spawn_res<T, E: std::fmt::Display>(
        &self,
        request_id: Uuid,
        err_code: &'static str,
        fut: impl Future<Output = Result<T, E>> + Send + 'static,
        ok: impl FnOnce(T) -> WireMessage + Send + 'static,
    ) -> Option<WireMessage> {
        self.spawn_wire(async move {
            match fut.await {
                Ok(v) => ok(v),
                Err(e) => rpc_err(request_id, err_code, e),
            }
        })
    }

    pub(crate) fn spawn_ack<T, E: std::fmt::Display>(
        &self,
        request_id: Uuid,
        err_code: &'static str,
        fut: impl Future<Output = Result<T, E>> + Send + 'static,
    ) -> Option<WireMessage> {
        self.spawn_res(request_id, err_code, fut, move |_| WireMessage::Ack {
            request_id,
        })
    }

    pub(crate) fn spawn_blocking_res<T: Send + 'static, E: std::fmt::Display + Send + 'static>(
        &self,
        request_id: Uuid,
        err_code: &'static str,
        work: impl FnOnce() -> Result<T, E> + Send + 'static,
        ok: impl FnOnce(T) -> WireMessage + Send + 'static,
    ) -> Option<WireMessage> {
        self.spawn_res(request_id, err_code, run_blocking_rpc(work), ok)
    }

    pub(crate) fn spawn_auth_cwd<Fut: Future<Output = WireMessage> + Send + 'static>(
        &self,
        request_id: Uuid,
        cwd: String,
        denied_code: &'static str,
        run: impl FnOnce(std::path::PathBuf, String) -> Fut + Send + 'static,
    ) -> Option<WireMessage> {
        let store = Arc::clone(&self.runtime.store);
        self.spawn_wire(async move {
            let resolved = crate::server::upgrade::expand_host_path(&cwd);
            match crate::server::upgrade::authorize_workspace_mutation_cwd(&store, &resolved).await
            {
                Ok(auth_cwd) => run(auth_cwd, cwd).await,
                Err(e) => rpc_err(request_id, denied_code, e),
            }
        })
    }

    pub(crate) fn spawn_lsp<
        T,
        E: std::fmt::Display,
        Fut: Future<Output = Result<T, E>> + Send + 'static,
    >(
        &self,
        request_id: Uuid,
        cwd: String,
        err_code: &'static str,
        run: impl FnOnce(Arc<crate::lsp::LspManager>, std::path::PathBuf) -> Fut + Send + 'static,
        ok: impl FnOnce(String, T) -> WireMessage + Send + 'static,
    ) -> Option<WireMessage> {
        let lsp = Arc::clone(&self.runtime.lsp);
        self.spawn_auth_cwd(
            request_id,
            cwd,
            "lsp_cwd_denied",
            move |dir, cwd| async move {
                match run(lsp, dir).await {
                    Ok(v) => ok(cwd, v),
                    Err(e) => rpc_err(request_id, err_code, e),
                }
            },
        )
    }
}

pub(crate) fn rpc_map<T, E: ToString>(
    request_id: Uuid,
    err_code: &str,
    res: Result<T, E>,
    ok: impl FnOnce(T) -> WireMessage,
) -> Option<WireMessage> {
    Some(match res {
        Ok(v) => ok(v),
        Err(e) => rpc_err(request_id, err_code, e),
    })
}

pub(crate) fn rpc_ack<T, E: ToString>(
    request_id: Uuid,
    err_code: &str,
    res: Result<T, E>,
) -> Option<WireMessage> {
    rpc_map(request_id, err_code, res, |_| WireMessage::Ack {
        request_id,
    })
}

pub(crate) async fn rpc_blocking_map<T: Send + 'static, E: std::fmt::Display + Send + 'static>(
    request_id: Uuid,
    err_code: &str,
    work: impl FnOnce() -> Result<T, E> + Send + 'static,
    ok: impl FnOnce(T) -> WireMessage,
) -> Option<WireMessage> {
    rpc_map(request_id, err_code, run_blocking_rpc(work).await, ok)
}

pub(crate) async fn rpc_blocking_ack<T: Send + 'static, E: std::fmt::Display + Send + 'static>(
    request_id: Uuid,
    err_code: &str,
    work: impl FnOnce() -> Result<T, E> + Send + 'static,
) -> Option<WireMessage> {
    rpc_ack(request_id, err_code, run_blocking_rpc(work).await)
}

pub(crate) async fn rpc_store_map<T: Send + 'static, E: std::fmt::Display + Send + 'static>(
    store: &Arc<OrbitStore>,
    request_id: Uuid,
    err_code: &str,
    work: impl FnOnce(&OrbitStore) -> Result<T, E> + Send + 'static,
    ok: impl FnOnce(T) -> WireMessage,
) -> Option<WireMessage> {
    rpc_map(
        request_id,
        err_code,
        run_blocking_store(store, work).await,
        ok,
    )
}

pub(crate) enum IdempotencyCheck<T> {
    None,
    Committed(T),
    Reserved(String),
}

#[allow(clippy::result_large_err)]
pub(crate) fn check_idempotency_receipt<T: serde::de::DeserializeOwned>(
    store: &OrbitStore,
    namespace: &str,
    idempotency_key: Option<&str>,
    payload_hash: impl FnOnce() -> String,
    request_id: Uuid,
) -> Result<IdempotencyCheck<T>, WireMessage> {
    let Some(idem) = idempotency_key.filter(|k| !k.trim().is_empty()) else {
        return Ok(IdempotencyCheck::None);
    };
    match store.check_or_reserve_receipt(namespace, idem, &payload_hash()) {
        // The operation already ran. An unreadable reply must never authorize another create.
        Ok(orbit_store::ReceiptOutcome::Committed(json)) => serde_json::from_str(&json)
            .map(IdempotencyCheck::Committed)
            .map_err(|_| {
                rpc_err(
                    request_id,
                    "store_error",
                    "Request already completed, but its saved result could not be read",
                )
            }),
        Ok(orbit_store::ReceiptOutcome::Conflict) => Err(rpc_err(
            request_id,
            "idempotency_conflict",
            "idempotency_key was reused with different parameters",
        )),
        Ok(orbit_store::ReceiptOutcome::PendingInFlight) => Err(rpc_err(
            request_id,
            "idempotency_pending",
            "a request with this idempotency_key is already in flight",
        )),
        Ok(orbit_store::ReceiptOutcome::Reserved) => {
            Ok(IdempotencyCheck::Reserved(idem.to_owned()))
        }
        Err(e) => Err(rpc_err(request_id, "store_error", e)),
    }
}

#[allow(clippy::result_large_err)]
pub(crate) async fn ensure_local_agent_visible(
    runtime: &Arc<DaemonRuntime>,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    request_id: Uuid,
    agent_id: &str,
    role_label: &str,
) -> Result<(), WireMessage> {
    let lookup = agent_id.to_string();
    if let Ok(Some(ag)) = run_blocking_store(&runtime.store, move |s| s.get_agent(&lookup)).await
        && !is_agent_visible_to_session(auth, session_scope, &ag)
    {
        return Err(rpc_err(
            request_id,
            "mesh_scope_forbidden",
            format!("{role_label} `{agent_id}` is outside this session's mesh scope"),
        ));
    }
    Ok(())
}

#[allow(clippy::result_large_err)]
pub(crate) fn resolve_scoped_mesh_id(
    session_scope: Option<&MeshScope>,
    request_id: Uuid,
    mesh_id: Option<&str>,
    action_verb: &str,
) -> Result<Option<String>, WireMessage> {
    if let (Some(sc), Some(req_mid)) = (session_scope, mesh_id)
        && !req_mid.trim().is_empty()
        && req_mid.trim() != sc.mesh_id
    {
        return Err(rpc_err(
            request_id,
            "mesh_scope_forbidden",
            format!(
                "cannot {action_verb} `{req_mid}` from session in `{}`",
                sc.mesh_id
            ),
        ));
    }
    Ok(mesh_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| session_scope.map(|s| s.mesh_id.clone())))
}

pub(crate) fn agent_display_title(agent: &orbit_protocol::AgentSummary) -> String {
    if agent.is_personal_router() {
        agent.title.clone()
    } else {
        agent
            .handle
            .as_deref()
            .map(str::trim)
            .filter(|h| !h.is_empty())
            .map(|h| format!("@{h}"))
            .unwrap_or_else(|| agent.title.clone())
    }
}

/// Declarative table macro for inline `Result -> Ack` RPC arms.
macro_rules! rpc_dispatch_ack {
    ($req:expr; $( $var:ident { request_id: $rid:ident $(, $f:ident)* } => $code:expr => $res:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => return Ok($crate::server::session::rpc_ack($rid, $code, $res)), )*
            other => other,
        }
    };
}

/// Declarative table macro for inline `Result -> WireMessage` RPC arms.
macro_rules! rpc_dispatch_map {
    ($req:expr; $( $var:ident { request_id: $rid:ident $(, $f:ident)* } => $code:expr => $res:expr => |$ok:pat_param| $reply:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => return Ok($crate::server::session::rpc_map($rid, $code, $res, |$ok| $reply)), )*
            other => other,
        }
    };
}

/// Declarative table macro for awaited `run_blocking_rpc` `Result -> WireMessage` RPC arms.
macro_rules! rpc_dispatch_blocking_inline {
    ($req:expr; $( $var:ident { request_id: $rid:ident $(, $f:ident)* } $([$($cap:ident = $val:expr),*])? => $code:expr => $work:expr => |$ok:pat_param| $reply:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => {
                $($(let $cap = $val;)*)?
                return Ok($crate::server::session::rpc_blocking_map($rid, $code, move || $work, |$ok| $reply).await);
            } )*
            other => other,
        }
    };
}

/// Declarative table macro for tracked async `Result -> WireMessage` RPC arms.
macro_rules! rpc_dispatch_spawn {
    ($ctx:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident $(, $f:ident)* } $([$($cap:ident = $val:expr),*])? => $code:expr => $fut:expr => |$ok:pat_param| $reply:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => {
                $($(let $cap = $val;)*)?
                return Ok($ctx.spawn_res($rid, $code, async move { $fut }, move |$ok| $reply));
            } )*
            other => other,
        }
    };
}

/// Declarative table macro for tracked `spawn_blocking` `Result -> WireMessage` RPC arms.
macro_rules! rpc_dispatch_blocking {
    ($ctx:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident $(, $f:ident)* } $([$($cap:ident = $val:expr),*])? => $code:expr => $work:expr => |$ok:pat_param| $reply:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => {
                $($(let $cap = $val;)*)?
                return Ok($ctx.spawn_blocking_res($rid, $code, move || $work, move |$ok| $reply));
            } )*
            other => other,
        }
    };
}

/// Declarative table macro for tracked infallible async `WireMessage` RPC arms.
macro_rules! rpc_dispatch_wire {
    ($ctx:expr, $req:expr;
     $( $var:ident { request_id: $rid:ident $(, $f:ident)* } $([$($cap:ident = $val:expr),*])? => $fut:expr );* $(;)?
    ) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => {
                $($(let $cap = $val;)*)?
                return Ok($ctx.spawn_wire(async move { $fut }));
            } )*
            other => other,
        }
    };
}

pub(crate) use {
    rpc_dispatch_ack, rpc_dispatch_blocking, rpc_dispatch_blocking_inline, rpc_dispatch_map,
    rpc_dispatch_spawn, rpc_dispatch_wire,
};

#[allow(clippy::large_enum_variant)]
pub(crate) enum SessionFrame {
    Wire {
        msg: WireMessage,
        zstd: bool,
    },
    SharedTimelineLive {
        shared: SharedBroadcast<orbit_protocol::TimelineEvent>,
        zstd: bool,
    },
    SharedSubagentTimelineLive {
        shared: SharedBroadcast<orbit_protocol::ProviderSubagentEvent>,
        zstd: bool,
    },
    Terminal(TerminalBinaryFrame),
    Media(MediaBinaryFrame),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SessionExitReason {
    Normal,
    Revoked,
}

/// Race-free, leak-free tracker for ALL async RPC tasks spawned on behalf of a client session.
///
/// Every spawned task automatically deregisters itself upon completion or abort (so long-lived
/// sessions never accumulate dead handles), and [`SessionTaskTracker::cancel_all`] atomically
/// aborts 100% of in-flight tasks and prevents any late-spawning race when a session is revoked.
#[derive(Clone)]
pub(crate) struct SessionTaskTracker {
    inner: Arc<SessionTaskTrackerInner>,
}

struct SessionTaskTrackerInner {
    next_id: AtomicU64,
    cancelled: AtomicBool,
    tasks: StdMutex<HashMap<u64, tokio::task::AbortHandle>>,
}

impl SessionTaskTracker {
    pub(crate) fn new() -> Self {
        Self {
            inner: Arc::new(SessionTaskTrackerInner {
                next_id: AtomicU64::new(1),
                cancelled: AtomicBool::new(false),
                tasks: StdMutex::new(HashMap::new()),
            }),
        }
    }

    pub(crate) fn spawn_tracked<F>(&self, fut: F) -> tokio::task::AbortHandle
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let task_id = self.inner.next_id.fetch_add(1, Ordering::Relaxed);
        let finished = Arc::new(AtomicBool::new(false));
        let inner_drop = Arc::clone(&self.inner);
        let finished_drop = Arc::clone(&finished);

        let join_handle = tokio::spawn(async move {
            struct DeregisterOnDrop {
                inner: Arc<SessionTaskTrackerInner>,
                task_id: u64,
                finished: Arc<AtomicBool>,
            }
            impl Drop for DeregisterOnDrop {
                fn drop(&mut self) {
                    if let Ok(mut map) = self.inner.tasks.lock() {
                        self.finished.store(true, Ordering::Release);
                        map.remove(&self.task_id);
                    }
                }
            }
            let _dereg = DeregisterOnDrop {
                inner: inner_drop,
                task_id,
                finished: finished_drop,
            };
            fut.await;
        });

        let abort_handle = join_handle.abort_handle();
        let should_abort = match self.inner.tasks.lock() {
            Ok(mut map) => {
                if self.inner.cancelled.load(Ordering::Acquire) {
                    true
                } else {
                    if !finished.load(Ordering::Acquire) {
                        map.insert(task_id, abort_handle.clone());
                    }
                    false
                }
            }
            Err(_) => true,
        };
        if should_abort {
            abort_handle.abort();
        }
        abort_handle
    }

    pub(crate) fn cancel_all(&self) {
        self.inner.cancelled.store(true, Ordering::Release);
        if let Ok(mut map) = self.inner.tasks.lock() {
            for (_, handle) in map.drain() {
                handle.abort();
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn active_count(&self) -> usize {
        self.inner.tasks.lock().map(|m| m.len()).unwrap_or(0)
    }
}

/// Outbound binary media frame tagged with an optional `stream_id` for zero-cost cancellation
/// before encryption or socket transmission.
pub(crate) struct MediaOutboundFrame {
    pub(crate) frame: MediaBinaryFrame,
    pub(crate) stream_id: u64,
}

const MAX_CANCELLED_MEDIA_STREAMS: usize = 512;

/// Per-session active media stream task tracker & bounded cancelled-stream set.
#[derive(Default)]
pub(crate) struct MediaStreamRegistry {
    inner: StdMutex<MediaStreamRegistryInner>,
}

#[derive(Default)]
struct MediaStreamRegistryInner {
    next_task_id: u64,
    cancelled: HashSet<u64>,
    cancelled_order: VecDeque<u64>,
    active_tasks: HashMap<u64, Vec<(u64, Option<tokio::task::AbortHandle>)>>,
}

/// RAII deregistration guard removing a single completed/aborted/panicked media task entry from
/// [`MediaStreamRegistry`] and deleting empty `stream_id` buckets so completed streams never leak.
pub(crate) struct MediaTaskGuard {
    registry: Arc<MediaStreamRegistry>,
    stream_id: u64,
    task_id: u64,
}

impl Drop for MediaTaskGuard {
    fn drop(&mut self) {
        if let Ok(mut g) = self.registry.inner.lock() {
            let remove_stream = if let Some(entries) = g.active_tasks.get_mut(&self.stream_id) {
                entries.retain(|(id, _)| *id != self.task_id);
                entries.is_empty()
            } else {
                false
            };
            if remove_stream {
                g.active_tasks.remove(&self.stream_id);
            }
        }
    }
}

impl MediaStreamRegistry {
    pub(crate) fn is_cancelled(&self, stream_id: u64) -> bool {
        if stream_id == 0 {
            return false;
        }
        self.inner
            .lock()
            .ok()
            .is_some_and(|g| g.cancelled.contains(&stream_id))
    }

    /// Reserve a task slot for `stream_id` BEFORE spawning so the returned RAII [`MediaTaskGuard`]
    /// is owned by the spawned future from creation (even if cancelled before its first poll).
    /// Returns `Err(())` when `stream_id` is already cancelled, `Ok(None)` for untracked `0`.
    pub(crate) fn reserve_task(
        self: &Arc<Self>,
        stream_id: u64,
    ) -> Result<Option<MediaTaskGuard>, ()> {
        if stream_id == 0 {
            return Ok(None);
        }
        let Ok(mut g) = self.inner.lock() else {
            return Ok(None);
        };
        if g.cancelled.contains(&stream_id) {
            return Err(());
        }
        let mut task_id = g.next_task_id.wrapping_add(1);
        if task_id == 0 {
            task_id = 1;
        }
        g.next_task_id = task_id;
        let entry = g.active_tasks.entry(stream_id).or_default();
        entry.retain(|(_, h)| h.as_ref().is_none_or(|handle| !handle.is_finished()));
        entry.push((task_id, None));
        Ok(Some(MediaTaskGuard {
            registry: Arc::clone(self),
            stream_id,
            task_id,
        }))
    }

    /// Bind `handle` to a previously reserved `(stream_id, task_id)` slot. If `stream_id` was
    /// cancelled concurrently before `attach_handle` ran, `handle` is aborted outside the lock; if
    /// the task already finished and its [`MediaTaskGuard`] dropped, this is a no-op.
    pub(crate) fn attach_handle(
        &self,
        stream_id: u64,
        task_id: u64,
        handle: tokio::task::AbortHandle,
    ) {
        if stream_id == 0 {
            return;
        }
        let abort_now = match self.inner.lock() {
            Ok(mut g) => {
                if g.cancelled.contains(&stream_id) {
                    true
                } else {
                    if let Some(entries) = g.active_tasks.get_mut(&stream_id)
                        && let Some((_, slot)) = entries.iter_mut().find(|(id, _)| *id == task_id)
                    {
                        *slot = Some(handle.clone());
                    }
                    false
                }
            }
            Err(_) => false,
        };
        if abort_now {
            handle.abort();
        }
    }

    pub(crate) fn cancel(&self, stream_id: u64) {
        if stream_id == 0 {
            return;
        }
        let to_abort: Vec<tokio::task::AbortHandle> = if let Ok(mut g) = self.inner.lock() {
            if g.cancelled.insert(stream_id) {
                g.cancelled_order.push_back(stream_id);
                while g.cancelled_order.len() > MAX_CANCELLED_MEDIA_STREAMS {
                    if let Some(evicted) = g.cancelled_order.pop_front() {
                        g.cancelled.remove(&evicted);
                    }
                }
            }
            g.active_tasks
                .remove(&stream_id)
                .unwrap_or_default()
                .into_iter()
                .filter_map(|(_, handle)| handle)
                .collect()
        } else {
            Vec::new()
        };
        for handle in to_abort {
            handle.abort();
        }
    }

    #[cfg(test)]
    pub(crate) fn active_stream_count(&self) -> usize {
        self.inner.lock().map(|g| g.active_tasks.len()).unwrap_or(0)
    }

    #[cfg(test)]
    pub(crate) fn active_task_count(&self, stream_id: u64) -> usize {
        self.inner
            .lock()
            .ok()
            .and_then(|g| g.active_tasks.get(&stream_id).map(Vec::len))
            .unwrap_or(0)
    }
}

/// Optional prioritized media outbound channels wired into a live WebSocket/E2EE writer task.
#[derive(Clone)]
pub(crate) struct SessionMediaChannels {
    pub(crate) fast_tx: mpsc::Sender<MediaOutboundFrame>,
    pub(crate) bulk_tx: mpsc::Sender<MediaOutboundFrame>,
    pub(crate) streams: Arc<MediaStreamRegistry>,
}

/// Lightweight per-session handle passed to RPC handlers to spawn revocation-tracked async tasks.
#[derive(Clone)]
pub(crate) struct SessionContext {
    tasks: SessionTaskTracker,
    media: Option<SessionMediaChannels>,
}

impl SessionContext {
    #[allow(dead_code)]
    pub(crate) fn new(tasks: SessionTaskTracker) -> Self {
        Self { tasks, media: None }
    }

    pub(crate) fn with_media(
        tasks: SessionTaskTracker,
        media: Option<SessionMediaChannels>,
    ) -> Self {
        Self { tasks, media }
    }

    /// Spawn a session-scoped async task that will be immediately aborted on credential rotation,
    /// MeshToken revocation, or session disconnect, and auto-removed on normal completion.
    pub(crate) fn spawn_tracked<F>(&self, fut: F) -> tokio::task::AbortHandle
    where
        F: Future<Output = ()> + Send + 'static,
    {
        self.tasks.spawn_tracked(fut)
    }

    /// Spawn a tracked media read task bound to `stream_id` so `CancelMediaStream` can abort it
    /// and completed/aborted tasks automatically deregister via [`MediaTaskGuard`].
    pub(crate) fn spawn_media_task<F>(&self, stream_id: u64, fut: F) -> tokio::task::AbortHandle
    where
        F: Future<Output = ()> + Send + 'static,
    {
        let (media_streams, guard) = if let Some(ref media) = self.media {
            match media.streams.reserve_task(stream_id) {
                Ok(guard) => (Some(Arc::clone(&media.streams)), guard),
                Err(()) => {
                    let h = tokio::spawn(async {}).abort_handle();
                    h.abort();
                    return h;
                }
            }
        } else {
            (None, None)
        };
        let task_id = guard.as_ref().map(|g| g.task_id);
        let handle = self.tasks.spawn_tracked(async move {
            let _media_guard = guard;
            fut.await;
        });
        if let (Some(streams), Some(tid)) = (media_streams, task_id) {
            streams.attach_handle(stream_id, tid, handle.clone());
        }
        handle
    }

    pub(crate) fn is_media_stream_cancelled(&self, stream_id: u64) -> bool {
        self.media
            .as_ref()
            .is_some_and(|m| m.streams.is_cancelled(stream_id))
    }

    pub(crate) fn cancel_media_stream(&self, stream_id: u64) {
        if let Some(ref media) = self.media {
            media.streams.cancel(stream_id);
        }
    }

    /// Dispatch a binary media frame over the prioritized media queue when wired, falling back
    /// cleanly to `fallback_out_tx` in lightweight test harnesses.
    pub(crate) async fn send_media_frame(
        &self,
        frame: MediaBinaryFrame,
        stream_id: u64,
        high_priority: bool,
        fallback_out_tx: &mpsc::Sender<SessionFrame>,
    ) {
        if self.is_media_stream_cancelled(stream_id) {
            return;
        }
        if let Some(ref media) = self.media {
            let item = MediaOutboundFrame { frame, stream_id };
            let tx = if high_priority {
                &media.fast_tx
            } else {
                &media.bulk_tx
            };
            let _ = tx.send(item).await;
        } else {
            let _ = fallback_out_tx.send(SessionFrame::Media(frame)).await;
        }
    }
}

/// Ensures terminal streaming tasks, ALL spawned RPC tasks, peer bridges, and preview tunnels are
/// always aborted immediately even when `run_client_session_loop` is dropped mid-await on revocation.
pub(crate) struct SessionCleanupGuard {
    slot_to_terminal: HashMap<u8, (String, tokio::task::AbortHandle)>,
    pub(crate) tasks: SessionTaskTracker,
    active_peer_bridges: HashMap<Uuid, ActivePeerBridge>,
    active_preview_tunnels: HashMap<Uuid, ActivePreviewTunnel>,
    preview_session_queued_bytes: Arc<std::sync::atomic::AtomicUsize>,
    tracked_master_mesh: Option<(Arc<DaemonRuntime>, String)>,
}

impl SessionCleanupGuard {
    pub(crate) fn new() -> Self {
        Self {
            slot_to_terminal: HashMap::new(),
            tasks: SessionTaskTracker::new(),
            active_peer_bridges: HashMap::new(),
            active_preview_tunnels: HashMap::new(),
            preview_session_queued_bytes: Arc::new(std::sync::atomic::AtomicUsize::new(0)),
            tracked_master_mesh: None,
        }
    }

    pub(crate) fn set_tracked_master_mesh(
        &mut self,
        runtime: &Arc<DaemonRuntime>,
        mesh_id: Option<&str>,
    ) {
        let next = mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        if self.tracked_master_mesh.as_ref().map(|(_, m)| m) == next.as_ref() {
            return;
        }
        if let Some((prev_rt, prev_mesh)) = self.tracked_master_mesh.take() {
            prev_rt.unregister_active_session_mesh(&prev_mesh);
        }
        if let Some(next_mesh) = next {
            runtime.register_active_session_mesh(&next_mesh);
            self.tracked_master_mesh = Some((Arc::clone(runtime), next_mesh));
        }
    }

    #[cfg(test)]
    pub(crate) fn context(&self) -> SessionContext {
        SessionContext::new(self.tasks.clone())
    }

    pub(crate) fn context_with_media(&self, media: Option<SessionMediaChannels>) -> SessionContext {
        SessionContext::with_media(self.tasks.clone(), media)
    }
}

impl Drop for SessionCleanupGuard {
    fn drop(&mut self) {
        for (_, (_, abort_handle)) in self.slot_to_terminal.drain() {
            abort_handle.abort();
        }
        self.tasks.cancel_all();
        for (_, bridge) in self.active_peer_bridges.drain() {
            bridge.task.abort();
        }
        for (_, tunnel) in self.active_preview_tunnels.drain() {
            tunnel.task.abort();
        }
        if let Some((rt, mesh_id)) = self.tracked_master_mesh.take() {
            rt.unregister_active_session_mesh(&mesh_id);
        }
    }
}

/// Supervise `run_client_session_loop` alongside an independent event-driven revocation watcher so
/// rotating/deleting `pairing_secret` or revoking a scoped mesh token cancels 100% of in-flight
/// RPC tasks, drops broadcast subscriptions, and terminates the session immediately.
#[cfg(test)]
pub(crate) async fn run_supervised_client_session(
    runtime: Arc<DaemonRuntime>,
    in_rx: mpsc::Receiver<SessionFrame>,
    out_tx: mpsc::Sender<SessionFrame>,
    auth: SessionAuth,
    initial_msg: Option<WireMessage>,
) -> SessionExitReason {
    run_supervised_client_session_with_media(runtime, in_rx, out_tx, None, auth, initial_msg).await
}

pub(crate) async fn run_supervised_client_session_with_media(
    runtime: Arc<DaemonRuntime>,
    in_rx: mpsc::Receiver<SessionFrame>,
    out_tx: mpsc::Sender<SessionFrame>,
    media: Option<SessionMediaChannels>,
    auth: SessionAuth,
    initial_msg: Option<WireMessage>,
) -> SessionExitReason {
    let session_id = Uuid::new_v4();
    let revoke_rt = Arc::clone(&runtime);
    let revoke_auth = auth.clone();
    tokio::select! {
        biased;
        () = wait_for_session_revocation(revoke_rt, revoke_auth) => {
            warn!(session_id = %session_id, "Closing client session: credential rotated or revoked");
            SessionExitReason::Revoked
        }
        () = run_client_session_loop(runtime, session_id, in_rx, out_tx, media, auth, initial_msg) => {
            SessionExitReason::Normal
        }
    }
}

/// Extract a clean Goal objective when a human prompt carries the `/goal` slash badge.
pub(crate) fn extract_slash_goal_objective(
    badges: &[orbit_protocol::PromptBadge],
    display_prompt: Option<&str>,
    prompt: &str,
) -> Option<String> {
    badges
        .iter()
        .any(|b| b.kind == "slash" && b.label.eq_ignore_ascii_case("/goal"))
        .then(|| {
            display_prompt
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| prompt.trim())
                .to_string()
        })
        .filter(|s| !s.is_empty())
}

/// Automatic active-mesh scope adoption when the host owner (`SessionAuth::Master`) resumes
/// a thread via human prompt from a scoped client whose mesh already has at least one active
/// peer registered on this daemon.
///
/// - Unscoped legacy threads adopt `session_scope`.
/// - Threads previously bound to an older/superseded `mesh_id` migrate their `orbit.mesh_id`
///   onto `session_scope.mesh_id` so existing conversations stay connected after fleet mesh
///   transitions or expansions (preserving explicit `orbit.mesh_hosts` narrowing for child
///   subagents while allowing top-level conversations to see all hosts in the active mesh).
/// - Strictly denied for `SessionAuth::MeshToken` sessions to preserve multi-tenant walls.
pub(crate) async fn maybe_adopt_session_mesh_scope_for_master_agent_async(
    runtime: &Arc<DaemonRuntime>,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    agent_id: &str,
) {
    if auth.is_mesh_token() {
        return;
    }
    let Some(sc) = session_scope.cloned() else {
        return;
    };
    let store = Arc::clone(&runtime.store);
    let aid = agent_id.to_string();
    let updated = tokio::task::spawn_blocking(move || {
        let Ok(Some(agent)) = store.get_agent(&aid) else {
            return None;
        };
        let existing_scope = agent.mesh_scope();
        if existing_scope
            .as_ref()
            .is_some_and(|ex| ex.mesh_id == sc.mesh_id)
        {
            return None;
        }
        let has_active_mesh_peer = store
            .list_connected_hosts_for_mesh(&sc.mesh_id)
            .is_ok_and(|rows| rows.iter().any(|r| r.enabled));
        if !has_active_mesh_peer {
            return None;
        }
        let next_scope = match existing_scope {
            None => sc,
            Some(ex) if agent.parent_agent_id.is_none() => {
                // Top-level conversation follows the owner's latest active Fleet Mesh.
                let _ = ex;
                sc
            }
            Some(ex) => MeshScope::new(sc.mesh_id.clone(), ex.allowed_host_ids).unwrap_or(sc),
        };
        let mut updated_labels = agent.labels.clone();
        next_scope.write_labels(&mut updated_labels);
        if store
            .update_agent_fields(
                &aid,
                None,
                None,
                None,
                None,
                Some(&updated_labels),
                None,
                None,
                None,
            )
            .is_ok()
        {
            store.get_agent(&aid).ok().flatten()
        } else {
            None
        }
    })
    .await
    .ok()
    .flatten();
    if let Some(updated) = updated {
        let _ = runtime
            .orchestrator
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(updated));
    }
}

async fn recv_optional_broadcast<T: Clone>(
    rx: &mut Option<broadcast::Receiver<T>>,
) -> Result<T, broadcast::error::RecvError> {
    match rx {
        Some(r) => r.recv().await,
        None => std::future::pending().await,
    }
}

fn is_media_lane_hello(msg: &WireMessage) -> bool {
    matches!(
        msg,
        WireMessage::Hello { client_name, .. } if client_name == orbit_protocol::MEDIA_LANE_CLIENT_NAME
    )
}

fn is_daemon_mesh_peer_hello(msg: &WireMessage) -> bool {
    matches!(
        msg,
        WireMessage::Hello {
            client_id,
            client_name,
            ..
        } if client_id.starts_with("daemon-mesh-")
            || client_name.starts_with("Orbit Daemon Mesh (")
    )
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct MeshAgentLifecycleFingerprint {
    status_kind: u8,
    turn_or_perm_key: Option<String>,
    attention: orbit_protocol::AttentionState,
    has_pending_async_work: bool,
    has_waiting_on: bool,
    archived: bool,
}

impl MeshAgentLifecycleFingerprint {
    fn from_agent(agent: &orbit_protocol::AgentSummary) -> Self {
        use orbit_protocol::AgentStatus;
        let (status_kind, turn_or_perm_key) = match &agent.status {
            AgentStatus::Initializing => (0, None),
            AgentStatus::Idle => (1, None),
            AgentStatus::Running { turn_id } => (2, Some(turn_id.clone())),
            AgentStatus::AutonomousWakeup { turn_id, .. } => (3, Some(turn_id.clone())),
            AgentStatus::Waiting { turn_id, .. } => (4, turn_id.clone()),
            AgentStatus::AwaitingPermission {
                turn_id,
                request_id,
            } => (5, Some(format!("{turn_id}:{request_id}"))),
            AgentStatus::Error { .. } => (6, None),
            AgentStatus::Closed => (7, None),
        };
        Self {
            status_kind,
            turn_or_perm_key,
            attention: agent.attention,
            has_pending_async_work: agent.has_pending_async_work,
            has_waiting_on: agent.waiting_on.as_ref().is_some_and(|w| !w.is_empty()),
            archived: agent.archived_at.is_some(),
        }
    }
}

async fn run_client_session_loop(
    runtime: Arc<DaemonRuntime>,
    session_id: Uuid,
    mut in_rx: mpsc::Receiver<SessionFrame>,
    out_tx: mpsc::Sender<SessionFrame>,
    media: Option<SessionMediaChannels>,
    auth: SessionAuth,
    initial_msg: Option<WireMessage>,
) {
    let mut use_zstd = false;
    let mut session_scope: Option<MeshScope> = auth.initial_scope();
    let mut last_mesh_revocation_gen = runtime.mesh_token_revocation_gen.load(Ordering::Acquire);
    let subscribed_agents: Arc<std::sync::Mutex<HashSet<String>>> =
        Arc::new(std::sync::Mutex::new(HashSet::new()));
    let mut subscribed_provider_subagents: HashSet<(String, String)> = HashSet::new();
    let mut is_daemon_mesh_peer = initial_msg.as_ref().is_some_and(is_daemon_mesh_peer_hello);
    let mut mesh_agent_fingerprints: HashMap<String, MeshAgentLifecycleFingerprint> =
        HashMap::new();
    let mut cleanup = SessionCleanupGuard::new();
    if !auth.is_mesh_token() && !is_daemon_mesh_peer {
        cleanup
            .set_tracked_master_mesh(&runtime, session_scope.as_ref().map(|s| s.mesh_id.as_str()));
    }
    let session = cleanup.context_with_media(media);
    let initial_is_media_lane = initial_msg.as_ref().is_some_and(is_media_lane_hello);
    let mut bcast_rx =
        (!initial_is_media_lane).then(|| runtime.orchestrator.broadcast_tx.subscribe());
    let mut host_status_rx =
        (!initial_is_media_lane && !auth.is_mesh_token() && !is_daemon_mesh_peer)
            .then(|| runtime.connected_hosts.status_updates_tx.subscribe());

    if let Some(msg) = initial_msg {
        if !auth
            .is_still_valid_fast(&runtime, &mut last_mesh_revocation_gen)
            .await
        {
            return;
        }
        use_zstd = true;
        let initial_reply = Box::pin(handle_wire_rpc(
            &runtime,
            session_id,
            &session,
            &auth,
            &mut session_scope,
            msg,
            &mut use_zstd,
            &subscribed_agents,
            &mut subscribed_provider_subagents,
            &mut cleanup.slot_to_terminal,
            &out_tx,
        ))
        .await;
        if !auth.is_mesh_token() && !is_daemon_mesh_peer {
            cleanup.set_tracked_master_mesh(
                &runtime,
                session_scope.as_ref().map(|s| s.mesh_id.as_str()),
            );
        }
        if let Some(reply) = initial_reply {
            if out_tx
                .send(SessionFrame::Wire {
                    msg: reply,
                    zstd: use_zstd,
                })
                .await
                .is_err()
            {
                return;
            }
        } else if out_tx.is_closed() {
            return;
        }
    }

    loop {
        tokio::select! {
            maybe_in = in_rx.recv() => {
                let Some(frame) = maybe_in else { break; };
                if !auth
                    .is_still_valid_fast(&runtime, &mut last_mesh_revocation_gen)
                    .await
                {
                    warn!(session_id = %session_id, "Closing client session on frame arrival: credential rotated or revoked");
                    break;
                }
                match frame {
                    SessionFrame::Terminal(_)
                    | SessionFrame::Media(_)
                    | SessionFrame::SharedTimelineLive { .. }
                    | SessionFrame::SharedSubagentTimelineLive { .. }
                        if auth.is_mesh_token() => {}
                    SessionFrame::Media(_)
                    | SessionFrame::SharedTimelineLive { .. }
                    | SessionFrame::SharedSubagentTimelineLive { .. } => {}
                    SessionFrame::Terminal(tframe) => {
                        match tframe {
                            TerminalBinaryFrame::Input { slot, data } => {
                                if let Some((tid, _)) = cleanup.slot_to_terminal.get(&slot) {
                                    runtime.orchestrator.write_terminal_input(tid, data).await;
                                }
                            }
                            TerminalBinaryFrame::Resize { slot, cols, rows } => {
                                if let Some((tid, _)) = cleanup.slot_to_terminal.get(&slot) {
                                    runtime.orchestrator.resize_terminal(tid, cols, rows).await;
                                }
                            }
                            _ => {}
                        }
                    }
                    SessionFrame::Wire { msg, zstd } => {
                        if zstd {
                            use_zstd = true;
                        }
                        cleanup
                            .active_peer_bridges
                            .retain(|_, b| !b.task.is_finished());
                        cleanup
                            .active_preview_tunnels
                            .retain(|_, t| !t.task.is_finished());
                        match msg {
                            WireMessage::PeerBridgeOpen { request_id, .. }
                                if auth.is_mesh_token() =>
                            {
                                let _ = out_tx
                                    .send(SessionFrame::Wire {
                                        msg: rpc_err(
                                            request_id,
                                            "mesh_token_forbidden",
                                            "PeerBridgeOpen is not permitted on scoped mesh token sessions",
                                        ),
                                        zstd: use_zstd,
                                    })
                                    .await;
                            }
                            WireMessage::PeerBridgeData { .. }
                            | WireMessage::PeerBridgeClosed { .. }
                            | WireMessage::PreviewTunnelData { .. }
                            | WireMessage::PreviewTunnelClose { .. }
                                if auth.is_mesh_token() => {}
                            WireMessage::PreviewTunnelOpen { request_id, .. }
                                if auth.is_mesh_token() =>
                            {
                                let _ = out_tx
                                    .send(SessionFrame::Wire {
                                        msg: rpc_err(
                                            request_id,
                                            "mesh_token_forbidden",
                                            "PreviewTunnelOpen is not permitted on scoped mesh token sessions",
                                        ),
                                        zstd: use_zstd,
                                    })
                                    .await;
                            }
                            WireMessage::PeerBridgeOpen {
                                request_id,
                                bridge_id,
                                target_host_id,
                            } => {
                                handle_peer_bridge_open(
                                    &runtime,
                                    session_scope.as_ref(),
                                    &mut cleanup.active_peer_bridges,
                                    &out_tx,
                                    use_zstd,
                                    request_id,
                                    bridge_id,
                                    &target_host_id,
                                )
                                .await;
                            }
                            WireMessage::PeerBridgeData {
                                bridge_id,
                                payload_b64,
                            } => {
                                handle_peer_bridge_data(
                                    &mut cleanup.active_peer_bridges,
                                    bridge_id,
                                    &payload_b64,
                                )
                                .await;
                            }
                            WireMessage::PeerBridgeClosed { bridge_id, .. } => {
                                if let Some(b) = cleanup.active_peer_bridges.remove(&bridge_id) {
                                    b.task.abort();
                                }
                            }
                            WireMessage::PreviewTunnelOpen {
                                request_id,
                                tunnel_id,
                                target_port,
                                proxy_host,
                            } => {
                                handle_preview_tunnel_open(
                                    &runtime,
                                    &mut cleanup.active_preview_tunnels,
                                    &out_tx,
                                    use_zstd,
                                    request_id,
                                    tunnel_id,
                                    target_port,
                                    proxy_host.as_deref(),
                                )
                                .await;
                            }
                            WireMessage::PreviewTunnelData {
                                tunnel_id,
                                payload_b64,
                            } => {
                                handle_preview_tunnel_data(
                                    &mut cleanup.active_preview_tunnels,
                                    &cleanup.preview_session_queued_bytes,
                                    &out_tx,
                                    use_zstd,
                                    tunnel_id,
                                    &payload_b64,
                                );
                            }
                            WireMessage::PreviewTunnelClose { tunnel_id, .. } => {
                                if let Some(t) = cleanup.active_preview_tunnels.remove(&tunnel_id) {
                                    t.task.abort();
                                }
                            }
                            WireMessage::CancelMediaStream { stream_id } if !auth.is_mesh_token() => {
                                session.cancel_media_stream(stream_id);
                            }
                            other => {
                                if is_media_lane_hello(&other) {
                                    bcast_rx = None;
                                    host_status_rx = None;
                                }
                                if is_daemon_mesh_peer_hello(&other) {
                                    is_daemon_mesh_peer = true;
                                    host_status_rx = None;
                                    cleanup.set_tracked_master_mesh(&runtime, None);
                                }
                                let reply = Box::pin(handle_wire_rpc(
                                    &runtime,
                                    session_id,
                                    &session,
                                    &auth,
                                    &mut session_scope,
                                    other,
                                    &mut use_zstd,
                                    &subscribed_agents,
                                    &mut subscribed_provider_subagents,
                                    &mut cleanup.slot_to_terminal,
                                    &out_tx,
                                ))
                                .await;
                                if !auth.is_mesh_token() && !is_daemon_mesh_peer {
                                    cleanup.set_tracked_master_mesh(
                                        &runtime,
                                        session_scope.as_ref().map(|s| s.mesh_id.as_str()),
                                    );
                                }
                                if let Some(reply) = reply {
                                    if out_tx
                                        .send(SessionFrame::Wire {
                                            msg: reply,
                                            zstd: use_zstd,
                                        })
                                        .await
                                        .is_err()
                                    {
                                        break;
                                    }
                                } else if out_tx.is_closed() {
                                    break;
                                }
                            }
                        }
                    }
                }
            }

            bcast_res = recv_optional_broadcast(&mut bcast_rx) => {
                let bcast = match bcast_res {
                    Ok(b) => b,
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        tracing::warn!(
                            session_id = %session_id,
                            skipped,
                            "Daemon broadcast lagged for client session; closing to force cursor resync"
                        );
                        break;
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                };
                let is_mesh = auth.is_mesh_token() || is_daemon_mesh_peer;
                let maybe_msg = match bcast {
                    DaemonBroadcast::AgentUpdated(mut agent) => {
                        if is_agent_visible_to_session(&auth, session_scope.as_ref(), &agent) {
                            if is_mesh {
                                // Daemon-to-daemon mesh links (`run_online_link`) only observe
                                // lifecycle transitions (finish subscriptions & wait barriers).
                                // Suppress high-frequency streaming ticks (`latest_seq`, `read_seq`,
                                // `foreground_phase`, `title`) so Relay/VPN bandwidth stays near zero.
                                if agent.waiting_on.is_none() {
                                    let (pending, waiting_on) =
                                        runtime.orchestrator.cached_async_work_snapshot(&agent);
                                    if !agent.has_pending_async_work {
                                        agent.has_pending_async_work = pending;
                                    }
                                    agent.waiting_on = waiting_on;
                                } else if agent.waiting_on.as_ref().is_some_and(|w| !w.is_empty()) {
                                    agent.has_pending_async_work = true;
                                }
                                let fp = MeshAgentLifecycleFingerprint::from_agent(&agent);
                                if mesh_agent_fingerprints.get(&agent.agent_id) == Some(&fp) {
                                    None
                                } else {
                                    if mesh_agent_fingerprints.len() >= 2048 {
                                        mesh_agent_fingerprints.clear();
                                    }
                                    mesh_agent_fingerprints.insert(agent.agent_id.clone(), fp);
                                    Some(WireMessage::AgentUpdated {
                                        agent: Box::new(agent),
                                    })
                                }
                            } else {
                                if let Some(live_slot) =
                                    runtime.orchestrator.live_account_slot_id(&agent.agent_id).await
                                {
                                    agent.labels.insert(
                                        orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                                        live_slot,
                                    );
                                }
                                if agent.waiting_on.is_none() {
                                    let (pending, waiting_on) =
                                        runtime.orchestrator.cached_async_work_snapshot(&agent);
                                    if !agent.has_pending_async_work {
                                        agent.has_pending_async_work = pending;
                                    }
                                    agent.waiting_on = waiting_on;
                                } else if agent.waiting_on.as_ref().is_some_and(|w| !w.is_empty()) {
                                    agent.has_pending_async_work = true;
                                }
                                if agent.foreground_phase.is_none()
                                    && agent.status.is_foreground_busy()
                                {
                                    agent.foreground_phase =
                                        runtime.orchestrator.cached_foreground_phase(&agent);
                                } else if !agent.status.is_foreground_busy() {
                                    agent.foreground_phase = None;
                                }
                                Some(WireMessage::AgentUpdated {
                                    agent: Box::new(agent),
                                })
                            }
                        } else {
                            None
                        }
                    }
                    DaemonBroadcast::SessionSettled { .. } => None,
                    DaemonBroadcast::PendingPermissionsChanged(permissions) => {
                        (!is_mesh).then_some(WireMessage::PendingPermissionsSnapshot {
                            request_id: Uuid::nil(),
                            permissions,
                        })
                    }
                    DaemonBroadcast::AgentDeleted(agent_id) => {
                        mesh_agent_fingerprints.remove(&agent_id);
                        let was_sub = subscribed_agents
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .remove(&agent_id);
                        (!is_mesh || was_sub).then_some(WireMessage::AgentDeleted { agent_id })
                    }
                    DaemonBroadcast::TimelineLive(event) => {
                        if subscribed_agents
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .contains(&event.agent_id)
                            && out_tx
                                .send(SessionFrame::SharedTimelineLive {
                                    shared: event,
                                    zstd: use_zstd,
                                })
                                .await
                                .is_err()
                        {
                            break;
                        }
                        None
                    }
                    DaemonBroadcast::WorkspaceUpdated(workspace) => {
                        (!is_mesh).then_some(WireMessage::WorkspaceUpdated {
                            workspace: Box::new(workspace),
                        })
                    }
                    DaemonBroadcast::WorkspaceFilesChanged {
                        workspace_id,
                        cwd,
                        changed_paths,
                        git_changed,
                        skills_or_rules_changed,
                    } => (!is_mesh).then_some(WireMessage::WorkspaceFilesChanged {
                        workspace_id,
                        cwd,
                        changed_paths,
                        git_changed,
                        skills_or_rules_changed,
                    }),
                    DaemonBroadcast::WorkspaceSetupProgress(progress) => {
                        (!is_mesh).then_some(WireMessage::WorkspaceSetupProgress { progress })
                    }
                    DaemonBroadcast::WorkspaceScriptUpdated(script) => {
                        (!is_mesh).then_some(WireMessage::WorkspaceScriptUpdated { script })
                    }
                    DaemonBroadcast::ScheduleUpdated(schedule) => {
                        (!is_mesh && is_schedule_visible_to_session(&auth, session_scope.as_ref(), &schedule))
                            .then_some(WireMessage::ScheduleUpdated {
                                schedule: Box::new(schedule),
                            })
                    }
                    DaemonBroadcast::ScheduleDeleted(schedule_id) => {
                        (!is_mesh).then_some(WireMessage::ScheduleDeleted { schedule_id })
                    }
                    DaemonBroadcast::ConnectedHostRemoved {
                        mesh_id,
                        registration_id,
                    } => (!is_mesh
                        && session_scope.as_ref().is_none_or(|s| s.mesh_id == mesh_id))
                    .then_some(WireMessage::ConnectedHostRemoved { registration_id }),
                    DaemonBroadcast::ProviderSubagentUpdated(subagent) => {
                        if is_mesh {
                            None
                        } else {
                            is_agent_id_visible_to_session_async(
                                &runtime,
                                &auth,
                                session_scope.as_ref(),
                                &subagent.parent_agent_id,
                            )
                            .await
                            .then_some(WireMessage::ProviderSubagentUpdated {
                                subagent: Box::new(subagent),
                            })
                        }
                    }
                    DaemonBroadcast::ProviderSubagentTimelineLive(event) => {
                        if !is_mesh
                            && subscribed_provider_subagents.contains(&(
                                event.parent_agent_id.clone(),
                                event.subagent_id.clone(),
                            ))
                            && out_tx
                                .send(SessionFrame::SharedSubagentTimelineLive {
                                    shared: event,
                                    zstd: use_zstd,
                                })
                                .await
                                .is_err()
                        {
                            break;
                        }
                        None
                    }
                    DaemonBroadcast::AgentRewound {
                        origin_session_id,
                        outcome,
                    } => (!is_mesh
                        && origin_session_id != session_id
                        && subscribed_agents
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .contains(&outcome.agent.agent_id))
                    .then_some(WireMessage::AgentRewound {
                        request_id: None,
                        agent: Box::new(outcome.agent),
                        to_before_seq: outcome.to_before_seq,
                        events: outcome.events,
                        restored_files: outcome.restored_files,
                        restored_prompt: outcome.restored_prompt,
                        notice: outcome.notice,
                    }),
                    DaemonBroadcast::HostSyncStateUpdated(state) => {
                        (!is_mesh).then_some(WireMessage::HostSyncStateUpdated {
                            state: Box::new(state),
                        })
                    }
                    DaemonBroadcast::WorkspaceBoardUpdated(board) => {
                        (!is_mesh).then_some(WireMessage::WorkspaceBoardUpdated { board })
                    }
                    DaemonBroadcast::WorkspaceEventRecorded(event) => {
                        (!is_mesh).then_some(WireMessage::WorkspaceEventRecorded { event })
                    }
                    DaemonBroadcast::WorkspaceOrganizeProgress(event) => {
                        (!is_mesh).then_some(WireMessage::WorkspaceOrganizeProgress { event })
                    }
                    DaemonBroadcast::KeepAwakeStatusUpdated(status) => {
                        (!is_mesh).then_some(WireMessage::KeepAwakeStatusUpdated { status })
                    }
                    DaemonBroadcast::AcpAgentsUpdated(agents) => {
                        (!is_mesh).then_some(WireMessage::AcpAgentsSnapshot {
                            request_id: Uuid::nil(),
                            agents,
                            warning: None,
                        })
                    }
                    DaemonBroadcast::ArtifactUpdated(artifact) => {
                        (!is_mesh).then_some(WireMessage::ArtifactUpdated {
                            request_id: None,
                            artifact: Box::new(artifact),
                        })
                    }
                    DaemonBroadcast::ArtifactDeleted(artifact_id) => {
                        (!is_mesh).then_some(WireMessage::ArtifactDeleted {
                            request_id: None,
                            artifact_id,
                        })
                    }
                    DaemonBroadcast::ConditionalTimerEvent(timer) => {
                        (!is_mesh).then_some(WireMessage::ConditionalTimerEvent {
                            timer: Box::new(timer),
                        })
                    }
                    DaemonBroadcast::GoalRunEvent(goal) => {
                        if is_mesh {
                            None
                        } else {
                            is_agent_id_visible_to_session_async(
                                &runtime,
                                &auth,
                                session_scope.as_ref(),
                                &goal.agent_id,
                            )
                            .await
                            .then_some(WireMessage::GoalRunEvent {
                                goal: Box::new(goal),
                            })
                        }
                    }
                    DaemonBroadcast::MonitorWatchEvent(monitor) => {
                        if is_mesh {
                            None
                        } else {
                            is_agent_id_visible_to_session_async(
                                &runtime,
                                &auth,
                                session_scope.as_ref(),
                                &monitor.agent_id,
                            )
                            .await
                            .then_some(WireMessage::MonitorWatchEvent {
                                monitor: Box::new(monitor),
                            })
                        }
                    }
                    DaemonBroadcast::WorkflowRunEvent(run) => {
                        if is_mesh {
                            None
                        } else {
                            let visible = match run.owner_agent_id.as_deref() {
                                Some(aid) => {
                                    is_agent_id_visible_to_session_async(
                                        &runtime,
                                        &auth,
                                        session_scope.as_ref(),
                                        aid,
                                    )
                                    .await
                                }
                                None => true,
                            };
                            visible.then_some(WireMessage::WorkflowRunEvent {
                                run: Box::new(run),
                            })
                        }
                    }
                    DaemonBroadcast::FleetVaultChanged {
                        origin_session_id,
                        vault_fingerprint,
                        revision,
                    } => (!is_mesh && origin_session_id != session_id).then_some(
                        WireMessage::FleetVaultChanged {
                            vault_fingerprint,
                            revision,
                        },
                    ),
                    DaemonBroadcast::ComposerDraftUpdated {
                        origin_session_id,
                        draft,
                    } => (!is_mesh && origin_session_id != session_id).then_some(
                        WireMessage::ComposerDraftUpdated {
                            draft: Box::new(draft),
                        },
                    ),
                    DaemonBroadcast::OrchestrationConfigUpdated(config) => {
                        (!is_mesh).then_some(WireMessage::OrchestrationConfigSnapshot {
                            request_id: Uuid::nil(),
                            config,
                        })
                    }
                    DaemonBroadcast::AccountSlotsUpdated => {
                        if !is_mesh {
                            Some(runtime.build_account_slots_snapshot_cached(None).await)
                        } else {
                            None
                        }
                    }
                    DaemonBroadcast::ConversationFailoverUpdated(state) => {
                        if is_mesh {
                            None
                        } else {
                            is_agent_id_visible_to_session_async(
                                &runtime,
                                &auth,
                                session_scope.as_ref(),
                                &state.agent_id,
                            )
                            .await
                            .then_some(WireMessage::ConversationFailoverUpdated {
                                request_id: None,
                                state: Box::new(state),
                            })
                        }
                    }
                    DaemonBroadcast::AccountLoginSessionUpdated(session) => (!is_mesh).then_some(
                        WireMessage::AccountLoginSessionUpdated {
                            request_id: None,
                            session: Box::new(session),
                        },
                    ),
                    DaemonBroadcast::QuotasUpdated {
                        origin_session_id,
                        snapshots,
                    } => (!is_mesh && origin_session_id != Some(session_id)).then_some(
                        WireMessage::QuotaReport {
                            request_id: None,
                            snapshots,
                        },
                    ),
                    DaemonBroadcast::ProviderModelsUpdated(catalogs) => {
                        (!is_mesh).then_some(WireMessage::ProviderModelsSnapshot {
                            request_id: Uuid::nil(),
                            catalogs,
                        })
                    }
                    DaemonBroadcast::HostCapabilitiesUpdated {
                        available_providers,
                        readiness,
                        acp_installed_count,
                    } => Some(WireMessage::HostCapabilitiesUpdated {
                        request_id: None,
                        available_providers,
                        readiness: if is_mesh { Vec::new() } else { readiness },
                        acp_installed_count,
                    }),
                    DaemonBroadcast::CliHarnessInstallUpdated(job) => {
                        (!is_mesh).then_some(WireMessage::CliHarnessInstallUpdated {
                            job: Box::new(job),
                        })
                    }
                    DaemonBroadcast::SessionTelemetryUpdated(telemetry) => (!is_mesh
                        && subscribed_agents
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .contains(&telemetry.agent_id))
                    .then_some(WireMessage::SessionTelemetryUpdated {
                        telemetry: Box::new(telemetry),
                    }),
                };
                if let Some(msg) = maybe_msg
                    && out_tx
                        .send(SessionFrame::Wire { msg, zstd: use_zstd })
                        .await
                        .is_err()
                {
                    break;
                }
            }

            Ok((event_mesh_id, host)) = recv_optional_broadcast(&mut host_status_rx) => {
                if !auth.is_mesh_token()
                    && !is_daemon_mesh_peer
                    && session_scope
                        .as_ref()
                        .is_none_or(|s| s.mesh_id == event_mesh_id)
                    && out_tx
                        .send(SessionFrame::Wire {
                            msg: WireMessage::ConnectedHostUpdated { host: Box::new(host) },
                            zstd: use_zstd,
                        })
                        .await
                        .is_err()
                {
                    break;
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc(
    runtime: &Arc<DaemonRuntime>,
    session_id: Uuid,
    session: &SessionContext,
    auth: &SessionAuth,
    session_scope: &mut Option<MeshScope>,
    req: WireMessage,
    use_zstd: &mut bool,
    subscribed_agents: &Arc<std::sync::Mutex<HashSet<String>>>,
    subscribed_provider_subagents: &mut HashSet<(String, String)>,
    slot_to_terminal: &mut HashMap<u8, (String, tokio::task::AbortHandle)>,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> Option<WireMessage> {
    runtime
        .rpc_count
        .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    match enforce_wire_security_policy(runtime, auth, session_scope.as_ref(), &req).await {
        PolicyEnforcement::Allow => {}
        PolicyEnforcement::DenyWithReply(rejected) => return Some(*rejected),
        PolicyEnforcement::DenyDrop => return None,
    }
    let req = match Box::pin(rpc_workspace::handle_wire_rpc_workspace_and_git(
        runtime,
        session,
        auth,
        session_scope,
        req,
        use_zstd,
        out_tx,
    ))
    .await
    {
        Ok(reply) => return reply,
        Err(req) => *req,
    };
    let ctx = RpcCtx::new(runtime, session, out_tx, *use_zstd);
    let req = match Box::pin(rpc_agents::handle_wire_rpc_agents_and_prompts(
        &ctx,
        session_id,
        auth,
        session_scope.as_ref(),
        req,
        subscribed_agents,
    ))
    .await
    {
        Ok(reply) => return reply,
        Err(req) => *req,
    };
    let req = match Box::pin(rpc_collab::handle_wire_rpc_workspace_collab_and_lsp(
        &ctx,
        session_id,
        auth,
        session_scope.as_ref(),
        req,
        subscribed_agents,
        slot_to_terminal,
    ))
    .await
    {
        Ok(reply) => return reply,
        Err(req) => *req,
    };
    let req = match Box::pin(rpc_tools::handle_wire_rpc_tools_and_automation(
        &ctx,
        auth,
        session_scope.as_ref(),
        req,
    ))
    .await
    {
        Ok(reply) => return reply,
        Err(req) => *req,
    };
    Box::pin(rpc_fleet::handle_wire_rpc_fleet_and_extensions(
        &ctx,
        session_id,
        auth,
        session_scope.as_ref(),
        req,
        subscribed_provider_subagents,
    ))
    .await
}

const MAX_CONCURRENT_PEER_BRIDGES_PER_SESSION: usize = 16;
const MAX_CONCURRENT_PREVIEW_TUNNELS_PER_SESSION: usize = 64;
pub(crate) const MAX_PREVIEW_TUNNEL_FRAME_BYTES: usize = 512 * 1024;
pub(crate) const MAX_PREVIEW_TUNNEL_INBOUND_FRAMES: usize = 64;
pub(crate) const MAX_PREVIEW_TUNNEL_INBOUND_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const MAX_SESSION_PREVIEW_TUNNEL_BYTES: usize = 32 * 1024 * 1024;

pub(crate) struct ActivePeerBridge {
    inbound_tx: mpsc::Sender<Vec<u8>>,
    task: tokio::task::AbortHandle,
}

/// RAII-accounted preview tunnel payload chunk. Dropping the chunk (either after writing to the
/// duplex stream or when a tunnel/session is aborted) automatically refunds both per-tunnel and
/// per-session byte budgets with zero leaks.
pub(crate) struct QueuedPreviewBytes {
    data: Vec<u8>,
    len: usize,
    tunnel_bytes: Arc<std::sync::atomic::AtomicUsize>,
    session_bytes: Arc<std::sync::atomic::AtomicUsize>,
}

impl Drop for QueuedPreviewBytes {
    fn drop(&mut self) {
        saturating_atomic_sub(&self.tunnel_bytes, self.len);
        saturating_atomic_sub(&self.session_bytes, self.len);
    }
}

fn try_reserve_atomic_budget(
    counter: &std::sync::atomic::AtomicUsize,
    amount: usize,
    limit: usize,
) -> bool {
    let mut cur = counter.load(std::sync::atomic::Ordering::Acquire);
    loop {
        let Some(next) = cur.checked_add(amount).filter(|n| *n <= limit) else {
            return false;
        };
        match counter.compare_exchange_weak(
            cur,
            next,
            std::sync::atomic::Ordering::AcqRel,
            std::sync::atomic::Ordering::Acquire,
        ) {
            Ok(_) => return true,
            Err(actual) => cur = actual,
        }
    }
}

fn saturating_atomic_sub(counter: &std::sync::atomic::AtomicUsize, amount: usize) {
    let mut cur = counter.load(std::sync::atomic::Ordering::Acquire);
    loop {
        let next = cur.saturating_sub(amount);
        match counter.compare_exchange_weak(
            cur,
            next,
            std::sync::atomic::Ordering::AcqRel,
            std::sync::atomic::Ordering::Acquire,
        ) {
            Ok(_) => return,
            Err(actual) => cur = actual,
        }
    }
}

pub(crate) struct ActivePreviewTunnel {
    pub(crate) inbound_tx: mpsc::Sender<QueuedPreviewBytes>,
    pub(crate) queued_bytes: Arc<std::sync::atomic::AtomicUsize>,
    pub(crate) task: tokio::task::AbortHandle,
}

pub(crate) struct AbortTaskOnDrop(pub(crate) tokio::task::AbortHandle);

impl Drop for AbortTaskOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_peer_bridge_open(
    runtime: &Arc<DaemonRuntime>,
    session_scope: Option<&MeshScope>,
    bridges: &mut HashMap<Uuid, ActivePeerBridge>,
    out_tx: &mpsc::Sender<SessionFrame>,
    use_zstd: bool,
    request_id: Uuid,
    bridge_id: Uuid,
    target_host_id: &str,
) {
    if bridges.len() >= MAX_CONCURRENT_PEER_BRIDGES_PER_SESSION {
        let _ = out_tx
            .send(SessionFrame::Wire {
                msg: rpc_err(
                    request_id,
                    "peer_bridge_limit_reached",
                    "maximum concurrent peer bridges reached for this session",
                ),
                zstd: use_zstd,
            })
            .await;
        return;
    }
    if bridges.contains_key(&bridge_id) {
        let _ = out_tx
            .send(SessionFrame::Wire {
                msg: rpc_err(request_id, "peer_bridge_duplicate", "duplicate bridge_id"),
                zstd: use_zstd,
            })
            .await;
        return;
    }

    // SSRF guard: only bridge to an explicitly registered & enabled Connected Host inside the
    // session's isolated Mesh (fail-closed if multiple meshes exist and caller is unscoped).
    let target_id = target_host_id.trim().to_string();
    let eff_mesh = match runtime
        .connected_hosts
        .resolve_effective_mesh_id(session_scope.map(|s| s.mesh_id.as_str()))
    {
        Ok(m) => m,
        Err(e) => {
            let _ = out_tx
                .send(SessionFrame::Wire {
                    msg: rpc_err(request_id, "peer_bridge_mesh_ambiguous", e),
                    zstd: use_zstd,
                })
                .await;
            return;
        }
    };
    let row = match runtime
        .store
        .get_connected_host_in_mesh(&eff_mesh, &target_id)
    {
        Ok(Some(r)) if r.enabled => r,
        Ok(Some(_)) => {
            let _ = out_tx
                .send(SessionFrame::Wire {
                    msg: rpc_err(
                        request_id,
                        "peer_bridge_disabled",
                        "target connected host is disabled on bridge daemon",
                    ),
                    zstd: use_zstd,
                })
                .await;
            return;
        }
        _ => {
            let _ = out_tx
                .send(SessionFrame::Wire {
                    msg: rpc_err(
                        request_id,
                        "peer_bridge_not_found",
                        format!("target host `{target_id}` is not a registered connected host on this daemon"),
                    ),
                    zstd: use_zstd,
                })
                .await;
            return;
        }
    };

    let (inbound_tx, mut inbound_rx) = mpsc::channel::<Vec<u8>>(128);
    let tx_out = out_tx.clone();
    let handle = tokio::spawn(async move {
        use base64::Engine as _;

        let (ws, ssh_guard) = match crate::connected_hosts::connect_peer_e2ee_ws(&row).await {
            Ok(conn) => conn,
            Err(err) => {
                let _ = tx_out
                    .send(SessionFrame::Wire {
                        msg: rpc_err(request_id, "peer_bridge_connect_failed", err),
                        zstd: use_zstd,
                    })
                    .await;
                return;
            }
        };

        if tx_out
            .send(SessionFrame::Wire {
                msg: WireMessage::PeerBridgeOpened {
                    request_id,
                    bridge_id,
                },
                zstd: use_zstd,
            })
            .await
            .is_err()
        {
            return;
        }

        let _keep_ssh = ssh_guard;
        let (mut sink, mut stream) = ws.split();
        let mut close_reason: Option<String> = None;

        loop {
            tokio::select! {
                maybe_in = inbound_rx.recv() => {
                    let Some(bytes) = maybe_in else {
                        break;
                    };
                    if let Err(err) = sink.send(TungMsg::Binary(bytes.into())).await {
                        close_reason = Some(format!("upstream send failed: {err}"));
                        break;
                    }
                }
                maybe_up = stream.next() => {
                    match maybe_up {
                        Some(Ok(TungMsg::Binary(bytes))) => {
                            let payload_b64 = base64::engine::general_purpose::STANDARD.encode(&bytes);
                            if tx_out
                                .send(SessionFrame::Wire {
                                    msg: WireMessage::PeerBridgeData {
                                        bridge_id,
                                        payload_b64,
                                    },
                                    zstd: use_zstd,
                                })
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                        Some(Ok(TungMsg::Ping(p))) => {
                            let _ = sink.send(TungMsg::Pong(p)).await;
                        }
                        Some(Ok(TungMsg::Pong(_))) => {}
                        Some(Ok(TungMsg::Close(frame))) => {
                            close_reason = frame.map(|f| f.reason.to_string()).filter(|s| !s.is_empty());
                            break;
                        }
                        Some(Err(err)) => {
                            close_reason = Some(format!("upstream recv failed: {err}"));
                            break;
                        }
                        None => break,
                        _ => {}
                    }
                }
            }
        }

        let _ = sink.close().await;
        let _ = tx_out
            .send(SessionFrame::Wire {
                msg: WireMessage::PeerBridgeClosed {
                    bridge_id,
                    reason: close_reason,
                },
                zstd: use_zstd,
            })
            .await;
    });

    bridges.insert(
        bridge_id,
        ActivePeerBridge {
            inbound_tx,
            task: handle.abort_handle(),
        },
    );
}

async fn handle_peer_bridge_data(
    bridges: &mut HashMap<Uuid, ActivePeerBridge>,
    bridge_id: Uuid,
    payload_b64: &str,
) {
    use base64::Engine as _;

    let Some(bridge) = bridges.get(&bridge_id) else {
        return;
    };
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(payload_b64) else {
        if let Some(removed) = bridges.remove(&bridge_id) {
            removed.task.abort();
        }
        return;
    };
    if bridge.inbound_tx.send(bytes).await.is_err()
        && let Some(removed) = bridges.remove(&bridge_id)
    {
        removed.task.abort();
    }
}

fn send_session_frame_nonblocking(out_tx: &mpsc::Sender<SessionFrame>, frame: SessionFrame) {
    match out_tx.try_send(frame) {
        Ok(()) | Err(mpsc::error::TrySendError::Closed(_)) => {}
        Err(mpsc::error::TrySendError::Full(deferred)) => {
            let tx = out_tx.clone();
            tokio::spawn(async move {
                let _ = tx.send(deferred).await;
            });
        }
    }
}

async fn wait_preview_service_cancelled(cancel_rx: &mut tokio::sync::watch::Receiver<bool>) {
    if *cancel_rx.borrow() {
        return;
    }
    while cancel_rx.changed().await.is_ok() {
        if *cancel_rx.borrow() {
            return;
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_preview_tunnel_open(
    runtime: &Arc<DaemonRuntime>,
    tunnels: &mut HashMap<Uuid, ActivePreviewTunnel>,
    out_tx: &mpsc::Sender<SessionFrame>,
    use_zstd: bool,
    request_id: Uuid,
    tunnel_id: Uuid,
    target_port: u16,
    proxy_host: Option<&str>,
) {
    tunnels.retain(|_, t| !t.task.is_finished());

    if tunnels.len() >= MAX_CONCURRENT_PREVIEW_TUNNELS_PER_SESSION {
        send_session_frame_nonblocking(
            out_tx,
            SessionFrame::Wire {
                msg: rpc_err(
                    request_id,
                    "preview_tunnel_limit_reached",
                    "maximum concurrent preview tunnels reached for this session",
                ),
                zstd: use_zstd,
            },
        );
        return;
    }
    if tunnels.contains_key(&tunnel_id) {
        send_session_frame_nonblocking(
            out_tx,
            SessionFrame::Wire {
                msg: rpc_err(
                    request_id,
                    "preview_tunnel_duplicate",
                    "duplicate tunnel_id",
                ),
                zstd: use_zstd,
            },
        );
        return;
    }

    // Strict SSRF allowlist: ONLY loopback ports owned by a currently running registered
    // workspace service instance on this daemon may be tunneled.
    let Some(auth) = runtime
        .orchestrator
        .scripts
        .resolve_allowed_preview_service(target_port, proxy_host)
        .await
    else {
        send_session_frame_nonblocking(
            out_tx,
            SessionFrame::Wire {
                msg: rpc_err(
                    request_id,
                    "preview_tunnel_forbidden",
                    format!(
                        "preview port {target_port} is not owned by a running registered workspace service on this host"
                    ),
                ),
                zstd: use_zstd,
            },
        );
        return;
    };

    let resolved_port = auth.target_port;
    let (inbound_tx, mut inbound_rx) =
        mpsc::channel::<QueuedPreviewBytes>(MAX_PREVIEW_TUNNEL_INBOUND_FRAMES);
    let queued_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let scripts = Arc::clone(&runtime.orchestrator.scripts);
    let tx_out = out_tx.clone();

    let handle = tokio::spawn(async move {
        use base64::Engine as _;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        if tx_out
            .send(SessionFrame::Wire {
                msg: WireMessage::PreviewTunnelOpened {
                    request_id,
                    tunnel_id,
                    target_port: resolved_port,
                },
                zstd: use_zstd,
            })
            .await
            .is_err()
        {
            return;
        }

        let mut cancel_rx = auth.cancel_receiver();
        let (bridge_io, server_io) = tokio::io::duplex(64 * 1024);
        let server_task = tokio::spawn(scripts.serve_preview_tunnel_io(auth, server_io));
        let _server_guard = AbortTaskOnDrop(server_task.abort_handle());

        let (mut bridge_reader, mut bridge_writer) = tokio::io::split(bridge_io);

        // Separate write and read pumps so a stalled writer never starves upstream reads and
        // outbound WS backpressure never starves inbound writes.
        let mut write_task = tokio::spawn(async move {
            while let Some(chunk) = inbound_rx.recv().await {
                if let Err(err) = bridge_writer.write_all(&chunk.data).await {
                    return Err(format!("preview tunnel write failed: {err}"));
                }
                drop(chunk);
            }
            let _ = bridge_writer.shutdown().await;
            Ok::<(), String>(())
        });
        let _write_guard = AbortTaskOnDrop(write_task.abort_handle());

        let tx_out_read = tx_out.clone();
        let mut read_task = tokio::spawn(async move {
            let mut read_buf = vec![0u8; 32 * 1024];
            loop {
                match bridge_reader.read(&mut read_buf).await {
                    Ok(0) => return Ok::<(), String>(()),
                    Ok(n) => {
                        let payload_b64 =
                            base64::engine::general_purpose::STANDARD.encode(&read_buf[..n]);
                        if tx_out_read
                            .send(SessionFrame::Wire {
                                msg: WireMessage::PreviewTunnelData {
                                    tunnel_id,
                                    payload_b64,
                                },
                                zstd: use_zstd,
                            })
                            .await
                            .is_err()
                        {
                            return Err("session outbound closed".to_string());
                        }
                    }
                    Err(err) => return Err(format!("preview tunnel read failed: {err}")),
                }
            }
        });
        let _read_guard = AbortTaskOnDrop(read_task.abort_handle());

        let mut write_done = false;
        let close_reason: Option<String> = loop {
            tokio::select! {
                read_res = &mut read_task => {
                    break match read_res {
                        Ok(Ok(())) => None,
                        Ok(Err(err)) => Some(err),
                        Err(_) => Some("preview tunnel read task aborted".to_string()),
                    };
                }
                write_res = &mut write_task, if !write_done => {
                    write_done = true;
                    match write_res {
                        Ok(Ok(())) => {}
                        Ok(Err(err)) => break Some(err),
                        Err(_) => break Some("preview tunnel write task aborted".to_string()),
                    }
                }
                _ = wait_preview_service_cancelled(&mut cancel_rx) => {
                    break Some("preview service stopped".to_string());
                }
            }
        };

        drop(_write_guard);
        drop(_read_guard);
        drop(_server_guard);

        let _ = tx_out
            .send(SessionFrame::Wire {
                msg: WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: close_reason,
                },
                zstd: use_zstd,
            })
            .await;
    });

    tunnels.insert(
        tunnel_id,
        ActivePreviewTunnel {
            inbound_tx,
            queued_bytes,
            task: handle.abort_handle(),
        },
    );
}

/// Strictly non-blocking preview tunnel inbound dispatcher.
///
/// NEVER awaits a slow tunnel; enforces per-tunnel frame cap (`MAX_PREVIEW_TUNNEL_INBOUND_FRAMES`),
/// per-tunnel byte cap (`MAX_PREVIEW_TUNNEL_INBOUND_BYTES`), and session-wide byte cap
/// (`MAX_SESSION_PREVIEW_TUNNEL_BYTES`). Any overflow or malformed/empty frame closes only the
/// offending tunnel without stalling RPCs, terminals, or peer closes.
pub(crate) fn handle_preview_tunnel_data(
    tunnels: &mut HashMap<Uuid, ActivePreviewTunnel>,
    session_queued_bytes: &Arc<std::sync::atomic::AtomicUsize>,
    out_tx: &mpsc::Sender<SessionFrame>,
    use_zstd: bool,
    tunnel_id: Uuid,
    payload_b64: &str,
) {
    use base64::Engine as _;

    let close_tunnel = |tunnels: &mut HashMap<Uuid, ActivePreviewTunnel>, reason: &str| {
        if let Some(removed) = tunnels.remove(&tunnel_id) {
            removed.task.abort();
        }
        send_session_frame_nonblocking(
            out_tx,
            SessionFrame::Wire {
                msg: WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: Some(reason.to_string()),
                },
                zstd: use_zstd,
            },
        );
    };

    if !tunnels.contains_key(&tunnel_id) {
        return;
    }
    if payload_b64.is_empty() {
        close_tunnel(tunnels, "empty preview tunnel frame");
        return;
    }
    if payload_b64.len() > (MAX_PREVIEW_TUNNEL_FRAME_BYTES / 3 + 2) * 4 {
        close_tunnel(tunnels, "preview tunnel frame exceeds size limit");
        return;
    }
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(payload_b64) else {
        close_tunnel(tunnels, "invalid preview tunnel base64 payload");
        return;
    };
    let len = bytes.len();
    if len == 0 {
        close_tunnel(tunnels, "empty preview tunnel frame");
        return;
    }
    if len > MAX_PREVIEW_TUNNEL_FRAME_BYTES {
        close_tunnel(tunnels, "preview tunnel frame exceeds size limit");
        return;
    }

    let send_err_reason = {
        let Some(tunnel) = tunnels.get(&tunnel_id) else {
            return;
        };
        if !try_reserve_atomic_budget(&tunnel.queued_bytes, len, MAX_PREVIEW_TUNNEL_INBOUND_BYTES) {
            Some("preview tunnel byte buffer overflow")
        } else if !try_reserve_atomic_budget(
            session_queued_bytes,
            len,
            MAX_SESSION_PREVIEW_TUNNEL_BYTES,
        ) {
            saturating_atomic_sub(&tunnel.queued_bytes, len);
            Some("session preview tunnel byte budget exceeded")
        } else {
            let chunk = QueuedPreviewBytes {
                data: bytes,
                len,
                tunnel_bytes: Arc::clone(&tunnel.queued_bytes),
                session_bytes: Arc::clone(session_queued_bytes),
            };
            match tunnel.inbound_tx.try_send(chunk) {
                Ok(()) => None,
                Err(mpsc::error::TrySendError::Full(_dropped_chunk)) => {
                    Some("preview tunnel frame queue overflow")
                }
                Err(mpsc::error::TrySendError::Closed(_dropped_chunk)) => {
                    Some("preview tunnel closed")
                }
            }
        }
    };

    if let Some(reason) = send_err_reason {
        close_tunnel(tunnels, reason);
    }
}

pub(crate) enum BindTerminalStreamOutcome {
    Bound,
    NotFound,
    SessionClosed,
}

pub(crate) async fn bind_terminal_stream_to_client(
    runtime: &Arc<DaemonRuntime>,
    terminal_id: &str,
    slot: u8,
    request_id: Uuid,
    use_zstd: bool,
    slot_to_terminal: &mut HashMap<u8, (String, tokio::task::AbortHandle)>,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> BindTerminalStreamOutcome {
    let Some((summary, snap, rx)) = runtime.orchestrator.attach_terminal(terminal_id).await else {
        return BindTerminalStreamOutcome::NotFound;
    };
    enqueue_terminal_attached_and_spawn_stream(
        request_id,
        summary,
        slot,
        use_zstd,
        snap,
        rx,
        Some(Arc::clone(&runtime.orchestrator)),
        slot_to_terminal,
        out_tx,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn enqueue_terminal_attached_and_spawn_stream(
    request_id: Uuid,
    summary: orbit_protocol::TerminalSummary,
    slot: u8,
    use_zstd: bool,
    snap: Vec<u8>,
    mut rx: broadcast::Receiver<PtyBroadcast>,
    orchestrator: Option<Arc<AgentOrchestrator>>,
    slot_to_terminal: &mut HashMap<u8, (String, tokio::task::AbortHandle)>,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> BindTerminalStreamOutcome {
    if let Some((_, prev_handle)) = slot_to_terminal.remove(&slot) {
        prev_handle.abort();
    }

    let tid_owned = summary.terminal_id.clone();
    // Enqueue TerminalAttached on FIFO out_tx before spawning the stream task so client slot
    // confirmation always precedes initial Snapshot and live Output frames on the new binding.
    if out_tx
        .send(SessionFrame::Wire {
            msg: WireMessage::TerminalAttached {
                request_id,
                terminal: summary,
                slot,
            },
            zstd: use_zstd,
        })
        .await
        .is_err()
    {
        return BindTerminalStreamOutcome::SessionClosed;
    }

    let prefix_snapshot_clear = |data: Vec<u8>| -> Vec<u8> {
        const CLEAR_SEQ: &[u8] = b"\x1b[0m\x1b[2J\x1b[3J\x1b[H";
        if data.starts_with(b"\x1b[0m\x1b[2J") {
            return data;
        }
        let mut out = Vec::with_capacity(CLEAR_SEQ.len() + data.len());
        out.extend_from_slice(CLEAR_SEQ);
        out.extend_from_slice(&data);
        out
    };

    let tx_clone = out_tx.clone();
    let tid_for_task = tid_owned.clone();
    let join_handle = tokio::spawn(async move {
        if !snap.is_empty()
            && tx_clone
                .send(SessionFrame::Terminal(TerminalBinaryFrame::Snapshot {
                    slot,
                    data: prefix_snapshot_clear(snap),
                }))
                .await
                .is_err()
        {
            return;
        }
        loop {
            match rx.recv().await {
                Ok(PtyBroadcast::Snapshot(data)) => {
                    if tx_clone
                        .send(SessionFrame::Terminal(TerminalBinaryFrame::Snapshot {
                            slot,
                            data: prefix_snapshot_clear(data),
                        }))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok(PtyBroadcast::Output(data)) => {
                    if tx_clone
                        .send(SessionFrame::Terminal(TerminalBinaryFrame::Output {
                            slot,
                            data,
                        }))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok(PtyBroadcast::Closed) => break,
                Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(
                        terminal_id = %tid_for_task,
                        skipped,
                        "PTY client broadcast lagged; resyncing with latest snapshot"
                    );
                    if let Some(ref orch) = orchestrator
                        && let Some(fresh) = orch.terminal_snapshot(&tid_for_task).await
                        && !fresh.is_empty()
                        && tx_clone
                            .send(SessionFrame::Terminal(TerminalBinaryFrame::Snapshot {
                                slot,
                                data: prefix_snapshot_clear(fresh),
                            }))
                            .await
                            .is_err()
                    {
                        break;
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    });
    slot_to_terminal.insert(slot, (tid_owned, join_handle.abort_handle()));

    BindTerminalStreamOutcome::Bound
}

pub(crate) fn rpc_err(request_id: uuid::Uuid, code: &str, message: impl ToString) -> WireMessage {
    WireMessage::RpcError {
        request_id: Some(request_id),
        code: code.to_string(),
        message: message.to_string(),
    }
}

#[cfg(test)]
mod media_registry_tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn media_stream_registry_deregisters_completed_panicked_and_multi_task_streams() {
        let registry = Arc::new(MediaStreamRegistry::default());
        let (fast_tx, _fast_rx) = mpsc::channel(4);
        let (bulk_tx, _bulk_rx) = mpsc::channel(4);
        let ctx = SessionContext::with_media(
            SessionTaskTracker::new(),
            Some(SessionMediaChannels {
                fast_tx,
                bulk_tx,
                streams: Arc::clone(&registry),
            }),
        );

        let (tx1, rx1) = tokio::sync::oneshot::channel::<()>();
        let (tx2, rx2) = tokio::sync::oneshot::channel::<()>();
        let (done1_tx, done1_rx) = tokio::sync::oneshot::channel::<()>();
        let (done2_tx, done2_rx) = tokio::sync::oneshot::channel::<()>();

        ctx.spawn_media_task(42, async move {
            let _ = rx1.await;
            let _ = done1_tx.send(());
        });
        ctx.spawn_media_task(42, async move {
            let _ = rx2.await;
            let _ = done2_tx.send(());
        });
        assert_eq!(registry.active_stream_count(), 1);
        assert_eq!(registry.active_task_count(42), 2);

        // Finishing task 1 removes ONLY task 1 while keeping stream 42 alive for task 2.
        let _ = tx1.send(());
        let _ = done1_rx.await;
        for _ in 0..40 {
            if registry.active_task_count(42) == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(registry.active_task_count(42), 1);

        // Finishing task 2 deletes the empty stream_id bucket completely.
        let _ = tx2.send(());
        let _ = done2_rx.await;
        for _ in 0..40 {
            if registry.active_stream_count() == 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(registry.active_stream_count(), 0);

        // Panicking media task must still deregister cleanly via RAII guard.
        ctx.spawn_media_task(99, async {
            panic!("simulated media task panic");
        });
        for _ in 0..40 {
            if registry.active_stream_count() == 0 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert_eq!(registry.active_stream_count(), 0);

        // Cancelling stream 100 aborts active tasks and blocks subsequent spawns on 100.
        let (hold_tx, hold_rx) = tokio::sync::oneshot::channel::<()>();
        let h = ctx.spawn_media_task(100, async move {
            let _ = hold_rx.await;
        });
        assert_eq!(registry.active_stream_count(), 1);
        ctx.cancel_media_stream(100);
        assert_eq!(registry.active_stream_count(), 0);
        for _ in 0..40 {
            if h.is_finished() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(h.is_finished());
        drop(hold_tx);
    }
}
