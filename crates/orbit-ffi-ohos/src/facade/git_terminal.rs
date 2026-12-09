use super::{OhosCoreFacade, from_json, from_json_ctx, opt_trimmed, require_non_empty, to_json};
use crate::dto::{OhosGitDiscardFilesPayload, OhosGitPushPayload};
use orbit_client_core::contract::{MAX_GIT_DISCARD_PATHS, validate_git_discard_path};

pub(crate) fn validate_ohos_git_discard_path(raw_path: &str) -> Result<(), String> {
    validate_git_discard_path(raw_path)
}

impl OhosCoreFacade {
    pub fn git_review_json(
        &self,
        host_id: &str,
        cwd: &str,
        path: Option<&str>,
        staged: Option<bool>,
    ) -> Result<String, String> {
        let view = match staged {
            Some(mode) => self.inner.git_review_for_mode(host_id, cwd, path, mode),
            None => self.inner.git_review(host_id, cwd, path),
        };
        to_json(&view)
    }

    ohos_sync_json! {
        pub fn terminal_screen_json(&self, host_id: &str) => self.inner.terminal_screen(host_id);
        pub fn terminal_screen_slot_json(&self, host_id: &str, slot: u8) =>
            self.inner.terminal_screen_slot(host_id, slot);
        pub fn terminal_screen_delta_slot_json(&self, host_id: &str, slot: u8, since_revision: u64) =>
            self.inner.terminal_screen_delta_slot(host_id, slot.max(1), since_revision);
        pub fn get_tool_call_diff_json(&self, host_id: String, agent_id: String, seq: u64) =>
            self.inner.get_tool_call_diff(&host_id, &agent_id, seq);
        pub fn git_repos_inspection_json(&self, host_id: String, path: String) =>
            self.inner.git_repos_inspection(&host_id, &path);
    }

    ohos_forward! {
        pub fn fetch_git_status(&self, host_id: &str, cwd: &str) => self.inner.fetch_git_status(host_id, cwd);
        pub fn fetch_git_diff(&self, host_id: &str, cwd: &str, path: Option<&str>, staged: bool) =>
            self.inner.fetch_git_diff(host_id, cwd, path, staged);
        pub fn start_terminal(&self, host_id: &str, cwd: &str, cols: u16, rows: u16) =>
            self.inner.start_terminal(host_id, cwd, cols, rows);
        pub fn start_terminal_slot(&self, host_id: &str, cwd: &str, cols: u16, rows: u16, slot: u8) =>
            self.inner.start_terminal_slot(host_id, cwd, cols, rows, slot.clamp(1, 250));
        pub fn attach_terminal(&self, host_id: &str, terminal_id: &str, slot: u8) =>
            self.inner.attach_terminal(host_id, terminal_id, slot);
        pub fn kill_terminal(&self, host_id: &str, terminal_id: &str) => self.inner.kill_terminal(host_id, terminal_id);
        pub fn send_terminal_keys(&self, host_id: &str, keys: &str) =>
            self.inner.send_terminal_input(host_id, keys.as_bytes().to_vec());
        pub fn send_terminal_keys_slot(&self, host_id: &str, slot: u8, keys: &str) =>
            self.inner.send_terminal_input_slot(host_id, slot, keys.as_bytes().to_vec());
        pub fn send_terminal_bytes(&self, host_id: String, slot: u8, bytes: Vec<u8>) =>
            self.inner.send_terminal_input_slot(&host_id, slot, bytes);
        pub fn resize_terminal(&self, host_id: &str, cols: u16, rows: u16) =>
            self.inner.resize_terminal(host_id, cols, rows);
        pub fn resize_terminal_slot(&self, host_id: &str, slot: u8, cols: u16, rows: u16) =>
            self.inner.resize_terminal_slot(host_id, slot, cols, rows);
        pub fn request_git_repos_inspection(&self, host_id: String, path: String, extra_dirs: Vec<String>) =>
            self.inner.request_git_repos_inspection(&host_id, &path, extra_dirs);
    }

