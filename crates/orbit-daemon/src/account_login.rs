//! Guided One-Click Interactive Account Login Runner for `AccountSlotsManager`.
//!
//! Spawns isolated provider CLI login flows (`agy login`, `codex login`, `claude auth login`,
//! `gcloud auth application-default login`) without polluting the host's primary credentials or
//! launching a browser with an overridden `HOME` directory.
//!
//! Security & Privacy Invariants:
//! - Temporary browser-interceptor shims live under `$ORBIT_HOME/runtime/login-shim-<id>` (`0o700`)
//!   and are deleted immediately on completion, cancellation, or error.
//! - `AccountLoginSession` NEVER carries OAuth access/refresh tokens, API keys, or local paths.

pub(crate) mod hermes;

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use chrono::Utc;
use orbit_protocol::{
    AccountIsolationKind, AccountLoginSession, AccountLoginSessionStatus, AccountSlotAuthState,
    DEFAULT_ACCOUNT_SLOT_ID, ProviderKind,
};
use orbit_providers::find_provider_executable;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{RwLock, broadcast, mpsc};
use uuid::Uuid;

use crate::account_slots::{AccountSlotsManager, principal_hash_for_identity};
use crate::manager::DaemonBroadcast;

const LOGIN_TIMEOUT: Duration = Duration::from_secs(300);
const INITIAL_URL_WAIT: Duration = Duration::from_millis(2500);

struct ActiveLoginHandle {
    session: AccountLoginSession,
    stdin_tx: Option<mpsc::Sender<String>>,
    cancel_tx: Option<tokio::sync::oneshot::Sender<()>>,
    cleanup_slot_on_abort: bool,
    provider: ProviderKind,
    slot_id: String,
    isolation_kind: AccountIsolationKind,
    remote_mode: bool,
    loopback_callback: Option<hermes::LoopbackCallbackTarget>,
}

pub struct AccountLoginManager {
    home_dir: PathBuf,
    active: Arc<RwLock<HashMap<String, ActiveLoginHandle>>>,
    #[cfg(test)]
    agy_exe_override: Option<PathBuf>,
}

