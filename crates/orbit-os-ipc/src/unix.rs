//! Unix Domain Socket (`$ORBIT_HOME/run/daemon.sock`) listener, atomic `0600` temp-bind + `rename`
//! publication, inode-guarded RAII cleanup, and `SO_PEERCRED` / `getpeereid` UID verification.

use std::fs;
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

use rand::RngCore;
use tokio::net::{UnixListener, UnixStream};

use crate::{IpcError, resolve_unix_socket_path};

/// Maximum conservative Unix `sun_path` byte budget (macOS `sockaddr_un.sun_path` is 104 bytes;
/// Linux is 108 bytes). Reserve 1 byte for trailing NUL.
const MAX_UNIX_SUN_PATH_BYTES: usize = 103;

/// Verify that `dir` is a real directory (not a symlink), owned by the effective UID, and mode `0700`.
fn ensure_hardened_run_dir(orbit_home: &Path) -> Result<PathBuf, IpcError> {
    if orbit_home.exists() {
        let home_meta = fs::symlink_metadata(orbit_home)?;
        if home_meta.file_type().is_symlink() {
            return Err(IpcError::SecurityViolation(format!(
                "refusing symlinked ORBIT_HOME directory: {}",
                orbit_home.display()
            )));
        }
    } else {
        fs::create_dir_all(orbit_home)?;
        fs::set_permissions(orbit_home, fs::Permissions::from_mode(0o700))?;
    }

    let run_dir = orbit_home.join("run");
    if !run_dir.exists() {
        fs::create_dir(&run_dir)?;
    }
    let sym_meta = fs::symlink_metadata(&run_dir)?;
    if sym_meta.file_type().is_symlink() || !sym_meta.is_dir() {
        return Err(IpcError::SecurityViolation(format!(
            "refusing non-directory or symlinked IPC run directory: {}",
            run_dir.display()
        )));
    }
    fs::set_permissions(&run_dir, fs::Permissions::from_mode(0o700))?;

    let verified = fs::symlink_metadata(&run_dir)?;
    let euid = current_euid();
    if verified.uid() != euid {
        return Err(IpcError::PeerUidMismatch {
            expected: euid,
            actual: verified.uid(),
        });
    }
    if (verified.mode() & 0o077) != 0 {
        return Err(IpcError::SecurityViolation(format!(
            "IPC run directory {} has group/other permissions {:o}",
            run_dir.display(),
            verified.mode() & 0o777
        )));
    }
    Ok(run_dir)
}

fn current_euid() -> u32 {
    // SAFETY: `libc::geteuid()` takes no arguments, touches no memory, and cannot fail.
    unsafe { libc::geteuid() as u32 }
}

/// Extract and verify the peer effective UID of a connected `UnixStream`.
pub(crate) fn verify_peer_same_uid(stream: &UnixStream) -> Result<(), IpcError> {
    let fd = stream.as_raw_fd();
    let expected_uid = current_euid();

    #[cfg(any(target_os = "linux", target_os = "android"))]
    let actual_uid = {
        let mut cred = libc::ucred {
            pid: 0,
            uid: u32::MAX,
            gid: u32::MAX,
        };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        // SAFETY: `fd` is a valid live `UnixStream` file descriptor borrowed for this scope,
        // `cred` is properly aligned stack storage of exact size `len`, and we verify both the
        // return code and output `len` before reading `cred.uid`.
        let rc = unsafe {
            libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_PEERCRED,
                (&raw mut cred).cast::<libc::c_void>(),
                &raw mut len,
            )
        };
        if rc != 0 || (len as usize) != std::mem::size_of::<libc::ucred>() {
            return Err(IpcError::Io(io::Error::last_os_error()));
        }
        cred.uid
    };

    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    let actual_uid = {
        let mut uid: libc::uid_t = libc::uid_t::MAX;
        let mut gid: libc::gid_t = libc::gid_t::MAX;
        // SAFETY: `fd` is a valid live `UnixStream` file descriptor and `uid`/`gid` are valid
        // mutable stack pointers on macOS/BSD.
        let rc = unsafe { libc::getpeereid(fd, &raw mut uid, &raw mut gid) };
        if rc != 0 {
            return Err(IpcError::Io(io::Error::last_os_error()));
        }
        uid as u32
    };

    if actual_uid != expected_uid {
        return Err(IpcError::PeerUidMismatch {
            expected: expected_uid,
            actual: actual_uid,
        });
    }
    Ok(())
}

