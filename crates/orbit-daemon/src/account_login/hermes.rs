//! Hermes owns its credential pools and dynamic provider catalog.
//!
//! Security & privacy invariants:
//! - A Hermes login target identifies one dynamically discovered provider pool, never a
//!   filesystem path, Orbit failover slot, or client-supplied executable.
//! - Subprocess introspection reads strictly non-secret provider metadata via Hermes's
//!   official `--print-runtime-command` machine boundary.
//! - API keys are delivered strictly over stdin (never process `argv`) with controlling-TTY
//!   detachment so Python's `getpass.getpass` reads piped stdin cleanly on Linux, macOS,
//!   and Windows.
//! - Loopback OAuth callback relay validates exact `(127.0.0.1/localhost, port, path)`
//!   captured from the session's own Hermes process, preventing SSRF.

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::Duration as StdDuration;

use chrono::{DateTime, Duration, Utc};
use orbit_protocol::{
    AccountIsolationKind, AccountSlotAuthState, ProviderAccountSlot, ProviderKind,
    ProviderLoginMethodOption,
};
use serde::Deserialize;

const HERMES_AUTH_CMD_TIMEOUT: StdDuration = StdDuration::from_secs(25);
const HERMES_CATALOG_DISCOVERY_TIMEOUT: StdDuration = StdDuration::from_secs(30);
const HERMES_RUNTIME_CMD_TIMEOUT: StdDuration = StdDuration::from_secs(6);
const HERMES_PLUGIN_INSTALL_TIMEOUT: StdDuration = StdDuration::from_secs(90);

const HERMES_CATALOG_INTROSPECT_PY: &str = r#"
import json, re
from hermes_cli.provider_catalog import provider_catalog
from hermes_cli.auth_commands import _OAUTH_ADD_SPECS
from hermes_cli.config import get_compatible_custom_providers, is_provider_enabled, load_config
from hermes_cli.providers import custom_provider_slug
try:
    from providers import list_providers
    profiles = {p.name: p for p in list_providers()}
except Exception:
    profiles = {}

oauth_items = []
custom_items = []
key_items = []
seen = set()
installed_slugs = set()

for d in provider_catalog():
    slug = str(getattr(d, "slug", "") or "").strip()
    if not slug or slug == "custom":
        continue
    auth_type = str(getattr(d, "auth_type", "") or "").strip().lower()
    if auth_type in ("virtual", "aws_sdk", "vertex", "external_process"):
        continue
    label = str(getattr(d, "label", "") or slug).strip()
    desc = str(getattr(d, "description", "") or "").strip()
    if "discontinued" in desc.lower() or "discontinued" in label.lower():
        continue
    installed_slugs.add(slug)
    prof = profiles.get(slug)
    has_handler = bool(prof and getattr(prof, "auth_handler", None))
    has_pkce = bool(prof and getattr(prof, "start_pkce_login", None))
    has_device = bool(prof and getattr(prof, "start_device_login", None))
    spec = _OAUTH_ADD_SPECS.get(slug)
    can_oauth = (
        slug == "nous"
        or spec is not None
        or (has_handler and auth_type.startswith("oauth"))
        or has_device
        or has_pkce
    )
    can_key = auth_type == "api_key"
    if can_oauth and (slug, "env_dir") not in seen:
        spec_source = getattr(spec, "source", "") if spec is not None else ""
        accepts_code = bool(has_pkce or (isinstance(spec_source, str) and "pkce" in spec_source.lower()))
        oauth_items.append({
            "id": slug,
            "label": label,
            "isolation_kind": "env_dir",
            "accepts_code_input": accepts_code,
            "requires_plugin": None,
            "is_custom": False,
        })
        seen.add((slug, "env_dir"))
    if can_key and (slug, "api_key") not in seen:
        key_items.append({
            "id": slug,
            "label": label,
            "isolation_kind": "api_key",
            "accepts_code_input": True,
            "requires_plugin": None,
            "is_custom": False,
        })
        seen.add((slug, "api_key"))

try:
    cfg = load_config() or {}
    raw_p = cfg.get("providers") if isinstance(cfg, dict) else {}
    disabled = {
        str(k).strip().lower()
        for k, v in (raw_p.items() if isinstance(raw_p, dict) else ())
        if isinstance(v, dict) and not is_provider_enabled(v)
    }
    try:
        from hermes_cli.auth_commands import _builtin_provider_id
    except Exception:
        _builtin_provider_id = lambda _s: None
    for entry in (get_compatible_custom_providers(cfg) or []):
        if not isinstance(entry, dict):
            continue
        pk = str(entry.get("provider_key") or "").strip().lower().replace(" ", "-")
        name = str(entry.get("name") or "").strip()
        if not name or pk in disabled:
            continue
        # Match Hermes credential_pool.py / auth_commands.py exact pool key:
        # durable `providers.<key>` when unshadowed by a built-in provider, else `custom:<normalized_name>`.
        if pk and not pk.startswith("custom:") and not _builtin_provider_id(pk):
            slug = pk
        else:
            slug = custom_provider_slug(name, "")
        if slug and (slug, "api_key") not in seen:
            custom_items.append({
                "id": slug,
                "label": name,
                "isolation_kind": "api_key",
                "accepts_code_input": True,
                "requires_plugin": None,
                "is_custom": True,
            })
            seen.add((slug, "api_key"))
except Exception:
    pass

def _pretty_slug(slug, fallback_title):
    words = []
    for part in slug.split("-"):
        if not part:
            continue
        words.append("AI" if part.lower() == "ai" else part.capitalize())
    return " ".join(words) if words else fallback_title

try:
    from hermes_cli.left_core_migration.rows import LEFT_CORE
    from hermes_cli.plugin_catalog import load_catalog
    catalog_by_name = {e.name: e for e in load_catalog()}
    for row in LEFT_CORE:
        if not getattr(row, "providers", None):
            continue
        plugin_name = str(getattr(row, "plugin", "") or "").strip()
        entry = catalog_by_name.get(plugin_name)
        if entry is None or getattr(entry, "tier", "") != "official":
            continue
        row_providers = [str(p).strip() for p in row.providers if str(p).strip()]
        if any(p in installed_slugs for p in row_providers):
            continue
        desc = str(getattr(entry, "description", "") or "")
        title = str(getattr(entry, "title", "") or getattr(row, "label", "") or plugin_name).strip()
        mentioned = []
        for token in re.findall(r"`([a-zA-Z0-9._-]+)`", desc):
            if token in row_providers and token not in mentioned:
                mentioned.append(token)
        targets = mentioned or row_providers[:1]
        has_oauth_env = any("OAUTH" in str(k).upper() for k in (getattr(row, "secret_env", ()) or ()))
        has_key_env = any("API_KEY" in str(k).upper() for k in (getattr(row, "private_env", ()) or ()))
        for slug in targets:
            lower = slug.lower()
            is_oauth_slug = has_oauth_env and (
                "oauth" in lower or "ultra" in lower or "account" in lower or not has_key_env
            )
            if is_oauth_slug and (slug, "env_dir") not in seen:
                oauth_items.append({
                    "id": slug,
                    "label": _pretty_slug(slug, title),
                    "isolation_kind": "env_dir",
                    "accepts_code_input": True,
                    "requires_plugin": plugin_name,
                    "is_custom": False,
                })
                seen.add((slug, "env_dir"))
            elif has_key_env and not is_oauth_slug and (slug, "api_key") not in seen:
                key_items.append({
                    "id": slug,
                    "label": title or _pretty_slug(slug, slug),
                    "isolation_kind": "api_key",
                    "accepts_code_input": True,
                    "requires_plugin": plugin_name,
                    "is_custom": False,
                })
                seen.add((slug, "api_key"))
except Exception:
    pass

print(json.dumps(oauth_items + custom_items + key_items))
"#;

/// Overrides `getpass.getpass` before `hermes_cli.main` imports it so non-TTY piped API-key
/// delivery reads strictly from `sys.stdin` on Linux, macOS, and Windows without ever opening
/// `/dev/tty` (which fails or receives `SIGTTIN` under `process_group(0)`) or Windows `msvcrt`.
const HERMES_STDIN_SAFE_MAIN_PY: &str = r#"
import getpass as _o_gp, sys as _o_sys, runpy as _o_runpy
def _o_stdin_getpass(prompt='', stream=None):
    line = _o_sys.stdin.readline()
    if not line:
        raise EOFError()
    return line.rstrip('\r\n')
_o_gp.getpass = _o_stdin_getpass
_o_sys.argv = ['hermes'] + _o_sys.argv[1:]
_o_runpy.run_module('hermes_cli.main', run_name='__main__', alter_sys=True)
"#;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct LoopbackCallbackTarget {
    pub(super) port: u16,
    pub(super) path: String,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(super) struct HermesLineParse {
    pub(super) auth_url: Option<String>,
    pub(super) device_code: Option<String>,
    pub(super) loopback_callback: Option<LoopbackCallbackTarget>,
    pub(super) asks_code_input: bool,
    pub(super) safe_error: Option<String>,
}

#[derive(Debug, Clone)]
pub(super) struct HermesLoginLaunch {
    pub(super) program: PathBuf,
    pub(super) args: Vec<String>,
    pub(super) env_overrides: Vec<(String, String)>,
    pub(super) initial_needs_code: bool,
    pub(super) pipe_stdin: bool,
    pub(super) requires_plugin: Option<String>,
}

