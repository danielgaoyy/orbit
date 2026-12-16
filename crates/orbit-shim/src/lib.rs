//! Detached process & PTY supervisor (`orbit shim`).
//!
//! Keeps `agy`, `codex`, `claude`, and interactive PTY shells alive across `orbit daemon`
//! restarts or binary hot-upgrades via Unix Domain Sockets on Unix and authenticated
//! loopback TCP endpoints (`127.0.0.1` + per-shim 256-bit token descriptor) on Windows
//! (`$ORBIT_HOME/shims/<id>.sock`).

pub mod process;
pub mod sandbox;

mod client;
mod frame;
mod ledger;
mod private;
mod pty;
mod stdio;
mod transport;

#[cfg(test)]
mod tests;

use std::path::{Path, PathBuf};

pub use client::{
    ShimClient, cleanup_stale_shim_sockets, connect_existing_shim, connect_existing_shim_after,
    is_recorded_shim_alive, kill_all_shims_in_dir_sync, kill_existing_shim,
    kill_existing_shim_sync, probe_existing_shim, reattach_existing_shim_after,
    shim_socket_reachable, spawn_detached_shim,
};
pub use frame::{
    MAX_SHIM_SPEC_BYTES, ShimError, ShimFrame, ShimMode, ShimReattachOutcome, ShimSpawnSpec,
    read_spawn_spec_from_reader, read_spawn_spec_from_stdin,
};
pub use ledger::{
    DispatchedPromptRecord, ShimControlResponseQueryResult, ShimControlResponseRecord,
    ShimDispatchedQueryState, ShimExitLedgerSnapshot, ShimReattachState, ShimWriteStatus,
    ShimWriteStatusEntry, ShimWriteStatusQueryResult, control_response_ledger_file_path,
    control_write_ledger_file_path, exit_ledger_file_path,
    extract_control_rpc_response_from_stdout_line, legacy_control_response_seal_path,
    list_control_response_ledger_files, parse_control_write_id,
    parse_rpc_key_from_control_write_id, prune_control_response_ledger_file,
    prune_control_response_ledger_file_with_validator, read_control_response_ledger_file_strict,
    read_control_response_ledger_file_strict_with_validator, read_verified_exit_ledger,
    remove_exit_ledger,
};
pub use private::{
    atomic_replace_file, harden_private_dir, harden_private_file, harden_private_paths,
    is_windows_powershell5_program, reject_if_symlink, strip_windows_verbatim_prefix,
    windows_powershell5_modules_dir,
};
pub use process::{
    is_pid_alive, matches_windows_executable_name, pid_file_path, set_test_parent_pid_watchdog,
};
#[cfg(windows)]
pub use process::{windows_pid_confirmed_absent, windows_process_start};
pub use sandbox::{SandboxProbeStatus, probe_sandbox_support};
#[cfg(unix)]
pub use transport::{MAX_UNIX_SOCKET_PATH_BYTES, validate_unix_socket_path_len};
pub use transport::{
    ShimListener, ShimReadHalf, ShimStream, ShimTcpEndpoint, ShimWriteHalf, ensure_private_dir,
    resolve_private_shim_socket_path,
};

use frame::validate_spawn_spec;
use process::unlink_cleanup_paths;

/// Entrypoint invoked by `orbit shim --socket <path>` (with `ShimSpawnSpec` JSON piped over stdin).
pub async fn run_shim(socket_path: &Path, spec: ShimSpawnSpec) -> Result<(), ShimError> {
    run_shim_with_bridge(socket_path, spec, None, None).await
}

pub async fn run_shim_with_bridge(
    socket_path: &Path,
    mut spec: ShimSpawnSpec,
    bridge_socket: Option<&Path>,
    bridge_exe: Option<&Path>,
) -> Result<(), ShimError> {
    struct EarlyCleanupGuard(Vec<PathBuf>);
    impl Drop for EarlyCleanupGuard {
        fn drop(&mut self) {
            if !self.0.is_empty() {
                unlink_cleanup_paths(&self.0);
            }
        }
    }
    let mut early_cleanup = EarlyCleanupGuard(spec.cleanup_paths.clone());
    validate_spawn_spec(&spec)?;
    let plan = sandbox::SandboxCommand::prepare_scoped(
        spec.program.as_ref(),
        spec.args.iter().map(Into::into).collect(),
        &spec.cwd,
        spec.sandbox.as_ref(),
        spec.egress_proxy_url.as_deref(),
        (bridge_socket, bridge_exe),
        spec.env.get("ORBIT_HOME").map(Path::new),
    )?;
    spec.program = plan
        .program
        .into_string()
        .map_err(|_| ShimError::InvalidSpec("non-UTF8 program".into()))?;
    spec.args = plan
        .args
        .into_iter()
        .map(|v| {
            v.into_string()
                .map_err(|_| ShimError::InvalidSpec("non-UTF8 argument".into()))
        })
        .collect::<Result<_, _>>()?;
    #[cfg(windows)]
    spec.env
        .retain(|key, value| sandbox::trusted_session_value(key, value));
    #[cfg(windows)]
    if spec
        .sandbox
        .as_ref()
        .is_some_and(|p| p.mode != orbit_protocol::SandboxMode::Off)
    {
        // Explicit Orbit session variables come from the daemon. Keep filtering
        // unrelated inherited secrets in the stdio and PTY command builders.
        spec.env.retain(|key, _| sandbox::allowed_session_env(key));
    }
    spec.env.extend(plan.env);
    if let Some(path) = plan.profile {
        spec.cleanup_paths.push(path.keep().map_err(|e| e.error)?);
    }
    // Ownership of `cleanup_paths` now passes to run_stdio_shim / run_pty_shim.
    early_cleanup.0.clear();
    match spec.mode {
        ShimMode::Stdio => stdio::run_stdio_shim(socket_path, spec).await,
        ShimMode::Pty { cols, rows } => pty::run_pty_shim(socket_path, spec, cols, rows).await,
    }
}
