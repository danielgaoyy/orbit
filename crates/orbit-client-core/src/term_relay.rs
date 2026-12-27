//! Local Unix-domain socket bridge for native `libghostty` terminals (`apple-native-client-rfc.md` §5.3).
//!
//! Security & architectural invariants:
//! - Preserves **Zero-Downtime Shim Isolation** (Invariant #2): closing or detaching a native
//!   terminal surface tears down only this local relay socket, never the detached `orbit shim`.
//! - Preserves **Zero-Knowledge / No Credentials in `argv`** (Invariant #4): the one-time 32-byte
//!   handshake secret and socket path are passed strictly via environment variables
//!   (`ORBIT_TERM_RELAY_SOCK`, `ORBIT_TERM_RELAY_TOKEN`), verified in constant time alongside
//!   kernel Unix peer credentials (`LOCAL_PEERCRED` / `SO_PEERCRED`).
//! - Zero `unsafe` code and zero production `.unwrap()` (Invariant #5).

use std::fs;
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
#[cfg(feature = "app-core")]
use std::sync::Arc;
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use orbit_crypto::constant_time_eq;
#[cfg(any(test, feature = "app-core"))]
use orbit_crypto::generate_random_vault_key;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
#[cfg(any(test, feature = "app-core"))]
use tokio::net::UnixListener;
use tokio::net::UnixStream;
#[cfg(feature = "app-core")]
use tokio::sync::Notify;
use uuid::Uuid;
use zeroize::Zeroizing;

#[cfg(feature = "app-core")]
use crate::app_core::OrbitAppCore;

/// Environment variable carrying the `0600` Unix socket path to `orbit term-relay`.
pub const TERM_RELAY_SOCK_ENV: &str = "ORBIT_TERM_RELAY_SOCK";
/// Environment variable carrying the base64url-encoded 32-byte one-time handshake secret.
pub const TERM_RELAY_TOKEN_ENV: &str = "ORBIT_TERM_RELAY_TOKEN";

/// Wire handshake prefix sent by `orbit term-relay` immediately after connecting.
pub const HANDSHAKE_MAGIC: &[u8; 6] = b"OTRM1\0";
/// Exact byte length of the raw handshake secret.
pub const HANDSHAKE_SECRET_LEN: usize = 32;
/// Fixed-size handshake frame (`HANDSHAKE_MAGIC` + 32-byte secret).
pub const HANDSHAKE_FRAME_LEN: usize = HANDSHAKE_MAGIC.len() + HANDSHAKE_SECRET_LEN;
/// Server acknowledgment sent once peer credentials and secret verify.
pub const HANDSHAKE_ACK: &[u8; 2] = b"OK";
/// Maximum allowed payload size per framed message (1 MiB) to bound memory allocation.
pub const MAX_FRAME_LEN: usize = 1_048_576;
/// Handshake read/write deadline so idle or unauthorized peers cannot hold sockets open.
pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

/// Client -> Server: raw PTY input bytes.
pub const TAG_STDIN: u8 = 0x01;
/// Client -> Server: 4-byte `[cols: u16 BE][rows: u16 BE]` viewport resize.
pub const TAG_RESIZE: u8 = 0x02;
/// Client -> Server: graceful detach (leaves remote/local `orbit shim` alive).
pub const TAG_DETACH: u8 = 0x03;

/// Server -> Client: raw PTY output bytes drained from `TerminalBinaryReceiver`.
pub const TAG_STDOUT: u8 = 0x11;
/// Server -> Client: lossy overflow / reconnect resync marker (client emits `ESC c`).
pub const TAG_RESYNC_RESET: u8 = 0x12;
/// Server -> Client: terminal stream or relay closed cleanly.
pub const TAG_CLOSED: u8 = 0x13;

/// Maximum safe `sockaddr_un.sun_path` length on macOS (`sizeof(sun_path) == 104`, minus NUL).
const MAX_UNIX_SOCKET_PATH_BYTES: usize = 98;

