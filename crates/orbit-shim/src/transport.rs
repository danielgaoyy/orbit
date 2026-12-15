//! Cross-platform Shim IPC transport (Unix Domain Sockets on Unix, authenticated loopback TCP on
//! Windows) plus private directory (`0700`) and socket path validation helpers.

use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Stdio;
#[cfg(not(unix))]
use std::sync::Arc;
#[cfg(unix)]
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};
#[cfg(not(unix))]
use std::time::Duration;

use crate::{atomic_replace_file, reject_if_symlink};
use rand::RngCore;
use serde::{Deserialize, Serialize};
#[cfg(not(unix))]
use tokio::io::AsyncWriteExt;
#[cfg(not(unix))]
use tokio::sync::mpsc;

#[cfg(unix)]
pub type ShimStream = tokio::net::UnixStream;
#[cfg(unix)]
pub type ShimReadHalf = tokio::net::unix::OwnedReadHalf;
#[cfg(unix)]
pub type ShimWriteHalf = tokio::net::unix::OwnedWriteHalf;

#[cfg(not(unix))]
pub type ShimStream = tokio::net::TcpStream;
#[cfg(not(unix))]
pub type ShimReadHalf = tokio::net::tcp::OwnedReadHalf;
#[cfg(not(unix))]
pub type ShimWriteHalf = tokio::net::tcp::OwnedWriteHalf;

/// Descriptor written to `<id>.sock` on Windows (and tested cross-platform) for loopback IPC.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShimTcpEndpoint {
    pub port: u16,
    pub token: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ShimAuthHandshake {
    auth: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ShimAuthAck {
    auth_ok: bool,
}

pub(crate) static ENDPOINT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[allow(dead_code)]
const MAX_CONCURRENT_AUTH_HANDSHAKES: usize = 16;

#[allow(dead_code)]
pub(crate) fn generate_shim_auth_token() -> String {
    let mut bytes = [0u8; 32];
    rand::rng().fill_bytes(&mut bytes);
    let mut hex = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(hex, "{b:02x}");
    }
    hex
}

#[allow(dead_code)]
pub(crate) fn encode_shim_auth_line(token: &str) -> String {
    let mut line = serde_json::to_string(&ShimAuthHandshake {
        auth: token.to_string(),
    })
    .unwrap_or_else(|_| String::from("{\"auth\":\"\"}"));
    line.push('\n');
    line
}

#[allow(dead_code)]
pub(crate) fn verify_shim_auth_line(raw_line: &str, expected_token: &str) -> bool {
    let Ok(handshake) = serde_json::from_str::<ShimAuthHandshake>(raw_line.trim()) else {
        return false;
    };
    constant_time_eq(handshake.auth.as_bytes(), expected_token.as_bytes())
}

#[allow(dead_code)]
pub(crate) fn encode_shim_auth_ack_line() -> &'static str {
    "{\"auth_ok\":true}\n"
}

#[allow(dead_code)]
pub(crate) fn verify_shim_auth_ack_line(raw_line: &str) -> bool {
    serde_json::from_str::<ShimAuthAck>(raw_line.trim()).is_ok_and(|ack| ack.auth_ok)
}

#[allow(dead_code)]
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

#[allow(dead_code)]
pub(crate) fn read_tcp_endpoint(socket_path: &Path) -> std::io::Result<ShimTcpEndpoint> {
    reject_if_symlink(socket_path)?;
    let raw = std::fs::read_to_string(socket_path)?;
    serde_json::from_str::<ShimTcpEndpoint>(raw.trim()).map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::ConnectionRefused,
            "stale or invalid shim endpoint descriptor",
        )
    })
}

#[allow(dead_code)]
pub(crate) fn write_tcp_endpoint_atomic(
    socket_path: &Path,
    endpoint: &ShimTcpEndpoint,
) -> std::io::Result<()> {
    let json = serde_json::to_string(endpoint).map_err(|e| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("encode endpoint: {e}"),
        )
    })?;
    let seq = ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = socket_path.with_extension(format!("sock.tmp.{}.{seq}", std::process::id()));
    use std::io::Write;
    reject_if_symlink(socket_path)?;
    let mut file = std::fs::File::create_new(&tmp)?;
    let result =
        crate::private::harden_new_file(&tmp).and_then(|()| file.write_all(json.as_bytes()));
    drop(file);
    if let Err(err) = result.and_then(|()| atomic_replace_file(&tmp, socket_path)) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

