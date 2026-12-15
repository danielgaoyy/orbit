//! Apply Git status and diff replies under the host state lock.

use super::*;

#[derive(Default)]
pub(in crate::app_core) struct GitInboundEffects {
    pub(in crate::app_core) diffs: Vec<(String, Option<String>, bool)>,
    pub(in crate::app_core) statuses: Vec<String>,
    notifications: Vec<String>,
}

impl GitInboundEffects {
    pub(in crate::app_core) fn notify(&mut self, cwd: String) {
        if !cwd.is_empty() && !self.notifications.contains(&cwd) {
            self.notifications.push(cwd);
        }
    }

    pub(in crate::app_core) fn dispatch(self, core: &Arc<OrbitAppCore>, host_id: &str) {
        for (cwd, path, staged) in self.diffs {
            core.fetch_git_diff(host_id, &cwd, path.as_deref(), staged);
        }
        for cwd in self.statuses {
            core.fetch_git_status(host_id, &cwd);
        }
        for cwd in self.notifications {
            core.emit(|revision| CoreNotification::GitChanged {
                revision,
                host_id: host_id.to_string(),
                cwd,
            });
        }
    }

    fn invalidate_diffs(
        &mut self,
        state: &mut HostMemoryState,
        cwd: &str,
        watermark: u64,
        identity_changed: bool,
        status: &GitStatusSnapshot,
    ) {
        for ((stored_cwd, _, _), seq) in &mut state.latest_dispatched_git_diff_req_seq {
            if stored_cwd == cwd {
                *seq = (*seq).max(watermark);
            }
        }
        state
            .git_diffs
            .retain(|(stored_cwd, _, _), _| stored_cwd != cwd);
        let mut invalidated = Vec::new();
        state.pending_git_diff_requests.retain(|_, req| {
            if req.norm_cwd == cwd && (identity_changed || req.req_seq < watermark) {
                invalidated.push(req.clone());
                false
            } else {
                true
            }
        });
        if !status.is_git_repo || status.files.is_empty() || invalidated.is_empty() {
            return;
        }

        let remaining: Vec<_> = status
            .files
            .iter()
            .map(|file| RemainingGitStatusPath {
                norm_path: normalize_git_rel_path(&file.path),
                staged: file.staged,
                is_dir_summary: file.path.ends_with('/'),
            })
            .collect();
        let mut seen = HashSet::new();
        for req in invalidated {
            let still_present = match (req.path.as_deref(), status.repo_prefix.as_deref()) {
                (Some(path), Some(prefix)) => {
                    git_status_paths_match_request(path, Some(prefix), req.staged, &remaining)
                }
                _ => remaining.iter().any(|entry| entry.staged == req.staged),
            };
            if still_present && seen.insert((req.path.clone(), req.staged)) {
                self.diffs.push((req.raw_cwd, req.path, req.staged));
            }
        }
    }

