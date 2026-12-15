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

    pub(super) fn clear(&mut self) {
        self.entries.clear();
        self.order.clear();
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
        if self.require_online_session(host_id).is_err() {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            if !guard.contains_key(host_id) {
                return Err(format!("host `{host_id}` not found"));
            }
            drop(guard);
            if let Some(cached) = self.git_repos_inspection(host_id, path) {
                return Ok(cached);
            }
            return Err("Host is disconnected".into());
        }
        let owned_path = path.to_string();
        host_rpc!(self, host_id, 6, "inspect git repositories", |request_id| {
            WireMessage::InspectGitRepos {
                request_id,
                cwd: owned_path,
                extra_dirs,
            }
        })
    }

    pub fn inspect_git_repos_blocking(
        self: &Arc<Self>,
        host_id: &str,
        path: &str,
        extra_dirs: Vec<String>,
    ) -> Result<GitReposInspectionView, String> {
        self.run_mobile_rpc(self.inspect_git_repos_on_host(host_id, path, extra_dirs))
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
        let reg_cwd = cwd.clone();
        let ack: GitMutationAck = self
            .send_custom_rpc(
                &host_id,
                move |h, req_id, tx| {
                    let norm_cwd = h.canonical_git_cwd(&reg_cwd);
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
                            tx,
                            origin_norm_cwd: norm_cwd,
                            origin_repo_root,
                            origin_identity_epoch,
                            dispatch_seq,
                            accepted_overlapping_status_cwds: HashMap::new(),
                        },
                    );
                },
                |h, req_id| {
                    h.pending_git_mutations.remove(&req_id);
                },
                build_wire,
                op_label,
                Duration::from_secs(timeout_secs),
            )
            .await?;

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

    async fn git_mutation_extract<T>(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        timeout_secs: u64,
        op_label: &'static str,
        build_wire: impl FnOnce(Uuid, String) -> WireMessage + Send + 'static,
        extract: impl FnOnce(GitMutationOutcome) -> Result<T, String>,
    ) -> Result<T, String> {
        let cwd_owned = cwd.to_string();
        let cwd_wire = cwd_owned.clone();
        let outcome = self
            .dispatch_git_mutation_on_host(
                host_id.to_string(),
                cwd_owned,
                timeout_secs,
                op_label,
                move |request_id| build_wire(request_id, cwd_wire),
            )
            .await?;
        extract(outcome).map_err(|other| format!("Unexpected {op_label} outcome: {other}"))
    }

    async fn git_collab_extract<T>(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        timeout_secs: u64,
        op_label: &'static str,
        build_wire: impl FnOnce(Uuid, String) -> WireMessage + Send + 'static,
        extract: impl FnOnce(GitCollabQueryResult) -> Result<T, String>,
    ) -> Result<T, String> {
        let cwd_wire = cwd.to_string();
        let res: GitCollabQueryResult = self
            .send_rpc(
                host_id,
                move |request_id| build_wire(request_id, cwd_wire),
                op_label,
                Duration::from_secs(timeout_secs),
            )
            .await?;
        extract(res).map_err(|other| format!("Unexpected {op_label} outcome: {other}"))
    }

    pub async fn git_list_branches_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
    ) -> Result<GitBranchListResult, String> {
        let legacy = self
            .daemon_release(host_id)
            .is_some_and(|v| v < (0, 15, 14));
        let rpc_res = if legacy {
            Err("Git branches require Orbit daemon 0.15.14 or newer".to_string())
        } else {
            self.git_collab_extract(
                host_id,
                cwd,
                10,
                "list git branches",
                |request_id, cwd| WireMessage::GitListBranches { request_id, cwd },
                |payload| match payload {
                    GitCollabQueryResult::Branches(res) => Ok(res),
                    other => Err(format!("{other:?}")),
                },
            )
            .await
        };
        match rpc_res {
            Ok(res) => Ok(res),
            Err(err)
                if (legacy || is_legacy_daemon_rpc_error(&err))
                    && self.is_local_host(host_id)
                    && self.is_registered_local_cwd(host_id, cwd) =>
            {
                let cwd_fb = cwd.to_string();
                tokio::task::spawn_blocking(move || {
                    crate::desktop_ops::local_git_list_branches(&cwd_fb)
                })
                .await
                .map_err(|e| format!("Local git branch listing task failed: {e}"))?
            }
            Err(err) => Err(err),
        }
    }

    pub async fn git_checkout_branch_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        branch: &str,
        create: bool,
        start_point: Option<&str>,
    ) -> Result<GitCheckoutBranchResult, String> {
        let cwd_wire = cwd.to_string();
        let branch_wire = branch.to_string();
        let start_point_wire = start_point.map(ToOwned::to_owned);
        let legacy = self
            .daemon_release(host_id)
            .is_some_and(|v| v < (0, 15, 14));
        let rpc_res: Result<GitCheckoutBranchResult, String> = if legacy {
            Err("Git branches require Orbit daemon 0.15.14 or newer".to_string())
        } else {
            self.send_rpc(
                host_id,
                move |request_id| WireMessage::GitCheckoutBranch {
                    request_id,
                    cwd: cwd_wire,
                    branch: branch_wire,
                    create,
                    start_point: start_point_wire,
                },
                "git_checkout_branch",
                Duration::from_secs(20),
            )
            .await
        };

        let result = match rpc_res {
            Ok(res) => res,
            Err(err)
                if (legacy || is_legacy_daemon_rpc_error(&err))
                    && self.is_local_host(host_id)
                    && self.is_registered_local_cwd(host_id, cwd) =>
            {
                let cwd_fb = cwd.to_string();
                let branch_fb = branch.to_string();
                let sp_fb = start_point.map(ToOwned::to_owned);
                let local_res = tokio::task::spawn_blocking(move || {
                    crate::desktop_ops::local_git_checkout_branch(
                        &cwd_fb,
                        &branch_fb,
                        create,
                        sp_fb.as_deref(),
                    )
                })
                .await
                .map_err(|e| format!("Local git checkout task failed: {e}"))??;

                let branch_opt = (!local_res.branch.is_empty()).then(|| local_res.branch.clone());
                let norm_cwd = crate::sidebar::normalize_project_path(cwd);
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(state) = guard.get_mut(host_id)
                {
                    let git_cwd_key = state.canonical_git_cwd(cwd);
                    state.bump_git_status_revision(&git_cwd_key);
                    state.git_diffs.retain(|(sc, _, _), _| sc != &git_cwd_key);
                    if let Some(status) = state.git_statuses.get_mut(&git_cwd_key) {
                        status.branch = branch_opt.clone();
                    }
                    if let Some(insp) = state.git_repos_by_cwd.get_mut(&norm_cwd) {
                        insp.git_branch = branch_opt.clone();
                    }
                    for ws in &mut state.workspaces {
                        if crate::sidebar::normalize_project_path(&ws.cwd) == norm_cwd
                            && ws.archived_at.is_none()
                        {
                            ws.git_branch = branch_opt.clone();
                        }
                    }
                    for dp in &mut state.discovered_projects {
                        if crate::sidebar::normalize_project_path(&dp.path) == norm_cwd {
                            dp.git_branch = branch_opt.clone();
                        }
                    }
                }
                if let Ok(mut cache) = self.git_review_cache.lock() {
                    cache.clear();
                }
                self.emit(|revision| CoreNotification::GitChanged {
                    revision,
                    host_id: host_id.to_string(),
                    cwd: cwd.to_string(),
                });
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: host_id.to_string(),
                });
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                local_res
            }
            Err(err) => return Err(err),
        };

        self.fetch_git_status(host_id, cwd);
        self.fetch_git_diff(host_id, cwd, None, false);
        Ok(result)
    }
}