/// Cross-platform Shim IPC listener (Unix Domain Socket on Unix, authenticated loopback TCP on Windows).
pub struct ShimListener {
    #[cfg(unix)]
    inner: tokio::net::UnixListener,
    #[cfg(not(unix))]
    inner: tokio::net::TcpListener,
    #[cfg(not(unix))]
    auth_token: Arc<str>,
    #[cfg(not(unix))]
    handshake_sem: Arc<tokio::sync::Semaphore>,
    #[cfg(not(unix))]
    ready_tx: mpsc::Sender<ShimStream>,
    #[cfg(not(unix))]
    ready_rx: tokio::sync::Mutex<mpsc::Receiver<ShimStream>>,
}

impl ShimListener {
    pub async fn bind(socket_path: &Path) -> std::io::Result<Self> {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            validate_unix_socket_path_len(socket_path)?;
            if let Some(parent) = socket_path.parent() {
                ensure_shim_parent_dir(parent)?;
            }
            reject_if_symlink(socket_path)?;
            let inner = tokio::net::UnixListener::bind(socket_path)?;
            std::fs::set_permissions(socket_path, std::fs::Permissions::from_mode(0o600))?;
            Ok(Self { inner })
        }
        #[cfg(not(unix))]
        {
            let inner = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
            let port = inner.local_addr()?.port();
            let auth_token = generate_shim_auth_token();
            write_tcp_endpoint_atomic(
                socket_path,
                &ShimTcpEndpoint {
                    port,
                    token: auth_token.clone(),
                },
            )?;
            let (ready_tx, ready_rx) = mpsc::channel(64);
            Ok(Self {
                inner,
                auth_token: Arc::from(auth_token),
                handshake_sem: Arc::new(tokio::sync::Semaphore::new(
                    MAX_CONCURRENT_AUTH_HANDSHAKES,
                )),
                ready_tx,
                ready_rx: tokio::sync::Mutex::new(ready_rx),
            })
        }
    }

    pub async fn accept(&self) -> std::io::Result<ShimStream> {
        #[cfg(unix)]
        {
            let (stream, _) = self.inner.accept().await?;
            Ok(stream)
        }
        #[cfg(not(unix))]
        {
            use tokio::io::AsyncReadExt;
            let mut rx = self.ready_rx.lock().await;
            loop {
                tokio::select! {
                    biased;
                    maybe_ready = rx.recv() => {
                        if let Some(stream) = maybe_ready {
                            return Ok(stream);
                        }
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::BrokenPipe,
                            "shim listener channel closed",
                        ));
                    }
                    accept_res = self.inner.accept() => {
                        let (mut stream, _) = accept_res?;
                        let _ = stream.set_nodelay(true);
                        let Ok(permit) = self.handshake_sem.clone().try_acquire_owned() else {
                            drop(stream);
                            continue;
                        };
                        let expected_token = Arc::clone(&self.auth_token);
                        let ready_tx = self.ready_tx.clone();
                        tokio::spawn(async move {
                            let _permit = permit;
                            // Read the single auth line byte-by-byte (max 256 bytes) so zero
                            // bytes of the subsequent `ShimFrame` stream are ever over-read.
                            let mut buf = Vec::with_capacity(128);
                            let mut byte = [0u8; 1];
                            let auth_ok = tokio::time::timeout(Duration::from_secs(1), async {
                                while buf.len() < 256 {
                                    match stream.read(&mut byte).await {
                                        Ok(0) | Err(_) => return false,
                                        Ok(_) => {
                                            if byte[0] == b'\n' {
                                                break;
                                            }
                                            buf.push(byte[0]);
                                        }
                                    }
                                }
                                let line = String::from_utf8_lossy(&buf);
                                verify_shim_auth_line(&line, &expected_token)
                            })
                            .await
                            .unwrap_or(false);

                            if !auth_ok {
                                drop(stream);
                                return;
                            }
                            if tokio::time::timeout(Duration::from_millis(500), async {
                                stream.write_all(encode_shim_auth_ack_line().as_bytes()).await?;
                                stream.flush().await
                            })
                            .await
                            .ok()
                            .and_then(Result::ok)
                            .is_some()
                            {
                                let _ = ready_tx.send(stream).await;
                            }
                        });
                    }
                }
            }
        }
    }
}