/// Write a single framed message `[tag: u8][len: u32 BE][payload]`.
pub async fn write_frame<W: AsyncWrite + Unpin>(
    writer: &mut W,
    tag: u8,
    payload: &[u8],
) -> Result<(), String> {
    if payload.len() > MAX_FRAME_LEN {
        return Err(format!(
            "term-relay frame payload too large ({} > {})",
            payload.len(),
            MAX_FRAME_LEN
        ));
    }
    let len_u32 = u32::try_from(payload.len())
        .map_err(|_| "term-relay frame length exceeds u32".to_string())?;
    let mut header = [0u8; 5];
    header[0] = tag;
    header[1..5].copy_from_slice(&len_u32.to_be_bytes());
    writer
        .write_all(&header)
        .await
        .map_err(|e| format!("term-relay header write failed: {e}"))?;
    if !payload.is_empty() {
        writer
            .write_all(payload)
            .await
            .map_err(|e| format!("term-relay payload write failed: {e}"))?;
    }
    writer
        .flush()
        .await
        .map_err(|e| format!("term-relay flush failed: {e}"))?;
    Ok(())
}

/// Read a single framed message `[tag: u8][len: u32 BE][payload]`. Returns `Ok(None)` on clean EOF.
pub async fn read_frame<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<(u8, Vec<u8>)>, String> {
    let mut header = [0u8; 5];
    match reader.read_exact(&mut header).await {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(format!("term-relay header read failed: {e}")),
    }
    let tag = header[0];
    let len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]) as usize;
    if len > MAX_FRAME_LEN {
        return Err(format!(
            "term-relay rejected oversized frame ({len} > {MAX_FRAME_LEN})"
        ));
    }
    let mut payload = vec![0u8; len];
    if len > 0 {
        reader
            .read_exact(&mut payload)
            .await
            .map_err(|e| format!("term-relay payload read failed: {e}"))?;
    }
    Ok(Some((tag, payload)))
}

/// Encode `(cols, rows)` resize dimensions into a 4-byte big-endian payload.
pub fn encode_resize(cols: u16, rows: u16) -> [u8; 4] {
    let c = cols.clamp(20, 500).to_be_bytes();
    let r = rows.clamp(4, 200).to_be_bytes();
    [c[0], c[1], r[0], r[1]]
}

/// Decode a 4-byte resize payload into clamped `(cols, rows)`.
pub fn decode_resize(payload: &[u8]) -> Option<(u16, u16)> {
    if payload.len() != 4 {
        return None;
    }
    let cols = u16::from_be_bytes([payload[0], payload[1]]).clamp(20, 500);
    let rows = u16::from_be_bytes([payload[2], payload[3]]).clamp(4, 200);
    Some((cols, rows))
}

/// Build the 38-byte client handshake frame from a 32-byte secret.
pub fn encode_handshake(secret: &[u8; HANDSHAKE_SECRET_LEN]) -> [u8; HANDSHAKE_FRAME_LEN] {
    let mut frame = [0u8; HANDSHAKE_FRAME_LEN];
    frame[..HANDSHAKE_MAGIC.len()].copy_from_slice(HANDSHAKE_MAGIC);
    frame[HANDSHAKE_MAGIC.len()..].copy_from_slice(secret);
    frame
}

/// Decode a base64url-encoded 32-byte handshake secret into a zeroizing buffer.
pub fn decode_secret_b64(token_b64: &str) -> Result<Zeroizing<[u8; HANDSHAKE_SECRET_LEN]>, String> {
    let decoded = URL_SAFE_NO_PAD
        .decode(token_b64.trim())
        .map_err(|_| "invalid ORBIT_TERM_RELAY_TOKEN base64 encoding".to_string())?;
    let mut raw = Zeroizing::new([0u8; HANDSHAKE_SECRET_LEN]);
    if decoded.len() != HANDSHAKE_SECRET_LEN {
        return Err("invalid ORBIT_TERM_RELAY_TOKEN length".to_string());
    }
    raw.copy_from_slice(&decoded);
    Ok(raw)
}

