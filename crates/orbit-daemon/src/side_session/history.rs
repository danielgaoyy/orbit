//! Load, reset and promote persisted side-question threads.

use std::sync::Arc;

use orbit_protocol::{
    AgentSummary, ForkTarget, ProviderKind, SessionMode, SideQuestionEntryRecord,
    SideQuestionThreadSnapshot, WorkspaceSummary, WorktreeCreateMode,
    canonical_side_question_scope_key_with_thread,
};

use super::SideSessionManager;
use crate::manager::{CreateAgentSpec, ForkAgentSpec};
use crate::side_context::build_promotion_initial_prompt;

impl SideSessionManager {
    /// Load the persisted `/btw` side thread snapshot for cross-device / reload hydration.
    pub async fn get_thread(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
    ) -> Result<Option<SideQuestionThreadSnapshot>, String> {
        let scope_key = canonical_side_question_scope_key_with_thread(agent_id, cwd, thread_key);
        let warm = {
            let pool = self.sessions.lock().await;
            pool.get(&scope_key).is_some_and(|e| e.handle.is_alive())
        };
        let store = Arc::clone(&self.store);
        let aid = agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        tokio::task::spawn_blocking(move || {
            let parent_latest_seq = aid
                .as_deref()
                .and_then(|id| store.get_agent(id).ok().flatten())
                .map(|a| a.latest_seq)
                .unwrap_or(0);
            store
                .get_side_question_thread_by_scope(&scope_key, parent_latest_seq, warm)
                .map_err(|e| e.to_string())
        })
        .await
        .map_err(|e| format!("Failed joining side thread load task: {e}"))?
    }

    /// A resident worker already holds its conversation. Only a new worker needs a replay.
    pub(super) async fn turn_history(
        &self,
        scope_key: String,
        restore: bool,
    ) -> (String, Vec<SideQuestionEntryRecord>) {
        let store = Arc::clone(&self.store);
        tokio::task::spawn_blocking(move || {
            if restore {
                store
                    .get_side_question_thread_by_scope(&scope_key, 0, false)
                    .ok()
                    .flatten()
                    .map(|thread| (thread.side_thread_id, thread.entries))
            } else {
                store
                    .get_side_question_thread_id_by_scope(&scope_key)
                    .ok()
                    .flatten()
                    .map(|id| (id, Vec::new()))
            }
        })
        .await
        .ok()
        .flatten()
        .unwrap_or_else(|| (format!("sqt_{}", uuid::Uuid::new_v4().simple()), Vec::new()))
    }

    /// Reset (re-fork fresh on next turn) and optionally clear persisted history for a `/btw` scope.
    pub async fn reset_thread(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
        clear_history: bool,
    ) -> Result<(), String> {
        let scope_key = canonical_side_question_scope_key_with_thread(agent_id, cwd, thread_key);
        let removed = self.sessions.lock().await.remove(&scope_key);
        if let Some(entry) = removed {
            entry.handle.cancel_active();
            if let Ok(owned) = Arc::try_unwrap(entry.handle) {
                owned.shutdown().await;
            }
        }
        if clear_history {
            let mut locks = self.spawn_locks.lock().await;
            if locks
                .get(&scope_key)
                .is_some_and(|lock| Arc::strong_count(lock) == 1)
            {
                locks.remove(&scope_key);
            }
            drop(locks);
            let store = Arc::clone(&self.store);
            let sk = scope_key.clone();
            tokio::task::spawn_blocking(move || store.delete_side_question_thread_by_scope(&sk))
                .await
                .map_err(|e| format!("Failed joining side thread delete task: {e}"))?
                .map_err(|e| e.to_string())?;
        }
        Ok(())
    }

    /// Promote a `/btw` side thread into a full, read-write Orbit session (same dir or new worktree),
    /// inheriting the parent conversation's permission mode and carrying over all `/btw` findings!
    pub async fn promote_to_session(
        &self,
        agent_id: Option<&str>,
        cwd: &str,
        thread_key: Option<&str>,
        target: ForkTarget,
        title: Option<String>,
        initial_prompt: Option<String>,
    ) -> Result<(AgentSummary, Option<WorkspaceSummary>), String> {
        let thread = self.get_thread(agent_id, cwd, thread_key).await?;
        let entries = thread.as_ref().map(|t| t.entries.as_slice()).unwrap_or(&[]);
        let handoff_prompt = build_promotion_initial_prompt(entries, initial_prompt.as_deref());

        let parent_id = agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| thread.as_ref().and_then(|t| t.parent_agent_id.as_deref()));

        if let Some(source_aid) = parent_id {
            let outcome = self
                .orchestrator
                .fork_agent(ForkAgentSpec {
                    source_agent_id: source_aid.to_string(),
                    up_to_seq: None,
                    target,
                    title,
                    initial_prompt: Some(handoff_prompt),
                    initial_prompt_from_human: true,
                })
                .await
                .map_err(|e| e.to_string())?;
            return Ok((outcome.agent, outcome.workspace));
        }

        // Draft `/btw` thread (no parent conversation yet): create a fresh full session.
        let effective_provider = thread
            .as_ref()
            .map(|t| t.provider)
            .unwrap_or(ProviderKind::ClaudeCode);
        let effective_acp = thread.as_ref().and_then(|t| t.acp_agent_id.clone());
        let effective_model = thread.as_ref().and_then(|t| t.model.clone());
        let effective_effort = thread.as_ref().and_then(|t| t.effort);
        let default_mode = self
            .orch_config
            .read()
            .await
            .default_session_mode
            .clone()
            .filter(|m| !matches!(m, SessionMode::Plan))
            .unwrap_or(SessionMode::AcceptEdits);
        let (worktree, branch, base_ref) = match target {
            ForkTarget::SameDirectory => (false, None, None),
            ForkTarget::NewWorktree { branch, base_ref } => (true, branch, base_ref),
        };
        let created = self
            .orchestrator
            .create_and_start_agent(CreateAgentSpec {
                cwd: cwd.to_string(),
                extra_dirs: Vec::new(),
                title,
                provider: effective_provider,
                model: effective_model,
                effort: effective_effort,
                fast_mode: None,
                mode: default_mode,
                profile_mode_resolution: crate::manager::ProfileModeResolution::Exact,
                initial_prompt: handoff_prompt,
                initial_display_prompt: None,
                initial_badges: Vec::new(),
                worktree,
                workspace_id: None,
                parent_agent_id: None,
                parent_host_id: None,
                initial_prompt_source: None,
                initial_prompt_from_human: true,
                profile_id: None,
                background: false,
                auto_archive: false,
                base_ref,
                worktree_mode: WorktreeCreateMode::BranchOff,
                branch,
                pr_number: None,
                handle: None,
                auto_cluster: None,
                acp_agent_id: effective_acp,
                mesh_scope: None,
                max_duration_secs: None,
            })
            .await
            .map_err(|e| e.to_string())?;
        Ok((created, None))
    }
}
