//! Transport setup and wire framing for peer links and opaque peer bridges.

use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use orbit_crypto::ClientHandshake;
use orbit_protocol::{HostInfo, PROTOCOL_VERSION, WireMessage};
use orbit_relay_transport::{RelayConnector, RelayWsStream};
use orbit_store::StoredConnectedHost;
use tokio::sync::{Mutex, mpsc};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{
        Message as TungMsg,
        client::IntoClientRequest,
        http::{HeaderValue, header::AUTHORIZATION},
        protocol::{WebSocketConfig, frame::coding::CloseCode},
    },
};

use crate::server::DIRECT_BIN_ZSTD_WIRE;

pub(crate) struct SshForwardGuard {
    _child: tokio::process::Child,
}

async fn open_ssh_forward_tunnel(
    ssh_alias: &str,
    remote_port: u16,
) -> anyhow::Result<(u16, SshForwardGuard)> {
    let alias = ssh_alias.trim();
    if alias.is_empty() || alias.starts_with('-') || alias.chars().any(char::is_whitespace) {
        anyhow::bail!("invalid SSH alias for peer bridge tunnel");
    }
    let port = if remote_port == 0 { 6868 } else { remote_port };
    let probe = std::net::TcpListener::bind("127.0.0.1:0")?;
    let local_port = probe.local_addr()?.port();
    drop(probe);

    let forward_arg = format!("127.0.0.1:{local_port}:127.0.0.1:{port}");
    let mut child = crate::platform::headless_tokio_command("ssh")
        .kill_on_drop(true)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "ConnectTimeout=5",
            "-o",
            "ServerAliveInterval=20",
            "-N",
            "-L",
            &forward_arg,
            "--",
            alias,
        ])
        .spawn()
        .map_err(|e| anyhow::anyhow!("failed to launch ssh tunnel for `{alias}`: {e}"))?;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        if let Some(status) = child.try_wait()? {
            anyhow::bail!("ssh forward tunnel for `{alias}` exited early ({status})");
        }
        if tokio::net::TcpStream::connect(("127.0.0.1", local_port))
            .await
            .is_ok()
        {
            return Ok((local_port, SshForwardGuard { _child: child }));
        }
        if tokio::time::Instant::now() >= deadline {
            let _ = child.kill().await;
            anyhow::bail!("timed out waiting for SSH local tunnel to `{alias}`");
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
}

fn direct_ws_to_e2ee_url(ep: &str) -> String {
    orbit_crypto::normalize_e2ee_ws_endpoint(ep)
}

pub(super) fn prepare_direct_peer_endpoints(raw: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(raw.len());
    for ep in raw {
        let norm = orbit_crypto::normalize_ws_endpoint(ep);
        if norm.is_empty() || orbit_crypto::is_tun_benchmark_endpoint(&norm) {
            continue;
        }
        if !out.contains(&norm) {
            out.push(norm);
        }
    }
    out.sort_by_key(|ep| orbit_crypto::direct_endpoint_priority_tier(ep));
    out
}

