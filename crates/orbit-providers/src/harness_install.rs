//! Pure-Rust, security-hardened one-click CLI harness installer & uninstaller targeting Orbit's
//! user-scoped tools directory (`~/.local/share/orbit/tools` on Unix, `%LOCALAPPDATA%\Orbit\tools`
//! on Windows, or `<orbit_home>/tools` when an isolated custom `$ORBIT_HOME` is active).
//!
//! Security & architectural invariants:
//! - Clients only pass `harness_id` — every download URL, package name, and extraction recipe is
//!   resolved strictly server-side from an audited matrix or validated remote ACP archive metadata.
//! - Zero `sh -c`, zero `curl | bash`, zero `sudo`, zero shell-RC mutation, and zero `unsafe`.
//! - Every network download enforces HTTPS, public-IP DNS verification, allowlisted redirect hosts,
//!   bounded byte caps, cancellation support, and SHA-256 verification whenever published upstream.
//! - Pure-Rust `.tar.gz` and `.zip` extraction rejects absolute paths, `..` traversal, symlink
//!   escapes, and decompression bombs.
//! - By default (`expose_in_local_bin = true`), creates a non-clobbering symlink/wrapper in
//!   `~/.local/bin` (Unix) or `%USERPROFILE%\.local\bin` (Windows) so the user can also run the
//!   CLI directly from their own terminal without overwriting any pre-existing user binary.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::net::{IpAddr, SocketAddr};
use std::path::{Component, Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use orbit_protocol::{CliHarnessInstallJob, CliInstallMethod, CliInstallStage, ProviderKind};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256, Sha512};
use tokio::sync::{Mutex as AsyncMutex, watch};
use tracing::{debug, info, warn};
use uuid::Uuid;

use crate::acp_registry::{list_acp_agents, resolve_acp_binary_archive};
use crate::{find_executable, find_executable_in_dirs, invalidate_windows_fresh_path_cache};

mod native;

const MANIFEST_FILENAME: &str = "manifest.json";
const MAX_METADATA_BYTES: usize = 4 * 1024 * 1024;
const MAX_ARCHIVE_BYTES: usize = 256 * 1024 * 1024;
const MAX_EXTRACTED_BYTES: u64 = 512 * 1024 * 1024;
const MAX_EXTRACTED_FILES: usize = 20_000;
const DOWNLOAD_CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const DOWNLOAD_TOTAL_TIMEOUT: Duration = Duration::from_secs(300);
const PACKAGE_INSTALL_TIMEOUT: Duration = Duration::from_secs(240);

const CLAUDE_RELEASES_BASE: &str = "https://downloads.claude.ai/claude-code-releases";
const NODE_DIST_BASE: &str = "https://nodejs.org/dist";

/// Host allowlist permitted for redirects during official binary downloads.
const ALLOWED_DOWNLOAD_HOSTS: &[&str] = &[
    "downloads.claude.ai",
    "storage.googleapis.com",
    "api.github.com",
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "nodejs.org",
    "cdn.agentclientprotocol.com",
];

fn runtime_bootstrap_lock(kind: &str) -> &'static AsyncMutex<()> {
    static NODE_LOCK: OnceLock<AsyncMutex<()>> = OnceLock::new();
    static UV_LOCK: OnceLock<AsyncMutex<()>> = OnceLock::new();
    match kind {
        "node" => NODE_LOCK.get_or_init(|| AsyncMutex::new(())),
        _ => UV_LOCK.get_or_init(|| AsyncMutex::new(())),
    }
}

fn manifest_io_lock() -> &'static std::sync::Mutex<()> {
    static LOCK: OnceLock<std::sync::Mutex<()>> = OnceLock::new();
    LOCK.get_or_init(|| std::sync::Mutex::new(()))
}

/// Persisted record of a single CLI harness installed and managed by Orbit.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManagedHarnessRecord {
    pub harness_id: String,
    pub binary_name: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub method: CliInstallMethod,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub package_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub package_dir: Option<String>,
    pub executable_path: String,
    pub bin_link: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub user_bin_link: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    pub installed_at_unix: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ManagedToolsManifest {
    #[serde(default)]
    pub version: u32,
    #[serde(default)]
    pub harnesses: HashMap<String, ManagedHarnessRecord>,
}

/// Server-resolved preview of how a harness can be installed into the user directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InstallPlanPreview {
    pub method: CliInstallMethod,
    pub can_install: bool,
    pub preview: Option<String>,
    pub requires_runtime_bootstrap: Option<String>,
}

#[derive(Debug, Clone)]
enum InstallRecipe {
    ClaudeNative,
    AntigravityNative(&'static str),
    GitHubBinary {
        owner: &'static str,
        repo: &'static str,
        binary_name: &'static str,
        asset_patterns: Vec<String>,
    },
    AcpBinaryArchive {
        agent_id: String,
        binary_name: String,
        archive_url: String,
        sha256: Option<String>,
        version: Option<String>,
    },
    NpmPackage {
        package: String,
        binary_name: String,
    },
    UvToolPackage {
        package: String,
        binary_name: String,
    },
}

/// Callback invoked whenever an install job transitions stages or reports byte progress.
pub type InstallProgressCallback = Arc<dyn Fn(CliHarnessInstallJob) + Send + Sync>;

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn resolve_user_home_from_env(env_lookup: &dyn Fn(&str) -> Option<String>) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        env_lookup("USERPROFILE")
            .filter(|s| !s.trim().is_empty())
            .or_else(|| env_lookup("HOME").filter(|s| !s.trim().is_empty()))
            .map(PathBuf::from)
    }
    #[cfg(not(windows))]
    {
        env_lookup("HOME")
            .filter(|s| !s.trim().is_empty())
            .or_else(|| env_lookup("USERPROFILE").filter(|s| !s.trim().is_empty()))
            .map(PathBuf::from)
    }
}

/// Resolve the user-scoped Orbit managed tools root directory.
///
/// - When `orbit_home` is the user's standard `~/.orbit` (or omitted), places tools **outside**
///   `$ORBIT_HOME` (`~/.local/share/orbit/tools` on Unix, `%LOCALAPPDATA%\Orbit\tools` on Windows)
///   so `$ORBIT_HOME` stays strictly secrets-and-state and OS sandboxes (`/btw`, Seatbelt,
///   `bubblewrap`) can execute installed CLIs without weakening `$ORBIT_HOME` isolation.
/// - When an isolated custom `orbit_home` is used (e.g. `--home /tmp/...` or tests), stores tools
///   under `<orbit_home>/tools` (which `orbit-shim` sandboxes re-expose strictly read-only) so
///   isolated instances never touch the real user's `~/.local/share/orbit/tools`.
pub fn orbit_managed_tools_root(orbit_home: Option<&Path>) -> PathBuf {
    let env_lookup = |k: &str| std::env::var(k).ok();
    orbit_managed_tools_root_with(orbit_home, &env_lookup)
}

pub(crate) fn orbit_managed_tools_root_with(
    orbit_home: Option<&Path>,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> PathBuf {
    let user_home = resolve_user_home_from_env(env_lookup);
    if let Some(oh) = orbit_home {
        let is_default_home = user_home.as_ref().is_some_and(|uh| {
            let default_oh = uh.join(".orbit");
            oh == default_oh
                || fs::canonicalize(oh)
                    .ok()
                    .zip(fs::canonicalize(&default_oh).ok())
                    .is_some_and(|(a, b)| a == b)
        });
        if !is_default_home {
            return oh.join("tools");
        }
    }

    #[cfg(windows)]
    {
        if let Some(local_appdata) = env_lookup("LOCALAPPDATA").filter(|s| !s.trim().is_empty()) {
            return PathBuf::from(local_appdata).join("Orbit").join("tools");
        }
        if let Some(uh) = user_home {
            return uh.join("AppData").join("Local").join("Orbit").join("tools");
        }
        PathBuf::from(".orbit-tools")
    }

    #[cfg(not(windows))]
    {
        if let Some(xdg) = env_lookup("XDG_DATA_HOME").filter(|s| !s.trim().is_empty()) {
            return PathBuf::from(xdg).join("orbit").join("tools");
        }
        if let Some(uh) = user_home {
            return uh.join(".local").join("share").join("orbit").join("tools");
        }
        PathBuf::from(".orbit-tools")
    }
}

/// Return the default user-facing CLI bin directory (`~/.local/bin` on Unix,
/// `%USERPROFILE%\.local\bin` on Windows) where Orbit places non-clobbering links by default.
pub fn default_user_local_bin_dir(orbit_home: Option<&Path>) -> Option<PathBuf> {
    let env_lookup = |k: &str| std::env::var(k).ok();
    let user_home = resolve_user_home_from_env(&env_lookup)?;
    // When running in an isolated custom ORBIT_HOME whose parent is NOT the real user home,
    // keep links isolated inside the custom ORBIT_HOME/local_bin unless HOME itself is isolated.
    if let Some(oh) = orbit_home {
        let default_oh = user_home.join(".orbit");
        let is_default_home = oh == default_oh
            || fs::canonicalize(oh)
                .ok()
                .zip(fs::canonicalize(&default_oh).ok())
                .is_some_and(|(a, b)| a == b);
        if !is_default_home && !oh.starts_with(&user_home) {
            return Some(oh.join("local-bin"));
        }
    }
    Some(user_home.join(".local").join("bin"))
}

/// Return all executable search directories owned by Orbit's managed tools tree (plus any private
/// Node/uv runtimes installed inside it) for executable discovery and `orbit-shim` child `PATH`.
pub fn managed_tools_search_dirs_with(
    env_lookup: &dyn Fn(&str) -> Option<String>,
    orbit_home_override: Option<&Path>,
) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    let mut push_root = |root: PathBuf| {
        dirs.push(root.join("bin"));
        #[cfg(windows)]
        {
            dirs.push(root.join("npm-prefix"));
            dirs.push(root.join("npm-prefix").join("node_modules").join(".bin"));
        }
        #[cfg(not(windows))]
        {
            dirs.push(root.join("npm-prefix").join("bin"));
            dirs.push(root.join("npm-prefix").join("node_modules").join(".bin"));
        }
        // Include newest private Node.js runtime bin so `#!/usr/bin/env node` always resolves.
        let node_root = root.join("runtimes").join("node");
        if let Some(node_bin) = newest_runtime_bin_dir(&node_root, cfg!(windows)) {
            dirs.push(node_bin);
        }
        let uv_root = root.join("runtimes").join("uv");
        if let Some(uv_bin) = newest_runtime_bin_dir(&uv_root, true) {
            dirs.push(uv_bin);
        }
    };

    let active_oh = orbit_home_override.map(PathBuf::from).or_else(|| {
        env_lookup("ORBIT_HOME")
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from)
    });
    let primary_root = orbit_managed_tools_root_with(active_oh.as_deref(), env_lookup);
    push_root(primary_root.clone());

    // Also include the standard user tools root if an isolated ORBIT_HOME is active so globally
    // installed Orbit tools remain visible when appropriate.
    let standard_root = orbit_managed_tools_root_with(None, env_lookup);
    if standard_root != primary_root {
        push_root(standard_root);
    }

    dirs
}

/// Convenience helper returning Orbit managed tool `PATH` directories for the current process env.
pub fn managed_tools_runtime_path_dirs() -> Vec<PathBuf> {
    let env_lookup = |k: &str| std::env::var(k).ok();
    let oh = crate::shell_snapshot::resolve_orbit_home();
    managed_tools_search_dirs_with(&env_lookup, oh.as_deref())
}

fn newest_runtime_bin_dir(runtime_root: &Path, flat_on_windows: bool) -> Option<PathBuf> {
    let entries = fs::read_dir(runtime_root).ok()?;
    let mut versions: Vec<PathBuf> = entries
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.is_dir())
        .collect();
    versions.sort();
    let latest = versions.pop()?;
    if flat_on_windows {
        if latest.join("bin").is_dir() {
            Some(latest.join("bin"))
        } else {
            Some(latest)
        }
    } else if latest.join("bin").is_dir() {
        Some(latest.join("bin"))
    } else {
        Some(latest)
    }
}

/// Load Orbit's managed tools manifest (returning empty manifest if missing/unreadable).
pub fn load_managed_manifest(orbit_home: &Path) -> ManagedToolsManifest {
    let _guard = manifest_io_lock().lock().unwrap_or_else(|p| p.into_inner());
    let path = orbit_managed_tools_root(Some(orbit_home)).join(MANIFEST_FILENAME);
    fs::read(&path)
        .ok()
        .and_then(|bytes| serde_json::from_slice::<ManagedToolsManifest>(&bytes).ok())
        .unwrap_or_default()
}

fn save_managed_manifest(orbit_home: &Path, manifest: &ManagedToolsManifest) -> Result<(), String> {
    let _guard = manifest_io_lock().lock().unwrap_or_else(|p| p.into_inner());
    let root = orbit_managed_tools_root(Some(orbit_home));
    fs::create_dir_all(&root)
        .map_err(|e| format!("failed to create tools directory {}: {e}", root.display()))?;
    let path = root.join(MANIFEST_FILENAME);
    let tmp = root.join(format!(".{MANIFEST_FILENAME}.tmp.{}", Uuid::new_v4()));
    let bytes = serde_json::to_vec_pretty(manifest)
        .map_err(|e| format!("failed to serialize tools manifest: {e}"))?;
    {
        let mut opts = fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts
            .open(&tmp)
            .map_err(|e| format!("failed to write temporary manifest: {e}"))?;
        file.write_all(&bytes)
            .and_then(|()| file.sync_all())
            .map_err(|e| format!("failed to flush temporary manifest: {e}"))?;
    }
    fs::rename(&tmp, &path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("failed to commit tools manifest: {e}")
    })
}

