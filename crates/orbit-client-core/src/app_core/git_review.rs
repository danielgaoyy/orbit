//! Git review projection, diff/status caching, mutations, and collaboration queries.

use super::*;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) struct GitReviewCacheKey {
    host_id: String,
    canonical_cwd: String,
    raw_cwd: String,
    path: Option<String>,
    staged: bool,
    diff_revision: u64,
    diff_in_flight: bool,
    status_revision: u64,
    status_identity_epoch: u64,
    status_reverify_pending: bool,
    cwd_identity_epoch: u64,
    last_diff_error_revision: u64,
    last_diff_error_status_revision: u64,
    raw_diff_len: usize,
    has_status: bool,
}

#[derive(Default)]
pub(super) struct GitReviewViewCache {
    entries: HashMap<GitReviewCacheKey, Arc<GitReviewView>>,
    order: VecDeque<GitReviewCacheKey>,
}

impl GitReviewViewCache {
    const MAX_ENTRIES: usize = 64;

    #[cfg(test)]
    pub(super) fn len(&self) -> usize {
        self.entries.len()
    }

    pub(super) fn get(&mut self, key: &GitReviewCacheKey) -> Option<Arc<GitReviewView>> {
        let view = self.entries.get(key).cloned()?;
        if let Some(pos) = self.order.iter().position(|k| k == key) {
            self.order.remove(pos);
        }
        self.order.push_back(key.clone());
        Some(view)
    }

    pub(super) fn insert(&mut self, key: GitReviewCacheKey, view: Arc<GitReviewView>) {
        if self.entries.contains_key(&key) {
            if let Some(pos) = self.order.iter().position(|k| k == &key) {
                self.order.remove(pos);
            }
        } else {
            while self.entries.len() >= Self::MAX_ENTRIES {
                let Some(oldest) = self.order.pop_front() else {
                    break;
                };
                self.entries.remove(&oldest);
            }
        }
        self.order.push_back(key.clone());
        self.entries.insert(key, view);
    }
}

pub(super) fn resolve_repo_rel_request_path(req_path: &str, repo_prefix: Option<&str>) -> String {
    let norm_req = normalize_git_rel_path(req_path);
    if norm_req.is_empty() {
        return String::new();
    }
    let Some(raw_prefix) = repo_prefix else {
        return norm_req;
    };
    let norm_prefix = normalize_git_rel_path(raw_prefix);
    if norm_prefix.is_empty() {
        norm_req
    } else {
        format!("{norm_prefix}/{norm_req}")
    }
}

/// Match a requested Git diff `(req_path, slot_staged)` against post-mutation porcelain status
/// entries using exact repository-root-relative path conversion (`repo_prefix`) and strict
/// `staged` mode isolation (R16-P1-1 / R16-P1-2):
/// 1. Exact file match (`entry.norm_path == repo_rel`).
/// 2. Untracked directory summary (`entry.is_dir_summary` from trailing `/`, e.g. `bucket/` or
///    `pkg/bucket/` matching `bucket/new.txt` or `pkg/bucket/new.txt`).
/// 3. Directory-scope query (`d` -> `d/g` or `pkg/d` -> `pkg/d/g`).
///
/// Returns `false` when `remaining` is empty or no entry matches BOTH exact path and `slot_staged`.
pub(super) fn git_status_paths_match_request(
    req_path: &str,
    repo_prefix: Option<&str>,
    slot_staged: bool,
    remaining: &[RemainingGitStatusPath],
) -> bool {
    let repo_rel = resolve_repo_rel_request_path(req_path, repo_prefix);
    if repo_rel.is_empty() || remaining.is_empty() {
        return false;
    }
    let rel_bytes = repo_rel.as_bytes();
    for entry in remaining {
        if entry.staged != slot_staged || entry.norm_path.is_empty() {
            continue;
        }
        let rem = entry.norm_path.as_str();
        // 1. Exact file / path match
        if rem == repo_rel {
            return true;
        }
        // 2. Untracked directory summary (`bucket/` or `pkg/bucket/`)
        if entry.is_dir_summary
            && repo_rel.len() > rem.len()
            && repo_rel.starts_with(rem)
            && rel_bytes[rem.len()] == b'/'
        {
            return true;
        }
        // 3. Directory-scope query (`d` matching `d/g`, or `pkg/d` matching `pkg/d/g`)
        if rem.len() > repo_rel.len()
            && rem.starts_with(&repo_rel)
            && rem.as_bytes()[repo_rel.len()] == b'/'
        {
            return true;
        }
    }
    false
}