/// Dial an upstream peer's raw Noise_NK E2EE WebSocket stream (used by Peer-Bridged tunneling)
/// via LAN direct endpoints (`/ws/e2ee`), intranet/configured Relay, or ephemeral SSH tunnel.
pub(crate) async fn connect_peer_e2ee_ws(
    row: &StoredConnectedHost,
) -> anyhow::Result<(RelayWsStream, Option<SshForwardGuard>)> {
    let mut last_err = anyhow::anyhow!("no reachable endpoints for peer E2EE bridge");
    let mut ws_cfg = WebSocketConfig::default();
    ws_cfg.max_frame_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    ws_cfg.max_message_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);

    // 1. Direct LAN / intranet `/ws/e2ee` (Happy-Eyeballs concurrent race capped at 2.2s so
    //    stale/blackhole endpoints never exhaust the client's 10s PeerBridgeOpen timeout)
    let direct_endpoints = prepare_direct_peer_endpoints(&row.direct_endpoints);
    if !direct_endpoints.is_empty() {
        let mut set = tokio::task::JoinSet::new();
        for (idx, ep) in direct_endpoints.into_iter().enumerate() {
            let e2ee_url = direct_ws_to_e2ee_url(&ep);
            let stagger_ms = (idx as u64) * 60;
            set.spawn(async move {
                if stagger_ms > 0 {
                    tokio::time::sleep(Duration::from_millis(stagger_ms)).await;
                }
                match tokio::time::timeout(
                    Duration::from_millis(1500),
                    connect_async_with_config(&e2ee_url, Some(ws_cfg), false),
                )
                .await
                {
                    Ok(Ok((ws, _))) => Ok(ws),
                    Ok(Err(e)) => Err(anyhow::Error::from(e)),
                    Err(_) => Err(anyhow::anyhow!("timeout connecting to peer {e2ee_url}")),
                }
            });
        }

        let direct_deadline = tokio::time::Instant::now() + Duration::from_millis(2200);
        loop {
            match tokio::time::timeout_at(direct_deadline, set.join_next()).await {
                Ok(Some(Ok(Ok(ws)))) => {
                    set.abort_all();
                    return Ok((RelayWsStream::Direct(Box::new(ws)), None));
                }
                Ok(Some(Ok(Err(e)))) => last_err = e,
                Ok(Some(Err(_))) => {}
                Ok(None) => break,
                Err(_) => {
                    last_err = anyhow::anyhow!("timed out probing peer direct /ws/e2ee endpoints");
                    break;
                }
            }
        }
        set.abort_all();
    }

    // 2. Relay endpoint reachable by this bridge host
    if let Some(ref relay_url) = row.relay_url {
        match RelayConnector::connect(relay_url).await {
            Ok(connector) => {
                let path = format!("/v1/client/{}", row.daemon_pubkey_b64);
                match connector.open_ws(&path).await {
                    Ok(ws) => return Ok((ws, None)),
                    Err(e) => last_err = e.into(),
                }
            }
            Err(e) => last_err = e.into(),
        }
    }

    // 3. SSH local forward fallback (e.g. jump/bastion host or LAN SSH reachable from bridge)
    if let Some(alias) = row
        .ssh_alias
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        match open_ssh_forward_tunnel(alias, row.remote_daemon_port.unwrap_or(6868)).await {
            Ok((local_port, guard)) => {
                let url = format!("ws://127.0.0.1:{local_port}/ws/e2ee");
                match tokio::time::timeout(
                    Duration::from_secs(3),
                    connect_async_with_config(&url, Some(ws_cfg), false),
                )
                .await
                {
                    Ok(Ok((ws, _))) => {
                        return Ok((RelayWsStream::Direct(Box::new(ws)), Some(guard)));
                    }
                    Ok(Err(e)) => last_err = e.into(),
                    Err(_) => last_err = anyhow::anyhow!("timeout dialing SSH-tunneled /ws/e2ee"),
                }
            }
            Err(e) => last_err = e,
        }
    }

    Err(last_err)
}

pub(super) fn is_peer_auth_rejection(err: &anyhow::Error) -> bool {
    let lower = err.to_string().to_ascii_lowercase();
    lower.contains("unauthorized")
        || lower.contains("authentication rejected")
        || lower.contains("e2ee mutual authentication failed")
        || lower.contains("http error: 401")
        || lower.contains("mesh_token_forbidden")
}