/// Return `true` when `harness_id` supports Orbit's built-in guided sign-in dialog
/// (`AccountLoginManager`: browser OAuth, device auth, loopback relay, or guided API key).
pub fn can_harness_guided_login(harness_id: &str) -> bool {
    matches!(
        harness_id,
        "claude_code" | "codex" | "antigravity" | "acp:hermes" | "hermes"
    )
}

/// Check whether `harness_id` is currently managed by Orbit in `manifest.json`.
pub fn get_managed_harness_record(
    orbit_home: &Path,
    harness_id: &str,
) -> Option<ManagedHarnessRecord> {
    let manifest = load_managed_manifest(orbit_home);
    manifest.harnesses.get(harness_id).cloned()
}

fn current_os_arch() -> (&'static str, &'static str) {
    (std::env::consts::OS, std::env::consts::ARCH)
}

fn claude_platform_key() -> Option<&'static str> {
    match current_os_arch() {
        ("macos", "aarch64") => Some("darwin-arm64"),
        ("macos", "x86_64") => Some("darwin-x64"),
        ("linux", "x86_64") => Some("linux-x64"),
        ("linux", "aarch64") => Some("linux-arm64"),
        ("windows", "x86_64") => Some("win32-x64"),
        ("windows", "aarch64") => Some("win32-arm64"),
        _ => None,
    }
}

fn opencode_asset_patterns() -> Vec<String> {
    match current_os_arch() {
        ("macos", "aarch64") => vec![
            "opencode-darwin-arm64.zip".into(),
            "opencode-darwin-arm64.tar.gz".into(),
        ],
        ("macos", "x86_64") => vec![
            "opencode-darwin-x64.zip".into(),
            "opencode-darwin-x64.tar.gz".into(),
        ],
        ("linux", "x86_64") => vec![
            "opencode-linux-x64.tar.gz".into(),
            "opencode-linux-x64-musl.tar.gz".into(),
        ],
        ("linux", "aarch64") => vec![
            "opencode-linux-arm64.tar.gz".into(),
            "opencode-linux-arm64-musl.tar.gz".into(),
        ],
        ("windows", "x86_64") => vec!["opencode-windows-x64.zip".into()],
        ("windows", "aarch64") => vec!["opencode-windows-arm64.zip".into()],
        _ => Vec::new(),
    }
}

fn goose_asset_patterns() -> Vec<String> {
    match current_os_arch() {
        ("macos", "aarch64") => vec![
            "goose-aarch64-apple-darwin.tar.gz".into(),
            "goose-aarch64-apple-darwin.zip".into(),
        ],
        ("macos", "x86_64") => vec![
            "goose-x86_64-apple-darwin.tar.gz".into(),
            "goose-x86_64-apple-darwin.zip".into(),
        ],
        ("linux", "x86_64") => vec![
            "goose-x86_64-unknown-linux-gnu.tar.gz".into(),
            "goose-x86_64-unknown-linux-musl.tar.gz".into(),
        ],
        ("linux", "aarch64") => vec![
            "goose-aarch64-unknown-linux-gnu.tar.gz".into(),
            "goose-aarch64-unknown-linux-musl.tar.gz".into(),
        ],
        ("windows", "x86_64") => vec!["goose-x86_64-pc-windows-msvc.zip".into()],
        ("windows", "aarch64") => vec!["goose-aarch64-pc-windows-msvc.zip".into()],
        _ => Vec::new(),
    }
}

fn copilot_asset_patterns() -> Vec<String> {
    match current_os_arch() {
        ("macos", "aarch64") => vec![
            "copilot-darwin-arm64.tar.gz".into(),
            "copilot-darwin-arm64.zip".into(),
        ],
        ("macos", "x86_64") => vec![
            "copilot-darwin-x64.tar.gz".into(),
            "copilot-darwin-x64.zip".into(),
        ],
        ("linux", "x86_64") => vec!["copilot-linux-x64.tar.gz".into()],
        ("linux", "aarch64") => vec!["copilot-linux-arm64.tar.gz".into()],
        ("windows", "x86_64") => vec![
            "copilot-win32-x64.zip".into(),
            "copilot-windows-x64.zip".into(),
        ],
        ("windows", "aarch64") => vec![
            "copilot-win32-arm64.zip".into(),
            "copilot-windows-arm64.zip".into(),
        ],
        _ => Vec::new(),
    }
}

fn uv_asset_patterns() -> Vec<String> {
    match current_os_arch() {
        ("macos", "aarch64") => vec!["uv-aarch64-apple-darwin.tar.gz".into()],
        ("macos", "x86_64") => vec!["uv-x86_64-apple-darwin.tar.gz".into()],
        ("linux", "x86_64") => vec![
            "uv-x86_64-unknown-linux-musl.tar.gz".into(),
            "uv-x86_64-unknown-linux-gnu.tar.gz".into(),
        ],
        ("linux", "aarch64") => vec![
            "uv-aarch64-unknown-linux-musl.tar.gz".into(),
            "uv-aarch64-unknown-linux-gnu.tar.gz".into(),
        ],
        ("windows", "x86_64") => vec!["uv-x86_64-pc-windows-msvc.zip".into()],
        ("windows", "aarch64") => vec!["uv-aarch64-pc-windows-msvc.zip".into()],
        _ => Vec::new(),
    }
}

fn node_platform_archive_suffix() -> Option<(&'static str, &'static str)> {
    match current_os_arch() {
        ("macos", "aarch64") => Some(("darwin-arm64", "tar.gz")),
        ("macos", "x86_64") => Some(("darwin-x64", "tar.gz")),
        ("linux", "x86_64") => Some(("linux-x64", "tar.gz")),
        ("linux", "aarch64") => Some(("linux-arm64", "tar.gz")),
        ("windows", "x86_64") => Some(("win-x64", "zip")),
        ("windows", "aarch64") => Some(("win-arm64", "zip")),
        _ => None,
    }
}

fn resolve_install_recipe(orbit_home: &Path, harness_id: &str) -> Option<(String, InstallRecipe)> {
    let norm = crate::harness_update::normalize_harness_id(harness_id);
    if let Some(kind) = ProviderKind::from_slug(&norm).filter(|k| *k != ProviderKind::Acp) {
        let display = kind.display_name().to_string();
        let recipe = match kind {
            ProviderKind::ClaudeCode => {
                claude_platform_key().map(|_| InstallRecipe::ClaudeNative)?
            }
            ProviderKind::Codex => {
                let patterns = native::codex_asset_patterns(current_os_arch());
                if !patterns.is_empty() {
                    InstallRecipe::GitHubBinary {
                        owner: "openai",
                        repo: "codex",
                        binary_name: "codex",
                        asset_patterns: patterns,
                    }
                } else {
                    InstallRecipe::NpmPackage {
                        package: "@openai/codex".into(),
                        binary_name: "codex".into(),
                    }
                }
            }
            ProviderKind::OpenCode => {
                let patterns = opencode_asset_patterns();
                if !patterns.is_empty() {
                    InstallRecipe::GitHubBinary {
                        owner: "anomalyco",
                        repo: "opencode",
                        binary_name: "opencode",
                        asset_patterns: patterns,
                    }
                } else {
                    InstallRecipe::NpmPackage {
                        package: "opencode-ai".into(),
                        binary_name: "opencode".into(),
                    }
                }
            }
            ProviderKind::Goose => {
                let patterns = goose_asset_patterns();
                if patterns.is_empty() {
                    return None;
                }
                InstallRecipe::GitHubBinary {
                    owner: "aaif-goose",
                    repo: "goose",
                    binary_name: "goose",
                    asset_patterns: patterns,
                }
            }
            ProviderKind::Copilot => {
                let patterns = copilot_asset_patterns();
                if !patterns.is_empty() {
                    InstallRecipe::GitHubBinary {
                        owner: "github",
                        repo: "copilot-cli",
                        binary_name: "copilot",
                        asset_patterns: patterns,
                    }
                } else {
                    InstallRecipe::NpmPackage {
                        package: "@github/copilot".into(),
                        binary_name: "copilot".into(),
                    }
                }
            }
            ProviderKind::Pi => InstallRecipe::NpmPackage {
                package: "@mariozechner/pi-coding-agent".into(),
                binary_name: "pi".into(),
            },
            ProviderKind::GeminiCli => InstallRecipe::NpmPackage {
                package: "@google/gemini-cli".into(),
                binary_name: "gemini".into(),
            },
            ProviderKind::Cline => InstallRecipe::NpmPackage {
                package: "cline".into(),
                binary_name: "cline".into(),
            },
            ProviderKind::Augment => InstallRecipe::NpmPackage {
                package: "@augmentcode/auggie".into(),
                binary_name: "auggie".into(),
            },
            ProviderKind::Dsh => InstallRecipe::NpmPackage {
                package: "@deepseek-ai/dsh".into(),
                binary_name: "dsh".into(),
            },
            ProviderKind::Kimi => InstallRecipe::UvToolPackage {
                package: "kimi-cli".into(),
                binary_name: "kimi".into(),
            },
            ProviderKind::MistralVibe => InstallRecipe::UvToolPackage {
                package: "mistral-vibe".into(),
                binary_name: "vibe-acp".into(),
            },
            ProviderKind::Antigravity => {
                InstallRecipe::AntigravityNative(native::agy_platform(current_os_arch())?)
            }
            ProviderKind::CursorAgent | ProviderKind::Acp => {
                return None;
            }
        };
        return Some((display, recipe));
    }

    let agent_id = norm.strip_prefix("acp:")?;
    if agent_id == "hermes" {
        return Some((
            "Hermes Agent".to_string(),
            InstallRecipe::UvToolPackage {
                package: "hermes-agent".into(),
                binary_name: "hermes".into(),
            },
        ));
    }

    if let Some(archive) = resolve_acp_binary_archive(orbit_home, agent_id) {
        let display = list_acp_agents(orbit_home)
            .into_iter()
            .find(|a| a.spec.id == agent_id)
            .map(|a| a.spec.name)
            .unwrap_or_else(|| agent_id.to_string());
        return Some((
            display,
            InstallRecipe::AcpBinaryArchive {
                agent_id: agent_id.to_string(),
                binary_name: archive.command,
                archive_url: archive.archive_url,
                sha256: archive.sha256,
                version: archive.version,
            },
        ));
    }

    // Fallback for ACP registry agents backed by npx / uvx / safe npm or uv install_hint
    let entry = list_acp_agents(orbit_home)
        .into_iter()
        .find(|a| a.spec.id == agent_id)?;
    if entry.spec.command == "npx"
        && let Some(pkg) = entry
            .spec
            .args
            .iter()
            .find(|a| !a.starts_with('-'))
            .filter(|p| is_safe_package_name(p))
    {
        return Some((
            entry.spec.name,
            InstallRecipe::NpmPackage {
                package: pkg.clone(),
                binary_name: agent_id.to_string(),
            },
        ));
    }
    if entry.spec.command == "uvx"
        && let Some(pkg) = entry
            .spec
            .args
            .iter()
            .find(|a| !a.starts_with('-'))
            .filter(|p| is_safe_package_name(p))
    {
        return Some((
            entry.spec.name,
            InstallRecipe::UvToolPackage {
                package: pkg.clone(),
                binary_name: agent_id.to_string(),
            },
        ));
    }
    None
}

fn is_safe_package_name(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= 160
        && !raw.starts_with('-')
        && !raw.contains("..")
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'@' | b'/' | b'-' | b'_' | b'.'))
}

fn has_host_npm_or_managed_node(orbit_home: &Path) -> bool {
    let tools_root = orbit_managed_tools_root(Some(orbit_home));
    if newest_runtime_bin_dir(&tools_root.join("runtimes").join("node"), cfg!(windows)).is_some() {
        return true;
    }
    find_executable("npm").is_some()
}

fn has_host_uv_or_managed_uv(orbit_home: &Path) -> bool {
    let tools_root = orbit_managed_tools_root(Some(orbit_home));
    if newest_runtime_bin_dir(&tools_root.join("runtimes").join("uv"), true).is_some() {
        return true;
    }
    find_executable("uv").is_some()
}