fn resolve_standard_hermes_program(home: &Path) -> anyhow::Result<PathBuf> {
    let spec = orbit_providers::get_acp_agent_spec(home, "hermes")
        .filter(|spec| spec.command == "hermes" && spec.args == ["acp"] && spec.env.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Sign-in requires the standard Hermes ACP installation"))?;
    orbit_providers::resolve_acp_agent_command(&spec.command)
        .ok_or_else(|| anyhow::anyhow!("Hermes is not installed on this host"))
}

pub(crate) fn is_safe_hermes_token(token: &str, allow_colon: bool) -> bool {
    let bytes = token.as_bytes();
    if bytes.is_empty() || bytes.len() > 128 {
        return false;
    }
    if !bytes[0].is_ascii_alphanumeric() {
        return false;
    }
    bytes.iter().all(|b| {
        b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.') || (allow_colon && *b == b':')
    })
}

/// Parses `"hermes:<provider>:<cred_id>"` or `"hermes:<provider>"` strictly so callers
/// cannot pass flags, whitespace, or path traversal segments to `hermes auth`.
fn parse_hermes_slot_target(slot_id: &str) -> anyhow::Result<(String, Option<String>)> {
    let rest = slot_id
        .strip_prefix("hermes:")
        .ok_or_else(|| anyhow::anyhow!("Invalid Hermes credential slot `{slot_id}`"))?;
    if rest.is_empty() {
        anyhow::bail!("Hermes credential target is empty");
    }
    // Named custom pools use `custom:<slug>` so split from the right if a credential id is attached,
    // except a bare `custom:<slug>` (2 segments starting with `custom:`) represents the whole pool.
    let (provider, cred_id) = if let Some(after_custom) = rest.strip_prefix("custom:") {
        match after_custom.split_once(':') {
            Some((slug, id)) if !slug.is_empty() && !id.is_empty() => {
                (format!("custom:{slug}"), Some(id.to_string()))
            }
            _ => (rest.to_string(), None),
        }
    } else if let Some((prov, id)) = rest.split_once(':') {
        (prov.to_string(), Some(id.to_string()))
    } else {
        (rest.to_string(), None)
    };
    if !is_safe_hermes_token(&provider, true) {
        anyhow::bail!("Invalid Hermes provider `{provider}`");
    }
    if let Some(ref cid) = cred_id
        && !is_safe_hermes_token(cid, false)
    {
        anyhow::bail!("Invalid Hermes credential id `{cid}`");
    }
    Ok((provider, cred_id))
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

async fn run_hermes_command(
    home: &Path,
    args: &[&str],
    timeout: StdDuration,
) -> anyhow::Result<std::process::Output> {
    let program = resolve_standard_hermes_program(home)?;
    let mut cmd = crate::platform::headless_tokio_command(&program);
    cmd.args(args)
        .env("NO_COLOR", "1")
        .env("PYTHONUNBUFFERED", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    let output = tokio::time::timeout(timeout, cmd.output())
        .await
        .map_err(|_| anyhow::anyhow!("Hermes command timed out"))?
        .map_err(|e| anyhow::anyhow!("Failed to run Hermes command: {e}"))?;
    Ok(output)
}

async fn run_hermes_auth_command(
    home: &Path,
    args: &[&str],
) -> anyhow::Result<std::process::Output> {
    run_hermes_command(home, args, HERMES_AUTH_CMD_TIMEOUT).await
}

/// Probe Hermes's official `--print-runtime-command` machine boundary (`[python, "-I", "-c", bootstrap]`).
/// Returns `(python_exe, bootstrap_prefix_before_runpy)` when supported by the installed Hermes CLI.
async fn probe_hermes_runtime_command(program: &Path) -> Option<(PathBuf, String)> {
    let mut cmd = crate::platform::headless_tokio_command(program);
    cmd.arg("--print-runtime-command")
        .env("NO_COLOR", "1")
        .env("PYTHONUNBUFFERED", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = tokio::time::timeout(HERMES_RUNTIME_CMD_TIMEOUT, cmd.output())
        .await
        .ok()?
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_runtime_command_json(&stdout)
}

fn parse_runtime_command_json(raw: &str) -> Option<(PathBuf, String)> {
    let argv: Vec<String> = serde_json::from_str(raw.trim()).ok()?;
    if argv.len() < 4 || argv[1] != "-I" || argv[2] != "-c" {
        return None;
    }
    let python_exe = PathBuf::from(&argv[0]);
    if argv[0].trim().is_empty() {
        return None;
    }
    let bootstrap = &argv[3];
    let (prefix, _) = bootstrap.split_once("runpy.run_module(")?;
    if !prefix.contains("hermes_bootstrap") {
        return None;
    }
    Some((python_exe, prefix.to_string()))
}

#[derive(Debug, Deserialize)]
struct RawDiscoveredLoginMethod {
    id: String,
    label: String,
    isolation_kind: AccountIsolationKind,
    #[serde(default)]
    accepts_code_input: bool,
    #[serde(default)]
    requires_plugin: Option<String>,
    #[serde(default)]
    is_custom: bool,
}

fn sanitize_discovered_methods(raw_json: &str) -> Vec<ProviderLoginMethodOption> {
    let Ok(raw) = serde_json::from_str::<Vec<RawDiscoveredLoginMethod>>(raw_json.trim()) else {
        return Vec::new();
    };
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(raw.len());
    for item in raw {
        let id = item.id.trim().to_string();
        if !is_safe_hermes_token(&id, true) || id == "default" {
            continue;
        }
        if !matches!(
            item.isolation_kind,
            AccountIsolationKind::EnvDir | AccountIsolationKind::ApiKey
        ) {
            continue;
        }
        let requires_plugin = match item.requires_plugin {
            Some(ref p) => {
                let trimmed = p.trim();
                if trimmed.is_empty() {
                    None
                } else if is_safe_hermes_token(trimmed, false) {
                    Some(trimmed.to_string())
                } else {
                    continue;
                }
            }
            None => None,
        };
        if !seen.insert((id.clone(), item.isolation_kind as u8)) {
            continue;
        }
        let label_trimmed = item.label.trim();
        let label = if label_trimmed.is_empty() {
            id.clone()
        } else {
            truncate_chars(label_trimmed, 120)
        };
        out.push(ProviderLoginMethodOption {
            id,
            label,
            isolation_kind: item.isolation_kind,
            accepts_code_input: item.accepts_code_input,
            requires_plugin,
            is_custom: item.is_custom,
        });
    }
    out
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        return s.to_string();
    }
    let mut out: String = s.chars().take(max_chars.saturating_sub(1)).collect();
    out.push('…');
    out
}

/// Dynamically discover every login method supported by the host's installed Hermes runtime
/// (built-in providers, installed model-provider plugins, user custom endpoints, and official
/// catalog model plugins that can be installed on demand).
pub(crate) async fn discover_login_methods(home: &Path) -> Vec<ProviderLoginMethodOption> {
    let Ok(program) = resolve_standard_hermes_program(home) else {
        return Vec::new();
    };
    let Some((python_exe, bootstrap_prefix)) = probe_hermes_runtime_command(&program).await else {
        return Vec::new();
    };
    let script = format!("{bootstrap_prefix}\n{HERMES_CATALOG_INTROSPECT_PY}");
    let mut cmd = crate::platform::headless_tokio_command(&python_exe);
    cmd.args(["-I", "-c", &script])
        .env("NO_COLOR", "1")
        .env("PYTHONUNBUFFERED", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .kill_on_drop(true);
    let Ok(Ok(output)) = tokio::time::timeout(HERMES_CATALOG_DISCOVERY_TIMEOUT, cmd.output()).await
    else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    // Take the last JSON array line in case Hermes printed a startup notice earlier.
    let json_line = stdout
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| line.starts_with('[') && line.ends_with(']'))
        .unwrap_or(stdout.trim());
    sanitize_discovered_methods(json_line)
}

/// Install and enable an official Hermes catalog plugin (`hermes plugins install <name> --enable --yes-deps`).
/// Callers must only pass plugin IDs dynamically verified from Hermes's official catalog.
///
/// Handles three real-world states cleanly:
/// 1. Plugin is already installed on disk (e.g. disabled by the user or auto-provisioned):
///    `hermes plugins enable <id>` activates it without hitting the network.
/// 2. Plugin is not installed yet: `hermes plugins install <id> --enable --yes-deps` fetches and enables it.
/// 3. Race with Hermes's own background default-plugin provisioner (`"already exists"` during install):
///    falls back to `hermes plugins enable <id>` and succeeds cleanly.
pub(super) async fn install_official_plugin(home: &Path, plugin_id: &str) -> anyhow::Result<()> {
    if !is_safe_hermes_token(plugin_id, false) {
        anyhow::bail!("Invalid Hermes plugin identifier `{plugin_id}`");
    }
    if let Ok(enable_out) = run_hermes_auth_command(home, &["plugins", "enable", plugin_id]).await
        && enable_out.status.success()
    {
        return Ok(());
    }
    let output = run_hermes_command(
        home,
        &["plugins", "install", plugin_id, "--enable", "--yes-deps"],
        HERMES_PLUGIN_INSTALL_TIMEOUT,
    )
    .await?;
    if output.status.success() {
        return Ok(());
    }
    let stderr = String::from_utf8_lossy(&output.stderr);
    let stdout = String::from_utf8_lossy(&output.stdout);
    let combined_lower = format!("{stdout}\n{stderr}").to_ascii_lowercase();
    if combined_lower.contains("already exists")
        && let Ok(enable_out) =
            run_hermes_auth_command(home, &["plugins", "enable", plugin_id]).await
        && enable_out.status.success()
    {
        return Ok(());
    }
    let detail = extract_safe_error_from_text(&stderr)
        .or_else(|| extract_safe_error_from_text(&stdout))
        .unwrap_or_else(|| format!("exit {}", output.status));
    anyhow::bail!("Failed to install Hermes plugin `{plugin_id}`: {detail}");
}

/// Build validated `hermes auth add` arguments against a dynamically discovered catalog
/// (or safe fallback when the Hermes binary does not expose `--print-runtime-command`).
fn resolve_login_args(
    slot: &str,
    isolation: AccountIsolationKind,
    discovered: &[ProviderLoginMethodOption],
) -> anyhow::Result<(Vec<String>, bool, Option<String>)> {
    let pool = slot
        .strip_prefix("hermes:")
        .filter(|p| !p.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Unsupported Hermes login method"))?;
    if !is_safe_hermes_token(pool, true) || pool == "default" {
        anyhow::bail!("Unsupported Hermes login method");
    }
    let kind = match isolation {
        AccountIsolationKind::EnvDir => "oauth",
        AccountIsolationKind::ApiKey => "api-key",
        _ => anyhow::bail!("Unsupported Hermes login method"),
    };

    let (accepts_code, requires_plugin) = if !discovered.is_empty() {
        let matched = discovered
            .iter()
            .find(|m| m.id == pool && m.isolation_kind == isolation)
            .ok_or_else(|| {
                anyhow::anyhow!("Hermes provider `{pool}` does not support {kind} sign-in")
            })?;
        (matched.accepts_code_input, matched.requires_plugin.clone())
    } else {
        // Fallback for older Hermes builds / unit test mocks that do not implement
        // `--print-runtime-command`: validate strict token safety while disallowing flags/spaces.
        if pool.contains(':') && !pool.starts_with("custom:") {
            anyhow::bail!("Unsupported Hermes login method");
        }
        (isolation == AccountIsolationKind::ApiKey, None)
    };

    Ok((
        vec![
            "auth".into(),
            "add".into(),
            pool.to_string(),
            "--type".into(),
            kind.into(),
            "--no-browser".into(),
        ],
        accepts_code,
        requires_plugin,
    ))
}

pub(super) async fn prepare_login(
    home: &Path,
    slot: &str,
    isolation: AccountIsolationKind,
    cached_methods: &[ProviderLoginMethodOption],
) -> anyhow::Result<HermesLoginLaunch> {
    let program = resolve_standard_hermes_program(home)?;

    // Use cached dynamic catalog if present; refresh once on cache miss or newly installed plugin.
    let mut discovered = cached_methods.to_vec();
    let pool = slot.strip_prefix("hermes:").unwrap_or_default();
    let has_cached_match = discovered
        .iter()
        .any(|m| m.id == pool && m.isolation_kind == isolation);
    if discovered.is_empty() || !has_cached_match {
        let fresh = discover_login_methods(home).await;
        if !fresh.is_empty() {
            discovered = fresh;
        }
    }

    let (auth_args, accepts_code, requires_plugin) =
        resolve_login_args(slot, isolation, &discovered)?;

    let is_api_key = isolation == AccountIsolationKind::ApiKey;
    let mut env_overrides = vec![("PYTHONUNBUFFERED".into(), "1".into())];
    if !is_api_key {
        // Prevent Hermes OAuth flows (e.g. Anthropic PKCE) from spawning a duplicate server-side
        // browser window when Orbit Desktop already opens the captured auth URL cleanly.
        env_overrides.push(("BROWSER".into(), "lynx".into()));
    }

    // For API-key and piped-code sign-ins (e.g. OpenRouter headless PKCE), wrap Hermes's published
    // runtime command so Python's `getpass.getpass()` always reads piped stdin cleanly without
    // hanging on `/dev/tty` or Windows console buffers.
    let pipe_stdin = is_api_key || accepts_code;
    let (launch_program, launch_args) = if pipe_stdin
        && let Some((python_exe, bootstrap_prefix)) = probe_hermes_runtime_command(&program).await
    {
        let script = format!("{bootstrap_prefix}{HERMES_STDIN_SAFE_MAIN_PY}");
        let mut full_args = vec!["-I".into(), "-c".into(), script];
        full_args.extend(auth_args);
        (python_exe, full_args)
    } else {
        (program, auth_args)
    };

    Ok(HermesLoginLaunch {
        program: launch_program,
        args: launch_args,
        env_overrides,
        initial_needs_code: is_api_key,
        pipe_stdin,
        requires_plugin,
    })
}

/// Parses `hermes auth list` output into Orbit `ProviderAccountSlot` entries (`provider = Acp`,
/// `slot_id = "hermes:<provider>:<cred_id>"`) without ever touching raw secrets or token files.
pub(crate) fn parse_hermes_auth_list(stdout: &str) -> Vec<ProviderAccountSlot> {
    let mut out = Vec::new();
    let mut current_provider: Option<String> = None;

    for raw_line in stdout.lines() {
        let trimmed_end = raw_line.trim_end();
        if trimmed_end.is_empty() {
            continue;
        }
        // Header lines start at column 0, e.g. `openai-codex (2 credentials):`
        if !raw_line.starts_with(char::is_whitespace) {
            current_provider = parse_provider_header(trimmed_end);
            continue;
        }
        let Some(ref provider) = current_provider else {
            continue;
        };
        let trimmed = trimmed_end.trim();
        let Some(after_hash) = trimmed.strip_prefix('#') else {
            continue;
        };
        let digits_len = after_hash
            .bytes()
            .take_while(|b| b.is_ascii_digit())
            .count();
        if digits_len == 0 {
            continue;
        }
        let rest = after_hash[digits_len..].trim_start();
        let Some((before_id, after_id)) = rest.split_once(" id=") else {
            continue;
        };
        let before_id = before_id.trim_end();
        let (label_raw, auth_type_str) = match before_id.rsplit_once(char::is_whitespace) {
            Some((lbl, kind)) => (lbl.trim(), kind.trim()),
            None => ("", before_id.trim()),
        };
        let mut after_tokens = after_id.split_whitespace();
        let Some(cred_id) = after_tokens.next() else {
            continue;
        };
        if !is_safe_hermes_token(cred_id, false) {
            continue;
        }
        let rest_after_id = after_id[cred_id.len()..].trim();
        let priority = rest_after_id
            .split_whitespace()
            .find_map(|tok| tok.strip_prefix("priority=")?.parse::<u32>().ok())
            .unwrap_or(0);
        let is_active = rest_after_id.trim_end().ends_with('←');
        let lower_tail = rest_after_id.to_ascii_lowercase();
        let auth_state = if lower_tail.contains("signed out")
            || lower_tail.contains("re-auth may be required")
            || lower_tail.contains("left rotation")
        {
            AccountSlotAuthState::AuthRequired
        } else if lower_tail.contains("exhausted")
            || lower_tail.contains("rate limited")
            || lower_tail.contains("quota")
        {
            AccountSlotAuthState::Exhausted
        } else if lower_tail.contains("cooling down") {
            AccountSlotAuthState::Cooldown
        } else {
            AccountSlotAuthState::Ready
        };
        let isolation_kind = if auth_type_str.eq_ignore_ascii_case("oauth") {
            AccountIsolationKind::EnvDir
        } else {
            AccountIsolationKind::ApiKey
        };
        let label = if label_raw.is_empty() {
            cred_id.to_string()
        } else {
            label_raw.to_string()
        };
        let slot_id = format!("hermes:{provider}:{cred_id}");
        // Deterministic priority-encoded timestamp avoids spurious snapshot churn while letting UI
        // preserve Hermes's exact priority order within each provider pool.
        let created_at = DateTime::<Utc>::UNIX_EPOCH + Duration::seconds(i64::from(priority));
        out.push(ProviderAccountSlot {
            slot_id: slot_id.clone(),
            provider: ProviderKind::Acp,
            label,
            isolation_kind,
            account_email: None,
            is_system_default: false,
            principal_hash: Some(slot_id),
            is_default: is_active,
            auth_state,
            cooldown_until: None,
            created_at,
            last_used_at: None,
        });
    }

    out
}

fn parse_provider_header(line: &str) -> Option<String> {
    let without_colon = line.strip_suffix(':')?;
    let (prov_part, paren_part) = without_colon.split_once(" (")?;
    if !paren_part.ends_with("credential)") && !paren_part.ends_with("credentials)") {
        return None;
    }
    let provider = prov_part.trim();
    is_safe_hermes_token(provider, true).then(|| provider.to_string())
}

/// Inspect the host's Hermes credential pools via `hermes auth list`. Returns empty when Hermes
/// is not installed or uses a non-standard ACP override.
pub(crate) async fn list_credentials(home: &Path) -> Vec<ProviderAccountSlot> {
    let Ok(output) = run_hermes_auth_command(home, &["auth", "list"]).await else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    parse_hermes_auth_list(&stdout)
}

/// Promote a pooled Hermes credential (`hermes:<provider>:<cred_id>`) to priority `0` (active).
pub(crate) async fn set_active_credential(home: &Path, slot_id: &str) -> anyhow::Result<()> {
    let (provider, cred_id) = parse_hermes_slot_target(slot_id)?;
    let Some(cred_id) = cred_id else {
        anyhow::bail!("Hermes credential id is required to switch active login");
    };
    let output =
        run_hermes_auth_command(home, &["auth", "priority", &provider, &cred_id, "0"]).await?;
    if !output.status.success() {
        anyhow::bail!(
            "Failed to switch active Hermes credential for `{provider}` (exit {})",
            output.status
        );
    }
    Ok(())
}

/// Remove one pooled Hermes credential (`hermes:<provider>:<cred_id>`) or log out a whole pool
/// (`hermes:<provider>`).
pub(crate) async fn remove_credential(home: &Path, slot_id: &str) -> anyhow::Result<()> {
    let (provider, cred_id) = parse_hermes_slot_target(slot_id)?;
    let output = match cred_id.as_deref() {
        Some(cid) => run_hermes_auth_command(home, &["auth", "remove", &provider, cid]).await?,
        None => run_hermes_auth_command(home, &["auth", "logout", &provider]).await?,
    };
    if !output.status.success() {
        anyhow::bail!(
            "Failed to remove Hermes credential for `{provider}` (exit {})",
            output.status
        );
    }
    Ok(())
}

fn parse_loopback_http_target(raw_url: &str) -> Option<LoopbackCallbackTarget> {
    let cleaned = raw_url.trim_end_matches(['.', ',', ')', ']', ';', '"']);
    let parsed = reqwest::Url::parse(cleaned).ok()?;
    if parsed.scheme() != "http" {
        return None;
    }
    if !matches!(parsed.host_str(), Some("127.0.0.1" | "localhost" | "[::1]")) {
        return None;
    }
    let port = parsed.port()?;
    if port < 1024 {
        return None;
    }
    let path = parsed.path().to_string();
    if path.is_empty() || !path.starts_with('/') {
        return None;
    }
    Some(LoopbackCallbackTarget { port, path })
}

pub(super) fn extract_loopback_from_auth_url(auth_url: &str) -> Option<LoopbackCallbackTarget> {
    let parsed = reqwest::Url::parse(auth_url).ok()?;
    for (k, v) in parsed.query_pairs() {
        if matches!(k.as_ref(), "redirect_uri" | "callback_url")
            && let Some(target) = parse_loopback_http_target(v.as_ref())
        {
            return Some(target);
        }
    }
    None
}

fn is_valid_oauth_browser_url(raw: &str) -> bool {
    if raw.contains(char::is_whitespace) || raw.chars().any(char::is_control) {
        return false;
    }
    let Ok(parsed) = reqwest::Url::parse(raw) else {
        return false;
    };
    if parsed.scheme() != "https" {
        return false;
    }
    let Some(host) = parsed.host_str() else {
        return false;
    };
    // Never mistake Hermes documentation links for an OAuth consent URL.
    if host.eq_ignore_ascii_case("hermes-agent.nousresearch.com") {
        return false;
    }
    !host.is_empty() && host.contains('.')
}

fn sanitize_safe_error_line(clean: &str) -> Option<String> {
    let trimmed = clean.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    // Never forward URL-bearing error lines (guards against secret/key reflection in URLs).
    if lower.contains("http://") || lower.contains("https://") {
        return None;
    }
    let is_error_line = lower.starts_with("login failed:")
        || lower.starts_with("unknown provider ")
        || lower.starts_with("error:")
        || lower.starts_with("no api key provided")
        || lower.starts_with("token exchange failed")
        || lower.starts_with("no access token")
        || lower.starts_with("no code entered")
        || lower.starts_with("authorization failed")
        || lower.starts_with("✗")
        || lower.starts_with("❌")
        || lower.contains("moved out of core into the")
        || lower.contains("is on the free tier");
    if !is_error_line {
        return None;
    }
    Some(truncate_chars(trimmed, 240))
}

fn extract_safe_error_from_text(text: &str) -> Option<String> {
    text.lines()
        .rev()
        .map(strip_ansi_escapes)
        .find_map(|line| sanitize_safe_error_line(&line))
}

/// Generic, secret-safe parser for Hermes OAuth & API-key subprocess output.
///
/// Works dynamically across every built-in and plugin Hermes OAuth flow (`auth_device_flow.py`,
/// `auth_oauth_pkce_plugin.py`, Codex, OpenRouter, Anthropic, Google AI Ultra, xAI, MiniMax,
/// and future plugins) without leaking arbitrary subprocess output or API keys.
pub(super) fn parse_output_line(
    isolation: AccountIsolationKind,
    raw_line: &str,
) -> HermesLineParse {
    let stripped = strip_ansi_escapes(raw_line);
    let line = stripped.trim();
    if line.is_empty() {
        return HermesLineParse::default();
    }

    if isolation == AccountIsolationKind::ApiKey {
        return HermesLineParse {
            safe_error: sanitize_safe_error_line(line),
            ..Default::default()
        };
    }

    let mut parsed = HermesLineParse::default();
    let lower = line.to_ascii_lowercase();

    // Skip documentation/informational prefixes that print non-auth URLs.
    let is_informational_url_line = lower.starts_with("docs:")
        || lower.starts_with("provider docs:")
        || lower.starts_with("ssh/jump-box guide:")
        || lower.starts_with("portal:")
        || lower.starts_with("manage connected apps");

    if !is_informational_url_line {
        // 1. Device-code flows (`auth_device_flow.py`): `1. Open: https://...`
        if let Some(candidate) = line.strip_prefix("1. Open: ") {
            if is_valid_oauth_browser_url(candidate) {
                parsed.auth_url = Some(candidate.to_string());
            }
        } else if line.starts_with("https://") && is_valid_oauth_browser_url(line) {
            // 2. Standalone indented auth URL (`auth_oauth_pkce_plugin.py`, Codex, OpenRouter, Anthropic)
            parsed.auth_url = Some(line.to_string());
        }
    }

    if let Some(ref url) = parsed.auth_url {
        parsed.loopback_callback = extract_loopback_from_auth_url(url);
    }

    // Detect loopback callback listener line (`Waiting for callback on http://127.0.0.1:<port><path>...`)
    if parsed.loopback_callback.is_none()
        && lower.contains("callback on http://")
        && let Some(idx) = line.find("http://")
        && let Some(token) = line[idx..].split_whitespace().next()
    {
        parsed.loopback_callback = parse_loopback_http_target(token);
    }

    // Device code (`2. If prompted, enter code: XXXX-XXXX` or standalone Codex code)
    if let Some(code) = line.strip_prefix("2. If prompted, enter code: ") {
        let code = code.trim();
        if (4..=24).contains(&code.len())
            && code.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
        {
            parsed.device_code = Some(code.to_string());
        }
    } else if parsed.auth_url.is_none() {
        parsed.device_code = super::parse_device_code_from_line(line);
    }

    // Manual authorization code prompt (e.g. Anthropic PKCE, OpenRouter headless)
    if lower.contains("paste it below")
        || lower.contains("authorization code:")
        || lower.contains("paste the code")
        || lower.contains("paste the authorization code")
    {
        parsed.asks_code_input = true;
    }

    parsed.safe_error = sanitize_safe_error_line(line);
    parsed
}

/// Validate a user-pasted or relayed localhost callback URL against this session's exact captured
/// loopback target and return canonical `(ipv4_url, ipv6_url)` loopback delivery targets.
pub(super) fn validate_loopback_callback_urls(
    target: &LoopbackCallbackTarget,
    submitted: &str,
) -> anyhow::Result<(String, String)> {
    let parsed = reqwest::Url::parse(submitted.trim())
        .map_err(|_| anyhow::anyhow!("Invalid callback URL"))?;
    if parsed.scheme() != "http"
        || !matches!(parsed.host_str(), Some("127.0.0.1" | "localhost" | "[::1]"))
        || parsed.port() != Some(target.port)
        || parsed.path() != target.path
    {
        anyhow::bail!("Callback URL does not match this sign-in session's local callback endpoint");
    }
    let query = parsed
        .query()
        .filter(|q| !q.is_empty())
        .ok_or_else(|| anyhow::anyhow!("Callback URL is missing OAuth query parameters"))?;
    Ok((
        format!("http://127.0.0.1:{}{}?{}", target.port, target.path, query),
        format!("http://[::1]:{}{}?{}", target.port, target.path, query),
    ))
}

/// Validate a user-pasted localhost callback URL against this session's exact captured
/// loopback target and return the canonical `http://127.0.0.1:<port><path>?<query>` URL.
#[cfg(test)]
pub(super) fn validate_loopback_callback_submission(
    target: &LoopbackCallbackTarget,
    submitted: &str,
) -> anyhow::Result<String> {
    validate_loopback_callback_urls(target, submitted).map(|(v4, _)| v4)
}

#[cfg(test)]
mod tests {
    use super::*;
    use AccountIsolationKind::{ApiKey, EnvDir};

    fn sample_catalog() -> Vec<ProviderLoginMethodOption> {
        vec![
            ProviderLoginMethodOption {
                id: "openai-codex".into(),
                label: "ChatGPT or Codex Subscription".into(),
                isolation_kind: EnvDir,
                accepts_code_input: false,
                requires_plugin: None,
                is_custom: false,
            },
            ProviderLoginMethodOption {
                id: "nous".into(),
                label: "Nous Research".into(),
                isolation_kind: EnvDir,
                accepts_code_input: false,
                requires_plugin: None,
                is_custom: false,
            },
            ProviderLoginMethodOption {
                id: "google-ai-ultra".into(),
                label: "Google AI Ultra plan".into(),
                isolation_kind: EnvDir,
                accepts_code_input: true,
                requires_plugin: Some("google".into()),
                is_custom: false,
            },
            ProviderLoginMethodOption {
                id: "anthropic".into(),
                label: "Anthropic".into(),
                isolation_kind: EnvDir,
                accepts_code_input: true,
                requires_plugin: None,
                is_custom: false,
            },
            ProviderLoginMethodOption {
                id: "openrouter".into(),
                label: "OpenRouter".into(),
                isolation_kind: ApiKey,
                accepts_code_input: true,
                requires_plugin: None,
                is_custom: false,
            },
            ProviderLoginMethodOption {
                id: "gemini".into(),
                label: "Gemini API key".into(),
                isolation_kind: ApiKey,
                accepts_code_input: true,
                requires_plugin: Some("google".into()),
                is_custom: false,
            },
            ProviderLoginMethodOption {
                id: "custom:lumina".into(),
                label: "LUMINA Opus 5.5".into(),
                isolation_kind: ApiKey,
                accepts_code_input: true,
                requires_plugin: None,
                is_custom: true,
            },
        ]
    }

    #[test]
    fn dynamic_catalog_validates_all_discovered_providers_and_rejects_mismatches() {
        assert!(
            HERMES_STDIN_SAFE_MAIN_PY.contains("\n    line = _o_sys.stdin.readline()\n"),
            "HERMES_STDIN_SAFE_MAIN_PY must preserve Python indentation"
        );
        let catalog = sample_catalog();

        let (codex_args, codex_code, codex_plugin) =
            resolve_login_args("hermes:openai-codex", EnvDir, &catalog).expect("codex oauth");
        assert_eq!(
            codex_args,
            [
                "auth",
                "add",
                "openai-codex",
                "--type",
                "oauth",
                "--no-browser"
            ]
        );
        assert!(!codex_code);
        assert_eq!(codex_plugin, None);

        let (google_args, google_code, google_plugin) =
            resolve_login_args("hermes:google-ai-ultra", EnvDir, &catalog).expect("google oauth");
        assert_eq!(
            google_args,
            [
                "auth",
                "add",
                "google-ai-ultra",
                "--type",
                "oauth",
                "--no-browser"
            ]
        );
        assert!(google_code);
        assert_eq!(google_plugin.as_deref(), Some("google"));

        let (gemini_args, gemini_code, gemini_plugin) =
            resolve_login_args("hermes:gemini", ApiKey, &catalog).expect("gemini key");
        assert_eq!(
            gemini_args,
            ["auth", "add", "gemini", "--type", "api-key", "--no-browser"]
        );
        assert!(gemini_code);
        assert_eq!(gemini_plugin.as_deref(), Some("google"));

        let (custom_args, _, _) =
            resolve_login_args("hermes:custom:lumina", ApiKey, &catalog).expect("custom key");
        assert_eq!(custom_args[2], "custom:lumina");

        for invalid in [
            "default",
            "hermes:--help",
            "hermes:openrouter",
            "hermes:nous --browser",
            "hermes:../evil",
        ] {
            assert!(
                resolve_login_args(invalid, EnvDir, &catalog).is_err(),
                "must reject `{invalid}` for EnvDir"
            );
        }
        assert!(resolve_login_args("hermes:openai-codex", ApiKey, &catalog).is_err());
        assert!(resolve_login_args("hermes:unknown-pool", ApiKey, &catalog).is_err());
    }

    #[test]
    fn generic_oauth_parser_handles_all_hermes_flows_and_redacts_secrets() {
        // Codex device code
        let codex_url = parse_output_line(EnvDir, "     https://auth.openai.com/codex/device");
        assert_eq!(
            codex_url.auth_url.as_deref(),
            Some("https://auth.openai.com/codex/device")
        );
        let codex_code = parse_output_line(EnvDir, "  \x1b[94mV74I-OQZMY\x1b[0m");
        assert_eq!(codex_code.device_code.as_deref(), Some("V74I-OQZMY"));

        // Nous / xAI / MiniMax device flow
        let xai_url = parse_output_line(
            EnvDir,
            "  1. Open: https://accounts.x.ai/oauth2/device?user_code=CZJX-7MPW",
        );
        assert_eq!(
            xai_url.auth_url.as_deref(),
            Some("https://accounts.x.ai/oauth2/device?user_code=CZJX-7MPW")
        );
        let xai_code = parse_output_line(EnvDir, "  2. If prompted, enter code: CZJX-7MPW");
        assert_eq!(xai_code.device_code.as_deref(), Some("CZJX-7MPW"));

        // Google AI Ultra PKCE + loopback callback
        let google_url = parse_output_line(
            EnvDir,
            "  https://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=http%3A%2F%2F127.0.0.1%3A42823%2Foauth2callback&state=xyz",
        );
        assert!(
            google_url
                .auth_url
                .as_deref()
                .is_some_and(|u| u.starts_with("https://accounts.google.com/o/oauth2/v2/auth?"))
        );
        assert_eq!(
            google_url.loopback_callback,
            Some(LoopbackCallbackTarget {
                port: 42823,
                path: "/oauth2callback".into(),
            })
        );

        // OpenRouter PKCE + docs line ignored
        let or_url = parse_output_line(
            EnvDir,
            "  https://openrouter.ai/auth?callback_url=http%3A%2F%2F127.0.0.1%3A40467%2Fcallback%2Fnonce123",
        );
        assert_eq!(
            or_url.loopback_callback,
            Some(LoopbackCallbackTarget {
                port: 40467,
                path: "/callback/nonce123".into(),
            })
        );
        let or_docs = parse_output_line(
            EnvDir,
            "Docs: https://openrouter.ai/docs/guides/overview/auth/oauth",
        );
        assert!(or_docs.auth_url.is_none());

        // Anthropic PKCE + manual code prompt
        let anth_url = parse_output_line(
            EnvDir,
            "  https://claude.ai/oauth/authorize?code=true&client_id=abc",
        );
        assert!(anth_url.auth_url.is_some());
        let anth_prompt = parse_output_line(
            EnvDir,
            "After authorizing, you'll see a code. Paste it below.",
        );
        assert!(anth_prompt.asks_code_input);

        // Secret-bearing error URLs MUST be ignored in both ApiKey and OAuth modes
        assert_eq!(
            parse_output_line(ApiKey, "error: https://example.org/sk-secret"),
            HermesLineParse::default()
        );
        assert!(
            parse_output_line(EnvDir, "error: https://example.org/secret")
                .auth_url
                .is_none()
        );
        assert!(
            parse_output_line(EnvDir, "error: https://example.org/secret")
                .safe_error
                .is_none()
        );

        // Safe actionable errors are surfaced cleanly
        let err = parse_output_line(
            EnvDir,
            "Login failed: Qwen CLI credentials not found. Pick an API-key provider instead.",
        );
        assert!(
            err.safe_error
                .as_deref()
                .is_some_and(|e| e.starts_with("Login failed:"))
        );
    }

    #[test]
    fn loopback_callback_validation_blocks_ssrf() {
        let target = LoopbackCallbackTarget {
            port: 42823,
            path: "/oauth2callback".into(),
        };
        let ok = validate_loopback_callback_submission(
            &target,
            "http://localhost:42823/oauth2callback?code=abc&state=xyz",
        )
        .expect("matching localhost callback");
        assert_eq!(
            ok,
            "http://127.0.0.1:42823/oauth2callback?code=abc&state=xyz"
        );

        for bad in [
            "http://127.0.0.1:9999/oauth2callback?code=abc",
            "http://127.0.0.1:42823/other?code=abc",
            "http://169.254.169.254:42823/oauth2callback?code=abc",
            "https://127.0.0.1:42823/oauth2callback?code=abc",
            "http://127.0.0.1:42823/oauth2callback",
            "not-a-url",
        ] {
            assert!(
                validate_loopback_callback_submission(&target, bad).is_err(),
                "must reject `{bad}`"
            );
        }
    }

    #[test]
    fn parse_hermes_auth_list_parses_pools_active_marker_and_states() {
        let sample = r#"openai-codex (2 credentials):
  #1  hermes-wechat        oauth   id=01c227 priority=0 device_code ←
  #2  My Work Account      oauth   id=43bd2b priority=1 device_code (exhausted)
openrouter (1 credential):
  #1  primary-key          api_key id=99aa11 priority=0 env ←
anthropic (2 credentials):
  #1  expired-key          api_key id=dead01 priority=0 (signed out; re-auth may be required)
  #2  backup-key           api_key id=beef02 priority=1 (cooling down)
nous: Free tier · nous-hermes-3
"#;
        let slots = parse_hermes_auth_list(sample);
        assert_eq!(slots.len(), 5);

        assert_eq!(slots[0].slot_id, "hermes:openai-codex:01c227");
        assert_eq!(slots[0].provider, ProviderKind::Acp);
        assert_eq!(slots[0].label, "hermes-wechat");
        assert_eq!(slots[0].isolation_kind, EnvDir);
        assert!(slots[0].is_default);
        assert_eq!(slots[0].auth_state, AccountSlotAuthState::Ready);
        assert_eq!(slots[0].created_at, DateTime::<Utc>::UNIX_EPOCH);

        assert_eq!(slots[1].slot_id, "hermes:openai-codex:43bd2b");
        assert_eq!(slots[1].label, "My Work Account");
        assert!(!slots[1].is_default);
        assert_eq!(slots[1].auth_state, AccountSlotAuthState::Exhausted);
        assert_eq!(
            slots[1].created_at,
            DateTime::<Utc>::UNIX_EPOCH + Duration::seconds(1)
        );

        assert_eq!(slots[2].slot_id, "hermes:openrouter:99aa11");
        assert_eq!(slots[2].isolation_kind, ApiKey);
        assert!(slots[2].is_default);
        assert_eq!(slots[2].auth_state, AccountSlotAuthState::Ready);

        assert_eq!(slots[3].slot_id, "hermes:anthropic:dead01");
        assert_eq!(slots[3].auth_state, AccountSlotAuthState::AuthRequired);

        assert_eq!(slots[4].slot_id, "hermes:anthropic:beef02");
        assert_eq!(slots[4].auth_state, AccountSlotAuthState::Cooldown);
    }

    #[test]
    fn parse_hermes_slot_target_validates_pools_and_rejects_unsafe_tokens() {
        assert_eq!(
            parse_hermes_slot_target("hermes:openai-codex:01c227").expect("cred"),
            ("openai-codex".to_string(), Some("01c227".to_string()))
        );
        assert_eq!(
            parse_hermes_slot_target("hermes:openai-codex").expect("pool"),
            ("openai-codex".to_string(), None)
        );
        assert_eq!(
            parse_hermes_slot_target("hermes:custom:lumina:abc123").expect("custom cred"),
            ("custom:lumina".to_string(), Some("abc123".to_string()))
        );
        assert_eq!(
            parse_hermes_slot_target("hermes:custom:lumina").expect("custom pool"),
            ("custom:lumina".to_string(), None)
        );

        for invalid in [
            "default",
            "hermes:",
            "hermes:--help",
            "hermes:openai-codex:--force",
            "hermes:openai-codex:bad id",
            "hermes:../evil:123",
            "hermes:openai-codex:a:b",
        ] {
            assert!(
                parse_hermes_slot_target(invalid).is_err(),
                "must reject `{invalid}`"
            );
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn hermes_credential_pool_list_switch_and_remove() {
        use crate::account_slots::AccountSlotsManager;
        use std::os::unix::fs::PermissionsExt;

        let Some(root) = std::env::var_os("ORBIT_TEST_HERMES_POOL_ROOT") else {
            let root = tempfile::tempdir().expect("isolated home");
            let bin = root.path().join("hermes");
            std::fs::write(
                &bin,
                r#"#!/bin/sh
set -eu
state="$HOME/state"
if [ ! -f "$state" ]; then
    echo "active=01c227,has_43bd2b=1,has_pool=1" > "$state"
fi
case "$*" in
    "auth list")
        read -r cur < "$state"
        case "$cur" in
            *has_pool=0*) exit 0 ;;
        esac
        case "$cur" in
            *has_43bd2b=1*)
                echo "openai-codex (2 credentials):"
                case "$cur" in
                    *active=43bd2b*)
                        echo "  #1  device_code          oauth   id=43bd2b priority=0 device_code ←"
                        echo "  #2  hermes-wechat        oauth   id=01c227 priority=1 device_code"
                        ;;
                    *)
                        echo "  #1  hermes-wechat        oauth   id=01c227 priority=0 device_code ←"
                        echo "  #2  device_code          oauth   id=43bd2b priority=1 device_code"
                        ;;
                esac
                ;;
            *)
                echo "openai-codex (1 credential):"
                echo "  #1  hermes-wechat        oauth   id=01c227 priority=0 device_code ←"
                ;;
        esac
        ;;
    "auth priority openai-codex 43bd2b 0")
        echo "active=43bd2b,has_43bd2b=1,has_pool=1" > "$state"
        ;;
    "auth remove openai-codex 43bd2b")
        echo "active=01c227,has_43bd2b=0,has_pool=1" > "$state"
        ;;
    "auth logout openai-codex")
        echo "active=none,has_43bd2b=0,has_pool=0" > "$state"
        ;;
    *) exit 2 ;;
