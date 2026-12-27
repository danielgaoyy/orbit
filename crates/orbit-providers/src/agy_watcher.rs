//! Process-wide event-driven filesystem watcher for Antigravity brain directories.
//!
//! All Antigravity sessions in an Orbit daemon share a single OS-native `notify::RecommendedWatcher`
//! (`inotify` on Linux, `FSEvents` on macOS, `ReadDirectoryChangesW` on Windows) registered with
//! `RecursiveMode::NonRecursive` on leaf transcript/message directories only. This eliminates 200ms
//! idle polling while keeping `fs.inotify.max_user_watches` usage O(active sessions).
//!
//! Design invariants:
//! - Watch health is scoped per handle rather than permanently degrading the whole daemon when a
//!   single directory fails `watcher.watch()`, with automatic self-recovery on reconcile/unwatch.
//! - Paths are pre-canonicalized on registration (`orbit-agy-watcher` control thread), and the
//!   `notify` callback performs zero blocking filesystem syscalls (`std::fs::canonicalize`) and
//!   routes events via O(path depth) hash-map lookups under `routes` (never nested with
//!   `watcher.watch`/`unwatch`, eliminating AB-BA deadlocks).

use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, mpsc as std_mpsc};
use std::time::{Duration, Instant};

use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::mpsc;
use tracing::{debug, warn};

static GLOBAL_WATCHER: OnceLock<Arc<AgyBrainWatcher>> = OnceLock::new();

/// Minimum interval between automatic retry attempts for a handle's previously failed OS watches
/// when triggered by periodic safety-net reconciliation (dropped handles or target changes retry
/// immediately).
const FAILED_WATCH_RETRY_COOLDOWN: Duration = Duration::from_secs(2);

trait WatchBackend: Send + 'static {
    fn watch_dir(&mut self, path: &Path) -> notify::Result<()>;
    fn unwatch_dir(&mut self, path: &Path) -> notify::Result<()>;
}

impl WatchBackend for RecommendedWatcher {
    fn watch_dir(&mut self, path: &Path) -> notify::Result<()> {
        self.watch(path, RecursiveMode::NonRecursive)
    }

    fn unwatch_dir(&mut self, path: &Path) -> notify::Result<()> {
        self.unwatch(path)
    }
}

#[derive(Debug, Clone)]
struct HandleRoute {
    target_pairs: Vec<(PathBuf, PathBuf)>,
    effective_dirs: HashSet<PathBuf>,
    indexed_prefixes: Vec<PathBuf>,
    indexed_bare_dirs: Vec<PathBuf>,
    tx: mpsc::Sender<()>,
    needs_reconcile: Arc<AtomicBool>,
}

/// Lock-minimal, syscall-free event routing table indexed by pre-canonicalized watched prefixes
/// and ancestor directories so `notify` callbacks run in O(path depth) with zero filesystem I/O.
#[derive(Debug, Default)]
struct RouteTable {
    handles: HashMap<u64, HandleRoute>,
    by_prefix: HashMap<PathBuf, HashSet<u64>>,
    by_bare_dir: HashMap<PathBuf, HashSet<u64>>,
}

impl RouteTable {
    fn upsert(&mut self, handle_id: u64, route: HandleRoute) {
        self.remove(handle_id);
        for prefix in &route.indexed_prefixes {
            self.by_prefix
                .entry(prefix.clone())
                .or_default()
                .insert(handle_id);
        }
        for dir in &route.indexed_bare_dirs {
            self.by_bare_dir
                .entry(dir.clone())
                .or_default()
                .insert(handle_id);
        }
        self.handles.insert(handle_id, route);
    }

    fn remove(&mut self, handle_id: u64) {
        let Some(old) = self.handles.remove(&handle_id) else {
            return;
        };
        for prefix in old.indexed_prefixes {
            if let Some(set) = self.by_prefix.get_mut(&prefix) {
                set.remove(&handle_id);
                if set.is_empty() {
                    self.by_prefix.remove(&prefix);
                }
            }
        }
        for dir in old.indexed_bare_dirs {
            if let Some(set) = self.by_bare_dir.get_mut(&dir) {
                set.remove(&handle_id);
                if set.is_empty() {
                    self.by_bare_dir.remove(&dir);
                }
            }
        }
    }

    fn collect_matching_senders(
        &self,
        event_paths: &[PathBuf],
        may_invalidate_leaf: bool,
    ) -> Vec<mpsc::Sender<()>> {
        if event_paths.is_empty() {
            return self
                .handles
                .values()
                .filter(|entry| !entry.effective_dirs.is_empty())
                .map(|entry| {
                    if may_invalidate_leaf {
                        entry.needs_reconcile.store(true, Ordering::Release);
                    }
                    entry.tx.clone()
                })
                .collect();
        }

        let mut matched_ids: HashSet<u64> = HashSet::new();
        for ep in event_paths {
            if let Some(bare_handles) = self.by_bare_dir.get(ep) {
                for &hid in bare_handles {
                    matched_ids.insert(hid);
                }
            }
            for anc in ep.ancestors() {
                if let Some(prefix_handles) = self.by_prefix.get(anc) {
                    for &hid in prefix_handles {
                        if !matched_ids.contains(&hid)
                            && let Some(route) = self.handles.get(&hid)
                            && handle_matches_event_path(route, ep)
                        {
                            matched_ids.insert(hid);
                        }
                    }
                }
            }
        }

        matched_ids
            .into_iter()
            .filter_map(|hid| {
                self.handles.get(&hid).map(|r| {
                    if may_invalidate_leaf {
                        r.needs_reconcile.store(true, Ordering::Release);
                    }
                    r.tx.clone()
                })
            })
            .collect()
    }
}

fn build_handle_route(
    target_pairs: Vec<(PathBuf, PathBuf)>,
    effective_dirs: HashSet<PathBuf>,
    tx: mpsc::Sender<()>,
    needs_reconcile: Arc<AtomicBool>,
) -> HandleRoute {
    let mut prefix_set: HashSet<PathBuf> = HashSet::new();
    let mut bare_dir_set: HashSet<PathBuf> = HashSet::new();
    for (leaf, effective) in &target_pairs {
        if effective == leaf {
            prefix_set.insert(leaf.clone());
        } else {
            bare_dir_set.insert(effective.clone());
            if let Some(next_step) = first_child_toward_leaf(effective, leaf) {
                prefix_set.insert(next_step);
            } else {
                prefix_set.insert(leaf.clone());
            }
        }
    }
    HandleRoute {
        target_pairs,
        effective_dirs,
        indexed_prefixes: prefix_set.into_iter().collect(),
        indexed_bare_dirs: bare_dir_set.into_iter().collect(),
        tx,
        needs_reconcile,
    }
}

