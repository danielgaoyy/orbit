//! Reconcile Git write acknowledgements with the client's cached worktree state.

use super::responses::GitInboundEffects;
use super::*;

impl GitInboundEffects {
    pub(in crate::app_core) fn apply_mutation(
        &mut self,
        state: &mut HostMemoryState,
        request_id: Uuid,
        cwd: String,
        result: GitMutationOutcome,
        status: Option<GitStatusSnapshot>,
    ) {
        let git_cwd_key = state.canonical_git_cwd(&cwd);
        let mut pending_mut = state.pending_git_mutations.remove(&request_id);
        let origin_repo_root = pending_mut
            .as_ref()
            .and_then(|m| m.origin_repo_root.clone());
        let origin_identity_epoch = pending_mut.as_ref().map(|m| m.origin_identity_epoch);
        let mutation_dispatch_seq = pending_mut.as_ref().map(|m| m.dispatch_seq);
        let accepted_during_flight_cwds: HashMap<String, String> = pending_mut
            .as_mut()
            .map(|m| std::mem::take(&mut m.accepted_overlapping_status_cwds))
            .unwrap_or_default();
        // R21-P1-2: Allocate a fresh completion sequence strictly GREATER than every
        // previously dispatched `GetGitStatus` `dispatch_seq` so the post-write
        // snapshot supersedes any overlapping read that may have sampled pre-write
        // state (whether that read arrives before OR after this mutation result!).
        state.next_git_status_req_seq = state.next_git_status_req_seq.saturating_add(1);
        let mutation_status_seq = state.next_git_status_req_seq;

        let repo_prefix: Option<String> = status
            .as_ref()
            .and_then(|snap| snap.repo_prefix.as_deref().map(normalize_git_rel_path));
        let current_cwd_root = state.git_repo_root_by_cwd.get(&git_cwd_key).cloned();
        let current_cwd_prefix = state.git_repo_prefix_by_cwd.get(&git_cwd_key).cloned();
        let current_cwd_epoch = state
            .git_cwd_identity_epoch
            .get(&git_cwd_key)
            .copied()
            .unwrap_or(0);

        // R20-P1-4: Identify the mutation's ACTUAL physical worktree root (from the
        // mutation's own `status.repo_root`, falling back to `origin_repo_root`, then
        // legacy `derive_git_repo_root` only if untracked). Check whether `git_cwd_key`
        // has since been rebound to a DIFFERENT physical worktree (e.g. symlink A -> B).
        let status_reported_root = status.as_ref().and_then(|snap| {
            if snap.is_git_repo {
                snap.repo_root.clone()
            } else {
                None
            }
        });
        let mutation_repo_root: Option<String> = status_reported_root
            .or_else(|| origin_repo_root.clone())
            .or_else(|| {
                status.as_ref().and_then(|snap| {
                    if snap.is_git_repo {
                        derive_git_repo_root(&git_cwd_key, snap.repo_prefix.as_deref())
                    } else {
                        None
                    }
                })
            })
            .or_else(|| current_cwd_root.clone());

        let root_diverged = match (&current_cwd_root, &mutation_repo_root) {
            (Some(cur), Some(mut_root)) => cur != mut_root,
            (None, Some(_)) => origin_identity_epoch.is_some_and(|orig| current_cwd_epoch != orig),
            _ => false,
        };
        let origin_root_diverged = match (&current_cwd_root, &origin_repo_root) {
            (Some(cur), Some(orig)) => cur != orig,
            _ => false,
        };
        let rebound_to_other_worktree = root_diverged || origin_root_diverged;

        // Same-worktree subdir rebind (e.g. `one/` -> `two/` inside same `repo_root`):
        // do NOT overwrite `git_repo_prefix_by_cwd[git_cwd_key]` back to `one/`.
        let same_worktree_prefix_rebound = !rebound_to_other_worktree
            && origin_identity_epoch.is_some_and(|orig| current_cwd_epoch != orig)
            && current_cwd_prefix.is_some()
            && repo_prefix.is_some()
            && current_cwd_prefix != repo_prefix;

        if !rebound_to_other_worktree {
            if let Some(ref root) = mutation_repo_root {
                state
                    .git_repo_root_by_cwd
                    .insert(git_cwd_key.clone(), root.clone());
            }
            if !same_worktree_prefix_rebound && let Some(ref p) = repo_prefix {
                state
                    .git_repo_prefix_by_cwd
                    .insert(git_cwd_key.clone(), p.clone());
            }
        }

        // Helper matching ONLY cwds that belong to the mutation's physical worktree.
        // When `rebound_to_other_worktree` is true, `git_cwd_key` (now pointing to B)
        // is strictly EXCLUDED; only remaining cwds mapped to A are invalidated!
        let cwd_in_mutated_worktree =
            |candidate_cwd: &str, repo_root_map: &HashMap<String, String>| -> bool {
                if rebound_to_other_worktree {
                    candidate_cwd != git_cwd_key
                        && mutation_repo_root.as_deref().is_some_and(|mr| {
                            repo_root_map.get(candidate_cwd).map(String::as_str) == Some(mr)
                        })
                } else {
                    cwds_share_git_worktree(
                        &git_cwd_key,
                        candidate_cwd,
                        repo_root_map,
                        mutation_repo_root.as_deref(),
                    )
                }
            };

        // Detect overlapping status reads BEFORE mutating `git_diffs`, `git_statuses`,
        // or `latest_git_status_by_repo_root` (R21-P1-2 / R22-P1-2):
        //   (a) in-flight `pending_git_status_requests` (`req_seq < mutation_status_seq`),
        //       kept intact so late pre-write replies are rejected on arrival;
        //   (b) already-returned reads accepted while this mutation was in flight OR
        //       with accepted seq `> mutation_dispatch_seq`.
        // Whenever an overlapping read has ALREADY been accepted (`has_accepted_overlapping_read`),
        // we CANNOT prove whether `mutation.status` or the already-accepted snapshot
        // sampled later on the daemon—so settle the write as "re-verification pending",
        // PRESERVE last-confirmed `git_statuses`, `git_diffs`, and `diff_revision`
        // continuously across the re-verify wait window, raise `git_status_seq_by_cwd`
        // to `mutation_status_seq` (rejecting any late pre-write in-flight reads), and
        // coalesce strictly ONE post-completion `GetGitStatus` per affected cwd!
        let prev_worktree_accepted_status_seq = mutation_repo_root
            .as_deref()
            .and_then(|root| {
                state
                    .latest_git_status_by_repo_root
                    .get(root)
                    .map(|(seq, _)| *seq)
            })
            .unwrap_or(0);
        let mut overlapping_status_cwds: HashMap<String, String> = HashMap::new();
        for (req_norm_cwd, req_raw_cwd, req_seq, _) in state.pending_git_status_requests.values() {
            if *req_seq < mutation_status_seq
                && cwd_in_mutated_worktree(req_norm_cwd, &state.git_repo_root_by_cwd)
            {
                overlapping_status_cwds
                    .entry(req_norm_cwd.clone())
                    .or_insert_with(|| req_raw_cwd.clone());
            }
        }
        let mut has_accepted_overlapping_read = mutation_dispatch_seq
            .is_some_and(|disp_seq| prev_worktree_accepted_status_seq > disp_seq);
        for (acc_norm_cwd, acc_raw_cwd) in accepted_during_flight_cwds {
            if cwd_in_mutated_worktree(&acc_norm_cwd, &state.git_repo_root_by_cwd) {
                has_accepted_overlapping_read = true;
                overlapping_status_cwds
                    .entry(acc_norm_cwd)
                    .or_insert(acc_raw_cwd);
            }
        }
        if let Some(disp_seq) = mutation_dispatch_seq {
            if !rebound_to_other_worktree
                && state
                    .git_status_seq_by_cwd
                    .get(&git_cwd_key)
                    .copied()
                    .unwrap_or(0)
                    > disp_seq
            {
                has_accepted_overlapping_read = true;
                overlapping_status_cwds
                    .entry(git_cwd_key.clone())
                    .or_insert_with(|| cwd.clone());
            }
            for (cand_norm_cwd, cand_seq) in &state.git_status_seq_by_cwd {
                if *cand_seq > disp_seq
                    && cwd_in_mutated_worktree(cand_norm_cwd, &state.git_repo_root_by_cwd)
                {
                    has_accepted_overlapping_read = true;
                    if cand_norm_cwd == &git_cwd_key {
                        if !rebound_to_other_worktree {
                            overlapping_status_cwds
                                .entry(git_cwd_key.clone())
                                .or_insert_with(|| cwd.clone());
                        }
                    } else if let Some(raw) = state
                        .git_statuses
                        .get(cand_norm_cwd)
                        .map(|s| s.cwd.clone())
                        .or_else(|| {
                            state.git_diffs.iter().find_map(|((c, _, _), d)| {
                                (c == cand_norm_cwd).then(|| d.raw_cwd.clone())
                            })
                        })
                    {
                        overlapping_status_cwds
                            .entry(cand_norm_cwd.clone())
                            .or_insert(raw);
                    }
                }
            }
        }
        if (!overlapping_status_cwds.is_empty() || has_accepted_overlapping_read)
            && !rebound_to_other_worktree
        {
            overlapping_status_cwds
                .entry(git_cwd_key.clone())
                .or_insert_with(|| cwd.clone());
        }

        if has_accepted_overlapping_read {
            // Collect all cwds in the mutated worktree that hold cached state so every
            // affected view enters re-verification together without losing its last
            // confirmed status, diff body, or `diff_revision`.
            for (existing_norm_cwd, existing_snap) in &state.git_statuses {
                if existing_norm_cwd != &git_cwd_key
                    && cwd_in_mutated_worktree(existing_norm_cwd, &state.git_repo_root_by_cwd)
                {
                    overlapping_status_cwds
                        .entry(existing_norm_cwd.clone())
                        .or_insert_with(|| existing_snap.cwd.clone());
                }
            }
            for ((stored_cwd, _, _), stored_diff) in &state.git_diffs {
                if stored_cwd != &git_cwd_key
                    && cwd_in_mutated_worktree(stored_cwd, &state.git_repo_root_by_cwd)
                {
                    overlapping_status_cwds
                        .entry(stored_cwd.clone())
                        .or_insert_with(|| stored_diff.raw_cwd.clone());
                }
            }
            for req in state.pending_git_diff_requests.values() {
                if req.norm_cwd != git_cwd_key
                    && cwd_in_mutated_worktree(&req.norm_cwd, &state.git_repo_root_by_cwd)
                {
                    overlapping_status_cwds
                        .entry(req.norm_cwd.clone())
                        .or_insert_with(|| req.raw_cwd.clone());
                }
            }
            if let Some(ref root) = mutation_repo_root
                && let Some((prev_seq, _)) = state.latest_git_status_by_repo_root.get_mut(root)
                && *prev_seq < mutation_status_seq
            {
                *prev_seq = mutation_status_seq;
            }
            let mut reverify_sorted: Vec<(String, String)> =
                overlapping_status_cwds.into_iter().collect();
            reverify_sorted.sort_by(|a, b| a.0.cmp(&b.0));
            for (rev_norm_cwd, rev_raw_cwd) in reverify_sorted {
                state
                    .git_status_seq_by_cwd
                    .entry(rev_norm_cwd.clone())
                    .and_modify(|s| {
                        if *s < mutation_status_seq {
                            *s = mutation_status_seq;
                        }
                    })
                    .or_insert(mutation_status_seq);
                state
                    .git_pending_mutation_reverify_by_cwd
                    .insert(rev_norm_cwd, mutation_status_seq);
                self.statuses.push(rev_raw_cwd.clone());
                self.notify(rev_raw_cwd);
            }
            if let Some(pending) = pending_mut {
                let _ = pending.tx.send(Ok(GitMutationAck {
                    outcome: result,
                    status_refreshed: true,
                    origin_cwd_rebound: rebound_to_other_worktree,
                    reverify_pending: true,
                }));
            }
        } else {
            let mut affected_sibling_raw_cwds: HashMap<String, String> = HashMap::new();

            // 1. Synchronously invalidate ALL pre-mutation in-flight diff requests across
            //    the mutation's physical Git worktree and raise watermarks.
            let mut invalidated_reqs: Vec<PendingGitDiffRequest> = Vec::new();
            state.pending_git_diff_requests.retain(|_, req| {
                if cwd_in_mutated_worktree(&req.norm_cwd, &state.git_repo_root_by_cwd) {
                    if req.norm_cwd != git_cwd_key {
                        affected_sibling_raw_cwds
                            .entry(req.norm_cwd.clone())
                            .or_insert_with(|| req.raw_cwd.clone());
                    }
                    invalidated_reqs.push(req.clone());
                    false
                } else {
                    true
                }
            });
            state.next_git_diff_req_seq = state.next_git_diff_req_seq.saturating_add(1);
            let mutation_watermark = state.next_git_diff_req_seq;
            if !rebound_to_other_worktree {
                if current_cwd_root
                    .as_deref()
                    .is_some_and(|old| mutation_repo_root.as_deref().is_some_and(|new| old != new))
                {
                    state
                        .git_cwd_identity_watermark
                        .insert(git_cwd_key.clone(), mutation_watermark);
                }
                if mutation_repo_root.is_some() {
                    state
                        .git_cwd_root_set_seq
                        .insert(git_cwd_key.clone(), mutation_watermark);
                }
            }
            if let Some(ref root) = mutation_repo_root {
                state
                    .latest_mutation_watermark_by_repo_root
                    .entry(root.clone())
                    .and_modify(|wm| {
                        if *wm < mutation_watermark {
                            *wm = mutation_watermark;
                        }
                    })
                    .or_insert(mutation_watermark);
                if let Some(status_snap) = status.as_ref() {
                    let should_update_wt = state
                        .latest_git_status_by_repo_root
                        .get(root)
                        .is_none_or(|(prev_seq, _)| mutation_status_seq >= *prev_seq);
                    if should_update_wt {
                        state
                            .latest_git_status_by_repo_root
                            .insert(root.clone(), (mutation_status_seq, status_snap.clone()));
                    }
                }
            }
            for ((stored_cwd, _, _), latest_seq) in
                state.latest_dispatched_git_diff_req_seq.iter_mut()
            {
                if cwd_in_mutated_worktree(stored_cwd, &state.git_repo_root_by_cwd)
                    && *latest_seq < mutation_watermark
                {
                    *latest_seq = mutation_watermark;
                }
            }

            // 2. Unconditionally evict ALL cached `git_diffs` belonging to the mutation's
            //    physical Git worktree (never touching a rebound `git_cwd_key` pointing to B).
            let mut any_diff_evicted = false;
            state.git_diffs.retain(|(stored_cwd, _, _), stored_diff| {
                if cwd_in_mutated_worktree(stored_cwd, &state.git_repo_root_by_cwd) {
                    any_diff_evicted = true;
                    if stored_cwd != &git_cwd_key {
                        affected_sibling_raw_cwds
                            .entry(stored_cwd.clone())
                            .or_insert_with(|| stored_diff.raw_cwd.clone());
                    }
                    false
                } else {
                    true
                }
            });

            // 3. Re-dispatch invalidated in-flight requests across BOTH `Some(path)` AND
            //    `None` (whole-repo) scopes using each cwd's latest effective status.
            let remaining_paths_opt = status.as_ref().map(remaining_status_paths);

            let mut seen_redispatch: HashSet<(String, Option<String>, bool)> = HashSet::new();
            for req in invalidated_reqs {
                let req_cwd_has_newer_status = state
                    .git_status_seq_by_cwd
                    .get(&req.norm_cwd)
                    .copied()
                    .unwrap_or(0)
                    > mutation_status_seq;
                let req_entries_owned = if req_cwd_has_newer_status {
                    state
                        .git_statuses
                        .get(&req.norm_cwd)
                        .map(remaining_status_paths)
                } else {
                    None
                };
                let effective_entries = req_entries_owned.as_ref().or(remaining_paths_opt.as_ref());

                let still_present = match effective_entries {
                    Some(entries) => {
                        if entries.is_empty() {
                            false
                        } else {
                            match req.path.as_deref() {
                                None => entries.iter().any(|e| e.staged == req.staged),
                                Some(req_path) => {
                                    let req_prefix_opt: Option<String> = if req.norm_cwd
                                        == git_cwd_key
                                        && !same_worktree_prefix_rebound
                                    {
                                        repo_prefix.clone().or_else(|| {
                                            state.git_repo_prefix_by_cwd.get(&req.norm_cwd).cloned()
                                        })
                                    } else {
                                        state
                                            .git_repo_prefix_by_cwd
                                            .get(&req.norm_cwd)
                                            .cloned()
                                            .or_else(|| {
                                                mutation_repo_root.as_deref().and_then(|root| {
                                                    derive_repo_prefix_from_root(
                                                        &req.norm_cwd,
                                                        root,
                                                    )
                                                })
                                            })
                                    };
                                    match req_prefix_opt {
                                        Some(ref p) => git_status_paths_match_request(
                                            req_path,
                                            Some(p.as_str()),
                                            req.staged,
                                            entries,
                                        ),
                                        None => entries.iter().any(|e| e.staged == req.staged),
                                    }
                                }
                            }
                        }
                    }
                    None => true,
                };
                if still_present
                    && seen_redispatch.insert((req.norm_cwd.clone(), req.path.clone(), req.staged))
                {
                    self.diffs.push((req.raw_cwd, req.path, req.staged));
                }
            }

            // 4. Refresh `git_statuses` for `git_cwd_key` (ONLY if NOT rebound away!)
            //    AND every sibling `cwd` still in the mutation's physical worktree,
            //    honoring completion sequence `mutation_status_seq` and coalescing ONE
            //    fresh post-completion `GetGitStatus` for any still-in-flight
            //    overlapping reads (keeping old UUIDs intact so late pre-write replies
            //    are rejected on arrival).
            let status_refreshed = if let Some(mut status_snap) = status {
                for (existing_norm_cwd, existing_snap) in &state.git_statuses {
                    if existing_norm_cwd != &git_cwd_key
                        && cwd_in_mutated_worktree(existing_norm_cwd, &state.git_repo_root_by_cwd)
                    {
                        affected_sibling_raw_cwds
                            .entry(existing_norm_cwd.clone())
                            .or_insert_with(|| existing_snap.cwd.clone());
                    }
                }
                let mut siblings_sorted: Vec<(String, String)> =
                    affected_sibling_raw_cwds.into_iter().collect();
                siblings_sorted.sort_by(|a, b| a.0.cmp(&b.0));

                for (sib_norm_cwd, sib_raw_cwd) in siblings_sorted {
                    let prev_sib_seq = state
                        .git_status_seq_by_cwd
                        .get(&sib_norm_cwd)
                        .copied()
                        .unwrap_or(0);
                    if mutation_status_seq >= prev_sib_seq {
                        state
                            .git_pending_mutation_reverify_by_cwd
                            .remove(&sib_norm_cwd);
                        let mut sib_snap = status_snap.clone();
                        sib_snap.cwd = sib_raw_cwd.clone();
                        sib_snap.repo_prefix = state
                            .git_repo_prefix_by_cwd
                            .get(&sib_norm_cwd)
                            .cloned()
                            .or_else(|| {
                                mutation_repo_root.as_deref().and_then(|root| {
                                    derive_repo_prefix_from_root(&sib_norm_cwd, root)
                                })
                            });
                        sib_snap.repo_root = mutation_repo_root.clone();
                        if let Some(ref root) = mutation_repo_root {
                            state
                                .git_repo_root_by_cwd
                                .entry(sib_norm_cwd.clone())
                                .or_insert_with(|| root.clone());
                        }
                        state
                            .git_status_seq_by_cwd
                            .insert(sib_norm_cwd.clone(), mutation_status_seq);
                        state.bump_git_status_revision(&sib_norm_cwd);
                        state.git_statuses.insert(sib_norm_cwd, sib_snap);
                    }
                    self.notify(sib_raw_cwd);
                }

                let mut cwd_status_adopted = false;
                if !rebound_to_other_worktree {
                    let prev_cwd_seq = state
                        .git_status_seq_by_cwd
                        .get(&git_cwd_key)
                        .copied()
                        .unwrap_or(0);
                    if mutation_status_seq >= prev_cwd_seq {
                        state
                            .git_pending_mutation_reverify_by_cwd
                            .remove(&git_cwd_key);
                        if same_worktree_prefix_rebound {
                            status_snap.repo_prefix = current_cwd_prefix.clone();
                        }
                        let norm_cwd = crate::sidebar::normalize_project_path(&cwd);
                        state.git_repos_by_cwd.insert(
                            norm_cwd.clone(),
                            GitReposInspectionView {
                                path: norm_cwd,
                                is_git_repo: status_snap.is_git_repo,
                                git_branch: status_snap.branch.clone(),
                                nested_git_repos: status_snap.nested_git_repos.clone(),
                            },
                        );
                        state
                            .git_status_seq_by_cwd
                            .insert(git_cwd_key.clone(), mutation_status_seq);
                        state.bump_git_status_revision(&git_cwd_key);
                        state.git_statuses.insert(git_cwd_key.clone(), status_snap);
                        cwd_status_adopted = true;
                    }
                    self.notify(cwd);
                }
                let mut overlap_sorted: Vec<(String, String)> =
                    overlapping_status_cwds.into_iter().collect();
                overlap_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                for (_, overlap_raw_cwd) in overlap_sorted {
                    self.statuses.push(overlap_raw_cwd);
                }
                if rebound_to_other_worktree {
                    true
                } else {
                    cwd_status_adopted
                }
            } else {
                // Even when a legacy mutation returns `status: None`, advance status seq
                // watermark so pre-write overlapping `GetGitStatus` replies are rejected.
                if !rebound_to_other_worktree {
                    state
                        .git_status_seq_by_cwd
                        .entry(git_cwd_key.clone())
                        .and_modify(|s| {
                            if *s < mutation_status_seq {
                                *s = mutation_status_seq;
                            }
                        })
                        .or_insert(mutation_status_seq);
                    if any_diff_evicted {
                        self.notify(cwd);
                    }
                }
                let mut siblings_sorted: Vec<(String, String)> =
                    affected_sibling_raw_cwds.into_iter().collect();
                siblings_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                for (sib_norm_cwd, sib_raw_cwd) in siblings_sorted {
                    state
                        .git_status_seq_by_cwd
                        .entry(sib_norm_cwd)
                        .and_modify(|s| {
                            if *s < mutation_status_seq {
                                *s = mutation_status_seq;
                            }
                        })
                        .or_insert(mutation_status_seq);
                    self.notify(sib_raw_cwd);
                }
                let mut overlap_sorted: Vec<(String, String)> =
                    overlapping_status_cwds.into_iter().collect();
                overlap_sorted.sort_by(|a, b| a.0.cmp(&b.0));
                for (overlap_norm_cwd, overlap_raw_cwd) in overlap_sorted {
                    if overlap_norm_cwd != git_cwd_key {
                        self.statuses.push(overlap_raw_cwd);
                    }
                }
                false
            };
            if let Some(pending) = pending_mut {
                let _ = pending.tx.send(Ok(GitMutationAck {
                    outcome: result,
                    status_refreshed,
                    origin_cwd_rebound: rebound_to_other_worktree,
                    reverify_pending: false,
                }));
            }
        }
    }

