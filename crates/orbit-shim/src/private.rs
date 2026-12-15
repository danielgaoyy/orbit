//! Shared private filesystem operations for shim IPC and SQLite.
use std::{
    fs, io,
    path::{Path, PathBuf},
};

/// Convert drive and UNC verbatim paths for Windows tools that reject extended syntax.
pub fn strip_windows_verbatim_prefix(path: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::{OsStrExt, OsStringExt};
        use std::path::{Component, Prefix};
        if let Some(Component::Prefix(prefix)) = path.components().next() {
            let wide = path.as_os_str().encode_wide();
            let clean: Vec<_> = match prefix.kind() {
                Prefix::VerbatimDisk(_) => wide.skip(4).collect(),
                Prefix::VerbatimUNC(_, _) => r"\\".encode_utf16().chain(wide.skip(8)).collect(),
                _ => return path.to_owned(),
            };
            return std::ffi::OsString::from_wide(&clean).into();
        }
    }
    path.to_owned()
}

/// Reject links (including directory junctions and other Windows reparse points).
/// A missing leaf is permitted for callers about to create it.
pub fn reject_if_symlink(path: &Path) -> io::Result<()> {
    #[cfg(windows)]
    let paths = path
        .ancestors()
        .filter(|p| !p.as_os_str().is_empty())
        .collect::<Vec<_>>()
        .into_iter()
        .rev();
    #[cfg(not(windows))]
    let paths = std::iter::once(path);
    for p in paths {
        let meta = match fs::symlink_metadata(p) {
            Ok(m) => m,
            Err(e) if e.kind() == io::ErrorKind::NotFound => continue,
            Err(e) => return Err(e),
        };
        #[cfg(windows)]
        let reparse = {
            use std::os::windows::fs::MetadataExt;
            meta.file_attributes() & 0x400 != 0
        };
        #[cfg(not(windows))]
        let reparse = false;
        if meta.file_type().is_symlink() || reparse {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("refusing symlink or reparse point: {}", p.display()),
            ));
        }
    }
    Ok(())
}

pub fn harden_private_dir(path: &Path) -> io::Result<()> {
    harden(path, true)
}

pub fn harden_private_file(path: &Path) -> io::Result<()> {
    harden(path, false)
}

/// Only for files just created with create_new, which cannot have stale explicit ACEs.
pub(crate) fn harden_new_file(path: &Path) -> io::Result<()> {
    harden(path, false)
}

fn harden(path: &Path, dir: bool) -> io::Result<()> {
    reject_if_symlink(path)?;
    let meta = fs::symlink_metadata(path)?;
    if (dir && !meta.is_dir()) || (!dir && !meta.is_file()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "unexpected private path type",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        if meta.uid() != crate::transport::current_unix_uid()? {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "private path owner mismatch",
            ));
        }
        fs::set_permissions(
            path,
            fs::Permissions::from_mode(if dir { 0o700 } else { 0o600 }),
        )?;
    }
    #[cfg(windows)]
    apply_private_acl(path)?;
    Ok(())
}

/// Replace a sibling file without ever unlinking the destination first.
pub fn atomic_replace_file(tmp: &Path, dst: &Path) -> io::Result<()> {
    #[cfg(windows)]
    return retry_replace(|| fs::rename(tmp, dst));
    #[cfg(not(windows))]
    fs::rename(tmp, dst)
}

#[cfg(any(windows, test))]
fn retry_replace(mut replace: impl FnMut() -> io::Result<()>) -> io::Result<()> {
    for delay in [5, 10, 20, 40, 80] {
        match replace() {
            Err(e)
                if e.kind() == io::ErrorKind::PermissionDenied
                    || matches!(e.raw_os_error(), Some(5 | 32 | 33)) =>
            {
                std::thread::sleep(std::time::Duration::from_millis(delay))
            }
            result => return result,
        }
    }
    replace()
}

#[cfg(windows)]
fn apply_private_acl(path: &Path) -> io::Result<()> {
    use std::os::windows::process::CommandExt;
    let root = std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
    let out =
        std::process::Command::new(root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
            .creation_flags(crate::process::WIN_CREATE_NO_WINDOW)
            .env(
                "ORBIT_ACL_PATH",
                strip_windows_verbatim_prefix(&std::path::absolute(path)?),
            )
            .env("ORBIT_ACL_SERVICE", "registered-orbit-daemon")
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                include_str!("private_acl.ps1"),
            ])
            .output()?;
    if !out.status.success() {
        return Err(io::Error::other(format!(
            "cannot secure {}: {}",
            path.display(),
            String::from_utf8_lossy(&out.stderr)
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn retry_sharing_conflicts_only() {
        let mut calls = 0;
        let result = retry_replace(|| {
            calls += 1;
            if calls <= 2 {
                Err(io::Error::from_raw_os_error(32))
            } else {
                Ok(())
            }
        });
        assert!(result.is_ok());
        assert_eq!(calls, 3);
        assert!(
            retry_replace(|| {
                calls += 1;
                Err(io::ErrorKind::InvalidInput.into())
            })
            .is_err()
        );
        assert_eq!(calls, 4);
    }

    #[cfg(windows)]
    #[test]
    fn clean_drive_and_unc() {
        for (raw, clean) in [
            (r"\\?\C:\路径", r"C:\路径"),
            (r"\\?\UNC\host\share\file", r"\\host\share\file"),
        ] {
            assert_eq!(
                strip_windows_verbatim_prefix(Path::new(raw)),
                Path::new(clean)
            );
        }
    }
}