/// Inspect whether `harness_id` supports one-click installation into Orbit's user tools directory
/// and return a transparent human-readable preview (plus whether Node/uv runtime bootstrap is needed).
pub fn inspect_install_plan(orbit_home: &Path, harness_id: &str) -> InstallPlanPreview {
    let Some((display_name, recipe)) = resolve_install_recipe(orbit_home, harness_id) else {
        return InstallPlanPreview {
            method: CliInstallMethod::Unsupported,
            can_install: false,
            preview: None,
            requires_runtime_bootstrap: None,
        };
    };

    let bin_dir = orbit_managed_tools_root(Some(orbit_home)).join("bin");
    let target_display = bin_dir.display();
    match recipe {
        InstallRecipe::AntigravityNative(_) => InstallPlanPreview {
            method: CliInstallMethod::NativeBinary,
            can_install: true,
            preview: Some(format!(
                "Download agy from Google (SHA-512 verified) -> {target_display}"
            )),
            requires_runtime_bootstrap: None,
        },
        InstallRecipe::ClaudeNative => InstallPlanPreview {
            method: CliInstallMethod::NativeBinary,
            can_install: true,
            preview: Some(format!(
                "Download {display_name} native binary (SHA-256 verified) -> {target_display}"
            )),
            requires_runtime_bootstrap: None,
        },
        InstallRecipe::GitHubBinary {
            owner,
            repo,
            binary_name,
            ..
        } => InstallPlanPreview {
            method: CliInstallMethod::NativeBinary,
            can_install: true,
            preview: Some(format!(
                "Download {binary_name} from github.com/{owner}/{repo} -> {target_display}"
            )),
            requires_runtime_bootstrap: None,
        },
        InstallRecipe::AcpBinaryArchive {
            binary_name,
            archive_url,
            ..
        } => InstallPlanPreview {
            method: CliInstallMethod::AcpRegistryArchive,
            can_install: true,
            preview: Some(format!(
                "Download {binary_name} archive ({archive_url}) -> {target_display}"
            )),
            requires_runtime_bootstrap: None,
        },
        InstallRecipe::NpmPackage { package, .. } => {
            let needs_node = !has_host_npm_or_managed_node(orbit_home);
            InstallPlanPreview {
                method: CliInstallMethod::NpmUserPrefix,
                can_install: true,
                preview: Some(format!(
                    "Install npm package `{package}` into user directory ({target_display})"
                )),
                requires_runtime_bootstrap: needs_node
                    .then(|| "Node.js 22 LTS (~30 MB, user-local)".to_string()),
            }
        }
        InstallRecipe::UvToolPackage { package, .. } => {
            let needs_uv = !has_host_uv_or_managed_uv(orbit_home);
            InstallPlanPreview {
                method: CliInstallMethod::UvTool,
                can_install: true,
                preview: Some(format!(
                    "Install `{package}` via uv into user directory ({target_display})"
                )),
                requires_runtime_bootstrap: needs_uv
                    .then(|| "uv (~15 MB static binary, user-local)".to_string()),
            }
        }
    }
}

/// Execute a one-click installation of `harness_id` into Orbit's user-scoped tools directory,
/// emitting streaming progress updates through `on_progress` and honoring cancellation via `cancel_rx`.
pub async fn install_cli_harness(
    orbit_home: &Path,
    job_id: String,
    harness_id: &str,
    expose_in_local_bin: bool,
    cancel_rx: watch::Receiver<bool>,
    on_progress: InstallProgressCallback,
) -> Result<CliHarnessInstallJob, String> {
    let norm_id = crate::harness_update::normalize_harness_id(harness_id);
    let Some((display_name, recipe)) = resolve_install_recipe(orbit_home, &norm_id) else {
        return Err(format!(
            "One-click install is not available for `{norm_id}` on this platform."
        ));
    };

    let can_login = can_harness_guided_login(&norm_id);
    let mut job = CliHarnessInstallJob {
        job_id,
        harness_id: norm_id.clone(),
        display_name: display_name.clone(),
        stage: CliInstallStage::Resolving,
        progress_pct: Some(2),
        bytes_downloaded: 0,
        bytes_total: None,
        stage_detail: Some(format!("Resolving latest release for {display_name}…")),
        installed_version: None,
        executable_path: None,
        user_bin_link: None,
        can_guided_login: can_login,
        error: None,
    };
    on_progress(job.clone());

    let tools_root = orbit_managed_tools_root(Some(orbit_home));
    let staging_dir = tools_root.join(".staging").join(&job.job_id);
    fs::create_dir_all(&staging_dir)
        .map_err(|e| format!("failed to create install staging dir: {e}"))?;

    let result = match recipe {
        InstallRecipe::AntigravityNative(platform) => {
            native::install_agy(
                orbit_home,
                &tools_root,
                &staging_dir,
                platform,
                expose_in_local_bin,
                &cancel_rx,
                &on_progress,
                &mut job,
            )
            .await
        }
        InstallRecipe::ClaudeNative => {
            install_claude_native(
                orbit_home,
                &tools_root,
                &staging_dir,
                expose_in_local_bin,
                &cancel_rx,
                &on_progress,
                &mut job,
            )
            .await
        }
        InstallRecipe::GitHubBinary {
            owner,
            repo,
            binary_name,
            asset_patterns,
        } => {
            let gh_res = install_github_binary(
                orbit_home,
                &tools_root,
                &staging_dir,
                owner,
                repo,
                binary_name,
                &asset_patterns,
                expose_in_local_bin,
                &cancel_rx,
                &on_progress,
                &mut job,
            )
            .await;
            // Fallback to npm user-prefix for Copilot/Codex/OpenCode if GitHub release asset pattern missed
            if gh_res.is_err() && !*cancel_rx.borrow() {
                let fallback_pkg = match norm_id.as_str() {
                    "copilot" => Some(("@github/copilot", "copilot")),
                    // Never hide a checksum or package-layout failure by installing
                    // something else. Keep the existing npm fallback for unavailable releases.
                    "codex" if job.stage == CliInstallStage::Resolving => {
                        Some(("@openai/codex", "codex"))
                    }
                    "opencode" => Some(("opencode-ai", "opencode")),
                    _ => None,
                };
                if let Some((pkg, bin)) = fallback_pkg {
                    warn!(
                        harness = %norm_id,
                        error = ?gh_res.as_ref().err(),
                        "GitHub binary release install failed; falling back to isolated npm user prefix"
                    );
                    install_npm_package(
                        orbit_home,
                        &tools_root,
                        &staging_dir,
                        pkg,
                        bin,
                        expose_in_local_bin,
                        &cancel_rx,
                        &on_progress,
                        &mut job,
                    )
                    .await
                } else {
                    gh_res
                }
            } else {
                gh_res
            }
        }
        InstallRecipe::AcpBinaryArchive {
            agent_id,
            binary_name,
            archive_url,
            sha256,
            version,
        } => {
            install_acp_archive(
                orbit_home,
                &tools_root,
                &staging_dir,
                &agent_id,
                &binary_name,
                &archive_url,
                sha256.as_deref(),
                version.as_deref(),
                expose_in_local_bin,
                &cancel_rx,
                &on_progress,
                &mut job,
            )
            .await
        }
        InstallRecipe::NpmPackage {
            package,
            binary_name,
        } => {
            install_npm_package(
                orbit_home,
                &tools_root,
                &staging_dir,
                &package,
                &binary_name,
                expose_in_local_bin,
                &cancel_rx,
                &on_progress,
                &mut job,
            )
            .await
        }
        InstallRecipe::UvToolPackage {
            package,
            binary_name,
        } => {
            install_uv_tool_package(
                orbit_home,
                &tools_root,
                &staging_dir,
                &package,
                &binary_name,
                expose_in_local_bin,
                &cancel_rx,
                &on_progress,
                &mut job,
            )
            .await
        }
    };

    let _ = fs::remove_dir_all(&staging_dir);

    match result {
        Ok(record) => {
            invalidate_windows_fresh_path_cache();
            let mut manifest = load_managed_manifest(orbit_home);
            manifest.version = 1;
            manifest.harnesses.insert(norm_id.clone(), record.clone());
            if let Err(err) = save_managed_manifest(orbit_home, &manifest) {
                warn!(harness = %norm_id, error = %err, "Failed to save managed tools manifest");
            }

            job.stage = CliInstallStage::Completed;
            job.progress_pct = Some(100);
            job.installed_version = record.version;
            job.executable_path = Some(record.bin_link);
            job.user_bin_link = record.user_bin_link;
            job.stage_detail = Some(format!("{display_name} installed and ready"));
            job.error = None;
            on_progress(job.clone());
            info!(
                harness = %norm_id,
                version = ?job.installed_version,
                path = ?job.executable_path,
                user_link = ?job.user_bin_link,
                "One-click CLI harness installation completed"
            );
            Ok(job)
        }
        Err(err) => {
            if *cancel_rx.borrow() {
                job.stage = CliInstallStage::Cancelled;
                job.stage_detail = Some("Installation cancelled".to_string());
                job.error = Some("Installation cancelled by user".to_string());
            } else {
                job.stage = CliInstallStage::Failed;
                job.stage_detail = Some("Installation failed".to_string());
                job.error = Some(err.clone());
            }
            on_progress(job.clone());
            Err(err)
        }
    }
}

/// Remove an Orbit-managed CLI installation cleanly from the user tools directory (and remove its
/// `~/.local/bin` link ONLY when that link points into Orbit's managed tools tree).
pub async fn uninstall_cli_harness(orbit_home: &Path, harness_id: &str) -> Result<bool, String> {
    let norm_id = crate::harness_update::normalize_harness_id(harness_id);
    let mut manifest = load_managed_manifest(orbit_home);
    let Some(record) = manifest.harnesses.remove(&norm_id) else {
        return Ok(false);
    };

    let tools_root = orbit_managed_tools_root(Some(orbit_home));
    let tools_canon = fs::canonicalize(&tools_root).unwrap_or_else(|_| tools_root.clone());

    // Remove Orbit-created link in ~/.local/bin ONLY if it still targets inside tools_root.
    if let Some(ref user_link_raw) = record.user_bin_link {
        let user_link = PathBuf::from(user_link_raw);
        if is_orbit_owned_user_link(&user_link, &tools_root, &tools_canon) {
            let _ = fs::remove_file(&user_link);
        }
    }

    // Remove link inside <tools>/bin
    let bin_link = PathBuf::from(&record.bin_link);
    if bin_link.starts_with(&tools_root) || bin_link.starts_with(&tools_canon) {
        let _ = fs::remove_file(&bin_link);
    }

    // Remove versioned package directory if isolated inside <tools>/packages
    if let Some(ref pkg_dir_raw) = record.package_dir {
        let pkg_dir = PathBuf::from(pkg_dir_raw);
        let packages_root = tools_root.join("packages");
        if pkg_dir.starts_with(&packages_root) {
            let _ = fs::remove_dir_all(&pkg_dir);
        }
    }

    // Clean package manager records inside Orbit's private prefix
    if let Some(ref pkg) = record.package_name {
        match record.method {
            CliInstallMethod::NpmUserPrefix => {
                if let Some((npm_bin, node_bin_dir)) = resolve_npm_binary(orbit_home) {
                    let prefix = tools_root.join("npm-prefix");
                    let mut cmd = tokio::process::Command::new(npm_bin);
                    cmd.args(["uninstall", "--prefix"])
                        .arg(&prefix)
                        .arg(pkg)
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null());
                    if let Some(nd) = node_bin_dir {
                        prepend_dir_to_cmd_path(&mut cmd, &nd);
                    }
                    let _ = tokio::time::timeout(Duration::from_secs(30), cmd.status()).await;
                }
            }
            CliInstallMethod::UvTool => {
                if let Some(uv_bin) = resolve_uv_binary(orbit_home) {
                    let mut cmd = tokio::process::Command::new(uv_bin);
                    cmd.args(["tool", "uninstall", pkg])
                        .env("UV_TOOL_DIR", tools_root.join("uv-tools"))
                        .env("UV_TOOL_BIN_DIR", tools_root.join("bin"))
                        .env("UV_PYTHON_INSTALL_DIR", tools_root.join("uv-python"))
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null());
                    let _ = tokio::time::timeout(Duration::from_secs(30), cmd.status()).await;
                }
            }
            _ => {}
        }
    }

    save_managed_manifest(orbit_home, &manifest)?;
    invalidate_windows_fresh_path_cache();
    info!(harness = %norm_id, "Uninstalled Orbit-managed CLI harness");
    Ok(true)
}

fn is_orbit_owned_user_link(user_link: &Path, tools_root: &Path, tools_canon: &Path) -> bool {
    if !user_link.exists() && fs::symlink_metadata(user_link).is_err() {
        return false;
    }
    #[cfg(unix)]
    {
        if let Ok(target) = fs::read_link(user_link) {
            let resolved = if target.is_absolute() {
                target
            } else {
                user_link
                    .parent()
                    .unwrap_or_else(|| Path::new("/"))
                    .join(target)
            };
            let canon = fs::canonicalize(&resolved).unwrap_or(resolved);
            return canon.starts_with(tools_root) || canon.starts_with(tools_canon);
        }
        false
    }
    #[cfg(windows)]
    {
        if let Ok(text) = fs::read_to_string(user_link) {
            let tools_str = tools_root.to_string_lossy();
            let canon_str = tools_canon.to_string_lossy();
            if text.contains("ORBIT-MANAGED-SHIM")
                && (text.contains(tools_str.as_ref()) || text.contains(canon_str.as_ref()))
            {
                return true;
            }
        }
        if let Ok(canon) = fs::canonicalize(user_link) {
            return canon.starts_with(tools_root) || canon.starts_with(tools_canon);
        }
        false
    }
}