/// Derive the exact canonical Git worktree root for `norm_cwd` from `GitStatusSnapshot.repo_prefix`
/// (`Some("")` -> `norm_cwd`, `Some("pkg")` -> strip exact `"/pkg"` suffix while preserving legal
/// trailing spaces such as `"/tmp/repo "`, `None` -> `None` for legacy daemons).
pub(super) fn derive_git_repo_root(norm_cwd: &str, repo_prefix: Option<&str>) -> Option<String> {
    if norm_cwd.is_empty() {
        return None;
    }
    let raw_prefix = repo_prefix?;
    let norm_prefix = normalize_git_rel_path(raw_prefix);
    if norm_prefix.is_empty() {
        return Some(norm_cwd.to_string());
    }
    let suffix = format!("/{norm_prefix}");
    let stripped = norm_cwd.strip_suffix(&suffix)?;
    if stripped.is_empty() {
        Some("/".to_string())
    } else if stripped.len() == 2
        && stripped.as_bytes()[0].is_ascii_alphabetic()
        && stripped.as_bytes()[1] == b':'
    {
        Some(format!("{stripped}/"))
    } else {
        Some(stripped.to_string())
    }
}

/// Derive the exact repository-root-relative subdirectory prefix for `norm_cwd` within `repo_root`
/// (`""` at root, `"pkg"` inside `<root>/pkg`, `None` outside `repo_root`). Preserves trailing
/// spaces and enforces a strict `/` directory boundary so `"/tmp/repo "` never matches `"/tmp/repo"`.
pub(super) fn derive_repo_prefix_from_root(norm_cwd: &str, repo_root: &str) -> Option<String> {
    if norm_cwd.is_empty() || repo_root.is_empty() {
        return None;
    }
    if norm_cwd == repo_root {
        return Some(String::new());
    }
    if repo_root.ends_with('/') {
        norm_cwd.strip_prefix(repo_root).map(|s| s.to_string())
    } else {
        norm_cwd
            .strip_prefix(repo_root)
            .and_then(|rest| rest.strip_prefix('/'))
            .map(|s| s.to_string())
    }
}

/// Determine whether two canonical host-local `cwd` keys belong to the same physical Git worktree
/// (`R17-P1-2` / `R18-P1-1` / `R18-P1-2`):
/// - Same canonical `cwd` always matches (covers both modern and legacy daemons).
/// - Different `cwd` spellings (subdirectories OR POSIX directory symlinks) match **ONLY** when
///   both sides carry a verified physical `repo_root` and `root_a == root_b`.
/// - Never guesses cross-directory membership via string prefix containment, so an independent
///   nested repository (`vendor`) whose first status has not arrived yet is NEVER overwritten or
///   evicted by its parent repository.
pub(super) fn cwds_share_git_worktree(
    a_cwd: &str,
    b_cwd: &str,
    repo_root_by_cwd: &HashMap<String, String>,
    known_a_root: Option<&str>,
) -> bool {
    if a_cwd == b_cwd {
        return true;
    }
    let root_a = known_a_root.or_else(|| repo_root_by_cwd.get(a_cwd).map(String::as_str));
    let root_b = repo_root_by_cwd.get(b_cwd).map(String::as_str);
    matches!((root_a, root_b), (Some(ra), Some(rb)) if ra == rb)
}

impl OrbitAppCore {
    pub fn git_review(&self, host_id: &str, cwd: &str, path: Option<&str>) -> GitReviewView {
        let norm_path = canonical_git_rel_path(path);
        let staged = self
            .hosts
            .read()
            .ok()
            .and_then(|guard| {
                let h = guard.get(host_id)?;
                let norm_cwd = h.canonical_git_cwd(cwd);
                let unstaged_rev = h
                    .git_diffs
                    .get(&(norm_cwd.clone(), norm_path.clone(), false))
                    .map(|entry| entry.diff_revision)
                    .or_else(|| {
                        h.git_diffs
                            .iter()
                            .filter(|((sc, sp, ss), _)| {
                                *sp == norm_path && !*ss && h.canonical_git_cwd(sc) == norm_cwd
                            })
                            .map(|(_, entry)| entry.diff_revision)
                            .max()
                    })
                    .unwrap_or(0);
                let staged_rev = h
                    .git_diffs
                    .get(&(norm_cwd.clone(), norm_path.clone(), true))
                    .map(|entry| entry.diff_revision)
                    .or_else(|| {
                        h.git_diffs
                            .iter()
                            .filter(|((sc, sp, ss), _)| {
                                *sp == norm_path && *ss && h.canonical_git_cwd(sc) == norm_cwd
                            })
                            .map(|(_, entry)| entry.diff_revision)
                            .max()
                    })
                    .unwrap_or(0);
                if unstaged_rev > 0 || staged_rev > 0 {
                    Some(staged_rev > unstaged_rev)
                } else {
                    h.last_git_diff_staged.get(&norm_cwd).copied()
                }
            })
            .unwrap_or(false);
        self.git_review_for_mode(host_id, cwd, path, staged)
    }

