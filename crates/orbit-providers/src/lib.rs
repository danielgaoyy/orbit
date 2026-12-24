//! First-class native Rust drivers for 14 coding agent CLIs (Antigravity, Codex, Claude Code,
//! OpenCode, Gemini CLI, Cursor Agent, GitHub Copilot, Goose, Pi, Kimi CLI, Cline, Mistral Vibe,
//! Augment, DeepSeek Harness) plus Universal ACP (`acp_generic` + curated 35-agent ACP Registry).

pub(crate) mod acp;
pub mod acp_callbacks;
pub mod acp_generic;
pub mod acp_providers;
pub mod acp_registry;
mod agy_watcher;
pub mod antigravity;
pub mod attachments;
pub mod auth_fingerprint;
pub mod claude;
pub mod codex;
pub mod driver;
pub mod harness_install;
pub mod harness_update;
mod managed_dispatch;
pub mod pi;
pub mod plan_approval;
pub mod readiness;
pub mod shell_snapshot;
pub mod side_question;
pub mod side_session;
pub mod system_proxy;

use std::collections::{HashMap, HashSet};
use std::env;
use std::path::{Path, PathBuf};
use std::sync::{OnceLock, RwLock};

use orbit_protocol::{
    ModelOption, ProviderKind, ProviderModelCatalog, ProviderModelSpec, ProviderQuotaSnapshot,
    ReasoningEffort, SessionMode,
};
use serde::{Deserialize, Serialize};
use similar::TextDiff;

pub const MAX_UNIFIED_DIFF_BYTES: usize = 24 * 1024;
const UNIFIED_DIFF_CONTEXT_RADIUS: usize = 3;

/// Build a `tokio::process::Command` with `CREATE_NO_WINDOW` on Windows so provider version probes
/// and `/btw` side questions never allocate transient `conhost.exe` windows.
pub(crate) fn headless_tokio_command<S: AsRef<std::ffi::OsStr>>(
    program: S,
) -> tokio::process::Command {
    #[cfg_attr(not(windows), allow(unused_mut))]
    let mut cmd = tokio::process::Command::new(program);
    #[cfg(windows)]
    cmd.creation_flags(0x0800_0000);
    cmd
}

/// Compact an existing unified diff down to ±3 context lines around changed (`+`/`-`) hunks and
/// enforce a hard UTF-8-safe byte cap (`max_bytes`) with a clean truncation footer.
pub fn compact_unified_diff(diff: &str, max_bytes: usize) -> String {
    if diff.is_empty() {
        return String::new();
    }

    let compacted = compact_unified_diff_context(diff, UNIFIED_DIFF_CONTEXT_RADIUS);
    truncate_unified_diff_bytes(compacted, max_bytes)
}

fn compact_unified_diff_context(diff: &str, context_radius: usize) -> String {
    let lines: Vec<&str> = diff.lines().collect();
    if lines.is_empty() {
        return String::new();
    }
    let has_trailing_newline = diff.ends_with('\n');
    let mut out: Vec<String> = Vec::with_capacity(lines.len().min(256));
    let mut i = 0usize;

    while i < lines.len() {
        let line = lines[i];
        if line.starts_with("@@ ") {
            let header = line;
            let parsed_header = parse_hunk_header(header);
            i += 1;
            let body_start = i;
            if let Some((_, old_total, _, new_total)) = parsed_header {
                let mut old_rem = old_total;
                let mut new_rem = new_total;
                while i < lines.len() {
                    let cur = lines[i];
                    if old_rem == 0 && new_rem == 0 {
                        if cur.starts_with('\\') {
                            i += 1;
                        }
                        break;
                    }
                    if cur.starts_with(' ') {
                        old_rem = old_rem.saturating_sub(1);
                        new_rem = new_rem.saturating_sub(1);
                        i += 1;
                    } else if cur.starts_with('-') {
                        old_rem = old_rem.saturating_sub(1);
                        i += 1;
                    } else if cur.starts_with('+') {
                        new_rem = new_rem.saturating_sub(1);
                        i += 1;
                    } else if cur.starts_with('\\') {
                        i += 1;
                    } else {
                        break;
                    }
                }
            } else {
                while i < lines.len()
                    && !lines[i].starts_with("@@ ")
                    && !lines[i].starts_with("diff --git ")
                    && !is_file_header_pair(&lines, i)
                {
                    i += 1;
                }
            }
            let body = &lines[body_start..i];
            let parsed_start = parsed_header.map(|(os, _, ns, _)| (os, ns));
            emit_compacted_hunk(
                Some(header),
                parsed_start,
                body,
                context_radius,
                true,
                &mut out,
            );
        } else if line.starts_with("diff --git ")
            || line.starts_with("index ")
            || is_file_header_pair(&lines, i)
            || line.starts_with("+++ ")
            || line.starts_with("new file mode ")
            || line.starts_with("deleted file mode ")
            || line.starts_with("old mode ")
            || line.starts_with("new mode ")
            || line.starts_with("rename from ")
            || line.starts_with("rename to ")
            || line.starts_with("similarity index ")
            || line.starts_with("Binary files ")
        {
            out.push(line.to_string());
            i += 1;
        } else if is_diff_body_line(line) {
            let body_start = i;
            while i < lines.len()
                && !lines[i].starts_with("@@ ")
                && !lines[i].starts_with("diff --git ")
                && !is_file_header_pair(&lines, i)
                && is_diff_body_line(lines[i])
            {
                i += 1;
            }
            let body = &lines[body_start..i];
            emit_compacted_hunk(None, None, body, context_radius, false, &mut out);
        } else {
            out.push(line.to_string());
            i += 1;
        }
    }

    let mut joined = out.join("\n");
    if has_trailing_newline && !joined.is_empty() {
        joined.push('\n');
    }
    joined
}

fn is_file_header_pair(lines: &[&str], idx: usize) -> bool {
    lines[idx].starts_with("--- ")
        && lines
            .get(idx + 1)
            .is_some_and(|next| next.starts_with("+++ "))
}

fn is_diff_body_line(line: &str) -> bool {
    line.starts_with(' ')
        || line.starts_with('+')
        || line.starts_with('-')
        || line.starts_with('\\')
}

fn is_diff_change_line(line: &str, inside_hunk: bool) -> bool {
    if inside_hunk {
        line.starts_with('+') || line.starts_with('-')
    } else {
        (line.starts_with('+') && !line.starts_with("+++ "))
            || (line.starts_with('-') && !line.starts_with("--- "))
    }
}

fn parse_hunk_range_spec(spec: &str) -> Option<(usize, usize)> {
    if let Some((start_s, count_s)) = spec.split_once(',') {
        Some((
            start_s.parse::<usize>().ok()?,
            count_s.parse::<usize>().ok()?,
        ))
    } else {
        Some((spec.parse::<usize>().ok()?, 1))
    }
}

fn parse_hunk_header(header: &str) -> Option<(usize, usize, usize, usize)> {
    let rest = header.strip_prefix("@@ ")?;
    let end = rest.find(" @@")?;
    let range_spec = &rest[..end];
    let mut parts = range_spec.split_whitespace();
    let old_part = parts.next()?.strip_prefix('-')?;
    let new_part = parts.next()?.strip_prefix('+')?;
    let (old_start, old_count) = parse_hunk_range_spec(old_part)?;
    let (new_start, new_count) = parse_hunk_range_spec(new_part)?;
    Some((old_start, old_count, new_start, new_count))
}

fn emit_compacted_hunk(
    original_header: Option<&str>,
    parsed_start: Option<(usize, usize)>,
    body: &[&str],
    context_radius: usize,
    inside_hunk: bool,
    out: &mut Vec<String>,
) {
    let change_indices: Vec<usize> = body
        .iter()
        .enumerate()
        .filter_map(|(idx, line)| is_diff_change_line(line, inside_hunk).then_some(idx))
        .collect();

    if change_indices.is_empty() {
        if let Some(h) = original_header {
            out.push(h.to_string());
        }
        for line in body {
            out.push((*line).to_string());
        }
        return;
    }

    // Build merged [start..=end] windows around each change line with `context_radius` lines of context.
    let mut windows: Vec<(usize, usize)> = Vec::new();
    for idx in change_indices {
        let start = idx.saturating_sub(context_radius);
        let mut end = (idx + context_radius).min(body.len().saturating_sub(1));
        // Keep trailing `\ No newline at end of file` marker attached to its preceding line.
        if end + 1 < body.len() && body[end + 1].starts_with('\\') {
            end += 1;
        }
        if let Some(last) = windows.last_mut()
            && start <= last.1 + 1
        {
            last.1 = last.1.max(end);
        } else {
            windows.push((start, end));
        }
    }

    // Fast path: hunk is already compact (single window covering the entire body).
    if windows.len() == 1 && windows[0].0 == 0 && windows[0].1 + 1 == body.len() {
        if let Some(h) = original_header {
            out.push(h.to_string());
        }
        for line in body {
            out.push((*line).to_string());
        }
        return;
    }

    // Precompute old/new line offsets for accurate @@ headers when splitting a wide hunk.
    let mut old_before: Vec<usize> = Vec::with_capacity(body.len() + 1);
    let mut new_before: Vec<usize> = Vec::with_capacity(body.len() + 1);
    let mut old_acc = 0usize;
    let mut new_acc = 0usize;
    for line in body {
        old_before.push(old_acc);
        new_before.push(new_acc);
        if line.starts_with(' ') {
            old_acc += 1;
            new_acc += 1;
        } else if line.starts_with('-') {
            old_acc += 1;
        } else if line.starts_with('+') {
            new_acc += 1;
        }
    }
    old_before.push(old_acc);
    new_before.push(new_acc);

    for (w_start, w_end) in windows {
        let old_count = old_before[w_end + 1].saturating_sub(old_before[w_start]);
        let new_count = new_before[w_end + 1].saturating_sub(new_before[w_start]);
        if let Some((base_old, base_new)) = parsed_start {
            let h_old = base_old.saturating_add(old_before[w_start]);
            let h_new = base_new.saturating_add(new_before[w_start]);
            out.push(format!("@@ -{h_old},{old_count} +{h_new},{new_count} @@"));
        } else {
            out.push("@@ ... @@".to_string());
        }
        for line in &body[w_start..=w_end] {
            out.push((*line).to_string());
        }
    }
}

fn truncate_unified_diff_bytes(mut rendered: String, max_bytes: usize) -> String {
    if rendered.len() <= max_bytes {
        return rendered;
    }
    let footer = if max_bytes >= 1024 && max_bytes.is_multiple_of(1024) {
        format!(
            "\n… [diff truncated at {} KB — open Git Review for full diff]",
            max_bytes / 1024
        )
    } else {
        "\n… [diff truncated — open Git Review for full diff]".to_string()
    };
    if max_bytes <= footer.len() {
        let mut cut = max_bytes;
        while cut > 0 && !rendered.is_char_boundary(cut) {
            cut -= 1;
        }
        rendered.truncate(cut);
        return rendered;
    }
    let mut cut = max_bytes - footer.len();
    while cut > 0 && !rendered.is_char_boundary(cut) {
        cut -= 1;
    }
    if let Some(nl) = rendered[..cut].rfind('\n')
        && nl > 0
    {
        cut = nl;
    }
    rendered.truncate(cut);
    rendered.push_str(&footer);
    rendered
}

/// Build a standard compact unified diff (3 context lines per hunk) from `old_text` and `new_text`.
/// Returns `None` when both texts are identical, and safely caps extreme payloads at 24 KiB on a
/// UTF-8 line boundary so large file rewrites never bloat SQLite or WebSocket frames.
pub(crate) fn build_compact_unified_diff(
    path: &str,
    old_text: &str,
    new_text: &str,
) -> Option<String> {
    if old_text == new_text {
        return None;
    }

    let clean_path = path.trim().trim_start_matches("./");
    let display_path = if clean_path.is_empty() {
        "file"
    } else {
        clean_path
    };
    let old_header = if old_text.is_empty() {
        "/dev/null".to_string()
    } else {
        format!("a/{display_path}")
    };
    let new_header = if new_text.is_empty() {
        "/dev/null".to_string()
    } else {
        format!("b/{display_path}")
    };

    let diff = TextDiff::from_lines(old_text, new_text);
    let rendered = diff
        .unified_diff()
        .context_radius(UNIFIED_DIFF_CONTEXT_RADIUS)
        .header(&old_header, &new_header)
        .to_string();

    if rendered.trim().is_empty() {
        return None;
    }

    Some(compact_unified_diff(&rendered, MAX_UNIFIED_DIFF_BYTES))
}

pub use acp_registry::{
    ACP_PROBE_TIMEOUT, DEFAULT_ACP_REGISTRY_URL, MAX_REMOTE_REGISTRY_BYTES, PersistedAcpRegistry,
    acp_registry_path, builtin_acp_catalog, delete_custom_acp_agent, get_acp_agent_spec,
    has_any_installed_acp_agent, list_acp_agents, load_acp_models_cache,
    load_persisted_acp_registry, merged_acp_specs, parse_remote_registry_json, probe_acp_agent,
    probe_acp_agent_models, refresh_acp_registry, resolve_acp_agent_command, save_acp_agent_models,
    save_persisted_acp_registry, upsert_custom_acp_agent, validate_acp_agent_spec,
    validate_remote_registry_url,
};
pub use antigravity::{
    AntigravityLoginStatus, parse_agy_login_status_output, probe_antigravity_login_status,
    probe_antigravity_quota_in_dir,
};
pub use auth_fingerprint::{
    ProviderAuthFingerprints, ProviderAuthWatchTarget, default_provider_auth_watch_targets,
    resolve_default_provider_auth_fingerprints,
};
pub use claude::{
    ClaudeAccountIdentity, ClaudeTransferReport, detect_claude_account_identity,
    encode_claude_project_dir_name, invalidate_claude_keychain_negative_cache,
    probe_claude_quota_in_dir, transfer_claude_session,
};
pub use claude::{reap_snapshotted_claude_mcp_configs, snapshot_claude_mcp_config_files};
pub use codex::{
    CodexAccountIdentity, CodexTransferReport, detect_codex_account_identity,
    probe_codex_quota_in_dir, resolve_default_codex_home_dir, transfer_codex_rollout,
};
pub use driver::{
    DeferredPromptPriority, DriverCommand, DriverEvent, DriverReadiness, OrbitMcpLaunchSpec,
    PersistedBackgroundTask, PersistedDeferredPrompt, PromptDeliveryReceipt, PromptOrigin,
    ProviderSessionHandle, SessionLaunchConfig, cancel_prompt_receipt_if_pending,
    classify_provider_quota_signal, is_assistant_quota_exhaustion_message,
    parse_human_reset_duration_secs,
};
pub use harness_install::{
    InstallPlanPreview, InstallProgressCallback, ManagedHarnessRecord, ManagedToolsManifest,
    can_harness_guided_login, default_user_local_bin_dir, get_managed_harness_record,
    inspect_install_plan, install_cli_harness, is_harness_installed, load_managed_manifest,
    managed_tools_runtime_path_dirs, orbit_managed_tools_root, uninstall_cli_harness,
    update_orbit_managed_harness,
};
pub use harness_update::{
    ResolvedUpdatePlan, inspect_cli_harnesses, parse_cli_version_output, probe_cli_version,
    resolve_acp_update_plan, resolve_native_update_plan, update_cli_harnesses,
};
pub use pi::{reap_snapshotted_pi_mcp_configs, snapshot_pi_mcp_config_files};
pub use readiness::{
    HintTargetOs, PRIMARY_READINESS_PROVIDERS, ProviderAuthStatus, ProviderReadinessInfo,
    detect_pi_wrapper_override, probe_local_provider_readiness, provider_hints_for_os,
    resolve_dsh_config_fingerprint_paths,
};
pub use shell_snapshot::{
    ShellSnapshotCache, ShellSnapshotStats, apply_cached_shell_env, apply_cached_std_shell_env,
    invalidate_shell_snapshot, merge_cached_shell_env_into_map, resolve_login_shell_env,
    resolve_login_shell_env_cached, set_snapshot_orbit_home, shell_snapshot_stats,
    warm_login_shell_env_in_background,
};
pub use side_question::{
    HardenedGuardianCommandSpec, SideQuestionSpec, build_hardened_guardian_command_spec,
    is_hardened_guardian_provider, run_ephemeral_text_prompt, run_hardened_guardian_prompt,
    run_side_question, run_tool_free_prompt, validate_cli_model_name,
};

static PROVIDER_EXECUTABLE_OVERRIDES: OnceLock<RwLock<HashMap<ProviderKind, PathBuf>>> =
    OnceLock::new();

/// Register a safe in-process provider executable override (primarily for deterministic E2E tests).
pub fn set_provider_executable_override(kind: ProviderKind, path: PathBuf) {
    let lock = PROVIDER_EXECUTABLE_OVERRIDES.get_or_init(|| RwLock::new(HashMap::new()));
    if let Ok(mut guard) = lock.write() {
        guard.insert(kind, path);
    }
}

/// Returns `true` when ANY provider executable override is registered in-process (e.g. mock E2E tests).
pub fn has_any_provider_override() -> bool {
    if let Some(lock) = PROVIDER_EXECUTABLE_OVERRIDES.get()
        && let Ok(guard) = lock.read()
        && !guard.is_empty()
    {
        return true;
    }
    false
}