/// Given an ancestor `effective` and descendant `leaf`, returns `effective/<first_component>`
/// so sibling directories under `effective` are rejected in O(1) without touching the handle.
fn first_child_toward_leaf(effective: &Path, leaf: &Path) -> Option<PathBuf> {
    let rel = leaf.strip_prefix(effective).ok()?;
    let first = rel.components().next()?;
    Some(effective.join(first.as_os_str()))
}

#[derive(Debug)]
struct ManagerHandleEntry {
    desired_leaves: Vec<PathBuf>,
    target_pairs: Vec<(PathBuf, PathBuf)>,
    effective_dirs: HashSet<PathBuf>,
    failed_dirs: HashSet<PathBuf>,
    last_failed_retry_at: Option<Instant>,
    tx: mpsc::Sender<()>,
    reconcile_queued: Arc<AtomicBool>,
    needs_reconcile: Arc<AtomicBool>,
    healthy: Arc<AtomicBool>,
}

enum WatcherCmd {
    Subscribe {
        handle_id: u64,
        desired_leaves: Vec<PathBuf>,
        tx: mpsc::Sender<()>,
        reconcile_queued: Arc<AtomicBool>,
        needs_reconcile: Arc<AtomicBool>,
        handle_healthy: Arc<AtomicBool>,
    },
    SetTargets {
        handle_id: u64,
        desired_leaves: Vec<PathBuf>,
    },
    Reconcile {
        handle_id: u64,
    },
    Remove {
        handle_id: u64,
    },
    #[cfg(test)]
    Inspect {
        reply: std_mpsc::Sender<(usize, HashMap<u64, Vec<PathBuf>>)>,
    },
}

struct ManagerState<W: WatchBackend> {
    watcher: Option<W>,
    handles: HashMap<u64, ManagerHandleEntry>,
    watched_dir_handles: HashMap<PathBuf, HashSet<u64>>,
    routes: Arc<Mutex<RouteTable>>,
    backend_healthy: Arc<AtomicBool>,
}

impl<W: WatchBackend> ManagerState<W> {
    fn new(
        watcher: Option<W>,
        routes: Arc<Mutex<RouteTable>>,
        backend_healthy: Arc<AtomicBool>,
    ) -> Self {
        Self {
            watcher,
            handles: HashMap::new(),
            watched_dir_handles: HashMap::new(),
            routes,
            backend_healthy,
        }
    }

    fn subscribe_handle(
        &mut self,
        handle_id: u64,
        desired_leaves: Vec<PathBuf>,
        tx: mpsc::Sender<()>,
        reconcile_queued: Arc<AtomicBool>,
        needs_reconcile: Arc<AtomicBool>,
        healthy: Arc<AtomicBool>,
    ) {
        let normalized_leaves = normalize_unique_leaves(desired_leaves);
        self.handles.insert(
            handle_id,
            ManagerHandleEntry {
                desired_leaves: normalized_leaves,
                target_pairs: Vec::new(),
                effective_dirs: HashSet::new(),
                failed_dirs: HashSet::new(),
                last_failed_retry_at: None,
                tx,
                reconcile_queued,
                needs_reconcile,
                healthy,
            },
        );
        self.reconcile_handle(handle_id, true);
    }

    fn apply_handle_targets(&mut self, handle_id: u64, desired_leaves: Vec<PathBuf>) {
        let normalized_leaves = normalize_unique_leaves(desired_leaves);
        let Some(entry) = self.handles.get_mut(&handle_id) else {
            return;
        };
        let targets_changed = entry.desired_leaves != normalized_leaves;
        if targets_changed {
            entry.desired_leaves = normalized_leaves;
            entry.needs_reconcile.store(true, Ordering::Release);
        }
        self.reconcile_handle(handle_id, targets_changed);
    }

    fn clear_reconcile_queued(&self, handle_id: u64) {
        if let Some(entry) = self.handles.get(&handle_id) {
            entry.reconcile_queued.store(false, Ordering::Release);
        }
    }

