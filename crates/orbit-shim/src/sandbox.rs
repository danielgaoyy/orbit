//! Build the same filesystem and egress boundary for shim and daemon-owned children.
use orbit_protocol::{ProviderKind, SandboxMode, SandboxPolicy};
use serde::Serialize;
use std::{
    collections::{BTreeSet, HashMap},
    env,
    ffi::OsString,
    fs, io,
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    time::{Duration, Instant},
};
use tokio::process::Command;

#[derive(Debug, Serialize)]
pub struct SandboxProbeStatus {
    pub backend: &'static str,
    pub kernel_enforced: bool,
    pub available: bool,
}

pub fn probe_sandbox_support() -> SandboxProbeStatus {
    #[cfg(target_os = "macos")]
    let (backend, kernel_enforced, available) = (
        "sandbox-exec",
        true,
        std::process::Command::new("/usr/bin/sandbox-exec")
            .args(["-p", "(version 1)(allow default)", "--", "/usr/bin/true"])
            .output()
            .is_ok_and(|o| o.status.success()),
    );
    #[cfg(target_os = "linux")]
    let (backend, kernel_enforced, available) = (
        "bubblewrap",
        true,
        bwrap().is_some_and(|p| {
            std::process::Command::new(p)
                .args(["--ro-bind", "/", "/", "--unshare-net", "--", "/bin/true"])
                .output()
                .is_ok_and(|s| s.status.success())
        }),
    );
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    let (backend, kernel_enforced, available) = ("unsupported", false, false);
    SandboxProbeStatus {
        backend,
        kernel_enforced: kernel_enforced && available,
        available,
    }
}

#[cfg(target_os = "linux")]
fn bwrap() -> Option<PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    env::split_paths(&env::var_os("PATH")?)
        .filter(|d| d.is_absolute())
        .map(|d| d.join("bwrap"))
        .find(|p| fs::metadata(p).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0))
}
fn invalid(text: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, text)
}

fn canonicalize_with_ancestor(path: &Path) -> Option<PathBuf> {
    if let Ok(real) = path.canonicalize() {
        return Some(real);
    }
    let mut missing = Vec::new();
    let mut cur = path;
    while let Some(parent) = cur.parent() {
        if let Some(name) = cur.file_name() {
            missing.push(name.to_os_string());
        }
        if let Ok(mut real_parent) = parent.canonicalize() {
            for comp in missing.into_iter().rev() {
                real_parent.push(comp);
            }
            return Some(real_parent);
        }
        cur = parent;
    }
    None
}

pub fn denied_paths(policy: &SandboxPolicy) -> io::Result<BTreeSet<PathBuf>> {
    let home = PathBuf::from(env::var_os("HOME").ok_or_else(|| invalid("user home unavailable"))?);
    let mut paths = BTreeSet::new();
    for path in orbit_protocol::SANDBOX_CREDENTIAL_PATHS
        .iter()
        .copied()
        .chain(policy.denied_read_paths.iter().map(String::as_str))
        .map(|p| {
            p.strip_prefix("~/")
                .map_or_else(|| PathBuf::from(p), |suffix| home.join(suffix))
        })
    {
        if !path.is_absolute() {
            return Err(invalid("denied paths must be absolute"));
        }
        paths.insert(path.clone());
        if let Some(real) = canonicalize_with_ancestor(&path) {
            paths.insert(real);
        }
    }
    Ok(paths)
}
#[cfg(unix)]
fn writable(policy: &SandboxPolicy, cwd: &Path) -> io::Result<BTreeSet<PathBuf>> {
    let mut paths = BTreeSet::new();
    if policy.mode == SandboxMode::WorkspaceWrite {
        paths.insert(cwd.canonicalize()?);
        for p in &policy.writable_roots {
            if !Path::new(p).is_absolute() {
                return Err(invalid("writable roots must be absolute"));
            }
            paths.insert(fs::canonicalize(p)?);
        }
    }
    Ok(paths)
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn sbpl(
    policy: &SandboxPolicy,
    cwd: &Path,
    port: Option<u16>,
    orbit_home: Option<&Path>,
) -> io::Result<String> {
    use std::fmt::Write;
    fn literal(path: &Path) -> io::Result<String> {
        let s = path
            .to_str()
            .filter(|s| !s.chars().any(char::is_control))
            .ok_or_else(|| invalid("invalid sandbox path"))?;
        Ok(format!(
            "\"{}\"",
            s.replace('\\', "\\\\").replace('"', "\\\"")
        ))
    }
    let mut p = String::from(
        "(version 1)\n(allow default)\n(deny file-write*)\n(allow file-write-data (literal \"/dev/null\") (literal \"/dev/zero\") (literal \"/dev/tty\") (literal \"/dev/dtracehelper\"))\n",
    );
    let mut roots = writable(policy, cwd)?;
    if policy.mode == SandboxMode::WorkspaceWrite {
        roots.insert(fs::canonicalize("/tmp")?);
        roots.insert(env::temp_dir().canonicalize()?);
    }
    for root in roots {
        let _ = writeln!(p, "(allow file-write* (subpath {}))", literal(&root)?);
    }
    for path in denied_paths(policy)? {
        let _ = writeln!(
            p,
            "(deny file-read* file-write* (subpath {}))",
            literal(&path)?
        );
    }
    if !policy.allow_network || port.is_some() {
        p.push_str("(deny network*)\n");
        if let Some(port) = port {
            let _ = writeln!(
                p,
                "(allow network-outbound (remote tcp \"localhost:{port}\"))"
            );
        }
    }
    // Last-match-wins Seatbelt hardening (RFC §3.1): block sandboxed processes from dialing
    // local Orbit Unix domain sockets (`$ORBIT_HOME/run/daemon.sock`, `$ORBIT_HOME/shims/*.sock`)
    // even when `policy.allow_network == true` inherits `(allow default)`.
    let mut socket_deny_roots = BTreeSet::new();
    if let Some(explicit_home) = orbit_home {
        if let Some(canon) = canonicalize_with_ancestor(explicit_home) {
            socket_deny_roots.insert(canon);
        }
        socket_deny_roots.insert(explicit_home.to_path_buf());
    }
    if let Some(home_os) = env::var_os("HOME") {
        let default_orbit = PathBuf::from(home_os).join(".orbit");
        if let Some(canon) = canonicalize_with_ancestor(&default_orbit) {
            socket_deny_roots.insert(canon);
        }
        socket_deny_roots.insert(default_orbit);
    }
    if let Some(orbit_env) = env::var_os("ORBIT_HOME") {
        let env_path = PathBuf::from(orbit_env);
        if env_path.is_absolute() {
            if let Some(canon) = canonicalize_with_ancestor(&env_path) {
                socket_deny_roots.insert(canon);
            }
            socket_deny_roots.insert(env_path);
        }
    }
    for d in denied_paths(policy)? {
        if matches!(
            d.file_name().and_then(|n| n.to_str()),
            Some("run" | "shims")
        ) {
            socket_deny_roots.insert(d);
        }
    }
    for root in socket_deny_roots {
        let lit = literal(&root)?;
        let _ = writeln!(
            p,
            "(deny network-outbound (remote unix-socket (subpath {lit})))"
        );
        let _ = writeln!(p, "(deny network-bind (local unix-socket (subpath {lit})))");
    }
    Ok(p)
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn bubblewrap_args(
    policy: &SandboxPolicy,
    cwd: &Path,
    port: Option<u16>,
    bridge_socket: Option<&Path>,
    bridge_exe: Option<&Path>,
) -> io::Result<Vec<OsString>> {
    let mut args: Vec<OsString> = [
        "--die-with-parent",
        "--unshare-pid",
        "--unshare-ipc",
        "--unshare-uts",
        "--cap-drop",
        "ALL",
        "--ro-bind",
        "/",
        "/",
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp",
    ]
    .into_iter()
    .map(Into::into)
    .collect();
    if !policy.allow_network || port.is_some() {
        args.push("--unshare-net".into());
    }
    if cwd.starts_with("/tmp") && policy.mode == SandboxMode::StrictReadOnly {
        args.extend(["--ro-bind".into(), cwd.into(), cwd.into()]);
    }
    for path in writable(policy, cwd)? {
        args.extend(["--bind".into(), path.as_os_str().into(), path.into()]);
    }
    for path in denied_paths(policy)? {
        if path.is_dir() {
            args.extend([
                "--tmpfs".into(),
                path.clone().into(),
                "--remount-ro".into(),
                path.into(),
            ]);
        } else if path.exists() {
            args.extend(["--ro-bind".into(), "/dev/null".into(), path.into()]);
        }
    }
    if port.is_some() {
        let socket =
            bridge_socket.ok_or_else(|| invalid("missing sandbox egress bridge socket"))?;
        let exe = match bridge_exe {
            Some(p) => p.to_path_buf(),
            None => env::current_exe()?,
        };
        args.extend([
            "--ro-bind".into(),
            socket.as_os_str().into(),
            "/tmp/.orbit-egress.sock".into(),
            "--ro-bind".into(),
            exe.into(),
            "/tmp/.orbit-net-bridge".into(),
        ]);
    }
    if policy.mode == SandboxMode::StrictReadOnly {
        args.extend(["--remount-ro".into(), "/tmp".into()]);
    }
    args.extend(["--chdir".into(), cwd.into(), "--".into()]);
    if let Some(port) = port {
        args.extend([
            "/tmp/.orbit-net-bridge".into(),
            "sandbox-bridge".into(),
            port.to_string().into(),
            "--".into(),
        ]);
    }
    Ok(args)
}

pub struct SandboxCommand {
    pub program: OsString,
    pub args: Vec<OsString>,
    pub env: Vec<(String, String)>,
    pub remove: Vec<OsString>,
    pub profile: Option<tempfile::TempPath>,
}

impl SandboxCommand {
    pub fn prepare(
        program: &std::ffi::OsStr,
        args: Vec<OsString>,
        cwd: &Path,
        policy: Option<&SandboxPolicy>,
        proxy: Option<&str>,
    ) -> io::Result<Self> {
        Self::prepare_with_bridge(program, args, cwd, policy, proxy, None, None)
    }

    pub fn prepare_with_bridge(
        program: &std::ffi::OsStr,
        args: Vec<OsString>,
        cwd: &Path,
        policy: Option<&SandboxPolicy>,
        proxy: Option<&str>,
        bridge_socket: Option<&Path>,
        bridge_exe: Option<&Path>,
    ) -> io::Result<Self> {
        Self::prepare_scoped(
            program,
            args,
            cwd,
            policy,
            proxy,
            (bridge_socket, bridge_exe),
            None,
        )
    }

    pub fn prepare_scoped(
        program: &std::ffi::OsStr,
        args: Vec<OsString>,
        cwd: &Path,
        policy: Option<&SandboxPolicy>,
        proxy: Option<&str>,
        bridge: (Option<&Path>, Option<&Path>),
        orbit_home: Option<&Path>,
    ) -> io::Result<Self> {
        let (bridge_socket, bridge_exe) = bridge;
        let _ = (bridge_socket, bridge_exe, &orbit_home);
        let mut cmd = Self {
            program: program.into(),
            args,
            env: Vec::new(),
            remove: Vec::new(),
            profile: None,
        };
        let Some(policy) = policy.filter(|p| p.mode != SandboxMode::Off) else {
            return Ok(cmd);
        };
        if policy.allow_network
            && (!policy.allowed_domains.is_empty() || !policy.denied_domains.is_empty())
            && proxy.is_none()
        {
            return Err(invalid("domain policy requires an authenticated proxy"));
        }
        let port = proxy
            .map(|url| {
                url.rsplit_once("@127.0.0.1:")
                    .and_then(|(_, p)| p.parse::<u16>().ok())
                    .filter(|p| *p > 0)
                    .ok_or_else(|| invalid("invalid loopback proxy"))
            })
            .transpose()?;
        let env_proxy = proxy.or_else(|| (!policy.allow_network).then_some("http://127.0.0.1:1"));
        if let Some(url) = env_proxy {
            for key in ["http_proxy", "https_proxy", "all_proxy", "no_proxy"] {
                let value = if key == "no_proxy" { "" } else { url };
                for name in [key.into(), key.to_ascii_uppercase()] {
                    cmd.env.push((name, value.into()));
                }
            }
        }
        #[cfg(target_os = "macos")]
        {
            use std::io::Write;
            let mut file = tempfile::Builder::new()
                .prefix("orbit-sandbox-")
                .tempfile()?;
            file.write_all(sbpl(policy, cwd, port, orbit_home)?.as_bytes())?;
            let path = file.into_temp_path();
            cmd.args.splice(
                ..0,
                [
                    OsString::from("-f"),
                    path.as_os_str().into(),
                    "--".into(),
                    cmd.program.clone(),
                ],
            );
            cmd.program = "/usr/bin/sandbox-exec".into();
            cmd.profile = Some(path);
        }
        #[cfg(target_os = "linux")]
        {
            let bin = bwrap().ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::NotFound,
                    "sandbox requires bubblewrap (bwrap)",
                )
            })?;
            let mut prefix = bubblewrap_args(policy, cwd, port, bridge_socket, bridge_exe)?;
            prefix.push(cmd.program);
            prefix.append(&mut cmd.args);
            cmd.program = bin.into();
            cmd.args = prefix;
        }
        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        return Err(invalid("unsupported sandbox backend"));
        Ok(cmd)
    }
    pub fn command(&self) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.args(&self.args);
        self.apply_env(&mut cmd);
        cmd
    }
    pub fn apply_env(&self, cmd: &mut Command) {
        for k in &self.remove {
            cmd.env_remove(k);
        }
        cmd.envs(self.env.iter().map(|(k, v)| (k, v)));
    }
}

/// Remove cached shell overrides as well as values inherited from the host.
pub fn scrub_child_env(cmd: &mut Command) {
    scrub_matching_env(cmd, sensitive_env);
}

pub(crate) fn session_inheritance_blocked(key: &str) -> bool {
    // Unix providers still obtain their native credentials from their login shell.
    key.get(..6)
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case("ORBIT_"))
        && sensitive_env(key)
}

pub(crate) fn scrub_session_env(cmd: &mut Command) {
    scrub_matching_env(cmd, session_inheritance_blocked);
}

fn scrub_matching_env(cmd: &mut Command, blocked: fn(&str) -> bool) {
    let keys: Vec<_> = env::vars_os()
        .map(|(k, _)| k)
        .chain(cmd.as_std().get_envs().map(|(k, _)| k.to_owned()))
        .filter(|k| blocked(&k.to_string_lossy()))
        .collect();
    for key in keys {
        cmd.env_remove(key);
    }
}

pub fn sensitive_env(key: &str) -> bool {
    let k = key.to_ascii_uppercase();
    if k.starts_with("ORBIT_") {
        // Session credentials and routing are always supplied by the daemon.
        return !matches!(k.as_str(), "ORBIT_SHELL_INTEGRATION");
    }
    credential_env(&k)
}

