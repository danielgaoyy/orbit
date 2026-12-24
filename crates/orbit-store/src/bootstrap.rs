//! Advisory cross-process database locking and crash-safe SQLite online backup seeding.
//!
//! Used by desktop clients (`apps/macos`, future native desktop surfaces) to guarantee:
//! 1. At most one desktop core opens a given SQLite database file as a writer at a time
//!    (preventing concurrent outbox drains, cloud-sync races, and schema migration collisions).
//! 2. First-launch beta/GA migration from a legacy unkeyed database (`desktop-client.sqlite`)
//!    into a dedicated keyed database (`macos-client.sqlite`) happens atomically via SQLite's
//!    online backup API without writing to the legacy source's tables or installing encryption
//!    triggers on it (note: SQLite's read-only WAL open may still create/map `src-shm`).

use std::ffi::OsString;
use std::fs::{File, OpenOptions, TryLockError};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use rusqlite::{Connection, OpenFlags, OptionalExtension};
use zeroize::Zeroizing;

use crate::{StoreError, secrets};

/// Options controlling how [`crate::OrbitStore::open_with_options`] opens or seeds a SQLite file.
#[derive(Default, Clone)]
pub struct OrbitStoreOpenOptions {
    /// Optional 32-byte master key for column-level AES-GCM secret encryption.
    ///
    /// Note: enrolling a database with a master key is **one-way**; subsequent unkeyed opens of
    /// that same file will fail with [`StoreError::MasterKeyRequired`].
    pub master_key: Option<Zeroizing<[u8; 32]>>,
    /// Acquire a non-blocking exclusive OS advisory lock (`<db_path>.lock`) for the entire
    /// lifetime of the [`crate::OrbitStore`] handle.
    pub require_exclusive_lock: bool,
    /// Optional bounded retry window when acquiring the exclusive advisory lock (useful on rapid
    /// relaunch while a previous process is finishing WAL shutdown). `None` fails immediately.
    pub lock_retry_timeout: Option<Duration>,
    /// Optional legacy source SQLite file used to seed the target database on first launch via
    /// SQLite's online backup API when the target file does not yet exist (or is 0 bytes).
    /// Never writes rows or triggers into `src`.
    pub backup_seed_from: Option<PathBuf>,
    /// Optional override for the number of pooled read-only WAL connections (`None` uses the
    /// platform default `READ_POOL_SIZE`). Clamped to `1..=8`.
    pub read_pool_size: Option<usize>,
    /// Optional override for per-connection SQLite page cache ceiling in KiB (`PRAGMA cache_size = -N`;
    /// `None` uses the platform default `SQLITE_CACHE_SIZE_KIB`). Clamped to `512..=64_000`.
    pub cache_size_kib: Option<i64>,
}

impl std::fmt::Debug for OrbitStoreOpenOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OrbitStoreOpenOptions")
            .field("has_master_key", &self.master_key.is_some())
            .field("require_exclusive_lock", &self.require_exclusive_lock)
            .field("lock_retry_timeout", &self.lock_retry_timeout)
            .field("backup_seed_from", &self.backup_seed_from)
            .field("read_pool_size", &self.read_pool_size)
            .field("cache_size_kib", &self.cache_size_kib)
            .finish()
    }
}

/// RAII handle holding an exclusive OS advisory file lock (`flock` on Unix, `LockFileEx` on
/// Windows) on `<db_path>.lock`.
///
/// The `.lock` file is intentionally **never unlinked on drop**: unlinking a `flock` lock file
/// introduces a classic inode race where two concurrent openers acquire locks on different inodes.
pub struct OrbitDbLock {
    _file: File,
    path: PathBuf,
}

impl std::fmt::Debug for OrbitDbLock {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OrbitDbLock")
            .field("path", &self.path)
            .finish()
    }
}

impl OrbitDbLock {
    /// Compute the canonical advisory lock path for a given SQLite database path.
    pub fn lock_path_for(db_path: &Path) -> PathBuf {
        let mut raw: OsString = db_path.as_os_str().to_os_string();
        raw.push(".lock");
        PathBuf::from(raw)
    }

    /// Attempt to acquire a non-blocking exclusive advisory lock for `db_path`.
    ///
    /// Returns [`StoreError::DatabaseLocked`] if another process or handle holds the lock.
    pub fn try_acquire(db_path: &Path) -> Result<Self, StoreError> {
        Self::try_acquire_with_timeout(db_path, None)
    }

