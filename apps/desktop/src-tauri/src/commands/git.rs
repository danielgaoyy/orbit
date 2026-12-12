//! Git review, staging, commits, stash, rebase, conflict resolution, and PR patrol commands.

use orbit_client_core::app_core::GitReviewView;
use orbit_client_core::contract::GitReposInspectionView;
use orbit_protocol::{
    GitBranchListResult, GitCheckoutBranchResult, GitCommitResult, GitConflictListResult,
    GitConflictResolution, GitCreatePrResult, GitGeneratedCommitMessage, GitMutationOutcome,
    GitPrStatus, GitPushResult, GitRebaseActionResult, GitRebaseStatus, GitResolveConflictResult,
    GitStashListResult, GitStashMutationResult, PrPatrolReport,
};

use crate::commands::{core_async, core_blocking, core_passthrough};

core_blocking! {
    get_git_review(host_id: String, cwd: String, path: Option<String>) -> GitReviewView
        => |c| c.git_review(&host_id, &cwd, path.as_deref());
}

core_passthrough! {
    fetch_git_status(host_id: String, cwd: String) => |c| c.fetch_git_status(&host_id, &cwd);
    fetch_git_diff(host_id: String, cwd: String, path: Option<String>, staged: bool)
        => |c| c.fetch_git_diff(&host_id, &cwd, path.as_deref(), staged);
}

core_async! {
    inspect_git_repos(host_id: String, path: String, extra_dirs: Option<Vec<String>>) -> GitReposInspectionView
        => |c| c.inspect_git_repos_on_host(&host_id, &path, extra_dirs.unwrap_or_default());
    git_stage_files(host_id: String, cwd: String, paths: Vec<String>, all: Option<bool>) -> GitMutationOutcome
        => |c| c.git_stage_files_on_host(&host_id, &cwd, paths, all.unwrap_or(false));
    git_unstage_files(host_id: String, cwd: String, paths: Vec<String>, all: Option<bool>) -> GitMutationOutcome
        => |c| c.git_unstage_files_on_host(&host_id, &cwd, paths, all.unwrap_or(false));
    git_apply_hunk(host_id: String, cwd: String, patch: String, reverse: Option<bool>, cached: Option<bool>) -> GitMutationOutcome
        => |c| c.git_apply_hunk_on_host(&host_id, &cwd, patch, reverse.unwrap_or(false), cached.unwrap_or(false));
    git_discard_files(host_id: String, cwd: String, paths: Vec<String>, include_untracked: Option<bool>) -> GitMutationOutcome
        => |c| c.git_discard_files_on_host(&host_id, &cwd, paths, include_untracked.unwrap_or(false));
    git_commit(host_id: String, cwd: String, message: String, amend: Option<bool>) -> GitCommitResult
        => |c| c.git_commit_on_host(&host_id, &cwd, message, amend.unwrap_or(false));
    git_push(host_id: String, cwd: String, remote: Option<String>, branch: Option<String>, set_upstream: Option<bool>) -> GitPushResult
        => |c| c.git_push_on_host(&host_id, &cwd, remote, branch, set_upstream.unwrap_or(false));
    git_create_pr(host_id: String, cwd: String, title: String, body: Option<String>, base: Option<String>, draft: Option<bool>) -> GitCreatePrResult
        => |c| c.git_create_pr_on_host(&host_id, &cwd, title, body.unwrap_or_default(), base, draft.unwrap_or(false));
    git_stash_list(host_id: String, cwd: String) -> GitStashListResult
        => |c| c.git_stash_list_on_host(&host_id, &cwd);
    git_stash_push(host_id: String, cwd: String, message: Option<String>, include_untracked: Option<bool>) -> GitStashMutationResult
        => |c| c.git_stash_push_on_host(&host_id, &cwd, message, include_untracked.unwrap_or(false));
    git_stash_apply(host_id: String, cwd: String, stash_ref: String, expected_oid: Option<String>) -> GitStashMutationResult
        => |c| c.git_stash_apply_on_host(&host_id, &cwd, stash_ref, expected_oid);
    git_stash_pop(host_id: String, cwd: String, stash_ref: String, expected_oid: Option<String>) -> GitStashMutationResult
        => |c| c.git_stash_pop_on_host(&host_id, &cwd, stash_ref, expected_oid);
    git_stash_drop(host_id: String, cwd: String, stash_ref: String, expected_oid: Option<String>) -> GitStashMutationResult
        => |c| c.git_stash_drop_on_host(&host_id, &cwd, stash_ref, expected_oid);
    git_rebase_status(host_id: String, cwd: String) -> GitRebaseStatus
        => |c| c.git_rebase_status_on_host(&host_id, &cwd);
    git_rebase_start(host_id: String, cwd: String, onto_ref: String) -> GitRebaseActionResult
        => |c| c.git_rebase_start_on_host(&host_id, &cwd, onto_ref);
    git_rebase_continue(host_id: String, cwd: String) -> GitRebaseActionResult
        => |c| c.git_rebase_continue_on_host(&host_id, &cwd);
    git_rebase_abort(host_id: String, cwd: String) -> GitRebaseActionResult
        => |c| c.git_rebase_abort_on_host(&host_id, &cwd);
    git_rebase_skip(host_id: String, cwd: String, expected_step: Option<u32>) -> GitRebaseActionResult
        => |c| c.git_rebase_skip_on_host(&host_id, &cwd, expected_step);
    git_list_conflicts(host_id: String, cwd: String) -> GitConflictListResult
        => |c| c.git_list_conflicts_on_host(&host_id, &cwd);
    git_resolve_conflict(
        host_id: String,
        cwd: String,
        path: String,
        block_index: Option<u32>,
        resolution: GitConflictResolution,
        auto_stage: Option<bool>,
        expected_sha256: Option<String>
    ) -> GitResolveConflictResult => |c| c.git_resolve_conflict_on_host(
        &host_id,
        &cwd,
        path,
        block_index,
        resolution,
        auto_stage.unwrap_or(true),
        expected_sha256,
    );
    git_pr_status(host_id: String, cwd: String) -> GitPrStatus
        => |c| c.git_pr_status_on_host(&host_id, &cwd);
    git_generate_commit_message(host_id: String, cwd: String) -> GitGeneratedCommitMessage
        => |c| c.git_generate_commit_message_on_host(&host_id, &cwd);
    git_list_branches(host_id: String, cwd: String) -> GitBranchListResult
        => |c| c.git_list_branches_on_host(&host_id, &cwd);
    git_checkout_branch(
        host_id: String,
        cwd: String,
        branch: String,
        create: Option<bool>,
        start_point: Option<String>,
    ) -> GitCheckoutBranchResult
        => |c| c.git_checkout_branch_on_host(
            &host_id,
            &cwd,
            &branch,
            create.unwrap_or(false),
            start_point.as_deref(),
        );
    run_pr_patrol(
        host_id: String,
        cwd: String,
        base_ref: Option<String>,
        head_ref: Option<String>,
        pr_number: Option<u64>,
        post_github_comments: bool
    ) -> PrPatrolReport => |c| c.run_pr_patrol(&host_id, cwd, base_ref, head_ref, pr_number, post_github_comments);
}