    fn reconcile_handle(&mut self, handle_id: u64, force_retry_failed: bool) {
        let Some((desired_leaves, tx, needs_reconcile)) = self.handles.get(&handle_id).map(|h| {
            (
                h.desired_leaves.clone(),
                h.tx.clone(),
                Arc::clone(&h.needs_reconcile),
            )
        }) else {
            return;
        };

        // Reconcile up to a small bound so parent->child directory creation races resolve cleanly.
        for _ in 0..8 {
            // Clear `needs_reconcile` BEFORE inspecting filesystem state so a concurrent `Remove`
            // or `Modify(Name)` arriving on the `notify` thread during reconciliation sets it back
            // to `true` and can never be clobbered by a trailing `store(false)`.
            needs_reconcile.store(false, Ordering::Release);

            let mut desired_pairs: Vec<(PathBuf, PathBuf)> =
                Vec::with_capacity(desired_leaves.len());
            let mut candidate_effective: HashSet<PathBuf> = HashSet::new();
            let mut has_ancestor_fallback = false;
            for leaf in &desired_leaves {
                if let Some(eff) = resolve_effective_watch_dir(leaf) {
                    if &eff != leaf {
                        has_ancestor_fallback = true;
                    }
                    candidate_effective.insert(eff.clone());
                    desired_pairs.push((leaf.clone(), eff));
                }
            }

            let (old_effective, old_pairs, had_failed_dirs, cooldown_elapsed) =
                match self.handles.get(&handle_id) {
                    Some(h) => {
                        let had_failed = !h.failed_dirs.is_empty();
                        let elapsed = force_retry_failed
                            || h.last_failed_retry_at
                                .is_none_or(|t| t.elapsed() >= FAILED_WATCH_RETRY_COOLDOWN);
                        (
                            h.effective_dirs.clone(),
                            h.target_pairs.clone(),
                            had_failed,
                            elapsed,
                        )
                    }
                    None => return,
                };

            let unchanged = candidate_effective == old_effective
                && old_pairs == desired_pairs
                && !had_failed_dirs;
            if unchanged {
                let missing_any = desired_pairs.len() < desired_leaves.len();
                if has_ancestor_fallback || missing_any {
                    needs_reconcile.store(true, Ordering::Release);
                }
                return;
            }
            // If only failed dirs remain and the retry cooldown hasn't elapsed yet, avoid
            // hammering `inotify_add_watch` and warning logs on every 500ms fallback tick.
            if had_failed_dirs
                && !cooldown_elapsed
                && old_pairs == desired_pairs
                && candidate_effective.difference(&old_effective).all(|dir| {
                    self.handles
                        .get(&handle_id)
                        .is_some_and(|h| h.failed_dirs.contains(dir))
                })
            {
                return;
            }

            // Publish union of old + candidate routes before registering OS watches so there is
            // zero blind gap, and release `routes` immediately before calling `watch_dir`/`unwatch_dir`
            // so we can never AB-BA deadlock with `notify`'s event callback thread.
            let pre_effective: HashSet<PathBuf> = old_effective
                .iter()
                .chain(candidate_effective.iter())
                .cloned()
                .collect();
            let mut pre_pairs = desired_pairs.clone();
            for pair in &old_pairs {
                if !pre_pairs.contains(pair) {
                    pre_pairs.push(pair.clone());
                }
            }
            {
                let mut routes = match self.routes.lock() {
                    Ok(g) => g,
                    Err(poisoned) => poisoned.into_inner(),
                };
                routes.upsert(
                    handle_id,
                    build_handle_route(
                        pre_pairs,
                        pre_effective,
                        tx.clone(),
                        Arc::clone(&needs_reconcile),
                    ),
                );
            }

            let mut applied_effective = old_effective.clone();
            let mut failed_dirs: HashSet<PathBuf> = HashSet::new();
            let mut watch_race_retry = false;
            let mut mutated_os_watches = false;
            let mut added_effective_dir = false;

            // Add new watches before dropping old ones so parent->child upgrades have no blind gap.
            for dir in candidate_effective.difference(&old_effective) {
                let dir_handles = self.watched_dir_handles.entry(dir.clone()).or_default();
                let need_os_watch = dir_handles.is_empty();
                let mut ok = true;
                if need_os_watch {
                    if let Some(ref mut watcher) = self.watcher {
                        if let Err(err) = watcher.watch_dir(dir) {
                            ok = false;
                            if !dir.is_dir() {
                                watch_race_retry = true;
                            } else {
                                let already_failed = self
                                    .handles
                                    .get(&handle_id)
                                    .is_some_and(|h| h.failed_dirs.contains(dir));
                                if !already_failed {
                                    warn!(
                                        handle_id,
                                        path = %dir.display(),
                                        error = %err,
                                        "Failed to register OS watch on Antigravity brain directory; enabling per-handle periodic safety-net polling"
                                    );
                                } else {
                                    debug!(
                                        handle_id,
                                        path = %dir.display(),
                                        error = %err,
                                        "Retry to register OS watch on Antigravity brain directory still failed"
                                    );
                                }
                                failed_dirs.insert(dir.clone());
                            }
                        } else {
                            mutated_os_watches = true;
                        }
                    } else {
                        ok = false;
                        failed_dirs.insert(dir.clone());
                        self.backend_healthy.store(false, Ordering::Release);
                    }
                }
                if ok {
                    dir_handles.insert(handle_id);
                    applied_effective.insert(dir.clone());
                    added_effective_dir = true;
                } else if need_os_watch {
                    self.watched_dir_handles.remove(dir);
                }
            }

            for dir in old_effective.difference(&candidate_effective) {
                if let Some(dir_handles) = self.watched_dir_handles.get_mut(dir) {
                    dir_handles.remove(&handle_id);
                    if dir_handles.is_empty() {
                        self.watched_dir_handles.remove(dir);
                        if let Some(ref mut watcher) = self.watcher
                            && watcher.unwatch_dir(dir).is_ok()
                        {
                            mutated_os_watches = true;
                        }
                    }
                }
                applied_effective.remove(dir);
            }

            let handle_ok = self.watcher.is_some() && failed_dirs.is_empty();
            let active_pairs: Vec<(PathBuf, PathBuf)> = desired_pairs
                .iter()
                .filter(|(_, eff)| applied_effective.contains(eff))
                .cloned()
                .collect();
            if let Some(entry) = self.handles.get_mut(&handle_id) {
                let missing_any = desired_pairs.len() < desired_leaves.len();
                let still_pending =
                    has_ancestor_fallback || missing_any || !failed_dirs.is_empty() || !handle_ok;
                entry.effective_dirs = applied_effective.clone();
                entry.target_pairs = desired_pairs;
                entry.last_failed_retry_at = (!failed_dirs.is_empty()).then(Instant::now);
                entry.failed_dirs = failed_dirs;
                if still_pending {
                    entry.needs_reconcile.store(true, Ordering::Release);
                }
                entry.healthy.store(handle_ok, Ordering::Release);
            }
            {
                let mut routes = match self.routes.lock() {
                    Ok(g) => g,
                    Err(poisoned) => poisoned.into_inner(),
                };
                if self.handles.contains_key(&handle_id) {
                    routes.upsert(
                        handle_id,
                        build_handle_route(
                            active_pairs,
                            applied_effective,
                            tx.clone(),
                            Arc::clone(&needs_reconcile),
                        ),
                    );
                }
            }

            // `subscribe()` and `set_targets()` enqueue asynchronously onto `orbit-agy-watcher`.
            // Send one coalesced wakeup once a new effective directory watch is active so any
            // file write that landed during the async registration window (before `inotify` /
            // `FSEvents` / `ReadDirectoryChangesW` attached) is caught immediately instead of
            // waiting for the safety-net poll.
            if added_effective_dir {
                let _ = tx.try_send(());
            }

            #[cfg(target_os = "macos")]
            if mutated_os_watches {
                self.nudge_handles_after_fsevents_restart(Some(handle_id));
            }
            #[cfg(not(target_os = "macos"))]
            let _ = mutated_os_watches;

            if watch_race_retry {
                continue;
            }
            if !has_ancestor_fallback {
                break;
            }
            let deeper_appeared = self.handles.get(&handle_id).is_some_and(|h| {
                h.target_pairs
                    .iter()
                    .any(|(leaf, eff)| resolve_effective_watch_dir(leaf).as_ref() != Some(eff))
            });
            if !deeper_appeared {
                break;
            }
        }
    }