impl AccountLoginManager {
    pub fn new(home_dir: &Path) -> Arc<Self> {
        Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            active: Arc::new(RwLock::new(HashMap::new())),
            #[cfg(test)]
            agy_exe_override: None,
        })
    }

    #[cfg(all(test, unix))]
    fn new_with_agy_override(home_dir: &Path, agy_exe: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            home_dir: home_dir.to_path_buf(),
            active: Arc::new(RwLock::new(HashMap::new())),
            agy_exe_override: Some(agy_exe),
        })
    }

    pub async fn get_session(&self, session_id: &str) -> Option<AccountLoginSession> {
        self.active
            .read()
            .await
            .get(session_id)
            .map(|h| h.session.clone())
    }

    /// Start a guided one-click interactive login flow for `provider`.
    ///
    /// - ACP `hermes:<pool>`: authenticate directly into the host Hermes credential pool.
    /// - `slot_id = None`: auto-creates a new isolated slot (cleaned up automatically if the user
    ///   cancels before signing in).
    /// - `slot_id = Some("default")`: signs into (or switches) the host's default CLI login.
    /// - `slot_id = Some("slot_N")`: signs into / re-authenticates that existing isolated slot.
    #[allow(clippy::too_many_arguments)]
    pub async fn start_login(
        self: &Arc<Self>,
        slots_mgr: Arc<AccountSlotsManager>,
        broadcast_tx: broadcast::Sender<DaemonBroadcast>,
        provider: ProviderKind,
        slot_id: Option<String>,
        label: Option<String>,
        isolation_kind: Option<AccountIsolationKind>,
        remote_mode: bool,
    ) -> anyhow::Result<AccountLoginSession> {
        let mut created_fresh_slot = false;
        let (target_slot_id, target_isolation) = match slot_id.as_deref().map(str::trim) {
            Some(id) if provider == ProviderKind::Acp && id.starts_with("hermes:") => (
                id.to_owned(),
                isolation_kind.unwrap_or(AccountIsolationKind::EnvDir),
            ),
            Some(DEFAULT_ACCOUNT_SLOT_ID) => (
                DEFAULT_ACCOUNT_SLOT_ID.to_string(),
                AccountIsolationKind::EnvDir,
            ),
            Some(existing_id) if !existing_id.is_empty() => {
                let slot = slots_mgr
                    .get_slot(provider, existing_id)
                    .await
                    .ok_or_else(|| {
                        anyhow::anyhow!(
                            "account slot `{existing_id}` not found for {}",
                            provider.display_name()
                        )
                    })?;
                (slot.slot_id, slot.isolation_kind)
            }
            _ => {
                let existing_count = slots_mgr
                    .list_effective_slots()
                    .await
                    .into_iter()
                    .filter(|s| s.provider == provider)
                    .count();
                let auto_label = label
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToOwned::to_owned)
                    .unwrap_or_else(|| {
                        format!("{} #{}", provider.display_name(), existing_count + 1)
                    });
                let (slot, _, _) = slots_mgr
                    .create_slot(provider, auto_label, isolation_kind)
                    .await?;
                created_fresh_slot = true;
                let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                (slot.slot_id, slot.isolation_kind)
            }
        };

        #[cfg(test)]
        let agy_override = self.agy_exe_override.clone();
        #[cfg(not(test))]
        let agy_override: Option<PathBuf> = None;

        validate_windows_service_login_context(
            crate::platform::is_windows_service_context(),
            remote_mode,
        )?;

        let (program, args, env_overrides, initial_needs_code, pipe_stdin) = if provider
            == ProviderKind::Acp
        {
            let cached = slots_mgr.hermes_login_methods();
            let mut launch = match hermes::prepare_login(
                &self.home_dir,
                &target_slot_id,
                target_isolation,
                &cached,
            )
            .await
            {
                Ok(plan) => plan,
                Err(err) => {
                    if created_fresh_slot {
                        let _ = slots_mgr.delete_slot(provider, &target_slot_id).await;
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                    }
                    return Err(err);
                }
            };
            if let Some(plugin_id) = launch.requires_plugin.take() {
                if let Err(err) = hermes::install_official_plugin(&self.home_dir, &plugin_id).await
                {
                    if created_fresh_slot {
                        let _ = slots_mgr.delete_slot(provider, &target_slot_id).await;
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                    }
                    return Err(err);
                }
                // Refresh Hermes catalog so the newly installed official plugin is active.
                let _ = slots_mgr.refresh_hermes_credentials().await;
                let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                let fresh_cached = slots_mgr.hermes_login_methods();
                launch = hermes::prepare_login(
                    &self.home_dir,
                    &target_slot_id,
                    target_isolation,
                    &fresh_cached,
                )
                .await?;
            }
            (
                launch.program,
                launch.args,
                launch.env_overrides,
                launch.initial_needs_code,
                launch.pipe_stdin,
            )
        } else {
            match build_login_command(
                &slots_mgr,
                provider,
                &target_slot_id,
                target_isolation,
                remote_mode,
                agy_override.as_deref(),
            ) {
                Ok((p, a, e, needs_code)) => (p, a, e, needs_code, true),
                Err(err) => {
                    if created_fresh_slot {
                        let _ = slots_mgr.delete_slot(provider, &target_slot_id).await;
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                    }
                    return Err(err);
                }
            }
        };

        let session_id = format!("alogin_{}", Uuid::new_v4().simple());
        let shim_dir = if provider == ProviderKind::Acp {
            None // Hermes uses --no-browser and prints OAuth URLs/codes directly to stdout.
        } else {
            create_browser_interceptor_dir(&self.home_dir, &session_id)?
        };

        let mut cmd = crate::platform::headless_tokio_command(&program);
        let hermes_key = provider == ProviderKind::Acp && initial_needs_code;
        cmd.args(&args)
            .env("NO_COLOR", "1")
            .stdin(if pipe_stdin {
                std::process::Stdio::piped()
            } else {
                std::process::Stdio::null()
            })
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true);
        crate::platform::configure_isolated_process_group(&mut cmd);
        prepare_login_env(&mut cmd);

        // Prepend browser-interceptor shim directory to PATH and set BROWSER so CLIs never open
        // a broken browser under an isolated HOME; instead they emit `ORBIT_AUTH_URL=<url>`.
        #[cfg(windows)]
        cmd.env(
            "BROWSER",
            crate::platform::strip_windows_verbatim_prefix(&std::env::current_exe()?),
        )
        .env("ORBIT_INTERNAL_BROWSER_INTERCEPT", "1");
        #[cfg(unix)]
        if let Some(ref dir) = shim_dir {
            cmd.env("BROWSER", dir.join("orbit-open-url"));
            let existing_path = std::env::var_os("PATH").unwrap_or_default();
            let mut paths = vec![dir.clone()];
            paths.extend(std::env::split_paths(&existing_path));
            if let Ok(joined) = std::env::join_paths(paths) {
                cmd.env("PATH", joined);
            }
        }
        for (k, v) in env_overrides {
            cmd.env(k, v);
        }

        if provider == ProviderKind::Antigravity
            && target_isolation == AccountIsolationKind::EnvDir
            && target_slot_id != DEFAULT_ACCOUNT_SLOT_ID
        {
            orbit_providers::antigravity::configure_isolated_agy_command(
                &mut cmd,
                &slots_mgr.slot_dir(provider, &target_slot_id),
            );
        }

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(err) => {
                cleanup_shim_dir(shim_dir.as_deref());
                if created_fresh_slot {
                    let _ = slots_mgr.delete_slot(provider, &target_slot_id).await;
                    let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                }
                anyhow::bail!("failed to launch {} login: {err}", provider.display_name());
            }
        };
        let child_pid = child.id();
        let mut child_job = crate::platform::assign_child_to_kill_on_close_job(&child);

        let mut child_stdin = child.stdin.take();
        let child_stdout = child.stdout.take();
        let child_stderr = child.stderr.take();

        let (stdin_tx, mut stdin_rx) = mpsc::channel::<String>(8);
        let (cancel_tx, mut cancel_rx) = tokio::sync::oneshot::channel::<()>();
        let ready_notify = Arc::new(tokio::sync::Notify::new());

        let initial_session = AccountLoginSession {
            session_id: session_id.clone(),
            provider,
            slot_id: target_slot_id.clone(),
            status: AccountLoginSessionStatus::Starting,
            auth_url: None,
            device_code: None,
            needs_code_input: initial_needs_code,
            account_email: None,
            duplicate_of_slot_id: None,
            detail: Some(format!("Starting {} sign-in…", provider.display_name())),
            error: None,
            updated_at: Utc::now(),
        };

        {
            let mut map = self.active.write().await;
            map.insert(
                session_id.clone(),
                ActiveLoginHandle {
                    session: initial_session.clone(),
                    stdin_tx: pipe_stdin.then_some(stdin_tx),
                    cancel_tx: Some(cancel_tx),
                    cleanup_slot_on_abort: created_fresh_slot,
                    provider,
                    slot_id: target_slot_id.clone(),
                    isolation_kind: target_isolation,
                    remote_mode,
                    loopback_callback: None,
                },
            );
        }

        // Forward submitted authorization codes to child stdin.
        tokio::spawn(async move {
            while let Some(code) = stdin_rx.recv().await {
                if let Some(ref mut sin) = child_stdin {
                    let line = format!("{}\n", code.trim());
                    let _ = sin.write_all(line.as_bytes()).await;
                    let _ = sin.flush().await;
                }
            }
        });

        let (line_tx, mut line_rx) = mpsc::channel::<String>(64);
        if let Some(out) = child_stdout {
            let tx = line_tx.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(out).lines();
                while let Ok(Some(line)) = reader.next_line().await {
                    if tx.send(line).await.is_err() {
                        break;
                    }
                }
            });
        }
        if let Some(err) = child_stderr {
            let tx = line_tx.clone();
            tokio::spawn(async move {
                let mut reader = BufReader::new(err).lines();
                while let Ok(Some(line)) = reader.next_line().await {
                    if tx.send(line).await.is_err() {
                        break;
                    }
                }
            });
        }
        drop(line_tx);

        let home = self.home_dir.clone();
        let active_bg = Arc::clone(&self.active);
        let ready_bg = Arc::clone(&ready_notify);
        let sid_bg = session_id.clone();
        let slot_bg = target_slot_id.clone();

        tokio::spawn(async move {
            let mut last_error_line: Option<String> = None;
            let timeout = tokio::time::sleep(LOGIN_TIMEOUT);
            tokio::pin!(timeout);

            let exit_outcome: Result<std::process::ExitStatus, String> = loop {
                tokio::select! {
                    biased;
                    _ = &mut cancel_rx => {
                        drop(child_job.take());
                        if let Some(pid) = child_pid {
                            crate::platform::terminate_process_tree_async(pid).await;
                        }
                        let _ = child.kill().await;
                        let _ = child.wait().await;
                        break Err("__cancelled__".to_string());
                    }
                    Some(line) = line_rx.recv() => {
                        let changed = apply_login_output_line(
                            &active_bg,
                            &sid_bg,
                            &line,
                            &mut last_error_line,
                        )
                        .await;
                        if let Some(updated) = changed {
                            ready_bg.notify_one();
                            let _ = broadcast_tx.send(DaemonBroadcast::AccountLoginSessionUpdated(updated));
                        }
                    }
                    status_res = child.wait() => {
                        // Drain remaining buffered lines briefly before finalizing.
                        let drain_deadline = tokio::time::Instant::now() + Duration::from_millis(250);
                        while let Ok(Some(line)) = tokio::time::timeout_at(drain_deadline, line_rx.recv()).await {
                            let _ = apply_login_output_line(
                                &active_bg,
                                &sid_bg,
                                &line,
                                &mut last_error_line,
                            )
                            .await;
                        }
                        match status_res {
                            Ok(st) => break Ok(st),
                            Err(e) => break Err(e.to_string()),
                        }
                    }
                    _ = &mut timeout => {
                        drop(child_job.take());
                        if let Some(pid) = child_pid {
                            crate::platform::terminate_process_tree_async(pid).await;
                        }
                        let _ = child.kill().await;
                        let _ = child.wait().await;
                        break Err("Sign-in timed out after 5 minutes. Please try again.".to_string());
                    }
                }
            };
            drop(child_job.take());

            cleanup_shim_dir(shim_dir.as_deref());

            match exit_outcome {
                Ok(status) if status.success() => {
                    let final_session = if provider == ProviderKind::Acp {
                        update_session(&active_bg, &sid_bg, |s| {
                            s.status = AccountLoginSessionStatus::Completed;
                            s.needs_code_input = false;
                            s.detail = None;
                            s.auth_url = None;
                            s.device_code = None;
                        })
                        .await
                    } else {
                        finalize_successful_login(
                            &active_bg,
                            &slots_mgr,
                            &broadcast_tx,
                            &sid_bg,
                            (provider, target_isolation),
                            &slot_bg,
                            created_fresh_slot,
                            agy_override.as_deref(),
                        )
                        .await
                    };
                    ready_bg.notify_one();
                    if let Some(sess) = final_session {
                        let _ =
                            broadcast_tx.send(DaemonBroadcast::AccountLoginSessionUpdated(sess));
                    }
                    if provider == ProviderKind::Acp {
                        let _ = slots_mgr.refresh_hermes_credentials().await;
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                        crate::personal_router::refresh_acp_models(
                            home,
                            "hermes".into(),
                            &broadcast_tx,
                        )
                        .await;
                    }
                }
                Err(ref e) if e == "__cancelled__" => {
                    if created_fresh_slot {
                        let _ = slots_mgr.delete_slot(provider, &slot_bg).await;
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                    }
                    let sess = update_session(&active_bg, &sid_bg, |s| {
                        s.status = AccountLoginSessionStatus::Cancelled;
                        s.detail = Some("Sign-in cancelled".to_string());
                    })
                    .await;
                    ready_bg.notify_one();
                    if let Some(s) = sess {
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountLoginSessionUpdated(s));
                    }
                }
                other => {
                    if created_fresh_slot {
                        let _ = slots_mgr.delete_slot(provider, &slot_bg).await;
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
                    }
                    let err_msg = match other {
                        Err(e) => e,
                        Ok(st) => last_error_line.unwrap_or_else(|| {
                            format!(
                                "{} sign-in exited without completing (status {st})",
                                provider.display_name()
                            )
                        }),
                    };
                    let sess = update_session(&active_bg, &sid_bg, |s| {
                        s.status = AccountLoginSessionStatus::Failed;
                        s.error = Some(err_msg.clone());
                        s.detail = Some(err_msg);
                    })
                    .await;
                    ready_bg.notify_one();
                    if let Some(s) = sess {
                        let _ = broadcast_tx.send(DaemonBroadcast::AccountLoginSessionUpdated(s));
                    }
                }
            }
        });

        if hermes_key {
            return Ok(initial_session);
        }
        // Wait briefly for the CLI to print its OAuth URL or device code so the client gets it on
        // the very first RPC response and can open the browser instantaneously.
        // A remote device flow needs both fields. Some clients only use the
        // initial RPC to launch the browser. Leave headroom in the 20s client timeout.
        let device_login = remote_mode && provider == ProviderKind::Codex;
        let deadline = tokio::time::Instant::now()
            + if device_login {
                Duration::from_secs(12)
            } else {
                INITIAL_URL_WAIT
            };
        loop {
            if let Some(curr) = self.get_session(&session_id).await
                && (login_instructions_ready(&curr, device_login)
                    || matches!(
                        curr.status,
                        AccountLoginSessionStatus::Completed
                            | AccountLoginSessionStatus::DuplicateAccount
                            | AccountLoginSessionStatus::Failed
                            | AccountLoginSessionStatus::Cancelled
                    ))
            {
                return Ok(curr);
            }
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                break;
            }
            let _ = tokio::time::timeout(remaining, ready_notify.notified()).await;
        }

        Ok(self
            .get_session(&session_id)
            .await
            .unwrap_or(initial_session))
    }

    pub async fn submit_code(
        &self,
        session_id: &str,
        code: &str,
    ) -> anyhow::Result<AccountLoginSession> {
        let trimmed = code.trim();
        if trimmed.is_empty() {
            anyhow::bail!("authorization code cannot be empty");
        }
        if trimmed.len() > 8192 || trimmed.contains(char::is_control) {
            anyhow::bail!("Invalid submission");
        }

        // Check if this session is waiting for a remote loopback OAuth callback URL relay.
        let loopback_relay = {
            let map = self.active.read().await;
            let handle = map
                .get(session_id)
                .ok_or_else(|| anyhow::anyhow!("login session `{session_id}` not found"))?;
            handle.loopback_callback.clone()
        };
        if let Some(target) = loopback_relay
            && trimmed.starts_with("http://")
        {
            let (local_v4_url, local_v6_url) =
                hermes::validate_loopback_callback_urls(&target, trimmed)?;
            let client = reqwest::Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .timeout(Duration::from_secs(10))
                .build()
                .map_err(|e| {
                    anyhow::anyhow!("Failed to initialize loopback callback client: {e}")
                })?;
            let resp = match client.get(&local_v4_url).send().await {
                Ok(resp) => resp,
                Err(v4_err) if v4_err.is_connect() => {
                    client.get(&local_v6_url).send().await.map_err(|_| {
                        anyhow::anyhow!("Failed to deliver local OAuth callback: {v4_err}")
                    })?
                }
                Err(err) => anyhow::bail!("Failed to deliver local OAuth callback: {err}"),
            };
            if resp.status().is_server_error() {
                anyhow::bail!(
                    "Local OAuth callback endpoint returned HTTP {}",
                    resp.status()
                );
            }
            let updated = update_session(&self.active, session_id, |s| {
                s.needs_code_input = false;
                s.detail = Some("Callback received. Completing sign-in…".to_string());
            })
            .await
            .ok_or_else(|| anyhow::anyhow!("login session `{session_id}` not found"))?;
            return Ok(updated);
        }

        let (tx, sess) = {
            let mut map = self.active.write().await;
            let handle = map
                .get_mut(session_id)
                .ok_or_else(|| anyhow::anyhow!("login session `{session_id}` not found"))?;
            let tx = if handle.provider == ProviderKind::Acp {
                let valid_status = matches!(
                    handle.session.status,
                    AccountLoginSessionStatus::Starting
                        | AccountLoginSessionStatus::WaitingForBrowser
                );
                if !valid_status || !handle.session.needs_code_input {
                    anyhow::bail!("Invalid Hermes key submission");
                }
                handle.session.needs_code_input = false;
                if handle.isolation_kind == AccountIsolationKind::ApiKey {
                    handle.stdin_tx.take()
                } else {
                    handle.stdin_tx.clone()
                }
            } else {
                handle.stdin_tx.clone()
            };
            (tx, handle.session.clone())
        };
        let tx = tx.ok_or_else(|| anyhow::anyhow!("login session does not accept code input"))?;
        tx.send(trimmed.to_string())
            .await
            .map_err(|_| anyhow::anyhow!("login process already closed"))?;
        Ok(sess)
    }

    pub async fn cancel_login(
        &self,
        slots_mgr: &Arc<AccountSlotsManager>,
        broadcast_tx: &broadcast::Sender<DaemonBroadcast>,
        session_id: &str,
    ) -> anyhow::Result<AccountLoginSession> {
        let (cancel_tx, cleanup_info, mut sess) = {
            let mut map = self.active.write().await;
            let handle = map
                .get_mut(session_id)
                .ok_or_else(|| anyhow::anyhow!("login session `{session_id}` not found"))?;
            let cancel_tx = handle.cancel_tx.take();
            handle.stdin_tx = None;
            handle.session.status = AccountLoginSessionStatus::Cancelled;
            handle.session.detail = Some("Sign-in cancelled".to_string());
            handle.session.updated_at = Utc::now();
            let cleanup = if handle.cleanup_slot_on_abort {
                handle.cleanup_slot_on_abort = false;
                Some((handle.provider, handle.slot_id.clone()))
            } else {
                None
            };
            (cancel_tx, cleanup, handle.session.clone())
        };

        if let Some(tx) = cancel_tx {
            let _ = tx.send(());
        } else if let Some((provider, slot_id)) = cleanup_info {
            let _ = slots_mgr.delete_slot(provider, &slot_id).await;
            let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
        }
        sess.status = AccountLoginSessionStatus::Cancelled;
        let _ = broadcast_tx.send(DaemonBroadcast::AccountLoginSessionUpdated(sess.clone()));
        Ok(sess)
    }
}