pub(crate) async fn connect_shim_stream(socket_path: &Path) -> std::io::Result<ShimStream> {
    #[cfg(unix)]
    {
        tokio::net::UnixStream::connect(socket_path).await
    }
    #[cfg(not(unix))]
    {
        use tokio::io::AsyncReadExt;
        let endpoint = read_tcp_endpoint(socket_path)?;
        let addr = std::net::SocketAddr::from(([127, 0, 0, 1], endpoint.port));
        let mut stream = tokio::net::TcpStream::connect(addr).await?;
        let _ = stream.set_nodelay(true);
        let auth_line = encode_shim_auth_line(&endpoint.token);
        stream.write_all(auth_line.as_bytes()).await?;
        stream.flush().await?;

        // Wait for the shim's `{"auth_ok":true}\n` ACK line byte-by-byte so:
        // - Zero bytes of subsequent `ShimFrame` payloads are over-read.
        // - A recycled ephemeral port owned by another local service that closes or sends
        //   non-ACK data returns `ConnectionRefused` (allowing stale socket cleanup).
        // - A transiently busy shim still in kernel backlog returns `TimedOut` (never unlinked).
        let mut buf = Vec::with_capacity(64);
        let mut byte = [0u8; 1];
        let ack_res = tokio::time::timeout(Duration::from_millis(1000), async {
            while buf.len() < 128 {
                match stream.read(&mut byte).await {
                    Ok(0) => {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::ConnectionRefused,
                            "shim peer closed before auth ack",
                        ));
                    }
                    Err(e) => return Err(e),
                    Ok(_) => {
                        if byte[0] == b'\n' {
                            break;
                        }
                        buf.push(byte[0]);
                    }
                }
            }
            let line = String::from_utf8_lossy(&buf);
            if verify_shim_auth_ack_line(&line) {
                Ok(())
            } else {
                Err(std::io::Error::new(
                    std::io::ErrorKind::ConnectionRefused,
                    "unexpected shim auth ack (recycled port or token mismatch)",
                ))
            }
        })
        .await;

        match ack_res {
            Ok(Ok(())) => Ok(stream),
            Ok(Err(err)) => Err(err),
            Err(_) => Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "timed out waiting for shim auth ack",
            )),
        }
    }
}

pub(crate) fn prepare_socket_path(socket_path: &Path) -> Result<(), std::io::Error> {
    #[cfg(unix)]
    validate_unix_socket_path_len(socket_path)?;
    if let Some(parent) = socket_path.parent() {
        ensure_shim_parent_dir(parent)?;
    }
    reject_if_symlink(socket_path)?;
    if socket_path.exists() {
        let _ = std::fs::remove_file(socket_path);
    }
    Ok(())
}

/// Maximum usable Unix Domain Socket path length in bytes (excluding trailing NUL):
/// Darwin/BSD `sun_path` is 104 bytes (`103` usable); Linux `sun_path` is 108 bytes (`107` usable).
#[cfg(unix)]
pub const MAX_UNIX_SOCKET_PATH_BYTES: usize = if cfg!(any(
    target_os = "macos",
    target_os = "ios",
    target_os = "freebsd",
    target_os = "openbsd",
    target_os = "netbsd",
    target_os = "dragonfly"
)) {
    103
} else {
    107
};

#[cfg(unix)]
pub fn validate_unix_socket_path_len(socket_path: &Path) -> std::io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    let len = socket_path.as_os_str().as_bytes().len();
    if len > MAX_UNIX_SOCKET_PATH_BYTES {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            format!(
                "unix socket path ({len} bytes) exceeds platform sun_path limit ({MAX_UNIX_SOCKET_PATH_BYTES} bytes): {}",
                socket_path.display()
            ),
        ));
    }
    Ok(())
}

