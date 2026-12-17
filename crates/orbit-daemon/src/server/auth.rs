//! Authentication, cached `pairing_secret` management, anti-CSWSH origin validation,
//! and zero-polling event-driven revocation supervision (`Master` & scoped `MeshToken`).

use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex as StdMutex, RwLock as StdRwLock};
use std::time::{Duration, SystemTime};

use axum::http::{HeaderMap, StatusCode};
use chrono::{DateTime, Utc};
use notify::{Event, RecommendedWatcher, RecursiveMode, Watcher};
use orbit_protocol::MeshScope;
use tracing::{debug, warn};
use uuid::Uuid;

use crate::DaemonRuntime;

/// Filename inside `$ORBIT_HOME` storing the host's persisted 256-bit WS pairing secret (`0600`).
pub const PAIRING_SECRET_FILENAME: &str = "pairing-secret";
const MIN_PAIRING_SECRET_LEN: usize = 32;

/// Maximum number of concurrently active scoped mesh tokens per daemon.
pub(crate) const MAX_ACTIVE_MESH_TOKENS: usize = 64;

/// Explicit browser/webview origins allowed to connect to local daemon `/ws` and `/mcp/agents`
/// (native Rust/CLI/mobile clients omit `Origin` and are allowed; any other `Origin` is rejected
/// with `403 Forbidden` to prevent Cross-Site WebSocket Hijacking / CSRF).
const ALLOWED_WEB_ORIGINS: &[&str] = &[
    "tauri://localhost",
    "http://tauri.localhost",
    "https://tauri.localhost",
    "http://localhost:5173",
    "http://127.0.0.1:5173",
];

fn is_valid_pairing_secret(raw: &str) -> bool {
    raw.len() >= MIN_PAIRING_SECRET_LEN
        && !raw
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
}

#[cfg(unix)]
pub(crate) fn enforce_unix_permissions(path: &Path, mode: u32) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
}

pub(crate) fn ensure_private_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    enforce_unix_permissions(dir, 0o700)?;
    #[cfg(windows)]
    crate::platform::harden_private_dir(dir)?;
    Ok(())
}

fn write_temp_secret_file_0600_inner(
    home_dir: &Path,
    secret: &str,
    dir_already_hardened: bool,
) -> std::io::Result<PathBuf> {
    use std::io::Write;
    if dir_already_hardened {
        crate::platform::reject_link_or_reparse_point(home_dir)?;
    } else {
        crate::platform::ensure_private_dir_hardened(home_dir)?;
    }
    let tmp_path = home_dir.join(format!(
        ".{PAIRING_SECRET_FILENAME}.tmp.{}",
        Uuid::new_v4().simple()
    ));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&tmp_path)?;
    if let Err(err) = crate::platform::harden_private_file(&tmp_path)
        .and_then(|()| file.write_all(secret.as_bytes()))
        .and_then(|()| file.sync_all())
    {
        drop(file);
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    drop(file);
    Ok(tmp_path)
}

fn write_temp_secret_file_0600(home_dir: &Path, secret: &str) -> std::io::Result<PathBuf> {
    write_temp_secret_file_0600_inner(home_dir, secret, false)
}

pub(crate) fn read_pairing_secret_strict(home_dir: &Path) -> anyhow::Result<String> {
    let secret_path = home_dir.join(PAIRING_SECRET_FILENAME);
    let raw = std::fs::read_to_string(&secret_path).map_err(|e| {
        anyhow::anyhow!(
            "failed to read persisted pairing secret at {}: {e}",
            secret_path.display()
        )
    })?;
    let trimmed = raw.trim();
    if is_valid_pairing_secret(trimmed) {
        Ok(trimmed.to_string())
    } else {
        anyhow::bail!(
            "persisted pairing secret at {} is malformed (fail-closed)",
            secret_path.display()
        )
    }
}

/// Read the persisted pairing secret from `$ORBIT_HOME/pairing-secret` without creating it.
pub fn read_pairing_secret(home_dir: &Path) -> Option<String> {
    let secret_path = home_dir.join(PAIRING_SECRET_FILENAME);
    if !secret_path.is_file() {
        return None;
    }
    let raw = std::fs::read_to_string(&secret_path).ok()?;
    let trimmed = raw.trim();
    if is_valid_pairing_secret(trimmed) {
        Some(trimmed.to_string())
    } else {
        None
    }
}