#[allow(clippy::too_many_arguments)]
async fn finalize_successful_login(
    active: &Arc<RwLock<HashMap<String, ActiveLoginHandle>>>,
    slots_mgr: &Arc<AccountSlotsManager>,
    broadcast_tx: &broadcast::Sender<DaemonBroadcast>,
    session_id: &str,
    (provider, isolation): (ProviderKind, AccountIsolationKind),
    slot_id: &str,
    created_fresh_slot: bool,
    agy_exe_override: Option<&Path>,
) -> Option<AccountLoginSession> {
    let is_default = slot_id == DEFAULT_ACCOUNT_SLOT_ID;
    let slot_dir = if is_default {
        None
    } else {
        Some(slots_mgr.slot_dir(provider, slot_id))
    };

    let (logged_in, email, principal_key) =
        probe_slot_identity_after_login(provider, slot_dir.as_deref(), agy_exe_override).await;

    if !logged_in {
        let error = match (provider, isolation, slot_dir.as_deref()) {
            (ProviderKind::Antigravity, AccountIsolationKind::EnvDir, Some(home)) => {
                if orbit_providers::auth_fingerprint::has_antigravity_oauth_token_in_dir(
                    &home.join(".gemini").join("antigravity-cli"),
                ) {
                    "Antigravity saved credentials, but agy login --status could not verify the account. Please retry."
                } else {
                    "Antigravity did not save credentials in the isolated account directory. Check your default account before retrying."
                }
            }
            _ => "Sign-in process exited but no active credentials were found.",
        };
        if created_fresh_slot {
            let _ = slots_mgr.delete_slot(provider, slot_id).await;
            let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
        }
        return update_session(active, session_id, |s| {
            s.status = AccountLoginSessionStatus::Failed;
            s.error = Some(error.into());
            s.detail = s.error.clone();
        })
        .await;
    }

    let p_hash = principal_key
        .as_deref()
        .or(email.as_deref())
        .map(principal_hash_for_identity);

    // Refresh detected defaults first so duplicate detection includes the default CLI login.
    slots_mgr.refresh_detected_accounts(true).await;

    // Duplicate account safeguard: if the user signed into the exact same Google/OpenAI/Claude
    // account as an existing slot, warn clearly and clean up the freshly created duplicate slot.
    if !is_default
        && let Some(ref hash) = p_hash
        && let Some(dup_slot_id) = slots_mgr
            .find_duplicate_slot_by_principal(provider, hash, Some(slot_id))
            .await
    {
        if created_fresh_slot {
            let _ = slots_mgr.delete_slot(provider, slot_id).await;
            let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
        }
        return update_session(active, session_id, |s| {
            s.status = AccountLoginSessionStatus::DuplicateAccount;
            s.account_email = email.clone();
            s.duplicate_of_slot_id = Some(dup_slot_id);
            s.detail = Some(match &email {
                Some(e) => {
                    format!("Already signed in as {e}. Pick a different account to add a spare.")
                }
                None => "This account is already configured in another slot.".to_string(),
            });
        })
        .await;
    }

    if !is_default {
        slots_mgr
            .update_slot_identity(
                provider,
                slot_id,
                email.clone(),
                p_hash,
                AccountSlotAuthState::Ready,
                created_fresh_slot,
            )
            .await;
    }

    // Trigger an immediate background quota refresh for this newly signed-in slot.
    let _ = slots_mgr.probe_single_slot_quota(provider, slot_id).await;
    let _ = broadcast_tx.send(DaemonBroadcast::AccountSlotsUpdated);
    let cached_quotas = slots_mgr.cached_quotas().await;
    for updated in slots_mgr.reconcile_active_failovers(&cached_quotas).await {
        let _ = broadcast_tx.send(DaemonBroadcast::ConversationFailoverUpdated(updated));
    }

    {
        let mut map = active.write().await;
        if let Some(h) = map.get_mut(session_id) {
            h.cleanup_slot_on_abort = false;
            h.stdin_tx = None;
            h.cancel_tx = None;
        }
    }

    update_session(active, session_id, |s| {
        s.status = AccountLoginSessionStatus::Completed;
        s.account_email = email.clone();
        s.error = None;
        s.detail = Some(match &email {
            Some(e) => format!("Signed in as {e}"),
            None => format!("{} account signed in", provider.display_name()),
        });
    })
    .await
}