fn credential_env(k: &str) -> bool {
    if k == "AGY_CLI_FORCE_FILE_TOKEN_STORAGE" {
        return false;
    }
    if matches!(
        k,
        "ORBIT_SYNC_PASSPHRASE"
            | "ORBIT_DEVICE_LINK_URI"
            | "ORBIT_HOST_KEYPAIR"
            | "GOOGLE_CLOUD_LOCATION"
            | "CLOUD_ML_REGION"
            | "ANTHROPIC_VERTEX_PROJECT_ID"
            | "AWS_REGION"
            | "AWS_DEFAULT_REGION"
            | "AWS_PROFILE"
            | "AWS_CONFIG_FILE"
            | "ANTHROPIC_BEDROCK_BASE_URL"
            | "ORBIT_RELAY_URL"
            | "ORBIT_SERVER"
            | "CLAUDE_CODE_USE_BEDROCK"
            | "CLAUDE_CODE_USE_VERTEX"
            | "CLAUDE_CODE_USE_FOUNDRY"
            | "AUGMENT_SESSION_AUTH"
            | "AGY_ADC_AUTH"
            | "GOOGLE_CLOUD_PROJECT"
            | "GOOGLE_GENAI_USE_VERTEXAI"
            | "ORBIT_INTERNAL_BROWSER_INTERCEPT"
    ) {
        return true;
    }
    [
        "TOKEN",
        "SECRET",
        "PASSWORD",
        "API_KEY",
        "ACCESS_KEY",
        "CREDENTIAL",
        "SSH_AUTH_SOCK",
    ]
    .iter()
    .any(|s| k.contains(s))
}

// ---------------------------------------------------------------------------
// Default-on OS-Level Read-Only / Copy-on-Write Sandbox for `/btw` Side Sessions
// ---------------------------------------------------------------------------

/// Effective kernel isolation tier available for a `/btw` side worker.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum SideSandboxTier {
    /// Linux `bwrap` (>= 0.8, kernel >= 5.11) copy-on-write overlay on `$HOME` & workspace:
    /// scripts (`cargo test`, `pytest`, `npx`, atomic renames) run with zero EROFS while the host
    /// filesystem stays byte-identical and host provider configs cannot be poisoned.
    KernelOverlay,
    /// Kernel-enforced read-only workspace sandbox (Linux `bwrap` without `--overlay` or macOS
    /// deny-default `sandbox-exec` Seatbelt).
    KernelReadOnly,
    /// No kernel sandbox available (e.g. containers restricting user namespaces); caller
    /// degrades gracefully to the software Smart Fallback Policy.
    None,
}

impl SideSandboxTier {
    pub fn is_kernel_enforced(self) -> bool {
        !matches!(self, Self::None)
    }
}

/// Probe result for `/btw` OS-level sandbox availability.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
pub struct SideSandboxProbeStatus {
    pub backend: &'static str,
    pub tier: SideSandboxTier,
    pub kernel_enforced: bool,
}

const SIDE_PROBE_TTL: Duration = Duration::from_secs(60);

type SideProbeCacheKey = (bool, Option<PathBuf>);
static SIDE_PROBE_CACHE: LazyLock<
    Mutex<HashMap<SideProbeCacheKey, (Instant, SideSandboxProbeStatus)>>,
> = LazyLock::new(Default::default);

/// Probe `/btw` OS sandbox support using the exact launch flags (`--unshare-pid`, optional
/// `--overlay`, optional `--unshare-net` on Linux; deny-default Seatbelt on macOS).
///
/// Results are cached for 60 seconds so warm pre-spawns pay 0 ms without permanently caching a
/// transient container/permission failure.
pub fn probe_side_sandbox_support(
    needs_unshare_net: bool,
    scratch_base: Option<&Path>,
) -> SideSandboxProbeStatus {
    let key = (needs_unshare_net, scratch_base.map(Path::to_path_buf));
    if let Ok(guard) = SIDE_PROBE_CACHE.lock()
        && let Some((ts, status)) = guard.get(&key)
        && ts.elapsed() < SIDE_PROBE_TTL
    {
        return *status;
    }

    let status = probe_side_sandbox_support_uncached(needs_unshare_net, scratch_base);
    if let Ok(mut guard) = SIDE_PROBE_CACHE.lock() {
        guard.insert(key, (Instant::now(), status));
    }
    status
}

/// Uncached probe for `/btw` OS sandbox support (used by `orbit doctor` and TTL refresh).
pub fn probe_side_sandbox_support_uncached(
    needs_unshare_net: bool,
    scratch_base: Option<&Path>,
) -> SideSandboxProbeStatus {
    #[cfg(target_os = "macos")]
    {
        let _ = (needs_unshare_net, scratch_base);
        let ok = std::process::Command::new("/usr/bin/sandbox-exec")
            .args([
                "-p",
                "(version 1)(deny default)(allow process-exec process-fork file-read* sysctl-read)",
                "--",
                "/usr/bin/true",
            ])
            .output()
            .is_ok_and(|o| o.status.success());
        SideSandboxProbeStatus {
            backend: "sandbox-exec",
            tier: if ok {
                SideSandboxTier::KernelReadOnly
            } else {
                SideSandboxTier::None
            },
            kernel_enforced: ok,
        }
    }

    #[cfg(target_os = "linux")]
    {
        let Some(bin) = bwrap() else {
            return SideSandboxProbeStatus {
                backend: "bubblewrap",
                tier: SideSandboxTier::None,
                kernel_enforced: false,
            };
        };

        // 1. Probe CoW overlay capability (`bwrap >= 0.8`, kernel >= 5.11) with exact launch flags.
        // Wrap `tmp` in `SideSandboxGuard` so `0o000` `wk/work` created by kernel `overlayfs`
        // is repaired and removed cleanly when the probe returns.
        if let Ok(tmp) = create_side_scratch_dir(scratch_base) {
            let tmp_path = tmp.path().to_path_buf();
            let _probe_guard = SideSandboxGuard {
                _profile: None,
                _scratch_dir: Some(tmp),
            };
            let src = tmp_path.join("src");
            let up = tmp_path.join("up");
            let wk = tmp_path.join("wk");
            if fs::create_dir_all(&src).is_ok()
                && fs::create_dir_all(&up).is_ok()
                && fs::create_dir_all(&wk).is_ok()
            {
                let mut cmd = std::process::Command::new(&bin);
                cmd.args([
                    "--die-with-parent",
                    "--unshare-pid",
                    "--unshare-ipc",
                    "--unshare-uts",
                    "--cap-drop",
                    "ALL",
                    "--ro-bind",
                    "/",
                    "/",
                    "--proc",
                    "/proc",
                    "--dev",
                    "/dev",
                    "--tmpfs",
                    "/tmp",
                ]);
                if needs_unshare_net {
                    cmd.arg("--unshare-net");
                }
                cmd.arg("--overlay-src")
                    .arg(&src)
                    .arg("--overlay")
                    .arg(&up)
                    .arg(&wk)
                    .arg(&src)
                    .args(["--", "/bin/true"]);
                if cmd.output().is_ok_and(|o| o.status.success()) {
                    return SideSandboxProbeStatus {
                        backend: "bubblewrap-overlay",
                        tier: SideSandboxTier::KernelOverlay,
                        kernel_enforced: true,
                    };
                }
            }
        }

        // 2. Fall back to probing read-only bwrap (`bwrap 0.6.x`) with exact launch flags.
        let mut cmd = std::process::Command::new(&bin);
        cmd.args([
            "--die-with-parent",
            "--unshare-pid",
            "--unshare-ipc",
            "--unshare-uts",
            "--cap-drop",
            "ALL",
            "--ro-bind",
            "/",
            "/",
            "--proc",
            "/proc",
            "--dev",
            "/dev",
            "--tmpfs",
            "/tmp",
        ]);
        if needs_unshare_net {
            cmd.arg("--unshare-net");
        }
        cmd.args(["--", "/bin/true"]);
        if cmd.output().is_ok_and(|o| o.status.success()) {
            return SideSandboxProbeStatus {
                backend: "bubblewrap",
                tier: SideSandboxTier::KernelReadOnly,
                kernel_enforced: true,
            };
        }

        SideSandboxProbeStatus {
            backend: "bubblewrap",
            tier: SideSandboxTier::None,
            kernel_enforced: false,
        }
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (needs_unshare_net, scratch_base);
        SideSandboxProbeStatus {
            backend: "cooperative",
            tier: SideSandboxTier::None,
            kernel_enforced: false,
        }
    }
}

/// Specification for wrapping a `/btw` side worker or ACP `terminal/create` child in Orbit's
/// default-on OS-level workspace-read-only / copy-on-write sandbox.
#[derive(Debug, Clone)]
pub struct SideSandboxSpec {
    pub provider: ProviderKind,
    /// Exact literal workspace directory (never canonicalized for `--chdir` so Claude `--resume`
    /// project path lookups and KV prompt cache remain intact).
    pub cwd: PathBuf,
    /// Additional readable directories (e.g. parent `extra_dirs`, `$ORBIT_HOME/attachments`).
    pub extra_dirs: Vec<PathBuf>,
    /// Orbit home directory (`~/.orbit` or `$ORBIT_HOME`), unconditionally hidden inside sandbox.
    pub orbit_home: PathBuf,
    /// Optional single active isolated account-slot directory under
    /// `$ORBIT_HOME/account_slots/<provider>/<slot_id>` required by the active `/btw` provider
    /// CLI to authenticate and read/fork its isolated session state.
    ///
    /// Strictly validated to a single `<orbit_home>/account_slots/<provider>/<slot_id>`
    /// directory — sibling slots, other providers' slots, `accounts.json`, and all other
    /// `$ORBIT_HOME` secrets remain completely hidden.
    pub active_account_slot_dir: Option<PathBuf>,
    /// Single host files exposed read-only as `(host_path, linux_guest_path)` (e.g. per-worker
    /// scoped read-only MCP config mounted at `/tmp/.orbit-side-mcp.json` on Linux, or literal
    /// read-allowed on macOS).
    pub ro_expose_files: Vec<(PathBuf, PathBuf)>,
    /// Whether outbound network is permitted (defaults to `true`; intersected with host
    /// `SandboxPolicy.allow_network`).
    pub allow_network: bool,
    /// Additional host-configured denied read paths (merged on top of `/btw` credential hides).
    pub extra_denied_read_paths: Vec<String>,
    /// Optional authenticated egress proxy URL when the host admin configures domain policies.
    pub proxy_url: Option<String>,
    /// Optional Linux Unix socket for `sandbox-bridge` egress forwarding.
    pub bridge_socket: Option<PathBuf>,
    /// Optional `orbit` binary path for `sandbox-bridge` inside Linux bwrap.
    pub bridge_exe: Option<PathBuf>,
}

impl SideSandboxSpec {
    pub fn requires_unshare_net(&self) -> bool {
        !self.allow_network || self.proxy_url.is_some()
    }

    /// Disk-backed scratch root under `$ORBIT_HOME/btw-scratch` for Linux CoW overlays.
    pub fn scratch_base_dir(&self) -> PathBuf {
        self.orbit_home.join("btw-scratch")
    }

    /// Return a copy of this spec without any isolated account-slot exposure (for ACP
    /// `terminal/create` child shells, which never need provider auth directories).
    pub fn without_account_slot(&self) -> Self {
        let mut cloned = self.clone();
        cloned.active_account_slot_dir = None;
        cloned
    }
}

/// RAII lifetime guard holding temporary sandbox resources (macOS SBPL `.sb` profile and Linux
/// CoW overlay upper/work scratch directory). Automatically cleans up on `Drop`, repairing any
/// `0o000` Linux kernel `overlayfs` work directories first so `remove_dir_all` never leaks on `EACCES`.
#[derive(Default)]
pub struct SideSandboxGuard {
    _profile: Option<tempfile::TempPath>,
    _scratch_dir: Option<tempfile::TempDir>,
}

impl Drop for SideSandboxGuard {
    fn drop(&mut self) {
        if let Some(dir) = self._scratch_dir.take() {
            let path = dir.keep();
            let _ = remove_side_scratch_dir_all(&path);
        }
    }
}

/// Prepared launch command wrapped (when supported) in the `/btw` OS sandbox.
pub struct SideSandboxCommand {
    pub tier: SideSandboxTier,
    pub program: OsString,
    pub args: Vec<OsString>,
    pub env: Vec<(String, String)>,
    pub remove: Vec<OsString>,
    pub profile: Option<tempfile::TempPath>,
    pub scratch_dir: Option<tempfile::TempDir>,
}

impl SideSandboxCommand {
    /// Prepare a `/btw` command wrapped in the strongest available OS-level sandbox tier.
    ///
    /// Never fails when kernel sandboxing is unavailable (returns `tier: SideSandboxTier::None`
    /// with the original program/args and sensitive env vars scrubbed so the caller cleanly
    /// activates the Smart Fallback Policy).
    pub fn prepare(
        program: &std::ffi::OsStr,
        args: Vec<OsString>,
        spec: &SideSandboxSpec,
    ) -> io::Result<Self> {
        let scratch_base = spec.scratch_base_dir();
        let probe = probe_side_sandbox_support(spec.requires_unshare_net(), Some(&scratch_base));
        Self::prepare_with_tier(program, args, spec, probe.tier)
    }

    /// Prepare a `/btw` command targeting an explicit [`SideSandboxTier`] (used internally and
    /// by tests covering both `KernelOverlay` and `KernelReadOnly` fallback tiers).
    pub fn prepare_with_tier(
        program: &std::ffi::OsStr,
        args: Vec<OsString>,
        spec: &SideSandboxSpec,
        requested_tier: SideSandboxTier,
    ) -> io::Result<Self> {
        let mut cmd = Self {
            tier: SideSandboxTier::None,
            program: program.into(),
            args,
            env: Vec::new(),
            remove: Vec::new(),
            profile: None,
            scratch_dir: None,
        };

        // Always scrub IPC socket pointers, cloud/SCM tokens, and non-active provider API keys.
        populate_side_env_scrubbing(spec.provider, requested_tier, &mut cmd);

        // Configure proxy env if host policy disables network or routes through egress proxy.
        let port = spec
            .proxy_url
            .as_deref()
            .map(|url| {
                url.rsplit_once("@127.0.0.1:")
                    .and_then(|(_, p)| p.parse::<u16>().ok())
                    .filter(|p| *p > 0)
                    .ok_or_else(|| invalid("invalid loopback proxy"))
            })
            .transpose()?;
        let env_proxy = spec
            .proxy_url
            .as_deref()
            .or_else(|| (!spec.allow_network).then_some("http://127.0.0.1:1"));
        if let Some(url) = env_proxy {
            for key in ["http_proxy", "https_proxy", "all_proxy", "no_proxy"] {
                let value = if key == "no_proxy" { "" } else { url };
                for name in [key.into(), key.to_ascii_uppercase()] {
                    cmd.env.push((name, value.into()));
                }
            }
        }

        if requested_tier == SideSandboxTier::None {
            return Ok(cmd);
        }

        #[cfg(target_os = "macos")]
        {
            use std::io::Write;
            let _ = requested_tier;
            let profile_text = side_sbpl(spec, port)?;
            let mut file = tempfile::Builder::new()
                .prefix("orbit-side-sandbox-")
                .tempfile()?;
            file.write_all(profile_text.as_bytes())?;
            let path = file.into_temp_path();
            cmd.args.splice(
                ..0,
                [
                    OsString::from("-f"),
                    path.as_os_str().into(),
                    "--".into(),
                    cmd.program.clone(),
                ],
            );
            cmd.program = "/usr/bin/sandbox-exec".into();
            cmd.profile = Some(path);
            cmd.tier = SideSandboxTier::KernelReadOnly;
            Ok(cmd)
        }

        #[cfg(target_os = "linux")]
        {
            let Some(bin) = bwrap() else {
                return Ok(cmd);
            };
            let use_overlay = requested_tier == SideSandboxTier::KernelOverlay;
            let dsh_home_seed = if spec.provider == ProviderKind::Dsh {
                resolve_dsh_home_for_side_sandbox(program)
            } else {
                None
            };
            let scratch_dir = if use_overlay || dsh_home_seed.is_some() {
                Some(create_side_scratch_dir(Some(&spec.scratch_base_dir()))?)
            } else {
                None
            };
            let dsh_bind = match (dsh_home_seed.as_deref(), scratch_dir.as_ref()) {
                (Some(src_dsh_home), Some(scratch)) => {
                    seed_ephemeral_dsh_home(src_dsh_home, scratch.path()).ok()
                }
                _ => None,
            };
            let mut prefix = side_bubblewrap_args(
                spec,
                port,
                use_overlay
                    .then(|| scratch_dir.as_ref().map(|d| d.path()))
                    .flatten(),
                dsh_bind.as_ref().map(|(s, d)| (s.as_path(), d.as_path())),
            )?;
            prefix.push(cmd.program);
            prefix.append(&mut cmd.args);
            cmd.program = bin.into();
            cmd.args = prefix;
            cmd.scratch_dir = scratch_dir;
            cmd.tier = if use_overlay {
                SideSandboxTier::KernelOverlay
            } else {
                SideSandboxTier::KernelReadOnly
            };
            Ok(cmd)
        }

        #[cfg(not(any(target_os = "macos", target_os = "linux")))]
        {
            let _ = port;
            Ok(cmd)
        }
    }