fn is_legacy_daemon_rpc_error(err: &str) -> bool {
    let lower = err.to_ascii_lowercase();
    lower.contains("unknown variant")
        || lower.contains("invalid_message")
        || lower.contains("invalid_wire_message")
        || lower.contains("failed to decode wire message")
        || lower.contains("invalid_json")
}

macro_rules! define_git_rpcs {
    (@one $(#[$meta:meta])* mut $name:ident($($arg:ident : $ty:ty),* $(,)?) [$secs:expr, $op:literal] => |$req:ident, $cwd:ident| $msg:expr) => {
        $(#[$meta])*
        pub async fn $name(self: &Arc<Self>, host_id: &str, cwd: &str $(, $arg: $ty)*) -> Result<GitMutationOutcome, String> {
            let $cwd = cwd.to_string();
            self.dispatch_git_mutation_on_host(host_id.to_string(), cwd.to_string(), $secs, $op, move |$req| $msg).await
        }
    };
    (@one $(#[$meta:meta])* mut_ext $name:ident($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty [$secs:expr, $op:literal] => |$req:ident, $cwd:ident| $msg:expr => $var:ident) => {
        $(#[$meta])*
        pub async fn $name(self: &Arc<Self>, host_id: &str, cwd: &str $(, $arg: $ty)*) -> Result<$ret, String> {
            self.git_mutation_extract(host_id, cwd, $secs, $op, move |$req, $cwd| $msg, |o| match o {
                GitMutationOutcome::$var(res) => Ok(res),
                other => Err(format!("{other:?}")),
            }).await
        }
    };
    (@one $(#[$meta:meta])* collab $name:ident($($arg:ident : $ty:ty),* $(,)?) -> $ret:ty [$secs:expr, $op:literal] => |$req:ident, $cwd:ident| $msg:expr => $var:ident) => {
        $(#[$meta])*
        pub async fn $name(self: &Arc<Self>, host_id: &str, cwd: &str $(, $arg: $ty)*) -> Result<$ret, String> {
            self.git_collab_extract(host_id, cwd, $secs, $op, move |$req, $cwd| $msg, |r| match r {
                GitCollabQueryResult::$var(res) => Ok(res),
                other => Err(format!("{other:?}")),
            }).await
        }
    };
    ($($(#[$meta:meta])* $kind:ident $name:ident($($arg:ident : $ty:ty),* $(,)?) $(-> $ret:ty)? [$secs:expr, $op:literal] => |$req:ident, $cwd:ident| $msg:expr $(=> $var:ident)?;)*) => {
        impl OrbitAppCore {
            $(define_git_rpcs!(@one $(#[$meta])* $kind $name($($arg: $ty),*) $(-> $ret)? [$secs, $op] => |$req, $cwd| $msg $(=> $var)?);)*
        }
    };
}

define_git_rpcs! {
    mut git_stage_files_on_host(paths: Vec<String>, all: bool) [25, "stage git files"]
        => |request_id, cwd| WireMessage::GitStageFiles { request_id, cwd, paths, all };
    mut git_unstage_files_on_host(paths: Vec<String>, all: bool) [25, "unstage git files"]
        => |request_id, cwd| WireMessage::GitUnstageFiles { request_id, cwd, paths, all };
    mut git_apply_hunk_on_host(patch: String, reverse: bool, cached: bool) [25, "apply git hunk"]
        => |request_id, cwd| WireMessage::GitApplyHunk { request_id, cwd, patch, reverse, cached };
    mut git_discard_files_on_host(paths: Vec<String>, include_untracked: bool) [25, "discard git changes"]
        => |request_id, cwd| WireMessage::GitDiscardFiles { request_id, cwd, paths, include_untracked };
    mut_ext git_commit_on_host(message: String, amend: bool) -> GitCommitResult [30, "commit git changes"]
        => |request_id, cwd| WireMessage::GitCommit { request_id, cwd, message, amend } => Committed;
    mut_ext git_push_on_host(remote: Option<String>, branch: Option<String>, set_upstream: bool) -> GitPushResult [75, "push git branch"]
        => |request_id, cwd| WireMessage::GitPush { request_id, cwd, remote, branch, set_upstream } => Pushed;
    mut_ext git_create_pr_on_host(title: String, body: String, base: Option<String>, draft: bool) -> GitCreatePrResult [75, "create pull request"]
        => |request_id, cwd| WireMessage::GitCreatePr { request_id, cwd, title, body, base, draft } => PrCreated;
    collab git_stash_list_on_host() -> GitStashListResult [25, "list git stashes"]
        => |request_id, cwd| WireMessage::GitStashList { request_id, cwd } => StashList;
    mut_ext git_stash_push_on_host(message: Option<String>, include_untracked: bool) -> GitStashMutationResult [30, "push git stash"]
        => |request_id, cwd| WireMessage::GitStashPush { request_id, cwd, message, include_untracked } => StashMutated;
    mut_ext git_stash_apply_on_host(stash_ref: String, expected_oid: Option<String>) -> GitStashMutationResult [30, "apply git stash"]
        => |request_id, cwd| WireMessage::GitStashApply { request_id, cwd, stash_ref, expected_oid } => StashMutated;
    mut_ext git_stash_pop_on_host(stash_ref: String, expected_oid: Option<String>) -> GitStashMutationResult [30, "pop git stash"]
        => |request_id, cwd| WireMessage::GitStashPop { request_id, cwd, stash_ref, expected_oid } => StashMutated;
    mut_ext git_stash_drop_on_host(stash_ref: String, expected_oid: Option<String>) -> GitStashMutationResult [25, "drop git stash"]
        => |request_id, cwd| WireMessage::GitStashDrop { request_id, cwd, stash_ref, expected_oid } => StashMutated;
    collab git_rebase_status_on_host() -> GitRebaseStatus [25, "inspect git rebase status"]
        => |request_id, cwd| WireMessage::GitRebaseStatus { request_id, cwd } => RebaseStatus;
    mut_ext git_rebase_start_on_host(onto_ref: String) -> GitRebaseActionResult [30, "start git rebase"]
        => |request_id, cwd| WireMessage::GitRebaseStart { request_id, cwd, onto_ref } => RebaseAction;
    mut_ext git_rebase_continue_on_host() -> GitRebaseActionResult [30, "continue git rebase"]
        => |request_id, cwd| WireMessage::GitRebaseContinue { request_id, cwd } => RebaseAction;
    mut_ext git_rebase_abort_on_host() -> GitRebaseActionResult [30, "abort git rebase"]
        => |request_id, cwd| WireMessage::GitRebaseAbort { request_id, cwd } => RebaseAction;
    mut_ext git_rebase_skip_on_host(expected_step: Option<u32>) -> GitRebaseActionResult [30, "skip git rebase commit"]
        => |request_id, cwd| WireMessage::GitRebaseSkip { request_id, cwd, expected_step } => RebaseAction;
    collab git_list_conflicts_on_host() -> GitConflictListResult [25, "list git conflicts"]
        => |request_id, cwd| WireMessage::GitListConflicts { request_id, cwd } => ConflictList;
    #[allow(clippy::too_many_arguments)]
    mut_ext git_resolve_conflict_on_host(path: String, block_index: Option<u32>, resolution: GitConflictResolution, auto_stage: bool, expected_sha256: Option<String>) -> GitResolveConflictResult [30, "resolve git conflict"]
        => |request_id, cwd| WireMessage::GitResolveConflict { request_id, cwd, path, block_index, resolution, auto_stage, expected_sha256 } => ConflictResolved;
    collab git_pr_status_on_host() -> GitPrStatus [30, "fetch pull request status"]
        => |request_id, cwd| WireMessage::GitPrStatus { request_id, cwd } => PrStatus;
    collab git_generate_commit_message_on_host() -> GitGeneratedCommitMessage [20, "generate commit message"]
        => |request_id, cwd| WireMessage::GitGenerateCommitMessage { request_id, cwd } => CommitMessage;
}
