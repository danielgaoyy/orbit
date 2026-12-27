//! Outbound E2EE Relay control channel (`Noise_NK` PoP), relay tunnel attachment,
//! and shared `Noise_NKpsk0` E2EE WebSocket transport (`serve_e2ee_ws_transport`).

use std::net::SocketAddr;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use axum::extract::ws::Message as AxumWsMsg;
use futures_util::{SinkExt, StreamExt};
use orbit_crypto::{DaemonHandshake, RelayPopResponder, SecureChannel};
use orbit_protocol::{
    E2EE_FRAME_MEDIA, E2EE_FRAME_TERMINAL, E2EE_FRAME_WIRE, E2EE_FRAME_WIRE_JSON, MeshScope,
    TerminalBinaryFrame, WireMessage,
};
use orbit_relay_transport::{MAX_RELAY_CONTROL_WS_FRAME_BYTES, RelayConnector, redact_relay_url};
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::{
    Message as TungMsg,
    protocol::{CloseFrame as TungCloseFrame, frame::coding::CloseCode as TungCloseCode},
};
use tracing::{info, warn};

use crate::DaemonRuntime;
use crate::server::auth::{MAX_ACTIVE_MESH_TOKENS, SessionAuth, wait_for_session_revocation};
use crate::server::session::{
    MediaOutboundFrame, MediaStreamRegistry, SessionExitReason, SessionFrame, SessionMediaChannels,
    encode_wire_frame_e2ee, extract_request_id_from_malformed_json,
    extract_request_id_from_malformed_zstd, format_concise_wire_decode_error,
    run_supervised_client_session_with_media,
};

const RELAY_CONTROL_POP_TIMEOUT: Duration = Duration::from_secs(5);

fn describe_tung_frame(msg: &TungMsg) -> (&'static str, usize) {
    match msg {
        TungMsg::Text(t) => ("text", t.len()),
        TungMsg::Binary(b) => ("binary", b.len()),
        TungMsg::Ping(p) => ("ping", p.len()),
        TungMsg::Pong(p) => ("pong", p.len()),
        TungMsg::Close(frame) => ("close", frame.as_ref().map_or(0, |f| f.reason.len())),
        TungMsg::Frame(_) => ("frame", 0),
    }
}

