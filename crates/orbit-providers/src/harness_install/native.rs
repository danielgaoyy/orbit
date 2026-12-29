//! Native package layouts published by OpenAI and Google. Only install checked
//! artifacts. No vendor shell scripts run on the daemon.
use super::*;

const AGY_UPDATER: &str = "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app";
const AGY_BUCKET: &str = "https://storage.googleapis.com/antigravity-public/antigravity-cli/";

pub(super) fn codex_asset_patterns((os, arch): (&str, &str)) -> Vec<String> {
    if !matches!(arch, "x86_64" | "aarch64") {
        return vec![];
    }
    let suffix = match os {
        "macos" => "apple-darwin",
        "linux" => "unknown-linux-musl",
        "windows" => "pc-windows-msvc",
        _ => return vec![],
    };
    vec![format!("codex-package-{arch}-{suffix}.tar.gz")]
}

pub(super) fn valid_digest(value: &str, len: usize) -> bool {
    value.len() == len && value.bytes().all(|b| b.is_ascii_hexdigit())
}

pub(super) fn extract_codex_package(
    archive: &Path,
    root: &Path,
    asset: &str,
    tag: &str,
) -> Result<PathBuf, String> {
    let target = asset
        .strip_prefix("codex-package-")
        .and_then(|s| s.strip_suffix(".tar.gz"))
        .ok_or("Expected a full Codex release package")?;
    fs::create_dir_all(root).map_err(|e| e.to_string())?;
    // The verified Windows package already exceeds 570 MiB unpacked.
    extract_targz_safe(archive, root, 768 * 1024 * 1024)?;
    validate_codex_package(root, target, tag.trim_start_matches("rust-v"))
}

fn validate_codex_package(root: &Path, target: &str, version: &str) -> Result<PathBuf, String> {
    let metadata = fs::read(root.join("codex-package.json"))
        .map_err(|e| format!("Missing Codex package manifest: {e}"))?;
    let layout: serde_json::Value = serde_json::from_slice(&metadata)
        .map_err(|e| format!("Invalid Codex package manifest: {e}"))?;
    let windows = target.ends_with("-windows-msvc");
    let ext = if windows { ".exe" } else { "" };
    let entry = format!("bin/codex{ext}");
    let exec_server = format!("bin/codex-exec-server{ext}");
    if layout["layoutVersion"] != 1
        || layout["variant"] != "codex"
        || layout["target"] != target
        || layout["version"] != version
        || layout["entrypoint"] != entry
        || layout["resourcesDir"] != "codex-resources"
        || layout["pathDir"] != "codex-path"
        || layout.get("execServer").is_some_and(|v| v != &exec_server)
    {
        return Err("Unexpected Codex package layout, version or target".into());
    }
    let mut required = vec![
        entry.clone(),
        format!("bin/codex-code-mode-host{ext}"),
        format!("codex-path/rg{ext}"),
    ];
    if layout.get("execServer").is_some() {
        required.push(exec_server);
    }
    if target.contains("-linux-") {
        required.push("codex-resources/bwrap".into());
    }
    if windows {
        required.push("codex-resources/codex-command-runner.exe".into());
        required.push("codex-resources/codex-windows-sandbox-setup.exe".into());
    }
    for rel in required {
        let path = root.join(&rel);
        if !fs::symlink_metadata(&path).is_ok_and(|m| m.is_file() && m.len() > 0) {
            return Err(format!("Incomplete Codex package: missing {rel}"));
        }
        ensure_executable_permissions(&path)?;
    }
    Ok(root.join(entry))
}

// Both directories are on the managed tools filesystem. Preserve the
// previously usable tree until the replacement has passed validation.
pub(super) fn publish_codex_directory(staged: &Path, dest: &Path) -> Result<(), String> {
    // Keep the backup outside the staging directory, which is always
    // cleaned up even if restoring the previous version fails.
    let backup = dest.with_file_name(format!(".codex-previous-{}", Uuid::new_v4()));
    let replacing = dest.exists();
    if replacing {
        fs::rename(dest, &backup).map_err(|e| format!("Cannot stage old Codex package: {e}"))?;
    }
    if let Err(err) = fs::rename(staged, dest) {
        if replacing {
            fs::rename(&backup, dest).map_err(|e| {
                format!(
                    "Cannot restore previous Codex package from {}: {e}",
                    backup.display()
                )
            })?;
        }
        return Err(format!("Cannot publish Codex package: {err}"));
    }
    if replacing && let Err(err) = fs::remove_dir_all(&backup) {
        warn!(path = %backup.display(), %err, "Could not remove previous Codex package");
    }
    Ok(())
}