    pub fn command(&self) -> Command {
        let mut cmd = Command::new(&self.program);
        cmd.args(&self.args);
        self.apply_env(&mut cmd);
        cmd
    }

    /// Apply sandbox env removals and overrides. Must be called AFTER `apply_cached_shell_env`
    /// so stripped secret/IPC keys cannot be re-injected from cached shell snapshots.
    pub fn apply_env(&self, cmd: &mut Command) {
        for k in &self.remove {
            cmd.env_remove(k);
        }
        cmd.envs(self.env.iter().map(|(k, v)| (k, v)));
    }

    /// Extract the RAII guard that owns temporary SBPL profile / CoW overlay scratch dirs.
    pub fn into_guard(self) -> SideSandboxGuard {
        SideSandboxGuard {
            _profile: self.profile,
            _scratch_dir: self.scratch_dir,
        }
    }
}

/// Remove a `/btw` side-sandbox scratch directory tree, repairing any `0o000` (`d---------`)
/// Linux kernel `overlayfs` `<workdir>/work` subdirectories before recursive removal.
pub fn remove_side_scratch_dir_all(path: &Path) -> io::Result<()> {
    match fs::remove_dir_all(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        #[cfg(unix)]
        Err(_) => {
            repair_unwritable_dirs_for_removal(path);
            match fs::remove_dir_all(path) {
                Ok(()) => Ok(()),
                Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
                Err(e) => Err(e),
            }
        }
        #[cfg(not(unix))]
        Err(err) => Err(err),
    }
}

#[cfg(unix)]
fn repair_unwritable_dirs_for_removal(root: &Path) {
    use std::os::unix::fs::PermissionsExt;

    let Ok(meta) = fs::symlink_metadata(root) else {
        return;
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
        return;
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o700 != 0o700 {
        let _ = fs::set_permissions(root, fs::Permissions::from_mode(mode | 0o700));
    }
    let Ok(entries) = fs::read_dir(root) else {
        return;
    };
    for entry in entries.flatten() {
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_dir() && !ft.is_symlink() {
            repair_unwritable_dirs_for_removal(&entry.path());
        }
    }
}

/// Remove stale `orbit-side-*` overlay scratch directories left behind by a previously crashed
/// daemon (best-effort, non-fatal).
pub fn prune_stale_side_scratch_dirs(orbit_home: &Path, max_age: Duration) {
    let base = orbit_home.join("btw-scratch");
    let Ok(entries) = fs::read_dir(&base) else {
        return;
    };
    let now = std::time::SystemTime::now();
    for entry in entries.flatten() {
        let path = entry.path();
        let name_ok = entry
            .file_name()
            .to_str()
            .is_some_and(|n| n.starts_with("orbit-side-"));
        if !name_ok || !path.is_dir() {
            continue;
        }
        let is_stale = entry
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| now.duration_since(t).ok())
            .is_some_and(|age| age > max_age);
        if is_stale {
            let _ = remove_side_scratch_dir_all(&path);
        }
    }
}

#[cfg(target_os = "linux")]
fn create_side_scratch_dir(preferred_base: Option<&Path>) -> io::Result<tempfile::TempDir> {
    if let Some(base) = preferred_base
        && crate::ensure_private_dir(base).is_ok()
        && let Ok(dir) = tempfile::Builder::new()
            .prefix("orbit-side-")
            .tempdir_in(base)
    {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700));
        }
        return Ok(dir);
    }
    if Path::new("/var/tmp").is_dir()
        && let Ok(dir) = tempfile::Builder::new()
            .prefix("orbit-side-")
            .tempdir_in("/var/tmp")
    {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(dir.path(), fs::Permissions::from_mode(0o700));
        }
        return Ok(dir);
    }
    tempfile::Builder::new().prefix("orbit-side-").tempdir()
}

fn populate_side_env_scrubbing(
    provider: ProviderKind,
    tier: SideSandboxTier,
    cmd: &mut SideSandboxCommand,
) {
    // Always remove Orbit secrets, IPC socket pointers, and third-party SCM/cloud/registry tokens.
    let mut remove_keys: Vec<&'static str> = vec![
        "ORBIT_MCP_TOKEN",
        "ORBIT_PAIRING_SECRET",
        "ORBIT_RELAY_TOKEN",
        "ORBIT_FLEET_TOKEN",
        "SSH_AUTH_SOCK",
        "DBUS_SESSION_BUS_ADDRESS",
        "DOCKER_HOST",
        "PODMAN_HOST",
        "GITHUB_TOKEN",
        "GH_TOKEN",
        "GITLAB_TOKEN",
        "AWS_ACCESS_KEY_ID",
        "AWS_SECRET_ACCESS_KEY",
        "AWS_SESSION_TOKEN",
        "NPM_TOKEN",
        "CARGO_REGISTRY_TOKEN",
        "DOCKER_PASSWORD",
        "PYPI_TOKEN",
        "TWINE_PASSWORD",
    ];
    // Cross-provider API key isolation: keep only the active provider's own key.
    if provider != ProviderKind::Codex {
        remove_keys.extend(["OPENAI_API_KEY", "CODEX_API_KEY"]);
    }
    if provider != ProviderKind::ClaudeCode {
        remove_keys.extend([
            "ANTHROPIC_API_KEY",
            "ANTHROPIC_AUTH_TOKEN",
            "CLAUDE_CODE_OAUTH_TOKEN",
        ]);
    }
    if !matches!(
        provider,
        ProviderKind::Antigravity | ProviderKind::GeminiCli
    ) {
        remove_keys.extend(["GEMINI_API_KEY", "GOOGLE_API_KEY"]);
    }
    if provider != ProviderKind::Dsh {
        remove_keys.extend(["DEEPSEEK_API_KEY", "DSH_LOCAL_API_KEY"]);
    }
    for k in remove_keys {
        cmd.remove.push(OsString::from(k));
    }

    // Ergonomic read-only env defaults + disable git interactive/keychain credential helpers
    // (prevents macOS `git-credential-osxkeychain` from authenticating pushes inside the sandbox).
    cmd.env.push(("GIT_OPTIONAL_LOCKS".into(), "0".into()));
    cmd.env.push(("GIT_TERMINAL_PROMPT".into(), "0".into()));
    cmd.env.push((
        "GIT_CONFIG_PARAMETERS".into(),
        "'credential.helper='".into(),
    ));
    #[cfg(unix)]
    cmd.env
        .push(("GIT_ASKPASS".into(), "/usr/bin/false".into()));
    cmd.env.push(("PYTHONDONTWRITEBYTECODE".into(), "1".into()));

    #[cfg(target_os = "linux")]
    if tier.is_kernel_enforced() {
        cmd.env.push(("TMPDIR".into(), "/tmp".into()));
    }
    if tier == SideSandboxTier::KernelReadOnly {
        cmd.env
            .push(("PYTEST_ADDOPTS".into(), "-p no:cacheprovider".into()));
        let npm_cache = if cfg!(target_os = "linux") {
            "/tmp/orbit-btw-npm".to_string()
        } else {
            env::temp_dir()
                .join("orbit-btw-npm")
                .to_string_lossy()
                .to_string()
        };
        cmd.env.push(("npm_config_cache".into(), npm_cache));
    }
}

/// Orbit-home subdirectories/files that hold daemon state, sockets, or secrets and must NEVER be
/// re-exposed into a `/btw` sandbox even if passed as `cwd` or `extra_dirs`.
#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
const ORBIT_HOME_SECRET_ENTRIES: &[&str] = &[
    "pairing-secret",
    "daemon.json",
    "config.json",
    "host-keypair.json",
    "orbit.db",
    "orbit.db-wal",
    "orbit.db-shm",
    "shims",
    "run",
    "relay.json",
    "mcp-token",
    "mcp-servers.json",
    "guardian.json",
    "hooks.json",
    "trusted-project-hooks.json",
    "browser-policy.json",
    "browser-profiles",
    "acp-agents.json",
    "logs",
    "runtime",
    "btw-scratch",
    "daemon.lock",
    "daemon.pid",
    "daemon.relay",
    "cloudflared-tunnel.env",
    "accounts.json",
    "account_slots",
    "task_routing.json",
];

/// Expanded `/btw` credential paths hidden in addition to `SANDBOX_CREDENTIAL_PATHS`.
#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
const SIDE_EXTRA_CREDENTIAL_PATHS: &[&str] = &[
    "~/.config/gh",
    "~/.git-credentials",
    "~/.netrc",
    "~/.docker/config.json",
    "~/.npmrc",
    "~/.cargo/credentials",
    "~/.cargo/credentials.toml",
    "~/.config/gcloud",
    "~/.config/op",
    "~/.pypirc",
    "~/.azure",
];

/// Config/hook/instruction entries inside a provider runtime directory that must remain
/// non-writable in non-overlay sandboxes so scripts cannot plant hooks for the main session.
/// Includes nested Pi (`~/.pi/agent/...`) and Gemini config paths.
#[cfg(any(target_os = "macos", all(test, unix)))]
const PROVIDER_CONFIG_POISON_ENTRIES: &[&str] = &[
    "settings.json",
    "settings.local.json",
    "hooks",
    "plugins",
    "commands",
    "agents",
    "skills",
    "extensions",
    "prompts",
    "themes",
    "keybindings.json",
    "CLAUDE.md",
    "GEMINI.md",
    "AGENTS.md",
    "mcp.json",
    ".mcp.json",
    "agent/settings.json",
    "agent/settings.local.json",
    "agent/extensions",
    "agent/prompts",
    "agent/themes",
    "agent/keybindings.json",
    "agent/AGENTS.md",
    "agent/mcp.json",
    "antigravity-cli/settings.json",
    "antigravity-cli/settings.local.json",
    "antigravity-cli/hooks",
    "antigravity-cli/plugins",
    "antigravity-cli/commands",
    "antigravity-cli/agents",
    "antigravity-cli/skills",
    "antigravity-cli/extensions",
    "antigravity-cli/builtin",
    "antigravity-cli/mcp",
    "antigravity-cli/bin",
    "cordis.patch.yml",
    "profiles/acp/cordis.patch.yml",
    "profiles/web/cordis.patch.yml",
];

/// Safe runtime-data subdirectories inside an active provider directory that may be bound writable
/// on Linux `KernelReadOnly` (non-overlay `bwrap 0.6.x`) without exposing the provider root dir
/// (preventing creation of non-existent `settings.json`, `hooks/`, `plugins/`, or `CLAUDE.md`).
#[cfg(any(target_os = "linux", all(test, unix)))]
fn active_provider_ro_writable_subdirs(provider: ProviderKind) -> &'static [&'static str] {
    match provider {
        ProviderKind::ClaudeCode => &[
            "projects",
            "todos",
            "statsig",
            "shell-snapshots",
            "session-env",
            "debug",
            "file-history",
            "paste-cache",
            "plans",
        ],
        ProviderKind::Antigravity | ProviderKind::GeminiCli => &[
            "tmp",
            "antigravity/brain",
            "antigravity/conversations",
            "antigravity-cli/brain",
            "antigravity-cli/conversations",
            "antigravity-cli/log",
            "antigravity-cli/cache",
            "antigravity-cli/crashes",
            "antigravity-cli/presence",
            "antigravity-cli/annotations",
            "antigravity-cli/implicit",
            "antigravity-cli/daemon",
            "antigravity-cli/updater",
        ],
        ProviderKind::Pi => &["agent/sessions", "sessions"],
        _ => &[],
    }
}

/// Strictly validate `spec.active_account_slot_dir` to ensure it resolves to an exact, existing
/// `<orbit_home>/account_slots/<provider>/<slot_id>` directory (never `account_slots` wholesale,
/// never a symlink escaping the provider root, never another provider's slot, and never `"default"`).
#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
fn validated_active_account_slot_dir(
    spec: &SideSandboxSpec,
    orbit_home_canon: &Path,
) -> Option<PathBuf> {
    let candidate = spec.active_account_slot_dir.as_deref()?;
    let expected_provider_root = orbit_home_canon
        .join("account_slots")
        .join(spec.provider.slug());
    let expected_provider_root_canon = fs::canonicalize(&expected_provider_root).ok()?;
    let slot_canon = fs::canonicalize(candidate).ok()?;
    if !slot_canon.is_dir() {
        return None;
    }
    let rel = slot_canon
        .strip_prefix(&expected_provider_root_canon)
        .ok()?;
    let mut comps = rel.components();
    let Some(std::path::Component::Normal(slot_name)) = comps.next() else {
        return None;
    };
    if comps.next().is_some() {
        return None;
    }
    let slot_name_str = slot_name.to_str()?;
    if slot_name_str.is_empty()
        || slot_name_str == "."
        || slot_name_str == ".."
        || slot_name_str.eq_ignore_ascii_case(orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)
    {
        return None;
    }
    Some(slot_canon)
}

/// Return the provider runtime directory inside an isolated account slot directory (when present).
#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
fn active_provider_slot_runtime_dir(provider: ProviderKind, slot_canon: &Path) -> Option<PathBuf> {
    match provider {
        ProviderKind::ClaudeCode | ProviderKind::Pi => Some(slot_canon.to_path_buf()),
        ProviderKind::Antigravity | ProviderKind::GeminiCli => {
            let gemini_dir = slot_canon.join(".gemini");
            gemini_dir.is_dir().then_some(gemini_dir)
        }
        _ => None,
    }
}