async fn probe_slot_identity_after_login(
    provider: ProviderKind,
    slot_dir: Option<&Path>,
    agy_exe_override: Option<&Path>,
) -> (bool, Option<String>, Option<String>) {
    match provider {
        ProviderKind::Antigravity => {
            if let Some(exe) = agy_exe_override
                .map(PathBuf::from)
                .or_else(|| find_provider_executable(ProviderKind::Antigravity))
            {
                let st = orbit_providers::probe_antigravity_login_status(&exe, slot_dir).await;
                let key = st.email.clone();
                return (st.logged_in, st.email, key);
            }
            (false, None, None)
        }
        ProviderKind::Codex => {
            let dir = slot_dir
                .map(PathBuf::from)
                .unwrap_or_else(orbit_providers::resolve_default_codex_home_dir);
            let id = orbit_providers::detect_codex_account_identity(&dir);
            let key = id.email.clone().or(id.account_id);
            (id.logged_in, id.email, key)
        }
        ProviderKind::ClaudeCode => {
            let exe = find_provider_executable(ProviderKind::ClaudeCode);
            let id =
                orbit_providers::detect_claude_account_identity(exe.as_deref(), slot_dir).await;
            let key = id.email.clone().or(id.subscription_label.clone());
            (id.logged_in, id.email.or(id.subscription_label), key)
        }
        _ => (true, None, None),
    }
}

async fn update_session(
    active: &Arc<RwLock<HashMap<String, ActiveLoginHandle>>>,
    session_id: &str,
    f: impl FnOnce(&mut AccountLoginSession),
) -> Option<AccountLoginSession> {
    let mut map = active.write().await;
    let handle = map.get_mut(session_id)?;
    f(&mut handle.session);
    handle.session.updated_at = Utc::now();
    Some(handle.session.clone())
}

