//! Shared child process setup, pipe handling and teardown for warm side workers.

use std::collections::HashMap;
use std::path::Path;
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

use orbit_protocol::SideQuestionUsage;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, Command};

use super::SideTurnOutcome;
use crate::driver::configure_isolated_process_group;

const MAX_STDERR_BYTES: usize = 24 * 1024;

fn strip_orbit_secret_env(cmd: &mut Command) {
    for key in [
        "ORBIT_MCP_TOKEN",
        "ORBIT_PAIRING_SECRET",
        "ORBIT_RELAY_TOKEN",
        "ORBIT_HOOK_ORIGIN_TOKEN",
    ] {
        cmd.env_remove(key);
    }
}

pub(super) fn spawn_bounded_stderr_drain(
    stderr: Option<tokio::process::ChildStderr>,
) -> tokio::task::JoinHandle<String> {
    tokio::spawn(async move {
        let Some(mut pipe) = stderr else {
            return String::new();
        };
        let mut captured = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            match pipe.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let rem = MAX_STDERR_BYTES.saturating_sub(captured.len());
                    if rem > 0 {
                        captured.extend_from_slice(&buf[..n.min(rem)]);
                    }
                }
            }
        }
        String::from_utf8_lossy(&captured).trim().to_string()
    })
}

pub(super) async fn write_ndjson_line(stdin: &mut ChildStdin, payload: &str) -> Result<(), String> {
    stdin
        .write_all(payload.as_bytes())
        .await
        .map_err(|e| format!("Failed writing side session stdin: {e}"))?;
    stdin
        .write_all(b"\n")
        .await
        .map_err(|e| format!("Failed writing side session newline: {e}"))?;
    stdin
        .flush()
        .await
        .map_err(|e| format!("Failed flushing side session stdin: {e}"))
}

pub(super) enum SideStdoutLineAction {
    Json(Value),
    Skip,
    Finish(Result<SideTurnOutcome, String>),
}

pub(super) fn parse_side_stdout_next(
    next: std::io::Result<Option<String>>,
    cancelled: bool,
    accumulated: &str,
    usage: Option<SideQuestionUsage>,
    worker_label: &str,
) -> SideStdoutLineAction {
    let line = match next {
        Ok(Some(l)) => l,
        Ok(None) => {
            return SideStdoutLineAction::Finish(if cancelled {
                Ok(SideTurnOutcome {
                    full_text: accumulated.to_string(),
                    cancelled: true,
                    usage,
                })
            } else {
                Err(format!("{worker_label} side worker exited unexpectedly"))
            });
        }
        Err(e) => {
            return SideStdoutLineAction::Finish(Err(format!(
                "{worker_label} side worker stdout error: {e}"
            )));
        }
    };
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return SideStdoutLineAction::Skip;
    }
    match serde_json::from_str::<Value>(trimmed) {
        Ok(v) => SideStdoutLineAction::Json(v),
        Err(_) => SideStdoutLineAction::Skip,
    }
}

pub(super) struct SpawnedSideChild {
    pub(super) child: Child,
    pub(super) stdin: ChildStdin,
    pub(super) stdout_lines: tokio::io::Lines<BufReader<tokio::process::ChildStdout>>,
    pub(super) stderr_task: tokio::task::JoinHandle<String>,
    pub(super) pgid: Option<u32>,
}