    pub(in crate::app_core) fn apply_status(
        &mut self,
        state: &mut HostMemoryState,
        request_id: Uuid,
        status: GitStatusSnapshot,
    ) {
        let cwd = status.cwd.clone();
        let norm_cwd = crate::sidebar::normalize_project_path(&cwd);
        let git_cwd_key = state.canonical_git_cwd(&cwd);
        // R20-P1-3 / R22-P1-1: Validate dispatch sequence against the highest
        // already-accepted status/mutation sequence AND directory identity watermark
        // for `git_cwd_key` BEFORE mutating any state, root, prefix, or notification.
        // Untracked responses allocate a fresh higher sequence.
        let (effective_status_seq, req_origin_identity_epoch) =
            if let Some((_req_cwd, _raw_cwd, dispatch_seq, origin_epoch)) =
                state.pending_git_status_requests.remove(&request_id)
            {
                (dispatch_seq, Some(origin_epoch))
            } else {
                state.next_git_status_req_seq = state.next_git_status_req_seq.saturating_add(1);
                (state.next_git_status_req_seq, None)
            };
        let prev_accepted_seq = state
            .git_status_seq_by_cwd
            .get(&git_cwd_key)
            .copied()
            .unwrap_or(0);
        if effective_status_seq < prev_accepted_seq {
            // Out-of-order stale `GitStatusResponse` dispatched before an already
            // accepted status or mutation snapshot: drop with ZERO side effects.
            return;
        }
        let prev_root = state.git_repo_root_by_cwd.get(&git_cwd_key).cloned();
        let prev_prefix = state.git_repo_prefix_by_cwd.get(&git_cwd_key).cloned();
        let prev_was_non_git = state
            .git_statuses
            .get(&git_cwd_key)
            .is_some_and(|s| !s.is_git_repo);
        let new_root = if status.is_git_repo {
            status
                .repo_root
                .clone()
                .or_else(|| derive_git_repo_root(&git_cwd_key, status.repo_prefix.as_deref()))
        } else {
            None
        };
        let new_prefix = if status.is_git_repo {
            status.repo_prefix.as_deref().map(normalize_git_rel_path)
        } else {
            None
        };
        // R19-P1-1 / R20-P1-1 / R20-P1-2: Full physical directory identity is
        // `(repo_root, repo_prefix)`. Any change in worktree root, within-worktree
        // subdir prefix (`one` -> `two`), or non-git -> git transition bumps
        // `cwd_identity_epoch` and invalidates old diffs & in-flight UUIDs.
        let root_changed = match (&prev_root, &new_root) {
            (Some(old), Some(new)) => old != new,
            (Some(_), None) => true,
            _ => false,
        };
        let prefix_changed = match (&prev_prefix, &new_prefix) {
            (Some(old), Some(new)) => old != new,
            (Some(_), None) if !status.is_git_repo => true,
            _ => false,
        };
        let became_git_repo = prev_was_non_git && status.is_git_repo;
        let identity_changed = root_changed || prefix_changed || became_git_repo;

        let current_identity_epoch = state
            .git_cwd_identity_epoch
            .get(&git_cwd_key)
            .copied()
            .unwrap_or(0);
        let identity_status_wm = state
            .git_cwd_identity_status_watermark
            .get(&git_cwd_key)
            .copied()
            .unwrap_or(0);
        let dispatched_before_current_identity = effective_status_seq <= identity_status_wm
            || req_origin_identity_epoch
                .is_some_and(|orig_epoch| orig_epoch < current_identity_epoch);

        if identity_changed && dispatched_before_current_identity {
            // R22-P1-1: Status query dispatched BEFORE the current directory
            // identity was established returned a conflicting `(repo_root,
            // repo_prefix)` (e.g. sampled A before symlink switched A -> B,
            // arriving after B's diff already established B). NEVER rebind back
            // to A or evict B's confirmed diffs; ensure ONE fresh verification
            // `GetGitStatus` (`dispatch_seq > identity_status_wm`) is in flight
            // to verify the directory's current target.
            let has_verification_in_flight = state.pending_git_status_requests.values().any(
                |(req_norm_cwd, _, req_seq, orig_epoch)| {
                    req_norm_cwd == &git_cwd_key
                        && *req_seq > identity_status_wm
                        && *orig_epoch >= current_identity_epoch
                },
            );
            if !has_verification_in_flight {
                self.statuses.push(cwd);
            }
            return;
        }
        let completed_mutation_reverify = state
            .git_pending_mutation_reverify_by_cwd
            .get(&git_cwd_key)
            .is_some_and(|&reverify_wm| effective_status_seq > reverify_wm);
        if completed_mutation_reverify {
            state
                .git_pending_mutation_reverify_by_cwd
                .remove(&git_cwd_key);
        }

        if identity_changed {
            state
                .git_pending_mutation_reverify_by_cwd
                .remove(&git_cwd_key);
            state.bump_git_cwd_identity_epoch(&git_cwd_key);
            state
                .git_cwd_identity_status_watermark
                .insert(git_cwd_key.clone(), effective_status_seq);
            state
                .git_cwd_identity_established_status_seq
                .insert(git_cwd_key.clone(), effective_status_seq);
            state.next_git_diff_req_seq = state.next_git_diff_req_seq.saturating_add(1);
            let root_change_watermark = state.next_git_diff_req_seq;
            state
                .git_cwd_identity_watermark
                .insert(git_cwd_key.clone(), root_change_watermark);
            state
                .git_cwd_root_set_seq
                .insert(git_cwd_key.clone(), root_change_watermark);
            self.invalidate_diffs(state, &git_cwd_key, root_change_watermark, true, &status);
        } else if completed_mutation_reverify {
            // R22-P1-2: Post-mutation re-verification completed! Now that we
            // hold the authoritative post-completion snapshot, advance diff
            // watermarks, evict pre-reverify cached diffs for `git_cwd_key`,
            // and re-dispatch any invalidated in-flight diff requests still
            // matching the authoritative status.
            state.next_git_diff_req_seq = state.next_git_diff_req_seq.saturating_add(1);
            let reverify_diff_wm = state.next_git_diff_req_seq;
            if let Some(ref root) = new_root {
                state
                    .latest_mutation_watermark_by_repo_root
                    .entry(root.clone())
                    .and_modify(|wm| {
                        if *wm < reverify_diff_wm {
                            *wm = reverify_diff_wm;
                        }
                    })
                    .or_insert(reverify_diff_wm);
            }
            self.invalidate_diffs(state, &git_cwd_key, reverify_diff_wm, false, &status);
        }

        if status.is_git_repo {
            if let Some(ref repo_root) = new_root {
                state
                    .git_repo_root_by_cwd
                    .insert(git_cwd_key.clone(), repo_root.clone());
                if prev_root.is_none() {
                    state
                        .git_cwd_root_set_seq
                        .insert(git_cwd_key.clone(), state.next_git_diff_req_seq);
                    state
                        .git_cwd_identity_established_status_seq
                        .insert(git_cwd_key.clone(), effective_status_seq);
                }
            } else {
                state.git_repo_root_by_cwd.remove(&git_cwd_key);
            }
            if let Some(ref prefix) = new_prefix {
                state
                    .git_repo_prefix_by_cwd
                    .insert(git_cwd_key.clone(), prefix.clone());
            } else {
                state.git_repo_prefix_by_cwd.remove(&git_cwd_key);
            }
        } else {
            state.git_repo_root_by_cwd.remove(&git_cwd_key);
            state.git_repo_prefix_by_cwd.remove(&git_cwd_key);
        }

        // R22-P1-2: Record that a valid status snapshot was accepted while
        // a potentially overlapping mutation on the same worktree was in
        // flight, so a delayed mutation ack can coalesce ONE post-completion
        // verification `GetGitStatus` even after this read has finished.
        for pending_mut in state.pending_git_mutations.values_mut() {
            let may_overlap_worktree = git_cwd_key == pending_mut.origin_norm_cwd
                || pending_mut
                    .origin_repo_root
                    .as_deref()
                    .is_some_and(|mr| new_root.as_deref() == Some(mr))
                || pending_mut.origin_repo_root.is_none();
            if may_overlap_worktree {
                pending_mut
                    .accepted_overlapping_status_cwds
                    .entry(git_cwd_key.clone())
                    .or_insert_with(|| cwd.clone());
            }
        }

        state
            .git_status_seq_by_cwd
            .insert(git_cwd_key.clone(), effective_status_seq);
        state.bump_git_status_revision(&git_cwd_key);
        if status.is_git_repo
            && let Some(ref repo_root) = new_root
        {
            let should_update_wt = state
                .latest_git_status_by_repo_root
                .get(repo_root)
                .is_none_or(|(prev_seq, _)| effective_status_seq >= *prev_seq);
            if should_update_wt {
                state
                    .latest_git_status_by_repo_root
                    .insert(repo_root.clone(), (effective_status_seq, status.clone()));
            }
        }

        state.git_repos_by_cwd.insert(
            norm_cwd.clone(),
            GitReposInspectionView {
                path: norm_cwd,
                is_git_repo: status.is_git_repo,
                git_branch: status.branch.clone(),
                nested_git_repos: status.nested_git_repos.clone(),
            },
        );
        state.git_statuses.insert(git_cwd_key, status);
        self.notify(cwd);
    }

