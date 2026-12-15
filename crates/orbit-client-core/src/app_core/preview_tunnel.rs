//! Loopback preview listeners and their connections to a remote host's workspace services.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use orbit_protocol::WireMessage;
use uuid::Uuid;

use crate::HostSessionHandle;

use super::state::{
    AbortPreviewTaskOnDrop, ActivePreviewListener, ClientQueuedPreviewBytes,
    MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES, MAX_PREVIEW_TUNNEL_QUEUED_BYTES,
    MAX_PREVIEW_TUNNEL_QUEUED_FRAMES, PREVIEW_TUNNEL_OPEN_TIMEOUT, PreviewListenerConnections,
    PreviewTunnelSink, TrackedPreviewConnection,
};
use super::{OrbitAppCore, RemotePreviewTunnelView};

impl OrbitAppCore {
    /// Open (or reuse) an automatic local loopback preview forwarder for a running workspace
    /// service on a remote connected Orbit host over the existing Noise_NK E2EE session.
    ///
    /// Local hosts return their direct local URL (`is_tunneled = false`). Remote hosts validate
    /// the strict workspace-service allowlist on the daemon before binding `127.0.0.1:0`.
    pub async fn open_remote_preview_tunnel(
        self: &Arc<Self>,
        host_id: &str,
        target_port: u16,
        proxy_host: Option<String>,
    ) -> Result<RemotePreviewTunnelView, String> {
        let host_id_owned = host_id.to_string();
        let norm_proxy_host = proxy_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.split(':').next().unwrap_or(s).trim().to_ascii_lowercase());

