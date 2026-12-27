//! OS-native debounced filesystem watcher (`notify`) for active Orbit workspaces.
//!
//! Watches active workspace roots (via FSEvents on macOS, inotify on Linux, ReadDirectoryChangesW
//! on Windows), filters out noisy build/VCS internals (`.git/objects`, `.git/logs`, `target/`,
//! `node_modules/`, `dist/`, `.next/`, `build/`), coalesces bursts over a ~250ms debounce window,
//! and emits lightweight invalidation batches for symbol-index, skills/rules, and git/files UI sync.
//!
//! Hardening guarantees:
//! - Strictly bounded watched-root count (`MAX_WATCHED_ROOTS = 64`) and per-event path cap
//!   (`MAX_COALESCED_PATHS_PER_EVENT = 64`).
//! - Bounded non-blocking channel (`try_send`) from the OS watcher callback thread so bursts never
//!   stall FSEvents/inotify delivery.
//! - Graceful degradation when OS watch limits (`ENOSPC` / `EMFILE`) or permissions fail: logs a
//!   warning and continues without ever crashing the daemon.
//! - Automatic unwatching as soon as a workspace is archived or removed.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use notify::{Config, Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::mpsc;
use tracing::{debug, warn};

/// Default debounce window coalescing bursts of file writes / git index updates.
pub const DEFAULT_WATCH_DEBOUNCE: Duration = Duration::from_millis(250);

/// Maximum age a pending workspace batch may be delayed under continuous traffic before flushing.
pub const MAX_WATCH_BATCH_AGE: Duration = Duration::from_millis(1500);

/// Hard cap on distinct canonical workspace root directories watched simultaneously.
pub const MAX_WATCHED_ROOTS: usize = 64;

/// Hard cap on per-directory OS watches registered under a single workspace root on platforms
/// (like Linux inotify) that allocate one OS watch per subdirectory.
pub const MAX_WATCHED_DIRS_PER_ROOT: usize = 4096;

/// Cooldown after a workspace root fails OS watch registration (e.g. `ENOSPC` / `EMFILE`)
/// so subsequent sessions targeting the same root do not repeatedly re-scan disk.
pub const WATCH_FAILURE_COOLDOWN: Duration = Duration::from_secs(300);

/// Maximum relative paths included in a single coalesced `WorkspaceFilesChanged` event.
pub const MAX_COALESCED_PATHS_PER_EVENT: usize = 64;

/// Maximum relative paths retained per debounced batch for background memory revalidation.
pub const MAX_REVALIDATION_PATHS_PER_EVENT: usize = 4096;

/// Bounded event queue between the OS watcher callback thread and the Tokio debouncer task.
const RAW_EVENT_CHANNEL_CAPACITY: usize = 1024;

/// Bounded command queue for serialized background workspace watch registrations.
const WATCH_REGISTER_CHANNEL_CAPACITY: usize = 256;

/// Noisy directories ignored anywhere inside a watched workspace tree.
const IGNORED_DIR_COMPONENTS: &[&str] = &[
    ".orbit-dev",
    "target",
    "node_modules",
    "dist",
    ".next",
    "build",
    ".turbo",
    ".cache",
    "__pycache__",
    ".venv",
    ".nuxt",
    ".svelte-kit",
    ".parcel-cache",
    ".pytest_cache",
    ".mypy_cache",
];

/// Coalesced invalidation batch emitted after the debounce window settles for a workspace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkspaceWatchBatch {
    pub workspace_id: String,
    pub cwd: String,
    pub canonical_root: PathBuf,
    pub changed_paths: Vec<String>,
    pub revalidation_paths: Vec<String>,
    pub is_primary_root_event: bool,
    pub git_changed: bool,
    pub skills_or_rules_changed: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ClassifiedPathChange {
    pub rel_path: String,
    pub is_git_state: bool,
    pub is_skills_or_rules: bool,
}

/// Normalize a canonical workspace root into a registry lookup key.
/// Strips Windows `\\?\` verbatim prefixes, normalizes `\` -> `/`, trims trailing slashes,
/// and folds ASCII/Unicode case on Windows (preserving case on POSIX).
pub(crate) fn normalize_watch_root_key(root: &Path, case_insensitive: bool) -> String {
    let stripped = crate::platform::strip_windows_verbatim_prefix_str(&root.to_string_lossy());
    let mut key = stripped.replace('\\', "/");
    while key.len() > 1 && key.ends_with('/') && !key.ends_with(":/") {
        key.pop();
    }
    if case_insensitive {
        key.to_lowercase()
    } else {
        key
    }
}

fn watch_root_key(root: &Path) -> String {
    normalize_watch_root_key(root, cfg!(windows))
}

/// Split a normalized path string (`\` -> `/`, verbatim prefix stripped) into its prefix/root
/// anchor plus non-empty relative path segments, rejecting `..` traversal components.
fn split_normalized_path_segments(path: &Path) -> Option<Vec<String>> {
    let stripped = crate::platform::strip_windows_verbatim_prefix_str(&path.to_string_lossy());
    let unified = stripped.replace('\\', "/");
    let mut out = Vec::new();
    // Preserve leading root/UNC/drive distinction so `/a/b` never matches `a/b` or `C:/a/b`.
    if let Some(rest) = unified.strip_prefix("//") {
        out.push("//".to_string());
        for seg in rest.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                return None;
            }
            out.push(seg.to_string());
        }
    } else if let Some(rest) = unified.strip_prefix('/') {
        out.push("/".to_string());
        for seg in rest.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                return None;
            }
            out.push(seg.to_string());
        }
    } else {
        for seg in unified.split('/') {
            if seg.is_empty() || seg == "." {
                continue;
            }
            if seg == ".." {
                return None;
            }
            out.push(seg.to_string());
        }
    }
    (!out.is_empty()).then_some(out)
}

/// Strip `root` from `raw_path`, comparing leading components case-insensitively when
/// `case_insensitive` is true (Windows), while preserving the original casing of the returned
/// relative path segments.
pub(crate) fn strip_watched_prefix_components(
    root: &Path,
    raw_path: &Path,
    case_insensitive: bool,
) -> Option<Vec<String>> {
    if !case_insensitive {
        let rel = raw_path.strip_prefix(root).ok()?;
        let mut comps: Vec<String> = Vec::new();
        for comp in rel.components() {
            match comp {
                Component::Normal(os) => {
                    let s = os.to_string_lossy();
                    if !s.is_empty() {
                        comps.push(s.into_owned());
                    }
                }
                Component::CurDir => {}
                Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
            }
        }
        return Some(comps);
    }
    let root_segs = split_normalized_path_segments(root)?;
    let raw_segs = split_normalized_path_segments(raw_path)?;
    if raw_segs.len() < root_segs.len() {
        return None;
    }
    for (r, p) in root_segs.iter().zip(raw_segs.iter()) {
        if r.to_lowercase() != p.to_lowercase() {
            return None;
        }
    }
    Some(raw_segs[root_segs.len()..].to_vec())
}

/// Filter and classify a raw filesystem path relative to a watched canonical workspace root.
///
/// Returns `None` for ignored build/VCS noise (`.git/objects`, `.git/logs`, `target/`,
/// `node_modules/`, `dist/`, `.next/`, `build/`, editor swap/temp files).
pub(crate) fn classify_watched_path(root: &Path, raw_path: &Path) -> Option<ClassifiedPathChange> {
    classify_watched_path_with_case(root, raw_path, cfg!(windows))
}

pub(crate) fn classify_watched_path_with_case(
    root: &Path,
    raw_path: &Path,
    case_insensitive: bool,
) -> Option<ClassifiedPathChange> {
    let comps = strip_watched_prefix_components(root, raw_path, case_insensitive)?;
    if comps.is_empty() {
        return None;
    }

    let file_name = comps.last().map(String::as_str).unwrap_or("");
    if file_name.eq_ignore_ascii_case(".DS_Store")
        || file_name.eq_ignore_ascii_case("Thumbs.db")
        || file_name.starts_with(".orbit-edit-")
        || file_name.starts_with(".orbit-plan-edit-")
        || file_name.ends_with(".swp")
        || file_name.ends_with(".swo")
        || file_name.ends_with(".swx")
    {
        return None;
    }

    // Handle `.git` directory/file carefully: ignore `.git/objects`, `.git/logs`, and lockfiles,
    // while preserving high-signal git state triggers (`.git/HEAD`, `.git/index`, `.git/refs/heads`, etc.).
    if comps[0].eq_ignore_ascii_case(".git") {
        if comps.len() == 1 {
            // Worktree `.git` pointer file or `.git` root update
            return Some(ClassifiedPathChange {
                rel_path: ".git".to_string(),
                is_git_state: true,
                is_skills_or_rules: false,
            });
        }
        let sub = comps[1].to_ascii_lowercase();
        if sub == "objects" || sub == "logs" || sub == "hooks" || sub == "info" {
            return None;
        }
        if file_name.ends_with(".lock") {
            return None;
        }
        let is_git_state = matches!(
            sub.as_str(),
            "head"
                | "index"
                | "packed-refs"
                | "config"
                | "merge_head"
                | "rebase_head"
                | "cherry_pick_head"
                | "orig_head"
                | "fetch_head"
                | "refs"
                | "rebase-merge"
                | "rebase-apply"
                | "worktrees"
        );
        if !is_git_state {
            return None;
        }
        return Some(ClassifiedPathChange {
            rel_path: comps.join("/"),
            is_git_state: true,
            is_skills_or_rules: false,
        });
    }

    // Ignore noisy build/dependency/cache subtrees anywhere under the workspace root
    for seg in &comps {
        let lower = seg.to_ascii_lowercase();
        if lower == ".git" || IGNORED_DIR_COMPONENTS.iter().any(|ign| *ign == lower) {
            return None;
        }
    }

    let rel_path = comps.join("/");
    let is_skills_or_rules = is_skills_or_rules_rel_path(&comps);
    Some(ClassifiedPathChange {
        rel_path,
        is_git_state: false,
        is_skills_or_rules,
    })
}

