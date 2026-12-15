//! Resolve worker configuration and synchronize parent context for a side turn.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;

use orbit_protocol::{
    ProviderKind, ReasoningEffort, SideQuestionContextStrategy,
    canonical_side_question_scope_key_with_thread,
};

use super::{ResolvedSideTarget, SideSessionManager, normalize_account_slot_id};
use crate::side_context::{
    build_daemon_side_context_from_store, build_live_progress_snapshot, capture_workspace_git_brief,
};

impl SideSessionManager {
    /// Resolve effective `(cwd, provider, acp_agent_id, model, effort, fast_mode, parent_summary, parent_persistence_ref)`
    /// for a side session, inheriting missing fields cleanly from the parent agent when present.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn resolve_target_context(
        &self,
        agent_id: Option<&str>,
        requested_cwd: &str,
        thread_key: Option<&str>,
        requested_provider: ProviderKind,
        requested_acp_agent_id: Option<&str>,
        requested_model: Option<&str>,
        requested_effort: Option<ReasoningEffort>,
        requested_fast_mode: Option<bool>,
    ) -> ResolvedSideTarget {
        let store = Arc::clone(&self.store);
        let aid_owned = agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let (parent, parent_pref, parent_extra_dirs) = tokio::task::spawn_blocking(move || {
            let Some(ref aid) = aid_owned else {
                return (None, None, Vec::new());
            };
            let ag = store.get_agent(aid).ok().flatten();
            let pref = store
                .get_persistence_ref(aid)
                .ok()
                .flatten()
                .filter(|s| !s.trim().is_empty());
            let extra = store.get_agent_extra_dirs(aid).unwrap_or_default();
            (ag, pref, extra)
        })
        .await
        .unwrap_or((None, None, Vec::new()));

        let effective_cwd_str = parent
            .as_ref()
            .map(|a| a.cwd.clone())
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| requested_cwd.to_string());
        let resolved_cwd = crate::expand_host_path(&effective_cwd_str);

        let effective_provider = requested_provider;
        let effective_acp = requested_acp_agent_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| {
                parent
                    .as_ref()
                    .filter(|p| p.provider == effective_provider)
                    .and_then(|p| p.acp_agent_id.clone())
            });

        let same_provider_as_parent = parent
            .as_ref()
            .is_some_and(|p| p.provider == effective_provider && p.acp_agent_id == effective_acp);

        let effective_model = requested_model
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .or_else(|| {
                if same_provider_as_parent {
                    parent.as_ref().and_then(|p| p.model.clone())
                } else {
                    None
                }
            });

        let effective_effort = requested_effort.or_else(|| {
            if same_provider_as_parent {
                parent.as_ref().and_then(|p| p.effort)
            } else {
                None
            }
        });
        let effective_fast_mode = requested_fast_mode.unwrap_or_else(|| {
            same_provider_as_parent && parent.as_ref().is_some_and(|p| p.fast_mode)
        });

        // Native upstream session fork is eligible whenever the side session targets the SAME
        // provider/ACP-agent as the parent AND the parent holds an upstream `persistence_ref`.
        let fork_from_session_id = if same_provider_as_parent {
            parent_pref
        } else {
            None
        };

        let mut extra_dirs: Vec<PathBuf> = parent_extra_dirs
            .into_iter()
            .map(|d| crate::expand_host_path(&d))
            .collect();
        let attachments_dir = self.home_dir.join("attachments");
        if attachments_dir.is_dir() && !extra_dirs.contains(&attachments_dir) {
            extra_dirs.push(attachments_dir);
        }

        let scope_key = canonical_side_question_scope_key_with_thread(
            parent.as_ref().map(|p| p.agent_id.as_str()).or(agent_id),
            &effective_cwd_str,
            thread_key,
        );

        // Resolve active account slot ID + isolated env overrides from parent agent or provider
        // default so `/btw` side sessions inherit the exact account slot cleanly.
        let (account_slot_id, account_env) =
            if let Some(mgr) = self.orchestrator.account_slots().await {
                let inherited = if same_provider_as_parent {
                    parent
                        .as_ref()
                        .and_then(|p| p.account_slot_id())
                        .map(ToOwned::to_owned)
                } else {
                    None
                };
                let raw_slot = match inherited {
                    Some(s) => Some(s),
                    None => mgr.default_slot_for(effective_provider).await,
                };
                let norm_slot = normalize_account_slot_id(raw_slot.as_deref());
                let slot_env = if let Some(ref sid) = norm_slot {
                    mgr.slot_env_for(effective_provider, sid).await
                } else {
                    HashMap::new()
                };
                (norm_slot, slot_env)
            } else {
                (None, HashMap::new())
            };

        ResolvedSideTarget {
            scope_key,
            parent,
            cwd_str: effective_cwd_str,
            cwd_path: resolved_cwd,
            extra_dirs,
            provider: effective_provider,
            acp_agent_id: effective_acp,
            account_slot_id,
            account_env,
            model: effective_model,
            effort: effective_effort,
            fast_mode: effective_fast_mode,
            fork_from_session_id,
        }
    }

    pub(super) async fn turn_context(
        &self,
        target: &ResolvedSideTarget,
        strategy: SideQuestionContextStrategy,
        first: bool,
        synced: u64,
    ) -> (String, String, u64) {
        let latest = target.parent.as_ref().map_or(0, |p| p.latest_seq);
        let busy = target
            .parent
            .as_ref()
            .is_some_and(|p| p.status.is_foreground_busy());
        let after = timeline_start(strategy, first, synced, latest, busy);
        let native = strategy == SideQuestionContextStrategy::NativeFork;
        if after.is_none() && (!native || !first) {
            return (String::new(), String::new(), latest.max(synced));
        }

        // Only a snapshot starting at zero includes the workspace header.
        let git = if after == Some(0) {
            capture_workspace_git_brief(&target.cwd_path).await
        } else {
            Default::default()
        };
        let store = Arc::clone(&self.store);
        let parent = target.parent.as_ref().map(|p| p.agent_id.clone());
        let cwd = target.cwd_str.clone();
        tokio::task::spawn_blocking(move || {
            let (mut text, cursor) = match after {
                Some(seq) => {
                    build_daemon_side_context_from_store(&store, parent.as_deref(), &cwd, &git, seq)
                }
                None => (String::new(), latest.max(synced)),
            };
            if !native && first {
                return (text, String::new(), cursor);
            }
            if native && let Some(aid) = parent {
                let live = build_live_progress_snapshot(&store, &aid, after.is_some());
                if !live.is_empty() {
                    text = if text.trim().is_empty() {
                        live
                    } else {
                        format!("{live}\n\n{text}")
                    };
                }
            }
            (String::new(), text, cursor)
        })
        .await
        .unwrap_or_else(|_| (String::new(), String::new(), latest))
    }
}