impl SpawnedSideChild {
    pub(super) fn spawn(mut cmd: Command, label: &str) -> Result<Self, String> {
        let mut child = cmd
            .spawn()
            .map_err(|e| format!("Failed to spawn warm {label} side worker: {e}"))?;
        let pgid = child.id();
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| format!("{label} side worker stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| format!("{label} side worker stdout unavailable"))?;
        let stderr_task = spawn_bounded_stderr_drain(child.stderr.take());
        Ok(Self {
            child,
            stdin,
            stdout_lines: BufReader::new(stdout).lines(),
            stderr_task,
            pgid,
        })
    }

    pub(super) async fn teardown(
        mut self,
        alive_bg: &AtomicBool,
        live_pgid_bg: &AtomicU32,
        sandbox_guard: Option<orbit_shim::sandbox::SideSandboxGuard>,
    ) {
        alive_bg.store(false, Ordering::Release);
        let _ = orbit_shim::process::terminate_child_process_group(&mut self.child, None).await;
        live_pgid_bg.store(0, Ordering::Release);
        self.stderr_task.abort();
        drop(sandbox_guard);
    }
}

pub(super) fn configure_side_command_stdio(cmd: &mut Command, cwd: &Path) {
    cmd.current_dir(cwd)
        .env("NO_COLOR", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    configure_isolated_process_group(cmd);
    crate::shell_snapshot::apply_cached_shell_env(cmd);
    strip_orbit_secret_env(cmd);
}

/// Prepare a warm side worker `Command`, optionally wrapped in Orbit's OS-level `/btw` sandbox.
///
/// Always strips `ORBIT_MCP_TOKEN` and other Orbit secrets (scoped `/btw` tokens travel strictly
/// inside the `0600` per-worker MCP config file) and calls `plan.apply_env` AFTER
/// `apply_cached_shell_env` so scrubbed keys can never be re-injected.
pub(super) fn build_wrapped_side_command(
    executable: &Path,
    args: &[String],
    cwd: &Path,
    extra_env: &HashMap<String, String>,
    side_sandbox: Option<&orbit_shim::sandbox::SideSandboxSpec>,
    forced_tier: Option<orbit_shim::sandbox::SideSandboxTier>,
) -> Result<(Command, Option<orbit_shim::sandbox::SideSandboxGuard>), String> {
    build_wrapped_side_command_for_os(
        executable,
        args,
        cwd,
        extra_env,
        side_sandbox,
        forced_tier,
        cfg!(windows),
    )
}

fn build_wrapped_side_command_for_os(
    executable: &Path,
    args: &[String],
    cwd: &Path,
    extra_env: &HashMap<String, String>,
    side_sandbox: Option<&orbit_shim::sandbox::SideSandboxSpec>,
    forced_tier: Option<orbit_shim::sandbox::SideSandboxTier>,
    is_windows: bool,
) -> Result<(Command, Option<orbit_shim::sandbox::SideSandboxGuard>), String> {
    let launch = crate::resolve_executable_for_launch(executable);
    let final_args = launch.build_checked_args(args)?;
    if let Some(spec) = side_sandbox {
        let os_args: Vec<std::ffi::OsString> = final_args.iter().map(Into::into).collect();
        let plan = match forced_tier {
            Some(tier) => orbit_shim::sandbox::SideSandboxCommand::prepare_with_tier(
                launch.program.as_os_str(),
                os_args,
                spec,
                tier,
            ),
            None => orbit_shim::sandbox::SideSandboxCommand::prepare(
                launch.program.as_os_str(),
                os_args,
                spec,
            ),
        }
        .map_err(|e| format!("Failed to prepare /btw OS sandbox: {e}"))?;
        let mut cmd = crate::headless_tokio_command(Path::new(&plan.program));
        cmd.args(&plan.args);
        configure_side_command_stdio(&mut cmd, cwd);
        crate::apply_windows_ps5_env_isolation(&mut cmd, launch.program.as_os_str(), is_windows);
        if !extra_env.is_empty() {
            cmd.envs(extra_env);
        }
        plan.apply_env(&mut cmd);
        Ok((cmd, Some(plan.into_guard())))
    } else {
        let mut cmd = crate::headless_tokio_command(&launch.program);
        cmd.args(&final_args);
        configure_side_command_stdio(&mut cmd, cwd);
        crate::apply_windows_ps5_env_isolation(&mut cmd, launch.program.as_os_str(), is_windows);
        if !extra_env.is_empty() {
            cmd.envs(extra_env);
        }
        Ok((cmd, None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ps_module_path_entry(cmd: &Command) -> Option<Option<String>> {
        cmd.as_std()
            .get_envs()
            .find(|(k, _)| k.to_string_lossy().eq_ignore_ascii_case("PSModulePath"))
            .map(|(_, v)| v.map(|val| val.to_string_lossy().into_owned()))
    }

    #[test]
    fn wrapped_side_command_isolates_ps5_for_unsandboxed_sandboxed_and_preserves_overrides() {
        struct CleanupDir(std::path::PathBuf);
        impl Drop for CleanupDir {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir =
            std::env::temp_dir().join(format!("orbit-side-ps5-{}-{nonce}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("mkdir");
        let _cleanup = CleanupDir(dir.clone());
        let ps5 = Path::new(r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe");
        let pwsh = Path::new(r"C:\Program Files\PowerShell\7\pwsh.exe");
        let empty = HashMap::new();

        // 1. Unsandboxed direct powershell.exe removes inherited PSModulePath.
        let (unsandboxed_ps5, _) =
            build_wrapped_side_command_for_os(ps5, &[], &dir, &empty, None, None, true)
                .expect("unsandboxed ps5");
        assert_eq!(ps_module_path_entry(&unsandboxed_ps5), Some(None));

        // 2. Unsandboxed explicit override wins over removal.
        let mut override_env = HashMap::new();
        override_env.insert("PSModulePath".to_string(), r"D:\SideOverride".to_string());
        let (overridden_ps5, _) =
            build_wrapped_side_command_for_os(ps5, &[], &dir, &override_env, None, None, true)
                .expect("overridden ps5");
        assert_eq!(
            ps_module_path_entry(&overridden_ps5),
            Some(Some(r"D:\SideOverride".to_string()))
        );

        // 3. Unsandboxed pwsh.exe preserves inherited PSModulePath.
        let (unsandboxed_pwsh, _) =
            build_wrapped_side_command_for_os(pwsh, &[], &dir, &empty, None, None, true)
                .expect("unsandboxed pwsh");
        assert_eq!(ps_module_path_entry(&unsandboxed_pwsh), None);

        // 4. Sandboxed launch also isolates powershell.exe and preserves explicit overrides.
        let spec = orbit_shim::sandbox::SideSandboxSpec {
            provider: orbit_protocol::ProviderKind::ClaudeCode,
            cwd: dir.clone(),
            extra_dirs: Vec::new(),
            orbit_home: dir.clone(),
            active_account_slot_dir: None,
            ro_expose_files: Vec::new(),
            allow_network: true,
            extra_denied_read_paths: Vec::new(),
            proxy_url: None,
            bridge_socket: None,
            bridge_exe: None,
        };
        let (sandboxed_ps5, _guard) = build_wrapped_side_command_for_os(
            ps5,
            &[],
            &dir,
            &empty,
            Some(&spec),
            Some(orbit_shim::sandbox::SideSandboxTier::None),
            true,
        )
        .expect("sandboxed ps5");
        assert_eq!(ps_module_path_entry(&sandboxed_ps5), Some(None));

        let (sandboxed_override, _guard2) = build_wrapped_side_command_for_os(
            ps5,
            &[],
            &dir,
            &override_env,
            Some(&spec),
            Some(orbit_shim::sandbox::SideSandboxTier::None),
            true,
        )
        .expect("sandboxed override");
        assert_eq!(
            ps_module_path_entry(&sandboxed_override),
            Some(Some(r"D:\SideOverride".to_string()))
        );

        let (sandboxed_pwsh, _guard3) = build_wrapped_side_command_for_os(
            pwsh,
            &[],
            &dir,
            &empty,
            Some(&spec),
            Some(orbit_shim::sandbox::SideSandboxTier::None),
            true,
        )
        .expect("sandboxed pwsh");
        assert_eq!(ps_module_path_entry(&sandboxed_pwsh), None);
    }
}
