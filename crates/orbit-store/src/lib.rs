//! SQLite (WAL mode) persistence engine for Orbit Daemon and Multi-Host Client Replica Cache.
//!
//! Replaces Paseo's scattered JSON files with ACID event-sourced timelines and `< 1ms` cursor catch-up.

pub mod artifacts;
pub mod audit_chain;
mod bootstrap;
mod client_replica;
mod control_ops;
pub mod goals;
pub mod guardian;
pub mod im_channels;
pub mod memory;
mod migrations;
pub mod orchestration;
pub mod permission_rules;
mod permissions;
mod prompt_queue;
pub mod push;
pub mod search;
mod secrets;
mod shim_recovery;
pub mod side_question;
mod timeline;
pub mod timers;
pub mod triggers;
pub mod usage;
pub mod workflows;
pub mod workspace_sync;
mod workspaces;

#[cfg(test)]
mod tests;

pub use artifacts::{
    MAX_ARTIFACT_CONTENT_BYTES, MAX_ARTIFACT_ID_LEN, MAX_ARTIFACT_REVISIONS, UpsertArtifactInput,
    validate_artifact_id,
};
pub use bootstrap::{OrbitDbLock, OrbitStoreOpenOptions, has_master_key_marker};
pub use client_replica::{
    ClientThreadPref, PendingOutboxEntry, StoredClientProject, StoredHostMeta, StoredHostProfile,
};
pub use control_ops::{
    CONTROL_OP_SUPERSEDED_PREFIX, ControlHandoffInspection, ControlHandoffReplayReport,
    ControlOpBatchItem, ControlOpDispatchClaim, ControlOpSettleOutcome,
    DurableControlSettlementRecord, StoredShimControlOperationItem, StoredShimRpcBinding,
    compute_control_op_aggregate_status,
};
pub use im_channels::StoredImChannel;
pub use orchestration::*;
pub use permission_rules::{
    PathResolutionError, canonicalize_project_cwd, resolve_path_preserving_symlinks,
};
pub use permissions::{
    PlanApprovalCommitOutcome, StoredPendingPermissionRequest, StoredResolvedPermissionRequest,
};
pub use prompt_queue::{
    ProtectiveQueueCommitOutcome, ProtectiveQueueCommitRequest, StoredDriverDeferredPrompt,
    StoredPendingPromptDispatch, StoredQueuedPrompt,
};
pub use push::{StoredPushDevice, StoredPushPreferences};
pub use search::{
    DaemonMessageSearchHit, FtsBackfillProgress, MessageSearchHit, build_fts5_match_query,
};
pub use shim_recovery::{
    ConfirmedOpenSegmentSnapshot, GAP_OPEN_SEGMENT_NONE_SENTINEL, GapOpenSegmentSnapshotState,
    REPLAY_CHECKPOINT_STATE_COMPLETED_PENDING_CLEANUP, StoredOpenStreamingSegment,
    StoredTurnFrameGap, StoredTurnReplayCheckpoint, StoredTurnReplayTailRecord, VerifiedGapDigest,
};
pub use side_question::{
    MAX_ENTRIES_PER_SIDE_THREAD, SIDE_QUESTION_RETENTION_MS, UpsertSideQuestionThreadInput,
};
pub use timeline::{ClonedTimelineOutcome, RewoundTimeline};
pub use triggers::{
    DEFAULT_RECENT_DELIVERIES_LIMIT, StoredEventTrigger, UpsertEventTriggerParams,
    mask_trigger_secret,
};
pub use usage::{
    AgentContextTelemetry, QUOTA_SAMPLES_RETENTION_MS, QuotaSampleRecord, SessionTelemetryTotals,
    TurnTimingMetrics, USAGE_LEDGER_RETENTION_MS, UsageEntryKind,
};
pub use workspace_sync::{
    AgentContextSnippet, DEFAULT_BOARD_GOAL_PLACEHOLDER, LABEL_HANDLE_ALIASES,
    ResetWorkspaceBoardOutcome, SemanticIdentityOptions, board_has_substantive_content,
    build_clean_board_markdown, extract_goal_section_from_board, upsert_board_markdown_section,
};