/// Returns `true` when `kind` is pointed at a test override binary (via in-process override or env var).
pub fn is_provider_overridden(kind: ProviderKind) -> bool {
    if let Some(lock) = PROVIDER_EXECUTABLE_OVERRIDES.get()
        && let Ok(guard) = lock.read()
        && guard.contains_key(&kind)
    {
        return true;
    }
    env::var(kind.env_override_key())
        .map(|v| !v.trim().is_empty())
        .unwrap_or(false)
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiscoveredProvider {
    pub kind: ProviderKind,
    pub executable_path: PathBuf,
    pub protocol_transport: &'static str,
}

/// Probe `PATH` and standard user bin locations (`~/.local/bin`, `~/.cargo/bin`, `/opt/homebrew/bin`)
/// across Linux workstations, cloud Devboxes, and macOS (Mac mini) for all 13 native providers.
/// (Generic `ProviderKind::Acp` agents are discovered dynamically via `acp_registry::list_acp_agents`.)
pub fn discover_installed_providers() -> Vec<DiscoveredProvider> {
    let search_dirs = default_executable_search_dirs();
    let mut found = Vec::new();
    for &kind in ProviderKind::native_all() {
        if let Some(path) = find_provider_executable_in(kind, &search_dirs) {
            found.push(DiscoveredProvider {
                kind,
                executable_path: path,
                protocol_transport: kind.protocol_transport(),
            });
        }
    }
    found
}

fn find_provider_executable_in(kind: ProviderKind, search_dirs: &[PathBuf]) -> Option<PathBuf> {
    if let Some(lock) = PROVIDER_EXECUTABLE_OVERRIDES.get()
        && let Ok(guard) = lock.read()
        && let Some(p) = guard.get(&kind)
        && is_executable_file(p)
    {
        return Some(p.clone());
    }
    let env_override = env::var(kind.env_override_key()).ok();
    resolve_provider_executable_in(kind, env_override.as_deref(), search_dirs)
}

pub fn find_provider_executable(kind: ProviderKind) -> Option<PathBuf> {
    if let Some(lock) = PROVIDER_EXECUTABLE_OVERRIDES.get()
        && let Ok(guard) = lock.read()
        && let Some(p) = guard.get(&kind)
        && is_executable_file(p)
    {
        return Some(p.clone());
    }
    let env_override = env::var(kind.env_override_key()).ok();
    let search_dirs = default_executable_search_dirs();
    resolve_provider_executable_in(kind, env_override.as_deref(), &search_dirs)
}

pub(crate) fn resolve_provider_executable_in(
    kind: ProviderKind,
    env_override: Option<&str>,
    search_dirs: &[PathBuf],
) -> Option<PathBuf> {
    if let Some(override_path) = env_override {
        let trimmed = override_path.trim();
        if !trimmed.is_empty() {
            let p = PathBuf::from(trimmed);
            if is_executable_file(&p) {
                return Some(p);
            }
        }
    }
    if let Some(primary) = find_executable_in_dirs(kind.default_binary(), search_dirs) {
        return Some(primary);
    }
    for &fallback in kind.fallback_binaries() {
        if let Some(alt) = find_executable_in_dirs(fallback, search_dirs) {
            return Some(alt);
        }
    }
    None
}

/// Strip Windows extended-length verbatim path prefixes (`\\?\C:\...` -> `C:\...`,
/// `\\?\UNC\server\share\...` -> `\\server\share\...`) while leaving normal paths untouched.
pub fn strip_windows_verbatim_prefix(path: &Path) -> PathBuf {
    let Some(raw) = path.to_str() else {
        return path.to_path_buf();
    };
    if let Some(rest) = raw.strip_prefix(r"\\?\") {
        if rest.len() >= 4
            && rest
                .get(..4)
                .is_some_and(|prefix| prefix.eq_ignore_ascii_case(r"UNC\"))
        {
            return PathBuf::from(format!(r"\\{}", rest.get(4..).unwrap_or_default()));
        }
        return PathBuf::from(rest);
    }
    path.to_path_buf()
}

/// Classification of how a discovered provider or tool executable should be launched.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LaunchKind {
    /// Direct native executable (`.exe`, `.com`, ELF/Mach-O binary, or Unix shebang script).
    Native,
    /// Windows `.cmd`/`.bat` npm/pnpm/yarn/volta shim resolved directly to `node.exe` + JS entry
    /// script, bypassing `cmd.exe` completely (fixes CR/LF multiline arg rejection and batch quoting).
    NodeEntryPoint,
    /// Unresolved Windows `.cmd`/`.bat` batch wrapper (runs via `cmd.exe`; cannot accept CR/LF args).
    Batch,
    /// PowerShell `.ps1` script launched via `pwsh`/`powershell -NoProfile -ExecutionPolicy Bypass -File`.
    PowerShellScript,
}

/// Typed executable launch specification separating the actual OS program from fixed leading args.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedExecutable {
    pub program: PathBuf,
    pub fixed_args: Vec<String>,
    pub kind: LaunchKind,
}

impl ResolvedExecutable {
    /// Construct a direct native launch specification with no fixed prefix arguments.
    pub fn native(program: PathBuf) -> Self {
        Self {
            program,
            fixed_args: Vec::new(),
            kind: LaunchKind::Native,
        }
    }

    /// Returns `true` when any argument contains CR (`\r`) or LF (`\n`), which Windows `cmd.exe`
    /// batch execution rejects with `EINVAL`.
    pub fn has_multiline_args(args: &[String]) -> bool {
        args.iter().any(|a| a.contains('\r') || a.contains('\n'))
    }

    /// Combine `fixed_args` followed by `extra_args`.
    pub fn build_args(&self, extra_args: &[String]) -> Vec<String> {
        let mut out = Vec::with_capacity(self.fixed_args.len() + extra_args.len());
        out.extend(self.fixed_args.iter().cloned());
        out.extend(extra_args.iter().cloned());
        out
    }

    /// Combine `fixed_args` and `extra_args`, rejecting multiline (CR/LF) arguments when launching
    /// an unresolved Windows `.cmd`/`.bat` wrapper with an actionable diagnostic instead of an
    /// opaque `EINVAL` spawn crash.
    pub fn build_checked_args(&self, extra_args: &[String]) -> Result<Vec<String>, String> {
        if self.kind == LaunchKind::Batch
            && (Self::has_multiline_args(&self.fixed_args) || Self::has_multiline_args(extra_args))
        {
            return Err(format!(
                "Cannot pass multiline arguments (CR/LF) to Windows batch wrapper `{}`: `cmd.exe` rejects newline characters in command arguments. Install a native binary or a standard Node.js-backed CLI wrapper so Orbit can invoke it directly without `cmd.exe`.",
                self.program.display()
            ));
        }
        Ok(self.build_args(extra_args))
    }

    /// Build a headless `tokio::process::Command` with `fixed_args` and `extra_args`.
    pub fn to_tokio_command(&self, extra_args: &[String]) -> tokio::process::Command {
        let mut cmd = headless_tokio_command(&self.program);
        apply_windows_ps5_env_isolation(&mut cmd, self.program.as_os_str(), cfg!(windows));
        cmd.args(&self.fixed_args);
        cmd.args(extra_args);
        cmd
    }

    /// Build a headless `tokio::process::Command` after validating multiline argument safety for
    /// batch wrappers.
    pub fn to_checked_tokio_command(
        &self,
        extra_args: &[String],
    ) -> Result<tokio::process::Command, String> {
        let checked = self.build_checked_args(extra_args)?;
        let mut cmd = headless_tokio_command(&self.program);
        apply_windows_ps5_env_isolation(&mut cmd, self.program.as_os_str(), cfg!(windows));
        cmd.args(&checked);
        Ok(cmd)
    }
}

/// Remove inherited `PSModulePath` when launching Windows PowerShell 5.1 (`powershell` /
/// `powershell.exe`, never `pwsh` / `pwsh.exe`) so a parent PowerShell 7 process cannot
/// poison module auto-loading. Call BEFORE applying explicit caller env overrides so
/// explicit overrides still win.
pub(crate) fn apply_windows_ps5_env_isolation(
    cmd: &mut tokio::process::Command,
    target_program: &std::ffi::OsStr,
    is_windows: bool,
) {
    if is_windows && orbit_shim::is_windows_powershell5_program(&target_program.to_string_lossy()) {
        cmd.env_remove("PSModulePath");
    }
}

const WINDOWS_LAUNCHABLE_EXTS: &[&str] = &[".exe", ".com", ".cmd", ".bat", ".ps1"];
const MAX_BATCH_INSPECT_BYTES: u64 = 16 * 1024;
#[cfg(windows)]
const WINDOWS_REGISTRY_PATH_CACHE_TTL: std::time::Duration = std::time::Duration::from_secs(15);

#[cfg(windows)]
type RegistryPathCache = std::sync::Mutex<Option<(std::time::Instant, Vec<PathBuf>)>>;
#[cfg(windows)]
static WINDOWS_FRESH_PATH_CACHE: OnceLock<RegistryPathCache> = OnceLock::new();

/// Clear the cached Windows registry `PATH` entries so the next discovery re-queries `HKCU`/`HKLM`.
pub fn invalidate_windows_fresh_path_cache() {
    #[cfg(windows)]
    if let Some(lock) = WINDOWS_FRESH_PATH_CACHE.get()
        && let Ok(mut guard) = lock.lock()
    {
        *guard = None;
    }
}

/// Parse the stdout of `reg.exe query <key> /v Path` and return the raw `Path` value string.
#[cfg(any(windows, test))]
pub(crate) fn parse_windows_reg_query_path_output(stdout: &str) -> Option<String> {
    for raw_line in stdout.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let lower = line.to_ascii_lowercase();
        if !lower.starts_with("path") {
            continue;
        }
        let after_name = line.get(4..)?;
        if !after_name.starts_with(char::is_whitespace) {
            continue;
        }
        let rest = after_name.trim_start();
        for reg_type in ["REG_EXPAND_SZ", "REG_SZ"] {
            if rest
                .get(..reg_type.len())
                .is_some_and(|s| s.eq_ignore_ascii_case(reg_type))
            {
                let after_type = rest.get(reg_type.len()..)?;
                if after_type.is_empty() || after_type.starts_with(char::is_whitespace) {
                    let value = after_type.trim();
                    if !value.is_empty() {
                        return Some(value.to_string());
                    }
                }
            }
        }
    }
    None
}

/// Expand `%VAR%` environment placeholders in a Windows PATH string using `env_lookup`
/// (case-insensitive variable matching, preserving unknown `%VAR%` tokens intact).
pub(crate) fn expand_windows_env_vars(
    raw: &str,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut rest = raw;
    while let Some(start) = rest.find('%') {
        out.push_str(&rest[..start]);
        let after_open = &rest[start + 1..];
        let Some(end) = after_open.find('%') else {
            out.push_str(&rest[start..]);
            return out;
        };
        let var_name = &after_open[..end];
        if !var_name.is_empty()
            && !var_name.contains(['\\', '/', ';', ' '])
            && let Some(val) = env_lookup(var_name)
                .or_else(|| env_lookup(&var_name.to_ascii_uppercase()))
                .filter(|v| !v.is_empty())
        {
            out.push_str(&val);
        } else {
            out.push('%');
            out.push_str(var_name);
            out.push('%');
        }
        rest = &after_open[end + 1..];
    }
    out.push_str(rest);
    out
}

pub(crate) fn split_windows_path_entries(
    raw: &str,
    env_lookup: &dyn Fn(&str) -> Option<String>,
) -> Vec<PathBuf> {
    let expanded = expand_windows_env_vars(raw, env_lookup);
    expanded
        .split(';')
        .map(|entry| entry.trim().trim_matches('"').trim())
        .filter(|entry| !entry.is_empty())
        .map(PathBuf::from)
        .collect()
}

#[cfg(windows)]
fn query_windows_registry_path_value(key: &str) -> Option<String> {
    use std::os::windows::process::CommandExt;

    let reg_exe = env::var_os("SystemRoot")
        .or_else(|| env::var_os("SYSTEMROOT"))
        .map(PathBuf::from)
        .map(|root| root.join("System32").join("reg.exe"))
        .filter(|p| p.is_file())
        .unwrap_or_else(|| PathBuf::from("reg.exe"));

    let mut cmd = std::process::Command::new(reg_exe);
    cmd.args(["query", key, "/v", "Path"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .creation_flags(0x0800_0000);
    let output = cmd.output().ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_windows_reg_query_path_output(&stdout)
}

#[cfg(windows)]
fn windows_fresh_registry_path_dirs() -> Vec<PathBuf> {
    let lock = WINDOWS_FRESH_PATH_CACHE.get_or_init(|| std::sync::Mutex::new(None));
    if let Ok(guard) = lock.lock()
        && let Some((fetched_at, ref cached)) = *guard
        && fetched_at.elapsed() < WINDOWS_REGISTRY_PATH_CACHE_TTL
    {
        return cached.clone();
    }

    let env_lookup = |name: &str| {
        env::var(name).ok().or_else(|| {
            env::vars()
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .map(|(_, v)| v)
        })
    };
    let mut dirs = Vec::new();
    for reg_key in [
        r"HKCU\Environment",
        r"HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment",
    ] {
        if let Some(raw_path) = query_windows_registry_path_value(reg_key) {
            dirs.extend(split_windows_path_entries(&raw_path, &env_lookup));
        }
    }

    if let Ok(mut guard) = lock.lock() {
        *guard = Some((std::time::Instant::now(), dirs.clone()));
    }
    dirs
}

#[cfg(not(windows))]
fn windows_fresh_registry_path_dirs() -> Vec<PathBuf> {
    Vec::new()
}

fn push_one_level_subdirs(parent: &Path, push_unique: &mut dyn FnMut(PathBuf)) {
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    let mut subdirs: Vec<PathBuf> = entries
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.is_dir())
        .collect();
    subdirs.sort();
    for subdir in subdirs {
        push_unique(subdir);
    }
}

fn join_windows_subpath(base: &str, segments: &[&str]) -> PathBuf {
    let mut out = PathBuf::from(base);
    for seg in segments {
        out.push(seg);
    }
    out
}

pub(crate) fn collect_executable_search_dirs_for_os(
    is_windows: bool,
    env_lookup: &dyn Fn(&str) -> Option<String>,
    cached_login_dirs: Vec<PathBuf>,
    fresh_registry_dirs: Vec<PathBuf>,
) -> Vec<PathBuf> {
    let mut search_dirs: Vec<PathBuf> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut push_unique = |dir: PathBuf| {
        if dir.as_os_str().is_empty() {
            return;
        }
        let raw = dir.to_string_lossy();
        let key = if is_windows {
            let trimmed = raw.trim().trim_end_matches(['\\', '/']);
            if trimmed.len() == 2 && trimmed.ends_with(':') {
                format!("{}\\", trimmed.to_ascii_lowercase())
            } else {
                trimmed.to_ascii_lowercase()
            }
        } else {
            raw.into_owned()
        };
        if !key.is_empty() && seen.insert(key) {
            search_dirs.push(dir);
        }
    };

    // Search cached login-shell PATH directories ahead of inherited PATH (consistent with `merge_paths`).
    for dir in cached_login_dirs {
        push_unique(dir);
    }

    if let Some(paths) = env_lookup("PATH").filter(|p| !p.is_empty()) {
        if is_windows {
            for dir in split_windows_path_entries(&paths, env_lookup) {
                push_unique(dir);
            }
        } else {
            for dir in env::split_paths(&paths) {
                push_unique(dir);
            }
        }
    }

    if is_windows {
        for dir in fresh_registry_dirs {
            push_unique(dir);
        }

        let user_profile = env_lookup("USERPROFILE")
            .filter(|v| !v.trim().is_empty())
            .or_else(|| env_lookup("HOME").filter(|v| !v.trim().is_empty()));
        let appdata = env_lookup("APPDATA").filter(|v| !v.trim().is_empty());
        let local_appdata = env_lookup("LOCALAPPDATA").filter(|v| !v.trim().is_empty());

        if let Some(ref home) = user_profile {
            push_unique(join_windows_subpath(home, &[".local", "bin"]));
            push_unique(join_windows_subpath(home, &[".npm-global", "bin"]));
            push_unique(join_windows_subpath(home, &[".cargo", "bin"]));
            push_unique(join_windows_subpath(home, &["scoop", "shims"]));
            push_unique(join_windows_subpath(home, &[".volta", "bin"]));
            push_unique(join_windows_subpath(home, &[".bun", "bin"]));
            push_unique(join_windows_subpath(home, &[".deno", "bin"]));
            push_unique(join_windows_subpath(home, &["go", "bin"]));
            push_unique(join_windows_subpath(
                home,
                &[".local", "share", "mise", "shims"],
            ));
        }

        if let Some(ref dir) = appdata {
            push_unique(join_windows_subpath(dir, &["npm"]));
            push_unique(join_windows_subpath(dir, &["fnm", "aliases", "default"]));
        } else if let Some(ref home) = user_profile {
            push_unique(join_windows_subpath(home, &["AppData", "Roaming", "npm"]));
            push_unique(join_windows_subpath(
                home,
                &["AppData", "Roaming", "fnm", "aliases", "default"],
            ));
        }
        if let Some(nvm_symlink) = env_lookup("NVM_SYMLINK").filter(|v| !v.trim().is_empty()) {
            push_unique(PathBuf::from(nvm_symlink.trim()));
        }

        if let Some(ref dir) = local_appdata {
            push_unique(join_windows_subpath(dir, &["pnpm"]));
            push_unique(join_windows_subpath(dir, &["Microsoft", "WinGet", "Links"]));
            let programs = join_windows_subpath(dir, &["Programs"]);
            push_unique(programs.clone());
            push_one_level_subdirs(&programs, &mut push_unique);
        } else if let Some(ref home) = user_profile {
            push_unique(join_windows_subpath(home, &["AppData", "Local", "pnpm"]));
            push_unique(join_windows_subpath(
                home,
                &["AppData", "Local", "Microsoft", "WinGet", "Links"],
            ));
            let programs = join_windows_subpath(home, &["AppData", "Local", "Programs"]);
            push_unique(programs.clone());
            push_one_level_subdirs(&programs, &mut push_unique);
        }

        if let Some(pnpm_home) = env_lookup("PNPM_HOME").filter(|v| !v.trim().is_empty()) {
            push_unique(PathBuf::from(pnpm_home.trim()));
        }
        if let Some(volta_home) = env_lookup("VOLTA_HOME").filter(|v| !v.trim().is_empty()) {
            push_unique(join_windows_subpath(volta_home.trim(), &["bin"]));
        }
        if let Some(scoop) = env_lookup("SCOOP").filter(|v| !v.trim().is_empty()) {
            push_unique(join_windows_subpath(scoop.trim(), &["shims"]));
        }
        if let Some(choco) = env_lookup("ChocolateyInstall")
            .or_else(|| env_lookup("CHOCOLATEYINSTALL"))
            .filter(|v| !v.trim().is_empty())
        {
            push_unique(join_windows_subpath(choco.trim(), &["bin"]));
        }

        let program_files = env_lookup("ProgramFiles")
            .or_else(|| env_lookup("PROGRAMFILES"))
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| r"C:\Program Files".to_string());
        push_unique(join_windows_subpath(program_files.trim(), &["nodejs"]));

        let program_data = env_lookup("ProgramData")
            .or_else(|| env_lookup("PROGRAMDATA"))
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| r"C:\ProgramData".to_string());
        push_unique(join_windows_subpath(
            program_data.trim(),
            &["chocolatey", "bin"],
        ));
    } else {
        if let Some(home) = env_lookup("HOME")
            .filter(|h| !h.is_empty())
            .or_else(|| env_lookup("USERPROFILE").filter(|h| !h.is_empty()))
            .map(PathBuf::from)
        {
            for extra in [
                home.join(".local/bin"),
                home.join(".npm-global/bin"),
                home.join(".cargo/bin"),
                home.join(".volta/bin"),
                home.join(".bun/bin"),
                home.join(".local/share/pnpm"),
                home.join(".pnpm"),
                home.join(".fnm/aliases/default/bin"),
                home.join(".local/share/fnm/aliases/default/bin"),
                home.join(".fnm/current/bin"),
                home.join(".asdf/shims"),
                home.join(".mise/shims"),
                home.join(".local/share/mise/shims"),
                home.join(".pyenv/shims"),
                home.join(".opencode/bin"),
                home.join(".claude/local"),
                home.join(".hermes/bin"),
                home.join(".yarn/bin"),
                home.join(".deno/bin"),
                home.join(".nix-profile/bin"),
                home.join("go/bin"),
            ] {
                push_unique(extra);
            }
            if let Some(nvm_bin) = resolve_nvm_default_bin_dir(&home) {
                push_unique(nvm_bin);
            }
        }
        if let Some(xdg_bin) = env_lookup("XDG_BIN_HOME").filter(|v| !v.trim().is_empty()) {
            push_unique(PathBuf::from(xdg_bin.trim()));
        }
        if let Some(pnpm_home) = env_lookup("PNPM_HOME").filter(|v| !v.trim().is_empty()) {
            push_unique(PathBuf::from(pnpm_home.trim()));
        }
        if let Some(gopath) = env_lookup("GOPATH").filter(|v| !v.trim().is_empty()) {
            push_unique(PathBuf::from(gopath.trim()).join("bin"));
        }
        for extra in [
            PathBuf::from("/opt/homebrew/bin"),
            PathBuf::from("/usr/local/bin"),
            PathBuf::from("/home/linuxbrew/.linuxbrew/bin"),
        ] {
            push_unique(extra);
        }
    }

    // Orbit-managed user tools (`~/.local/share/orbit/tools/bin` / `%LOCALAPPDATA%\Orbit\tools\bin`
    // or `<orbit_home>/tools/bin`) are always searchable so one-click installed CLIs work
    // immediately without mutating shell RC files, while preserving precedence for user PATH.
    for managed_dir in crate::harness_install::managed_tools_search_dirs_with(env_lookup, None) {
        push_unique(managed_dir);
    }

    search_dirs
}

