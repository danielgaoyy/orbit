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
use crate::side_context::build_warm_side_turn_prompt;

mod context;
mod history;
mod stream;
mod worker_pool;

use stream::SideTurnStream;

const SIDE_TURN_IDLE_TIMEOUT: Duration = DEFAULT_SIDE_TURN_IDLE_TIMEOUT;
const SIDE_TURN_MAX_TIMEOUT: Duration = DEFAULT_SIDE_TURN_MAX_TIMEOUT;

fn normalize_account_slot_id(slot_id: Option<&str>) -> Option<String> {
    slot_id
        .map(str::trim)
        .filter(|s| !s.is_empty() && *s != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID)
        .map(ToOwned::to_owned)
}

fn sorted_env_pairs(env: &HashMap<String, String>) -> Vec<(String, String)> {
    let mut pairs: Vec<(String, String)> =
        env.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
    pairs.sort();
    pairs
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct WarmWorkerKey {
    provider: ProviderKind,
    acp_agent_id: Option<String>,
    /// Normalized active account slot ID (`None` for the default OS account, `Some(id)` for an
    /// isolated slot), guaranteeing `/btw` workers never cross-contaminate credentials.
    account_slot_id: Option<String>,
    /// Deterministic sorted snapshot of `slot_env_for` overrides for this worker.
    account_env: Vec<(String, String)>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: bool,
    cwd: PathBuf,
    sandbox_tier: orbit_shim::sandbox::SideSandboxTier,
    /// Only included when `sandbox_tier == SideSandboxTier::None` so parent mode changes don't
    /// unnecessarily churn warm OS-sandboxed workers.
    fallback_parent_mode: Option<SessionMode>,
}

/// Pool key for shared Codex `/btw` app-servers: strictly isolated by `(account_slot_id, exe)`.
type CodexSidePoolKey = (Option<String>, PathBuf);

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
    /// Account-slot-isolated pool of warm Codex `app-server` multiplexers keyed by
    /// `(normalized_account_slot_id, executable_path)`.
    shared_codex: RwLock<HashMap<CodexSidePoolKey, Arc<SharedCodexSideServer>>>,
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
            shared_codex: RwLock::new(HashMap::new()),
            shared_codex_init: AsyncMutex::new(()),
            in_flight: Mutex::new(HashMap::new()),
        });
        Self::spawn_idle_reaper(Arc::downgrade(&mgr));
        mgr.spawn_account_invalidation_listener();
        mgr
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

        let preparation_error = |error| SideAskFailure {
            scope_key: target.scope_key.clone(),
            side_thread_id: String::new(),
            entry_id: initial_entry_id.clone(),
            partial_text: String::new(),
            error,
        };
        let (handle, turn_lock, _, warm_reused) = self
            .get_or_spawn_worker(&target, params.force_fresh_fork)
            .await
            .map_err(preparation_error)?;

        // A preceding turn may finish while we wait. Read its committed cursor only
        // after acquiring the worker, and never reuse a replacement worker's history.
        let _turn_guard = turn_lock.lock().await;
        let (prev_synced_seq, is_first_turn_on_worker) = {
            let pool = self.sessions.lock().await;
            let entry = pool
                .get(&target.scope_key)
                .filter(|entry| Arc::ptr_eq(&entry.handle, &handle))
                .ok_or_else(|| {
                    preparation_error("Warm side session closed before accepting turn".into())
                })?;
            (entry.synced_parent_seq, entry.turns_completed == 0)
        };

        // Load prior side-thread entries (for persistence & recovery if worker respawned).
        let now_ms = Utc::now().timestamp_millis();
        let parent_latest_seq = target.parent.as_ref().map(|p| p.latest_seq).unwrap_or(0);

        // A missing parent summary does not turn an agent-scoped question into a draft.
        let (side_thread_id, prior_entries) = self
            .turn_history(target.scope_key.clone(), is_first_turn_on_worker)
            .await;
        let entry_id = initial_entry_id;

        let strategy = handle.meta.strategy;
        let (full_context_block, delta_block, new_synced_seq) = self
            .turn_context(&target, strategy, is_first_turn_on_worker, prev_synced_seq)
            .await;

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
    account_slot_id: Option<String>,
    account_env: HashMap<String, String>,
    account_slot_dir: Option<PathBuf>,
    model: Option<String>,
    effort: Option<ReasoningEffort>,
    fast_mode: bool,
    fork_from_session_id: Option<String>,
}
