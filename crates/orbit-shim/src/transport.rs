//! Unix Domain Socket Shim IPC transport plus private directory (`0700`) and socket path
//! validation helpers.

use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering};

use crate::reject_if_symlink;

pub type ShimStream = tokio::net::UnixStream;
pub type ShimReadHalf = tokio::net::unix::OwnedReadHalf;
pub type ShimWriteHalf = tokio::net::unix::OwnedWriteHalf;

static UID_PROBE_SEQ: AtomicU64 = AtomicU64::new(1);
pub(crate) static ENDPOINT_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Unix Domain Socket Shim IPC listener.
pub struct ShimListener {
    inner: tokio::net::UnixListener,
}

impl ShimListener {
    pub async fn bind(socket_path: &Path) -> std::io::Result<Self> {
        validate_unix_socket_path_len(socket_path)?;
        if let Some(parent) = socket_path.parent() {
            ensure_shim_parent_dir(parent)?;
        }
        reject_if_symlink(socket_path)?;
        let inner = tokio::net::UnixListener::bind(socket_path)?;
        std::fs::set_permissions(socket_path, std::fs::Permissions::from_mode(0o600))?;
        Ok(Self { inner })
    }

    pub async fn accept(&self) -> std::io::Result<ShimStream> {
        let (stream, _) = self.inner.accept().await?;
        Ok(stream)
    }
}

pub(crate) async fn connect_shim_stream(socket_path: &Path) -> std::io::Result<ShimStream> {
    tokio::net::UnixStream::connect(socket_path).await
}

pub(crate) fn prepare_socket_path(socket_path: &Path) -> Result<(), std::io::Error> {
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

pub fn validate_unix_socket_path_len(socket_path: &Path) -> std::io::Result<()> {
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

pub(crate) fn current_unix_uid() -> std::io::Result<u32> {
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
        UID_PROBE_SEQ.fetch_add(1, Ordering::Relaxed)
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

/// Create (with mode `0700`) and verify a private directory: real directory (never a symlink),
/// owned by the current UID, and strictly mode `0700`.
pub fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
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

/// Resolve a private shim socket path under `home_dir/shims/<filename>` or, if that exceeds the
/// platform's Unix `sun_path` limit, under a verified per-UID `0700` fallback directory (`os-<uid>`).
pub fn resolve_private_shim_socket_path(
    home_dir: &Path,
    filename: &str,
    home_tag: &str,
) -> std::io::Result<PathBuf> {
    let shims_dir = home_dir.join("shims");
    let primary = shims_dir.join(filename);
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

pub(crate) fn ensure_shim_parent_dir(parent: &Path) -> std::io::Result<()> {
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
