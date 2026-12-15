//! Windows SCM and interactive-token Task Scheduler supervisors.
use super::ServiceRole;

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

fn matches_identity(
    exe: &str,
    args: &[std::ffi::OsString],
    start: u64,
    recorded: Option<u64>,
    expected: &[&str],
) -> bool {
    let Some((name, roles)) = expected.split_first() else {
        return false;
    };
    // Match the actual subcommand, not a string passed to "orbit run" or "orbit shim".
    let mut argv = args.iter().skip(1);
    let mut command = argv.next();
    while let Some(flag) = command.and_then(|a| a.to_str()) {
        match flag {
            "--home" | "--server" => {
                argv.next();
            }
            "--json" | "--via-relay" | "service-run" => {}
            _ if flag.starts_with("--home=") || flag.starts_with("--server=") => {}
            _ => break,
        }
        command = argv.next();
    }
    start != 0
        && recorded.is_none_or(|t| t == start)
        && exe.eq_ignore_ascii_case(&format!("{name}.exe"))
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

fn legacy_task(xml_text: &str, installer: &str) -> bool {
    let text = xml_text.to_ascii_lowercase();
    let exe = xml(installer).to_ascii_lowercase();
    text.contains(&format!("&quot;{exe}&quot;"))
        || text.contains(&format!("\"{exe}\""))
        || text.contains(&format!("<command>{exe}</command>"))
}

fn request_shutdown(home: &std::path::Path) -> std::io::Result<()> {
    use std::{fs, io::Write, time::Duration};
    let port = orbit_daemon::read_live_daemon_port(home);
    let mut headers = String::new();
    for (file, prefix) in [
        ("pairing-secret", "X-Orbit-Pairing-Secret: "),
        ("mcp-token", "Authorization: Bearer "),
    ] {
        if let Ok(raw) = fs::read_to_string(home.join(file)) {
            let value = raw.trim();
            if !value.is_empty() && value.bytes().all(|b| b.is_ascii_graphic()) {
                headers.push_str(&format!("{prefix}{value}\r\n"));
            }
        }
    }
    if headers.is_empty() {
        return Err(std::io::ErrorKind::PermissionDenied.into());
    }
    // Direct loopback only. Never follow a redirect or pass secrets through an HTTP proxy.
    let timeout = Duration::from_millis(400);
    let mut stream = std::net::TcpStream::connect_timeout(&([127, 0, 0, 1], port).into(), timeout)?;
    stream.set_write_timeout(Some(timeout))?;
    write!(
        stream,
        "POST /internal/shutdown HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n{headers}Connection: close\r\nContent-Length: 0\r\n\r\n"
    )?;
    stream.set_read_timeout(Some(timeout))?;
    let _ = std::io::Read::read(&mut stream, &mut [0; 128]);
    Ok(())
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

    fn tool(name: &str) -> PathBuf {
        PathBuf::from(
            std::env::var_os("SystemRoot").unwrap_or_else(|| OsString::from(r"C:\Windows")),
        )
        .join("System32")
        .join(name)
    }
    fn headless_cmd<S: AsRef<std::ffi::OsStr>>(program: S) -> Command {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(program);
        cmd.creation_flags(0x0800_0000);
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
        format!("Orbit-Daemon-{sid}-{short}")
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

    pub fn verified_start(pid: u32, recorded: Option<u64>, expected: &[&str]) -> Option<u64> {
        if pid <= 1 || pid == std::process::id() {
            return None;
        }
        let system = snapshot(pid)?;
        let process = system.process(sysinfo::Pid::from_u32(pid))?;
        let start = process.start_time();
        matches_identity(
            process.exe()?.file_name()?.to_str()?,
            process.cmd(),
            start,
            recorded,
            expected,
        )
        .then_some(start)
    }

    pub fn stop_verified(file: &Path, pid: u32, recorded: Option<u64>, expected: &[&str]) -> bool {
        let Some(start) = verified_start(pid, recorded, expected) else {
            return false;
        };
        if expected == ["orbit", "daemon"]
            && let Some(home) = file.parent()
        {
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            let _ = request_shutdown(home);
            while std::time::Instant::now() < deadline {
                let released = match fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .open(home.join("daemon.lock"))
                {
                    Ok(lock) => lock.try_lock().is_ok(),
                    Err(e) => e.kind() == std::io::ErrorKind::NotFound,
                };
                if released && process_start(pid) != Some(start) {
                    return true;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        // Pin the process handle and recheck creation time before terminating. Never end
        // the scheduler job or a process tree, which could include live shims.
        let Some(system) = snapshot(pid) else {
            return false;
        };
        let Some(process) = system.process(sysinfo::Pid::from_u32(pid)) else {
            return true;
        };
        let Some(exe) = process
            .exe()
            .and_then(Path::file_name)
            .and_then(|p| p.to_str())
        else {
            return false;
        };
        if !matches_identity(
            exe,
            process.cmd(),
            process.start_time(),
            Some(start),
            expected,
        ) {
            return false;
        }
        run(headless_cmd(tool("taskkill.exe")).args(["/PID", &pid.to_string(), "/F"])).is_ok()
    }

    fn machine_runtime(source: &Path) -> anyhow::Result<PathBuf> {
        let root = PathBuf::from(
            std::env::var_os("ProgramData")
                .ok_or_else(|| anyhow::anyhow!("missing ProgramData"))?,
        )
        .join("Orbit");
        let bin = root.join("bin");
        for dir in [&root, &bin] {
            fs::create_dir_all(dir)?;
            use std::os::windows::fs::MetadataExt;
            anyhow::ensure!(
                dir.symlink_metadata()?.file_attributes() & 0x400 == 0,
                "refusing runtime reparse point"
            );
            run(headless_cmd(tool("icacls.exe")).arg(dir).args([
                "/inheritance:r",
                "/grant:r",
                "*S-1-5-18:(OI)(CI)F",
                "*S-1-5-32-544:(OI)(CI)F",
                "*S-1-5-19:(OI)(CI)RX",
            ]))?;
        }
        let target = bin.join("orbit.exe");
        orbit_client_core::desktop_ops::stage_runtime(source, &target)?;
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
        let mut bundled = false;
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
            .join(".local/bin/orbit.exe");
        if !stable.is_file() || stable.is_symlink() {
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
        let is_scm = role == ServiceRole::Relay
            || service
            || fs::read_to_string(&marker).is_ok_and(|s| s == "scm");
        if is_scm {
            eprintln!(
                "Windows LocalService is intended for headless or relay hosts. It does not inherit your interactive provider PATH or OAuth credentials."
            );
            let exe = machine_runtime(exe)?;
            let sc = tool("sc.exe");
            let name = role.unit_name();
            let exists = headless_cmd(&sc)
                .args(["query", name])
                .output()?
                .status
                .success();
            if exists {
                stop_scm(role)?;
            }
            super::super::stop_pid_file_process(&role.pid_file(&home));
            if fs::read_to_string(&marker).is_ok_and(|v| v == "task") {
                let tname = task_name(&sid()?, &home);
                let sch = tool("schtasks.exe");
                run(headless_cmd(sch).args(["/Delete", "/F", "/TN", &tname]))?;
            }
            run(headless_cmd(&sc).args(service_args(
                role,
                &exe.to_string_lossy(),
                &home.to_string_lossy(),
                exists,
            )))?;
            run(headless_cmd(&sc).args(["sidtype", name, "unrestricted"]))?;
            run(headless_cmd(tool("icacls.exe"))
                .arg(&home)
                .args([
                    "/inheritance:r",
                    "/grant:r",
                    "*S-1-5-18:(OI)(CI)F",
                    "*S-1-5-32-544:(OI)(CI)F",
                ])
                .arg(format!("*{}:(OI)(CI)F", sid()?))
                .arg(format!(r"NT SERVICE\{name}:(OI)(CI)M")))?;
            if role == ServiceRole::Daemon {
                orbit_client_core::windows_acl::secure_identity(&home, true)?;
            }
            run(headless_cmd(&sc).args(failure_args(role)))?;
            run(headless_cmd(&sc).args(["failureflag", name, "1"]))?;
            fs::write(marker, "scm")?;
            run(headless_cmd(&sc).args(["start", name]))?;
            Ok(format!("Windows SCM ({name})"))
        } else {
            let sid = sid()?;
            let name = task_name(&sid, &home);
            let sch = tool("schtasks.exe");
            let exe = migrate_legacy_install_dir_tasks(exe, &name)?;
            super::super::stop_pid_file_process(&role.pid_file(&home));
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
    fn stop_scm(role: ServiceRole) -> anyhow::Result<()> {
        use windows_service::{
            service::ServiceAccess,
            service_manager::{ServiceManager, ServiceManagerAccess},
        };
        let scm = ServiceManager::local_computer(None::<&str>, ServiceManagerAccess::CONNECT)?;
        let service = scm.open_service(
            role.unit_name(),
            ServiceAccess::STOP | ServiceAccess::QUERY_STATUS,
        )?;
        let state = service.query_status()?.current_state;
        if state == ServiceState::Stopped {
            return Ok(());
        }
        if state != ServiceState::StopPending {
            service.stop()?;
        }
        for _ in 0..100 {
            if service.query_status()?.current_state == ServiceState::Stopped {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(200));
        }
        anyhow::bail!("Windows service stop timed out")
    }
    pub fn stop(role: ServiceRole, home: &Path) -> anyhow::Result<()> {
        let home = canonical_windows_path(home)?;
        let file = marker(&home, role);
        match fs::read_to_string(&file) {
            Ok(v) if v == "scm" => {
                stop_scm(role)?;
                run(headless_cmd(tool("sc.exe")).args(["delete", role.unit_name()]))?;
            }
            Ok(v) if v == "task" => {
                let task = task_name(&sid()?, &home);
                let sch = tool("schtasks.exe");
                super::super::stop_pid_file_process(&role.pid_file(&home));
                run(headless_cmd(sch).args(["/Delete", "/F", "/TN", &task]))?;
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                super::super::stop_pid_file_process(&role.pid_file(&home));
                return Ok(());
            }
            _ => anyhow::bail!("unrecognized Windows supervisor"),
        }
        fs::remove_file(file)?;
        Ok(())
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
            let exporter = crate::setup_logging(home, *role == ServiceRole::Daemon)?;
            match role {
                ServiceRole::Daemon => {
                    let persisted = orbit_daemon::DaemonPersistedConfig::load(home);
                    let config = orbit_daemon::DaemonConfig {
                        home_dir: home.clone(),
                        listen_addr: persisted
                            .listen_addr
                            .unwrap_or_else(super::super::default_daemon_listen),
                        relay_url: persisted.relay_url,
                    };
                    orbit_daemon::run_daemon_until(config, exporter, async move {
                        if let Err(err) =
                            super::super::write_pid(&home.join("daemon.pid"), std::process::id())
                        {
                            tracing::warn!(%err,"failed to stamp service PID");
                        }
                        let _ = rx.await;
                        let _ = report_status(
                            handler,
                            ServiceState::StopPending,
                            0,
                            Duration::from_secs(15),
                        );
                    })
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
    fn recycled_pid_or_wrong_command_fails_closed() {
        let args = ["orbit.exe".into(), "daemon".into()];
        let expected = &["orbit", "daemon"];
        assert!(matches_identity("ORBIT.EXE", &args, 123, None, expected));
        assert!(matches_identity(
            "orbit.exe",
            &args,
            123,
            Some(123),
            expected
        ));
        assert!(!matches_identity(
            "orbit.exe",
            &args,
            123,
            Some(122),
            expected
        ));
        assert!(!matches_identity("orbit.exe", &args, 0, None, expected));
        assert!(!matches_identity("other.exe", &args, 123, None, expected));
        assert!(!matches_identity(
            "orbit.exe",
            &["orbit.exe".into(), "run".into(), "daemon".into()],
            123,
            None,
            expected
        ));
        assert!(matches_identity(
            "orbit.exe",
            &[
                "orbit.exe".into(),
                "--home".into(),
                "My Home".into(),
                "daemon".into()
            ],
            123,
            None,
            expected
        ));
        assert!(!matches_identity(
            "orbit.exe",
            &["orbit.exe".into(), "shim".into()],
            123,
            None,
            expected
        ));
    }

    #[test]
    fn shutdown_is_authenticated_and_loopback_only() -> std::io::Result<()> {
        use std::io::{BufRead, Write};
        let home = tempfile::tempdir()?;
        assert!(request_shutdown(home.path()).is_err());
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0))?;
        std::fs::write(
            home.path().join(orbit_daemon::DAEMON_ADDR_FILENAME),
            format!("0.0.0.0:{}", listener.local_addr()?.port()),
        )?;
        std::fs::write(home.path().join("pairing-secret"), "test-secret\n")?;
        std::fs::write(home.path().join("mcp-token"), "test-token\n")?;
        let server = std::thread::spawn(move || -> std::io::Result<Vec<String>> {
            let (mut stream, _) = listener.accept()?;
            let mut lines = Vec::new();
            for line in std::io::BufReader::new(&stream).lines() {
                let line = line?;
                if line.is_empty() {
                    break;
                }
                lines.push(line);
            }
            stream.write_all(b"HTTP/1.1 204 No Content\r\n\r\n")?;
            Ok(lines)
        });
        request_shutdown(home.path())?;
        let lines = server.join().expect("server")?;
        assert!(lines.contains(&"POST /internal/shutdown HTTP/1.1".into()));
        assert!(lines.contains(&"X-Orbit-Pairing-Secret: test-secret".into()));
        assert!(lines.contains(&"Authorization: Bearer test-token".into()));
        Ok(())
    }

    #[test]
    fn migration_matches_the_installer_action_only() {
        let installer = r"C:\Users\A & B\AppData\Local\Orbit\orbit.exe";
        assert!(legacy_task(&task_xml(installer, "home", "sid"), installer));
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
