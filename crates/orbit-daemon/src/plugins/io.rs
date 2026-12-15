//! Descriptor-relative file reads and DNS-pinned HTTPS for the guest imports and installer.
use std::{io::Read, path::Path, time::Duration};

use anyhow::{Context, Result, ensure};
use cap_fs_ext::{DirExt, FollowSymlinks, OpenOptionsFollowExt};
use cap_std::{
    ambient_authority,
    fs::{Dir, OpenOptions},
};
use orbit_protocol::valid_plugin_relative_path;

use crate::{goals::validate_and_pin_http_health_url, mcp_servers::is_blocked_ssrf_ip};

/// Additional cross-platform safety check layered atop `valid_plugin_relative_path`: rejects
/// Windows trailing dots/spaces (e.g. `.git.`), reserved DOS device names (`CON`, `NUL`,
/// `COM1`..`COM9`, `LPT1`..`LPT9`, with or without extensions), and Windows-illegal characters.
fn is_cross_platform_safe_plugin_path(name: &str) -> bool {
    if !valid_plugin_relative_path(name) {
        return false;
    }
    for seg in name.split('/') {
        if seg.ends_with('.') || seg.ends_with(' ') {
            return false;
        }
        if seg
            .chars()
            .any(|c| matches!(c, '<' | '>' | ':' | '"' | '\\' | '|' | '?' | '*') || c.is_control())
        {
            return false;
        }
        let stem = seg.split('.').next().unwrap_or(seg);
        let upper = stem.to_ascii_uppercase();
        let is_reserved_dos = matches!(
            upper.as_str(),
            "CON"
                | "PRN"
                | "AUX"
                | "NUL"
                | "COM1"
                | "COM2"
                | "COM3"
                | "COM4"
                | "COM5"
                | "COM6"
                | "COM7"
                | "COM8"
                | "COM9"
                | "LPT1"
                | "LPT2"
                | "LPT3"
                | "LPT4"
                | "LPT5"
                | "LPT6"
                | "LPT7"
                | "LPT8"
                | "LPT9"
        );
        if is_reserved_dos {
            return false;
        }
        // Reject `.git` with any trailing dot/space tricks or case variants.
        if seg
            .trim_end_matches(['.', ' '])
            .eq_ignore_ascii_case(".git")
        {
            return false;
        }
    }
    true
}

pub(super) fn open_root(canonical: &Path) -> Result<Dir> {
    // The RPC already authorized this canonical path. Do not resolve it a second
    // time: pin each directory without following a subsequently substituted link.
    ensure!(
        canonical.is_absolute(),
        "expected a canonical workspace path"
    );
    let anchor = canonical
        .ancestors()
        .last()
        .context("missing filesystem root")?;
    let mut dir = Dir::open_ambient_dir(anchor, ambient_authority())?;
    for part in canonical.components() {
        match part {
            std::path::Component::Normal(name) => {
                dir = dir.open_dir_nofollow(name)?;
                #[cfg(windows)]
                {
                    use cap_std::fs::MetadataExt;
                    ensure!(
                        dir.dir_metadata()?.file_attributes() & 0x400 == 0,
                        "plugin root contains a reparse point"
                    );
                }
            }
            std::path::Component::Prefix(_) | std::path::Component::RootDir => (),
            _ => anyhow::bail!("noncanonical plugin root"),
        }
    }
    Ok(dir)
}

pub(super) fn read_relative(root: &Dir, name: &str, cap: usize) -> Result<Vec<u8>> {
    ensure!(
        is_cross_platform_safe_plugin_path(name),
        "invalid relative file path"
    );
    let mut dir = root.try_clone()?;
    let mut parts = name.split('/');
    let file_name = parts.next_back().context("missing file name")?;
    for part in parts {
        dir = dir.open_dir_nofollow(part)?;
    }
    let file = open_regular(&dir, std::ffi::OsStr::new(file_name))?;
    let meta = file.metadata()?;
    ensure!(meta.len() <= cap as u64, "expected a bounded regular file");
    let mut bytes = Vec::new();
    file.take(cap as u64 + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= cap, "file exceeds byte limit");
    Ok(bytes)
}

pub(crate) fn open_log(root: &Path, relative: &Path) -> Option<std::fs::File> {
    let mut dir = open_root(root).ok()?;
    let mut parts = relative.components();
    let std::path::Component::Normal(name) = parts.next_back()? else {
        return None;
    };
    for part in parts {
        let std::path::Component::Normal(component) = part else {
            return None;
        };
        dir = dir.open_dir_nofollow(component).ok()?;
        #[cfg(windows)]
        {
            use cap_std::fs::MetadataExt;
            if dir.dir_metadata().ok()?.file_attributes() & 0x400 != 0 {
                return None;
            }
        }
    }
    open_regular(&dir, name).ok()
}