fn check_cancelled(cancel_rx: &watch::Receiver<bool>) -> Result<(), String> {
    if *cancel_rx.borrow() {
        Err("Installation cancelled by user".to_string())
    } else {
        Ok(())
    }
}

fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            !(v4.is_private()
                || v4.is_loopback()
                || v4.is_link_local()
                || v4.is_broadcast()
                || v4.is_documentation()
                || v4.is_unspecified()
                || v4.is_multicast()
                || (v4.octets()[0] == 100 && (v4.octets()[1] & 0b1100_0000) == 64))
        }
        IpAddr::V6(v6) => {
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_public_ip(IpAddr::V4(v4));
            }
            !(v6.is_loopback()
                || v6.is_unspecified()
                || v6.is_multicast()
                || (v6.segments()[0] & 0xfe00) == 0xfc00
                || (v6.segments()[0] & 0xffc0) == 0xfe80)
        }
    }
}

fn is_allowed_host(host: &str, original_host: &str) -> bool {
    let lower = host.to_ascii_lowercase();
    if lower == original_host.to_ascii_lowercase() {
        return true;
    }
    ALLOWED_DOWNLOAD_HOSTS
        .iter()
        .any(|allowed| lower == *allowed || lower.ends_with(&format!(".{allowed}")))
}

async fn validate_and_resolve_https_url(
    raw_url: &str,
    allow_loopback_for_test: bool,
) -> Result<(reqwest::Url, String, Vec<SocketAddr>), String> {
    let parsed = reqwest::Url::parse(raw_url.trim())
        .map_err(|e| format!("invalid download URL `{raw_url}`: {e}"))?;
    if !allow_loopback_for_test && parsed.scheme() != "https" {
        return Err(format!("refusing non-HTTPS download URL: `{raw_url}`"));
    }
    if allow_loopback_for_test && !matches!(parsed.scheme(), "http" | "https") {
        return Err(format!("unsupported scheme in test URL: `{raw_url}`"));
    }
    let host_raw = parsed
        .host_str()
        .ok_or_else(|| format!("download URL missing host: `{raw_url}`"))?;
    let host = host_raw
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(host_raw)
        .to_string();
    let port = parsed.port_or_known_default().unwrap_or(443);

    if let Ok(ip) = host.parse::<IpAddr>() {
        if !allow_loopback_for_test && !is_public_ip(ip) {
            return Err(format!("refusing non-public download host `{host}`"));
        }
        return Ok((parsed, host, vec![SocketAddr::new(ip, port)]));
    }

    let addrs: Vec<SocketAddr> = tokio::time::timeout(
        Duration::from_secs(8),
        tokio::net::lookup_host((host.as_str(), port)),
    )
    .await
    .map_err(|_| format!("DNS lookup timed out for `{host}`"))?
    .map_err(|e| format!("DNS lookup failed for `{host}`: {e}"))?
    .collect();

    if addrs.is_empty() {
        return Err(format!("DNS lookup returned no addresses for `{host}`"));
    }
    if !allow_loopback_for_test && addrs.iter().any(|a| !is_public_ip(a.ip())) {
        return Err(format!(
            "refusing download host `{host}` resolving to private/loopback IP"
        ));
    }
    Ok((parsed, host, addrs))
}

async fn http_get_follow_allowlisted(
    raw_url: &str,
    extra_headers: &[(&str, &str)],
    allow_loopback_for_test: bool,
) -> Result<reqwest::Response, String> {
    let initial_url =
        reqwest::Url::parse(raw_url.trim()).map_err(|e| format!("invalid URL `{raw_url}`: {e}"))?;
    let original_host = initial_url
        .host_str()
        .unwrap_or_default()
        .to_ascii_lowercase();

    let mut current_url = raw_url.to_string();
    for _hop in 0..=5 {
        let (parsed, host, addrs) =
            validate_and_resolve_https_url(&current_url, allow_loopback_for_test).await?;
        let mut builder = reqwest::Client::builder()
            .connect_timeout(DOWNLOAD_CONNECT_TIMEOUT)
            .timeout(DOWNLOAD_TOTAL_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
            .user_agent(format!("orbit/{}", env!("CARGO_PKG_VERSION")));
        if host.parse::<IpAddr>().is_err() {
            builder = builder.resolve_to_addrs(&host, &addrs);
        }
        let client = builder
            .build()
            .map_err(|e| format!("failed to build HTTP client: {e}"))?;
        let mut req = client.get(parsed.clone());
        for (k, v) in extra_headers {
            req = req.header(*k, *v);
        }
        let resp = req
            .send()
            .await
            .map_err(|e| format!("HTTP request failed for `{current_url}`: {e}"))?;
        if resp.status().is_redirection() {
            let loc = resp
                .headers()
                .get(reqwest::header::LOCATION)
                .and_then(|v| v.to_str().ok())
                .ok_or_else(|| format!("redirect missing Location header from `{current_url}`"))?;
            let next = parsed
                .join(loc)
                .map_err(|e| format!("invalid redirect target `{loc}`: {e}"))?;
            let next_host = next.host_str().unwrap_or_default();
            if !allow_loopback_for_test && !is_allowed_host(next_host, &original_host) {
                return Err(format!(
                    "refusing redirect to unapproved host `{next_host}`"
                ));
            }
            current_url = next.to_string();
            continue;
        }
        if !resp.status().is_success() {
            return Err(format!(
                "download failed with HTTP {} for `{current_url}`",
                resp.status()
            ));
        }
        return Ok(resp);
    }
    Err(format!("too many redirects downloading `{raw_url}`"))
}

async fn fetch_text_limited(
    raw_url: &str,
    extra_headers: &[(&str, &str)],
    allow_loopback_for_test: bool,
) -> Result<String, String> {
    let mut resp =
        http_get_follow_allowlisted(raw_url, extra_headers, allow_loopback_for_test).await?;
    let mut bytes = Vec::new();
    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|e| format!("failed reading response body: {e}"))?
    {
        if bytes.len().saturating_add(chunk.len()) > MAX_METADATA_BYTES {
            return Err("metadata response exceeded size cap".to_string());
        }
        bytes.extend_from_slice(&chunk);
    }
    String::from_utf8(bytes).map_err(|e| format!("metadata response is not valid UTF-8: {e}"))
}

enum DownloadChecksum<'a> {
    Sha256(Option<&'a str>),
    AntigravitySha512(&'a str),
}

#[allow(clippy::too_many_arguments)]
async fn download_verified_file(
    raw_url: &str,
    dest_path: &Path,
    checksum: DownloadChecksum<'_>,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
    pct_range: (u8, u8),
    allow_loopback_for_test: bool,
) -> Result<String, String> {
    check_cancelled(cancel_rx)?;
    job.stage = CliInstallStage::Downloading;
    job.bytes_downloaded = 0;
    job.bytes_total = None;
    job.progress_pct = Some(pct_range.0);
    on_progress(job.clone());

    let mut resp = http_get_follow_allowlisted(raw_url, &[], allow_loopback_for_test).await?;
    let total = resp.content_length();
    job.bytes_total = total;
    on_progress(job.clone());

    if let Some(parent) = dest_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed creating parent directory {}: {e}", parent.display()))?;
    }
    let mut file = File::create(dest_path).map_err(|e| {
        format!(
            "failed creating download target {}: {e}",
            dest_path.display()
        )
    })?;
    let mut hasher = Sha256::new();
    let mut sha512 = matches!(checksum, DownloadChecksum::AntigravitySha512(_)).then(Sha512::new);
    // Google's Windows asset is a raw executable, not a compressed archive.
    let byte_limit = if cfg!(windows) && sha512.is_some() {
        MAX_EXTRACTED_BYTES
    } else {
        MAX_ARCHIVE_BYTES as u64
    };
    let mut downloaded: u64 = 0;
    let mut last_reported_pct = pct_range.0;

    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|e| format!("download interrupted: {e}"))?
    {
        check_cancelled(cancel_rx)?;
        downloaded = downloaded.saturating_add(chunk.len() as u64);
        if downloaded > byte_limit {
            return Err(format!(
                "download exceeded {} MiB safety cap",
                byte_limit >> 20
            ));
        }
        hasher.update(&chunk);
        if let Some(h) = &mut sha512 {
            h.update(&chunk);
        }
        file.write_all(&chunk)
            .map_err(|e| format!("failed writing downloaded bytes: {e}"))?;

        let pct = match total {
            Some(t) if t > 0 => {
                let span = u64::from(pct_range.1.saturating_sub(pct_range.0));
                let offset = (downloaded.saturating_mul(span) / t).min(span) as u8;
                pct_range.0.saturating_add(offset)
            }
            _ => pct_range.0,
        };
        if pct >= last_reported_pct.saturating_add(2) || downloaded == total.unwrap_or(u64::MAX) {
            last_reported_pct = pct;
            job.bytes_downloaded = downloaded;
            job.progress_pct = Some(pct);
            on_progress(job.clone());
        }
    }
    file.sync_all()
        .map_err(|e| format!("failed syncing downloaded file: {e}"))?;

    job.stage = CliInstallStage::Verifying;
    job.bytes_downloaded = downloaded;
    job.progress_pct = Some(pct_range.1);
    let algorithm = if sha512.is_some() {
        "SHA-512"
    } else {
        "SHA-256"
    };
    job.stage_detail = Some(format!("Verifying {algorithm} checksum…"));
    on_progress(job.clone());

    let actual_hex = hex_encode(&hasher.finalize());
    let expected = match checksum {
        DownloadChecksum::Sha256(hash) => hash
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(|v| v.strip_prefix("sha256:").unwrap_or(v)),
        DownloadChecksum::AntigravitySha512(hash) => Some(hash),
    };
    if let Some(expected) = expected {
        let actual = sha512
            .map(|h| hex_encode(&h.finalize()))
            .unwrap_or_else(|| actual_hex.clone());
        if !actual.eq_ignore_ascii_case(expected) {
            drop(file);
            let _ = fs::remove_file(dest_path);
            return Err(format!(
                "{algorithm} checksum mismatch (expected {expected}, got {actual})"
            ));
        }
    }
    Ok(actual_hex)
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn validate_safe_relative_archive_path(raw: &Path) -> Result<PathBuf, String> {
    let mut clean = PathBuf::new();
    for comp in raw.components() {
        match comp {
            Component::Normal(part) => {
                let s = part.to_string_lossy();
                if s.contains('\0') {
                    return Err("archive entry contains NUL byte".to_string());
                }
                clean.push(part);
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!(
                    "archive entry `{}` escapes extraction root",
                    raw.display()
                ));
            }
        }
    }
    if clean.as_os_str().is_empty() {
        return Err("archive entry resolves to empty path".to_string());
    }
    Ok(clean)
}

/// Safely extract a `.tar.gz` / `.tgz` or `.zip` archive into `dest_dir`, strictly rejecting
/// path traversal, symlink escapes, and decompression bombs.
pub(crate) fn extract_archive_safe(archive_path: &Path, dest_dir: &Path) -> Result<(), String> {
    fs::create_dir_all(dest_dir)
        .map_err(|e| format!("failed creating extraction dir {}: {e}", dest_dir.display()))?;
    let name = archive_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();

    if name.ends_with(".zip") {
        extract_zip_safe(archive_path, dest_dir)
    } else if name.ends_with(".tar.gz") || name.ends_with(".tgz") {
        extract_targz_safe(archive_path, dest_dir, MAX_EXTRACTED_BYTES)
    } else {
        Err(format!(
            "unsupported archive format for `{}` (expected .tar.gz, .tgz, or .zip)",
            archive_path.display()
        ))
    }
}

