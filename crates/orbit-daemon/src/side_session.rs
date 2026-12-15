//! Daemon-managed warm `/btw` Side Session Pool, predictive pre-warm, real cancellation,
//! SQLite persistence, and one-click Promote-to-Session orchestration.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use chrono::Utc;
use orbit_protocol::{
    AgentSummary, ProviderKind, ReasoningEffort, SessionMode, SideQuestionAttachment,
    SideQuestionContextStrategy, SideQuestionEntryRecord, SideQuestionEntryStatus,
    SideQuestionEventPayload, SideQuestionQuote, SideQuestionUsage,
    canonical_side_question_scope_key_with_thread,
};
use orbit_providers::side_session::{
    DEFAULT_SIDE_TURN_IDLE_TIMEOUT, DEFAULT_SIDE_TURN_MAX_TIMEOUT, SharedCodexSideServer,
    SideTurnTimeouts, WarmSideSessionHandle, WarmSideTurnRequest,
};
use orbit_store::{OrbitStore, UpsertSideQuestionThreadInput};
use tokio::sync::{Mutex as AsyncMutex, RwLock, mpsc};
use tracing::debug;
use uuid::Uuid;

use crate::manager::AgentOrchestrator;
use crate::side_context::{
    build_daemon_side_context_from_store, build_live_progress_snapshot,
    build_warm_side_turn_prompt, capture_workspace_git_brief,
};

mod history;
mod stream;
mod worker_pool;

use stream::SideTurnStream;

const SIDE_TURN_IDLE_TIMEOUT: Duration = DEFAULT_SIDE_TURN_IDLE_TIMEOUT;
const SIDE_TURN_MAX_TIMEOUT: Duration = DEFAULT_SIDE_TURN_MAX_TIMEOUT;

#[derive(Debug, Clone, PartialEq, Eq)]
struct WarmWorkerKey {
    provider: ProviderKind,
    acp_agent_id: Option<String>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: bool,
    cwd: PathBuf,
    sandbox_tier: orbit_shim::sandbox::SideSandboxTier,
    /// Only included when `sandbox_tier == SideSandboxTier::None` so parent mode changes don't
    /// unnecessarily churn warm OS-sandboxed workers.
    fallback_parent_mode: Option<SessionMode>,
}

struct WarmPoolEntry {
    worker_key: WarmWorkerKey,
    handle: Arc<WarmSideSessionHandle>,
    synced_parent_seq: u64,
    turns_completed: u64,
    last_used: Instant,
    /// Per-scope serialization lock so follow-up turns on the same side thread execute in order.
    turn_lock: Arc<AsyncMutex<()>>,
}

/// Request parameters for executing a `/btw` turn through [`SideSessionManager`].
#[derive(Debug, Clone)]
pub struct DaemonAskSideQuestionParams {
    pub request_id: Uuid,
    pub agent_id: Option<String>,
    pub cwd: String,
    pub thread_key: Option<String>,
    pub provider: ProviderKind,
    pub acp_agent_id: Option<String>,
    pub model: Option<String>,
    pub effort: Option<ReasoningEffort>,
    pub fast_mode: Option<bool>,
    pub question: String,
    pub attachments: Vec<SideQuestionAttachment>,
    pub quotes: Vec<SideQuestionQuote>,
    pub force_fresh_fork: bool,
    pub entry_id: Option<String>,
}

/// Terminal outcome returned by [`SideSessionManager::ask_side_question`].
#[derive(Debug, Clone)]
pub struct SideAskOutcome {
    pub scope_key: String,
    pub side_thread_id: String,
    pub entry_id: String,
    pub full_text: String,
    pub cancelled: bool,
    pub usage: Option<SideQuestionUsage>,
}

/// Structured error returned by [`SideSessionManager::ask_side_question`] preserving entry
/// identifiers and any partial answer streamed prior to failure.
#[derive(Debug, Clone)]
pub struct SideAskFailure {
    pub scope_key: String,
    pub side_thread_id: String,
    pub entry_id: String,
    pub partial_text: String,
    pub error: String,
}

/// Result returned when pre-warming a `/btw` side session (0 LLM tokens consumed).
#[derive(Debug, Clone)]
pub struct WarmSideResult {
    pub scope_key: String,
    pub strategy: SideQuestionContextStrategy,
    pub synced_parent_seq: u64,
    pub warm: bool,
}