fn open_regular(dir: &Dir, file_name: &std::ffi::OsStr) -> Result<std::fs::File> {
    let mut options = OpenOptions::new();
    options.read(true).follow(FollowSymlinks::No);
    #[cfg(unix)]
    cap_std::fs::OpenOptionsExt::custom_flags(
        &mut options,
        rustix::fs::OFlags::NONBLOCK.bits() as i32,
    );
    let file = dir.open_with(file_name, &options)?;
    let file = file.into_std();
    let meta = file.metadata()?;
    ensure!(meta.is_file(), "expected regular file");
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        ensure!(meta.file_attributes() & 0x400 == 0, "reparse file");
    }
    Ok(file)
}

#[cfg(any(unix, windows))]
#[test]
fn log_opener_rejects_substituted_links() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let root = dir.path().canonicalize()?;
    std::fs::create_dir(root.join("real"))?;
    std::fs::write(root.join("real/a.log"), "ok")?;
    #[cfg(windows)]
    junction::create(root.join("real"), root.join("link"))?;
    #[cfg(unix)]
    std::os::unix::fs::symlink("real", root.join("link"))?;
    #[cfg(unix)]
    std::os::unix::fs::symlink("real/a.log", root.join("a.log"))?;
    assert!(open_log(&root, Path::new("real/a.log")).is_some());
    assert!(open_log(&root, Path::new("link/a.log")).is_none());
    #[cfg(unix)]
    assert!(open_log(&root, Path::new("a.log")).is_none());
    Ok(())
}

pub(super) async fn https_get(raw: &str, domains: &[String], cap: usize) -> Result<Vec<u8>> {
    tokio::time::timeout(Duration::from_secs(5), async {
        let url = reqwest::Url::parse(raw)?;
        ensure!(
            url.scheme() == "https"
                && url.port_or_known_default() == Some(443)
                && url.username().is_empty()
                && url.password().is_none()
                && url.fragment().is_none(),
            "plugin requires HTTPS on port 443 without embedded credentials or fragment"
        );
        ensure!(
            domains.iter().any(|d| Some(d.as_str()) == url.host_str()),
            "plugin HTTP domain denied"
        );
        let (url, host, addrs) = validate_and_pin_http_health_url(url.as_str())
            .await
            .map_err(anyhow::Error::msg)?;
        ensure!(
            !addrs.iter().any(|a| is_blocked_ssrf_ip(a.ip())),
            "blocked plugin HTTP address"
        );
        let mut response = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .resolve_to_addrs(&host, &addrs)
            .user_agent("Orbit-Plugins/1")
            .build()?
            .get(url)
            .send()
            .await?;
        ensure!(
            response.status().is_success(),
            "HTTP response {}",
            response.status()
        );
        ensure!(
            response.content_length().is_none_or(|n| n <= cap as u64),
            "HTTP response exceeds byte limit"
        );
        let mut bytes = Vec::new();
        while let Some(chunk) = response.chunk().await? {
            ensure!(
                chunk.len() <= cap - bytes.len(),
                "HTTP response exceeds byte limit"
            );
            bytes.extend_from_slice(&chunk);
        }
        Ok(bytes)
    })
    .await
    .context("plugin HTTP deadline exceeded")?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cross_platform_plugin_path_rejects_windows_trailing_dots_and_reserved_names() {
        assert!(is_cross_platform_safe_plugin_path("src/lib.rs"));
        assert!(is_cross_platform_safe_plugin_path("Cargo.toml"));
        for bad in [
            ".git./config",
            ".GIT/config",
            "src/file.rs.",
            "src/file.rs ",
            "CON",
            "src/nul.txt",
            "dir/COM1.json",
            "src/a:b.txt",
            "src/a?b.txt",
        ] {
            assert!(
                !is_cross_platform_safe_plugin_path(bad),
                "`{bad}` must be rejected"
            );
        }
    }

    #[test]
    fn verify_no_symlink_components_rejects_intermediate_symlinks() {
        let dir = tempfile::tempdir().expect("tempdir");
        let real = dir.path().join("real");
        std::fs::create_dir_all(&real).expect("mkdir");
        std::fs::create_dir(real.join("child")).expect("child");
        let canon_real = crate::platform::canonicalize_clean(&real).expect("canon");
        open_root(&canon_real).expect("real dir passes");
        assert!(open_root(&canon_real.join("..")).is_err());
        #[cfg(windows)]
        {
            let link = dir.path().join("junction");
            junction::create(&real, &link).expect("junction");
            assert!(open_root(&link.join("child")).is_err());
        }

        #[cfg(unix)]
        {
            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&real, &link).expect("symlink");
            assert!(
                open_root(&link.join("child")).is_err(),
                "symlink component must be rejected"
            );
        }
    }
}
