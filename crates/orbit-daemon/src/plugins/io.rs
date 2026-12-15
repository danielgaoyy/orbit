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

/// Walk every existing prefix component of `canonical` and fail closed if any component is a
/// symlink or Windows reparse point (junction/mount point), preventing TOCTOU root substitution.
#[cfg_attr(not(windows), allow(dead_code))]
fn verify_no_symlink_components(canonical: &Path) -> Result<()> {
    let mut cur = std::path::PathBuf::new();
    for comp in canonical.components() {
        cur.push(comp.as_os_str());
        if matches!(comp, std::path::Component::Normal(_)) {
            let meta = std::fs::symlink_metadata(&cur)
                .with_context(|| format!("failed to inspect path component {}", cur.display()))?;
            ensure!(
                !crate::platform::metadata_is_link_or_reparse_point(&meta),
                "refusing symlink/reparse point in plugin workspace root: {}",
                cur.display()
            );
        }
    }
    Ok(())
}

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
    #[cfg(windows)]
    {
        verify_no_symlink_components(canonical)?;
        Dir::open_ambient_dir(canonical, ambient_authority()).map_err(Into::into)
    }
    #[cfg(not(windows))]
    {
        let anchor = canonical
            .ancestors()
            .last()
            .context("missing filesystem root")?;
        let mut dir = Dir::open_ambient_dir(anchor, ambient_authority())?;
        for part in canonical.components() {
            if let std::path::Component::Normal(name) = part {
                dir = dir.open_dir_nofollow(name)?;
            }
        }
        Ok(dir)
    }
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
    let mut options = OpenOptions::new();
    options.read(true).follow(FollowSymlinks::No);
    #[cfg(unix)]
    cap_std::fs::OpenOptionsExt::custom_flags(
        &mut options,
        rustix::fs::OFlags::NONBLOCK.bits() as i32,
    );
    let file = dir.open_with(file_name, &options)?;
    let meta = file.metadata()?;
    ensure!(
        meta.is_file() && meta.len() <= cap as u64,
        "expected a bounded regular file"
    );
    let mut bytes = Vec::new();
    file.take(cap as u64 + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= cap, "file exceeds byte limit");
    Ok(bytes)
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
        let canon_real = crate::platform::canonicalize_clean(&real).expect("canon");
        verify_no_symlink_components(&canon_real).expect("real dir passes");

        #[cfg(unix)]
        {
            let link = dir.path().join("link");
            std::os::unix::fs::symlink(&real, &link).expect("symlink");
            assert!(
                verify_no_symlink_components(&link).is_err(),
                "symlink component must be rejected"
            );
        }
    }
}
