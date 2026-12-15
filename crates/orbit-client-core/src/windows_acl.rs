//! Private Windows files shared by the desktop client and CLI.
use std::{
    fs,
    io::{self, Write},
    os::windows::{fs::MetadataExt, process::CommandExt},
    path::{Path, PathBuf},
    process::Command,
};

fn system_tool(name: &str) -> Command {
    let root = std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
    let mut command = Command::new(root.join("System32").join(name));
    command.creation_flags(0x0800_0000);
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
    let out = system_tool(r"WindowsPowerShell\v1.0\powershell.exe")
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
        let check = system_tool(r"WindowsPowerShell\v1.0\powershell.exe")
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
            let check = system_tool(r"WindowsPowerShell\v1.0\powershell.exe")
                .env("ORBIT_TEST_PATH",&path)
                .args(["-NoProfile","-Command","$d=(Get-Acl -LiteralPath $env:ORBIT_TEST_PATH).Sddl; if (!$d.Contains('S-1-5-80-193592288-') -or $d.Contains(';;;WD)')) { exit 1 }"]).output()?;
            assert!(check.status.success());
            restrict_file(&path, false)?;
            let revoked=system_tool(r"WindowsPowerShell\v1.0\powershell.exe")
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
}