fn extract_targz_safe(archive_path: &Path, dest_dir: &Path, byte_limit: u64) -> Result<(), String> {
    let file = File::open(archive_path)
        .map_err(|e| format!("failed opening archive {}: {e}", archive_path.display()))?;
    let decoder = flate2::read::GzDecoder::new(file);
    let mut archive = tar::Archive::new(decoder);
    let mut total_bytes: u64 = 0;
    let mut file_count: usize = 0;

    let entries = archive
        .entries()
        .map_err(|e| format!("failed reading tar archive entries: {e}"))?;
    for entry_res in entries {
        let mut entry = entry_res.map_err(|e| format!("corrupt tar entry: {e}"))?;
        file_count += 1;
        if file_count > MAX_EXTRACTED_FILES {
            return Err("archive exceeded maximum entry count limit".to_string());
        }
        let raw_path = entry
            .path()
            .map_err(|e| format!("invalid tar entry path: {e}"))?
            .into_owned();
        if raw_path == Path::new(".") || raw_path.as_os_str().is_empty() {
            continue;
        }
        let rel = validate_safe_relative_archive_path(&raw_path)?;
        let out_path = dest_dir.join(&rel);
        let entry_type = entry.header().entry_type();

        if entry_type.is_dir() {
            fs::create_dir_all(&out_path)
                .map_err(|e| format!("failed creating dir {}: {e}", out_path.display()))?;
        } else if entry_type.is_file() {
            if let Some(parent) = out_path.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| format!("failed creating parent {}: {e}", parent.display()))?;
            }
            let mut out = File::create(&out_path)
                .map_err(|e| format!("failed creating file {}: {e}", out_path.display()))?;
            let copied = copy_bounded(&mut entry, &mut out, &mut total_bytes, byte_limit)?;
            debug!(path = %rel.display(), bytes = copied, "extracted tar file");
            #[cfg(unix)]
            if let Ok(mode) = entry.header().mode() {
                use std::os::unix::fs::PermissionsExt;
                let perm = if mode & 0o111 != 0 { 0o755 } else { 0o644 };
                let _ = fs::set_permissions(&out_path, fs::Permissions::from_mode(perm));
            }
        } else if entry_type.is_symlink() {
            // Only allow relative symlinks that stay strictly inside `dest_dir`
            let link_target = entry
                .link_name()
                .map_err(|e| format!("invalid tar symlink target: {e}"))?
                .ok_or_else(|| "tar symlink missing target".to_string())?
                .into_owned();
            if link_target.is_absolute() {
                return Err(format!(
                    "refusing absolute symlink `{}` in archive",
                    link_target.display()
                ));
            }
            let parent = out_path.parent().unwrap_or(dest_dir);
            let normalized = normalize_lexical_path(&parent.join(&link_target));
            let dest_norm = normalize_lexical_path(dest_dir);
            if !normalized.starts_with(&dest_norm) {
                return Err(format!(
                    "refusing symlink escape `{}` -> `{}`",
                    rel.display(),
                    link_target.display()
                ));
            }
            if let Some(p) = out_path.parent() {
                fs::create_dir_all(p).map_err(|e| format!("mkdir failed: {e}"))?;
            }
            let _ = fs::remove_file(&out_path);
            #[cfg(unix)]
            std::os::unix::fs::symlink(&link_target, &out_path)
                .map_err(|e| format!("failed creating symlink {}: {e}", out_path.display()))?;
        } else {
            // Skip PAX headers, hardlinks, device nodes, fifos
            continue;
        }
    }
    Ok(())
}

fn extract_zip_safe(archive_path: &Path, dest_dir: &Path) -> Result<(), String> {
    let file = File::open(archive_path)
        .map_err(|e| format!("failed opening zip archive {}: {e}", archive_path.display()))?;
    let mut zip = zip::ZipArchive::new(file)
        .map_err(|e| format!("invalid zip archive {}: {e}", archive_path.display()))?;
    if zip.len() > MAX_EXTRACTED_FILES {
        return Err("zip archive exceeded maximum entry count limit".to_string());
    }
    let mut total_bytes: u64 = 0;
    for idx in 0..zip.len() {
        let mut entry = zip
            .by_index(idx)
            .map_err(|e| format!("corrupt zip entry #{idx}: {e}"))?;
        let raw_name = entry.name().to_string();
        if raw_name.is_empty() || raw_name == "." {
            continue;
        }
        let rel = validate_safe_relative_archive_path(Path::new(&raw_name))?;
        let out_path = dest_dir.join(&rel);
        if entry.is_dir() || raw_name.ends_with('/') {
            fs::create_dir_all(&out_path)
                .map_err(|e| format!("failed creating dir {}: {e}", out_path.display()))?;
            continue;
        }
        if entry.is_symlink() {
            return Err(format!("refusing zip symlink entry `{raw_name}`"));
        }
        if let Some(parent) = out_path.parent() {
            fs::create_dir_all(parent)
                .map_err(|e| format!("failed creating parent {}: {e}", parent.display()))?;
        }
        let mut out = File::create(&out_path)
            .map_err(|e| format!("failed creating file {}: {e}", out_path.display()))?;
        copy_bounded(&mut entry, &mut out, &mut total_bytes, MAX_EXTRACTED_BYTES)?;
        #[cfg(unix)]
        if let Some(mode) = entry.unix_mode() {
            use std::os::unix::fs::PermissionsExt;
            let perm = if mode & 0o111 != 0 { 0o755 } else { 0o644 };
            let _ = fs::set_permissions(&out_path, fs::Permissions::from_mode(perm));
        }
    }
    Ok(())
}

fn copy_bounded(
    reader: &mut impl Read,
    writer: &mut impl Write,
    total_bytes: &mut u64,
    byte_limit: u64,
) -> Result<u64, String> {
    let mut buf = [0u8; 32 * 1024];
    let mut copied: u64 = 0;
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| format!("failed reading archive stream: {e}"))?;
        if n == 0 {
            break;
        }
        *total_bytes = total_bytes.saturating_add(n as u64);
        if *total_bytes > byte_limit {
            return Err(format!(
                "extracted archive exceeded {} MiB decompression safety cap",
                byte_limit >> 20
            ));
        }
        writer
            .write_all(&buf[..n])
            .map_err(|e| format!("failed writing extracted file: {e}"))?;
        copied += n as u64;
    }
    Ok(copied)
}

fn normalize_lexical_path(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

fn locate_extracted_binary(root: &Path, binary_name: &str) -> Option<PathBuf> {
    let mut candidates = Vec::with_capacity(3);
    #[cfg(windows)]
    {
        if !binary_name.to_ascii_lowercase().ends_with(".exe") {
            candidates.push(format!("{binary_name}.exe"));
        }
    }
    candidates.push(binary_name.to_string());
    #[cfg(windows)]
    candidates.push(format!("{binary_name}.cmd"));

    let mut stack = vec![(root.to_path_buf(), 0usize)];
    let mut fallback_single_exe: Option<PathBuf> = None;
    let mut exe_count = 0usize;

    while let Some((dir, depth)) = stack.pop() {
        if depth > 4 {
            continue;
        }
        let Ok(entries) = fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                stack.push((path, depth + 1));
                continue;
            }
            if !path.is_file() {
                continue;
            }
            let Some(fname) = path.file_name().and_then(|s| s.to_str()) else {
                continue;
            };
            if candidates.iter().any(|c| {
                #[cfg(windows)]
                {
                    fname.eq_ignore_ascii_case(c)
                }
                #[cfg(not(windows))]
                {
                    fname == c
                }
            }) {
                return Some(path);
            }
            // Match e.g. `codex-aarch64-apple-darwin` -> starts with `<binary_name>-`
            let lower = fname.to_ascii_lowercase();
            let prefix = format!("{}-", binary_name.to_ascii_lowercase());
            if lower.starts_with(&prefix) && !lower.ends_with(".sha256") && !lower.ends_with(".txt")
            {
                fallback_single_exe = Some(path.clone());
                exe_count += 1;
            }
        }
    }

    if exe_count == 1 {
        fallback_single_exe
    } else {
        None
    }
}

fn ensure_executable_permissions(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o755))
            .map_err(|e| format!("failed setting executable bit on {}: {e}", path.display()))?;
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
    Ok(())
}

/// Atomically link `target_exe` into `<tools>/bin/<binary_name>` and optionally create a
/// non-clobbering link in `~/.local/bin/<binary_name>` (or `%USERPROFILE%\.local\bin`).
fn publish_binary_links(
    orbit_home: &Path,
    tools_root: &Path,
    binary_name: &str,
    target_exe: &Path,
    expose_in_local_bin: bool,
) -> Result<(PathBuf, Option<PathBuf>), String> {
    let bin_dir = tools_root.join("bin");
    fs::create_dir_all(&bin_dir)
        .map_err(|e| format!("failed creating tools bin dir {}: {e}", bin_dir.display()))?;

    #[cfg(windows)]
    let previous = get_managed_harness_record(orbit_home, binary_name);
    let bin_link = create_atomic_bin_link(&bin_dir, binary_name, target_exe, true)?;

    let user_link = if expose_in_local_bin {
        if let Some(local_bin) = default_user_local_bin_dir(Some(orbit_home)) {
            if fs::create_dir_all(&local_bin).is_ok() {
                let candidate = link_path_for_binary(&local_bin, binary_name, target_exe);
                let tools_canon =
                    fs::canonicalize(tools_root).unwrap_or_else(|_| tools_root.to_path_buf());
                let exists = candidate.exists() || fs::symlink_metadata(&candidate).is_ok();
                if !exists || is_orbit_owned_user_link(&candidate, tools_root, &tools_canon) {
                    create_atomic_bin_link(&local_bin, binary_name, &bin_link, true).ok()
                } else {
                    debug!(
                        path = %candidate.display(),
                        "Skipping ~/.local/bin exposure because a non-Orbit binary already exists"
                    );
                    None
                }
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };

    #[cfg(windows)]
    if binary_name == "codex"
        && bin_link.ends_with("codex.cmd")
        && let Some(record) = previous
    {
        // A legacy .exe takes precedence over .cmd in PATHEXT. Retire only
        // confirmed hardlinks to the recorded legacy executable.
        for new_link in std::iter::once(&bin_link).chain(user_link.iter()) {
            let old = new_link.with_extension("exe");
            if (old == Path::new(&record.bin_link)
                || record
                    .user_bin_link
                    .as_deref()
                    .is_some_and(|p| old == Path::new(p)))
                && same_file::is_same_file(&old, &record.executable_path).unwrap_or(false)
            {
                fs::remove_file(&old)
                    .map_err(|e| format!("Failed to retire old Codex link: {e}"))?;
            }
        }
    }
    Ok((bin_link, user_link))
}

fn link_path_for_binary(dir: &Path, binary_name: &str, target_exe: &Path) -> PathBuf {
    #[cfg(windows)]
    {
        // A hardlinked codex.exe would look for its helpers next to the
        // link, outside the package. Use managed wrappers for both CLIs so
        // user links also follow the current version after an upgrade.
        if (binary_name == "codex" && target_exe.ends_with("bin/codex.exe"))
            || (binary_name == "agy" && target_exe.ends_with("agy.exe"))
        {
            return dir.join(format!("{binary_name}.cmd"));
        }
        let ext = target_exe
            .extension()
            .and_then(|e| e.to_str())
            .map(|e| e.to_ascii_lowercase());
        match ext.as_deref() {
            Some("exe") => {
                if binary_name.to_ascii_lowercase().ends_with(".exe") {
                    dir.join(binary_name)
                } else {
                    dir.join(format!("{binary_name}.exe"))
                }
            }
            _ => dir.join(format!("{binary_name}.cmd")),
        }
    }
    #[cfg(not(windows))]
    {
        let _ = target_exe;
        dir.join(binary_name)
    }
}

fn create_atomic_bin_link(
    dir: &Path,
    binary_name: &str,
    target_exe: &Path,
    overwrite: bool,
) -> Result<PathBuf, String> {
    let dest = link_path_for_binary(dir, binary_name, target_exe);
    if !overwrite && (dest.exists() || fs::symlink_metadata(&dest).is_ok()) {
        return Ok(dest);
    }

    #[cfg(unix)]
    {
        let tmp = dir.join(format!(".{binary_name}.link.{}", Uuid::new_v4()));
        std::os::unix::fs::symlink(target_exe, &tmp)
            .map_err(|e| format!("failed creating symlink {}: {e}", tmp.display()))?;
        fs::rename(&tmp, &dest).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            format!("failed publishing symlink {}: {e}", dest.display())
        })?;
        Ok(dest)
    }

    #[cfg(windows)]
    {
        let is_exe = dest
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("exe"));
        if is_exe {
            let tmp = dir.join(format!(".{binary_name}.tmp.{}.exe", Uuid::new_v4()));
            if fs::hard_link(target_exe, &tmp).is_err() {
                fs::copy(target_exe, &tmp)
                    .map_err(|e| format!("failed staging binary {}: {e}", tmp.display()))?;
            }
            let _ = fs::remove_file(&dest);
            fs::rename(&tmp, &dest).map_err(|e| {
                let _ = fs::remove_file(&tmp);
                format!("failed publishing {}: {e}", dest.display())
            })?;
        } else {
            let script = format!(
                "@echo off\r\nREM ORBIT-MANAGED-SHIM\r\n\"{}\" %*\r\n",
                target_exe.display()
            );
            let tmp = dir.join(format!(".{binary_name}.tmp.{}.cmd", Uuid::new_v4()));
            fs::write(&tmp, script)
                .map_err(|e| format!("failed writing Windows shim {}: {e}", tmp.display()))?;
            let _ = fs::remove_file(&dest);
            fs::rename(&tmp, &dest).map_err(|e| {
                let _ = fs::remove_file(&tmp);
                format!("failed publishing Windows shim {}: {e}", dest.display())
            })?;
        }
        Ok(dest)
    }
}