/// Connect to a remote peer Orbit Daemon via direct endpoints first, falling back to Noise NK Relay
/// and then SSH local forwarding if configured.
pub(super) async fn connect_to_peer_daemon(
    row: &StoredConnectedHost,
    self_host_id: &str,
) -> anyhow::Result<(
    HostInfo,
    mpsc::Sender<WireMessage>,
    mpsc::Receiver<WireMessage>,
)> {
    let mut last_err = anyhow::anyhow!("no reachable endpoints");
    let mut direct_auth_err: Option<anyhow::Error> = None;

    // 1. Direct WebSocket endpoints (Happy-Eyeballs concurrent racing capped at 2.5s)
    let direct_endpoints = prepare_direct_peer_endpoints(&row.direct_endpoints);
    let peer_mesh_id = (!row.mesh_id.trim().is_empty()).then(|| row.mesh_id.clone());
    if !direct_endpoints.is_empty() {
        let mut set = tokio::task::JoinSet::new();
        for (idx, ep) in direct_endpoints.into_iter().enumerate() {
            let secret = row.pairing_secret.clone();
            let self_id = self_host_id.to_string();
            let mid = peer_mesh_id.clone();
            let stagger_ms = (idx as u64) * 60;
            set.spawn(async move {
                if stagger_ms > 0 {
                    tokio::time::sleep(Duration::from_millis(stagger_ms)).await;
                }
                let res = match tokio::time::timeout(
                    Duration::from_millis(1500),
                    connect_direct_peer(&ep, &secret, &self_id, mid.as_deref(), None),
                )
                .await
                {
                    Ok(r) => r,
                    Err(_) => Err(anyhow::anyhow!("timeout connecting direct peer `{ep}`")),
                };
                (ep, res)
            });
        }

        let direct_deadline = tokio::time::Instant::now() + Duration::from_millis(2500);
        loop {
            match tokio::time::timeout_at(direct_deadline, set.join_next()).await {
                Ok(Some(Ok((ep, Ok((info, tx, rx)))))) => {
                    if let Some(ref pinned) = row.host_id
                        && pinned != &info.host_id
                    {
                        last_err = anyhow::anyhow!(
                            "direct endpoint `{ep}` belongs to `{}` instead of pinned `{pinned}`",
                            info.host_id
                        );
                        continue;
                    }
                    set.abort_all();
                    return Ok((info, tx, rx));
                }
                Ok(Some(Ok((_, Err(e))))) => {
                    if is_peer_auth_rejection(&e) && direct_auth_err.is_none() {
                        direct_auth_err = Some(e);
                    } else {
                        last_err = e;
                    }
                }
                Ok(Some(Err(_))) => {}
                Ok(None) => break,
                Err(_) => {
                    last_err = anyhow::anyhow!("timed out probing peer direct endpoints");
                    break;
                }
            }
        }
        set.abort_all();
    }

    // 2. Noise NKpsk0 E2EE Relay fallback (supports `ws://`, `wss://`, and zero-port `ssh+relay://`)
    if let Some(ref relay_url) = row.relay_url {
        match connect_relay_peer(
            relay_url,
            &row.daemon_pubkey_b64,
            &row.pairing_secret,
            self_host_id,
            peer_mesh_id.as_deref(),
        )
        .await
        {
            Ok(conn) => return Ok(conn),
            Err(e) => {
                // An explicit peer authentication rejection (`unauthorized`) means this link's
                // scoped mesh token / pairing secret was rejected by the remote daemon. Do not
                // fall through to SSH tunnel (which uses the same credential and masks the auth
                // failure behind an SSH exit error, preventing client token self-healing).
                if is_peer_auth_rejection(&e) {
                    return Err(e);
                }
                last_err = e;
            }
        }
    } else if let Some(auth_err) = direct_auth_err {
        return Err(auth_err);
    }

    // 3. SSH local forward fallback when no direct/relay route succeeded
    if let Some(alias) = row
        .ssh_alias
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        match open_ssh_forward_tunnel(alias, row.remote_daemon_port.unwrap_or(6868)).await {
            Ok((local_port, guard)) => {
                let url = format!("ws://127.0.0.1:{local_port}/ws");
                match connect_direct_peer(
                    &url,
                    &row.pairing_secret,
                    self_host_id,
                    peer_mesh_id.as_deref(),
                    Some(guard),
                )
                .await
                {
                    Ok((info, tx, rx)) => return Ok((info, tx, rx)),
                    Err(e) => last_err = e,
                }
            }
            Err(e) => last_err = e,
        }
    }

    if let Some(auth_err) = direct_auth_err {
        return Err(auth_err);
    }

    Err(last_err)
}

fn peer_hello(self_host_id: &str, mesh_id: Option<&str>) -> WireMessage {
    WireMessage::Hello {
        client_id: format!("daemon-mesh-{self_host_id}"),
        client_name: format!("Orbit Daemon Mesh ({self_host_id})"),
        protocol_version: PROTOCOL_VERSION,
        supports_zstd: true,
        mesh_id: mesh_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string),
        mesh_hosts: None,
    }
}

fn decode_direct_message(msg: TungMsg) -> Option<WireMessage> {
    match msg {
        TungMsg::Text(text) => WireMessage::from_json_str(&text).ok(),
        TungMsg::Binary(frame) => {
            WireMessage::decode_zstd(frame.strip_prefix(&[DIRECT_BIN_ZSTD_WIRE])?).ok()
        }
        _ => None,
    }
}

