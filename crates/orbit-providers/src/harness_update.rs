//! Safe, server-resolved CLI harness version probing and one-click updating for all 14 native
//! coding agent CLIs, Hermes and safely allowlisted package-manager ACP Registry agents.
//!
//! Security boundary:
//! - Clients never supply shell commands. Every update plan is resolved strictly server-side from
//!   an audited native provider matrix or a strict token-validated package-manager parser
//!   (`npm install -g <pkg>`, `brew install [--cask] <formula>`, `uv tool install <pkg>`).
//! - Subprocesses are executed directly via `tokio::process::Command::new(program).args(args)`
//!   without invoking an interactive shell (`sh -c`), with `Stdio::null()` stdin, non-interactive
//!   environment flags, bounded output capture, and a hard wall-clock timeout.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex as StdMutex, OnceLock};
use std::time::{Duration, Instant};

use orbit_protocol::{
    AcpAgentAvailability, CliHarnessStatus, CliHarnessUpdateItemResult, CliHarnessUpdateReport,
    CliUpdateMethod, CliUpdateOutcomeStatus, ProviderKind,
};
use tokio::io::AsyncReadExt;
use tokio::sync::{Mutex as AsyncMutex, Semaphore};

use crate::acp_registry::list_acp_agents;
use crate::readiness::provider_hints;
use crate::{
    default_executable_search_dirs, find_executable, find_provider_executable,
    find_provider_executable_in,
};

const VERSION_PROBE_TIMEOUT: Duration = Duration::from_secs(6);
const HERMES_CHECK_TIMEOUT: Duration = Duration::from_secs(65);
const HARNESS_UPDATE_TIMEOUT: Duration = Duration::from_secs(180);
const MAX_VERSION_OUTPUT_BYTES: usize = 16 * 1024;
const MAX_UPDATE_OUTPUT_BYTES: usize = 64 * 1024;
const MAX_CONCURRENT_VERSION_PROBES: usize = 6;
const MAX_CONCURRENT_SELF_UPDATES: usize = 4;

fn package_manager_lock(method: CliUpdateMethod) -> Option<&'static AsyncMutex<()>> {
    static NPM_LOCK: OnceLock<AsyncMutex<()>> = OnceLock::new();
    static BREW_LOCK: OnceLock<AsyncMutex<()>> = OnceLock::new();
    static UV_LOCK: OnceLock<AsyncMutex<()>> = OnceLock::new();
    match method {
        CliUpdateMethod::Npm => Some(NPM_LOCK.get_or_init(|| AsyncMutex::new(()))),
        CliUpdateMethod::Homebrew => Some(BREW_LOCK.get_or_init(|| AsyncMutex::new(()))),
        CliUpdateMethod::UvTool => Some(UV_LOCK.get_or_init(|| AsyncMutex::new(()))),
        CliUpdateMethod::SelfUpdate | CliUpdateMethod::Unsupported => None,
    }
}

fn harness_target_lock(harness_id: &str) -> Arc<AsyncMutex<()>> {
    static LOCKS: OnceLock<StdMutex<HashMap<String, Arc<AsyncMutex<()>>>>> = OnceLock::new();
    let map = LOCKS.get_or_init(|| StdMutex::new(HashMap::new()));
    let mut guard = map.lock().unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        guard
            .entry(harness_id.to_string())
            .or_insert_with(|| Arc::new(AsyncMutex::new(()))),
    )
}

/// Concrete, shell-free executable + arguments resolved server-side for updating a CLI harness.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedUpdatePlan {
    pub method: CliUpdateMethod,
    pub program: PathBuf,
    pub args: Vec<String>,
    pub preview: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum InstallOrigin {
    Homebrew,
    Npm,
    Uv,
    Standalone,
}

fn detect_install_origin(executable: &Path) -> InstallOrigin {
    let canonical = std::fs::canonicalize(executable).unwrap_or_else(|_| executable.to_path_buf());
    let lowered = canonical.to_string_lossy().to_ascii_lowercase();
    let normalized = lowered.replace('\\', "/");

    if normalized.contains("/cellar/")
        || normalized.contains("/opt/homebrew/")
        || normalized.contains("/linuxbrew/")
        || normalized.contains("/homebrew/")
    {
        return InstallOrigin::Homebrew;
    }
    if normalized.contains("/.local/share/uv/")
        || normalized.contains("/uv/tools/")
        || normalized.contains("/uv/python/")
    {
        return InstallOrigin::Uv;
    }
    if normalized.contains("/node_modules/")
        || normalized.contains("/.npm-global/")
        || normalized.contains("/.nvm/")
        || normalized.contains("/.fnm/")
        || normalized.contains("/.volta/")
        || normalized.contains("/pnpm/")
        || normalized.contains("/appdata/roaming/npm")
    {
        return InstallOrigin::Npm;
    }
    InstallOrigin::Standalone
}

fn npm_plan(find_tool: &dyn Fn(&str) -> Option<PathBuf>, pkg: &str) -> Option<ResolvedUpdatePlan> {
    let npm = find_tool("npm")?;
    let spec = format!("{pkg}@latest");
    Some(ResolvedUpdatePlan {
        method: CliUpdateMethod::Npm,
        program: npm,
        args: vec!["install".into(), "-g".into(), spec.clone()],
        preview: format!("npm install -g {spec}"),
    })
}

fn brew_plan(
    find_tool: &dyn Fn(&str) -> Option<PathBuf>,
    formula: &str,
    cask: bool,
) -> Option<ResolvedUpdatePlan> {
    let brew = find_tool("brew")?;
    let mut args = vec!["upgrade".to_string()];
    let preview = if cask {
        args.push("--cask".to_string());
        format!("brew upgrade --cask {formula}")
    } else {
        format!("brew upgrade {formula}")
    };
    args.push(formula.to_string());
    Some(ResolvedUpdatePlan {
        method: CliUpdateMethod::Homebrew,
        program: brew,
        args,
        preview,
    })
}

fn uv_plan(find_tool: &dyn Fn(&str) -> Option<PathBuf>, pkg: &str) -> Option<ResolvedUpdatePlan> {
    let uv = find_tool("uv")?;
    Some(ResolvedUpdatePlan {
        method: CliUpdateMethod::UvTool,
        program: uv,
        args: vec!["tool".into(), "upgrade".into(), pkg.into()],
        preview: format!("uv tool upgrade {pkg}"),
    })
}

fn self_update_plan(executable: &Path, args: &[&str], preview: String) -> ResolvedUpdatePlan {
    ResolvedUpdatePlan {
        method: CliUpdateMethod::SelfUpdate,
        program: executable.to_path_buf(),
        args: args.iter().map(|s| (*s).to_string()).collect(),
        preview,
    }
}

