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
    harden_private_paths(&[(path, true)])
}

pub fn harden_private_file(path: &Path) -> io::Result<()> {
    harden_private_paths(&[(path, false)])
}

#[cfg(any(windows, test))]
fn dedup_exact_acl_entries(entries: Vec<(PathBuf, bool)>) -> Vec<(PathBuf, bool)> {
    let mut out = Vec::with_capacity(entries.len());
    let mut seen = std::collections::HashSet::with_capacity(entries.len());
    for (path, dir) in entries {
        if seen.insert(path.clone()) {
            out.push((path, dir));
        }
    }
    out
}

/// Harden one or more private directories/files in order. On Windows, all entries are applied
/// in a single isolated Windows PowerShell 5.1 invocation to avoid repeated cold-start latency.
pub fn harden_private_paths(entries: &[(&Path, bool)]) -> io::Result<()> {
    if entries.is_empty() {
        return Ok(());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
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
    #[cfg(windows)]
    {
        let mut validated: Vec<(PathBuf, bool)> = Vec::with_capacity(entries.len());
        for &(path, dir) in entries {
            reject_if_symlink(path)?;
            let meta = fs::symlink_metadata(path)?;
            if (dir && !meta.is_dir()) || (!dir && !meta.is_file()) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "unexpected private path type",
                ));
            }
            let clean = strip_windows_verbatim_prefix(&std::path::absolute(path)?);
            validated.push((clean, dir));
        }
        let validated = dedup_exact_acl_entries(validated);
        apply_private_acl(&validated)
    }
    #[cfg(not(any(unix, windows)))]
    {
        for &(path, dir) in entries {
            reject_if_symlink(path)?;
            let meta = fs::symlink_metadata(path)?;
            if (dir && !meta.is_dir()) || (!dir && !meta.is_file()) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidInput,
                    "unexpected private path type",
                ));
            }
        }
        Ok(())
    }
}

/// Only for files just created with create_new, which cannot have stale explicit ACEs.
pub(crate) fn harden_new_file(path: &Path) -> io::Result<()> {
    harden_private_file(path)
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

#[cfg(any(windows, test))]
#[derive(serde::Serialize)]
struct AclBatchEntry<'a> {
    path: &'a str,
    dir: bool,
}

#[cfg(any(windows, test))]
fn encode_acl_batch_payload(entries: &[(PathBuf, bool)]) -> io::Result<Option<String>> {
    use base64::Engine as _;
    let mut payload = Vec::with_capacity(entries.len());
    for (path, dir) in entries {
        let Some(text) = path.to_str() else {
            return Ok(None);
        };
        payload.push(AclBatchEntry {
            path: text,
            dir: *dir,
        });
    }
    let json = serde_json::to_vec(&payload).map_err(io::Error::other)?;
    Ok(Some(base64::engine::general_purpose::STANDARD.encode(json)))
}

#[cfg(windows)]
const ACL_BATCH_CHUNK_SIZE: usize = 128;