#[cfg(unix)]
pub(crate) fn current_unix_uid() -> std::io::Result<u32> {
    use std::os::unix::fs::MetadataExt;
    static CACHED_UID: OnceLock<u32> = OnceLock::new();
    if let Some(&uid) = CACHED_UID.get() {
        return Ok(uid);
    }
    #[cfg(target_os = "linux")]
    if let Ok(meta) = std::fs::metadata("/proc/self") {
        let uid = meta.uid();
        let _ = CACHED_UID.set(uid);
        return Ok(uid);
    }
    if let Ok(out) = std::process::Command::new("id")
        .arg("-u")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        && out.status.success()
        && let Ok(uid) = String::from_utf8_lossy(&out.stdout).trim().parse::<u32>()
    {
        let _ = CACHED_UID.set(uid);
        return Ok(uid);
    }
    let probe = std::env::temp_dir().join(format!(
        ".orbit-uid-probe-{}-{}",
        std::process::id(),
        ENDPOINT_TMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)?;
    let meta = file.metadata()?;
    drop(file);
    let _ = std::fs::remove_file(&probe);
    let uid = meta.uid();
    let _ = CACHED_UID.set(uid);
    Ok(uid)
}

/// Create (with mode `0700` on Unix) and verify a private directory: real directory (never a symlink),
/// owned by the current UID, and strictly mode `0700`.
pub fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
        let my_uid = current_unix_uid()?;
        match std::fs::symlink_metadata(dir) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        format!(
                            "refusing to use symlinked private directory: {}",
                            dir.display()
                        ),
                    ));
                }
                if !meta.is_dir() {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::InvalidInput,
                        format!(
                            "private directory path is not a directory: {}",
                            dir.display()
                        ),
                    ));
                }
                if meta.uid() != my_uid {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::PermissionDenied,
                        format!(
                            "private directory {} is owned by uid {}, expected {}",
                            dir.display(),
                            meta.uid(),
                            my_uid
                        ),
                    ));
                }
                if meta.permissions().mode() & 0o777 != 0o700 {
                    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
                }
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                let mut builder = std::fs::DirBuilder::new();
                builder.recursive(true).mode(0o700);
                if let Err(create_err) = builder.create(dir)
                    && create_err.kind() != std::io::ErrorKind::AlreadyExists
                {
                    return Err(create_err);
                }
            }
            Err(err) => return Err(err),
        }

        let meta = std::fs::symlink_metadata(dir)?;
        if meta.file_type().is_symlink()
            || !meta.is_dir()
            || meta.uid() != my_uid
            || meta.permissions().mode() & 0o777 != 0o700
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                format!(
                    "private directory {} failed security verification (symlink={}, dir={}, uid={}, mode={:o})",
                    dir.display(),
                    meta.file_type().is_symlink(),
                    meta.is_dir(),
                    meta.uid(),
                    meta.permissions().mode() & 0o777
                ),
            ));
        }
        Ok(())
    }
    #[cfg(not(unix))]
    {
        reject_if_symlink(dir)?;
        std::fs::create_dir_all(dir)?;
        crate::harden_private_dir(dir)
    }
}

/// Resolve a private shim socket path under `home_dir/shims/<filename>` or, if that exceeds the
/// platform's Unix `sun_path` limit, under a verified per-UID `0700` fallback directory (`os-<uid>`).
pub fn resolve_private_shim_socket_path(
    home_dir: &Path,
    filename: &str,
    home_tag: &str,
) -> std::io::Result<PathBuf> {
    let shims_dir = home_dir.join("shims");
    let primary = shims_dir.join(filename);
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        if primary.as_os_str().as_bytes().len() <= MAX_UNIX_SOCKET_PATH_BYTES {
            ensure_private_dir(&shims_dir)?;
            return Ok(primary);
        }
        let uid = current_unix_uid()?;
        let fallback_name = format!("{home_tag}_{filename}");
        let temp_candidate_dir = std::env::temp_dir().join(format!("os-{uid}"));
        let fallback_dir = if temp_candidate_dir
            .join(&fallback_name)
            .as_os_str()
            .as_bytes()
            .len()
            <= MAX_UNIX_SOCKET_PATH_BYTES
        {
            temp_candidate_dir
        } else {
            PathBuf::from("/tmp").join(format!("os-{uid}"))
        };
        ensure_private_dir(&fallback_dir)?;
        let final_path = fallback_dir.join(&fallback_name);
        validate_unix_socket_path_len(&final_path)?;
        Ok(final_path)
    }
    #[cfg(not(unix))]
    {
        let _ = home_tag;
        ensure_private_dir(&shims_dir)?;
        Ok(primary)
    }
}

pub(crate) fn ensure_shim_parent_dir(parent: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        let is_private_named = parent
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n == "shims" || n.starts_with("os-"));
        if is_private_named {
            return ensure_private_dir(parent);
        }
        match std::fs::metadata(parent) {
            Ok(meta) if meta.is_dir() => Ok(()),
            Ok(_) => Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                format!("shim parent is not a directory: {}", parent.display()),
            )),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => ensure_private_dir(parent),
            Err(err) => Err(err),
        }
    }
    #[cfg(not(unix))]
    {
        reject_if_symlink(parent)?;
        if parent.file_name().is_some_and(|n| n == "shims") || !parent.exists() {
            return ensure_private_dir(parent);
        }
        Ok(())
    }
}