/// Load or atomically initialize the 256-bit host pairing secret (`$ORBIT_HOME/pairing-secret`, mode `0600`).
///
/// Always writes the complete secret to a `0600` temp file (`create_new` + `write_all` + `sync_all`)
/// and publishes atomically via `hard_link` so concurrent first-time boots converge on a single
/// secret with zero partial-write or world-readable window. Fails closed on corrupt/unreadable
/// files or permission-hardening failures.
pub fn load_or_create_pairing_secret(home_dir: &Path) -> anyhow::Result<String> {
    load_or_create_pairing_secret_with_hardened(home_dir, false, false)
}

pub(crate) fn load_or_create_pairing_secret_with_hardened(
    home_dir: &Path,
    dir_hardened: bool,
    file_hardened: bool,
) -> anyhow::Result<String> {
    let secret_path = home_dir.join(PAIRING_SECRET_FILENAME);
    crate::platform::reject_link_or_reparse_point(&secret_path)?;
    if secret_path.try_exists()? {
        match (dir_hardened, file_hardened) {
            (false, false) => {
                crate::platform::reject_link_or_reparse_point(home_dir)?;
                orbit_shim::harden_private_paths(&[(home_dir, true), (&secret_path, false)])?;
            }
            (false, true) => crate::platform::harden_private_dir(home_dir)?,
            (true, false) => crate::platform::harden_private_file(&secret_path)?,
            (true, true) => {}
        }
        return read_pairing_secret_strict(home_dir);
    }

    let generated = orbit_crypto::generate_pairing_secret();
    let tmp_path = write_temp_secret_file_0600_inner(home_dir, &generated, dir_hardened)?;
    let link_res = std::fs::hard_link(&tmp_path, &secret_path);
    let _ = std::fs::remove_file(&tmp_path);
    match link_res {
        Ok(()) => Ok(generated),
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {
            crate::platform::harden_private_file(&secret_path)?;
            read_pairing_secret_strict(home_dir)
        }
        Err(err) => Err(err.into()),
    }
}

/// Generate a fresh 32-byte CSPRNG URL-safe base64 pairing secret and atomically replace
/// `$ORBIT_HOME/pairing-secret` (`0600`) via temp-file + rename (never truncating in place).
pub fn rotate_pairing_secret(home_dir: &Path) -> anyhow::Result<String> {
    let generated = orbit_crypto::generate_pairing_secret();
    let tmp_path = write_temp_secret_file_0600(home_dir, &generated)?;
    let target = home_dir.join(PAIRING_SECRET_FILENAME);
    if let Err(err) = crate::platform::reject_link_or_reparse_point(&target)
        .and_then(|()| crate::platform::atomic_replace_file(&tmp_path, &target))
    {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err.into());
    }
    Ok(generated)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct SecretFileStamp {
    modified: Option<SystemTime>,
    len: u64,
    #[cfg(unix)]
    ino: u64,
}

fn stat_secret_file(path: &Path) -> Option<SecretFileStamp> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    #[cfg(unix)]
    let ino = {
        use std::os::unix::fs::MetadataExt;
        meta.ino()
    };
    Some(SecretFileStamp {
        modified: meta.modified().ok(),
        len: meta.len(),
        #[cfg(unix)]
        ino,
    })
}

/// In-memory cache of `$ORBIT_HOME/pairing-secret` eliminating per-WS-frame file reads and
/// 1-second per-client polling timers while staying 100% fail-closed on rotation, corruption,
/// or external file deletion.
pub(crate) struct PairingSecretCache {
    home_dir: PathBuf,
    secret: StdRwLock<Option<String>>,
    stamp: StdMutex<Option<SecretFileStamp>>,
}

impl PairingSecretCache {
    pub(crate) fn new(home_dir: PathBuf, initial: String) -> Self {
        let stamp = stat_secret_file(&home_dir.join(PAIRING_SECRET_FILENAME));
        Self {
            home_dir,
            secret: StdRwLock::new(Some(initial)),
            stamp: StdMutex::new(stamp),
        }
    }