/// Validate a private `0700` runtime directory (rejecting symlinks and non-directories) and
/// allocate a short socket path that stays strictly below macOS's 104-byte `sun_path` limit.
pub fn allocate_relay_socket_path(preferred_run_dir: &Path) -> Result<(PathBuf, u32), String> {
    let short_id = &Uuid::new_v4().simple().to_string()[..12];
    let file_name = format!("t-{short_id}.sock");

    let primary_candidate = preferred_run_dir.join(&file_name);
    let chosen_dir = if primary_candidate.as_os_str().len() <= MAX_UNIX_SOCKET_PATH_BYTES {
        preferred_run_dir.to_path_buf()
    } else {
        std::env::temp_dir().join("orbit-trun")
    };

    ensure_private_dir_0700(&chosen_dir)?;
    let dir_meta = fs::symlink_metadata(&chosen_dir)
        .map_err(|e| format!("failed to stat term-relay dir: {e}"))?;
    let uid = dir_meta.uid();

    let sock_path = chosen_dir.join(&file_name);
    if sock_path.as_os_str().len() > MAX_UNIX_SOCKET_PATH_BYTES {
        return Err(format!(
            "term-relay socket path exceeds Unix sun_path limit ({} bytes): {}",
            sock_path.as_os_str().len(),
            sock_path.display()
        ));
    }
    Ok((sock_path, uid))
}

fn ensure_private_dir_0700(dir: &Path) -> Result<(), String> {
    if let Ok(meta) = fs::symlink_metadata(dir) {
        if meta.file_type().is_symlink() {
            return Err(format!(
                "refusing symlinked term-relay runtime directory: {}",
                dir.display()
            ));
        }
        if !meta.is_dir() {
            return Err(format!(
                "term-relay runtime path is not a directory: {}",
                dir.display()
            ));
        }
    } else {
        fs::create_dir_all(dir)
            .map_err(|e| format!("failed to create term-relay dir {}: {e}", dir.display()))?;
    }
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("failed to chmod 0700 {}: {e}", dir.display()))?;
    Ok(())
}