pub(crate) use migrations::{ColumnCache, ensure_table_column};
#[cfg(unix)]
pub(crate) use migrations::{harden_sqlite_db_and_sidecars, harden_sqlite_parent_and_precreate};
#[cfg(windows)]
pub(crate) use migrations::{
    harden_sqlite_parent_and_precreate_batched, harden_sqlite_post_open_sidecars,
};
pub(crate) use prompt_queue::{load_all_queued_prompts_grouped, load_queued_prompts_for_agent};
pub(crate) use timeline::{
    coalesce_key, find_user_prompt_by_message_id_conn, patch_agent_message_delivery_in_table,
    payload_event_type, query_coalesce_boundary_seq,
};
pub(crate) use workspaces::{
    AGENT_SELECT_COLS, WORKSPACE_SELECT_COLS, advance_agent_human_prompt_at_conn,
    load_all_foreground_started_at_ms_grouped, load_foreground_started_at_ms_conn, map_agent_row,
    map_workspace_row, sync_provider_bg_task_for_tool_call_in_tx,
    sync_turn_lifecycle_for_status_in_tx,
};

use std::ops::{Deref, DerefMut};
use std::path::Path;
use std::sync::atomic::AtomicU64;
use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::Duration;

use chrono::{DateTime, Utc};
use rusqlite::{Connection, OpenFlags};

/// Number of dedicated read-only WAL connections kept open for file-backed SQLite stores.
/// Mobile targets use a smaller pool and page-cache ceiling to stay well clear of iOS/Android
/// Jetsam/OOM limits while preserving concurrent WAL reads.
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
pub(crate) const READ_POOL_SIZE: usize = 2;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
pub(crate) const READ_POOL_SIZE: usize = 4;

/// Per-connection SQLite page cache ceiling in KiB (`PRAGMA cache_size = -N`) for the primary
/// write connection.
#[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
pub(crate) const SQLITE_CACHE_SIZE_KIB: i64 = 4_000;
#[cfg(not(any(target_os = "ios", target_os = "android", target_env = "ohos")))]
pub(crate) const SQLITE_CACHE_SIZE_KIB: i64 = 16_000;

/// Per-connection SQLite user-space page cache ceiling in KiB for pooled read-only WAL connections.
/// Because desktop/server and Android/HarmonyOS read connections already map up to 256 MiB / 32 MiB
/// directly from the OS page cache via `PRAGMA mmap_size`, keeping each reader's private heap cache
/// at 4 MiB saves up to 48 MiB of redundant `RssAnon` across the 4-reader pool.
pub(crate) const SQLITE_READ_CACHE_SIZE_KIB: i64 = 4_000;

/// Per-connection OS page-cache memory-mapped read window in bytes (`PRAGMA mmap_size`).
/// Eliminates millions of 4 KiB `pread64` syscalls on desktop/server and Android/HarmonyOS while
/// keeping `0` on iOS (avoiding background `NSFileProtection` mmap suspension hazards) and 32-bit targets.
#[cfg(all(
    target_pointer_width = "64",
    not(any(target_os = "ios", target_os = "android", target_env = "ohos"))
))]
pub(crate) const SQLITE_MMAP_SIZE_BYTES: i64 = 268_435_456; // 256 MiB
#[cfg(all(
    target_pointer_width = "64",
    any(target_os = "android", target_env = "ohos")
))]
pub(crate) const SQLITE_MMAP_SIZE_BYTES: i64 = 33_554_432; // 32 MiB
#[cfg(any(target_os = "ios", not(target_pointer_width = "64")))]
pub(crate) const SQLITE_MMAP_SIZE_BYTES: i64 = 0;