    pub(in crate::app_core) fn apply_checkout(
        &mut self,
        state: &mut HostMemoryState,
        request_id: Uuid,
        cwd: String,
        result: GitCheckoutBranchResult,
        status: Option<GitStatusSnapshot>,
    ) {
        let branch_name = result.branch.clone();
        let branch_opt = (!branch_name.is_empty()).then_some(branch_name);
        let git_cwd_key = state.canonical_git_cwd(&cwd);
        let norm_cwd = crate::sidebar::normalize_project_path(&cwd);

        let effective_branch = if let Some(status_snap) = status {
            let resolved_branch = status_snap.branch.clone().or(branch_opt);
            state.next_git_status_req_seq = state.next_git_status_req_seq.saturating_add(1);
            let status_seq = state.next_git_status_req_seq;
            state
                .git_status_seq_by_cwd
                .insert(git_cwd_key.clone(), status_seq);
            state.bump_git_status_revision(&git_cwd_key);
            state
                .git_diffs
                .retain(|(stored_cwd, _, _), _| stored_cwd != &git_cwd_key);
            state.git_repos_by_cwd.insert(
                norm_cwd.clone(),
                GitReposInspectionView {
                    path: norm_cwd.clone(),
                    is_git_repo: status_snap.is_git_repo,
                    git_branch: status_snap.branch.clone(),
                    nested_git_repos: status_snap.nested_git_repos.clone(),
                },
            );
            state.git_statuses.insert(git_cwd_key.clone(), status_snap);
            resolved_branch
        } else {
            state.bump_git_status_revision(&git_cwd_key);
            state
                .git_diffs
                .retain(|(stored_cwd, _, _), _| stored_cwd != &git_cwd_key);
            if let Some(entry) = state.git_repos_by_cwd.get_mut(&norm_cwd) {
                entry.git_branch = branch_opt.clone();
            }
            if let Some(existing_status) = state.git_statuses.get_mut(&git_cwd_key)
                && branch_opt.is_some()
            {
                existing_status.branch = branch_opt.clone();
            }
            branch_opt
        };

        for ws in &mut state.workspaces {
            if crate::sidebar::normalize_project_path(&ws.cwd) == norm_cwd
                && ws.archived_at.is_none()
            {
                ws.git_branch = effective_branch.clone();
            }
        }
        for dp in &mut state.discovered_projects {
            if crate::sidebar::normalize_project_path(&dp.path) == norm_cwd {
                dp.git_branch = effective_branch.clone();
            }
        }

        self.notify(cwd);
        state.pending_rpcs.resolve_with(request_id, || result);
    }
}