    #[cfg(target_os = "macos")]
    fn nudge_handles_after_fsevents_restart(&self, exclude_handle_id: Option<u64>) {
        // `notify::FsEventWatcher` stops and recreates the process-wide `FSEventStream` with
        // `kFSEventStreamEventIdSinceNow` whenever watched paths change. Nudge other live
        // handles once so a write landing during that stream restart can never be silently lost.
        for (&id, entry) in &self.handles {
            if Some(id) != exclude_handle_id && !entry.effective_dirs.is_empty() {
                let _ = entry.tx.try_send(());
            }
        }
    }

    fn remove_handle(&mut self, handle_id: u64) {
        let Some(removed) = self.handles.remove(&handle_id) else {
            return;
        };
        {
            let mut routes = match self.routes.lock() {
                Ok(g) => g,
                Err(poisoned) => poisoned.into_inner(),
            };
            routes.remove(handle_id);
        }
        let mut mutated_os_watches = false;
        let mut freed_os_watch = false;
        for dir in removed.effective_dirs {
            if let Some(dir_handles) = self.watched_dir_handles.get_mut(&dir) {
                dir_handles.remove(&handle_id);
                if dir_handles.is_empty() {
                    self.watched_dir_handles.remove(&dir);
                    if let Some(ref mut watcher) = self.watcher
                        && watcher.unwatch_dir(&dir).is_ok()
                    {
                        mutated_os_watches = true;
                        freed_os_watch = true;
                    }
                }
            }
        }
        #[cfg(target_os = "macos")]
        if mutated_os_watches {
            self.nudge_handles_after_fsevents_restart(None);
        }
        #[cfg(not(target_os = "macos"))]
        let _ = mutated_os_watches;

        // If dropping this handle freed OS watch capacity (e.g. after transient `ENOSPC`),
        // immediately attempt self-recovery on any remaining degraded handles.
        if freed_os_watch {
            let degraded_ids: Vec<u64> = self
                .handles
                .iter()
                .filter_map(|(&id, entry)| (!entry.failed_dirs.is_empty()).then_some(id))
                .collect();
            for id in degraded_ids {
                self.reconcile_handle(id, true);
            }
        }
    }
}

fn run_watcher_manager<W: WatchBackend>(
    mut state: ManagerState<W>,
    cmd_rx: std_mpsc::Receiver<WatcherCmd>,
) {
    while let Ok(cmd) = cmd_rx.recv() {
        match cmd {
            WatcherCmd::Subscribe {
                handle_id,
                desired_leaves,
                tx,
                reconcile_queued,
                needs_reconcile,
                handle_healthy,
            } => {
                state.subscribe_handle(
                    handle_id,
                    desired_leaves,
                    tx,
                    reconcile_queued,
                    needs_reconcile,
                    handle_healthy,
                );
            }
            WatcherCmd::SetTargets {
                handle_id,
                desired_leaves,
            } => {
                state.apply_handle_targets(handle_id, desired_leaves);
            }
            WatcherCmd::Reconcile { handle_id } => {
                state.clear_reconcile_queued(handle_id);
                state.reconcile_handle(handle_id, false);
            }
            WatcherCmd::Remove { handle_id } => {
                state.remove_handle(handle_id);
            }
            #[cfg(test)]
            WatcherCmd::Inspect { reply } => {
                let dir_count = state.watched_dir_handles.len();
                let handle_dirs = state
                    .handles
                    .iter()
                    .map(|(&id, entry)| {
                        let mut dirs: Vec<PathBuf> = entry.effective_dirs.iter().cloned().collect();
                        dirs.sort();
                        (id, dirs)
                    })
                    .collect();
                let _ = reply.send((dir_count, handle_dirs));
            }
        }
    }
}

/// Shared OS-native file watcher for Antigravity session & subagent directories.
pub(crate) struct AgyBrainWatcher {
    cmd_tx: std_mpsc::Sender<WatcherCmd>,
    next_handle_id: AtomicU64,
    backend_healthy: Arc<AtomicBool>,
}

impl AgyBrainWatcher {
    /// Returns the process-wide singleton watcher shared by all Antigravity sessions.
    pub(crate) fn global() -> Arc<Self> {
        GLOBAL_WATCHER.get_or_init(Self::new_internal).clone()
    }

    fn new_internal() -> Arc<Self> {
        let routes = Arc::new(Mutex::new(RouteTable::default()));
        let cb_routes = Arc::clone(&routes);
        let watcher = match notify::recommended_watcher(move |res| {
            handle_notify_event(&cb_routes, res);
        }) {
            Ok(watcher) => Some(watcher),
            Err(err) => {
                warn!(
                    error = %err,
                    "Failed to initialize OS file watcher for Antigravity transcripts; falling back to periodic safety-net polling"
                );
                None
            }
        };
        Self::from_backend(watcher, routes)
    }

    fn from_backend<W: WatchBackend>(
        watcher: Option<W>,
        routes: Arc<Mutex<RouteTable>>,
    ) -> Arc<Self> {
        let backend_healthy = Arc::new(AtomicBool::new(watcher.is_some()));
        let (cmd_tx, cmd_rx) = std_mpsc::channel();
        let manager_state = ManagerState::new(watcher, routes, Arc::clone(&backend_healthy));
        if let Err(err) = std::thread::Builder::new()
            .name("orbit-agy-watcher".to_string())
            .spawn(move || run_watcher_manager(manager_state, cmd_rx))
        {
            warn!(
                error = %err,
                "Failed to spawn Antigravity brain watcher thread; falling back to periodic safety-net polling"
            );
            backend_healthy.store(false, Ordering::Release);
        }

        Arc::new(Self {
            cmd_tx,
            next_handle_id: AtomicU64::new(1),
            backend_healthy,
        })
    }

    /// Subscribe a session/monitor handle to a set of desired leaf directories.
    pub(crate) fn subscribe(self: &Arc<Self>, desired_leaves: Vec<PathBuf>) -> AgyWatchHandle {
        let (tx, rx) = mpsc::channel(1);
        let handle_id = self.next_handle_id.fetch_add(1, Ordering::Relaxed);
        let reconcile_queued = Arc::new(AtomicBool::new(false));
        let needs_reconcile = Arc::new(AtomicBool::new(true));
        let handle_healthy = Arc::new(AtomicBool::new(
            self.backend_healthy.load(Ordering::Acquire),
        ));
        let last_raw_leaves = desired_leaves.clone();

        let _ = self.cmd_tx.send(WatcherCmd::Subscribe {
            handle_id,
            desired_leaves,
            tx,
            reconcile_queued: Arc::clone(&reconcile_queued),
            needs_reconcile: Arc::clone(&needs_reconcile),
            handle_healthy: Arc::clone(&handle_healthy),
        });

        AgyWatchHandle {
            watcher: self.clone(),
            handle_id,
            last_raw_leaves,
            reconcile_queued,
            needs_reconcile,
            last_reconcile_check_at: Instant::now(),
            healthy: handle_healthy,
            rx,
        }
    }