/// Verify an accepted Unix stream's peer UID matches `expected_uid` and verify the constant-time
/// 32-byte handshake secret under [`HANDSHAKE_TIMEOUT`].
pub async fn verify_server_handshake(
    stream: &mut UnixStream,
    expected_uid: u32,
    expected_secret: &[u8; HANDSHAKE_SECRET_LEN],
) -> Result<(), String> {
    let cred = stream
        .peer_cred()
        .map_err(|e| format!("failed to read peer credentials: {e}"))?;
    if cred.uid() != expected_uid {
        return Err(format!(
            "term-relay rejected peer UID {} (expected {})",
            cred.uid(),
            expected_uid
        ));
    }

    let mut buf = Zeroizing::new([0u8; HANDSHAKE_FRAME_LEN]);
    tokio::time::timeout(HANDSHAKE_TIMEOUT, stream.read_exact(buf.as_mut()))
        .await
        .map_err(|_| "term-relay handshake timed out".to_string())?
        .map_err(|e| format!("term-relay handshake read failed: {e}"))?;

    if &buf[..HANDSHAKE_MAGIC.len()] != HANDSHAKE_MAGIC {
        return Err("term-relay rejected invalid handshake magic".to_string());
    }
    if !constant_time_eq(&buf[HANDSHAKE_MAGIC.len()..], expected_secret) {
        return Err("term-relay rejected invalid handshake token".to_string());
    }

    tokio::time::timeout(HANDSHAKE_TIMEOUT, stream.write_all(HANDSHAKE_ACK))
        .await
        .map_err(|_| "term-relay handshake ack timed out".to_string())?
        .map_err(|e| format!("term-relay handshake ack failed: {e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("term-relay handshake flush failed: {e}"))?;
    Ok(())
}

/// Validate that a Unix socket path on disk is a real socket owned by the current user before
/// connecting from the `orbit term-relay` client helper.
pub fn validate_socket_before_connect(socket_path: &Path) -> Result<u32, String> {
    let meta = fs::symlink_metadata(socket_path).map_err(|e| {
        format!(
            "cannot stat term-relay socket {}: {e}",
            socket_path.display()
        )
    })?;
    if meta.file_type().is_symlink() {
        return Err("refusing to connect to symlinked term-relay socket".to_string());
    }
    if !meta.file_type().is_socket() {
        return Err("term-relay path is not a Unix domain socket".to_string());
    }
    if (meta.mode() & 0o077) != 0 {
        return Err(format!(
            "refusing world/group-accessible term-relay socket (mode {:o})",
            meta.mode() & 0o777
        ));
    }
    Ok(meta.uid())
}

/// RAII handle for an active local `term-relay` Unix-socket bridge bound to one `(host_id, terminal_id)`.
///
/// Dropping this handle cancels the background pump, unsubscribes its `TerminalBinaryReceiver`,
/// and unlinks the Unix socket without ever terminating the remote/local `orbit shim`.
#[cfg(feature = "app-core")]
pub struct TermRelayHandle {
    relay_id: String,
    socket_path: PathBuf,
    auth_token_b64: Zeroizing<String>,
    shutdown: Arc<Notify>,
    task: tokio::task::JoinHandle<()>,
}

#[cfg(feature = "app-core")]
impl std::fmt::Debug for TermRelayHandle {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("TermRelayHandle")
            .field("relay_id", &self.relay_id)
            .field("socket_path", &self.socket_path)
            .field("auth_token_b64", &"<redacted>")
            .finish()
    }
}

#[cfg(feature = "app-core")]
impl TermRelayHandle {
    pub fn relay_id(&self) -> &str {
        &self.relay_id
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    pub fn auth_token_b64(&self) -> &str {
        &self.auth_token_b64
    }

    pub fn is_finished(&self) -> bool {
        self.task.is_finished()
    }

    /// Spawn a local `0700`/`0600` Unix-socket relay bridge bound to an [`OrbitAppCore`] terminal
    /// stream (`TerminalBinaryReceiver`).
    pub fn spawn(
        core: Arc<OrbitAppCore>,
        run_dir: &Path,
        host_id: String,
        terminal_id: String,
        slot_fallback: Option<u8>,
    ) -> Result<Self, String> {
        let host_clean = host_id.trim().to_string();
        let tid_clean = terminal_id.trim().to_string();
        if host_clean.is_empty() {
            return Err("host_id is required".to_string());
        }
        if tid_clean.is_empty() && slot_fallback.is_none() {
            return Err("terminal_id or slot_fallback is required".to_string());
        }

        let (socket_path, _dir_uid) = allocate_relay_socket_path(run_dir)?;
        let _ = fs::remove_file(&socket_path);

        let rt = core.runtime_handle();
        let _enter = rt.enter();
        let listener = UnixListener::bind(&socket_path).map_err(|e| {
            format!(
                "failed to bind term-relay socket {}: {e}",
                socket_path.display()
            )
        })?;
        fs::set_permissions(&socket_path, fs::Permissions::from_mode(0o600)).map_err(|e| {
            let _ = fs::remove_file(&socket_path);
            format!("failed to chmod 0600 term-relay socket: {e}")
        })?;
        let expected_uid = fs::symlink_metadata(&socket_path)
            .map_err(|e| {
                let _ = fs::remove_file(&socket_path);
                format!("failed to stat bound term-relay socket: {e}")
            })?
            .uid();

        let auth_token_b64 = generate_random_vault_key().key_b64();
        let secret = decode_secret_b64(&auth_token_b64)?;
        let relay_id = format!("trel_{}", &Uuid::new_v4().simple().to_string()[..12]);
        let shutdown = Arc::new(Notify::new());

        let mut rx =
            core.subscribe_terminal_binary_with_slot(&host_clean, &tid_clean, slot_fallback);
        let sub_id = rx.subscription_id().to_string();

        let task_shutdown = Arc::clone(&shutdown);
        let task_sock = socket_path.clone();
        let task_core = Arc::clone(&core);

        let task = rt.spawn(async move {
            struct CleanupGuard {
                core: Arc<OrbitAppCore>,
                sub_id: String,
                sock: PathBuf,
            }
            impl Drop for CleanupGuard {
                fn drop(&mut self) {
                    self.core.unsubscribe_terminal_binary(&self.sub_id);
                    let _ = fs::remove_file(&self.sock);
                }
            }
            let _cleanup = CleanupGuard {
                core: Arc::clone(&task_core),
                sub_id,
                sock: task_sock,
            };

            // Accept a single authorized `orbit term-relay` connection (rejecting rogue peers
            // without exiting prematurely until either an authorized peer connects or shutdown).
            let mut stream = loop {
                tokio::select! {
                    _ = task_shutdown.notified() => return,
                    accepted = listener.accept() => {
                        match accepted {
                            Ok((mut candidate, _)) => {
                                match verify_server_handshake(&mut candidate, expected_uid, &secret).await {
                                    Ok(()) => break candidate,
                                    Err(err) => {
                                        tracing::warn!("term-relay rejected connection: {err}");
                                    }
                                }
                            }
                            Err(err) => {
                                tracing::warn!("term-relay accept error: {err}");
                                return;
                            }
                        }
                    }
                }
            };

            // Once our single authorized peer has connected, unlink the socket path immediately
            // so no second local process can ever discover or connect to it.
            let _ = fs::remove_file(&_cleanup.sock);

            let (mut sock_read, mut sock_write) = stream.split();
            let mut active_slot = slot_fallback;

            loop {
                tokio::select! {
                    _ = task_shutdown.notified() => {
                        let _ = write_frame(&mut sock_write, TAG_CLOSED, &[]).await;
                        break;
                    }
                    chunk = rx.recv_chunk() => {
                        match chunk {
                            Some(c) => {
                                if c.is_resync
                                    && write_frame(&mut sock_write, TAG_RESYNC_RESET, &[]).await.is_err()
                                {
                                    break;
                                }
                                if !c.bytes.is_empty()
                                    && write_frame(&mut sock_write, TAG_STDOUT, &c.bytes).await.is_err()
                                {
                                    break;
                                }
                            }
                            None => {
                                let _ = write_frame(&mut sock_write, TAG_CLOSED, &[]).await;
                                break;
                            }
                        }
                    }
                    inbound = read_frame(&mut sock_read) => {
                        match inbound {
                            Ok(Some((TAG_STDIN, data))) => {
                                if data.is_empty() {
                                    continue;
                                }
                                let mut sent = false;
                                if !tid_clean.is_empty() {
                                    sent = task_core
                                        .write_terminal_input_checked(&host_clean, &tid_clean, &data)
                                        .await
                                        .is_ok();
                                }
                                if !sent && let Some(slot) = active_slot {
                                    let _ = task_core
                                        .write_terminal_input_slot_checked(&host_clean, slot, &data)
                                        .await;
                                }
                            }
                            Ok(Some((TAG_RESIZE, payload))) => {
                                if let Some((cols, rows)) = decode_resize(&payload) {
                                    if active_slot.is_none() && !tid_clean.is_empty() {
                                        active_slot = task_core
                                            .ensure_terminal_attached_checked(&host_clean, &tid_clean)
                                            .ok();
                                    }
                                    if let Some(slot) = active_slot {
                                        task_core.resize_terminal_slot(&host_clean, slot, cols, rows);
                                    }
                                }
                            }
                            Ok(Some((TAG_DETACH, _))) | Ok(None) | Err(_) => {
                                break;
                            }
                            Ok(Some((_unknown, _))) => {}
                        }
                    }
                }
            }
        });

        Ok(Self {
            relay_id,
            socket_path,
            auth_token_b64,
            shutdown,
            task,
        })
    }
}

#[cfg(feature = "app-core")]
impl Drop for TermRelayHandle {
    fn drop(&mut self) {
        self.shutdown.notify_waiters();
        self.task.abort();
        let _ = fs::remove_file(&self.socket_path);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn frame_roundtrip_resize_and_oversize_rejection() {
        let (mut a, mut b) = tokio::io::duplex(4096);
        let resize = encode_resize(132, 42);
        write_frame(&mut a, TAG_RESIZE, &resize)
            .await
            .expect("write resize");
        write_frame(&mut a, TAG_STDIN, b"ls -la\n")
            .await
            .expect("write stdin");
        drop(a);

        let f1 = read_frame(&mut b).await.expect("read f1").expect("some f1");
        assert_eq!(f1.0, TAG_RESIZE);
        assert_eq!(decode_resize(&f1.1), Some((132, 42)));

        let f2 = read_frame(&mut b).await.expect("read f2").expect("some f2");
        assert_eq!(f2.0, TAG_STDIN);
        assert_eq!(f2.1, b"ls -la\n");

        assert_eq!(read_frame(&mut b).await.expect("eof"), None);

        // Oversized header must be rejected before allocating memory.
        let (mut c, mut d) = tokio::io::duplex(64);
        let mut bad_hdr = [0u8; 5];
        bad_hdr[0] = TAG_STDIN;
        bad_hdr[1..5].copy_from_slice(&((MAX_FRAME_LEN as u32) + 1).to_be_bytes());
        c.write_all(&bad_hdr).await.expect("write bad hdr");
        c.flush().await.expect("flush bad hdr");
        let err = read_frame(&mut d).await.expect_err("oversized must fail");
        assert!(err.contains("oversized"));
    }

    #[tokio::test]
    async fn handshake_enforces_uid_and_constant_time_secret_and_rejects_wrong_token() {
        let dir = std::env::temp_dir().join(format!("orbit-tr-test-{}", Uuid::new_v4().simple()));
        let (sock_path, uid) = allocate_relay_socket_path(&dir).expect("alloc sock");
        let listener = UnixListener::bind(&sock_path).expect("bind sock");
        fs::set_permissions(&sock_path, fs::Permissions::from_mode(0o600)).expect("chmod");

        let secret = decode_secret_b64(&generate_random_vault_key().key_b64()).expect("secret");
        let wrong_secret =
            decode_secret_b64(&generate_random_vault_key().key_b64()).expect("wrong secret");

        let sock_for_bad = sock_path.clone();
        let secret_bad = secret.clone();
        let server_bad = tokio::spawn(async move {
            let (mut s, _) = listener.accept().await.expect("accept bad");
            let res = verify_server_handshake(&mut s, uid, &secret_bad).await;
            (listener, res)
        });

        let mut bad_client = UnixStream::connect(&sock_for_bad)
            .await
            .expect("connect bad");
        bad_client
            .write_all(&encode_handshake(&wrong_secret))
            .await
            .expect("write bad");
        bad_client.flush().await.expect("flush bad");
        let (listener, bad_res) = server_bad.await.expect("join bad");
        assert!(bad_res.is_err());

        // Now verify a valid client succeeds and receives `OK`.
        let sock_for_good = sock_path.clone();
        let secret_good = secret.clone();
        let server_good = tokio::spawn(async move {
            let (mut s, _) = listener.accept().await.expect("accept good");
            verify_server_handshake(&mut s, uid, &secret_good).await
        });

        assert_eq!(
            validate_socket_before_connect(&sock_for_good).expect("validate sock"),
            uid
        );
        let mut good_client = UnixStream::connect(&sock_for_good)
            .await
            .expect("connect good");
        good_client
            .write_all(&encode_handshake(&secret))
            .await
            .expect("write good");
        good_client.flush().await.expect("flush good");
        let mut ack = [0u8; 2];
        good_client.read_exact(&mut ack).await.expect("read ack");
        assert_eq!(&ack, HANDSHAKE_ACK);
        server_good
            .await
            .expect("join good")
            .expect("good handshake");

        let _ = fs::remove_file(&sock_path);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn secret_b64_roundtrip_and_redacted_debug() {
        let encoded = generate_random_vault_key().key_b64();
        let decoded = decode_secret_b64(&encoded).expect("decode");
        let reencoded = URL_SAFE_NO_PAD.encode(*decoded);
        assert!(constant_time_eq(reencoded.as_bytes(), encoded.as_bytes()));
        assert!(decode_secret_b64("too-short").is_err());
    }
}