esac
"#,
            )
            .expect("write fake hermes");
            std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).expect("chmod");
            let status = std::process::Command::new(std::env::current_exe().expect("test exe"))
                .args([
                    "--exact",
                    "account_login::hermes::tests::hermes_credential_pool_list_switch_and_remove",
                ])
                .env("ORBIT_TEST_HERMES_POOL_ROOT", root.path())
                .env("HOME", root.path())
                .env("PATH", root.path())
                .status()
                .expect("run child");
            assert!(status.success());
            return;
        };

        let home = Path::new(&root);
        let mgr = AccountSlotsManager::open(home).expect("open slots");
        assert!(mgr.refresh_hermes_credentials().await);

        let initial: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        assert_eq!(initial.len(), 2);
        assert_eq!(initial[0].slot_id, "hermes:openai-codex:01c227");
        assert!(initial[0].is_default);
        assert_eq!(initial[1].slot_id, "hermes:openai-codex:43bd2b");
        assert!(!initial[1].is_default);

        // Switch active credential to 43bd2b
        mgr.set_default_slot(ProviderKind::Acp, "hermes:openai-codex:43bd2b")
            .await
            .expect("switch active");
        let after_switch: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        let switched = after_switch
            .iter()
            .find(|s| s.slot_id == "hermes:openai-codex:43bd2b")
            .expect("43bd2b");
        let previous = after_switch
            .iter()
            .find(|s| s.slot_id == "hermes:openai-codex:01c227")
            .expect("01c227");
        assert!(switched.is_default);
        assert_eq!(switched.created_at, DateTime::<Utc>::UNIX_EPOCH);
        assert!(!previous.is_default);
        assert_eq!(
            previous.created_at,
            DateTime::<Utc>::UNIX_EPOCH + Duration::seconds(1)
        );

        // Remove single credential 43bd2b
        mgr.delete_slot(ProviderKind::Acp, "hermes:openai-codex:43bd2b")
            .await
            .expect("remove single");
        let after_remove: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        assert_eq!(after_remove.len(), 1);
        assert_eq!(after_remove[0].slot_id, "hermes:openai-codex:01c227");

        // Logout whole pool
        mgr.delete_slot(ProviderKind::Acp, "hermes:openai-codex")
            .await
            .expect("logout pool");
        let after_logout: Vec<_> = mgr
            .list_effective_slots()
            .await
            .into_iter()
            .filter(|s| s.provider == ProviderKind::Acp && s.slot_id.starts_with("hermes:"))
            .collect();
        assert!(after_logout.is_empty());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn hermes_login_and_cli_update() {
        use crate::account_login::{AccountLoginManager, AccountSlotsManager, DaemonBroadcast};
        use orbit_protocol::{AccountLoginSessionStatus, ProviderKind};
        use std::os::unix::fs::PermissionsExt;
        use tokio::sync::broadcast;

        // Exercise real PATH resolution without changing the parent test process environment.
        let Some(root) = std::env::var_os("ORBIT_TEST_HERMES_ROOT") else {
            let root = tempfile::tempdir().expect("isolated home");
            let bin = root.path().join("hermes");
            std::fs::write(&bin, r#"#!/bin/sh
set -eu
case "$*" in
    "--version")
        if test -f "$HOME/upgraded"; then echo 'Hermes Agent v1.1.0'; else echo 'Hermes Agent v1.0.0'; fi ;;
    "update --check")
        if test -f "$HOME/upgraded"; then echo '✓ Up to date with the latest release (v1.1.0).'; else echo 'Update available: v1.1.0'; fi ;;
    "update --yes")
        echo yes >> "$HOME/upgraded" ;;
    "auth add openrouter --type api-key --no-browser")
        read -r key
        test "$key" = "test-only-key"
        echo "error: https://example.org/$key" ;;
    "acp")
        read -r init
        echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}'
        read -r session
        echo '{"jsonrpc":"2.0","id":2,"result":{"models":{"availableModels":[{"modelId":"openrouter:test"}]}}}' ;;
    *) exit 2 ;;