    /// Attempt to acquire an exclusive advisory lock for `db_path`, optionally retrying with short
    /// backoff up to `retry_timeout` before returning [`StoreError::DatabaseLocked`].
    pub fn try_acquire_with_timeout(
        db_path: &Path,
        retry_timeout: Option<Duration>,
    ) -> Result<Self, StoreError> {
        reject_special_sqlite_path(db_path)?;
        let lock_path = Self::lock_path_for(db_path);
        ensure_parent_dir_hardened(&lock_path)?;
        reject_symlink(&lock_path)?;

        let file = open_private_rw_file(&lock_path)?;
        verify_opened_file_not_symlink_and_harden(&file, &lock_path)?;

        let deadline = retry_timeout.map(|d| Instant::now() + d);
        loop {
            match file.try_lock() {
                Ok(()) => {
                    return Ok(Self {
                        _file: file,
                        path: lock_path,
                    });
                }
                Err(TryLockError::WouldBlock) => {
                    if let Some(limit) = deadline {
                        let now = Instant::now();
                        if now < limit {
                            let step = Duration::from_millis(25).min(limit - now);
                            std::thread::sleep(step);
                            continue;
                        }
                    }
                    return Err(StoreError::DatabaseLocked(db_path.to_path_buf()));
                }
                Err(TryLockError::Error(err)) => return Err(StoreError::Io(err)),
            }
        }
    }

    pub fn lock_path(&self) -> &Path {
        &self.path
    }
}

/// Reject SQLite pseudo-paths (`:memory:` or `file:` URIs) when filesystem operations (advisory
/// locking or online backup seeding) are requested.
pub(crate) fn reject_special_sqlite_path(path: &Path) -> Result<(), StoreError> {
    let raw = path.to_string_lossy();
    if raw == ":memory:" || raw.starts_with("file:") {
        return Err(StoreError::InvalidArgument(format!(
            "advisory locking and backup seeding require a regular filesystem path, got: {raw}"
        )));
    }
    Ok(())
}

/// Read-only probe returning `true` when `db_path` exists and already contains the one-way
/// `client_master_key_check_v1` encryption verification marker.
///
/// Follows symlinks (`fs::metadata`) so standard `OrbitStore::open` preserves backward-compatible
/// symlinked database paths; callers opting into `require_exclusive_lock` or `backup_seed_from`
/// enforce strict symlink rejection separately via [`reject_symlink`].
pub fn has_master_key_marker(db_path: &Path) -> Result<bool, StoreError> {
    if !is_nonempty_file_following_symlinks(db_path)? {
        return Ok(false);
    }
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(Duration::from_millis(5000))?;
    Ok(read_master_key_marker(&conn)?.is_some())
}

fn is_nonempty_file_following_symlinks(path: &Path) -> Result<bool, StoreError> {
    match std::fs::metadata(path) {
        Ok(meta) => Ok(meta.is_file() && meta.len() > 0),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(StoreError::Io(err)),
    }
}

fn is_nonempty_regular_file(path: &Path) -> Result<bool, StoreError> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(StoreError::InvalidArgument(format!(
                    "refusing to open symlink path: {}",
                    path.display()
                )));
            }
            Ok(meta.is_file() && meta.len() > 0)
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(err) => Err(StoreError::Io(err)),
    }
}

fn read_master_key_marker(conn: &Connection) -> Result<Option<String>, StoreError> {
    let has_table: bool = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='client_kv' LIMIT 1",
            [],
            |_| Ok(true),
        )
        .optional()?
        .unwrap_or(false);
    if !has_table {
        return Ok(None);
    }
    let marker: Option<String> = conn
        .query_row(
            "SELECT value_json FROM client_kv WHERE key=?1",
            [secrets::CHECK_KEY],
            |r| r.get(0),
        )
        .optional()?;
    Ok(marker)
}

/// RAII cleanup guard removing temporary SQLite seed files and any sidecars on early return.
struct TempSeedGuard {
    path: PathBuf,
    armed: bool,
}

impl TempSeedGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TempSeedGuard {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        remove_file_and_sqlite_sidecars(&self.path);
    }
}

fn remove_file_and_sqlite_sidecars(path: &Path) {
    let _ = std::fs::remove_file(path);
    remove_sqlite_sidecars(path);
}

fn remove_sqlite_sidecars(path: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut s = path.as_os_str().to_os_string();
        s.push(suffix);
        let _ = std::fs::remove_file(PathBuf::from(s));
    }
}