/// Resolve a safe update plan for one of the 13 native coding agent CLI harnesses.
pub fn resolve_native_update_plan(
    kind: ProviderKind,
    executable: &Path,
    find_tool: &dyn Fn(&str) -> Option<PathBuf>,
) -> Option<ResolvedUpdatePlan> {
    let origin = detect_install_origin(executable);
    let bin = kind.default_binary();

    match kind {
        ProviderKind::ClaudeCode => match origin {
            InstallOrigin::Npm => npm_plan(find_tool, "@anthropic-ai/claude-code").or_else(|| {
                Some(self_update_plan(
                    executable,
                    &["update"],
                    format!("{bin} update"),
                ))
            }),
            InstallOrigin::Homebrew => brew_plan(find_tool, "claude-code", true).or_else(|| {
                Some(self_update_plan(
                    executable,
                    &["update"],
                    format!("{bin} update"),
                ))
            }),
            _ => Some(self_update_plan(
                executable,
                &["update"],
                format!("{bin} update"),
            )),
        },
        ProviderKind::Codex => match origin {
            InstallOrigin::Npm => npm_plan(find_tool, "@openai/codex").or_else(|| {
                Some(self_update_plan(
                    executable,
                    &["update"],
                    format!("{bin} update"),
                ))
            }),
            InstallOrigin::Homebrew => brew_plan(find_tool, "codex", true).or_else(|| {
                Some(self_update_plan(
                    executable,
                    &["update"],
                    format!("{bin} update"),
                ))
            }),
            _ => Some(self_update_plan(
                executable,
                &["update"],
                format!("{bin} update"),
            )),
        },
        ProviderKind::Antigravity => match origin {
            InstallOrigin::Homebrew => {
                brew_plan(find_tool, "antigravity-cli", false).or_else(|| {
                    Some(self_update_plan(
                        executable,
                        &["update"],
                        format!("{bin} update"),
                    ))
                })
            }
            _ => Some(self_update_plan(
                executable,
                &["update"],
                format!("{bin} update"),
            )),
        },
        ProviderKind::Pi => match origin {
            InstallOrigin::Npm => {
                npm_plan(find_tool, "@mariozechner/pi-coding-agent").or_else(|| {
                    Some(self_update_plan(
                        executable,
                        &["update", "--self"],
                        format!("{bin} update --self"),
                    ))
                })
            }
            _ => Some(self_update_plan(
                executable,
                &["update", "--self"],
                format!("{bin} update --self"),
            )),
        },
        ProviderKind::OpenCode => match origin {
            InstallOrigin::Homebrew => brew_plan(find_tool, "opencode", false).or_else(|| {
                Some(self_update_plan(
                    executable,
                    &["upgrade"],
                    format!("{bin} upgrade"),
                ))
            }),
            InstallOrigin::Npm => npm_plan(find_tool, "opencode-ai").or_else(|| {
                Some(self_update_plan(
                    executable,
                    &["upgrade"],
                    format!("{bin} upgrade"),
                ))
            }),
            _ => Some(self_update_plan(
                executable,
                &["upgrade"],
                format!("{bin} upgrade"),
            )),
        },
        ProviderKind::GeminiCli => match origin {
            InstallOrigin::Homebrew => brew_plan(find_tool, "gemini-cli", false)
                .or_else(|| npm_plan(find_tool, "@google/gemini-cli")),
            _ => npm_plan(find_tool, "@google/gemini-cli"),
        },
        ProviderKind::CursorAgent => Some(self_update_plan(
            executable,
            &["update"],
            format!("{bin} update"),
        )),
        ProviderKind::Copilot => match origin {
            InstallOrigin::Homebrew => brew_plan(find_tool, "copilot-cli", false)
                .or_else(|| npm_plan(find_tool, "@github/copilot")),
            _ => npm_plan(find_tool, "@github/copilot"),
        },
        ProviderKind::Goose => match origin {
            InstallOrigin::Homebrew => {
                brew_plan(find_tool, "block-goose-cli", false).or_else(|| {
                    Some(self_update_plan(
                        executable,
                        &["update"],
                        format!("{bin} update"),
                    ))
                })
            }
            _ => Some(self_update_plan(
                executable,
                &["update"],
                format!("{bin} update"),
            )),
        },
        ProviderKind::Kimi => uv_plan(find_tool, "kimi-cli"),
        ProviderKind::Cline => npm_plan(find_tool, "cline"),
        ProviderKind::MistralVibe => uv_plan(find_tool, "mistral-vibe"),
        ProviderKind::Augment => npm_plan(find_tool, "@augmentcode/auggie"),
        ProviderKind::Dsh => npm_plan(find_tool, "@deepseek-ai/dsh"),
        ProviderKind::Acp => None,
    }
}

fn contains_shell_metachar(raw: &str) -> bool {
    raw.chars().any(|c| {
        matches!(
            c,
            '|' | ';' | '&' | '$' | '`' | '(' | ')' | '>' | '<' | '\n' | '\r' | '\'' | '"' | '\\'
        )
    })
}

fn strip_npm_version_tag(spec: &str) -> &str {
    if let Some(rest) = spec.strip_prefix('@') {
        if let Some((scope_and_name, _ver)) = rest.rsplit_once('@')
            && scope_and_name.contains('/')
        {
            return &spec[..=scope_and_name.len()];
        }
        return spec;
    }
    spec.split_once('@').map(|(name, _)| name).unwrap_or(spec)
}

fn is_safe_npm_package_name(pkg: &str) -> bool {
    if pkg.is_empty() || pkg.len() > 160 || pkg.starts_with('-') || pkg.contains("..") {
        return false;
    }
    let is_seg = |s: &str| {
        !s.is_empty()
            && !s.starts_with('.')
            && !s.starts_with('-')
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    };
    if let Some(rest) = pkg.strip_prefix('@') {
        let Some((scope, name)) = rest.split_once('/') else {
            return false;
        };
        !name.contains('/') && is_seg(scope) && is_seg(name)
    } else {
        !pkg.contains('/') && is_seg(pkg)
    }
}

fn is_safe_brew_formula(formula: &str) -> bool {
    !formula.is_empty()
        && formula.len() <= 160
        && !formula.starts_with('-')
        && !formula.starts_with('/')
        && !formula.contains("..")
        && formula
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'/' | b'@'))
}

fn is_safe_uv_package(pkg: &str) -> bool {
    !pkg.is_empty()
        && pkg.len() <= 128
        && !pkg.starts_with('-')
        && !pkg.starts_with('.')
        && !pkg.contains("..")
        && pkg
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
}

/// Strictly parse an ACP registry agent's `install_hint` into a shell-free package manager
/// upgrade plan (`npm`, `brew`, or `uv`). Arbitrary scripts (e.g. `curl ... | bash`) are rejected.
pub fn resolve_acp_update_plan(
    install_hint: Option<&str>,
    find_tool: &dyn Fn(&str) -> Option<PathBuf>,
) -> Option<ResolvedUpdatePlan> {
    let raw = install_hint?.trim();
    if raw.is_empty() || contains_shell_metachar(raw) {
        return None;
    }
    let tokens: Vec<&str> = raw.split_whitespace().collect();
    match tokens.as_slice() {
        ["npm", "install" | "i", "-g" | "--global", pkg]
        | ["npm", "install" | "i", pkg, "-g" | "--global"] => {
            let clean = strip_npm_version_tag(pkg);
            is_safe_npm_package_name(clean).then(|| npm_plan(find_tool, clean))?
        }
        ["brew", "install", formula] => {
            is_safe_brew_formula(formula).then(|| brew_plan(find_tool, formula, false))?
        }
        ["brew", "install", "--cask", formula] | ["brew", "install", formula, "--cask"] => {
            is_safe_brew_formula(formula).then(|| brew_plan(find_tool, formula, true))?
        }
        ["uv", "tool", "install", pkg] => {
            is_safe_uv_package(pkg).then(|| uv_plan(find_tool, pkg))?
        }
        _ => None,
    }
}

/// Only the fixed command resolved by Orbit qualifies for Hermes self-update. An ACP
/// overlay with the same ID and a different executable must not inherit this permission.
fn acp_harness_plan(
    id: &str,
    binary: &str,
    executable: Option<&str>,
    hint: Option<&str>,
    find_tool: &dyn Fn(&str) -> Option<PathBuf>,
) -> Option<ResolvedUpdatePlan> {
    if id == "hermes" && binary == "hermes" {
        return Some(self_update_plan(
            Path::new(executable?),
            &["update", "--yes"],
            "hermes update --yes".into(),
        ));
    }
    resolve_acp_update_plan(hint, find_tool)
}

fn strip_ansi_escapes(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut chars = input.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\x1b' {
            if matches!(chars.peek(), Some('[')) {
                chars.next();
                for ch in chars.by_ref() {
                    if ch.is_ascii_alphabetic() {
                        break;
                    }
                }
            }
            continue;
        }
        out.push(c);
    }
    out
}

fn extract_semver_token(line: &str) -> Option<String> {
    for raw_tok in line.split_whitespace() {
        let tok = raw_tok
            .trim_matches(|c: char| {
                matches!(c, '(' | ')' | '[' | ']' | ',' | ';' | ':' | '"' | '\'')
            })
            .trim_start_matches(['v', 'V']);
        let parts: Vec<&str> = tok.split('.').collect();
        if parts.len() >= 2
            && !parts[0].is_empty()
            && parts[0].chars().all(|c| c.is_ascii_digit())
            && !parts[1].is_empty()
            && parts[1].chars().take_while(|c| c.is_ascii_digit()).count() > 0
        {
            let clean: String = tok
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '+'))
                .collect();
            if !clean.is_empty() && clean.len() <= 48 {
                return Some(clean);
            }
        }
    }
    None
}