fn is_skills_or_rules_rel_path(comps: &[String]) -> bool {
    if comps.is_empty() {
        return false;
    }
    let first = comps[0].to_ascii_lowercase();
    if matches!(first.as_str(), ".orbit" | ".claude" | ".cursor" | ".agents") {
        if comps.len() == 1 {
            return true;
        }
        let second = comps[1].to_ascii_lowercase();
        if matches!(second.as_str(), "rules" | "skills" | "hooks.json") {
            return true;
        }
    }
    let leaf = comps.last().map(String::as_str).unwrap_or("");
    leaf.eq_ignore_ascii_case("AGENTS.md")
        || leaf.eq_ignore_ascii_case("CLAUDE.md")
        || leaf.eq_ignore_ascii_case("GEMINI.md")
        || leaf.eq_ignore_ascii_case(".cursorrules")
        || leaf.eq_ignore_ascii_case(".mcp.json")
        || leaf.eq_ignore_ascii_case("orbit.json")
        || leaf.eq_ignore_ascii_case("paseo.json")
}

fn is_interesting_event_kind(kind: &EventKind) -> bool {
    !matches!(kind, EventKind::Access(_))
}

#[cfg(any(test, not(any(target_os = "macos", target_os = "windows"))))]
fn should_skip_dir_on_watch(rel_components: &[String]) -> bool {
    if rel_components.is_empty() {
        return false;
    }
    if rel_components[0].eq_ignore_ascii_case(".git") {
        if rel_components.len() == 1 {
            return false;
        }
        let sub = rel_components[1].to_ascii_lowercase();
        return !matches!(
            sub.as_str(),
            "refs" | "worktrees" | "rebase-merge" | "rebase-apply"
        );
    }
    for seg in rel_components {
        let lower = seg.to_ascii_lowercase();
        if lower == ".git"
            || IGNORED_DIR_COMPONENTS.iter().any(|ign| *ign == lower)
            || matches!(
                lower.as_str(),
                "venv"
                    | "virtualenv"
                    | ".tox"
                    | ".ruff_cache"
                    | ".gradle"
                    | ".idea"
                    | ".vscode-server"
            )
        {
            return true;
        }
    }
    false
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn collect_rel_components(root: &Path, path: &Path) -> Option<Vec<String>> {
    let rel = path.strip_prefix(root).ok()?;
    let mut comps = Vec::new();
    for comp in rel.components() {
        match comp {
            Component::Normal(os) => {
                let s = os.to_string_lossy();
                if !s.is_empty() {
                    comps.push(s.into_owned());
                }
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    Some(comps)
}

enum RawWatchSignal {
    Event(Event),
    /// Emitted when `notify` reports a buffer overflow (`Flag::Rescan`) or OS watcher error
    /// (e.g. Windows `ReadDirectoryChangesW` `ERROR_NOTIFY_ENUM_DIR`), requesting a clean
    /// git + file-tree rescan for the affected root (or all watched roots when `root_key` is empty).
    Rescan {
        root_key: String,
    },
}

/// Process-shared OS watcher backend multiplexing all workspace roots onto a single
/// `notify::RecommendedWatcher` thread (collapsing N `inotify`/`FSEvents`/`ReadDirectoryChangesW`
/// threads and 3*N `anon_inode` FDs into 1 thread + 3 FDs, and 0 when idle) with exact per-directory
/// reference counting so partial-failure rollbacks and unwatches never leak watches.
#[derive(Default)]
struct SharedOsWatcher {
    watcher: Option<RecommendedWatcher>,
    dir_refcounts: HashMap<PathBuf, usize>,
}

impl SharedOsWatcher {
    fn ensure_watcher(
        &mut self,
        raw_tx: &mpsc::Sender<RawWatchSignal>,
    ) -> notify::Result<&mut RecommendedWatcher> {
        if self.watcher.is_none() {
            let tx = raw_tx.clone();
            let config = Config::default().with_follow_symlinks(false);
            let created = RecommendedWatcher::new(
                move |res: notify::Result<Event>| match res {
                    Ok(ev) => {
                        if ev.need_rescan() {
                            let _ = tx.try_send(RawWatchSignal::Rescan {
                                root_key: String::new(),
                            });
                        }
                        if is_interesting_event_kind(&ev.kind) && !ev.paths.is_empty() {
                            let _ = tx.try_send(RawWatchSignal::Event(ev));
                        }
                    }
                    Err(err) => {
                        warn!(
                            error = %err,
                            "Shared OS workspace file watcher reported error; scheduling git/files rescan"
                        );
                        let _ = tx.try_send(RawWatchSignal::Rescan {
                            root_key: String::new(),
                        });
                    }
                },
                config,
            )?;
            self.watcher = Some(created);
        }
        self.watcher
            .as_mut()
            .ok_or_else(|| notify::Error::generic("shared OS watcher unavailable"))
    }

    fn attach_dirs(
        &mut self,
        raw_tx: &mpsc::Sender<RawWatchSignal>,
        dirs: &[PathBuf],
        mode: RecursiveMode,
        strict_first: bool,
        force_rebind_os: bool,
    ) -> notify::Result<Vec<PathBuf>> {
        if dirs.is_empty() {
            return Ok(Vec::new());
        }
        self.ensure_watcher(raw_tx)?;
        let mut attached: Vec<PathBuf> = Vec::with_capacity(dirs.len());
        for (idx, dir) in dirs.iter().enumerate() {
            if let Some(cnt) = self.dir_refcounts.get_mut(dir) {
                if force_rebind_os && let Some(ref mut w) = self.watcher {
                    let _ = w.watch(dir, mode);
                }
                *cnt += 1;
                attached.push(dir.clone());
                continue;
            }
            let res = match self.watcher.as_mut() {
                Some(w) => w.watch(dir, mode),
                None => Err(notify::Error::generic("shared OS watcher unavailable")),
            };
            match res {
                Ok(()) => {
                    self.dir_refcounts.insert(dir.clone(), 1);
                    attached.push(dir.clone());
                }
                Err(err) => {
                    let fatal =
                        (strict_first && idx == 0) || is_watch_limit_or_resource_error_any(&err);
                    if fatal {
                        self.detach_dirs(&attached);
                        return Err(err);
                    }
                    debug!(
                        dir = %dir.display(),
                        error = %err,
                        "Skipping unreadable/transient directory while attaching shared OS watch"
                    );
                }
            }
        }
        if attached.is_empty() && self.dir_refcounts.is_empty() {
            self.watcher = None;
        }
        Ok(attached)
    }

    fn detach_dirs(&mut self, dirs: &[PathBuf]) {
        for dir in dirs {
            let remove_os_watch = match self.dir_refcounts.get_mut(dir) {
                Some(cnt) if *cnt > 1 => {
                    *cnt -= 1;
                    false
                }
                Some(_) => {
                    self.dir_refcounts.remove(dir);
                    true
                }
                None => false,
            };
            if remove_os_watch && let Some(ref mut w) = self.watcher {
                let _ = w.unwatch(dir);
            }
        }
        if self.dir_refcounts.is_empty() {
            self.watcher = None;
        }
    }
}

fn is_watch_limit_or_resource_error_any(err: &notify::Error) -> bool {
    match &err.kind {
        notify::ErrorKind::MaxFilesWatch => true,
        notify::ErrorKind::Io(io_err) => matches!(io_err.raw_os_error(), Some(28 | 24 | 12)),
        _ => false,
    }
}

struct WatcherRegistryState {
    raw_tx: mpsc::Sender<RawWatchSignal>,
    os_watcher: Arc<Mutex<SharedOsWatcher>>,
    /// Exact OS directories registered per normalized root key so failed registration, unwatch,
    /// or external root deletion cleanly detaches every watch without leaking or double-counting.
    root_watched_dirs: HashMap<String, HashSet<PathBuf>>,
    /// `root_key -> canonical_root` (original OS casing for display & downstream invalidation)
    root_canonical_paths: HashMap<String, PathBuf>,
    /// `workspace_id -> (root_key, display_cwd)`
    workspace_to_root: HashMap<String, (String, String)>,
    /// `root_key -> set of workspace_ids`
    root_to_workspaces: HashMap<String, HashSet<String>>,
    /// Number of OS directory watches registered for each root (used for Linux per-root budget).
    root_watched_dir_counts: HashMap<String, usize>,
    /// Roots that hit `MAX_WATCHED_DIRS_PER_ROOT` during initial or dynamic registration.
    root_truncated: HashSet<String>,
    /// Negative cache for roots that recently failed OS watch registration (e.g. `ENOSPC`).
    failed_roots: HashMap<String, Instant>,
    /// Monotonic generation token per `workspace_id` for cancelling stale async registrations.
    workspace_watch_gen: HashMap<String, u64>,
    next_gen: AtomicU64,
}

impl WatcherRegistryState {
    fn new(raw_tx: mpsc::Sender<RawWatchSignal>) -> Self {
        Self {
            raw_tx,
            os_watcher: Arc::new(Mutex::new(SharedOsWatcher::default())),
            root_watched_dirs: HashMap::new(),
            root_canonical_paths: HashMap::new(),
            workspace_to_root: HashMap::new(),
            root_to_workspaces: HashMap::new(),
            root_watched_dir_counts: HashMap::new(),
            root_truncated: HashSet::new(),
            failed_roots: HashMap::new(),
            workspace_watch_gen: HashMap::new(),
            next_gen: AtomicU64::new(1),
        }
    }

    fn alloc_watch_gen(&mut self, workspace_id: &str) -> u64 {
        let watch_gen = self.next_gen.fetch_add(1, Ordering::Relaxed);
        self.workspace_watch_gen
            .insert(workspace_id.to_string(), watch_gen);
        watch_gen
    }

    fn clear_watch_gen_if_matches(&mut self, workspace_id: &str, expected_gen: Option<u64>) {
        if let Some(exp) = expected_gen
            && self.workspace_watch_gen.get(workspace_id) == Some(&exp)
        {
            self.workspace_watch_gen.remove(workspace_id);
        }
    }
}

struct WatchRegisterCommand {
    workspace_id: String,
    cwd: PathBuf,
    expected_gen: u64,
}

#[derive(Default)]
struct PendingRootBatch {
    changed_paths: BTreeSet<String>,
    revalidation_paths: BTreeSet<String>,
    git_changed: bool,
    skills_or_rules_changed: bool,
    first_event_at: Option<Instant>,
    last_event_at: Option<Instant>,
}

type WatchCallback = Arc<dyn Fn(WorkspaceWatchBatch) + Send + Sync>;

/// Thread-safe, debounced, bounded OS-native file watcher managing all active Orbit workspaces.
pub struct WorkspaceWatcherManager {
    state: Arc<Mutex<WatcherRegistryState>>,
    watch_cmd_tx: mpsc::Sender<WatchRegisterCommand>,
    debouncer_abort: tokio::task::AbortHandle,
    worker_abort: tokio::task::AbortHandle,
}

impl Drop for WorkspaceWatcherManager {
    fn drop(&mut self) {
        self.debouncer_abort.abort();
        self.worker_abort.abort();
    }
}

impl WorkspaceWatcherManager {
    /// Start a new debounced `WorkspaceWatcherManager` using `DEFAULT_WATCH_DEBOUNCE` (250ms).
    pub fn new<F>(on_change: F) -> Arc<Self>
    where
        F: Fn(WorkspaceWatchBatch) + Send + Sync + 'static,
    {
        Self::with_debounce(DEFAULT_WATCH_DEBOUNCE, on_change)
    }

    /// Start a new `WorkspaceWatcherManager` with a custom debounce window.
    pub fn with_debounce<F>(debounce: Duration, on_change: F) -> Arc<Self>
    where
        F: Fn(WorkspaceWatchBatch) + Send + Sync + 'static,
    {
        Self::with_debounce_and_max_age(debounce, MAX_WATCH_BATCH_AGE, on_change)
    }

    fn with_debounce_and_max_age<F>(
        debounce: Duration,
        max_batch_age: Duration,
        on_change: F,
    ) -> Arc<Self>
    where
        F: Fn(WorkspaceWatchBatch) + Send + Sync + 'static,
    {
        let (raw_tx, raw_rx) = mpsc::channel::<RawWatchSignal>(RAW_EVENT_CHANNEL_CAPACITY);
        let (watch_cmd_tx, watch_cmd_rx) =
            mpsc::channel::<WatchRegisterCommand>(WATCH_REGISTER_CHANNEL_CAPACITY);
        let state = Arc::new(Mutex::new(WatcherRegistryState::new(raw_tx)));
        let cb: WatchCallback = Arc::new(on_change);
        let eff_debounce = debounce.max(Duration::from_millis(20));
        let eff_max_age = max_batch_age.max(eff_debounce);
        let debouncer_handle = tokio::spawn(run_debouncer_loop(
            Arc::clone(&state),
            raw_rx,
            eff_debounce,
            eff_max_age,
            cb,
        ));
        let worker_handle = tokio::spawn(run_watch_worker_loop(Arc::clone(&state), watch_cmd_rx));

        Arc::new(Self {
            state,
            watch_cmd_tx,
            debouncer_abort: debouncer_handle.abort_handle(),
            worker_abort: worker_handle.abort_handle(),
        })
    }

    /// Enqueue workspace watch registration without blocking the caller.
    pub fn watch_workspace_async(&self, workspace_id: &str, cwd: &Path) {
        let ws_id = workspace_id.trim();
        if ws_id.is_empty() {
            return;
        }
        let expected_gen = {
            let Ok(mut guard) = self.state.lock() else {
                return;
            };
            guard.alloc_watch_gen(ws_id)
        };
        if let Err(err) = self.watch_cmd_tx.try_send(WatchRegisterCommand {
            workspace_id: ws_id.to_string(),
            cwd: cwd.to_path_buf(),
            expected_gen,
        }) {
            debug!(
                workspace_id = %ws_id,
                cwd = %cwd.display(),
                error = %err,
                "Skipped async workspace watch registration: queue unavailable"
            );
            if let Ok(mut guard) = self.state.lock() {
                guard.clear_watch_gen_if_matches(ws_id, Some(expected_gen));
            }
        }
    }

    /// Start watching a workspace root directory synchronously.
    ///
    /// Fails gracefully (logs a warning, returns `false`) if the directory does not exist,
    /// `MAX_WATCHED_ROOTS` is reached, the root is in failure cooldown, or the OS watcher hits
    /// inotify/FSEvents watch limits.
    pub fn watch_workspace(&self, workspace_id: &str, cwd: &Path) -> bool {
        let ws_id = workspace_id.trim();
        if ws_id.is_empty() {
            return false;
        }
        let expected_gen = {
            let Ok(mut guard) = self.state.lock() else {
                return false;
            };
            guard.alloc_watch_gen(ws_id)
        };
        watch_workspace_inner(
            &self.state,
            ws_id,
            cwd,
            Some(expected_gen),
            MAX_WATCHED_DIRS_PER_ROOT,
        )
    }

    /// Stop watching `workspace_id`, releasing the underlying OS watch promptly outside the lock
    /// when no other active workspace references the same canonical directory and cancelling any
    /// pending async watch.
    pub fn unwatch_workspace(&self, workspace_id: &str) {
        let ws_id = workspace_id.trim();
        if ws_id.is_empty() {
            return;
        }
        let (os_watcher, detached_dirs) = {
            let Ok(mut guard) = self.state.lock() else {
                return;
            };
            guard.workspace_watch_gen.remove(ws_id);
            let dirs = guard
                .workspace_to_root
                .remove(ws_id)
                .and_then(|(root_key, _)| {
                    remove_workspace_from_root_locked(&mut guard, ws_id, &root_key)
                });
            (Arc::clone(&guard.os_watcher), dirs)
        };
        // Detach OS watches synchronously outside the registry mutex so Windows `ReadDirectoryChangesW`
        // directory handles close promptly before worktree teardown begins.
        if let Some(dirs) = detached_dirs
            && let Ok(mut os_guard) = os_watcher.lock()
        {
            os_guard.detach_dirs(&dirs);
        }
    }

    /// Enqueue watch registration for all active (non-archived) workspaces without blocking startup.
    pub fn watch_active_workspaces_async(&self, workspaces: &[(String, PathBuf)]) {
        for (ws_id, cwd) in workspaces {
            self.watch_workspace_async(ws_id, cwd);
        }
    }

    /// Register all active (non-archived) workspaces at daemon startup.
    pub fn watch_active_workspaces(&self, workspaces: &[(String, PathBuf)]) {
        for (ws_id, cwd) in workspaces {
            let _ = self.watch_workspace(ws_id, cwd);
        }
    }

    /// Return the count of currently watched distinct canonical workspace roots.
    pub fn watched_root_count(&self) -> usize {
        self.state
            .lock()
            .map(|g| g.root_to_workspaces.len())
            .unwrap_or(0)
    }

    /// Return the count of tracked active workspace registrations.
    pub fn watched_workspace_count(&self) -> usize {
        self.state
            .lock()
            .map(|g| g.workspace_to_root.len())
            .unwrap_or(0)
    }

    /// Return the count of registered OS directory watches for `cwd`.
    pub fn watched_dir_count(&self, cwd: &Path) -> usize {
        let Ok(canonical_root) = crate::platform::canonicalize_clean(cwd) else {
            return 0;
        };
        let key = watch_root_key(&canonical_root);
        self.state
            .lock()
            .map(|g| g.root_watched_dir_counts.get(&key).copied().unwrap_or(0))
            .unwrap_or(0)
    }

    /// Return whether `cwd` hit `MAX_WATCHED_DIRS_PER_ROOT` during watch registration.
    pub fn is_root_truncated(&self, cwd: &Path) -> bool {
        let Ok(canonical_root) = crate::platform::canonicalize_clean(cwd) else {
            return false;
        };
        let key = watch_root_key(&canonical_root);
        self.state
            .lock()
            .map(|g| g.root_truncated.contains(&key))
            .unwrap_or(false)
    }
}

async fn run_watch_worker_loop(
    state: Arc<Mutex<WatcherRegistryState>>,
    mut cmd_rx: mpsc::Receiver<WatchRegisterCommand>,
) {
    while let Some(cmd) = cmd_rx.recv().await {
        let state_bg = Arc::clone(&state);
        let _ = tokio::task::spawn_blocking(move || {
            watch_workspace_inner(
                &state_bg,
                &cmd.workspace_id,
                &cmd.cwd,
                Some(cmd.expected_gen),
                MAX_WATCHED_DIRS_PER_ROOT,
            );
        })
        .await;
    }
}

fn watch_workspace_inner(
    state: &Arc<Mutex<WatcherRegistryState>>,
    workspace_id: &str,
    cwd: &Path,
    expected_gen: Option<u64>,
    max_dirs_per_root: usize,
) -> bool {
    let ws_id = workspace_id.trim();
    if ws_id.is_empty() {
        return false;
    }
    let Ok(canonical_root) = crate::platform::canonicalize_clean(cwd) else {
        debug!(
            workspace_id = %ws_id,
            cwd = %cwd.display(),
            "Skipping workspace watch: directory unavailable"
        );
        if let Ok(mut guard) = state.lock() {
            guard.clear_watch_gen_if_matches(ws_id, expected_gen);
        }
        return false;
    };
    if !canonical_root.is_dir() {
        if let Ok(mut guard) = state.lock() {
            guard.clear_watch_gen_if_matches(ws_id, expected_gen);
        }
        return false;
    }
    let display_cwd = cwd.to_string_lossy().to_string();
    let root_key = watch_root_key(&canonical_root);

    let (raw_tx, os_watcher, prev_detached) = {
        let Ok(mut guard) = state.lock() else {
            return false;
        };
        if let Some(exp) = expected_gen
            && guard.workspace_watch_gen.get(ws_id) != Some(&exp)
        {
            return false;
        }

        let mut prev_detached = None;
        // If this workspace was previously mapped to a different root, clean up the old mapping first.
        if let Some((prev_root_key, prev_cwd)) = guard.workspace_to_root.get(ws_id).cloned() {
            if prev_root_key == root_key {
                if prev_cwd != display_cwd {
                    guard
                        .workspace_to_root
                        .insert(ws_id.to_string(), (root_key, display_cwd));
                }
                guard.clear_watch_gen_if_matches(ws_id, expected_gen);
                return true;
            }
            prev_detached = remove_workspace_from_root_locked(&mut guard, ws_id, &prev_root_key);
        }

        if guard.root_to_workspaces.contains_key(&root_key) {
            guard
                .workspace_to_root
                .insert(ws_id.to_string(), (root_key.clone(), display_cwd));
            guard
                .root_to_workspaces
                .entry(root_key)
                .or_default()
                .insert(ws_id.to_string());
            guard.clear_watch_gen_if_matches(ws_id, expected_gen);
            let os_w = Arc::clone(&guard.os_watcher);
            drop(guard);
            if let Some(dirs) = prev_detached
                && let Ok(mut os_guard) = os_w.lock()
            {
                os_guard.detach_dirs(&dirs);
            }
            return true;
        }

        let now = Instant::now();
        guard.failed_roots.retain(|_, until| now < *until);
        if guard.failed_roots.contains_key(&root_key) {
            guard.clear_watch_gen_if_matches(ws_id, expected_gen);
            let os_w = Arc::clone(&guard.os_watcher);
            drop(guard);
            if let Some(dirs) = prev_detached
                && let Ok(mut os_guard) = os_w.lock()
            {
                os_guard.detach_dirs(&dirs);
            }
            return false;
        }

        if guard.root_to_workspaces.len() >= MAX_WATCHED_ROOTS {
            warn!(
                workspace_id = %ws_id,
                root = %canonical_root.display(),
                cap = MAX_WATCHED_ROOTS,
                "Reached maximum watched workspace root limit; skipping watch"
            );
            guard.clear_watch_gen_if_matches(ws_id, expected_gen);
            let os_w = Arc::clone(&guard.os_watcher);
            drop(guard);
            if let Some(dirs) = prev_detached
                && let Ok(mut os_guard) = os_w.lock()
            {
                os_guard.detach_dirs(&dirs);
            }
            return false;
        }

        (
            guard.raw_tx.clone(),
            Arc::clone(&guard.os_watcher),
            prev_detached,
        )
    };
    if let Some(dirs) = prev_detached
        && let Ok(mut os_guard) = os_watcher.lock()
    {
        os_guard.detach_dirs(&dirs);
    }

    let (candidate_dirs, watch_mode, truncated) =
        collect_os_watch_candidates(&canonical_root, ws_id, max_dirs_per_root);

    let attached_dirs = {
        let Ok(mut os_guard) = os_watcher.lock() else {
            return false;
        };
        match os_guard.attach_dirs(&raw_tx, &candidate_dirs, watch_mode, true, false) {
            Ok(dirs) => dirs,
            Err(err) => {
                drop(os_guard);
                warn!(
                    workspace_id = %ws_id,
                    root = %canonical_root.display(),
                    error = %err,
                    "OS file watcher failed to watch workspace (possible inotify/FSEvents limit)"
                );
                if let Ok(mut guard) = state.lock() {
                    guard
                        .failed_roots
                        .insert(root_key, Instant::now() + WATCH_FAILURE_COOLDOWN);
                    guard.clear_watch_gen_if_matches(ws_id, expected_gen);
                }
                return false;
            }
        }
    };
    let Ok(mut guard) = state.lock() else {
        if let Ok(mut os_guard) = os_watcher.lock() {
            os_guard.detach_dirs(&attached_dirs);
        }
        return false;
    };
    if let Some(exp) = expected_gen
        && guard.workspace_watch_gen.get(ws_id) != Some(&exp)
    {
        drop(guard);
        if let Ok(mut os_guard) = os_watcher.lock() {
            os_guard.detach_dirs(&attached_dirs);
        }
        return false;
    }
    guard.clear_watch_gen_if_matches(ws_id, expected_gen);

    if guard.root_to_workspaces.contains_key(&root_key) {
        guard
            .workspace_to_root
            .insert(ws_id.to_string(), (root_key.clone(), display_cwd));
        guard
            .root_to_workspaces
            .entry(root_key)
            .or_default()
            .insert(ws_id.to_string());
        drop(guard);
        if let Ok(mut os_guard) = os_watcher.lock() {
            os_guard.detach_dirs(&attached_dirs);
        }
        return true;
    }
    if guard.root_to_workspaces.len() >= MAX_WATCHED_ROOTS {
        drop(guard);
        if let Ok(mut os_guard) = os_watcher.lock() {
            os_guard.detach_dirs(&attached_dirs);
        }
        return false;
    }

    let attached_set: HashSet<PathBuf> = attached_dirs.into_iter().collect();
    let watched_dirs = attached_set.len();
    guard
        .root_watched_dirs
        .insert(root_key.clone(), attached_set);
    guard
        .root_canonical_paths
        .insert(root_key.clone(), canonical_root);
    guard
        .root_watched_dir_counts
        .insert(root_key.clone(), watched_dirs);
    if truncated {
        guard.root_truncated.insert(root_key.clone());
    } else {
        guard.root_truncated.remove(&root_key);
    }
    guard
        .workspace_to_root
        .insert(ws_id.to_string(), (root_key.clone(), display_cwd));
    guard
        .root_to_workspaces
        .entry(root_key)
        .or_default()
        .insert(ws_id.to_string());
    true
}

#[cfg(any(target_os = "macos", target_os = "windows"))]
fn collect_os_watch_candidates(
    canonical_root: &Path,
    _ws_id: &str,
    _max_dirs_per_root: usize,
) -> (Vec<PathBuf>, RecursiveMode, bool) {
    (
        vec![canonical_root.to_path_buf()],
        RecursiveMode::Recursive,
        false,
    )
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn collect_os_watch_candidates(
    canonical_root: &Path,
    ws_id: &str,
    max_dirs_per_root: usize,
) -> (Vec<PathBuf>, RecursiveMode, bool) {
    let (dirs, truncated) = collect_pruned_bfs_watch_dirs(canonical_root, ws_id, max_dirs_per_root);
    (dirs, RecursiveMode::NonRecursive, truncated)
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn collect_pruned_bfs_watch_dirs(
    canonical_root: &Path,
    ws_id: &str,
    max_dirs_per_root: usize,
) -> (Vec<PathBuf>, bool) {
    use std::collections::VecDeque;

    let cap = max_dirs_per_root.max(1);
    let mut queue: VecDeque<(PathBuf, Vec<String>)> = VecDeque::new();
    queue.push_back((canonical_root.to_path_buf(), Vec::new()));

    let mut dirs = Vec::new();
    let mut truncated = false;

    while let Some((dir, rel_comps)) = queue.pop_front() {
        if dirs.len() >= cap {
            truncated = true;
            break;
        }
        dirs.push(dir.clone());

        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if !ft.is_dir() || ft.is_symlink() {
                continue;
            }
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            if name_str.is_empty() {
                continue;
            }
            let mut child_rel = rel_comps.clone();
            child_rel.push(name_str.into_owned());
            if should_skip_dir_on_watch(&child_rel) {
                continue;
            }
            queue.push_back((entry.path(), child_rel));
        }
    }

    if truncated {
        warn!(
            workspace_id = %ws_id,
            root = %canonical_root.display(),
            watched_dirs = dirs.len(),
            cap = cap,
            "Workspace exceeded per-root directory watch cap; shallow directories are watched and deeper subtrees use on-demand refresh"
        );
    }

    (dirs, truncated)
}

#[cfg(any(test, not(any(target_os = "macos", target_os = "windows"))))]
fn is_watch_limit_or_resource_error(err: &notify::Error) -> bool {
    match &err.kind {
        notify::ErrorKind::MaxFilesWatch => true,
        notify::ErrorKind::Io(io_err) => matches!(io_err.raw_os_error(), Some(28 | 24 | 12)),
        _ => false,
    }
}

#[cfg(any(test, not(any(target_os = "macos", target_os = "windows"))))]
fn is_transient_missing_watch_error(err: &notify::Error) -> bool {
    match &err.kind {
        notify::ErrorKind::PathNotFound => true,
        notify::ErrorKind::Io(io_err) => {
            matches!(
                io_err.kind(),
                std::io::ErrorKind::NotFound | std::io::ErrorKind::PermissionDenied
            )
        }
        _ => false,
    }
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn attach_dynamic_subdir_watches(
    state: &Arc<Mutex<WatcherRegistryState>>,
    root_key: &str,
    root: &Path,
    dir_path: &Path,
) -> Vec<PathBuf> {
    use std::collections::VecDeque;

    let Ok(meta) = std::fs::symlink_metadata(dir_path) else {
        return Vec::new();
    };
    if !meta.file_type().is_dir() {
        return Vec::new();
    }
    let Some(rel_comps) = collect_rel_components(root, dir_path) else {
        return Vec::new();
    };
    if should_skip_dir_on_watch(&rel_comps) {
        return Vec::new();
    }

    const MAX_DYNAMIC_DIRS_PER_EVENT: usize = 64;

    // 1. Check remaining watch budget briefly under lock, then release BEFORE doing any filesystem I/O.
    let (remaining_budget, raw_tx, os_watcher) = {
        let Ok(mut guard) = state.lock() else {
            return Vec::new();
        };
        if guard.root_truncated.contains(root_key) {
            return Vec::new();
        }
        let watched_count = guard
            .root_watched_dir_counts
            .get(root_key)
            .copied()
            .unwrap_or(0);
        if watched_count >= MAX_WATCHED_DIRS_PER_ROOT {
            guard.root_truncated.insert(root_key.to_string());
            return Vec::new();
        }
        if !guard.root_watched_dirs.contains_key(root_key) {
            return Vec::new();
        }
        (
            (MAX_WATCHED_DIRS_PER_ROOT - watched_count).min(MAX_DYNAMIC_DIRS_PER_EVENT),
            guard.raw_tx.clone(),
            Arc::clone(&guard.os_watcher),
        )
    };

    // 2. Walk the newly created subtree OUTSIDE `state` mutex so watcher events and
    //    `watch_workspace` calls never stall on filesystem scans.
    let mut dirs_to_watch: Vec<PathBuf> = Vec::new();
    let mut discovered_files: Vec<PathBuf> = Vec::new();
    let mut queue: VecDeque<(PathBuf, Vec<String>)> = VecDeque::new();
    queue.push_back((dir_path.to_path_buf(), rel_comps));

    while let Some((dir, comps)) = queue.pop_front() {
        if dirs_to_watch.len() >= remaining_budget {
            break;
        }
        dirs_to_watch.push(dir.clone());

        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if ft.is_symlink() {
                continue;
            }
            let child_path = entry.path();
            if ft.is_file() {
                discovered_files.push(child_path);
                continue;
            }
            if !ft.is_dir() {
                continue;
            }
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            if name_str.is_empty() {
                continue;
            }
            let mut child_rel = comps.clone();
            child_rel.push(name_str.into_owned());
            if !should_skip_dir_on_watch(&child_rel) {
                queue.push_back((child_path, child_rel));
            }
        }
    }

    // 3. Attach OS watches outside `state` lock; transient ENOENT / PermissionDenied
    //    on short-lived directories MUST NOT permanently poison `root_truncated`.
    let mut hit_limit = false;
    let mut newly_attached: Vec<PathBuf> = Vec::new();
    if let Ok(mut os_guard) = os_watcher.lock() {
        for dir in dirs_to_watch {
            match os_guard.attach_dirs(
                &raw_tx,
                std::slice::from_ref(&dir),
                RecursiveMode::NonRecursive,
                true,
                true,
            ) {
                Ok(mut added) => newly_attached.append(&mut added),
                Err(err) if is_watch_limit_or_resource_error(&err) => {
                    warn!(
                        root = %root.display(),
                        dir = %dir.display(),
                        error = %err,
                        "OS watch limit reached during dynamic subdir attach; marking root truncated"
                    );
                    hit_limit = true;
                    break;
                }
                Err(err) if is_transient_missing_watch_error(&err) => {
                    debug!(
                        root = %root.display(),
                        dir = %dir.display(),
                        error = %err,
                        "Skipping transient/unreadable directory during dynamic subdir watch"
                    );
                    continue;
                }
                Err(err) => {
                    debug!(
                        root = %root.display(),
                        dir = %dir.display(),
                        error = %err,
                        "Skipping directory watch error during dynamic subdir attach"
                    );
                    continue;
                }
            }
        }
    }

    let Ok(mut guard) = state.lock() else {
        if !newly_attached.is_empty()
            && let Ok(mut os_guard) = os_watcher.lock()
        {
            os_guard.detach_dirs(&newly_attached);
        }
        return discovered_files;
    };
    let mut watched_count = guard
        .root_watched_dir_counts
        .get(root_key)
        .copied()
        .unwrap_or(0);
    let Some(root_dirs) = guard.root_watched_dirs.get_mut(root_key) else {
        drop(guard);
        if !newly_attached.is_empty()
            && let Ok(mut os_guard) = os_watcher.lock()
        {
            os_guard.detach_dirs(&newly_attached);
        }
        return discovered_files;
    };
    let mut excess = Vec::new();
    for dir in newly_attached {
        if root_dirs.contains(&dir) {
            // This root already holds a refcount for `dir`; release the extra refcount from
            // `attach_dirs` while keeping the freshly rebound OS watch alive.
            excess.push(dir);
        } else if watched_count < MAX_WATCHED_DIRS_PER_ROOT {
            watched_count += 1;
            root_dirs.insert(dir);
        } else {
            hit_limit = true;
            excess.push(dir);
        }
    }
    let final_count = root_dirs.len();
    if hit_limit {
        guard.root_truncated.insert(root_key.to_string());
    }
    guard
        .root_watched_dir_counts
        .insert(root_key.to_string(), final_count);
    drop(guard);
    if !excess.is_empty()
        && let Ok(mut os_guard) = os_watcher.lock()
    {
        os_guard.detach_dirs(&excess);
    }
    discovered_files
}

#[cfg(not(any(target_os = "macos", target_os = "windows")))]
fn detach_deleted_subdirs(
    state: &Arc<Mutex<WatcherRegistryState>>,
    root_key: &str,
    deleted_path: &Path,
) {
    let (os_watcher, removed) = {
        let Ok(mut guard) = state.lock() else {
            return;
        };
        let Some(root_dirs) = guard.root_watched_dirs.get_mut(root_key) else {
            return;
        };
        let mut gone = Vec::new();
        root_dirs.retain(|d| {
            if d.starts_with(deleted_path) {
                gone.push(d.clone());
                false
            } else {
                true
            }
        });
        if gone.is_empty() {
            return;
        }
        let new_len = root_dirs.len();
        guard
            .root_watched_dir_counts
            .insert(root_key.to_string(), new_len);
        if new_len < MAX_WATCHED_DIRS_PER_ROOT {
            guard.root_truncated.remove(root_key);
        }
        (Arc::clone(&guard.os_watcher), gone)
    };
    if let Ok(mut os_guard) = os_watcher.lock() {
        os_guard.detach_dirs(&removed);
    }
}

fn remove_workspace_from_root_locked(
    guard: &mut WatcherRegistryState,
    ws_id: &str,
    root_key: &str,
) -> Option<Vec<PathBuf>> {
    let should_unwatch = if let Some(set) = guard.root_to_workspaces.get_mut(root_key) {
        set.remove(ws_id);
        set.is_empty()
    } else {
        false
    };
    if should_unwatch {
        evict_root_locked(guard, root_key)
    } else {
        None
    }
}

fn evict_root_locked(guard: &mut WatcherRegistryState, root_key: &str) -> Option<Vec<PathBuf>> {
    if let Some(ws_ids) = guard.root_to_workspaces.remove(root_key) {
        for ws_id in ws_ids {
            guard.workspace_to_root.remove(&ws_id);
        }
    }
    guard.root_canonical_paths.remove(root_key);
    guard.root_watched_dir_counts.remove(root_key);
    guard.root_truncated.remove(root_key);
    guard
        .root_watched_dirs
        .remove(root_key)
        .map(|set| set.into_iter().collect())
}

fn earliest_flush_deadline(
    pending: &HashMap<String, PendingRootBatch>,
    debounce: Duration,
    max_batch_age: Duration,
) -> Option<Instant> {
    pending
        .values()
        .filter_map(|batch| {
            let last = batch.last_event_at?;
            let first = batch.first_event_at.unwrap_or(last);
            let by_debounce = last.checked_add(debounce).unwrap_or(last);
            let by_max_age = first.checked_add(max_batch_age).unwrap_or(first);
            Some(by_debounce.min(by_max_age))
        })
        .min()
}

async fn run_debouncer_loop(
    state: Arc<Mutex<WatcherRegistryState>>,
    mut raw_rx: mpsc::Receiver<RawWatchSignal>,
    debounce: Duration,
    max_batch_age: Duration,
    on_change: WatchCallback,
) {
    let mut pending: HashMap<String, PendingRootBatch> = HashMap::new();

    loop {
        let Some(deadline) = earliest_flush_deadline(&pending, debounce, max_batch_age) else {
            let Some(sig) = raw_rx.recv().await else {
                break;
            };
            ingest_raw_signal(&state, &mut pending, sig);
            continue;
        };

        let now = Instant::now();
        if now >= deadline {
            flush_pending_roots(&state, &mut pending, debounce, max_batch_age, &on_change);
            continue;
        }

        let sleep_deadline = tokio::time::Instant::from_std(deadline);
        tokio::select! {
            biased;
            _ = tokio::time::sleep_until(sleep_deadline) => {
                flush_pending_roots(&state, &mut pending, debounce, max_batch_age, &on_change);
            }
            maybe_sig = raw_rx.recv() => {
                match maybe_sig {
                    Some(sig) => ingest_raw_signal(&state, &mut pending, sig),
                    None => {
                        flush_pending_roots(
                            &state,
                            &mut pending,
                            Duration::ZERO,
                            Duration::ZERO,
                            &on_change,
                        );
                        break;
                    }
                }
            }
        }
    }
}

fn record_classified_path(
    pending: &mut HashMap<String, PendingRootBatch>,
    root_key: &str,
    root: &Path,
    path: &Path,
    now: Instant,
) {
    let Some(classified) = classify_watched_path(root, path) else {
        return;
    };
    let entry = pending.entry(root_key.to_string()).or_default();
    if entry.first_event_at.is_none() {
        entry.first_event_at = Some(now);
    }
    if entry.changed_paths.len() < MAX_COALESCED_PATHS_PER_EVENT {
        entry.changed_paths.insert(classified.rel_path.clone());
    }
    if entry.revalidation_paths.len() < MAX_REVALIDATION_PATHS_PER_EVENT {
        entry.revalidation_paths.insert(classified.rel_path);
    }
    if classified.is_git_state {
        entry.git_changed = true;
    }
    if classified.is_skills_or_rules {
        entry.skills_or_rules_changed = true;
    }
    entry.last_event_at = Some(now);
}

fn record_rescan_root(
    pending: &mut HashMap<String, PendingRootBatch>,
    root_key: &str,
    now: Instant,
) {
    let entry = pending.entry(root_key.to_string()).or_default();
    if entry.first_event_at.is_none() {
        entry.first_event_at = Some(now);
    }
    if entry.changed_paths.len() < MAX_COALESCED_PATHS_PER_EVENT {
        entry.changed_paths.insert(".".to_string());
    }
    if entry.revalidation_paths.len() < MAX_REVALIDATION_PATHS_PER_EVENT {
        entry.revalidation_paths.insert(".".to_string());
    }
    entry.git_changed = true;
    entry.skills_or_rules_changed = true;
    entry.last_event_at = Some(now);
}

fn ingest_raw_signal(
    state: &Arc<Mutex<WatcherRegistryState>>,
    pending: &mut HashMap<String, PendingRootBatch>,
    signal: RawWatchSignal,
) {
    let now = Instant::now();
    match signal {
        RawWatchSignal::Rescan { root_key } => {
            if root_key.is_empty() {
                let all_keys: Vec<String> = state
                    .lock()
                    .map(|g| g.root_to_workspaces.keys().cloned().collect())
                    .unwrap_or_default();
                for key in all_keys {
                    record_rescan_root(pending, &key, now);
                }
            } else {
                let active = state
                    .lock()
                    .map(|g| g.root_to_workspaces.contains_key(&root_key))
                    .unwrap_or(false);
                if active {
                    record_rescan_root(pending, &root_key, now);
                }
            }
        }
        RawWatchSignal::Event(ev) => {
            let roots: Vec<(String, PathBuf)> = {
                let Ok(guard) = state.lock() else {
                    return;
                };
                guard
                    .root_canonical_paths
                    .iter()
                    .filter(|(k, _)| guard.root_to_workspaces.contains_key(*k))
                    .map(|(k, p)| (k.clone(), p.clone()))
                    .collect()
            };
            if roots.is_empty() {
                return;
            }

            let is_remove = matches!(ev.kind, EventKind::Remove(_));
            #[cfg(not(any(target_os = "macos", target_os = "windows")))]
            let is_remove_or_rename = matches!(
                ev.kind,
                EventKind::Remove(_) | EventKind::Modify(notify::event::ModifyKind::Name(_))
            );
            #[cfg(not(any(target_os = "macos", target_os = "windows")))]
            let is_dir_create = matches!(
                ev.kind,
                EventKind::Create(_) | EventKind::Modify(notify::event::ModifyKind::Name(_))
            );

            let mut deleted_roots: Vec<String> = Vec::new();
            for raw_path in ev.paths {
                let clean_path = crate::platform::strip_windows_verbatim_prefix(&raw_path);
                for (root_key, root) in &roots {
                    if strip_watched_prefix_components(root, &clean_path, cfg!(windows)).is_none() {
                        continue;
                    }
                    if is_remove && !root.exists() {
                        if !deleted_roots.contains(root_key) {
                            deleted_roots.push(root_key.clone());
                        }
                        continue;
                    }
                    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
                    if is_remove_or_rename && clean_path != *root && !clean_path.is_dir() {
                        detach_deleted_subdirs(state, root_key, &clean_path);
                    }
                    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
                    if is_dir_create {
                        for discovered in
                            attach_dynamic_subdir_watches(state, root_key, root, &clean_path)
                        {
                            record_classified_path(pending, root_key, root, &discovered, now);
                        }
                    }
                    record_classified_path(pending, root_key, root, &clean_path, now);
                }
            }
            for dead_key in deleted_roots {
                pending.remove(&dead_key);
                evict_deleted_root(state, &dead_key);
            }
        }
    }
}

fn flush_pending_roots(
    state: &Arc<Mutex<WatcherRegistryState>>,
    pending: &mut HashMap<String, PendingRootBatch>,
    debounce: Duration,
    max_batch_age: Duration,
    on_change: &WatchCallback,
) {
    let now = Instant::now();
    let ready_roots: Vec<String> = pending
        .iter()
        .filter_map(|(root_key, batch)| {
            let last = batch.last_event_at?;
            let first = batch.first_event_at.unwrap_or(last);
            let settled = now.saturating_duration_since(last) >= debounce;
            let aged_out = now.saturating_duration_since(first) >= max_batch_age;
            (settled || aged_out).then(|| root_key.clone())
        })
        .collect();
    if ready_roots.is_empty() {
        return;
    }

    for root_key in ready_roots {
        let Some(batch) = pending.remove(&root_key) else {
            continue;
        };
        emit_root_batch(state, &root_key, batch, on_change);
    }
}

fn evict_deleted_root(state: &Arc<Mutex<WatcherRegistryState>>, root_key: &str) {
    let (os_watcher, detached) = {
        let Ok(mut guard) = state.lock() else {
            return;
        };
        (
            Arc::clone(&guard.os_watcher),
            evict_root_locked(&mut guard, root_key),
        )
    };
    if let Some(dirs) = detached
        && let Ok(mut os_guard) = os_watcher.lock()
    {
        os_guard.detach_dirs(&dirs);
    }
}

fn emit_root_batch(
    state: &Arc<Mutex<WatcherRegistryState>>,
    root_key: &str,
    batch: PendingRootBatch,
    on_change: &WatchCallback,
) {
    if batch.changed_paths.is_empty() && !batch.git_changed && !batch.skills_or_rules_changed {
        return;
    }
    let (canonical_root, targets): (PathBuf, Vec<(String, String)>) = {
        let Ok(guard) = state.lock() else {
            return;
        };
        let Some(canon) = guard.root_canonical_paths.get(root_key).cloned() else {
            return;
        };
        let targets = guard
            .root_to_workspaces
            .get(root_key)
            .map(|ws_ids| {
                ws_ids
                    .iter()
                    .filter_map(|ws_id| {
                        let (_, cwd) = guard.workspace_to_root.get(ws_id)?;
                        Some((ws_id.clone(), cwd.clone()))
                    })
                    .collect()
            })
            .unwrap_or_default();
        (canon, targets)
    };
    if !canonical_root.exists() {
        evict_deleted_root(state, root_key);
        return;
    }
    let changed_paths: Vec<String> = batch.changed_paths.into_iter().collect();
    let revalidation_paths: Vec<String> = batch.revalidation_paths.into_iter().collect();
    for (idx, (workspace_id, cwd)) in targets.into_iter().enumerate() {
        on_change(WorkspaceWatchBatch {
            workspace_id,
            cwd,
            canonical_root: canonical_root.clone(),
            changed_paths: changed_paths.clone(),
            revalidation_paths: if idx == 0 {
                revalidation_paths.clone()
            } else {
                Vec::new()
            },
            is_primary_root_event: idx == 0,
            git_changed: batch.git_changed,
            skills_or_rules_changed: batch.skills_or_rules_changed,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc as std_mpsc;

    fn temp_watch_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "orbit_watcher_{tag}_{}",
            &uuid::Uuid::new_v4().simple().to_string()[..8]
        ));
        std::fs::create_dir_all(&dir).expect("create temp watch dir");
        crate::platform::canonicalize_clean(&dir).unwrap_or(dir)
    }

    #[tokio::test]
    async fn memory_revalidation_receives_every_path_across_a_full_batch() -> anyhow::Result<()> {
        let project = tempfile::tempdir()?;
        let root = crate::platform::canonicalize_clean(project.path())?;
        let cwd = root
            .to_str()
            .ok_or_else(|| anyhow::anyhow!("workspace path"))?;
        let store = Arc::new(orbit_store::OrbitStore::open_in_memory()?);
        let engine = crate::memory::MemoryEngine::new(store.clone(), Default::default(), None);
        let draft = crate::memory::MemoryDraft {
            id: Some("watch".into()),
            title: "Storage".into(),
            content: "Keep the index local.".into(),
            category: orbit_protocol::MemoryCategory::Convention,
            status: Some(orbit_protocol::MemoryStatus::Confirmed),
            file_paths: vec!["src/index.rs".into()],
            tags: vec![],
        };
        engine.save(cwd, draft, None).await?;
        let root_key = watch_root_key(&root);
        let mut test_state = WatcherRegistryState::new(mpsc::channel(1).0);
        test_state.root_canonical_paths = HashMap::from([(root_key.clone(), root.clone())]);
        test_state.workspace_to_root =
            HashMap::from([("ws".into(), (root_key.clone(), cwd.into()))]);
        test_state.root_to_workspaces = HashMap::from([(root_key, HashSet::from(["ws".into()]))]);
        let state = Arc::new(Mutex::new(test_state));
        let (tx, mut rx) = mpsc::unbounded_channel();
        let callback: WatchCallback = Arc::new(move |batch| {
            let _ = tx.send(batch);
        });
        let mut event = Event::new(EventKind::Any);
        event.paths.extend(
            (0..MAX_COALESCED_PATHS_PER_EVENT).map(|i| root.join(format!("src/file{i}.rs"))),
        );
        event.paths.push(root.join("src/index.rs"));
        let mut pending = HashMap::new();
        ingest_raw_signal(&state, &mut pending, RawWatchSignal::Event(event));
        // Must stay debounced (not flushed synchronously before flush_pending_roots).
        assert!(rx.try_recv().is_err());
        flush_pending_roots(
            &state,
            &mut pending,
            Duration::ZERO,
            Duration::ZERO,
            &callback,
        );
        let batch = rx.try_recv()?;
        assert!(rx.try_recv().is_err());
        assert_eq!(batch.changed_paths.len(), MAX_COALESCED_PATHS_PER_EVENT);
        assert_eq!(
            batch.revalidation_paths.len(),
            MAX_COALESCED_PATHS_PER_EVENT + 1
        );
        assert!(batch.is_primary_root_event);
        engine.changed(&batch.cwd, batch.revalidation_paths).await?;
        assert_eq!(
            store.project_memory(cwd, "watch")?.map(|i| i.status),
            Some(orbit_protocol::MemoryStatus::NeedsRevalidation)
        );
        let path = root.join(".orbit/memory/watch.md");
        std::fs::write(
            &path,
            std::fs::read_to_string(&path)?.replace("Keep the index local.", "Rebuild locally."),
        )?;
        ingest_raw_signal(
            &state,
            &mut pending,
            RawWatchSignal::Event(Event::new(EventKind::Any).add_path(path)),
        );
        flush_pending_roots(
            &state,
            &mut pending,
            Duration::ZERO,
            Duration::ZERO,
            &callback,
        );
        let batch = rx.try_recv()?;
        engine.changed(&batch.cwd, batch.revalidation_paths).await?;
        assert_eq!(
            store.project_memory(cwd, "watch")?.map(|i| i.content),
            Some("Rebuild locally.".into())
        );
        Ok(())
    }

    #[test]
    fn classify_watched_path_ignores_build_and_git_object_noise_and_flags_git_and_rules() {
        let root = Path::new("/tmp/workspace_repo");

        // Ignored noisy directories
        assert!(classify_watched_path(root, &root.join(".git/objects/ab/1234")).is_none());
        assert!(classify_watched_path(root, &root.join(".git/logs/HEAD")).is_none());
        assert!(classify_watched_path(root, &root.join(".git/index.lock")).is_none());
        assert!(classify_watched_path(root, &root.join("target/debug/orbit")).is_none());
        assert!(classify_watched_path(root, &root.join("node_modules/pkg/index.js")).is_none());
        assert!(classify_watched_path(root, &root.join("apps/web/dist/bundle.js")).is_none());
        assert!(classify_watched_path(root, &root.join("apps/web/.next/cache/x")).is_none());
        assert!(classify_watched_path(root, &root.join("build/output.o")).is_none());
        assert!(classify_watched_path(root, &root.join(".DS_Store")).is_none());
        assert!(classify_watched_path(root, &root.join("src/.orbit-edit-123.tmp")).is_none());

        // High-signal git state files pass through with `is_git_state = true`
        let head = classify_watched_path(root, &root.join(".git/HEAD")).expect("git HEAD");
        assert_eq!(head.rel_path, ".git/HEAD");
        assert!(head.is_git_state);
        assert!(!head.is_skills_or_rules);

        let idx = classify_watched_path(root, &root.join(".git/index")).expect("git index");
        assert!(idx.is_git_state);

        // Rules & skills paths set `is_skills_or_rules = true`
        let rule = classify_watched_path(root, &root.join(".orbit/rules/rust.md")).expect("rule");
        assert!(rule.is_skills_or_rules);
        assert!(!rule.is_git_state);

        let agents_md = classify_watched_path(root, &root.join("AGENTS.md")).expect("AGENTS.md");
        assert!(agents_md.is_skills_or_rules);

        // Normal source file
        let src = classify_watched_path(root, &root.join("src/main.rs")).expect("src/main.rs");
        assert_eq!(src.rel_path, "src/main.rs");
        assert!(!src.is_git_state);
        assert!(!src.is_skills_or_rules);
    }

    #[tokio::test]
    async fn watcher_delivers_debounced_file_changes_ignores_git_objects_and_unwatches_cleanly() {
        let dir = temp_watch_dir("debounce");
        std::fs::create_dir_all(dir.join(".git/objects/aa")).expect("mkdir git objects");
        std::fs::create_dir_all(dir.join("src")).expect("mkdir src");

        let (tx, rx) = std_mpsc::channel::<WorkspaceWatchBatch>();
        let mgr = WorkspaceWatcherManager::with_debounce(Duration::from_millis(80), move |batch| {
            let _ = tx.send(batch);
        });

        assert!(mgr.watch_workspace("ws_test_1", &dir));
        assert_eq!(mgr.watched_root_count(), 1);
        assert_eq!(mgr.watched_workspace_count(), 1);

        // Give OS watcher a brief moment to settle initial watch registration (FSEvents/inotify)
        tokio::time::sleep(Duration::from_millis(120)).await;
        while rx.try_recv().is_ok() {}

        // 1. Writing under `.git/objects/` MUST be ignored and produce NO event
        std::fs::write(dir.join(".git/objects/aa/deadbeef"), "packdata").expect("write git obj");
        tokio::time::sleep(Duration::from_millis(220)).await;
        assert!(
            rx.try_recv().is_err(),
            ".git/objects writes must be ignored by workspace watcher"
        );

        // 2. Writing a normal file + `.orbit/rules/style.md` bursts should coalesce and deliver!
        std::fs::create_dir_all(dir.join(".orbit/rules")).expect("mkdir rules");
        std::fs::write(dir.join("src/lib.rs"), "pub fn hello() {}\n").expect("write src");
        std::fs::write(dir.join(".orbit/rules/style.md"), "# Style\n").expect("write rule");

        let mut saw_src = false;
        let mut saw_rules = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        while tokio::time::Instant::now() < deadline && !(saw_src && saw_rules) {
            while let Ok(batch) = rx.try_recv() {
                assert_eq!(batch.workspace_id, "ws_test_1");
                if batch.changed_paths.iter().any(|p| p == "src/lib.rs") {
                    saw_src = true;
                }
                if batch.skills_or_rules_changed {
                    saw_rules = true;
                }
            }
            if !(saw_src && saw_rules) {
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
        }
        assert!(saw_src, "expected debounced change event for src/lib.rs");
        assert!(
            saw_rules,
            "expected skills_or_rules_changed flag for .orbit/rules/style.md"
        );

        // 3. Unwatching removes the workspace and OS watch cleanly
        mgr.unwatch_workspace("ws_test_1");
        assert_eq!(mgr.watched_workspace_count(), 0);
        assert_eq!(mgr.watched_root_count(), 0);

        // 4. Watching a non-existent directory fails gracefully (never panics)
        assert!(!mgr.watch_workspace("ws_missing", &dir.join("does_not_exist")));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn debouncer_never_starves_quiet_workspace_under_ignored_spam_or_continuous_traffic() {
        let root_a = temp_watch_dir("busy-a");
        let root_b = temp_watch_dir("quiet-b");
        let (tx, rx) = std_mpsc::channel::<WorkspaceWatchBatch>();
        let mgr = WorkspaceWatcherManager::with_debounce_and_max_age(
            Duration::from_millis(60),
            Duration::from_millis(180),
            move |batch| {
                let _ = tx.send(batch);
            },
        );

        assert!(mgr.watch_workspace("ws_a", &root_a));
        assert!(mgr.watch_workspace("ws_b", &root_b));
        let raw_tx = mgr.state.lock().expect("state").raw_tx.clone();

        // Emit one real change in quiet `ws_b`, then hammer the debouncer every 10ms with:
        // (1) ignored `target/` & `.git/objects` spam, AND
        // (2) continuous real edits in busy `ws_a`.
        raw_tx
            .send(RawWatchSignal::Event(Event {
                kind: EventKind::Modify(notify::event::ModifyKind::Any),
                paths: vec![root_b.join("src/quiet.rs")],
                attrs: Default::default(),
            }))
            .await
            .expect("send ws_b");

        let start = Instant::now();
        let mut saw_b_at: Option<Duration> = None;
        let mut saw_a_at: Option<Duration> = None;
        for tick in 0..35u32 {
            raw_tx
                .send(RawWatchSignal::Event(Event {
                    kind: EventKind::Modify(notify::event::ModifyKind::Any),
                    paths: vec![
                        root_a.join("target/debug/out.o"),
                        root_a.join(".git/objects/ab/1234"),
                        root_a.join(format!("src/busy_{tick}.rs")),
                    ],
                    attrs: Default::default(),
                }))
                .await
                .expect("send spam");
            tokio::time::sleep(Duration::from_millis(10)).await;
            while let Ok(batch) = rx.try_recv() {
                if batch.workspace_id == "ws_b" && saw_b_at.is_none() {
                    saw_b_at = Some(start.elapsed());
                }
                if batch.workspace_id == "ws_a" && saw_a_at.is_none() {
                    saw_a_at = Some(start.elapsed());
                }
            }
            if saw_b_at.is_some() && saw_a_at.is_some() {
                break;
            }
        }

        assert!(
            saw_b_at.is_some(),
            "quiet workspace ws_b must flush on debounce even under continuous ignored + busy-ws traffic"
        );
        assert!(
            saw_a_at.is_some(),
            "busy workspace ws_a must flush within max_batch_age even under continuous writes"
        );
        {
            let guard = mgr.state.lock().expect("state");
            assert_eq!(
                guard.root_watched_dirs.len(),
                2,
                "each watched root must track its exact owned OS directory set"
            );
            let os_guard = guard.os_watcher.lock().expect("os_watcher");
            assert!(
                os_guard.watcher.is_some(),
                "all watched roots multiplex onto one shared OS watcher"
            );
        }
        mgr.unwatch_workspace("ws_a");
        assert_eq!(mgr.state.lock().expect("state").root_watched_dirs.len(), 1);
        mgr.unwatch_workspace("ws_b");
        {
            let guard = mgr.state.lock().expect("state");
            assert_eq!(guard.root_watched_dirs.len(), 0);
            let os_guard = guard.os_watcher.lock().expect("os_watcher");
            assert!(
                os_guard.watcher.is_none() && os_guard.dir_refcounts.is_empty(),
                "shared OS watcher and refcounts must drop to zero when idle"
            );
        }

        // Externally deleting a watched directory automatically evicts its watches without leaking.
        let transient_root = temp_watch_dir("externally-deleted");
        assert!(mgr.watch_workspace("ws_ext_del", &transient_root));
        assert_eq!(mgr.watched_root_count(), 1);
        std::fs::remove_dir_all(&transient_root).expect("rm transient_root");
        raw_tx
            .send(RawWatchSignal::Event(Event {
                kind: EventKind::Remove(notify::event::RemoveKind::Folder),
                paths: vec![transient_root.clone()],
                attrs: Default::default(),
            }))
            .await
            .expect("send remove");
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        while tokio::time::Instant::now() < deadline && mgr.watched_root_count() > 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            mgr.watched_root_count(),
            0,
            "externally deleted workspace directory must automatically release its watch entry"
        );

        let _ = std::fs::remove_dir_all(&root_a);
        let _ = std::fs::remove_dir_all(&root_b);
    }

    #[test]
    fn should_skip_dir_on_watch_prunes_noisy_dirs_and_preserves_git_state() {
        assert!(!should_skip_dir_on_watch(&[]));
        assert!(!should_skip_dir_on_watch(&[".git".into()]));
        assert!(!should_skip_dir_on_watch(&[".git".into(), "refs".into()]));
        assert!(!should_skip_dir_on_watch(&[
            ".git".into(),
            "refs".into(),
            "heads".into()
        ]));
        assert!(!should_skip_dir_on_watch(&[
            ".git".into(),
            "worktrees".into()
        ]));
        assert!(should_skip_dir_on_watch(&[".git".into(), "objects".into()]));
        assert!(should_skip_dir_on_watch(&[".git".into(), "logs".into()]));
        assert!(should_skip_dir_on_watch(&["node_modules".into()]));
        assert!(should_skip_dir_on_watch(&["apps".into(), ".venv".into()]));
        assert!(should_skip_dir_on_watch(&["subrepo".into(), ".git".into()]));
        assert!(!should_skip_dir_on_watch(&["src".into(), "daemon".into()]));
    }

    #[tokio::test]
    async fn per_root_dir_cap_cooldown_and_async_unwatch_race_work_cleanly() {
        let dir = temp_watch_dir("cap_and_async");
        std::fs::create_dir_all(dir.join("src")).expect("mkdir src");
        std::fs::create_dir_all(dir.join(".git/objects/00")).expect("mkdir git objects");
        std::fs::create_dir_all(dir.join(".git/refs/heads")).expect("mkdir git refs");
        std::fs::create_dir_all(dir.join("node_modules/pkg/sub")).expect("mkdir node_modules");
        for i in 0..10 {
            std::fs::create_dir_all(dir.join(format!("dir_{i}/nested"))).expect("mkdir sub");
        }

        let mgr = WorkspaceWatcherManager::with_debounce(Duration::from_millis(50), |_| {});

        // 1. Direct `watch_workspace_inner` with a tight dir cap stops promptly & marks truncated
        //    on platforms using per-directory BFS watches (Linux), and succeeds on macOS/Windows.
        let gen1 = {
            let mut guard = mgr.state.lock().expect("state");
            guard.alloc_watch_gen("ws_cap_1")
        };
        assert!(watch_workspace_inner(
            &mgr.state,
            "ws_cap_1",
            &dir,
            Some(gen1),
            4
        ));
        assert_eq!(mgr.watched_root_count(), 1);
        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        {
            assert!(mgr.watched_dir_count(&dir) <= 4);
            assert!(mgr.is_root_truncated(&dir));
        }

        // Second workspace on same root joins in O(1) without duplicating root watchers
        assert!(mgr.watch_workspace("ws_cap_2", &dir));
        assert_eq!(mgr.watched_root_count(), 1);
        assert_eq!(mgr.watched_workspace_count(), 2);

        mgr.unwatch_workspace("ws_cap_1");
        mgr.unwatch_workspace("ws_cap_2");
        assert_eq!(mgr.watched_root_count(), 0);

        // 2. Cooldown negative cache prevents immediate re-scan of recently failed roots
        let canon = crate::platform::canonicalize_clean(&dir).unwrap_or_else(|_| dir.clone());
        let canon_key = watch_root_key(&canon);
        {
            let mut guard = mgr.state.lock().expect("state");
            guard
                .failed_roots
                .insert(canon_key.clone(), Instant::now() + WATCH_FAILURE_COOLDOWN);
        }
        assert!(!mgr.watch_workspace("ws_cooldown", &dir));
        assert_eq!(mgr.watched_root_count(), 0);
        {
            let mut guard = mgr.state.lock().expect("state");
            guard.failed_roots.remove(&canon_key);
        }

        // 3. `watch_workspace_async` returns immediately and `unwatch_workspace` cancels cleanly
        mgr.watch_workspace_async("ws_async_cancel", &dir);
        mgr.unwatch_workspace("ws_async_cancel");
        tokio::time::sleep(Duration::from_millis(80)).await;
        assert_eq!(mgr.watched_workspace_count(), 0);
        assert_eq!(mgr.watched_root_count(), 0);

        // 4. `watch_workspace_async` succeeds in background
        mgr.watch_workspace_async("ws_async_ok", &dir);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        while tokio::time::Instant::now() < deadline && mgr.watched_workspace_count() == 0 {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(mgr.watched_workspace_count(), 1);
        assert_eq!(mgr.watched_root_count(), 1);
        mgr.unwatch_workspace("ws_async_ok");
        assert_eq!(mgr.watched_root_count(), 0);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn transient_deleted_subdir_enoent_does_not_poison_root_truncated() {
        let dir = temp_watch_dir("transient_enoent");
        std::fs::create_dir_all(dir.join("src")).expect("mkdir src");

        let mgr = WorkspaceWatcherManager::with_debounce(Duration::from_millis(50), |_| {});
        assert!(mgr.watch_workspace("ws_enoent", &dir));
        assert!(!mgr.is_root_truncated(&dir));

        // Error classifier distinguishes transient NotFound/PermissionDenied from ENOSPC/EMFILE.
        let enoent_err = notify::Error::io(std::io::Error::from(std::io::ErrorKind::NotFound));
        assert!(is_transient_missing_watch_error(&enoent_err));
        assert!(!is_watch_limit_or_resource_error(&enoent_err));

        let max_watch_err = notify::Error::new(notify::ErrorKind::MaxFilesWatch);
        assert!(is_watch_limit_or_resource_error(&max_watch_err));
        assert!(!is_transient_missing_watch_error(&max_watch_err));

        #[cfg(not(any(target_os = "macos", target_os = "windows")))]
        {
            let canon = crate::platform::canonicalize_clean(&dir).unwrap_or_else(|_| dir.clone());
            let canon_key = watch_root_key(&canon);
            let vanished_subdir = canon.join("ephemeral_tmp_dir_that_vanished");
            // Attaching a dynamic watch on an already-deleted subdirectory MUST NOT mark root_truncated.
            let discovered =
                attach_dynamic_subdir_watches(&mgr.state, &canon_key, &canon, &vanished_subdir);
            assert!(discovered.is_empty());
            assert!(
                !mgr.is_root_truncated(&dir),
                "transient ENOENT subdir must NEVER poison root_truncated"
            );
        }

        mgr.unwatch_workspace("ws_enoent");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn windows_watcher_keys_and_prefix_stripping_are_case_insensitive_and_preserve_rel_case() {
        assert_eq!(
            normalize_watch_root_key(Path::new(r"\\?\C:\Users\Alice\Repo\"), true),
            normalize_watch_root_key(Path::new(r"c:/users/alice/repo"), true)
        );
        // POSIX keeps case-sensitivity.
        assert_ne!(
            normalize_watch_root_key(Path::new("/Users/Alice/Repo"), false),
            normalize_watch_root_key(Path::new("/users/alice/repo"), false)
        );

        let classified = classify_watched_path_with_case(
            Path::new(r"C:\Users\Alice\Repo"),
            Path::new(r"\\?\c:\users\alice\repo\src\MyModule.rs"),
            true,
        )
        .expect("case-insensitive Windows prefix should match");
        assert_eq!(classified.rel_path, "src/MyModule.rs");
        assert!(!classified.is_git_state);

        // Must not false-match sibling directory sharing a string prefix (`Repo2`).
        assert!(
            classify_watched_path_with_case(
                Path::new(r"C:\Users\Alice\Repo"),
                Path::new(r"C:\Users\Alice\Repo2\src\lib.rs"),
                true,
            )
            .is_none()
        );
    }

    #[tokio::test]
    async fn watcher_rescan_signal_emits_git_and_files_refresh_batch() {
        let dir = temp_watch_dir("rescan_overflow");
        let (tx, rx) = std_mpsc::channel::<WorkspaceWatchBatch>();
        let mgr = WorkspaceWatcherManager::with_debounce(Duration::from_millis(40), move |batch| {
            let _ = tx.send(batch);
        });
        assert!(mgr.watch_workspace("ws_rescan", &dir));
        let canon = crate::platform::canonicalize_clean(&dir).unwrap_or_else(|_| dir.clone());
        let root_key = watch_root_key(&canon);
        let raw_tx = mgr.state.lock().expect("state").raw_tx.clone();
        raw_tx
            .send(RawWatchSignal::Rescan { root_key })
            .await
            .expect("send rescan");

        let batch = tokio::task::spawn_blocking(move || rx.recv_timeout(Duration::from_secs(2)))
            .await
            .expect("join")
            .expect("must receive rescan batch");
        assert_eq!(batch.workspace_id, "ws_rescan");
        assert!(batch.git_changed);
        assert!(batch.skills_or_rules_changed);
        assert!(batch.changed_paths.iter().any(|p| p == "."));
        assert!(batch.revalidation_paths.iter().any(|p| p == "."));

        mgr.unwatch_workspace("ws_rescan");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn deleted_and_recreated_subdirectory_keeps_delivering_events_without_refcount_inflation()
    {
        let dir = temp_watch_dir("recreate_sub");
        let sub = dir.join("src/feature");
        std::fs::create_dir_all(&sub).expect("mkdir sub");

        let (tx, rx) = std_mpsc::channel::<WorkspaceWatchBatch>();
        let mgr = WorkspaceWatcherManager::with_debounce(Duration::from_millis(50), move |batch| {
            let _ = tx.send(batch);
        });
        assert!(mgr.watch_workspace("ws_rec", &dir));
        let initial_dirs = mgr.watched_dir_count(&dir);
        tokio::time::sleep(Duration::from_millis(100)).await;
        while rx.try_recv().is_ok() {}

        // Delete and recreate `src/feature` (`git switch` / `rm -rf && mkdir`), then write a file inside it.
        std::fs::remove_dir_all(&sub).expect("rm sub");
        tokio::time::sleep(Duration::from_millis(120)).await;
        std::fs::create_dir_all(&sub).expect("re-mkdir sub");
        tokio::time::sleep(Duration::from_millis(120)).await;
        while rx.try_recv().is_ok() {}

        std::fs::write(sub.join("mod.rs"), "pub fn v2() {}\n").expect("write recreated mod.rs");
        let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
        let mut saw_mod = false;
        while tokio::time::Instant::now() < deadline && !saw_mod {
            while let Ok(batch) = rx.try_recv() {
                if batch
                    .changed_paths
                    .iter()
                    .any(|p| p == "src/feature/mod.rs")
                {
                    saw_mod = true;
                }
            }
            if !saw_mod {
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
        }
        assert!(
            saw_mod,
            "recreated subdirectory must rebind OS watch and deliver file changes"
        );
        assert_eq!(
            mgr.watched_dir_count(&dir),
            initial_dirs,
            "deleting and recreating subdirectory must not inflate watched_dir_count"
        );

        mgr.unwatch_workspace("ws_rec");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn classify_watched_path_ignores_nested_orbit_dev_worktrees_but_allows_direct_worktree_root() {
        let repo_root = Path::new("/repo/orbit");
        assert!(
            classify_watched_path_with_case(
                repo_root,
                Path::new("/repo/orbit/.orbit-dev/wave2-perf/crates/lib.rs"),
                false,
            )
            .is_none(),
            "nested .orbit-dev worktree inside watched parent repo must be ignored"
        );

        let direct_wt_root = Path::new("/repo/orbit/.orbit-dev/wave2-perf");
        let direct_change = classify_watched_path_with_case(
            direct_wt_root,
            Path::new("/repo/orbit/.orbit-dev/wave2-perf/crates/lib.rs"),
            false,
        )
        .expect("file inside directly watched .orbit-dev worktree root must still classify");
        assert_eq!(direct_change.rel_path, "crates/lib.rs");
    }
}