async fn install_claude_native(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    expose_in_local_bin: bool,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    let platform = claude_platform_key().ok_or_else(|| {
        "Claude Code native binary is unsupported on this OS/architecture".to_string()
    })?;
    check_cancelled(cancel_rx)?;

    let latest_url = format!("{CLAUDE_RELEASES_BASE}/latest");
    let version = fetch_text_limited(&latest_url, &[], false)
        .await?
        .trim()
        .to_string();
    if version.is_empty() || version.contains('/') || version.contains("..") {
        return Err(format!("invalid Claude Code release version `{version}`"));
    }

    let manifest_url = format!("{CLAUDE_RELEASES_BASE}/{version}/manifest.json");
    let manifest_text = fetch_text_limited(&manifest_url, &[], false).await?;
    let manifest_json: serde_json::Value = serde_json::from_str(&manifest_text)
        .map_err(|e| format!("invalid Claude Code manifest JSON: {e}"))?;
    let expected_sha = manifest_json
        .pointer(&format!("/platforms/{platform}/checksum"))
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| format!("Claude Code manifest missing checksum for platform `{platform}`"))?
        .to_string();

    let bin_filename = if cfg!(windows) {
        "claude.exe"
    } else {
        "claude"
    };
    let binary_url = format!("{CLAUDE_RELEASES_BASE}/{version}/{platform}/{bin_filename}");
    let staged_bin = staging_dir.join(bin_filename);
    job.stage_detail = Some(format!("Downloading Claude Code v{version}…"));
    let sha = download_verified_file(
        &binary_url,
        &staged_bin,
        DownloadChecksum::Sha256(Some(&expected_sha)),
        cancel_rx,
        on_progress,
        job,
        (10, 82),
        false,
    )
    .await?;

    ensure_executable_permissions(&staged_bin)?;
    commit_standalone_binary(
        orbit_home,
        tools_root,
        "claude_code",
        "Claude Code",
        "claude",
        &version,
        &staged_bin,
        None,
        CliInstallMethod::NativeBinary,
        Some(sha),
        expose_in_local_bin,
        on_progress,
        job,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn install_github_binary(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    owner: &str,
    repo: &str,
    binary_name: &str,
    asset_patterns: &[String],
    expose_in_local_bin: bool,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    check_cancelled(cancel_rx)?;
    let api_url = format!("https://api.github.com/repos/{owner}/{repo}/releases/latest");
    let raw = fetch_text_limited(
        &api_url,
        &[("Accept", "application/vnd.github+json")],
        false,
    )
    .await?;
    let release: serde_json::Value = serde_json::from_str(&raw)
        .map_err(|e| format!("invalid GitHub release JSON for {owner}/{repo}: {e}"))?;
    let tag = release
        .get("tag_name")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("latest")
        .trim()
        .trim_start_matches('v')
        .to_string();
    let assets = release
        .get("assets")
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| format!("GitHub release for {owner}/{repo} has no assets"))?;

    let matched = asset_patterns.iter().find_map(|pattern| {
        assets.iter().find(|asset| {
            asset
                .get("name")
                .and_then(serde_json::Value::as_str)
                .is_some_and(|n| n.eq_ignore_ascii_case(pattern))
        })
    });
    let asset = matched.ok_or_else(|| {
        format!(
            "no matching prebuilt asset for {owner}/{repo} on {}/{}",
            std::env::consts::OS,
            std::env::consts::ARCH
        )
    })?;

    let asset_name = asset
        .get("name")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "release asset missing name".to_string())?;
    let download_url = asset
        .get("browser_download_url")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "release asset missing browser_download_url".to_string())?;
    let digest = asset
        .get("digest")
        .and_then(serde_json::Value::as_str)
        .map(ToOwned::to_owned);

    let codex_package = owner == "openai" && repo == "codex";
    if codex_package
        && !digest
            .as_deref()
            .and_then(|d| d.strip_prefix("sha256:"))
            .is_some_and(|d| native::valid_digest(d, 64))
    {
        job.stage = CliInstallStage::Verifying;
        return Err("Missing SHA-256 for the official Codex package".into());
    }
    let archive_path = staging_dir.join(asset_name);
    job.stage_detail = Some(format!("Downloading {} v{tag}…", job.display_name));
    let sha = download_verified_file(
        download_url,
        &archive_path,
        DownloadChecksum::Sha256(digest.as_deref()),
        cancel_rx,
        on_progress,
        job,
        (10, 75),
        false,
    )
    .await?;

    job.stage = CliInstallStage::Extracting;
    job.progress_pct = Some(80);
    job.stage_detail = Some(format!("Extracting {asset_name}…"));
    on_progress(job.clone());

    let extract_dir = staging_dir.join("extracted");
    let archive_clone = archive_path.clone();
    let extract_clone = extract_dir.clone();
    let located = if codex_package {
        let asset = asset_name.to_owned();
        let version = tag.clone();
        tokio::task::spawn_blocking(move || {
            native::extract_codex_package(&archive_clone, &extract_clone, &asset, &version)
        })
        .await
        .map_err(|e| format!("Codex extraction task failed: {e}"))??
    } else {
        tokio::task::spawn_blocking(move || extract_archive_safe(&archive_clone, &extract_clone))
            .await
            .map_err(|e| format!("extraction task failed: {e}"))??;
        locate_extracted_binary(&extract_dir, binary_name).ok_or_else(|| {
            format!("extracted archive `{asset_name}` did not contain `{binary_name}`")
        })?
    };
    check_cancelled(cancel_rx)?;
    ensure_executable_permissions(&located)?;

    commit_standalone_binary(
        orbit_home,
        tools_root,
        &job.harness_id.clone(),
        &job.display_name.clone(),
        binary_name,
        &tag,
        &located,
        Some(&extract_dir),
        CliInstallMethod::NativeBinary,
        Some(sha),
        expose_in_local_bin,
        on_progress,
        job,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn install_acp_archive(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    agent_id: &str,
    binary_name: &str,
    archive_url: &str,
    expected_sha: Option<&str>,
    version: Option<&str>,
    expose_in_local_bin: bool,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    let url_filename = reqwest::Url::parse(archive_url)
        .ok()
        .and_then(|u| {
            u.path_segments()
                .and_then(|mut s| s.next_back())
                .map(ToOwned::to_owned)
        })
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("{agent_id}.tar.gz"));
    let archive_path = staging_dir.join(&url_filename);
    job.stage_detail = Some(format!("Downloading {} archive…", job.display_name));
    let sha = download_verified_file(
        archive_url,
        &archive_path,
        DownloadChecksum::Sha256(expected_sha),
        cancel_rx,
        on_progress,
        job,
        (10, 75),
        false,
    )
    .await?;

    job.stage = CliInstallStage::Extracting;
    job.progress_pct = Some(80);
    job.stage_detail = Some(format!("Extracting {url_filename}…"));
    on_progress(job.clone());

    let extract_dir = staging_dir.join("extracted");
    let archive_clone = archive_path.clone();
    let extract_clone = extract_dir.clone();
    tokio::task::spawn_blocking(move || extract_archive_safe(&archive_clone, &extract_clone))
        .await
        .map_err(|e| format!("extraction task failed: {e}"))??;

    let located = locate_extracted_binary(&extract_dir, binary_name)
        .ok_or_else(|| format!("ACP archive `{url_filename}` did not contain `{binary_name}`"))?;
    ensure_executable_permissions(&located)?;

    commit_standalone_binary(
        orbit_home,
        tools_root,
        &format!("acp:{agent_id}"),
        &job.display_name.clone(),
        binary_name,
        version.unwrap_or("latest"),
        &located,
        Some(&extract_dir),
        CliInstallMethod::AcpRegistryArchive,
        Some(sha),
        expose_in_local_bin,
        on_progress,
        job,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn commit_standalone_binary(
    orbit_home: &Path,
    tools_root: &Path,
    harness_id: &str,
    display_name: &str,
    binary_name: &str,
    version: &str,
    staged_binary: &Path,
    extracted_dir: Option<&Path>,
    method: CliInstallMethod,
    sha256: Option<String>,
    expose_in_local_bin: bool,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    job.stage = CliInstallStage::Installing;
    job.progress_pct = Some(88);
    job.stage_detail = Some(format!("Installing {display_name} into user directory…"));
    on_progress(job.clone());

    let safe_id = harness_id.replace(':', "-");
    let safe_ver: String = version
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let pkg_parent = tools_root.join("packages").join(&safe_id);
    fs::create_dir_all(&pkg_parent)
        .map_err(|e| format!("failed creating package dir {}: {e}", pkg_parent.display()))?;
    if matches!(safe_ver.as_str(), "." | "..") {
        return Err("invalid package version".into());
    }
    // Keep the old single-file directory alive for existing shims during
    // same-version migration. Only publish a verified, runnable package.
    let pkg_dir = if harness_id == "codex" {
        pkg_parent.join(format!("{safe_ver}-package"))
    } else {
        pkg_parent.join(if safe_ver.is_empty() {
            "current"
        } else {
            &safe_ver
        })
    };
    if matches!(harness_id, "codex" | "antigravity") {
        let expected = version.trim_start_matches("rust-v");
        let actual = crate::harness_update::probe_cli_version_public(staged_binary).await;
        if actual.as_deref() != Some(expected) {
            return Err(format!(
                "Could not verify {binary_name} version {expected} before installation"
            ));
        }
    }

    let final_exe = if let Some(ext_dir) = extracted_dir {
        let rel_exe = staged_binary
            .strip_prefix(ext_dir)
            .map_err(|_| "staged binary outside extract root".to_string())?;
        if harness_id == "codex" {
            native::publish_codex_directory(ext_dir, &pkg_dir)?;
        } else {
            if pkg_dir.exists() {
                let _ = fs::remove_dir_all(&pkg_dir);
            }
            fs::rename(ext_dir, &pkg_dir)
                .or_else(|_| copy_dir_recursive(ext_dir, &pkg_dir))
                .map_err(|e| format!("failed moving extracted package: {e}"))?;
        }
        pkg_dir.join(rel_exe)
    } else {
        if pkg_dir.exists() && harness_id != "antigravity" {
            let _ = fs::remove_dir_all(&pkg_dir);
        }
        fs::create_dir_all(&pkg_dir)
            .map_err(|e| format!("failed creating version dir {}: {e}", pkg_dir.display()))?;
        let bin_fname = if cfg!(windows) && !binary_name.to_ascii_lowercase().ends_with(".exe") {
            format!("{binary_name}.exe")
        } else {
            binary_name.to_string()
        };
        let target = pkg_dir.join(bin_fname);
        fs::rename(staged_binary, &target)
            .or_else(|_| fs::copy(staged_binary, &target).map(|_| ()))
            .map_err(|e| format!("failed moving binary into package dir: {e}"))?;
        ensure_executable_permissions(&target)?;
        target
    };

    let (bin_link, user_bin_link) = publish_binary_links(
        orbit_home,
        tools_root,
        binary_name,
        &final_exe,
        expose_in_local_bin,
    )?;

    job.stage = CliInstallStage::Probing;
    job.progress_pct = Some(95);
    job.stage_detail = Some(format!("Verifying {binary_name}…"));
    on_progress(job.clone());

    let probed_ver = crate::harness_update::probe_cli_version_public(&bin_link).await;

    Ok(ManagedHarnessRecord {
        harness_id: harness_id.to_string(),
        binary_name: binary_name.to_string(),
        display_name: display_name.to_string(),
        version: probed_ver.or_else(|| Some(version.to_string())),
        method,
        package_name: None,
        package_dir: Some(pkg_dir.to_string_lossy().into_owned()),
        executable_path: final_exe.to_string_lossy().into_owned(),
        bin_link: bin_link.to_string_lossy().into_owned(),
        user_bin_link: user_bin_link.map(|p| p.to_string_lossy().into_owned()),
        sha256,
        installed_at_unix: now_unix_secs(),
    })
}

fn copy_dir_recursive(src: &Path, dst: &Path) -> io::Result<()> {
    fs::create_dir_all(dst)?;
    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        let from = entry.path();
        let to = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_dir_recursive(&from, &to)?;
        } else if ty.is_symlink() {
            #[cfg(unix)]
            {
                let link_target = fs::read_link(&from)?;
                std::os::unix::fs::symlink(link_target, &to)?;
            }
        } else {
            fs::copy(&from, &to)?;
        }
    }
    Ok(())
}

fn resolve_npm_binary(orbit_home: &Path) -> Option<(PathBuf, Option<PathBuf>)> {
    let tools_root = orbit_managed_tools_root(Some(orbit_home));
    if let Some(node_bin_dir) =
        newest_runtime_bin_dir(&tools_root.join("runtimes").join("node"), cfg!(windows))
        && let Some(npm) = find_executable_in_dirs("npm", std::slice::from_ref(&node_bin_dir))
    {
        return Some((npm, Some(node_bin_dir)));
    }
    find_executable("npm").map(|p| (p, None))
}

fn resolve_uv_binary(orbit_home: &Path) -> Option<PathBuf> {
    let tools_root = orbit_managed_tools_root(Some(orbit_home));
    if let Some(uv_bin_dir) = newest_runtime_bin_dir(&tools_root.join("runtimes").join("uv"), true)
        && let Some(uv) = find_executable_in_dirs("uv", std::slice::from_ref(&uv_bin_dir))
    {
        return Some(uv);
    }
    find_executable("uv")
}

fn prepend_dir_to_cmd_path(cmd: &mut tokio::process::Command, dir: &Path) {
    let mut paths = vec![dir.to_path_buf()];
    if let Some(cur) = std::env::var_os("PATH") {
        paths.extend(std::env::split_paths(&cur));
    }
    if let Ok(joined) = std::env::join_paths(paths) {
        cmd.env("PATH", joined);
    }
}