    /// Whether the underlying OS watch backend and manager thread are initialized and healthy.
    /// Individual handle directory watch errors are scoped per [`AgyWatchHandle`] rather than
    /// permanently degrading the entire process-wide watcher.
    pub(crate) fn is_healthy(&self) -> bool {
        self.backend_healthy.load(Ordering::Acquire)
    }

    #[cfg(test)]
    fn inspect(&self) -> (usize, HashMap<u64, Vec<PathBuf>>) {
        let (reply_tx, reply_rx) = std_mpsc::channel();
        if self
            .cmd_tx
            .send(WatcherCmd::Inspect { reply: reply_tx })
            .is_err()
        {
            return (0, HashMap::new());
        }
        reply_rx.recv().unwrap_or_default()
    }

    #[cfg(test)]
    fn active_watch_dir_count(&self) -> usize {
        self.inspect().0
    }
}

/// Per-session watch subscription that automatically upgrades ancestor watches to leaf
/// directories and decrements reference counts on `Drop`.
pub(crate) struct AgyWatchHandle {
    watcher: Arc<AgyBrainWatcher>,
    handle_id: u64,
    last_raw_leaves: Vec<PathBuf>,
    reconcile_queued: Arc<AtomicBool>,
    needs_reconcile: Arc<AtomicBool>,
    last_reconcile_check_at: Instant,
    healthy: Arc<AtomicBool>,
    rx: mpsc::Receiver<()>,
}

impl AgyWatchHandle {
    /// Update desired leaf directories (skips redundant high-frequency reconciles during sub-2s
    /// streaming bursts once leaf watches are settled, while allowing low-frequency 2s safety-net
    /// checks to self-heal Windows silent unwatches and ancestor directory renames).
    pub(crate) fn set_targets(&mut self, desired_leaves: Vec<PathBuf>) {
        if desired_leaves == self.last_raw_leaves {
            if self.needs_reconcile.load(Ordering::Acquire)
                || !self.is_healthy()
                || self.last_reconcile_check_at.elapsed() >= FAILED_WATCH_RETRY_COOLDOWN
            {
                self.last_reconcile_check_at = Instant::now();
                self.reconcile_upgrades();
            }
            return;
        }
        self.last_raw_leaves = desired_leaves.clone();
        self.last_reconcile_check_at = Instant::now();
        self.needs_reconcile.store(true, Ordering::Release);
        let _ = self.watcher.cmd_tx.send(WatcherCmd::SetTargets {
            handle_id: self.handle_id,
            desired_leaves,
        });
    }

    /// Re-evaluate ancestor fallbacks, missing-dir downgrades, or failed watch self-recovery.
    pub(crate) fn reconcile_upgrades(&self) {
        if !self.reconcile_queued.swap(true, Ordering::AcqRel) {
            let _ = self.watcher.cmd_tx.send(WatcherCmd::Reconcile {
                handle_id: self.handle_id,
            });
        }
    }

    /// True iff the shared OS watch backend is healthy AND all effective watches for THIS handle
    /// are registered cleanly.
    pub(crate) fn is_healthy(&self) -> bool {
        self.watcher.is_healthy() && self.healthy.load(Ordering::Acquire)
    }

    /// Cancel-safe wait for a relevant filesystem notification on any subscribed directory.
    pub(crate) async fn recv(&mut self) {
        if self.rx.recv().await.is_some() {
            if self.needs_reconcile.load(Ordering::Acquire) || !self.is_healthy() {
                self.reconcile_upgrades();
            }
        } else {
            std::future::pending::<()>().await;
        }
    }

    #[cfg(test)]
    fn effective_watch_dirs(&self) -> Vec<PathBuf> {
        self.watcher
            .inspect()
            .1
            .remove(&self.handle_id)
            .unwrap_or_default()
    }
}

impl Drop for AgyWatchHandle {
    fn drop(&mut self) {
        let _ = self.watcher.cmd_tx.send(WatcherCmd::Remove {
            handle_id: self.handle_id,
        });
    }
}

fn handle_notify_event(routes_mutex: &Mutex<RouteTable>, res: notify::Result<notify::Event>) {
    let event = match res {
        Ok(ev) => ev,
        Err(err) => {
            warn!(error = %err, "Antigravity brain watcher reported backend error");
            return;
        }
    };
    if matches!(event.kind, EventKind::Access(_)) {
        return;
    }

    let may_invalidate_leaf = event.need_rescan()
        || event.paths.is_empty()
        || matches!(
            event.kind,
            EventKind::Remove(_) | EventKind::Modify(notify::event::ModifyKind::Name(_))
        );

    // Pure in-memory normalization (zero `std::fs::canonicalize` / filesystem syscalls!).
    // All registered watch directories are pre-canonicalized on the control thread, so OS
    // notifications from `inotify` / `FSEvents` / `ReadDirectoryChangesW` already carry matching
    // canonical prefixes.
    let event_paths: Vec<PathBuf> = event
        .paths
        .iter()
        .map(|p| normalize_event_path_in_memory(p))
        .collect();

    let to_notify: Vec<mpsc::Sender<()>> = {
        let guard = match routes_mutex.lock() {
            Ok(g) => g,
            Err(poisoned) => poisoned.into_inner(),
        };
        guard.collect_matching_senders(&event_paths, may_invalidate_leaf)
    };

    if !to_notify.is_empty() {
        debug!(
            handles = to_notify.len(),
            kind = ?event.kind,
            "Antigravity brain watcher firing event wakeup"
        );
    }
    for tx in to_notify {
        let _ = tx.try_send(());
    }
}

fn normalize_event_path_in_memory(path: &Path) -> PathBuf {
    let stripped = strip_verbatim_prefix(path.to_path_buf());
    clean_path_lexically(&stripped)
}

