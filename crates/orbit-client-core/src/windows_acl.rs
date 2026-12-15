//! Private Windows files shared by the desktop client and CLI.
use std::{
    fs,
    io::{self, Write},
    os::windows::{fs::MetadataExt, process::CommandExt},
    path::{Path, PathBuf},
    process::Command,
};

fn system_root() -> PathBuf {
    std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| PathBuf::from(r"C:\Windows"))
}

fn system_tool(name: &str) -> Command {
    let mut command = Command::new(system_root().join("System32").join(name));
    command.creation_flags(0x0800_0000);
    command
}

/// Build a headless Windows PowerShell 5.1 (`powershell.exe`) command that overrides
/// `PSModulePath` to `%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules` so inherited
/// PowerShell 7 (`pwsh`) entries cannot poison module auto-loading.
pub fn powershell5_command() -> Command {
    let root = system_root();
    let mut command = Command::new(root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe"));
    command.creation_flags(0x0800_0000).env(
        "PSModulePath",
        root.join(r"System32\WindowsPowerShell\v1.0\Modules"),
    );
    command
}

pub fn user_sid() -> io::Result<String> {
    let out = system_tool("whoami.exe")
        .args(["/user", "/fo", "csv", "/nh"])
        .output()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let sid = text
        .trim()
        .rsplit(',')
        .next()
        .unwrap_or_default()
        .trim_matches('"');
    if !out.status.success()
        || !sid.starts_with("S-1-")
        || !sid.chars().skip(2).all(|c| c.is_ascii_digit() || c == '-')
    {
        return Err(io::Error::other("cannot determine current user SID"));
    }
    Ok(sid.to_owned())
}

pub fn reject_links(path: &Path) -> io::Result<()> {
    for p in path
        .ancestors()
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .filter(|p| !p.as_os_str().is_empty())
    {
        match p.symlink_metadata() {
            Ok(m) if m.file_attributes() & 0x400 != 0 => {
                return Err(io::Error::other("refusing private reparse point"));
            }
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => (),
        }
    }
    Ok(())
}

pub fn restrict_path(path: &Path, dir: bool, service: &str) -> io::Result<()> {
    if !matches!(
        service,
        "" | "orbit-daemon"
            | "orbit-relay"
            | "revoke-orbit-daemon"
            | "revoke-orbit-relay"
            | "registered-orbit-daemon"
    ) {
        return Err(io::Error::other("invalid Orbit service role"));
    }
    let path = std::path::absolute(path)?;
    reject_links(&path)?;
    let meta = path.symlink_metadata()?;
    if (dir && !meta.is_dir()) || (!dir && !meta.is_file()) {
        return Err(io::Error::other("unexpected private path type"));
    }
    let out = powershell5_command()
        .env("ORBIT_ACL_PATH", &path)
        .env("ORBIT_ACL_SERVICE", service)
        .args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            include_str!("../../orbit-shim/src/private_acl.ps1"),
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

pub fn restrict_file(path: &Path, service: bool) -> io::Result<()> {
    restrict_path(
        path,
        false,
        if service {
            "registered-orbit-daemon"
        } else {
            ""
        },
    )
}

pub fn secure_identity(home: &Path) -> io::Result<()> {
    for name in ["pairing-secret", "host-keypair.json", "mcp-token"] {
        let path = home.join(name);
        if path.try_exists()? {
            restrict_file(&path, true)?;
        }
    }
    Ok(())
}

pub fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::other("missing parent"))?;
    reject_links(path)?;
    fs::create_dir_all(parent)?;
    restrict_path(parent, true, "registered-orbit-daemon")?;
    let tmp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    let mut file = fs::File::create_new(&tmp)?;
    let result = (|| {
        restrict_path(&tmp, false, "registered-orbit-daemon")?;
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(tmp);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn marker_alone_cannot_grant_identity_access() -> io::Result<()> {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir_all(&dir)?;
        fs::write(dir.join("orbit-daemon.supervisor"), "scm")?;
        let file = dir.join("pairing-secret");
        fs::write(&file, "secret")?;
        secure_identity(&dir)?;
        let check = powershell5_command()
            .env("ORBIT_TEST_PATH",&file)
            .args(["-NoProfile","-Command","$ErrorActionPreference='Stop'; if ((Get-Acl -LiteralPath $env:ORBIT_TEST_PATH).Sddl.Contains('S-1-5-80-193592288-')) { exit 1 }"]).output()?;
        fs::remove_dir_all(dir)?;
        assert!(check.status.success());
        Ok(())
    }

    #[test]
    fn atomic_secret_replacement_strips_inheritance() -> io::Result<()> {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir_all(&dir)?;
        for name in ["cloud-sync.json", "host-keypair.json", "pairing-secret"] {
            let path = dir.join(name);
            fs::write(&path, b"old")?;
            let grant = system_tool("icacls.exe")
                .arg(&path)
                .args(["/grant", "*S-1-1-0:F"])
                .output()?;
            assert!(grant.status.success());
            restrict_path(&path, false, "orbit-daemon")?;
            let check = powershell5_command()
                .env("ORBIT_TEST_PATH",&path)
                .args(["-NoProfile","-Command","$d=(Get-Acl -LiteralPath $env:ORBIT_TEST_PATH).Sddl; if (!$d.Contains('S-1-5-80-193592288-') -or $d.Contains(';;;WD)')) { exit 1 }"]).output()?;
            assert!(check.status.success());
            restrict_file(&path, false)?;
            let revoked = powershell5_command()
                .env("ORBIT_TEST_PATH",&path)
                .args(["-NoProfile","-Command","if ((Get-Acl -LiteralPath $env:ORBIT_TEST_PATH).Sddl.Contains('S-1-5-80-')) { exit 1 }"]).output()?;
            assert!(revoked.status.success());
            write_private(&path, b"private")?;
            assert_eq!(fs::read(&path)?, b"private");
            let acl = system_tool("icacls.exe").arg(path).output()?;
            assert!(acl.status.success());
            assert!(!String::from_utf8_lossy(&acl.stdout).contains("(I)"));
        }
        fs::remove_dir_all(dir)
    }

    #[test]
    fn secure_identity_succeeds_with_poisoned_pwsh7_psmodulepath() -> io::Result<()> {
        const STAGE_ENV: &str = "ORBIT_TEST_ACL_POISONED_PSMODULEPATH_STAGE";
        const HOME_ENV: &str = "ORBIT_TEST_ACL_POISONED_HOME";
        if std::env::var(STAGE_ENV).as_deref() == Ok("child") {
            let poisoned = std::env::var_os("PSModulePath")
                .map(|v| v.to_string_lossy().into_owned())
                .unwrap_or_default();
            assert!(
                poisoned.contains("fake_ps7_modules"),
                "child must inherit poisoned PSModulePath: {poisoned}"
            );
            let home = PathBuf::from(
                std::env::var_os(HOME_ENV).ok_or_else(|| io::Error::other("missing test home"))?,
            );
            secure_identity(&home)?;
            write_private(&home.join("cloud-sync.json"), b"ok")?;
            let check = powershell5_command()
                .env("ORBIT_TEST_PATH", home.join("pairing-secret"))
                .args([
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    "$ErrorActionPreference='Stop'; if (!(Get-Acl -LiteralPath $env:ORBIT_TEST_PATH).AreAccessRulesProtected) { exit 1 }",
                ])
                .output()?;
            assert!(
                check.status.success(),
                "Get-Acl verification failed: {}",
                String::from_utf8_lossy(&check.stderr)
            );
            return Ok(());
        }

        struct CleanupDir(PathBuf);
        impl Drop for CleanupDir {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        let _cleanup = CleanupDir(dir.clone());
        let fake_modules = dir.join("fake_ps7_modules");
        let fake_sec = fake_modules.join("Microsoft.PowerShell.Security");
        let home = dir.join("orbit-home");
        fs::create_dir_all(&fake_sec)?;
        fs::create_dir_all(&home)?;
        fs::write(
            fake_sec.join("Microsoft.PowerShell.Security.psd1"),
            "@{ GUID = 'a94c8c7e-9810-47c0-b8af-65d89c14031f'; ModuleVersion = '7.0.0.0'; PowerShellVersion = '7.0'; CompatiblePSEditions = @('Core'); RootModule = 'Microsoft.PowerShell.Security.NonExistent.dll'; CmdletsToExport = @('Get-Acl', 'Set-Acl') }\r\n",
        )?;
        let pairing = home.join("pairing-secret");
        fs::write(&pairing, b"secret")?;

        let root = system_root();
        let poisoned = format!(
            "{};{};{}",
            fake_modules.display(),
            r"C:\Program Files\PowerShell\7\Modules",
            root.join(r"System32\WindowsPowerShell\v1.0\Modules")
                .display()
        );

        // Negative control: raw Windows PowerShell 5.1 inheriting poisoned PSModulePath fails
        // Get-Acl with a module-loading error.
        let raw = system_tool(r"WindowsPowerShell\v1.0\powershell.exe")
            .env("PSModulePath", &poisoned)
            .env("ORBIT_TEST_PATH", &pairing)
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
        let child = Command::new(exe)
            .args([
                "--exact",
                "windows_acl::tests::secure_identity_succeeds_with_poisoned_pwsh7_psmodulepath",
            ])
            .env(STAGE_ENV, "child")
            .env(HOME_ENV, &home)
            .env("PSModulePath", &poisoned)
            .output()?;
        let stdout = String::from_utf8_lossy(&child.stdout);
        let stderr = String::from_utf8_lossy(&child.stderr);
        assert!(
            child.status.success() && stdout.contains("1 passed"),
            "isolated secure_identity child failed under poisoned PSModulePath:\nstdout: {stdout}\nstderr: {stderr}"
        );
        Ok(())
    }
}