fn resolve_nvm_default_bin_dir(home: &Path) -> Option<PathBuf> {
    let versions_dir = home.join(".nvm/versions/node");
    if !versions_dir.is_dir() {
        return None;
    }
    let default_alias = std::fs::read_to_string(home.join(".nvm/alias/default"))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());

    let mut installed: Vec<(String, PathBuf)> = std::fs::read_dir(&versions_dir)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().to_str()?.to_string();
            let bin = entry.path().join("bin");
            bin.is_dir().then_some((name, bin))
        })
        .collect();
    if installed.is_empty() {
        return None;
    }

    if let Some(alias) = default_alias {
        let prefix = if alias.starts_with('v') {
            alias
        } else {
            format!("v{alias}")
        };
        if let Some((_, bin)) = installed.iter().find(|(n, _)| n == &prefix) {
            return Some(bin.clone());
        }
        let matching: Vec<_> = installed
            .iter()
            .filter(|(n, _)| n.starts_with(&prefix))
            .cloned()
            .collect();
        if !matching.is_empty() {
            installed = matching;
        }
    }

    // Pick newest numeric SemVer version (`v22.14.0` > `v20.19.0` > `v18.20.0`).
    installed.sort_by_key(|(a, _)| parse_node_semver_tuple(a));
    installed.pop().map(|(_, bin)| bin)
}

fn parse_node_semver_tuple(raw: &str) -> (u32, u32, u32) {
    let mut parts = raw.trim().trim_start_matches('v').split('.');
    let major = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
    let minor = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
    let patch = parts
        .next()
        .and_then(|p| p.split('-').next())
        .and_then(|p| p.parse().ok())
        .unwrap_or(0);
    (major, minor, patch)
}

fn default_executable_search_dirs() -> Vec<PathBuf> {
    let env_lookup = |key: &str| {
        #[cfg(windows)]
        {
            env::var(key).ok().or_else(|| {
                env::vars()
                    .find(|(k, _)| k.eq_ignore_ascii_case(key))
                    .map(|(_, v)| v)
            })
        }
        #[cfg(not(windows))]
        {
            env::var(key).ok()
        }
    };
    collect_executable_search_dirs_for_os(
        cfg!(windows),
        &env_lookup,
        shell_snapshot::cached_login_shell_path_dirs(),
        windows_fresh_registry_path_dirs(),
    )
}

/// Build ordered executable candidate filenames for Windows (`PATHEXT` / `.exe`, `.cmd`, `.bat`, `.com`).
pub fn windows_executable_candidates(
    dir: &Path,
    binary_name: &str,
    pathext: Option<&str>,
) -> Vec<PathBuf> {
    let trimmed = binary_name.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let exts: Vec<String> = pathext
        .unwrap_or(".EXE;.CMD;.BAT;.COM")
        .split(';')
        .map(str::trim)
        .filter(|e| !e.is_empty())
        .map(|e| {
            let lower = e.to_ascii_lowercase();
            if lower.starts_with('.') {
                lower
            } else {
                format!(".{lower}")
            }
        })
        .collect();
    let lower_name = trimmed.to_ascii_lowercase();
    if exts.iter().any(|ext| lower_name.ends_with(ext)) {
        return vec![dir.join(trimmed)];
    }
    let mut out = Vec::with_capacity(exts.len() + 1);
    for ext in &exts {
        out.push(dir.join(format!("{trimmed}{ext}")));
    }
    out.push(dir.join(trimmed));
    out
}

/// Returns `true` when `path` has a Windows-launchable executable extension (`.exe`, `.com`,
/// `.cmd`, `.bat`, or `.ps1`), respecting `PATHEXT` when supplied. Extensionless POSIX npm shims
/// and non-executable files (`.txt`, `.js`, `.sh`, `.dll`, etc.) are strictly rejected.
pub fn is_windows_executable_path(path: &Path, pathext: Option<&str>) -> bool {
    let Some(ext_raw) = path.extension().and_then(|e| e.to_str()) else {
        return false;
    };
    let ext = format!(".{}", ext_raw.to_ascii_lowercase());
    if !WINDOWS_LAUNCHABLE_EXTS.contains(&ext.as_str()) {
        return false;
    }
    // `.ps1` is supported via Orbit's `PowerShellScript` launch abstraction even when default
    // Windows `PATHEXT` omits `.PS1`.
    if ext == ".ps1" {
        return true;
    }
    let Some(raw_pathext) = pathext.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    let allowed_from_env: Vec<String> = raw_pathext
        .split(';')
        .map(str::trim)
        .filter(|e| !e.is_empty())
        .map(|e| {
            let lower = e.to_ascii_lowercase();
            if lower.starts_with('.') {
                lower
            } else {
                format!(".{lower}")
            }
        })
        .filter(|e| WINDOWS_LAUNCHABLE_EXTS.contains(&e.as_str()))
        .collect();
    if allowed_from_env.is_empty() {
        return true;
    }
    allowed_from_env.iter().any(|e| e == &ext)
}

fn find_windows_executable_in_dirs(
    binary_name: &str,
    search_dirs: &[PathBuf],
    pathext: Option<&str>,
) -> Option<PathBuf> {
    let lower_name = binary_name.trim().to_ascii_lowercase();
    let has_launchable_ext = WINDOWS_LAUNCHABLE_EXTS
        .iter()
        .any(|ext| lower_name.ends_with(ext));
    for dir in search_dirs {
        for candidate in windows_executable_candidates(dir, binary_name, pathext) {
            if candidate.is_file() && is_windows_executable_path(&candidate, pathext) {
                return Some(candidate);
            }
        }
        if !has_launchable_ext {
            let ps1_candidate = dir.join(format!("{}.ps1", binary_name.trim()));
            if ps1_candidate.is_file() && is_windows_executable_path(&ps1_candidate, pathext) {
                return Some(ps1_candidate);
            }
        }
    }
    None
}

pub(crate) fn find_executable_in_dirs(
    binary_name: &str,
    search_dirs: &[PathBuf],
) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        let pathext = env::var("PATHEXT").ok();
        find_windows_executable_in_dirs(binary_name, search_dirs, pathext.as_deref())
    }
    #[cfg(not(windows))]
    {
        for dir in search_dirs {
            let candidate = dir.join(binary_name);
            if is_executable_file(&candidate) {
                return Some(candidate);
            }
        }
        None
    }
}

pub fn find_executable(binary_name: &str) -> Option<PathBuf> {
    let search_dirs = default_executable_search_dirs();
    find_executable_in_dirs(binary_name, &search_dirs)
}

pub(crate) fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    #[cfg(unix)]
    {
        if !meta.is_file() {
            return false;
        }
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(windows)]
    {
        if !meta.is_file() {
            return false;
        }
        let pathext = env::var("PATHEXT").ok();
        is_windows_executable_path(path, pathext.as_deref())
    }
    #[cfg(not(any(unix, windows)))]
    {
        meta.is_file()
    }
}

/// Split a Windows batch line into command segments on `&`, `&&`, `||` outside double quotes.
fn split_batch_command_segments(line: &str) -> Vec<&str> {
    let mut segments = Vec::new();
    let mut in_quotes = false;
    let mut start = 0usize;
    let bytes = line.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        match bytes[i] {
            b'"' => {
                in_quotes = !in_quotes;
                i += 1;
            }
            b'&' if !in_quotes => {
                segments.push(line[start..i].trim());
                i += 1;
                if i < bytes.len() && bytes[i] == b'&' {
                    i += 1;
                }
                start = i;
            }
            b'|' if !in_quotes && i + 1 < bytes.len() && bytes[i + 1] == b'|' => {
                segments.push(line[start..i].trim());
                i += 2;
                start = i;
            }
            _ => i += 1,
        }
    }
    segments.push(line[start..].trim());
    segments
}

/// Tokenize a single Windows batch command segment, respecting double-quoted spans.
fn tokenize_batch_command(segment: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut had_token = false;

    for ch in segment.chars() {
        match ch {
            '"' => {
                in_quotes = !in_quotes;
                had_token = true;
            }
            c if c.is_whitespace() && !in_quotes => {
                if had_token {
                    tokens.push(std::mem::take(&mut cur));
                    had_token = false;
                }
            }
            c => {
                cur.push(c);
                had_token = true;
            }
        }
    }
    if had_token {
        tokens.push(cur);
    }
    tokens
}

fn batch_has_custom_set_directive(content: &str) -> bool {
    for raw_line in content.lines() {
        let trimmed = raw_line.trim().trim_start_matches('@').trim();
        if trimmed.is_empty()
            || trimmed.starts_with("::")
            || trimmed.starts_with(':')
            || (trimmed.len() >= 3
                && trimmed
                    .get(..3)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("rem"))
                && trimmed
                    .get(3..)
                    .is_some_and(|s| s.starts_with(char::is_whitespace)))
        {
            continue;
        }
        for seg in split_batch_command_segments(trimmed) {
            let clean = seg
                .trim_start_matches(|c: char| c.is_whitespace() || c == '@' || c == '(')
                .trim();
            if clean.len() < 4
                || !clean
                    .get(..3)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("set"))
            {
                continue;
            }
            let Some(after_set) = clean.get(3..) else {
                continue;
            };
            if !after_set.starts_with(char::is_whitespace) {
                continue;
            }
            let rest = after_set.trim_start();
            // Reject `/a` or `/p` dynamic/prompted set statements in custom wrappers.
            if rest.starts_with('/') {
                return true;
            }
            let assignment = rest.trim_start_matches('"');
            let Some((var_name, _)) = assignment.split_once('=') else {
                continue;
            };
            let var_lower = var_name.trim().to_ascii_lowercase();
            if !matches!(var_lower.as_str(), "dp0" | "_prog" | "pathext") {
                return true;
            }
        }
    }
    false
}

fn expand_batch_dp0_path(script_dir: &Path, raw: &str) -> Option<PathBuf> {
    let trimmed = raw.trim().trim_matches('"');
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    let rel_after_dp0 = if lower.starts_with("%dp0%") || lower.starts_with("%~dp0") {
        trimmed.get(5..)
    } else {
        None
    };

    if let Some(rel) = rel_after_dp0 {
        if rel.contains('%') {
            return None;
        }
        let mut out = script_dir.to_path_buf();
        for part in rel.split(['\\', '/']) {
            match part {
                "" | "." => {}
                ".." => {
                    out.pop();
                }
                seg => out.push(seg),
            }
        }
        return Some(out);
    }

    if trimmed.contains('%') {
        return None;
    }
    let candidate = PathBuf::from(trimmed);
    if candidate.is_absolute() {
        Some(candidate)
    } else {
        let mut out = script_dir.to_path_buf();
        for part in trimmed.split(['\\', '/']) {
            match part {
                "" | "." => {}
                ".." => {
                    out.pop();
                }
                seg => out.push(seg),
            }
        }
        Some(out)
    }
}

fn is_batch_node_invoker(token: &str) -> bool {
    let lower = token.trim().trim_matches('"').to_ascii_lowercase();
    if matches!(lower.as_str(), "%_prog%" | "node" | "node.exe") {
        return true;
    }
    let file_part = lower.rsplit(['\\', '/']).next().unwrap_or(lower.as_str());
    matches!(file_part, "node" | "node.exe")
}

fn is_node_js_entrypoint_path(path: &Path) -> bool {
    path.extension()
        .and_then(|e| e.to_str())
        .is_some_and(|ext| matches!(ext.to_ascii_lowercase().as_str(), "js" | "mjs" | "cjs"))
}

fn is_batch_arg_passthrough(token: &str) -> bool {
    let t = token.trim();
    t == "%*"
        || (t.len() == 2 && t.starts_with('%') && t.as_bytes()[1].is_ascii_digit())
        || (t.len() == 3 && t.starts_with("%~") && t.as_bytes()[2].is_ascii_digit())
}