fn handle_matches_event_path(entry: &HandleRoute, event_path: &Path) -> bool {
    for (leaf, effective) in &entry.target_pairs {
        if effective == leaf {
            // Directly watching the leaf directory: wake on any change inside `leaf`, on `leaf`
            // itself, or if `leaf` was removed/renamed via a parent path.
            if event_path.starts_with(leaf) {
                return true;
            }
        } else {
            // Watching an ancestor while `leaf` does not yet exist: wake only for events along the
            // ancestor chain toward `leaf` (or bare `effective` directory events), ignoring sibling
            // session directories in the same parent folder.
            if event_path == effective
                || leaf.starts_with(event_path)
                || event_path.starts_with(leaf)
            {
                return true;
            }
        }
    }
    false
}

fn normalize_unique_leaves(leaves: Vec<PathBuf>) -> Vec<PathBuf> {
    let mut seen = HashSet::new();
    let mut out = Vec::with_capacity(leaves.len());
    for leaf in leaves {
        let norm = normalize_watch_path(&leaf);
        if seen.insert(norm.clone()) {
            out.push(norm);
        }
    }
    out.sort();
    out
}

fn resolve_effective_watch_dir(normalized_leaf: &Path) -> Option<PathBuf> {
    for ancestor in normalized_leaf.ancestors() {
        if ancestor.is_dir() {
            return Some(normalize_watch_path(ancestor));
        }
    }
    None
}

pub(crate) fn normalize_watch_path(path: &Path) -> PathBuf {
    let abs = if path.is_absolute() {
        path.to_path_buf()
    } else if let Ok(cwd) = std::env::current_dir() {
        cwd.join(path)
    } else {
        path.to_path_buf()
    };
    let clean = clean_path_lexically(&abs);

    let mut missing_suffix: Vec<OsString> = Vec::new();
    let mut cursor: Option<&Path> = Some(clean.as_path());
    while let Some(cur) = cursor {
        if let Ok(canon) = std::fs::canonicalize(cur) {
            let mut resolved = strip_verbatim_prefix(canon);
            for seg in missing_suffix.into_iter().rev() {
                resolved.push(seg);
            }
            return resolved;
        }
        if let Some(name) = cur.file_name() {
            missing_suffix.push(name.to_os_string());
            cursor = cur.parent();
        } else {
            break;
        }
    }
    strip_verbatim_prefix(clean)
}