pub(crate) async fn complete_relay_control_pop<S, R>(
    sink: &mut S,
    stream: &mut R,
    priv_bytes: &[u8; 32],
) -> anyhow::Result<SecureChannel>
where
    S: futures_util::Sink<TungMsg, Error = tokio_tungstenite::tungstenite::Error> + Unpin,
    R: futures_util::Stream<Item = Result<TungMsg, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let msg1 = tokio::time::timeout(RELAY_CONTROL_POP_TIMEOUT, async {
        while let Some(item) = stream.next().await {
            match item? {
                TungMsg::Binary(b) => return Ok::<_, anyhow::Error>(b),
                TungMsg::Ping(p) => {
                    sink.send(TungMsg::Pong(p)).await?;
                }
                TungMsg::Pong(_) => {}
                TungMsg::Close(frame) => {
                    let code = frame.as_ref().map(|f| u16::from(f.code));
                    anyhow::bail!(
                        "relay closed control socket before PoP challenge (code={code:?})"
                    );
                }
                other => {
                    let (kind, bytes) = describe_tung_frame(&other);
                    anyhow::bail!(
                        "unexpected relay control frame before PoP challenge (kind={kind}, bytes={bytes})"
                    );
                }
            }
        }
        anyhow::bail!("relay control stream closed before PoP challenge")
    })
    .await
    .map_err(|_| anyhow::anyhow!("timed out waiting for relay PoP challenge"))??;

    let (mut control_chan, msg2) = RelayPopResponder::accept(priv_bytes, &msg1)?;
    tokio::time::timeout(
        RELAY_CONTROL_POP_TIMEOUT,
        sink.send(TungMsg::Binary(msg2.into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending relay PoP response"))??;

    tokio::time::timeout(RELAY_CONTROL_POP_TIMEOUT, async {
        while let Some(item) = stream.next().await {
            match item? {
                TungMsg::Binary(ct) => {
                    let plain = control_chan.open_record(&ct)?;
                    let v: serde_json::Value = serde_json::from_slice(&plain)?;
                    if v.get("op").and_then(|x| x.as_str()) == Some("registered") {
                        return Ok::<_, anyhow::Error>(());
                    }
                    anyhow::bail!(
                        "unexpected decrypted relay control message during PoP ack (bytes={})",
                        plain.len()
                    );
                }
                TungMsg::Ping(p) => {
                    sink.send(TungMsg::Pong(p)).await?;
                }
                TungMsg::Pong(_) => {}
                TungMsg::Close(frame) => {
                    let code = frame.as_ref().map(|f| u16::from(f.code));
                    anyhow::bail!(
                        "relay rejected daemon PoP and closed control socket (code={code:?})"
                    );
                }
                other => {
                    let (kind, bytes) = describe_tung_frame(&other);
                    anyhow::bail!(
                        "unexpected relay control frame waiting for PoP confirmation (kind={kind}, bytes={bytes})"
                    );
                }
            }
        }
        anyhow::bail!("relay control stream closed before PoP confirmation")
    })
    .await
    .map_err(|_| anyhow::anyhow!("timed out waiting for relay PoP confirmation"))??;

    Ok(control_chan)
}

#[derive(serde::Deserialize)]
struct LocalRelayJsonPreview {
    listen_addr: SocketAddr,
    #[serde(default)]
    allowed_pubkeys: Vec<String>,
    #[serde(default)]
    fleet_token: Option<String>,
}

pub(crate) fn extract_relay_query_ft(relay_url: &str) -> Option<String> {
    let query = relay_url.split_once('?')?.1.split('#').next()?;
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=')
            && k == "ft"
            && !v.trim().is_empty()
        {
            return Some(v.trim().to_string());
        }
    }
    None
}

/// If a host cannot reach its configured public/tunneled Relay (e.g. blocked public firewall,
/// intranet hairpin timeout, or offline egress) and runs a compatible host-local Relay
/// (`<home_dir>/relay.json`), fall back directly to `ws://127.0.0.1:<port>[?ft=...]`.
pub(crate) fn resolve_local_relay_fallback(
    home_dir: &Path,
    configured_relay: &str,
    pubkey: &str,
) -> Option<String> {
    let raw = std::fs::read_to_string(home_dir.join("relay.json")).ok()?;
    let local: LocalRelayJsonPreview = serde_json::from_str(&raw).ok()?;
    let port = local.listen_addr.port();
    if port == 0 {
        return None;
    }

    let local_ft = local
        .fleet_token
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let cfg_ft = extract_relay_query_ft(configured_relay);

    let pubkey_trimmed = pubkey.trim();
    let pubkey_in_allowlist = local
        .allowed_pubkeys
        .iter()
        .any(|k| k.trim() == pubkey_trimmed);
    let pubkey_allowed = local.allowed_pubkeys.is_empty() || pubkey_in_allowlist;

    let authorized = match (local_ft, cfg_ft.as_deref()) {
        (Some(lft), Some(cft)) => {
            if lft != cft {
                return None;
            }
            true
        }
        (Some(_), None) => pubkey_allowed,
        (None, Some(_)) => false,
        (None, None) => pubkey_allowed,
    };

    if !authorized {
        return None;
    }

    Some(match local_ft {
        Some(ft) => format!("ws://127.0.0.1:{port}?ft={ft}"),
        None => format!("ws://127.0.0.1:{port}"),
    })
}

pub(crate) async fn outbound_relay_loop(runtime: Arc<DaemonRuntime>, relay_base: String) {
    const CONTROL_PING_INTERVAL: Duration = Duration::from_secs(20);
    const CONTROL_DEADLINE: Duration = Duration::from_secs(65);

    let display_relay = redact_relay_url(&relay_base);
    let pubkey = runtime.keypair.public_key_b64.clone();
    let priv_bytes = match runtime.keypair.private_bytes() {
        Ok(b) => zeroize::Zeroizing::new(b),
        Err(e) => {
            warn!(relay = %display_relay, error = %e, "Invalid daemon host private key; cannot register with Relay");
            return;
        }
    };
    let ctrl_path = format!("/v1/daemon/control?pubkey={pubkey}");

    let mut backoff = Duration::from_secs(2);
    loop {
        let primary_attempt: Result<(Arc<RelayConnector>, _, String), String> =
            match RelayConnector::connect(&relay_base).await {
                Ok(connector) => {
                    let connector = Arc::new(connector);
                    match connector
                        .open_ws_with_limit(&ctrl_path, MAX_RELAY_CONTROL_WS_FRAME_BYTES)
                        .await
                    {
                        Ok(ws) => Ok((connector, ws, display_relay.clone())),
                        Err(e) => Err(e.to_string()),
                    }
                }
                Err(e) => Err(e.to_string()),
            };

        let resolved = match primary_attempt {
            Ok(ok) => Ok(ok),
            Err(primary_err) => {
                if let Some(local_fallback) =
                    resolve_local_relay_fallback(&runtime.home_dir, &relay_base, &pubkey)
                    && let Ok(fb_conn) = RelayConnector::connect(&local_fallback).await
                {
                    let fb_conn = Arc::new(fb_conn);
                    if let Ok(fb_ws) = fb_conn
                        .open_ws_with_limit(&ctrl_path, MAX_RELAY_CONTROL_WS_FRAME_BYTES)
                        .await
                    {
                        let fb_display = redact_relay_url(&local_fallback);
                        info!(
                            configured = %display_relay,
                            fallback = %fb_display,
                            "Primary Relay unreachable; connected to host-local Relay loopback fallback"
                        );
                        Ok((fb_conn, fb_ws, fb_display))
                    } else {
                        Err(primary_err)
                    }
                } else {
                    Err(primary_err)
                }
            }
        };

        match resolved {
            Ok((connector, ws, active_display)) => {
                let (mut sink, mut stream) = ws.split();
                match complete_relay_control_pop(&mut sink, &mut stream, &priv_bytes).await {
                    Ok(mut control_chan) => {
                        let connected_at = tokio::time::Instant::now();
                        runtime
                            .relay_connected
                            .store(true, std::sync::atomic::Ordering::Relaxed);
                        info!(
                            relay = %active_display,
                            "Authenticated (PoP) and connected outbound to Orbit Relay"
                        );
                        let mut ping_interval = tokio::time::interval(CONTROL_PING_INTERVAL);
                        ping_interval
                            .set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                        ping_interval.tick().await;
                        let mut last_seen = tokio::time::Instant::now();

                        loop {
                            tokio::select! {
                                _ = ping_interval.tick() => {
                                    if last_seen.elapsed() > CONTROL_DEADLINE {
                                        warn!(relay = %active_display, "Relay control heartbeat timed out, reconnecting...");
                                        break;
                                    }
                                    if sink.send(TungMsg::Ping(b"hb".to_vec().into())).await.is_err() {
                                        break;
                                    }
                                }
                                maybe_msg = stream.next() => {
                                    match maybe_msg {
                                        Some(Ok(TungMsg::Binary(ct))) => {
                                            last_seen = tokio::time::Instant::now();
                                            let Ok(plain) = control_chan.open_record(&ct) else {
                                                warn!(
                                                    relay = %active_display,
                                                    bytes = ct.len(),
                                                    "Failed to decrypt Relay control frame; reconnecting"
                                                );
                                                break;
                                            };
                                            if let Ok(v) =
                                                serde_json::from_slice::<serde_json::Value>(&plain)
                                                && v.get("op").and_then(|x| x.as_str())
                                                    == Some("open_tunnel")
                                                && let Some(tid) =
                                                    v.get("tunnel_id").and_then(|x| x.as_str())
                                                && let Some(secret_b64) =
                                                    v.get("attach_secret").and_then(|x| x.as_str())
                                                && let Ok(attach_secret) =
                                                    orbit_crypto::decode_key_32(secret_b64)
                                            {
                                                let rt_tun = runtime.clone();
                                                let conn_tun = Arc::clone(&connector);
                                                let tid_owned = tid.to_string();
                                                let secret_owned =
                                                    zeroize::Zeroizing::new(attach_secret);
                                                tokio::spawn(async move {
                                                    let _ = serve_e2ee_relay_tunnel(
                                                        rt_tun,
                                                        &conn_tun,
                                                        &tid_owned,
                                                        secret_owned,
                                                    )
                                                    .await;
                                                });
                                            }
                                        }
                                        Some(Ok(TungMsg::Ping(p))) => {
                                            last_seen = tokio::time::Instant::now();
                                            if sink.send(TungMsg::Pong(p)).await.is_err() {
                                                break;
                                            }
                                        }
                                        Some(Ok(TungMsg::Close(_))) | Some(Err(_)) | None => break,
                                        Some(Ok(TungMsg::Pong(_))) => {
                                            last_seen = tokio::time::Instant::now();
                                        }
                                        Some(Ok(other)) => {
                                            last_seen = tokio::time::Instant::now();
                                            let (kind, bytes) = describe_tung_frame(&other);
                                            warn!(
                                                relay = %active_display,
                                                frame_kind = kind,
                                                bytes,
                                                "Ignored unexpected unencrypted Relay control frame"
                                            );
                                        }
                                    }
                                }
                            }
                        }
                        runtime
                            .relay_connected
                            .store(false, std::sync::atomic::Ordering::Relaxed);
                        if connected_at.elapsed() >= Duration::from_secs(10) {
                            backoff = Duration::from_secs(2);
                        } else {
                            backoff = (backoff * 2).min(Duration::from_secs(60));
                        }
                        warn!(
                            relay = %active_display,
                            retry_secs = backoff.as_secs(),
                            "Disconnected from Relay, reconnecting..."
                        );
                    }
                    Err(e) => {
                        warn!(
                            relay = %active_display,
                            error = %e,
                            retry_secs = backoff.as_secs(),
                            "Relay control Proof-of-Possession handshake failed, retrying..."
                        );
                        tokio::time::sleep(backoff).await;
                        backoff = (backoff * 2).min(Duration::from_secs(60));
                        continue;
                    }
                }
            }
            Err(detail) => {
                if detail.contains("403") {
                    backoff = backoff.max(Duration::from_secs(10));
                    warn!(
                        relay = %display_relay,
                        pubkey = %pubkey,
                        retry_secs = backoff.as_secs(),
                        "Relay rejected host daemon public key (HTTP 403 Forbidden); authorize it with `orbit relay allow {pubkey}`"
                    );
                } else {
                    warn!(
                        relay = %display_relay,
                        error = %detail,
                        retry_secs = backoff.as_secs(),
                        "Relay connection failed, retrying..."
                    );
                }
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(60));
                continue;
            }
        }
        tokio::time::sleep(backoff).await;
    }
}