esac
"#).expect("fixture");
            std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).expect("chmod");
            let status = std::process::Command::new(std::env::current_exe().expect("test binary"))
                .args([
                    "--exact",
                    "account_login::hermes::tests::hermes_login_and_cli_update",
                ])
                .env("ORBIT_TEST_HERMES_ROOT", root.path())
                .env("HOME", root.path())
                .env("PATH", root.path())
                .status()
                .expect("child test");
            assert!(status.success());
            assert_eq!(
                std::fs::read_to_string(root.path().join("upgraded")).expect("one update"),
                "yes\n"
            );
            return;
        };
        let home = Path::new(&root);
        assert_eq!(
            orbit_providers::resolve_acp_agent_command("hermes"),
            Some(home.join("hermes"))
        );
        let list = orbit_providers::inspect_cli_harnesses(home, false).await;
        assert!(
            list.iter()
                .any(|h| h.harness_id == "acp:hermes" && h.can_update)
        );
        let report = orbit_providers::update_cli_harnesses(
            home,
            &["hermes".into(), "acp:hermes".into()],
            false,
        )
        .await;
        assert_eq!(report.upgraded_count, 1);
        assert_eq!(report.results[0].new_version.as_deref(), Some("1.1.0"));

        // Second update must hit fast `--check` preflight and skip `update --yes` completely.
        let second = orbit_providers::update_cli_harnesses(home, &["hermes".into()], false).await;
        assert_eq!(second.up_to_date_count, 1);

        let manager = AccountLoginManager::new(home);
        let slots = AccountSlotsManager::open(home).expect("open test accounts");
        let (tx, mut rx) = broadcast::channel(8);
        let session = manager
            .start_login(
                slots,
                tx,
                ProviderKind::Acp,
                Some("hermes:openrouter".into()),
                None,
                Some(ApiKey),
                true,
            )
            .await
            .expect("start login");
        assert!(session.needs_code_input);
        assert!(
            manager
                .submit_code(&session.session_id, "bad\nkey")
                .await
                .is_err()
        );
        manager
            .submit_code(&session.session_id, "test-only-key")
            .await
            .expect("submit");
        let mut completed = false;
        loop {
            match tokio::time::timeout(std::time::Duration::from_secs(8), rx.recv())
                .await
                .expect("timeout")
                .expect("event")
            {
                DaemonBroadcast::AccountLoginSessionUpdated(result) => {
                    assert!(
                        !serde_json::to_string(&result)
                            .expect("session")
                            .contains("test-only-key")
                    );
                    assert_eq!(result.status, AccountLoginSessionStatus::Completed);
                    completed = true;
                }
                DaemonBroadcast::AcpAgentsUpdated(agents) => {
                    assert!(completed);
                    let hermes = agents
                        .iter()
                        .find(|a| a.spec.id == "hermes")
                        .expect("Hermes");
                    assert_eq!(hermes.available_models[0].id, "openrouter:test");
                    break;
                }
                _ => {}
            }
        }
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn remote_loopback_callback_relay_completes_oauth_and_blocks_ssrf() {
        use crate::account_login::{AccountLoginManager, AccountSlotsManager, DaemonBroadcast};
        use orbit_protocol::{AccountLoginSessionStatus, ProviderKind};
        use std::os::unix::fs::PermissionsExt;
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;
        use tokio::sync::broadcast;

        let Some(root) = std::env::var_os("ORBIT_TEST_HERMES_LOOPBACK_ROOT") else {
            let root = tempfile::tempdir().expect("isolated home");
            let port_file = root.path().join("cb_port");
            let received_file = root.path().join("cb_received");
            let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
            let port = listener.local_addr().expect("addr").port();
            std::fs::write(&port_file, port.to_string()).expect("write port");

            let received_clone = received_file.clone();
            let server = tokio::spawn(async move {
                if let Ok((mut sock, _)) = listener.accept().await {
                    let mut buf = [0u8; 1024];
                    let n = sock.read(&mut buf).await.unwrap_or(0);
                    let req = String::from_utf8_lossy(&buf[..n]).to_string();
                    let _ = std::fs::write(&received_clone, req);
                    let _ = sock
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
                        .await;
                }
            });

            let bin = root.path().join("hermes");
            std::fs::write(
                &bin,
                format!(
                    r#"#!/bin/sh
set -eu
case "$*" in
    "auth add google-ai-ultra --type oauth --no-browser")
        echo "Open this URL to authorize Hermes with Google AI Ultra plan:"
        echo "  https://accounts.google.com/o/oauth2/v2/auth?client_id=test&redirect_uri=http%3A%2F%2F127.0.0.1%3A{port}%2Foauth2callback&state=st1"
        echo "Waiting for callback on http://127.0.0.1:{port}/oauth2callback (timeout 600s)..."
        i=0
        while [ ! -f "{}" ] && [ "$i" -lt 80 ]; do
            sleep 0.05
            i=$((i + 1))
        done
        test -f "{}"
        echo "Signed in to Google AI Ultra plan"
        ;;
    "auth list") exit 0 ;;
    "acp") exit 1 ;;
    *) exit 2 ;;
