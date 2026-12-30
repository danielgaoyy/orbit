//! Windows SCM and interactive-token Task Scheduler supervisors.
use super::ServiceRole;

#[derive(Debug)]
pub(crate) struct ElevationRequiredError;
impl std::fmt::Display for ElevationRequiredError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ORBIT_ELEVATION_REQUIRED: Run Orbit as Administrator to manage the matching SCM service")
    }
}
impl std::error::Error for ElevationRequiredError {}

fn parse_status(raw: &[u8]) -> anyhow::Result<serde_json::Value> {
    let value: serde_json::Value = serde_json::from_slice(raw)?;
    for field in [
        "has_supervisor",
        "has_live_daemon",
        "is_dev",
        "scm_matches_install_dir",
        "install_dir_refs_remaining",
        "requires_elevation_for_install_dir",
    ] {
        anyhow::ensure!(
            value.get(field).is_some_and(|v| v.is_boolean()),
            "invalid lifecycle status field {field}"
        );
    }
    anyhow::ensure!(
        value
            .get("task_names")
            .and_then(|v| v.as_array())
            .is_some_and(|names| names.iter().all(|v| v.is_string())),
        "invalid lifecycle tasks"
    );
    let refs = value["install_dir_refs"]
        .as_array()
        .ok_or_else(|| anyhow::anyhow!("missing install directory references"))?;
    anyhow::ensure!(
        refs.iter()
            .all(|entry| entry.as_str().is_some_and(|s| !s.is_empty()))
            && value["install_dir_ref_count"].as_u64() == Some(refs.len() as u64)
            && value["install_dir_refs_remaining"] == !refs.is_empty(),
        "inconsistent install directory references"
    );
    Ok(value)
}

fn verify_uninstall_status(raw: &[u8]) -> anyhow::Result<()> {
    let status = parse_status(raw)?;
    anyhow::ensure!(
        status["install_dir_refs_remaining"] == false,
        "Cannot remove orbit.exe. Ask each listed owner to migrate or remove these registrations for the indicated home, then retry uninstall: {}",
        status["install_dir_refs"]
    );
    Ok(())
}

fn quote(arg: &str) -> String {
    let mut out = String::from("\"");
    let mut slashes = 0;
    for c in arg.chars() {
        if c == '\\' {
            slashes += 1;
            continue;
        }
        if c == '"' {
            out.extend(std::iter::repeat_n('\\', slashes * 2 + 1));
        } else {
            out.extend(std::iter::repeat_n('\\', slashes));
        }
        out.push(c);
        slashes = 0;
    }
    out.extend(std::iter::repeat_n('\\', slashes * 2));
    out.push('"');
    out
}

fn xml(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}
fn task_xml(exe: &str, home: &str, sid: &str) -> String {
    let args = xml(&format!(
        "--headless {} --home {} daemon",
        quote(exe),
        quote(home)
    ));
    let sid = xml(sid);
    format!(
        r#"<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
<Triggers><LogonTrigger><Enabled>true</Enabled><UserId>{sid}</UserId></LogonTrigger></Triggers>
<Principals><Principal id="user"><UserId>{sid}</UserId><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
<Settings><MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy><DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries><StopIfGoingOnBatteries>false</StopIfGoingOnBatteries><Hidden>true</Hidden><ExecutionTimeLimit>PT0S</ExecutionTimeLimit><RestartOnFailure><Interval>PT1M</Interval><Count>5</Count></RestartOnFailure></Settings>
<Actions Context="user"><Exec><Command>%SystemRoot%\System32\conhost.exe</Command><Arguments>{args}</Arguments></Exec></Actions></Task>"#
    )
}
fn service_args(role: ServiceRole, exe: &str, home: &str, exists: bool) -> Vec<String> {
    [
        if exists { "config" } else { "create" },
        role.unit_name(),
        "binPath=",
        &format!(
            "{} --home {} service-run {}",
            quote(exe),
            quote(home),
            role.subcommand_arg()
        ),
        "start=",
        "auto",
        "obj=",
        r"NT AUTHORITY\LocalService",
    ]
    .map(str::to_owned)
    .to_vec()
}
fn failure_args(role: ServiceRole) -> [&'static str; 6] {
    [
        "failure",
        role.unit_name(),
        "reset=",
        "86400",
        "actions=",
        "restart/5000/restart/15000/restart/60000",
    ]
}

fn daemon_execution(args: &[std::ffi::OsString]) -> bool {
    let mut argv = args.iter().skip(1);
    let mut daemon = false;
    let mut service = false;
    while let Some(arg) = argv.next() {
        let Some(flag) = arg.to_str() else {
            return false;
        };
        match flag {
            "--home" | "--server" => {
                if argv.next().is_none() {
                    return false;
                }
            }
            "--json" | "--via-relay" => (),
            _ if flag.starts_with("--home=") || flag.starts_with("--server=") => (),
            "service-run" if !service && !daemon => service = true,
            "daemon" if !daemon => daemon = true,
            "--listen" | "--serve-web" | "--relay" if daemon && !service => {
                if argv.next().is_none() {
                    return false;
                }
            }
            _ if daemon
                && !service
                && ["--listen=", "--serve-web=", "--relay="]
                    .iter()
                    .any(|prefix| flag.starts_with(prefix)) => {}
            _ => return false,
        }
    }
    daemon
}

fn matches_identity(
    exe: &str,
    args: &[std::ffi::OsString],
    environment: &[std::ffi::OsString],
    start: u64,
    recorded: Option<u64>,
    expected: &[&str],
    home: &std::path::Path,
) -> bool {
    start != 0 && recorded == Some(start) && matches_command(exe, args, environment, expected, home)
}

fn matches_command(
    exe: &str,
    args: &[std::ffi::OsString],
    environment: &[std::ffi::OsString],
    expected: &[&str],
    home: &std::path::Path,
) -> bool {
    if expected == ["orbit", "daemon"] && !daemon_execution(args) {
        return false;
    }
    let Some((name, roles)) = expected.split_first() else {
        return false;
    };
    // Match the actual subcommand, not a string passed to "orbit run" or "orbit shim".
    let mut argv = args.iter().skip(1);
    let mut command = argv.next();
    let mut actual_home = None;
    while let Some(flag) = command.and_then(|a| a.to_str()) {
        match flag {
            "--home" => {
                let Some(value) = argv.next() else {
                    return false;
                };
                if actual_home.replace(std::path::Path::new(value)).is_some() {
                    return false;
                }
            }
            _ if flag.starts_with("--home=") => {
                if actual_home.is_some() {
                    return false;
                }
                actual_home = flag.strip_prefix("--home=").map(std::path::Path::new)
            }
            "--server" => {
                argv.next();
            }
            "--json" | "--via-relay" | "service-run" => {}
            _ if flag.starts_with("--server=") => {}
            _ => break,
        }
        command = argv.next();
    }
    // Global clap flags may also follow the subcommand.
    while let Some(arg) = argv.next() {
        let value = if arg == "--home" {
            let Some(value) = argv.next() else {
                return false;
            };
            Some(std::path::Path::new(value))
        } else {
            arg.to_str()
                .and_then(|s| s.strip_prefix("--home="))
                .map(std::path::Path::new)
        };
        if let Some(path) = value
            && actual_home.replace(path).is_some()
        {
            return false;
        }
    }
    // Resolve defaults from the target process. The caller may have a different profile.
    let env_path = |wanted: &str| {
        environment.iter().find_map(|entry| {
            let (name, value) = entry.to_str()?.split_once('=')?;
            name.eq_ignore_ascii_case(wanted)
                .then(|| std::path::Path::new(value))
        })
    };
    let default_home = env_path("USERPROFILE").map(|profile| profile.join(".orbit"));
    let actual_home = actual_home
        .or_else(|| env_path("ORBIT_HOME"))
        .or(default_home.as_deref());
    (*name != "orbit"
        || actual_home.is_some_and(|path| {
            path.is_absolute()
                && std::fs::canonicalize(path).is_ok_and(|actual| {
                    std::fs::canonicalize(home).is_ok_and(|wanted| wanted == actual)
                })
        }))
        && orbit_shim::matches_windows_executable_name(exe, name)
        && !args.is_empty()
        && roles
            .first()
            .is_none_or(|role| command.is_some_and(|arg| arg.eq_ignore_ascii_case(role)))
        && roles.iter().skip(1).all(|role| {
            args.iter()
                .skip(1)
                .any(|arg| arg.eq_ignore_ascii_case(role))
        })
}

const TASK_PREFIX: &str = "Orbit-Daemon-";
const LEGACY_TASK: &str = "OrbitDaemon";

fn independent_runtime(source: &std::path::Path, target: &std::path::Path) -> bool {
    let normalize = |p: &std::path::Path| {
        p.to_string_lossy()
            .replace('\\', "/")
            .trim_start_matches("//?/")
            .to_lowercase()
    };
    normalize(source)
        .rsplit_once('/')
        .is_some_and(|(parent, _)| !normalize(target).starts_with(&format!("{parent}/")))
}

fn packaged_runtime(exe: &std::path::Path) -> bool {
    exe.file_name()
        .is_some_and(|n| n.eq_ignore_ascii_case("orbit.exe"))
        && exe.parent().is_some_and(|parent| {
            ["orbit-desktop.exe", "uninstall.exe"]
                .iter()
                .any(|name| parent.join(name).is_file())
        })
}

#[test]
fn detects_custom_package() -> std::io::Result<()> {
    let dir = tempfile::tempdir()?;
    let custom = std::path::Path::new(r"D:\Apps\CustomOrbit\orbit.exe");
    assert!(!independent_runtime(
        custom,
        std::path::Path::new("d:/apps/customorbit/bin/orbit.exe")
    ));
    assert!(independent_runtime(
        custom,
        std::path::Path::new("C:/ProgramData/Orbit/bin/orbit.exe")
    ));
    let parent = dir.path().join("Apps/CustomOrbit");
    std::fs::create_dir_all(&parent)?;
    let exe = parent.join("orbit.exe");
    std::fs::write(&exe, b"")?;
    assert!(!packaged_runtime(&exe));
    for name in ["orbit-desktop.exe", "uninstall.exe"] {
        let path = parent.join(name);
        std::fs::write(&path, b"")?;
        assert!(packaged_runtime(&exe));
        std::fs::remove_file(path)?;
    }
    Ok(())
}