pub struct OsIpcListener {
    listener: UnixListener,
    final_path: PathBuf,
    bound_dev: u64,
    bound_ino: u64,
}

impl OsIpcListener {
    /// Atomically bind `$ORBIT_HOME/run/.daemon.sock.tmp.<pid>.<rand>` with `0600` permissions
    /// and publish via `rename` to `$ORBIT_HOME/run/daemon.sock` so no unhardened window or
    /// pre-unlink race exists.
    pub fn bind(orbit_home: &Path) -> Result<Self, IpcError> {
        let run_dir = ensure_hardened_run_dir(orbit_home)?;
        let final_path = resolve_unix_socket_path(orbit_home);
        let mut nonce = [0u8; 4];
        rand::rng().fill_bytes(&mut nonce);
        // Short 11-byte temp name (`.s.<8hex>`, identical length to `daemon.sock`) so nested macOS
        // paths near the 104-byte `sun_path` ceiling never falsely fail with `PathTooLong`.
        let tmp_name = format!(
            ".s.{:02x}{:02x}{:02x}{:02x}",
            nonce[0], nonce[1], nonce[2], nonce[3]
        );
        let tmp_path = run_dir.join(tmp_name);

        if tmp_path.as_os_str().len() > MAX_UNIX_SUN_PATH_BYTES
            || final_path.as_os_str().len() > MAX_UNIX_SUN_PATH_BYTES
        {
            return Err(IpcError::PathTooLong(final_path.display().to_string()));
        }

        let _ = fs::remove_file(&tmp_path);
        // Temporarily tighten process umask or immediately enforce `0600` inside the `0700`
        // directory (which already blocks all other users from traversing `run_dir`) before
        // publishing to `final_path`.
        let listener = UnixListener::bind(&tmp_path)?;
        if let Err(err) = fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600)) {
            let _ = fs::remove_file(&tmp_path);
            return Err(IpcError::Io(err));
        }
        let meta = match fs::symlink_metadata(&tmp_path) {
            Ok(m) => m,
            Err(err) => {
                let _ = fs::remove_file(&tmp_path);
                return Err(IpcError::Io(err));
            }
        };
        if let Err(err) = fs::rename(&tmp_path, &final_path) {
            let _ = fs::remove_file(&tmp_path);
            return Err(IpcError::Io(err));
        }

        Ok(Self {
            listener,
            final_path,
            bound_dev: meta.dev(),
            bound_ino: meta.ino(),
        })
    }

    pub fn endpoint_display(&self) -> String {
        self.final_path.display().to_string()
    }

    pub async fn accept_raw(&self) -> Result<UnixStream, IpcError> {
        let (stream, _) = self.listener.accept().await?;
        verify_peer_same_uid(&stream)?;
        Ok(stream)
    }
}

impl Drop for OsIpcListener {
    fn drop(&mut self) {
        if let Ok(meta) = fs::symlink_metadata(&self.final_path)
            && meta.dev() == self.bound_dev
            && meta.ino() == self.bound_ino
        {
            let _ = fs::remove_file(&self.final_path);
        }
    }
}

pub(crate) async fn connect_raw(orbit_home: &Path) -> Result<UnixStream, IpcError> {
    let sock_path = resolve_unix_socket_path(orbit_home);
    if sock_path.as_os_str().len() > MAX_UNIX_SUN_PATH_BYTES {
        return Err(IpcError::PathTooLong(sock_path.display().to_string()));
    }
    let meta = fs::symlink_metadata(&sock_path)?;
    if meta.file_type().is_symlink() {
        return Err(IpcError::SecurityViolation(format!(
            "refusing symlinked daemon socket: {}",
            sock_path.display()
        )));
    }
    let euid = current_euid();
    if meta.uid() != euid {
        return Err(IpcError::PeerUidMismatch {
            expected: euid,
            actual: meta.uid(),
        });
    }
    let stream = UnixStream::connect(&sock_path).await?;
    verify_peer_same_uid(&stream)?;
    Ok(stream)
}