    /// Lock-free-fast read of the cached active pairing secret (zero syscalls / zero disk I/O).
    /// Used on the per-WS-frame hot path and event-driven revocation callbacks.
    pub(crate) fn active_cached(&self) -> Option<String> {
        self.secret.read().ok().and_then(|g| g.clone())
    }

    /// Constant-time check whether `candidate` matches the cached active pairing secret
    /// without allocating or touching disk.
    pub(crate) fn is_current_cached(&self, candidate: &str) -> bool {
        if candidate.is_empty() {
            return false;
        }
        let Ok(guard) = self.secret.read() else {
            return false;
        };
        guard
            .as_deref()
            .is_some_and(|cur| orbit_crypto::constant_time_eq(cur.as_bytes(), candidate.as_bytes()))
    }

    /// Update the cache atomically after an in-process rotation.
    pub(crate) fn set_rotated(&self, new_secret: String) {
        let new_stamp = stat_secret_file(&self.home_dir.join(PAIRING_SECRET_FILENAME));
        if let Ok(mut st) = self.stamp.lock() {
            *st = new_stamp;
        }
        if let Ok(mut sec) = self.secret.write() {
            *sec = Some(new_secret);
        }
    }

    /// Refresh the cache from disk ONLY when `stat()` shows the file disappeared or its
    /// `(mtime, len, ino)` changed. Returns `(current_secret, changed)`.
    ///
    /// Used on connection handshakes (`/ws`, `/ws/e2ee`, `/metrics`), direct `active_pairing_secret()`
    /// queries, and `notify` file-watcher callbacks so external writes/deletions fail closed immediately.
    pub(crate) fn refresh_if_disk_changed(&self) -> (Option<String>, bool) {
        let path = self.home_dir.join(PAIRING_SECRET_FILENAME);
        let cur_stamp = stat_secret_file(&path);
        let mut stamp_guard = match self.stamp.lock() {
            Ok(g) => g,
            Err(_) => return (None, false),
        };
        if cur_stamp == *stamp_guard && cur_stamp.is_some() {
            return (self.active_cached(), false);
        }
        let next_secret = if cur_stamp.is_some() {
            read_pairing_secret(&self.home_dir)
        } else {
            None
        };
        *stamp_guard = cur_stamp;
        let changed = match self.secret.write() {
            Ok(mut sec) => {
                let is_diff = *sec != next_secret;
                *sec = next_secret.clone();
                is_diff
            }
            Err(_) => false,
        };
        (next_secret, changed)
    }
}

/// Event broadcast whenever one or more Scoped Mesh Tokens are revoked.
#[derive(Debug, Clone)]
pub(crate) enum MeshTokenRevocationEvent {
    /// All mesh tokens were revoked (e.g., `pairing_secret` rotation).
    All,
    /// Specific token/mesh revocation occurred; connected mesh sessions should check store state.
    Scoped {
        token_id: Option<String>,
        mesh_id: Option<String>,
    },
}

/// Spawn a single lightweight daemon-wide non-recursive `notify` watcher on `$ORBIT_HOME`
/// watching only `pairing-secret` so external CLI rotations or deletions immediately update
/// [`PairingSecretCache`] and notify active sessions with 0 polling timers and 0% idle CPU.
pub(crate) fn spawn_pairing_secret_watcher(
    runtime: Arc<DaemonRuntime>,
) -> Option<RecommendedWatcher> {
    let home_dir = runtime.home_dir.clone();
    let rt_weak = Arc::downgrade(&runtime);
    let mut watcher = notify::recommended_watcher(move |res: notify::Result<Event>| {
        let Ok(ev) = res else {
            return;
        };
        let touches_secret = ev.paths.is_empty()
            || ev.paths.iter().any(|p| {
                p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|name| name == PAIRING_SECRET_FILENAME)
            });
        if !touches_secret {
            return;
        }
        let Some(rt) = rt_weak.upgrade() else {
            return;
        };
        let (_, changed) = rt.pairing_secret_cache.refresh_if_disk_changed();
        if changed {
            debug!("Detected external change to pairing-secret; notifying active sessions");
            let _ = rt.pairing_secret_rotated_tx.send(());
        }
    })
    .ok()?;

    if let Err(err) = watcher.watch(&home_dir, RecursiveMode::NonRecursive) {
        warn!(
            home = %home_dir.display(),
            error = %err,
            "Failed to attach non-recursive watcher on ORBIT_HOME for pairing-secret changes"
        );
        return None;
    }
    Some(watcher)
}