pub(super) fn agy_platform(platform: (&str, &str)) -> Option<&'static str> {
    match platform {
        ("macos", "aarch64") => Some("darwin_arm64"),
        ("macos", "x86_64") => Some("darwin_amd64"),
        ("linux", "x86_64") => Some("linux_amd64"),
        ("linux", "aarch64") => Some("linux_arm64"),
        ("windows", "x86_64") => Some("windows_amd64"),
        ("windows", "aarch64") => Some("windows_arm64"),
        _ => None,
    }
}

#[derive(Deserialize)]
struct AgyRelease {
    version: String,
    url: String,
    sha512: String,
}

fn parse_agy_release(raw: &str, windows: bool) -> Result<AgyRelease, String> {
    let release: AgyRelease =
        serde_json::from_str(raw).map_err(|e| format!("Invalid agy manifest: {e}"))?;
    let suffix = if windows { ".exe" } else { ".tar.gz" };
    if !valid_digest(&release.sha512, 128)
        || release.version.is_empty()
        || !release.version.starts_with(|c: char| c.is_ascii_digit())
        || !release
            .version
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
        || !release.url.strip_prefix(AGY_BUCKET).is_some_and(|path| {
            path.starts_with(&format!("{}-", release.version))
                && path.ends_with(suffix)
                && !path.contains("..")
                && path
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'.' | b'-' | b'_'))
        })
    {
        return Err("Invalid agy version, download URL or SHA-512 digest".into());
    }
    Ok(release)
}