fn resolve_node_executable(
    invoker_token: &str,
    script_dir: &Path,
    search_dirs: &[PathBuf],
) -> Option<PathBuf> {
    let trimmed = invoker_token.trim().trim_matches('"');
    if (trimmed.contains('\\') || trimmed.contains('/'))
        && let Some(explicit) = expand_batch_dp0_path(script_dir, trimmed)
        && explicit.is_file()
    {
        return Some(explicit);
    }
    for sibling_name in ["node.exe", "node"] {
        let sibling = script_dir.join(sibling_name);
        if sibling.is_file() {
            return Some(sibling);
        }
    }
    for dir in search_dirs {
        for name in ["node.exe", "node"] {
            let candidate = dir.join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    #[cfg(windows)]
    {
        if let Some(pf) = env::var_os("ProgramFiles").or_else(|| env::var_os("PROGRAMFILES")) {
            let candidate = PathBuf::from(pf).join("nodejs").join("node.exe");
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn find_powershell_executable(search_dirs: &[PathBuf]) -> PathBuf {
    for dir in search_dirs {
        for name in ["pwsh.exe", "pwsh"] {
            let cand = dir.join(name);
            if cand.is_file() {
                return cand;
            }
        }
    }
    #[cfg(windows)]
    {
        if let Some(pf) = env::var_os("ProgramFiles").or_else(|| env::var_os("PROGRAMFILES")) {
            let pwsh7 = PathBuf::from(pf)
                .join("PowerShell")
                .join("7")
                .join("pwsh.exe");
            if pwsh7.is_file() {
                return pwsh7;
            }
        }
    }
    for dir in search_dirs {
        let cand = dir.join("powershell.exe");
        if cand.is_file() {
            return cand;
        }
    }
    #[cfg(windows)]
    {
        if let Some(sr) = env::var_os("SystemRoot").or_else(|| env::var_os("SYSTEMROOT")) {
            let ps = PathBuf::from(sr)
                .join("System32")
                .join("WindowsPowerShell")
                .join("v1.0")
                .join("powershell.exe");
            if ps.is_file() {
                return ps;
            }
        }
        PathBuf::from("powershell.exe")
    }
    #[cfg(not(windows))]
    {
        PathBuf::from("pwsh")
    }
}

/// Inspect the contents of a Windows `.cmd`/`.bat` npm/pnpm/yarn/volta shim and extract a direct
/// `node.exe` + JS entry-point launch spec when safe (no custom `SET` environment mutations and
/// verified existing JS entry script).
pub(crate) fn parse_windows_batch_node_entrypoint(
    batch_path: &Path,
    content: &str,
    search_dirs: &[PathBuf],
) -> Option<ResolvedExecutable> {
    let clean_content = content.strip_prefix('\u{feff}').unwrap_or(content);
    if batch_has_custom_set_directive(clean_content) {
        return None;
    }
    let script_dir = batch_path.parent()?;

    for raw_line in clean_content.lines() {
        let trimmed = raw_line.trim().trim_start_matches('@').trim();
        if trimmed.is_empty()
            || trimmed.starts_with("::")
            || trimmed.starts_with(':')
            || (trimmed.len() >= 3
                && trimmed
                    .get(..3)
                    .is_some_and(|prefix| prefix.eq_ignore_ascii_case("rem"))
                && trimmed
                    .get(3..)
                    .is_some_and(|s| s.starts_with(char::is_whitespace)))
        {
            continue;
        }
        for seg in split_batch_command_segments(trimmed) {
            let clean_seg = seg
                .trim_start_matches(|c: char| c.is_whitespace() || c == '@' || c == '(')
                .trim_end_matches(|c: char| c.is_whitespace() || c == ')');
            if clean_seg.is_empty() {
                continue;
            }
            let tokens = tokenize_batch_command(clean_seg);
            if tokens.len() < 2 || !is_batch_node_invoker(&tokens[0]) {
                continue;
            }
            let mut idx = 1usize;
            let mut node_flags: Vec<String> = Vec::new();
            while idx < tokens.len() && tokens[idx].starts_with('-') {
                let flag = &tokens[idx];
                if flag.contains(['%', '>', '<', '|']) {
                    break;
                }
                node_flags.push(flag.clone());
                idx += 1;
            }
            if idx >= tokens.len() {
                continue;
            }
            let Some(entry_script) = expand_batch_dp0_path(script_dir, &tokens[idx]) else {
                continue;
            };
            if !is_node_js_entrypoint_path(&entry_script) || !entry_script.is_file() {
                continue;
            }
            idx += 1;

            let mut post_args: Vec<String> = Vec::new();
            let mut unsafe_tail = false;
            while idx < tokens.len() {
                let tok = &tokens[idx];
                if is_batch_arg_passthrough(tok) {
                    idx += 1;
                    continue;
                }
                if tok.contains(['%', '>', '<', '|']) {
                    unsafe_tail = true;
                    break;
                }
                post_args.push(tok.clone());
                idx += 1;
            }
            if unsafe_tail {
                continue;
            }

            let node_program = resolve_node_executable(&tokens[0], script_dir, search_dirs)?;
            let mut fixed_args = node_flags;
            fixed_args.push(entry_script.to_string_lossy().into_owned());
            fixed_args.extend(post_args);
            return Some(ResolvedExecutable {
                program: node_program,
                fixed_args,
                kind: LaunchKind::NodeEntryPoint,
            });
        }
    }
    None
}

/// Inspect a concrete executable path and classify/unwrap Windows `.cmd`/`.bat` Node shims and
/// `.ps1` PowerShell scripts into a typed [`ResolvedExecutable`] using `search_dirs`.
pub fn resolve_executable_for_launch_with_search_dirs(
    path: &Path,
    search_dirs: &[PathBuf],
) -> ResolvedExecutable {
    let ext_lower = path
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase);
    match ext_lower.as_deref() {
        Some("cmd" | "bat") => {
            if let Ok(file) = std::fs::File::open(path) {
                use std::io::Read;
                let mut buf = Vec::new();
                if file
                    .take(MAX_BATCH_INSPECT_BYTES)
                    .read_to_end(&mut buf)
                    .is_ok()
                    && let Ok(text) = std::str::from_utf8(&buf)
                    && let Some(node_launch) =
                        parse_windows_batch_node_entrypoint(path, text, search_dirs)
                {
                    return node_launch;
                }
            }
            ResolvedExecutable {
                program: path.to_path_buf(),
                fixed_args: Vec::new(),
                kind: LaunchKind::Batch,
            }
        }
        Some("ps1") => {
            let ps_exe = find_powershell_executable(search_dirs);
            ResolvedExecutable {
                program: ps_exe,
                fixed_args: vec![
                    "-NoProfile".to_string(),
                    "-ExecutionPolicy".to_string(),
                    "Bypass".to_string(),
                    "-File".to_string(),
                    path.to_string_lossy().into_owned(),
                ],
                kind: LaunchKind::PowerShellScript,
            }
        }
        _ => ResolvedExecutable::native(path.to_path_buf()),
    }
}

/// Inspect a concrete executable path and classify/unwrap Windows `.cmd`/`.bat` Node shims and
/// `.ps1` PowerShell scripts into a typed [`ResolvedExecutable`].
pub fn resolve_executable_for_launch(path: &Path) -> ResolvedExecutable {
    let search_dirs = default_executable_search_dirs();
    resolve_executable_for_launch_with_search_dirs(path, &search_dirs)
}

fn resolve_command_path_for_windows_in_dirs(
    command: &str,
    search_dirs: &[PathBuf],
    pathext: Option<&str>,
) -> Option<PathBuf> {
    let trimmed = command.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(rel) = trimmed
        .strip_prefix("~/")
        .or_else(|| trimmed.strip_prefix(r"~\"))
    {
        let home = env::var_os("USERPROFILE")
            .filter(|h| !h.is_empty())
            .or_else(|| env::var_os("HOME").filter(|h| !h.is_empty()))
            .map(PathBuf::from)?;
        let candidate = home.join(rel);
        if candidate.is_file() && is_windows_executable_path(&candidate, pathext) {
            return Some(candidate);
        }
        if let (Some(parent), Some(name)) = (
            candidate.parent(),
            candidate.file_name().and_then(|n| n.to_str()),
        ) {
            return find_windows_executable_in_dirs(name, &[parent.to_path_buf()], pathext);
        }
        return None;
    }
    if trimmed.contains('/') || trimmed.contains('\\') {
        let candidate = PathBuf::from(trimmed);
        if candidate.is_file() && is_windows_executable_path(&candidate, pathext) {
            return Some(candidate);
        }
        if let (Some(parent), Some(name)) = (
            candidate.parent(),
            candidate.file_name().and_then(|n| n.to_str()),
        ) {
            return find_windows_executable_in_dirs(name, &[parent.to_path_buf()], pathext);
        }
        return None;
    }
    find_windows_executable_in_dirs(trimmed, search_dirs, pathext)
}

pub(crate) fn resolve_command_path_in_dirs(
    command: &str,
    search_dirs: &[PathBuf],
) -> Option<PathBuf> {
    #[cfg(windows)]
    {
        let pathext = env::var("PATHEXT").ok();
        resolve_command_path_for_windows_in_dirs(command, search_dirs, pathext.as_deref())
    }
    #[cfg(not(windows))]
    {
        let trimmed = command.trim();
        if trimmed.is_empty() {
            return None;
        }
        if let Some(rel) = trimmed
            .strip_prefix("~/")
            .or_else(|| trimmed.strip_prefix(r"~\"))
        {
            let home = env::var_os("HOME")
                .filter(|h| !h.is_empty())
                .or_else(|| env::var_os("USERPROFILE").filter(|h| !h.is_empty()))
                .map(PathBuf::from)?;
            let candidate = home.join(rel);
            return is_executable_file(&candidate).then_some(candidate);
        }
        if trimmed.contains('/') || trimmed.contains('\\') {
            let candidate = PathBuf::from(trimmed);
            return is_executable_file(&candidate).then_some(candidate);
        }
        find_executable_in_dirs(trimmed, search_dirs)
    }
}

/// Resolve a bare command name or explicit path using Windows `PATHEXT` rules + Node/PowerShell
/// unwrapping against explicit `search_dirs` (cross-platform testable).
pub fn resolve_provider_executable_for_windows_in_dirs(
    command: &str,
    search_dirs: &[PathBuf],
    pathext: Option<&str>,
) -> Option<ResolvedExecutable> {
    let resolved_path = resolve_command_path_for_windows_in_dirs(command, search_dirs, pathext)?;
    Some(resolve_executable_for_launch_with_search_dirs(
        &resolved_path,
        search_dirs,
    ))
}

/// Resolve a bare command name or explicit path against `search_dirs` into a typed
/// [`ResolvedExecutable`].
pub fn resolve_provider_executable_in_dirs(
    command: &str,
    search_dirs: &[PathBuf],
) -> Option<ResolvedExecutable> {
    let resolved_path = resolve_command_path_in_dirs(command, search_dirs)?;
    Some(resolve_executable_for_launch_with_search_dirs(
        &resolved_path,
        search_dirs,
    ))
}

/// Resolve a bare command name or explicit path (including `~/` / `~\`, Windows `PATHEXT`,
/// npm `.cmd` Node entry-point unwrapping, and `.ps1` PowerShell wrapping) into a typed
/// [`ResolvedExecutable`].
pub fn resolve_provider_executable(command: &str) -> Option<ResolvedExecutable> {
    let search_dirs = default_executable_search_dirs();
    resolve_provider_executable_in_dirs(command, &search_dirs)
}

/// Unified session launcher dispatching to the appropriate native Rust protocol driver.
pub async fn spawn_provider_session(
    cfg: SessionLaunchConfig,
) -> Result<ProviderSessionHandle, String> {
    match cfg.provider {
        ProviderKind::Antigravity => antigravity::spawn_antigravity_session(cfg).await,
        ProviderKind::Codex => codex::spawn_codex_session(cfg).await,
        ProviderKind::ClaudeCode => claude::spawn_claude_session(cfg).await,
        ProviderKind::Pi => pi::spawn_pi_session(cfg).await,
        ProviderKind::OpenCode
        | ProviderKind::GeminiCli
        | ProviderKind::CursorAgent
        | ProviderKind::Copilot
        | ProviderKind::Goose
        | ProviderKind::Kimi
        | ProviderKind::Cline
        | ProviderKind::MistralVibe
        | ProviderKind::Augment
        | ProviderKind::Dsh => acp_providers::spawn_acp_provider_session(cfg).await,
        ProviderKind::Acp => acp_generic::spawn_acp_session(cfg).await,
    }
}

/// Fetch real-time quota/usage windows across installed providers that expose usage APIs,
/// optionally skipping Antigravity CLI probing (e.g. to shield active Antigravity sessions
/// from background OAuth token refresh contention).
pub async fn probe_provider_quotas_with_options(
    skip_antigravity: bool,
) -> Vec<ProviderQuotaSnapshot> {
    let installed = tokio::task::spawn_blocking(discover_installed_providers)
        .await
        .unwrap_or_default();
    let mut agy_path = None;
    let mut has_codex = false;
    let mut has_claude = false;

    for p in installed {
        match p.kind {
            ProviderKind::Antigravity if !skip_antigravity => agy_path = Some(p.executable_path),
            ProviderKind::Codex => has_codex = true,
            ProviderKind::ClaudeCode => has_claude = true,
            _ => {}
        }
    }

    let agy_fut = async move {
        if let Some(p) = agy_path {
            Some(antigravity::probe_antigravity_quota(&p).await)
        } else {
            None
        }
    };
    let codex_fut = async move {
        if has_codex {
            Some(codex::probe_codex_quota().await)
        } else {
            None
        }
    };
    let claude_fut = async move {
        if has_claude {
            Some(claude::probe_claude_quota().await)
        } else {
            None
        }
    };

    let (a, b, c) = tokio::join!(agy_fut, codex_fut, claude_fut);
    [a, b, c].into_iter().flatten().collect()
}

/// Concurrently fetch real-time quota/usage windows across installed providers that expose usage APIs.
pub async fn probe_all_provider_quotas() -> Vec<ProviderQuotaSnapshot> {
    probe_provider_quotas_with_options(false).await
}

/// Instant non-subprocess model catalogs across all 14 native providers.
pub async fn fallback_all_provider_models() -> Vec<ProviderModelCatalog> {
    let codex = codex::fallback_codex_models().await;
    let claude = claude::fallback_claude_models();
    let agy = antigravity::fallback_antigravity_models();
    let mut out = vec![claude, codex, agy];
    for &kind in ProviderKind::native_all() {
        match kind {
            ProviderKind::ClaudeCode
            | ProviderKind::Codex
            | ProviderKind::Antigravity
            | ProviderKind::Acp => {}
            ProviderKind::Pi => out.push(pi::fallback_pi_models()),
            other => out.push(acp_providers::fallback_acp_provider_models(other)),
        }
    }
    out
}

/// Concurrently probe live available models & per-model thinking options across installed providers
/// (fast live probes for Claude Code, Codex, Antigravity, and Pi + instant or live ACP probes for
/// installed ACP providers when `probe_acp_providers` is true).
pub async fn probe_all_provider_models_with_options(
    probe_acp_providers: bool,
) -> Vec<ProviderModelCatalog> {
    probe_all_provider_models_with_overrides(probe_acp_providers, None).await
}

/// Same as [`probe_all_provider_models_with_options`], allowing the daemon to supply an active
/// isolated Antigravity account slot directory (`--gemini-dir <slot>/.gemini`) so live model
/// probing works even when the host's default `~/.gemini` is signed out.
pub async fn probe_all_provider_models_with_overrides(
    probe_acp_providers: bool,
    antigravity_slot_dir: Option<&Path>,
) -> Vec<ProviderModelCatalog> {
    let installed = tokio::task::spawn_blocking(discover_installed_providers)
        .await
        .unwrap_or_default();
    let mut agy_path = None;
    let mut codex_path = None;
    let mut claude_path = None;
    let mut pi_path = None;
    let mut dsh_path = None;
    let mut extra_installed: Vec<(ProviderKind, PathBuf)> = Vec::new();

    for p in installed {
        match p.kind {
            ProviderKind::Antigravity => agy_path = Some(p.executable_path),
            ProviderKind::Codex => codex_path = Some(p.executable_path),
            ProviderKind::ClaudeCode => claude_path = Some(p.executable_path),
            ProviderKind::Pi => pi_path = Some(p.executable_path),
            ProviderKind::Dsh => dsh_path = Some(p.executable_path),
            ProviderKind::Acp => {}
            other => extra_installed.push((other, p.executable_path)),
        }
    }

    let pi_fut = async {
        match pi_path.as_deref() {
            Some(path) => Some(pi::probe_pi_models(Some(path)).await),
            None => None,
        }
    };

    // DeepSeek Harness (`dsh`) defines its real local/remote models dynamically inside
    // `$DSH_HOME/profiles/acp/cordis.patch.yml`, so always live-probe it alongside
    // Claude/Codex/Antigravity/Pi (persisted in `model-catalog-cache.json`) instead of
    // caching a generic static fallback on daemon startup.
    let dsh_fut = async {
        match dsh_path.as_deref() {
            Some(path) => {
                Some(acp_providers::probe_acp_provider_models(ProviderKind::Dsh, path).await)
            }
            None => None,
        }
    };

    let acp_fut = async {
        if !probe_acp_providers || extra_installed.is_empty() {
            return extra_installed
                .iter()
                .map(|(kind, _)| acp_providers::fallback_acp_provider_models(*kind))
                .collect::<Vec<_>>();
        }
        let mut set = tokio::task::JoinSet::new();
        for (idx, (kind, exe)) in extra_installed.into_iter().enumerate() {
            set.spawn(async move {
                (
                    idx,
                    acp_providers::probe_acp_provider_models(kind, &exe).await,
                )
            });
        }
        let mut probed: Vec<(usize, ProviderModelCatalog)> = Vec::new();
        while let Some(joined) = set.join_next().await {
            if let Ok(item) = joined {
                probed.push(item);
            }
        }
        probed.sort_by_key(|(idx, _)| *idx);
        probed.into_iter().map(|(_, cat)| cat).collect()
    };

    let (claude_cat, codex_cat, agy_cat, pi_cat, dsh_cat, extra_cats) = tokio::join!(
        claude::probe_claude_models(claude_path.as_deref()),
        codex::probe_codex_models(codex_path.as_deref()),
        antigravity::probe_antigravity_models_in_dir(agy_path.as_deref(), antigravity_slot_dir),
        pi_fut,
        dsh_fut,
        acp_fut,
    );

    let mut catalogs = vec![claude_cat, codex_cat, agy_cat];
    if let Some(pi_catalog) = pi_cat {
        catalogs.push(pi_catalog);
    }
    if let Some(dsh_catalog) = dsh_cat {
        catalogs.push(dsh_catalog);
    }
    catalogs.extend(extra_cats);
    catalogs
}

/// Concurrently probe live available models & per-model thinking options across installed providers
/// (fast live probes for Claude Code, Codex, Antigravity, and Pi + instant catalogs for installed ACP providers).
pub async fn probe_all_provider_models() -> Vec<ProviderModelCatalog> {
    probe_all_provider_models_with_options(false).await
}

/// Alias for `probe_all_provider_models` returning model catalogs for installed providers.
pub async fn discover_all_provider_models() -> Vec<ProviderModelCatalog> {
    probe_all_provider_models().await
}

fn resolve_catalog_model_spec<'a>(
    catalog: &'a ProviderModelCatalog,
    provider: ProviderKind,
    trimmed_model: Option<&str>,
) -> Option<&'a ProviderModelSpec> {
    if let Some(m) = trimmed_model {
        if let Some(found) = catalog.models.iter().find(|s| s.id.eq_ignore_ascii_case(m)) {
            return Some(found);
        }
        // Strip Antigravity wire thinking-effort suffix (e.g. `gemini-4-carbon-high`), except fixed suffixes.
        if provider == ProviderKind::Antigravity && !m.eq_ignore_ascii_case("gpt-oss-120b-medium") {
            let lower = m.to_ascii_lowercase();
            for suffix in [
                "-off", "-low", "-medium", "-high", "-xhigh", "-max", "-ultra",
            ] {
                if let Some(base) = lower.strip_suffix(suffix)
                    && let Some(found) = catalog
                        .models
                        .iter()
                        .find(|s| s.id.eq_ignore_ascii_case(base))
                {
                    return Some(found);
                }
            }
        }
        // Resolve Claude short family aliases (`opus`, `sonnet`, `haiku`, `fable`) against catalog
        if provider == ProviderKind::ClaudeCode {
            let lower = m.to_ascii_lowercase();
            if matches!(lower.as_str(), "opus" | "sonnet" | "haiku" | "fable") {
                let needle = format!("-{lower}-");
                let tail = format!("-{lower}");
                if let Some(found) = catalog.models.iter().find(|s| {
                    let sid = s.id.to_ascii_lowercase();
                    sid.contains(&needle) || sid.ends_with(&tail)
                }) {
                    return Some(found);
                }
            }
        }
        None
    } else {
        // No explicit model: resolve catalog's configured or marked default
        if let Some(def_id) = catalog.configured_default_model.as_deref()
            && let Some(found) = catalog
                .models
                .iter()
                .find(|s| s.id.eq_ignore_ascii_case(def_id))
        {
            return Some(found);
        }
        catalog
            .models
            .iter()
            .find(|s| s.is_default)
            .or_else(|| catalog.models.first())
    }
}

/// Clamp `current_effort` when `(provider, model)` switches to a model with narrower or empty
/// `thinking_options`. Returns `None` when the existing effort can be preserved untouched, or
/// `Some(next_effort)` when SQLite / live driver config should update `effort` (including clearing
/// to `Some(None)` for effortless models such as `gemini-pro-orchestrator-neon`).
pub async fn clamp_provider_model_effort(
    provider: ProviderKind,
    model: Option<&str>,
    current_effort: Option<ReasoningEffort>,
    cached_catalogs: Option<&[ProviderModelCatalog]>,
) -> Option<Option<ReasoningEffort>> {
    let cur = current_effort?;
    let trimmed_model = model.map(str::trim).filter(|s| !s.is_empty());

    let fallback_storage;
    let catalog = if let Some(found) = cached_catalogs.and_then(|cats| {
        cats.iter()
            .find(|c| c.provider == provider && !c.models.is_empty())
    }) {
        found
    } else {
        fallback_storage = fallback_all_provider_models().await;
        fallback_storage
            .iter()
            .find(|c| c.provider == provider && !c.models.is_empty())?
    };

    let spec = resolve_catalog_model_spec(catalog, provider, trimmed_model)?;
    if spec.thinking_options.is_empty() {
        return Some(None);
    }
    if spec.thinking_options.iter().any(|opt| opt.effort == cur) {
        return None;
    }

    let next = spec
        .default_effort
        .filter(|d| spec.thinking_options.iter().any(|opt| opt.effort == *d))
        .or_else(|| {
            catalog
                .configured_default_effort
                .filter(|d| spec.thinking_options.iter().any(|opt| opt.effort == *d))
        })
        .or_else(|| spec.thinking_options.first().map(|opt| opt.effort));
    Some(next)
}

/// Determine whether `(provider, model)` supports Fast output mode, preferring live probed
/// `ProviderModelCatalog` capabilities when cached and falling back to provider heuristics.
pub fn provider_model_supports_fast_mode(
    provider: ProviderKind,
    model: Option<&str>,
    cached_catalogs: Option<&[ProviderModelCatalog]>,
) -> bool {
    let trimmed_model = model.map(str::trim).filter(|s| !s.is_empty());

    if let Some(catalog) = cached_catalogs.and_then(|cats| {
        cats.iter()
            .find(|c| c.provider == provider && !c.models.is_empty())
    }) && let Some(found) = resolve_catalog_model_spec(catalog, provider, trimmed_model)
    {
        return found.supports_fast_mode;
    }

    match provider {
        ProviderKind::ClaudeCode => match trimmed_model {
            Some(m) => claude::claude_model_supports_fast_mode(m),
            None => claude::fallback_claude_models()
                .models
                .iter()
                .find(|m| m.is_default)
                .map(|m| m.supports_fast_mode)
                .unwrap_or(true),
        },
        ProviderKind::Codex => match trimmed_model {
            Some(m) => codex::codex_model_supports_fast_mode(m, None),
            None => true,
        },
        ProviderKind::Antigravity => match trimmed_model {
            Some(m) => antigravity::antigravity_model_supports_fast_mode(m, None, false),
            None => antigravity::fallback_antigravity_models()
                .models
                .iter()
                .find(|m| m.is_default)
                .map(|m| m.supports_fast_mode)
                .unwrap_or(true),
        },
        _ => false,
    }
}

/// Project structured `ProviderModelCatalog` slices into legacy `ModelOption` maps for mobile FFI.
pub fn catalogs_to_model_map(
    catalogs: &[ProviderModelCatalog],
) -> HashMap<ProviderKind, Vec<ModelOption>> {
    let mut map = HashMap::new();
    for cat in catalogs {
        let items = cat
            .models
            .iter()
            .map(|m| ModelOption {
                id: m.id.clone(),
                label: m.label.clone(),
                description: if m.description.is_empty() {
                    None
                } else {
                    Some(m.description.clone())
                },
                is_default: m.is_default,
            })
            .collect();
        map.insert(cat.provider, items);
    }
    map
}

/// Strictly parsed ACP `session/request_permission` option IDs.
///
/// Enforces a strict boundary between one-shot `allow_once` and persistent
/// `allow_always` options so `"allow"` NEVER escalates to an `allow_always`
/// provider grant when `allow_once` is absent.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub(crate) struct AcpPermissionOptions {
    pub allow_once: Option<String>,
    pub allow_always: Option<String>,
    pub deny: Option<String>,
}

impl AcpPermissionOptions {
    pub(crate) fn parse(options: &[serde_json::Value]) -> Self {
        if options.is_empty() {
            return Self {
                allow_once: Some("allow_once".to_string()),
                allow_always: None,
                deny: Some("reject_once".to_string()),
            };
        }

        fn opt_id(o: &serde_json::Value) -> Option<String> {
            o.get("optionId")
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
        }
        fn opt_kind_norm(o: &serde_json::Value) -> Option<String> {
            o.get("kind")
                .and_then(serde_json::Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| s.to_ascii_lowercase().replace('-', "_"))
        }

        let is_known_allow_once_kind = |k: &str| {
            matches!(
                k,
                "allow_once" | "allowonce" | "allow" | "approve" | "approve_once" | "yes"
            )
        };
        let is_known_allow_always_kind = |k: &str| {
            matches!(
                k,
                "allow_always"
                    | "allowalways"
                    | "allow_session"
                    | "allow_forever"
                    | "approve_always"
                    | "always"
            )
        };
        let is_known_reject_once_kind = |k: &str| {
            matches!(
                k,
                "reject_once" | "rejectonce" | "reject" | "deny" | "deny_once" | "cancel" | "no"
            )
        };
        let is_known_reject_always_kind = |k: &str| {
            matches!(
                k,
                "reject_always" | "rejectalways" | "deny_always" | "never"
            )
        };

        let mut allow_once = options
            .iter()
            .find(|o| {
                opt_kind_norm(o)
                    .as_deref()
                    .is_some_and(is_known_allow_once_kind)
            })
            .and_then(opt_id);
        let mut allow_always = options
            .iter()
            .find(|o| {
                opt_kind_norm(o)
                    .as_deref()
                    .is_some_and(is_known_allow_always_kind)
            })
            .and_then(opt_id);
        let mut deny = options
            .iter()
            .find(|o| {
                opt_kind_norm(o)
                    .as_deref()
                    .is_some_and(is_known_reject_once_kind)
            })
            .and_then(opt_id)
            .or_else(|| {
                options
                    .iter()
                    .find(|o| {
                        opt_kind_norm(o)
                            .as_deref()
                            .is_some_and(is_known_reject_always_kind)
                    })
                    .and_then(opt_id)
            });

        // Substring fallback applies to legacy options that omit `kind` or use unrecognized
        // custom `kind` values, and NEVER lets `allow_once` match an option mentioning "always".
        for o in options {
            if let Some(ref k) = opt_kind_norm(o)
                && (is_known_allow_once_kind(k)
                    || is_known_allow_always_kind(k)
                    || is_known_reject_once_kind(k)
                    || is_known_reject_always_kind(k))
            {
                continue;
            }
            let Some(id) = opt_id(o) else {
                continue;
            };
            let id_lower = id.to_ascii_lowercase();
            let name_lower = o
                .get("name")
                .and_then(serde_json::Value::as_str)
                .map(str::to_ascii_lowercase)
                .unwrap_or_default();

            let is_deny = id_lower.contains("reject")
                || id_lower.contains("deny")
                || id_lower.contains("cancel")
                || name_lower.contains("reject")
                || name_lower.contains("deny")
                || name_lower.contains("cancel");
            if is_deny {
                if deny.is_none() {
                    deny = Some(id);
                }
                continue;
            }

            let is_allow = id_lower.contains("allow")
                || id_lower.contains("approve")
                || name_lower.contains("allow")
                || name_lower.contains("approve");
            if !is_allow {
                continue;
            }

            let is_always = id_lower.contains("always") || name_lower.contains("always");
            if is_always {
                if allow_always.is_none() {
                    allow_always = Some(id);
                }
            } else if allow_once.is_none() {
                allow_once = Some(id);
            }
        }

        Self {
            allow_once,
            allow_always,
            deny,
        }
    }

    pub(crate) fn allowed_decisions(
        &self,
        is_plan_approval: bool,
        allow_persistent_grant: bool,
    ) -> Vec<String> {
        let mut decisions = Vec::with_capacity(3);
        if self.allow_once.is_some() {
            decisions.push("allow".to_string());
        }
        if !is_plan_approval && allow_persistent_grant && self.allow_always.is_some() {
            decisions.push("allow_always".to_string());
        }
        decisions.push("deny".to_string());
        decisions
    }

    pub(crate) fn outcome_for_decision(&self, decision: &str) -> serde_json::Value {
        match decision {
            // Strict: `"allow"` NEVER falls back to `allow_always`.
            "allow" => match self.allow_once.as_deref() {
                Some(opt_id) => serde_json::json!({
                    "outcome": "selected",
                    "optionId": opt_id
                }),
                None => serde_json::json!({ "outcome": "cancelled" }),
            },
            "allow_always" => match self.allow_always.as_deref().or(self.allow_once.as_deref()) {
                Some(opt_id) => serde_json::json!({
                    "outcome": "selected",
                    "optionId": opt_id
                }),
                None => serde_json::json!({ "outcome": "cancelled" }),
            },
            _ => self.deny_outcome(),
        }
    }

    pub(crate) fn deny_outcome(&self) -> serde_json::Value {
        match self.deny.as_deref() {
            Some(opt_id) => serde_json::json!({
                "outcome": "selected",
                "optionId": opt_id
            }),
            None => serde_json::json!({ "outcome": "cancelled" }),
        }
    }

    pub(crate) fn question_option_id(&self) -> &str {
        self.allow_once.as_deref().unwrap_or("allow_once")
    }
}

/// Shared canonical mapping from Orbit's `SessionMode` to an ACP server's `modeId`.
///
/// When `available_modes` is non-empty and none of the candidates match, returns `None` so callers
/// keep Orbit's requested mode locally (e.g. `FullAccess` client-side auto-approval) without
/// sending an unsupported `modeId` that the ACP peer would reject.
pub(crate) fn resolve_acp_wire_mode_id(
    mode: &SessionMode,
    available_modes: &[String],
) -> Option<String> {
    if let SessionMode::Custom(raw) = mode {
        let trimmed = raw.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_string());
    }
    let candidates: &[&str] = match mode {
        // Auto (Guardian) maps to approval-gating mode so Orbit's daemon receives permission requests.
        SessionMode::Default | SessionMode::Auto => &["default", "ask", "standard", "normal"],
        SessionMode::Plan => &["plan", "architect", "readonly", "read-only"],
        SessionMode::AcceptEdits => &[
            "accept-edits",
            "accept_edits",
            "acceptEdits",
            "auto-edit",
            "auto_edit",
            "code",
            "edit",
        ],
        SessionMode::FullAccess => &[
            "bypassPermissions",
            "bypass-permissions",
            "bypass_permissions",
            "full-access",
            "full_access",
            "fullAccess",
            "danger-full-access",
            "yolo",
            "dontAsk",
            "dont-ask",
            "dont_ask",
            "allow-all",
            "allow_all",
            "unrestricted",
            "auto-approve",
            "auto_approve",
            "autonomous",
            "trust",
            "auto",
        ],
        SessionMode::Custom(_) => &[],
    };

    if !available_modes.is_empty() {
        for cand in candidates {
            if let Some(matched) = available_modes
                .iter()
                .find(|m| m.eq_ignore_ascii_case(cand))
            {
                return Some(matched.clone());
            }
        }
        return None;
    }

    candidates.first().map(|s| (*s).to_string())
}

/// Resolve an ACP wire `modeId` when transitioning from `current_mode` to `target_mode`.
///
/// First tries an exact match via [`resolve_acp_wire_mode_id`]. If the peer advertises no native
/// wire ID matching `target_mode` while leaving [`SessionMode::Plan`]:
/// - For [`SessionMode::FullAccess`], falls back to any advertised non-Plan execution mode
///   (`AcceptEdits`, `Default`, or another non-Plan mode) since Orbit intends to auto-approve.
/// - For [`SessionMode::AcceptEdits`], only falls back to a stricter [`SessionMode::Default`]
///   wire mode (never a wider/unknown mode).
/// - For [`SessionMode::Default`] / [`SessionMode::Auto`], NEVER falls back to `AcceptEdits` or an
///   unrecognized mode that might bypass Orbit approval prompts.
pub(crate) fn resolve_acp_transition_wire_mode_id(
    current_mode: &SessionMode,
    target_mode: &SessionMode,
    available_modes: &[String],
) -> Option<String> {
    if let Some(direct) = resolve_acp_wire_mode_id(target_mode, available_modes) {
        return Some(direct);
    }
    if matches!(current_mode, SessionMode::Plan) {
        match target_mode {
            SessionMode::FullAccess => {
                return resolve_acp_wire_mode_id(&SessionMode::AcceptEdits, available_modes)
                    .or_else(|| resolve_acp_wire_mode_id(&SessionMode::Default, available_modes))
                    .or_else(|| {
                        available_modes
                            .iter()
                            .find(|m| !matches!(parse_acp_wire_mode_id(m), SessionMode::Plan))
                            .cloned()
                    });
            }
            SessionMode::AcceptEdits => {
                return resolve_acp_wire_mode_id(&SessionMode::Default, available_modes);
            }
            _ => {}
        }
    }
    None
}

/// Shared canonical parser for ACP `current_mode_update` mode IDs across first-class and generic
/// ACP drivers.
pub(crate) fn parse_acp_wire_mode_id(mode_id: &str) -> SessionMode {
    match mode_id.trim().to_ascii_lowercase().as_str() {
        "default" | "ask" | "standard" | "normal" => SessionMode::Default,
        "plan" | "architect" | "readonly" | "read-only" => SessionMode::Plan,
        "accept-edits" | "accept_edits" | "acceptedits" | "auto-edit" | "auto_edit" | "code"
        | "edit" => SessionMode::AcceptEdits,
        "bypasspermissions" | "bypass-permissions" | "bypass_permissions" | "full-access"
        | "full_access" | "fullaccess" | "danger-full-access" | "yolo" | "dontask" | "dont-ask"
        | "dont_ask" | "allow-all" | "allow_all" | "unrestricted" | "auto-approve"
        | "auto_approve" | "autonomous" | "trust" => SessionMode::FullAccess,
        other => SessionMode::Custom(other.to_string()),
    }
}

/// Whether an unsolicited ACP `current_mode_update` notification should overwrite the driver's
/// local `SessionMode`.
///
/// Both `SessionMode::Auto` (Orbit Guardian) and `SessionMode::FullAccess` (Orbit auto-approve)
/// are client-enforced permission policies that many ACP peers cannot represent natively (echoing
/// `"default"`, `"build"`, `"agent"`, `"code"`, etc.); never let an echo silently downgrade them.
pub(crate) fn should_apply_acp_mode_update(current: &SessionMode) -> bool {
    !matches!(current, SessionMode::Auto | SessionMode::FullAccess)
}

/// Extract an explicit shell working directory from ACP `rawInput`, checking all known field names.
pub(crate) fn extract_acp_shell_cwd(raw_in: Option<&serde_json::Value>) -> Option<String> {
    raw_in
        .and_then(|i| {
            i.get("Cwd")
                .or_else(|| i.get("cwd"))
                .or_else(|| i.get("workingDirectory"))
                .or_else(|| i.get("working_dir"))
                .or_else(|| i.get("workdir"))
        })
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// Returns `true` when an ACP `session/request_permission` `toolCall` carries an
/// authoritative command, path, or tool identifier in structured fields rather than
/// falling back to a human-readable display `title`.
///
/// Title-only confirmations MUST stay individual: Orbit omits `"allow_always"` and
/// marks the detail with `"__orbit_title_only": true` so display prose can never be
/// auto-allowed or persisted as a cross-provider permission rule.
pub(crate) fn acp_tool_call_has_authoritative_identity(tool_call: &serde_json::Value) -> bool {
    let kind = tool_call
        .get("kind")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let raw_in = tool_call.get("rawInput");
    let non_empty_str = |v: Option<&serde_json::Value>| {
        v.and_then(serde_json::Value::as_str)
            .is_some_and(|s| !s.trim().is_empty())
    };

    if kind == "execute"
        || raw_in
            .and_then(|i| {
                i.get("CommandLine")
                    .or_else(|| i.get("command"))
                    .or_else(|| i.get("cmd"))
            })
            .is_some()
    {
        return non_empty_str(raw_in.and_then(|i| {
            i.get("CommandLine")
                .or_else(|| i.get("command"))
                .or_else(|| i.get("cmd"))
        }));
    }

    if matches!(kind, "edit" | "write" | "delete" | "move" | "read") {
        let has_input_path = non_empty_str(raw_in.and_then(|i| {
            i.get("path")
                .or_else(|| i.get("Path"))
                .or_else(|| i.get("file_path"))
                .or_else(|| i.get("TargetFile"))
                .or_else(|| i.get("AbsolutePath"))
        }));
        let has_location_path = non_empty_str(tool_call.pointer("/locations/0/path"));
        return has_input_path || has_location_path;
    }

    let has_non_empty_raw_input = match raw_in {
        Some(serde_json::Value::Object(map)) => !map.is_empty(),
        Some(serde_json::Value::Array(arr)) => !arr.is_empty(),
        Some(serde_json::Value::String(s)) => !s.trim().is_empty(),
        Some(serde_json::Value::Null) | None => false,
        Some(_) => true,
    };
    let title = tool_call
        .get("title")
        .and_then(serde_json::Value::as_str)
        .unwrap_or("");
    let title_is_identifier = !title.is_empty()
        && !title
            .chars()
            .any(|ch| ch.is_whitespace() || ch.is_control());
    title_is_identifier && (has_non_empty_raw_input || !kind.is_empty())
}

/// Build an explicit title-only `ToolCallDetail::Generic` marked with `"__orbit_title_only": true`
/// so permission evaluation keeps display-title prompts individual instead of matching shell/path rules.
pub(crate) fn acp_title_only_detail(
    title: &str,
    tool_call: &serde_json::Value,
) -> orbit_protocol::ToolCallDetail {
    let mut payload = serde_json::Map::new();
    payload.insert(
        "__orbit_title_only".to_string(),
        serde_json::Value::Bool(true),
    );
    payload.insert(
        "title".to_string(),
        serde_json::Value::String(title.to_string()),
    );
    if let Some(kind) = tool_call.get("kind").and_then(serde_json::Value::as_str)
        && !kind.trim().is_empty()
    {
        payload.insert(
            "kind".to_string(),
            serde_json::Value::String(kind.to_string()),
        );
    }
    if let Some(raw_in) = tool_call.get("rawInput")
        && !raw_in.is_null()
    {
        payload.insert("rawInput".to_string(), raw_in.clone());
    }
    orbit_protocol::ToolCallDetail::Generic {
        tool_name: title.to_string(),
        arguments_json: serde_json::Value::Object(payload).to_string(),
    }
}

#[cfg(test)]
mod discovery_tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn provider_override_and_vibe_fallback_discovery_cover_all_13_providers() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!(
            "orbit_prov_disc_{}",
            uuid::Uuid::new_v4()
                .simple()
                .to_string()
                .get(..8)
                .expect("ASCII UUID")
        ));
        std::fs::create_dir_all(&tmp).expect("mkdir tmp");

        for &kind in ProviderKind::native_all() {
            let fake_bin = tmp.join(format!("fake_{}", kind.slug()));
            std::fs::write(&fake_bin, "#!/bin/sh\nexit 0\n").expect("write bin");
            std::fs::set_permissions(&fake_bin, std::fs::Permissions::from_mode(0o755))
                .expect("chmod");
            set_provider_executable_override(kind, fake_bin.clone());
            assert!(is_provider_overridden(kind));
            assert_eq!(
                find_provider_executable(kind).as_deref(),
                Some(fake_bin.as_path())
            );
        }

        let discovered = discover_installed_providers();
        assert_eq!(discovered.len(), ProviderKind::native_all().len());
        for &kind in ProviderKind::native_all() {
            let found = discovered
                .iter()
                .find(|d| d.kind == kind)
                .expect("provider discovered");
            assert_eq!(found.protocol_transport, kind.protocol_transport());
        }

        // Clear overrides after test so sibling tests remain clean
        if let Some(lock) = PROVIDER_EXECUTABLE_OVERRIDES.get()
            && let Ok(mut guard) = lock.write()
        {
            guard.clear();
        }
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn path_discovery_env_override_and_mistral_vibe_fallback_work_for_all_13_providers() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!(
            "orbit_prov_path_{}",
            uuid::Uuid::new_v4()
                .simple()
                .to_string()
                .get(..8)
                .expect("ASCII UUID")
        ));
        let bin_dir = tmp.join("bin");
        let override_dir = tmp.join("override");
        std::fs::create_dir_all(&bin_dir).expect("mkdir bin");
        std::fs::create_dir_all(&override_dir).expect("mkdir override");

        let make_exec = |path: &Path| {
            std::fs::write(path, "#!/bin/sh\nexit 0\n").expect("write exec");
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod exec");
        };

        // Populate default binaries for all 13 providers except MistralVibe (give it fallback `vibe` first)
        for &kind in ProviderKind::native_all() {
            if kind == ProviderKind::MistralVibe {
                make_exec(&bin_dir.join("vibe"));
            } else {
                make_exec(&bin_dir.join(kind.default_binary()));
            }
        }

        let search = vec![bin_dir.clone()];

        // 1. Every provider is discovered from PATH, and MistralVibe falls back to `vibe`
        for &kind in ProviderKind::native_all() {
            let found = resolve_provider_executable_in(kind, None, &search)
                .expect("should discover provider binary");
            if kind == ProviderKind::MistralVibe {
                assert_eq!(found, bin_dir.join("vibe"));
            } else {
                assert_eq!(found, bin_dir.join(kind.default_binary()));
            }
        }

        // 2. When `vibe-acp` appears, MistralVibe prefers `vibe-acp` over `vibe`
        make_exec(&bin_dir.join("vibe-acp"));
        assert_eq!(
            resolve_provider_executable_in(ProviderKind::MistralVibe, None, &search),
            Some(bin_dir.join("vibe-acp"))
        );

        // 3. Env override path takes precedence over PATH for every single provider
        for &kind in ProviderKind::native_all() {
            let custom = override_dir.join(format!("custom_{}", kind.slug()));
            make_exec(&custom);
            let custom_str = custom.to_string_lossy().to_string();
            assert_eq!(
                resolve_provider_executable_in(kind, Some(&custom_str), &search),
                Some(custom)
            );
        }

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn fallback_all_provider_models_covers_all_native_providers() {
        let catalogs = fallback_all_provider_models().await;
        assert_eq!(catalogs.len(), ProviderKind::native_all().len());
        for &kind in ProviderKind::native_all() {
            let cat = catalogs
                .iter()
                .find(|c| c.provider == kind)
                .expect("catalog present");
            assert!(
                !cat.models.is_empty(),
                "empty fallback catalog for {kind:?}"
            );
        }
    }
}

#[cfg(test)]
mod capability_tests {
    use super::*;
    use orbit_protocol::ProviderModelSpec;

    #[test]
    fn provider_model_supports_fast_mode_uses_catalog_and_fallbacks() {
        let catalogs = vec![
            ProviderModelCatalog {
                provider: ProviderKind::ClaudeCode,
                models: vec![
                    ProviderModelSpec {
                        id: "claude-opus-4-6".into(),
                        label: "Opus 4.6".into(),
                        description: String::new(),
                        is_default: true,
                        default_effort: None,
                        thinking_options: Vec::new(),
                        supports_fast_mode: true,
                    },
                    ProviderModelSpec {
                        id: "claude-sonnet-4-6".into(),
                        label: "Sonnet 4.6".into(),
                        description: String::new(),
                        is_default: false,
                        default_effort: None,
                        thinking_options: Vec::new(),
                        supports_fast_mode: false,
                    },
                ],
                configured_default_model: Some("claude-opus-4-6".into()),
                configured_default_effort: None,
            },
            ProviderModelCatalog {
                provider: ProviderKind::Antigravity,
                models: vec![
                    ProviderModelSpec {
                        id: "gemini-4-carbon".into(),
                        label: "Gemini 4 Carbon".into(),
                        description: String::new(),
                        is_default: true,
                        default_effort: None,
                        thinking_options: Vec::new(),
                        supports_fast_mode: true,
                    },
                    ProviderModelSpec {
                        id: "gemini-3.8-flash".into(),
                        label: "Gemini 3.8 Flash".into(),
                        description: String::new(),
                        is_default: false,
                        default_effort: None,
                        thinking_options: Vec::new(),
                        supports_fast_mode: false,
                    },
                ],
                configured_default_model: None,
                configured_default_effort: None,
            },
        ];

        assert!(provider_model_supports_fast_mode(
            ProviderKind::ClaudeCode,
            Some("opus"),
            Some(&catalogs)
        ));
        assert!(!provider_model_supports_fast_mode(
            ProviderKind::ClaudeCode,
            Some("sonnet"),
            Some(&catalogs)
        ));
        assert!(provider_model_supports_fast_mode(
            ProviderKind::Antigravity,
            Some("gemini-4-carbon-high"),
            Some(&catalogs)
        ));
        assert!(!provider_model_supports_fast_mode(
            ProviderKind::Antigravity,
            Some("gemini-3.8-flash-medium"),
            Some(&catalogs)
        ));
        // Fallbacks when no cached catalog exists
        assert!(provider_model_supports_fast_mode(
            ProviderKind::Codex,
            Some("gpt-5.4"),
            None
        ));
        assert!(!provider_model_supports_fast_mode(
            ProviderKind::Codex,
            Some("gpt-oss-120b"),
            None
        ));
        assert!(!provider_model_supports_fast_mode(
            ProviderKind::ClaudeCode,
            Some("claude-haiku-4-5"),
            None
        ));
        // Non-core ACP/Pi providers default to false unless catalog specifies otherwise
        assert!(!provider_model_supports_fast_mode(
            ProviderKind::OpenCode,
            Some("openai/gpt-5"),
            None
        ));
        assert!(!provider_model_supports_fast_mode(
            ProviderKind::Pi,
            Some("default"),
            None
        ));
    }

    #[test]
    fn compact_unified_diff_compacts_full_file_context_to_3_lines_and_caps_utf8_safely() {
        // Build a synthetic full-file diff with 40 leading context lines, 1 edit, 40 middle
        // context lines, 1 edit, and 40 trailing context lines.
        let mut raw = String::from("--- a/demo.rs\n+++ b/demo.rs\n@@ -1,122 +1,122 @@\n");
        for i in 1..=40 {
            raw.push_str(&format!(" line_{i}\n"));
        }
        raw.push_str("-old_mid_1\n+new_mid_1\n");
        for i in 42..=81 {
            raw.push_str(&format!(" line_{i}\n"));
        }
        raw.push_str("-old_mid_2\n+new_mid_2\n");
        for i in 83..=122 {
            raw.push_str(&format!(" line_{i}\n"));
        }

        let compacted = compact_unified_diff(&raw, MAX_UNIFIED_DIFF_BYTES);
        assert!(compacted.contains("-old_mid_1\n+new_mid_1"));
        assert!(compacted.contains("-old_mid_2\n+new_mid_2"));
        // Leading/middle/trailing far-away context lines must be dropped to ±3 lines
        assert!(!compacted.contains(" line_1\n"));
        assert!(!compacted.contains(" line_37\n"));
        assert!(compacted.contains(" line_38\n"));
        assert!(compacted.contains(" line_44\n"));
        assert!(!compacted.contains(" line_45\n"));
        assert!(!compacted.contains(" line_78\n"));
        assert!(compacted.contains(" line_79\n"));
        assert!(compacted.contains(" line_85\n"));
        assert!(!compacted.contains(" line_86\n"));
        assert!(
            compacted.matches("@@ ").count() == 2,
            "expected two compacted hunks, got:\n{compacted}"
        );

        // Giant UTF-8 diff (> 24 KiB with multibyte CJK characters) must cap cleanly <= 24 KiB
        let mut giant = String::from("--- a/big.txt\n+++ b/big.txt\n@@ -1,1 +1,1000 @@\n");
        for i in 0..1000 {
            giant.push_str(&format!(
                "+第{i:04}行：这是一段用于测试截断边界的中文内容 payload\n"
            ));
        }
        assert!(giant.len() > MAX_UNIFIED_DIFF_BYTES);
        let capped = compact_unified_diff(&giant, MAX_UNIFIED_DIFF_BYTES);
        assert!(
            capped.len() <= MAX_UNIFIED_DIFF_BYTES,
            "capped len {} exceeded {}",
            capped.len(),
            MAX_UNIFIED_DIFF_BYTES
        );
        assert!(capped.ends_with("… [diff truncated at 24 KB — open Git Review for full diff]"));
    }

    #[test]
    fn compact_unified_diff_preserves_deleted_sql_comments_yaml_separators_and_plus_plus_lines() {
        let mut raw = String::from("--- a/query.sql\n+++ b/query.sql\n@@ -1,24 +1,24 @@\n");
        for i in 1..=10 {
            raw.push_str(&format!(" SELECT {i};\n"));
        }
        // Deleting `-- SQL comment` produces `--- SQL comment`, deleting `---` produces `----`,
        // adding `++ x` produces `+++ x` — all MUST stay inside the hunk and be treated as changes!
        raw.push_str("--- SQL comment deleted\n");
        raw.push_str("----\n");
        raw.push_str("+++ x\n");
        raw.push_str("+++ y\n");
        for i in 11..=22 {
            raw.push_str(&format!(" SELECT {i};\n"));
        }

        let compacted = compact_unified_diff(&raw, MAX_UNIFIED_DIFF_BYTES);
        assert!(compacted.contains("--- SQL comment deleted"));
        assert!(compacted.contains("----\n"));
        assert!(compacted.contains("+++ x\n"));
        assert!(compacted.contains("+++ y\n"));
        assert!(
            !compacted.contains(" SELECT 1;\n"),
            "far leading context must be compacted:\n{compacted}"
        );
        assert!(
            compacted.contains(" SELECT 8;\n") && compacted.contains(" SELECT 13;\n"),
            "±3 context lines around --/++ changes must be preserved:\n{compacted}"
        );
        assert!(
            !compacted.contains(" SELECT 14;\n"),
            "far trailing context must be compacted:\n{compacted}"
        );
        assert_eq!(
            compacted.matches("@@ ").count(),
            1,
            "deleted -- and added ++ lines must NOT split the hunk:\n{compacted}"
        );
    }

    #[test]
    fn windows_executable_candidates_append_pathext_extensions() {
        let dir = Path::new(r"C:\Users\dev\AppData\Roaming\npm");
        let cands = windows_executable_candidates(dir, "codex", Some(".EXE;.CMD;.BAT"));
        let names: Vec<String> = cands
            .iter()
            .filter_map(|p| p.file_name().map(|n| n.to_string_lossy().to_string()))
            .collect();
        assert_eq!(names, vec!["codex.exe", "codex.cmd", "codex.bat", "codex"]);

        let already_ext = windows_executable_candidates(dir, "claude.exe", Some(".EXE;.CMD"));
        assert_eq!(already_ext.len(), 1);
        assert_eq!(
            already_ext[0]
                .file_name()
                .map(|n| n.to_string_lossy().to_string()),
            Some("claude.exe".to_string())
        );
    }

    #[test]
    fn acp_permission_options_strictly_separates_allow_once_and_allow_always() {
        // Finding 10: When ACP only offers `allow_always` + `reject_once`, `"allow"` MUST NOT
        // be advertised and resolving `"allow"` MUST cancel rather than escalate to `allow_always`!
        let only_always = vec![
            serde_json::json!({ "optionId": "opt_always", "kind": "allow_always" }),
            serde_json::json!({ "optionId": "opt_deny", "kind": "reject_once" }),
        ];
        let parsed = AcpPermissionOptions::parse(&only_always);
        assert_eq!(parsed.allow_once, None);
        assert_eq!(parsed.allow_always.as_deref(), Some("opt_always"));
        assert_eq!(parsed.deny.as_deref(), Some("opt_deny"));
        assert_eq!(
            parsed.allowed_decisions(false, true),
            vec!["allow_always".to_string(), "deny".to_string()]
        );
        assert_eq!(
            parsed.outcome_for_decision("allow"),
            serde_json::json!({ "outcome": "cancelled" })
        );
        assert_eq!(
            parsed.outcome_for_decision("allow_always"),
            serde_json::json!({ "outcome": "selected", "optionId": "opt_always" })
        );
        assert_eq!(
            parsed.outcome_for_decision("deny"),
            serde_json::json!({ "outcome": "selected", "optionId": "opt_deny" })
        );

        // When only `allow_once` + `reject_always` are offered, `"allow_always"` is omitted
        let only_once = vec![
            serde_json::json!({ "optionId": "a1", "kind": "allow_once" }),
            serde_json::json!({ "optionId": "r_all", "kind": "reject_always" }),
        ];
        let parsed_once = AcpPermissionOptions::parse(&only_once);
        assert_eq!(
            parsed_once.allowed_decisions(false, true),
            vec!["allow".to_string(), "deny".to_string()]
        );
        assert_eq!(
            parsed_once.deny_outcome(),
            serde_json::json!({ "outcome": "selected", "optionId": "r_all" })
        );

        // Legacy options without `kind` still never map `allow_always` into `allow_once`
        let legacy = vec![
            serde_json::json!({ "optionId": "approve_always", "name": "Always Allow" }),
            serde_json::json!({ "optionId": "cancel_action" }),
        ];
        let parsed_legacy = AcpPermissionOptions::parse(&legacy);
        assert_eq!(parsed_legacy.allow_once, None);
        assert_eq!(
            parsed_legacy.allow_always.as_deref(),
            Some("approve_always")
        );
        assert_eq!(parsed_legacy.deny.as_deref(), Some("cancel_action"));

        // Non-authoritative / plan-approval prompts never advertise `allow_always`
        let full = vec![
            serde_json::json!({ "optionId": "once", "kind": "allow_once" }),
            serde_json::json!({ "optionId": "always", "kind": "allow_always" }),
            serde_json::json!({ "optionId": "deny", "kind": "reject_once" }),
        ];
        let parsed_full = AcpPermissionOptions::parse(&full);
        assert_eq!(
            parsed_full.allowed_decisions(false, true),
            vec![
                "allow".to_string(),
                "allow_always".to_string(),
                "deny".to_string()
            ]
        );
        assert_eq!(
            parsed_full.allowed_decisions(false, false),
            vec!["allow".to_string(), "deny".to_string()]
        );
        assert_eq!(
            parsed_full.allowed_decisions(true, true),
            vec!["allow".to_string(), "deny".to_string()]
        );
    }

    #[test]
    fn acp_authoritative_identity_rejects_title_only_prompts() {
        // Missing CommandLine/command on execute -> NOT authoritative
        assert!(!acp_tool_call_has_authoritative_identity(
            &serde_json::json!({
                "kind": "execute",
                "title": "cargo test",
                "rawInput": {}
            })
        ));
        // Concrete CommandLine -> authoritative
        assert!(acp_tool_call_has_authoritative_identity(
            &serde_json::json!({
                "kind": "execute",
                "title": "Run tests",
                "rawInput": { "CommandLine": "cargo test", "Cwd": "/repo" }
            })
        ));
        // Missing path on edit -> NOT authoritative
        assert!(!acp_tool_call_has_authoritative_identity(
            &serde_json::json!({
                "kind": "edit",
                "title": "src/lib.rs",
                "rawInput": {}
            })
        ));
        // Concrete path in locations -> authoritative
        assert!(acp_tool_call_has_authoritative_identity(
            &serde_json::json!({
                "kind": "edit",
                "title": "Edit file",
                "locations": [{ "path": "src/lib.rs" }]
            })
        ));
        // Prose confirmation title with no structured input -> NOT authoritative
        assert!(!acp_tool_call_has_authoritative_identity(
            &serde_json::json!({
                "title": "Confirm workspace migration"
            })
        ));
    }

    /// R29-01 / R29-03: Across ALL 6 production shim-backed providers (`Acp`, `OpenCode`, `Pi`,
    /// `ClaudeCode`, `Codex`, `Antigravity`), a persisted attribution journal covering `1..=513`
    /// with frame `401` mutated against the live shim ring `258..=513` MUST fail closed in strict
    /// lock-step AT frame `401` BEFORE emitting frame `401` or any subsequent boundary (`402..=513`),
    /// emitting structured `DriverEvent::ReattachFrameConflict` (with `conflict_seq == 401`,
    /// non-empty `shim_instance_id`, and both SHA-256 digests) + `[reattach_frame_gap_detected]`
    /// `Notice` + `Exited`.
    #[cfg(unix)]
    #[tokio::test]
    async fn r29_01_all_six_providers_lockstep_frame_401_conflict_blocks_before_402_513() {
        use std::sync::Arc;
        use std::sync::atomic::AtomicU64;
        use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
        use tokio::net::UnixListener;

        let dir = std::env::temp_dir().join(format!(
            "o_r29_6p_{}_{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).expect("mkdir");

        let providers = [
            ("acp_generic", ProviderKind::Acp),
            ("acp_providers", ProviderKind::OpenCode),
            ("pi", ProviderKind::Pi),
            ("claude", ProviderKind::ClaudeCode),
            ("codex", ProviderKind::Codex),
            ("antigravity", ProviderKind::Antigravity),
        ];

        for (slug, kind) in providers {
            let sock = dir.join(format!("{slug}.sock"));
            let journal_path = dir.join(format!("pending_attr_{slug}_1.jsonl"));
            let gen_id = format!("sgen_r29_{slug}");
            let inst_id = format!("shinst_r29_{slug}");

            let mut j_buf = serde_json::to_string(&driver::AttributionJournalLine::Header(
                driver::AttributionJournalHeader {
                    version: driver::ATTRIBUTION_JOURNAL_VERSION,
                    agent_id: format!("ag_r29_{slug}"),
                    shim_generation_id: gen_id.clone(),
                    shim_instance_id: Some(inst_id.clone()),
                    exit_ledger_path: None,
                },
            ))
            .expect("hdr");
            j_buf.push('\n');
            for seq in 1..=513u64 {
                let payload = if seq == 401 {
                    format!("{{\"r29_conflict\":\"DIFFBAD_{seq}\"}}")
                } else {
                    format!("{{\"r29_noop\":{seq}}}")
                };
                let rec = serde_json::to_string(&driver::AttributionJournalLine::Frame {
                    frame: orbit_shim::ShimFrame::StdoutLine {
                        line: payload,
                        seq: Some(seq),
                    },
                })
                .expect("jframe");
                j_buf.push_str(&rec);
                j_buf.push('\n');
            }
            std::fs::write(&journal_path, j_buf).expect("write journal");

            let listener = UnixListener::bind(&sock).expect("bind mock shim");
            let inst_srv = inst_id.clone();
            let srv = tokio::spawn(async move {
                if let Ok((stream, _)) = listener.accept().await {
                    let (r, mut w) = stream.into_split();
                    let mut lines = BufReader::new(r).lines();
                    while let Ok(Some(raw)) = lines.next_line().await {
                        if let Ok(orbit_shim::ShimFrame::Attach { .. }) =
                            serde_json::from_str::<orbit_shim::ShimFrame>(&raw)
                        {
                            let ack = orbit_shim::ShimFrame::AttachAck {
                                latest_seq: 513,
                                earliest_buffered_seq: 258,
                                dispatched_prompts: Vec::new(),
                                prompt_tracking: true,
                                tracking_truncated: false,
                                evicted_through_seq: None,
                                write_stdin_ack_supported: true,
                                write_idempotency_supported: true,
                                shim_instance_id: Some(inst_srv.clone()),
                                exit_ledger_path: None,
                                dispatched_control_ids: Vec::new(),
                                control_tracking: false,
                            };
                            let mut s = serde_json::to_string(&ack).expect("ack");
                            s.push('\n');
                            let _ = w.write_all(s.as_bytes()).await;
                            let _ = w.flush().await;
                            for seq in 258..=513u64 {
                                let frame = orbit_shim::ShimFrame::StdoutLine {
                                    line: format!("{{\"r29_noop\":{seq}}}"),
                                    seq: Some(seq),
                                };
                                let mut fs = serde_json::to_string(&frame).expect("frame");
                                fs.push('\n');
                                if w.write_all(fs.as_bytes()).await.is_err() {
                                    break;
                                }
                            }
                            let _ = w.flush().await;
                            tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                            break;
                        }
                    }
                }
            });

            let acp_spec = if kind == ProviderKind::Acp {
                Some(orbit_protocol::AcpAgentSpec {
                    id: "r29_mock".into(),
                    name: "R29 Mock".into(),
                    description: String::new(),
                    command: "true".into(),
                    args: Vec::new(),
                    env: HashMap::new(),
                    install_hint: None,
                    homepage: None,
                    version: None,
                    source: orbit_protocol::AcpAgentSource::Custom,
                    enabled: true,
                })
            } else {
                None
            };
            let mut handle = spawn_provider_session(driver::SessionLaunchConfig {
                sandbox: None,
                egress_proxy_url: None,
                agent_id: format!("ag_r29_{slug}"),
                provider: kind,
                executable: PathBuf::from("true"),
                orbit_exe: PathBuf::from("true"),
                shim_socket: sock.clone(),
                runtime_dir: dir.clone(),
                cwd: dir.clone(),
                extra_dirs: Vec::new(),
                attachments_dir: None,
                model: None,
                effort: None,
                fast_mode: false,
                mode: orbit_protocol::SessionMode::Default,
                resume_session_id: Some("r29_sess_6p".into()),
                fork_from_session_id: None,
                native_fork_only: false,
                mcp_spec: None,
                system_prompt_append: None,
                extra_env: HashMap::new(),
                reattach_existing_shim: true,
                shim_after_seq: Some(0),
                shim_seq_tracker: Arc::new(AtomicU64::new(0)),
                persisted_active_turn_id: None,
                persisted_turn_step_seq: 0,
                persisted_open_assistant_segments: Vec::new(),
                persisted_deferred_prompts: Vec::new(),
                persisted_settled_turn_ids: HashSet::new(),
                persisted_reattach_state: driver::ReattachPersistenceContext {
                    shim_generation_id: gen_id.clone(),
                    persisted_attribution_journals: vec![journal_path.clone()],
                    persisted_attribution_earliest_seq: Some(1),
                    persisted_attribution_dedup_through_seq: 513,
                    ..Default::default()
                },
                fallback_handoff_context: None,
                persisted_running_bg_tasks: Vec::new(),
                persisted_bg_wait: false,
                persisted_initializing: false,
                acp_agent_id: (kind == ProviderKind::Acp).then(|| "r29_mock".into()),
                acp_spec,
            })
            .await
            .unwrap_or_else(|e| panic!("spawn {slug} failed: {e}"));

            let mut max_boundary_seq: u64 = 0;
            let mut saw_structured_401 = false;
            let mut saw_conflict_notice = false;
            let mut saw_exited = false;
            let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
            while tokio::time::Instant::now() < deadline {
                let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
                match tokio::time::timeout(rem, handle.evt_rx.recv()).await {
                    Ok(Some(driver::DriverEvent::ShimFrameBoundary { seq })) => {
                        max_boundary_seq = max_boundary_seq.max(seq);
                    }
                    Ok(Some(driver::DriverEvent::ReattachFrameConflict {
                        conflict_seq,
                        shim_generation_id,
                        shim_instance_id,
                        journal_sha256,
                        live_sha256,
                        ..
                    })) => {
                        assert_eq!(
                            conflict_seq, 401,
                            "{slug}: expected exact conflict_seq 401, got {conflict_seq}"
                        );
                        assert_eq!(shim_generation_id, gen_id);
                        assert_eq!(shim_instance_id, inst_id);
                        assert!(journal_sha256.as_deref().is_some_and(|h| h.len() == 64));
                        assert!(live_sha256.as_deref().is_some_and(|h| h.len() == 64));
                        assert_ne!(journal_sha256, live_sha256);
                        saw_structured_401 = true;
                    }
                    Ok(Some(driver::DriverEvent::Notice { message, .. }))
                        if message.contains("[reattach_frame_gap_detected]") =>
                    {
                        saw_conflict_notice = true;
                    }
                    Ok(Some(driver::DriverEvent::Exited { .. })) => {
                        saw_exited = true;
                        break;
                    }
                    Ok(Some(_)) => {}
                    Ok(None) | Err(_) => break,
                }
            }
            assert!(
                saw_structured_401,
                "R29-01/R29-03 ({slug}): must emit structured ReattachFrameConflict(401)"
            );
            assert!(
                saw_conflict_notice,
                "R29-01 ({slug}): must emit [reattach_frame_gap_detected] Notice"
            );
            assert!(saw_exited, "R29-01 ({slug}): must fail-closed with Exited");
            assert!(
                max_boundary_seq < 401,
                "R29-01 ({slug}): MUST block BEFORE emitting frame 401..=513, got max_boundary_seq={max_boundary_seq}"
            );
            assert_eq!(
                max_boundary_seq, 400,
                "R29-01 ({slug}): expected clean lock-step progression through 400 then immediate block at 401"
            );
            srv.abort();
            let _ = std::fs::remove_file(&sock);
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn acp_permission_options_parse_normalizes_variants_without_escalating_allow_once() {
        let camel = vec![
            serde_json::json!({ "optionId": "once_1", "kind": "allowOnce" }),
            serde_json::json!({ "optionId": "always_1", "kind": "allowAlways" }),
            serde_json::json!({ "optionId": "deny_1", "kind": "rejectOnce" }),
        ];
        let parsed = AcpPermissionOptions::parse(&camel);
        assert_eq!(parsed.allow_once.as_deref(), Some("once_1"));
        assert_eq!(parsed.allow_always.as_deref(), Some("always_1"));
        assert_eq!(parsed.deny.as_deref(), Some("deny_1"));

        let hyphen = vec![
            serde_json::json!({ "optionId": "yes_1", "kind": "allow-once" }),
            serde_json::json!({ "optionId": "sess_1", "kind": "allow-session" }),
            serde_json::json!({ "optionId": "no_1", "kind": "deny-once" }),
        ];
        let parsed_h = AcpPermissionOptions::parse(&hyphen);
        assert_eq!(parsed_h.allow_once.as_deref(), Some("yes_1"));
        assert_eq!(parsed_h.allow_always.as_deref(), Some("sess_1"));
        assert_eq!(parsed_h.deny.as_deref(), Some("no_1"));

        // Custom unrecognized `kind` falls back to optionId/name while strictly refusing to map
        // any "always" option into `allow_once`.
        let custom_always_only = vec![
            serde_json::json!({ "optionId": "perm_always", "kind": "vendor_custom", "name": "Always allow" }),
            serde_json::json!({ "optionId": "perm_cancel", "kind": "vendor_custom", "name": "Cancel" }),
        ];
        let parsed_c = AcpPermissionOptions::parse(&custom_always_only);
        assert_eq!(parsed_c.allow_once, None);
        assert_eq!(parsed_c.allow_always.as_deref(), Some("perm_always"));
        assert_eq!(parsed_c.deny.as_deref(), Some("perm_cancel"));
        assert_eq!(
            parsed_c.outcome_for_decision("allow"),
            serde_json::json!({ "outcome": "cancelled" })
        );
        assert_eq!(
            parsed_c.outcome_for_decision("allow_always"),
            serde_json::json!({ "outcome": "selected", "optionId": "perm_always" })
        );
    }

    #[test]
    fn acp_wire_mode_mapping_and_update_guard_protect_full_access_and_auto() {
        let modes_limited = vec!["default".to_string(), "build".to_string()];
        // Unsupported FullAccess returns None so callers keep local_only_mode without failed RPC.
        assert_eq!(
            resolve_acp_wire_mode_id(&SessionMode::FullAccess, &modes_limited),
            None
        );

        let modes_yolo = vec!["default".to_string(), "YOLO".to_string()];
        assert_eq!(
            resolve_acp_wire_mode_id(&SessionMode::FullAccess, &modes_yolo).as_deref(),
            Some("YOLO")
        );
        assert_eq!(parse_acp_wire_mode_id("YOLO"), SessionMode::FullAccess);
        assert_eq!(
            parse_acp_wire_mode_id("auto-approve"),
            SessionMode::FullAccess
        );
        assert_eq!(
            parse_acp_wire_mode_id("bypassPermissions"),
            SessionMode::FullAccess
        );

        // Plan -> FullAccess on a peer that advertises only `plan` + `build` must still send a
        // non-plan execution wire mode (`build`) so the peer exits native Plan mode.
        let modes_plan_build = vec!["plan".to_string(), "build".to_string()];
        assert_eq!(
            resolve_acp_transition_wire_mode_id(
                &SessionMode::Plan,
                &SessionMode::FullAccess,
                &modes_plan_build,
            )
            .as_deref(),
            Some("build")
        );
        // Plan -> Default/Auto MUST NOT fall back to `accept-edits` or unknown `build` modes
        // that might edit without sending Orbit an approval request!
        let modes_plan_accept = vec!["plan".to_string(), "accept-edits".to_string()];
        assert_eq!(
            resolve_acp_transition_wire_mode_id(
                &SessionMode::Plan,
                &SessionMode::Default,
                &modes_plan_accept,
            ),
            None
        );
        assert_eq!(
            resolve_acp_transition_wire_mode_id(
                &SessionMode::Plan,
                &SessionMode::Auto,
                &modes_plan_build,
            ),
            None
        );
        // Outside Plan, unsupported FullAccess still stays local-only (None).
        assert_eq!(
            resolve_acp_transition_wire_mode_id(
                &SessionMode::Default,
                &SessionMode::FullAccess,
                &modes_plan_build,
            ),
            None
        );

        // Both Auto (Guardian) and FullAccess MUST resist unsolicited current_mode_update echoes.
        assert!(!should_apply_acp_mode_update(&SessionMode::FullAccess));
        assert!(!should_apply_acp_mode_update(&SessionMode::Auto));
        assert!(should_apply_acp_mode_update(&SessionMode::Default));
        assert!(should_apply_acp_mode_update(&SessionMode::AcceptEdits));
        assert!(should_apply_acp_mode_update(&SessionMode::Plan));
    }

    #[test]
    fn windows_launch_abstraction_unwraps_npm_pnpm_yarn_ps1_and_guards_batch_multiline() {
        let dir = std::env::temp_dir().join(format!(
            "orbit_win_launch_{}",
            uuid::Uuid::new_v4()
                .simple()
                .to_string()
                .get(..8)
                .expect("ASCII UUID")
        ));
        let npm_dir = dir.join("npm");
        let pnpm_dir = dir.join("pnpm");
        let yarn_bin = dir.join("yarn").join("bin");
        let yarn_global = dir
            .join("yarn")
            .join("global")
            .join("node_modules")
            .join("codex");
        let node_dir = dir.join("nodejs");
        std::fs::create_dir_all(npm_dir.join("node_modules/@anthropic-ai/claude-code"))
            .expect("mkdir npm");
        std::fs::create_dir_all(pnpm_dir.join("global/5/node_modules/@mariozechner/pi/dist"))
            .expect("mkdir pnpm");
        std::fs::create_dir_all(&yarn_bin).expect("mkdir yarn bin");
        std::fs::create_dir_all(&yarn_global).expect("mkdir yarn global");
        std::fs::create_dir_all(&node_dir).expect("mkdir nodejs");

        let node_exe = node_dir.join("node.exe");
        std::fs::write(&node_exe, "fake-node").expect("write node.exe");
        let pwsh_exe = node_dir.join("pwsh.exe");
        std::fs::write(&pwsh_exe, "fake-pwsh").expect("write pwsh.exe");

        // 1. Standard npm cmd-shim (`claude.cmd`)
        let claude_js = npm_dir
            .join("node_modules")
            .join("@anthropic-ai")
            .join("claude-code")
            .join("cli.js");
        std::fs::write(&claude_js, "console.log('ok');").expect("write cli.js");
        let claude_cmd = npm_dir.join("claude.cmd");
        std::fs::write(
            &claude_cmd,
            "@ECHO off\r\n\
             GOTO start\r\n\
             :find_dp0\r\n\
             SET dp0=%~dp0\r\n\
             EXIT /b\r\n\
             :start\r\n\
             SETLOCAL\r\n\
             CALL :find_dp0\r\n\
             IF EXIST \"%dp0%\\node.exe\" (\r\n\
               SET \"_prog=%dp0%\\node.exe\"\r\n\
             ) ELSE (\r\n\
               SET \"_prog=node\"\r\n\
               SET PATHEXT=%PATHEXT:;.JS;=;%\r\n\
             )\r\n\
             endLocal & goto #_undefined_# 2>NUL || title %COMSPEC% & \"%_prog%\"  \"%dp0%\\node_modules\\@anthropic-ai\\claude-code\\cli.js\" %*\r\n",
        )
        .expect("write claude.cmd");

        let search = vec![node_dir.clone()];
        let resolved_claude = resolve_executable_for_launch_with_search_dirs(&claude_cmd, &search);
        assert_eq!(resolved_claude.kind, LaunchKind::NodeEntryPoint);
        assert_eq!(resolved_claude.program, node_exe);
        assert_eq!(
            resolved_claude.fixed_args,
            vec![claude_js.to_string_lossy().to_string()]
        );
        // Multiline `--append-system-prompt` is now safely accepted without `cmd.exe`!
        let checked = resolved_claude
            .build_checked_args(&[
                "--append-system-prompt".to_string(),
                "Line 1\nLine 2\r\nLine 3".to_string(),
            ])
            .expect("NodeEntryPoint must accept multiline args");
        assert_eq!(checked.len(), 3);
        assert_eq!(checked[0], claude_js.to_string_lossy());
        assert_eq!(checked[2], "Line 1\nLine 2\r\nLine 3");

        // 2. pnpm `.cmd` shim with `--no-warnings` and `.mjs` entry script
        let pi_mjs = pnpm_dir
            .join("global")
            .join("5")
            .join("node_modules")
            .join("@mariozechner")
            .join("pi")
            .join("dist")
            .join("cli.mjs");
        std::fs::write(&pi_mjs, "export {};").expect("write cli.mjs");
        let pi_cmd = pnpm_dir.join("pi.cmd");
        std::fs::write(
            &pi_cmd,
            "@SETLOCAL\r\n\
             @IF EXIST \"%~dp0\\node.exe\" (\r\n\
               SET \"_prog=%~dp0\\node.exe\"\r\n\
             ) ELSE (\r\n\
               SET \"_prog=node\"\r\n\
             )\r\n\
             \"%_prog%\" --no-warnings \"%~dp0\\global\\5\\node_modules\\@mariozechner\\pi\\dist\\cli.mjs\" %*\r\n",
        )
        .expect("write pi.cmd");
        let resolved_pi = resolve_executable_for_launch_with_search_dirs(&pi_cmd, &search);
        assert_eq!(resolved_pi.kind, LaunchKind::NodeEntryPoint);
        assert_eq!(resolved_pi.program, node_exe);
        assert_eq!(
            resolved_pi.fixed_args,
            vec![
                "--no-warnings".to_string(),
                pi_mjs.to_string_lossy().to_string()
            ]
        );

        // 3. yarn `.cmd` shim with `..` parent traversal relative to `%~dp0`
        let codex_cjs = yarn_global.join("cli.cjs");
        std::fs::write(&codex_cjs, "module.exports = {};").expect("write cli.cjs");
        let codex_cmd = yarn_bin.join("codex.cmd");
        std::fs::write(
            &codex_cmd,
            "@IF EXIST \"%~dp0\\node.exe\" (\r\n\
               \"%~dp0\\node.exe\" \"%~dp0\\..\\global\\node_modules\\codex\\cli.cjs\" %*\r\n\
             ) ELSE (\r\n\
               node \"%~dp0\\..\\global\\node_modules\\codex\\cli.cjs\" %*\r\n\
             )\r\n",
        )
        .expect("write codex.cmd");
        let resolved_codex = resolve_executable_for_launch_with_search_dirs(&codex_cmd, &search);
        assert_eq!(resolved_codex.kind, LaunchKind::NodeEntryPoint);
        assert_eq!(resolved_codex.program, node_exe);
        assert_eq!(
            resolved_codex.fixed_args,
            vec![codex_cjs.to_string_lossy().to_string()]
        );

        // 4. Custom `.cmd` wrapper with extra `SET` env var MUST stay `LaunchKind::Batch`
        //    so custom environment mutations are never silently dropped.
        let custom_cmd = npm_dir.join("pi-custom.cmd");
        std::fs::write(
            &custom_cmd,
            "@echo off\r\n\
             set PI_CODING_AGENT_DIR=C:\\custom\\pi\r\n\
             node \"%~dp0\\node_modules\\@anthropic-ai\\claude-code\\cli.js\" %*\r\n",
        )
        .expect("write pi-custom.cmd");
        let resolved_custom = resolve_executable_for_launch_with_search_dirs(&custom_cmd, &search);
        assert_eq!(resolved_custom.kind, LaunchKind::Batch);
        assert_eq!(resolved_custom.program, custom_cmd);
        assert!(resolved_custom.fixed_args.is_empty());
        assert!(
            resolved_custom
                .build_checked_args(&["--mode".to_string(), "rpc".to_string()])
                .is_ok()
        );
        let multiline_err = resolved_custom
            .build_checked_args(&["--append-system-prompt".to_string(), "a\nb".to_string()])
            .expect_err("Batch wrapper must reject CR/LF multiline args cleanly");
        assert!(multiline_err.contains("cmd.exe"));
        assert!(multiline_err.contains("multiline"));

        // 5. PowerShell `.ps1` script resolves to `PowerShellScript`
        let tool_ps1 = dir.join("helper.ps1");
        std::fs::write(&tool_ps1, "Write-Output 'ok'\r\n").expect("write ps1");
        let resolved_ps1 = resolve_executable_for_launch_with_search_dirs(&tool_ps1, &search);
        assert_eq!(resolved_ps1.kind, LaunchKind::PowerShellScript);
        assert_eq!(resolved_ps1.program, pwsh_exe);
        assert_eq!(
            resolved_ps1.fixed_args,
            vec![
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                &tool_ps1.to_string_lossy(),
            ]
        );
        assert!(
            resolved_ps1
                .build_checked_args(&["line1\nline2".to_string()])
                .is_ok()
        );

        // 6. Native binary stays `LaunchKind::Native`
        let native_exe = node_dir.join("tool.exe");
        std::fs::write(&native_exe, "MZ").expect("write exe");
        let resolved_native = resolve_executable_for_launch_with_search_dirs(&native_exe, &search);
        assert_eq!(resolved_native.kind, LaunchKind::Native);
        assert_eq!(resolved_native.program, native_exe);
        assert!(resolved_native.fixed_args.is_empty());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn windows_discovery_search_dirs_registry_path_and_executability_classification() {
        // 1. Registry `reg.exe query` parsing + `%VAR%` expansion
        let reg_out = "\r\nHKEY_CURRENT_USER\\Environment\r\n    Path    REG_EXPAND_SZ    %USERPROFILE%\\.local\\bin;%APPDATA%\\npm;\"C:\\Tools\\Custom Bin\"\r\n";
        let raw_val = parse_windows_reg_query_path_output(reg_out).expect("parse reg output");
        assert_eq!(
            raw_val,
            r#"%USERPROFILE%\.local\bin;%APPDATA%\npm;"C:\Tools\Custom Bin""#
        );

        let mut env_map: HashMap<&str, String> = HashMap::new();
        env_map.insert("PATH", r"C:\Windows\System32;C:\Tools\Existing".to_string());
        env_map.insert("USERPROFILE", r"C:\Users\Alice".to_string());
        env_map.insert("APPDATA", r"D:\Roaming".to_string());

        let tmp_local = std::env::temp_dir().join(format!(
            "orbit_win_localappdata_{}",
            uuid::Uuid::new_v4()
                .simple()
                .to_string()
                .get(..8)
                .expect("ASCII UUID")
        ));
        let programs_app_dir = tmp_local.join("Programs").join("Antigravity");
        std::fs::create_dir_all(&programs_app_dir).expect("mkdir Programs/Antigravity");
        env_map.insert("LOCALAPPDATA", tmp_local.to_string_lossy().to_string());
        env_map.insert("PNPM_HOME", r"D:\pnpm-store".to_string());
        env_map.insert("VOLTA_HOME", r"D:\volta".to_string());
        env_map.insert("SCOOP", r"D:\scoop".to_string());
        env_map.insert("ChocolateyInstall", r"D:\choco".to_string());
        env_map.insert("ProgramFiles", r"C:\Program Files".to_string());
        env_map.insert("ProgramData", r"C:\ProgramData".to_string());

        let lookup = |k: &str| {
            env_map.get(k).cloned().or_else(|| {
                env_map
                    .iter()
                    .find(|(ek, _)| ek.eq_ignore_ascii_case(k))
                    .map(|(_, v)| v.clone())
            })
        };

        let fresh_dirs = split_windows_path_entries(&raw_val, &lookup);
        assert_eq!(
            fresh_dirs,
            vec![
                PathBuf::from(r"C:\Users\Alice\.local\bin"),
                PathBuf::from(r"D:\Roaming\npm"),
                PathBuf::from(r"C:\Tools\Custom Bin"),
            ]
        );

        let dirs = collect_executable_search_dirs_for_os(true, &lookup, Vec::new(), fresh_dirs);
        let dir_strs: Vec<String> = dirs
            .iter()
            .map(|p| p.to_string_lossy().replace('/', "\\").to_ascii_lowercase())
            .collect();
        for expected in [
            r"c:\windows\system32",
            r"c:\tools\custom bin",
            r"c:\users\alice\.local\bin",
            r"c:\users\alice\.cargo\bin",
            r"c:\users\alice\scoop\shims",
            r"c:\users\alice\.volta\bin",
            r"d:\roaming\npm",
            r"d:\pnpm-store",
            r"d:\volta\bin",
            r"d:\scoop\shims",
            r"d:\choco\bin",
            r"c:\program files\nodejs",
            r"c:\programdata\chocolatey\bin",
        ] {
            assert!(
                dir_strs.contains(&expected.to_string()),
                "expected Windows search dir `{expected}` in {dir_strs:?}"
            );
        }
        assert!(
            dirs.contains(&tmp_local.join("pnpm"))
                && dirs.contains(&tmp_local.join("Microsoft").join("WinGet").join("Links"))
                && dirs.contains(&tmp_local.join("Programs"))
                && dirs.contains(&programs_app_dir),
            "expected LOCALAPPDATA subdirs (including 1-level Programs subdir) in {dirs:?}"
        );

        // 2. Executability classification on Windows rejects extensionless POSIX npm shims & arbitrary files
        let default_pathext = Some(".COM;.EXE;.BAT;.CMD;.VBS;.VBE;.JS;.JSE;.WSF;.WSH;.MSC");
        assert!(is_windows_executable_path(
            Path::new(r"C:\bin\claude.exe"),
            default_pathext
        ));
        assert!(is_windows_executable_path(
            Path::new(r"C:\bin\claude.CMD"),
            default_pathext
        ));
        assert!(is_windows_executable_path(
            Path::new(r"C:\bin\claude.bat"),
            default_pathext
        ));
        assert!(is_windows_executable_path(
            Path::new(r"C:\bin\claude.com"),
            default_pathext
        ));
        assert!(is_windows_executable_path(
            Path::new(r"C:\bin\claude.ps1"),
            default_pathext
        ));
        // Extensionless POSIX npm shim MUST be rejected
        assert!(!is_windows_executable_path(
            Path::new(r"C:\Users\dev\AppData\Roaming\npm\claude"),
            default_pathext
        ));
        // Non-launchable extensions (including `.js`/`.vbs` in default PATHEXT) MUST be rejected
        assert!(!is_windows_executable_path(
            Path::new(r"C:\bin\cli.js"),
            default_pathext
        ));
        assert!(!is_windows_executable_path(
            Path::new(r"C:\bin\script.vbs"),
            default_pathext
        ));
        assert!(!is_windows_executable_path(
            Path::new(r"C:\bin\readme.txt"),
            default_pathext
        ));
        assert!(!is_windows_executable_path(
            Path::new(r"C:\bin\tool.sh"),
            default_pathext
        ));
        // Respects narrowed PATHEXT
        assert!(is_windows_executable_path(
            Path::new(r"C:\bin\claude.exe"),
            Some(".EXE;.CMD")
        ));
        assert!(!is_windows_executable_path(
            Path::new(r"C:\bin\claude.bat"),
            Some(".EXE;.CMD")
        ));

        // 3. Discovery skips extensionless POSIX npm shim and selects `claude.cmd` -> `NodeEntryPoint`
        let npm_bin = tmp_local.join("npm_test");
        std::fs::create_dir_all(npm_bin.join("node_modules/claude")).expect("mkdir npm_test");
        let posix_shim = npm_bin.join("claude");
        let js_entry = npm_bin.join("node_modules").join("claude").join("cli.js");
        let cmd_shim = npm_bin.join("claude.cmd");
        let node_bin = npm_bin.join("node.exe");
        std::fs::write(&posix_shim, "#!/bin/sh\nnode cli.js\n").expect("write posix shim");
        std::fs::write(&js_entry, "console.log(1);").expect("write cli.js");
        std::fs::write(&node_bin, "MZ").expect("write node.exe");
        std::fs::write(
            &cmd_shim,
            "@echo off\r\n\"%~dp0\\node.exe\" \"%~dp0\\node_modules\\claude\\cli.js\" %*\r\n",
        )
        .expect("write claude.cmd");

        let resolved = resolve_provider_executable_for_windows_in_dirs(
            "claude",
            std::slice::from_ref(&npm_bin),
            default_pathext,
        )
        .expect("should resolve claude.cmd over extensionless POSIX shim");
        assert_eq!(resolved.kind, LaunchKind::NodeEntryPoint);
        assert_eq!(resolved.program, node_bin);
        assert_eq!(
            resolved.fixed_args,
            vec![js_entry.to_string_lossy().to_string()]
        );

        // 4. Verbatim prefix stripping
        assert_eq!(
            strip_windows_verbatim_prefix(Path::new(r"\\?\C:\Users\dev\plan.md")),
            PathBuf::from(r"C:\Users\dev\plan.md")
        );
        assert_eq!(
            strip_windows_verbatim_prefix(Path::new(r"\\?\UNC\fileserver\share\plan.md")),
            PathBuf::from(r"\\fileserver\share\plan.md")
        );
        assert_eq!(
            strip_windows_verbatim_prefix(Path::new("/tmp/plan.md")),
            PathBuf::from("/tmp/plan.md")
        );

        let _ = std::fs::remove_dir_all(&tmp_local);
    }

    #[test]
    fn windows_powershell5_env_isolation_covers_native_and_ps1_preserves_pwsh_and_overrides() {
        let ps_entry = |cmd: &tokio::process::Command| -> Option<Option<String>> {
            cmd.as_std()
                .get_envs()
                .find(|(k, _)| k.to_string_lossy().eq_ignore_ascii_case("PSModulePath"))
                .map(|(_, v)| v.map(|val| val.to_string_lossy().into_owned()))
        };

        // Direct native powershell.exe strips inherited PSModulePath on Windows.
        let mut native_ps5 = headless_tokio_command(Path::new(
            r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe",
        ));
        apply_windows_ps5_env_isolation(
            &mut native_ps5,
            std::ffi::OsStr::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"),
            true,
        );
        assert_eq!(ps_entry(&native_ps5), Some(None));

        // Explicit caller override applied afterwards takes precedence.
        native_ps5.env("PSModulePath", r"D:\CustomModules");
        assert_eq!(
            ps_entry(&native_ps5),
            Some(Some(r"D:\CustomModules".to_string()))
        );

        // PowerShell 7 (pwsh.exe) never removes inherited PSModulePath.
        let mut pwsh_cmd =
            headless_tokio_command(Path::new(r"C:\Program Files\PowerShell\7\pwsh.exe"));
        apply_windows_ps5_env_isolation(
            &mut pwsh_cmd,
            std::ffi::OsStr::new(r"C:\Program Files\PowerShell\7\pwsh.exe"),
            true,
        );
        assert_eq!(ps_entry(&pwsh_cmd), None);

        // Non-Windows leaves PSModulePath untouched.
        let mut unix_cmd = headless_tokio_command(Path::new("powershell"));
        apply_windows_ps5_env_isolation(&mut unix_cmd, std::ffi::OsStr::new("powershell"), false);
        assert_eq!(ps_entry(&unix_cmd), None);
    }
}

#[test]
fn unicode_batch_prefixes_are_not_commands() {
    for c in ["中", "あ", "🔑"] {
        for i in 0..=14 {
            let line = format!("{}{c} abc", "x".repeat(i));
            assert!(
                parse_windows_reg_query_path_output(&format!("Path {line} padded value")).is_none()
            );
            assert!(!batch_has_custom_set_directive(&line));
            assert!(parse_windows_batch_node_entrypoint(Path::new("x.cmd"), &line, &[]).is_none());
            let _ = strip_windows_verbatim_prefix(Path::new(&format!(r"\\?\{line}")));
        }
    }
}