/// Extract a concise human-readable version string from CLI `--version` output.
pub fn parse_cli_version_output(stdout: &str, stderr: &str) -> Option<String> {
    let combined = if stdout.trim().is_empty() {
        stderr
    } else {
        stdout
    };
    let clean = strip_ansi_escapes(combined);
    let lines: Vec<&str> = clean
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .take(5)
        .collect();
    for line in &lines {
        if let Some(ver) = extract_semver_token(line) {
            return Some(ver);
        }
    }
    lines.first().map(|first| {
        if first.len() > 64 {
            let mut end = 64;
            while end > 0 && !first.is_char_boundary(end) {
                end -= 1;
            }
            first[..end].trim().to_string()
        } else {
            (*first).to_string()
        }
    })
}

async fn read_capped_stream<R: tokio::io::AsyncRead + Unpin>(mut reader: R, cap: usize) -> String {
    let mut buf = Vec::with_capacity(cap.min(4096));
    let mut limited = (&mut reader).take(cap as u64);
    let _ = limited.read_to_end(&mut buf).await;
    // Drain any excess bytes without growing memory so the child cannot block on a full pipe.
    let mut sink = [0u8; 1024];
    while let Ok(n) = reader.read(&mut sink).await {
        if n == 0 {
            break;
        }
    }
    String::from_utf8_lossy(&buf).into_owned()
}

async fn read_capped_stream_into<R: tokio::io::AsyncRead + Unpin>(
    mut reader: R,
    cap: usize,
    shared: Arc<AsyncMutex<Vec<u8>>>,
) {
    let mut chunk = [0u8; 1024];
    let mut captured = 0usize;
    while let Ok(n) = reader.read(&mut chunk).await {
        if n == 0 {
            break;
        }
        if captured < cap {
            let take = (cap - captured).min(n);
            let mut guard = shared.lock().await;
            guard.extend_from_slice(&chunk[..take]);
            captured += take;
        }
    }
}

/// Run `<executable> --version` non-interactively with a strict timeout and bounded output capture.
pub async fn probe_cli_version(executable: &Path) -> Option<String> {
    let launch = crate::resolve_executable_for_launch(executable);
    let mut cmd = launch.to_tokio_command(&["--version".to_string()]);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
    cmd.env("NO_COLOR", "1");
    cmd.env("CI", "1");
    cmd.env("PYTHONUNBUFFERED", "1");

    let mut child = cmd.spawn().ok()?;
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let stdout_buf = Arc::new(AsyncMutex::new(Vec::<u8>::new()));
    let stderr_buf = Arc::new(AsyncMutex::new(Vec::<u8>::new()));

    let out_shared = Arc::clone(&stdout_buf);
    let err_shared = Arc::clone(&stderr_buf);
    let fut = async {
        let out_fut = async {
            if let Some(r) = stdout_pipe {
                read_capped_stream_into(r, MAX_VERSION_OUTPUT_BYTES, out_shared).await;
            }
        };
        let err_fut = async {
            if let Some(r) = stderr_pipe {
                read_capped_stream_into(r, MAX_VERSION_OUTPUT_BYTES, err_shared).await;
            }
        };
        let (_, _, status) = tokio::join!(out_fut, err_fut, child.wait());
        status
    };

    let status_opt = match tokio::time::timeout(VERSION_PROBE_TIMEOUT, fut).await {
        Ok(Ok(status)) => Some(status),
        _ => {
            let _ = child.kill().await;
            let _ = child.wait().await;
            None
        }
    };
    let stdout = String::from_utf8_lossy(&stdout_buf.lock().await).into_owned();
    let stderr = String::from_utf8_lossy(&stderr_buf.lock().await).into_owned();
    if let Some(status) = status_opt {
        if !status.success() && stdout.trim().is_empty() {
            return None;
        }
        parse_cli_version_output(&stdout, &stderr)
    } else if !stdout.trim().is_empty() {
        // Some CLIs (e.g. Hermes `--version` on a cold update-check cache) print their version
        // immediately and then block on a passive network check; recover the already-flushed
        // version string instead of dropping it on timeout.
        parse_cli_version_output(&stdout, "")
    } else {
        None
    }
}

fn summarize_cli_output(stdout: &str, stderr: &str, max_len: usize) -> Option<String> {
    let clean_err = strip_ansi_escapes(stderr);
    let clean_out = strip_ansi_escapes(stdout);
    let lines: Vec<&str> = clean_err
        .lines()
        .chain(clean_out.lines())
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    let last = lines.last().copied()?;
    if last.len() <= max_len {
        return Some(last.to_string());
    }
    let mut end = max_len;
    while end > 0 && !last.is_char_boundary(end) {
        end -= 1;
    }
    Some(format!("{}…", last[..end].trim()))
}

fn output_indicates_up_to_date(stdout: &str, stderr: &str) -> bool {
    let combined = format!("{stdout}\n{stderr}").to_ascii_lowercase();
    [
        "already up to date",
        "already up-to-date",
        "up to date with the latest release",
        "no newer release",
        "already on the latest version",
        "is up to date",
        "is already the latest",
        "already at latest",
        "already on latest",
        "already installed",
        "nothing to upgrade",
        "nothing to do",
        "no updates available",
        "up to date!",
    ]
    .iter()
    .any(|needle| combined.contains(needle))
}

/// Inspect all 13 native CLI harnesses and Hermes (optionally other installed ACP agents), probing
/// current versions concurrently and resolving safe server-side update plans.
pub async fn inspect_cli_harnesses(home_dir: &Path, include_acp: bool) -> Vec<CliHarnessStatus> {
    inspect_cli_harnesses_filtered(home_dir, include_acp, None).await
}

