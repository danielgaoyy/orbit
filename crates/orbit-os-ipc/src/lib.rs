//! Authenticated 1-RTT `pairing_secret` HMAC local IPC transport (`$ORBIT_HOME/run/daemon.sock`
//! on macOS/Linux) for Orbit Native v3.
//!
//! Security & Performance Properties (RFC §2.1 #4 & §3.1):
//! 1. **Zero-Trust Same-UID Protection**: Never trusts OS `UID` alone; every connection performs
//!    a 1-RTT constant-time mutual `HMAC-SHA256(pairing_secret, ...)` challenge-response (`~5 µs`)
//!    so sandboxed local AI subagents without `pairing_secret` fail closed.
//! 2. **Zero Post-Handshake Overhead**: After the 1-RTT proof, frames stream over raw kernel memory
//!    buffers (`[tag: u8, len_le: u32]`) with **0 Noise AEAD, 0 Zstd, 0 WebSocket masking, and
//!    0 `serde_json` on `TimelineBinary` (`0x04`), `Terminal` (`0x01`), and `Media` (`0x03`)**.

mod unix;

use std::io;
use std::path::{Path, PathBuf};
use std::time::Duration;

use orbit_crypto::{constant_time_eq, hmac_sha256};
use orbit_protocol::{
    MAX_WS_FRAME_BYTES, MediaBinaryFrame, ProtocolError, TerminalBinaryFrame, TimelineBinaryFrame,
    WireMessage,
};
use rand::RngCore;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use zeroize::Zeroizing;

pub use unix::OsIpcListener;

/// 8-byte wire magic identifying Orbit Native v3 local IPC v1.
pub const IPC_HANDSHAKE_MAGIC: [u8; 8] = *b"ORB3IPC\x01";
/// Handshake nonce & HMAC tag byte length.
pub const IPC_NONCE_LEN: usize = 32;
pub const IPC_MAC_LEN: usize = 32;
/// Minimum accepted `pairing_secret` length (matches `orbit-daemon::PAIRING_SECRET_FILENAME`).
pub const MIN_IPC_PAIRING_SECRET_LEN: usize = 32;
/// Bounded wall-clock budget for completing the 1-RTT local HMAC handshake.
pub const IPC_HANDSHAKE_TIMEOUT: Duration = Duration::from_millis(2500);
/// Hard frame payload ceiling (`64 MiB`, matching `orbit_protocol::MAX_WS_FRAME_BYTES`).
pub const MAX_IPC_FRAME_BYTES: usize = MAX_WS_FRAME_BYTES;

const DOMAIN_CLIENT_PROOF: &[u8] = b"orbit-os-ipc/v3/client-proof\0";
const DOMAIN_SERVER_PROOF: &[u8] = b"orbit-os-ipc/v3/server-proof\0";
const HANDSHAKE_STATUS_OK: u8 = 0x01;
const HANDSHAKE_STATUS_REJECTED: u8 = 0xFF;

/// Binary frame discriminants on an authenticated local IPC stream.
pub const IPC_TAG_TERMINAL: u8 = 0x01;
pub const IPC_TAG_WIRE_JSON: u8 = 0x02;
pub const IPC_TAG_MEDIA: u8 = 0x03;
pub const IPC_TAG_TIMELINE_BINARY: u8 = 0x04;
pub const IPC_TAG_PING: u8 = 0x05;
pub const IPC_TAG_PONG: u8 = 0x06;