        // 1. Check local host fast-path and existing active listener cache.
        let (session, session_gen) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id_owned)
                .ok_or_else(|| format!("host `{host_id_owned}` not found"))?;
            if h.is_local {
                let matched_proxy = h
                    .workspace_scripts
                    .values()
                    .flatten()
                    .find(|s| {
                        s.port == Some(target_port)
                            || (norm_proxy_host.is_some()
                                && s.proxy_url.as_deref().is_some_and(|u| {
                                    norm_proxy_host.as_deref().is_some_and(|ph| u.contains(ph))
                                }))
                    })
                    .and_then(|s| s.proxy_url.clone());
                let local_url =
                    matched_proxy.unwrap_or_else(|| format!("http://127.0.0.1:{target_port}"));
                return Ok(RemotePreviewTunnelView {
                    host_id: host_id_owned,
                    target_port,
                    proxy_host: norm_proxy_host,
                    local_port: target_port,
                    local_url,
                    is_tunneled: false,
                });
            }
            let key = (target_port, norm_proxy_host.clone());
            if let Some(existing) = h.active_preview_listeners.get(&key)
                && existing.session_gen == h.session_gen
                && !existing.task.is_finished()
            {
                return Ok(RemotePreviewTunnelView {
                    host_id: host_id_owned,
                    target_port: existing.target_port,
                    proxy_host: existing.proxy_host.clone(),
                    local_port: existing.local_port,
                    local_url: existing.local_url.clone(),
                    is_tunneled: true,
                });
            }
            let sess = h
                .session
                .clone()
                .ok_or_else(|| format!("host `{host_id_owned}` is currently offline"))?;
            (sess, h.session_gen)
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            // 2. Preflight-verify allowlist on remote daemon via PreviewTunnelOpen + immediate close.
            let probe_req_id = Uuid::new_v4();
            let probe_tunnel_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id_owned) {
                    Some(h) if h.session.is_some() && h.session_gen == session_gen => {
                        h.pending_rpcs.insert_typed(probe_req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before opening preview tunnel".to_string()),
                    None => Some(format!("host `{host_id_owned}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::PreviewTunnelOpen {
                    request_id: probe_req_id,
                    tunnel_id: probe_tunnel_id,
                    target_port,
                    proxy_host: norm_proxy_host.clone(),
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id_owned)
                {
                    h.pending_rpcs.remove(&probe_req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send PreviewTunnelOpen: {e}")));
                return;
            }
            let resolved_port = match await_preview_tunnel_open_ack(
                &core,
                &host_id_owned,
                &session,
                probe_req_id,
                probe_tunnel_id,
                ack_rx,
                PREVIEW_TUNNEL_OPEN_TIMEOUT,
            )
            .await
            {
                Ok(port) => {
                    let _ = session
                        .send_wire(WireMessage::PreviewTunnelClose {
                            tunnel_id: probe_tunnel_id,
                            reason: Some("preflight".to_string()),
                        })
                        .await;
                    port
                }
                Err(err) => {
                    let _ = res_tx.send(Err(err));
                    return;
                }
            };

            // 3. Bind ephemeral loopback-only listener and spawn E2EE stream multiplexer.
            let listener = match tokio::net::TcpListener::bind(("127.0.0.1", 0)).await {
                Ok(l) => l,
                Err(e) => {
                    let _ = res_tx.send(Err(format!(
                        "failed to bind local loopback preview listener: {e}"
                    )));
                    return;
                }
            };
            let local_port = match listener.local_addr() {
                Ok(addr) => addr.port(),
                Err(e) => {
                    let _ = res_tx.send(Err(format!(
                        "failed to read local preview listener port: {e}"
                    )));
                    return;
                }
            };
            let local_url = format!("http://127.0.0.1:{local_port}");

            let connections =
                Arc::new(std::sync::Mutex::new(PreviewListenerConnections::default()));
            let accept_core = Arc::clone(&core);
            let accept_host_id = host_id_owned.clone();
            let accept_session = session.clone();
            let accept_proxy_host = norm_proxy_host.clone();
            let accept_connections = Arc::clone(&connections);
            let accept_task = tokio::spawn(async move {
                loop {
                    let (stream, _) = match listener.accept().await {
                        Ok(pair) => pair,
                        Err(_) => break,
                    };
                    let _ = stream.set_nodelay(true);
                    let request_id = Uuid::new_v4();
                    let tunnel_id = Uuid::new_v4();

                    let conn_core = Arc::clone(&accept_core);
                    let conn_host_id = accept_host_id.clone();
                    let conn_session = accept_session.clone();
                    let conn_proxy_host = accept_proxy_host.clone();
                    let conn_tracker = Arc::clone(&accept_connections);
                    let conn_handle = tokio::spawn(async move {
                        pump_remote_preview_connection(
                            conn_core,
                            conn_host_id,
                            session_gen,
                            conn_session,
                            request_id,
                            tunnel_id,
                            resolved_port,
                            conn_proxy_host,
                            conn_tracker,
                            stream,
                        )
                        .await;
                    });
                    let abort_handle = conn_handle.abort_handle();
                    let closed_now = match accept_connections.lock() {
                        Ok(mut guard) => {
                            if guard.closed {
                                true
                            } else {
                                guard.conns.insert(
                                    tunnel_id,
                                    TrackedPreviewConnection {
                                        request_id,
                                        abort_handle: abort_handle.clone(),
                                    },
                                );
                                false
                            }
                        }
                        Err(_) => true,
                    };
                    if closed_now {
                        abort_handle.abort();
                        break;
                    }
                }
            });

            let view = RemotePreviewTunnelView {
                host_id: host_id_owned.clone(),
                target_port: resolved_port,
                proxy_host: norm_proxy_host.clone(),
                local_port,
                local_url: local_url.clone(),
                is_tunneled: true,
            };

            let runtime_handle = core.runtime.clone();
            if let Ok(mut guard) = core.hosts.write() {
                if let Some(h) = guard.get_mut(&host_id_owned)
                    && h.session_gen == session_gen
                {
                    let key = (target_port, norm_proxy_host.clone());
                    let new_listener = ActivePreviewListener {
                        session_gen,
                        target_port: resolved_port,
                        proxy_host: norm_proxy_host,
                        local_port,
                        local_url,
                        session: session.clone(),
                        runtime: runtime_handle,
                        connections,
                        task: accept_task.abort_handle(),
                    };
                    if let Some(prev) = h.active_preview_listeners.insert(key, new_listener) {
                        let closed = prev.shutdown_connections();
                        let mut closed_tids = Vec::with_capacity(closed.len());
                        for (req_id, tid) in closed {
                            h.pending_rpcs.remove(&req_id);
                            h.active_preview_tunnels.remove(&tid);
                            closed_tids.push(tid);
                        }
                        prev.notify_remote_close(closed_tids, "listener_replaced");
                    }
                    let _ = res_tx.send(Ok(view));
                } else {
                    accept_task.abort();
                    if let Ok(mut cg) = connections.lock() {
                        cg.closed = true;
                        for (_, entry) in cg.conns.drain() {
                            entry.abort_handle.abort();
                        }
                    }
                    let _ = res_tx.send(Err(
                        "Host session changed before preview tunnel became active".to_string(),
                    ));
                }
            } else {
                accept_task.abort();
                if let Ok(mut cg) = connections.lock() {
                    cg.closed = true;
                    for (_, entry) in cg.conns.drain() {
                        entry.abort_handle.abort();
                    }
                }
                let _ = res_tx.send(Err("host state lock poisoned".to_string()));
            }
        });
        res_rx
            .await
            .map_err(|_| "open_remote_preview_tunnel task cancelled".to_string())?
    }

    /// Close an active remote preview loopback listener for `(host_id, target_port, proxy_host)`.
    pub fn close_remote_preview_tunnel(
        &self,
        host_id: &str,
        target_port: u16,
        proxy_host: Option<String>,
    ) -> Result<bool, String> {
        let norm_proxy_host = proxy_host
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.split(':').next().unwrap_or(s).trim().to_ascii_lowercase());
        let mut guard = self
            .hosts
            .write()
            .map_err(|_| "host state lock poisoned".to_string())?;
        let Some(h) = guard.get_mut(host_id) else {
            return Ok(false);
        };
        let key = (target_port, norm_proxy_host);
        if let Some(removed) = h.active_preview_listeners.remove(&key) {
            let closed = removed.shutdown_connections();
            let mut closed_tids = Vec::with_capacity(closed.len());
            for (req_id, tid) in closed {
                h.pending_rpcs.remove(&req_id);
                h.active_preview_tunnels.remove(&tid);
                closed_tids.push(tid);
            }
            removed.notify_remote_close(closed_tids, "listener_closed");
            return Ok(true);
        }
        Ok(false)
    }
}