    pub(in crate::app_core) fn apply_diff(
        &mut self,
        state: &mut HostMemoryState,
        request_id: Uuid,
        unified_diff: String,
        repo_root: Option<String>,
        repo_prefix: Option<String>,
    ) {
        if let Some(req) = state.pending_git_diff_requests.remove(&request_id) {
            // R19-P1-2: Keep response `repo_root` / `repo_prefix` strictly local until
            // ALL validity checks (identity watermark, slot sequence watermark, and
            // pre-switch guard) pass! Expired or superseded replies MUST NEVER
            // overwrite `git_repo_root_by_cwd` or `git_repo_prefix_by_cwd`.
            let resp_root_local = repo_root
                .clone()
                .or_else(|| derive_git_repo_root(&req.norm_cwd, repo_prefix.as_deref()));
            let resp_prefix_local = repo_prefix.as_deref().map(normalize_git_rel_path);

            let slot_key = (req.norm_cwd.clone(), req.path.clone(), req.staged);
            let latest_dispatched = state
                .latest_dispatched_git_diff_req_seq
                .get(&slot_key)
                .copied()
                .unwrap_or(0);
            let cwd_identity_wm = state
                .git_cwd_identity_watermark
                .get(&req.norm_cwd)
                .copied()
                .unwrap_or(0);
            let cwd_root_set_seq = state
                .git_cwd_root_set_seq
                .get(&req.norm_cwd)
                .copied()
                .unwrap_or(0);
            let existing_cwd_root = state.git_repo_root_by_cwd.get(&req.norm_cwd).cloned();
            let existing_cwd_prefix = state.git_repo_prefix_by_cwd.get(&req.norm_cwd).cloned();

            let identity_mismatch = existing_cwd_root
                .as_deref()
                .is_some_and(|cur| resp_root_local.as_deref().is_some_and(|resp| resp != cur))
                || existing_cwd_prefix.as_deref().is_some_and(|cur_p| {
                    resp_prefix_local
                        .as_deref()
                        .is_some_and(|resp_p| resp_p != cur_p)
                });
            let cwd_established_status_seq = state
                .git_cwd_identity_established_status_seq
                .get(&req.norm_cwd)
                .copied()
                .unwrap_or(0);
            let stale_pre_switch_reply = identity_mismatch
                && req.req_seq <= cwd_root_set_seq
                && (cwd_established_status_seq == 0
                    || req.status_seq_at_dispatch < cwd_established_status_seq);
            if req.req_seq < cwd_identity_wm
                || req.req_seq < latest_dispatched
                || stale_pre_switch_reply
            {
                // Stale/superseded/pre-switch reply: drop with ZERO map/status/cache
                // mutations. If a pre-switch reply was the last in-flight request for
                // this slot, notify `cwd` so visible UI observes `diff_in_flight=false`.
                if stale_pre_switch_reply && !state.has_live_git_diff_in_flight(&slot_key) {
                    self.notify(req.raw_cwd);
                }
            } else {
                let resolved_root = resp_root_local
                    .clone()
                    .or_else(|| existing_cwd_root.clone());
                let worktree_watermark = resolved_root
                    .as_deref()
                    .and_then(|root| {
                        state
                            .latest_mutation_watermark_by_repo_root
                            .get(root)
                            .copied()
                    })
                    .unwrap_or(0);

                if req.req_seq < worktree_watermark {
                    // Cold-start subdir/symlink received a pre-mutation reply for a
                    // physical worktree that already mutated!
                    // 1. Record identity ONLY if this cwd had no known identity yet
                    //    (R19-P1-2 / R20-P1-2: never overwrite a newer root/prefix).
                    if existing_cwd_root.is_none() && existing_cwd_prefix.is_none() {
                        if let Some(ref root) = resolved_root {
                            state
                                .git_repo_root_by_cwd
                                .insert(req.norm_cwd.clone(), root.clone());
                        }
                        if let Some(ref p) = resp_prefix_local {
                            state
                                .git_repo_prefix_by_cwd
                                .insert(req.norm_cwd.clone(), p.clone());
                        }
                    }
                    let slot_wm = state
                        .latest_dispatched_git_diff_req_seq
                        .entry(slot_key.clone())
                        .or_insert(0);
                    if *slot_wm < worktree_watermark {
                        *slot_wm = worktree_watermark;
                    }

                    // 2. R19-P1-3 / R20-P1-3: Compare unified monotonic `status_seq` so
                    //    a cold stale reply NEVER rolls back a newer status snapshot!
                    let cwd_status_seq = state
                        .git_status_seq_by_cwd
                        .get(&req.norm_cwd)
                        .copied()
                        .unwrap_or(0);
                    let wt_status_opt = resolved_root
                        .as_deref()
                        .and_then(|r| state.latest_git_status_by_repo_root.get(r).cloned());
                    let resolved_prefix = resp_prefix_local
                        .or_else(|| state.git_repo_prefix_by_cwd.get(&req.norm_cwd).cloned())
                        .or_else(|| {
                            resolved_root
                                .as_deref()
                                .and_then(|r| derive_repo_prefix_from_root(&req.norm_cwd, r))
                        });
                    let authoritative_status: Option<GitStatusSnapshot> = match wt_status_opt {
                        Some((wt_seq, mut wt_status)) if wt_seq > cwd_status_seq => {
                            wt_status.cwd = req.raw_cwd.clone();
                            wt_status.repo_prefix = resolved_prefix.clone();
                            wt_status.repo_root = resolved_root.clone();
                            state
                                .git_status_seq_by_cwd
                                .insert(req.norm_cwd.clone(), wt_seq);
                            state.bump_git_status_revision(&req.norm_cwd);
                            state
                                .git_statuses
                                .insert(req.norm_cwd.clone(), wt_status.clone());
                            Some(wt_status)
                        }
                        _ => state.git_statuses.get(&req.norm_cwd).cloned(),
                    };

                    let mut should_redispatch = true;
                    if let Some(ref eff_status) = authoritative_status {
                        let remaining: Vec<RemainingGitStatusPath> = eff_status
                            .files
                            .iter()
                            .map(|f| RemainingGitStatusPath {
                                norm_path: normalize_git_rel_path(&f.path),
                                staged: f.staged,
                                is_dir_summary: f.path.ends_with('/'),
                            })
                            .collect();
                        let eff_prefix = eff_status
                            .repo_prefix
                            .as_deref()
                            .or(resolved_prefix.as_deref());
                        should_redispatch = match req.path.as_deref() {
                            None => remaining.iter().any(|e| e.staged == req.staged),
                            Some(req_path) => {
                                if remaining.is_empty() {
                                    false
                                } else if eff_prefix.is_some() {
                                    git_status_paths_match_request(
                                        req_path, eff_prefix, req.staged, &remaining,
                                    )
                                } else {
                                    remaining.iter().any(|e| e.staged == req.staged)
                                }
                            }
                        };
                    }

                    // 3. R19-N1: Skip recovery re-dispatch if this slot ALREADY has
                    //    a live in-flight request OR already confirmed a recovery
                    //    diff with `source_req_seq >= worktree_watermark`!
                    let already_recovered = state.has_live_git_diff_in_flight(&slot_key)
                        || state
                            .git_diffs
                            .get(&slot_key)
                            .is_some_and(|d| d.source_req_seq >= worktree_watermark);
                    if should_redispatch && !already_recovered {
                        self.diffs
                            .push((req.raw_cwd.clone(), req.path.clone(), req.staged));
                    }
                    self.notify(req.raw_cwd);
                } else {
                    // Valid, authoritative post-watermark reply!
                    let first_diff_identity = !identity_mismatch
                        && existing_cwd_root.is_none()
                        && existing_cwd_prefix.is_none()
                        && (resp_root_local.is_some() || resp_prefix_local.is_some());
                    if identity_mismatch {
                        state.bump_git_cwd_identity_epoch(&req.norm_cwd);
                        state
                            .git_diffs
                            .retain(|(stored_cwd, _, _), _| stored_cwd != &req.norm_cwd);
                        // R21-P1-1 / R22-P1-1: Immediately evict the old identity's
                        // cached status when a diff reply reveals a directory/repo
                        // switch before the new identity's `GitStatusResponse` arrives,
                        // anchor the status identity watermark at
                        // `next_git_status_req_seq`, and automatically dispatch ONE
                        // verification `GetGitStatus` for `raw_cwd` so visible Review
                        // tabs converge without waiting for a manual refresh!
                        state.git_statuses.remove(&req.norm_cwd);
                        state.git_status_identity_epoch_by_cwd.remove(&req.norm_cwd);
                        state
                            .git_pending_mutation_reverify_by_cwd
                            .remove(&req.norm_cwd);
                        let identity_status_wm = state.next_git_status_req_seq;
                        state
                            .git_cwd_identity_status_watermark
                            .insert(req.norm_cwd.clone(), identity_status_wm);
                        state
                            .git_cwd_identity_established_status_seq
                            .insert(req.norm_cwd.clone(), 0);
                        let current_identity_epoch = state
                            .git_cwd_identity_epoch
                            .get(&req.norm_cwd)
                            .copied()
                            .unwrap_or(0);
                        let has_verification_in_flight = state
                            .pending_git_status_requests
                            .values()
                            .any(|(req_norm_cwd, _, req_seq, orig_epoch)| {
                                req_norm_cwd == &req.norm_cwd
                                    && *req_seq > identity_status_wm
                                    && *orig_epoch >= current_identity_epoch
                            });
                        if !has_verification_in_flight {
                            self.statuses.push(req.raw_cwd.clone());
                        }
                        state
                            .git_cwd_identity_watermark
                            .entry(req.norm_cwd.clone())
                            .and_modify(|wm| {
                                if *wm < req.req_seq {
                                    *wm = req.req_seq;
                                }
                            })
                            .or_insert(req.req_seq);
                        state
                            .git_cwd_root_set_seq
                            .entry(req.norm_cwd.clone())
                            .and_modify(|seq| {
                                if *seq < state.next_git_diff_req_seq {
                                    *seq = state.next_git_diff_req_seq;
                                }
                            })
                            .or_insert(state.next_git_diff_req_seq);
                    } else if first_diff_identity {
                        // R22-P1-1 (cold start): First valid diff establishes physical
                        // identity `(repo_root, repo_prefix)` for a previously cold cwd.
                        // Advance `cwd_identity_epoch` and anchor the status identity
                        // watermark at `next_git_status_req_seq` so any earlier in-flight
                        // `GetGitStatus` that sampled a conflicting repo (e.g. A before
                        // symlink flip A -> B) is caught by the conflict guard instead of
                        // reverting B back to A (while a matching cold status for B is
                        // still adopted smoothly with 0 extra queries!). If no status
                        // query is in flight yet and `git_statuses` is empty, dispatch
                        // ONE verification `GetGitStatus` automatically.
                        state.bump_git_cwd_identity_epoch(&req.norm_cwd);
                        let identity_status_wm = state.next_git_status_req_seq;
                        state
                            .git_cwd_identity_status_watermark
                            .insert(req.norm_cwd.clone(), identity_status_wm);
                        state
                            .git_cwd_identity_established_status_seq
                            .insert(req.norm_cwd.clone(), 0);
                        state
                            .git_cwd_root_set_seq
                            .entry(req.norm_cwd.clone())
                            .and_modify(|seq| {
                                if *seq < state.next_git_diff_req_seq {
                                    *seq = state.next_git_diff_req_seq;
                                }
                            })
                            .or_insert(state.next_git_diff_req_seq);
                        let has_any_status_in_flight = state
                            .pending_git_status_requests
                            .values()
                            .any(|(req_norm_cwd, _, _, _)| req_norm_cwd == &req.norm_cwd);
                        if !has_any_status_in_flight
                            && !state.git_statuses.contains_key(&req.norm_cwd)
                        {
                            self.statuses.push(req.raw_cwd.clone());
                        }
                    }
                    if let Some(ref root) = resp_root_local {
                        state
                            .git_repo_root_by_cwd
                            .insert(req.norm_cwd.clone(), root.clone());
                        state
                            .git_cwd_root_set_seq
                            .entry(req.norm_cwd.clone())
                            .and_modify(|seq| {
                                if *seq < req.req_seq {
                                    *seq = req.req_seq;
                                }
                            })
                            .or_insert(req.req_seq);
                    }
                    if let Some(ref p) = resp_prefix_local {
                        state
                            .git_repo_prefix_by_cwd
                            .insert(req.norm_cwd.clone(), p.clone());
                        state
                            .git_cwd_root_set_seq
                            .entry(req.norm_cwd.clone())
                            .and_modify(|seq| {
                                if *seq < req.req_seq {
                                    *seq = req.req_seq;
                                }
                            })
                            .or_insert(req.req_seq);
                    }
                    state.git_diff_revision_counter =
                        state.git_diff_revision_counter.saturating_add(1);
                    let diff_revision = state.git_diff_revision_counter;
                    state.git_diffs.insert(
                        slot_key,
                        StoredGitDiff {
                            raw_cwd: req.raw_cwd.clone(),
                            unified_diff,
                            diff_revision,
                            source_req_seq: req.req_seq,
                        },
                    );
                    self.notify(req.raw_cwd);
                }
            }
        }
    }
}