fn clean_path_lexically(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                let _ = out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

fn strip_verbatim_prefix(path: PathBuf) -> PathBuf {
    #[cfg(windows)]
    {
        let raw = path.to_string_lossy();
        if let Some(unc) = raw.strip_prefix(r"\\?\UNC\") {
            return PathBuf::from(format!(r"\\{unc}"));
        }
        if let Some(stripped) = raw.strip_prefix(r"\\?\") {
            return PathBuf::from(stripped);
        }
    }
    path
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::time::Duration;

    struct TempTestDir(PathBuf);

    impl TempTestDir {
        fn new(prefix: &str) -> Self {
            let path = std::env::temp_dir().join(format!("{prefix}_{}", uuid::Uuid::new_v4()));
            std::fs::create_dir_all(&path).expect("create temp test dir");
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempTestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[tokio::test]
    async fn agy_watcher_wakes_on_file_append_and_unwatches_on_drop() {
        let dir = TempTestDir::new("orbit_agy_watch_append");
        let leaf = dir.path().join("brain/sess-a/.system_generated/logs");
        std::fs::create_dir_all(&leaf).expect("mkdir");
        let file_path = leaf.join("transcript_full.jsonl");
        std::fs::write(&file_path, "{\"step\":1}\n").expect("seed file");

        let watcher = AgyBrainWatcher::new_internal();
        assert!(watcher.is_healthy(), "OS watcher should initialize cleanly");

        let mut handle = watcher.subscribe(vec![leaf.clone()]);
        assert_eq!(watcher.active_watch_dir_count(), 1);
        assert!(handle.is_healthy());
        assert_eq!(
            handle.effective_watch_dirs(),
            vec![normalize_watch_path(&leaf)]
        );

        // Drain initial registration/dir-creation events until quiescent before testing a fresh append.
        while tokio::time::timeout(Duration::from_millis(120), handle.recv())
            .await
            .is_ok()
        {}

        {
            let mut file = std::fs::OpenOptions::new()
                .append(true)
                .open(&file_path)
                .expect("open append");
            writeln!(file, "{{\"step\":2}}").expect("append line");
            // On Windows NTFS, `File::flush()` is a no-op and `ReadDirectoryChangesW`
            // waits for buffers/metadata flush or handle close before emitting `Modified`.
            file.sync_all().expect("sync append");
        }

        tokio::time::timeout(Duration::from_secs(2), handle.recv())
            .await
            .expect("expected immediate watcher wakeup on file append");

        drop(handle);
        assert_eq!(
            watcher.active_watch_dir_count(),
            0,
            "dropping AgyWatchHandle must unwatch leaf dir when refcount reaches 0"
        );
    }

    #[tokio::test]
    async fn agy_watcher_upgrades_lazy_created_directories_to_leaf_watch() {
        let dir = TempTestDir::new("orbit_agy_watch_lazy");
        let brain_root = dir.path().join("brain");
        std::fs::create_dir_all(&brain_root).expect("mkdir brain");

        let desired_leaf = brain_root.join("sess-lazy/.system_generated/logs");
        let sibling_leaf = brain_root.join("sess-other/.system_generated/logs");
        std::fs::create_dir_all(&sibling_leaf).expect("mkdir sibling");

        let watcher = AgyBrainWatcher::new_internal();
        assert!(watcher.is_healthy());

        let mut handle = watcher.subscribe(vec![desired_leaf.clone()]);
        assert_eq!(
            handle.effective_watch_dirs(),
            vec![normalize_watch_path(&brain_root)],
            "missing desired leaf should watch deepest existing ancestor"
        );

        // Drain initial settling events (both synthetic registration wakeup and any macOS FSEvents
        // latency from sibling directory creation above) until quiescent.
        while tokio::time::timeout(Duration::from_millis(120), handle.recv())
            .await
            .is_ok()
        {}

        // Writing inside a sibling session's leaf should not wake this ancestor-watched handle.
        std::fs::write(sibling_leaf.join("transcript_full.jsonl"), "ignored\n")
            .expect("write sibling");
        assert!(
            tokio::time::timeout(Duration::from_millis(150), handle.recv())
                .await
                .is_err(),
            "unrelated sibling session write must not wake handle"
        );

        // Create desired session's leaf directory tree lazily and write transcript.
        std::fs::create_dir_all(&desired_leaf).expect("create lazy desired leaf");
        let log_file = desired_leaf.join("transcript_full.jsonl");
        std::fs::write(&log_file, "{\"step\":1}\n").expect("write target");

        // Wait up to 2s and trigger upgrade check; directory creation on `brain_root` wakes recv().
        tokio::time::timeout(Duration::from_secs(2), handle.recv())
            .await
            .expect("expected wakeup when lazy session directory was created");
        // Call `set_targets` / `reconcile_upgrades` until upgraded to the leaf dir.
        handle.reconcile_upgrades();
        assert_eq!(
            handle.effective_watch_dirs(),
            vec![normalize_watch_path(&desired_leaf)],
            "handle should automatically upgrade watch from ancestor to new leaf directory"
        );
        assert_eq!(
            watcher.active_watch_dir_count(),
            1,
            "old ancestor watch should be dropped after upgrade"
        );

        // Drain any stale directory-upgrade notification (including synthetic watch-registration
        // wakeup) until quiescent before testing direct leaf append.
        while tokio::time::timeout(Duration::from_millis(100), handle.recv())
            .await
            .is_ok()
        {}

        // Subsequent append directly inside the newly watched leaf wakes immediately.
        {
            let mut f = std::fs::OpenOptions::new()
                .append(true)
                .open(&log_file)
                .expect("open log_file");
            writeln!(f, "{{\"step\":2}}").expect("append step 2");
            f.sync_all().expect("sync step 2");
        }

        tokio::time::timeout(Duration::from_secs(2), handle.recv())
            .await
            .expect("upgraded leaf watch should wake on direct file append");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn agy_watcher_concurrent_events_and_watch_mutations_never_deadlock() {
        let dir = TempTestDir::new("orbit_agy_watch_stress");
        let brain_root = dir.path().join("brain");
        std::fs::create_dir_all(&brain_root).expect("mkdir brain");

        let mut leaf_dirs = Vec::new();
        for i in 0..4 {
            let leaf = brain_root.join(format!("sess-{i}/.system_generated/logs"));
            std::fs::create_dir_all(&leaf).expect("mkdir leaf");
            std::fs::write(leaf.join("transcript_full.jsonl"), "{\"step\":0}\n")
                .expect("seed file");
            leaf_dirs.push(leaf);
        }

        let watcher = AgyBrainWatcher::new_internal();
        assert!(watcher.is_healthy(), "OS watcher should initialize cleanly");

        let stop_writers = Arc::new(AtomicBool::new(false));
        let mut writer_threads = Vec::new();
        for w_idx in 0..2 {
            let stop = Arc::clone(&stop_writers);
            let dirs = leaf_dirs.clone();
            let root = brain_root.clone();
            writer_threads.push(std::thread::spawn(move || {
                let mut seq = 0u64;
                while !stop.load(Ordering::Relaxed) {
                    let target_dir = &dirs[(seq as usize + w_idx) % dirs.len()];
                    let main_file = target_dir.join("transcript_full.jsonl");
                    if let Ok(mut f) = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(&main_file)
                    {
                        let _ = writeln!(f, "{{\"w\":{w_idx},\"seq\":{seq}}}");
                    }
                    let churn_dir = root.join(format!("ephemeral-{w_idx}-{}", seq % 3));
                    let _ = std::fs::create_dir_all(&churn_dir);
                    let churn_file = churn_dir.join("tmp.jsonl");
                    let _ = std::fs::write(&churn_file, "x\n");
                    let _ = std::fs::remove_file(&churn_file);
                    let _ = std::fs::remove_dir_all(&churn_dir);
                    seq = seq.saturating_add(1);
                }
            }));
        }

        let stop_watchdog = Arc::new(AtomicBool::new(false));
        let watchdog_stop = Arc::clone(&stop_watchdog);
        let watchdog = tokio::spawn(async move {
            while !watchdog_stop.load(Ordering::Relaxed) {
                let scheduled_at = std::time::Instant::now();
                tokio::time::sleep(Duration::from_millis(20)).await;
                let elapsed = scheduled_at.elapsed();
                assert!(
                    elapsed < Duration::from_millis(500),
                    "Tokio worker stalled for {elapsed:?} during concurrent watch mutations"
                );
            }
        });

        let stress_fut = async {
            let mut tasks = Vec::new();
            for task_idx in 0..8usize {
                let w = Arc::clone(&watcher);
                let dirs = leaf_dirs.clone();
                let root = brain_root.clone();
                tasks.push(tokio::spawn(async move {
                    for iter in 0..24usize {
                        let d0 = dirs[(task_idx + iter) % dirs.len()].clone();
                        let d1 = root.join(format!("ephemeral-{}-{}", task_idx % 2, iter % 3));
                        let mut handle = w.subscribe(vec![d0.clone()]);
                        handle.reconcile_upgrades();
                        handle.set_targets(vec![d0.clone(), d1.clone()]);
                        let _ = tokio::time::timeout(Duration::from_millis(8), handle.recv()).await;
                        handle.set_targets(vec![dirs[(task_idx + iter + 1) % dirs.len()].clone()]);
                        handle.reconcile_upgrades();
                        drop(handle);
                    }
                }));
            }
            for task in tasks {
                task.await.expect("worker task panicked");
            }
        };

        let result = tokio::time::timeout(Duration::from_secs(10), stress_fut).await;
        stop_writers.store(true, Ordering::Relaxed);
        stop_watchdog.store(true, Ordering::Relaxed);
        for t in writer_threads {
            let _ = t.join();
        }
        watchdog.await.expect("watchdog task failed");
        result.expect("concurrent AgyBrainWatcher operations deadlocked or exceeded 10s timeout");

        assert_eq!(
            watcher.active_watch_dir_count(),
            0,
            "all OS watches must clean up cleanly after concurrent stress test"
        );
    }

    #[tokio::test]
    async fn agy_watcher_wakes_when_write_races_async_subscribe() {
        let dir = TempTestDir::new("orbit_agy_watch_race");
        let leaf = dir.path().join("brain/sess-race/.system_generated/logs");
        std::fs::create_dir_all(&leaf).expect("mkdir");
        let file_path = leaf.join("transcript_full.jsonl");
        std::fs::write(&file_path, "{\"step\":0}\n").expect("seed");

        let watcher = AgyBrainWatcher::new_internal();
        assert!(watcher.is_healthy());

        // Write immediately after `subscribe()` returns without waiting for the async
        // `orbit-agy-watcher` thread to finish registering the OS watch.
        let mut handle = watcher.subscribe(vec![leaf]);
        {
            let mut f = std::fs::OpenOptions::new()
                .append(true)
                .open(&file_path)
                .expect("open append");
            writeln!(f, "{{\"step\":1}}").expect("append");
            f.sync_all().expect("sync");
        }

        tokio::time::timeout(Duration::from_millis(500), handle.recv())
            .await
            .expect("write racing async subscribe must wake immediately via post-register nudge");
    }

    struct FaultInjectingWatchBackend {
        fail_dir: PathBuf,
        fail_enabled: Arc<AtomicBool>,
        watched: HashSet<PathBuf>,
    }

    impl WatchBackend for FaultInjectingWatchBackend {
        fn watch_dir(&mut self, path: &Path) -> notify::Result<()> {
            if self.fail_enabled.load(Ordering::Acquire) && path == self.fail_dir {
                return Err(notify::Error::generic("simulated inotify watch error"));
            }
            self.watched.insert(path.to_path_buf());
            Ok(())
        }

        fn unwatch_dir(&mut self, path: &Path) -> notify::Result<()> {
            self.watched.remove(path);
            Ok(())
        }
    }

    #[tokio::test]
    async fn agy_watcher_isolated_failure_does_not_degrade_other_handles_and_recovers() {
        let dir = TempTestDir::new("orbit_agy_watch_isolated_fail");
        let bad_leaf = dir.path().join("brain/sess-bad/.system_generated/logs");
        let good_leaf = dir.path().join("brain/sess-good/.system_generated/logs");
        let temp_leaf = dir.path().join("brain/sess-temp/.system_generated/logs");
        std::fs::create_dir_all(&bad_leaf).expect("mkdir bad");
        std::fs::create_dir_all(&good_leaf).expect("mkdir good");
        std::fs::create_dir_all(&temp_leaf).expect("mkdir temp");

        let norm_bad = normalize_watch_path(&bad_leaf);
        let norm_good = normalize_watch_path(&good_leaf);
        let fail_enabled = Arc::new(AtomicBool::new(true));
        let routes = Arc::new(Mutex::new(RouteTable::default()));
        let backend = FaultInjectingWatchBackend {
            fail_dir: norm_bad.clone(),
            fail_enabled: Arc::clone(&fail_enabled),
            watched: HashSet::new(),
        };
        let watcher = AgyBrainWatcher::from_backend(Some(backend), Arc::clone(&routes));

        let mut good_handle = watcher.subscribe(vec![good_leaf.clone()]);
        let temp_handle = watcher.subscribe(vec![temp_leaf.clone()]);
        let bad_handle = watcher.subscribe(vec![bad_leaf.clone()]);

        // Sync with manager thread via `inspect()`.
        assert_eq!(watcher.active_watch_dir_count(), 2);
        assert!(
            watcher.is_healthy(),
            "single directory watch failure must NEVER degrade global watcher health"
        );
        assert!(
            good_handle.is_healthy(),
            "unrelated healthy session handle must stay healthy"
        );
        assert!(
            !bad_handle.is_healthy(),
            "failing handle must report unhealthy so only it uses fallback polling"
        );
        assert!(
            bad_handle.effective_watch_dirs().is_empty(),
            "failed directory must not corrupt effective_watch_dirs or watched refcounts"
        );

        // Drain initial nudge on `good_handle` and verify pure-in-memory O(1) routing wakes ONLY `good_handle`.
        while tokio::time::timeout(Duration::from_millis(50), good_handle.recv())
            .await
            .is_ok()
        {}
        let synthetic_event = notify::Event {
            kind: EventKind::Modify(notify::event::ModifyKind::Any),
            paths: vec![norm_good.join("transcript_full.jsonl")],
            attrs: Default::default(),
        };
        handle_notify_event(&routes, Ok(synthetic_event));
        tokio::time::timeout(Duration::from_millis(200), good_handle.recv())
            .await
            .expect("healthy handle must still receive routed events immediately");

        // Clear fault and drop an unrelated handle freeing an OS watch slot -> automatic self-recovery!
        fail_enabled.store(false, Ordering::Release);
        drop(temp_handle);
        assert_eq!(watcher.active_watch_dir_count(), 2);
        assert!(
            bad_handle.is_healthy(),
            "degraded handle must self-recover automatically once OS watch succeeds"
        );
        assert_eq!(bad_handle.effective_watch_dirs(), vec![norm_bad]);
    }

    #[tokio::test]
    async fn settled_leaf_skips_redundant_reconcile_on_file_appends_and_recovers_on_remove() {
        let dir = TempTestDir::new("orbit_agy_settled_fastpath");
        let leaf = dir.path().join("brain/sess-fast/.system_generated/logs");
        std::fs::create_dir_all(&leaf).expect("mkdir");

        let watcher = AgyBrainWatcher::new_internal();
        let mut handle = watcher.subscribe(vec![leaf.clone()]);
        assert_eq!(
            handle.effective_watch_dirs(),
            vec![normalize_watch_path(&leaf)]
        );
        assert!(
            !handle.needs_reconcile.load(Ordering::Acquire),
            "settled leaf watch must clear needs_reconcile"
        );

        // Drain initial registration nudge
        while tokio::time::timeout(Duration::from_millis(80), handle.recv())
            .await
            .is_ok()
        {}

        // Repeated identical set_targets and file appends must NOT re-flag needs_reconcile
        handle.set_targets(vec![leaf.clone()]);
        assert!(!handle.needs_reconcile.load(Ordering::Acquire));

        let file_path = leaf.join("transcript_full.jsonl");
        std::fs::write(&file_path, "{\"step\":1}\n").expect("write");
        let _ = tokio::time::timeout(Duration::from_millis(500), handle.recv()).await;
        assert!(
            !handle.needs_reconcile.load(Ordering::Acquire),
            "normal file append on settled leaf must not schedule redundant reconcile syscalls"
        );

        // Removing the leaf directory must re-enable needs_reconcile via set_targets and downgrade cleanly
        std::fs::remove_dir_all(&leaf).expect("rm leaf");
        let _ = tokio::time::timeout(Duration::from_millis(500), handle.recv()).await;
        handle.last_reconcile_check_at = Instant::now() - FAILED_WATCH_RETRY_COOLDOWN;
        handle.set_targets(vec![leaf.clone()]);
        let _ = watcher.active_watch_dir_count();
        assert!(
            handle.needs_reconcile.load(Ordering::Acquire),
            "downgraded ancestor watch must keep needs_reconcile=true until leaf returns"
        );
    }
}