pub(super) fn enqueue_client_preview_tunnel_data(
    active_tunnels: &mut HashMap<Uuid, PreviewTunnelSink>,
    tunnel_id: Uuid,
    payload_b64: &str,
) -> Result<(), &'static str> {
    use base64::Engine as _;

    if !active_tunnels.contains_key(&tunnel_id) {
        return Ok(());
    }
    let fail = |tunnels: &mut HashMap<Uuid, PreviewTunnelSink>, reason: &'static str| {
        if let Some(removed) = tunnels.remove(&tunnel_id) {
            let _ = removed.cancel_tx.send(true);
        }
        Err(reason)
    };

    if payload_b64.is_empty() {
        return fail(active_tunnels, "empty preview tunnel frame");
    }
    if payload_b64.len() > (MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES / 3 + 2) * 4 {
        return fail(active_tunnels, "preview tunnel frame exceeds size limit");
    }
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(payload_b64) else {
        return fail(active_tunnels, "invalid preview tunnel base64 payload");
    };
    let len = bytes.len();
    if len == 0 {
        return fail(active_tunnels, "empty preview tunnel frame");
    }
    if len > MAX_PREVIEW_TUNNEL_INBOUND_FRAME_BYTES {
        return fail(active_tunnels, "preview tunnel frame exceeds size limit");
    }

    let send_err = {
        let Some(sink) = active_tunnels.get(&tunnel_id) else {
            return Ok(());
        };
        let reserved = {
            let mut cur = sink.queued_bytes.load(std::sync::atomic::Ordering::Acquire);
            loop {
                let Some(next) = cur
                    .checked_add(len)
                    .filter(|n| *n <= MAX_PREVIEW_TUNNEL_QUEUED_BYTES)
                else {
                    break false;
                };
                match sink.queued_bytes.compare_exchange_weak(
                    cur,
                    next,
                    std::sync::atomic::Ordering::AcqRel,
                    std::sync::atomic::Ordering::Acquire,
                ) {
                    Ok(_) => break true,
                    Err(actual) => cur = actual,
                }
            }
        };
        if !reserved {
            Some("preview tunnel byte buffer overflow")
        } else {
            let chunk = ClientQueuedPreviewBytes {
                data: bytes,
                len,
                queued_bytes: Arc::clone(&sink.queued_bytes),
            };
            match sink.tx.try_send(chunk) {
                Ok(()) => None,
                Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {
                    Some("preview tunnel frame queue overflow")
                }
                Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => {
                    Some("preview tunnel closed")
                }
            }
        }
    };

    if let Some(reason) = send_err {
        return fail(active_tunnels, reason);
    }
    Ok(())
}