#[allow(clippy::too_many_arguments)]
pub(super) async fn install_agy(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    platform: &str,
    expose_in_local_bin: bool,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    check_cancelled(cancel_rx)?;
    // Orbit itself can be statically linked with musl on a glibc host.
    if cfg!(target_os = "linux")
        && (Path::new("/lib/libc.musl-x86_64.so.1").exists()
            || Path::new("/lib/libc.musl-aarch64.so.1").exists())
    {
        return Err("Antigravity CLI requires glibc on Linux".into());
    }
    let raw = fetch_text_limited(
        &format!("{AGY_UPDATER}/manifests/{platform}.json"),
        &[],
        false,
    )
    .await?;
    let release = parse_agy_release(&raw, cfg!(windows))?;
    let payload = staging_dir.join(if cfg!(windows) {
        "agy.exe"
    } else {
        "agy.tar.gz"
    });
    job.stage_detail = Some(format!("Downloading Antigravity v{}…", release.version));
    let sha = download_verified_file(
        &release.url,
        &payload,
        DownloadChecksum::AntigravitySha512(&release.sha512),
        cancel_rx,
        on_progress,
        job,
        (10, 75),
        false,
    )
    .await?;
    let exe = if cfg!(windows) {
        payload
    } else {
        job.stage = CliInstallStage::Extracting;
        job.progress_pct = Some(80);
        job.stage_detail = Some("Extracting agy…".into());
        on_progress(job.clone());
        let dest = staging_dir.join("extracted");
        tokio::task::spawn_blocking(move || {
            extract_archive_safe(&payload, &dest)?;
            let exe = dest.join("antigravity");
            if !fs::symlink_metadata(&exe).is_ok_and(|m| m.is_file() && m.len() > 0) {
                return Err("Missing antigravity binary in Google release".to_string());
            }
            Ok(exe)
        })
        .await
        .map_err(|e| format!("agy extraction task failed: {e}"))??
    };
    check_cancelled(cancel_rx)?;
    ensure_executable_permissions(&exe)?;
    commit_standalone_binary(
        orbit_home,
        tools_root,
        "antigravity",
        &job.display_name.clone(),
        "agy",
        &release.version,
        &exe,
        None,
        CliInstallMethod::NativeBinary,
        Some(sha),
        expose_in_local_bin,
        on_progress,
        job,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_plans_cover_all_desktop_targets_and_avoid_standalone_codex() {
        for (os, suffix, agy_os) in [
            ("linux", "unknown-linux-musl", "linux"),
            ("macos", "apple-darwin", "darwin"),
            ("windows", "pc-windows-msvc", "windows"),
        ] {
            for (arch, agy_arch) in [("x86_64", "amd64"), ("aarch64", "arm64")] {
                assert_eq!(
                    codex_asset_patterns((os, arch)),
                    [format!("codex-package-{arch}-{suffix}.tar.gz")]
                );
                assert_eq!(
                    agy_platform((os, arch)),
                    Some(format!("{agy_os}_{agy_arch}").as_str())
                );
            }
        }
        assert_eq!(agy_platform(("linux", "riscv64")), None);
        assert!(codex_asset_patterns(("linux", "riscv64")).is_empty());
        for id in ["agy", "antigravity"] {
            let plan = inspect_install_plan(Path::new("."), id);
            assert!(plan.can_install);
            assert_eq!(plan.method, CliInstallMethod::NativeBinary);
            assert!(plan.requires_runtime_bootstrap.is_none());
        }
    }

    #[test]
    fn codex_needs_the_real_entrypoint_and_its_sibling_tools() {
        let root = std::env::temp_dir().join(format!("orbit-codex-{}", Uuid::new_v4()));
        let target = "x86_64-unknown-linux-musl";
        for dir in ["bin", "codex-path", "codex-resources"] {
            fs::create_dir_all(root.join(dir)).expect("create package");
        }
        let manifest = serde_json::json!({
            "version":"0.180.0","layoutVersion":1,"variant":"codex","target":target,
            "entrypoint":"bin/codex","execServer":"bin/codex-exec-server",
            "resourcesDir":"codex-resources","pathDir":"codex-path"
        });
        fs::write(root.join("codex-package.json"), manifest.to_string()).expect("manifest");
        for rel in [
            "bin/codex",
            "codex-path/rg",
            "codex-resources/bwrap",
            "bin/codex-exec-server",
            "bin/codex-code-mode-host",
        ] {
            fs::write(root.join(rel), b"fixture").expect("file");
        }
        assert_eq!(
            validate_codex_package(&root, target, "0.180.0").expect("package"),
            root.join("bin/codex")
        );
        assert!(validate_codex_package(&root, target, "0.181.0").is_err());
        assert!(validate_codex_package(&root, "aarch64-apple-darwin", "0.180.0").is_err());
        for rel in [
            "bin/codex-code-mode-host",
            "bin/codex-exec-server",
            "codex-path/rg",
            "codex-resources/bwrap",
            "bin/codex",
        ] {
            fs::remove_file(root.join(rel)).expect("remove component");
            assert!(
                validate_codex_package(&root, target, "0.180.0")
                    .expect_err("incomplete")
                    .contains(rel)
            );
            fs::write(root.join(rel), b"fixture").expect("restore");
        }
        fs::remove_dir_all(root).expect("clean");
    }

    #[test]
    fn same_version_repair_restores_the_previous_package_on_publish_failure() {
        let root = std::env::temp_dir().join(format!("orbit-publish-{}", Uuid::new_v4()));
        let dest = root.join("active");
        let staged = root.join("staged");
        fs::create_dir_all(&dest).expect("previous package");
        fs::write(dest.join("old"), b"original").expect("previous binary");
        assert!(publish_codex_directory(&staged, &dest).is_err());
        assert_eq!(fs::read(dest.join("old")).expect("restored"), b"original");
        fs::create_dir(&staged).expect("new package");
        fs::write(staged.join("new"), b"replacement").expect("new binary");
        publish_codex_directory(&staged, &dest).expect("repair");
        assert_eq!(
            fs::read(dest.join("new")).expect("published"),
            b"replacement"
        );
        assert!(!dest.join("old").exists());
        assert_eq!(fs::read_dir(&root).expect("root").count(), 1);
        fs::remove_dir_all(root).expect("clean");
    }

    #[cfg(windows)]
    #[test]
    fn native_windows_wrappers_reference_the_installed_package() {
        let dir = Path::new("tools/bin");
        for (name, target) in [("codex", "pkg/bin/codex.exe"), ("agy", "pkg/agy.exe")] {
            assert_eq!(
                link_path_for_binary(dir, name, Path::new(target)),
                dir.join(format!("{name}.cmd"))
            );
        }
        assert_eq!(
            link_path_for_binary(dir, "claude", Path::new("pkg/claude.exe")),
            dir.join("claude.exe")
        );
    }

    #[test]
    fn agy_release_requires_google_artifact_and_full_sha512() {
        let manifest = serde_json::json!({
            "version":"1.6.5","url":format!("{AGY_BUCKET}1.6.5-123/linux-x64/cli_linux_x64.tar.gz"),
            "sha512":"ab".repeat(64)
        });
        assert!(parse_agy_release(&manifest.to_string(), false).is_ok());
        assert!(parse_agy_release(&manifest.to_string(), true).is_err());
        let mut exe = manifest.clone();
        exe["url"] = format!("{AGY_BUCKET}1.6.5-123/windows-arm/cli_windows_arm64.exe").into();
        assert!(parse_agy_release(&exe.to_string(), true).is_ok());
        for (field, bad) in [
            (
                "url",
                "https://storage.googleapis.com/other/1.6.5-123/agy.tar.gz",
            ),
            (
                "url",
                "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.6.5-123/../../x.tar.gz",
            ),
            ("sha512", "deadbeef"),
            ("version", ".."),
        ] {
            let mut modified = manifest.clone();
            modified[field] = bad.into();
            assert!(parse_agy_release(&modified.to_string(), false).is_err());
        }
    }
}