/// Bounded pool of read-only SQLite WAL connections (`PRAGMA query_only = ON`) allowing
/// concurrent readers without contending with the primary write mutex or each other.
pub(crate) struct ReadPool {
    avail: Mutex<Vec<Connection>>,
    ready: Condvar,
}

impl ReadPool {
    pub(crate) fn open_with_config(
        path: &Path,
        pool_size: usize,
        cache_size_kib: i64,
    ) -> Result<Self, StoreError> {
        let pool_size = pool_size.clamp(1, 8);
        let cache_size_kib = cache_size_kib.clamp(512, 64_000);
        let mut conns = Vec::with_capacity(pool_size);
        let pragma_sql = format!(
            "PRAGMA query_only = ON;
             PRAGMA temp_store = MEMORY;
             PRAGMA cache_size = -{cache_size_kib};
             PRAGMA mmap_size = {};",
            SQLITE_MMAP_SIZE_BYTES
        );
        for _ in 0..pool_size {
            let conn = Connection::open_with_flags(
                path,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )?;
            conn.busy_timeout(Duration::from_millis(5000))?;
            conn.execute_batch(&pragma_sql)?;
            conns.push(conn);
        }
        Ok(Self {
            avail: Mutex::new(conns),
            ready: Condvar::new(),
        })
    }

    pub(crate) fn shrink_memory(&self) {
        if let Ok(mut guard) = self.avail.lock() {
            for conn in guard.iter_mut() {
                let _ = conn.execute_batch("PRAGMA shrink_memory;");
            }
        }
    }

    pub(crate) fn acquire(&self) -> Result<ReadConnGuard<'_>, StoreError> {
        let mut guard = self.avail.lock().map_err(|_| StoreError::LockPoisoned)?;
        while guard.is_empty() {
            guard = self
                .ready
                .wait(guard)
                .map_err(|_| StoreError::LockPoisoned)?;
        }
        let conn = guard.pop().ok_or(StoreError::LockPoisoned)?;
        drop(guard);
        Ok(ReadConnGuard::Pooled {
            pool: self,
            conn: Some(conn),
        })
    }
}

/// RAII handle to either a pooled read-only WAL connection or (for `:memory:` DBs) the primary
/// connection guard. Automatically returns pooled connections to [`ReadPool`] on drop.
pub(crate) enum ReadConnGuard<'a> {
    Pooled {
        pool: &'a ReadPool,
        conn: Option<Connection>,
    },
    WriteFallback(MutexGuard<'a, Connection>),
}

impl Deref for ReadConnGuard<'_> {
    type Target = Connection;

    fn deref(&self) -> &Connection {
        match self {
            Self::Pooled { conn: Some(c), .. } => c,
            Self::Pooled { conn: None, .. } => unreachable!("ReadConnGuard deref after drop"),
            Self::WriteFallback(guard) => guard,
        }
    }
}

impl DerefMut for ReadConnGuard<'_> {
    fn deref_mut(&mut self) -> &mut Connection {
        match self {
            Self::Pooled { conn: Some(c), .. } => c,
            Self::Pooled { conn: None, .. } => unreachable!("ReadConnGuard deref_mut after drop"),
            Self::WriteFallback(guard) => guard,
        }
    }
}

impl Drop for ReadConnGuard<'_> {
    fn drop(&mut self) {
        if let Self::Pooled { pool, conn } = self
            && let Some(c) = conn.take()
        {
            match pool.avail.lock() {
                Ok(mut avail) => {
                    avail.push(c);
                    pool.ready.notify_one();
                }
                Err(poisoned) => {
                    let mut avail = poisoned.into_inner();
                    avail.push(c);
                    pool.ready.notify_one();
                }
            }
        }
    }
}