fn login_instructions_ready(session: &AccountLoginSession, device_login: bool) -> bool {
    if device_login {
        session.auth_url.is_some() && session.device_code.is_some()
    } else {
        session.auth_url.is_some() || session.device_code.is_some()
    }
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

async fn apply_login_output_line(
    active: &Arc<RwLock<HashMap<String, ActiveLoginHandle>>>,
    session_id: &str,
    raw_line: &str,
    last_error_line: &mut Option<String>,
) -> Option<AccountLoginSession> {
    let trimmed = raw_line.trim();
    if trimmed.is_empty() {
        return None;
    }

    let mut map = active.write().await;
    let handle = map.get_mut(session_id)?;
    let (url, device_code, asks_code, loopback_cb) = if handle.provider == ProviderKind::Acp {
        let parsed = hermes::parse_output_line(handle.isolation_kind, trimmed);
        if let Some(err) = parsed.safe_error {
            *last_error_line = Some(err);
        }
        (
            parsed.auth_url,
            parsed.device_code,
            parsed.asks_code_input,
            parsed.loopback_callback,
        )
    } else {
        // Even with NO_COLOR, Codex wraps both the verification URL and device
        // code in SGR sequences. Keep terminal formatting out of RPC payloads.
        let plain = strip_ansi_escapes(trimmed);
        let trimmed = plain.trim();
        let lower = trimmed.to_ascii_lowercase();
        if lower.starts_with("error:") || lower.contains("failed to") {
            *last_error_line = Some(trimmed.to_string());
        }
        let auth_url = parse_auth_url_from_line(trimmed);
        let loopback_cb = if handle.provider == ProviderKind::ClaudeCode {
            auth_url
                .as_deref()
                .and_then(hermes::extract_loopback_from_auth_url)
        } else {
            None
        };
        (
            auth_url,
            parse_device_code_from_line(trimmed),
            !(handle.remote_mode && handle.provider == ProviderKind::Codex)
                && (lower.contains("paste the authorization code")
                    || lower.contains("enter the code")
                    || lower.contains("authorization code")),
            loopback_cb,
        )
    };
    if let Some(cb) = loopback_cb
        && handle.loopback_callback.is_none()
    {
        handle.loopback_callback = Some(cb);
    }
    let needs_remote_loopback_paste = matches!(
        handle.provider,
        ProviderKind::Acp | ProviderKind::ClaudeCode
    ) && handle.remote_mode
        && handle.loopback_callback.is_some();
    let effective_asks_code = asks_code || needs_remote_loopback_paste;
    if url.is_none() && device_code.is_none() && !effective_asks_code {
        return None;
    }

    let mut changed = false;
    if let Some(u) = url
        && handle.session.auth_url.as_deref() != Some(u.as_str())
    {
        handle.session.auth_url = Some(u);
        handle.session.status = AccountLoginSessionStatus::WaitingForBrowser;
        handle.session.detail = Some(if needs_remote_loopback_paste {
            "Complete sign-in in your browser, then paste the redirected localhost callback URL below."
                .to_string()
        } else {
            "Browser sign-in page ready. Complete authorization in your browser.".to_string()
        });
        changed = true;
    }
    if let Some(dc) = device_code
        && handle.session.device_code.as_deref() != Some(dc.as_str())
    {
        handle.session.device_code = Some(dc);
        handle.session.status = AccountLoginSessionStatus::WaitingForBrowser;
        changed = true;
    }
    if effective_asks_code && !handle.session.needs_code_input {
        handle.session.needs_code_input = true;
        handle.session.status = AccountLoginSessionStatus::WaitingForBrowser;
        if needs_remote_loopback_paste {
            handle.session.detail = Some(
                "Complete sign-in in your browser, then paste the redirected localhost callback URL below."
                    .to_string(),
            );
        }
        changed = true;
    }
    if changed {
        handle.session.updated_at = Utc::now();
        Some(handle.session.clone())
    } else {
        None
    }
}

fn prepare_login_env(cmd: &mut tokio::process::Command) {
    orbit_providers::apply_cached_shell_env(cmd);
    orbit_shim::sandbox::scrub_child_env(cmd);
}

type LoginCommand = (PathBuf, Vec<String>, Vec<(String, String)>, bool);

fn build_login_command(
    slots_mgr: &AccountSlotsManager,
    provider: ProviderKind,
    slot_id: &str,
    isolation: AccountIsolationKind,
    remote_mode: bool,
    agy_exe_override: Option<&Path>,
) -> anyhow::Result<LoginCommand> {
    let is_default = slot_id == DEFAULT_ACCOUNT_SLOT_ID;
    let slot_dir = slots_mgr.slot_dir(provider, slot_id);

    match (provider, isolation) {
        (ProviderKind::Antigravity, AccountIsolationKind::GcpAdc) => {
            let gcloud = which_binary("gcloud")
                .ok_or_else(|| anyhow::anyhow!("`gcloud` CLI not found in PATH"))?;
            let mut args = vec![
                "auth".to_string(),
                "application-default".to_string(),
                "login".to_string(),
            ];
            if remote_mode {
                args.push("--no-launch-browser".to_string());
            }
            let gcloud_dir = slot_dir.join("gcloud");
            let _ = std::fs::create_dir_all(&gcloud_dir);
            let env = vec![(
                "CLOUDSDK_CONFIG".to_string(),
                gcloud_dir.to_string_lossy().to_string(),
            )];
            Ok((gcloud, args, env, remote_mode))
        }
        (ProviderKind::Antigravity, AccountIsolationKind::ApiKey) => {
            anyhow::bail!(
                "API Key slots use `GEMINI_API_KEY` directly instead of browser OAuth sign-in"
            );
        }
        (ProviderKind::Antigravity, _) => {
            let exe = agy_exe_override
                .map(PathBuf::from)
                .or_else(|| find_provider_executable(ProviderKind::Antigravity))
                .ok_or_else(|| anyhow::anyhow!("`agy` CLI not found in PATH"))?;
            let mut args = vec!["login".to_string()];
            if remote_mode {
                args.push("--no-browser".to_string());
            }
            if !is_default {
                crate::account_slots::prepare_antigravity_oauth_slot_dir(&slot_dir)?;
            }
            Ok((exe, args, Vec::new(), remote_mode))
        }
        (ProviderKind::Codex, _) => {
            let exe = find_provider_executable(ProviderKind::Codex)
                .ok_or_else(|| anyhow::anyhow!("`codex` CLI not found in PATH"))?;
            let mut args = vec!["login".to_string()];
            if remote_mode {
                args.push("--device-auth".to_string());
            }
            let mut env = Vec::new();
            if !is_default {
                let _ = std::fs::create_dir_all(&slot_dir);
                env.push((
                    "CODEX_HOME".to_string(),
                    slot_dir.to_string_lossy().to_string(),
                ));
            }
            Ok((exe, args, env, false))
        }
        (ProviderKind::ClaudeCode, _) => {
            let exe = find_provider_executable(ProviderKind::ClaudeCode)
                .ok_or_else(|| anyhow::anyhow!("`claude` CLI not found in PATH"))?;
            let args = vec!["auth".to_string(), "login".to_string()];
            let mut env = Vec::new();
            if !is_default {
                let _ = std::fs::create_dir_all(&slot_dir);
                env.push((
                    "CLAUDE_CONFIG_DIR".to_string(),
                    slot_dir.to_string_lossy().to_string(),
                ));
            }
            Ok((exe, args, env, false))
        }
        _ => anyhow::bail!(
            "Interactive browser login is not supported for {}",
            provider.display_name()
        ),
    }
}

/// Reject interactive local-browser sign-in when Orbit Daemon runs under a non-interactive
/// Windows Service account (`NT AUTHORITY\LocalService`, `NetworkService`, `SYSTEM`), where
/// Session 0 cannot launch a user desktop browser. Remote/device-code flows remain allowed.
fn validate_windows_service_login_context(
    is_service_context: bool,
    remote_mode: bool,
) -> anyhow::Result<()> {
    if is_service_context && !remote_mode {
        anyhow::bail!(
            "Orbit Daemon is running in a non-interactive Windows Service session (LocalService/SYSTEM) and cannot open a local desktop browser. Retry with remote/device-code sign-in or run Orbit Daemon under your interactive user account (Task Scheduler)."
        );
    }
    Ok(())
}

/// Resolve a CLI binary (`gcloud`, etc.) using `PATHEXT`-aware lookup on Windows (finding
/// `gcloud.cmd` / `gcloud.exe`) as well as standard `PATH` & Google Cloud SDK install locations.
fn which_binary(name: &str) -> Option<PathBuf> {
    if let Some(found) = orbit_providers::find_executable(name) {
        return Some(found);
    }
    #[cfg_attr(not(windows), allow(unused_mut))]
    let mut dirs: Vec<PathBuf> = std::env::var_os("PATH")
        .map(|p| std::env::split_paths(&p).collect())
        .unwrap_or_default();
    #[cfg(windows)]
    {
        for env_key in ["LOCALAPPDATA", "ProgramFiles", "ProgramFiles(x86)"] {
            if let Some(base) = std::env::var_os(env_key).filter(|v| !v.is_empty()) {
                dirs.push(
                    PathBuf::from(base)
                        .join("Google")
                        .join("Cloud SDK")
                        .join("google-cloud-sdk")
                        .join("bin"),
                );
            }
        }
    }
    which_binary_in_dirs(
        name,
        &dirs,
        cfg!(windows),
        std::env::var("PATHEXT").ok().as_deref(),
    )
}

fn which_binary_in_dirs(
    name: &str,
    dirs: &[PathBuf],
    windows: bool,
    pathext: Option<&str>,
) -> Option<PathBuf> {
    for dir in dirs {
        if windows {
            for cand in crate::platform::windows_executable_candidates(dir, name, pathext) {
                if cand.is_file() {
                    return Some(cand);
                }
            }
        } else {
            let cand = dir.join(name);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

fn create_browser_interceptor_dir(
    home_dir: &Path,
    session_id: &str,
) -> anyhow::Result<Option<PathBuf>> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let dir = home_dir
            .join("runtime")
            .join(format!("login-shim-{session_id}"));
        std::fs::create_dir_all(&dir)?;
        let _ = std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700));
        let script = "#!/bin/sh\nprintf 'ORBIT_AUTH_URL=%s\\n' \"$1\" >&2\nexit 0\n";
        for name in ["orbit-open-url", "xdg-open", "open"] {
            let path = dir.join(name);
            std::fs::write(&path, script)?;
            let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700));
        }
        Ok(Some(dir))
    }
    #[cfg(not(unix))]
    {
        let _ = (home_dir, session_id);
        Ok(None)
    }
}