/// Daemon-wide manager for warm `/btw` side sessions, shared Codex app-server multiplexer,
/// real cancellation handles, isolated SQLite persistence, and Promote-to-Session upgrades.
pub struct SideSessionManager {
    home_dir: PathBuf,
    store: Arc<OrbitStore>,
    orchestrator: Arc<AgentOrchestrator>,
    listen_port: Arc<RwLock<u16>>,
    side_mcp_tokens: crate::mcp::SideMcpTokenRegistry,
    orch_config: Arc<RwLock<orbit_protocol::OrchestrationConfig>>,
    sessions: AsyncMutex<HashMap<String, WarmPoolEntry>>,
    spawn_locks: AsyncMutex<HashMap<String, Arc<AsyncMutex<()>>>>,
    shared_codex: RwLock<Option<Arc<SharedCodexSideServer>>>,
    shared_codex_init: AsyncMutex<()>,
    in_flight: Mutex<HashMap<Uuid, Arc<WarmSideSessionHandle>>>,
}

/// End the registration before the next question can acquire this worker's turn lock.
/// Dropping the RPC also drops the running future, so cleanup must not require another poll.
struct InFlightTurn<'a> {
    manager: &'a SideSessionManager,
    request_id: Uuid,
    handle: &'a Arc<WarmSideSessionHandle>,
    completed: bool,
}

impl Drop for InFlightTurn<'_> {
    fn drop(&mut self) {
        let mut active = self.manager.active_turns();
        if active
            .get(&self.request_id)
            .is_some_and(|h| Arc::ptr_eq(h, self.handle))
        {
            active.remove(&self.request_id);
            drop(active);
            if !self.completed {
                self.handle.cancel_active();
            }
        }
    }
}

impl SideSessionManager {
    fn active_turns(&self) -> std::sync::MutexGuard<'_, HashMap<Uuid, Arc<WarmSideSessionHandle>>> {
        self.in_flight
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    pub fn new(
        home_dir: PathBuf,
        store: Arc<OrbitStore>,
        orchestrator: Arc<AgentOrchestrator>,
        listen_port: Arc<RwLock<u16>>,
        side_mcp_tokens: crate::mcp::SideMcpTokenRegistry,
        orch_config: Arc<RwLock<orbit_protocol::OrchestrationConfig>>,
    ) -> Arc<Self> {
        let prune_home = home_dir.clone();
        tokio::task::spawn_blocking(move || {
            orbit_shim::sandbox::prune_stale_side_scratch_dirs(
                &prune_home,
                Duration::from_secs(3600),
            );
        });
        let mgr = Arc::new(Self {
            home_dir,
            store,
            orchestrator,
            listen_port,
            side_mcp_tokens,
            orch_config,
            sessions: AsyncMutex::new(HashMap::new()),
            spawn_locks: AsyncMutex::new(HashMap::new()),
            shared_codex: RwLock::new(None),
            shared_codex_init: AsyncMutex::new(()),
            in_flight: Mutex::new(HashMap::new()),
        });
        Self::spawn_idle_reaper(Arc::downgrade(&mgr));
        mgr
    }

    /// Resolve effective `(cwd, provider, acp_agent_id, model, effort, fast_mode, parent_summary, parent_persistence_ref)`
    /// for a side session, inheriting missing fields cleanly from the parent agent when present.
    #[allow(clippy::too_many_arguments)]
    async fn resolve_target_context(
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

        ResolvedSideTarget {
            scope_key,
            parent,
            cwd_str: effective_cwd_str,
            cwd_path: resolved_cwd,
            extra_dirs,
            provider: effective_provider,
            acp_agent_id: effective_acp,
            model: effective_model,
            effort: effective_effort,
            fast_mode: effective_fast_mode,
            fork_from_session_id,
        }
    }

    /// Real end-to-end cancellation of an active `/btw` turn (stops upstream provider immediately).
    pub async fn cancel_request(&self, target_request_id: Uuid) -> bool {
        // Consume the registration so a subsequent disconnect cannot cancel the next turn.
        let mut active = self.active_turns();
        if let Some(h) = active.remove(&target_request_id) {
            h.cancel_active();
            true
        } else {
            false
        }
    }