#[derive(Debug, thiserror::Error)]
pub enum StoreError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
    #[error("database is already locked by another Orbit process: {}", .0.display())]
    DatabaseLocked(std::path::PathBuf),
    #[error("database requires its platform master key to open: {}", .0.display())]
    MasterKeyRequired(std::path::PathBuf),
    #[error("failed to seed database from {}: {detail}", source_path.display())]
    SeedFailed {
        source_path: std::path::PathBuf,
        detail: String,
    },
    #[error("store mutex poisoned")]
    LockPoisoned,
}

impl StoreError {
    /// Returns `true` when this error indicates another Orbit process holds the exclusive DB lock.
    pub fn is_database_locked(&self) -> bool {
        matches!(self, Self::DatabaseLocked(_))
    }

    /// Returns `true` when opening an encrypted database failed because no master key was supplied.
    pub fn is_master_key_required(&self) -> bool {
        matches!(self, Self::MasterKeyRequired(_))
    }

    /// Returns `true` when online backup seeding from a legacy source database failed.
    pub fn is_seed_failed(&self) -> bool {
        matches!(self, Self::SeedFailed { .. })
    }

    /// Returns `true` when this error is a transient SQLite lock/busy contention error.
    pub fn is_busy(&self) -> bool {
        match self {
            Self::Sqlite(rusqlite::Error::SqliteFailure(err, _)) => matches!(
                err.code,
                rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
            ),
            Self::Sqlite(err) => {
                let msg = err.to_string().to_ascii_lowercase();
                msg.contains("database is locked") || msg.contains("database table is locked")
            }
            _ => false,
        }
    }
}

pub struct OrbitStore {
    pub(crate) audit_identity: std::sync::OnceLock<(String, ed25519_dalek::SigningKey)>,
    pub(crate) conn: Mutex<Connection>,
    pub(crate) read_pool: Option<ReadPool>,
    pub(crate) secrets: secrets::SecretEnvelope,
    pub(crate) db_path: Option<std::path::PathBuf>,
    pub(crate) control_handoff_io_lock: std::sync::Arc<Mutex<()>>,
    pub(crate) usage_write_rev: AtomicU64,
    /// Advisory exclusive lock held until the store closes. MUST remain the LAST field so `conn`
    /// and `read_pool` finish closing before the OS file lock is released.
    pub(crate) _exclusive_lock: Option<OrbitDbLock>,
}

pub(crate) fn shared_control_handoff_io_lock(db_path: Option<&Path>) -> std::sync::Arc<Mutex<()>> {
    use std::collections::HashMap;
    use std::sync::{Arc, OnceLock, Weak};

    static LOCKS: OnceLock<Mutex<HashMap<std::path::PathBuf, Weak<Mutex<()>>>>> = OnceLock::new();

    let Some(path) = db_path else {
        return Arc::new(Mutex::new(()));
    };
    let canonical_key = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let map = LOCKS.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = map.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(existing) = guard.get(&canonical_key).and_then(Weak::upgrade) {
        return existing;
    }
    if guard.len() >= 64 {
        guard.retain(|_, w| w.strong_count() > 0);
    }
    let lock = Arc::new(Mutex::new(()));
    guard.insert(canonical_key, Arc::downgrade(&lock));
    lock
}

impl OrbitStore {
    pub fn open(path: impl AsRef<Path>) -> Result<Self, StoreError> {
        Self::open_with_master_key(path, None)
    }

    pub fn open_with_master_key(
        path: impl AsRef<Path>,
        key: Option<[u8; 32]>,
    ) -> Result<Self, StoreError> {
        Self::open_with_options(
            path,
            OrbitStoreOpenOptions {
                master_key: key.map(zeroize::Zeroizing::new),
                ..Default::default()
            },
        )
    }

