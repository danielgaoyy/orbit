//! Safe, server-resolved CLI harness version probing and one-click updating for all 13 native
//! coding agent CLIs, Hermes and safely allowlisted package-manager ACP Registry agents.
//!
//! Security boundary:
//! - Clients never supply shell commands. Every update plan is resolved strictly server-side from
//!   an audited native provider matrix or a strict token-validated package-manager parser
//!   (`npm install -g <pkg>`, `brew install [--cask] <formula>`, `uv tool install <pkg>`).
//! - Subprocesses are executed directly via `tokio::process::Command::new(program).args(args)`
//!   without invoking an interactive shell (`sh -c`), with `Stdio::null()` stdin, non-interactive
//!   environment flags, bounded output capture, and a hard wall-clock timeout.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use orbit_protocol::{
    AcpAgentAvailability, CliHarnessStatus, CliHarnessUpdateItemResult, CliHarnessUpdateReport,
    CliUpdateMethod, CliUpdateOutcomeStatus, ProviderKind,
};
use tokio::io::AsyncReadExt;
use tokio::sync::Semaphore;

use crate::acp_registry::list_acp_agents;
use crate::readiness::provider_hints;
use crate::{
    default_executable_search_dirs, find_executable, find_provider_executable,
    find_provider_executable_in,
};

const VERSION_PROBE_TIMEOUT: Duration = Duration::from_secs(6);
const HARNESS_UPDATE_TIMEOUT: Duration = Duration::from_secs(180);
const MAX_VERSION_OUTPUT_BYTES: usize = 16 * 1024;
const MAX_UPDATE_OUTPUT_BYTES: usize = 64 * 1024;
const MAX_CONCURRENT_VERSION_PROBES: usize = 6;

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

    let mut child = cmd.spawn().ok()?;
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
        let (stdout, stderr, status) = tokio::join!(out_fut, err_fut, child.wait());
        (stdout, stderr, status)
    };

    let Ok((stdout, stderr, Ok(status))) = tokio::time::timeout(VERSION_PROBE_TIMEOUT, fut).await
    else {
        let _ = child.kill().await;
        return None;
    };
    if !status.success() && stdout.trim().is_empty() {
        return None;
    }
    parse_cli_version_output(&stdout, &stderr)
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
    let home_owned = home_dir.to_path_buf();
    let (native_entries, acp_entries): (
        Vec<(ProviderKind, Option<PathBuf>)>,
        Vec<AcpAgentAvailability>,
    ) = tokio::task::spawn_blocking(move || {
        let search_dirs = default_executable_search_dirs();
        let natives = ProviderKind::native_all()
            .iter()
            .copied()
            .map(|kind| (kind, find_provider_executable_in(kind, &search_dirs)))
            .collect();
        // Hermes uses ACP for the session, but ships its own CLI and updater. Keep
        // every other registry entry (including replacements) behind include_acp.
        let acps = list_acp_agents(&home_owned)
            .into_iter()
            .filter(|a| {
                a.installed
                    && (include_acp || (a.spec.id == "hermes" && a.spec.command == "hermes"))
            })
            .collect();
        (natives, acps)
    })
    .await
    .unwrap_or_default();

    let tool_finder = |name: &str| find_executable(name);
    let semaphore = Arc::new(Semaphore::new(MAX_CONCURRENT_VERSION_PROBES));

    let mut join_set: tokio::task::JoinSet<(usize, CliHarnessStatus)> = tokio::task::JoinSet::new();
    let total_count = native_entries.len() + acp_entries.len();

    for (idx, (kind, exe)) in native_entries.into_iter().enumerate() {
        let sem = Arc::clone(&semaphore);
        let plan = exe
            .as_deref()
            .and_then(|p| resolve_native_update_plan(kind, p, &tool_finder));
        let (install_hint, _) = provider_hints(kind);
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
                    harness_id: kind.slug().to_string(),
                    provider: Some(kind),
                    acp_agent_id: None,
                    display_name: kind.display_name().to_string(),
                    binary_name: kind.default_binary().to_string(),
                    installed: exe.is_some(),
                    executable_path: exe.as_ref().map(|p| p.to_string_lossy().into_owned()),
                    installed_version: version,
                    update_method: plan
                        .as_ref()
                        .map(|p| p.method)
                        .unwrap_or(CliUpdateMethod::Unsupported),
                    can_update: exe.is_some() && plan.is_some(),
                    update_command_preview: plan.map(|p| p.preview),
                    install_hint: (!install_hint.is_empty()).then(|| install_hint.to_string()),
                },
            )
        });
    }

    let acp_offset = total_count.saturating_sub(acp_entries.len());
    for (offset, entry) in acp_entries.into_iter().enumerate() {
        let idx = acp_offset + offset;
        let sem = Arc::clone(&semaphore);
        let plan = acp_harness_plan(
            &entry.spec.id,
            &entry.spec.command,
            entry.resolved_path.as_deref(),
            entry.spec.install_hint.as_deref(),
            &tool_finder,
        );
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
                    harness_id: format!("acp:{}", entry.spec.id),
                    provider: None,
                    acp_agent_id: Some(entry.spec.id),
                    display_name: entry.spec.name,
                    binary_name: entry.spec.command,
                    installed: entry.installed,
                    executable_path: entry.resolved_path,
                    installed_version: version.or(entry.spec.version),
                    update_method: plan
                        .as_ref()
                        .map(|p| p.method)
                        .unwrap_or(CliUpdateMethod::Unsupported),
                    can_update: entry.installed && plan.is_some(),
                    update_command_preview: plan.map(|p| p.preview),
                    install_hint: entry.spec.install_hint,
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
/// when `harness_ids` is empty). Runs updates sequentially to avoid package-manager lock contention.
pub async fn update_cli_harnesses(
    home_dir: &Path,
    harness_ids: &[String],
    include_acp: bool,
) -> CliHarnessUpdateReport {
    let should_include_acp = include_acp
        || harness_ids
            .iter()
            .any(|id| normalize_requested_harness_id(id).starts_with("acp:"));
    let current = inspect_cli_harnesses(home_dir, should_include_acp).await;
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
                });
            }
        }
    }

    let mut results = Vec::with_capacity(targets.len());
    let mut executed_plans: HashSet<(PathBuf, Vec<String>)> = HashSet::new();

    for target in targets {
        let started = Instant::now();
        if !target.installed {
            results.push(CliHarnessUpdateItemResult {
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
            });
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
            results.push(CliHarnessUpdateItemResult {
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
            });
            continue;
        };

        // When running a batch update, avoid executing the exact same package-manager command twice
        // (e.g. native `gemini_cli` and ACP `gemini-cli` both using `npm install -g @google/gemini-cli@latest`).
        if harness_ids.is_empty()
            && !executed_plans.insert((plan.program.clone(), plan.args.clone()))
        {
            continue;
        }

        let item = execute_update_plan(&target, &plan).await;
        results.push(item);
    }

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

async fn execute_update_plan(
    target: &CliHarnessStatus,
    plan: &ResolvedUpdatePlan,
) -> CliHarnessUpdateItemResult {
    let started = Instant::now();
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
}