/// A native fork already includes parent history. Its first turn may still need the
/// in-progress tail if the parent is busy and no newer delta is available.
fn timeline_start(
    strategy: SideQuestionContextStrategy,
    first: bool,
    synced: u64,
    latest: u64,
    busy: bool,
) -> Option<u64> {
    if strategy == SideQuestionContextStrategy::NativeFork {
        if synced > 0 && latest > synced {
            Some(synced)
        } else {
            (first && busy).then(|| latest.saturating_sub(24))
        }
    } else if first {
        Some(0)
    } else {
        (latest > synced).then_some(synced)
    }
}

#[cfg(test)]
mod tests {
    use super::timeline_start;
    use orbit_protocol::SideQuestionContextStrategy::*;

    #[test]
    fn only_snapshots_read_the_workspace_header() {
        assert_eq!(timeline_start(WorkspaceOnly, true, 0, 0, false), Some(0));
        assert_eq!(timeline_start(WorkspaceOnly, false, 0, 0, false), None);
        assert_eq!(timeline_start(ContextSnapshot, true, 5, 6, false), Some(0));
        assert_eq!(timeline_start(ContextSnapshot, false, 0, 6, true), Some(0));
        assert_eq!(timeline_start(ContextSnapshot, false, 5, 6, false), Some(5));
        assert_eq!(timeline_start(ContextSnapshot, false, 6, 6, false), None);
        assert_eq!(timeline_start(NativeFork, true, 31, 31, false), None);
        assert_eq!(timeline_start(NativeFork, true, 31, 31, true), Some(7));
        assert_eq!(timeline_start(NativeFork, true, 5, 5, true), Some(0));
        assert_eq!(timeline_start(NativeFork, true, 5, 6, true), Some(5));
        assert_eq!(timeline_start(NativeFork, false, 6, 6, true), None);
        assert_eq!(timeline_start(NativeFork, false, 0, 6, false), None);
    }
}