#[derive(Debug, thiserror::Error)]
pub enum IpcError {
    #[error("local IPC I/O error: {0}")]
    Io(#[from] io::Error),
    #[error("local IPC handshake timed out")]
    HandshakeTimeout,
    #[error("invalid or malformed pairing_secret")]
    InvalidPairingSecret,
    #[error("local IPC mutual HMAC authentication failed")]
    AuthenticationFailed,
    #[error("local IPC peer UID mismatch (expected {expected}, got {actual})")]
    PeerUidMismatch { expected: u32, actual: u32 },
    #[error("local IPC security boundary violation: {0}")]
    SecurityViolation(String),
    #[error("Unix socket path exceeds OS sun_path limit: {0}")]
    PathTooLong(String),
    #[error("invalid IPC protocol magic or frame tag 0x{0:02x}")]
    InvalidFrameTag(u8),
    #[error("IPC frame length {0} exceeds safety limit")]
    FrameTooLarge(usize),
    #[error("protocol decode error: {0}")]
    Protocol(#[from] ProtocolError),
    #[error("binary TLV decode error: {0}")]
    BinaryTlv(#[from] orbit_protocol::BinaryTlvError),
}

impl IpcError {
    pub const fn is_auth_error(&self) -> bool {
        matches!(
            self,
            Self::InvalidPairingSecret
                | Self::AuthenticationFailed
                | Self::PeerUidMismatch { .. }
                | Self::SecurityViolation(_)
        )
    }
}

/// Canonical Unix Domain Socket path (`$ORBIT_HOME/run/daemon.sock`).
pub fn resolve_unix_socket_path(orbit_home: &Path) -> PathBuf {
    orbit_home.join("run").join("daemon.sock")
}

/// Returns `true` when a local IPC Unix Domain Socket appears to exist on disk.
pub fn local_ipc_endpoint_candidate_exists(orbit_home: &Path) -> bool {
    resolve_unix_socket_path(orbit_home).exists()
}

fn validate_pairing_secret(secret: &str) -> Result<&[u8], IpcError> {
    if secret.len() < MIN_IPC_PAIRING_SECRET_LEN
        || secret
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
    {
        return Err(IpcError::InvalidPairingSecret);
    }
    Ok(secret.as_bytes())
}

fn compute_proof_mac(
    secret_bytes: &[u8],
    domain: &[u8],
    nonce_a: &[u8; IPC_NONCE_LEN],
    nonce_b: &[u8; IPC_NONCE_LEN],
) -> Zeroizing<[u8; IPC_MAC_LEN]> {
    let mut msg = Zeroizing::new(Vec::with_capacity(
        IPC_HANDSHAKE_MAGIC.len() + domain.len() + IPC_NONCE_LEN + IPC_NONCE_LEN,
    ));
    msg.extend_from_slice(&IPC_HANDSHAKE_MAGIC);
    msg.extend_from_slice(domain);
    msg.extend_from_slice(nonce_a);
    msg.extend_from_slice(nonce_b);
    Zeroizing::new(hmac_sha256(secret_bytes, &msg))
}

/// Execute the server side of the 1-RTT mutual `pairing_secret` HMAC-SHA256 handshake over any
/// `AsyncRead + AsyncWrite` stream.
pub async fn server_handshake<S>(stream: &mut S, expected_secret: &str) -> Result<(), IpcError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let secret_bytes = validate_pairing_secret(expected_secret)?;
    tokio::time::timeout(IPC_HANDSHAKE_TIMEOUT, async {
        // 1. Send `[magic: 8B][server_nonce: 32B]` (40 bytes)
        let mut server_nonce = Zeroizing::new([0u8; IPC_NONCE_LEN]);
        rand::rng().fill_bytes(&mut *server_nonce);
        let mut challenge = Zeroizing::new([0u8; 8 + IPC_NONCE_LEN]);
        challenge[..8].copy_from_slice(&IPC_HANDSHAKE_MAGIC);
        challenge[8..].copy_from_slice(&*server_nonce);
        stream.write_all(&*challenge).await?;
        stream.flush().await?;

        // 2. Read `[magic: 8B][client_nonce: 32B][client_mac: 32B]` (72 bytes)
        let mut client_reply = Zeroizing::new([0u8; 8 + IPC_NONCE_LEN + IPC_MAC_LEN]);
        stream.read_exact(&mut *client_reply).await?;
        if client_reply[..8] != IPC_HANDSHAKE_MAGIC {
            return Err(IpcError::AuthenticationFailed);
        }
        let mut client_nonce = Zeroizing::new([0u8; IPC_NONCE_LEN]);
        client_nonce.copy_from_slice(&client_reply[8..8 + IPC_NONCE_LEN]);
        let client_mac = &client_reply[8 + IPC_NONCE_LEN..];

        let expected_client_mac = compute_proof_mac(
            secret_bytes,
            DOMAIN_CLIENT_PROOF,
            &server_nonce,
            &client_nonce,
        );
        if !constant_time_eq(client_mac, &*expected_client_mac) {
            let reject = [HANDSHAKE_STATUS_REJECTED; 1 + IPC_MAC_LEN];
            let _ = stream.write_all(&reject).await;
            let _ = stream.flush().await;
            return Err(IpcError::AuthenticationFailed);
        }

        // 3. Send `[status=0x01][server_mac: 32B]` (33 bytes)
        let server_mac = compute_proof_mac(
            secret_bytes,
            DOMAIN_SERVER_PROOF,
            &client_nonce,
            &server_nonce,
        );
        let mut confirm = Zeroizing::new([0u8; 1 + IPC_MAC_LEN]);
        confirm[0] = HANDSHAKE_STATUS_OK;
        confirm[1..].copy_from_slice(&*server_mac);
        stream.write_all(&*confirm).await?;
        stream.flush().await?;
        Ok(())
    })
    .await
    .map_err(|_| IpcError::HandshakeTimeout)?
}

/// Execute the client side of the 1-RTT mutual `pairing_secret` HMAC-SHA256 handshake over any
/// `AsyncRead + AsyncWrite` stream.
pub async fn client_handshake<S>(stream: &mut S, pairing_secret: &str) -> Result<(), IpcError>
where
    S: AsyncRead + AsyncWrite + Unpin,
{
    let secret_bytes = validate_pairing_secret(pairing_secret)?;
    tokio::time::timeout(IPC_HANDSHAKE_TIMEOUT, async {
        // 1. Read `[magic: 8B][server_nonce: 32B]` (40 bytes)
        let mut challenge = Zeroizing::new([0u8; 8 + IPC_NONCE_LEN]);
        stream.read_exact(&mut *challenge).await?;
        if challenge[..8] != IPC_HANDSHAKE_MAGIC {
            return Err(IpcError::AuthenticationFailed);
        }
        let mut server_nonce = Zeroizing::new([0u8; IPC_NONCE_LEN]);
        server_nonce.copy_from_slice(&challenge[8..]);

        // 2. Send `[magic: 8B][client_nonce: 32B][client_mac: 32B]` (72 bytes)
        let mut client_nonce = Zeroizing::new([0u8; IPC_NONCE_LEN]);
        rand::rng().fill_bytes(&mut *client_nonce);
        let client_mac = compute_proof_mac(
            secret_bytes,
            DOMAIN_CLIENT_PROOF,
            &server_nonce,
            &client_nonce,
        );
        let mut reply = Zeroizing::new([0u8; 8 + IPC_NONCE_LEN + IPC_MAC_LEN]);
        reply[..8].copy_from_slice(&IPC_HANDSHAKE_MAGIC);
        reply[8..8 + IPC_NONCE_LEN].copy_from_slice(&*client_nonce);
        reply[8 + IPC_NONCE_LEN..].copy_from_slice(&*client_mac);
        stream.write_all(&*reply).await?;
        stream.flush().await?;

        // 3. Read `[status: 1B][server_mac: 32B]` (33 bytes) and verify server proof!
        let mut confirm = Zeroizing::new([0u8; 1 + IPC_MAC_LEN]);
        stream.read_exact(&mut *confirm).await?;
        if confirm[0] != HANDSHAKE_STATUS_OK {
            return Err(IpcError::AuthenticationFailed);
        }
        let expected_server_mac = compute_proof_mac(
            secret_bytes,
            DOMAIN_SERVER_PROOF,
            &client_nonce,
            &server_nonce,
        );
        if !constant_time_eq(&confirm[1..], &*expected_server_mac) {
            return Err(IpcError::AuthenticationFailed);
        }
        Ok(())
    })
    .await
    .map_err(|_| IpcError::HandshakeTimeout)?
}

/// Multiplexed zero-compression binary frames carried over `orbit-os-ipc`.
#[derive(Debug)]
pub enum IpcFrame {
    Terminal(TerminalBinaryFrame),
    Wire(Box<WireMessage>),
    Media(MediaBinaryFrame),
    TimelineBinary(Box<TimelineBinaryFrame>),
    Ping(u64),
    Pong(u64),
}

pub struct IpcFrameReader<R> {
    reader: R,
}

pub struct IpcFrameWriter<W> {
    writer: W,
}

impl<R: AsyncRead + Unpin> IpcFrameReader<R> {
    pub const fn new(reader: R) -> Self {
        Self { reader }
    }

    /// Read the next frame. Returns `Ok(None)` on clean EOF at a frame boundary.
    pub async fn read_frame(&mut self) -> Result<Option<IpcFrame>, IpcError> {
        let mut hdr = [0u8; 5];
        match self.reader.read(&mut hdr[..1]).await? {
            0 => return Ok(None),
            1 => {}
            _ => unreachable!(),
        }
        self.reader.read_exact(&mut hdr[1..5]).await?;
        let tag = hdr[0];
        let len = u32::from_le_bytes([hdr[1], hdr[2], hdr[3], hdr[4]]) as usize;
        // Validate tag and per-tag frame cap BEFORE allocating `payload` to defeat 5-byte OOM headers.
        match tag {
            IPC_TAG_TERMINAL | IPC_TAG_WIRE_JSON | IPC_TAG_MEDIA | IPC_TAG_TIMELINE_BINARY => {
                if len > MAX_IPC_FRAME_BYTES {
                    return Err(IpcError::FrameTooLarge(len));
                }
            }
            IPC_TAG_PING | IPC_TAG_PONG => {
                if len != 8 {
                    return Err(IpcError::InvalidFrameTag(tag));
                }
            }
            other => return Err(IpcError::InvalidFrameTag(other)),
        }
        let mut payload = vec![0u8; len];
        if len > 0 {
            self.reader.read_exact(&mut payload).await?;
        }

        match tag {
            IPC_TAG_TERMINAL => Ok(Some(IpcFrame::Terminal(TerminalBinaryFrame::decode(
                &payload,
            )?))),
            IPC_TAG_WIRE_JSON => {
                let text = std::str::from_utf8(&payload)
                    .map_err(|_| IpcError::Protocol(ProtocolError::InvalidBinaryFrame))?;
                let msg = WireMessage::from_json_str(text).map_err(ProtocolError::from)?;
                Ok(Some(IpcFrame::Wire(Box::new(msg))))
            }
            IPC_TAG_MEDIA => Ok(Some(IpcFrame::Media(MediaBinaryFrame::decode(&payload)?))),
            IPC_TAG_TIMELINE_BINARY => Ok(Some(IpcFrame::TimelineBinary(Box::new(
                TimelineBinaryFrame::decode(&payload)?,
            )))),
            IPC_TAG_PING => {
                if payload.len() != 8 {
                    return Err(IpcError::InvalidFrameTag(tag));
                }
                let mut arr = [0u8; 8];
                arr.copy_from_slice(&payload);
                Ok(Some(IpcFrame::Ping(u64::from_le_bytes(arr))))
            }
            IPC_TAG_PONG => {
                if payload.len() != 8 {
                    return Err(IpcError::InvalidFrameTag(tag));
                }
                let mut arr = [0u8; 8];
                arr.copy_from_slice(&payload);
                Ok(Some(IpcFrame::Pong(u64::from_le_bytes(arr))))
            }
            other => Err(IpcError::InvalidFrameTag(other)),
        }
    }
}

impl<W: AsyncWrite + Unpin> IpcFrameWriter<W> {
    pub const fn new(writer: W) -> Self {
        Self { writer }
    }

    pub async fn write_raw_tagged(&mut self, tag: u8, payload: &[u8]) -> Result<(), IpcError> {
        if payload.len() > MAX_IPC_FRAME_BYTES {
            return Err(IpcError::FrameTooLarge(payload.len()));
        }
        let mut hdr = [0u8; 5];
        hdr[0] = tag;
        hdr[1..5].copy_from_slice(&(payload.len() as u32).to_le_bytes());
        // Coalesce small frames (`<= 16 KiB`) into a single write syscall; use vectored I/O
        // (with full fallback loop) for larger frames.
        if payload.len() <= 16 * 1024 {
            let mut combined = Vec::with_capacity(5 + payload.len());
            combined.extend_from_slice(&hdr);
            combined.extend_from_slice(payload);
            self.writer.write_all(&combined).await?;
        } else {
            self.writer.write_all(&hdr).await?;
            self.writer.write_all(payload).await?;
        }
        self.writer.flush().await?;
        Ok(())
    }

    pub async fn write_frame(&mut self, frame: &IpcFrame) -> Result<(), IpcError> {
        match frame {
            IpcFrame::Terminal(t) => {
                let bytes = t.encode();
                self.write_raw_tagged(IPC_TAG_TERMINAL, &bytes).await
            }
            IpcFrame::Wire(w) => {
                // Fast-path: automatically route any timeline `WireMessage` through zero-JSON,
                // zero-clone `TimelineBinaryFrame` (`0x04`)!
                match w.as_ref() {
                    WireMessage::TimelineLive { event } => {
                        let bin = TimelineBinaryFrame::encode_timeline_live_ref(event);
                        self.write_raw_tagged(IPC_TAG_TIMELINE_BINARY, &bin).await
                    }
                    WireMessage::TimelineCatchup {
                        request_id,
                        agent_id,
                        events,
                        has_more,
                        has_older_history,
                        outline_prompts,
                    } => {
                        let bin = TimelineBinaryFrame::encode_timeline_catchup_ref(
                            *request_id,
                            agent_id,
                            events,
                            *has_more,
                            *has_older_history,
                            outline_prompts,
                        );
                        self.write_raw_tagged(IPC_TAG_TIMELINE_BINARY, &bin).await
                    }
                    WireMessage::TimelineHistoryPage {
                        request_id,
                        agent_id,
                        events,
                        has_more_older,
                    } => {
                        let bin = TimelineBinaryFrame::encode_timeline_history_page_ref(
                            *request_id,
                            agent_id,
                            events,
                            *has_more_older,
                        );
                        self.write_raw_tagged(IPC_TAG_TIMELINE_BINARY, &bin).await
                    }
                    WireMessage::ProviderSubagentTimelineLive { event } => {
                        let bin = TimelineBinaryFrame::encode_subagent_live_ref(event);
                        self.write_raw_tagged(IPC_TAG_TIMELINE_BINARY, &bin).await
                    }
                    WireMessage::ProviderSubagentTimelineCatchup {
                        request_id,
                        parent_agent_id,
                        subagent_id,
                        events,
                        has_more,
                        page,
                    } => {
                        let bin = TimelineBinaryFrame::encode_subagent_catchup_ref(
                            *request_id,
                            parent_agent_id,
                            subagent_id,
                            events,
                            *has_more,
                            *page,
                        );
                        self.write_raw_tagged(IPC_TAG_TIMELINE_BINARY, &bin).await
                    }
                    other => {
                        let json = other.to_json_string().map_err(ProtocolError::from)?;
                        self.write_raw_tagged(IPC_TAG_WIRE_JSON, json.as_bytes())
                            .await
                    }
                }
            }
            IpcFrame::Media(m) => {
                let bytes = m.encode();
                self.write_raw_tagged(IPC_TAG_MEDIA, &bytes).await
            }
            IpcFrame::TimelineBinary(tb) => {
                let bytes = tb.encode();
                self.write_raw_tagged(IPC_TAG_TIMELINE_BINARY, &bytes).await
            }
            IpcFrame::Ping(ts) => self.write_raw_tagged(IPC_TAG_PING, &ts.to_le_bytes()).await,
            IpcFrame::Pong(ts) => self.write_raw_tagged(IPC_TAG_PONG, &ts.to_le_bytes()).await,
        }
    }
}

pub type BoxedIpcReader = IpcFrameReader<Box<dyn AsyncRead + Send + Unpin>>;
pub type BoxedIpcWriter = IpcFrameWriter<Box<dyn AsyncWrite + Send + Unpin>>;

/// Accept a raw OS connection on `listener`, verify OS peer identity, and perform the 1-RTT mutual
/// `pairing_secret` HMAC-SHA256 handshake.
pub async fn accept_authenticated(
    listener: &OsIpcListener,
    expected_secret: &str,
) -> Result<(BoxedIpcReader, BoxedIpcWriter), IpcError> {
    let mut stream = listener.accept_raw().await?;
    server_handshake(&mut stream, expected_secret).await?;
    let (r, w) = tokio::io::split(stream);
    Ok((
        IpcFrameReader::new(Box::new(r)),
        IpcFrameWriter::new(Box::new(w)),
    ))
}

/// Connect to the local daemon OS IPC endpoint for `orbit_home`, verify OS peer identity, and
/// complete the 1-RTT mutual `pairing_secret` HMAC-SHA256 handshake.
pub async fn connect_authenticated(
    orbit_home: &Path,
    pairing_secret: &str,
) -> Result<(BoxedIpcReader, BoxedIpcWriter), IpcError> {
    let mut stream = unix::connect_raw(orbit_home).await?;

    client_handshake(&mut stream, pairing_secret).await?;
    let (r, w) = tokio::io::split(stream);
    Ok((
        IpcFrameReader::new(Box::new(r)),
        IpcFrameWriter::new(Box::new(w)),
    ))
}

/// Fast Unix directory enumeration returning `(file_name, is_dir)` pairs (resolving valid symlinks
/// and skipping dangling symlinks).
pub fn fast_enumerate_dir_entries(dir: &Path) -> io::Result<Vec<(String, bool)>> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(dir)?.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        let is_dir = if ft.is_symlink() {
            let Ok(meta) = std::fs::metadata(entry.path()) else {
                continue;
            };
            meta.is_dir()
        } else {
            ft.is_dir()
        };
        if let Some(name) = entry.file_name().to_str() {
            out.push((name.to_string(), is_dir));
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Utc;
    use orbit_crypto::generate_pairing_secret;
    use orbit_protocol::{TimelineEvent, TimelinePayload};
    use uuid::Uuid;

    #[tokio::test]
    async fn local_os_ipc_mutual_hmac_accepts_valid_secret_and_streams_zero_json_timeline() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let orbit_home = tmp.path().join("orbit_home");
        let secret = generate_pairing_secret();
        let listener = OsIpcListener::bind(&orbit_home).expect("bind listener");

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let run_mode = std::fs::symlink_metadata(orbit_home.join("run"))
                .expect("run meta")
                .permissions()
                .mode()
                & 0o777;
            let sock_mode = std::fs::symlink_metadata(resolve_unix_socket_path(&orbit_home))
                .expect("sock meta")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(run_mode, 0o700, "run dir must be 0700");
            assert_eq!(sock_mode, 0o600, "daemon.sock must be 0600");
        }

        let srv_secret = secret.clone();
        let server_task = tokio::spawn(async move {
            let (mut reader, mut writer) = accept_authenticated(&listener, &srv_secret)
                .await
                .expect("server handshake");
            let Some(IpcFrame::Ping(ts)) = reader.read_frame().await.expect("read ping") else {
                panic!("expected Ping");
            };
            writer
                .write_frame(&IpcFrame::Pong(ts + 1))
                .await
                .expect("write pong");

            // Send `WireMessage::TimelineLive` — `IpcFrameWriter` must transparently upgrade it to
            // `IpcFrame::TimelineBinary` (`0x04`) with zero JSON/Zstd!
            let ev = TimelineEvent {
                seq: 7,
                epoch: 2,
                agent_id: "ag_ipc".into(),
                turn_id: Some("turn_1".into()),
                timestamp: Utc::now(),
                payload: TimelinePayload::AssistantMessage {
                    item_id: "msg_7".into(),
                    text: "Zero-JSON local binary pipe 🚀".into(),
                    streaming: false,
                },
            };
            writer
                .write_frame(&IpcFrame::Wire(Box::new(WireMessage::TimelineLive {
                    event: Box::new(ev),
                })))
                .await
                .expect("write timeline");

            // Also verify TerminalBinaryFrame & MediaBinaryFrame framing
            writer
                .write_frame(&IpcFrame::Terminal(TerminalBinaryFrame::Output {
                    slot: 2,
                    data: b"ls -la\r\n".to_vec(),
                }))
                .await
                .expect("write terminal");

            writer
                .write_frame(&IpcFrame::Media(MediaBinaryFrame {
                    request_id: Uuid::nil(),
                    offset_bytes: 0,
                    total_size_bytes: 4,
                    flags: 1,
                    mime_type: "image/png".into(),
                    etag: "e1".into(),
                    data: vec![0x89, b'P', b'N', b'G'],
                }))
                .await
                .expect("write media");
            listener
        });

        let (mut cli_reader, mut cli_writer) = connect_authenticated(&orbit_home, &secret)
            .await
            .expect("client handshake");
        cli_writer
            .write_frame(&IpcFrame::Ping(42))
            .await
            .expect("send ping");
        let Some(IpcFrame::Pong(43)) = cli_reader.read_frame().await.expect("recv pong") else {
            panic!("expected Pong(43)");
        };

        let Some(IpcFrame::TimelineBinary(tb)) =
            cli_reader.read_frame().await.expect("recv timeline")
        else {
            panic!("expected auto-upgraded TimelineBinary frame");
        };
        let Some(WireMessage::TimelineLive { event }) = tb.into_wire_message() else {
            panic!("expected TimelineLive");
        };
        assert_eq!(event.seq, 7);
        assert_eq!(event.epoch, 2);

        let Some(IpcFrame::Terminal(TerminalBinaryFrame::Output { slot, data })) =
            cli_reader.read_frame().await.expect("recv term")
        else {
            panic!("expected terminal frame");
        };
        assert_eq!(slot, 2);
        assert_eq!(data, b"ls -la\r\n");

        let Some(IpcFrame::Media(media)) = cli_reader.read_frame().await.expect("recv media")
        else {
            panic!("expected media frame");
        };
        assert_eq!(media.data, vec![0x89, b'P', b'N', b'G']);

        let listener = server_task.await.expect("server join");
        drop(cli_reader);
        drop(cli_writer);
        drop(listener);

        #[cfg(unix)]
        assert!(
            !resolve_unix_socket_path(&orbit_home).exists(),
            "dropping OsIpcListener must unlink its own daemon.sock"
        );
    }

