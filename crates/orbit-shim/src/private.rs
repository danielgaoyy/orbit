//! Shared private filesystem operations for shim IPC and SQLite.
use std::{fs, io, os::unix::fs::MetadataExt, os::unix::fs::PermissionsExt, path::Path};

/// Reject symbolic links. A missing leaf is permitted for callers about to create it.
pub fn reject_if_symlink(path: &Path) -> io::Result<()> {
    let meta = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e),
    };
    if meta.file_type().is_symlink() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("refusing symlink: {}", path.display()),
        ));
    }
    Ok(())
}

pub fn harden_private_dir(path: &Path) -> io::Result<()> {
    harden_private_paths(&[(path, true)])
}

pub fn harden_private_file(path: &Path) -> io::Result<()> {
    harden_private_paths(&[(path, false)])
}

/// Harden one or more private directories/files in order (`0700` for directories, `0600` for files).
pub fn harden_private_paths(entries: &[(&Path, bool)]) -> io::Result<()> {
    if entries.is_empty() {
        return Ok(());
    }
    let uid = crate::transport::current_unix_uid()?;
    for &(path, dir) in entries {
        reject_if_symlink(path)?;
        let meta = fs::symlink_metadata(path)?;
        if (dir && !meta.is_dir()) || (!dir && !meta.is_file()) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unexpected private path type",
            ));
        }
        if meta.uid() != uid {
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
    Ok(())
}

/// Only for files just created with create_new.
pub(crate) fn harden_new_file(path: &Path) -> io::Result<()> {
    harden_private_file(path)
}

/// Replace a sibling file atomically via POSIX `rename` without unlinking the destination first.
pub fn atomic_replace_file(tmp: &Path, dst: &Path) -> io::Result<()> {
    fs::rename(tmp, dst)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn harden_private_paths_validates_types_and_handles_empty_batch() -> io::Result<()> {
        harden_private_paths(&[])?;
        let dir = tempfile::tempdir()?;
        let sub = dir.path().join("sub");
        fs::create_dir_all(&sub)?;
        let file = sub.join("secret.txt");
        fs::write(&file, b"secret")?;
        harden_private_paths(&[
            (dir.path(), true),
            (sub.as_path(), true),
            (file.as_path(), false),
            (file.as_path(), false),
        ])?;
        assert!(harden_private_paths(&[(file.as_path(), true)]).is_err());
        assert!(harden_private_paths(&[(sub.as_path(), false)]).is_err());
        Ok(())
    }
}