#[cfg(windows)]
fn apply_private_acl(entries: &[(PathBuf, bool)]) -> io::Result<()> {
    use std::io::Write as _;
    use std::os::windows::process::CommandExt;
    if entries.is_empty() {
        return Ok(());
    }
    let root = std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
    let ps_exe = root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
    let build_ps5 = || {
        let mut cmd = std::process::Command::new(&ps_exe);
        cmd.creation_flags(crate::process::WIN_CREATE_NO_WINDOW)
            .env("PSModulePath", windows_powershell5_modules_dir(&root))
            .env("ORBIT_ACL_SERVICE", "registered-orbit-daemon")
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                include_str!("private_acl.ps1"),
            ]);
        cmd
    };
    let run_single = |path: &Path| -> io::Result<()> {
        let out = build_ps5()
            .env_remove("ORBIT_ACL_PATHS_B64")
            .env("ORBIT_ACL_PATH", path)
            .output()?;
        if !out.status.success() {
            return Err(io::Error::other(format!(
                "cannot secure {}: {}",
                path.display(),
                String::from_utf8_lossy(&out.stderr)
            )));
        }
        Ok(())
    };
    for chunk in entries.chunks(ACL_BATCH_CHUNK_SIZE) {
        if chunk.len() == 1 {
            run_single(&chunk[0].0)?;
            continue;
        }
        let Some(encoded) = encode_acl_batch_payload(chunk)? else {
            for (path, _) in chunk {
                run_single(path)?;
            }
            continue;
        };
        let mut child = build_ps5()
            .env_remove("ORBIT_ACL_PATH")
            .env("ORBIT_ACL_PATHS_B64", "stdin")
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()?;
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| io::Error::other("missing stdin pipe for ACL hardening"))?;
        let (write_res, out_res) = std::thread::scope(|s| {
            let writer = s.spawn(move || {
                let res = stdin.write_all(encoded.as_bytes());
                drop(stdin);
                res
            });
            let out = child.wait_with_output();
            let write = writer
                .join()
                .unwrap_or_else(|_| Err(io::Error::other("ACL stdin writer panicked")));
            (write, out)
        });
        let out = out_res?;
        if !out.status.success() {
            return Err(io::Error::other(format!(
                "cannot secure {} private path(s): {}",
                chunk.len(),
                String::from_utf8_lossy(&out.stderr)
            )));
        }
        write_res?;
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

    #[test]
    fn encode_acl_batch_payload_round_trips_unicode_and_special_chars() -> io::Result<()> {
        use base64::Engine as _;
        let entries = vec![
            (PathBuf::from(r"C:\Users\张 伟\O'Brien\.orbit"), true),
            (
                PathBuf::from(r#"C:\Users\张 伟\O'Brien\.orbit\pairing-secret"#),
                false,
            ),
        ];
        let encoded = encode_acl_batch_payload(&entries)?
            .ok_or_else(|| io::Error::other("expected UTF-8 batch payload"))?;
        let raw = base64::engine::general_purpose::STANDARD
            .decode(encoded)
            .map_err(io::Error::other)?;
        let decoded: serde_json::Value = serde_json::from_slice(&raw).map_err(io::Error::other)?;
        let arr = decoded
            .as_array()
            .ok_or_else(|| io::Error::other("expected JSON array"))?;
        assert_eq!(arr.len(), 2);
        assert_eq!(arr[0]["path"], r"C:\Users\张 伟\O'Brien\.orbit");
        assert_eq!(arr[0]["dir"], true);
        assert_eq!(
            arr[1]["path"],
            r#"C:\Users\张 伟\O'Brien\.orbit\pairing-secret"#
        );
        assert_eq!(arr[1]["dir"], false);
        Ok(())
    }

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

    #[cfg(windows)]
    #[test]
    fn harden_private_paths_batches_dirs_and_files_and_strips_everyone() -> io::Result<()> {
        let dir = tempfile::tempdir()?;
        let shims = dir.path().join("shims");
        fs::create_dir_all(&shims)?;
        let f1 = dir.path().join("host-keypair.json");
        let f2 = dir.path().join("pairing-secret");
        let f3 = dir.path().join("mcp-token");
        let root = std::env::var_os("SystemRoot")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
        let icacls = root.join(r"System32\icacls.exe");
        for f in [&f1, &f2, &f3] {
            fs::write(f, b"secret")?;
            let grant = std::process::Command::new(&icacls)
                .arg(f)
                .args(["/grant", "*S-1-1-0:F"])
                .output()?;
            assert!(grant.status.success());
        }
        harden_private_paths(&[
            (dir.path(), true),
            (shims.as_path(), true),
            (f1.as_path(), false),
            (f2.as_path(), false),
            (f3.as_path(), false),
            (f2.as_path(), false),
        ])?;
        for target in [
            dir.path(),
            shims.as_path(),
            f1.as_path(),
            f2.as_path(),
            f3.as_path(),
        ] {
            let check = std::process::Command::new(
                root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"),
            )
            .env("PSModulePath", windows_powershell5_modules_dir(&root))
            .env("ORBIT_TEST_PATH", target)
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "$ErrorActionPreference='Stop'; $a = Get-Acl -LiteralPath $env:ORBIT_TEST_PATH; if (!$a.AreAccessRulesProtected -or $a.Sddl.Contains(';;;WD)')) { exit 1 }",
            ])
            .output()?;
            assert!(
                check.status.success(),
                "expected protected ACL without Everyone on {}: {}",
                target.display(),
                String::from_utf8_lossy(&check.stderr)
            );
        }
        assert!(harden_private_paths(&[(f1.as_path(), true)]).is_err());
        assert!(harden_private_paths(&[(shims.as_path(), false)]).is_err());
        Ok(())
    }

    #[test]
    fn dedup_exact_acl_entries_preserves_distinct_case_paths() {
        let deduped = dedup_exact_acl_entries(vec![
            (PathBuf::from(r"C:\data\Profile.db"), false),
            (PathBuf::from(r"C:\data\profile.db"), false),
            (PathBuf::from(r"C:\data\Profile.db"), false),
        ]);
        assert_eq!(
            deduped,
            vec![
                (PathBuf::from(r"C:\data\Profile.db"), false),
                (PathBuf::from(r"C:\data\profile.db"), false),
            ]
        );
    }

    #[cfg(windows)]
    #[test]
    fn private_acl_ps1_validates_ps5_batch_payloads_strictly() -> io::Result<()> {
        use base64::Engine as _;
        use std::io::Write as _;
        let dir = tempfile::tempdir()?;
        let sub = dir.path().join("sub");
        fs::create_dir_all(&sub)?;
        let f1 = dir.path().join("single.txt");
        let f2 = dir.path().join("multi.txt");
        fs::write(&f1, b"a")?;
        fs::write(&f2, b"b")?;

        let root = std::env::var_os("SystemRoot")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .ok_or_else(|| io::Error::other("missing SystemRoot"))?;
        let ps_exe = root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe");

        let run_batch_raw =
            |raw_json: &str, also_set_single: bool| -> io::Result<std::process::Output> {
                let encoded = base64::engine::general_purpose::STANDARD.encode(raw_json.as_bytes());
                let mut cmd = std::process::Command::new(&ps_exe);
                cmd.env("PSModulePath", windows_powershell5_modules_dir(&root))
                    .env("ORBIT_ACL_PATHS_B64", "stdin")
                    .env("ORBIT_ACL_SERVICE", "registered-orbit-daemon")
                    .args([
                        "-NoProfile",
                        "-NonInteractive",
                        "-Command",
                        include_str!("private_acl.ps1"),
                    ])
                    .stdin(std::process::Stdio::piped())
                    .stdout(std::process::Stdio::piped())
                    .stderr(std::process::Stdio::piped());
                if also_set_single {
                    cmd.env("ORBIT_ACL_PATH", &f1);
                } else {
                    cmd.env_remove("ORBIT_ACL_PATH");
                }
                let mut child = cmd.spawn()?;
                let mut stdin = child
                    .stdin
                    .take()
                    .ok_or_else(|| io::Error::other("missing stdin"))?;
                let (write_res, out_res) = std::thread::scope(|s| {
                    let writer = s.spawn(move || {
                        let res = stdin.write_all(encoded.as_bytes());
                        drop(stdin);
                        res
                    });
                    let out = child.wait_with_output();
                    let write = writer
                        .join()
                        .unwrap_or_else(|_| Err(io::Error::other("writer panicked")));
                    (write, out)
                });
                let out = out_res?;
                let _ = write_res;
                Ok(out)
            };

        // 1. Empty JSON array rejected
        let empty = run_batch_raw("[]", false)?;
        assert!(!empty.status.success(), "empty batch array must fail");

        // 2. Non-array JSON object rejected
        let non_array_json = serde_json::json!({
            "path": strip_windows_verbatim_prefix(&std::path::absolute(&f1)?).to_string_lossy(),
            "dir": false,
        })
        .to_string();
        let non_array = run_batch_raw(&non_array_json, false)?;
        assert!(!non_array.status.success(), "non-array JSON root must fail");

        // 3. Missing `dir` property in batch mode rejected
        let missing_dir_json = serde_json::json!([{
            "path": strip_windows_verbatim_prefix(&std::path::absolute(&f1)?).to_string_lossy(),
        }])
        .to_string();
        let missing_dir = run_batch_raw(&missing_dir_json, false)?;
        assert!(
            !missing_dir.status.success(),
            "missing dir flag in batch must fail"
        );

        // 4. Ambiguous single + batch env vars rejected
        let single_elem_json = serde_json::json!([{
            "path": strip_windows_verbatim_prefix(&std::path::absolute(&f1)?).to_string_lossy(),
            "dir": false,
        }])
        .to_string();
        let ambiguous = run_batch_raw(&single_elem_json, true)?;
        assert!(
            !ambiguous.status.success(),
            "ambiguous ACL inputs must fail"
        );

        // 5. Single-element JSON array in PowerShell 5.1 succeeds
        let single_ok = run_batch_raw(&single_elem_json, false)?;
        assert!(
            single_ok.status.success(),
            "single-element batch must succeed in PS 5.1: {}",
            String::from_utf8_lossy(&single_ok.stderr)
        );

        // 6. Multi-element mixed dir + file array in PowerShell 5.1 succeeds
        let multi_json = serde_json::json!([
            {
                "path": strip_windows_verbatim_prefix(&std::path::absolute(&sub)?).to_string_lossy(),
                "dir": true,
            },
            {
                "path": strip_windows_verbatim_prefix(&std::path::absolute(&f1)?).to_string_lossy(),
                "dir": false,
            },
            {
                "path": strip_windows_verbatim_prefix(&std::path::absolute(&f2)?).to_string_lossy(),
                "dir": false,
            }
        ])
        .to_string();
        let multi_ok = run_batch_raw(&multi_json, false)?;
        assert!(
            multi_ok.status.success(),
            "multi-element mixed batch must succeed in PS 5.1: {}",
            String::from_utf8_lossy(&multi_ok.stderr)
        );
        Ok(())
    }
}