/// Enforce anti-CSWSH `Origin` validation:
/// - Missing `Origin` header -> allowed (native Rust/CLI/mobile clients).
/// - Explicit Tauri/dev `Origin` in [`ALLOWED_WEB_ORIGINS`] -> allowed.
/// - Multiple `Origin` headers or any other `Origin` -> `403 Forbidden`.
pub(crate) fn validate_request_origin(headers: &HeaderMap) -> Result<(), StatusCode> {
    let mut origins = headers.get_all(axum::http::header::ORIGIN).iter();
    let Some(first) = origins.next() else {
        return Ok(());
    };
    if origins.next().is_some() {
        return Err(StatusCode::FORBIDDEN);
    }
    let Ok(raw) = first.to_str() else {
        return Err(StatusCode::FORBIDDEN);
    };
    let origin = raw.trim();
    if ALLOWED_WEB_ORIGINS
        .iter()
        .any(|allowed| origin.eq_ignore_ascii_case(allowed))
    {
        Ok(())
    } else {
        Err(StatusCode::FORBIDDEN)
    }
}

/// Validate `Authorization: Bearer <token>` in constant time (fail-closed on empty secret or duplicate headers).
pub(crate) fn extract_bearer_token(headers: &HeaderMap) -> Option<String> {
    let mut values = headers.get_all(axum::http::header::AUTHORIZATION).iter();
    let first = values.next()?;
    if values.next().is_some() {
        return None;
    }
    let raw = first.to_str().ok()?;
    let (scheme, rest) = raw.trim().split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("bearer") {
        return None;
    }
    let provided = rest.trim();
    if provided.is_empty() {
        return None;
    }
    Some(provided.to_string())
}

pub(crate) fn verify_bearer_token(headers: &HeaderMap, expected_secret: &str) -> bool {
    if expected_secret.is_empty() {
        return false;
    }
    let Some(provided) = extract_bearer_token(headers) else {
        return false;
    };
    orbit_crypto::constant_time_eq(expected_secret.as_bytes(), provided.as_bytes())
}

#[derive(Debug, Clone)]
pub(crate) enum SessionAuth {
    Master {
        secret: String,
    },
    MeshToken {
        token_id: String,
        secret: String,
        scope: MeshScope,
        expires_at: Option<DateTime<Utc>>,
    },
}

impl SessionAuth {
    pub(crate) fn is_mesh_token(&self) -> bool {
        matches!(self, Self::MeshToken { .. })
    }

    pub(crate) fn initial_scope(&self) -> Option<MeshScope> {
        match self {
            Self::Master { .. } => None,
            Self::MeshToken { scope, .. } => Some(scope.clone()),
        }
    }

    /// Zero-syscall / zero-SQLite hot-path validation on frame arrival.
    ///
    /// For `Master`: checks the in-memory `PairingSecretCache` directly.
    /// For `MeshToken`: checks TTL + `mesh_token_revocation_gen`; only queries SQLite (via
    /// `spawn_blocking`) when a revocation event incremented the global revocation generation.
    pub(crate) async fn is_still_valid_fast(
        &self,
        runtime: &DaemonRuntime,
        last_mesh_revocation_gen: &mut u64,
    ) -> bool {
        match self {
            Self::Master { secret } => runtime.pairing_secret_cache.is_current_cached(secret),
            Self::MeshToken {
                token_id,
                secret,
                scope,
                expires_at,
                ..
            } => {
                if let Some(exp) = expires_at
                    && Utc::now() >= *exp
                {
                    return false;
                }
                let cur_gen = runtime.mesh_token_revocation_gen.load(Ordering::Acquire);
                if cur_gen == *last_mesh_revocation_gen {
                    return true;
                }
                let ok = check_mesh_token_active_async(
                    runtime,
                    token_id,
                    secret,
                    &scope.allowed_host_ids,
                )
                .await;
                if ok {
                    *last_mesh_revocation_gen = cur_gen;
                }
                ok
            }
        }
    }