esac
"#,
                    received_file.display(),
                    received_file.display(),
                ),
            )
            .expect("write fake hermes");
            std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).expect("chmod");

            let status = tokio::process::Command::new(std::env::current_exe().expect("test exe"))
                .args([
                    "--exact",
                    "account_login::hermes::tests::remote_loopback_callback_relay_completes_oauth_and_blocks_ssrf",
                ])
                .env("ORBIT_TEST_HERMES_LOOPBACK_ROOT", root.path())
                .env("HOME", root.path())
                .env("PATH", format!("{}:/usr/bin:/bin", root.path().display()))
                .status()
                .await
                .expect("run child");
            let _ = tokio::time::timeout(StdDuration::from_secs(3), server).await;
            assert!(status.success());
            let req = std::fs::read_to_string(&received_file).expect("received callback");
            assert!(req.starts_with("GET /oauth2callback?code=real_code_123&state=st1 HTTP/"));
            return;
        };

        let home = Path::new(&root);
        let port: u16 = std::fs::read_to_string(home.join("cb_port"))
            .expect("port")
            .trim()
            .parse()
            .expect("u16");
        let manager = AccountLoginManager::new(home);
        let slots = AccountSlotsManager::open(home).expect("slots");
        let (tx, mut rx) = broadcast::channel(16);

        let session = manager
            .start_login(
                slots,
                tx,
                ProviderKind::Acp,
                Some("hermes:google-ai-ultra".into()),
                None,
                Some(EnvDir),
                true, // remote_mode = true enables loopback callback paste relay
            )
            .await
            .expect("start loopback oauth");
        assert!(
            session
                .auth_url
                .as_deref()
                .is_some_and(|u| u.starts_with("https://accounts.google.com/o/oauth2/v2/auth?"))
        );
        assert!(
            session.needs_code_input,
            "remote loopback PKCE must prompt for callback URL paste"
        );

        // SSRF / mismatched host or port MUST fail closed.
        assert!(
            manager
                .submit_code(
                    &session.session_id,
                    "http://169.254.169.254:80/oauth2callback?code=evil"
                )
                .await
                .is_err()
        );
        assert!(
            manager
                .submit_code(
                    &session.session_id,
                    &format!("http://127.0.0.1:{}/wrongpath?code=evil", port)
                )
                .await
                .is_err()
        );

        // Matching localhost callback URL relays cleanly to 127.0.0.1:<port><path>.
        manager
            .submit_code(
                &session.session_id,
                &format!("http://localhost:{port}/oauth2callback?code=real_code_123&state=st1"),
            )
            .await
            .expect("submit loopback callback");

        loop {
            match tokio::time::timeout(StdDuration::from_secs(6), rx.recv())
                .await
                .expect("timeout")
                .expect("broadcast")
            {
                DaemonBroadcast::AccountLoginSessionUpdated(s)
                    if s.status == AccountLoginSessionStatus::Completed =>
                {
                    break;
                }
                DaemonBroadcast::AccountLoginSessionUpdated(s)
                    if s.status == AccountLoginSessionStatus::Failed =>
                {
                    panic!("unexpected failure: {:?}", s.error);
                }
                _ => {}
            }
        }
    }

    /// Live end-to-end verification against the host's REAL `hermes` CLI inside an isolated
    /// `HERMES_HOME` (never modifies `~/.hermes`). Run explicitly with:
    /// `cargo test -p orbit-daemon live_real_hermes_e2e -- --ignored --nocapture`
    #[cfg(unix)]
    #[ignore]
    #[tokio::test]
    async fn live_real_hermes_e2e_all_dynamic_providers_and_cli_update() {
        use crate::account_login::{AccountLoginManager, AccountSlotsManager, DaemonBroadcast};
        use orbit_protocol::{AccountLoginSessionStatus, ProviderKind};
        use std::sync::Arc;
        use tokio::sync::broadcast;

        let Some(orbit_home_os) = std::env::var_os("ORBIT_LIVE_HERMES_TEST_HOME") else {
            let orbit_tmp = tempfile::tempdir().expect("orbit home");
            let hermes_tmp = tempfile::tempdir().expect("isolated HERMES_HOME");
            // Seed both a keyed `providers.<key>` entry and a legacy `custom_providers` entry
            // so live E2E verifies dynamic custom endpoint discovery + API-key pool roundtrip too.
            std::fs::write(
                hermes_tmp.path().join("config.yaml"),
                "providers:\n  myproxy:\n    name: My Proxy\n    base_url: https://proxy.example.test/v1\n    models:\n      - proxy-model-1\ncustom_providers:\n  - name: Legacy Local\n    base_url: http://127.0.0.1:8080/v1\n    models:\n      - local-m1\n",
            )
            .expect("write test config.yaml");
            let status = std::process::Command::new(std::env::current_exe().expect("test exe"))
                .args([
                    "--exact",
                    "--ignored",
                    "--nocapture",
                    "account_login::hermes::tests::live_real_hermes_e2e_all_dynamic_providers_and_cli_update",
                ])
                .env("ORBIT_LIVE_HERMES_TEST_HOME", orbit_tmp.path())
                .env("HERMES_HOME", hermes_tmp.path())
                .status()
                .expect("run live child");
            assert!(status.success(), "live real Hermes E2E failed");
            return;
        };

        let home = Path::new(&orbit_home_os);
        let slots = AccountSlotsManager::open(home).expect("open slots");
        let manager = AccountLoginManager::new(home);

        // 1. Dynamic discovery BEFORE installing google plugin
        let before = discover_login_methods(home).await;
        println!(
            "[live] discovered {} methods before google plugin install",
            before.len()
        );
        assert!(
            before.len() >= 15,
            "expected full dynamic Hermes catalog, got {}",
            before.len()
        );
        for expected in [
            ("openai-codex", EnvDir),
            ("nous", EnvDir),
            ("xai-oauth", EnvDir),
            ("minimax-oauth", EnvDir),
            ("openrouter", EnvDir),
            ("anthropic", EnvDir),
            ("google-ai-ultra", EnvDir),
            ("gemini", ApiKey),
            ("deepseek", ApiKey),
            ("openrouter", ApiKey),
            ("myproxy", ApiKey),
            ("custom:legacy-local", ApiKey),
        ] {
            assert!(
                before
                    .iter()
                    .any(|m| m.id == expected.0 && m.isolation_kind == expected.1),
                "missing dynamically discovered provider {:?} in {:?}",
                expected,
                before
                    .iter()
                    .map(|m| (&m.id, m.isolation_kind))
                    .collect::<Vec<_>>()
            );
        }
        assert!(
            before
                .iter()
                .find(|m| m.id == "google-ai-ultra")
                .and_then(|m| m.requires_plugin.as_deref())
                == Some("google"),
            "google-ai-ultra should advertise requires_plugin=google before install"
        );
        assert!(slots.refresh_hermes_credentials().await);

        // 2. Test EVERY OAuth flow LIVE (starting with google-ai-ultra to exercise auto-plugin install!)
        let oauth_cases: &[(&str, &str, bool, bool)] = &[
            (
                "google-ai-ultra",
                "https://accounts.google.com/o/oauth2/v2/auth?",
                false,
                true,
            ),
            ("openai-codex", "https://auth.openai.com/", true, false),
            ("nous", "https://portal.nousresearch.com/", true, false),
            ("xai-oauth", "https://accounts.x.ai/", true, false),
            ("minimax-oauth", "https://platform.minimax.io/", true, false),
            ("openrouter", "https://openrouter.ai/auth?", false, true),
            (
                "anthropic",
                "https://claude.ai/oauth/authorize?",
                false,
                true,
            ),
        ];
        for &(pool, url_prefix, expect_device_code, expect_code_input_remote) in oauth_cases {
            let (tx, mut rx) = broadcast::channel(16);
            let mut session = manager
                .start_login(
                    Arc::clone(&slots),
                    tx,
                    ProviderKind::Acp,
                    Some(format!("hermes:{pool}")),
                    None,
                    Some(EnvDir),
                    true,
                )
                .await
                .unwrap_or_else(|e| panic!("start_login failed for {pool}: {e}"));
            // Wait up to 10s for auth_url / device_code / asks_code_input to arrive
            let deadline = tokio::time::Instant::now() + StdDuration::from_secs(10);
            while session.auth_url.is_none()
                || (expect_device_code && session.device_code.is_none())
                || (expect_code_input_remote && !session.needs_code_input)
            {
                let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
                if rem.is_zero() {
                    break;
                }
                match tokio::time::timeout(rem, rx.recv()).await {
                    Ok(Ok(DaemonBroadcast::AccountLoginSessionUpdated(u)))
                        if u.session_id == session.session_id =>
                    {
                        session = u;
                        if matches!(
                            session.status,
                            AccountLoginSessionStatus::Failed
                                | AccountLoginSessionStatus::Completed
                        ) {
                            break;
                        }
                    }
                    _ => break,
                }
            }
            println!(
                "[live] OAuth {pool:16} -> status={:?} url={} code={:?} needs_input={} err={:?}",
                session.status,
                session.auth_url.as_deref().unwrap_or("-"),
                session.device_code,
                session.needs_code_input,
                session.error
            );
            assert!(
                session
                    .auth_url
                    .as_deref()
                    .is_some_and(|u| u.starts_with(url_prefix)),
                "OAuth {pool} missing expected auth URL prefix {url_prefix}: got {:?}",
                session
            );
            if expect_device_code {
                assert!(
                    session.device_code.is_some(),
                    "OAuth {pool} missing device code: {:?}",
                    session
                );
            }
            if expect_code_input_remote {
                assert!(
                    session.needs_code_input,
                    "OAuth {pool} expected needs_code_input=true in remote_mode: {:?}",
                    session
                );
            }
            let _ = manager
                .cancel_login(&slots, &broadcast::channel(4).0, &session.session_id)
                .await;
        }

        // 3. After google-ai-ultra auto-installed the official `google` plugin, dynamic discovery
        // must see google-ai-ultra & gemini directly in Hermes's provider_catalog (requires_plugin=None).
        let after = discover_login_methods(home).await;
        assert_eq!(
            after
                .iter()
                .find(|m| m.id == "google-ai-ultra")
                .and_then(|m| m.requires_plugin.as_deref()),
            None,
            "google-ai-ultra should no longer require plugin install"
        );
        assert_eq!(
            after
                .iter()
                .find(|m| m.id == "gemini")
                .and_then(|m| m.requires_plugin.as_deref()),
            None,
            "gemini should no longer require plugin install"
        );

        // 4. Test REAL API-key full roundtrips (start_login -> submit_code -> list -> priority -> remove)
        for &(pool, fake_key) in &[
            ("gemini", "AIzaSyLiveTestOnlyKey000000001"),
            ("deepseek", "sk-live-test-only-deepseek-001"),
            ("deepseek", "sk-live-test-only-deepseek-002"),
            ("openrouter", "sk-or-v1-live-test-only-00001"),
            ("myproxy", "sk-live-test-only-myproxy-001"),
            ("custom:legacy-local", "sk-live-test-only-legacy-001"),
        ] {
            let (tx, mut rx) = broadcast::channel(16);
            let session = manager
                .start_login(
                    Arc::clone(&slots),
                    tx,
                    ProviderKind::Acp,
                    Some(format!("hermes:{pool}")),
                    None,
                    Some(ApiKey),
                    true,
                )
                .await
                .unwrap_or_else(|e| panic!("start_login api_key failed for {pool}: {e}"));
            assert!(session.needs_code_input);
            manager
                .submit_code(&session.session_id, fake_key)
                .await
                .unwrap_or_else(|e| panic!("submit_code failed for {pool}: {e}"));
            let deadline = tokio::time::Instant::now() + StdDuration::from_secs(15);
            let mut completed = false;
            while tokio::time::Instant::now() < deadline {
                let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
                match tokio::time::timeout(rem, rx.recv()).await {
                    Ok(Ok(DaemonBroadcast::AccountLoginSessionUpdated(u)))
                        if u.session_id == session.session_id =>
                    {
                        assert!(!serde_json::to_string(&u).expect("json").contains(fake_key));
                        if u.status == AccountLoginSessionStatus::Completed {
                            completed = true;
                            break;
                        }
                        if u.status == AccountLoginSessionStatus::Failed {
                            panic!("API key login failed for {pool}: {:?}", u.error);
                        }
                    }
                    _ => break,
                }
            }
            assert!(
                completed,
                "API key login for {pool} did not complete in time"
            );
            println!("[live] API Key {pool:12} -> Completed cleanly");
        }

        // Verify list_credentials + active priority switch + single remove + pool logout
        let listed = list_credentials(home).await;
        println!(
            "[live] listed {} credentials: {:?}",
            listed.len(),
            listed
                .iter()
                .map(|s| (&s.slot_id, s.is_default))
                .collect::<Vec<_>>()
        );
        assert!(
            listed
                .iter()
                .any(|s| s.slot_id.starts_with("hermes:gemini:"))
        );
        assert!(
            listed
                .iter()
                .any(|s| s.slot_id.starts_with("hermes:openrouter:"))
        );
        assert!(
            listed
                .iter()
                .any(|s| s.slot_id.starts_with("hermes:myproxy:"))
        );
        assert!(
            listed
                .iter()
                .any(|s| s.slot_id.starts_with("hermes:custom:legacy-local:"))
        );
        let deepseek_creds: Vec<_> = listed
            .iter()
            .filter(|s| s.slot_id.starts_with("hermes:deepseek:"))
            .collect();
        assert_eq!(deepseek_creds.len(), 2);
        let second_ds = deepseek_creds
            .iter()
            .find(|s| !s.is_default)
            .expect("second deepseek cred");
        set_active_credential(home, &second_ds.slot_id)
            .await
            .expect("switch active deepseek");
        let after_switch = list_credentials(home).await;
        assert!(
            after_switch
                .iter()
                .find(|s| s.slot_id == second_ds.slot_id)
                .is_some_and(|s| s.is_default),
            "switched deepseek cred must be active"
        );
        remove_credential(home, &second_ds.slot_id)
            .await
            .expect("remove single deepseek");
        let after_remove = list_credentials(home).await;
        assert_eq!(
            after_remove
                .iter()
                .filter(|s| s.slot_id.starts_with("hermes:deepseek:"))
                .count(),
            1
        );

        // 5. Benchmark REAL Hermes CLI update with fast `--check` preflight
        let upd_start = std::time::Instant::now();
        let upd_report =
            orbit_providers::update_cli_harnesses(home, &["acp:hermes".into()], false).await;
        let upd_elapsed = upd_start.elapsed();
        println!(
            "[live] real Hermes CLI update report in {:?}: {:?}",
            upd_elapsed, upd_report
        );
        assert_eq!(upd_report.results.len(), 1);
        assert_eq!(
            upd_report.results[0].status,
            orbit_protocol::CliUpdateOutcomeStatus::AlreadyUpToDate
        );
        assert!(
            upd_report.results[0].previous_version.is_some(),
            "Hermes --version probe should capture previous_version even on a cold cache: {:?}",
            upd_report.results[0]
        );
        assert!(
            upd_report.results[0]
                .summary
                .as_deref()
                .is_some_and(|s| s.to_ascii_lowercase().contains("up to date")),
            "Hermes update should short-circuit via fast `hermes update --check` preflight, got {:?}",
            upd_report.results[0]
        );
        assert!(
            upd_elapsed < StdDuration::from_secs(70),
            "Hermes update preflight should stay bounded by `--check` (never falling through to 110s+ full sync), took {:?}",
            upd_elapsed
        );
    }
}