    pub fn open_with_options(
        path: impl AsRef<Path>,
        opts: OrbitStoreOpenOptions,
    ) -> Result<Self, StoreError> {
        let path = path.as_ref();
        if opts.require_exclusive_lock || opts.backup_seed_from.is_some() {
            bootstrap::reject_special_sqlite_path(path)?;
            bootstrap::reject_symlink(path)?;
        }

        #[cfg(windows)]
        let mut created_parent = false;
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            #[cfg(windows)]
            orbit_shim::reject_if_symlink(parent)?;
            #[cfg(windows)]
            {
                created_parent = !parent.try_exists()?;
            }
            std::fs::create_dir_all(parent)?;
        }

        let exclusive_lock = if opts.require_exclusive_lock {
            Some(OrbitDbLock::try_acquire_with_timeout(
                path,
                opts.lock_retry_timeout,
            )?)
        } else {
            None
        };

        if let Some(seed_src) = opts.backup_seed_from.as_deref() {
            let _ = bootstrap::seed_database_via_online_backup(
                seed_src,
                path,
                opts.master_key.as_ref(),
                exclusive_lock.is_some(),
                opts.lock_retry_timeout,
            )?;
        }

        // Fail closed BEFORE `Connection::open` / `PRAGMA journal_mode = WAL` / DDL migrations so
        // an unkeyed opener (e.g., CLI or legacy Tauri) never mutates a keyed database file.
        if opts.master_key.is_none() && bootstrap::has_master_key_marker(path)? {
            return Err(StoreError::MasterKeyRequired(path.to_path_buf()));
        }