/// Bounded deadline for a Relay E2EE client to prove fresh session key possession by sending
/// its first authenticated encrypted `WireMessage` after receiving Noise `msg2`.
const E2EE_FIRST_RECORD_TIMEOUT: Duration = Duration::from_secs(10);

async fn close_tung_sink_bounded<S, E>(sink: &mut S, frame: Option<TungCloseFrame>)
where
    S: futures_util::Sink<TungMsg, Error = E> + Unpin,
{
    let _ = tokio::time::timeout(Duration::from_secs(2), async {
        let _ = sink.send(TungMsg::Close(frame)).await;
        let _ = sink.close().await;
    })
    .await;
}

/// Wait for the client's first encrypted `WireMessage` under a strict bounded deadline BEFORE
/// subscribing to daemon broadcasts or spawning session tasks. This blocks untrusted relays from
/// holding half-open sessions or receiving broadcasts by replaying a captured Noise `msg1`.
pub(crate) async fn receive_first_e2ee_wire_message<Si, St, E>(
    chan: &mut SecureChannel,
    sink: &mut Si,
    stream: &mut St,
    timeout: Duration,
) -> anyhow::Result<WireMessage>
where
    Si: futures_util::Sink<TungMsg, Error = E> + Unpin,
    St: futures_util::Stream<Item = Result<TungMsg, E>> + Unpin,
    E: Into<anyhow::Error>,
{
    let first_wire = tokio::time::timeout(timeout, async {
        while let Some(item) = stream.next().await {
            match item.map_err(Into::into)? {
                TungMsg::Binary(ct) => {
                    let plain = chan
                        .open_record(&ct)
                        .map_err(|_| anyhow::anyhow!("invalid first E2EE transport ciphertext"))?;
                    let wire = WireMessage::decode_e2ee(&plain).map_err(|err| {
                        anyhow::anyhow!(
                            "failed to decode first E2EE wire message: {}",
                            format_concise_wire_decode_error(&err)
                        )
                    })?;
                    return Ok::<_, anyhow::Error>(wire);
                }
                TungMsg::Ping(p) => {
                    sink.send(TungMsg::Pong(p)).await.map_err(Into::into)?;
                }
                TungMsg::Pong(_) => {}
                TungMsg::Close(frame) => {
                    let code = frame.as_ref().map(|f| u16::from(f.code));
                    anyhow::bail!(
                        "tunnel closed before first authenticated E2EE frame (code={code:?})"
                    );
                }
                other => {
                    let (kind, bytes) = describe_tung_frame(&other);
                    anyhow::bail!(
                        "unexpected frame waiting for first E2EE record (kind={kind}, bytes={bytes})"
                    );
                }
            }
        }
        anyhow::bail!("tunnel closed before first authenticated E2EE frame")
    })
    .await;

    match first_wire {
        Ok(Ok(wire)) => Ok(wire),
        Ok(Err(err)) => {
            close_tung_sink_bounded(
                sink,
                Some(TungCloseFrame {
                    code: TungCloseCode::Policy,
                    reason: "unauthorized".into(),
                }),
            )
            .await;
            Err(err)
        }
        Err(_) => {
            close_tung_sink_bounded(
                sink,
                Some(TungCloseFrame {
                    code: TungCloseCode::Policy,
                    reason: "handshake timeout".into(),
                }),
            )
            .await;
            anyhow::bail!("timed out waiting for first authenticated E2EE frame")
        }
    }
}

