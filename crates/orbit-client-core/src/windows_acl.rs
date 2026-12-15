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

pub fn restrict_file(path: &Path, service: bool) -> io::Result<()> {
    let meta = path.symlink_metadata()?;
    if !meta.is_file() || meta.file_attributes() & 0x400 != 0 {
        return Err(io::Error::other("refusing non-regular secret file"));
    }
    let mut cmd = system_tool("icacls.exe");
    cmd.arg(path)
        .args([
            "/inheritance:r",
            "/grant:r",
            "*S-1-5-18:F",
            "*S-1-5-32-544:F",
        ])
        .arg(format!("*{}:F", user_sid()?));
    if service {
        cmd.arg(r"NT SERVICE\orbit-daemon:M");
    }
    let out = cmd.output()?;
    if !out.status.success() {
        return Err(io::Error::other(format!(
            "cannot secure {}",
            path.display()
        )));
    }
    Ok(())
}

pub fn secure_identity(home: &Path, service: bool) -> io::Result<()> {
    for name in ["pairing-secret", "host-keypair.json", "mcp-token"] {
        let path = home.join(name);
        if path.try_exists()? {
            restrict_file(&path, service)?;
        }
    }
    Ok(())
}

pub fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    let mut file = fs::File::create_new(&tmp)?;
    let result = (|| {
        restrict_file(&tmp, false)?;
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
    fn atomic_secret_replacement_strips_inheritance() -> io::Result<()> {
        let dir = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
        fs::create_dir_all(&dir)?;
        for name in ["cloud-sync.json", "host-keypair.json", "pairing-secret"] {
            let path = dir.join(name);
            fs::write(&path, b"old")?;
            write_private(&path, b"private")?;
            assert_eq!(fs::read(&path)?, b"private");
            let acl = system_tool("icacls.exe").arg(path).output()?;
            assert!(acl.status.success());
            assert!(!String::from_utf8_lossy(&acl.stdout).contains("(I)"));
        }
        fs::remove_dir_all(dir)
    }
}