    /// Execute one `/btw` turn on a warm resident side worker with full SQLite context,
    /// incremental main-thread delta sync, structured event streaming, and isolated persistence.
    ///
    /// Streams non-terminal events (`SessionMeta`, `ThinkingDelta`, `StepStarted`, `StepUpdated`,
    /// `TextDelta`, `WriteBlocked`) on `event_tx` and returns the terminal [`SideAskOutcome`] so
    /// the caller emits the single authoritative terminal wire frame (`Done`).
    pub async fn ask_side_question(
        &self,
        params: DaemonAskSideQuestionParams,
        event_tx: mpsc::Sender<(String, String, String, SideQuestionEventPayload)>,
    ) -> Result<SideAskOutcome, SideAskFailure> {
        let initial_scope = canonical_side_question_scope_key_with_thread(
            params.agent_id.as_deref(),
            &params.cwd,
            params.thread_key.as_deref(),
        );
        let initial_entry_id = params
            .entry_id
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("sqe_{}", Uuid::new_v4().simple()));

        let question = params.question.trim().to_string();
        if question.is_empty() {
            return Err(SideAskFailure {
                scope_key: initial_scope,
                side_thread_id: String::new(),
                entry_id: initial_entry_id,
                partial_text: String::new(),
                error: "Side question cannot be empty".to_string(),
            });
        }

        let target = self
            .resolve_target_context(
                params.agent_id.as_deref(),
                &params.cwd,
                params.thread_key.as_deref(),
                params.provider,
                params.acp_agent_id.as_deref(),
                params.model.as_deref(),
                params.effort,
                params.fast_mode,
            )
            .await;

        let (handle, turn_lock, prev_synced_seq, warm_reused, is_first_turn_on_worker) = self
            .get_or_spawn_worker(&target, params.force_fresh_fork)
            .await
            .map_err(|err| SideAskFailure {
                scope_key: target.scope_key.clone(),
                side_thread_id: String::new(),
                entry_id: initial_entry_id.clone(),
                partial_text: String::new(),
                error: err,
            })?;

        // Serialize turns within the same scope so multi-turn stdin frames never interleave.
        let _turn_guard = turn_lock.lock().await;

        // Load prior side-thread entries (for persistence & recovery if worker respawned).
        let now_ms = Utc::now().timestamp_millis();
        let parent_latest_seq = target.parent.as_ref().map(|p| p.latest_seq).unwrap_or(0);
        let parent_busy = target
            .parent
            .as_ref()
            .is_some_and(|p| p.status.is_foreground_busy());

        let history_scope = canonical_side_question_scope_key_with_thread(
            target.parent.as_ref().map(|p| p.agent_id.as_str()),
            &target.cwd_str,
            params.thread_key.as_deref(),
        );
        let (side_thread_id, prior_entries) = self
            .turn_history(history_scope, is_first_turn_on_worker)
            .await;
        let entry_id = initial_entry_id;

        // Capture host git status & authoritative SQLite context / delta in parallel.
        let git_brief = capture_workspace_git_brief(&target.cwd_path).await;
        let strategy = handle.meta.strategy;
        let store_ctx = Arc::clone(&self.store);
        let aid_ctx = target.parent.as_ref().map(|p| p.agent_id.clone());
        let cwd_ctx = target.cwd_str.clone();
        let git_for_ctx = git_brief.clone();

        let (full_context_block, delta_block, new_synced_seq) =
            tokio::task::spawn_blocking(move || {
                if strategy == SideQuestionContextStrategy::NativeFork {
                    // On native fork: pack live delta when parent moved past fork point or is busy,
                    // plus live subagent/goal/board progress whenever present.
                    let has_parent_delta =
                        prev_synced_seq > 0 && parent_latest_seq > prev_synced_seq;
                    let include_busy_window = parent_busy && is_first_turn_on_worker;
                    let (mut delta, max_s) = if has_parent_delta {
                        build_daemon_side_context_from_store(
                            &store_ctx,
                            aid_ctx.as_deref(),
                            &cwd_ctx,
                            &git_for_ctx,
                            prev_synced_seq,
                        )
                    } else if include_busy_window {
                        let after = parent_latest_seq.saturating_sub(24);
                        build_daemon_side_context_from_store(
                            &store_ctx,
                            aid_ctx.as_deref(),
                            &cwd_ctx,
                            &git_for_ctx,
                            after,
                        )
                    } else {
                        (String::new(), parent_latest_seq.max(prev_synced_seq))
                    };

                    if let Some(ref aid) = aid_ctx {
                        let include_parent_meta = has_parent_delta || include_busy_window;
                        if include_parent_meta || is_first_turn_on_worker {
                            let live =
                                build_live_progress_snapshot(&store_ctx, aid, include_parent_meta);
                            if !live.is_empty() {
                                delta = if delta.trim().is_empty() {
                                    live
                                } else {
                                    format!("{live}\n\n{delta}")
                                };
                            }
                        }
                    }

                    (String::new(), delta, max_s)
                } else if is_first_turn_on_worker {
                    let (full, max_s) = build_daemon_side_context_from_store(
                        &store_ctx,
                        aid_ctx.as_deref(),
                        &cwd_ctx,
                        &git_for_ctx,
                        0,
                    );
                    (full, String::new(), max_s)
                } else if parent_latest_seq > prev_synced_seq {
                    let (delta, max_s) = build_daemon_side_context_from_store(
                        &store_ctx,
                        aid_ctx.as_deref(),
                        &cwd_ctx,
                        &git_for_ctx,
                        prev_synced_seq,
                    );
                    (String::new(), delta, max_s)
                } else {
                    (String::new(), String::new(), prev_synced_seq)
                }
            })
            .await
            .unwrap_or_else(|_| (String::new(), String::new(), parent_latest_seq));