    /// Authoritative async validity check (used on initial check and when a revocation broadcast arrives).
    pub(crate) async fn is_still_valid_async(&self, runtime: &DaemonRuntime) -> bool {
        match self {
            Self::Master { secret } => runtime.pairing_secret_cache.is_current_cached(secret),
            Self::MeshToken {
                token_id,
                secret,
                scope,
                expires_at,
                ..
            } => {
                if let Some(exp) = expires_at
                    && Utc::now() >= *exp
                {
                    return false;
                }
                check_mesh_token_active_async(runtime, token_id, secret, &scope.allowed_host_ids)
                    .await
            }
        }
    }
}

async fn check_mesh_token_active_async(
    runtime: &DaemonRuntime,
    token_id: &str,
    secret: &str,
    allowed_host_ids: &[String],
) -> bool {
    let store = Arc::clone(&runtime.store);
    let tid = token_id.to_string();
    let sec = secret.to_string();
    let allowed = allowed_host_ids.to_vec();
    tokio::task::spawn_blocking(move || {
        store
            .is_mesh_token_active_matching_scope(&tid, &sec, &allowed, Utc::now())
            .unwrap_or(false)
    })
    .await
    .unwrap_or(false)
}

/// Purely event-driven session revocation supervisor (ZERO 1-second timers, ZERO per-client polling).
///
/// Wakes instantaneously on:
/// - `pairing_secret_rotated_tx` (in-process rotation or external `pairing-secret` file change)
/// - `mesh_token_revoked_tx` (`RevokeMeshToken` / `IssueMeshToken` replacement / `rotate_pairing_secret`)
/// - Exact `sleep_until(expires_at)` if a `MeshToken` has an expiry timestamp
pub(crate) async fn wait_for_session_revocation(runtime: Arc<DaemonRuntime>, auth: SessionAuth) {
    let mut secret_rot_rx = runtime.pairing_secret_rotated_tx.subscribe();
    let mut mesh_rev_rx = runtime.mesh_token_revoked_tx.subscribe();

    if !auth.is_still_valid_async(&runtime).await {
        return;
    }

    match &auth {
        SessionAuth::Master { .. } => loop {
            match secret_rot_rx.recv().await {
                Ok(()) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                    if !auth.is_still_valid_async(&runtime).await {
                        return;
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
            }
        },
        SessionAuth::MeshToken {
            token_id,
            scope,
            expires_at,
            ..
        } => {
            let expiry_sleep = async {
                match *expires_at {
                    Some(exp) => {
                        let delay = (exp - Utc::now()).to_std().unwrap_or(Duration::ZERO);
                        if !delay.is_zero() {
                            tokio::time::sleep(delay).await;
                        }
                    }
                    None => std::future::pending::<()>().await,
                }
            };
            tokio::pin!(expiry_sleep);

            loop {
                tokio::select! {
                    res = secret_rot_rx.recv() => {
                        match res {
                            Ok(()) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                                if !auth.is_still_valid_async(&runtime).await {
                                    return;
                                }
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                        }
                    }
                    res = mesh_rev_rx.recv() => {
                        match res {
                            Ok(MeshTokenRevocationEvent::All) => return,
                            Ok(MeshTokenRevocationEvent::Scoped {
                                token_id: ref rev_tid,
                                mesh_id: ref rev_mid,
                            }) => {
                                let maybe_matches = rev_tid
                                    .as_deref()
                                    .is_none_or(|t| t == token_id.as_str())
                                    && rev_mid
                                        .as_deref()
                                        .is_none_or(|m| m == scope.mesh_id.as_str());
                                if maybe_matches && !auth.is_still_valid_async(&runtime).await {
                                    return;
                                }
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                                if !auth.is_still_valid_async(&runtime).await {
                                    return;
                                }
                            }
                            Err(tokio::sync::broadcast::error::RecvError::Closed) => return,
                        }
                    }
                    () = &mut expiry_sleep => {
                        return;
                    }
                }
            }
        }
    }
}