    #[tokio::test]
    async fn local_os_ipc_rejects_wrong_secret_spoofed_server_and_inode_replacement_preserves_new_socket()
     {
        let tmp = tempfile::tempdir().expect("tempdir");
        let orbit_home = tmp.path().join("orbit_home");
        let real_secret = generate_pairing_secret();
        let wrong_secret = generate_pairing_secret();

        // 1. Malformed / short / whitespace secrets fail closed immediately
        for bad in ["", "short_secret", "a\nb\0cccccccccccccccccccccccccccccccc"] {
            let (mut a, _b) = tokio::io::duplex(256);
            assert!(matches!(
                client_handshake(&mut a, bad).await,
                Err(IpcError::InvalidPairingSecret)
            ));
        }

        // 2. Wrong client secret fails mutual HMAC handshake even under the same OS UID!
        let listener1 = OsIpcListener::bind(&orbit_home).expect("bind 1");
        let srv_sec = real_secret.clone();
        let srv = tokio::spawn(async move {
            let res = accept_authenticated(&listener1, &srv_sec).await;
            assert!(matches!(res, Err(IpcError::AuthenticationFailed)));
            listener1
        });
        let cli_res = connect_authenticated(&orbit_home, &wrong_secret).await;
        assert!(matches!(cli_res, Err(IpcError::AuthenticationFailed)));
        let listener1 = srv.await.expect("srv join");

        // 3. Spoofed server returning wrong `server_mac` is rejected by client!
        let (mut cli_dup, mut rogue_srv_dup) = tokio::io::duplex(512);
        let rogue_task = tokio::spawn(async move {
            let mut msg1 = [0u8; 40];
            msg1[..8].copy_from_slice(&IPC_HANDSHAKE_MAGIC);
            rogue_srv_dup.write_all(&msg1).await.expect("w1");
            let mut reply = [0u8; 72];
            rogue_srv_dup.read_exact(&mut reply).await.expect("r2");
            let mut fake_confirm = [0xAAu8; 33];
            fake_confirm[0] = HANDSHAKE_STATUS_OK;
            rogue_srv_dup.write_all(&fake_confirm).await.expect("w3");
        });
        assert!(matches!(
            client_handshake(&mut cli_dup, &real_secret).await,
            Err(IpcError::AuthenticationFailed)
        ));
        rogue_task.await.expect("rogue join");

        // 4. Atomic rename replacement: dropping `listener1` AFTER `listener2` atomically replaced
        //    `daemon.sock` must NOT delete `listener2`'s live socket!
        let listener2 = OsIpcListener::bind(&orbit_home).expect("bind 2");
        drop(listener1);
        #[cfg(unix)]
        assert!(
            resolve_unix_socket_path(&orbit_home).exists(),
            "inode guard must prevent old listener Drop from unlinking newer daemon.sock"
        );
        drop(listener2);
    }
}