        let provider_label = if handle.meta.effective_provider == ProviderKind::Acp {
            handle
                .meta
                .effective_acp_agent_id
                .clone()
                .unwrap_or_else(|| handle.meta.effective_provider.display_name().to_string())
        } else {
            handle.meta.effective_provider.display_name().to_string()
        };

        // Persist thread header + initial streaming entry so reconnects see it immediately.
        let side_thread_id = {
            let store_p = Arc::clone(&self.store);
            let tid_p = side_thread_id.clone();
            let scope_p = target.scope_key.clone();
            let parent_p = target.parent.as_ref().map(|p| p.agent_id.clone());
            let cwd_p = target.cwd_str.clone();
            let eff_prov = handle.meta.effective_provider;
            let eff_acp = handle.meta.effective_acp_agent_id.clone();
            let eff_model = handle.meta.effective_model.clone();
            let eff_effort = target.effort;
            let init_entry = SideQuestionEntryRecord {
                entry_id: entry_id.clone(),
                seq: 0,
                question: question.clone(),
                attachments: params.attachments.clone(),
                quotes: params.quotes.clone(),
                answer: String::new(),
                thinking: None,
                steps: Vec::new(),
                write_blocks: Vec::new(),
                status: SideQuestionEntryStatus::Streaming,
                error: None,
                provider: eff_prov,
                acp_agent_id: eff_acp.clone(),
                provider_label: provider_label.clone(),
                model: eff_model.clone(),
                strategy,
                synced_parent_seq: new_synced_seq,
                usage: None,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
            };
            tokio::task::spawn_blocking(move || {
                match store_p.upsert_side_question_thread(UpsertSideQuestionThreadInput {
                    side_thread_id: &tid_p,
                    scope_key: &scope_p,
                    parent_agent_id: parent_p.as_deref(),
                    cwd: &cwd_p,
                    provider: eff_prov,
                    acp_agent_id: eff_acp.as_deref(),
                    model: eff_model.as_deref(),
                    effort: eff_effort,
                    strategy,
                    synced_parent_seq: new_synced_seq,
                    updated_at_ms: now_ms,
                }) {
                    Ok(actual_tid) => {
                        let _ = store_p.upsert_side_question_entry(&actual_tid, &init_entry);
                        actual_tid
                    }
                    Err(_) => tid_p,
                }
            })
            .await
            .unwrap_or(side_thread_id)
        };

        // Emit SessionMeta immediately so UI displays exact provenance (`NativeFork` / `Synced`).
        let stream = SideTurnStream {
            output: event_tx,
            scope: &target.scope_key,
            thread_id: &side_thread_id,
            entry_id: &entry_id,
        };
        stream
            .send(SideQuestionEventPayload::SessionMeta {
                strategy,
                synced_parent_seq: new_synced_seq,
                parent_latest_seq: parent_latest_seq.max(new_synced_seq),
                cache_eligible: handle.meta.cache_eligible,
                effective_provider: handle.meta.effective_provider,
                effective_acp_agent_id: handle.meta.effective_acp_agent_id.clone(),
                effective_model: handle.meta.effective_model.clone(),
                warm_reused,
            })
            .await;

        let prompt = build_warm_side_turn_prompt(
            &question,
            strategy,
            is_first_turn_on_worker,
            &full_context_block,
            &delta_block,
            &prior_entries,
            &params.quotes,
        );
        let attachment_paths: Vec<PathBuf> = params
            .attachments
            .iter()
            .map(|a| crate::expand_host_path(&a.path))
            .collect();