fn cleanup_failed_preview_tunnel_open(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    request_id: Uuid,
    tunnel_id: Uuid,
) {
    if let Ok(mut guard) = core.hosts.write()
        && let Some(h) = guard.get_mut(host_id)
    {
        h.pending_rpcs.remove(&request_id);
        h.active_preview_tunnels.remove(&tunnel_id);
    }
}

pub(super) async fn await_preview_tunnel_open_ack(
    core: &Arc<OrbitAppCore>,
    host_id: &str,
    session: &HostSessionHandle,
    request_id: Uuid,
    tunnel_id: Uuid,
    ack_rx: tokio::sync::oneshot::Receiver<Result<u16, String>>,
    timeout: Duration,
) -> Result<u16, String> {
    match tokio::time::timeout(timeout, ack_rx).await {
        Ok(Ok(Ok(port))) => Ok(port),
        Ok(Ok(Err(err))) => {
            cleanup_failed_preview_tunnel_open(core, host_id, request_id, tunnel_id);
            Err(err)
        }
        Ok(Err(_)) => {
            cleanup_failed_preview_tunnel_open(core, host_id, request_id, tunnel_id);
            let _ = session
                .send_wire(WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: Some("open_abandoned".to_string()),
                })
                .await;
            Err("Host disconnected while opening remote preview service tunnel".to_string())
        }
        Err(_) => {
            cleanup_failed_preview_tunnel_open(core, host_id, request_id, tunnel_id);
            let _ = session
                .send_wire(WireMessage::PreviewTunnelClose {
                    tunnel_id,
                    reason: Some("open_timeout".to_string()),
                })
                .await;
            Err("Timed out verifying remote preview service tunnel".to_string())
        }
    }
}