        #[cfg(unix)]
        harden_sqlite_parent_and_precreate(path)?;
        #[cfg(windows)]
        harden_sqlite_parent_and_precreate_batched(path, created_parent)?;
        let conn = Connection::open(path)?;
        let raw_key = opts.master_key.as_ref().map(|k| **k);
        let read_pool_size = opts.read_pool_size.unwrap_or(READ_POOL_SIZE).clamp(1, 8);
        let write_cache_size_kib = opts
            .cache_size_kib
            .unwrap_or(SQLITE_CACHE_SIZE_KIB)
            .clamp(512, 64_000);
        let read_cache_size_kib = opts
            .cache_size_kib
            .unwrap_or(SQLITE_READ_CACHE_SIZE_KIB)
            .clamp(512, 64_000);
        let store = Self::init_connection(
            conn,
            raw_key,
            Some(path.to_path_buf()),
            exclusive_lock,
            read_pool_size,
            write_cache_size_kib,
            read_cache_size_kib,
        )?;
        #[cfg(unix)]
        harden_sqlite_db_and_sidecars(path)?;
        #[cfg(windows)]
        harden_sqlite_post_open_sidecars(path)?;
        Ok(store)
    }

    /// Read-only check returning `true` when `path` already has a one-way master key marker.
    pub fn has_master_key_marker(path: impl AsRef<Path>) -> Result<bool, StoreError> {
        bootstrap::has_master_key_marker(path.as_ref())
    }

    pub fn open_in_memory() -> Result<Self, StoreError> {
        let conn = Connection::open_in_memory()?;
        Self::init_connection(
            conn,
            None,
            None,
            None,
            READ_POOL_SIZE,
            SQLITE_CACHE_SIZE_KIB,
            SQLITE_READ_CACHE_SIZE_KIB,
        )
    }

    /// Returns the filesystem path of the backing SQLite database, or `None` for in-memory stores.
    pub fn db_path(&self) -> Option<&Path> {
        self.db_path.as_deref()
    }

    /// Acquire the primary write connection lock.
    pub(crate) fn write_conn(&self) -> Result<MutexGuard<'_, Connection>, StoreError> {
        self.conn.lock().map_err(|_| StoreError::LockPoisoned)
    }

    /// Acquire a pooled read-only WAL connection for file-backed stores, falling back transparently
    /// to the primary connection for `:memory:` stores.
    pub(crate) fn read_conn(&self) -> Result<ReadConnGuard<'_>, StoreError> {
        match &self.read_pool {
            Some(pool) => pool.acquire(),
            None => Ok(ReadConnGuard::WriteFallback(self.write_conn()?)),
        }
    }

    /// Execute a raw SQL batch against the underlying SQLite connection. Intended strictly for
    /// cross-crate fault-injection integration tests (e.g., deferred FK commit failures).
    #[doc(hidden)]
    pub fn execute_raw_sql_batch(&self, sql: &str) -> Result<(), StoreError> {
        let conn = self.write_conn()?;
        conn.execute_batch(sql)?;
        Ok(())
    }

    /// Passive non-blocking WAL checkpoint safe to invoke when a client enters background.
    /// Also releases unused SQLite page-cache memory across the primary and pooled read connections.
    pub fn checkpoint_passive(&self) -> Result<(), StoreError> {
        {
            let conn = self.write_conn()?;
            conn.execute_batch("PRAGMA wal_checkpoint(PASSIVE); PRAGMA shrink_memory;")?;
        }
        if let Some(pool) = &self.read_pool {
            pool.shrink_memory();
        }
        Ok(())
    }

    /// Reclaim unused SQLite page-cache memory across the write connection and all idle pooled
    /// read connections via `PRAGMA shrink_memory`.
    pub fn shrink_memory(&self) {
        if let Ok(conn) = self.write_conn() {
            let _ = conn.execute_batch("PRAGMA shrink_memory;");
        }
        if let Some(pool) = &self.read_pool {
            pool.shrink_memory();
        }
    }

    /// Low-overhead background maintenance safe to run during idle daemon windows:
    /// - Sweeps orphaned `provider_subagent_events` / `provider_subagents` rows left behind by
    ///   deleted parent sessions (only when `agents` is populated so standalone table tests are untouched)
    /// - Performs bounded FTS5 segment merges (`'merge', 400`) on `timeline_events_fts` and
    ///   `client_timeline_fts` to collapse fragmented b-tree segments
    /// - Updates planner statistics, runs a non-blocking passive WAL checkpoint, incrementally
    ///   reclaims up to `max_free_pages` free B-tree pages when `auto_vacuum = INCREMENTAL` is
    ///   active, and releases unused SQLite heap page-cache memory across write + read connections.
    pub fn run_idle_maintenance(&self, max_free_pages: u32) {
        // Fast read-only loose-index-scan pre-check BEFORE taking the write lock:
        // O(distinct parent_agent_id * log N) via `idx_psub_events` / PK instead of scanning
        // every row under `write_conn()`. Scope ends before `write_conn()` so in-memory stores
        // (whose `read_conn()` shares the write mutex) never self-deadlock.
        let has_orphan_psubs: bool = {
            let Ok(rconn) = self.read_conn() else {
                return;
            };
            rconn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM agents LIMIT 1)
                        AND (
                            EXISTS(
                                WITH RECURSIVE parents(pid) AS (
                                    SELECT MIN(parent_agent_id) FROM provider_subagent_events
                                    UNION ALL
                                    SELECT (
                                        SELECT MIN(parent_agent_id)
                                        FROM provider_subagent_events
                                        WHERE parent_agent_id > parents.pid
                                    )
                                    FROM parents
                                    WHERE parents.pid IS NOT NULL
                                )
                                SELECT 1 FROM parents
                                WHERE pid IS NOT NULL
                                  AND NOT EXISTS (
                                      SELECT 1 FROM agents a WHERE a.agent_id = parents.pid
                                  )
                                LIMIT 1
                            )
                            OR EXISTS(
                                WITH RECURSIVE parents(pid) AS (
                                    SELECT MIN(parent_agent_id) FROM provider_subagents
                                    UNION ALL
                                    SELECT (
                                        SELECT MIN(parent_agent_id)
                                        FROM provider_subagents
                                        WHERE parent_agent_id > parents.pid
                                    )
                                    FROM parents
                                    WHERE parents.pid IS NOT NULL
                                )
                                SELECT 1 FROM parents
                                WHERE pid IS NOT NULL
                                  AND NOT EXISTS (
                                      SELECT 1 FROM agents a WHERE a.agent_id = parents.pid
                                  )
                                LIMIT 1
                            )
                        )",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(false)
        };
        {
            let Ok(conn) = self.write_conn() else {
                return;
            };
            if has_orphan_psubs {
                // Re-verify `EXISTS(agents)` and `NOT EXISTS(parent)` atomically under the write lock
                // so concurrent inserts between pre-check and write never lose live data.
                let _ = conn.execute_batch(
                    "DELETE FROM provider_subagent_events
                     WHERE EXISTS (SELECT 1 FROM agents LIMIT 1)
                       AND NOT EXISTS (
                           SELECT 1 FROM agents a
                           WHERE a.agent_id = provider_subagent_events.parent_agent_id
                       );
                     DELETE FROM provider_subagents
                     WHERE EXISTS (SELECT 1 FROM agents LIMIT 1)
                       AND NOT EXISTS (
                           SELECT 1 FROM agents a
                           WHERE a.agent_id = provider_subagents.parent_agent_id
                       );",
                );
            }
            for fts_table in ["timeline_events_fts", "client_timeline_fts"] {
                let _ = conn.execute(
                    &format!("INSERT INTO {fts_table}({fts_table}, rank) VALUES('merge', 400)"),
                    [],
                );
            }
            let _ =
                conn.execute_batch("PRAGMA optimize = 0x10002; PRAGMA wal_checkpoint(PASSIVE);");
            if max_free_pages > 0 {
                let auto_vac: i64 = conn
                    .query_row("PRAGMA auto_vacuum", [], |r| r.get(0))
                    .unwrap_or(0);
                let freelist: i64 = conn
                    .query_row("PRAGMA freelist_count", [], |r| r.get(0))
                    .unwrap_or(0);
                if auto_vac == 2 && freelist > 64 {
                    let _ = conn.execute_batch(&format!(
                        "PRAGMA incremental_vacuum({});",
                        max_free_pages.min(4_000)
                    ));
                }
            }
        }
        self.shrink_memory();
    }

    /// Fast O(1) primary-key lookup of `agents.latest_seq` without deserializing full `AgentSummary` JSON columns.
    pub fn get_agent_latest_seq(&self, agent_id: &str) -> Result<Option<u64>, StoreError> {
        use rusqlite::OptionalExtension;
        let conn = self.read_conn()?;
        let mut stmt = conn.prepare_cached("SELECT latest_seq FROM agents WHERE agent_id = ?1")?;
        let seq_opt = stmt
            .query_row(rusqlite::params![agent_id], |r| r.get::<_, i64>(0))
            .optional()?;
        Ok(seq_opt.map(|s| s.max(0) as u64))
    }
}