async fn inspect_cli_harnesses_filtered(
    home_dir: &Path,
    include_acp: bool,
    filter_ids: Option<&HashSet<String>>,
) -> Vec<CliHarnessStatus> {
    let home_owned = home_dir.to_path_buf();
    let filter_owned = filter_ids.cloned();
    type HarnessDiscoveryBatch = (
        Vec<(ProviderKind, Option<PathBuf>)>,
        Vec<AcpAgentAvailability>,
        HashMap<ProviderKind, orbit_protocol::ProviderAuthStatus>,
        crate::harness_install::ManagedToolsManifest,
    );
    let (native_entries, acp_entries, readiness_map, managed_manifest): HarnessDiscoveryBatch =
        tokio::task::spawn_blocking(move || {
            let search_dirs = default_executable_search_dirs();
            let readiness = crate::readiness::probe_local_provider_readiness();
            let readiness_map: HashMap<ProviderKind, orbit_protocol::ProviderAuthStatus> =
                readiness
                    .into_iter()
                    .map(|r| (r.kind, r.auth_status))
                    .collect();
            let managed_manifest = crate::harness_install::load_managed_manifest(&home_owned);
            let natives = ProviderKind::native_all()
                .iter()
                .copied()
                .filter(|kind| {
                    filter_owned
                        .as_ref()
                        .is_none_or(|set| set.contains(kind.slug()))
                })
                .map(|kind| (kind, find_provider_executable_in(kind, &search_dirs)))
                .collect();
            // Hermes is surfaced as a first-class engine even when not yet installed so users can
            // install or update it from one unified view; other ACP registry entries remain behind
            // `include_acp` (or an explicit filter).
            let acps = list_acp_agents(&home_owned)
                .into_iter()
                .filter(|a| {
                    let harness_id = format!("acp:{}", a.spec.id);
                    let passes_filter = filter_owned
                        .as_ref()
                        .is_none_or(|set| set.contains(&harness_id));
                    let is_hermes = a.spec.id == "hermes" && a.spec.command == "hermes";
                    passes_filter && (is_hermes || (include_acp && a.installed))
                })
                .collect();
            (natives, acps, readiness_map, managed_manifest)
        })
        .await
        .unwrap_or_default();

    let tool_finder = |name: &str| find_executable(name);
    let semaphore = Arc::new(Semaphore::new(MAX_CONCURRENT_VERSION_PROBES));

    let mut join_set: tokio::task::JoinSet<(usize, CliHarnessStatus)> = tokio::task::JoinSet::new();
    let total_count = native_entries.len() + acp_entries.len();

    for (idx, (kind, exe)) in native_entries.into_iter().enumerate() {
        let sem = Arc::clone(&semaphore);
        let harness_id = kind.slug().to_string();
        let managed = managed_manifest.harnesses.contains_key(&harness_id);
        let plan = exe
            .as_deref()
            .and_then(|p| resolve_native_update_plan(kind, p, &tool_finder));
        let (install_hint, login_hint) = provider_hints(kind);
        let install_plan = crate::harness_install::inspect_install_plan(home_dir, &harness_id);
        let auth_status = exe.as_ref().and_then(|_| readiness_map.get(&kind).copied());
        let can_guided_login = crate::harness_install::can_harness_guided_login(&harness_id);
        let update_method = plan
            .as_ref()
            .map(|p| p.method)
            .unwrap_or(CliUpdateMethod::Unsupported);
        let can_update = exe.is_some() && (plan.is_some() || (managed && install_plan.can_install));
        let update_preview = plan.map(|p| p.preview).or_else(|| {
            (managed && install_plan.can_install)
                .then(|| format!("orbit harness update {harness_id} (Orbit-managed)"))
        });
        join_set.spawn(async move {
            let version = match exe.as_deref() {
                Some(path) => {
                    let _permit = sem.acquire().await.ok();
                    probe_cli_version(path).await
                }
                None => None,
            };
            (
                idx,
                CliHarnessStatus {
                    harness_id,
                    provider: Some(kind),
                    acp_agent_id: None,
                    display_name: kind.display_name().to_string(),
                    binary_name: kind.default_binary().to_string(),
                    installed: exe.is_some(),
                    executable_path: exe.as_ref().map(|p| p.to_string_lossy().into_owned()),
                    installed_version: version,
                    update_method,
                    can_update,
                    update_command_preview: update_preview,
                    install_hint: (!install_hint.is_empty()).then(|| install_hint.to_string()),
                    auth_status,
                    can_guided_login,
                    login_hint: (!login_hint.is_empty()).then(|| login_hint.to_string()),
                    can_install: install_plan.can_install,
                    install_method: install_plan.method,
                    install_preview: install_plan.preview,
                    requires_runtime_bootstrap: install_plan.requires_runtime_bootstrap,
                    managed_by_orbit: managed,
                    can_uninstall: managed,
                },
            )
        });
    }

    let acp_offset = total_count.saturating_sub(acp_entries.len());
    for (offset, entry) in acp_entries.into_iter().enumerate() {
        let idx = acp_offset + offset;
        let sem = Arc::clone(&semaphore);
        let harness_id = format!("acp:{}", entry.spec.id);
        let managed = managed_manifest.harnesses.contains_key(&harness_id);
        let plan = acp_harness_plan(
            &entry.spec.id,
            &entry.spec.command,
            entry.resolved_path.as_deref(),
            entry.spec.install_hint.as_deref(),
            &tool_finder,
        );
        let install_plan = crate::harness_install::inspect_install_plan(home_dir, &harness_id);
        let can_guided_login = crate::harness_install::can_harness_guided_login(&harness_id);
        let can_update =
            entry.installed && (plan.is_some() || (managed && install_plan.can_install));
        let update_preview = plan.as_ref().map(|p| p.preview.clone()).or_else(|| {
            (managed && install_plan.can_install)
                .then(|| format!("orbit harness update {harness_id} (Orbit-managed)"))
        });
        let resolved_path = entry.resolved_path.clone().map(PathBuf::from);
        join_set.spawn(async move {
            let version = match resolved_path.as_deref() {
                Some(path) => {
                    let _permit = sem.acquire().await.ok();
                    probe_cli_version(path).await
                }
                None => None,
            };
            (
                idx,
                CliHarnessStatus {
                    harness_id,
                    provider: None,
                    acp_agent_id: Some(entry.spec.id.clone()),
                    display_name: entry.spec.name,
                    binary_name: entry.spec.command,
                    installed: entry.installed,
                    executable_path: entry.resolved_path,
                    installed_version: version.or(entry.spec.version),
                    update_method: plan
                        .as_ref()
                        .map(|p| p.method)
                        .unwrap_or(CliUpdateMethod::Unsupported),
                    can_update,
                    update_command_preview: update_preview,
                    install_hint: entry.spec.install_hint,
                    auth_status: None,
                    can_guided_login,
                    login_hint: (entry.spec.id == "hermes").then(|| "hermes auth add".to_string()),
                    can_install: install_plan.can_install,
                    install_method: install_plan.method,
                    install_preview: install_plan.preview,
                    requires_runtime_bootstrap: install_plan.requires_runtime_bootstrap,
                    managed_by_orbit: managed,
                    can_uninstall: managed,
                },
            )
        });
    }

    let mut ordered: Vec<(usize, CliHarnessStatus)> = Vec::with_capacity(total_count);
    while let Some(joined) = join_set.join_next().await {
        if let Ok(pair) = joined {
            ordered.push(pair);
        }
    }
    ordered.sort_by_key(|(idx, _)| *idx);
    ordered.into_iter().map(|(_, item)| item).collect()
}

pub(crate) async fn probe_cli_version_public(executable: &Path) -> Option<String> {
    probe_cli_version(executable).await
}

pub(crate) fn normalize_harness_id(raw: &str) -> String {
    normalize_requested_harness_id(raw)
}

fn normalize_requested_harness_id(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.eq_ignore_ascii_case("hermes") {
        return "acp:hermes".into();
    }
    if let Some(rest) = trimmed.strip_prefix("acp:") {
        return format!("acp:{}", rest.trim());
    }
    if let Some(kind) = ProviderKind::from_slug(trimmed)
        && kind != ProviderKind::Acp
    {
        return kind.slug().to_string();
    }
    trimmed.to_ascii_lowercase()
}