        let (turn_ev_tx, turn_ev_rx) = mpsc::unbounded_channel();
        let run = async {
            self.active_turns()
                .insert(params.request_id, Arc::clone(&handle));
            let mut active = InFlightTurn {
                manager: self,
                request_id: params.request_id,
                handle: &handle,
                completed: false,
            };
            let turn_res = handle
                .run_turn(
                    WarmSideTurnRequest {
                        prompt,
                        attachment_paths,
                        model: target.model.clone(),
                        effort: target.effort,
                        timeouts: SideTurnTimeouts::new(
                            SIDE_TURN_IDLE_TIMEOUT,
                            SIDE_TURN_MAX_TIMEOUT,
                        ),
                    },
                    turn_ev_tx,
                )
                .await;

            active.completed = true;
            turn_res
        };
        // The worker runs on its own task. Drain the event channel before finalizing history.
        let (turn_res, mut transcript) = tokio::join!(run, stream.collect(turn_ev_rx));
        if turn_res.is_err() {
            stream.fail_unfinished_steps(&mut transcript.steps).await;
        }

        // Update warm pool watermark on success; drop dead worker on error.
        {
            let mut pool = self.sessions.lock().await;
            if let Some(entry) = pool.get_mut(&target.scope_key)
                && Arc::ptr_eq(&entry.handle, &handle)
            {
                if turn_res.is_ok() && entry.handle.is_alive() {
                    entry.synced_parent_seq = entry.synced_parent_seq.max(new_synced_seq);
                    entry.turns_completed = entry.turns_completed.saturating_add(1);
                    entry.last_used = Instant::now();
                } else if !entry.handle.is_alive() {
                    pool.remove(&target.scope_key);
                }
            }
        }

        let finished_ms = Utc::now().timestamp_millis();
        let (final_text, final_status, final_err, cancelled, usage) = match &turn_res {
            Ok(outcome) => (
                if outcome.full_text.is_empty() {
                    transcript.answer
                } else {
                    outcome.full_text.clone()
                },
                if outcome.cancelled {
                    SideQuestionEntryStatus::Cancelled
                } else {
                    SideQuestionEntryStatus::Done
                },
                None,
                outcome.cancelled,
                outcome.usage.clone(),
            ),
            Err(err) => (
                transcript.answer,
                SideQuestionEntryStatus::Error,
                Some(err.clone()),
                false,
                None,
            ),
        };

        // Persist finalized entry into SQLite `side_question_entries`.
        {
            let store_f = Arc::clone(&self.store);
            let tid_f = side_thread_id.clone();
            let done_entry = SideQuestionEntryRecord {
                entry_id: entry_id.clone(),
                seq: 0,
                question,
                attachments: params.attachments,
                quotes: params.quotes,
                answer: final_text.clone(),
                thinking: (!transcript.thinking.trim().is_empty()).then_some(transcript.thinking),
                steps: transcript.steps,
                write_blocks: transcript.write_blocks,
                status: final_status,
                error: final_err.clone(),
                provider: handle.meta.effective_provider,
                acp_agent_id: handle.meta.effective_acp_agent_id.clone(),
                provider_label,
                model: handle.meta.effective_model.clone(),
                strategy,
                synced_parent_seq: new_synced_seq,
                usage: usage.clone(),
                created_at_ms: now_ms,
                updated_at_ms: finished_ms,
            };
            let _ = tokio::task::spawn_blocking(move || {
                let _ = store_f.upsert_side_question_entry(&tid_f, &done_entry);
            })
            .await;
        }

        match turn_res {
            Ok(_) => Ok(SideAskOutcome {
                scope_key: target.scope_key,
                side_thread_id,
                entry_id,
                full_text: final_text,
                cancelled,
                usage,
            }),
            Err(err) => {
                debug!(error = %err, "warm /btw side turn finished with error");
                Err(SideAskFailure {
                    scope_key: target.scope_key,
                    side_thread_id,
                    entry_id,
                    partial_text: final_text,
                    error: err,
                })
            }
        }
    }
}

struct ResolvedSideTarget {
    scope_key: String,
    parent: Option<AgentSummary>,
    cwd_str: String,
    cwd_path: PathBuf,
    extra_dirs: Vec<PathBuf>,
    provider: ProviderKind,
    acp_agent_id: Option<String>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: bool,
    fork_from_session_id: Option<String>,
}