fn cleanup_shim_dir(dir: Option<&Path>) {
    if let Some(d) = dir {
        let _ = crate::platform::remove_dir_all_robust(d);
    }
}

/// Extract an external HTTPS OAuth URL from a CLI login stdout/stderr line.
pub fn parse_auth_url_from_line(line: &str) -> Option<String> {
    let trimmed = line.trim();
    if let Some(rest) = trimmed.strip_prefix("ORBIT_AUTH_URL=") {
        let clean = rest
            .trim()
            .trim_matches(|c| matches!(c, '"' | '\'' | '<' | '>'));
        if clean.starts_with("https://") {
            return Some(clean.to_string());
        }
    }
    let idx = trimmed.find("https://")?;
    let tail = &trimmed[idx..];
    let token = tail.split_whitespace().next()?;
    let clean = token.trim_end_matches(['.', ',', ')', ']', '>', '\'', '"']);
    if clean.len() > "https://a.b".len() {
        Some(clean.to_string())
    } else {
        None
    }
}

/// Extract a one-time device code (e.g. `V74I-OQZMY`) printed by `codex login --device-auth`.
pub fn parse_device_code_from_line(line: &str) -> Option<String> {
    let trimmed = line.trim();
    if trimmed.len() < 7 || trimmed.len() > 15 || trimmed.contains(' ') {
        return None;
    }
    let (left, right) = trimmed.split_once('-')?;
    if left.len() < 3 || left.len() > 6 || right.len() < 3 || right.len() > 6 {
        return None;
    }
    let valid_part = |p: &str| {
        p.chars()
            .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit())
    };
    if valid_part(left) && valid_part(right) {
        Some(trimmed.to_string())
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn login_child_only_receives_explicit_browser_settings() -> std::io::Result<()> {
        const KEYS: &[&str] = &[
            "ORBIT_SYNC_PASSPHRASE",
            "ORBIT_DEVICE_LINK_URI",
            "ORBIT_PAIRING_SECRET",
            "ORBIT_MCP_TOKEN",
            "ORBIT_RELAY_URL",
            "ORBIT_SERVER",
            "ORBIT_UNKNOWN",
            "OPENAI_API_KEY",
        ];
        if std::env::var_os("TEST_LOGIN_CHILD").is_some() {
            for key in KEYS {
                assert!(std::env::var_os(key).is_none(), "{key}");
            }
            assert_eq!(std::env::var("BROWSER").as_deref(), Ok("intercept"));
            assert_eq!(
                std::env::var("ORBIT_INTERNAL_BROWSER_INTERCEPT").as_deref(),
                Ok("1")
            );
            return Ok(());
        }
        let mut cmd = tokio::process::Command::new(std::env::current_exe()?);
        for key in KEYS {
            cmd.env(key, "canary");
        }
        prepare_login_env(&mut cmd);
        cmd.env("BROWSER", "intercept")
            .env("ORBIT_INTERNAL_BROWSER_INTERCEPT", "1")
            .env("TEST_LOGIN_CHILD", "1")
            .args([
                "--exact",
                "account_login::tests::login_child_only_receives_explicit_browser_settings",
            ]);
        assert!(cmd.as_std_mut().status()?.success());
        Ok(())
    }

    #[test]
    fn parses_agy_and_codex_oauth_urls_and_device_codes() {
        assert_eq!(
            parse_auth_url_from_line(
                "ORBIT_AUTH_URL=https://accounts.google.com/o/oauth2/auth?client_id=abc"
            )
            .as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=abc")
        );
        assert_eq!(
            parse_auth_url_from_line(
                "  https://auth.openai.com/oauth/authorize?response_type=code&state=123  "
            )
            .as_deref(),
            Some("https://auth.openai.com/oauth/authorize?response_type=code&state=123")
        );
        assert_eq!(
            parse_auth_url_from_line("Starting local login server on http://localhost:1455."),
            None
        );
        assert_eq!(
            parse_device_code_from_line("   V74I-OQZMY   ").as_deref(),
            Some("V74I-OQZMY")
        );
        assert_eq!(parse_device_code_from_line("not-a-code"), None);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn start_login_completes_isolated_antigravity_unified_oauth_and_rejects_duplicate() {
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir().expect("temp orbit home");
        let mock_agy = root.path().join("mock-agy");
        #[cfg(target_os = "linux")]
        let dbus_check = r#"test "$DBUS_SESSION_BUS_ADDRESS" = unix:path=/dev/null"#;
        #[cfg(not(target_os = "linux"))]
        let dbus_check = "true";
        let script = format!(
            r#"#!/bin/sh
set -eu
if test "${{AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-}}" = 1; then
    {dbus_check}
    data="$HOME/.gemini/antigravity-cli"
    flag="$data/antigravity-oauth-token-unified-session"
    token="$data/antigravity-oauth-token-unified"
    if test "$1" = login && test "${{2:-}}" = --status; then
        test -f "$flag"
        test -f "$token"
        echo 'Signed in as spare-unified@example.com (Google OAuth).'
    elif test "$1" = login; then
        "$BROWSER" "https://accounts.google.com/o/oauth2/auth?client_id=mock&scope=flexible-api"
        mkdir -p "$data"
        touch "$flag"
        printf '%s' '{{"auth_method":"consumer","id_token_email":"spare-unified@example.com","token":{{"refresh_token":"1//r"}}}}' > "$token"
        echo 'Sign-in complete.'
    elif test "$1" = -p && test "$2" = /usage; then
        test -f "$flag"
        test -f "$token"
        printf '%s' '{{"status":"SUCCESS","command":{{"data":{{"email":"spare-unified@example.com","groups":[{{"name":"Models","buckets":[{{"name":"Pro","remaining_fraction":0.8}}]}}]}}}}}}'
    elif test "$1" = -p && test "$2" = /credits; then
        printf '%s' '{{"status":"SUCCESS","command":{{"data":{{}}}}}}'
    else
        exit 1
    fi
else
    # Default-host login status probe (no forced file storage) reports a distinct primary account.
    if test "$1" = login && test "${{2:-}}" = --status; then
        echo 'Signed in as primary-default@example.com (Google OAuth).'
    else
        exit 1
    fi
fi
"#
        );
        std::fs::write(&mock_agy, script).expect("write mock agy");
        std::fs::set_permissions(&mock_agy, std::fs::Permissions::from_mode(0o700))
            .expect("chmod mock agy");

        let slots = AccountSlotsManager::open_with_agy_override(root.path(), mock_agy.clone());
        let manager = AccountLoginManager::new_with_agy_override(root.path(), mock_agy);
        let (tx, _) = broadcast::channel(32);

        let session = manager
            .start_login(
                Arc::clone(&slots),
                tx.clone(),
                ProviderKind::Antigravity,
                None,
                None,
                None,
                false,
            )
            .await
            .expect("start login 1");

        let mut curr = session;
        for _ in 0..200 {
            if matches!(
                curr.status,
                AccountLoginSessionStatus::Completed
                    | AccountLoginSessionStatus::Failed
                    | AccountLoginSessionStatus::DuplicateAccount
                    | AccountLoginSessionStatus::Cancelled
            ) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
            curr = manager
                .get_session(&curr.session_id)
                .await
                .expect("session 1");
        }
        assert_eq!(
            curr.status,
            AccountLoginSessionStatus::Completed,
            "expected completed unified login, got {curr:?}"
        );
        assert_eq!(
            curr.account_email.as_deref(),
            Some("spare-unified@example.com")
        );
        assert!(
            curr.auth_url
                .as_deref()
                .is_some_and(|u| u.starts_with("https://accounts.google.com/"))
        );

        let slot = slots
            .get_slot(ProviderKind::Antigravity, &curr.slot_id)
            .await
            .expect("persisted slot");
        assert_eq!(
            slot.account_email.as_deref(),
            Some("spare-unified@example.com")
        );
        assert_eq!(slot.auth_state, AccountSlotAuthState::Ready);

        // Post-login quota probe must have succeeded against the unified token slot.
        let quotas = slots.cached_quotas().await;
        assert!(
            quotas.iter().any(|q| {
                q.provider == ProviderKind::Antigravity
                    && q.account_slot_id.as_deref() == Some(curr.slot_id.as_str())
                    && q.status == Some(orbit_protocol::QuotaProbeStatus::Ready)
                    && q.account_label.as_deref() == Some("spare-unified@example.com")
            }),
            "expected ready quota snapshot for unified slot, got {quotas:?}"
        );

        // Signing into the exact same Google account in a second fresh slot must detect duplicate
        // and clean up the freshly created slot.
        let dup_start = manager
            .start_login(
                Arc::clone(&slots),
                tx,
                ProviderKind::Antigravity,
                None,
                None,
                None,
                false,
            )
            .await
            .expect("start login 2");
        let mut dup = dup_start;
        for _ in 0..200 {
            if matches!(
                dup.status,
                AccountLoginSessionStatus::Completed
                    | AccountLoginSessionStatus::Failed
                    | AccountLoginSessionStatus::DuplicateAccount
                    | AccountLoginSessionStatus::Cancelled
            ) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
            dup = manager
                .get_session(&dup.session_id)
                .await
                .expect("session 2");
        }
        assert_eq!(dup.status, AccountLoginSessionStatus::DuplicateAccount);
        assert_eq!(
            dup.duplicate_of_slot_id.as_deref(),
            Some(curr.slot_id.as_str())
        );
        assert!(
            slots
                .get_slot(ProviderKind::Antigravity, &dup.slot_id)
                .await
                .is_none(),
            "duplicate fresh slot must be cleaned up"
        );
    }

    #[test]
    fn which_binary_in_dirs_resolves_windows_gcloud_cmd_via_pathext() {
        let dir = tempfile::tempdir().expect("tempdir");
        let gcloud_cmd = dir.path().join("gcloud.cmd");
        std::fs::write(&gcloud_cmd, b"@echo off\r\n").expect("write gcloud.cmd");
        // Extensionless POSIX shim next to gcloud.cmd: Windows PATHEXT must pick gcloud.cmd first.
        std::fs::write(dir.path().join("gcloud"), b"#!/bin/sh\n").expect("write posix shim");

        let found = which_binary_in_dirs(
            "gcloud",
            &[dir.path().to_path_buf()],
            true,
            Some(".COM;.EXE;.BAT;.CMD"),
        );
        assert_eq!(found, Some(gcloud_cmd));
    }

    #[test]
    fn windows_service_context_blocks_local_browser_login_and_allows_remote_mode() {
        assert!(validate_windows_service_login_context(true, false).is_err());
        assert!(validate_windows_service_login_context(true, true).is_ok());
        assert!(validate_windows_service_login_context(false, false).is_ok());
        #[cfg(windows)]
        assert!(
            create_browser_interceptor_dir(Path::new("."), "test")
                .expect("native")
                .is_none()
        );
        assert_eq!(
            parse_auth_url_from_line(
                "ORBIT_AUTH_URL=https://accounts.google.com/o/oauth2/auth?x=1"
            ),
            Some("https://accounts.google.com/o/oauth2/auth?x=1".to_string())
        );
    }

    async fn insert_remote_login(manager: &AccountLoginManager, sid: &str, provider: ProviderKind) {
        let mut map = manager.active.write().await;
        map.insert(
            sid.to_string(),
            ActiveLoginHandle {
                session: AccountLoginSession {
                    session_id: sid.to_string(),
                    provider,
                    slot_id: "slot_1".to_string(),
                    status: AccountLoginSessionStatus::Starting,
                    auth_url: None,
                    device_code: None,
                    needs_code_input: false,
                    account_email: None,
                    duplicate_of_slot_id: None,
                    detail: None,
                    error: None,
                    updated_at: Utc::now(),
                },
                stdin_tx: None,
                cancel_tx: None,
                cleanup_slot_on_abort: false,
                provider,
                slot_id: "slot_1".to_string(),
                isolation_kind: AccountIsolationKind::EnvDir,
                remote_mode: true,
                loopback_callback: None,
            },
        );
    }

    #[tokio::test]
    async fn remote_codex_captures_colored_url_and_device_code_together() {
        let root = tempfile::tempdir().expect("tempdir");
        let manager = AccountLoginManager::new(root.path());
        let sid = "alogin_codex_remote";
        insert_remote_login(&manager, sid, ProviderKind::Codex).await;
        let mut err = None;
        let url = apply_login_output_line(
            &manager.active,
            sid,
            "   \x1b[94mhttps://auth.openai.com/codex/device\x1b[0m",
            &mut err,
        )
        .await
        .expect("URL event");
        assert_eq!(
            url.auth_url.as_deref(),
            Some("https://auth.openai.com/codex/device")
        );
        assert!(!login_instructions_ready(&url, true));
        assert!(login_instructions_ready(&url, false));
        assert!(
            apply_login_output_line(
                &manager.active,
                sid,
                "Enter the code in your browser",
                &mut err
            )
            .await
            .is_none()
        );
        let ready = apply_login_output_line(
            &manager.active,
            sid,
            "   \x1b[94mV74I-OQZMY\x1b[0m  ",
            &mut err,
        )
        .await
        .expect("device event");
        assert!(login_instructions_ready(&ready, true));
        assert_eq!(ready.device_code.as_deref(), Some("V74I-OQZMY"));
        assert_eq!(ready.auth_url, url.auth_url);
        assert_eq!(ready.status, AccountLoginSessionStatus::WaitingForBrowser);
        assert!(!ready.needs_code_input);
        assert!(err.is_none());
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn remote_agy_delivers_authorization_to_isolated_cli() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().expect("tempdir");
        let exe = root.path().join("agy");
        std::fs::write(
            &exe,
            r#"#!/bin/sh
set -eu
test "$1" = login
test "$2" = --no-browser
test "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" = 1
echo 'Open this URL in a browser to sign in with Google:'
echo '  https://accounts.google.com/o/oauth2/auth?client_id=test'
echo 'Paste the authorization code (or full callback URL) and press Enter:'
read -r answer
test "$answer" = 'test-answer'
touch "$HOME/accepted"
read -r stop
"#,
        )
        .expect("write login fixture");
        std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o700)).expect("chmod");
        let slots = AccountSlotsManager::open_with_agy_override(root.path(), exe.clone());
        let manager = AccountLoginManager::new_with_agy_override(root.path(), exe);
        let (tx, _) = broadcast::channel(32);
        let session = manager
            .start_login(
                Arc::clone(&slots),
                tx.clone(),
                ProviderKind::Antigravity,
                None,
                None,
                None,
                true,
            )
            .await
            .expect("start");
        assert_eq!(
            session.auth_url.as_deref(),
            Some("https://accounts.google.com/o/oauth2/auth?client_id=test")
        );
        assert!(session.needs_code_input);
        let dir = slots.slot_dir(session.provider, &session.slot_id);
        manager
            .submit_code(&session.session_id, "test-answer")
            .await
            .expect("submit");
        tokio::time::timeout(Duration::from_secs(3), async {
            while !dir.join("accepted").exists() {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .expect("code delivered over stdin");
        manager
            .cancel_login(&slots, &tx, &session.session_id)
            .await
            .expect("cancel");
    }

    #[tokio::test]
    async fn claude_remote_loopback_callback_is_captured_and_relayed() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let (tx_req, rx_req) = tokio::sync::oneshot::channel::<String>();
        let server = tokio::spawn(async move {
            if let Ok((mut sock, _)) = listener.accept().await {
                let mut buf = [0u8; 1024];
                let n = sock.read(&mut buf).await.unwrap_or(0);
                let _ = tx_req.send(String::from_utf8_lossy(&buf[..n]).to_string());
                let _ = sock
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
                    .await;
            }
        });

        let root = tempfile::tempdir().expect("tempdir");
        let manager = AccountLoginManager::new(root.path());
        let sid = "alogin_claude_remote";
        insert_remote_login(&manager, sid, ProviderKind::ClaudeCode).await;
        let mut last_err = None;
        let line = format!(
            "ORBIT_AUTH_URL=https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A{port}%2Fcallback&state=st_claude"
        );
        let updated = apply_login_output_line(&manager.active, sid, &line, &mut last_err)
            .await
            .expect("updated session");
        assert!(updated.needs_code_input);
        assert!(
            updated
                .auth_url
                .as_deref()
                .is_some_and(|u| u.starts_with("https://claude.ai/oauth/authorize?"))
        );

        let submitted = manager
            .submit_code(
                sid,
                &format!("http://127.0.0.1:{port}/callback?code=claude_code_99&state=st_claude"),
            )
            .await
            .expect("submit loopback callback");
        assert!(!submitted.needs_code_input);
        let received = tokio::time::timeout(Duration::from_secs(3), rx_req)
            .await
            .expect("timeout")
            .expect("req");
        assert!(received.starts_with("GET /callback?code=claude_code_99&state=st_claude HTTP/"));
        let _ = server.await;
    }
}

#[cfg(all(test, target_os = "linux"))]
#[tokio::test]
#[ignore = "requires installed agy and interactive Google OAuth in a local browser"]
async fn interactive_agy_second_account_login() {
    let root = tempfile::tempdir().expect("test home");
    let slots = AccountSlotsManager::open(root.path()).expect("test accounts");
    let manager = AccountLoginManager::new(root.path());
    let (tx, _) = broadcast::channel(32);
    let provider = ProviderKind::Antigravity;
    let exe = find_provider_executable(provider).expect("agy");
    let before = orbit_providers::probe_antigravity_login_status(&exe, None).await;
    assert!(
        before.email.is_some(),
        "sign in to the default account first"
    );
    let mut session = manager
        .start_login(Arc::clone(&slots), tx, provider, None, None, None, false)
        .await
        .expect("start login");
    let mut opened = false;
    loop {
        match session.status {
            AccountLoginSessionStatus::Completed => break,
            AccountLoginSessionStatus::Failed
            | AccountLoginSessionStatus::Cancelled
            | AccountLoginSessionStatus::DuplicateAccount => {
                panic!("login ended with {:?}", session.status)
            }
            _ => {}
        }
        if !opened && let Some(url) = session.auth_url.as_deref() {
            assert!(url.starts_with("https://accounts.google.com/"));
            let status = tokio::process::Command::new("xdg-open")
                .arg(url)
                .status()
                .await
                .expect("launch browser");
            assert!(status.success());
            opened = true;
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
        session = manager
            .get_session(&session.session_id)
            .await
            .expect("session");
    }
    let dir = slots.slot_dir(provider, &session.slot_id);
    let second = orbit_providers::probe_antigravity_login_status(&exe, Some(&dir)).await;
    let after = orbit_providers::probe_antigravity_login_status(&exe, None).await;
    assert!(second.email.is_some() && second.email == session.account_email);
    assert!(before.email == after.email && before.email != second.email);
}