fn supervisor_task(name: &str, sid: &str) -> bool {
    if name.eq_ignore_ascii_case(LEGACY_TASK) {
        return true;
    }
    let prefix = format!("{TASK_PREFIX}{sid}-");
    name.get(..prefix.len())
        .is_some_and(|p| p.eq_ignore_ascii_case(&prefix))
        && name
            .get(prefix.len()..)
            .is_some_and(|hash| hash.len() == 16 && hash.bytes().all(|b| b.is_ascii_hexdigit()))
}

fn normalize_windows_exe_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('"').replace('/', "\\");
    if trimmed.is_empty() {
        return None;
    }
    let (prefix, rest, is_unc) = if let Some(unc) = trimmed
        .strip_prefix(r"\\?\UNC\")
        .or_else(|| trimmed.strip_prefix(r"\\?\unc\"))
    {
        let mut split = unc.splitn(3, '\\');
        let host = split.next().filter(|s| !s.is_empty())?;
        let share = split.next().filter(|s| !s.is_empty())?;
        (
            format!(
                r"\\{}\{}",
                host.to_ascii_lowercase(),
                share.to_ascii_lowercase()
            ),
            split.next().unwrap_or(""),
            true,
        )
    } else {
        let stripped = trimmed.strip_prefix(r"\\?\").unwrap_or(&trimmed);
        let bytes = stripped.as_bytes();
        if bytes.len() >= 3
            && bytes[0].is_ascii_alphabetic()
            && bytes[1] == b':'
            && bytes[2] == b'\\'
        {
            (
                format!("{}:", (bytes[0] as char).to_ascii_lowercase()),
                &stripped[3..],
                false,
            )
        } else {
            let unc = stripped.strip_prefix(r"\\")?;
            let mut split = unc.splitn(3, '\\');
            let host = split.next().filter(|s| !s.is_empty())?;
            let share = split.next().filter(|s| !s.is_empty())?;
            (
                format!(
                    r"\\{}\{}",
                    host.to_ascii_lowercase(),
                    share.to_ascii_lowercase()
                ),
                split.next().unwrap_or(""),
                true,
            )
        }
    };
    let mut parts: Vec<String> = Vec::new();
    for seg in rest.split('\\') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            parts.pop();
            continue;
        }
        parts.push(seg.to_ascii_lowercase());
    }
    if parts.is_empty() {
        Some(if is_unc {
            prefix
        } else {
            format!("{prefix}\\")
        })
    } else {
        Some(format!("{prefix}\\{}", parts.join("\\")))
    }
}

fn split_windows_args(cmd: &str) -> Vec<String> {
    let chars: Vec<char> = cmd.chars().collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < chars.len() {
        while i < chars.len() && chars[i].is_whitespace() {
            i += 1;
        }
        if i >= chars.len() {
            break;
        }
        let mut cur = String::new();
        let mut in_quotes = false;
        while i < chars.len() {
            match chars[i] {
                '\\' => {
                    let mut slashes = 0usize;
                    while i < chars.len() && chars[i] == '\\' {
                        slashes += 1;
                        i += 1;
                    }
                    if i < chars.len() && chars[i] == '"' {
                        for _ in 0..(slashes / 2) {
                            cur.push('\\');
                        }
                        if slashes % 2 == 1 {
                            cur.push('"');
                        } else {
                            in_quotes = !in_quotes;
                        }
                        i += 1;
                    } else {
                        for _ in 0..slashes {
                            cur.push('\\');
                        }
                    }
                }
                '"' => {
                    if in_quotes && i + 1 < chars.len() && chars[i + 1] == '"' {
                        cur.push('"');
                        i += 2;
                    } else {
                        in_quotes = !in_quotes;
                        i += 1;
                    }
                }
                c if !in_quotes && c.is_whitespace() => break,
                c => {
                    cur.push(c);
                    i += 1;
                }
            }
        }
        out.push(cur);
    }
    out
}

fn legacy_task(xml_text: &str, installer: &str) -> bool {
    let Some(target) = normalize_windows_exe_path(installer) else {
        return false;
    };
    let lower = xml_text.to_ascii_lowercase();
    let Some(exec_start) = lower.find("<exec>") else {
        return false;
    };
    let Some(exec_rel_end) = lower[exec_start..].find("</exec>") else {
        return false;
    };
    let exec_raw = &xml_text[exec_start..exec_start + exec_rel_end];
    let exec_lower = &lower[exec_start..exec_start + exec_rel_end];
    let field = |tag: &str| {
        let open = format!("<{tag}>");
        let close = format!("</{tag}>");
        let start = exec_lower.find(&open)? + open.len();
        let rel_end = exec_lower[start..].find(&close)?;
        Some(
            exec_raw[start..start + rel_end]
                .trim()
                .replace("&quot;", "\"")
                .replace("&apos;", "'")
                .replace("&amp;", "&"),
        )
    };
    let Some(cmd) = field("command") else {
        return false;
    };
    if normalize_windows_exe_path(&cmd).as_deref() == Some(target.as_str()) {
        return true;
    }
    let cmd_lower = cmd
        .trim_matches('"')
        .replace('/', "\\")
        .to_ascii_lowercase();
    if !cmd_lower.ends_with(r"\conhost.exe") && cmd_lower != "conhost.exe" {
        return false;
    }
    let Some(args) = field("arguments") else {
        return false;
    };
    let tokens = split_windows_args(&args);
    tokens.len() >= 2
        && tokens[0] == "--headless"
        && normalize_windows_exe_path(&tokens[1]).as_deref() == Some(target.as_str())
}

#[derive(Debug, PartialEq, Eq)]
enum ShutdownOutcome {
    Accepted,
    UnsupportedLegacyRoute,
}

fn shutdown_exchange(
    home: &std::path::Path,
    verify: impl FnOnce(&std::path::Path, &std::net::TcpStream) -> std::io::Result<()>,
) -> std::io::Result<ShutdownOutcome> {
    use std::{
        fs,
        io::{ErrorKind, Write},
    };
    let denied = ErrorKind::PermissionDenied;
    let mut io = verified_connection(home, verify)?;
    let port = io.get_ref().peer_addr()?.port();
    let token = home.join("mcp-token");
    orbit_shim::reject_if_symlink(&token)?;
    let (prefix, raw) = match fs::read_to_string(token) {
        Ok(value) => ("Authorization: Bearer ", value),
        Err(e) if e.kind() == ErrorKind::NotFound => {
            let path = home.join("pairing-secret");
            orbit_shim::reject_if_symlink(&path)?;
            ("X-Orbit-Pairing-Secret: ", fs::read_to_string(path)?)
        }
        Err(e) => return Err(e),
    };
    let value = raw.trim();
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_graphic()) {
        return Err(denied.into());
    }
    write!(
        io.get_mut(),
        "POST /internal/shutdown HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n{prefix}{value}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
    )?;
    match response_headers(&mut io)?.0 {
        200 | 204 => Ok(ShutdownOutcome::Accepted),
        // v0.15.26 has healthz but no shutdown route. Only classify the POST
        // on the same host- and PID-verified connection as a legacy response.
        404 => Ok(ShutdownOutcome::UnsupportedLegacyRoute),
        _ => Err(denied.into()),
    }
}

fn verified_connection(
    home: &std::path::Path,
    verify: impl FnOnce(&std::path::Path, &std::net::TcpStream) -> std::io::Result<()>,
) -> std::io::Result<std::io::BufReader<std::net::TcpStream>> {
    use std::{
        fs,
        io::{BufReader, ErrorKind, Read, Write},
        time::Duration,
    };
    let denied = ErrorKind::PermissionDenied;
    let key_path = home.join("host-keypair.json");
    orbit_shim::reject_if_symlink(&key_path)?;
    let key: orbit_crypto::HostIdentityKeypair =
        serde_json::from_reader(fs::File::open(key_path)?)?;
    let expected = key.host_id().map_err(|_| denied)?;
    let port = orbit_daemon::read_live_daemon_port(home);
    let timeout = Duration::from_secs(2);
    let stream = std::net::TcpStream::connect_timeout(&([127, 0, 0, 1], port).into(), timeout)?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    // Keep the verified connection open across both requests. No proxy or redirects.
    let mut io = BufReader::new(stream);
    write!(
        io.get_mut(),
        "GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"
    )?;
    let (status, len) = response_headers(&mut io)?;
    if status != 200 {
        return Err(denied.into());
    }
    let mut body = vec![0; len.filter(|n| *n <= 16384).ok_or(denied)?];
    io.read_exact(&mut body)?;
    let health: serde_json::Value = serde_json::from_slice(&body)?;
    if health.get("host_id").and_then(|v| v.as_str()) != Some(expected.as_str()) {
        return Err(denied.into());
    }
    verify(home, io.get_ref())?;
    Ok(io)
}

fn response_headers(reader: &mut impl std::io::BufRead) -> std::io::Result<(u16, Option<usize>)> {
    use std::io::{BufRead, ErrorKind, Read};
    let bad = ErrorKind::InvalidData;
    let mut limited = reader.take(16384);
    let mut line = String::new();
    limited.read_line(&mut line)?;
    let mut parts = line.split_ascii_whitespace();
    if !matches!(parts.next(), Some("HTTP/1.0" | "HTTP/1.1")) {
        return Err(bad.into());
    }
    let code = parts.next().and_then(|v| v.parse().ok()).ok_or(bad)?;
    let mut length = None;
    loop {
        line.clear();
        if limited.read_line(&mut line)? == 0 {
            return Err(bad.into());
        }
        if line == "\r\n" {
            return Ok((code, length));
        }
        let (name, value) = line.split_once(':').ok_or(bad)?;
        if name.eq_ignore_ascii_case("content-length") {
            if length.is_some() {
                return Err(bad.into());
            }
            length = Some(value.trim().parse().map_err(|_| bad)?);
        }
    }
}

#[cfg(windows)]
pub(super) mod native {
    use super::*;
    use std::{
        ffi::OsString,
        fs,
        path::{Path, PathBuf},
        process::Command,
        sync::OnceLock,
        time::Duration,
    };
    use windows_service::{
        define_windows_service,
        service::{
            ServiceControl, ServiceControlAccept, ServiceExitCode, ServiceState, ServiceStatus,
            ServiceType,
        },
        service_control_handler::{self, ServiceControlHandlerResult, ServiceStatusHandle},
        service_dispatcher,
    };
    static START: OnceLock<(ServiceRole, PathBuf)> = OnceLock::new();
    define_windows_service!(service_entry, service_main);