/// Execute one-click updates for the requested `harness_ids` (or all installed updatable harnesses
/// when `harness_ids` is empty). Independent self-updating CLIs run concurrently while shared
/// package managers (`npm`, `brew`, `uv`) serialize per manager to avoid lock contention.
pub async fn update_cli_harnesses(
    home_dir: &Path,
    harness_ids: &[String],
    include_acp: bool,
) -> CliHarnessUpdateReport {
    let normalized_filter: Option<HashSet<String>> = if harness_ids.is_empty() {
        None
    } else {
        Some(
            harness_ids
                .iter()
                .map(|id| normalize_requested_harness_id(id))
                .filter(|id| !id.is_empty())
                .collect(),
        )
    };
    let should_include_acp = include_acp
        || normalized_filter
            .as_ref()
            .is_some_and(|set| set.iter().any(|id| id.starts_with("acp:")));
    let current =
        inspect_cli_harnesses_filtered(home_dir, should_include_acp, normalized_filter.as_ref())
            .await;
    let tool_finder = |name: &str| find_executable(name);

    let mut targets: Vec<CliHarnessStatus> = Vec::new();
    if harness_ids.is_empty() {
        for item in current {
            if item.installed && item.can_update {
                targets.push(item);
            }
        }
    } else {
        let mut seen = HashSet::new();
        for raw_id in harness_ids {
            let norm = normalize_requested_harness_id(raw_id);
            if norm.is_empty() || !seen.insert(norm.clone()) {
                continue;
            }
            if let Some(found) = current.iter().find(|c| c.harness_id == norm) {
                targets.push(found.clone());
            } else {
                targets.push(CliHarnessStatus {
                    harness_id: norm.clone(),
                    provider: ProviderKind::from_slug(&norm).filter(|k| *k != ProviderKind::Acp),
                    acp_agent_id: norm.strip_prefix("acp:").map(ToOwned::to_owned),
                    display_name: norm,
                    binary_name: String::new(),
                    installed: false,
                    executable_path: None,
                    installed_version: None,
                    update_method: CliUpdateMethod::Unsupported,
                    can_update: false,
                    update_command_preview: None,
                    install_hint: None,
                    auth_status: None,
                    can_guided_login: false,
                    login_hint: None,
                    can_install: false,
                    install_method: orbit_protocol::CliInstallMethod::Unsupported,
                    install_preview: None,
                    requires_runtime_bootstrap: None,
                    managed_by_orbit: false,
                    can_uninstall: false,
                });
            }
        }
    }

    let mut ordered_results: Vec<(usize, CliHarnessUpdateItemResult)> =
        Vec::with_capacity(targets.len());
    let mut runnable: Vec<(usize, CliHarnessStatus, ResolvedUpdatePlan)> = Vec::new();
    let mut executed_plans: HashSet<(PathBuf, Vec<String>)> = HashSet::new();

    for (idx, target) in targets.into_iter().enumerate() {
        let started = Instant::now();
        if !target.installed {
            ordered_results.push((
                idx,
                CliHarnessUpdateItemResult {
                    harness_id: target.harness_id,
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id,
                    display_name: target.display_name,
                    status: CliUpdateOutcomeStatus::SkippedNotInstalled,
                    previous_version: None,
                    new_version: None,
                    command_preview: None,
                    summary: Some("Not installed on this host".into()),
                    error: None,
                    duration_ms: started.elapsed().as_millis() as u64,
                },
            ));
            continue;
        }

        if target.managed_by_orbit {
            let prev_ver = target.installed_version.clone();
            let res =
                crate::harness_install::update_orbit_managed_harness(home_dir, &target.harness_id)
                    .await;
            let item = match res {
                Ok(new_ver) => {
                    let unchanged = prev_ver.is_some() && prev_ver == new_ver;
                    CliHarnessUpdateItemResult {
                        harness_id: target.harness_id,
                        provider: target.provider,
                        acp_agent_id: target.acp_agent_id,
                        display_name: target.display_name,
                        status: if unchanged {
                            CliUpdateOutcomeStatus::AlreadyUpToDate
                        } else {
                            CliUpdateOutcomeStatus::Upgraded
                        },
                        previous_version: prev_ver,
                        new_version: new_ver,
                        command_preview: target.update_command_preview,
                        summary: Some(if unchanged {
                            "Already on the latest Orbit-managed release".into()
                        } else {
                            "Updated in Orbit user tools directory".into()
                        }),
                        error: None,
                        duration_ms: started.elapsed().as_millis() as u64,
                    }
                }
                Err(err) => CliHarnessUpdateItemResult {
                    harness_id: target.harness_id,
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id,
                    display_name: target.display_name,
                    status: CliUpdateOutcomeStatus::Failed,
                    previous_version: prev_ver,
                    new_version: None,
                    command_preview: target.update_command_preview,
                    summary: None,
                    error: Some(err),
                    duration_ms: started.elapsed().as_millis() as u64,
                },
            };
            ordered_results.push((idx, item));
            continue;
        }

        let plan = if let Some(kind) = target.provider {
            target
                .executable_path
                .as_deref()
                .map(Path::new)
                .and_then(|p| resolve_native_update_plan(kind, p, &tool_finder))
        } else {
            acp_harness_plan(
                target.acp_agent_id.as_deref().unwrap_or_default(),
                &target.binary_name,
                target.executable_path.as_deref(),
                target.install_hint.as_deref(),
                &tool_finder,
            )
        };

        let Some(plan) = plan else {
            ordered_results.push((
                idx,
                CliHarnessUpdateItemResult {
                    harness_id: target.harness_id,
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id,
                    display_name: target.display_name,
                    status: CliUpdateOutcomeStatus::Unsupported,
                    previous_version: target.installed_version,
                    new_version: None,
                    command_preview: None,
                    summary: Some("Automatic update is not supported for this installation".into()),
                    error: None,
                    duration_ms: started.elapsed().as_millis() as u64,
                },
            ));
            continue;
        };

        // When running a batch update, avoid executing the exact same package-manager command twice
        // (e.g. native `gemini_cli` and ACP `gemini-cli` both using `npm install -g @google/gemini-cli@latest`).
        if harness_ids.is_empty()
            && !executed_plans.insert((plan.program.clone(), plan.args.clone()))
        {
            continue;
        }

        runnable.push((idx, target, plan));
    }

    if runnable.len() <= 1 {
        for (idx, target, plan) in runnable {
            let item = execute_update_plan(&target, &plan).await;
            ordered_results.push((idx, item));
        }
    } else {
        let self_sem = Arc::new(Semaphore::new(MAX_CONCURRENT_SELF_UPDATES));
        let mut join_set: tokio::task::JoinSet<(usize, CliHarnessUpdateItemResult)> =
            tokio::task::JoinSet::new();
        for (idx, target, plan) in runnable {
            let sem = Arc::clone(&self_sem);
            join_set.spawn(async move {
                let _permit = if plan.method == CliUpdateMethod::SelfUpdate {
                    sem.acquire().await.ok()
                } else {
                    None
                };
                let item = execute_update_plan(&target, &plan).await;
                (idx, item)
            });
        }
        while let Some(joined) = join_set.join_next().await {
            if let Ok(pair) = joined {
                ordered_results.push(pair);
            }
        }
    }

    ordered_results.sort_by_key(|(idx, _)| *idx);
    let results: Vec<CliHarnessUpdateItemResult> =
        ordered_results.into_iter().map(|(_, item)| item).collect();

    let upgraded_count = results
        .iter()
        .filter(|r| r.status == CliUpdateOutcomeStatus::Upgraded)
        .count();
    let up_to_date_count = results
        .iter()
        .filter(|r| r.status == CliUpdateOutcomeStatus::AlreadyUpToDate)
        .count();
    let failed_count = results
        .iter()
        .filter(|r| r.status == CliUpdateOutcomeStatus::Failed)
        .count();
    let skipped_count = results
        .iter()
        .filter(|r| {
            matches!(
                r.status,
                CliUpdateOutcomeStatus::Unsupported | CliUpdateOutcomeStatus::SkippedNotInstalled
            )
        })
        .count();

    CliHarnessUpdateReport {
        results,
        upgraded_count,
        up_to_date_count,
        failed_count,
        skipped_count,
        models_refreshed: false,
    }
}

#[derive(Debug, PartialEq, Eq)]
enum HermesPreflightOutcome {
    /// Hermes confirmed it is already on the latest release.
    AlreadyUpToDate(String),
    /// An update is available, or this Hermes build does not support `--check`.
    ProceedToUpdate,
    /// Release-channel check failed (network/DNS/timeout); fail fast instead of running a redundant full sync.
    Failed(String),
}

fn is_unsupported_check_flag_error(stdout: &str, stderr: &str) -> bool {
    let combined = format!("{stdout}\n{stderr}").to_ascii_lowercase();
    combined.contains("--check")
        && (combined.contains("unrecognized argument")
            || combined.contains("unknown option")
            || combined.contains("unknown flag")
            || combined.contains("unexpected argument")
            || combined.contains("no such option"))
}

/// Fast preflight check for Hermes (`hermes update --check`, typically ~2s). When Hermes confirms
/// it is already on the latest release, skip the expensive ~45-120s `hermes update --yes`
/// bytecode/pnpm sync; when the release channel itself is unreachable, fail fast instead of
/// burning another ~110s repeating the same network check inside `hermes update --yes`.
async fn hermes_preflight_check(program: &Path) -> HermesPreflightOutcome {
    let launch = crate::resolve_executable_for_launch(program);
    let args = ["update".to_string(), "--check".to_string()];
    let mut cmd = launch.to_tokio_command(&args);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
    cmd.env("NO_COLOR", "1");
    cmd.env("CI", "1");
    cmd.env("NONINTERACTIVE", "1");
    cmd.env("PYTHONUNBUFFERED", "1");

    let Ok(mut child) = cmd.spawn() else {
        return HermesPreflightOutcome::ProceedToUpdate;
    };
    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let fut = async {
        let out_fut = async {
            match stdout_pipe {
                Some(r) => read_capped_stream(r, MAX_VERSION_OUTPUT_BYTES).await,
                None => String::new(),
            }
        };
        let err_fut = async {
            match stderr_pipe {
                Some(r) => read_capped_stream(r, MAX_VERSION_OUTPUT_BYTES).await,
                None => String::new(),
            }
        };
        tokio::join!(out_fut, err_fut, child.wait())
    };
    let Ok((stdout, stderr, Ok(status))) = tokio::time::timeout(HERMES_CHECK_TIMEOUT, fut).await
    else {
        let _ = child.kill().await;
        let _ = child.wait().await;
        return HermesPreflightOutcome::Failed(format!(
            "Hermes update check timed out after {}s — check network/proxy access to GitHub",
            HERMES_CHECK_TIMEOUT.as_secs()
        ));
    };
    if status.success() {
        if output_indicates_up_to_date(&stdout, &stderr) {
            HermesPreflightOutcome::AlreadyUpToDate(
                summarize_cli_output(&stdout, &stderr, 140)
                    .unwrap_or_else(|| "Already up to date".to_string()),
            )
        } else {
            HermesPreflightOutcome::ProceedToUpdate
        }
    } else if is_unsupported_check_flag_error(&stdout, &stderr) {
        HermesPreflightOutcome::ProceedToUpdate
    } else {
        let detail = summarize_cli_output(&stdout, &stderr, 220)
            .unwrap_or_else(|| format!("Hermes update check failed (exit {status})"));
        HermesPreflightOutcome::Failed(detail)
    }
}