#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
fn is_safe_orbit_home_subpath(candidate: &Path, orbit_home: &Path) -> bool {
    let cand_canon =
        canonicalize_with_ancestor(candidate).unwrap_or_else(|| candidate.to_path_buf());
    let home_canon =
        canonicalize_with_ancestor(orbit_home).unwrap_or_else(|| orbit_home.to_path_buf());
    let Ok(rel) = cand_canon.strip_prefix(&home_canon) else {
        return true;
    };
    let Some(first) = rel.components().next().and_then(|c| c.as_os_str().to_str()) else {
        // Equal to `orbit_home` itself — never re-expose wholesale.
        return false;
    };
    !ORBIT_HOME_SECRET_ENTRIES
        .iter()
        .any(|secret| first.eq_ignore_ascii_case(secret))
}

#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
fn side_denied_credential_paths(
    spec: &SideSandboxSpec,
    home: &Path,
    isolated_slot_active: bool,
) -> io::Result<BTreeSet<PathBuf>> {
    let mut raw_paths: Vec<PathBuf> = Vec::new();
    let expand = |p: &str| -> PathBuf {
        p.strip_prefix("~/")
            .map_or_else(|| PathBuf::from(p), |suffix| home.join(suffix))
    };

    for p in orbit_protocol::SANDBOX_CREDENTIAL_PATHS
        .iter()
        .copied()
        .chain(SIDE_EXTRA_CREDENTIAL_PATHS.iter().copied())
        .chain(spec.extra_denied_read_paths.iter().map(String::as_str))
    {
        raw_paths.push(expand(p));
    }

    // Cross-provider credential isolation: hide every other provider's auth material, AND when an
    // isolated account slot is active, also hide the active provider's host-default credential
    // files (keeping non-credential shared Antigravity config/skills readable for symlinks).
    if spec.provider != ProviderKind::Codex || isolated_slot_active {
        raw_paths.push(home.join(".codex/auth.json"));
    }
    if spec.provider != ProviderKind::ClaudeCode || isolated_slot_active {
        raw_paths.push(home.join(".claude/.credentials.json"));
        raw_paths.push(home.join(".claude.json"));
    }
    if !matches!(
        spec.provider,
        ProviderKind::Antigravity | ProviderKind::GeminiCli
    ) {
        raw_paths.push(home.join(".gemini/oauth_creds.json"));
        raw_paths.push(home.join(".gemini/google_accounts.json"));
        raw_paths.push(home.join(".gemini/antigravity"));
        raw_paths.push(home.join(".gemini/antigravity-cli"));
    } else if isolated_slot_active {
        raw_paths.push(home.join(".gemini/oauth_creds.json"));
        raw_paths.push(home.join(".gemini/google_accounts.json"));
        raw_paths.push(home.join(".gemini/antigravity-unified-session"));
        raw_paths.push(home.join(".gemini/antigravity-cli/antigravity-oauth-token"));
        raw_paths.push(home.join(".gemini/antigravity-cli/antigravity-oauth-token-unified"));
        raw_paths
            .push(home.join(".gemini/antigravity-cli/antigravity-oauth-token-unified-session"));
    }
    if spec.provider != ProviderKind::Pi || isolated_slot_active {
        raw_paths.push(home.join(".pi/agent/auth.json"));
    }
    if spec.provider != ProviderKind::Dsh || isolated_slot_active {
        raw_paths.push(home.join(".dsh/.credentials.yaml"));
    }

    let mut out = BTreeSet::new();
    for path in raw_paths {
        if !path.is_absolute() {
            return Err(invalid("denied paths must be absolute"));
        }
        out.insert(path.clone());
        if let Some(real) = canonicalize_with_ancestor(&path) {
            out.insert(real);
        }
    }
    Ok(out)
}

#[cfg(target_os = "linux")]
fn parse_shell_wrapper_dsh_home(executable: &Path) -> Option<PathBuf> {
    use std::io::Read;
    let file = fs::File::open(executable).ok()?;
    let mut buf = Vec::new();
    file.take(16 * 1024).read_to_end(&mut buf).ok()?;
    let text = std::str::from_utf8(&buf).ok()?;
    if !text.starts_with("#!") {
        return None;
    }
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let assign = trimmed
            .strip_prefix("export ")
            .map(str::trim_start)
            .unwrap_or(trimmed);
        let Some(raw_val) = assign.strip_prefix("DSH_HOME=") else {
            continue;
        };
        let mut clean = raw_val
            .split('#')
            .next()
            .unwrap_or(raw_val)
            .trim()
            .trim_matches('"')
            .trim_matches('\'')
            .trim();
        if let Some(inner) = clean
            .strip_prefix("${DSH_HOME:-")
            .and_then(|s| s.strip_suffix('}'))
        {
            clean = inner.trim().trim_matches('"').trim_matches('\'');
        }
        if !clean.is_empty() && !clean.contains('$') {
            let p = PathBuf::from(clean);
            if p.is_absolute() {
                return Some(p);
            }
        }
    }
    None
}

#[cfg(target_os = "linux")]
fn resolve_dsh_home_for_side_sandbox(program: &std::ffi::OsStr) -> Option<PathBuf> {
    let prog_path = Path::new(program);
    let resolved_prog = if prog_path.components().count() > 1 {
        Some(prog_path.to_path_buf())
    } else {
        env::var_os("PATH").and_then(|path_env| {
            env::split_paths(&path_env)
                .map(|dir| dir.join(prog_path))
                .find(|candidate| candidate.is_file())
        })
    };
    if let Some(ref p) = resolved_prog
        && let Some(wrapper_home) = parse_shell_wrapper_dsh_home(p)
        && wrapper_home.is_dir()
    {
        return Some(wrapper_home);
    }
    if let Some(env_home) = env::var_os("DSH_HOME").filter(|s| !s.is_empty()) {
        let p = PathBuf::from(env_home);
        if p.is_absolute() && p.is_dir() {
            return Some(p);
        }
    }
    let home = env::var_os("HOME").map(PathBuf::from)?;
    let default_dsh = home.join(".dsh");
    default_dsh.is_dir().then_some(default_dsh)
}

/// Seed a private ephemeral copy of `$DSH_HOME` containing only static profile & credential
/// config files (never copying `sessions/`, `attachments/`, `logs/`, or `cache/`) so `/btw`
/// `dsh --profile acp` can compose `profiles/acp/cordis.yml` and open an ephemeral session
/// inside `bwrap (KernelReadOnly)` without mutating the real host `$DSH_HOME`.
#[cfg(target_os = "linux")]
fn seed_ephemeral_dsh_home(
    src_dsh_home: &Path,
    scratch_root: &Path,
) -> io::Result<(PathBuf, PathBuf)> {
    let src_canon =
        canonicalize_with_ancestor(src_dsh_home).unwrap_or_else(|| src_dsh_home.to_path_buf());
    let dst = scratch_root.join("dsh-home");
    fs::create_dir_all(&dst)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&dst, fs::Permissions::from_mode(0o700));
    }

    for top_file in [".credentials.yaml", "cordis.patch.yml"] {
        let src_file = src_canon.join(top_file);
        if src_file.is_file() {
            let dst_file = dst.join(top_file);
            fs::copy(&src_file, &dst_file)?;
            #[cfg(unix)]
            if top_file == ".credentials.yaml" {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&dst_file, fs::Permissions::from_mode(0o600));
            }
        }
    }

    let src_acp_profile = src_canon.join("profiles").join("acp");
    if src_acp_profile.is_dir() {
        let dst_acp_profile = dst.join("profiles").join("acp");
        fs::create_dir_all(&dst_acp_profile)?;
        for name in [
            "package.json",
            "cordis.yml",
            "cordis.patch.yml",
            "pnpm-workspace.yaml",
        ] {
            let sf = src_acp_profile.join(name);
            if sf.is_file() {
                fs::copy(&sf, dst_acp_profile.join(name))?;
            }
        }
    }

    Ok((dst, src_canon))
}