/// Atomically seed `dst` from `src` via SQLite's online backup API if `dst` does not yet exist
/// (or is a 0-byte empty placeholder).
///
/// - Opens `src` strictly `SQLITE_OPEN_READ_ONLY` (never modifies source rows or installs triggers).
/// - Uses a single-step `backup.step(-1)` snapshot so live WAL writers on `src` never cause an
///   unbounded backup restart loop.
/// - Clears `client_pending_outbox` inside the temporary copy so two apps never double-drain
///   queued commands.
/// - Verifies `PRAGMA journal_mode = DELETE`, `PRAGMA quick_check` (`"ok"`), and explicit
///   `tmp_conn.close()` before publishing via non-overwriting `hard_link` + unlink.
/// - Returns [`StoreError::SeedFailed`] for corrupt/unreadable sources (preserving
///   [`StoreError::InvalidArgument`] for explicit master-key mismatches).
pub(crate) fn seed_database_via_online_backup(
    src: &Path,
    dst: &Path,
    master_key: Option<&Zeroizing<[u8; 32]>>,
    already_locked: bool,
    lock_retry_timeout: Option<Duration>,
) -> Result<bool, StoreError> {
    reject_special_sqlite_path(src)?;
    reject_special_sqlite_path(dst)?;

    // Fast path: if destination already exists and is non-empty, skip before touching any locks.
    if is_nonempty_regular_file(dst)? {
        return Ok(false);
    }
    if !src.exists() {
        return Ok(false);
    }
    reject_symlink(src)?;
    if !src.is_file() {
        return Err(StoreError::InvalidArgument(format!(
            "backup seed source is not a regular file: {}",
            src.display()
        )));
    }
    ensure_parent_dir_hardened(dst)?;

    // Serialize concurrent seeders even if the caller did not request a persistent exclusive lock.
    let _temp_lock = if already_locked {
        None
    } else {
        Some(OrbitDbLock::try_acquire_with_timeout(
            dst,
            lock_retry_timeout,
        )?)
    };

    // Re-check destination under lock (treating a 0-byte file as absent).
    if is_nonempty_regular_file(dst)? {
        return Ok(false);
    }
    if paths_refer_to_same_target(src, dst) {
        return Ok(false);
    }

    let seed_err = |detail: String| StoreError::SeedFailed {
        source_path: src.to_path_buf(),
        detail,
    };

    let src_conn = Connection::open_with_flags(
        src,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| seed_err(format!("failed to open source database read-only: {e}")))?;
    src_conn
        .busy_timeout(Duration::from_millis(5000))
        .map_err(|e| {
            seed_err(format!(
                "failed to set busy timeout on source database: {e}"
            ))
        })?;

    // If the source DB is already keyed, verify the supplied master_key before copying.
    // Key mismatch remains a hard InvalidArgument error (distinct from corrupt/unreadable source).
    if let Some(marker) = read_master_key_marker(&src_conn).map_err(|e| {
        seed_err(format!(
            "failed to inspect source database header/schema: {e}"
        ))
    })? {
        let envelope = secrets::SecretEnvelope(master_key.cloned());
        envelope.verify_marker(&marker)?;
    }

    let mut tmp_name = dst.as_os_str().to_os_string();
    tmp_name.push(format!(
        ".seed.{}.{}.tmp",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let tmp_path = PathBuf::from(tmp_name);
    let mut guard = TempSeedGuard::new(tmp_path.clone());

    // Pre-create staging file with private permissions before SQLite opens it.
    {
        let file = open_private_create_new(&tmp_path)
            .map_err(|e| seed_err(format!("failed to create staging file: {e}")))?;
        verify_opened_file_not_symlink_and_harden(&file, &tmp_path)
            .map_err(|e| seed_err(format!("failed to harden staging file: {e}")))?;
    }

    {
        let mut tmp_conn = Connection::open(&tmp_path)
            .map_err(|e| seed_err(format!("failed to open staging database: {e}")))?;
        tmp_conn
            .busy_timeout(Duration::from_millis(5000))
            .map_err(|e| seed_err(format!("failed to configure staging database: {e}")))?;
        {
            // Single-step snapshot (`-1`): reads one consistent WAL snapshot without looping
            // forever if another live process (e.g. Tauri) is concurrently writing to `src`.
            let backup = rusqlite::backup::Backup::new(&src_conn, &mut tmp_conn)
                .map_err(|e| seed_err(format!("failed to initialize online backup: {e}")))?;
            backup
                .step(-1)
                .map_err(|e| seed_err(format!("online backup step failed: {e}")))?;
        }

        // Clear pending outbox rows in the copy so legacy and new clients never double-drain
        // queued commands.
        let has_outbox: bool = tmp_conn
            .query_row(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='client_pending_outbox' LIMIT 1",
                [],
                |_| Ok(true),
            )
            .optional()
            .map_err(|e| seed_err(format!("failed to inspect outbox table in copy: {e}")))?
            .unwrap_or(false);
        if has_outbox {
            tmp_conn
                .execute("DELETE FROM client_pending_outbox", [])
                .map_err(|e| seed_err(format!("failed to clear copied pending outbox: {e}")))?;
        }

        // Collapse WAL into a self-contained single file and verify structural integrity BEFORE
        // publishing to `dst`.
        let journal_mode: String = tmp_conn
            .query_row("PRAGMA journal_mode = DELETE;", [], |r| r.get(0))
            .map_err(|e| seed_err(format!("failed to switch copy journal_mode to DELETE: {e}")))?;
        if !journal_mode.eq_ignore_ascii_case("delete") {
            return Err(seed_err(format!(
                "unexpected journal_mode after online backup: {journal_mode}"
            )));
        }

        {
            let mut stmt = tmp_conn
                .prepare("PRAGMA quick_check;")
                .map_err(|e| seed_err(format!("failed to prepare integrity check: {e}")))?;
            let results = stmt
                .query_map([], |r| r.get::<_, String>(0))
                .map_err(|e| seed_err(format!("failed to run integrity check: {e}")))?
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| seed_err(format!("integrity check read failed: {e}")))?;
            if results.is_empty() || !results.iter().all(|row| row.eq_ignore_ascii_case("ok")) {
                return Err(seed_err(format!(
                    "source database failed integrity quick_check: {}",
                    results.join("; ")
                )));
            }
        }

        tmp_conn
            .close()
            .map_err(|(_, e)| seed_err(format!("failed to close staging database cleanly: {e}")))?;
    }
    drop(src_conn);

    // Under lock, scrub any orphaned `dst` sidecars or 0-byte placeholder so SQLite never replays
    // stale WAL frames onto the freshly seeded file.
    if dst.exists() && !is_nonempty_regular_file(dst)? {
        std::fs::remove_file(dst)
            .map_err(|e| seed_err(format!("failed to remove 0-byte placeholder: {e}")))?;
    }
    remove_sqlite_sidecars(dst);

    // Publish without clobbering a concurrently created destination file: `hard_link` fails with
    // `AlreadyExists` if `dst` appeared concurrently, falling back to `rename` only on filesystems
    // that do not support hard links.
    match std::fs::hard_link(&tmp_path, dst) {
        Ok(()) => {
            let _ = std::fs::remove_file(&tmp_path);
            guard.disarm();
        }
        Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {
            // Another opener published `dst` concurrently; leave it intact and discard our temp.
            return Ok(false);
        }
        Err(err)
            if matches!(
                err.kind(),
                std::io::ErrorKind::Unsupported | std::io::ErrorKind::CrossesDevices
            ) =>
        {
            if is_nonempty_regular_file(dst)? {
                return Ok(false);
            }
            std::fs::rename(&tmp_path, dst)
                .map_err(|e| seed_err(format!("failed to publish seeded database: {e}")))?;
            guard.disarm();
        }
        Err(err) => {
            return Err(seed_err(format!(
                "failed to link seeded database into place: {err}"
            )));
        }
    }

    // Best-effort directory fsync on Unix to persist the new directory entry.
    sync_parent_dir(dst);
    Ok(true)
}

fn sync_parent_dir(path: &Path) {
    #[cfg(unix)]
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty())
        && let Ok(dir) = File::open(parent)
    {
        let _ = dir.sync_all();
    }
    #[cfg(not(unix))]
    let _ = path;
}

