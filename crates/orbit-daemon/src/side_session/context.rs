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

        // Resolve active account slot ID + isolated env overrides from the parent's live booted
        // shim first, then persisted `orbit.account_slot_id`, and finally the provider default so
        // `/btw` always matches the exact account currently serving the parent conversation.
        let (account_slot_id, account_env, account_slot_dir) = if effective_provider
            != ProviderKind::Acp
            && let Some(mgr) = self.orchestrator.account_slots().await
        {
            let (live_slot, persisted_slot) = if same_provider_as_parent {
                let live = match parent.as_ref() {
                    Some(p) => self.orchestrator.live_account_slot_id(&p.agent_id).await,
                    None => None,
                };
                let persisted = parent
                    .as_ref()
                    .and_then(|p| p.account_slot_id())
                    .map(ToOwned::to_owned);
                (live, persisted)
            } else {
                (None, None)
            };
            let raw_slot = match (live_slot, persisted_slot) {
                (Some(s), _) => Some(s),
                (None, Some(s))
                    if s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID
                        && !mgr.has_detected_default(effective_provider).await =>
                {
                    // Stale cold label `"default"` while the host default CLI is signed out:
                    // fall back to the configured default slot instead of spawning unauthenticated.
                    mgr.default_slot_for(effective_provider).await
                }
                (None, Some(s)) => Some(s),
                (None, None) => mgr.default_slot_for(effective_provider).await,
            };
            let mut norm_slot = normalize_account_slot_id(raw_slot.as_deref());
            if let Some(ref sid) = norm_slot
                && mgr.get_slot(effective_provider, sid).await.is_none()
            {
                tracing::warn!(
                    provider = %effective_provider.slug(),
                    missing_slot_id = %sid,
                    "side session account slot no longer exists; falling back to provider default"
                );
                norm_slot = normalize_account_slot_id(
                    mgr.default_slot_for(effective_provider).await.as_deref(),
                );
            }
            let (slot_env, slot_dir) = if let Some(ref sid) = norm_slot {
                let env = mgr.slot_env_for(effective_provider, sid).await;
                let dir = mgr.sandbox_slot_dir_for(effective_provider, sid, &env);
                (env, dir)
            } else {
                (HashMap::new(), None)
            };
            (norm_slot, slot_env, slot_dir)
        } else {
            (None, HashMap::new(), None)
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
            account_slot_dir,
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
    use std::collections::HashMap;
    use std::sync::Arc;

    use super::timeline_start;
    use crate::account_slots::AccountSlotsManager;
    use crate::keep_awake::KeepAwakeManager;
    use crate::manager::AgentOrchestrator;
    use crate::side_session::SideSessionManager;
    use crate::workspace_runtime::WorkspaceScriptRegistry;
    use orbit_protocol::{
        AccountIsolationKind, AgentStatus, AgentSummary, AttentionState, DEFAULT_ACCOUNT_SLOT_ID,
        LABEL_ACCOUNT_SLOT_ID, OrchestrationConfig, ProviderKind, SessionMode,
        SideQuestionContextStrategy::*, WorkspaceSetupStatus, WorkspaceSummary,
    };
    use tokio::sync::RwLock;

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

    fn seed_agent(
        store: &orbit_store::OrbitStore,
        agent_id: &str,
        cwd: &str,
        provider: ProviderKind,
        labels: HashMap<String, String>,
    ) {
        let now = chrono::Utc::now();
        store
            .upsert_workspace(&WorkspaceSummary {
                workspace_id: "ws_side_slot".into(),
                title: "Side Slot WS".into(),
                cwd: cwd.into(),
                git_branch: None,
                is_worktree: false,
                updated_at: now,
                source_cwd: None,
                base_ref: None,
                parent_workspace_id: None,
                archived_at: None,
                background: false,
                setup_status: WorkspaceSetupStatus::default(),
                mission_goal: None,
                project_root: Some(cwd.into()),
                board_revision: 0,
                title_locked: false,
                auto_clustered: false,
                is_curated: false,
            })
            .expect("upsert ws");
        store
            .upsert_agent(
                &AgentSummary {
                    agent_id: agent_id.into(),
                    workspace_id: "ws_side_slot".into(),
                    cwd: cwd.into(),
                    title: "Parent".into(),
                    provider,
                    model: Some("gemini-4-neon".into()),
                    effort: None,
                    fast_mode: false,
                    mode: SessionMode::FullAccess,
                    status: AgentStatus::Idle,
                    parent_agent_id: None,
                    parent_host_id: None,
                    latest_seq: 0,
                    timeline_epoch: 0,
                    created_at: now,
                    updated_at: now,
                    archived_at: None,
                    background: false,
                    auto_archive: false,
                    profile_id: None,
                    labels,
                    attention: AttentionState::None,
                    last_activity_at: Some(now),
                    last_human_prompt_at: None,
                    queued_prompts: Vec::new(),
                    read_seq: 0,
                    is_pinned: false,
                    pinned_order: 0,
                    handle: None,
                    cluster_suggestion: None,
                    task_summary: None,
                    forked_from_agent_id: None,
                    forked_at_seq: None,
                    acp_agent_id: None,
                    has_pending_async_work: false,
                    waiting_on: None,
                    foreground_started_at_ms: None,
                    foreground_phase: None,
                },
                Some("parent-upstream-sid"),
            )
            .expect("upsert agent");
    }

    #[tokio::test]
    async fn side_target_inherits_live_parent_account_slot_and_resolves_sandbox_dir() {
        let dir = tempfile::tempdir().expect("temp orbit home");
        let home = dir.path().to_path_buf();
        let ws_dir = home.join("repo");
        std::fs::create_dir_all(&ws_dir).expect("create repo");
        let cwd = ws_dir.to_string_lossy().to_string();

        let store = Arc::new(orbit_store::OrbitStore::open_in_memory().expect("store"));
        let port = Arc::new(RwLock::new(0));
        let config = Arc::new(RwLock::new(OrchestrationConfig::default()));
        let orchestrator = AgentOrchestrator::new(
            home.clone(),
            "host-test".into(),
            "test".into(),
            port.clone(),
            config.clone(),
            store.clone(),
            WorkspaceScriptRegistry::new(),
            Arc::new(KeepAwakeManager::new(false)),
            Arc::new(RwLock::new(None)),
            crate::hooks::HooksEngine::new(home.clone()),
        )
        .await;

        let slots = AccountSlotsManager::open(&home).expect("open account slots");
        let (slot_1, _, _) = slots
            .create_slot(
                ProviderKind::Antigravity,
                "Work 1".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("create slot_1");
        let (slot_2, _, _) = slots
            .create_slot(
                ProviderKind::Antigravity,
                "Work 2".into(),
                Some(AccountIsolationKind::EnvDir),
            )
            .await
            .expect("create slot_2");
        let (slot_3_apikey, _, _) = slots
            .create_slot(
                ProviderKind::Antigravity,
                "API Key".into(),
                Some(AccountIsolationKind::ApiKey),
            )
            .await
            .expect("create slot_3 api key");
        std::fs::write(
            slots
                .slot_dir(ProviderKind::Antigravity, &slot_3_apikey.slot_id)
                .join("gemini_api_key"),
            "AIza-test-key",
        )
        .expect("write api key");
        // Host default is switched to slot_1 while parent is still live on slot_2.
        slots
            .set_default_slot(ProviderKind::Antigravity, &slot_1.slot_id)
            .await
            .expect("set default slot_1");
        orchestrator.set_account_slots(slots.clone()).await;

        let side_mgr = SideSessionManager::new(
            home.clone(),
            store.clone(),
            orchestrator.clone(),
            port,
            Default::default(),
            config,
        );

        // 1. Live parent booted on slot_2 (without explicit orbit.account_slot_id label) while
        //    host default is slot_1 -> /btw MUST inherit slot_2 and expose slot_2 dir.
        seed_agent(
            &store,
            "ag_live_slot2",
            &cwd,
            ProviderKind::Antigravity,
            HashMap::new(),
        );
        let _rx1 = orchestrator
            .attach_mock_live_agent_for_test("ag_live_slot2")
            .await;
        orchestrator.set_live_account_slot_for_test("ag_live_slot2", Some(slot_2.slot_id.clone()));

        let resolved = side_mgr
            .resolve_target_context(
                Some("ag_live_slot2"),
                &cwd,
                None,
                ProviderKind::Antigravity,
                None,
                None,
                None,
                None,
            )
            .await;
        assert_eq!(
            resolved.account_slot_id.as_deref(),
            Some(slot_2.slot_id.as_str())
        );
        assert_eq!(
            resolved.account_slot_dir,
            Some(slots.slot_dir(ProviderKind::Antigravity, &slot_2.slot_id))
        );
        assert!(resolved.account_env.contains_key("ORBIT_AGY_GEMINI_DIR"));

        // Verify `ListAgents` summary enrichment projects the live shim's exact account slot
        // into `labels["orbit.account_slot_id"]` so Desktop/mobile quota pills stay aligned.
        let raw_live = store
            .get_agent("ag_live_slot2")
            .expect("get live")
            .expect("some");
        assert_eq!(raw_live.account_slot_id(), None);
        let enriched = orchestrator
            .enrich_agent_summaries_async_work(vec![raw_live])
            .await;
        assert_eq!(enriched[0].account_slot_id(), Some(slot_2.slot_id.as_str()));

        // 2. Live parent booted on "default" while host default switched to slot_1 -> /btw MUST
        //    stay on host default (None) rather than drifting onto slot_1.
        seed_agent(
            &store,
            "ag_live_default",
            &cwd,
            ProviderKind::Antigravity,
            HashMap::new(),
        );
        let _rx2 = orchestrator
            .attach_mock_live_agent_for_test("ag_live_default")
            .await;
        orchestrator.set_live_account_slot_for_test(
            "ag_live_default",
            Some(DEFAULT_ACCOUNT_SLOT_ID.to_string()),
        );
        let resolved_def = side_mgr
            .resolve_target_context(
                Some("ag_live_default"),
                &cwd,
                None,
                ProviderKind::Antigravity,
                None,
                None,
                None,
                None,
            )
            .await;
        assert_eq!(resolved_def.account_slot_id, None);
        assert!(resolved_def.account_env.is_empty());
        assert_eq!(resolved_def.account_slot_dir, None);

        // 3. Cross-provider /btw does not inherit Antigravity's slot.
        let resolved_cross = side_mgr
            .resolve_target_context(
                Some("ag_live_slot2"),
                &cwd,
                None,
                ProviderKind::ClaudeCode,
                None,
                None,
                None,
                None,
            )
            .await;
        assert_eq!(resolved_cross.account_slot_id, None);
        assert_eq!(resolved_cross.account_slot_dir, None);

        // 4. Cold parent pinned to ApiKey slot inherits GEMINI_API_KEY without exposing slot dir.
        let mut api_labels = HashMap::new();
        api_labels.insert(
            LABEL_ACCOUNT_SLOT_ID.to_string(),
            slot_3_apikey.slot_id.clone(),
        );
        seed_agent(
            &store,
            "ag_cold_apikey",
            &cwd,
            ProviderKind::Antigravity,
            api_labels,
        );
        let resolved_api = side_mgr
            .resolve_target_context(
                Some("ag_cold_apikey"),
                &cwd,
                None,
                ProviderKind::Antigravity,
                None,
                None,
                None,
                None,
            )
            .await;
        assert_eq!(
            resolved_api.account_slot_id.as_deref(),
            Some(slot_3_apikey.slot_id.as_str())
        );
        assert_eq!(
            resolved_api
                .account_env
                .get("GEMINI_API_KEY")
                .map(String::as_str),
            Some("AIza-test-key")
        );
        assert_eq!(
            resolved_api.account_slot_dir, None,
            "ApiKey isolation passes GEMINI_API_KEY via env and must not expose slot dir on disk"
        );

        // 5. Cold parent with stale `"default"` label while host default CLI is unauthenticated
        //    and slot_1 is the configured default -> /btw MUST fall back to slot_1 instead of
        //    spawning unauthenticated against the host default dir.
        let mut stale_default_labels = HashMap::new();
        stale_default_labels.insert(
            LABEL_ACCOUNT_SLOT_ID.to_string(),
            DEFAULT_ACCOUNT_SLOT_ID.to_string(),
        );
        seed_agent(
            &store,
            "ag_cold_stale_default",
            &cwd,
            ProviderKind::Antigravity,
            stale_default_labels,
        );
        let resolved_stale_def = side_mgr
            .resolve_target_context(
                Some("ag_cold_stale_default"),
                &cwd,
                None,
                ProviderKind::Antigravity,
                None,
                None,
                None,
                None,
            )
            .await;
        assert_eq!(
            resolved_stale_def.account_slot_id.as_deref(),
            Some(slot_1.slot_id.as_str())
        );
        assert_eq!(
            resolved_stale_def.account_slot_dir,
            Some(slots.slot_dir(ProviderKind::Antigravity, &slot_1.slot_id))
        );
        assert!(
            resolved_stale_def
                .account_env
                .contains_key("ORBIT_AGY_GEMINI_DIR")
        );
    }
}