    pub fn git_review_for_mode(
        &self,
        host_id: &str,
        cwd: &str,
        path: Option<&str>,
        staged: bool,
    ) -> GitReviewView {
        let rev = self.revision.load(Ordering::SeqCst);
        let norm_path = canonical_git_rel_path(path);
        let (
            cache_key,
            cacheable,
            raw_diff,
            diff_revision,
            diff_in_flight,
            status_revision,
            status_identity_epoch,
            status_reverify_pending,
            cwd_identity_epoch,
            last_diff_error_revision,
            last_diff_error_status_revision,
            status,
        ) = {
            let Ok(guard) = self.hosts.read() else {
                return project_git_review_for_mode_with_meta(
                    rev,
                    host_id,
                    cwd,
                    norm_path.as_deref(),
                    "",
                    None,
                    staged,
                    0,
                    false,
                    0,
                    0,
                    false,
                    0,
                    0,
                    0,
                );
            };
            let Some(host_state) = guard.get(host_id) else {
                return project_git_review_for_mode_with_meta(
                    rev,
                    host_id,
                    cwd,
                    norm_path.as_deref(),
                    "",
                    None,
                    staged,
                    0,
                    false,
                    0,
                    0,
                    false,
                    0,
                    0,
                    0,
                );
            };

            let norm_cwd = host_state.canonical_git_cwd(cwd);
            let exact_key = (norm_cwd.clone(), norm_path.clone(), staged);
            let diff_entry = host_state.git_diffs.get(&exact_key).or_else(|| {
                host_state
                    .git_diffs
                    .iter()
                    .filter(|((stored_cwd, stored_path, stored_staged), _)| {
                        *stored_path == norm_path
                            && *stored_staged == staged
                            && host_state.canonical_git_cwd(stored_cwd) == norm_cwd
                    })
                    .max_by_key(|(_, entry)| entry.diff_revision)
                    .map(|(_, entry)| entry)
            });
            let (diff_revision, raw_diff_len) = match diff_entry {
                Some(entry) => (entry.diff_revision, entry.unified_diff.len()),
                None => (0, 0),
            };
            let diff_in_flight = host_state.has_live_git_diff_in_flight(&exact_key);
            let status_revision = host_state
                .git_status_revision_by_cwd
                .get(&norm_cwd)
                .copied()
                .unwrap_or(0);
            let cwd_identity_epoch = host_state
                .git_cwd_identity_epoch
                .get(&norm_cwd)
                .copied()
                .unwrap_or(0);
            let status_reverify_pending = host_state
                .git_pending_mutation_reverify_by_cwd
                .contains_key(&norm_cwd);
            let (last_diff_error_revision, last_diff_error_status_revision) = host_state
                .last_git_diff_error_revision
                .get(&exact_key)
                .copied()
                .unwrap_or((0, 0));
            let status_ref = host_state
                .git_statuses
                .get(&norm_cwd)
                .or_else(|| host_state.git_statuses.get(cwd))
                .or_else(|| {
                    host_state.git_statuses.iter().find_map(|(k, v)| {
                        (host_state.canonical_git_cwd(k) == norm_cwd).then_some(v)
                    })
                });
            let has_status = status_ref.is_some();
            let status_identity_epoch = if has_status {
                host_state
                    .git_status_identity_epoch_by_cwd
                    .get(&norm_cwd)
                    .copied()
                    .unwrap_or(0)
            } else {
                0
            };

            let cacheable =
                (diff_revision > 0 || raw_diff_len == 0) && (status_revision > 0 || !has_status);
            let cache_key = GitReviewCacheKey {
                host_id: host_id.to_string(),
                canonical_cwd: norm_cwd,
                raw_cwd: cwd.to_string(),
                path: norm_path.clone(),
                staged,
                diff_revision,
                diff_in_flight,
                status_revision,
                status_identity_epoch,
                status_reverify_pending,
                cwd_identity_epoch,
                last_diff_error_revision,
                last_diff_error_status_revision,
                raw_diff_len,
                has_status,
            };

            if cacheable
                && let Ok(mut cache) = self.git_review_cache.lock()
                && let Some(cached) = cache.get(&cache_key)
            {
                let mut view = (*cached).clone();
                view.revision = rev;
                return view;
            }

            let raw_diff = diff_entry
                .map(|entry| entry.unified_diff.clone())
                .unwrap_or_default();
            let status = status_ref.cloned();
            (
                cache_key,
                cacheable,
                raw_diff,
                diff_revision,
                diff_in_flight,
                status_revision,
                status_identity_epoch,
                status_reverify_pending,
                cwd_identity_epoch,
                last_diff_error_revision,
                last_diff_error_status_revision,
                status,
            )
        };
        // Parse & syntax-highlight diff outside `self.hosts` read lock so inbound WS/PTY never stalls.
        let view = project_git_review_for_mode_with_meta(
            rev,
            host_id,
            cwd,
            norm_path.as_deref(),
            &raw_diff,
            status,
            staged,
            diff_revision,
            diff_in_flight,
            status_revision,
            status_identity_epoch,
            status_reverify_pending,
            cwd_identity_epoch,
            last_diff_error_revision,
            last_diff_error_status_revision,
        );
        if cacheable && let Ok(mut cache) = self.git_review_cache.lock() {
            cache.insert(cache_key, Arc::new(view.clone()));
        }
        view
    }