async fn execute_update_plan(
    target: &CliHarnessStatus,
    plan: &ResolvedUpdatePlan,
) -> CliHarnessUpdateItemResult {
    let target_lock = harness_target_lock(&target.harness_id);
    let _target_guard = target_lock.lock().await;
    let _pm_guard = match package_manager_lock(plan.method) {
        Some(lock) => Some(lock.lock().await),
        None => None,
    };

    let started = Instant::now();

    if target.acp_agent_id.as_deref() == Some("hermes")
        && plan.method == CliUpdateMethod::SelfUpdate
    {
        match hermes_preflight_check(&plan.program).await {
            HermesPreflightOutcome::AlreadyUpToDate(check_summary) => {
                return CliHarnessUpdateItemResult {
                    harness_id: target.harness_id.clone(),
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id.clone(),
                    display_name: target.display_name.clone(),
                    status: CliUpdateOutcomeStatus::AlreadyUpToDate,
                    previous_version: target.installed_version.clone(),
                    new_version: target.installed_version.clone(),
                    command_preview: Some(plan.preview.clone()),
                    summary: Some(check_summary),
                    error: None,
                    duration_ms: started.elapsed().as_millis() as u64,
                };
            }
            HermesPreflightOutcome::Failed(err_detail) => {
                return CliHarnessUpdateItemResult {
                    harness_id: target.harness_id.clone(),
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id.clone(),
                    display_name: target.display_name.clone(),
                    status: CliUpdateOutcomeStatus::Failed,
                    previous_version: target.installed_version.clone(),
                    new_version: target.installed_version.clone(),
                    command_preview: Some(plan.preview.clone()),
                    summary: None,
                    error: Some(err_detail),
                    duration_ms: started.elapsed().as_millis() as u64,
                };
            }
            HermesPreflightOutcome::ProceedToUpdate => {}
        }
    }

    let launch = crate::resolve_executable_for_launch(&plan.program);
    let mut cmd = launch.to_tokio_command(&plan.args);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    crate::shell_snapshot::apply_cached_shell_env(&mut cmd);
    cmd.env("NO_COLOR", "1");
    cmd.env("CI", "1");
    cmd.env("NONINTERACTIVE", "1");
    cmd.env("HOMEBREW_NO_AUTO_UPDATE", "1");
    cmd.env("NPM_CONFIG_YES", "true");

    let mut child = match cmd.spawn() {
        Ok(child) => child,
        Err(err) => {
            return CliHarnessUpdateItemResult {
                harness_id: target.harness_id.clone(),
                provider: target.provider,
                acp_agent_id: target.acp_agent_id.clone(),
                display_name: target.display_name.clone(),
                status: CliUpdateOutcomeStatus::Failed,
                previous_version: target.installed_version.clone(),
                new_version: target.installed_version.clone(),
                command_preview: Some(plan.preview.clone()),
                summary: None,
                error: Some(format!("Failed to start `{}`: {err}", plan.preview)),
                duration_ms: started.elapsed().as_millis() as u64,
            };
        }
    };

    let stdout_pipe = child.stdout.take();
    let stderr_pipe = child.stderr.take();
    let run_fut = async {
        let out_fut = async {
            match stdout_pipe {
                Some(r) => read_capped_stream(r, MAX_UPDATE_OUTPUT_BYTES).await,
                None => String::new(),
            }
        };
        let err_fut = async {
            match stderr_pipe {
                Some(r) => read_capped_stream(r, MAX_UPDATE_OUTPUT_BYTES).await,
                None => String::new(),
            }
        };
        let (stdout, stderr, status) = tokio::join!(out_fut, err_fut, child.wait());
        (stdout, stderr, status)
    };

    let (stdout, stderr, exit_status) =
        match tokio::time::timeout(HARNESS_UPDATE_TIMEOUT, run_fut).await {
            Ok((stdout, stderr, Ok(status))) => (stdout, stderr, status),
            Ok((_, _, Err(err))) => {
                return CliHarnessUpdateItemResult {
                    harness_id: target.harness_id.clone(),
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id.clone(),
                    display_name: target.display_name.clone(),
                    status: CliUpdateOutcomeStatus::Failed,
                    previous_version: target.installed_version.clone(),
                    new_version: target.installed_version.clone(),
                    command_preview: Some(plan.preview.clone()),
                    summary: None,
                    error: Some(format!("Update command wait failed: {err}")),
                    duration_ms: started.elapsed().as_millis() as u64,
                };
            }
            Err(_) => {
                let _ = child.kill().await;
                return CliHarnessUpdateItemResult {
                    harness_id: target.harness_id.clone(),
                    provider: target.provider,
                    acp_agent_id: target.acp_agent_id.clone(),
                    display_name: target.display_name.clone(),
                    status: CliUpdateOutcomeStatus::Failed,
                    previous_version: target.installed_version.clone(),
                    new_version: target.installed_version.clone(),
                    command_preview: Some(plan.preview.clone()),
                    summary: None,
                    error: Some(format!(
                        "Update timed out after {}s",
                        HARNESS_UPDATE_TIMEOUT.as_secs()
                    )),
                    duration_ms: started.elapsed().as_millis() as u64,
                };
            }
        };

    if !exit_status.success() {
        let detail = summarize_cli_output(&stdout, &stderr, 220)
            .unwrap_or_else(|| format!("Exited with status {exit_status}"));
        return CliHarnessUpdateItemResult {
            harness_id: target.harness_id.clone(),
            provider: target.provider,
            acp_agent_id: target.acp_agent_id.clone(),
            display_name: target.display_name.clone(),
            status: CliUpdateOutcomeStatus::Failed,
            previous_version: target.installed_version.clone(),
            new_version: target.installed_version.clone(),
            command_preview: Some(plan.preview.clone()),
            summary: None,
            error: Some(detail),
            duration_ms: started.elapsed().as_millis() as u64,
        };
    }

    let resolved_after = if let Some(kind) = target.provider {
        tokio::task::spawn_blocking(move || find_provider_executable(kind))
            .await
            .ok()
            .flatten()
    } else {
        target.executable_path.as_deref().map(PathBuf::from)
    };

    let new_version = match resolved_after.as_deref() {
        Some(p) => probe_cli_version(p).await,
        None => None,
    };

    let (status, summary) = match (&target.installed_version, &new_version) {
        (Some(prev), Some(next)) if prev != next => (
            CliUpdateOutcomeStatus::Upgraded,
            Some(format!("v{prev} → v{next}")),
        ),
        (Some(prev), Some(next)) if prev == next => (
            CliUpdateOutcomeStatus::AlreadyUpToDate,
            Some(format!("Already up to date (v{next})")),
        ),
        _ if output_indicates_up_to_date(&stdout, &stderr) => (
            CliUpdateOutcomeStatus::AlreadyUpToDate,
            summarize_cli_output(&stdout, &stderr, 140)
                .or_else(|| Some("Already up to date".into())),
        ),
        _ => (
            CliUpdateOutcomeStatus::Upgraded,
            new_version
                .as_deref()
                .map(|v| format!("Updated to v{v}"))
                .or_else(|| summarize_cli_output(&stdout, &stderr, 140))
                .or_else(|| Some("Updated".into())),
        ),
    };

    CliHarnessUpdateItemResult {
        harness_id: target.harness_id.clone(),
        provider: target.provider,
        acp_agent_id: target.acp_agent_id.clone(),
        display_name: target.display_name.clone(),
        status,
        previous_version: target.installed_version.clone(),
        new_version: new_version.or_else(|| target.installed_version.clone()),
        command_preview: Some(plan.preview.clone()),
        summary,
        error: None,
        duration_ms: started.elapsed().as_millis() as u64,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hermes_uses_only_its_own_noninteractive_updater() {
        let spec = crate::builtin_acp_catalog()
            .into_iter()
            .find(|s| s.id == "hermes")
            .expect("Hermes");
        let plan = |id, cmd, path| {
            acp_harness_plan(id, cmd, path, spec.install_hint.as_deref(), &|_| None)
        };
        let update = plan("hermes", "hermes", Some("/opt/My Apps/hermes")).expect("update");
        assert_eq!(update.method, CliUpdateMethod::SelfUpdate);
        assert_eq!(update.program, Path::new("/opt/My Apps/hermes"));
        assert_eq!(update.args, ["update", "--yes"]);
        assert_eq!(normalize_requested_harness_id("hermes"), "acp:hermes");
        assert!(plan("hermes", "hermes", None).is_none());
        assert!(plan("hermes", "other", Some("/other")).is_none());
        assert!(plan("other", "hermes", Some("/hermes")).is_none());
        assert_eq!(
            parse_cli_version_output("Hermes Agent v0.21.7+279.g63d0b94 (2026.9.24)", "")
                .as_deref(),
            Some("0.21.7+279.g63d0b94")
        );
    }

    #[test]
    fn parses_real_cli_version_strings() {
        assert_eq!(
            parse_cli_version_output("2.1.296 (Claude Code)\n", "").as_deref(),
            Some("2.1.296")
        );
        assert_eq!(
            parse_cli_version_output("codex-cli 0.177.3\n", "").as_deref(),
            Some("0.177.3")
        );
        assert_eq!(
            parse_cli_version_output("1.5.29\n", "").as_deref(),
            Some("1.5.29")
        );
        assert_eq!(
            parse_cli_version_output("\x1b[32mv0.42.1-beta.2\x1b[0m\n", "").as_deref(),
            Some("0.42.1-beta.2")
        );
        assert_eq!(
            parse_cli_version_output("", "gemini v1.2.3\n").as_deref(),
            Some("1.2.3")
        );
    }

    #[test]
    fn resolves_native_update_plans_for_standalone_and_package_managers() {
        let tools = |name: &str| Some(PathBuf::from(format!("/usr/local/bin/{name}")));

        let claude_standalone = resolve_native_update_plan(
            ProviderKind::ClaudeCode,
            Path::new("/home/user/.local/bin/claude"),
            &tools,
        )
        .expect("claude standalone");
        assert_eq!(claude_standalone.method, CliUpdateMethod::SelfUpdate);
        assert_eq!(claude_standalone.args, vec!["update"]);

        let codex_npm = resolve_native_update_plan(
            ProviderKind::Codex,
            Path::new("/home/user/.nvm/versions/node/v22/bin/codex"),
            &tools,
        )
        .expect("codex npm");
        assert_eq!(codex_npm.method, CliUpdateMethod::Npm);
        assert_eq!(codex_npm.preview, "npm install -g @openai/codex@latest");

        let opencode_brew = resolve_native_update_plan(
            ProviderKind::OpenCode,
            Path::new("/opt/homebrew/bin/opencode"),
            &tools,
        )
        .expect("opencode brew");
        assert_eq!(opencode_brew.method, CliUpdateMethod::Homebrew);
        assert_eq!(opencode_brew.preview, "brew upgrade opencode");

        let kimi = resolve_native_update_plan(
            ProviderKind::Kimi,
            Path::new("/home/user/.local/bin/kimi"),
            &tools,
        )
        .expect("kimi uv");
        assert_eq!(kimi.method, CliUpdateMethod::UvTool);
        assert_eq!(kimi.preview, "uv tool upgrade kimi-cli");

        let dsh = resolve_native_update_plan(
            ProviderKind::Dsh,
            Path::new("/home/user/.local/bin/dsh"),
            &tools,
        )
        .expect("dsh npm");
        assert_eq!(dsh.method, CliUpdateMethod::Npm);
        assert_eq!(dsh.preview, "npm install -g @deepseek-ai/dsh@latest");
    }

    #[test]
    fn acp_update_plan_accepts_safe_package_managers_and_rejects_shell_injection() {
        let tools = |name: &str| Some(PathBuf::from(format!("/usr/local/bin/{name}")));

        let npm = resolve_acp_update_plan(
            Some("npm install -g @zed-industries/claude-code-acp"),
            &tools,
        )
        .expect("npm acp");
        assert_eq!(npm.method, CliUpdateMethod::Npm);
        assert_eq!(
            npm.preview,
            "npm install -g @zed-industries/claude-code-acp@latest"
        );

        let npm_pinned = resolve_acp_update_plan(Some("npm install -g cline@1.2.3"), &tools)
            .expect("npm pinned");
        assert_eq!(npm_pinned.preview, "npm install -g cline@latest");

        let brew = resolve_acp_update_plan(Some("brew install block-goose-cli"), &tools)
            .expect("brew acp");
        assert_eq!(brew.method, CliUpdateMethod::Homebrew);
        assert_eq!(brew.preview, "brew upgrade block-goose-cli");

        let uv = resolve_acp_update_plan(Some("uv tool install kimi-cli"), &tools).expect("uv acp");
        assert_eq!(uv.method, CliUpdateMethod::UvTool);
        assert_eq!(uv.preview, "uv tool upgrade kimi-cli");

        // Unsafe shell pipelines and metacharacters MUST be rejected.
        assert!(
            resolve_acp_update_plan(Some("curl https://cursor.com/install -fsS | bash"), &tools)
                .is_none()
        );
        assert!(resolve_acp_update_plan(Some("npm install -g cline; rm -rf /"), &tools).is_none());
        assert!(resolve_acp_update_plan(Some("npm install -g $(whoami)"), &tools).is_none());
        assert!(resolve_acp_update_plan(Some("npm install -g ../evil"), &tools).is_none());
        assert!(resolve_acp_update_plan(Some("brew install --evil-flag"), &tools).is_none());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn mock_cli_harness_self_update_detects_version_bump_and_up_to_date() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!(
            "orbit_harness_upd_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir");
        let version_file = tmp.join("version.txt");
        std::fs::write(&version_file, "1.0.0\n").expect("write v1");

        let script = tmp.join("mock-claude");
        let body = format!(
            "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then\n  cat \"{}\"\n  exit 0\nfi\nif [ \"$1\" = \"update\" ]; then\n  cur=$(cat \"{}\")\n  if [ \"$cur\" = \"1.0.0\" ]; then\n    echo \"1.1.0\" > \"{}\"\n    echo \"Updated to 1.1.0\"\n  else\n    echo \"Already up to date\"\n  fi\n  exit 0\nfi\nexit 1\n",
            version_file.display(),
            version_file.display(),
            version_file.display()
        );
        std::fs::write(&script, body).expect("write mock script");
        std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).expect("chmod");

        let before = probe_cli_version(&script).await;
        assert_eq!(before.as_deref(), Some("1.0.0"));

        let target = CliHarnessStatus {
            harness_id: "claude_code".into(),
            provider: None,
            acp_agent_id: None,
            display_name: "Claude Code".into(),
            binary_name: "claude".into(),
            installed: true,
            executable_path: Some(script.to_string_lossy().into_owned()),
            installed_version: before,
            update_method: CliUpdateMethod::SelfUpdate,
            can_update: true,
            update_command_preview: Some("claude update".into()),
            install_hint: None,
            auth_status: None,
            can_guided_login: true,
            login_hint: None,
            can_install: true,
            install_method: orbit_protocol::CliInstallMethod::NativeBinary,
            install_preview: None,
            requires_runtime_bootstrap: None,
            managed_by_orbit: false,
            can_uninstall: false,
        };
        let plan = self_update_plan(&script, &["update"], "claude update".into());

        // First run bumps 1.0.0 -> 1.1.0
        let first = execute_update_plan(&target, &plan).await;
        assert_eq!(first.status, CliUpdateOutcomeStatus::Upgraded);
        assert_eq!(first.previous_version.as_deref(), Some("1.0.0"));
        assert_eq!(first.new_version.as_deref(), Some("1.1.0"));

        // Second run reports AlreadyUpToDate at 1.1.0
        let mut target2 = target;
        target2.installed_version = first.new_version;
        let second = execute_update_plan(&target2, &plan).await;
        assert_eq!(second.status, CliUpdateOutcomeStatus::AlreadyUpToDate);
        assert_eq!(second.new_version.as_deref(), Some("1.1.0"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn hermes_preflight_and_parallel_self_updates_avoid_serial_slowdowns() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!(
            "orbit_harness_par_{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir");

        // 1. Mock Hermes where `update --check` reports already up to date and `update --yes`
        // would fail loudly if mistakenly executed.
        let hermes_bin = tmp.join("mock-hermes");
        std::fs::write(
            &hermes_bin,
            "#!/bin/sh\nif [ \"$1\" = \"update\" ] && [ \"$2\" = \"--check\" ]; then\n  echo '✓ Up to date with the latest release (stable v1.0.4).'\n  exit 0\nfi\necho 'should not run full update --yes' >&2\nexit 99\n",
        )
        .expect("write mock hermes");
        std::fs::set_permissions(&hermes_bin, std::fs::Permissions::from_mode(0o755))
            .expect("chmod hermes");

        let hermes_target = CliHarnessStatus {
            harness_id: "acp:hermes".into(),
            provider: None,
            acp_agent_id: Some("hermes".into()),
            display_name: "Hermes Agent".into(),
            binary_name: "hermes".into(),
            installed: true,
            executable_path: Some(hermes_bin.to_string_lossy().into_owned()),
            installed_version: Some("1.0.4".into()),
            update_method: CliUpdateMethod::SelfUpdate,
            can_update: true,
            update_command_preview: Some("hermes update --yes".into()),
            install_hint: None,
            auth_status: None,
            can_guided_login: true,
            login_hint: None,
            can_install: true,
            install_method: orbit_protocol::CliInstallMethod::UvTool,
            install_preview: None,
            requires_runtime_bootstrap: None,
            managed_by_orbit: false,
            can_uninstall: false,
        };
        let hermes_plan = self_update_plan(
            &hermes_bin,
            &["update", "--yes"],
            "hermes update --yes".into(),
        );
        let hermes_res = execute_update_plan(&hermes_target, &hermes_plan).await;
        assert_eq!(hermes_res.status, CliUpdateOutcomeStatus::AlreadyUpToDate);
        assert!(
            hermes_res
                .summary
                .as_deref()
                .is_some_and(|s| s.contains("Up to date")),
            "unexpected summary: {:?}",
            hermes_res.summary
        );

        // 2. Old Hermes lacking `--check` falls back cleanly to `hermes update --yes`;
        //    network/channel errors fail fast without running `hermes update --yes`.
        let legacy_hermes = tmp.join("legacy-hermes");
        std::fs::write(
            &legacy_hermes,
            "#!/bin/sh\nif [ \"$1\" = \"update\" ] && [ \"$2\" = \"--check\" ]; then\n  echo \"hermes update: error: unrecognized arguments: --check\" >&2\n  exit 2\nfi\nif [ \"$1\" = \"update\" ] && [ \"$2\" = \"--yes\" ]; then\n  echo \"Already up to date\"\n  exit 0\nfi\nif [ \"$1\" = \"--version\" ]; then echo \"Hermes Agent v0.9.0\"; exit 0; fi\nexit 1\n",
        )
        .expect("write legacy hermes");
        std::fs::set_permissions(&legacy_hermes, std::fs::Permissions::from_mode(0o755))
            .expect("chmod legacy");
        let legacy_target = CliHarnessStatus {
            executable_path: Some(legacy_hermes.to_string_lossy().into_owned()),
            installed_version: Some("0.9.0".into()),
            ..hermes_target.clone()
        };
        let legacy_plan = self_update_plan(
            &legacy_hermes,
            &["update", "--yes"],
            "hermes update --yes".into(),
        );
        let legacy_res = execute_update_plan(&legacy_target, &legacy_plan).await;
        assert_eq!(legacy_res.status, CliUpdateOutcomeStatus::AlreadyUpToDate);

        let offline_hermes = tmp.join("offline-hermes");
        std::fs::write(
            &offline_hermes,
            "#!/bin/sh\nif [ \"$1\" = \"update\" ] && [ \"$2\" = \"--check\" ]; then\n  echo \"✗ Could not resolve the stable source channel: timed out\"\n  exit 1\nfi\nif [ \"$1\" = \"update\" ] && [ \"$2\" = \"--yes\" ]; then\n  echo \"SHOULD NOT FALL THROUGH\" >&2\n  exit 99\nfi\nexit 0\n",
        )
        .expect("write offline hermes");
        std::fs::set_permissions(&offline_hermes, std::fs::Permissions::from_mode(0o755))
            .expect("chmod offline");
        let offline_target = CliHarnessStatus {
            executable_path: Some(offline_hermes.to_string_lossy().into_owned()),
            ..hermes_target.clone()
        };
        let offline_plan = self_update_plan(
            &offline_hermes,
            &["update", "--yes"],
            "hermes update --yes".into(),
        );
        let offline_res = execute_update_plan(&offline_target, &offline_plan).await;
        assert_eq!(offline_res.status, CliUpdateOutcomeStatus::Failed);
        assert!(
            offline_res
                .error
                .as_deref()
                .is_some_and(|e| e.contains("Could not resolve")),
            "expected fast channel error without running update --yes, got {:?}",
            offline_res
        );

        // 3. Three distinct SelfUpdate targets execute concurrently rather than blocking on one another.
        let slow_bin = tmp.join("mock-slow-cli");
        std::fs::write(
            &slow_bin,
            "#!/bin/sh\nif [ \"$1\" = \"--version\" ]; then echo '1.0.0'; exit 0; fi\nsleep 0.35\necho 'Already up to date'\n",
        )
        .expect("write slow cli");
        std::fs::set_permissions(&slow_bin, std::fs::Permissions::from_mode(0o755))
            .expect("chmod slow");

        let mk_target = |id: &str| CliHarnessStatus {
            harness_id: id.into(),
            provider: None,
            acp_agent_id: Some(id.into()),
            display_name: id.into(),
            binary_name: id.into(),
            installed: true,
            executable_path: Some(slow_bin.to_string_lossy().into_owned()),
            installed_version: Some("1.0.0".into()),
            update_method: CliUpdateMethod::SelfUpdate,
            can_update: true,
            update_command_preview: Some(format!("{id} update")),
            install_hint: None,
            auth_status: None,
            can_guided_login: false,
            login_hint: None,
            can_install: false,
            install_method: orbit_protocol::CliInstallMethod::Unsupported,
            install_preview: None,
            requires_runtime_bootstrap: None,
            managed_by_orbit: false,
            can_uninstall: false,
        };
        let plan = self_update_plan(&slow_bin, &["update"], "mock update".into());
        let (t1, t2, t3) = (mk_target("par_a"), mk_target("par_b"), mk_target("par_c"));
        let started = Instant::now();
        let (r1, r2, r3) = tokio::join!(
            execute_update_plan(&t1, &plan),
            execute_update_plan(&t2, &plan),
            execute_update_plan(&t3, &plan),
        );
        let elapsed = started.elapsed();
        assert_eq!(r1.status, CliUpdateOutcomeStatus::AlreadyUpToDate);
        assert_eq!(r2.status, CliUpdateOutcomeStatus::AlreadyUpToDate);
        assert_eq!(r3.status, CliUpdateOutcomeStatus::AlreadyUpToDate);
        assert!(
            elapsed < Duration::from_millis(950),
            "expected concurrent self-updates (<950ms), took {:?}",
            elapsed
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[ignore]
    #[tokio::test]
    async fn live_benchmark_hermes_and_parallel_cli_updates() {
        let hermes = find_executable("hermes").expect("hermes in PATH");
        let t0 = Instant::now();
        let pre = hermes_preflight_check(&hermes).await;
        println!(
            "[live] hermes_preflight_check({:?}) in {:?} -> {:?}",
            hermes,
            t0.elapsed(),
            pre
        );
        assert!(
            matches!(pre, HermesPreflightOutcome::AlreadyUpToDate(_)),
            "expected hermes_preflight_check to report AlreadyUpToDate, got {:?}",
            pre
        );

        let home =
            std::env::temp_dir().join(format!("orbit_live_harness_bench_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&home);

        let t1 = Instant::now();
        let hermes_only = update_cli_harnesses(&home, &["acp:hermes".into()], false).await;
        println!(
            "[live] single acp:hermes update in {:?}: {:?}",
            t1.elapsed(),
            hermes_only
        );
        assert_eq!(hermes_only.results.len(), 1);
        assert_eq!(
            hermes_only.results[0].status,
            CliUpdateOutcomeStatus::AlreadyUpToDate
        );

        let t2 = Instant::now();
        let batch = update_cli_harnesses(
            &home,
            &[
                "claude_code".into(),
                "codex".into(),
                "antigravity".into(),
                "acp:hermes".into(),
            ],
            false,
        )
        .await;
        println!("[live] parallel 4-CLI update in {:?}:", t2.elapsed());
        for r in &batch.results {
            println!(
                "  - {:12} status={:?} prev={:?} next={:?} duration={}ms summary={:?} err={:?}",
                r.harness_id,
                r.status,
                r.previous_version,
                r.new_version,
                r.duration_ms,
                r.summary,
                r.error
            );
        }
        let _ = std::fs::remove_dir_all(&home);
    }
}