async fn wait_client_tunnel_cancelled(cancel_rx: &mut tokio::sync::watch::Receiver<bool>) {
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
async fn pump_remote_preview_connection(
    core: Arc<OrbitAppCore>,
    host_id: String,
    session_gen: u64,
    session: HostSessionHandle,
    request_id: Uuid,
    tunnel_id: Uuid,
    target_port: u16,
    proxy_host: Option<String>,
    connections: Arc<std::sync::Mutex<PreviewListenerConnections>>,
    stream: tokio::net::TcpStream,
) {
    use base64::Engine as _;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
    let (down_tx, mut down_rx) =
        tokio::sync::mpsc::channel::<ClientQueuedPreviewBytes>(MAX_PREVIEW_TUNNEL_QUEUED_FRAMES);
    let queued_bytes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let (cancel_tx, mut cancel_rx) = tokio::sync::watch::channel(false);

    let registered = match core.hosts.write() {
        Ok(mut guard) => match guard.get_mut(&host_id) {
            Some(h) if h.session.is_some() && h.session_gen == session_gen => {
                h.pending_rpcs.insert_typed(request_id, ack_tx);
                h.active_preview_tunnels.insert(
                    tunnel_id,
                    PreviewTunnelSink {
                        tx: down_tx,
                        queued_bytes: Arc::clone(&queued_bytes),
                        cancel_tx,
                    },
                );
                true
            }
            _ => false,
        },
        Err(_) => false,
    };
    if !registered {
        if let Ok(mut guard) = connections.lock() {
            guard.conns.remove(&tunnel_id);
        }
        return;
    }

    if session
        .send_wire(WireMessage::PreviewTunnelOpen {
            request_id,
            tunnel_id,
            target_port,
            proxy_host,
        })
        .await
        .is_err()
    {
        cleanup_failed_preview_tunnel_open(&core, &host_id, request_id, tunnel_id);
        if let Ok(mut guard) = connections.lock() {
            guard.conns.remove(&tunnel_id);
        }
        return;
    }

    if await_preview_tunnel_open_ack(
        &core,
        &host_id,
        &session,
        request_id,
        tunnel_id,
        ack_rx,
        PREVIEW_TUNNEL_OPEN_TIMEOUT,
    )
    .await
    .is_err()
    {
        if let Ok(mut guard) = connections.lock() {
            guard.conns.remove(&tunnel_id);
        }
        return;
    }

    let (mut tcp_reader, mut tcp_writer) = stream.into_split();

    let mut write_task = tokio::spawn(async move {
        while let Some(chunk) = down_rx.recv().await {
            if tcp_writer.write_all(&chunk.data).await.is_err() {
                return Err(());
            }
            drop(chunk);
        }
        let _ = tcp_writer.shutdown().await;
        Ok::<(), ()>(())
    });
    let _write_guard = AbortPreviewTaskOnDrop(write_task.abort_handle());

    let read_session = session.clone();
    let mut read_task = tokio::spawn(async move {
        let mut read_buf = vec![0u8; 32 * 1024];
        loop {
            match tcp_reader.read(&mut read_buf).await {
                Ok(0) => return Ok::<(), ()>(()),
                Ok(n) => {
                    let payload_b64 =
                        base64::engine::general_purpose::STANDARD.encode(&read_buf[..n]);
                    if read_session
                        .send_wire(WireMessage::PreviewTunnelData {
                            tunnel_id,
                            payload_b64,
                        })
                        .await
                        .is_err()
                    {
                        return Err(());
                    }
                }
                Err(_) => return Err(()),
            }
        }
    });
    let _read_guard = AbortPreviewTaskOnDrop(read_task.abort_handle());

    let mut read_done = false;
    let cancelled_by_overflow = loop {
        tokio::select! {
            write_res = &mut write_task => {
                let _ = write_res;
                break false;
            }
            read_res = &mut read_task, if !read_done => {
                read_done = true;
                if !matches!(read_res, Ok(Ok(()))) {
                    break false;
                }
            }
            _ = wait_client_tunnel_cancelled(&mut cancel_rx) => {
                break true;
            }
        }
    };

    drop(_write_guard);
    drop(_read_guard);

    if let Ok(mut guard) = core.hosts.write()
        && let Some(h) = guard.get_mut(&host_id)
    {
        h.active_preview_tunnels.remove(&tunnel_id);
    }
    if let Ok(mut guard) = connections.lock() {
        guard.conns.remove(&tunnel_id);
    }
    if !cancelled_by_overflow {
        let _ = session
            .send_wire(WireMessage::PreviewTunnelClose {
                tunnel_id,
                reason: None,
            })
            .await;
    }
}