    // --- Git Repository Discovery & Mission Workspace Orchestration ---

    pub fn request_git_repos_inspection(
        self: &Arc<Self>,
        host_id: &str,
        path: &str,
        extra_dirs: Vec<String>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::InspectGitRepos {
                request_id: Uuid::new_v4(),
                cwd: path.to_string(),
                extra_dirs,
            },
        );
    }

    pub fn git_repos_inspection(
        &self,
        host_id: &str,
        path: &str,
    ) -> Option<GitReposInspectionView> {
        let norm = crate::sidebar::normalize_project_path(path);
        self.hosts.read().ok().and_then(|g| {
            let h = g.get(host_id)?;
            h.git_repos_by_cwd
                .get(&norm)
                .or_else(|| {
                    h.git_repos_by_cwd
                        .iter()
                        .find(|(k, _)| cwd_paths_equivalent(k, &norm))
                        .map(|(_, v)| v)
                })
                .cloned()
        })
    }

    pub async fn inspect_git_repos_on_host(
        self: &Arc<Self>,
        host_id: &str,
        path: &str,
        extra_dirs: Vec<String>,
    ) -> Result<GitReposInspectionView, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            if let Some(cached) = self.git_repos_inspection(host_id, path) {
                return Ok(cached);
            }
            return Err("Host is disconnected".into());
        };

        let core = Arc::clone(self);
        let owned_host = host_id.to_string();
        let owned_path = path.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected".to_string()),
                    None => Some(format!("host `{owned_host}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::InspectGitRepos {
                    request_id: req_id,
                    cwd: owned_path,
                    extra_dirs,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send InspectGitRepos: {e}")));
                return;
            }
            let outcome = match tokio::time::timeout(Duration::from_secs(6), ack_rx).await {
                Ok(Ok(Ok(view))) => Ok(view),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while inspecting git repos".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for daemon to inspect git repositories".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "git inspection task cancelled".to_string())?
    }

    pub fn inspect_git_repos_blocking(
        self: &Arc<Self>,
        host_id: &str,
        path: &str,
        extra_dirs: Vec<String>,
    ) -> Result<GitReposInspectionView, String> {
        self.runtime
            .block_on(self.inspect_git_repos_on_host(host_id, path, extra_dirs))
    }

    pub fn fetch_git_status(self: &Arc<Self>, host_id: &str, cwd: &str) {
        let request_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let norm_cwd = h.canonical_git_cwd(cwd);
            let origin_identity_epoch = h
                .git_cwd_identity_epoch
                .get(&norm_cwd)
                .copied()
                .unwrap_or(0);
            h.next_git_status_req_seq = h.next_git_status_req_seq.saturating_add(1);
            let dispatch_seq = h.next_git_status_req_seq;
            if h.pending_git_status_requests.len() >= MAX_PENDING_GIT_STATUS_REQUESTS
                && let Some(oldest_id) = h
                    .pending_git_status_requests
                    .iter()
                    .min_by_key(|(_, (_, _, seq, _))| *seq)
                    .map(|(id, _)| *id)
            {
                h.pending_git_status_requests.remove(&oldest_id);
            }
            h.pending_git_status_requests.insert(
                request_id,
                (
                    norm_cwd,
                    cwd.to_string(),
                    dispatch_seq,
                    origin_identity_epoch,
                ),
            );
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::GetGitStatus {
                request_id,
                cwd: cwd.to_string(),
            },
        );
    }

    pub fn fetch_git_diff(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: Option<&str>,
        staged: bool,
    ) {
        let request_id = Uuid::new_v4();
        let norm_path = canonical_git_rel_path(path);
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            let norm_cwd = h.canonical_git_cwd(cwd);
            h.last_git_diff_staged.insert(norm_cwd.clone(), staged);
            h.next_git_diff_req_seq = h.next_git_diff_req_seq.saturating_add(1);
            let req_seq = h.next_git_diff_req_seq;
            let status_seq_at_dispatch = h.next_git_status_req_seq;
            h.latest_dispatched_git_diff_req_seq
                .insert((norm_cwd.clone(), norm_path.clone(), staged), req_seq);
            if h.pending_git_diff_requests.len() >= MAX_PENDING_GIT_DIFF_REQUESTS
                && let Some(oldest_id) = h
                    .pending_git_diff_requests
                    .iter()
                    .min_by_key(|(_, req)| req.req_seq)
                    .map(|(id, _)| *id)
            {
                h.pending_git_diff_requests.remove(&oldest_id);
            }
            h.pending_git_diff_requests.insert(
                request_id,
                PendingGitDiffRequest {
                    norm_cwd,
                    raw_cwd: cwd.to_string(),
                    path: norm_path.clone(),
                    staged,
                    req_seq,
                    status_seq_at_dispatch,
                },
            );
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::GetGitDiff {
                request_id,
                cwd: cwd.to_string(),
                path: norm_path,
                staged,
            },
        );
    }

    pub(super) async fn dispatch_git_mutation_on_host(
        self: &Arc<Self>,
        host_id: String,
        cwd: String,
        timeout_secs: u64,
        op_label: &'static str,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
    ) -> Result<GitMutationOutcome, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err(format!("Host is disconnected; reconnect to {op_label}"));
        };

        let core = Arc::clone(self);
        let owned_host_id = host_id.clone();
        let owned_cwd = cwd.clone();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        struct PendingGitMutationGuard {
            core: Arc<OrbitAppCore>,
            host_id: String,
            req_id: Uuid,
            armed: bool,
        }

        impl PendingGitMutationGuard {
            fn disarm(&mut self) {
                self.armed = false;
            }
        }

        impl Drop for PendingGitMutationGuard {
            fn drop(&mut self) {
                if self.armed
                    && let Ok(mut guard) = self.core.hosts.write()
                    && let Some(h) = guard.get_mut(&self.host_id)
                {
                    h.pending_git_mutations.remove(&self.req_id);
                }
            }
        }

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            let norm_cwd = h.canonical_git_cwd(&owned_cwd);
                            let origin_repo_root = h.git_repo_root_by_cwd.get(&norm_cwd).cloned();
                            let origin_identity_epoch = h
                                .git_cwd_identity_epoch
                                .get(&norm_cwd)
                                .copied()
                                .unwrap_or(0);
                            h.next_git_status_req_seq = h.next_git_status_req_seq.saturating_add(1);
                            let dispatch_seq = h.next_git_status_req_seq;
                            h.pending_git_mutations.insert(
                                req_id,
                                PendingGitMutation {
                                    tx: ack_tx,
                                    origin_norm_cwd: norm_cwd,
                                    origin_repo_root,
                                    origin_identity_epoch,
                                    dispatch_seq,
                                    accepted_overlapping_status_cwds: HashMap::new(),
                                },
                            );
                            None
                        }
                        Some(_) => Some(format!("Host disconnected before {op_label}")),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let mut cleanup = PendingGitMutationGuard {
                core: Arc::clone(&core),
                host_id: owned_host_id,
                req_id,
                armed: true,
            };

            // Enforce ONE unified deadline covering BOTH wire enqueue and awaiting the RPC ack;
            // `cleanup` guarantees `pending_git_mutations` is always pruned on error, timeout, or
            // task cancellation.
            let out = match tokio::time::timeout(Duration::from_secs(timeout_secs), async {
                session
                    .send_wire(build_wire(req_id))
                    .await
                    .map_err(|e| format!("failed to {op_label}: {e}"))?;
                match ack_rx.await {
                    Ok(res) => {
                        cleanup.disarm();
                        res
                    }
                    Err(_) => Err(format!("Host disconnected while trying to {op_label}")),
                }
            })
            .await
            {
                Ok(res) => res,
                Err(_) => Err(format!(
                    "Timed out waiting for daemon to {op_label} (ensure orbit daemon is up to date)"
                )),
            };
            let _ = res_tx.send(out);
        });

        let ack = res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))??;

        // Automatically refresh cached git review data (status fallback + unified diff) for both
        // local and remote fleet hosts after the mutation succeeds—UNLESS `cwd` was rebound to a
        // different physical Git worktree while this mutation was in flight (R20-P1-4) OR a
        // coalesced post-completion status re-verification is already pending (R22-P1-2).
        if !ack.origin_cwd_rebound && !ack.reverify_pending {
            if !ack.status_refreshed {
                self.fetch_git_status(&host_id, &cwd);
            }
            let (refresh_staged, already_in_flight) = self
                .hosts
                .read()
                .ok()
                .and_then(|guard| {
                    let h = guard.get(&host_id)?;
                    let norm_cwd = h.canonical_git_cwd(&cwd);
                    let staged = h
                        .last_git_diff_staged
                        .get(&norm_cwd)
                        .copied()
                        .unwrap_or(false);
                    let in_flight = h.has_live_git_diff_in_flight(&(norm_cwd, None, staged));
                    Some((staged, in_flight))
                })
                .unwrap_or((false, false));
            if !already_in_flight {
                self.fetch_git_diff(&host_id, &cwd, None, refresh_staged);
            }
        }

        Ok(ack.outcome)
    }

    pub async fn git_stage_files_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        paths: Vec<String>,
        all: bool,
    ) -> Result<GitMutationOutcome, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        self.dispatch_git_mutation_on_host(
            host_id.to_string(),
            cwd_owned,
            25,
            "stage git files",
            move |request_id| WireMessage::GitStageFiles {
                request_id,
                cwd: cwd_wire,
                paths,
                all,
            },
        )
        .await
    }

    pub async fn git_unstage_files_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        paths: Vec<String>,
        all: bool,
    ) -> Result<GitMutationOutcome, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        self.dispatch_git_mutation_on_host(
            host_id.to_string(),
            cwd_owned,
            25,
            "unstage git files",
            move |request_id| WireMessage::GitUnstageFiles {
                request_id,
                cwd: cwd_wire,
                paths,
                all,
            },
        )
        .await
    }

    pub async fn git_apply_hunk_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        patch: String,
        reverse: bool,
        cached: bool,
    ) -> Result<GitMutationOutcome, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        self.dispatch_git_mutation_on_host(
            host_id.to_string(),
            cwd_owned,
            25,
            "apply git hunk",
            move |request_id| WireMessage::GitApplyHunk {
                request_id,
                cwd: cwd_wire,
                patch,
                reverse,
                cached,
            },
        )
        .await
    }

    pub async fn git_discard_files_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        paths: Vec<String>,
        include_untracked: bool,
    ) -> Result<GitMutationOutcome, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        self.dispatch_git_mutation_on_host(
            host_id.to_string(),
            cwd_owned,
            25,
            "discard git changes",
            move |request_id| WireMessage::GitDiscardFiles {
                request_id,
                cwd: cwd_wire,
                paths,
                include_untracked,
            },
        )
        .await
    }

    pub async fn git_commit_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        message: String,
        amend: bool,
    ) -> Result<GitCommitResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "commit git changes",
                move |request_id| WireMessage::GitCommit {
                    request_id,
                    cwd: cwd_wire,
                    message,
                    amend,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::Committed(res) => Ok(res),
            other => Err(format!("Unexpected git commit outcome: {other:?}")),
        }
    }

    pub async fn git_push_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        remote: Option<String>,
        branch: Option<String>,
        set_upstream: bool,
    ) -> Result<GitPushResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                75,
                "push git branch",
                move |request_id| WireMessage::GitPush {
                    request_id,
                    cwd: cwd_wire,
                    remote,
                    branch,
                    set_upstream,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::Pushed(res) => Ok(res),
            other => Err(format!("Unexpected git push outcome: {other:?}")),
        }
    }

    pub async fn git_create_pr_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        title: String,
        body: String,
        base: Option<String>,
        draft: bool,
    ) -> Result<GitCreatePrResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                75,
                "create pull request",
                move |request_id| WireMessage::GitCreatePr {
                    request_id,
                    cwd: cwd_wire,
                    title,
                    body,
                    base,
                    draft,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::PrCreated(res) => Ok(res),
            other => Err(format!("Unexpected git create PR outcome: {other:?}")),
        }
    }

    pub(super) async fn dispatch_git_collab_query_on_host(
        self: &Arc<Self>,
        host_id: String,
        timeout_secs: u64,
        op_label: &'static str,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
    ) -> Result<GitCollabQueryResult, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err(format!("Host is disconnected; reconnect to {op_label}"));
        };

        let core = Arc::clone(self);
        let owned_host_id = host_id.clone();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        struct PendingGitCollabQueryGuard {
            core: Arc<OrbitAppCore>,
            host_id: String,
            req_id: Uuid,
            armed: bool,
        }

        impl PendingGitCollabQueryGuard {
            fn disarm(&mut self) {
                self.armed = false;
            }
        }

        impl Drop for PendingGitCollabQueryGuard {
            fn drop(&mut self) {
                if self.armed
                    && let Ok(mut guard) = self.core.hosts.write()
                    && let Some(h) = guard.get_mut(&self.host_id)
                {
                    h.pending_rpcs.remove(&self.req_id);
                }
            }
        }

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some(format!("Host disconnected before {op_label}")),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let mut cleanup = PendingGitCollabQueryGuard {
                core: Arc::clone(&core),
                host_id: owned_host_id,
                req_id,
                armed: true,
            };

            let out = match tokio::time::timeout(Duration::from_secs(timeout_secs), async {
                session
                    .send_wire(build_wire(req_id))
                    .await
                    .map_err(|e| format!("failed to {op_label}: {e}"))?;
                match ack_rx.await {
                    Ok(res) => {
                        cleanup.disarm();
                        res
                    }
                    Err(_) => Err(format!("Host disconnected while trying to {op_label}")),
                }
            })
            .await
            {
                Ok(res) => res,
                Err(_) => Err(format!(
                    "Timed out waiting for daemon to {op_label} (ensure orbit daemon is up to date)"
                )),
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    pub async fn git_stash_list_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitStashListResult, String> {
        let cwd_wire = cwd.to_string();
        let res = self
            .dispatch_git_collab_query_on_host(
                host_id.to_string(),
                25,
                "list git stashes",
                move |request_id| WireMessage::GitStashList {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match res {
            GitCollabQueryResult::StashList(list) => Ok(list),
            other => Err(format!("Unexpected git stash list outcome: {other:?}")),
        }
    }

    pub async fn git_stash_push_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        message: Option<String>,
        include_untracked: bool,
    ) -> Result<GitStashMutationResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "push git stash",
                move |request_id| WireMessage::GitStashPush {
                    request_id,
                    cwd: cwd_wire,
                    message,
                    include_untracked,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::StashMutated(res) => Ok(res),
            other => Err(format!("Unexpected git stash push outcome: {other:?}")),
        }
    }

    pub async fn git_stash_apply_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        stash_ref: String,
        expected_oid: Option<String>,
    ) -> Result<GitStashMutationResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "apply git stash",
                move |request_id| WireMessage::GitStashApply {
                    request_id,
                    cwd: cwd_wire,
                    stash_ref,
                    expected_oid,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::StashMutated(res) => Ok(res),
            other => Err(format!("Unexpected git stash apply outcome: {other:?}")),
        }
    }

    pub async fn git_stash_pop_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        stash_ref: String,
        expected_oid: Option<String>,
    ) -> Result<GitStashMutationResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "pop git stash",
                move |request_id| WireMessage::GitStashPop {
                    request_id,
                    cwd: cwd_wire,
                    stash_ref,
                    expected_oid,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::StashMutated(res) => Ok(res),
            other => Err(format!("Unexpected git stash pop outcome: {other:?}")),
        }
    }

    pub async fn git_stash_drop_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        stash_ref: String,
        expected_oid: Option<String>,
    ) -> Result<GitStashMutationResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                25,
                "drop git stash",
                move |request_id| WireMessage::GitStashDrop {
                    request_id,
                    cwd: cwd_wire,
                    stash_ref,
                    expected_oid,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::StashMutated(res) => Ok(res),
            other => Err(format!("Unexpected git stash drop outcome: {other:?}")),
        }
    }

    pub async fn git_rebase_status_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitRebaseStatus, String> {
        let cwd_wire = cwd.to_string();
        let res = self
            .dispatch_git_collab_query_on_host(
                host_id.to_string(),
                25,
                "inspect git rebase status",
                move |request_id| WireMessage::GitRebaseStatus {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match res {
            GitCollabQueryResult::RebaseStatus(status) => Ok(status),
            other => Err(format!("Unexpected git rebase status outcome: {other:?}")),
        }
    }

    pub async fn git_rebase_start_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        onto_ref: String,
    ) -> Result<GitRebaseActionResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "start git rebase",
                move |request_id| WireMessage::GitRebaseStart {
                    request_id,
                    cwd: cwd_wire,
                    onto_ref,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::RebaseAction(res) => Ok(res),
            other => Err(format!("Unexpected git rebase start outcome: {other:?}")),
        }
    }

    pub async fn git_rebase_continue_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitRebaseActionResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "continue git rebase",
                move |request_id| WireMessage::GitRebaseContinue {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::RebaseAction(res) => Ok(res),
            other => Err(format!("Unexpected git rebase continue outcome: {other:?}")),
        }
    }

    pub async fn git_rebase_abort_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitRebaseActionResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "abort git rebase",
                move |request_id| WireMessage::GitRebaseAbort {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::RebaseAction(res) => Ok(res),
            other => Err(format!("Unexpected git rebase abort outcome: {other:?}")),
        }
    }

    pub async fn git_rebase_skip_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        expected_step: Option<u32>,
    ) -> Result<GitRebaseActionResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "skip git rebase commit",
                move |request_id| WireMessage::GitRebaseSkip {
                    request_id,
                    cwd: cwd_wire,
                    expected_step,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::RebaseAction(res) => Ok(res),
            other => Err(format!("Unexpected git rebase skip outcome: {other:?}")),
        }
    }

    pub async fn git_list_conflicts_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitConflictListResult, String> {
        let cwd_wire = cwd.to_string();
        let res = self
            .dispatch_git_collab_query_on_host(
                host_id.to_string(),
                25,
                "list git conflicts",
                move |request_id| WireMessage::GitListConflicts {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match res {
            GitCollabQueryResult::ConflictList(list) => Ok(list),
            other => Err(format!("Unexpected git conflict list outcome: {other:?}")),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn git_resolve_conflict_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        path: String,
        block_index: Option<u32>,
        resolution: GitConflictResolution,
        auto_stage: bool,
        expected_sha256: Option<String>,
    ) -> Result<GitResolveConflictResult, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                30,
                "resolve git conflict",
                move |request_id| WireMessage::GitResolveConflict {
                    request_id,
                    cwd: cwd_wire,
                    path,
                    block_index,
                    resolution,
                    auto_stage,
                    expected_sha256,
                },
            )
            .await?;
        match outcome {
            GitMutationOutcome::ConflictResolved(res) => Ok(res),
            other => Err(format!(
                "Unexpected git conflict resolution outcome: {other:?}"
            )),
        }
    }

    pub async fn git_pr_status_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitPrStatus, String> {
        let cwd_wire = cwd.to_string();
        let res = self
            .dispatch_git_collab_query_on_host(
                host_id.to_string(),
                30,
                "fetch pull request status",
                move |request_id| WireMessage::GitPrStatus {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match res {
            GitCollabQueryResult::PrStatus(status) => Ok(status),
            other => Err(format!("Unexpected git PR status outcome: {other:?}")),
        }
    }

    pub async fn git_generate_commit_message_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitGeneratedCommitMessage, String> {
        let cwd_wire = cwd.to_string();
        let res = self
            .dispatch_git_collab_query_on_host(
                host_id.to_string(),
                20,
                "generate commit message",
                move |request_id| WireMessage::GitGenerateCommitMessage {
                    request_id,
                    cwd: cwd_wire,
                },
            )
            .await?;
        match res {
            GitCollabQueryResult::CommitMessage(msg) => Ok(msg),
            other => Err(format!(
                "Unexpected git commit message generation outcome: {other:?}"
            )),
        }
    }
}