pub(crate) fn parse_ts_opt(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw.trim())
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

pub(crate) fn max_opt_utc(
    a: Option<DateTime<Utc>>,
    b: Option<DateTime<Utc>>,
) -> Option<DateTime<Utc>> {
    match (a, b) {
        (Some(x), Some(y)) => Some(x.max(y)),
        (Some(x), None) => Some(x),
        (None, Some(y)) => Some(y),
        (None, None) => None,
    }
}

pub(crate) fn parse_ts(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s)
        .map(|dt| dt.with_timezone(&Utc))
        .unwrap_or_else(|_| Utc::now())
}

#[test]
fn opens_new_nested_database_path() -> Result<(), StoreError> {
    let root = std::env::temp_dir().join(uuid::Uuid::new_v4().to_string());
    let path = root.join("nested/orbit.db");
    let store = OrbitStore::open(&path)?;
    assert!(path.is_file());
    drop(store);
    std::fs::remove_dir_all(root)?;
    Ok(())
}

#[cfg(windows)]
#[test]
fn windows_open_hardens_permissive_parent_before_create_and_secures_replaced_sidecars()
-> Result<(), StoreError> {
    struct CleanupDir(std::path::PathBuf);
    impl Drop for CleanupDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    let root = std::env::var_os("SystemRoot")
        .map(std::path::PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| std::path::PathBuf::from(r"C:\Windows"));
    let icacls = root.join(r"System32\icacls.exe");
    let ps_exe = root.join(r"System32\WindowsPowerShell\v1.0\powershell.exe");
    let ps_mods = orbit_shim::windows_powershell5_modules_dir(&root);

    let assert_protected = |target: &Path| {
        let check = std::process::Command::new(&ps_exe)
            .env("PSModulePath", &ps_mods)
            .env("ORBIT_TEST_PATH", target)
            .args([
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "$ErrorActionPreference='Stop'; $a = Get-Acl -LiteralPath $env:ORBIT_TEST_PATH; if (!$a.AreAccessRulesProtected -or $a.Sddl.Contains(';;;WD)')) { exit 1 }",
            ])
            .output()
            .expect("run Get-Acl check");
        assert!(
            check.status.success(),
            "expected protected ACL without Everyone on {}: {}",
            target.display(),
            String::from_utf8_lossy(&check.stderr)
        );
    };

    let tmp_root = std::env::temp_dir().join(format!("orbit-store-acl-{}", uuid::Uuid::new_v4()));
    let _cleanup = CleanupDir(tmp_root.clone());
    std::fs::create_dir_all(&tmp_root)?;
    // Grant inheritable Everyone:F on tmp_root so newly created child directories would inherit it
    // unless OrbitStore hardens the parent before creating orbit.db.
    let grant_root = std::process::Command::new(&icacls)
        .arg(&tmp_root)
        .args(["/grant", "*S-1-1-0:(OI)(CI)F"])
        .output()?;
    assert!(grant_root.status.success(), "icacls grant on root failed");

    // 1. First-time creation inside a new child directory under permissive inheritable parent.
    let child_dir = tmp_root.join("fresh-home");
    let db_path = child_dir.join("orbit.db");
    let wal_path = std::path::PathBuf::from(format!("{}-wal", db_path.display()));
    let shm_path = std::path::PathBuf::from(format!("{}-shm", db_path.display()));
    let store = OrbitStore::open(&db_path)?;
    assert_protected(&child_dir);
    assert_protected(&db_path);
    assert!(
        wal_path.exists() && shm_path.exists(),
        "expected WAL and SHM sidecars to exist while store is open"
    );
    assert_protected(&wal_path);
    assert_protected(&shm_path);
    drop(store);

    // 2. Replace/create permissive -wal, -shm, and -journal sidecars before reopen and verify
    //    the unconditional post-open hardening secures every surviving/recreated sidecar.
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut s = db_path.as_os_str().to_owned();
        s.push(suffix);
        let sidecar = std::path::PathBuf::from(s);
        if !sidecar.exists() {
            std::fs::write(&sidecar, b"")?;
        }
        let grant = std::process::Command::new(&icacls)
            .arg(&sidecar)
            .args(["/grant", "*S-1-1-0:F"])
            .output()?;
        assert!(
            grant.status.success(),
            "icacls grant failed for {}",
            sidecar.display()
        );
    }
    let reopened = OrbitStore::open(&db_path)?;
    assert_protected(&db_path);
    assert!(
        wal_path.exists() && shm_path.exists(),
        "expected WAL and SHM sidecars to exist while reopened store is open"
    );
    for suffix in ["-wal", "-shm", "-journal"] {
        let mut s = db_path.as_os_str().to_owned();
        s.push(suffix);
        let sidecar = std::path::PathBuf::from(s);
        if sidecar.exists() {
            assert_protected(&sidecar);
        }
    }
    drop(reopened);
    Ok(())
}
