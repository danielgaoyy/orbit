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
    let paths = path.ancestors().filter(|p| !p.as_os_str().is_empty());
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
    harden(path, true, false)
}

pub fn harden_private_file(path: &Path) -> io::Result<()> {
    harden(path, false, false)
}

/// Only for files just created with create_new, which cannot have stale explicit ACEs.
pub(crate) fn harden_new_file(path: &Path) -> io::Result<()> {
    harden(path, false, true)
}

fn harden(path: &Path, dir: bool, fresh: bool) -> io::Result<()> {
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
    windows_acl::apply(path, dir, &meta, fresh)?;
    #[cfg(not(windows))]
    let _ = fresh;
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
mod windows_acl {
    use super::*;
    use std::{
        collections::HashMap,
        os::windows::{fs::MetadataExt, process::CommandExt},
        process::Command,
        sync::{LazyLock, Mutex, OnceLock},
        time::{Duration, Instant},
    };

    fn system_tool(name: &str) -> io::Result<Command> {
        let root = std::env::var_os("SystemRoot")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
        let mut cmd = Command::new(root.join("System32").join(name));
        cmd.creation_flags(crate::process::WIN_CREATE_NO_WINDOW);
        Ok(cmd)
    }

    fn user_sid() -> io::Result<String> {
        static SID: OnceLock<String> = OnceLock::new();
        if let Some(sid) = SID.get() {
            return Ok(sid.clone());
        }
        let output = system_tool("whoami.exe")?
            .args(["/user", "/fo", "csv", "/nh"])
            .output()?;
        let raw = String::from_utf8_lossy(&output.stdout);
        let sid = raw
            .trim()
            .rsplit(',')
            .next()
            .unwrap_or_default()
            .trim_matches('"');
        if !output.status.success()
            || !sid.starts_with("S-1-")
            || !sid.bytes().skip(2).all(|b| b.is_ascii_digit() || b == b'-')
        {
            return Err(io::Error::other("cannot determine current Windows SID"));
        }
        Ok(SID.get_or_init(|| sid.to_owned()).clone())
    }

    type Cache = HashMap<PathBuf, (u64, Instant)>;
    static DIRS: LazyLock<Mutex<Cache>> = LazyLock::new(Default::default);

    pub(super) fn apply(
        path: &Path,
        dir: bool,
        meta: &fs::Metadata,
        fresh: bool,
    ) -> io::Result<()> {
        let path = std::path::absolute(path)?;
        let created = meta.creation_time();
        if dir
            && DIRS.lock().is_ok_and(|cache| {
                cache.get(&path).is_some_and(|(stamp, time)| {
                    *stamp == created && time.elapsed() < Duration::from_secs(30)
                })
            })
        {
            return Ok(());
        }
        if let Err(err) = lock_down(&path, dir, fresh) {
            eprintln!(
                "warning: cannot secure {} via icacls: {err}",
                path.display()
            );
            return Err(err);
        }
        if dir && let Ok(mut cache) = DIRS.lock() {
            cache.retain(|_, (_, time)| time.elapsed() < Duration::from_secs(30));
            cache.insert(path, (created, Instant::now()));
        }
        Ok(())
    }

    fn lock_down(path: &Path, dir: bool, fresh: bool) -> io::Result<()> {
        let sid = user_sid()?;
        let target = strip_windows_verbatim_prefix(path);
        let mut cmd = system_tool("icacls.exe")?;
        let acl;
        if fresh {
            cmd.arg(&target).args(["/inheritance:r", "/grant:r"]).args([
                format!("*{sid}:F"),
                "*S-1-5-18:F".into(),
                "*S-1-5-32-544:F".into(),
            ]);
        } else {
            // /grant:r replaces only named trustees. On existing objects replace
            // the entire DACL via icacls's UTF-16 /restore format. D:P disables
            // inheritance without briefly opening the file to its parent ACL.
            use std::io::Write;
            let parent = target
                .parent()
                .ok_or_else(|| io::Error::other("cannot secure volume root"))?;
            let name = target
                .file_name()
                .and_then(|n| n.to_str())
                .filter(|n| !n.contains(['\r', '\n']))
                .ok_or_else(|| io::Error::other("invalid ACL target"))?;
            let flags = if dir { "OICI" } else { "" };
            let text = format!(
                "\u{feff}{name}\r\nD:P(A;{flags};FA;;;{sid})(A;{flags};FA;;;SY)(A;{flags};FA;;;BA)\r\n"
            );
            let mut file = tempfile::NamedTempFile::new()?;
            file.write_all(
                &text
                    .encode_utf16()
                    .flat_map(u16::to_le_bytes)
                    .collect::<Vec<_>>(),
            )?;
            acl = file.into_temp_path();
            cmd.arg(parent)
                .arg("/restore")
                .arg(strip_windows_verbatim_prefix(&acl));
        }
        let output = cmd.args(["/L", "/Q"]).output()?;
        if !output.status.success() {
            return Err(io::Error::other(format!(
                "icacls returned {}",
                output.status
            )));
        }
        Ok(())
    }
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