async fn ensure_managed_node_runtime(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<(PathBuf, Option<PathBuf>), String> {
    if let Some(found) = resolve_npm_binary(orbit_home) {
        return Ok(found);
    }
    let _lock = runtime_bootstrap_lock("node").lock().await;
    if let Some(found) = resolve_npm_binary(orbit_home) {
        return Ok(found);
    }

    let (plat, ext) = node_platform_archive_suffix().ok_or_else(|| {
        "Automatic Node.js LTS bootstrap is unsupported on this platform".to_string()
    })?;

    job.stage = CliInstallStage::BootstrappingRuntime;
    job.progress_pct = Some(5);
    job.stage_detail = Some("Downloading isolated Node.js 22 LTS runtime (~30 MB)…".to_string());
    on_progress(job.clone());

    let index_text =
        fetch_text_limited(&format!("{NODE_DIST_BASE}/index.json"), &[], false).await?;
    let releases: Vec<serde_json::Value> = serde_json::from_str(&index_text)
        .map_err(|e| format!("invalid nodejs.org index.json: {e}"))?;
    let lts_ver = releases
        .iter()
        .find_map(|entry| {
            let ver = entry.get("version").and_then(serde_json::Value::as_str)?;
            let is_lts = entry
                .get("lts")
                .is_some_and(|v| v.is_string() || v.as_bool() == Some(true));
            (ver.starts_with("v22.") && is_lts).then(|| ver.to_string())
        })
        .ok_or_else(|| "could not resolve Node.js 22 LTS version from nodejs.org".to_string())?;

    let archive_name = format!("node-{lts_ver}-{plat}.{ext}");
    let shasums_text = fetch_text_limited(
        &format!("{NODE_DIST_BASE}/{lts_ver}/SHASUMS256.txt"),
        &[],
        false,
    )
    .await?;
    let expected_sha = shasums_text
        .lines()
        .find_map(|line| {
            let mut parts = line.split_whitespace();
            let hash = parts.next()?;
            let file = parts.next()?;
            (file == archive_name).then(|| hash.to_string())
        })
        .ok_or_else(|| format!("SHASUMS256.txt missing checksum for `{archive_name}`"))?;

    let archive_path = staging_dir.join(&archive_name);
    let _sha = download_verified_file(
        &format!("{NODE_DIST_BASE}/{lts_ver}/{archive_name}"),
        &archive_path,
        DownloadChecksum::Sha256(Some(&expected_sha)),
        cancel_rx,
        on_progress,
        job,
        (8, 45),
        false,
    )
    .await?;

    let extract_dir = staging_dir.join("node-extract");
    let a_clone = archive_path.clone();
    let e_clone = extract_dir.clone();
    tokio::task::spawn_blocking(move || extract_archive_safe(&a_clone, &e_clone))
        .await
        .map_err(|e| format!("Node.js extraction failed: {e}"))??;

    let inner_root = extract_dir.join(format!("node-{lts_ver}-{plat}"));
    let runtime_dst = tools_root.join("runtimes").join("node").join(&lts_ver);
    if let Some(parent) = runtime_dst.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir node runtime failed: {e}"))?;
    }
    if runtime_dst.exists() {
        let _ = fs::remove_dir_all(&runtime_dst);
    }
    let src_to_move = if inner_root.is_dir() {
        inner_root
    } else {
        extract_dir
    };
    fs::rename(&src_to_move, &runtime_dst)
        .or_else(|_| copy_dir_recursive(&src_to_move, &runtime_dst))
        .map_err(|e| format!("failed committing Node.js runtime: {e}"))?;

    resolve_npm_binary(orbit_home)
        .ok_or_else(|| "bootstrapped Node.js runtime did not provide `npm`".to_string())
}

async fn ensure_managed_uv_runtime(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<PathBuf, String> {
    if let Some(uv) = resolve_uv_binary(orbit_home) {
        return Ok(uv);
    }
    let _lock = runtime_bootstrap_lock("uv").lock().await;
    if let Some(uv) = resolve_uv_binary(orbit_home) {
        return Ok(uv);
    }

    let patterns = uv_asset_patterns();
    if patterns.is_empty() {
        return Err("Automatic uv bootstrap is unsupported on this platform".to_string());
    }

    job.stage = CliInstallStage::BootstrappingRuntime;
    job.progress_pct = Some(5);
    job.stage_detail = Some("Downloading isolated uv runtime (~15 MB)…".to_string());
    on_progress(job.clone());

    let raw = fetch_text_limited(
        "https://api.github.com/repos/astral-sh/uv/releases/latest",
        &[("Accept", "application/vnd.github+json")],
        false,
    )
    .await?;
    let release: serde_json::Value =
        serde_json::from_str(&raw).map_err(|e| format!("invalid uv GitHub release JSON: {e}"))?;
    let tag = release
        .get("tag_name")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("latest")
        .trim()
        .to_string();
    let assets = release
        .get("assets")
        .and_then(serde_json::Value::as_array)
        .ok_or_else(|| "uv release missing assets".to_string())?;
    let asset = patterns
        .iter()
        .find_map(|pat| {
            assets.iter().find(|a| {
                a.get("name")
                    .and_then(serde_json::Value::as_str)
                    .is_some_and(|n| n.eq_ignore_ascii_case(pat))
            })
        })
        .ok_or_else(|| "no matching uv release asset for this platform".to_string())?;

    let asset_name = asset
        .get("name")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "uv asset missing name".to_string())?;
    let download_url = asset
        .get("browser_download_url")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "uv asset missing browser_download_url".to_string())?;
    let mut expected_sha = asset
        .get("digest")
        .and_then(serde_json::Value::as_str)
        .map(ToOwned::to_owned);
    if expected_sha.is_none()
        && let Some(sha_url) = assets.iter().find_map(|a| {
            let n = a.get("name").and_then(serde_json::Value::as_str)?;
            (n == format!("{asset_name}.sha256"))
                .then(|| {
                    a.get("browser_download_url")
                        .and_then(serde_json::Value::as_str)
                })
                .flatten()
        })
        && let Ok(sha_txt) = fetch_text_limited(sha_url, &[], false).await
    {
        expected_sha = sha_txt.split_whitespace().next().map(ToOwned::to_owned);
    }

    let archive_path = staging_dir.join(asset_name);
    let _sha = download_verified_file(
        download_url,
        &archive_path,
        DownloadChecksum::Sha256(expected_sha.as_deref()),
        cancel_rx,
        on_progress,
        job,
        (8, 45),
        false,
    )
    .await?;

    let extract_dir = staging_dir.join("uv-extract");
    let a_clone = archive_path.clone();
    let e_clone = extract_dir.clone();
    tokio::task::spawn_blocking(move || extract_archive_safe(&a_clone, &e_clone))
        .await
        .map_err(|e| format!("uv extraction failed: {e}"))??;

    let uv_exe = locate_extracted_binary(&extract_dir, "uv")
        .ok_or_else(|| "extracted uv archive missing `uv` binary".to_string())?;
    ensure_executable_permissions(&uv_exe)?;

    let runtime_dst = tools_root.join("runtimes").join("uv").join(&tag);
    fs::create_dir_all(&runtime_dst).map_err(|e| format!("mkdir uv runtime failed: {e}"))?;
    let final_uv = runtime_dst.join(if cfg!(windows) { "uv.exe" } else { "uv" });
    fs::rename(&uv_exe, &final_uv)
        .or_else(|_| fs::copy(&uv_exe, &final_uv).map(|_| ()))
        .map_err(|e| format!("failed committing uv binary: {e}"))?;
    ensure_executable_permissions(&final_uv)?;
    Ok(final_uv)
}

#[allow(clippy::too_many_arguments)]
async fn install_npm_package(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    package: &str,
    binary_name: &str,
    expose_in_local_bin: bool,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    let (npm_bin, node_bin_dir) = ensure_managed_node_runtime(
        orbit_home,
        tools_root,
        staging_dir,
        cancel_rx,
        on_progress,
        job,
    )
    .await?;
    check_cancelled(cancel_rx)?;

    let prefix = tools_root.join("npm-prefix");
    fs::create_dir_all(&prefix)
        .map_err(|e| format!("failed creating npm user prefix {}: {e}", prefix.display()))?;

    job.stage = CliInstallStage::Installing;
    job.progress_pct = Some(60);
    job.stage_detail = Some(format!("Installing `{package}` into user directory…"));
    on_progress(job.clone());

    let mut cmd = tokio::process::Command::new(&npm_bin);
    cmd.args([
        "install",
        "--prefix",
        &prefix.to_string_lossy(),
        "--no-audit",
        "--no-fund",
        "--loglevel=error",
        &format!("{package}@latest"),
    ])
    .env("NO_COLOR", "1")
    .env("CI", "1")
    .stdin(Stdio::null())
    .stdout(Stdio::piped())
    .stderr(Stdio::piped())
    .kill_on_drop(true);
    if let Some(ref nd) = node_bin_dir {
        prepend_dir_to_cmd_path(&mut cmd, nd);
    }

    run_cancellable_command(cmd, cancel_rx, PACKAGE_INSTALL_TIMEOUT, "npm install").await?;

    let bin_search = vec![
        prefix.join("node_modules").join(".bin"),
        prefix.join("bin"),
        prefix.clone(),
    ];
    let located = find_executable_in_dirs(binary_name, &bin_search).ok_or_else(|| {
        format!("npm package `{package}` installed but `{binary_name}` binary was not found")
    })?;

    let (bin_link, user_bin_link) = publish_binary_links(
        orbit_home,
        tools_root,
        binary_name,
        &located,
        expose_in_local_bin,
    )?;

    job.stage = CliInstallStage::Probing;
    job.progress_pct = Some(95);
    job.stage_detail = Some(format!("Verifying {binary_name}…"));
    on_progress(job.clone());
    let probed_ver = crate::harness_update::probe_cli_version_public(&bin_link).await;

    Ok(ManagedHarnessRecord {
        harness_id: job.harness_id.clone(),
        binary_name: binary_name.to_string(),
        display_name: job.display_name.clone(),
        version: probed_ver,
        method: CliInstallMethod::NpmUserPrefix,
        package_name: Some(package.to_string()),
        package_dir: None,
        executable_path: located.to_string_lossy().into_owned(),
        bin_link: bin_link.to_string_lossy().into_owned(),
        user_bin_link: user_bin_link.map(|p| p.to_string_lossy().into_owned()),
        sha256: None,
        installed_at_unix: now_unix_secs(),
    })
}