    ohos_rpc_json! {
        pub fn git_commit_json(&self, host_id: String, cwd: String, message: String, amend: bool) =>
            self.inner.git_commit_on_host(&host_id, &cwd, message, amend);
        pub fn git_generate_commit_message_json(&self, host_id: String, cwd: String) =>
            self.inner.git_generate_commit_message_on_host(&host_id, &cwd);
        pub fn git_stash_list_json(&self, host_id: String, cwd: String) =>
            self.inner.git_stash_list_on_host(&host_id, &cwd);
        pub fn git_stash_apply_json(&self, host_id: String, cwd: String, stash_ref: String, expected_oid: Option<String>) =>
            self.inner.git_stash_apply_on_host(&host_id, &cwd, stash_ref, expected_oid);
        pub fn git_stash_drop_json(&self, host_id: String, cwd: String, stash_ref: String, expected_oid: Option<String>) =>
            self.inner.git_stash_drop_on_host(&host_id, &cwd, stash_ref, expected_oid);
        pub fn git_stash_pop_json(&self, host_id: String, cwd: String, stash_ref: String, expected_oid: Option<String>) =>
            self.inner.git_stash_pop_on_host(&host_id, &cwd, stash_ref, expected_oid);
        pub fn git_create_pr_json(&self, host_id: String, cwd: String, title: String, body: String, base: Option<String>, draft: bool) =>
            self.inner.git_create_pr_on_host(&host_id, &cwd, title, body, base, draft);
        pub fn git_pr_status_json(&self, host_id: String, cwd: String) =>
            self.inner.git_pr_status_on_host(&host_id, &cwd);
        pub fn git_rebase_status_json(&self, host_id: String, cwd: String) =>
            self.inner.git_rebase_status_on_host(&host_id, &cwd);
        pub fn git_rebase_start_json(&self, host_id: String, cwd: String, onto_ref: String) =>
            self.inner.git_rebase_start_on_host(&host_id, &cwd, onto_ref);
        pub fn git_rebase_continue_json(&self, host_id: String, cwd: String) =>
            self.inner.git_rebase_continue_on_host(&host_id, &cwd);
        pub fn git_rebase_abort_json(&self, host_id: String, cwd: String) =>
            self.inner.git_rebase_abort_on_host(&host_id, &cwd);
        pub fn git_rebase_skip_json(&self, host_id: String, cwd: String, expected_step: Option<u32>) =>
            self.inner.git_rebase_skip_on_host(&host_id, &cwd, expected_step);
        pub fn git_stage_paths_json(&self, host_id: String, cwd: String, paths: Vec<String>, all: bool) =>
            self.inner.git_stage_files_on_host(&host_id, &cwd, paths, all);
        pub fn git_unstage_paths_json(&self, host_id: String, cwd: String, paths: Vec<String>, all: bool) =>
            self.inner.git_unstage_files_on_host(&host_id, &cwd, paths, all);
        pub fn git_stash_save_json(&self, host_id: String, cwd: String, message: Option<String>, include_untracked: bool) =>
            self.inner.git_stash_push_on_host(&host_id, &cwd, message, include_untracked);
        pub fn git_conflicts_json(&self, host_id: String, cwd: String) =>
            self.inner.git_list_conflicts_on_host(&host_id, &cwd);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn git_resolve_conflict_json(
        &self,
        host_id: String,
        cwd: String,
        path: String,
        block_index: Option<u32>,
        resolution_json: String,
        auto_stage: bool,
        expected_sha256: Option<String>,
    ) -> Result<String, String> {
        self.rpc_json(self.inner.git_resolve_conflict_on_host(
            &host_id,
            &cwd,
            path,
            block_index,
            from_json(&resolution_json)?,
            auto_stage,
            expected_sha256,
        ))
    }

    pub fn git_push_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosGitPushPayload = from_json_ctx(req_json, "git_push request JSON")?;
        require_non_empty("git_push", &req.host_id, "host_id")?;
        require_non_empty("git_push", &req.cwd, "cwd")?;
        self.rpc_json(self.inner.git_push_on_host(
            &req.host_id,
            &req.cwd,
            opt_trimmed(req.remote),
            opt_trimmed(req.branch),
            req.set_upstream,
        ))
    }

    pub fn git_discard_files_json(&self, req_json: &str) -> Result<String, String> {
        let req: OhosGitDiscardFilesPayload =
            from_json_ctx(req_json, "git_discard_files request JSON")?;
        require_non_empty("git_discard_files", &req.host_id, "host_id")?;
        require_non_empty("git_discard_files", &req.cwd, "cwd")?;
        if req.paths.is_empty() {
            return Err("git_discard_files requires at least one path".into());
        }
        if req.paths.len() > MAX_GIT_DISCARD_PATHS {
            return Err(format!(
                "git_discard_files accepts at most {MAX_GIT_DISCARD_PATHS} paths"
            ));
        }
        for path in &req.paths {
            validate_ohos_git_discard_path(path)?;
        }
        self.rpc_json(self.inner.git_discard_files_on_host(
            &req.host_id,
            &req.cwd,
            req.paths,
            req.include_untracked,
        ))
    }
}
