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

/// Returns `<system_root>\System32\WindowsPowerShell\v1.0\Modules` so internal Windows
/// PowerShell 5.1 subprocesses do not inherit PowerShell 7 (`pwsh`) `PSModulePath` entries
/// (which break module auto-loading with `CouldNotAutoloadMatchingModule` for `Get-Acl` /
/// `Microsoft.PowerShell.Security`).
pub fn windows_powershell5_modules_dir(system_root: &Path) -> PathBuf {
    system_root
        .join("System32")
        .join("WindowsPowerShell")
        .join("v1.0")
        .join("Modules")
}

/// Returns `true` when `program` refers to Windows PowerShell 5.1 (`powershell` /
/// `powershell.exe`), excluding PowerShell 7+ (`pwsh` / `pwsh.exe`).
pub fn is_windows_powershell5_program(program: &str) -> bool {
    let trimmed = program.trim();
    if trimmed.is_empty() {
        return false;
    }
    let basename = trimmed.rsplit(['/', '\\']).next().unwrap_or(trimmed);
    basename.eq_ignore_ascii_case("powershell.exe") || basename.eq_ignore_ascii_case("powershell")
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
            .env("PSModulePath", windows_powershell5_modules_dir(&root))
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

    #[test]
    fn windows_powershell5_helpers_match_only_ps5_and_build_inbox_modules_dir() {
        let dir = windows_powershell5_modules_dir(Path::new(r"C:\Windows"));
        let rendered = dir.to_string_lossy().replace('/', "\\");
        assert_eq!(
            rendered,
            r"C:\Windows\System32\WindowsPowerShell\v1.0\Modules"
        );
        for yes in [
            "powershell.exe",
            "POWERSHELL.EXE",
            "powershell",
            r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",
            "C:/Windows/System32/WindowsPowerShell/v1.0/PowerShell.exe",
        ] {
            assert!(is_windows_powershell5_program(yes), "expected true: {yes}");
        }
        for no in [
            "",
            "   ",
            "pwsh.exe",
            "pwsh",
            r"C:\Program Files\PowerShell\7\pwsh.exe",
            "cmd.exe",
            "powershell_ise.exe",
        ] {
            assert!(!is_windows_powershell5_program(no), "expected false: {no}");
        }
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

    #[cfg(windows)]
    #[test]
    fn harden_private_file_succeeds_with_poisoned_pwsh7_psmodulepath() -> io::Result<()> {
        const STAGE_ENV: &str = "ORBIT_TEST_SHIM_POISONED_PSMODULEPATH_STAGE";
        const TARGET_ENV: &str = "ORBIT_TEST_SHIM_POISONED_TARGET";
        if std::env::var(STAGE_ENV).as_deref() == Ok("child") {
            let poisoned = std::env::var_os("PSModulePath")
                .map(|v| v.to_string_lossy().into_owned())
                .unwrap_or_default();
            assert!(
                poisoned.contains("fake_ps7_modules"),
                "child must inherit poisoned PSModulePath: {poisoned}"
            );
            let target = PathBuf::from(
                std::env::var_os(TARGET_ENV)
                    .ok_or_else(|| io::Error::other("missing target path"))?,
            );
            harden_private_file(&target)?;
            return Ok(());
        }

        let dir = tempfile::tempdir()?;
        let fake_modules = dir.path().join("fake_ps7_modules");
        let fake_sec = fake_modules.join("Microsoft.PowerShell.Security");
        fs::create_dir_all(&fake_sec)?;
        fs::write(
            fake_sec.join("Microsoft.PowerShell.Security.psd1"),
            "@{ GUID = 'a94c8c7e-9810-47c0-b8af-65d89c14031f'; ModuleVersion = '7.0.0.0'; PowerShellVersion = '7.0'; CompatiblePSEditions = @('Core'); RootModule = 'Microsoft.PowerShell.Security.NonExistent.dll'; CmdletsToExport = @('Get-Acl', 'Set-Acl') }\r\n",
        )?;
        let target = dir.path().join("shim.sock");
        fs::write(&target, b"token")?;
        let root = std::env::var_os("SystemRoot")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
        let poisoned = format!(
            "{};{};{}",
            fake_modules.display(),
            r"C:\Program Files\PowerShell\7\Modules",
            windows_powershell5_modules_dir(&root).display()
        );
        // Negative control: raw Windows PowerShell 5.1 inheriting poisoned PSModulePath fails
        // Get-Acl with a module-loading error.
        let raw = std::process::Command::new(
            root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"),
        )
        .env("PSModulePath", &poisoned)
        .env("ORBIT_TEST_PATH", &target)
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            "$ErrorActionPreference='Stop'; $null = Get-Acl -LiteralPath $env:ORBIT_TEST_PATH",
        ])
        .output()?;
        let raw_stderr = String::from_utf8_lossy(&raw.stderr).to_ascii_lowercase();
        assert!(
            !raw.status.success()
                && (raw_stderr.contains("microsoft.powershell.security")
                    || raw_stderr.contains("couldnotautoloadmatchingmodule")
                    || raw_stderr.contains("powershellversion")),
            "expected raw unisolated powershell.exe to fail module auto-load under poisoned PSModulePath; status={:?}, stderr={}",
            raw.status,
            String::from_utf8_lossy(&raw.stderr)
        );

        let exe = std::env::current_exe()?;
        let child = std::process::Command::new(exe)
            .args([
                "--exact",
                "private::tests::harden_private_file_succeeds_with_poisoned_pwsh7_psmodulepath",
            ])
            .env(STAGE_ENV, "child")
            .env(TARGET_ENV, &target)
            .env("PSModulePath", &poisoned)
            .output()?;
        let stdout = String::from_utf8_lossy(&child.stdout);
        let stderr = String::from_utf8_lossy(&child.stderr);
        assert!(
            child.status.success() && stdout.contains("1 passed"),
            "isolated harden_private_file child failed under poisoned PSModulePath:\nstdout: {stdout}\nstderr: {stderr}"
        );
        Ok(())
    }
}