async fn connect_direct_peer(
    ws_url: &str,
    pairing_secret: &str,
    self_host_id: &str,
    mesh_id: Option<&str>,
    ssh_guard: Option<SshForwardGuard>,
) -> anyhow::Result<(
    HostInfo,
    mpsc::Sender<WireMessage>,
    mpsc::Receiver<WireMessage>,
)> {
    let secret = pairing_secret.trim();
    if secret.is_empty() {
        anyhow::bail!("missing pairing_secret for direct peer WebSocket authentication");
    }

    let normalized_url = orbit_crypto::normalize_ws_endpoint(ws_url);
    let mut req = normalized_url.as_str().into_client_request()?;
    let auth_header = HeaderValue::from_str(&format!("Bearer {secret}"))
        .map_err(|e| anyhow::anyhow!("invalid pairing_secret header value: {e}"))?;
    req.headers_mut().insert(AUTHORIZATION, auth_header);

    let mut ws_cfg = WebSocketConfig::default();
    ws_cfg.max_frame_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    ws_cfg.max_message_size = Some(orbit_protocol::MAX_WS_FRAME_BYTES);
    let (ws, _) = tokio::time::timeout(
        Duration::from_secs(2),
        connect_async_with_config(req, Some(ws_cfg), false),
    )
    .await??;
    let (mut sink, mut stream) = ws.split();

    let hello = peer_hello(self_host_id, mesh_id);
    tokio::time::timeout(
        Duration::from_secs(5),
        sink.send(TungMsg::Text(hello.to_json_string()?.into())),
    )
    .await??;

    let host_info = tokio::time::timeout(Duration::from_secs(5), async {
        while let Some(Ok(msg)) = stream.next().await {
            if let Some(WireMessage::Welcome { host }) = decode_direct_message(msg) {
                return Some(host);
            }
        }
        None
    })
    .await?
    .ok_or_else(|| anyhow::anyhow!("peer closed before Welcome"))?;

    let (out_tx, mut out_rx) = mpsc::channel::<WireMessage>(256);
    let (in_tx, in_rx) = mpsc::channel::<WireMessage>(512);

    tokio::spawn(async move {
        let _keep_ssh = ssh_guard;
        while let Some(msg) = out_rx.recv().await {
            if let Ok(z) = msg.encode_zstd(3) {
                let mut frame = Vec::with_capacity(1 + z.len());
                frame.push(DIRECT_BIN_ZSTD_WIRE);
                frame.extend_from_slice(&z);
                if sink.send(TungMsg::Binary(frame.into())).await.is_err() {
                    break;
                }
            }
        }
    });

    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = in_tx.closed() => break,
                item = stream.next() => {
                    match item {
                        Some(Ok(TungMsg::Close(_))) => break,
                        Some(Ok(msg)) => {
                            if let Some(wire) = decode_direct_message(msg)
                                && in_tx.send(wire).await.is_err()
                            {
                                break;
                            }
                        }
                        Some(Err(_)) | None => break,
                    }
                }
            }
        }
    });

    Ok((*host_info, out_tx, in_rx))
}