#[cfg(any(target_os = "linux", target_os = "macos", all(test, unix)))]
fn active_provider_runtime_dir(provider: ProviderKind, home: &Path) -> Option<PathBuf> {
    match provider {
        ProviderKind::ClaudeCode => Some(home.join(".claude")),
        ProviderKind::Antigravity | ProviderKind::GeminiCli => Some(home.join(".gemini")),
        ProviderKind::Pi => Some(home.join(".pi")),
        ProviderKind::Dsh => env::var_os("DSH_HOME")
            .filter(|s| !s.is_empty())
            .map(PathBuf::from)
            .or_else(|| Some(home.join(".dsh"))),
        _ => None,
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn current_unix_uid() -> Option<u32> {
    use std::os::unix::fs::MetadataExt;
    fs::metadata("/proc/self").ok().map(|m| m.uid())
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn bind_provider_ro_writable_subdirs(
    args: &mut Vec<OsString>,
    provider: ProviderKind,
    prov_dir: &Path,
    cwd_canon: &Path,
) {
    if !prov_dir.is_dir() {
        return;
    }
    let prov_canon = canonicalize_with_ancestor(prov_dir).unwrap_or_else(|| prov_dir.to_path_buf());
    for rel_sub in active_provider_ro_writable_subdirs(provider) {
        let sub = prov_canon.join(rel_sub);
        if sub.is_dir() {
            let sub_canon = canonicalize_with_ancestor(&sub).unwrap_or(sub);
            if sub_canon.starts_with(&prov_canon) && !cwd_canon.starts_with(&sub_canon) {
                args.extend([
                    "--bind".into(),
                    sub_canon.as_os_str().into(),
                    sub_canon.as_os_str().into(),
                ]);
            }
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn mount_active_account_slot_bwrap(
    args: &mut Vec<OsString>,
    spec: &SideSandboxSpec,
    slot_canon: &Path,
    cwd_canon: &Path,
    scratch_root: Option<&Path>,
) -> io::Result<()> {
    if let Some(scratch) = scratch_root {
        let s_up = scratch.join("slot_up");
        let s_wk = scratch.join("slot_wk");
        fs::create_dir_all(&s_up)?;
        fs::create_dir_all(&s_wk)?;
        args.extend([
            "--overlay-src".into(),
            slot_canon.as_os_str().into(),
            "--overlay".into(),
            s_up.into(),
            s_wk.into(),
            slot_canon.as_os_str().into(),
        ]);
    } else {
        args.extend([
            "--ro-bind".into(),
            slot_canon.as_os_str().into(),
            slot_canon.as_os_str().into(),
        ]);
        if let Some(slot_prov_dir) = active_provider_slot_runtime_dir(spec.provider, slot_canon) {
            bind_provider_ro_writable_subdirs(args, spec.provider, &slot_prov_dir, cwd_canon);
        }
    }
    Ok(())
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn side_bubblewrap_args(
    spec: &SideSandboxSpec,
    port: Option<u16>,
    scratch_root: Option<&Path>,
    ephemeral_provider_home_bind: Option<(&Path, &Path)>,
) -> io::Result<Vec<OsString>> {
    let home = PathBuf::from(env::var_os("HOME").ok_or_else(|| invalid("user home unavailable"))?);
    let home_canon = canonicalize_with_ancestor(&home).unwrap_or_else(|| home.clone());
    let cwd_canon = canonicalize_with_ancestor(&spec.cwd).unwrap_or_else(|| spec.cwd.clone());
    let orbit_home_canon =
        canonicalize_with_ancestor(&spec.orbit_home).unwrap_or_else(|| spec.orbit_home.clone());

    let mut args: Vec<OsString> = [
        "--die-with-parent",
        "--unshare-pid",
        "--unshare-ipc",
        "--unshare-uts",
        "--cap-drop",
        "ALL",
        "--ro-bind",
        "/",
        "/",
        "--proc",
        "/proc",
        "--dev",
        "/dev",
        "--tmpfs",
        "/tmp",
    ]
    .into_iter()
    .map(Into::into)
    .collect();

    if !spec.allow_network || port.is_some() {
        args.push("--unshare-net".into());
    }

    // 1. Copy-on-write `$HOME` overlay (when `KernelOverlay` scratch root is provided).
    let use_overlay = scratch_root.is_some();
    if let Some(scratch) = scratch_root {
        let h_up = scratch.join("home_up");
        let h_wk = scratch.join("home_wk");
        fs::create_dir_all(&h_up)?;
        fs::create_dir_all(&h_wk)?;
        args.extend([
            "--overlay-src".into(),
            home_canon.as_os_str().into(),
            "--overlay".into(),
            h_up.into(),
            h_wk.into(),
            home_canon.as_os_str().into(),
        ]);

        // If `cwd` lives outside `$HOME` (e.g. `/srv/repo` or `/tmp/repo`), mount a dedicated CoW
        // overlay on `cwd_canon` so builds/tests succeed without touching the host workspace.
        if !cwd_canon.starts_with(&home_canon) && cwd_canon.exists() {
            let c_up = scratch.join("cwd_up");
            let c_wk = scratch.join("cwd_wk");
            fs::create_dir_all(&c_up)?;
            fs::create_dir_all(&c_wk)?;
            args.extend([
                "--overlay-src".into(),
                cwd_canon.as_os_str().into(),
                "--overlay".into(),
                c_up.into(),
                c_wk.into(),
                cwd_canon.as_os_str().into(),
            ]);
        }
    } else if cwd_canon.starts_with("/tmp") && cwd_canon.exists() {
        // Non-overlay RO mode: re-mount `cwd` RO after `--tmpfs /tmp`.
        args.extend([
            "--ro-bind".into(),
            cwd_canon.as_os_str().into(),
            cwd_canon.as_os_str().into(),
        ]);
    }

    // 2. Unconditionally hide entire `$ORBIT_HOME`, while selectively re-exposing safe
    //    workspace worktrees (`cwd`), non-secret `extra_dirs` (e.g. `attachments`), and at most
    //    the single validated active account-slot directory for this worker's provider.
    let validated_slot_canon = validated_active_account_slot_dir(spec, &orbit_home_canon);
    let cwd_is_orbit_home = cwd_canon == orbit_home_canon;
    if !cwd_is_orbit_home && orbit_home_canon.is_dir() {
        args.extend(["--tmpfs".into(), orbit_home_canon.as_os_str().into()]);

        if cwd_canon.starts_with(&orbit_home_canon)
            && is_safe_orbit_home_subpath(&cwd_canon, &orbit_home_canon)
            && cwd_canon.exists()
        {
            if let Some(scratch) = scratch_root {
                let c_up = scratch.join("wt_up");
                let c_wk = scratch.join("wt_wk");
                fs::create_dir_all(&c_up)?;
                fs::create_dir_all(&c_wk)?;
                args.extend([
                    "--overlay-src".into(),
                    cwd_canon.as_os_str().into(),
                    "--overlay".into(),
                    c_up.into(),
                    c_wk.into(),
                    cwd_canon.as_os_str().into(),
                ]);
            } else {
                args.extend([
                    "--ro-bind".into(),
                    cwd_canon.as_os_str().into(),
                    cwd_canon.as_os_str().into(),
                ]);
            }
        }

        for extra in &spec.extra_dirs {
            let extra_canon = canonicalize_with_ancestor(extra).unwrap_or_else(|| extra.clone());
            if extra_canon.starts_with(&orbit_home_canon)
                && is_safe_orbit_home_subpath(&extra_canon, &orbit_home_canon)
                && extra_canon.exists()
                && extra_canon != cwd_canon
            {
                args.extend([
                    "--ro-bind".into(),
                    extra_canon.as_os_str().into(),
                    extra_canon.as_os_str().into(),
                ]);
            }
        }

        if let Some(ref slot_canon) = validated_slot_canon {
            mount_active_account_slot_bwrap(&mut args, spec, slot_canon, &cwd_canon, scratch_root)?;
        }

        let managed_tools_dir = orbit_home_canon.join("tools");
        if managed_tools_dir.is_dir() && managed_tools_dir != cwd_canon {
            args.extend([
                "--ro-bind".into(),
                managed_tools_dir.as_os_str().into(),
                managed_tools_dir.as_os_str().into(),
            ]);
        }

        args.extend(["--remount-ro".into(), orbit_home_canon.as_os_str().into()]);
    } else if cwd_is_orbit_home {
        // Bizarre edge case where `cwd == $ORBIT_HOME`: hide every individual secret entry.
        for entry in ORBIT_HOME_SECRET_ENTRIES {
            let p = orbit_home_canon.join(entry);
            if p.is_dir() {
                args.extend(["--tmpfs".into(), p.as_os_str().into()]);
                if *entry == "account_slots"
                    && let Some(ref slot_canon) = validated_slot_canon
                {
                    mount_active_account_slot_bwrap(
                        &mut args,
                        spec,
                        slot_canon,
                        &cwd_canon,
                        scratch_root,
                    )?;
                }
                args.extend(["--remount-ro".into(), p.into()]);
            } else if p.exists() {
                args.extend(["--ro-bind".into(), "/dev/null".into(), p.into()]);
            }
        }
    }

    // Re-expose any non-secret `extra_dirs` located under `/tmp` (masked by `--tmpfs /tmp`).
    for extra in &spec.extra_dirs {
        let extra_canon = canonicalize_with_ancestor(extra).unwrap_or_else(|| extra.clone());
        if extra_canon.starts_with("/tmp") && extra_canon.exists() && extra_canon != cwd_canon {
            args.extend([
                "--ro-bind".into(),
                extra_canon.as_os_str().into(),
                extra_canon.as_os_str().into(),
            ]);
        }
    }

    // 3. On non-overlay (`KernelReadOnly`), NEVER bind the provider root directory wholesale
    //    writable (otherwise missing `settings.json`, `hooks/`, or `CLAUDE.md` could be planted
    //    on the host!). Bind ONLY known safe runtime-data subdirectories that already exist and
    //    do not contain `cwd`, keeping the provider root strictly read-only. Skip host default
    //    provider runtime dirs entirely when running inside an isolated account slot.
    if !use_overlay
        && validated_slot_canon.is_none()
        && let Some(prov_dir) = active_provider_runtime_dir(spec.provider, &home_canon)
    {
        bind_provider_ro_writable_subdirs(&mut args, spec.provider, &prov_dir, &cwd_canon);
    }

    // Bind ephemeral seeded provider home (e.g. DeepSeek Harness `$DSH_HOME`) over the real host
    // path inside `bwrap (KernelReadOnly)` so `dsh --profile acp` can compose `cordis.yml` and
    // run read-only `/btw` turns without ever touching the host `$DSH_HOME` or workspace.
    if let Some((ephemeral_src, target_dest)) = ephemeral_provider_home_bind
        && !cwd_canon.starts_with(target_dest)
        && !target_dest.starts_with(&orbit_home_canon)
    {
        args.extend([
            "--bind".into(),
            ephemeral_src.as_os_str().into(),
            target_dest.as_os_str().into(),
        ]);
    }

    // 4. Hide expanded credential paths (canonicalized & deduplicated so `bwrap` never tries to
    //    mount through absolute symlinks like `/var/run -> /run` on Ubuntu; mounting on the
    //    canonical path hides the underlying inode through every symlink pointing to it).
    let mut canonical_denied = BTreeSet::new();
    for path in side_denied_credential_paths(spec, &home, validated_slot_canon.is_some())? {
        if let Ok(real) = fs::canonicalize(&path) {
            canonical_denied.insert(real);
        }
    }
    for path in canonical_denied {
        let inside_exposed_slot = validated_slot_canon
            .as_ref()
            .is_some_and(|slot| path.starts_with(slot));
        if !cwd_is_orbit_home
            && orbit_home_canon.is_dir()
            && path.starts_with(&orbit_home_canon)
            && !inside_exposed_slot
        {
            continue;
        }
        if cwd_canon == path || cwd_canon.starts_with(&path) {
            continue;
        }
        if path.is_dir() {
            args.extend([
                "--tmpfs".into(),
                path.as_os_str().into(),
                "--remount-ro".into(),
                path.into(),
            ]);
        } else if path.exists() {
            args.extend(["--ro-bind".into(), "/dev/null".into(), path.into()]);
        }
    }

    // 5. Block local IPC sockets (`connect()` succeeds even across RO binds!).
    //    Always canonicalize mount destinations before passing to `bwrap` (on Ubuntu/Debian,
    //    `/var/run` is an absolute symlink `-> /run`, so binding `/var/run/docker.sock` fails
    //    with ENOENT inside bwrap's pre-pivot root whereas canonical `/run/docker.sock` hides both).
    let mut blocked_run_user: Option<PathBuf> = None;
    if let Some(uid) = current_unix_uid()
        && let Ok(run_user) = fs::canonicalize(format!("/run/user/{uid}"))
        && run_user.is_dir()
        && !cwd_canon.starts_with(&run_user)
    {
        args.extend([
            "--tmpfs".into(),
            run_user.as_os_str().into(),
            "--remount-ro".into(),
            run_user.as_os_str().into(),
        ]);
        blocked_run_user = Some(run_user);
    }
    if let Ok(podman_dir) = fs::canonicalize("/run/podman")
        && podman_dir.is_dir()
        && !cwd_canon.starts_with(&podman_dir)
    {
        args.extend([
            "--tmpfs".into(),
            podman_dir.as_os_str().into(),
            "--remount-ro".into(),
            podman_dir.as_os_str().into(),
        ]);
    }
    let mut blocked_sockets = BTreeSet::new();
    for sock in ["/var/run/docker.sock", "/run/docker.sock"] {
        if let Ok(real) = fs::canonicalize(sock) {
            blocked_sockets.insert(real);
        }
    }
    if let Some(ssh_sock) = env::var_os("SSH_AUTH_SOCK") {
        let p = PathBuf::from(ssh_sock);
        if p.is_absolute()
            && let Ok(real) = fs::canonicalize(&p)
        {
            blocked_sockets.insert(real);
        }
    }
    for sock_path in blocked_sockets {
        let already_hidden = sock_path.starts_with("/tmp")
            || blocked_run_user
                .as_ref()
                .is_some_and(|ru| sock_path.starts_with(ru))
            || (!cwd_is_orbit_home
                && orbit_home_canon.is_dir()
                && sock_path.starts_with(&orbit_home_canon));
        if !already_hidden && sock_path.exists() {
            args.extend(["--ro-bind".into(), "/dev/null".into(), sock_path.into()]);
        }
    }

    // 6. Single-file RO exposures (e.g. scoped read-only MCP config at `/tmp/.orbit-side-mcp.json`).
    for (host_file, guest_file) in &spec.ro_expose_files {
        if host_file.exists() {
            args.extend([
                "--ro-bind".into(),
                host_file.as_os_str().into(),
                guest_file.as_os_str().into(),
            ]);
        }
    }

    // 7. Optional egress bridge for host-configured domain allow/deny policies.
    if port.is_some() {
        let socket = spec
            .bridge_socket
            .as_deref()
            .ok_or_else(|| invalid("missing sandbox egress bridge socket"))?;
        let exe = match spec.bridge_exe.as_deref() {
            Some(p) => p.to_path_buf(),
            None => env::current_exe()?,
        };
        args.extend([
            "--ro-bind".into(),
            socket.as_os_str().into(),
            "/tmp/.orbit-egress.sock".into(),
            "--ro-bind".into(),
            exe.into(),
            "/tmp/.orbit-net-bridge".into(),
        ]);
    }

    // 8. Always `--chdir` to the exact literal `spec.cwd` (never canonicalized) so Claude `--resume`
    //    finds `~/.claude/projects/<sanitized-cwd>` and preserves KV Prompt Cache!
    args.extend(["--chdir".into(), spec.cwd.as_os_str().into(), "--".into()]);
    if let Some(port) = port {
        args.extend([
            "/tmp/.orbit-net-bridge".into(),
            "sandbox-bridge".into(),
            port.to_string().into(),
            "--".into(),
        ]);
    }
    Ok(args)
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn sbpl_escape_literal(path: &Path) -> io::Result<String> {
    let s = path
        .to_str()
        .filter(|s| !s.chars().any(char::is_control))
        .ok_or_else(|| invalid("invalid sandbox path"))?;
    Ok(format!(
        "\"{}\"",
        s.replace('\\', "\\\\").replace('"', "\\\"")
    ))
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn sbpl_escape_regex(raw: &str) -> io::Result<String> {
    if raw.chars().any(char::is_control) {
        return Err(invalid("invalid sandbox regex path"));
    }
    let mut escaped = String::with_capacity(raw.len() + 16);
    for ch in raw.chars() {
        match ch {
            '\\' | '.' | '+' | '*' | '?' | '(' | ')' | '[' | ']' | '{' | '}' | '^' | '$' | '|' => {
                escaped.push('\\');
                escaped.push(ch);
            }
            '"' => {
                escaped.push_str("\\\"");
            }
            _ => escaped.push(ch),
        }
    }
    Ok(escaped)
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn emit_sbpl_provider_dir_write_rules(
    p: &mut String,
    prov_canon: &Path,
    provider: ProviderKind,
    home_canon: Option<&Path>,
    cwd_canon: &Path,
) -> io::Result<()> {
    use std::fmt::Write;
    if cwd_canon.starts_with(prov_canon) {
        return Ok(());
    }
    let _ = writeln!(
        p,
        "(allow file-write* (subpath {}))",
        sbpl_escape_literal(prov_canon)?
    );
    if provider == ProviderKind::ClaudeCode
        && let Some(home_str) = home_canon.and_then(Path::to_str)
    {
        let escaped_home = sbpl_escape_regex(home_str)?;
        let _ = writeln!(
            p,
            "(allow file-write* (regex \"^{escaped_home}/\\\\.claude\\\\.json(\\\\..*)?$\"))"
        );
    }
    for entry in PROVIDER_CONFIG_POISON_ENTRIES {
        let locked = prov_canon.join(entry);
        let _ = writeln!(
            p,
            "(deny file-write* (subpath {}))",
            sbpl_escape_literal(&locked)?
        );
    }
    if let Some(prov_str) = prov_canon.to_str() {
        let escaped_prov = sbpl_escape_regex(prov_str)?;
        // Keep new top-level configuration files out of the provider root.
        // Existing runtime subdirectories retain their scoped write access.
        let _ = writeln!(
            p,
            "(deny file-write-create (regex \"^{escaped_prov}/[^/]+$\"))"
        );
        let _ = writeln!(
            p,
            "(deny file-write* (regex \"^{escaped_prov}/(.*/)?settings[^/]*\\\\.json$\"))"
        );
    }
    Ok(())
}

#[cfg(any(target_os = "macos", all(test, unix)))]
fn side_sbpl(spec: &SideSandboxSpec, port: Option<u16>) -> io::Result<String> {
    use std::fmt::Write;
    let home = PathBuf::from(env::var_os("HOME").ok_or_else(|| invalid("user home unavailable"))?);
    let home_canon = canonicalize_with_ancestor(&home).unwrap_or_else(|| home.clone());
    let cwd_canon = canonicalize_with_ancestor(&spec.cwd).unwrap_or_else(|| spec.cwd.clone());
    let orbit_home_canon =
        canonicalize_with_ancestor(&spec.orbit_home).unwrap_or_else(|| spec.orbit_home.clone());

    // Deny-default Seatbelt profile (blocks `launchctl submit`, `open -a`, `osascript` escapes).
    let mut p = String::from(
        "(version 1)\n\
         (deny default)\n\
         (allow process-exec process-fork)\n\
         (allow signal (target same-sandbox))\n\
         (allow sysctl-read)\n\
         (allow file-read*)\n\
         (allow file-ioctl (literal \"/dev/tty\") (literal \"/dev/dtracehelper\"))\n\
         (allow file-write-data (literal \"/dev/null\") (literal \"/dev/zero\") (literal \"/dev/tty\") (literal \"/dev/dtracehelper\"))\n\
         (allow ipc-posix-shm-read* ipc-posix-shm-write-data)\n\
         (allow mach-lookup\n\
           (global-name \"com.apple.SecurityServer\")\n\
           (global-name \"com.apple.SystemConfiguration.configd\")\n\
           (global-name \"com.apple.SystemConfiguration.DNSConfiguration\")\n\
           (global-name \"com.apple.dnssd.service\")\n\
           (global-name \"com.apple.TrustEvaluationAgent\")\n\
           (global-name \"com.apple.trustd.agent\")\n\
           (global-name \"com.apple.trustd\")\n\
           (global-name \"com.apple.ocspd\")\n\
           (global-name \"com.apple.CoreServices.coreservicesd\")\n\
           (global-name \"com.apple.system.opendirectoryd.libinfo\")\n\
           (global-name \"com.apple.system.opendirectoryd.membership\")\n\
           (global-name \"com.apple.system.logger\")\n\
           (global-name \"com.apple.system.notification_center\")\n\
           (global-name \"com.apple.cfprefsd.daemon\")\n\
           (global-name \"com.apple.cfprefsd.agent\")\n\
           (global-name \"com.apple.distributed_notifications@Uv3\")\n\
           (global-name \"com.apple.lsd.mapdb\")\n\
           (global-name \"com.apple.securityd.xpc\")\n\
           (global-name \"com.apple.networkd\")\n\
           (global-name \"com.apple.nesessionmanager.content-filter\"))\n",
    );

    // 1. Writable scratch locations (`/tmp`, `/private/tmp`, per-user `/private/var/folders/<xx>/<yy>`).
    let mut scratch_roots = BTreeSet::new();
    scratch_roots.insert(PathBuf::from("/tmp"));
    scratch_roots.insert(PathBuf::from("/private/tmp"));
    if let Ok(tmp) = env::temp_dir().canonicalize() {
        scratch_roots.insert(tmp.clone());
        // Include parent `/private/var/folders/<xx>/<yyyy>` covering both `T/` and `C/` caches.
        if tmp.starts_with("/private/var/folders")
            && let Some(parent) = tmp.parent()
            && parent.starts_with("/private/var/folders")
        {
            scratch_roots.insert(parent.to_path_buf());
        }
    }
    let provider_cache_name = match spec.provider {
        ProviderKind::ClaudeCode => Some("claude-cli-nodejs"),
        ProviderKind::Antigravity | ProviderKind::GeminiCli => Some("gemini"),
        ProviderKind::Pi => Some("pi"),
        _ => None,
    };
    if let Some(cache_name) = provider_cache_name {
        let lib_cache = home_canon.join("Library/Caches").join(cache_name);
        if !cwd_canon.starts_with(&lib_cache) {
            scratch_roots.insert(lib_cache);
        }
    }
    for root in scratch_roots {
        if !cwd_canon.starts_with(&root) {
            let _ = writeln!(
                p,
                "(allow file-write* (subpath {}))",
                sbpl_escape_literal(&root)?
            );
        }
    }

    // 2. Explicit workspace write locks BEFORE provider dir allow so `cwd == $HOME` works cleanly.
    let mut ro_workspaces = BTreeSet::new();
    ro_workspaces.insert(spec.cwd.clone());
    ro_workspaces.insert(cwd_canon.clone());
    for extra in &spec.extra_dirs {
        ro_workspaces.insert(extra.clone());
        if let Some(c) = canonicalize_with_ancestor(extra) {
            ro_workspaces.insert(c);
        }
    }
    for ws in &ro_workspaces {
        let _ = writeln!(
            p,
            "(deny file-write* (subpath {}))",
            sbpl_escape_literal(ws)?
        );
    }

    let validated_slot_canon = validated_active_account_slot_dir(spec, &orbit_home_canon);

    // 3. Active provider runtime dir writable (NEVER `~/.config` or `~/.local/share` wholesale!),
    //    immediately followed by config-poisoning write denies (last-match-wins). Skip host
    //    default provider write rules when running inside an isolated account slot so a `/btw`
    //    worker pinned to `slot_2` can never mutate the host default account's credentials.
    if validated_slot_canon.is_none()
        && let Some(prov_dir) = active_provider_runtime_dir(spec.provider, &home_canon)
    {
        let prov_canon = canonicalize_with_ancestor(&prov_dir).unwrap_or(prov_dir);
        emit_sbpl_provider_dir_write_rules(
            &mut p,
            &prov_canon,
            spec.provider,
            Some(&home_canon),
            &cwd_canon,
        )?;
    }

    // 4. Denied credential paths + entire `$ORBIT_HOME`.
    let mut denied = side_denied_credential_paths(spec, &home, validated_slot_canon.is_some())?;
    denied.insert(spec.orbit_home.clone());
    denied.insert(orbit_home_canon.clone());
    for path in &denied {
        if cwd_canon == *path
            || (cwd_canon.starts_with(path)
                && *path != orbit_home_canon
                && *path != spec.orbit_home)
        {
            continue;
        }
        let _ = writeln!(
            p,
            "(deny file-read* file-write* (subpath {}))",
            sbpl_escape_literal(path)?
        );
    }

    // 5. Safe re-exposures AFTER `$ORBIT_HOME` deny (last-match-wins; worktrees/extras stay RO,
    //    and at most the single validated active account-slot directory gets scoped access).
    //    Collect exact intermediate ancestor directories under `$ORBIT_HOME` so `lstat`/`realpath`
    //    traversal succeeds with `file-read-metadata` while `readdir` and sibling files stay denied.
    let mut orbit_ancestor_meta: BTreeSet<PathBuf> = BTreeSet::new();
    let mut record_orbit_ancestors = |target: &Path| {
        for root in [&spec.orbit_home, &orbit_home_canon] {
            if target.starts_with(root) && target != root {
                let mut cur = target.parent();
                while let Some(dir) = cur {
                    if !dir.starts_with(root) {
                        break;
                    }
                    orbit_ancestor_meta.insert(dir.to_path_buf());
                    if dir == root {
                        break;
                    }
                    cur = dir.parent();
                }
            }
        }
    };

    if cwd_canon.starts_with(&orbit_home_canon)
        && is_safe_orbit_home_subpath(&cwd_canon, &orbit_home_canon)
    {
        for w in [&spec.cwd, &cwd_canon] {
            record_orbit_ancestors(w);
            let _ = writeln!(
                p,
                "(allow file-read* (subpath {}))",
                sbpl_escape_literal(w)?
            );
        }
    }
    for extra in &spec.extra_dirs {
        let extra_canon = canonicalize_with_ancestor(extra).unwrap_or_else(|| extra.clone());
        if extra_canon.starts_with(&orbit_home_canon)
            && is_safe_orbit_home_subpath(&extra_canon, &orbit_home_canon)
        {
            for e in [extra, &extra_canon] {
                record_orbit_ancestors(e);
                let _ = writeln!(
                    p,
                    "(allow file-read* (subpath {}))",
                    sbpl_escape_literal(e)?
                );
            }
        }
    }
    let managed_tools_dir = orbit_home_canon.join("tools");
    if managed_tools_dir.is_dir() {
        let raw_tools = spec.orbit_home.join("tools");
        for t in [&raw_tools, &managed_tools_dir] {
            record_orbit_ancestors(t);
            let _ = writeln!(
                p,
                "(allow file-read* (subpath {}))",
                sbpl_escape_literal(t)?
            );
        }
    }
    if let Some(slot_canon) = validated_slot_canon {
        let mut slot_paths = BTreeSet::new();
        if let Some(raw_slot) = spec.active_account_slot_dir.as_deref() {
            slot_paths.insert(raw_slot.to_path_buf());
        }
        slot_paths.insert(slot_canon.clone());
        for s in &slot_paths {
            record_orbit_ancestors(s);
            let _ = writeln!(
                p,
                "(allow file-read* (subpath {}))",
                sbpl_escape_literal(s)?
            );
        }
        if let Some(slot_prov_dir) = active_provider_slot_runtime_dir(spec.provider, &slot_canon) {
            let slot_prov_canon =
                canonicalize_with_ancestor(&slot_prov_dir).unwrap_or(slot_prov_dir);
            emit_sbpl_provider_dir_write_rules(
                &mut p,
                &slot_prov_canon,
                spec.provider,
                None,
                &cwd_canon,
            )?;
        }
        // Re-apply any explicit admin `denied` path nested inside the active slot directory.
        for path in &denied {
            if *path != orbit_home_canon
                && *path != spec.orbit_home
                && (path.starts_with(&slot_canon)
                    || spec
                        .active_account_slot_dir
                        .as_deref()
                        .is_some_and(|raw| path.starts_with(raw)))
            {
                let _ = writeln!(
                    p,
                    "(deny file-read* file-write* (subpath {}))",
                    sbpl_escape_literal(path)?
                );
            }
        }
    }
    for (host_file, _) in &spec.ro_expose_files {
        record_orbit_ancestors(host_file);
        let _ = writeln!(
            p,
            "(allow file-read* (literal {}))",
            sbpl_escape_literal(host_file)?
        );
        if let Some(c) = canonicalize_with_ancestor(host_file)
            && c != *host_file
        {
            record_orbit_ancestors(&c);
            let _ = writeln!(
                p,
                "(allow file-read* (literal {}))",
                sbpl_escape_literal(&c)?
            );
        }
    }
    for ancestor in orbit_ancestor_meta {
        let _ = writeln!(
            p,
            "(allow file-read-metadata (literal {}))",
            sbpl_escape_literal(&ancestor)?
        );
    }

    // 6. Network policy (denied by `(deny default)` unless explicitly allowed or egress-proxied).
    if spec.allow_network && port.is_none() {
        p.push_str("(allow network*)\n");
    } else if let Some(port) = port {
        let _ = writeln!(
            p,
            "(allow network-outbound (remote tcp \"localhost:{port}\"))"
        );
    }

    // 7. Last-match-wins local Unix socket deny MUST come AFTER `(allow network*)` so `/btw`
    //    side-sessions with outbound internet access can NEVER connect to `$ORBIT_HOME/run/daemon.sock`
    //    or `$ORBIT_HOME/shims/*.sock`.
    let mut orbit_socket_roots = BTreeSet::new();
    orbit_socket_roots.insert(spec.orbit_home.clone());
    orbit_socket_roots.insert(orbit_home_canon);
    for root in orbit_socket_roots {
        let lit = sbpl_escape_literal(&root)?;
        let _ = writeln!(
            p,
            "(deny network-outbound (remote unix-socket (subpath {lit})))"
        );
        let _ = writeln!(p, "(deny network-bind (local unix-socket (subpath {lit})))");
    }

    Ok(p)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    #[tokio::test]
    async fn native_backend_enforces_read_and_write_rules() -> io::Result<()> {
        let _guard = crate::tests::SHIM_TEST_LOCK.lock().await;
        if !probe_sandbox_support().kernel_enforced {
            return Ok(());
        }
        let dir = tempfile::tempdir()?;
        let path = dir.path().canonicalize()?;
        let secret = path.join("private");
        fs::write(&secret, b"private fixture")?;
        let policy = SandboxPolicy {
            denied_read_paths: vec![secret.to_string_lossy().into()],
            ..Default::default()
        };
        let read = SandboxCommand::prepare(
            "/bin/cat".as_ref(),
            vec![secret.into()],
            &path,
            Some(&policy),
            None,
        )?;
        assert!(read.command().output().await?.stdout.is_empty());
        let touch = |name: &str, mode| {
            SandboxCommand::prepare(
                "/usr/bin/touch".as_ref(),
                vec![path.join(name).into()],
                &path,
                Some(&SandboxPolicy {
                    mode,
                    ..policy.clone()
                }),
                None,
            )
        };
        assert!(
            touch("ok", SandboxMode::WorkspaceWrite)?
                .command()
                .output()
                .await?
                .status
                .success()
        );
        assert!(
            !touch("blocked", SandboxMode::StrictReadOnly)?
                .command()
                .output()
                .await?
                .status
                .success()
        );
        let dev_null = SandboxCommand::prepare(
            "/bin/sh".as_ref(),
            vec!["-c".into(), "echo ok > /dev/null".into()],
            &path,
            Some(&SandboxPolicy {
                mode: SandboxMode::StrictReadOnly,
                ..policy.clone()
            }),
            None,
        )?;
        assert!(
            dev_null.command().output().await?.status.success(),
            "StrictReadOnly must allow writing data to /dev/null"
        );
        Ok(())
    }
    #[test]
    fn profiles_apply_mandatory_exclusions() -> io::Result<()> {
        let cwd = env::current_dir()?;
        let policy = SandboxPolicy::default();
        let mac = sbpl(&policy, &cwd, Some(32111), None)?;
        assert!(
            mac.contains("localhost:32111")
                && mac.contains("/.ssh")
                && mac.contains("(deny network*)")
                && mac.contains("(literal \"/dev/null\")")
        );
        let b = bubblewrap_args(&policy, &cwd, None, None, None)?;
        assert!(b.contains(&"--unshare-net".into()) && b.contains(&"--bind".into()));
        let b_net = bubblewrap_args(
            &policy,
            &cwd,
            Some(32111),
            Some(Path::new("/run/orbit/egress.sock")),
            Some(Path::new("/usr/local/bin/orbit")),
        )?;
        assert!(b_net.contains(&"/run/orbit/egress.sock".into()));
        assert!(b_net.contains(&"/usr/local/bin/orbit".into()));
        let strict = SandboxPolicy {
            mode: SandboxMode::StrictReadOnly,
            ..policy
        };
        assert!(!sbpl(&strict, &cwd, None, None)?.contains("(allow file-write*"));
        assert!(!bubblewrap_args(&strict, &cwd, None, None, None)?.contains(&"--bind".into()));

        // P0-5: Non-existent denied path under symlinked ancestor resolves canonical path too.
        let dir = tempfile::tempdir()?;
        let link = dir.path().join("link");
        std::os::unix::fs::symlink(dir.path(), &link)?;
        let missing = link.join("nonexistent-secret.json");
        let p2 = SandboxPolicy {
            denied_read_paths: vec![missing.to_string_lossy().into()],
            ..Default::default()
        };
        let denied = denied_paths(&p2)?;
        assert!(denied.contains(&dir.path().canonicalize()?.join("nonexistent-secret.json")));
        Ok(())
    }

    #[test]
    fn side_sbpl_is_deny_default_and_handles_cwd_home_and_orbit_worktree() -> io::Result<()> {
        let home = PathBuf::from(env::var_os("HOME").unwrap_or_else(|| "/tmp".into()));
        let orbit_home = home.join(".orbit");
        let worktree = orbit_home.join("worktrees/demo-wt");
        let attachments = orbit_home.join("attachments");
        let mcp_file = orbit_home.join("runtime/claude-side-mcp-test.json");

        // Case 1: cwd == $HOME (C6 precedence check)
        let spec_home = SideSandboxSpec {
            provider: ProviderKind::ClaudeCode,
            cwd: home.clone(),
            extra_dirs: vec![attachments.clone()],
            orbit_home: orbit_home.clone(),
            active_account_slot_dir: None,
            ro_expose_files: vec![(mcp_file.clone(), PathBuf::from("/tmp/.orbit-side-mcp.json"))],
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };
        let mac_home = side_sbpl(&spec_home, None)?;
        assert!(mac_home.contains("(deny default)"));
        assert!(!mac_home.contains("(allow default)"));
        assert!(!mac_home.contains("launchservicesd"));
        assert!(!mac_home.contains("appleevents"));
        assert!(!mac_home.contains("launchd.user"));
        assert!(mac_home.contains("(global-name \"com.apple.trustd.agent\")"));
        assert!(mac_home.contains("(global-name \"com.apple.trustd\")"));
        assert!(mac_home.contains("(allow network*)"));
        // Workspace deny must appear BEFORE provider runtime allow, which must appear BEFORE
        // config-poisoning denies (`settings.json`, `hooks`, `CLAUDE.md`)!
        let ws_deny_idx = mac_home
            .find(&format!(
                "(deny file-write* (subpath \"{}\"))",
                home.display()
            ))
            .expect("cwd deny present");
        let claude_allow_idx = mac_home
            .find(".claude\"))")
            .expect("claude dir allow present");
        let settings_deny_idx = mac_home
            .find("settings.json\"))")
            .expect("settings.json poison deny present");
        let orbit_deny_idx = mac_home
            .find(&format!(
                "(deny file-read* file-write* (subpath \"{}\"))",
                orbit_home.display()
            ))
            .expect("orbit_home deny present");
        let mcp_allow_idx = mac_home
            .find("claude-side-mcp-test.json\"))")
            .expect("mcp literal allow present");
        assert!(ws_deny_idx < claude_allow_idx);
        assert!(claude_allow_idx < settings_deny_idx);
        assert!(orbit_deny_idx < mcp_allow_idx);
        // Cross-provider isolation: codex & gemini creds denied for ClaudeCode
        assert!(mac_home.contains(".codex/auth.json"));
        assert!(mac_home.contains(".gemini/oauth_creds.json"));
        assert!(mac_home.contains(".config/gh"));

        // Case 2: cwd inside ~/.orbit/worktrees/... + allow_network = false
        let spec_wt = SideSandboxSpec {
            cwd: worktree.clone(),
            allow_network: false,
            ..spec_home
        };
        let mac_wt = side_sbpl(&spec_wt, None)?;
        assert!(!mac_wt.contains("(allow network*)"));
        let wt_orbit_deny = mac_wt
            .find(&format!(
                "(deny file-read* file-write* (subpath \"{}\"))",
                orbit_home.display()
            ))
            .expect("orbit_home deny");
        let wt_read_allow = mac_wt
            .find(&format!(
                "(allow file-read* (subpath \"{}\"))",
                worktree.display()
            ))
            .expect("worktree read re-exposure");
        assert!(wt_orbit_deny < wt_read_allow);
        Ok(())
    }

    #[test]
    fn side_bwrap_preserves_literal_chdir_and_scrubs_env() -> io::Result<()> {
        let dir = tempfile::tempdir()?;
        let real_ws = dir.path().join("real-ws");
        fs::create_dir_all(&real_ws)?;
        let sym_ws = dir.path().join("symlink-ws");
        std::os::unix::fs::symlink(&real_ws, &sym_ws)?;

        let fake_orbit = dir.path().join(".orbit");
        fs::create_dir_all(fake_orbit.join("runtime"))?;
        let mcp_file = fake_orbit.join("runtime/mcp.json");
        fs::write(&mcp_file, b"{}")?;

        let spec = SideSandboxSpec {
            provider: ProviderKind::ClaudeCode,
            cwd: sym_ws.clone(),
            extra_dirs: Vec::new(),
            orbit_home: fake_orbit,
            active_account_slot_dir: None,
            ro_expose_files: vec![(mcp_file, PathBuf::from("/tmp/.orbit-side-mcp.json"))],
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };
        let args = side_bubblewrap_args(&spec, None, None, None)?;
        let chdir_pos = args
            .iter()
            .position(|a| a == "--chdir")
            .expect("--chdir present");
        assert_eq!(
            args[chdir_pos + 1],
            sym_ws.as_os_str(),
            "--chdir must preserve the exact literal symlink cwd for Claude --resume KV cache"
        );
        assert!(args.contains(&OsString::from("/tmp/.orbit-side-mcp.json")));
        assert!(!args.contains(&OsString::from("--unshare-net")));
        assert!(
            !args.contains(&OsString::from("/var/run/docker.sock")),
            "bwrap mount destinations must be canonicalized (never `/var/run/docker.sock` symlink)"
        );

        let prepared = SideSandboxCommand::prepare_with_tier(
            "/bin/true".as_ref(),
            Vec::new(),
            &spec,
            SideSandboxTier::None,
        )?;
        assert!(prepared.remove.contains(&OsString::from("ORBIT_MCP_TOKEN")));
        assert!(
            prepared
                .remove
                .contains(&OsString::from("ORBIT_PAIRING_SECRET"))
        );
        assert!(prepared.remove.contains(&OsString::from("SSH_AUTH_SOCK")));
        assert!(prepared.remove.contains(&OsString::from("GITHUB_TOKEN")));
        assert!(prepared.remove.contains(&OsString::from("OPENAI_API_KEY")));
        assert!(prepared.remove.contains(&OsString::from("GEMINI_API_KEY")));
        assert!(
            !prepared
                .remove
                .contains(&OsString::from("ANTHROPIC_API_KEY")),
            "active provider API key must remain intact"
        );
        assert!(
            prepared
                .env
                .iter()
                .any(|(k, v)| k == "GIT_OPTIONAL_LOCKS" && v == "0")
        );
        assert!(
            prepared
                .env
                .iter()
                .any(|(k, v)| k == "GIT_CONFIG_PARAMETERS" && v == "'credential.helper='")
        );
        Ok(())
    }

    #[tokio::test]
    async fn side_sandbox_live_enforces_cow_and_ro_tiers() -> io::Result<()> {
        let _guard = crate::tests::SHIM_TEST_LOCK.lock().await;
        let probe = probe_side_sandbox_support_uncached(false, None);
        if !probe.kernel_enforced {
            return Ok(());
        }

        let tmp = tempfile::tempdir()?;
        let fake_orbit = tmp.path().join("orbit_home");
        let worktree = fake_orbit.join("worktrees/repo-1");
        let attachments = fake_orbit.join("attachments");
        let runtime = fake_orbit.join("runtime");
        fs::create_dir_all(&worktree)?;
        fs::create_dir_all(&attachments)?;
        fs::create_dir_all(&runtime)?;
        fs::write(worktree.join("hello.txt"), b"original")?;
        fs::write(fake_orbit.join("mcp-token"), b"super-secret-token")?;
        fs::write(attachments.join("img.txt"), b"attached-data")?;
        let mcp_file = runtime.join("claude-side-mcp.json");
        fs::write(&mcp_file, b"{\"scoped\":true}")?;

        let spec = SideSandboxSpec {
            provider: ProviderKind::ClaudeCode,
            cwd: worktree.clone(),
            extra_dirs: vec![attachments.clone()],
            orbit_home: fake_orbit.clone(),
            active_account_slot_dir: None,
            ro_expose_files: vec![(mcp_file, PathBuf::from("/tmp/.orbit-side-mcp.json"))],
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };

        // 1. Test KernelReadOnly tier (always supported when kernel_enforced is true):
        let home_dir = PathBuf::from(env::var_os("HOME").unwrap_or_else(|| "/tmp".into()));
        let probe_claude_settings =
            home_dir.join(".claude/orbit-btw-nonexistent-settings-probe.json");
        let ro_cmd = SideSandboxCommand::prepare_with_tier(
            "/bin/sh".as_ref(),
            vec![
                "-c".into(),
                format!(
                    "set -e; \
                     test \"$(cat hello.txt)\" = 'original'; \
                     test \"$(cat '{}/img.txt')\" = 'attached-data'; \
                     test ! -e '{}/mcp-token'; \
                     ! touch should_fail 2>/dev/null; \
                     ! touch '{}' 2>/dev/null; \
                     echo ok > /tmp/scratch_ro && test \"$(cat /tmp/scratch_ro)\" = 'ok'; \
                     echo 'a\nb' | wc -l >/dev/null",
                    attachments.display(),
                    fake_orbit.display(),
                    probe_claude_settings.display(),
                )
                .into(),
            ],
            &spec,
            SideSandboxTier::KernelReadOnly,
        )?;
        // Mirror the runtime launcher. sandbox-exec inherits its caller's
        // cwd, whereas bubblewrap explicitly changes into the worktree.
        let ro_out = ro_cmd.command().current_dir(&spec.cwd).output().await?;
        assert!(
            ro_out.status.success(),
            "KernelReadOnly live test failed: stderr={}",
            String::from_utf8_lossy(&ro_out.stderr)
        );
        assert!(!worktree.join("should_fail").exists());
        assert!(
            !probe_claude_settings.exists(),
            "KernelReadOnly must NEVER allow planting new files in provider root directory"
        );

        // 2. Test KernelOverlay tier when supported (Linux bwrap >= 0.8):
        if probe.tier == SideSandboxTier::KernelOverlay {
            let ov_cmd = SideSandboxCommand::prepare_with_tier(
                "/bin/sh".as_ref(),
                vec![
                    "-c".into(),
                    format!(
                        "set -e; \
                         test \"$(cat hello.txt)\" = 'original'; \
                         echo 'modified-in-cow' > hello.txt; \
                         test \"$(cat hello.txt)\" = 'modified-in-cow'; \
                         echo 'new-artifact' > build.tmp; \
                         test -f build.tmp; \
                         test ! -e '{}/mcp-token'; \
                         test \"$(cat /tmp/.orbit-side-mcp.json)\" = '{{\"scoped\":true}}'",
                        fake_orbit.display(),
                    )
                    .into(),
                ],
                &spec,
                SideSandboxTier::KernelOverlay,
            )?;
            let ov_out = ov_cmd.command().current_dir(&spec.cwd).output().await?;
            assert!(
                ov_out.status.success(),
                "KernelOverlay live test failed: stderr={}",
                String::from_utf8_lossy(&ov_out.stderr)
            );
            // Host workspace MUST remain 100% byte-identical!
            assert_eq!(fs::read_to_string(worktree.join("hello.txt"))?, "original");
            assert!(!worktree.join("build.tmp").exists());
        }
        Ok(())
    }

    #[test]
    fn active_account_slot_validation_rejects_escapes_and_exposes_only_target_slot()
    -> io::Result<()> {
        let tmp = tempfile::tempdir()?;
        let ws = tmp.path().join("ws");
        let orbit_home = tmp.path().join(".orbit");
        let agy_slot_2 = orbit_home.join("account_slots/antigravity/slot_2");
        let agy_slot_3 = orbit_home.join("account_slots/antigravity/slot_3");
        let claude_slot_1 = orbit_home.join("account_slots/claude_code/slot_1");
        let outside = tmp.path().join("outside");
        fs::create_dir_all(&ws)?;
        fs::create_dir_all(agy_slot_2.join(".gemini/antigravity-cli/log"))?;
        fs::create_dir_all(agy_slot_3.join(".gemini/antigravity-cli"))?;
        fs::create_dir_all(&claude_slot_1)?;
        fs::create_dir_all(&outside)?;
        let symlink_escape = orbit_home.join("account_slots/antigravity/slot_escape");
        std::os::unix::fs::symlink(&outside, &symlink_escape)?;

        let orbit_canon = fs::canonicalize(&orbit_home)?;
        let base_spec = |slot: Option<PathBuf>| SideSandboxSpec {
            provider: ProviderKind::Antigravity,
            cwd: ws.clone(),
            extra_dirs: Vec::new(),
            orbit_home: orbit_home.clone(),
            active_account_slot_dir: slot,
            ro_expose_files: Vec::new(),
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };

        // Valid single slot resolves to canonical path.
        let valid = base_spec(Some(agy_slot_2.clone()));
        assert_eq!(
            validated_active_account_slot_dir(&valid, &orbit_canon),
            Some(fs::canonicalize(&agy_slot_2)?)
        );
        assert!(
            valid
                .without_account_slot()
                .active_account_slot_dir
                .is_none()
        );

        // Invalid candidates are rejected unconditionally.
        for rejected in [
            orbit_home.join("account_slots"),
            orbit_home.join("account_slots/antigravity"),
            agy_slot_2.join(".gemini"),
            claude_slot_1.clone(),
            symlink_escape,
            orbit_home.join("account_slots/antigravity/default"),
            orbit_home.join("account_slots/antigravity/slot_missing"),
        ] {
            let s = base_spec(Some(rejected.clone()));
            assert_eq!(
                validated_active_account_slot_dir(&s, &orbit_canon),
                None,
                "must reject invalid active_account_slot_dir `{}`",
                rejected.display()
            );
        }

        // Verify Linux bwrap args expose ONLY slot_2 (never slot_3 or claude_slot_1).
        let slot_2_canon = fs::canonicalize(&agy_slot_2)?;
        let slot_3_canon = fs::canonicalize(&agy_slot_3)?;
        let bwrap_ro = side_bubblewrap_args(&valid, None, None, None)?;
        assert!(bwrap_ro.contains(&slot_2_canon.as_os_str().to_os_string()));
        assert!(!bwrap_ro.contains(&slot_3_canon.as_os_str().to_os_string()));
        assert!(
            bwrap_ro.contains(
                &fs::canonicalize(agy_slot_2.join(".gemini/antigravity-cli/log"))?
                    .as_os_str()
                    .to_os_string()
            ),
            "KernelReadOnly must bind safe antigravity-cli runtime subdirs inside active slot"
        );

        // Verify macOS Seatbelt profile re-allows ONLY slot_2 AFTER orbit_home deny and still
        // blocks config poisoning inside slot_2/.gemini/antigravity-cli.
        let sbpl_text = side_sbpl(&valid, None)?;
        let orbit_deny_idx = sbpl_text
            .find(&format!(
                "(deny file-read* file-write* (subpath \"{}\"))",
                orbit_canon.display()
            ))
            .expect("orbit_home deny present");
        let slot_read_idx = sbpl_text
            .find(&format!(
                "(allow file-read* (subpath \"{}\"))",
                slot_2_canon.display()
            ))
            .expect("active slot read allow present");
        let slot_write_idx = sbpl_text
            .find(&format!(
                "(allow file-write* (subpath \"{}\"))",
                slot_2_canon.join(".gemini").display()
            ))
            .expect("active slot .gemini write allow present");
        let slot_settings_deny_idx = sbpl_text
            .find(&format!(
                "(deny file-write* (subpath \"{}\"))",
                slot_2_canon
                    .join(".gemini/antigravity-cli/settings.json")
                    .display()
            ))
            .expect("active slot antigravity-cli/settings.json deny present");
        assert!(orbit_deny_idx < slot_read_idx);
        assert!(slot_read_idx < slot_write_idx);
        assert!(slot_write_idx < slot_settings_deny_idx);
        assert!(
            sbpl_text.contains(&format!(
                "(allow file-read-metadata (literal \"{}\"))",
                orbit_canon.display()
            )),
            "ancestor directory literal must allow file-read-metadata for realpath/EvalSymlinks traversal"
        );
        assert!(!sbpl_text.contains(&slot_3_canon.display().to_string()));
        Ok(())
    }

    #[tokio::test]
    async fn side_sandbox_live_exposes_only_active_account_slot_and_hides_siblings()
    -> io::Result<()> {
        let _guard = crate::tests::SHIM_TEST_LOCK.lock().await;
        let probe = probe_side_sandbox_support_uncached(false, None);
        if !probe.kernel_enforced {
            return Ok(());
        }

        let tmp = tempfile::tempdir()?;
        let ws = tmp.path().join("ws");
        let fake_orbit = tmp.path().join(".orbit");
        let slot_2 = fake_orbit.join("account_slots/antigravity/slot_2");
        let slot_3 = fake_orbit.join("account_slots/antigravity/slot_3");
        let claude_slot_1 = fake_orbit.join("account_slots/claude_code/slot_1");
        fs::create_dir_all(&ws)?;
        fs::create_dir_all(slot_2.join(".gemini/antigravity-cli/log"))?;
        fs::create_dir_all(slot_3.join(".gemini/antigravity-cli"))?;
        fs::create_dir_all(&claude_slot_1)?;

        fs::write(fake_orbit.join("mcp-token"), b"orbit-secret")?;
        fs::write(fake_orbit.join("accounts.json"), b"{\"slots\":[]}")?;
        fs::write(
            slot_2.join(".gemini/antigravity-cli/antigravity-oauth-token-unified"),
            b"slot2-token",
        )?;
        fs::write(
            slot_3.join(".gemini/antigravity-cli/antigravity-oauth-token-unified"),
            b"slot3-token",
        )?;
        fs::write(claude_slot_1.join(".credentials.json"), b"claude-secret")?;

        let spec = SideSandboxSpec {
            provider: ProviderKind::Antigravity,
            cwd: ws.clone(),
            extra_dirs: Vec::new(),
            orbit_home: fake_orbit.clone(),
            active_account_slot_dir: Some(slot_2.clone()),
            ro_expose_files: Vec::new(),
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };

        // 1. KernelReadOnly: active slot readable, safe runtime subdir writable, config root RO,
        //    and all sibling slots + $ORBIT_HOME secrets hidden.
        let ro_cmd = SideSandboxCommand::prepare_with_tier(
            "/bin/sh".as_ref(),
            vec![
                "-c".into(),
                format!(
                    "set -e; \
                     test \"$(cat '{slot2}/.gemini/antigravity-cli/antigravity-oauth-token-unified')\" = 'slot2-token'; \
                     test -d '{orbit}'; \
                     ! ls '{orbit}' >/dev/null 2>&1; \
                     test ! -e '{slot3}/.gemini/antigravity-cli/antigravity-oauth-token-unified'; \
                     test ! -e '{claude}/.credentials.json'; \
                     test ! -e '{orbit}/mcp-token'; \
                     test ! -e '{orbit}/accounts.json'; \
                     ! touch '{slot2}/.gemini/antigravity-cli/settings.json' 2>/dev/null; \
                     echo ok > '{slot2}/.gemini/antigravity-cli/log/ro-test.log'",
                    slot2 = slot_2.display(),
                    slot3 = slot_3.display(),
                    claude = claude_slot_1.display(),
                    orbit = fake_orbit.display(),
                )
                .into(),
            ],
            &spec,
            SideSandboxTier::KernelReadOnly,
        )?;
        // Mirror the runtime launcher. sandbox-exec inherits its caller's
        // cwd, whereas bubblewrap explicitly changes into the worktree.
        let ro_out = ro_cmd.command().current_dir(&spec.cwd).output().await?;
        assert!(
            ro_out.status.success(),
            "KernelReadOnly active-slot live test failed: stderr={}",
            String::from_utf8_lossy(&ro_out.stderr)
        );
        assert!(
            !slot_2
                .join(".gemini/antigravity-cli/settings.json")
                .exists(),
            "KernelReadOnly must never allow planting settings.json inside active slot"
        );
        let _ = fs::remove_file(slot_2.join(".gemini/antigravity-cli/log/ro-test.log"));

        // 2. KernelOverlay: active slot CoW-writable without mutating host, siblings stay hidden.
        if probe.tier == SideSandboxTier::KernelOverlay {
            let ov_cmd = SideSandboxCommand::prepare_with_tier(
                "/bin/sh".as_ref(),
                vec![
                    "-c".into(),
                    format!(
                        "set -e; \
                         test \"$(cat '{slot2}/.gemini/antigravity-cli/antigravity-oauth-token-unified')\" = 'slot2-token'; \
                         echo 'ephemeral-cow' > '{slot2}/.gemini/antigravity-cli/log/cow.log'; \
                         test \"$(cat '{slot2}/.gemini/antigravity-cli/log/cow.log')\" = 'ephemeral-cow'; \
                         test ! -e '{slot3}/.gemini/antigravity-cli/antigravity-oauth-token-unified'; \
                         test ! -e '{claude}/.credentials.json'; \
                         test ! -e '{orbit}/mcp-token'; \
                         test ! -e '{orbit}/accounts.json'",
                        slot2 = slot_2.display(),
                        slot3 = slot_3.display(),
                        claude = claude_slot_1.display(),
                        orbit = fake_orbit.display(),
                    )
                    .into(),
                ],
                &spec,
                SideSandboxTier::KernelOverlay,
            )?;
            let ov_out = ov_cmd.command().current_dir(&spec.cwd).output().await?;
            assert!(
                ov_out.status.success(),
                "KernelOverlay active-slot live test failed: stderr={}",
                String::from_utf8_lossy(&ov_out.stderr)
            );
            assert!(
                !slot_2.join(".gemini/antigravity-cli/log/cow.log").exists(),
                "KernelOverlay writes inside active slot must never mutate host slot"
            );
        }
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn side_isolated_slot_hides_host_default_credentials_and_skips_host_provider_writes()
    -> io::Result<()> {
        let dir = tempfile::tempdir()?;
        let ws = dir.path().join("ws");
        let fake_orbit = dir.path().join("orbit");
        let slot_2 = fake_orbit.join("account_slots/antigravity/slot_2");
        fs::create_dir_all(&ws)?;
        fs::create_dir_all(slot_2.join(".gemini/antigravity-cli"))?;

        let spec = SideSandboxSpec {
            provider: ProviderKind::Antigravity,
            cwd: ws.clone(),
            extra_dirs: Vec::new(),
            orbit_home: fake_orbit.clone(),
            active_account_slot_dir: Some(slot_2.clone()),
            ro_expose_files: Vec::new(),
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };

        let home = std::env::var_os("HOME").map(PathBuf::from).expect("HOME");
        let denied = side_denied_credential_paths(&spec, &home, true)?;
        assert!(
            denied.contains(&home.join(".gemini/antigravity-cli/antigravity-oauth-token-unified")),
            "isolated slot must deny host default unified oauth token"
        );
        assert!(
            denied.contains(&home.join(".gemini/oauth_creds.json")),
            "isolated slot must deny host default gemini oauth_creds.json"
        );
        assert!(
            !denied.contains(&home.join(".gemini/antigravity-cli")),
            "non-credential shared antigravity-cli dirs must remain readable for symlinks"
        );

        let sbpl = side_sbpl(&spec, None)?;
        let home_canon = fs::canonicalize(&home).unwrap_or(home.clone());
        let host_gemini_write = format!(
            "(allow file-write* (subpath \"{}\"))",
            home_canon.join(".gemini").display()
        );
        assert!(
            !sbpl.contains(&host_gemini_write),
            "macOS SBPL must not allow writes to host default ~/.gemini when isolated slot is active"
        );
        assert!(
            sbpl.contains("antigravity-oauth-token-unified"),
            "macOS SBPL must deny host default antigravity-oauth-token-unified"
        );
        Ok(())
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn dsh_side_sandbox_seeds_ephemeral_home_and_keeps_host_dsh_home_immutable()
    -> io::Result<()> {
        let _guard = crate::tests::SHIM_TEST_LOCK.lock().await;
        // Place fixture under `/var/tmp` so `wrapper_a` and `real_dsh_home` stay visible across
        // bwrap's `--tmpfs /tmp` (matching real installs under `$HOME/.local/bin` / `/srv`).
        let tmp = if Path::new("/var/tmp").is_dir() {
            tempfile::Builder::new()
                .prefix("orbit-dsh-sbx-")
                .tempdir_in("/var/tmp")?
        } else {
            tempfile::tempdir()?
        };
        let ws = tmp.path().join("ws");
        let orbit_home = tmp.path().join(".orbit");
        let real_dsh_home = tmp.path().join("dsh-home");
        let acp_profile = real_dsh_home.join("profiles/acp");
        let sessions_dir = real_dsh_home.join("sessions");
        fs::create_dir_all(&ws)?;
        fs::create_dir_all(&orbit_home)?;
        fs::create_dir_all(&acp_profile)?;
        fs::create_dir_all(&sessions_dir)?;
        fs::write(real_dsh_home.join(".credentials.yaml"), b"providers: {}\n")?;
        fs::write(acp_profile.join("cordis.yml"), b"[]\n")?;
        fs::write(acp_profile.join("cordis.patch.yml"), b"- name: test\n")?;
        fs::write(acp_profile.join("package.json"), b"{\"name\":\"acp\"}\n")?;
        fs::write(sessions_dir.join("private.json"), b"{\"secret\":true}\n")?;

        let wrapper_a = tmp.path().join("dsh-wrapper-a");
        fs::write(
            &wrapper_a,
            format!(
                "#!/bin/sh\nexport DSH_HOME={}\nexec /bin/sh \"$@\"\n",
                real_dsh_home.display()
            ),
        )?;
        let wrapper_b = tmp.path().join("dsh-wrapper-b");
        fs::write(
            &wrapper_b,
            format!(
                "#!/bin/sh\nexport DSH_HOME=\"${{DSH_HOME:-{}}}\"\n",
                real_dsh_home.display()
            ),
        )?;
        assert_eq!(
            parse_shell_wrapper_dsh_home(&wrapper_a).as_deref(),
            Some(real_dsh_home.as_path())
        );
        assert_eq!(
            parse_shell_wrapper_dsh_home(&wrapper_b).as_deref(),
            Some(real_dsh_home.as_path())
        );

        let scratch = tmp.path().join("scratch");
        fs::create_dir_all(&scratch)?;
        let (ephemeral_dir, target_canon) = seed_ephemeral_dsh_home(&real_dsh_home, &scratch)?;
        assert_eq!(target_canon, fs::canonicalize(&real_dsh_home)?);
        assert!(ephemeral_dir.join(".credentials.yaml").is_file());
        assert!(
            ephemeral_dir
                .join("profiles/acp/cordis.patch.yml")
                .is_file()
        );
        assert!(
            !ephemeral_dir.join("sessions").exists(),
            "ephemeral DSH home must never copy host sessions history"
        );

        // If kernel bwrap is available on this host, verify live KernelReadOnly execution:
        // writing profiles/acp/cordis.yml inside sandbox succeeds, while real host cordis.yml
        // stays byte-identical and workspace writes remain blocked with EROFS.
        let probe = probe_side_sandbox_support_uncached(false, None);
        if !probe.kernel_enforced {
            return Ok(());
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&wrapper_a, fs::Permissions::from_mode(0o755))?;
        }
        let spec = SideSandboxSpec {
            provider: ProviderKind::Dsh,
            cwd: ws.clone(),
            extra_dirs: Vec::new(),
            orbit_home: orbit_home.clone(),
            active_account_slot_dir: None,
            ro_expose_files: Vec::new(),
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };
        let cmd = SideSandboxCommand::prepare_with_tier(
            wrapper_a.as_os_str(),
            vec![
                "-c".into(),
                format!(
                    "set -e; \
                     test -f \"$DSH_HOME/profiles/acp/cordis.patch.yml\"; \
                     test ! -e \"$DSH_HOME/sessions/private.json\"; \
                     echo 'ephemeral-write' > \"$DSH_HOME/profiles/acp/cordis.yml\"; \
                     test \"$(cat \"$DSH_HOME/profiles/acp/cordis.yml\")\" = 'ephemeral-write'; \
                     ! touch '{}/ws_mutated' 2>/dev/null",
                    ws.display(),
                )
                .into(),
            ],
            &spec,
            SideSandboxTier::KernelReadOnly,
        )?;
        let out = cmd.command().output().await?;
        assert!(
            out.status.success(),
            "DSH KernelReadOnly sandbox live test failed: stderr={}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(
            fs::read_to_string(acp_profile.join("cordis.yml"))?,
            "[]\n",
            "host $DSH_HOME/profiles/acp/cordis.yml must remain untouched"
        );
        assert!(!ws.join("ws_mutated").exists());
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn side_sandbox_cleanup_repairs_mode_000_overlayfs_workdirs() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = tempfile::tempdir().expect("tempdir");
        let orbit_home = tmp.path().join("orbit_home");
        let scratch_base = orbit_home.join("btw-scratch");
        fs::create_dir_all(&scratch_base).expect("mkdir btw-scratch");

        // 1. Verify RAII `SideSandboxGuard::drop` cleans `0o000` `<workdir>/work` without leaking.
        let guard_dir = tempfile::Builder::new()
            .prefix("orbit-side-")
            .tempdir_in(&scratch_base)
            .expect("guard scratch");
        let guard_path = guard_dir.path().to_path_buf();
        let work_inner = guard_path.join("slot_wk/work");
        fs::create_dir_all(&work_inner).expect("mkdir slot_wk/work");
        fs::write(guard_path.join("slot_up/copied.db"), b"payload").unwrap_or_else(|_| {
            fs::create_dir_all(guard_path.join("slot_up")).expect("mkdir slot_up");
            fs::write(guard_path.join("slot_up/copied.db"), b"payload").expect("write");
        });
        fs::set_permissions(&work_inner, fs::Permissions::from_mode(0o000)).expect("chmod 000");
        drop(SideSandboxGuard {
            _profile: None,
            _scratch_dir: Some(guard_dir),
        });
        assert!(
            !guard_path.exists(),
            "SideSandboxGuard::drop must repair mode 000 overlayfs workdirs and delete scratch dir"
        );

        // 2. Verify `prune_stale_side_scratch_dirs` cleans leaked `0o000` `orbit-side-*` dirs on boot.
        let stale_path = scratch_base.join("orbit-side-leaked01");
        let stale_work = stale_path.join("home_wk/work");
        fs::create_dir_all(&stale_work).expect("mkdir stale work");
        fs::set_permissions(&stale_work, fs::Permissions::from_mode(0o000)).expect("chmod 000");
        prune_stale_side_scratch_dirs(&orbit_home, Duration::ZERO);
        assert!(
            !stale_path.exists(),
            "prune_stale_side_scratch_dirs must remove leaked mode-000 overlayfs directories"
        );
    }

    #[test]
    fn seatbelt_blocks_orbit_run_unix_socket_after_allow_network_last_match_wins() -> io::Result<()>
    {
        let tmp = tempfile::tempdir()?;
        let orbit_home = tmp.path().join("orbit_home");
        fs::create_dir_all(orbit_home.join("run"))?;
        let orbit_home_canon = orbit_home.canonicalize()?;

        // 1. `"run"` must never be classified as a safe re-exposable subpath under `$ORBIT_HOME`.
        assert!(
            !is_safe_orbit_home_subpath(&orbit_home_canon.join("run"), &orbit_home_canon),
            "$ORBIT_HOME/run must be blocked in ORBIT_HOME_SECRET_ENTRIES"
        );
        assert!(
            !is_safe_orbit_home_subpath(
                &orbit_home_canon.join("run/daemon.sock"),
                &orbit_home_canon
            ),
            "$ORBIT_HOME/run/daemon.sock must never be re-exposed into /btw sandboxes"
        );

        // 2. `side_sbpl` with `allow_network: true` must emit `(deny network-outbound (remote unix-socket ...))`
        //    and `(deny network-bind (local unix-socket ...))` strictly AFTER `(allow network*)`
        //    because macOS Seatbelt uses last-match-wins semantics and `connect(2)` matches `remote unix-socket`.
        let spec = SideSandboxSpec {
            provider: ProviderKind::ClaudeCode,
            cwd: tmp.path().to_path_buf(),
            extra_dirs: vec![orbit_home.join("run")],
            orbit_home: orbit_home.clone(),
            active_account_slot_dir: None,
            ro_expose_files: Vec::new(),
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };
        let profile = side_sbpl(&spec, None)?;
        let allow_net_idx = profile
            .find("(allow network*)")
            .expect("side_sbpl should emit (allow network*)");
        let deny_sock_rule = format!(
            "(deny network-outbound (remote unix-socket (subpath {})))",
            sbpl_escape_literal(&orbit_home_canon)?
        );
        let deny_bind_rule = format!(
            "(deny network-bind (local unix-socket (subpath {})))",
            sbpl_escape_literal(&orbit_home_canon)?
        );
        let deny_sock_idx = profile
            .find(&deny_sock_rule)
            .expect("side_sbpl must deny remote unix-socket connect under orbit_home");
        let deny_bind_idx = profile
            .find(&deny_bind_rule)
            .expect("side_sbpl must deny local unix-socket bind under orbit_home");
        assert!(
            deny_sock_idx > allow_net_idx && deny_bind_idx > allow_net_idx,
            "Seatbelt last-match-wins: unix-socket denies ({deny_sock_idx}, {deny_bind_idx}) must appear AFTER (allow network*) ({allow_net_idx})"
        );
        assert!(
            !profile.contains(&format!(
                "(allow file-read* (subpath {}))",
                sbpl_escape_literal(&orbit_home_canon.join("run"))?
            )),
            "extra_dirs pointing to $ORBIT_HOME/run must be rejected"
        );

        // 3. `sbpl` with `allow_network: true` and explicit `orbit_home` must also append the
        //    `remote unix-socket` connect deny and `local unix-socket` bind deny after `(allow default)`.
        let policy = SandboxPolicy {
            allow_network: true,
            denied_read_paths: vec![orbit_home_canon.join("run").to_string_lossy().into()],
            ..Default::default()
        };
        let main_sbpl = sbpl(&policy, tmp.path(), None, Some(&orbit_home))?;
        let allow_def_idx = main_sbpl.find("(allow default)").expect("allow default");
        let main_deny_sock_idx = main_sbpl
            .find(&deny_sock_rule)
            .expect("sbpl must deny remote unix-socket connect under explicit orbit_home");
        assert!(main_deny_sock_idx > allow_def_idx);
        Ok(())
    }
}