fn paths_refer_to_same_target(src: &Path, dst: &Path) -> bool {
    if src == dst {
        return true;
    }
    if let (Ok(c_src), Some(dst_parent), Some(dst_name)) =
        (std::fs::canonicalize(src), dst.parent(), dst.file_name())
        && let Ok(c_parent) = std::fs::canonicalize(dst_parent)
    {
        return c_src == c_parent.join(dst_name);
    }
    false
}

fn ensure_parent_dir_hardened(path: &Path) -> Result<(), StoreError> {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        #[cfg(windows)]
        orbit_shim::reject_if_symlink(parent)?;
        #[cfg(windows)]
        let created_parent = !parent.try_exists()?;
        std::fs::create_dir_all(parent)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if crate::migrations::is_under_orbit_home(parent) {
                std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
            }
        }
        #[cfg(windows)]
        {
            if created_parent || crate::migrations::is_under_orbit_home(parent) {
                orbit_shim::harden_private_dir(parent)?;
            }
        }
    }
    Ok(())
}

pub(crate) fn reject_symlink(path: &Path) -> Result<(), StoreError> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(StoreError::InvalidArgument(format!(
            "refusing to open symlink path: {}",
            path.display()
        ))),
        Ok(_) => Ok(()),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(StoreError::Io(err)),
    }
}

fn open_private_rw_file(path: &Path) -> Result<File, StoreError> {
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    Ok(opts.open(path)?)
}

fn open_private_create_new(path: &Path) -> Result<File, StoreError> {
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    Ok(opts.open(path)?)
}