async fn connect_relay_peer(
    relay_base: &str,
    daemon_pubkey_b64: &str,
    pairing_secret: &str,
    self_host_id: &str,
    mesh_id: Option<&str>,
) -> anyhow::Result<(
    HostInfo,
    mpsc::Sender<WireMessage>,
    mpsc::Receiver<WireMessage>,
)> {
    if pairing_secret.trim().is_empty() {
        anyhow::bail!("missing pairing_secret for relay peer E2EE authentication");
    }
    let pubkey_bytes = orbit_crypto::decode_key_32(daemon_pubkey_b64)?;
    let (hs, msg1) = ClientHandshake::new(&pubkey_bytes, pairing_secret)?;

    let connector = RelayConnector::connect(relay_base).await?;
    let path = format!("/v1/client/{daemon_pubkey_b64}");
    let ws = connector.open_ws(&path).await?;
    let (mut sink, mut stream) = ws.split();

    tokio::time::timeout(
        Duration::from_secs(10),
        sink.send(TungMsg::Binary(msg1.into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending Noise msg1"))??;

    let msg2 = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(item) = stream.next().await {
            match item? {
                TungMsg::Binary(b) => return Ok::<_, anyhow::Error>(b),
                TungMsg::Ping(p) => {
                    sink.send(TungMsg::Pong(p)).await?;
                }
                TungMsg::Pong(_) => {}
                TungMsg::Close(frame) => {
                    let is_unauth = frame.as_ref().is_some_and(|f| {
                        f.code == CloseCode::Policy || f.reason.eq_ignore_ascii_case("unauthorized")
                    });
                    if is_unauth {
                        anyhow::bail!("relay peer E2EE authentication rejected (unauthorized)");
                    }
                    anyhow::bail!("relay closed before Noise msg2");
                }
                _ => anyhow::bail!("unexpected frame before Noise msg2"),
            }
        }
        anyhow::bail!("relay closed before Noise msg2")
    })
    .await
    .map_err(|_| anyhow::anyhow!("timed out waiting for Noise msg2"))??;

    let chan = Arc::new(Mutex::new(hs.finalize(&msg2)?));

    // Send Hello inside E2EE channel
    let hello = peer_hello(self_host_id, mesh_id);
    let plain = hello.encode_e2ee(true)?;
    let ct = chan.lock().await.seal_record(&plain)?;
    tokio::time::timeout(
        Duration::from_secs(10),
        sink.send(TungMsg::Binary(ct.into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending E2EE Hello"))??;

    let host_info = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(Ok(m)) = stream.next().await {
            if let TungMsg::Binary(ct) = m
                && let Ok(p) = chan.lock().await.open_record(&ct)
                && let Ok(WireMessage::Welcome { host }) = WireMessage::decode_e2ee(&p)
            {
                return Some(host);
            }
        }
        None
    })
    .await?
    .ok_or_else(|| anyhow::anyhow!("relay peer closed before Welcome"))?;

    let (out_tx, mut out_rx) = mpsc::channel::<WireMessage>(256);
    let (in_tx, in_rx) = mpsc::channel::<WireMessage>(512);

    let chan_w = Arc::clone(&chan);
    tokio::spawn(async move {
        let _keep_connector = connector;
        while let Some(msg) = out_rx.recv().await {
            let plain = match msg.encode_e2ee(true) {
                Ok(frame) => frame,
                Err(_) => continue,
            };
            let Ok(ct) = chan_w.lock().await.seal_record(&plain) else {
                break;
            };
            if sink.send(TungMsg::Binary(ct.into())).await.is_err() {
                break;
            }
        }
    });

    tokio::spawn(async move {
        loop {
            tokio::select! {
                _ = in_tx.closed() => break,
                item = stream.next() => {
                    match item {
                        Some(Ok(TungMsg::Binary(ct))) => {
                            if let Ok(p) = chan.lock().await.open_record(&ct)
                                && let Ok(wire) = WireMessage::decode_e2ee(&p)
                                && in_tx.send(wire).await.is_err()
                            {
                                break;
                            }
                        }
                        Some(Ok(TungMsg::Close(_))) | Some(Err(_)) | None => break,
                        Some(Ok(_)) => {}
                    }
                }
            }
        }
    });

    Ok((*host_info, out_tx, in_rx))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn peer_hello_uses_the_same_identity_and_optional_mesh_on_both_transports() {
        for (mesh, expected) in [(None, None), (Some(" "), None), (Some(" m "), Some("m"))] {
            let hello = peer_hello("local", mesh);
            let direct = WireMessage::from_json_str(&hello.to_json_string().expect("text"));
            let relay = WireMessage::decode_e2ee(&hello.encode_e2ee(true).expect("compressed"));
            for message in [direct.expect("direct"), relay.expect("relay")] {
                assert!(matches!(
                    message,
                    WireMessage::Hello {
                        client_id,
                        client_name,
                        protocol_version: PROTOCOL_VERSION,
                        supports_zstd: true,
                        mesh_id,
                        mesh_hosts: None,
                    } if client_id == "daemon-mesh-local"
                        && client_name == "Orbit Daemon Mesh (local)"
                        && mesh_id.as_deref() == expected
                ));
            }
        }
    }

    #[test]
    fn direct_frames_accept_text_and_tagged_zstd_only() {
        let wire = WireMessage::Pong { ts_ms: 17 };
        let mut frame = vec![0x00];
        frame.extend(wire.encode_zstd(3).expect("compress"));
        for message in [
            TungMsg::Text(wire.to_json_string().expect("text").into()),
            TungMsg::Binary(frame.clone().into()),
        ] {
            assert!(matches!(
                decode_direct_message(message),
                Some(WireMessage::Pong { ts_ms: 17 })
            ));
        }
        frame[0] = 0x01;
        for message in [
            TungMsg::Binary(frame.into()),
            TungMsg::Binary(Vec::new().into()),
            TungMsg::Text("invalid".into()),
            TungMsg::Close(None),
        ] {
            assert!(decode_direct_message(message).is_none());
        }
    }
}