pub(crate) async fn serve_e2ee_relay_tunnel(
    runtime: Arc<DaemonRuntime>,
    connector: &Arc<RelayConnector>,
    tunnel_id: &str,
    attach_secret: zeroize::Zeroizing<[u8; 32]>,
) -> anyhow::Result<()> {
    let pubkey = &runtime.keypair.public_key_b64;
    let priv_bytes = runtime.keypair.private_bytes()?;
    let tun_path = format!("/v1/daemon/tunnel?tunnel_id={tunnel_id}&pubkey={pubkey}");

    let ws = connector.open_ws(&tun_path).await?;
    let (mut sink, mut stream) = ws.split();

    // Authenticate /v1/daemon/tunnel: receive 16-byte attach_nonce from Relay and reply with
    // HMAC-SHA256(attach_secret, attach_nonce || tunnel_id) before bridging client ciphertext.
    let attach_nonce: [u8; orbit_crypto::TUNNEL_ATTACH_NONCE_LEN] =
        tokio::time::timeout(Duration::from_secs(10), async {
            while let Some(item) = stream.next().await {
                match item? {
                    TungMsg::Binary(b) => {
                        let arr: [u8; orbit_crypto::TUNNEL_ATTACH_NONCE_LEN] =
                            b.as_ref().try_into().map_err(|_| {
                                anyhow::anyhow!(
                                    "invalid relay tunnel attach nonce length (bytes={})",
                                    b.len()
                                )
                            })?;
                        return Ok::<_, anyhow::Error>(arr);
                    }
                    TungMsg::Ping(p) => {
                        sink.send(TungMsg::Pong(p)).await?;
                    }
                    TungMsg::Pong(_) => {}
                    TungMsg::Close(frame) => {
                        let code = frame.as_ref().map(|f| u16::from(f.code));
                        anyhow::bail!("relay closed tunnel before attach nonce (code={code:?})");
                    }
                    other => {
                        let (kind, bytes) = describe_tung_frame(&other);
                        anyhow::bail!(
                            "unexpected frame waiting for tunnel attach nonce (kind={kind}, bytes={bytes})"
                        );
                    }
                }
            }
            anyhow::bail!("tunnel closed before attach nonce")
        })
        .await
        .map_err(|_| anyhow::anyhow!("timed out waiting for tunnel attach nonce"))??;

    let attach_mac =
        orbit_crypto::compute_tunnel_attach_mac(&attach_secret, &attach_nonce, tunnel_id);
    tokio::time::timeout(
        Duration::from_secs(10),
        sink.send(TungMsg::Binary(attach_mac.to_vec().into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending tunnel attach MAC"))??;

    serve_e2ee_ws_transport(runtime, sink, stream, priv_bytes, tunnel_id, None).await
}

pub(crate) async fn serve_e2ee_ws_transport<Si, St, E>(
    runtime: Arc<DaemonRuntime>,
    mut sink: Si,
    mut stream: St,
    priv_bytes: [u8; 32],
    stream_label: &str,
    handshake_permit: Option<tokio::sync::OwnedSemaphorePermit>,
) -> anyhow::Result<()>
where
    Si: futures_util::Sink<TungMsg, Error = E> + Unpin + Send + 'static,
    St: futures_util::Stream<Item = Result<TungMsg, E>> + Unpin + Send + 'static,
    E: Into<anyhow::Error> + Send + 'static,
{
    // Fail closed before accepting client Noise handshake if persisted pairing-secret is unavailable.
    if runtime.active_pairing_secret().is_none() {
        warn!(
            stream = %stream_label,
            "Rejected E2EE stream: persisted pairing-secret is missing or malformed (fail-closed)"
        );
        close_tung_sink_bounded(
            &mut sink,
            Some(TungCloseFrame {
                code: TungCloseCode::Policy,
                reason: "unauthorized".into(),
            }),
        )
        .await;
        anyhow::bail!("persisted pairing-secret missing or malformed");
    }

    // Receive Noise NKpsk0 Message 1 from Client
    let msg1 = tokio::time::timeout(Duration::from_secs(10), async {
        while let Some(item) = stream.next().await {
            match item.map_err(Into::into)? {
                TungMsg::Binary(b) => return Ok::<_, anyhow::Error>(b),
                TungMsg::Ping(p) => {
                    sink.send(TungMsg::Pong(p)).await.map_err(Into::into)?;
                }
                TungMsg::Pong(_) => {}
                TungMsg::Close(frame) => {
                    let code = frame.as_ref().map(|f| u16::from(f.code));
                    anyhow::bail!("tunnel closed before Noise msg1 (code={code:?})");
                }
                other => {
                    let (kind, bytes) = describe_tung_frame(&other);
                    anyhow::bail!(
                        "unexpected frame waiting for Noise msg1 (kind={kind}, bytes={bytes})"
                    );
                }
            }
        }
        anyhow::bail!("tunnel closed before Noise msg1")
    })
    .await
    .map_err(|_| anyhow::anyhow!("timed out waiting for Noise msg1"))??;

    // Re-read the active persisted pairing secret right before authenticating msg1 so rotations
    // take effect immediately with zero race window.
    let Some(expected_secret) = runtime.active_pairing_secret() else {
        warn!(
            stream = %stream_label,
            "Rejected E2EE stream: persisted pairing-secret is missing or malformed (fail-closed)"
        );
        close_tung_sink_bounded(
            &mut sink,
            Some(TungCloseFrame {
                code: TungCloseCode::Policy,
                reason: "unauthorized".into(),
            }),
        )
        .await;
        anyhow::bail!("persisted pairing-secret missing or malformed");
    };

    let (chan, msg2, session_auth) =
        match DaemonHandshake::accept(&priv_bytes, &expected_secret, &msg1) {
            Ok((chan, msg2)) => (
                chan,
                msg2,
                SessionAuth::Master {
                    secret: expected_secret,
                },
            ),
            Err(master_err) => {
                let now = chrono::Utc::now();
                let store_tok = Arc::clone(&runtime.store);
                let active_tokens = tokio::task::spawn_blocking(move || {
                    store_tok.list_active_mesh_tokens(now).unwrap_or_default()
                })
                .await
                .unwrap_or_default();
                let mut accepted_token: Option<(
                    orbit_crypto::SecureChannel,
                    Vec<u8>,
                    SessionAuth,
                )> = None;
                for tok in active_tokens.into_iter().take(MAX_ACTIVE_MESH_TOKENS) {
                    if let Some(scope) =
                        MeshScope::new(tok.mesh_id.clone(), tok.allowed_host_ids.clone())
                        && let Ok((chan, msg2)) =
                            DaemonHandshake::accept(&priv_bytes, &tok.secret, &msg1)
                    {
                        let store_touch = Arc::clone(&runtime.store);
                        let tid_touch = tok.token_id.clone();
                        let _ = tokio::task::spawn_blocking(move || {
                            let _ = store_touch.touch_mesh_token_last_used(&tid_touch, now);
                        })
                        .await;
                        accepted_token = Some((
                            chan,
                            msg2,
                            SessionAuth::MeshToken {
                                token_id: tok.token_id,
                                secret: tok.secret,
                                scope,
                                expires_at: tok.expires_at,
                            },
                        ));
                        break;
                    }
                }
                if let Some(found) = accepted_token {
                    found
                } else {
                    warn!(
                        stream = %stream_label,
                        error = %master_err,
                        "Rejected unauthorized E2EE client handshake"
                    );
                    close_tung_sink_bounded(
                        &mut sink,
                        Some(TungCloseFrame {
                            code: TungCloseCode::Policy,
                            reason: "unauthorized".into(),
                        }),
                    )
                    .await;
                    return Err(master_err.into());
                }
            }
        };

    tokio::time::timeout(
        Duration::from_secs(10),
        sink.send(TungMsg::Binary(msg2.into())),
    )
    .await
    .map_err(|_| anyhow::anyhow!("timed out sending Noise msg2"))
    .map_err(|e| anyhow::anyhow!(e))?
    .map_err(Into::into)?;

    // Require client key confirmation (first valid encrypted WireMessage) under a bounded timeout
    // BEFORE subscribing to daemon broadcasts or spawning full session tasks.
    let mut chan = chan;
    let initial_wire = tokio::select! {
        biased;
        () = wait_for_session_revocation(Arc::clone(&runtime), session_auth.clone()) => {
            warn!(
                stream = %stream_label,
                "Closing E2EE stream before first frame: pairing_secret rotated or revoked"
            );
            close_tung_sink_bounded(
                &mut sink,
                Some(TungCloseFrame {
                    code: TungCloseCode::Policy,
                    reason: "unauthorized".into(),
                }),
            )
            .await;
            anyhow::bail!("pairing_secret rotated before first E2EE frame");
        }
        res = receive_first_e2ee_wire_message(
            &mut chan,
            &mut sink,
            &mut stream,
            E2EE_FIRST_RECORD_TIMEOUT,
        ) => {
            match res {
                Ok(wire) => wire,
                Err(err) => {
                    warn!(
                        stream = %stream_label,
                        error = %err,
                        "Rejected E2EE stream before session start"
                    );
                    return Err(err);
                }
            }
        }
    };
    drop(handshake_permit);

    let (mut chan_writer, mut chan_reader) = chan.split();
    let (in_tx, in_rx) = mpsc::channel::<SessionFrame>(256);
    let (out_tx, mut out_rx) = mpsc::channel::<SessionFrame>(256);
    let (media_fast_tx, mut media_fast_rx) = mpsc::channel::<MediaOutboundFrame>(64);
    let (media_bulk_tx, mut media_bulk_rx) = mpsc::channel::<MediaOutboundFrame>(64);
    let media_streams = Arc::new(MediaStreamRegistry::default());
    let media_channels = SessionMediaChannels {
        fast_tx: media_fast_tx,
        bulk_tx: media_bulk_tx,
        streams: Arc::clone(&media_streams),
    };

    let writer_streams = Arc::clone(&media_streams);
    let writer_task = tokio::spawn(async move {
        let mut fast_closed = false;
        let mut bulk_closed = false;
        loop {
            let plain = tokio::select! {
                biased;
                maybe_ctrl = out_rx.recv() => {
                    let Some(frame) = maybe_ctrl else { break; };
                    match frame {
                        SessionFrame::Wire { msg, zstd } => match encode_wire_frame_e2ee(msg, zstd).await {
                            Some(frame) => frame,
                            None => continue,
                        },
                        SessionFrame::SharedTimelineLive { shared, zstd } => {
                            let est = crate::server::session::estimate_timeline_payload_bytes(
                                &shared.payload,
                            );
                            match shared
                                .encode_e2ee_with(zstd, est, |ev| WireMessage::TimelineLive {
                                    event: Box::new(ev),
                                })
                                .await
                            {
                                Some(frame) => frame,
                                None => continue,
                            }
                        }
                        SessionFrame::SharedSubagentTimelineLive { shared, zstd } => {
                            let est = crate::server::session::estimate_timeline_payload_bytes(
                                &shared.payload,
                            );
                            match shared
                                .encode_e2ee_with(zstd, est, |ev| {
                                    WireMessage::ProviderSubagentTimelineLive {
                                        event: Box::new(ev),
                                    }
                                })
                                .await
                            {
                                Some(frame) => frame,
                                None => continue,
                            }
                        }
                        SessionFrame::Terminal(t) => {
                            let enc = t.encode();
                            let mut p = Vec::with_capacity(1 + enc.len());
                            p.push(E2EE_FRAME_TERMINAL);
                            p.extend_from_slice(&enc);
                            p
                        }
                        SessionFrame::Media(m) => {
                            let enc = m.encode();
                            let mut p = Vec::with_capacity(1 + enc.len());
                            p.push(E2EE_FRAME_MEDIA);
                            p.extend_from_slice(&enc);
                            p
                        }
                    }
                }
                maybe_fast = media_fast_rx.recv(), if !fast_closed => {
                    let Some(m) = maybe_fast else {
                        fast_closed = true;
                        continue;
                    };
                    if writer_streams.is_cancelled(m.stream_id) {
                        continue;
                    }
                    let enc = m.frame.encode();
                    let mut p = Vec::with_capacity(1 + enc.len());
                    p.push(E2EE_FRAME_MEDIA);
                    p.extend_from_slice(&enc);
                    p
                }
                maybe_bulk = media_bulk_rx.recv(), if !bulk_closed => {
                    let Some(m) = maybe_bulk else {
                        bulk_closed = true;
                        continue;
                    };
                    if writer_streams.is_cancelled(m.stream_id) {
                        continue;
                    }
                    let enc = m.frame.encode();
                    let mut p = Vec::with_capacity(1 + enc.len());
                    p.push(E2EE_FRAME_MEDIA);
                    p.extend_from_slice(&enc);
                    p
                }
            };
            let Ok(ct) = chan_writer.seal_record(&plain) else {
                break;
            };
            if sink.send(TungMsg::Binary(ct.into())).await.is_err() {
                break;
            }
        }
        let _ = tokio::time::timeout(Duration::from_millis(250), sink.close()).await;
    });

    let err_out_tx = out_tx.clone();
    let reader_task = tokio::spawn(async move {
        while let Some(Ok(m)) = stream.next().await {
            match m {
                TungMsg::Binary(ct) => {
                    let Ok(plain) = chan_reader.open_record(&ct) else {
                        break;
                    };
                    if plain.is_empty() {
                        continue;
                    }
                    match plain[0] {
                        E2EE_FRAME_WIRE | E2EE_FRAME_WIRE_JSON => {
                            match WireMessage::decode_e2ee(&plain) {
                                Ok(wire) => {
                                    if in_tx
                                        .send(SessionFrame::Wire {
                                            msg: wire,
                                            // Only Hello negotiates encrypted output compression.
                                            zstd: false,
                                        })
                                        .await
                                        .is_err()
                                    {
                                        break;
                                    }
                                }
                                Err(err) => {
                                    let summary = format_concise_wire_decode_error(&err);
                                    let request_id = if plain[0] == E2EE_FRAME_WIRE_JSON {
                                        std::str::from_utf8(&plain[1..])
                                            .ok()
                                            .and_then(extract_request_id_from_malformed_json)
                                    } else {
                                        extract_request_id_from_malformed_zstd(&plain[1..])
                                    };
                                    tracing::warn!(
                                        error = %summary,
                                        request_id = ?request_id,
                                        bytes = plain.len(),
                                        "failed to decode E2EE wire message"
                                    );
                                    let _ = err_out_tx
                                        .send(SessionFrame::Wire {
                                            msg: WireMessage::RpcError {
                                                request_id,
                                                code: "invalid_wire_message".to_string(),
                                                message: format!(
                                                    "Failed to decode wire message: {summary}"
                                                ),
                                            },
                                            zstd: false,
                                        })
                                        .await;
                                }
                            }
                        }
                        E2EE_FRAME_TERMINAL => {
                            if let Ok(term) = TerminalBinaryFrame::decode(&plain[1..])
                                && in_tx.send(SessionFrame::Terminal(term)).await.is_err()
                            {
                                break;
                            }
                        }
                        _ => {}
                    }
                }
                TungMsg::Close(_) => break,
                _ => {}
            }
        }
    });

    let exit_reason = run_supervised_client_session_with_media(
        runtime,
        in_rx,
        out_tx,
        Some(media_channels),
        session_auth,
        Some(initial_wire),
    )
    .await;
    reader_task.abort();
    match exit_reason {
        SessionExitReason::Revoked => {
            // Immediately abort writer_task to discard all queued outbound PTY/wire frames
            // and drop the tunnel without draining stale buffers.
            writer_task.abort();
        }
        SessionExitReason::Normal => {
            let writer_abort = writer_task.abort_handle();
            if tokio::time::timeout(Duration::from_millis(300), writer_task)
                .await
                .is_err()
            {
                writer_abort.abort();
            }
        }
    }
    Ok(())
}

pub(crate) static DIRECT_E2EE_HANDSHAKE_SEM: std::sync::LazyLock<Arc<tokio::sync::Semaphore>> =
    std::sync::LazyLock::new(|| Arc::new(tokio::sync::Semaphore::new(32)));

pub(crate) fn axum_msg_to_tung(msg: AxumWsMsg) -> TungMsg {
    match msg {
        AxumWsMsg::Text(t) => TungMsg::Text(t.as_str().into()),
        AxumWsMsg::Binary(b) => TungMsg::Binary(b),
        AxumWsMsg::Ping(p) => TungMsg::Ping(p),
        AxumWsMsg::Pong(p) => TungMsg::Pong(p),
        AxumWsMsg::Close(c) => TungMsg::Close(c.map(|f| TungCloseFrame {
            code: f.code.into(),
            reason: f.reason.as_str().into(),
        })),
    }
}

pub(crate) fn tung_msg_to_axum(msg: TungMsg) -> AxumWsMsg {
    match msg {
        TungMsg::Text(t) => AxumWsMsg::Text(t.as_str().into()),
        TungMsg::Binary(b) => AxumWsMsg::Binary(b),
        TungMsg::Ping(p) => AxumWsMsg::Ping(p),
        TungMsg::Pong(p) => AxumWsMsg::Pong(p),
        TungMsg::Close(c) => AxumWsMsg::Close(c.map(|f| axum::extract::ws::CloseFrame {
            code: u16::from(f.code),
            reason: f.reason.as_str().into(),
        })),
        TungMsg::Frame(_) => AxumWsMsg::Binary(Default::default()),
    }
}