#[allow(clippy::too_many_arguments)]
async fn install_uv_tool_package(
    orbit_home: &Path,
    tools_root: &Path,
    staging_dir: &Path,
    package: &str,
    binary_name: &str,
    expose_in_local_bin: bool,
    cancel_rx: &watch::Receiver<bool>,
    on_progress: &InstallProgressCallback,
    job: &mut CliHarnessInstallJob,
) -> Result<ManagedHarnessRecord, String> {
    let uv_bin = ensure_managed_uv_runtime(
        orbit_home,
        tools_root,
        staging_dir,
        cancel_rx,
        on_progress,
        job,
    )
    .await?;
    check_cancelled(cancel_rx)?;

    let uv_tools_dir = tools_root.join("uv-tools");
    let uv_bin_dir = tools_root.join("bin");
    let uv_py_dir = tools_root.join("uv-python");
    fs::create_dir_all(&uv_tools_dir)
        .and_then(|()| fs::create_dir_all(&uv_bin_dir))
        .and_then(|()| fs::create_dir_all(&uv_py_dir))
        .map_err(|e| format!("failed preparing uv user directories: {e}"))?;

    job.stage = CliInstallStage::Installing;
    job.progress_pct = Some(60);
    job.stage_detail = Some(format!("Installing `{package}` via uv…"));
    on_progress(job.clone());

    let mut cmd = tokio::process::Command::new(&uv_bin);
    cmd.args(["tool", "install", "--upgrade", "--force", package])
        .env("UV_TOOL_DIR", &uv_tools_dir)
        .env("UV_TOOL_BIN_DIR", &uv_bin_dir)
        .env("UV_PYTHON_INSTALL_DIR", &uv_py_dir)
        .env("NO_COLOR", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    run_cancellable_command(cmd, cancel_rx, PACKAGE_INSTALL_TIMEOUT, "uv tool install").await?;

    let located = find_executable_in_dirs(binary_name, std::slice::from_ref(&uv_bin_dir))
        .ok_or_else(|| {
            format!("uv tool `{package}` installed but `{binary_name}` binary was not found")
        })?;

    // uv already placed the entrypoint inside `<tools>/bin`; expose non-clobbering link in ~/.local/bin
    let user_bin_link = if expose_in_local_bin {
        if let Some(local_bin) = default_user_local_bin_dir(Some(orbit_home)) {
            if fs::create_dir_all(&local_bin).is_ok() {
                let candidate = link_path_for_binary(&local_bin, binary_name, &located);
                let tools_canon =
                    fs::canonicalize(tools_root).unwrap_or_else(|_| tools_root.to_path_buf());
                let exists = candidate.exists() || fs::symlink_metadata(&candidate).is_ok();
                if !exists || is_orbit_owned_user_link(&candidate, tools_root, &tools_canon) {
                    create_atomic_bin_link(&local_bin, binary_name, &located, true).ok()
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        }
    } else {
        None
    };

    job.stage = CliInstallStage::Probing;
    job.progress_pct = Some(95);
    job.stage_detail = Some(format!("Verifying {binary_name}…"));
    on_progress(job.clone());
    let probed_ver = crate::harness_update::probe_cli_version_public(&located).await;

    Ok(ManagedHarnessRecord {
        harness_id: job.harness_id.clone(),
        binary_name: binary_name.to_string(),
        display_name: job.display_name.clone(),
        version: probed_ver,
        method: CliInstallMethod::UvTool,
        package_name: Some(package.to_string()),
        package_dir: None,
        executable_path: located.to_string_lossy().into_owned(),
        bin_link: located.to_string_lossy().into_owned(),
        user_bin_link: user_bin_link.map(|p| p.to_string_lossy().into_owned()),
        sha256: None,
        installed_at_unix: now_unix_secs(),
    })
}

async fn run_cancellable_command(
    mut cmd: tokio::process::Command,
    cancel_rx: &watch::Receiver<bool>,
    timeout: Duration,
    label: &str,
) -> Result<(), String> {
    let child = cmd
        .spawn()
        .map_err(|e| format!("failed to start `{label}`: {e}"))?;
    let mut cancel_watch = cancel_rx.clone();

    let wait_fut = async {
        tokio::select! {
            out = child.wait_with_output() => {
                let out = out.map_err(|e| format!("`{label}` failed: {e}"))?;
                if out.status.success() {
                    Ok(())
                } else {
                    let stderr = String::from_utf8_lossy(&out.stderr);
                    let stdout = String::from_utf8_lossy(&out.stdout);
                    let tail = stderr
                        .lines()
                        .chain(stdout.lines())
                        .rev()
                        .find(|l| !l.trim().is_empty())
                        .unwrap_or("command exited with non-zero status");
                    Err(format!("`{label}` failed: {}", tail.trim()))
                }
            }
            _ = async {
                while !*cancel_watch.borrow() {
                    if cancel_watch.changed().await.is_err() {
                        std::future::pending::<()>().await;
                    }
                }
            } => {
                Err("Installation cancelled by user".to_string())
            }
        }
    };

    tokio::time::timeout(timeout, wait_fut)
        .await
        .map_err(|_| format!("`{label}` timed out after {}s", timeout.as_secs()))?
}

/// Update an Orbit-managed CLI harness in-place without touching global system package dirs.
pub async fn update_orbit_managed_harness(
    orbit_home: &Path,
    harness_id: &str,
) -> Result<Option<String>, String> {
    let record = get_managed_harness_record(orbit_home, harness_id)
        .ok_or_else(|| format!("`{harness_id}` is not managed by Orbit"))?;
    let (_tx, cancel_rx) = watch::channel(false);
    let noop: InstallProgressCallback = Arc::new(|_| {});
    let expose = record.user_bin_link.is_some();
    let job = install_cli_harness(
        orbit_home,
        format!("upd_{}", Uuid::new_v4().simple()),
        harness_id,
        expose,
        cancel_rx,
        noop,
    )
    .await?;
    Ok(job.installed_version)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn managed_tools_root_stays_outside_default_orbit_home_and_isolates_custom_homes() {
        let env_map = HashMap::from([
            ("HOME".to_string(), "/home/alice".to_string()),
            ("USERPROFILE".to_string(), r"C:\Users\alice".to_string()),
            (
                "LOCALAPPDATA".to_string(),
                r"C:\Users\alice\AppData\Local".to_string(),
            ),
        ]);
        let lookup = |k: &str| env_map.get(k).cloned();

        #[cfg(windows)]
        let (default_oh, custom_oh) = (
            PathBuf::from(r"C:\Users\alice\.orbit"),
            PathBuf::from(r"C:\Temp\orbit-isolated-test-home"),
        );
        #[cfg(not(windows))]
        let (default_oh, custom_oh) = (
            PathBuf::from("/home/alice/.orbit"),
            PathBuf::from("/tmp/orbit-isolated-test-home"),
        );
        let root_default = orbit_managed_tools_root_with(Some(&default_oh), &lookup);
        assert!(
            !root_default.starts_with(&default_oh),
            "default managed tools root must live outside ~/.orbit for sandbox safety: {root_default:?}"
        );

        let root_custom = orbit_managed_tools_root_with(Some(&custom_oh), &lookup);
        assert_eq!(root_custom, custom_oh.join("tools"));
    }

    #[test]
    fn extract_targz_safe_rejects_zip_slip_and_extracts_valid_binary() {
        let tmp = std::env::temp_dir().join(format!("orbit-install-test-{}", Uuid::new_v4()));
        fs::create_dir_all(&tmp).expect("mkdir tmp");

        // 1. Valid archive extracts cleanly
        let valid_tgz = tmp.join("valid.tar.gz");
        {
            let file = File::create(&valid_tgz).expect("create tgz");
            let enc = flate2::write::GzEncoder::new(file, flate2::Compression::default());
            let mut builder = tar::Builder::new(enc);
            let data = b"#!/bin/sh\necho 1.2.3\n";
            let mut header = tar::Header::new_gnu();
            header.set_size(data.len() as u64);
            header.set_mode(0o755);
            header.set_cksum();
            builder
                .append_data(&mut header, "pkg/bin/demo-cli", &data[..])
                .expect("append valid");
            builder
                .into_inner()
                .expect("finish tar")
                .finish()
                .expect("finish gz");
        }
        let out_valid = tmp.join("out_valid");
        extract_archive_safe(&valid_tgz, &out_valid).expect("valid archive extracts");
        let found = locate_extracted_binary(&out_valid, "demo-cli").expect("find binary");
        assert!(found.is_file());

        // 2. Traversal archive (`../escape`) is strictly rejected
        let evil_tgz = tmp.join("evil.tar.gz");
        {
            let file = File::create(&evil_tgz).expect("create evil tgz");
            let enc = flate2::write::GzEncoder::new(file, flate2::Compression::default());
            let mut builder = tar::Builder::new(enc);
            let data = b"pwned";
            let mut header = tar::Header::new_gnu();
            header.set_size(data.len() as u64);
            header.set_mode(0o644);
            // Set raw header bytes so tar::Builder doesn't reject before we test our extractor
            header.as_gnu_mut().expect("gnu").name[..9].copy_from_slice(b"../pwn.sh");
            header.set_cksum();
            builder.append(&header, &data[..]).expect("append evil");
            builder
                .into_inner()
                .expect("finish tar")
                .finish()
                .expect("finish gz");
        }
        let out_evil = tmp.join("out_evil");
        let err = extract_archive_safe(&evil_tgz, &out_evil)
            .expect_err("path traversal must be rejected");
        assert!(
            err.contains("escapes extraction root"),
            "unexpected err: {err}"
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn publish_binary_links_exposes_to_local_bin_without_clobbering_existing_user_binary() {
        let tmp = std::env::temp_dir().join(format!("orbit-link-test-{}", Uuid::new_v4()));
        let oh = tmp.join("custom_orbit_home");
        let tools_root = oh.join("tools");
        let local_bin = oh.join("local-bin");
        fs::create_dir_all(&local_bin).expect("mkdir local_bin");

        let pkg_bin = tools_root.join("packages/demo/1.0/demo");
        fs::create_dir_all(pkg_bin.parent().expect("parent")).expect("mkdir pkg");
        fs::write(&pkg_bin, b"#!/bin/sh\necho orbit\n").expect("write bin");
        ensure_executable_permissions(&pkg_bin).expect("chmod");

        // Pre-existing non-Orbit file in local-bin must NOT be clobbered
        let existing_user = link_path_for_binary(&local_bin, "demo", &pkg_bin);
        fs::write(&existing_user, b"#!/bin/sh\necho user-owned\n").expect("write user");

        let (bin_link, user_link) =
            publish_binary_links(&oh, &tools_root, "demo", &pkg_bin, true).expect("publish");
        assert!(bin_link.exists() || fs::symlink_metadata(&bin_link).is_ok());
        assert!(
            user_link.is_none(),
            "must not overwrite non-Orbit user binary"
        );
        assert_eq!(
            fs::read(&existing_user).expect("read user"),
            b"#!/bin/sh\necho user-owned\n"
        );

        // Clean slot DOES get exposed by default
        let (bin_link2, user_link2) =
            publish_binary_links(&oh, &tools_root, "demo2", &pkg_bin, true).expect("publish2");
        assert!(bin_link2.exists() || fs::symlink_metadata(&bin_link2).is_ok());
        let exposed = user_link2.expect("clean slot exposed to local-bin");
        assert!(exposed.exists() || fs::symlink_metadata(&exposed).is_ok());

        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn download_verified_file_enforces_sha256_and_reports_progress() {
        use tokio::io::AsyncWriteExt;

        let payload = b"hello-verified-orbit-cli-binary-bytes";
        let expected_sha = hex_encode(&Sha256::digest(payload));

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let payload_copy = payload.to_vec();
        let server = tokio::spawn(async move {
            for _ in 0..4 {
                let (mut sock, _) = listener.accept().await.expect("accept");
                let mut req_buf = [0u8; 1024];
                let _ = tokio::io::AsyncReadExt::read(&mut sock, &mut req_buf).await;
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    payload_copy.len()
                );
                let _ = sock.write_all(resp.as_bytes()).await;
                let _ = sock.write_all(&payload_copy).await;
            }
        });

        let tmp = std::env::temp_dir().join(format!("orbit-dl-test-{}", Uuid::new_v4()));
        fs::create_dir_all(&tmp).expect("mkdir");
        let url = format!("http://{addr}/demo.bin");
        let (_tx, cancel_rx) = watch::channel(false);
        let stages = Arc::new(std::sync::Mutex::new(Vec::<CliInstallStage>::new()));
        let stages_cb = Arc::clone(&stages);
        let cb: InstallProgressCallback = Arc::new(move |j| {
            stages_cb
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .push(j.stage);
        });
        let mut job = CliHarnessInstallJob {
            job_id: "j1".into(),
            harness_id: "demo".into(),
            display_name: "Demo".into(),
            stage: CliInstallStage::Pending,
            progress_pct: None,
            bytes_downloaded: 0,
            bytes_total: None,
            stage_detail: None,
            installed_version: None,
            executable_path: None,
            user_bin_link: None,
            can_guided_login: false,
            error: None,
        };

        // 1. Valid SHA-256 passes
        let dest_ok = tmp.join("ok.bin");
        let actual = download_verified_file(
            &url,
            &dest_ok,
            DownloadChecksum::Sha256(Some(&expected_sha)),
            &cancel_rx,
            &cb,
            &mut job,
            (10, 90),
            true,
        )
        .await
        .expect("verified download passes");
        assert_eq!(actual, expected_sha);
        assert_eq!(fs::read(&dest_ok).expect("read"), payload);
        assert!(
            stages
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .contains(&CliInstallStage::Verifying)
        );

        // 2. Wrong SHA-256 is rejected and file deleted
        let dest_bad = tmp.join("bad.bin");
        let err = download_verified_file(
            &url,
            &dest_bad,
            DownloadChecksum::Sha256(Some(
                "0000000000000000000000000000000000000000000000000000000000000000",
            )),
            &cancel_rx,
            &cb,
            &mut job,
            (10, 90),
            true,
        )
        .await
        .expect_err("wrong checksum must fail");
        assert!(err.contains("checksum mismatch"), "unexpected err: {err}");
        assert!(!dest_bad.exists(), "corrupt file must be deleted");

        // Google publishes SHA-512. The installed manifest retains SHA-256.
        let expected_sha512 = hex_encode(&Sha512::digest(payload));
        let actual = download_verified_file(
            &url,
            &dest_ok,
            DownloadChecksum::AntigravitySha512(&expected_sha512),
            &cancel_rx,
            &cb,
            &mut job,
            (10, 90),
            true,
        )
        .await
        .expect("verified agy");
        assert_eq!(actual, expected_sha);
        let bad_hash = "0".repeat(128);
        let err = download_verified_file(
            &url,
            &dest_bad,
            DownloadChecksum::AntigravitySha512(&bad_hash),
            &cancel_rx,
            &cb,
            &mut job,
            (10, 90),
            true,
        )
        .await
        .expect_err("reject bad SHA-512");
        assert!(err.contains("SHA-512 checksum mismatch"));
        assert!(!dest_bad.exists());

        let _ = server.await;
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn install_plan_preview_covers_flagship_and_package_harnesses() {
        let tmp = std::env::temp_dir().join(format!("orbit-plan-test-{}", Uuid::new_v4()));
        let claude = inspect_install_plan(&tmp, "claude_code");
        assert!(claude.can_install);
        assert_eq!(claude.method, CliInstallMethod::NativeBinary);
        assert!(claude.requires_runtime_bootstrap.is_none());

        let codex = inspect_install_plan(&tmp, "codex");
        assert!(codex.can_install);

        let opencode = inspect_install_plan(&tmp, "opencode");
        assert!(opencode.can_install);

        let gemini = inspect_install_plan(&tmp, "gemini_cli");
        assert!(gemini.can_install);
        assert_eq!(gemini.method, CliInstallMethod::NpmUserPrefix);

        let kimi = inspect_install_plan(&tmp, "kimi");
        assert!(kimi.can_install);
        assert_eq!(kimi.method, CliInstallMethod::UvTool);

        let hermes = inspect_install_plan(&tmp, "hermes");
        assert!(hermes.can_install);
        assert_eq!(hermes.method, CliInstallMethod::UvTool);
    }
}