fn verify_opened_file_not_symlink_and_harden(file: &File, path: &Path) -> Result<(), StoreError> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let path_meta = std::fs::symlink_metadata(path)?;
        if path_meta.file_type().is_symlink() {
            return Err(StoreError::InvalidArgument(format!(
                "refusing to open symlink path: {}",
                path.display()
            )));
        }
        let fd_meta = file.metadata()?;
        if fd_meta.dev() != path_meta.dev() || fd_meta.ino() != path_meta.ino() {
            return Err(StoreError::InvalidArgument(format!(
                "path changed concurrently while opening: {}",
                path.display()
            )));
        }
        file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
    }
    #[cfg(windows)]
    {
        let _ = file;
        orbit_shim::reject_if_symlink(path)?;
        if path.try_exists()? {
            orbit_shim::harden_private_paths(&[(path, false)])?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{OrbitStore, StoredHostProfile};

    struct TempDirGuard(PathBuf);
    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn temp_dir(prefix: &str) -> TempDirGuard {
        let dir = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).expect("create temp dir");
        TempDirGuard(dir)
    }

    fn sample_host(id: &str, secret: &str) -> StoredHostProfile {
        StoredHostProfile {
            host_id: id.into(),
            display_name: format!("Host {id}"),
            daemon_pubkey_b64: format!("pk-{id}"),
            direct_endpoints: vec!["ws://127.0.0.1:6868/ws".into()],
            relay_url: Some("wss://relay.example.com".into()),
            pairing_secret: secret.into(),
            mesh_participate: true,
            meta: Default::default(),
        }
    }

    #[test]
    fn options_debug_redacts_master_key_bytes() {
        let opts = OrbitStoreOpenOptions {
            master_key: Some(Zeroizing::new([0xABu8; 32])),
            require_exclusive_lock: true,
            lock_retry_timeout: Some(Duration::from_millis(250)),
            backup_seed_from: None,
            ..Default::default()
        };
        let rendered = format!("{opts:?}");
        assert!(rendered.contains("has_master_key: true"));
        assert!(!rendered.contains("171"), "raw decimal key byte leaked");
        assert!(!rendered.contains("0xab"), "raw hex key byte leaked");
    }

    #[test]
    fn exclusive_lock_rejects_second_opener_and_releases_on_drop() -> Result<(), StoreError> {
        let dir = temp_dir("orbit-db-lock");
        let db_path = dir.0.join("macos-client.sqlite");

        let opts = OrbitStoreOpenOptions {
            require_exclusive_lock: true,
            ..Default::default()
        };
        let first = OrbitStore::open_with_options(&db_path, opts.clone())?;

        let err = OrbitStore::open_with_options(&db_path, opts.clone())
            .err()
            .expect("second locked open must fail");
        assert!(
            err.is_database_locked(),
            "expected DatabaseLocked, got {err:?}"
        );

        drop(first);

        let reopened = OrbitStore::open_with_options(&db_path, opts)?;
        assert_eq!(reopened.db_path(), Some(db_path.as_path()));
        Ok(())
    }

    #[test]
    fn online_backup_seed_encrypts_copy_clears_outbox_scrubs_plaintext_and_preserves_legacy()
    -> Result<(), StoreError> {
        let dir = temp_dir("orbit-db-seed");
        let legacy_path = dir.0.join("desktop-client.sqlite");
        let macos_path = dir.0.join("macos-client.sqlite");

        let secret = "legacy-ultra-secret-pairing-token-987654";
        let legacy = OrbitStore::open(&legacy_path)?;
        legacy.upsert_client_host(&sample_host("host-legacy", secret))?;
        legacy.enqueue_pending_outbox("host-legacy", "{\"cmd\":\"pending-before-seed\"}")?;
        assert!(!has_master_key_marker(&legacy_path)?);

        let macos_key = Zeroizing::new([42u8; 32]);
        let macos = OrbitStore::open_with_options(
            &macos_path,
            OrbitStoreOpenOptions {
                master_key: Some(macos_key.clone()),
                require_exclusive_lock: true,
                lock_retry_timeout: None,
                backup_seed_from: Some(legacy_path.clone()),
                ..Default::default()
            },
        )?;

        // Seeded copy decrypts hosts properly, clears copied outbox, and installs key marker.
        assert!(has_master_key_marker(&macos_path)?);
        let copied_hosts = macos.list_client_hosts()?;
        assert_eq!(copied_hosts.len(), 1);
        assert_eq!(copied_hosts[0].pairing_secret, secret);
        assert!(
            macos.list_pending_outbox("host-legacy")?.is_empty(),
            "copied client_pending_outbox must be cleared to prevent double-draining"
        );

        // Legacy source was NEVER mutated and still holds its outbox + plaintext host.
        assert!(!has_master_key_marker(&legacy_path)?);
        assert_eq!(legacy.list_pending_outbox("host-legacy")?.len(), 1);
        drop(legacy);
        let legacy_reopened = OrbitStore::open(&legacy_path)?;
        assert_eq!(
            legacy_reopened.list_client_hosts()?[0].pairing_secret,
            secret
        );

        // Unkeyed open of macos copy fails fast with MasterKeyRequired without mutating DB.
        drop(macos);
        let raw_bytes = std::fs::read(&macos_path)?;
        assert!(
            !raw_bytes
                .windows(secret.len())
                .any(|w| w == secret.as_bytes()),
            "plaintext secret must be scrubbed from freed pages after enrollment VACUUM"
        );

        let unkeyed_err = OrbitStore::open(&macos_path)
            .err()
            .expect("unkeyed open of keyed DB must fail");
        assert!(
            unkeyed_err.is_master_key_required(),
            "expected MasterKeyRequired, got {unkeyed_err:?}"
        );

        let macos_reopened = OrbitStore::open_with_options(
            &macos_path,
            OrbitStoreOpenOptions {
                master_key: Some(macos_key),
                require_exclusive_lock: true,
                lock_retry_timeout: None,
                backup_seed_from: Some(legacy_path),
                ..Default::default()
            },
        )?;
        assert_eq!(macos_reopened.list_client_hosts()?.len(), 1);
        Ok(())
    }

    #[test]
    fn online_backup_completes_under_active_concurrent_writer() -> Result<(), StoreError> {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};

        let dir = temp_dir("orbit-db-live-writer");
        let src_path = dir.0.join("live-src.sqlite");
        let dst_path = dir.0.join("live-dst.sqlite");

        let src = Arc::new(OrbitStore::open(&src_path)?);
        src.upsert_client_host(&sample_host("host-initial", "init-sec"))?;

        let stop = Arc::new(AtomicBool::new(false));
        let stop_writer = Arc::clone(&stop);
        let src_writer = Arc::clone(&src);
        let writer = std::thread::spawn(move || {
            let mut i = 0u64;
            while !stop_writer.load(Ordering::Relaxed) {
                let _ = src_writer.set_client_kv("writer_tick", &i.to_string(), i as i64);
                i = i.saturating_add(1);
                std::thread::sleep(Duration::from_millis(2));
            }
        });

        let dst = OrbitStore::open_with_options(
            &dst_path,
            OrbitStoreOpenOptions {
                master_key: Some(Zeroizing::new([7u8; 32])),
                require_exclusive_lock: true,
                lock_retry_timeout: None,
                backup_seed_from: Some(src_path),
                ..Default::default()
            },
        )?;
        stop.store(true, Ordering::Relaxed);
        let _ = writer.join();

        assert!(
            dst.list_client_hosts()?
                .iter()
                .any(|h| h.host_id == "host-initial")
        );
        Ok(())
    }

    #[test]
    fn seed_cleans_stale_dst_sidecars_and_zero_byte_placeholder_without_overwriting_existing_dst()
    -> Result<(), StoreError> {
        let dir = temp_dir("orbit-db-stale-sidecars");
        let src_path = dir.0.join("src.sqlite");
        let dst_path = dir.0.join("dst.sqlite");

        {
            let src = OrbitStore::open(&src_path)?;
            src.upsert_client_host(&sample_host("from-src", "src-sec"))?;
        }

        // Create a 0-byte placeholder and bogus stale WAL/SHM sidecars at dst.
        std::fs::write(&dst_path, b"")?;
        std::fs::write(dir.0.join("dst.sqlite-wal"), b"garbage-stale-wal-bytes")?;
        std::fs::write(dir.0.join("dst.sqlite-shm"), b"garbage-stale-shm-bytes")?;

        // Seed WITHOUT exclusive lock (exercises the temporary-lock seeding path too).
        let seeded = OrbitStore::open_with_options(
            &dst_path,
            OrbitStoreOpenOptions {
                master_key: None,
                require_exclusive_lock: false,
                lock_retry_timeout: None,
                backup_seed_from: Some(src_path.clone()),
                ..Default::default()
            },
        )?;
        assert_eq!(seeded.list_client_hosts()?[0].host_id, "from-src");
        seeded.upsert_client_host(&sample_host("only-in-dst", "dst-sec"))?;
        drop(seeded);

        // Subsequent open with seed must NEVER overwrite existing non-empty dst.
        let reopened = OrbitStore::open_with_options(
            &dst_path,
            OrbitStoreOpenOptions {
                master_key: None,
                require_exclusive_lock: true,
                lock_retry_timeout: None,
                backup_seed_from: Some(src_path),
                ..Default::default()
            },
        )?;
        let ids: Vec<String> = reopened
            .list_client_hosts()?
            .into_iter()
            .map(|h| h.host_id)
            .collect();
        assert!(ids.contains(&"only-in-dst".to_string()));
        Ok(())
    }

    #[test]
    fn corrupt_seed_source_returns_seed_failed_and_leaves_dst_absent() -> Result<(), StoreError> {
        let dir = temp_dir("orbit-db-corrupt-src");
        let src_path = dir.0.join("corrupt.sqlite");
        let dst_path = dir.0.join("dst.sqlite");

        std::fs::write(
            &src_path,
            b"this is definitely not a valid sqlite database file!",
        )?;

        let err = OrbitStore::open_with_options(
            &dst_path,
            OrbitStoreOpenOptions {
                master_key: Some(Zeroizing::new([3u8; 32])),
                require_exclusive_lock: true,
                lock_retry_timeout: None,
                backup_seed_from: Some(src_path),
                ..Default::default()
            },
        )
        .err()
        .expect("corrupt source must return SeedFailed");
        assert!(err.is_seed_failed(), "expected SeedFailed, got {err:?}");
        assert!(
            !dst_path.exists(),
            "destination must not be created when seed source is corrupt"
        );
        Ok(())
    }

    #[test]
    fn online_backup_seed_rejects_mismatched_keyed_source_before_copying() -> Result<(), StoreError>
    {
        let dir = temp_dir("orbit-db-seed-mismatch");
        let src_path = dir.0.join("keyed-src.sqlite");
        let dst_path = dir.0.join("dst.sqlite");

        let src = OrbitStore::open_with_master_key(&src_path, Some([1u8; 32]))?;
        drop(src);
        assert!(has_master_key_marker(&src_path)?);

        let err = OrbitStore::open_with_options(
            &dst_path,
            OrbitStoreOpenOptions {
                master_key: Some(Zeroizing::new([2u8; 32])),
                require_exclusive_lock: true,
                lock_retry_timeout: None,
                backup_seed_from: Some(src_path),
                ..Default::default()
            },
        )
        .err()
        .expect("mismatched key on keyed seed source must fail");
        assert!(matches!(err, StoreError::InvalidArgument(_)));
        assert!(
            !dst_path.exists(),
            "destination file must not be created when seed source key verification fails"
        );
        Ok(())
    }

    #[test]
    fn special_memory_and_uri_paths_are_rejected_for_lock_or_seed() {
        for special in [":memory:", "file:orbit_test?mode=memory"] {
            let err = OrbitStore::open_with_options(
                special,
                OrbitStoreOpenOptions {
                    require_exclusive_lock: true,
                    ..Default::default()
                },
            )
            .err()
            .expect("special SQLite path must fail with exclusive lock");
            assert!(matches!(err, StoreError::InvalidArgument(_)));
        }
    }

    #[cfg(unix)]
    #[test]
    fn rejects_symlinked_lock_file_and_seed_source() -> Result<(), StoreError> {
        use std::os::unix::fs::symlink;

        let dir = temp_dir("orbit-db-symlink");
        let real_target = dir.0.join("real.txt");
        std::fs::write(&real_target, b"target")?;

        let db_path = dir.0.join("app.sqlite");
        let lock_link = OrbitDbLock::lock_path_for(&db_path);
        symlink(&real_target, &lock_link)?;

        let lock_err = OrbitStore::open_with_options(
            &db_path,
            OrbitStoreOpenOptions {
                require_exclusive_lock: true,
                ..Default::default()
            },
        )
        .err()
        .expect("symlinked .lock must be rejected");
        assert!(matches!(lock_err, StoreError::InvalidArgument(_)));

        let seed_link = dir.0.join("seed-link.sqlite");
        symlink(&real_target, &seed_link)?;
        let dst2 = dir.0.join("app2.sqlite");
        let seed_err = OrbitStore::open_with_options(
            &dst2,
            OrbitStoreOpenOptions {
                backup_seed_from: Some(seed_link),
                ..Default::default()
            },
        )
        .err()
        .expect("symlinked seed source must be rejected");
        assert!(matches!(seed_err, StoreError::InvalidArgument(_)));
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn unkeyed_open_follows_symlinked_db_and_still_enforces_master_key_required()
    -> Result<(), StoreError> {
        use std::os::unix::fs::symlink;

        let dir = temp_dir("orbit-db-symlink-follow");
        let real_unkeyed = dir.0.join("real-unkeyed.sqlite");
        {
            let s = OrbitStore::open(&real_unkeyed)?;
            s.set_client_kv("test_key", "\"hello\"", 1)?;
        }
        let link_unkeyed = dir.0.join("link-unkeyed.sqlite");
        symlink(&real_unkeyed, &link_unkeyed)?;

        let opened = OrbitStore::open(&link_unkeyed)?;
        assert_eq!(
            opened.get_client_kv("test_key")?.as_deref(),
            Some("\"hello\"")
        );
        drop(opened);

        // Keyed DB behind a symlink must still fail closed with MasterKeyRequired on unkeyed open.
        let real_keyed = dir.0.join("real-keyed.sqlite");
        {
            let s = OrbitStore::open_with_master_key(&real_keyed, Some([0x5Au8; 32]))?;
            drop(s);
        }
        let link_keyed = dir.0.join("link-keyed.sqlite");
        symlink(&real_keyed, &link_keyed)?;
        assert!(has_master_key_marker(&link_keyed)?);
        let err = OrbitStore::open(&link_keyed)
            .err()
            .expect("unkeyed open of symlinked keyed DB must fail");
        assert!(err.is_master_key_required(), "got {err:?}");

        // Opting into exclusive locking still rejects symlinked DB paths.
        let lock_err = OrbitStore::open_with_options(
            &link_unkeyed,
            OrbitStoreOpenOptions {
                require_exclusive_lock: true,
                ..Default::default()
            },
        )
        .err()
        .expect("exclusive lock open must reject symlinked DB path");
        assert!(matches!(lock_err, StoreError::InvalidArgument(_)));
        Ok(())
    }

    #[test]
    fn online_backup_seed_encrypts_session_token_and_guards_writes() -> Result<(), StoreError> {
        let dir = temp_dir("orbit-db-seed-session-token");
        let legacy_path = dir.0.join("desktop-client.sqlite");
        let macos_path = dir.0.join("macos-client.sqlite");

        let cloud_cfg = serde_json::json!({
            "session_token": "orb_v1_plaintext_session_secret",
            "github_access_token": "gho_legacy_token",
            "cached_key_b64": "cached_vault_key_secret",
            "auto_sync_enabled": true
        })
        .to_string();
        {
            let legacy = OrbitStore::open(&legacy_path)?;
            legacy.set_client_kv("cloud_sync_config_v1", &cloud_cfg, 100)?;
        }

        let key = [0x99u8; 32];
        {
            let seeded = OrbitStore::open_with_options(
                &macos_path,
                OrbitStoreOpenOptions {
                    master_key: Some(Zeroizing::new(key)),
                    require_exclusive_lock: true,
                    lock_retry_timeout: None,
                    backup_seed_from: Some(legacy_path.clone()),
                    ..Default::default()
                },
            )?;
            let roundtrip = seeded
                .get_client_kv("cloud_sync_config_v1")?
                .expect("cloud config present");
            let parsed: serde_json::Value = serde_json::from_str(&roundtrip).expect("json");
            assert_eq!(parsed["session_token"], "orb_v1_plaintext_session_secret");
            assert_eq!(parsed["github_access_token"], "gho_legacy_token");
            assert_eq!(parsed["cached_key_b64"], "cached_vault_key_secret");
        }

        // Raw SQLite row in seeded DB must hold encrypted ciphertext, never plaintext.
        let raw_conn = Connection::open(&macos_path)?;
        let raw_val: String = raw_conn.query_row(
            "SELECT value_json FROM client_kv WHERE key='cloud_sync_config_v1'",
            [],
            |r| r.get(0),
        )?;
        assert!(!raw_val.contains("orb_v1_plaintext_session_secret"));
        let raw_json: serde_json::Value = serde_json::from_str(&raw_val).expect("raw json");
        assert!(
            raw_json["session_token"]
                .as_str()
                .is_some_and(|s| s.starts_with("enc:v1:"))
        );
        // Trigger must abort plaintext session_token writes directly in SQLite.
        let trigger_err = raw_conn.execute(
            "UPDATE client_kv SET value_json=?1 WHERE key='cloud_sync_config_v1'",
            [r#"{"session_token":"plain_leak"}"#],
        );
        assert!(
            trigger_err.is_err(),
            "SQLite trigger must reject plaintext session_token write"
        );
        drop(raw_conn);

        // Source legacy DB remains unkeyed and intact.
        assert!(!has_master_key_marker(&legacy_path)?);
        let legacy_again = OrbitStore::open(&legacy_path)?;
        assert!(
            legacy_again
                .get_client_kv("cloud_sync_config_v1")?
                .is_some()
        );
        Ok(())
    }

    #[test]
    fn open_with_custom_client_pool_and_cache_size_applies_pragmas_and_shrink_memory()
    -> Result<(), StoreError> {
        let dir = temp_dir("orbit-db-client-pool-tuning");
        let db_path = dir.0.join("client-replica.sqlite");
        let store = OrbitStore::open_with_options(
            &db_path,
            OrbitStoreOpenOptions {
                read_pool_size: Some(2),
                cache_size_kib: Some(4_000),
                ..Default::default()
            },
        )?;

        store.set_client_kv("mem_tuning_probe", r#"{"ok":true}"#, 123)?;
        assert_eq!(
            store.get_client_kv("mem_tuning_probe")?.as_deref(),
            Some(r#"{"ok":true}"#)
        );

        let write_cache_size: i64 = {
            let conn = store.conn.lock().expect("write conn");
            conn.query_row("PRAGMA cache_size;", [], |r| r.get(0))?
        };
        assert_eq!(write_cache_size, -4_000);

        let pool = store
            .read_pool
            .as_ref()
            .expect("file-backed store has read pool");
        let avail_len = pool.avail.lock().expect("pool avail").len();
        assert_eq!(avail_len, 2);
        {
            let read_conn = pool.acquire()?;
            let read_cache_size: i64 =
                read_conn.query_row("PRAGMA cache_size;", [], |r| r.get(0))?;
            assert_eq!(read_cache_size, -4_000);
        }

        store.shrink_memory();
        store.checkpoint_passive()?;
        assert_eq!(
            store.get_client_kv("mem_tuning_probe")?.as_deref(),
            Some(r#"{"ok":true}"#)
        );
        Ok(())
    }
}