    fn system_root() -> PathBuf {
        std::env::var_os("SystemRoot")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .unwrap_or_else(|| PathBuf::from(r"C:\Windows"))
    }
    fn tool(name: &str) -> PathBuf {
        system_root().join("System32").join(name)
    }
    fn headless_cmd<S: AsRef<std::ffi::OsStr>>(program: S) -> Command {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(program);
        cmd.creation_flags(0x0800_0000);
        cmd
    }
    fn powershell5_cmd() -> Command {
        let mut cmd = headless_cmd(tool(r"WindowsPowerShell\v1.0\powershell.exe"));
        cmd.env("PSModulePath", tool(r"WindowsPowerShell\v1.0\Modules"));
        cmd
    }
    fn run(cmd: &mut Command) -> anyhow::Result<()> {
        let res = cmd.output()?;
        anyhow::ensure!(
            res.status.success(),
            "Windows supervisor returned {}: {}",
            res.status,
            String::from_utf8_lossy(&res.stderr)
        );
        Ok(())
    }
    use orbit_client_core::windows_acl::user_sid as sid;
    use orbit_daemon::platform::canonicalize_clean as canonical_windows_path;
    fn task_name(sid: &str, home: &Path) -> String {
        use sha2::{Digest, Sha256};
        use std::fmt::Write as _;
        let norm = home.to_string_lossy().to_ascii_lowercase();
        let digest = Sha256::digest(norm.as_bytes());
        let mut short = String::with_capacity(16);
        for b in &digest[..8] {
            let _ = write!(short, "{b:02x}");
        }
        format!("{TASK_PREFIX}{sid}-{short}")
    }
    fn lifecycle_command(mode: &str, role: ServiceRole, home: &Path, exe: &Path) -> Command {
        let mut cmd = powershell5_cmd();
        cmd.args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            include_str!("lifecycle.ps1"),
        ])
        .env("ORBIT_ACTION", mode)
        .env("ORBIT_SCM", role.unit_name())
        .env("ORBIT_ROLE", role.subcommand_arg())
        .env("ORBIT_REQUEST_HOME", home)
        .env("ORBIT_INSTALL", exe);
        cmd
    }

    #[derive(PartialEq, Eq)]
    enum Registration {
        Absent,
        Match,
        Conflict,
    }
    fn registration(role: ServiceRole, home: &Path, exe: &Path) -> anyhow::Result<Registration> {
        let output = lifecycle_command("inspect", role, home, exe).output()?;
        anyhow::ensure!(
            output.status.success(),
            "SCM discovery failed: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        match std::str::from_utf8(&output.stdout)?.trim() {
            "absent" => Ok(Registration::Absent),
            "match" => Ok(Registration::Match),
            "conflict" => Ok(Registration::Conflict),
            _ => anyhow::bail!("invalid SCM discovery result"),
        }
    }
    fn require_registration(role: ServiceRole, home: &Path, exe: &Path) -> anyhow::Result<()> {
        anyhow::ensure!(
            registration(role, home, exe)? == Registration::Match,
            "SCM executable, owner, role or home differs. Inspect {} before retrying",
            role.unit_name()
        );
        Ok(())
    }

    pub fn lifecycle(action: &str, home: &Path, install: Option<&Path>) -> anyhow::Result<()> {
        let home = if home.try_exists()? {
            canonical_windows_path(home)?
        } else {
            std::path::absolute(home)?
        };
        let role = ServiceRole::Daemon;
        use std::io::Write;
        let is_dev_check = action == "dev-check";
        let status = action == "status";
        if !is_dev_check && !status {
            anyhow::ensure!(
                matches!(action, "migrate" | "uninstall-cleanup"),
                "unknown lifecycle action"
            );
        }
        let exe = if is_dev_check || (status && install.is_none()) {
            PathBuf::new()
        } else {
            let install =
                install.ok_or_else(|| anyhow::anyhow!("--install-dir is required for {action}"))?;
            anyhow::ensure!(install.is_absolute(), "expected absolute install directory");
            canonical_windows_path(install)?.join("orbit.exe")
        };
        let stable = if is_dev_check || status {
            PathBuf::new()
        } else {
            super::super::resolve_user_home()
                .ok_or_else(|| anyhow::anyhow!("missing profile"))?
                .join(".local")
                .join("bin")
                .join("orbit.exe")
        };

        let live = status.then(|| verified_live_daemon(&home)).flatten();
        let invoke = |mode: &str, name: &str, xml: &str| -> anyhow::Result<Vec<u8>> {
            let mut child = lifecycle_command(mode, role, &home, &exe)
                .env(
                    "ORBIT_VERIFIED_PID",
                    live.map(|v| v.0.to_string()).unwrap_or_default(),
                )
                .env(
                    "ORBIT_VERIFIED_START",
                    live.map(|v| v.1.to_string()).unwrap_or_default(),
                )
                .env("ORBIT_TASK", name)
                .env("ORBIT_PREFIX", TASK_PREFIX)
                .env("ORBIT_LEGACY", LEGACY_TASK)
                .env("ORBIT_SCM", ServiceRole::Daemon.unit_name())
                .env("ORBIT_STABLE", &stable)
                .env("ORBIT_INSTALL", &exe)
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::piped())
                .spawn()?;
            if let Some(mut input) = child.stdin.take() {
                input.write_all(xml.as_bytes())?;
            }
            let out = child.wait_with_output()?;
            anyhow::ensure!(
                out.status.success(),
                "Task Scheduler: {}",
                String::from_utf8_lossy(&out.stderr)
            );
            Ok(out.stdout)
        };
        if status {
            println!("{}", parse_status(&invoke(action, "", "")?)?);
            return Ok(());
        }
        if is_dev_check {
            let out = invoke(action, "", "")?;
            let result = std::str::from_utf8(&out)?.trim();
            anyhow::ensure!(matches!(result, "dev" | "prod"), "invalid dev-check result");
            println!("{result}");
            return Ok(());
        }
        if registration(role, &home, &exe)? == Registration::Match {
            require_admin()?;
            if action == "migrate" {
                anyhow::ensure!(
                    independent_runtime(&exe, &machine_path()?),
                    "SCM runtime must be outside the installer directory"
                );
                let machine = machine_runtime(&exe)?;
                install_service_access(role, &home, &exe)?;
                require_registration(role, &home, &exe)?;
                run(lifecycle_command("scm-migrate", role, &home, &exe)
                    .env("ORBIT_STABLE", &machine))?;
                require_registration(role, &home, &machine)?;
                fs::write(marker(&home, role), "scm")?;
            } else {
                remove_service(role, &home, &exe)?;
                let file = marker(&home, role);
                if fs::read_to_string(&file).is_ok_and(|v| v == "scm") {
                    fs::remove_file(file)?;
                }
            }
        }
        let sid = sid()?;
        let tasks: Vec<[String; 3]> = serde_json::from_slice(&invoke("list", "", "")?)?;
        let mut staged = false;
        for [name, principal, xml] in tasks {
            if !supervisor_task(&name, &sid)
                || !principal.eq_ignore_ascii_case(&sid)
                || !legacy_task(&xml, &exe.to_string_lossy())
            {
                continue;
            }
            if action == "migrate" && !staged {
                anyhow::ensure!(
                    independent_runtime(&exe, &stable),
                    "install directory is the user runtime"
                );
                orbit_client_core::desktop_ops::stage_runtime(&exe, &stable)?;
                staged = true;
            }
            if action == "uninstall-cleanup" {
                super::super::stop_pid_file_process(&role.pid_file(&home))?;
            }
            invoke(action, &name, &xml)?;
            if action == "uninstall-cleanup" && name == task_name(&sid, &home) {
                let file = marker(&home, role);
                if fs::read_to_string(&file).is_ok_and(|v| v == "task") {
                    fs::remove_file(file)?;
                }
            }
        }
        if action == "uninstall-cleanup" {
            verify_uninstall_status(&invoke("status", "", "")?)?;
        }
        Ok(())
    }

    #[test]
    fn lifecycle_home_and_role_scope() -> anyhow::Result<()> {
        let parser = include_str!("lifecycle.ps1")
            .split_once("$service = Get-CimInstance")
            .ok_or_else(|| anyhow::anyhow!("missing parser"))?
            .0;
        let script = format!(
            r#"{parser}
$env:ORBIT_REQUEST_HOME='D:\Orbit Home'
$env:ORBIT_ROLE='daemon'
if (!(Same-Home '--home "D:/Orbit Home" service-run daemon' $true)) {{throw 'explicit service home'}}
if (!(Same-Home 'daemon --home="D:\Orbit Home"' $false)) {{throw 'explicit task home'}}
if (Same-Home '--home D:\Other service-run daemon' $true) {{throw 'foreign home'}}
if (Same-Home 'daemon' $false) {{throw 'default task leaked'}}
if (Same-Home '--home "D:\Orbit Home" service-run relay' $true) {{throw 'wrong role'}}
$env:ORBIT_REQUEST_HOME=Join-Path $env:USERPROFILE '.orbit'
if (!(Same-Home 'service-run daemon' $true)) {{throw 'default service'}}
foreach ($verb in @('up','down','status','restart','windows-lifecycle')) {{
 if (Same-Home ("daemon "+$verb) $false) {{throw 'management action'}}
}}
if (!(Same-Home 'daemon' $false)) {{throw 'default task'}}
$env:ORBIT_INSTALL='D:\Orbit App\orbit.exe'
function Get-CimInstance {{
    [pscustomobject]@{{Name='custom';StartName='Bob';PathName='"D:\Orbit App\orbit.exe" --home D:\Other service-run daemon'}}
    [pscustomobject]@{{Name='different';StartName='Bob';PathName='D:\Other\orbit.exe daemon'}}
}}
function Get-ScheduledTask {{
    [pscustomobject]@{{TaskPath='\nested\';TaskName='foreign';Principal=@{{UserId='Alice'}};Actions=@(
        @{{Execute='D:\Other\orbit.exe';Arguments='daemon'}},
        @{{Execute='conhost.exe';Arguments='--headless "D:\Orbit App\orbit.exe" --home="D:\Other Home" daemon'}},
        @{{Execute='D:\Orbit App\orbit.exe';Arguments='daemon'}}
    )}}
    [pscustomobject]@{{TaskPath='\';TaskName='dotseg';Principal=@{{UserId='Carol'}};Actions=@(
        @{{Execute='conhost.exe';Arguments='--headless "D:\Orbit App\.\orbit.exe" --home "D:\Carol Home" daemon'}}
    )}}
    [pscustomobject]@{{TaskPath='\';TaskName='verbatim';Principal=@{{UserId='Dave'}};Actions=@(
        @{{Execute='conhost.exe';Arguments='--headless "\\?\D:\Orbit App\orbit.exe" --home="D:\Dave Home" daemon'}}
    )}}
    [pscustomobject]@{{TaskPath='\';TaskName='mixed';Principal=@{{UserId='Eve'}};Actions=@(
        @{{Execute='conhost.exe';Arguments='--headless "D:/Orbit App/sub/../orbit.exe" --home="D:\Eve Home" daemon'}}
    )}}
    [pscustomobject]@{{TaskPath='\';TaskName='unquoted_verbatim';Principal=@{{UserId='Frank'}};Actions=@(
        @{{Execute='conhost.exe';Arguments='--headless \\?\D:\Orbit App\orbit.exe --home="D:\Frank Home" daemon'}}
    )}}
    [pscustomobject]@{{TaskPath='\';TaskName='nested_cmd';Principal=@{{UserId='Grace'}};Actions=@(
        @{{Execute='cmd.exe';Arguments='/d /s /c ""\\?\D:\Orbit App\orbit.exe" --home="D:\Grace Home" daemon"'}}
    )}}
}}
$refs = @(Install-References)
if ($refs.Count -ne 7 -or $refs[0] -ne 'service custom (principal=Bob, home=D:\Other)' -or $refs[1] -ne 'task \nested\foreign (principal=Alice, home=D:\Other Home)' -or $refs[2] -ne 'task \dotseg (principal=Carol, home=D:\Carol Home)' -or $refs[3] -ne 'task \verbatim (principal=Dave, home=D:\Dave Home)' -or $refs[4] -ne 'task \mixed (principal=Eve, home=D:\Eve Home)' -or $refs[5] -ne 'task \unquoted_verbatim (principal=Frank, home=D:\Frank Home)' -or $refs[6] -ne 'task \nested_cmd (principal=Grace, home=D:\Grace Home)') {{throw "unexpected references: $refs"}}
if (!(Install-Reference 'D:/Orbit App/./orbit.exe' 'daemon' 'task custom' 'Bob')) {{throw 'direct task'}}
if (!(Install-Reference '\\?\D:\Orbit App\orbit.exe' 'daemon' 'task verbatim direct' 'Bob')) {{throw 'direct verbatim task'}}
if (Install-Reference 'D:\Orbit App\orbit.exe.old' 'daemon' 'task stale' 'Bob') {{throw 'backup'}}
if (Install-Reference 'conhost.exe' '--headless "D:\Orbit App\orbit.exe.nsisbackup.1" daemon' 'task wrapped backup' 'Bob') {{throw 'wrapped backup'}}
$env:ORBIT_INSTALL="D:\O'Brien App\orbit.exe"
if (!(Install-Reference 'D:\O''Brien' "D:\O'Brien App\orbit.exe service-run daemon" 'service apostrophe' 'Bob')) {{throw 'apostrophe unquoted scm'}}
if (!(Install-Reference 'conhost.exe' "--headless \\?\D:\O'Brien App\.\orbit.exe daemon" 'task apostrophe wrapped' 'Bob')) {{throw 'apostrophe wrapped'}}
if (Install-Reference 'D:\O''Brien' "D:\O'Brien App\orbit.exe.old service-run daemon" 'service apostrophe backup' 'Bob') {{throw 'apostrophe backup'}}
"#
        );
        run(powershell5_cmd().args(["-NoProfile", "-NonInteractive", "-Command", &script]))
    }

    #[test]
    fn scm_migration_requires_matching_registration_and_preserves_args() -> anyhow::Result<()> {
        let script = include_str!("lifecycle.ps1");
        let (_, body) = script
            .split_once("function Normal")
            .ok_or_else(|| anyhow::anyhow!("missing lifecycle parser"))?;
        let (discovery, _) = body
            .split_once("$scheduler =")
            .ok_or_else(|| anyhow::anyhow!("missing SCM discovery"))?;
        // Inject CIM objects without registering or modifying an actual service.
        let probe=[
            r#"
$ErrorActionPreference='Stop'
$env:ORBIT_ROLE='daemon'
$env:ORBIT_SCM='orbit-daemon'
$env:ORBIT_REQUEST_HOME='D:\My home'
$env:ORBIT_INSTALL='D:\My app\orbit.exe'
$env:ORBIT_STABLE='C:\ProgramData\Orbit\bin\orbit.exe'
$sid='S-1-5-21-100'
function Get-CimInstance($Filter){[pscustomobject]@{PathName=$line; StartName=$principal}}
function Get-ItemProperty($LiteralPath){[pscustomobject]@{OrbitOwnerSid=$owner}}
function Invoke-CimMethod($InputObject,$MethodName,$Arguments){
    if ($Arguments.PathName -cne ('"'+$env:ORBIT_STABLE+'" --home "D:\My home" service-run daemon --json')) {throw 'lost args'}
    [pscustomobject]@{ReturnValue=0}
}
function Probe($line,$owner,$principal,$mode) {
function Normal"#,
            &discovery.replace("exit 0","return"),
            r#"
}
$cmd='"D:\My app\orbit.exe" --home "D:\My home" service-run daemon --json'
$local='NT AUTHORITY\LocalService'
if ((Probe $cmd $sid $local inspect) -ne 'match'){throw 'expected match'}
if ((Probe $cmd 'S-1-5-21-099' $local inspect) -ne 'conflict'){throw 'foreign owner'}
if ((Probe $cmd $sid 'S-1-5-21-099' inspect) -ne 'conflict'){throw 'foreign principal'}
foreach($bad in @($cmd.Replace('daemon','relay'),$cmd.Replace('My home','Other home'),$cmd.Replace('My app','Other app'))){
 if ((Probe $bad $sid $local inspect) -ne 'conflict'){throw 'foreign service'}
}
Probe $cmd $sid $local scm-migrate
'Mocked SCM role, owner, principal, home, executable and migration arguments passed'
"#,
        ].concat();
        run(powershell5_cmd().args(["-NoProfile", "-NonInteractive", "-Command", &probe]))
    }

    #[test]
    fn service_acl_is_role_scoped_and_recursive() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let home = canonical_windows_path(dir.path())?;
        let shims = home.join("shims");
        fs::create_dir(&shims)?;
        let endpoint = shims.join("pty.sock");
        let relay = home.join("relay.json");
        for path in [&endpoint, &relay] {
            fs::write(path, b"test")?;
            orbit_client_core::windows_acl::restrict_file(path, false)?;
        }
        let check = |path: &Path, id: &str, wanted: bool| -> anyhow::Result<()> {
            run(powershell5_cmd()
                .env("CHECK_PATH",path).env("CHECK_ID",id).env("WANTED",if wanted{"yes"}else{"no"})
                .args(["-NoProfile","-NonInteractive","-Command","if ((Get-Acl -LiteralPath $env:CHECK_PATH).Sddl.Contains($env:CHECK_ID) -ne ($env:WANTED -eq 'yes')) {throw 'service grant mismatch'}"]))
        };
        service_resources(ServiceRole::Relay, &home, true)?;
        check(&home, "S-1-5-80-1308913816-", false)?;
        check(&relay, "S-1-5-80-1308913816-", true)?;
        service_resources(ServiceRole::Daemon, &home, true)?;
        check(&endpoint, "S-1-5-80-193592288-", true)?;
        let scratch = home.join("scratch");
        assert!(scratch.is_dir());
        check(&scratch, "S-1-5-80-193592288-", true)?;
        let inherited = tempfile::tempdir_in(&scratch)?;
        check(inherited.path(), "S-1-5-80-193592288-", true)?;
        service_resources(ServiceRole::Daemon, &home, false)?;
        check(&endpoint, "S-1-5-80-193592288-", false)?;
        check(&scratch, "S-1-5-80-193592288-", false)?;
        service_resources(ServiceRole::Relay, &home, false)?;
        check(&relay, "S-1-5-80-1308913816-", false)
    }

    #[test]
    fn elevated_runtime_removes_unrelated_explicit_grants() -> anyhow::Result<()> {
        if require_admin().is_err() {
            return Ok(());
        }
        let dir = tempfile::tempdir()?;
        let bin = canonical_windows_path(dir.path())?.join("bin");
        fs::create_dir(&bin)?;
        let exe = bin.join("orbit.exe");
        fs::write(&exe, b"test")?;
        for path in [&bin, &exe] {
            run(headless_cmd(tool("icacls.exe"))
                .arg(path)
                .args(["/grant", "*S-1-1-0:F"]))?;
            secure_machine(path)?;
            run(powershell5_cmd().env("CHECK_PATH",path)
                .args(["-NoProfile","-NonInteractive","-Command","$acl=Get-Acl -LiteralPath $env:CHECK_PATH; if ($acl.Sddl.Contains(';;;WD)') -or !$acl.AreAccessRulesProtected -or $acl.Access.Count -ne 3) {throw 'unexpected machine ACL'}"]))?;
        }
        Ok(())
    }

    #[test]
    fn powershell5_cmd_succeeds_with_poisoned_pwsh7_psmodulepath() -> anyhow::Result<()> {
        const STAGE_ENV: &str = "ORBIT_TEST_CLI_POISONED_PSMODULEPATH_STAGE";
        const TARGET_ENV: &str = "ORBIT_TEST_CLI_POISONED_TARGET";
        if std::env::var(STAGE_ENV).as_deref() == Ok("child") {
            let poisoned = std::env::var_os("PSModulePath")
                .map(|v| v.to_string_lossy().into_owned())
                .unwrap_or_default();
            anyhow::ensure!(
                poisoned.contains("fake_ps7_modules"),
                "child must inherit poisoned PSModulePath: {poisoned}"
            );
            let target = PathBuf::from(
                std::env::var_os(TARGET_ENV)
                    .ok_or_else(|| anyhow::anyhow!("missing target path"))?,
            );
            return run(powershell5_cmd().env("CHECK_PATH", &target).args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "$ErrorActionPreference='Stop'; $null = Get-Acl -LiteralPath $env:CHECK_PATH",
            ]));
        }

        let dir = tempfile::tempdir()?;
        let fake_modules = dir.path().join("fake_ps7_modules");
        let fake_sec = fake_modules.join("Microsoft.PowerShell.Security");
        fs::create_dir_all(&fake_sec)?;
        fs::write(
            fake_sec.join("Microsoft.PowerShell.Security.psd1"),
            "@{ GUID = 'a94c8c7e-9810-47c0-b8af-65d89c14031f'; ModuleVersion = '7.0.0.0'; PowerShellVersion = '7.0'; CompatiblePSEditions = @('Core'); RootModule = 'Microsoft.PowerShell.Security.NonExistent.dll'; CmdletsToExport = @('Get-Acl', 'Set-Acl') }\r\n",
        )?;
        let target = dir.path().join("probe.txt");
        fs::write(&target, b"ok")?;
        let poisoned = format!(
            "{};{};{}",
            fake_modules.display(),
            r"C:\Program Files\PowerShell\7\Modules",
            tool(r"WindowsPowerShell\v1.0\Modules").display()
        );
        // Negative control: unisolated powershell.exe inheriting poisoned PSModulePath fails Get-Acl.
        let mut raw_cmd = powershell5_cmd();
        let raw = raw_cmd
            .env("PSModulePath", &poisoned)
            .env("CHECK_PATH", &target)
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "$ErrorActionPreference='Stop'; $null = Get-Acl -LiteralPath $env:CHECK_PATH",
            ])
            .output()?;
        let raw_stderr = String::from_utf8_lossy(&raw.stderr).to_ascii_lowercase();
        anyhow::ensure!(
            !raw.status.success()
                && (raw_stderr.contains("microsoft.powershell.security")
                    || raw_stderr.contains("couldnotautoloadmatchingmodule")
                    || raw_stderr.contains("powershellversion")),
            "expected unisolated powershell.exe to fail module auto-load under poisoned PSModulePath; status={:?}, stderr={}",
            raw.status,
            String::from_utf8_lossy(&raw.stderr)
        );
        let exe = std::env::current_exe()?;
        let child = headless_cmd(exe)
            .args([
                "--exact",
                "service::windows::native::powershell5_cmd_succeeds_with_poisoned_pwsh7_psmodulepath",
            ])
            .env(STAGE_ENV, "child")
            .env(TARGET_ENV, &target)
            .env("PSModulePath", &poisoned)
            .output()?;
        let stdout = String::from_utf8_lossy(&child.stdout);
        let stderr = String::from_utf8_lossy(&child.stderr);
        anyhow::ensure!(
            child.status.success() && stdout.contains("1 passed"),
            "isolated powershell5_cmd child failed under poisoned PSModulePath:\nstdout: {stdout}\nstderr: {stderr}"
        );
        Ok(())
    }

    fn marker(home: &Path, role: ServiceRole) -> PathBuf {
        home.join(format!("{}.supervisor", role.unit_name()))
    }
    fn snapshot(pid: u32) -> Option<sysinfo::System> {
        use sysinfo::{Pid, ProcessRefreshKind, ProcessesToUpdate, System, UpdateKind};
        let mut system = System::new().ok()?;
        system.refresh_processes_specifics(
            ProcessesToUpdate::Some(&[Pid::from_u32(pid)]),
            true,
            ProcessRefreshKind::nothing()
                .with_cmd(UpdateKind::Always)
                .with_environ(UpdateKind::Always)
                .with_exe(UpdateKind::Always),
        );
        Some(system)
    }

    pub fn process_start(pid: u32) -> Option<u64> {
        let start = snapshot(pid)?
            .process(sysinfo::Pid::from_u32(pid))?
            .start_time();
        (start > 0).then_some(start)
    }

    pub fn discover(pid: u32, expected: &[&str]) -> bool {
        if pid <= 1 || pid == std::process::id() {
            return false;
        }
        let Some(system) = snapshot(pid) else {
            return false;
        };
        let Some(process) = system.process(sysinfo::Pid::from_u32(pid)) else {
            return false;
        };
        if expected == ["orbit", "daemon"] && !daemon_execution(process.cmd()) {
            return false;
        }
        expected.first().is_some_and(|name| {
            process
                .exe()
                .and_then(Path::file_name)
                .and_then(|p| p.to_str())
                .is_some_and(|p| orbit_shim::matches_windows_executable_name(p, name))
        }) && expected.iter().skip(1).all(|role| {
            process
                .cmd()
                .iter()
                .skip(1)
                .any(|a| a.eq_ignore_ascii_case(role))
        })
    }

    pub(super) fn verify_listener(
        home: &Path,
        stream: &std::net::TcpStream,
        record: (u32, Option<u64>),
        start: u64,
    ) -> std::io::Result<()> {
        let raw = fs::read_to_string(home.join("daemon.pid"))?;
        let denied = std::io::ErrorKind::PermissionDenied;
        let (pid, recorded) = super::super::parse_pid(&raw).ok_or(denied)?;
        if pid <= 1
            || (pid, recorded) != record
            || start == 0
            || recorded.is_some_and(|ts| ts != start)
        {
            return Err(denied.into());
        }
        let system = snapshot(pid).ok_or(denied)?;
        let p = system.process(sysinfo::Pid::from_u32(pid)).ok_or(denied)?;
        let exe = p
            .exe()
            .and_then(Path::file_name)
            .and_then(|v| v.to_str())
            .ok_or(denied)?;
        // A legacy record still needs the exact listener, command and home.
        if p.start_time() != start
            || !matches_command(exe, p.cmd(), p.environ(), &["orbit", "daemon"], home)
        {
            return Err(denied.into());
        }
        let local = stream.local_addr()?.to_string();
        let peer = stream.peer_addr()?.to_string();
        let output = headless_cmd(tool("netstat.exe"))
            .args(["-ano", "-p", "TCP"])
            .output()?;
        if !output.status.success()
            || !String::from_utf8_lossy(&output.stdout).lines().any(|line| {
                let mut fields = line.split_whitespace();
                fields.next() == Some("TCP")
                    && fields.next() == Some(peer.as_str())
                    && fields.next() == Some(local.as_str())
                    && fields.last().and_then(|s| s.parse::<u32>().ok()) == Some(pid)
            })
        {
            return Err(denied.into());
        }
        Ok(())
    }

    pub fn stop_verified(file: &Path, pid: u32, recorded: Option<u64>, expected: &[&str]) -> bool {
        let Some(home) = file.parent() else {
            return false;
        };
        let Some(start) = process_start(pid) else {
            return false;
        };
        if recorded.is_some_and(|ts| ts != start) {
            return false;
        }
        let mut legacy = false;
        if expected == ["orbit", "daemon"] {
            legacy = match shutdown_exchange(home, |h, stream| {
                verify_listener(h, stream, (pid, recorded), start)
            }) {
                Ok(ShutdownOutcome::Accepted) => false,
                Ok(ShutdownOutcome::UnsupportedLegacyRoute) => true,
                Err(_) => return false,
            };
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            while !legacy && std::time::Instant::now() < deadline {
                let released = match fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .open(home.join("daemon.lock"))
                {
                    Ok(lock) => lock.try_lock().is_ok(),
                    Err(e) => e.kind() == std::io::ErrorKind::NotFound,
                };
                if released && orbit_shim::windows_pid_confirmed_absent(pid) {
                    return true;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        // A numeric record is never evidence of creation time. Require fresh
        // listener ownership and host identity even after authenticated shutdown.
        if (legacy || recorded.is_none())
            && (expected != ["orbit", "daemon"]
                || verified_connection(home, |h, stream| {
                    verify_listener(h, stream, (pid, recorded), start)
                })
                .is_err())
        {
            return false;
        }
        // Pin the process handle and recheck creation time before terminating. Never end
        // the scheduler job or a process tree, which could include live shims.
        let Some(system) = snapshot(pid) else {
            return false;
        };
        let Some(process) = system.process(sysinfo::Pid::from_u32(pid)) else {
            return orbit_shim::windows_pid_confirmed_absent(pid);
        };
        let Some(exe) = process
            .exe()
            .and_then(Path::file_name)
            .and_then(|p| p.to_str())
        else {
            return false;
        };
        let verified = match recorded {
            Some(_) => matches_identity(
                exe,
                process.cmd(),
                process.environ(),
                process.start_time(),
                recorded,
                expected,
                home,
            ),
            None => {
                process.start_time() == start
                    && matches_command(exe, process.cmd(), process.environ(), expected, home)
            }
        };
        if !verified {
            return false;
        }
        // Force handle acquisition before checking creation time so PID reuse cannot
        // redirect termination between the check and Kill.
        if run(powershell5_cmd()
            .env("ORBIT_STOP_PID",pid.to_string()).env("ORBIT_STOP_START",start.to_string())
            .args(["-NoProfile","-NonInteractive","-Command",r#"
                $ErrorActionPreference='Stop'
                $process=[Diagnostics.Process]::GetProcessById([int]$env:ORBIT_STOP_PID)
                $null=$process.Handle
                if ([DateTimeOffset]::new($process.StartTime).ToUnixTimeSeconds() -ne [long]$env:ORBIT_STOP_START) { throw 'PID changed' }
                $process.Kill()
                if (!$process.WaitForExit(5000)) { throw 'Process did not exit' }
            "#])).is_err() {
            return false;
        }
        for _ in 0..50 {
            if orbit_shim::windows_pid_confirmed_absent(pid)
                && super::super::verify_lock_released(file).is_ok()
            {
                return true;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        false
    }

    fn machine_path() -> anyhow::Result<PathBuf> {
        let base = PathBuf::from(
            std::env::var_os("ProgramData")
                .ok_or_else(|| anyhow::anyhow!("missing ProgramData"))?,
        );
        anyhow::ensure!(base.is_absolute(), "expected absolute ProgramData");
        Ok(base.join("Orbit").join("bin").join("orbit.exe"))
    }

    fn require_admin() -> anyhow::Result<()> {
        let status=powershell5_cmd().args(["-NoProfile","-NonInteractive","-Command",
            "$ErrorActionPreference='Stop'; if (!([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { exit 5 }"]).status()?;
        if status.code() == Some(5) {
            return Err(ElevationRequiredError.into());
        }
        anyhow::ensure!(status.success(), "failed to determine elevation");
        Ok(())
    }

    fn verified_live_daemon(home: &Path) -> Option<(u32, u64)> {
        let file = home.join("daemon.pid");
        orbit_shim::reject_if_symlink(&file).ok()?;
        let (pid, recorded) = super::super::parse_pid(&fs::read_to_string(file).ok()?)?;
        let start = recorded?;
        verified_connection(home, |h, stream| {
            verify_listener(h, stream, (pid, recorded), start)
        })
        .ok()?;
        Some((pid, start))
    }

    fn secure_machine(path: &Path) -> anyhow::Result<()> {
        use std::os::windows::fs::MetadataExt;
        for p in path.ancestors() {
            anyhow::ensure!(
                p.symlink_metadata()?.file_attributes() & 0x400 == 0,
                "runtime reparse point: {}",
                p.display()
            );
        }
        run(powershell5_cmd().env("ORBIT_MACHINE_PATH", path).args([
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            include_str!("machine_acl.ps1"),
        ]))
    }

    fn machine_runtime(source: &Path) -> anyhow::Result<PathBuf> {
        require_admin()?;
        let target = machine_path()?;
        let bin = target
            .parent()
            .ok_or_else(|| anyhow::anyhow!("missing runtime bin"))?;
        let root = bin
            .parent()
            .ok_or_else(|| anyhow::anyhow!("missing runtime root"))?;
        for dir in [root, bin] {
            orbit_client_core::windows_acl::reject_links(dir)?;
            if !dir.try_exists()? {
                fs::create_dir(dir)?;
            }
            secure_machine(dir)?;
        }
        orbit_client_core::windows_acl::reject_links(&target)?;
        anyhow::ensure!(
            !packaged_runtime(source) || independent_runtime(source, &target),
            "installer overlaps machine runtime"
        );
        orbit_client_core::desktop_ops::stage_runtime(source, &target)?;
        secure_machine(&target)?;
        Ok(target)
    }

    /// Resolve the replacement action for this user's task. The regular /Create /F
    /// registration below replaces the old action without deleting other homes' tasks.
    pub fn migrate_legacy_install_dir_tasks(exe: &Path, name: &str) -> anyhow::Result<PathBuf> {
        let query = headless_cmd(tool("schtasks.exe"))
            .args(["/Query", "/TN", name, "/XML"])
            .output()?;
        let bytes = &query.stdout;
        let task = if bytes.contains(&0) {
            String::from_utf16_lossy(
                &bytes
                    .as_chunks::<2>()
                    .0
                    .iter()
                    .copied()
                    .map(u16::from_le_bytes)
                    .collect::<Vec<_>>(),
            )
        } else {
            String::from_utf8_lossy(bytes).into_owned()
        };
        let mut legacy = false;
        let mut bundled = packaged_runtime(exe);
        for key in ["LOCALAPPDATA", "ProgramFiles", "ProgramFiles(x86)"] {
            if let Some(root) = std::env::var_os(key) {
                let installer = PathBuf::from(root).join("Orbit").join("orbit.exe");
                bundled |= exe.as_os_str().eq_ignore_ascii_case(installer.as_os_str());
                legacy |= legacy_task(&task, &installer.to_string_lossy());
            }
        }
        if !bundled && !legacy {
            return Ok(exe.to_owned());
        }
        let stable = super::super::resolve_user_home()
            .ok_or_else(|| anyhow::anyhow!("missing user profile"))?
            .join(".local")
            .join("bin")
            .join("orbit.exe");
        anyhow::ensure!(
            !bundled || independent_runtime(exe, &stable),
            "installer overlaps independent user runtime"
        );
        if bundled || !stable.is_file() || stable.is_symlink() {
            orbit_client_core::desktop_ops::stage_runtime(exe, &stable)?;
        }
        if legacy {
            eprintln!("Migrating scheduled task {name} to {}", stable.display());
        }
        Ok(stable)
    }

    pub fn install(
        role: ServiceRole,
        exe: &Path,
        home: &Path,
        service: bool,
    ) -> anyhow::Result<String> {
        let home = canonical_windows_path(home)?;
        let marker = marker(&home, role);
        let current = registration(role, &home, &machine_path()?)?;
        let marked = fs::read_to_string(&marker).is_ok_and(|s| s == "scm");
        if marked && current != Registration::Match {
            super::super::verify_lock_released(&role.pid_file(&home))?;
            service_resources(role, &home, false)?;
            fs::remove_file(&marker)?;
        }
        let is_scm = role == ServiceRole::Relay || service || current == Registration::Match;
        if is_scm {
            eprintln!(
                "Windows LocalService is intended for headless or relay hosts. It does not inherit your interactive provider PATH or OAuth credentials."
            );
            anyhow::ensure!(
                current != Registration::Conflict,
                "conflicting SCM registration. Check owner, home, role and executable before retrying"
            );
            let exe = machine_runtime(exe)?;
            let sc = tool("sc.exe");
            let name = role.unit_name();
            let exists = current == Registration::Match;
            if exists {
                stop_scm(role, &home, &exe)?;
            }
            super::super::stop_pid_file_process(&role.pid_file(&home))?;
            if fs::read_to_string(&marker).is_ok_and(|v| v == "task") {
                let tname = task_name(&sid()?, &home);
                let sch = tool("schtasks.exe");
                run(headless_cmd(sch).args(["/Delete", "/F", "/TN", &tname]))?;
            }
            anyhow::ensure!(
                registration(role, &home, &exe)? == current,
                "SCM registration changed during installation"
            );
            run(headless_cmd(&sc).args(service_args(
                role,
                &exe.to_string_lossy(),
                &home.to_string_lossy(),
                exists,
            )))?;
            install_service_access(role, &home, &exe)?;
            secure_machine(&exe)?;
            require_registration(role, &home, &exe)?;
            run(headless_cmd(&sc).args(failure_args(role)))?;
            run(headless_cmd(&sc).args(["failureflag", name, "1"]))?;
            fs::write(marker, "scm")?;
            require_registration(role, &home, &exe)?;
            run(headless_cmd(&sc).args(["start", name]))?;
            Ok(format!("Windows SCM ({name})"))
        } else {
            let sid = sid()?;
            let name = task_name(&sid, &home);
            let sch = tool("schtasks.exe");
            let exe = migrate_legacy_install_dir_tasks(exe, &name)?;
            super::super::stop_pid_file_process(&role.pid_file(&home))?;
            let task = task_xml(&exe.to_string_lossy(), &home.to_string_lossy(), &sid);
            let bytes: Vec<u8> = std::iter::once(0xfeff)
                .chain(task.encode_utf16())
                .flat_map(u16::to_le_bytes)
                .collect();
            let template = home.join(format!("task-{}.xml", uuid::Uuid::new_v4()));
            fs::write(&template, bytes)?;
            let res = run(headless_cmd(&sch)
                .args(["/Create", "/F", "/TN", &name, "/XML"])
                .arg(&template));
            let _ = fs::remove_file(template);
            res?;
            fs::write(marker, "task")?;
            run(headless_cmd(sch).args(["/Run", "/TN", &name]))?;
            Ok(format!("Task Scheduler ({name})"))
        }
    }
    fn install_service_access(role: ServiceRole, home: &Path, exe: &Path) -> anyhow::Result<()> {
        let name = role.unit_name();
        run(headless_cmd(tool("sc.exe")).args(["sidtype", name, "unrestricted"]))?;
        run(headless_cmd(tool("reg.exe")).args([
            "add",
            &format!(r"HKLM\SYSTEM\CurrentControlSet\Services\{name}"),
            "/v",
            "OrbitOwnerSid",
            "/t",
            "REG_SZ",
            "/d",
            &sid()?,
            "/f",
        ]))?;
        run(headless_cmd(tool("reg.exe")).args([
            "add",
            &format!(r"HKLM\SYSTEM\CurrentControlSet\Services\{name}"),
            "/v",
            "OrbitHome",
            "/t",
            "REG_SZ",
            "/d",
            &home.to_string_lossy(),
            "/f",
        ]))?;
        require_registration(role, home, exe)?;
        service_resources(role, home, true)
    }

    fn service_resources(role: ServiceRole, home: &Path, grant: bool) -> anyhow::Result<()> {
        use orbit_client_core::windows_acl::{restrict_path, restrict_paths};
        let name = if grant {
            role.unit_name()
        } else {
            match role {
                ServiceRole::Daemon => "revoke-orbit-daemon",
                ServiceRole::Relay => "revoke-orbit-relay",
            }
        };
        if role == ServiceRole::Relay {
            // Strip any legacy inheritable relay grant while retaining an explicitly
            // registered daemon for this home.
            restrict_path(home, true, "registered-orbit-daemon")?;
            let config = home.join("relay.json");
            if config.try_exists()? {
                restrict_path(&config, false, name)?;
            }
            return Ok(());
        }
        restrict_path(home, true, name)?;
        if grant {
            let scratch = home.join("scratch");
            orbit_client_core::windows_acl::reject_links(&scratch)?;
            fs::create_dir_all(&scratch)?;
        }
        // Traverse breadth-first by depth level so every parent directory is hardened before
        // reading its children while batching each level into one isolated PowerShell invocation.
        let mut level_dirs = vec![home.to_path_buf()];
        while !level_dirs.is_empty() {
            let mut next_level_dirs = Vec::new();
            let mut batch: Vec<(PathBuf, bool)> = Vec::new();
            for dir in level_dirs {
                for entry in fs::read_dir(&dir)? {
                    let path = entry?.path();
                    let file = path
                        .file_name()
                        .and_then(|v| v.to_str())
                        .unwrap_or_default();
                    if dir == home
                        && !matches!(
                            file,
                            "shims"
                                | "scratch"
                                | "runtime"
                                | "logs"
                                | "browser-profiles"
                                | "account_slots"
                                | "host-keypair.json"
                                | "mcp-token"
                                | "pairing-secret"
                                | "accounts.json"
                                | "daemon.lock"
                                | "daemon.pid"
                                | "daemon.json"
                                | "config.json"
                        )
                        && !["", "-wal", "-shm", "-journal"].iter().any(|suffix| {
                            file.strip_suffix(suffix).is_some_and(|db| {
                                db.ends_with(".db")
                                    || db.ends_with(".sqlite")
                                    || db.ends_with(".sqlite3")
                            })
                        })
                    {
                        continue;
                    }
                    orbit_client_core::windows_acl::reject_links(&path)?;
                    let is_dir = path.symlink_metadata()?.is_dir();
                    if is_dir {
                        next_level_dirs.push(path.clone());
                    }
                    batch.push((path, is_dir));
                }
            }
            if !batch.is_empty() {
                let refs: Vec<(&Path, bool)> = batch
                    .iter()
                    .map(|(p, is_dir)| (p.as_path(), *is_dir))
                    .collect();
                restrict_paths(&refs, name)?;
            }
            level_dirs = next_level_dirs;
        }
        Ok(())
    }

    fn stop_scm(role: ServiceRole, home: &Path, exe: &Path) -> anyhow::Result<()> {
        require_registration(role, home, exe)?;
        use windows_service::{
            service::ServiceAccess,
            service_manager::{ServiceManager, ServiceManagerAccess},
        };
        let scm = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)?;
        let service = scm.open_service(
            role.unit_name(),
            ServiceAccess::STOP | ServiceAccess::QUERY_STATUS,
        )?;
        let status = service.query_status()?;
        let state = status.current_state;
        if state == ServiceState::Stopped {
            return Ok(());
        }
        if state != ServiceState::StopPending {
            service.stop()?;
        }
        for _ in 0..100 {
            if service.query_status()?.current_state == ServiceState::Stopped
                && status
                    .process_id
                    .is_none_or(|pid| pid == 0 || orbit_shim::windows_pid_confirmed_absent(pid))
            {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        anyhow::bail!("Windows service stop timed out")
    }
    fn remove_service(role: ServiceRole, home: &Path, exe: &Path) -> anyhow::Result<()> {
        stop_scm(role, home, exe)?;
        super::super::stop_pid_file_process(&role.pid_file(home))?;
        require_registration(role, home, exe)?;
        service_resources(role, home, false)?;
        require_registration(role, home, exe)?;
        run(headless_cmd(tool("sc.exe")).args(["delete", role.unit_name()]))
    }
    pub fn stop(role: ServiceRole, home: &Path) -> anyhow::Result<super::super::StopOutcome> {
        use super::super::StopOutcome;
        let home = canonical_windows_path(home)?;
        let file = marker(&home, role);
        match fs::read_to_string(&file) {
            Ok(v) if v == "scm" => {
                let exe = machine_path()?;
                if registration(role, &home, &exe)? != Registration::Match {
                    super::super::verify_lock_released(&role.pid_file(&home))?;
                    service_resources(role, &home, false)?;
                    fs::remove_file(file)?;
                    anyhow::bail!(
                        "stale SCM marker removed. Service identity does not match this home and was left untouched"
                    );
                }
                remove_service(role, &home, &exe)?;
            }
            Ok(v) if v == "task" => {
                let task = task_name(&sid()?, &home);
                let sch = tool("schtasks.exe");
                super::super::stop_pid_file_process(&role.pid_file(&home))?;
                run(headless_cmd(sch).args(["/Delete", "/F", "/TN", &task]))?;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                return super::super::stop_pid_file_process(&role.pid_file(&home));
            }
            _ => anyhow::bail!("unrecognized Windows supervisor"),
        }
        fs::remove_file(file)?;
        Ok(StopOutcome::Stopped)
    }
    pub fn dispatch(role: ServiceRole, home: PathBuf) -> anyhow::Result<()> {
        START
            .set((role, home))
            .map_err(|_| anyhow::anyhow!("SCM already initialized"))?;
        service_dispatcher::start(role.unit_name(), service_entry)?;
        Ok(())
    }
    fn service_main(_: Vec<OsString>) {
        let _ = worker();
    }
    fn report_status(
        handler: ServiceStatusHandle,
        state: ServiceState,
        code: u32,
        wait_hint: Duration,
    ) -> windows_service::Result<()> {
        handler.set_service_status(ServiceStatus {
            service_type: ServiceType::OWN_PROCESS,
            current_state: state,
            controls_accepted: if state == ServiceState::Running {
                ServiceControlAccept::STOP | ServiceControlAccept::SHUTDOWN
            } else {
                ServiceControlAccept::empty()
            },
            exit_code: ServiceExitCode::Win32(code),
            checkpoint: 0,
            wait_hint,
            process_id: None,
        })
    }
    fn worker() -> anyhow::Result<()> {
        let (role, home) = START
            .get()
            .ok_or_else(|| anyhow::anyhow!("missing SCM context"))?;
        let (tx, rx) = tokio::sync::oneshot::channel();
        let mut tx = Some(tx);
        let handler = service_control_handler::register(role.unit_name(), move |c| match c {
            ServiceControl::Stop | ServiceControl::Shutdown => {
                if let Some(tx) = tx.take() {
                    let _ = tx.send(());
                }
                ServiceControlHandlerResult::NoError
            }
            ServiceControl::Interrogate => ServiceControlHandlerResult::NoError,
            _ => ServiceControlHandlerResult::NotImplemented,
        })?;
        let rt = tokio::runtime::Builder::new_multi_thread()
            .thread_stack_size(8 * 1024 * 1024)
            .enable_all()
            .build()?;
        report_status(handler, ServiceState::Running, 0, Duration::ZERO)?;
        let result = rt.block_on(async {
            let log_target = match role {
                ServiceRole::Daemon => crate::cli::CliLogTarget::DaemonRotating,
                ServiceRole::Relay => crate::cli::CliLogTarget::RelayRotating,
            };
            let exporter = crate::setup_logging(home, log_target)?;
            match role {
                ServiceRole::Daemon => {
                    let persisted = orbit_daemon::DaemonPersistedConfig::load(home);
                    let config = orbit_daemon::DaemonConfig {
                        home_dir: home.clone(),
                        listen_addr: persisted
                            .listen_addr
                            .unwrap_or_else(super::super::default_daemon_listen),
                        explicit_listen: false,
                        relay_url: persisted.relay_url,
                    };
                    orbit_daemon::run_daemon_until_with_maintenance(
                        config,
                        exporter,
                        None,
                        async move {
                            let _ = rx.await;
                            let _ = report_status(
                                handler,
                                ServiceState::StopPending,
                                0,
                                Duration::from_secs(15),
                            );
                        },
                        crate::cli::relay_recovery::maintain,
                    )
                    .await
                }
                ServiceRole::Relay => {
                    let persisted = orbit_relay::RelayPersistedConfig::load(home);
                    let config = orbit_relay::RelayConfig {
                        listen_addr: persisted.listen_addr,
                        allowed_pubkeys: std::sync::Arc::new(
                            persisted.allowed_pubkeys.into_iter().collect(),
                        ),
                        fleet_token: persisted.fleet_token,
                    };
                    tokio::select! {
                        result = orbit_relay::run_relay(config) => result,
                        _ = rx => {
                            let _ = report_status(
                                handler,
                                ServiceState::StopPending,
                                0,
                                Duration::from_secs(15),
                            );
                            Ok(())
                        }
                    }
                }
            }
        });
        report_status(
            handler,
            ServiceState::Stopped,
            u32::from(result.is_err()),
            Duration::ZERO,
        )?;
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lifecycle_json_and_elevation_error() -> anyhow::Result<()> {
        let raw = br#"{"has_supervisor":true,"has_live_daemon":false,"is_dev":false,"scm_matches_install_dir":true,"install_dir_refs_remaining":true,"install_dir_ref_count":1,"install_dir_refs":["service custom (principal=Bob, home=other)"],"requires_elevation_for_install_dir":true,"task_names":["OrbitDaemon"]}"#;
        let mut status = parse_status(raw)?;
        let error = verify_uninstall_status(raw).expect_err("foreign registration");
        assert!(
            error
                .to_string()
                .contains("service custom (principal=Bob, home=other)")
        );
        status["install_dir_refs_remaining"] = false.into();
        assert!(verify_uninstall_status(&serde_json::to_vec(&status)?).is_err());
        status["install_dir_refs"] = serde_json::json!([]);
        status["install_dir_ref_count"] = 0.into();
        status["scm_matches_install_dir"] = false.into();
        verify_uninstall_status(&serde_json::to_vec(&status)?)?;
        assert_eq!(status["task_names"][0], "OrbitDaemon");
        assert!(parse_status(br#"{"has_supervisor":"false"}"#).is_err());
        let error = anyhow::Error::new(ElevationRequiredError).context("migration");
        assert!(error.is::<ElevationRequiredError>());
        assert!(!anyhow::anyhow!("access denied").is::<ElevationRequiredError>());
        Ok(())
    }

    #[test]
    fn shared_daemon_execution_grammar() {
        for case in include_str!("../../../../scripts/windows-daemon-roles.txt").lines() {
            let (expected, command) = case.split_once(' ').expect("role fixture");
            let args: Vec<_> = command
                .split_ascii_whitespace()
                .map(std::ffi::OsString::from)
                .collect();
            assert_eq!(daemon_execution(&args), expected == "yes", "{command}");
        }
    }

    #[test]
    fn legacy_task_matches_normalized_wrapped_and_direct_paths() {
        let installer = r"D:\Orbit App\orbit.exe";
        for wrapped in [
            r"D:\Orbit App\orbit.exe",
            r"D:\Orbit App\.\orbit.exe",
            r"\\?\D:\Orbit App\orbit.exe",
            r"\\?\D:\Orbit App\sub\..\orbit.exe",
            "D:/Orbit App/./orbit.exe",
        ] {
            let xml = task_xml(wrapped, r"D:\User Home", "S-1-5-21-1");
            assert!(
                legacy_task(&xml, installer),
                "should match wrapped {wrapped}"
            );
        }
        let direct_xml = r#"<Task><Actions><Exec><Command>\\?\D:/Orbit App/./orbit.exe</Command><Arguments>daemon</Arguments></Exec></Actions></Task>"#;
        assert!(legacy_task(direct_xml, installer));
        for non_match in [
            r"D:\Orbit App\orbit.exe.old",
            r"D:\Other\orbit.exe",
            r"D:\Orbit App\orbit.exe.nsisbackup.1",
        ] {
            let xml = task_xml(non_match, r"D:\User Home", "S-1-5-21-1");
            assert!(!legacy_task(&xml, installer), "must reject {non_match}");
        }
    }

    #[test]
    fn recycled_pid_or_wrong_command_fails_closed() -> std::io::Result<()> {
        let home = tempfile::tempdir()?;
        let other = tempfile::tempdir()?;
        let args = [
            "orbit.exe".into(),
            "--home".into(),
            home.path().as_os_str().to_owned(),
            "daemon".into(),
        ];
        let expected = &["orbit", "daemon"];
        assert!(matches_identity(
            "ORBIT.EXE",
            &args,
            &[],
            123,
            Some(123),
            expected,
            home.path()
        ));
        let implicit = ["orbit.exe".into(), "daemon".into()];
        let default = home.path().join(".orbit");
        std::fs::create_dir(&default)?;
        let profile = [format!("USERPROFILE={}", home.path().display()).into()];
        assert!(matches_command(
            "orbit.exe",
            &implicit,
            &profile,
            expected,
            &default
        ));
        assert!(!matches_command(
            "orbit.exe",
            &implicit,
            &[],
            expected,
            &default
        ));
        assert!(!matches_command(
            "orbit.exe",
            &implicit,
            &profile,
            expected,
            other.path()
        ));
        let environment = [format!("orbit_home={}", home.path().display()).into()];
        assert!(matches_identity(
            "orbit.exe",
            &implicit,
            &environment,
            123,
            Some(123),
            expected,
            home.path()
        ));
        assert!(!matches_identity(
            "orbit.exe",
            &implicit,
            &environment,
            123,
            Some(123),
            expected,
            other.path()
        ));
        for recorded in [None, Some(0), Some(122)] {
            assert!(!matches_identity(
                "orbit.exe",
                &args,
                &[],
                123,
                recorded,
                expected,
                home.path()
            ));
        }
        assert!(!matches_identity(
            "orbit.exe",
            &args,
            &[],
            123,
            Some(123),
            expected,
            other.path()
        ));
        assert!(!matches_identity(
            "orbit.exe",
            &args,
            &[],
            0,
            Some(0),
            expected,
            home.path()
        ));
        assert!(!matches_identity(
            "other.exe",
            &args,
            &[],
            123,
            Some(123),
            expected,
            home.path()
        ));
        for action in [
            "up",
            "down",
            "restart",
            "status",
            "windows-lifecycle",
            "stop",
            "--help",
        ] {
            let mut wrong = args.to_vec();
            wrong.extend(["--listen".into(), "127.0.0.1:6868".into(), action.into()]);
            assert!(!matches_command(
                "orbit.exe",
                &wrong,
                &[],
                expected,
                home.path()
            ));
            assert!(!matches_identity(
                "orbit.exe",
                &wrong,
                &[],
                123,
                Some(123),
                expected,
                home.path()
            ));
        }
        let mut service = args.to_vec();
        service.insert(3, "service-run".into());
        assert!(matches_command(
            "orbit.exe",
            &service,
            &[],
            expected,
            home.path()
        ));
        let mut management = args.to_vec();
        management.extend(["--json".into(), "status".into()]);
        assert!(!matches_command(
            "orbit.exe",
            &management,
            &[],
            expected,
            home.path()
        ));
        service.push("up".into());
        assert!(!matches_command(
            "orbit.exe",
            &service,
            &[],
            expected,
            home.path()
        ));
        for command in ["run", "shim"] {
            let mut wrong = args.to_vec();
            wrong.insert(3, command.into());
            assert!(!matches_identity(
                "orbit.exe",
                &wrong,
                &[],
                123,
                Some(123),
                expected,
                home.path()
            ));
        }
        // A running daemon whose `orbit.exe` was renamed aside during an NSIS / updater /
        // install.ps1 / stage_runtime upgrade must still verify for safe shutdown and discovery.
        for retired in [
            "orbit.exe.nsisbackup.7184.210406",
            "orbit.exe.nsisbackup.7184.-987654.bak",
            "orbit.exe.txbackup.0123456789abcdef01234567",
            "orbit.exe.old",
            "orbit.exe.old.6048",
            "orbit.exe.old.6048.deadbeef",
        ] {
            assert!(
                matches_command(retired, &args, &[], expected, home.path()),
                "expected renamed daemon exe verified: {retired}"
            );
            assert!(
                matches_identity(retired, &args, &[], 123, Some(123), expected, home.path()),
                "expected renamed daemon identity verified: {retired}"
            );
        }
        for spoofed in ["orbit.exe.evil.exe", "other.exe", "orbit.exe.nsisbackup.1"] {
            assert!(
                !matches_command(spoofed, &args, &[], expected, home.path()),
                "expected spoofed exe rejected: {spoofed}"
            );
        }
        Ok(())
    }

    #[test]
    fn shutdown_is_authenticated_and_loopback_only() -> anyhow::Result<()> {
        use std::io::{BufRead, Read, Write};
        let home = tempfile::tempdir()?;
        assert!(shutdown_exchange(home.path(), |_, _| Ok(())).is_err());
        let key = orbit_crypto::HostIdentityKeypair::generate()?;
        std::fs::write(
            home.path().join("host-keypair.json"),
            serde_json::to_vec(&key)?,
        )?;
        std::fs::write(home.path().join("pairing-secret"), "test-secret\n")?;
        std::fs::write(home.path().join("mcp-token"), "test-token\n")?;
        for (valid, owned, read_only, status, token) in [
            (false, true, false, 204, true),
            (true, false, false, 204, true),
            (true, true, true, 204, true),
            (true, true, false, 204, true),
            (true, true, false, 401, true),
            (true, true, false, 403, true),
            (true, true, false, 404, true),
            (true, true, false, 500, true),
            (true, true, false, 0, true),
            (true, true, false, 200, false),
        ] {
            if !token {
                std::fs::remove_file(home.path().join("mcp-token"))?;
            }
            let listener = std::net::TcpListener::bind(("127.0.0.1", 0))?;
            std::fs::write(
                home.path().join(orbit_daemon::DAEMON_ADDR_FILENAME),
                format!("0.0.0.0:{}", listener.local_addr()?.port()),
            )?;
            let id = if valid {
                key.host_id()?
            } else {
                "wrong".into()
            };
            let server = std::thread::spawn(move || -> std::io::Result<()> {
                let (stream, _) = listener.accept()?;
                let mut io = std::io::BufReader::new(stream);
                let get = io
                    .by_ref()
                    .lines()
                    .map_while(Result::ok)
                    .take_while(|l| !l.is_empty())
                    .collect::<Vec<_>>()
                    .join("\n");
                assert!(get.starts_with("GET /healthz HTTP/1.1"));
                assert!(!get.contains("test-"));
                let body = serde_json::json!({"host_id":id}).to_string();
                write!(
                    io.get_mut(),
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                    body.len()
                )?;
                let post = io
                    .by_ref()
                    .lines()
                    .map_while(Result::ok)
                    .take_while(|l| !l.is_empty())
                    .collect::<Vec<_>>()
                    .join("\n");
                if !valid || !owned || read_only {
                    assert!(post.is_empty());
                    return Ok(());
                }
                assert!(post.starts_with("POST /internal/shutdown HTTP/1.1"));
                assert_eq!(post.contains("Authorization: Bearer test-token"), token);
                assert_eq!(post.contains("X-Orbit-Pairing-Secret: test-secret"), !token);
                if status == 0 {
                    return Ok(());
                }
                if status == 404 {
                    return write!(
                        io.get_mut(),
                        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n"
                    );
                }
                write!(io.get_mut(), "HTTP/1.1 {status} Result\r\n\r\n")
            });
            let verify = |_: &std::path::Path, _: &std::net::TcpStream| {
                if owned {
                    Ok(())
                } else {
                    Err(std::io::ErrorKind::PermissionDenied.into())
                }
            };
            let result = if read_only {
                verified_connection(home.path(), verify).map(|_| ShutdownOutcome::Accepted)
            } else {
                shutdown_exchange(home.path(), verify)
            };
            server.join().expect("server")?;
            match (valid && owned, status) {
                (true, 404) => assert_eq!(result?, ShutdownOutcome::UnsupportedLegacyRoute),
                (true, 200 | 204) => assert_eq!(result?, ShutdownOutcome::Accepted),
                _ => assert!(result.is_err()),
            }
        }
        Ok(())
    }

    #[test]
    fn migration_matches_the_installer_action_only() {
        let installer = r"C:\Users\A & B\AppData\Local\Orbit\orbit.exe";
        assert!(supervisor_task("OrbitDaemon", "S-1"));
        assert!(supervisor_task("Orbit-Daemon-S-1-1234567890abcdef", "S-1"));
        assert!(!supervisor_task("Orbit-Daemon-S-2-1234567890abcdef", "S-1"));
        assert!(legacy_task(&task_xml(installer, "home", "sid"), installer));
        assert!(legacy_task(
            &format!("<Exec><Command>{}</Command></Exec>", xml(installer)),
            installer
        ));
        assert!(!legacy_task(
            &task_xml("other.exe", installer, "sid"),
            installer
        ));
        assert!(!legacy_task(
            &task_xml(r"C:\users\A & B\.local\bin\orbit.exe", "home", "sid"),
            installer
        ));
    }

    #[test]
    fn interactive_task_quotes_paths_and_escapes_xml() {
        let t = task_xml(
            r"C:\Orbit & Co\orbit.exe",
            r"C:\O'Brien\home folder",
            "S-1-5-42",
        );
        assert!(t.contains(r"<Command>%SystemRoot%\System32\conhost.exe</Command>"));
        assert!(t.contains(r"<Hidden>true</Hidden>"));
        assert!(t.contains(
            r"--headless &quot;C:\Orbit &amp; Co\orbit.exe&quot; --home &quot;C:\O&apos;Brien\home folder&quot; daemon"
        ));
        assert!(t.contains("InteractiveToken"));
        assert!(t.contains("LeastPrivilege"));
    }
    #[test]
    fn scm_arguments_and_recovery() {
        let args = service_args(
            ServiceRole::Relay,
            r"C:\Program Files\orbit.exe",
            r"C:\orbit",
            false,
        );
        assert_eq!(
            args[3],
            r#""C:\Program Files\orbit.exe" --home "C:\orbit" service-run relay"#
        );
        assert_eq!(
            failure_args(ServiceRole::Relay)[5],
            "restart/5000/restart/15000/restart/60000"
        );
    }
}
