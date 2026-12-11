//! Prompt Phase A/B/C dispatch, queue flush, offline dead-shim recovery, and prompt enrichment.

#[allow(unused_imports)]
use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum PendingGateCleanup {
    ClearMemoryOnly,
    ResolveInTimeline,
}

pub(super) struct PreparedUserPromptDispatch {
    pub(super) turn_id: String,
    pub(super) msg_id: String,
    pub(super) visible_text: String,
    pub(super) badges: Vec<PromptBadge>,
    pub(super) tree_oid: Option<String>,
    pub(super) wire_prompt: String,
}

/// Classification of any prior `pending_prompt_dispatches` state under the strict delivery
/// evidence contract (R8-01 / N8-01 / R9-01 / R10-01).
pub(super) enum DeadShimRecoveryOutcome {
    OriginalShimStillAlive,
    ProvablyFailedUnsent,
    RecoveredOfflineAndCommitted { dispatched_after_seq: Option<u64> },
    StillUncertain(String),
}

pub(super) enum PendingDispatchRecovery {
    /// Confirmed delivery proof exists: in-memory `sent` or durable SQLite `state IN ('delivered',
    /// 'sent')`. Daemon-inferred timeline events (e.g. `QuestionRequest`, `AssistantText`) NEVER
    /// qualify as receipt evidence.
    VerifiedDelivered {
        message_id: String,
        intent: Box<UnfinalizedSentPrompt>,
        /// Authoritative `dispatched_after_seq` reported by the surviving shim ledger when
        /// delivery was verified against the shim (R25-02).
        dispatched_after_seq: Option<u64>,
    },
    /// No prior row exists, OR this process deterministically recorded that Phase B failed BEFORE
    /// the receiver acknowledged (`failed_before_send` matches `row.turn_id`). Safe to send once.
    KnownUnsent,
    /// Surviving same-generation shim's `WriteIdempotencyLedger` explicitly reports `InFlight`
    /// for `row.message_id` (write blocked behind backpressure, peer has NOT received it yet).
    /// Retries keep `'prepared'` intact and re-enter Phase B with the original `(turn_id,
    /// message_id)` so `write_stdin_line_confirmed_idempotent` attaches to the existing `InFlight`
    /// waiter without writing a duplicate byte (R24-02).
    InFlightAttachToShim { turn_id: String },
    /// An unverified `'prepared'` (or legacy `'pending'` / `'dispatched'`) row survived a restart
    /// or timed out with zero delivery evidence. Must NOT fabricate `UserPrompt`, delete the queue
    /// item, or blindly re-send.
    UncertainAfterRestart { turn_id: String, state: String },
}

/// Three-state verdict produced by the single shared shim-reconciliation predicate used across
/// BOTH cold reattach boot (`spawn_and_wire_driver_locked`) AND online retry
/// (`classify_pending_dispatch`) (R17-02 / R17-03 / R18-02 / R18-05).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ShimPendingDispatchVerdict {
    /// Same non-empty shim generation explicitly reported `row.message_id` as dispatched.
    VerifiedDeliveredByShim,
    /// Same non-empty shim generation reported authoritative `prompt_tracking == true`,
    /// `row.message_id` is absent from both `AttachAck` and exact query results, no queued
    /// `driver_deferred_prompts` row exists, AND `row.prepared_at_shim_seq` is strictly inside
    /// the non-evicted proof window (`!tracking_truncated || prepared_at_shim_seq > evicted_through_seq`).
    ProvablyUnsentBySameShim,
    /// Cannot prove delivery or non-delivery (mismatched generation, empty/legacy unknown
    /// generation, `prompt_tracking == false`, truncated out of window, or still deferred);
    /// callers MUST preserve the `'prepared'` row untouched!
    Unprovable,
}

pub(super) fn evaluate_pending_dispatch_against_shim(
    row: &orbit_store::StoredPendingPromptDispatch,
    live_shim_generation_id: &str,
    live_shim_instance_id: &str,
    reattach_state: &orbit_shim::ShimReattachState,
    extra_queried_dispatched: &[orbit_shim::DispatchedPromptRecord],
    has_queued_deferred_row: bool,
) -> ShimPendingDispatchVerdict {
    let row_gen = row.shim_generation_id.trim();
    let live_gen = live_shim_generation_id.trim();
    if row_gen.is_empty() || live_gen.is_empty() || row_gen != live_gen {
        return ShimPendingDispatchVerdict::Unprovable;
    }
    // R27-03: Physical shim instance verification — a different physical shim process can NEVER
    // cancel an older shim's `'prepared'` intent with negative absence proof even if logical
    // generation metadata somehow collided!
    let row_inst = row.shim_instance_id.trim();
    let live_inst = live_shim_instance_id.trim();
    let ack_inst = reattach_state
        .shim_instance_id
        .as_deref()
        .map(str::trim)
        .unwrap_or("");
    if !row_inst.is_empty() {
        if live_inst.is_empty()
            || row_inst != live_inst
            || (!ack_inst.is_empty() && ack_inst != row_inst)
        {
            return ShimPendingDispatchVerdict::Unprovable;
        }
    } else if !live_inst.is_empty() && !ack_inst.is_empty() && live_inst != ack_inst {
        return ShimPendingDispatchVerdict::Unprovable;
    }
    if !reattach_state.prompt_tracking {
        return ShimPendingDispatchVerdict::Unprovable;
    }
    if reattach_state
        .dispatched_prompts
        .iter()
        .chain(extra_queried_dispatched.iter())
        .any(|r| r.message_id == row.message_id)
    {
        return ShimPendingDispatchVerdict::VerifiedDeliveredByShim;
    }
    if has_queued_deferred_row {
        return ShimPendingDispatchVerdict::Unprovable;
    }
    let provably_in_window = !reattach_state.tracking_truncated
        || reattach_state
            .evicted_through_seq
            .is_some_and(|ev| row.prepared_at_shim_seq > ev);
    if provably_in_window {
        ShimPendingDispatchVerdict::ProvablyUnsentBySameShim
    } else {
        ShimPendingDispatchVerdict::Unprovable
    }
}

/// Read bounded markdown personal memories from Hermes (`~/.hermes/memories/*.md`) when
/// `share_host_hermes_memory` is enabled on the Personal Router.
pub(super) async fn read_hermes_personal_memories(memories_dir: &Path) -> Option<String> {
    if !memories_dir.is_dir() {
        return None;
    }
    const MAX_TOTAL_BYTES: usize = 4096;
    let mut ordered_paths: Vec<PathBuf> = Vec::new();
    for priority in ["USER.md", "MEMORY.md"] {
        let p = memories_dir.join(priority);
        if p.is_file() {
            ordered_paths.push(p);
        }
    }
    if let Ok(mut entries) = tokio::fs::read_dir(memories_dir).await {
        let mut extras: Vec<PathBuf> = Vec::new();
        while let Ok(Some(entry)) = entries.next_entry().await {
            let p = entry.path();
            if p.is_file()
                && p.extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("md"))
                && !ordered_paths.iter().any(|existing| existing == &p)
            {
                extras.push(p);
            }
        }
        extras.sort();
        ordered_paths.extend(extras);
    }
    if ordered_paths.is_empty() {
        return None;
    }
    let mut out = String::from("<hermes-personal-memory>\n");
    let mut used = 0usize;
    for path in ordered_paths {
        let Ok(raw) = tokio::fs::read_to_string(&path).await else {
            continue;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let fname = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("memory.md");
        let header = format!("## {fname}\n");
        let remaining = MAX_TOTAL_BYTES.saturating_sub(used);
        if remaining <= header.len() + 32 {
            break;
        }
        out.push_str(&header);
        used += header.len();
        let body_budget = MAX_TOTAL_BYTES.saturating_sub(used);
        if trimmed.len() <= body_budget {
            out.push_str(trimmed);
            out.push('\n');
            used += trimmed.len() + 1;
        } else {
            let mut cut = body_budget;
            while cut > 0 && !trimmed.is_char_boundary(cut) {
                cut -= 1;
            }
            out.push_str(&trimmed[..cut]);
            out.push_str("\n…[truncated]\n");
            break;
        }
    }
    if used == 0 {
        return None;
    }
    out.push_str("</hermes-personal-memory>");
    Some(out)
}

impl AgentOrchestrator {
    pub async fn send_prompt(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
    ) -> anyhow::Result<()> {
        self.send_prompt_with_options(
            agent_id,
            prompt,
            None,
            Vec::new(),
            ActiveTurnBehavior::Steer,
            None,
        )
        .await
    }

    pub async fn send_prompt_with_meta(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
    ) -> anyhow::Result<()> {
        self.send_prompt_with_options(
            agent_id,
            prompt,
            display_prompt,
            badges,
            ActiveTurnBehavior::Steer,
            None,
        )
        .await
    }

    pub(super) async fn run_pre_prompt_submit_hook(
        &self,
        agent_id: &str,
        existing_agent: Option<&AgentSummary>,
        mut prompt: String,
    ) -> anyhow::Result<String> {
        if let Some(ag) = existing_agent {
            let hook_outcome = self
                .hooks
                .dispatch_event(
                    orbit_protocol::HookEventKind::PrePromptSubmit,
                    Some(Path::new(&ag.cwd)),
                    Some(ag.provider.slug()),
                    serde_json::json!({
                        "event": "pre_prompt_submit",
                        "agent_id": agent_id,
                        "workspace_id": &ag.workspace_id,
                        "cwd": &ag.cwd,
                        "provider": ag.provider.slug(),
                        "prompt": &prompt,
                    }),
                )
                .await;
            if hook_outcome.decision == orbit_protocol::HookDecision::Block {
                let hook_name = hook_outcome
                    .blocking_hook_name
                    .as_deref()
                    .unwrap_or("lifecycle hook");
                let reason = hook_outcome
                    .reason
                    .as_deref()
                    .unwrap_or("blocked by policy");
                anyhow::bail!("Prompt blocked by hook `{hook_name}`: {reason}");
            }
            if hook_outcome.decision == orbit_protocol::HookDecision::Modify
                && let Some(updated) = hook_outcome.updated_text
            {
                prompt = updated;
            }
        }
        Ok(prompt)
    }

    pub async fn send_prompt_with_options(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        behavior: ActiveTurnBehavior,
        message_id: Option<String>,
    ) -> anyhow::Result<()> {
        self.send_prompt_with_options_with_human_flag(
            agent_id,
            prompt,
            display_prompt,
            badges,
            behavior,
            message_id,
            true,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn send_prompt_with_options_with_human_flag(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        behavior: ActiveTurnBehavior,
        message_id: Option<String>,
        record_human_prompt: bool,
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        let existing_agent = self
            .try_store(move |s| s.get_agent(&aid))
            .await
            .ok()
            .flatten();
        // Server-authoritative non-destructive queueing guard:
        // 1. Option A: Never interrupt or scramble timeline while a human permission/question gate is live.
        // 2. Personal Router: Follow-ups sent while a turn is active queue non-destructively so
        //    Claude Code / Hermes ACP turns are never killed or misattributed even across fast double-texts.
        if matches!(behavior, ActiveTurnBehavior::Steer)
            && let Some(ref ag) = existing_agent
        {
            let awaiting_gate = matches!(ag.status, AgentStatus::AwaitingPermission { .. })
                || self.has_pending_human_gates(agent_id).await;
            let pa_busy = ag.is_personal_router() && ag.status.is_foreground_busy();
            if awaiting_gate || pa_busy {
                return Box::pin(self.enqueue_user_prompt_with_human_flag(
                    agent_id,
                    prompt,
                    display_prompt,
                    badges,
                    message_id,
                    record_human_prompt,
                ))
                .await;
            }
        }
        let checked_prompt = self
            .run_pre_prompt_submit_hook(agent_id, existing_agent.as_ref(), prompt)
            .await?;
        if !matches!(behavior, ActiveTurnBehavior::Interrupt) {
            self.slots.with_existing_state_mut(agent_id, |st| {
                st.suppress_auto_drain = false;
            });
        }
        self.send_prompt_with_options_after_hook(
            agent_id,
            checked_prompt,
            display_prompt,
            badges,
            behavior,
            message_id,
            existing_agent,
            record_human_prompt,
            false,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn send_prompt_with_options_after_hook(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        behavior: ActiveTurnBehavior,
        message_id: Option<String>,
        existing_agent: Option<AgentSummary>,
        record_human_prompt: bool,
        _allow_redeliver_if_persisted: bool,
    ) -> anyhow::Result<()> {
        // Sending a human prompt acknowledges unread attention and unarchives if needed
        if let Some(ref ag) = existing_agent
            && ag.archived_at.is_some()
        {
            let _ = self.unarchive_agent(agent_id).await;
        }
        let is_live = self
            .live_agents
            .read()
            .await
            .get(agent_id)
            .is_some_and(|e| !e.cmd_tx.is_closed());
        let has_pending_gates = self.has_pending_human_gates(agent_id).await;
        // R27-03 / N28-02: When an explicit `message_id` is provided, inspect durable settlement
        // and dead-shim recovery BEFORE calling `get_or_resume_driver` so:
        // 1. Already-settled retries (UserPrompt committed, zero pending dispatch/checkpoint/
        //    unfinalized buffers) short-circuit immediately to `Ok(())` WITHOUT spawning an extra
        //    idle ACP process (`N28-02`);
        // 2. Dead-shim `'prepared'` retries recover offline or fail closed WITHOUT spawning a
        //    second ACP process or duplicating delivery (`R27-03` / `R28-03`).
        if let Some(ref retry_mid) = message_id {
            let aid_chk = agent_id.to_string();
            let mid_chk = retry_mid.clone();
            let (has_up, pre_row_opt, has_cp) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let has_up = s.has_user_prompt_message_id(&aid_chk, &mid_chk)?
                        || (!mid_chk.starts_with("u_q_")
                            && s.has_user_prompt_message_id(&aid_chk, &format!("u_q_{mid_chk}"))?);
                    let row = s.get_pending_prompt_dispatch(&aid_chk, &mid_chk)?;
                    let has_cp = s.get_turn_replay_checkpoint(&aid_chk, &mid_chk)?.is_some();
                    Ok((has_up, row, has_cp))
                })
                .await
                .unwrap_or((false, None, false));
            if has_up && pre_row_opt.is_none() && !has_cp {
                let in_mem_unfinalized = {
                    let tr = self.unfinalized_prompts.read().await;
                    let k = (agent_id.to_string(), retry_mid.clone());
                    tr.sent.contains_key(&k) || tr.awaiting_ack.contains_key(&k)
                };
                if !in_mem_unfinalized {
                    tracing::debug!(
                        agent_id,
                        message_id = %retry_mid,
                        "Short-circuiting retry for already-settled client_message_id without starting driver"
                    );
                    return Ok(());
                }
            }
            if !is_live
                && !has_up
                && let Some(pre_row) = pre_row_opt
                && !pre_row.is_delivered()
            {
                match self
                    .try_recover_dead_shim_pending_prompt_dispatch(agent_id, &pre_row, false, true)
                    .await?
                {
                    DeadShimRecoveryOutcome::RecoveredOfflineAndCommitted { .. } => {
                        return Ok(());
                    }
                    DeadShimRecoveryOutcome::OriginalShimStillAlive
                    | DeadShimRecoveryOutcome::ProvablyFailedUnsent => {}
                    DeadShimRecoveryOutcome::StillUncertain(reason) => {
                        anyhow::bail!(
                            "Prompt `{}` delivery outcome uncertain ({reason}); refusing to fabricate UserPrompt or duplicate send to a new process",
                            pre_row.message_id
                        );
                    }
                }
            }
        }
        let aid_db = agent_id.to_string();
        let handoff_context = self
            .try_store(move |s| -> anyhow::Result<Option<String>> {
                if !has_pending_gates {
                    let _ = s.set_agent_attention(&aid_db, AttentionState::None);
                }
                let _ = s.touch_agent_activity(&aid_db, Utc::now());
                let needs_handoff = !is_live && s.get_persistence_ref(&aid_db)?.is_none();
                Ok(if needs_handoff {
                    Self::build_handoff_context_from_store(s, &aid_db)
                } else {
                    None
                })
            })
            .await?;
        let _ = self.get_or_resume_driver(agent_id).await?;
        self.wait_for_driver_ready(agent_id).await?;
        Box::pin(self.dispatch_user_prompt_with_handoff(
            agent_id,
            prompt,
            display_prompt,
            badges,
            handoff_context,
            behavior,
            message_id,
            record_human_prompt,
            false,
        ))
        .await
    }

    /// Server-authoritative queued follow-up prompt:
    /// - If the agent is foreground-idle (including background-only waiting), dispatches immediately.
    /// - Otherwise persists in SQLite and broadcasts `AgentUpdated` to all connected clients.
    pub async fn enqueue_user_prompt(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        queue_id: Option<String>,
    ) -> anyhow::Result<()> {
        self.enqueue_user_prompt_with_human_flag(
            agent_id,
            prompt,
            display_prompt,
            badges,
            queue_id,
            true,
        )
        .await
    }

    pub(super) async fn enqueue_user_prompt_with_human_flag(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        queue_id: Option<String>,
        record_human_prompt: bool,
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        let ag = self
            .try_store(move |s| -> anyhow::Result<AgentSummary> {
                s.get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))
            })
            .await?;
        let qid = queue_id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("q_{}", Uuid::new_v4().simple()));
        let stable_msg_id = format!("u_q_{qid}");

        let is_busy = ag.status.is_foreground_busy()
            || matches!(ag.status, AgentStatus::AwaitingPermission { .. })
            || self.has_pending_human_gates(agent_id).await;
        if !is_busy {
            return self
                .send_prompt_with_options_with_human_flag(
                    agent_id,
                    prompt,
                    display_prompt,
                    badges,
                    ActiveTurnBehavior::Steer,
                    Some(stable_msg_id),
                    record_human_prompt,
                )
                .await;
        }

        let visible = display_prompt.unwrap_or_else(|| prompt.clone());
        let aid_enq = agent_id.to_string();
        let (saved, store_still_busy) = {
            let queue_lock = self.agent_queue_lock(agent_id).await;
            let _queue_guard = queue_lock.lock().await;
            self.try_store(move |s| -> anyhow::Result<_> {
                let saved = s.enqueue_agent_prompt_with_human_flag(
                    &aid_enq,
                    &qid,
                    &prompt,
                    &visible,
                    &badges,
                    record_human_prompt,
                )?;
                let busy = s.get_agent(&aid_enq)?.is_some_and(|cur| {
                    cur.status.is_foreground_busy()
                        || matches!(cur.status, AgentStatus::AwaitingPermission { .. })
                });
                Ok((saved, busy))
            })
            .await?
        };

        // Re-check status after persisting to close the lost-wakeup race where the agent
        // became foreground-idle between our initial check and SQLite insert.
        let still_busy = store_still_busy || self.has_pending_human_gates(agent_id).await;
        if !still_busy {
            let aid_take = agent_id.to_string();
            let qid_take = saved.queue_id.clone();
            let (taken, updated_opt) = {
                let queue_lock = self.agent_queue_lock(agent_id).await;
                let _queue_guard = queue_lock.lock().await;
                self.try_store(move |s| -> anyhow::Result<_> {
                    let item = s.take_queued_prompt(&aid_take, &qid_take)?;
                    let updated = s.get_agent(&aid_take).ok().flatten();
                    Ok((item, updated))
                })
                .await?
            };
            if let Some(updated) = updated_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
            if let Some(item) = taken {
                // `enqueue_agent_prompt_with_human_flag` already recorded `last_human_prompt_at`
                // atomically when persisting the queue entry; do not double-advance on immediate drain.
                return self
                    .send_prompt_with_options_with_human_flag(
                        agent_id,
                        item.wire_prompt,
                        Some(item.display_prompt),
                        item.badges,
                        ActiveTurnBehavior::Steer,
                        Some(format!("u_q_{}", item.queue_id)),
                        false,
                    )
                    .await;
            }
            return Ok(());
        }

        let aid_upd = agent_id.to_string();
        if let Ok(Some(updated)) = self.try_store(move |s| s.get_agent(&aid_upd)).await {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    /// Reconciles an unverified `'prepared'` row whose original physical shim (`row.shim_generation_id`
    /// / `row.shim_instance_id`) is not currently live (R27-03):
    /// - If the socket still actively responds `Unknown` (fault still injected!), refuses to bypass
    ///   it and returns `StillUncertain`;
    /// - If the original physical shim is STILL ALIVE (`shim_instance_id == row.shim_instance_id`),
    ///   returns `OriginalShimStillAlive` so callers reattach to it normally;
    /// - If the original physical shim is CONFIRMED DEAD AND we have BOTH its verified
    ///   `ShimExitLedgerSnapshot` proving `Delivered { dispatched_after_seq: Some(dseq) }` AND any
    ///   unconfirmed preserved attribution journal frames covering `(confirmed_cursor + 1)..=latest_seq`,
    ///   replays the preserved frames locally through the exact provider actor (0 child processes
    ///   spawned, 0 duplicate deliveries!), commits `UserPrompt` + original reply in chronological
    ///   order, cleans up the journal + exit ledger, and returns `RecoveredOfflineAndCommitted`;
    /// - If delivery remains ambiguous (missing/unverified exit ledger or missing frame range),
    ///   keeps `'prepared'` + preserved journals intact and returns `StillUncertain` (0 duplicate
    ///   sends to any second ACP process!).
    async fn cancel_pending_prompt_dispatch_if_not_deferred(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
    ) -> bool {
        let aid_c = agent_id.to_string();
        let mid_c = message_id.to_string();
        let tid_c = turn_id.to_string();
        self.try_store(move |s| -> anyhow::Result<bool> {
            let deferred_now = s
                .list_driver_deferred_prompts(&aid_c)
                .unwrap_or_default()
                .iter()
                .any(|d| d.message_id == mid_c);
            if deferred_now {
                return Ok(false);
            }
            Ok(s.cancel_unsent_prompt_dispatch(&aid_c, &mid_c, &tid_c)?)
        })
        .await
        .unwrap_or(false)
    }

    async fn abort_and_cancel_unsent_prompt(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
    ) {
        {
            let mut tracker = self.unfinalized_prompts.write().await;
            tracker.abort_awaiting_ack(agent_id, message_id, true);
        }
        let aid_del = agent_id.to_string();
        let mid_del = message_id.to_string();
        let tid_del = turn_id.to_string();
        if self
            .try_store(move |s| -> anyhow::Result<bool> {
                Ok(s.cancel_unsent_prompt_dispatch(&aid_del, &mid_del, &tid_del)?)
            })
            .await
            .is_ok()
        {
            self.unfinalized_prompts
                .write()
                .await
                .clear_failed_before_send(agent_id, message_id);
        }
    }

    pub(super) fn try_recover_dead_shim_pending_prompt_dispatch<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
        row: &'a orbit_store::StoredPendingPromptDispatch,
        another_driver_live: bool,
        commit_phase_c: bool,
    ) -> std::pin::Pin<
        Box<dyn std::future::Future<Output = anyhow::Result<DeadShimRecoveryOutcome>> + Send + 'a>,
    > {
        Box::pin(async move {
            let row_gen = row.shim_generation_id.trim();
            let row_inst = row.shim_instance_id.trim();
            let spill_dir = self.spill_dir();
            // R28-04: Resolve authoritative physical `shim_instance_id` from SQLite BEFORE
            // filtering journals so a missing/empty `shim_instance_id` journal header can NEVER
            // bypass physical identity verification when an authoritative instance ID is known!
            let db_same_gen_inst = if !row_inst.is_empty() {
                row_inst.to_string()
            } else {
                let aid_i = agent_id.to_string();
                let rgen_i = row_gen.to_string();
                self.try_store(move |s| -> anyhow::Result<String> {
                    let (_, cur_gen) = s.ensure_agent_shim_generation(&aid_i, "")?;
                    if !rgen_i.is_empty() && cur_gen == rgen_i {
                        Ok(s.get_agent_shim_instance_id(&aid_i))
                    } else {
                        Ok(String::new())
                    }
                })
                .await
                .unwrap_or_default()
            };
            let raw_journals: Vec<orbit_providers::driver::InspectedAttributionJournal> =
                if !row_gen.is_empty() {
                    let prefix = pending_attribution_journal_prefix(agent_id, row_gen);
                    orbit_providers::driver::list_attribution_journals(&spill_dir, &prefix)
                        .into_iter()
                        .filter(|j| {
                            j.header.agent_id == agent_id && j.header.shim_generation_id == row_gen
                        })
                        .collect()
                } else {
                    Vec::new()
                };
            let effective_inst_id = if !db_same_gen_inst.trim().is_empty() {
                db_same_gen_inst.trim().to_string()
            } else {
                raw_journals
                    .iter()
                    .find_map(|j| j.header.shim_instance_id.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("")
                    .to_string()
            };
            // R28-04: Whenever `effective_inst_id` is non-empty, REQUIRE every accepted journal to
            // carry an identical NON-EMPTY `header.shim_instance_id`!
            let journals: Vec<orbit_providers::driver::InspectedAttributionJournal> = raw_journals
                .into_iter()
                .filter(|j| {
                    let j_inst = j
                        .header
                        .shim_instance_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty());
                    if !effective_inst_id.is_empty() {
                        j_inst == Some(effective_inst_id.as_str())
                    } else {
                        j_inst.is_none()
                    }
                })
                .collect();
            let preserved_frame_count: usize = journals.iter().map(|j| j.frame_count).sum();

            let sock_opt = self.shim_socket_path("a", agent_id).ok();
            if !another_driver_live
                && let Some(ref sock) = sock_opt
                && sock.exists()
            {
                // Probe live socket first: NEVER bypass an active `Unknown` fault or abandon a still-
                // living original physical shim!
                if let Ok(Ok(wres)) = tokio::time::timeout(
                    Duration::from_millis(600),
                    orbit_shim::ShimClient::query_write_status(
                        sock,
                        std::slice::from_ref(&row.message_id),
                    ),
                )
                .await
                    && wres.supported
                {
                    let resp_inst = wres
                        .shim_instance_id
                        .as_deref()
                        .map(str::trim)
                        .unwrap_or("");
                    let status = wres
                        .entries
                        .iter()
                        .find(|e| e.idempotency_key == row.message_id)
                        .map(|e| &e.status);
                    if matches!(status, Some(orbit_shim::ShimWriteStatus::Unknown)) {
                        return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                            "write ledger query returned Unknown; preserved {preserved_frame_count} frame(s) on disk"
                        )));
                    }
                    if !effective_inst_id.is_empty() && resp_inst == effective_inst_id {
                        return Ok(DeadShimRecoveryOutcome::OriginalShimStillAlive);
                    }
                    if effective_inst_id.is_empty() && !resp_inst.is_empty() {
                        return Ok(DeadShimRecoveryOutcome::OriginalShimStillAlive);
                    }
                } else if effective_inst_id.is_empty()
                    && (probe_existing_shim(sock).await || orbit_shim::is_recorded_shim_alive(sock))
                {
                    return Ok(DeadShimRecoveryOutcome::OriginalShimStillAlive);
                }
            }

            if effective_inst_id.is_empty() {
                return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                    "missing physical shim_instance_id for old generation `{row_gen}`; preserved {preserved_frame_count} frame(s) on disk"
                )));
            }

            // Collect candidate exit-ledger paths (written strictly after original child exit).
            let mut ledger_paths: Vec<PathBuf> = Vec::new();
            for j in &journals {
                if let Some(ref p) = j.header.exit_ledger_path {
                    let pb = PathBuf::from(p);
                    if !ledger_paths.contains(&pb) {
                        ledger_paths.push(pb);
                    }
                }
            }
            let home_ledger =
                orbit_shim::exit_ledger_file_path(&self.home_dir.join("shims"), &effective_inst_id);
            if !ledger_paths.contains(&home_ledger) {
                ledger_paths.push(home_ledger);
            }
            if let Some(parent) = sock_opt.as_ref().and_then(|s| s.parent()) {
                let sock_ledger = orbit_shim::exit_ledger_file_path(parent, &effective_inst_id);
                if !ledger_paths.contains(&sock_ledger) {
                    ledger_paths.push(sock_ledger);
                }
            }

            let mut verified_ledger: Option<(PathBuf, orbit_shim::ShimExitLedgerSnapshot)> = None;
            for lp in &ledger_paths {
                if let Some(snap) = orbit_shim::read_verified_exit_ledger(lp, &effective_inst_id) {
                    verified_ledger = Some((lp.clone(), snap));
                    break;
                }
            }
            let Some((_matched_ledger_path, exit_snap)) = verified_ledger else {
                return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                    "original shim `{effective_inst_id}` exited without an authoritative exit ledger; preserved {preserved_frame_count} frame(s) on disk"
                )));
            };

            let write_status = exit_snap
                .write_entries
                .iter()
                .find(|e| e.idempotency_key == row.message_id)
                .map(|e| e.status.clone())
                .or_else(|| {
                    exit_snap
                        .dispatched_prompts
                        .iter()
                        .find(|r| r.message_id == row.message_id)
                        .map(|r| orbit_shim::ShimWriteStatus::Delivered {
                            meta: None,
                            dispatched_after_seq: Some(r.dispatched_after_seq),
                            dispatched_completed_after_seq: None,
                        })
                });

            match write_status {
                Some(orbit_shim::ShimWriteStatus::Failed { .. }) => {
                    let has_frames_after_prep = journals
                        .iter()
                        .any(|j| j.max_seq.is_some_and(|ms| ms > row.prepared_at_shim_seq));
                    if !has_frames_after_prep
                        && self
                            .cancel_pending_prompt_dispatch_if_not_deferred(
                                agent_id,
                                &row.message_id,
                                &row.turn_id,
                            )
                            .await
                    {
                        for lp in &ledger_paths {
                            orbit_shim::remove_exit_ledger(lp);
                        }
                        return Ok(DeadShimRecoveryOutcome::ProvablyFailedUnsent);
                    }
                    Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                        "original shim `{effective_inst_id}` failed write but preserved frames remain"
                    )))
                }
                Some(orbit_shim::ShimWriteStatus::Delivered {
                    dispatched_after_seq: Some(dseq),
                    ..
                }) => {
                    // Determine the true confirmed cursor for `row_gen`.
                    let aid_cur = agent_id.to_string();
                    let rgen_cur = row_gen.to_string();
                    let rtid_cur = row.turn_id.clone();
                    let row_prep = row.prepared_at_shim_seq;
                    let (
                        summary,
                        resume_ref,
                        confirmed_cursor,
                        prior_settled_tid,
                        same_active_gen,
                        persisted_conflict_gaps,
                    ) = self
                        .try_store(move |s| -> anyhow::Result<_> {
                            let summary = s
                                .get_agent(&aid_cur)?
                                .ok_or_else(|| anyhow::anyhow!("agent `{aid_cur}` not found"))?;
                            let resume_ref = s.get_persistence_ref(&aid_cur)?;
                            let (cur_opt, cur_gen) =
                                s.ensure_agent_shim_generation(&aid_cur, "")?;
                            let same_gen = !rgen_cur.is_empty() && cur_gen == rgen_cur;
                            let confirmed = if same_gen {
                                cur_opt.unwrap_or(row_prep)
                            } else {
                                row_prep
                            };
                            let mut excl = std::collections::HashSet::new();
                            excl.insert(rtid_cur.clone());
                            let prior_tid = s.latest_committed_turn_id_excluding(&aid_cur, &excl);
                            let conflict_gaps: Vec<orbit_store::StoredTurnFrameGap> = s
                                .list_unrecovered_turn_frame_gaps(&aid_cur)
                                .unwrap_or_default()
                                .into_iter()
                                .filter(|g| g.turn_id == rtid_cur && g.is_conflict_gap())
                                .collect();
                            Ok((
                                summary,
                                resume_ref,
                                confirmed,
                                prior_tid,
                                same_gen,
                                conflict_gaps,
                            ))
                        })
                        .await?;

                    // R28-03 / N28-01 / R30-01 Pass 1 (O(k)-RAM streaming integrity verification):
                    // BEFORE promoting `'prepared'` to `'delivered'` or removing any recovery
                    // evidence, stream all verified journals via
                    // `verify_attribution_journals_full_range_with_digests` to verify EVERY integer
                    // sequence number in `(confirmed_cursor + 1)..=exit_snap.latest_seq` has zero
                    // head/internal/tail holes, zero conflicting duplicates, zero out-of-bounds
                    // frames, AND satisfies any persisted conflict frame digests (`R30-01`).
                    let mut preserved_uncertain: Vec<
                        orbit_providers::driver::UncertainPromptDispatch,
                    > = Vec::new();
                    let mut journal_paths: Vec<PathBuf> = Vec::with_capacity(journals.len());
                    for j in &journals {
                        if j.has_conflict {
                            return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                "original shim `{effective_inst_id}` journal `{}` contains conflicting frames at seq {:?}",
                                j.path.display(),
                                j.conflict_seq
                            )));
                        }
                        if let Some(ref ep) = j.exit_preserved {
                            for u in &ep.uncertain_prompts {
                                if !preserved_uncertain.iter().any(|x| x.turn_id == u.turn_id) {
                                    preserved_uncertain.push(u.clone());
                                }
                            }
                        }
                        journal_paths.push(j.path.clone());
                    }

                    let offline_probe_seqs: std::collections::HashSet<u64> =
                        persisted_conflict_gaps
                            .iter()
                            .filter(|g| {
                                g.shim_generation_id == row_gen
                                    && g.shim_instance_id.trim() == effective_inst_id
                            })
                            .map(|g| g.gap_start_seq)
                            .collect();

                    // R29-05 / R30-01: Run Pass-1 verification unconditionally whenever either
                    // frames are required (`exit_snap.latest_seq > confirmed_cursor`) OR any
                    // matched journals exist, strictly enforcing `frame_seq <= exit_snap.latest_seq`
                    // and persisted conflict digest constraints!
                    let (expected_stream_frames, offline_observed_digests) = if exit_snap.latest_seq
                        > confirmed_cursor
                        || !journal_paths.is_empty()
                    {
                        let verify_paths = journal_paths.clone();
                        let from_s = confirmed_cursor.saturating_add(1);
                        let through_s = exit_snap.latest_seq;
                        let probes = offline_probe_seqs.clone();
                        match tokio::task::spawn_blocking(move || {
                                orbit_providers::driver::verify_attribution_journals_full_range_with_digests(
                                    &verify_paths,
                                    from_s,
                                    through_s,
                                    &probes,
                                )
                            })
                            .await
                            {
                                Ok(Ok(res)) => res,
                                Ok(Err(err)) => {
                                    return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                        "original shim `{effective_inst_id}` confirmed Delivered (after_seq={dseq}) but offline journal verification failed: {err}"
                                    )));
                                }
                                Err(err) => {
                                    return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                        "original shim `{effective_inst_id}` offline journal verification task failed: {err}"
                                    )));
                                }
                            }
                    } else {
                        (0, HashMap::new())
                    };
                    for cg in &persisted_conflict_gaps {
                        if cg.shim_generation_id == row_gen
                            && cg.shim_instance_id.trim() == effective_inst_id
                        {
                            let ok = offline_observed_digests
                                .get(&cg.gap_start_seq)
                                .is_some_and(|hex| cg.digest_satisfies(hex, false));
                            if !ok {
                                return Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                                    "original shim `{effective_inst_id}` offline journal failed persisted conflict digest check at seq {}",
                                    cg.gap_start_seq
                                )));
                            }
                        }
                    }

                    // Ensure `row` itself is present in `preserved_uncertain`.
                    if !preserved_uncertain
                        .iter()
                        .any(|u| u.message_id.as_deref() == Some(row.message_id.as_str()))
                    {
                        preserved_uncertain.push(
                            orbit_providers::driver::UncertainPromptDispatch {
                                turn_id: row.turn_id.clone(),
                                message_id: Some(row.message_id.clone()),
                                prompt: row.visible_text.clone(),
                                message_ids: Vec::new(),
                                rpc_key: None,
                                rpc_u64: None,
                                is_mid_turn_inject: false,
                                codex_next_had_plan_collab: false,
                            },
                        );
                    }

                    // Pass 2 (O(k)-RAM streaming replay): ONLY after Pass 1 confirmed 100%
                    // contiguous, conflict-free coverage do we promote to `'delivered'` and stream
                    // frames through the exact read-only provider actor via bounded channel (cap 64)
                    // without ever materializing all frames in RAM!
                    let aid_del = agent_id.to_string();
                    let mid_del = row.message_id.clone();
                    let tid_del = row.turn_id.clone();
                    self.try_store(move |s| -> anyhow::Result<()> {
                        s.mark_pending_prompt_dispatch_delivered(&aid_del, &mid_del)?;
                        let _ = s.mark_driver_deferred_prompt_activated(
                            &aid_del,
                            Some(&mid_del),
                            &tid_del,
                        );
                        Ok(())
                    })
                    .await?;
                    {
                        let mut delivered_row = row.clone();
                        delivered_row.state = "delivered".to_string();
                        let mut tracker = self.unfinalized_prompts.write().await;
                        tracker.hydrate_reattached_turn(
                            agent_id,
                            None,
                            prior_settled_tid.as_deref(),
                            &[(delivered_row, Vec::new())],
                            &spill_dir,
                        );
                    }

                    let saved_live_turn_for_other_driver = if another_driver_live {
                        self.unfinalized_prompts
                            .read()
                            .await
                            .current_live_turn_by_agent
                            .get(agent_id)
                            .cloned()
                    } else {
                        None
                    };
                    let mut highest_boundary = confirmed_cursor;
                    let mut saw_offline_exit = false;
                    if expected_stream_frames > 0 {
                        let (offline_client, frame_feeder_tx) =
                            orbit_shim::ShimClient::from_offline_replay_stream(
                                confirmed_cursor.saturating_add(1),
                                exit_snap.latest_seq,
                                exit_snap.dispatched_prompts.clone(),
                                exit_snap.write_entries.clone(),
                                Some(effective_inst_id.clone()),
                            );
                        let feed_paths = journal_paths.clone();
                        let feed_exit_code = exit_snap.exit_code;
                        let feed_exit_seq_cap = exit_snap.latest_seq;
                        let feed_handle = tokio::task::spawn_blocking(
                            move || -> Result<(), String> {
                                // R29-05: Pass 2 strictly enforces the exact same authoritative
                                // upper watermark `exit_snap.latest_seq` as Pass 1!
                                let mut stream =
                                    orbit_providers::driver::AttributionJournalKWayStream::open_bounded(
                                        &feed_paths,
                                        confirmed_cursor,
                                        Some(feed_exit_seq_cap),
                                    )?;
                                let mut saw_exited_frame = false;
                                while let orbit_providers::driver::ReplayPopOutcome::Frame(frame) =
                                    stream.next_frame()?
                                {
                                    if let Some(fseq) = frame.seq()
                                        && fseq > feed_exit_seq_cap
                                    {
                                        return Err(format!(
                                            "out-of-bounds frame seq {fseq} exceeds authoritative exit watermark {feed_exit_seq_cap}"
                                        ));
                                    }
                                    if matches!(frame, orbit_shim::ShimFrame::Exited { .. }) {
                                        saw_exited_frame = true;
                                    }
                                    if frame_feeder_tx.blocking_send(frame).is_err() {
                                        return Ok(());
                                    }
                                }
                                if !saw_exited_frame {
                                    let _ = frame_feeder_tx.blocking_send(
                                        orbit_shim::ShimFrame::Exited {
                                            code: feed_exit_code,
                                        },
                                    );
                                }
                                Ok(())
                            },
                        );
                        let acp_spec = if summary.provider == ProviderKind::Acp {
                            summary.acp_agent_id.as_deref().and_then(|id| {
                                orbit_providers::get_acp_agent_spec(&self.home_dir, id)
                            })
                        } else {
                            None
                        };
                        let offline_gen = self.current_generation(agent_id).await;
                        let aid_off_rpc = summary.agent_id.clone();
                        let sgen_off_rpc = row.shim_generation_id.clone();
                        let sinst_off_rpc = row.shim_instance_id.clone();
                        let (
                            offline_rpc_bindings,
                            offline_pending_control_ops,
                            offline_rpc_watermark,
                        ): (
                            Vec<orbit_providers::driver::PersistedRpcBinding>,
                            Vec<orbit_providers::driver::PersistedControlOpItem>,
                            Option<i64>,
                        ) = self
                            .with_store(move |s| {
                                let bindings = s
                                    .list_shim_rpc_bindings(
                                        &aid_off_rpc,
                                        &sgen_off_rpc,
                                        &sinst_off_rpc,
                                    )
                                    .into_iter()
                                    .map(stored_rpc_binding_to_driver)
                                    .collect();
                                let pending_ops = s
                                    .list_pending_shim_control_operations(
                                        &aid_off_rpc,
                                        &sgen_off_rpc,
                                        &sinst_off_rpc,
                                    )
                                    .into_iter()
                                    .map(stored_control_op_to_driver)
                                    .collect();
                                let wm = s.get_shim_rpc_id_watermark(
                                    &aid_off_rpc,
                                    &sgen_off_rpc,
                                    &sinst_off_rpc,
                                );
                                (bindings, pending_ops, wm)
                            })
                            .await
                            .unwrap_or_default();
                        let offline_rpc_store =
                            Some(orbit_providers::driver::RpcBindingStoreHandle::new(
                                Arc::new(OrbitStoreRpcBindingAdapter {
                                    store: Arc::clone(&self.store),
                                    agent_id: summary.agent_id.clone(),
                                }),
                            ));
                        let dummy_sock = self
                            .home_dir
                            .join("shims")
                            .join(format!("offline_replay_{}.sock", Uuid::new_v4().simple()));
                        let mut handle = Box::pin(spawn_provider_session(SessionLaunchConfig {
                            sandbox: None,
                            egress_proxy_url: None,
                            agent_id: summary.agent_id.clone(),
                            provider: summary.provider,
                            executable: PathBuf::from("true"),
                            orbit_exe: self.effective_orbit_exe(),
                            shim_socket: dummy_sock,
                            runtime_dir: self.claude_runtime_dir(),
                            cwd: PathBuf::from(&summary.cwd),
                            extra_dirs: Vec::new(),
                            attachments_dir: None,
                            model: summary.model.clone(),
                            effort: summary.effort,
                            fast_mode: summary.fast_mode,
                            mode: summary.mode.clone(),
                            resume_session_id: resume_ref.or_else(|| Some("offline_replay".into())),
                            fork_from_session_id: None,
                            native_fork_only: false,
                            mcp_spec: None,
                            system_prompt_append: None,
                            extra_env: HashMap::new(),
                            reattach_existing_shim: true,
                            shim_after_seq: Some(confirmed_cursor),
                            shim_seq_tracker: Arc::new(AtomicU64::new(confirmed_cursor)),
                            persisted_active_turn_id: None,
                            persisted_turn_step_seq: 0,
                            persisted_open_assistant_segments: Vec::new(),
                            persisted_deferred_prompts: Vec::new(),
                            persisted_settled_turn_ids: std::collections::HashSet::new(),
                            persisted_reattach_state:
                                orbit_providers::driver::ReattachPersistenceContext {
                                    extra_dispatched_prompts: exit_snap.dispatched_prompts,
                                    in_flight_prompts: preserved_uncertain,
                                    shim_generation_id: row.shim_generation_id.clone(),
                                    offline_replay_shim: Some(
                                        orbit_providers::driver::OfflineReplayShimSlot::new(
                                            offline_client,
                                        ),
                                    ),
                                    persisted_rpc_bindings: offline_rpc_bindings,
                                    persisted_pending_control_ops: offline_pending_control_ops,
                                    persisted_rpc_id_watermark: offline_rpc_watermark,
                                    rpc_binding_store: offline_rpc_store,
                                    ..Default::default()
                                },
                            fallback_handoff_context: None,
                            persisted_running_bg_tasks: Vec::new(),
                            persisted_bg_wait: false,
                            persisted_initializing: false,
                            acp_agent_id: summary.acp_agent_id.clone(),
                            acp_spec,
                        }))
                        .await
                        .map_err(|e| {
                            anyhow::anyhow!("offline exit-journal replay boot failed: {e}")
                        })?;

                        let mut stream_buf = StreamingEventBuffer::default();
                        let mut cur_fseq = confirmed_cursor;
                        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
                        while tokio::time::Instant::now() < deadline {
                            let rem =
                                deadline.saturating_duration_since(tokio::time::Instant::now());
                            match tokio::time::timeout(rem, handle.evt_rx.recv()).await {
                                Ok(Some(evt)) => {
                                    let is_exit = matches!(evt, DriverEvent::Exited { .. });
                                    if is_exit {
                                        saw_offline_exit = true;
                                    }
                                    match stream_buf.push(evt, cur_fseq) {
                                        StreamPushOutcome::ShimBegin(s) => cur_fseq = s,
                                        StreamPushOutcome::Buffered => {}
                                        StreamPushOutcome::ShimBoundary(s) => {
                                            cur_fseq = cur_fseq.max(s);
                                            highest_boundary = highest_boundary.max(s);
                                            let to_mirror = {
                                                let mut tr = self.unfinalized_prompts.write().await;
                                                tr.stamp_unstamped_shim_frame(
                                                    &spill_dir, agent_id, s, row_gen,
                                                )
                                            };
                                            for (mid_fb, tid_fb, req_count, recs) in to_mirror {
                                                let aid_fb = agent_id.to_string();
                                                let _ = self
                                                    .try_store(move |st| {
                                                        st.persist_turn_replay_tail_fallback(
                                                            &aid_fb, &mid_fb, &tid_fb, req_count,
                                                            &recs,
                                                        )
                                                    })
                                                    .await;
                                            }
                                        }
                                        StreamPushOutcome::FlushAndIngest {
                                            flushed,
                                            flushed_shim_seq,
                                            flushed_source_seq,
                                            current,
                                            after_current_shim_seq,
                                            current_source_seq,
                                        } => {
                                            if let Some(prev) = flushed {
                                                let skip_prev =
                                                    matches!(*prev, DriverEvent::Exited { .. })
                                                        || (another_driver_live
                                                            && matches!(
                                                                *prev,
                                                                DriverEvent::StatusChanged(_)
                                                            ));
                                                if !skip_prev {
                                                    let _ = Box::pin(
                                                    self.ingest_driver_event_checked_with_shim_source(
                                                        agent_id,
                                                        offline_gen,
                                                        *prev,
                                                        flushed_source_seq.max(flushed_shim_seq),
                                                        row_gen,
                                                    ),
                                                )
                                                .await;
                                                    highest_boundary =
                                                        highest_boundary.max(flushed_shim_seq);
                                                }
                                            }
                                            let skip_curr =
                                                matches!(*current, DriverEvent::Exited { .. })
                                                    || (another_driver_live
                                                        && matches!(
                                                            *current,
                                                            DriverEvent::StatusChanged(_)
                                                        ));
                                            if !skip_curr {
                                                let _ = Box::pin(
                                                self.ingest_driver_event_checked_with_shim_source(
                                                    agent_id,
                                                    offline_gen,
                                                    *current,
                                                    current_source_seq.max(after_current_shim_seq),
                                                    row_gen,
                                                ),
                                            )
                                            .await;
                                                highest_boundary =
                                                    highest_boundary.max(after_current_shim_seq);
                                            }
                                        }
                                    }
                                    if is_exit {
                                        break;
                                    }
                                }
                                Ok(None) | Err(_) => break,
                            }
                        }
                        let (maybe_pending, pseq, psrc) = stream_buf.take();
                        if let Some(pending) = maybe_pending {
                            let skip_pending = matches!(pending, DriverEvent::Exited { .. })
                                || (another_driver_live
                                    && matches!(pending, DriverEvent::StatusChanged(_)));
                            if !skip_pending {
                                let _ =
                                    Box::pin(self.ingest_driver_event_checked_with_shim_source(
                                        agent_id,
                                        offline_gen,
                                        pending,
                                        psrc.max(pseq),
                                        row_gen,
                                    ))
                                    .await;
                                highest_boundary = highest_boundary.max(pseq);
                            }
                        }
                        let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
                        if let Ok(Err(feed_err)) = feed_handle.await {
                            anyhow::bail!(
                                "offline exit-journal stream failed during replay: {feed_err}"
                            );
                        }
                        if highest_boundary > exit_snap.latest_seq {
                            anyhow::bail!(
                                "offline exit-journal replay boundary {highest_boundary} exceeded authoritative exit watermark {}",
                                exit_snap.latest_seq
                            );
                        }
                    }
                    if another_driver_live {
                        let mut tr = self.unfinalized_prompts.write().await;
                        if let Some(saved_tid) = saved_live_turn_for_other_driver {
                            tr.current_live_turn_by_agent
                                .insert(agent_id.to_string(), saved_tid);
                        }
                    }

                    if commit_phase_c {
                        // Phase C: commit `UserPrompt(D)` FIRST, then drain D's buffered reply events,
                        // then finalize C3 in exact chronological order!
                        let aid_c1 = agent_id.to_string();
                        let tid_c1 = row.turn_id.clone();
                        let mid_c1 = row.message_id.clone();
                        let vis_c1 = row.visible_text.clone();
                        let badges_c1 = row.badges.clone();
                        let tree_c1 = row.tree_oid.clone();
                        let (saved_up, updated_ag) = self
                            .try_store(move |s| -> anyhow::Result<_> {
                                let up_ev = s.append_timeline_event(
                                    &aid_c1,
                                    1,
                                    Some(&tid_c1),
                                    TimelinePayload::UserPrompt {
                                        message_id: mid_c1,
                                        text: vis_c1,
                                        badges: badges_c1,
                                    },
                                )?;
                                if let Some(ref tree) = tree_c1 {
                                    let _ = s.save_turn_checkpoint(
                                        &aid_c1,
                                        up_ev.seq,
                                        Some(&tid_c1),
                                        tree,
                                    );
                                }
                                let _ = s.mark_agent_read_seq(&aid_c1, Some(up_ev.seq));
                                let ag_opt = s.get_agent(&aid_c1).ok().flatten();
                                Ok((up_ev, ag_opt))
                            })
                            .await?;
                        let _ = self
                            .broadcast_tx
                            .send(DaemonBroadcast::TimelineLive(saved_up));
                        if let Some(ag_upd) = updated_ag {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(ag_upd));
                        }
                        let files_to_delete = self
                            .drain_buffered_events_strict(agent_id, &row.message_id)
                            .await?;
                        let _ = self
                            .finalize_prompt_phase_c3(
                                agent_id,
                                None,
                                &row.message_id,
                                &row.turn_id,
                                files_to_delete,
                                None,
                            )
                            .await?;
                        // After draining D's buffered `Idle` / assistant messages, restore the true
                        // physical status (`Closed`) when the dead shim had exited cleanly and no
                        // newer driver is live.
                        if !another_driver_live && saw_offline_exit {
                            let aid_cl = agent_id.to_string();
                            if let Ok(Some(closed_ag)) = self
                                .try_store(move |s| -> anyhow::Result<Option<AgentSummary>> {
                                    s.update_agent_status(&aid_cl, &AgentStatus::Closed)?;
                                    Ok(s.get_agent(&aid_cl)?)
                                })
                                .await
                            {
                                let _ = self
                                    .broadcast_tx
                                    .send(DaemonBroadcast::AgentUpdated(closed_ag));
                            }
                        }
                    }
                    if same_active_gen && highest_boundary > confirmed_cursor {
                        if highest_boundary > exit_snap.latest_seq {
                            anyhow::bail!(
                                "refusing to commit offline shim cursor {highest_boundary} above authoritative exit watermark {}",
                                exit_snap.latest_seq
                            );
                        }
                        let aid_adv = agent_id.to_string();
                        let sgen_adv = row.shim_generation_id.clone();
                        let _ = self
                            .try_store(move |s| {
                                s.set_agent_shim_cursor_for_generation(
                                    &aid_adv,
                                    &sgen_adv,
                                    highest_boundary,
                                )
                            })
                            .await;
                    }
                    // Clean up all consumed attribution journals and exit-ledger files (0 leftover!).
                    for j in &journals {
                        let _ = tokio::fs::remove_file(&j.path).await;
                    }
                    for lp in &ledger_paths {
                        orbit_shim::remove_exit_ledger(lp);
                    }
                    Ok(DeadShimRecoveryOutcome::RecoveredOfflineAndCommitted {
                        dispatched_after_seq: Some(dseq),
                    })
                }
                _ => Ok(DeadShimRecoveryOutcome::StillUncertain(format!(
                    "original shim `{effective_inst_id}` exit ledger did not prove delivery with a reliable frame boundary; preserved {preserved_frame_count} frame(s) on disk"
                ))),
            }
        })
    }

    /// Classifies existing dispatch state for `(agent_id, message_id)` under the strict delivery
    /// evidence contract (R8-01 / N8-01 / R10-01):
    /// - `VerifiedDelivered`: ONLY in-memory `sent` OR durable SQLite `state IN ('delivered', 'sent')`.
    ///   Daemon-inferred timeline events (e.g. `QuestionRequest`, `AssistantText`, `ToolCall`)
    ///   NEVER count as receipt evidence!
    /// - `KnownUnsent`: no prior row, OR this process deterministically proved Phase B aborted
    ///   BEFORE receiver acknowledgment (`failed_before_send` matches `row.turn_id`);
    /// - `UncertainAfterRestart`: an unverified `'prepared'` (or legacy `'pending'`/`'dispatched'`)
    ///   row survived a restart or timeout with zero delivery proof.
    pub(super) async fn classify_pending_dispatch(
        self: &Arc<Self>,
        agent_id: &str,
        message_id: &str,
        db_row: Option<orbit_store::StoredPendingPromptDispatch>,
    ) -> anyhow::Result<PendingDispatchRecovery> {
        let key = (agent_id.to_string(), message_id.to_string());
        let (mem_sent, failed_before_tid) = {
            let tracker = self.unfinalized_prompts.read().await;
            (
                tracker.sent.get(&key).cloned(),
                tracker.failed_before_send.get(&key).cloned(),
            )
        };
        if let Some(mem) = mem_sent {
            return Ok(PendingDispatchRecovery::VerifiedDelivered {
                message_id: message_id.to_string(),
                intent: Box::new(mem),
                dispatched_after_seq: None,
            });
        }
        let Some(row) = db_row else {
            return Ok(PendingDispatchRecovery::KnownUnsent);
        };
        if row.is_delivered() {
            return Ok(PendingDispatchRecovery::VerifiedDelivered {
                message_id: row.message_id,
                intent: Box::new(UnfinalizedSentPrompt {
                    turn_id: row.turn_id,
                    visible_text: row.visible_text,
                    badges: row.badges,
                    tree_oid: row.tree_oid,
                    deferred_driver_prompt: None,
                }),
                dispatched_after_seq: None,
            });
        }
        if failed_before_tid.as_deref() == Some(row.turn_id.as_str()) {
            return Ok(PendingDispatchRecovery::KnownUnsent);
        }
        // R17-02 / R17-03 / R18-02 / R18-05: Use the single shared generation-checked predicate
        // (`evaluate_pending_dispatch_against_shim`). ONLY when `row.shim_generation_id` is
        // NON-EMPTY and STRICTLY EQUAL to the live surviving shim's `shim_generation_id` may we
        // reconcile against that shim's prompt log (falling back to exact `query_dispatched_prompts`
        // whenever the 4,096 `AttachAck` snapshot truncated so unacknowledged records beyond 4,096
        // still settle exact-once!). Cross-generation or empty-generation legacy rows ALWAYS remain
        // untouched unless backed by durable SQLite positive evidence.
        let (live_sgen_opt, live_sinst) = {
            let live_guard = self.live_agents.read().await;
            let sgen = live_guard
                .get(agent_id)
                .filter(|e| !e.cmd_tx.is_closed())
                .map(|e| e.shim_generation_id.clone());
            let sinst = self.live_shim_instance_id(agent_id).await;
            (sgen, sinst)
        };
        let same_physical_live_shim = live_sgen_opt.as_ref().is_some_and(|live_sgen| {
            let same_gen = !row.shim_generation_id.trim().is_empty()
                && row.shim_generation_id.trim() == live_sgen.trim();
            let same_inst = row.shim_instance_id.trim().is_empty()
                || (!live_sinst.trim().is_empty()
                    && row.shim_instance_id.trim() == live_sinst.trim());
            same_gen && same_inst
        });
        if let Some(ref live_sgen) = live_sgen_opt
            && same_physical_live_shim
        {
            // R24-02 / R25-01 / R27-03: First consult the surviving shim's non-blocking
            // `WriteIdempotencyLedger` (`QueryWriteStatus`), strictly verifying physical
            // `shim_instance_id` match before acting on negative evidence!
            if let Some(wres) = self
                .query_agent_shim_write_status(agent_id, std::slice::from_ref(&row.message_id))
                .await
                && wres.supported
                && (row.shim_instance_id.trim().is_empty()
                    || wres
                        .shim_instance_id
                        .as_deref()
                        .map(str::trim)
                        .is_none_or(|wi| wi.is_empty() || wi == row.shim_instance_id.trim()))
                && let Some(wstatus) = wres
                    .entries
                    .into_iter()
                    .find(|e| e.idempotency_key == row.message_id)
                    .map(|e| e.status)
            {
                match wstatus {
                    orbit_shim::ShimWriteStatus::InFlight { .. } => {
                        return Ok(PendingDispatchRecovery::InFlightAttachToShim {
                            turn_id: row.turn_id,
                        });
                    }
                    orbit_shim::ShimWriteStatus::Failed { .. } => {
                        if self
                            .cancel_pending_prompt_dispatch_if_not_deferred(
                                agent_id,
                                &row.message_id,
                                &row.turn_id,
                            )
                            .await
                        {
                            return Ok(PendingDispatchRecovery::KnownUnsent);
                        }
                    }
                    orbit_shim::ShimWriteStatus::Delivered {
                        dispatched_after_seq,
                        ..
                    } => {
                        let aid_m = agent_id.to_string();
                        let mid_m = row.message_id.clone();
                        let tid_m = row.turn_id.clone();
                        let promoted = self
                            .try_store(move |s| -> anyhow::Result<()> {
                                s.mark_pending_prompt_dispatch_delivered(&aid_m, &mid_m)?;
                                let _ = s.mark_driver_deferred_prompt_activated(
                                    &aid_m,
                                    Some(&mid_m),
                                    &tid_m,
                                );
                                Ok(())
                            })
                            .await
                            .is_ok();
                        if promoted {
                            self.ack_shim_dispatched_best_effort(
                                agent_id,
                                vec![row.message_id.clone()],
                            )
                            .await;
                        }
                        return Ok(PendingDispatchRecovery::VerifiedDelivered {
                            message_id: row.message_id,
                            intent: Box::new(UnfinalizedSentPrompt {
                                turn_id: row.turn_id,
                                visible_text: row.visible_text,
                                badges: row.badges,
                                tree_oid: row.tree_oid,
                                deferred_driver_prompt: None,
                            }),
                            dispatched_after_seq,
                        });
                    }
                    orbit_shim::ShimWriteStatus::Unknown
                    | orbit_shim::ShimWriteStatus::NotDelivered => {}
                }
            }
            if let Ok(shim_socket) = self.shim_socket_path("a", agent_id)
                && shim_socket.exists()
                && let Ok(reattach_state) =
                    orbit_shim::ShimClient::query_reattach_state(&shim_socket).await
                && reattach_state.prompt_tracking
            {
                let mut extra_queried = Vec::new();
                if reattach_state.tracking_truncated
                    && !reattach_state
                        .dispatched_prompts
                        .iter()
                        .any(|r| r.message_id == row.message_id)
                    && let Ok(qstate) = orbit_shim::ShimClient::query_dispatched_prompts(
                        &shim_socket,
                        std::slice::from_ref(&row.message_id),
                    )
                    .await
                    && qstate.prompt_tracking
                {
                    extra_queried = qstate.dispatched_prompts;
                }
                let aid_chk = agent_id.to_string();
                let mid_chk = row.message_id.clone();
                let still_deferred = self
                    .try_store(move |s| -> anyhow::Result<bool> {
                        Ok(s.list_driver_deferred_prompts(&aid_chk)
                            .unwrap_or_default()
                            .iter()
                            .any(|d| d.message_id == mid_chk))
                    })
                    .await
                    .unwrap_or(true);
                match evaluate_pending_dispatch_against_shim(
                    &row,
                    live_sgen,
                    &live_sinst,
                    &reattach_state,
                    &extra_queried,
                    still_deferred,
                ) {
                    ShimPendingDispatchVerdict::VerifiedDeliveredByShim => {
                        let verified_after_seq = extra_queried
                            .iter()
                            .chain(reattach_state.dispatched_prompts.iter())
                            .find(|r| r.message_id == row.message_id)
                            .map(|r| r.dispatched_after_seq);
                        let aid_m = agent_id.to_string();
                        let mid_m = row.message_id.clone();
                        let tid_m = row.turn_id.clone();
                        let promoted = self
                            .try_store(move |s| -> anyhow::Result<()> {
                                s.mark_pending_prompt_dispatch_delivered(&aid_m, &mid_m)?;
                                let _ = s.mark_driver_deferred_prompt_activated(
                                    &aid_m,
                                    Some(&mid_m),
                                    &tid_m,
                                );
                                Ok(())
                            })
                            .await
                            .is_ok();
                        if promoted {
                            self.ack_shim_dispatched_best_effort(
                                agent_id,
                                vec![row.message_id.clone()],
                            )
                            .await;
                        }
                        return Ok(PendingDispatchRecovery::VerifiedDelivered {
                            message_id: row.message_id,
                            intent: Box::new(UnfinalizedSentPrompt {
                                turn_id: row.turn_id,
                                visible_text: row.visible_text,
                                badges: row.badges,
                                tree_oid: row.tree_oid,
                                deferred_driver_prompt: None,
                            }),
                            dispatched_after_seq: verified_after_seq,
                        });
                    }
                    ShimPendingDispatchVerdict::ProvablyUnsentBySameShim => {
                        if self
                            .cancel_pending_prompt_dispatch_if_not_deferred(
                                agent_id,
                                &row.message_id,
                                &row.turn_id,
                            )
                            .await
                        {
                            return Ok(PendingDispatchRecovery::KnownUnsent);
                        }
                    }
                    ShimPendingDispatchVerdict::Unprovable => {}
                }
            }
        } else if !same_physical_live_shim {
            // R27-03: Original shim generation/instance is no longer the live driver; attempt
            // authoritative dead-shim exit-ledger + preserved-journal recovery without EVER
            // delivering to the newer live driver!
            if let Ok(outcome) = self
                .try_recover_dead_shim_pending_prompt_dispatch(
                    agent_id,
                    &row,
                    live_sgen_opt.is_some(),
                    false,
                )
                .await
            {
                match outcome {
                    DeadShimRecoveryOutcome::RecoveredOfflineAndCommitted {
                        dispatched_after_seq,
                    } => {
                        return Ok(PendingDispatchRecovery::VerifiedDelivered {
                            message_id: row.message_id,
                            intent: Box::new(UnfinalizedSentPrompt {
                                turn_id: row.turn_id,
                                visible_text: row.visible_text,
                                badges: row.badges,
                                tree_oid: row.tree_oid,
                                deferred_driver_prompt: None,
                            }),
                            dispatched_after_seq,
                        });
                    }
                    DeadShimRecoveryOutcome::ProvablyFailedUnsent => {
                        return Ok(PendingDispatchRecovery::KnownUnsent);
                    }
                    DeadShimRecoveryOutcome::OriginalShimStillAlive
                    | DeadShimRecoveryOutcome::StillUncertain(_) => {}
                }
            }
        }
        Ok(PendingDispatchRecovery::UncertainAfterRestart {
            turn_id: row.turn_id,
            state: row.state,
        })
    }

    /// Best-effort sends `ShimFrame::AckDispatched` to the agent's surviving stdio shim after
    /// daemon SQLite durably commits/settles `message_ids`, letting the shim safely reclaim
    /// unacknowledged tracking records into its bounded dedup LRU (R18-05).
    pub(super) async fn ack_shim_dispatched_best_effort(
        &self,
        agent_id: &str,
        message_ids: Vec<String>,
    ) {
        if message_ids.is_empty() {
            return;
        }
        if let Ok(shim_socket) = self.shim_socket_path("a", agent_id)
            && shim_socket.exists()
        {
            let _ = tokio::time::timeout(
                Duration::from_millis(150),
                orbit_shim::ShimClient::ack_dispatched_prompts(&shim_socket, message_ids),
            )
            .await;
        }
    }

    /// Queries the surviving shim's non-blocking `WriteIdempotencyLedger` for `keys` (R24-02 /
    /// R25-01):
    /// 1. When the socket path exists on disk, connects directly via `ShimClient::query_write_status`
    ///    so cold-reattach replay (when `cmd_rx` is intentionally paused) NEVER contends with or
    ///    stalls behind `DriverCommand`;
    /// 2. When the socket path on disk is missing/unlinked or path-based connect fails while a live
    ///    driver is still attached, queries **in-band** over the live driver's ALREADY-ATTACHED UDS
    ///    via `DriverCommand::QueryWriteStatus`!
    pub(super) async fn query_agent_shim_write_status(
        &self,
        agent_id: &str,
        keys: &[String],
    ) -> Option<orbit_shim::ShimWriteStatusQueryResult> {
        if keys.is_empty() {
            return None;
        }
        if let Ok(sock) = self.shim_socket_path("a", agent_id)
            && sock.exists()
            && let Ok(res) = orbit_shim::ShimClient::query_write_status(&sock, keys).await
        {
            return res.supported.then_some(res);
        }
        let cmd_tx = {
            let live_guard = self.live_agents.read().await;
            live_guard
                .get(agent_id)
                .filter(|e| !e.cmd_tx.is_closed() && !e.shim_generation_id.trim().is_empty())
                .map(|e| e.cmd_tx.clone())
        };
        if let Some(cmd_tx) = cmd_tx {
            let (receipt, rx) = orbit_providers::driver::WriteStatusQueryReceipt::new();
            let cmd = DriverCommand::QueryWriteStatus {
                keys: keys.to_vec(),
                receipt,
            };
            if tokio::time::timeout(Duration::from_millis(250), cmd_tx.send(cmd))
                .await
                .is_ok()
                && let Ok(Ok(Some(res))) =
                    tokio::time::timeout(Duration::from_millis(500), rx).await
                && res.supported
            {
                return Some(res);
            }
        }
        None
    }

    /// Notifies an attached live driver that a previously timed-out (`WriteAckTimedOut`) prompt
    /// was proven delivered by the surviving shim (`QueryDispatched == 1`), so the driver restores
    /// its pre-write `(message_id, turn_id, provider_rpc_id)` binding strictly before Phase C
    /// commits `UserPrompt` (R23-01). Never holds `live_agents` or `agent_gate_lock` across awaits.
    pub(super) async fn confirm_uncertain_prompt_on_live_driver(
        &self,
        agent_id: &str,
        turn_id: &str,
        message_id: &str,
        dispatched_after_seq: Option<u64>,
    ) -> bool {
        // Only a real shim-backed live driver whose prompt timed out (`WriteAckTimedOut`) and
        // therefore is NOT already recorded in `unfinalized_prompts.sent` can hold an entry in
        // `UncertainPromptTracker`. Skipping already-acknowledged `sent` entries and non-shim
        // test channels guarantees zero extra driver commands on normal Phase C retries (R23-01).
        let already_acked_in_mem = {
            let tracker = self.unfinalized_prompts.read().await;
            tracker
                .sent
                .contains_key(&(agent_id.to_string(), message_id.to_string()))
        };
        if already_acked_in_mem {
            return false;
        }
        let cmd_tx = {
            let live_guard = self.live_agents.read().await;
            live_guard
                .get(agent_id)
                .filter(|e| !e.cmd_tx.is_closed() && !e.shim_generation_id.trim().is_empty())
                .map(|e| e.cmd_tx.clone())
        };
        let Some(cmd_tx) = cmd_tx else {
            return false;
        };
        let (receipt, rx) = orbit_providers::driver::ConfirmUncertainPromptReceipt::new();
        let cmd = DriverCommand::ConfirmUncertainPrompt {
            turn_id: turn_id.to_string(),
            message_id: message_id.to_string(),
            dispatched_after_seq,
            receipt: Some(receipt),
        };
        if tokio::time::timeout(Duration::from_secs(2), cmd_tx.send(cmd))
            .await
            .is_err()
        {
            return false;
        }
        matches!(
            tokio::time::timeout(Duration::from_secs(2), rx).await,
            Ok(Ok(true))
        )
    }

    /// Awaits receiver-loop `PromptDeliveryReceipt` acknowledgment matching `message_id` AFTER
    /// `permit.send` and AFTER releasing `live_agents`, `unfinalized_prompts`, and `agent_gate_lock`
    /// (R9-01 / R15-01).
    /// - Confirmed `Ok(Some(id))` matching `message_id`: promotes `awaiting_ack -> sent`,
    ///   best-effort persists SQLite `'delivered'` (and any driver-deferred prompt row when the
    ///   driver parked this prompt in its internal queue before peer delivery), and returns the
    ///   optional `StoredDriverDeferredPrompt` for atomic commitment inside Phase C3a.
    /// - `Err(closed)` (receiver dropped the queued command before acknowledging): deterministically
    ///   aborts `awaiting_ack`, records `failed_before_send`, attempts to delete the `'prepared'`
    ///   row (clearing `failed_before_send` only if DELETE succeeds), and returns `Err`.
    /// - Timeout / mismatched ID: aborts `awaiting_ack` WITHOUT recording `failed_before_send` and
    ///   leaves SQLite `'prepared'` untouched so retries treat the outcome as uncertain and never
    ///   fabricate `UserPrompt` or clear the queue.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn await_prompt_delivery_receipt(
        &self,
        agent_id: &str,
        message_id: &str,
        turn_id: &str,
        mut receipt_rx: tokio::sync::oneshot::Receiver<Option<String>>,
        cmd_tx: mpsc::Sender<DriverCommand>,
        dispatch_state_flag: Arc<std::sync::atomic::AtomicU8>,
        deferred_priority_flag: Arc<std::sync::atomic::AtomicU8>,
        rejected_slot: Arc<std::sync::Mutex<Option<(String, bool)>>>,
        wire_prompt: &str,
        origin: PromptOrigin,
        behavior: ActiveTurnBehavior,
        message_ids: &[String],
    ) -> anyhow::Result<Option<orbit_store::StoredDriverDeferredPrompt>> {
        enum ReceiptOutcome {
            Acked(Option<String>),
            ClosedWithoutAck,
            TimedOut,
        }
        #[cfg(test)]
        let receipt_timeout = self
            .prompt_delivery_receipt_timeout
            .read()
            .await
            .unwrap_or(PROMPT_DELIVERY_RECEIPT_TIMEOUT);
        #[cfg(not(test))]
        let receipt_timeout = PROMPT_DELIVERY_RECEIPT_TIMEOUT;

        let outcome = tokio::select! {
            biased;
            res = &mut receipt_rx => match res {
                Ok(acked) => ReceiptOutcome::Acked(acked),
                Err(_) => ReceiptOutcome::ClosedWithoutAck,
            },
            _ = cmd_tx.closed() => {
                // `tokio::sync::mpsc::OwnedPermit::send` on an already-closed channel can retain
                // the unread command inside the channel until the last `Sender` drops (which is
                // still held in `live_agents`). Observing `cmd_tx.closed()` proves the receiver
                // loop has already exited; check `try_recv()` first so an ack emitted right before
                // clean exit is never misclassified as closed-without-ack (R9-01).
                match receipt_rx.try_recv() {
                    Ok(acked) => ReceiptOutcome::Acked(acked),
                    Err(_) => ReceiptOutcome::ClosedWithoutAck,
                }
            }
            _ = tokio::time::sleep(receipt_timeout) => {
                match receipt_rx.try_recv() {
                    Ok(acked) => ReceiptOutcome::Acked(acked),
                    Err(tokio::sync::oneshot::error::TryRecvError::Closed) => {
                        ReceiptOutcome::ClosedWithoutAck
                    }
                    Err(tokio::sync::oneshot::error::TryRecvError::Empty) => {
                        ReceiptOutcome::TimedOut
                    }
                }
            }
        };
        match outcome {
            ReceiptOutcome::Acked(Some(acked_id)) if acked_id == message_id => {
                let deferred_prompt =
                    DeferredPromptPriority::from_u8(deferred_priority_flag.load(Ordering::Acquire))
                        .map(|priority| orbit_store::StoredDriverDeferredPrompt {
                            agent_id: agent_id.to_string(),
                            message_id: message_id.to_string(),
                            turn_id: turn_id.to_string(),
                            priority_kind: priority.as_str().to_string(),
                            prompt_text: wire_prompt.to_string(),
                            origin_json: serde_json::to_string(&origin)
                                .unwrap_or_else(|_| "\"human\"".to_string()),
                            behavior_json: serde_json::to_string(&behavior)
                                .unwrap_or_else(|_| "\"steer\"".to_string()),
                            message_ids: message_ids.to_vec(),
                            seq_order: 0,
                            created_at: Utc::now().to_rfc3339(),
                        });
                {
                    let mut tracker = self.unfinalized_prompts.write().await;
                    tracker.confirm_awaiting_ack(agent_id, message_id);
                    if let Some(sent) = tracker
                        .sent
                        .get_mut(&(agent_id.to_string(), message_id.to_string()))
                    {
                        sent.deferred_driver_prompt = deferred_prompt.clone();
                    }
                }
                // R16-03: Atomically commit BOTH `pending_prompt_dispatches.state = 'delivered'`
                // AND `driver_deferred_prompts` in ONE SQLite transaction, strictly propagating
                // any error so Phase C never runs or clears the queue on a partial commit.
                let aid_mark = agent_id.to_string();
                let mid_mark = message_id.to_string();
                let deferred_for_store = deferred_prompt.clone();
                self.try_store(move |s| -> anyhow::Result<()> {
                    s.mark_pending_prompt_dispatch_delivered_atomic(
                        &aid_mark,
                        &mid_mark,
                        deferred_for_store.as_ref(),
                    )?;
                    Ok(())
                })
                .await?;
                Ok(deferred_prompt)
            }
            ReceiptOutcome::ClosedWithoutAck => {
                let rejection = rejected_slot
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .clone();
                if let Some((err_msg, confirmed_unsent)) = rejection {
                    if confirmed_unsent {
                        // R22-01: Shim/driver confirmed child stdin failed before accepting the
                        // prompt (e.g. `BrokenPipe` / `child_stdin_broken`). Cleanly cancel the
                        // `'prepared'` row so the queue remains intact, 0 `UserPrompt` rows are
                        // written, and same-ID retries run cleanly instead of falsely succeeding.
                        self.abort_and_cancel_unsent_prompt(agent_id, message_id, turn_id)
                            .await;
                        anyhow::bail!(
                            "prompt `{message_id}` could not be delivered to agent `{agent_id}`: {err_msg}"
                        );
                    }
                    // Uncertain pipe-write failure (e.g. write-ack timeout): preserve `'prepared'`
                    // so reconciliation / retries never fabricate `UserPrompt` or clear the queue.
                    {
                        let mut tracker = self.unfinalized_prompts.write().await;
                        tracker.abort_awaiting_ack(agent_id, message_id, false);
                    }
                    anyhow::bail!(
                        "prompt `{message_id}` delivery to agent `{agent_id}` is uncertain: {err_msg}"
                    );
                }
                self.abort_and_cancel_unsent_prompt(agent_id, message_id, turn_id)
                    .await;
                anyhow::bail!("agent session channel closed before delivery acknowledgment");
            }
            ReceiptOutcome::Acked(other_id) => {
                {
                    let mut tracker = self.unfinalized_prompts.write().await;
                    tracker.abort_awaiting_ack(agent_id, message_id, false);
                }
                anyhow::bail!(
                    "driver delivery receipt mismatch for `{message_id}` (got {other_id:?})"
                );
            }
            ReceiptOutcome::TimedOut => {
                if orbit_providers::cancel_prompt_receipt_if_pending(&dispatch_state_flag) {
                    // Driver had NOT yet dequeued `SendPrompt`: atomically cancelled pre-dequeue
                    // so the driver will skip it with 0 bytes written; cleanly cancel `'prepared'`
                    // so no orphan turn can execute later and retries stay clean.
                    self.abort_and_cancel_unsent_prompt(agent_id, message_id, turn_id)
                        .await;
                } else {
                    // Driver already claimed dispatch (`Pending -> Dispatching`): preserve
                    // `'prepared'` so either a same-ID retry or autonomous late-delivery
                    // finalization reconciles cleanly once delivery confirms.
                    let mut tracker = self.unfinalized_prompts.write().await;
                    tracker.abort_awaiting_ack(agent_id, message_id, false);
                }
                anyhow::bail!(
                    "timed out waiting for driver delivery acknowledgment for `{message_id}`"
                );
            }
        }
    }

    /// Phase C3 helper (R10-03 / R10-04 / R11-03 / R15-01 / R15-05):
    /// - C3a: atomically deletes the optional queue row and `pending_prompt_dispatches`, reconciles
    ///   `driver_deferred_prompts` (R15-01), transitions `pending_turn_replay_checkpoints.state` to
    ///   `'completed_pending_cleanup'`, AND commits any generation-conditional deferred shim cursor
    ///   advancement inside the SAME SQLite transaction when zero remaining pending dispatches
    ///   exist (R15-05);
    /// - C3b: removes completed `.manifest.json` and `.jsonl` files on disk (`NotFound` = clean);
    /// - C3c: ONLY AFTER C3b verifies both files are gone, deletes the `'completed_pending_cleanup'`
    ///   tombstone row so a crash between C3a and C3b NEVER replays events again.
    #[allow(clippy::too_many_arguments)]
    pub(super) async fn finalize_prompt_phase_c3(
        &self,
        agent_id: &str,
        queue_id: Option<&str>,
        message_id: &str,
        turn_id: &str,
        files_to_delete: Vec<PathBuf>,
        deferred_driver_prompt: Option<orbit_store::StoredDriverDeferredPrompt>,
    ) -> anyhow::Result<Option<AgentSummary>> {
        let spill_dir = self.spill_dir();
        let det_jsonl = spill_jsonl_path(&spill_dir, agent_id, message_id);
        let det_manifest = spill_manifest_path(&spill_dir, agent_id, message_id);
        let mut cleanup_paths = files_to_delete;
        if det_manifest.exists() && !cleanup_paths.contains(&det_manifest) {
            cleanup_paths.push(det_manifest.clone());
        }
        if det_jsonl.exists() && !cleanup_paths.contains(&det_jsonl) {
            cleanup_paths.push(det_jsonl.clone());
        }
        let retain_tombstone = !cleanup_paths.is_empty();

        // R15-05: Snapshot any deferred shim cursor boundary under strict lock order
        // (`live_agents.read()` dropped BEFORE `unfinalized_prompts.read()`) so C3a commits the
        // generation-conditional cursor advancement inside the SAME atomic SQLite transaction.
        let cursor_snap = {
            let live_guard = self.live_agents.read().await;
            live_guard.get(agent_id).map(|e| {
                (
                    e.generation,
                    e.shim_generation_id.clone(),
                    Arc::clone(&e.persisted_shim_seq),
                    Arc::clone(&e.deferred_shim_seq),
                    Arc::clone(&e.persist_error_latched),
                    Arc::clone(&e.control_settlement_fence),
                )
            })
        };
        let deferred_cursor_ctx = if let Some((
            live_gen,
            shim_gen_id,
            persisted_seq,
            deferred_seq,
            persist_err,
            control_fence,
        )) = cursor_snap
        {
            let candidate_seq = {
                let tracker = self.unfinalized_prompts.read().await;
                if tracker.has_unflushed_in_memory_events(agent_id)
                    || tracker.has_unfinalized_for_agent(agent_id)
                    || persist_err.load(Ordering::Acquire)
                    || self.has_active_gap_rebuild(agent_id)
                {
                    0
                } else {
                    let raw = deferred_seq.load(Ordering::Acquire);
                    control_fence.clamp_cursor(raw)
                }
            };
            if candidate_seq > persisted_seq.load(Ordering::Acquire)
                && self.current_generation(agent_id).await == live_gen
            {
                Some((live_gen, shim_gen_id, persisted_seq, candidate_seq))
            } else {
                None
            }
        } else {
            None
        };

        // Phase C3a: SQLite atomic commit (queue + pending_prompt_dispatches delete,
        // driver_deferred_prompts reconciliation, tombstone kept, deferred shim cursor advanced).
        let aid = agent_id.to_string();
        let qid = queue_id.map(ToOwned::to_owned);
        let mid = message_id.to_string();
        let tid = turn_id.to_string();
        let cursor_arg_for_store = deferred_cursor_ctx
            .as_ref()
            .map(|(_, sgen, _, seq)| (sgen.clone(), *seq));
        let should_ack_shim = deferred_driver_prompt.is_none();
        let (updated_opt, has_tombstone, cursor_advanced) = self
            .try_store(
                move |s| -> anyhow::Result<(Option<AgentSummary>, bool, bool)> {
                    let (removed_q, has_tombstone, cursor_advanced) = s
                        .finalize_prompt_cleanup_atomic(
                            &aid,
                            qid.as_deref(),
                            &mid,
                            &tid,
                            retain_tombstone,
                            deferred_driver_prompt.as_ref(),
                            cursor_arg_for_store
                                .as_ref()
                                .map(|(g, seq)| (g.as_str(), *seq)),
                        )?;
                    let ag = if removed_q || qid.is_none() {
                        s.get_agent(&aid).ok().flatten()
                    } else {
                        None
                    };
                    Ok((ag, has_tombstone, cursor_advanced))
                },
            )
            .await?;

        if cursor_advanced
            && let Some((live_gen, _, persisted_seq, target_seq)) = deferred_cursor_ctx
            && self.current_generation(agent_id).await == live_gen
        {
            persisted_seq.fetch_max(target_seq, Ordering::Release);
        }
        // R18-05: Once C3a durably commits & clears `pending_prompt_dispatches` (and this prompt is
        // not still waiting in `driver_deferred_prompts` prior to child stdin delivery), notify the
        // surviving shim so it can safely reclaim this key from its unacknowledged retention map.
        if should_ack_shim {
            self.ack_shim_dispatched_best_effort(agent_id, vec![message_id.to_string()])
                .await;
        }

        #[cfg(test)]
        {
            let barrier = self.protective_flush_post_c3a_barrier.read().await.clone();
            if let Some(barrier) = barrier {
                barrier.wait().await;
                barrier.wait().await;
            }
        }

        // Phase C3b: delete spill files on disk (`NotFound` counts as already deleted).
        let mut all_removed = true;
        for p in &cleanup_paths {
            match tokio::fs::remove_file(p).await {
                Ok(()) => {}
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                Err(err) => {
                    tracing::warn!(
                        path = %p.display(),
                        %err,
                        "Failed to remove completed turn spill file during Phase C3b; keeping tombstone"
                    );
                    all_removed = false;
                }
            }
        }

        // Phase C3c: delete `'completed_pending_cleanup'` tombstone ONLY after confirming both
        // spill files are gone on disk.
        if has_tombstone && all_removed && !det_jsonl.exists() && !det_manifest.exists() {
            let aid_c3c = agent_id.to_string();
            let mid_c3c = message_id.to_string();
            let _ = self
                .try_store(move |s| s.delete_completed_turn_replay_checkpoint(&aid_c3c, &mid_c3c))
                .await;
        }
        // Idempotent fallback in case an additional `ShimFrameBoundary` was deferred during C3b/C3c.
        self.settle_deferred_shim_cursor_if_clear(agent_id).await;
        Ok(updated_opt)
    }

    pub(super) async fn finalize_existing_dispatched_queue_intent_step_c1(
        self: &Arc<Self>,
        agent_id: &str,
        queue_id: &str,
        message_id: &str,
        intent: UnfinalizedSentPrompt,
    ) -> anyhow::Result<(
        orbit_store::ProtectiveQueueCommitOutcome,
        Option<AgentSummary>,
    )> {
        let aid = agent_id.to_string();
        let qid = queue_id.to_string();
        let mid = message_id.to_string();
        let outcome_pair = self
            .try_store(move |s| -> anyhow::Result<_> {
                let outcome = s.finalize_prompt_dispatch_step_c1(
                    orbit_store::ProtectiveQueueCommitRequest {
                        agent_id: &aid,
                        queue_id: &qid,
                        turn_id: &intent.turn_id,
                        message_id: &mid,
                        visible_text: &intent.visible_text,
                        badges: intent.badges,
                        tree_oid: intent.tree_oid.as_deref(),
                    },
                )?;
                let updated_agent = match &outcome {
                    orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => None,
                    orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt
                    | orbit_store::ProtectiveQueueCommitOutcome::Committed(_) => {
                        s.get_agent(&aid).ok().flatten()
                    }
                };
                Ok((outcome, updated_agent))
            })
            .await?;
        Ok(outcome_pair)
    }

    pub async fn remove_queued_user_prompt(
        self: &Arc<Self>,
        agent_id: &str,
        queue_id: &str,
    ) -> anyhow::Result<()> {
        let stable_msg_id = format!("u_q_{queue_id}");
        let queue_lock = self.agent_queue_lock(agent_id).await;
        let _queue_guard = queue_lock.lock().await;

        // Under `agent_queue_lock`, inspect BOTH in-memory `unfinalized_prompts` and SQLite
        // `pending_prompt_dispatches` (R7-02 / R8-01 / R9-04 / R10-03 / R10-04):
        // - Only when delivery is VERIFIED (`VerifiedDelivered`) finalize via strict Phase C1 ->
        //   Phase C2 (strict replay + exit buffering) -> Phase C3 (atomic queue + dispatch +
        //   checkpoint delete + spill file removal);
        // - If `KnownUnsent` or `UncertainAfterRestart` (no delivery proof), atomically remove the
        //   queued item and cancel any unverified pending row WITHOUT fabricating a `UserPrompt`.
        let aid_check = agent_id.to_string();
        let qid_check = queue_id.to_string();
        let mid_check = stable_msg_id.clone();
        let db_pending = self
            .try_store(move |s| -> anyhow::Result<_> {
                if let Some(row) =
                    s.get_pending_prompt_dispatch_by_queue_id(&aid_check, &qid_check)?
                {
                    return Ok(Some(row));
                }
                Ok(s.get_pending_prompt_dispatch(&aid_check, &mid_check)?)
            })
            .await?;
        match self
            .classify_pending_dispatch(agent_id, &stable_msg_id, db_pending)
            .await?
        {
            PendingDispatchRecovery::VerifiedDelivered {
                message_id: msg_id,
                intent,
                dispatched_after_seq,
            } => {
                let aid_peek = agent_id.to_string();
                let qid_peek = queue_id.to_string();
                let q_present = self
                    .try_store(move |s| s.peek_queued_prompt(&aid_peek, &qid_peek))
                    .await?
                    .is_some();
                let intent_tid = intent.turn_id.clone();
                if self
                    .confirm_uncertain_prompt_on_live_driver(
                        agent_id,
                        &intent_tid,
                        &msg_id,
                        dispatched_after_seq,
                    )
                    .await
                {
                    self.unfinalized_prompts
                        .write()
                        .await
                        .note_turn_started(agent_id, &intent_tid);
                }
                let (outcome, updated_agent_opt) = self
                    .finalize_existing_dispatched_queue_intent_step_c1(
                        agent_id, queue_id, &msg_id, *intent,
                    )
                    .await
                    .map_err(|err| {
                        anyhow::anyhow!(
                            "Queued prompt `{queue_id}` was already dispatched to the driver and is awaiting commit finalization; retry after storage recovers: {err}"
                        )
                    })?;
                match outcome {
                    orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => {}
                    orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt => {
                        if let Some(updated) = updated_agent_opt {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(updated));
                        }
                    }
                    orbit_store::ProtectiveQueueCommitOutcome::Committed(ev) => {
                        if let Some(timers) = self.conditional_timers().await {
                            timers.notify_agent_message(agent_id, Some("user")).await;
                        }
                        if let Some(updated) = updated_agent_opt {
                            let _ = self
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(updated));
                        }
                        let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(*ev));
                    }
                }
                let files_to_delete = self.drain_buffered_events_strict(agent_id, &msg_id).await?;
                let post_ag = self
                    .finalize_prompt_phase_c3(
                        agent_id,
                        q_present.then_some(queue_id),
                        &msg_id,
                        &intent_tid,
                        files_to_delete,
                        None,
                    )
                    .await?;
                if let Some(updated) = post_ag {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
                drop(_queue_guard);
                return Ok(());
            }
            PendingDispatchRecovery::KnownUnsent
            | PendingDispatchRecovery::InFlightAttachToShim { .. }
            | PendingDispatchRecovery::UncertainAfterRestart { .. } => {}
        }

        let aid = agent_id.to_string();
        let qid = queue_id.to_string();
        let mid = stable_msg_id.clone();
        let updated_opt = self
            .try_store(move |s| -> anyhow::Result<Option<AgentSummary>> {
                let removed =
                    s.remove_queued_prompt_and_cancel_unverified_dispatch(&aid, &qid, &mid)?;
                Ok(if removed {
                    s.get_agent(&aid).ok().flatten()
                } else {
                    None
                })
            })
            .await?;
        self.unfinalized_prompts
            .write()
            .await
            .clear_failed_before_send(agent_id, &stable_msg_id);
        drop(_queue_guard);
        if let Some(updated) = updated_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    pub async fn flush_queued_user_prompt_now(
        self: &Arc<Self>,
        agent_id: &str,
        queue_id: &str,
    ) -> anyhow::Result<()> {
        self.flush_queued_user_prompt_now_with_policy(agent_id, queue_id, false)
            .await
    }

    pub async fn flush_queued_user_prompt_now_with_policy(
        self: &Arc<Self>,
        agent_id: &str,
        queue_id: &str,
        steer_only_if_no_pending_gates: bool,
    ) -> anyhow::Result<()> {
        // Peek first and preflight `PrePromptSubmit` hooks BEFORE consuming the queue entry or
        // cancelling pending permissions/questions so a blocked hook or preserved gate leaves state intact.
        let aid_peek = agent_id.to_string();
        let qid_peek = queue_id.to_string();
        let (peeked_opt, existing_agent) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let peeked = s.peek_queued_prompt(&aid_peek, &qid_peek)?;
                let ag = s.get_agent(&aid_peek).ok().flatten();
                Ok((peeked, ag))
            })
            .await?;
        let Some(peeked) = peeked_opt else {
            // If the queue row was already removed externally while a verified-delivered intent
            // remains for this `queue_id`, finalize the original prompt cleanly via C1 -> C2 -> C3
            // so no orphaned intent, checkpoint, or spill files remain (R7-02 / R8-01 / R9-04 /
            // R10-03). NEVER fabricate a `UserPrompt` from an unverified `'prepared'` row.
            let stable_msg_id = format!("u_q_{queue_id}");
            let queue_lock = self.agent_queue_lock(agent_id).await;
            let _queue_guard = queue_lock.lock().await;
            let aid_p = agent_id.to_string();
            let qid_p = queue_id.to_string();
            let mid_p = stable_msg_id.clone();
            let db_pending = self
                .try_store(move |s| -> anyhow::Result<_> {
                    if let Some(row) = s.get_pending_prompt_dispatch_by_queue_id(&aid_p, &qid_p)? {
                        return Ok(Some(row));
                    }
                    Ok(s.get_pending_prompt_dispatch(&aid_p, &mid_p)?)
                })
                .await?;
            match self
                .classify_pending_dispatch(agent_id, &stable_msg_id, db_pending)
                .await?
            {
                PendingDispatchRecovery::VerifiedDelivered {
                    message_id: msg_id,
                    intent,
                    dispatched_after_seq,
                } => {
                    let intent_tid = intent.turn_id.clone();
                    if self
                        .confirm_uncertain_prompt_on_live_driver(
                            agent_id,
                            &intent_tid,
                            &msg_id,
                            dispatched_after_seq,
                        )
                        .await
                    {
                        self.unfinalized_prompts
                            .write()
                            .await
                            .note_turn_started(agent_id, &intent_tid);
                    }
                    let (outcome, updated_agent_opt) = self
                        .finalize_existing_dispatched_queue_intent_step_c1(
                            agent_id, queue_id, &msg_id, *intent,
                        )
                        .await?;
                    match outcome {
                        orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => {}
                        orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt => {
                            if let Some(updated) = updated_agent_opt {
                                let _ = self
                                    .broadcast_tx
                                    .send(DaemonBroadcast::AgentUpdated(updated));
                            }
                        }
                        orbit_store::ProtectiveQueueCommitOutcome::Committed(ev) => {
                            if let Some(timers) = self.conditional_timers().await {
                                timers.notify_agent_message(agent_id, Some("user")).await;
                            }
                            if let Some(updated) = updated_agent_opt {
                                let _ = self
                                    .broadcast_tx
                                    .send(DaemonBroadcast::AgentUpdated(updated));
                            }
                            let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(*ev));
                        }
                    }
                    let files_to_delete =
                        self.drain_buffered_events_strict(agent_id, &msg_id).await?;
                    let _ = self
                        .finalize_prompt_phase_c3(
                            agent_id,
                            None,
                            &msg_id,
                            &intent_tid,
                            files_to_delete,
                            None,
                        )
                        .await?;
                    drop(_queue_guard);
                }
                PendingDispatchRecovery::InFlightAttachToShim { turn_id } => {
                    anyhow::bail!(
                        "Queued prompt `{queue_id}` write is still in flight on shim (turn_id={turn_id}); refusing to fabricate UserPrompt"
                    );
                }
                PendingDispatchRecovery::UncertainAfterRestart { turn_id, state } => {
                    anyhow::bail!(
                        "Queued prompt `{queue_id}` delivery outcome uncertain after restart (state={state}, turn_id={turn_id}); refusing to fabricate UserPrompt"
                    );
                }
                PendingDispatchRecovery::KnownUnsent => {
                    // If C3a already deleted queue & pending_prompt_dispatches and left a
                    // `'completed_pending_cleanup'` tombstone before C3b finished, complete file
                    // cleanup & tombstone removal without replaying any events (R11-03).
                    let aid_cp = agent_id.to_string();
                    let mid_cp = stable_msg_id.clone();
                    if let Ok(Some(cp)) = self
                        .try_store(move |s| s.get_turn_replay_checkpoint(&aid_cp, &mid_cp))
                        .await
                        && cp.is_completed_pending_cleanup()
                    {
                        let files_to_delete = self
                            .drain_buffered_events_strict(agent_id, &stable_msg_id)
                            .await?;
                        let _ = self
                            .finalize_prompt_phase_c3(
                                agent_id,
                                None,
                                &stable_msg_id,
                                &cp.turn_id,
                                files_to_delete,
                                None,
                            )
                            .await?;
                    }
                }
            }
            return Ok(());
        };
        if steer_only_if_no_pending_gates {
            let awaiting_now = existing_agent
                .as_ref()
                .is_some_and(|ag| matches!(ag.status, AgentStatus::AwaitingPermission { .. }))
                || self.has_pending_human_gates(agent_id).await;
            if awaiting_now {
                anyhow::bail!(
                    "Agent is awaiting human permission or question response; queued prompt preserved"
                );
            }
        }
        let checked_prompt = self
            .run_pre_prompt_submit_hook(agent_id, existing_agent.as_ref(), peeked.wire_prompt)
            .await?;

        if steer_only_if_no_pending_gates {
            return self
                .flush_queued_user_prompt_protective_commit(
                    agent_id,
                    queue_id,
                    checked_prompt,
                    peeked.display_prompt,
                    peeked.badges,
                    existing_agent,
                )
                .await;
        }

        // Legacy desktop explicit flush contract (`steer_only_if_no_pending_gates == false`):
        // consumes the queued prompt, cancels any blocking permission/question gates with
        // `ActiveTurnBehavior::Interrupt` (or steers a normally running turn with `Steer`),
        // and re-queues the prompt at the front on dispatch failure (#106/#118).
        let aid_take = agent_id.to_string();
        let qid_take = queue_id.to_string();
        let (item_opt, updated_opt) = {
            let queue_lock = self.agent_queue_lock(agent_id).await;
            let _queue_guard = queue_lock.lock().await;
            self.try_store(move |s| -> anyhow::Result<_> {
                let item = s.take_queued_prompt(&aid_take, &qid_take)?;
                let updated = if item.is_some() {
                    s.get_agent(&aid_take).ok().flatten()
                } else {
                    None
                };
                Ok((item, updated))
            })
            .await?
        };
        let Some(item) = item_opt else {
            return Ok(());
        };
        let awaiting_permission = updated_opt
            .as_ref()
            .is_some_and(|ag| matches!(ag.status, AgentStatus::AwaitingPermission { .. }))
            || self.has_pending_human_gates(agent_id).await;
        if let Some(updated) = updated_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        // Only force-interrupt when the active turn is blocked on an unanswered permission/question
        // gate. For a normally running turn, dispatch `ActiveTurnBehavior::Steer` so providers with
        // native non-destructive steering (Antigravity concurrent `session/prompt`, Codex
        // `turn/steer`, Claude stdin `user`, Pi `steer`) inject the user's steer message WITHOUT
        // sending a destructive cancel that kills running subagents or background tasks/daemons!
        let should_interrupt = awaiting_permission;
        if should_interrupt {
            self.slots.with_state_mut(agent_id, |st| {
                st.suppress_auto_drain = true;
            });
            self.cancel_pending_permissions_and_questions(agent_id)
                .await;
        } else {
            self.slots.with_existing_state_mut(agent_id, |st| {
                st.suppress_auto_drain = false;
            });
        }
        let behavior = if should_interrupt {
            ActiveTurnBehavior::Interrupt
        } else {
            ActiveTurnBehavior::Steer
        };
        // Do not re-advance `last_human_prompt_at` when flushing an already-enqueued prompt.
        let restore_item = item.clone();
        let res = Box::pin(self.send_prompt_with_options_after_hook(
            agent_id,
            checked_prompt,
            Some(item.display_prompt),
            item.badges,
            behavior,
            Some(format!("u_q_{}", item.queue_id)),
            existing_agent,
            false,
            true,
        ))
        .await;
        if res.is_err() {
            if should_interrupt {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.suppress_auto_drain = false;
                });
            }
            let aid_requeue = agent_id.to_string();
            if let Ok(Some(restored_ag)) = self
                .with_store(move |s| {
                    let _ = s.requeue_agent_prompt_front(&aid_requeue, &restore_item);
                    s.get_agent(&aid_requeue).ok().flatten()
                })
                .await
            {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(restored_ag));
            }
        }
        res
    }

    pub(super) async fn flush_queued_user_prompt_protective_commit(
        self: &Arc<Self>,
        agent_id: &str,
        queue_id: &str,
        checked_prompt: String,
        display_prompt: String,
        badges: Vec<PromptBadge>,
        existing_agent: Option<AgentSummary>,
    ) -> anyhow::Result<()> {
        // Perform all async preparation (unarchive, handoff context, driver warmup, git checkpoint,
        // memory/rules/workspace prompt augmentation) BEFORE acquiring the per-agent gate lock so
        // the final gate check, queue claim, timeline persistence, and driver send execute inside
        // one serialized arbitration section without any race window for newly arriving gates.
        if let Some(ref ag) = existing_agent
            && ag.archived_at.is_some()
        {
            let _ = self.unarchive_agent(agent_id).await;
        }
        let is_live = self
            .live_agents
            .read()
            .await
            .get(agent_id)
            .is_some_and(|e| !e.cmd_tx.is_closed());
        // R27-03 / N28-02: Short-circuit already-settled queue retries or run dead-shim recovery
        // BEFORE calling `get_or_resume_driver` so we NEVER blindly spawn a second idle ACP process!
        {
            let aid_chk = agent_id.to_string();
            let mid_chk = format!("u_q_{queue_id}");
            let (has_up, pre_row_opt, has_cp) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let has_up = s.has_user_prompt_message_id(&aid_chk, &mid_chk)?;
                    let row = s.get_pending_prompt_dispatch(&aid_chk, &mid_chk)?;
                    let has_cp = s.get_turn_replay_checkpoint(&aid_chk, &mid_chk)?.is_some();
                    Ok((has_up, row, has_cp))
                })
                .await
                .unwrap_or((false, None, false));
            if has_up && pre_row_opt.is_none() && !has_cp {
                let in_mem_unfinalized = {
                    let tr = self.unfinalized_prompts.read().await;
                    let k = (agent_id.to_string(), format!("u_q_{queue_id}"));
                    tr.sent.contains_key(&k) || tr.awaiting_ack.contains_key(&k)
                };
                if !in_mem_unfinalized {
                    let aid_rm = agent_id.to_string();
                    let qid_rm = queue_id.to_string();
                    let _ = self
                        .try_store(move |s| -> anyhow::Result<()> {
                            let _ = s.remove_queued_prompt(&aid_rm, &qid_rm);
                            Ok(())
                        })
                        .await;
                    return Ok(());
                }
            }
            if !is_live
                && !has_up
                && let Some(pre_row) = pre_row_opt
                && !pre_row.is_delivered()
            {
                match self
                    .try_recover_dead_shim_pending_prompt_dispatch(agent_id, &pre_row, false, true)
                    .await?
                {
                    DeadShimRecoveryOutcome::RecoveredOfflineAndCommitted { .. } => {
                        let aid_rm = agent_id.to_string();
                        let qid_rm = queue_id.to_string();
                        let _ = self
                            .try_store(move |s| -> anyhow::Result<()> {
                                let _ = s.remove_queued_prompt(&aid_rm, &qid_rm);
                                Ok(())
                            })
                            .await;
                        return Ok(());
                    }
                    DeadShimRecoveryOutcome::OriginalShimStillAlive
                    | DeadShimRecoveryOutcome::ProvablyFailedUnsent => {}
                    DeadShimRecoveryOutcome::StillUncertain(reason) => {
                        anyhow::bail!(
                            "Prompt `{}` delivery outcome uncertain ({reason}); refusing to fabricate UserPrompt or duplicate send to a new process",
                            pre_row.message_id
                        );
                    }
                }
            }
        }
        let aid_db = agent_id.to_string();
        let handoff_context = self
            .try_store(move |s| -> anyhow::Result<Option<String>> {
                let needs_handoff = !is_live && s.get_persistence_ref(&aid_db)?.is_none();
                Ok(if needs_handoff {
                    Self::build_handoff_context_from_store(s, &aid_db)
                } else {
                    None
                })
            })
            .await?;
        let stable_msg_id = format!("u_q_{queue_id}");
        let aid_pre = agent_id.to_string();
        let mid_pre = stable_msg_id.clone();
        let pre_db_pending = self
            .try_store(move |s| s.get_pending_prompt_dispatch(&aid_pre, &mid_pre))
            .await
            .ok()
            .flatten();
        let pre_recovery = self
            .classify_pending_dispatch(agent_id, &stable_msg_id, pre_db_pending)
            .await?;
        let need_driver_permit = matches!(
            pre_recovery,
            PendingDispatchRecovery::KnownUnsent
                | PendingDispatchRecovery::InFlightAttachToShim { .. }
        );

        let (captured_live, mut permit_opt) = if !need_driver_permit {
            (None, None)
        } else {
            let cmd_tx = self.get_or_resume_driver(agent_id).await?;
            self.wait_for_driver_ready(agent_id).await?;
            let captured_gen = {
                let live_guard = self.live_agents.read().await;
                let Some(entry) = live_guard.get(agent_id) else {
                    anyhow::bail!("agent session not active");
                };
                if !entry.cmd_tx.same_channel(&cmd_tx) || cmd_tx.is_closed() {
                    anyhow::bail!("agent session channel closed");
                }
                entry.generation
            };
            // Reserve a guaranteed bounded-channel slot BEFORE acquiring `agent_gate_lock`, BEFORE
            // taking the queued item, and BEFORE persisting `UserPrompt` to the timeline!
            // This guarantees:
            // 1. A temporarily full driver channel never blocks `PermissionRequest` ingress on
            //    `agent_gate_lock` and never writes an orphaned `UserPrompt` before send succeeds;
            // 2. If a `PermissionRequest` arrives while waiting for a channel slot, the serialized
            //    gate check under `agent_gate_lock` below observes it and aborts with zero Steer
            //    and zero timeline/queue mutations (R3-03 / R3-04).
            let permit = cmd_tx
                .clone()
                .reserve_owned()
                .await
                .map_err(|_| anyhow::anyhow!("agent session channel closed"))?;
            (Some((captured_gen, cmd_tx)), Some(permit))
        };

        let prepared = self
            .prepare_user_prompt_dispatch(
                agent_id,
                checked_prompt,
                Some(display_prompt),
                badges,
                handoff_context,
                Some(stable_msg_id),
            )
            .await;

        #[cfg(test)]
        if let Some(barrier) = self
            .protective_flush_pre_commit_barrier
            .read()
            .await
            .clone()
        {
            barrier.wait().await;
            // Second synchronization point lets the test finish registering the concurrent gate
            // before this protective flush attempts to acquire `agent_gate_lock`.
            barrier.wait().await;
        }

        // Strict lock order: `agent_gate_lock` -> `agent_queue_lock`.
        let gate_lock = self.agent_gate_lock(agent_id).await;
        let mut gate_guard = Some(gate_lock.lock().await);
        let queue_lock = self.agent_queue_lock(agent_id).await;
        let _queue_guard = queue_lock.lock().await;

        // Final serialized gate & dispatch-intent check under `agent_gate_lock` -> `agent_queue_lock`
        // BEFORE mutating SQLite or sending to the driver.
        let sent_key = (agent_id.to_string(), prepared.msg_id.clone());
        let aid_recheck = agent_id.to_string();
        let qid_recheck = queue_id.to_string();
        let msg_id_recheck = prepared.msg_id.clone();
        let (latest_agent, queue_item_present, already_committed_prompt, db_pending_locked) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let ag = s.get_agent(&aid_recheck).ok().flatten();
                let q_present = s.peek_queued_prompt(&aid_recheck, &qid_recheck)?.is_some();
                let dup = s.has_user_prompt_message_id(&aid_recheck, &msg_id_recheck)?;
                let pending = s.get_pending_prompt_dispatch(&aid_recheck, &msg_id_recheck)?;
                Ok((ag, q_present, dup, pending))
            })
            .await?;

        let locked_recovery = self
            .classify_pending_dispatch(agent_id, &prepared.msg_id, db_pending_locked.clone())
            .await?;
        if !already_committed_prompt
            && let PendingDispatchRecovery::UncertainAfterRestart { turn_id, state } =
                &locked_recovery
        {
            drop(permit_opt);
            drop(_queue_guard);
            drop(gate_guard.take());
            anyhow::bail!(
                "Queued prompt `{queue_id}` delivery outcome uncertain after restart (state={state}, turn_id={turn_id}); queued item preserved"
            );
        }
        let verified_intent_locked = match locked_recovery {
            PendingDispatchRecovery::VerifiedDelivered {
                intent,
                dispatched_after_seq,
                ..
            } => Some((intent, dispatched_after_seq)),
            PendingDispatchRecovery::KnownUnsent
            | PendingDispatchRecovery::InFlightAttachToShim { .. }
            | PendingDispatchRecovery::UncertainAfterRestart { .. } => None,
        };
        let already_verified_delivered = verified_intent_locked.is_some();
        if !queue_item_present && !already_committed_prompt && !already_verified_delivered {
            drop(permit_opt);
            return Ok(());
        }

        let awaiting_now = latest_agent
            .as_ref()
            .is_some_and(|ag| matches!(ag.status, AgentStatus::AwaitingPermission { .. }))
            || self.has_pending_human_gates(agent_id).await;
        if !already_verified_delivered && awaiting_now {
            drop(permit_opt);
            anyhow::bail!(
                "Agent entered pending permission or question gate; queued prompt preserved"
            );
        }

        if !already_verified_delivered && !already_committed_prompt {
            let live_still_matches = if let Some((captured_gen, ref cmd_tx)) = captured_live {
                let live_guard = self.live_agents.read().await;
                let cur_gen = self.current_generation(agent_id).await;
                cur_gen == captured_gen
                    && live_guard.get(agent_id).is_some_and(|entry| {
                        entry.generation == captured_gen && entry.cmd_tx.same_channel(cmd_tx)
                    })
                    && !cmd_tx.is_closed()
            } else {
                false
            };
            if !live_still_matches {
                drop(permit_opt);
                anyhow::bail!("agent session channel closed");
            }
        }

        // Two-phase strict receiver-receipt prompt dispatch (R4-03 / R5-03 / R6-01 / R6-02 /
        // R8-01 / N8-01 / R9-01 / R9-04):
        // Phase A: atomically commit write-ahead `state = 'prepared'` in `pending_prompt_dispatches`
        // (ZERO rows in `timeline_events` or FTS5) BEFORE Phase B `permit.send`, or load the
        // existing row untouched.
        // Phase B: enqueue `SendPrompt { ..., delivery_receipt: Some(receipt) }` while recording
        // `awaiting_ack`, release `unfinalized_prompts` + `live_agents` + `agent_gate_lock`, and
        // await the receiver-loop `PromptDeliveryReceipt` matching `message_id` BEFORE marking
        // `sent` / `'delivered'` or entering Phase C.
        let (
            effective_turn_id,
            effective_visible_text,
            effective_badges,
            effective_tree_oid,
            should_run_phase_b,
            mut deferred_driver_prompt,
            verified_after_seq,
        ) = if let Some((intent, after_seq)) = verified_intent_locked {
            drop(permit_opt.take());
            (
                intent.turn_id,
                intent.visible_text,
                intent.badges,
                intent.tree_oid,
                false,
                intent.deferred_driver_prompt,
                after_seq,
            )
        } else if already_committed_prompt {
            drop(permit_opt.take());
            (
                db_pending_locked
                    .as_ref()
                    .map(|r| r.turn_id.clone())
                    .unwrap_or_else(|| prepared.turn_id.clone()),
                prepared.visible_text.clone(),
                prepared.badges.clone(),
                prepared.tree_oid.clone(),
                false,
                None,
                None,
            )
        } else {
            let aid_a = agent_id.to_string();
            let qid_a = queue_id.to_string();
            let tid_a = db_pending_locked
                .as_ref()
                .map(|r| r.turn_id.clone())
                .unwrap_or_else(|| prepared.turn_id.clone());
            let msg_id_a = prepared.msg_id.clone();
            let visible_a = db_pending_locked
                .as_ref()
                .map(|r| r.visible_text.clone())
                .unwrap_or_else(|| prepared.visible_text.clone());
            let badges_a = db_pending_locked
                .as_ref()
                .map(|r| r.badges.clone())
                .unwrap_or_else(|| prepared.badges.clone());
            let tree_oid_a = db_pending_locked
                .as_ref()
                .map(|r| r.tree_oid.clone())
                .unwrap_or_else(|| prepared.tree_oid.clone());
            let (shim_gen_a, prep_seq_a) = {
                let live_guard = self.live_agents.read().await;
                live_guard
                    .get(agent_id)
                    .map(|e| {
                        (
                            e.shim_generation_id.clone(),
                            e.persisted_shim_seq.load(Ordering::Acquire),
                        )
                    })
                    .unwrap_or_default()
            };
            let shim_inst_a = self.live_shim_instance_id(agent_id).await;
            let claimed = match self
                .try_store(
                    move |s| -> anyhow::Result<orbit_store::StoredPendingPromptDispatch> {
                        let row = s.record_pending_prompt_dispatch_with_shim_identity(
                            &orbit_store::ProtectiveQueueCommitRequest {
                                agent_id: &aid_a,
                                queue_id: &qid_a,
                                turn_id: &tid_a,
                                message_id: &msg_id_a,
                                visible_text: &visible_a,
                                badges: badges_a,
                                tree_oid: tree_oid_a.as_deref(),
                            },
                            Some(&qid_a),
                            &shim_gen_a,
                            &shim_inst_a,
                            prep_seq_a,
                        )?;
                        Ok(row)
                    },
                )
                .await
            {
                Ok(row) => row,
                Err(err) => {
                    drop(permit_opt);
                    return Err(err);
                }
            };
            if claimed.already_existed {
                match self
                    .classify_pending_dispatch(agent_id, &prepared.msg_id, Some(claimed.clone()))
                    .await?
                {
                    PendingDispatchRecovery::VerifiedDelivered {
                        intent,
                        dispatched_after_seq,
                        ..
                    } => {
                        drop(permit_opt.take());
                        if !claimed.is_delivered() {
                            let aid_m = agent_id.to_string();
                            let mid_m = prepared.msg_id.clone();
                            let def_m = intent.deferred_driver_prompt.clone();
                            self.try_store(move |s| -> anyhow::Result<()> {
                                s.mark_pending_prompt_dispatch_delivered_atomic(
                                    &aid_m,
                                    &mid_m,
                                    def_m.as_ref(),
                                )?;
                                Ok(())
                            })
                            .await?;
                        }
                        (
                            intent.turn_id,
                            intent.visible_text,
                            intent.badges,
                            intent.tree_oid,
                            false,
                            intent.deferred_driver_prompt,
                            dispatched_after_seq,
                        )
                    }
                    PendingDispatchRecovery::UncertainAfterRestart { turn_id, state } => {
                        drop(permit_opt);
                        drop(_queue_guard);
                        drop(gate_guard.take());
                        anyhow::bail!(
                            "Queued prompt `{queue_id}` delivery outcome uncertain after restart (state={state}, turn_id={turn_id}); queued item preserved"
                        );
                    }
                    PendingDispatchRecovery::KnownUnsent
                    | PendingDispatchRecovery::InFlightAttachToShim { .. } => (
                        claimed.turn_id,
                        claimed.visible_text,
                        claimed.badges,
                        claimed.tree_oid,
                        true,
                        None,
                        None,
                    ),
                }
            } else {
                (
                    claimed.turn_id,
                    claimed.visible_text,
                    claimed.badges,
                    claimed.tree_oid,
                    true,
                    None,
                    None,
                )
            }
        };

        #[cfg(test)]
        if let Some(barrier) = self
            .protective_flush_post_persist_barrier
            .read()
            .await
            .clone()
        {
            barrier.wait().await;
            barrier.wait().await;
        }

        if should_run_phase_b {
            enum PhaseBStep {
                AlreadyDelivered(Option<orbit_store::StoredDriverDeferredPrompt>),
                AlreadyInFlight,
                SentAwaitingAck(
                    tokio::sync::oneshot::Receiver<Option<String>>,
                    mpsc::Sender<DriverCommand>,
                    Arc<std::sync::atomic::AtomicU8>,
                    Arc<std::sync::atomic::AtomicU8>,
                    Arc<std::sync::Mutex<Option<(String, bool)>>>,
                ),
                FailedBeforeSend,
            }
            let step = if let Some((captured_gen, ref cmd_tx)) = captured_live {
                let live_guard = self.live_agents.read().await;
                let cur_gen = self.current_generation(agent_id).await;
                let still_live = cur_gen == captured_gen
                    && live_guard.get(agent_id).is_some_and(|entry| {
                        entry.generation == captured_gen && entry.cmd_tx.same_channel(cmd_tx)
                    })
                    && !cmd_tx.is_closed();
                if !still_live {
                    PhaseBStep::FailedBeforeSend
                } else {
                    #[cfg(test)]
                    {
                        let barrier = self
                            .protective_flush_phase_b_live_read_barrier
                            .read()
                            .await
                            .clone();
                        if let Some(b) = barrier {
                            b.wait().await;
                            b.wait().await;
                        }
                    }
                    let mut tracker = self.unfinalized_prompts.write().await;
                    if let Some(existing_sent) = tracker.sent.get(&sent_key) {
                        let existing_deferred = existing_sent.deferred_driver_prompt.clone();
                        drop(permit_opt.take());
                        PhaseBStep::AlreadyDelivered(existing_deferred)
                    } else if tracker.awaiting_ack.contains_key(&sent_key) {
                        drop(permit_opt.take());
                        PhaseBStep::AlreadyInFlight
                    } else if cmd_tx.is_closed() {
                        drop(permit_opt.take());
                        PhaseBStep::FailedBeforeSend
                    } else if let Some(reserved_permit) = permit_opt.take() {
                        let evt_tx_opt = live_guard.get(agent_id).and_then(|e| e.evt_tx.clone());
                        let uses_event_stream_barrier = evt_tx_opt.is_some();
                        let (receipt, receipt_rx) = if let Some(evt_tx) = evt_tx_opt {
                            PromptDeliveryReceipt::pair_with_event_stream(
                                effective_turn_id.clone(),
                                Some(prepared.msg_id.clone()),
                                evt_tx,
                            )
                        } else {
                            PromptDeliveryReceipt::pair()
                        };
                        let acked_flag = receipt.acked_flag();
                        let barrier_emitted_flag = receipt.barrier_emitted_flag();
                        let dispatch_state_flag = receipt.dispatch_state_flag();
                        let deferred_priority_flag = receipt.deferred_priority_flag();
                        let rejected_slot = receipt.rejected_slot();
                        tracker.begin_awaiting_ack(
                            agent_id,
                            &prepared.msg_id,
                            UnfinalizedSentPrompt {
                                turn_id: effective_turn_id.clone(),
                                visible_text: effective_visible_text.clone(),
                                badges: effective_badges.clone(),
                                tree_oid: effective_tree_oid.clone(),
                                deferred_driver_prompt: None,
                            },
                            acked_flag,
                            barrier_emitted_flag,
                            uses_event_stream_barrier,
                        );
                        reserved_permit.send(DriverCommand::SendPrompt {
                            turn_id: effective_turn_id.clone(),
                            prompt: prepared.wire_prompt.clone(),
                            behavior: ActiveTurnBehavior::Steer,
                            origin: PromptOrigin::Human,
                            message_ids: Vec::new(),
                            message_id: Some(prepared.msg_id.clone()),
                            delivery_receipt: Some(receipt),
                        });
                        PhaseBStep::SentAwaitingAck(
                            receipt_rx,
                            cmd_tx.clone(),
                            dispatch_state_flag,
                            deferred_priority_flag,
                            rejected_slot,
                        )
                    } else {
                        PhaseBStep::FailedBeforeSend
                    }
                }
            } else {
                PhaseBStep::FailedBeforeSend
            };

            // Release `agent_gate_lock` BEFORE awaiting receiver acknowledgment or Phase C so a
            // driver emitting a concurrent `PermissionRequest` can never AB-BA deadlock against
            // `ingest_task` acquiring `agent_gate_lock` (R9-01).
            drop(gate_guard.take());

            match step {
                PhaseBStep::AlreadyDelivered(existing_deferred) => {
                    deferred_driver_prompt = existing_deferred;
                    let aid_m = agent_id.to_string();
                    let mid_m = prepared.msg_id.clone();
                    let def_c = deferred_driver_prompt.clone();
                    self.try_store(move |s| -> anyhow::Result<()> {
                        s.mark_pending_prompt_dispatch_delivered_atomic(
                            &aid_m,
                            &mid_m,
                            def_c.as_ref(),
                        )?;
                        Ok(())
                    })
                    .await?;
                }
                PhaseBStep::AlreadyInFlight => {
                    drop(permit_opt);
                    drop(_queue_guard);
                    anyhow::bail!(
                        "Queued prompt `{queue_id}` delivery already in flight awaiting acknowledgment"
                    );
                }
                PhaseBStep::SentAwaitingAck(
                    receipt_rx,
                    cmd_tx_watch,
                    dispatch_state_flag,
                    deferred_priority_flag,
                    rejected_slot,
                ) => {
                    deferred_driver_prompt = self
                        .await_prompt_delivery_receipt(
                            agent_id,
                            &prepared.msg_id,
                            &effective_turn_id,
                            receipt_rx,
                            cmd_tx_watch,
                            dispatch_state_flag,
                            deferred_priority_flag,
                            rejected_slot,
                            &prepared.wire_prompt,
                            PromptOrigin::Human,
                            ActiveTurnBehavior::Steer,
                            &[],
                        )
                        .await?;
                }
                PhaseBStep::FailedBeforeSend => {
                    drop(permit_opt);
                    {
                        let mut tracker = self.unfinalized_prompts.write().await;
                        tracker.record_failed_before_send(
                            agent_id,
                            &prepared.msg_id,
                            &effective_turn_id,
                        );
                    }
                    let aid_del = agent_id.to_string();
                    let mid_del = prepared.msg_id.clone();
                    let tid_del = effective_turn_id.clone();
                    if self
                        .try_store(move |s| -> anyhow::Result<bool> {
                            Ok(s.cancel_unsent_prompt_dispatch(&aid_del, &mid_del, &tid_del)?)
                        })
                        .await
                        .is_ok()
                    {
                        self.unfinalized_prompts
                            .write()
                            .await
                            .clear_failed_before_send(agent_id, &prepared.msg_id);
                    }
                    drop(_queue_guard);
                    anyhow::bail!("agent session channel closed");
                }
            }
        } else {
            drop(permit_opt);
            drop(gate_guard.take());
            let promoted_uncertain = self
                .confirm_uncertain_prompt_on_live_driver(
                    agent_id,
                    &effective_turn_id,
                    &prepared.msg_id,
                    verified_after_seq,
                )
                .await;
            if let Some(ref deferred) = deferred_driver_prompt {
                // R16-03: In-process retry after an earlier Phase B SQLite commit failure must
                // durably commit `delivered` + `driver_deferred_prompts` atomically before Phase C.
                let aid_m = agent_id.to_string();
                let mid_m = prepared.msg_id.clone();
                let def_c = deferred.clone();
                self.try_store(move |s| -> anyhow::Result<()> {
                    s.mark_pending_prompt_dispatch_delivered_atomic(&aid_m, &mid_m, Some(&def_c))?;
                    Ok(())
                })
                .await?;
            }
            if !already_committed_prompt {
                // Ensure in-memory tracker reflects verified delivered state (e.g. after
                // restart) without overwriting a newer turn's `active_turn_by_agent` or
                // `current_live_turn_by_agent` (R7-02 / R8-02), EXCEPT when `ConfirmUncertainPrompt`
                // just promoted this timed-out turn on the live driver (R23-01).
                let mut tracker = self.unfinalized_prompts.write().await;
                if !tracker.sent.contains_key(&sent_key) {
                    tracker.register_dispatched(
                        agent_id,
                        &prepared.msg_id,
                        UnfinalizedSentPrompt {
                            turn_id: effective_turn_id.clone(),
                            visible_text: effective_visible_text.clone(),
                            badges: effective_badges.clone(),
                            tree_oid: effective_tree_oid.clone(),
                            deferred_driver_prompt: deferred_driver_prompt.clone(),
                        },
                        promoted_uncertain,
                    );
                } else if promoted_uncertain {
                    tracker.note_turn_started(agent_id, &effective_turn_id);
                }
            } else if promoted_uncertain {
                self.unfinalized_prompts
                    .write()
                    .await
                    .note_turn_started(agent_id, &effective_turn_id);
            }
        }

        #[cfg(test)]
        {
            let barrier = self.protective_flush_pre_c1_barrier.read().await.clone();
            if let Some(barrier) = barrier {
                barrier.wait().await;
                barrier.wait().await;
            }
        }

        // Phase C (R9-04 / R10-02 / R10-03 / R10-04):
        // - Step C1: idempotently commit `UserPrompt` (with the exact original `effective_turn_id`)
        //   + FTS5 + turn checkpoint + `agents` cursor updates. NEVER deletes `agent_queued_prompts`,
        //   `pending_prompt_dispatches`, or `pending_turn_replay_checkpoints` prematurely!
        // - Step C2: strictly replay every buffered/spilled event (checking both in-memory buffers
        //   and deterministic `<db_parent>/.orbit_turn_spills/` + SQLite replay checkpoints),
        //   propagating any I/O, JSONL truncation/out-of-order/parse, or SQLite INSERT error while
        //   keeping JSONL, manifest, checkpoints, remaining buffer, and queue item intact. Atomically
        //   exits buffering under `unfinalized_prompts.write()` only after confirming ZERO pending
        //   events remain.
        // - Step C3: strictly AFTER Step C2 exits buffering cleanly, atomically delete the queue
        //   row (if present), `pending_prompt_dispatches`, and `pending_turn_replay_checkpoints` in
        //   ONE SQLite tx, then remove completed `.manifest.json` + `.jsonl` files and broadcast.
        let aid_commit = agent_id.to_string();
        let qid_commit = queue_id.to_string();
        let tid_c3 = effective_turn_id.clone();
        let tid_commit = effective_turn_id;
        let msg_id_commit = prepared.msg_id.clone();
        let visible_text_commit = effective_visible_text;
        let badges_commit = effective_badges;
        let tree_oid_commit = effective_tree_oid;

        let commit_res = self
            .try_store(move |s| -> anyhow::Result<_> {
                let outcome = s.finalize_prompt_dispatch_step_c1(
                    orbit_store::ProtectiveQueueCommitRequest {
                        agent_id: &aid_commit,
                        queue_id: &qid_commit,
                        turn_id: &tid_commit,
                        message_id: &msg_id_commit,
                        visible_text: &visible_text_commit,
                        badges: badges_commit,
                        tree_oid: tree_oid_commit.as_deref(),
                    },
                )?;
                let updated_agent = match &outcome {
                    orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => None,
                    orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt
                    | orbit_store::ProtectiveQueueCommitOutcome::Committed(_) => {
                        s.get_agent(&aid_commit).ok().flatten()
                    }
                };
                Ok((outcome, updated_agent))
            })
            .await;

        let (outcome, updated_agent_opt) = match commit_res {
            Ok(pair) => pair,
            Err(err) => {
                drop(_queue_guard);
                return Err(err);
            }
        };

        match outcome {
            orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => {}
            orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt => {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.suppress_auto_drain = false;
                });
                if let Some(updated) = updated_agent_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
            orbit_store::ProtectiveQueueCommitOutcome::Committed(ev) => {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.suppress_auto_drain = false;
                });
                if let Some(timers) = self.conditional_timers().await {
                    timers.notify_agent_message(agent_id, Some("user")).await;
                }
                if let Some(updated) = updated_agent_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
                let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(*ev));
            }
        }

        // Step C2: strictly replay every buffered/spilled event and exit buffering under lock.
        let files_to_delete = self
            .drain_buffered_events_strict(agent_id, &prepared.msg_id)
            .await?;

        // Step C3: delete queue row & pending dispatch with C3a tombstone -> C3b disk delete ->
        // C3c tombstone removal ONLY AFTER Step C2.
        let post_ag = self
            .finalize_prompt_phase_c3(
                agent_id,
                queue_item_present.then_some(queue_id),
                &prepared.msg_id,
                &tid_c3,
                files_to_delete,
                deferred_driver_prompt,
            )
            .await?;
        if let Some(updated) = post_ag {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        drop(_queue_guard);
        Ok(())
    }

    pub async fn reorder_queued_user_prompts(
        &self,
        agent_id: &str,
        queue_ids: &[String],
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        let qids = queue_ids.to_vec();
        let updated_opt = {
            let queue_lock = self.agent_queue_lock(agent_id).await;
            let _queue_guard = queue_lock.lock().await;
            self.try_store(move |s| -> anyhow::Result<Option<AgentSummary>> {
                let changed = s.reorder_queued_prompts(&aid, &qids)?;
                Ok(if changed {
                    s.get_agent(&aid).ok().flatten()
                } else {
                    None
                })
            })
            .await?
        };
        if let Some(updated) = updated_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    /// Dispatch a coalesced batch of agent-originated messages / finish notifications / heartbeats.
    pub async fn dispatch_coalesced_batch(
        self: &Arc<Self>,
        batch: CoalescedDispatchBatch,
    ) -> anyhow::Result<()> {
        let recipient_lookup = batch.recipient_id.clone();
        let (ag, first_turn) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let agent = s.get_agent(&recipient_lookup)?.ok_or_else(|| {
                    anyhow::anyhow!("recipient agent `{recipient_lookup}` not found")
                })?;
                Ok((agent, !s.has_prompt_history(&recipient_lookup)?))
            })
            .await?;
        if ag.archived_at.is_some() {
            if batch.unarchive {
                let _ = self.unarchive_agent(&batch.recipient_id).await;
            } else {
                anyhow::bail!("recipient agent `{}` is archived", batch.recipient_id);
            }
        }
        if let Some(ref new_mode) = batch.session_mode {
            Box::pin(self.set_session_mode(&batch.recipient_id, new_mode.clone()))
                .await
                .map_err(|err| {
                    anyhow::anyhow!(
                        "failed to switch recipient `{}` to mode `{new_mode:?}` before prompt delivery: {err}",
                        batch.recipient_id
                    )
                })?;
        }
        if batch.active_turn_behavior == ActiveTurnBehavior::Interrupt {
            self.cancel_pending_permissions_and_questions(&batch.recipient_id)
                .await;
        }

        let recipient_touch = batch.recipient_id.clone();
        let _ = self
            .with_store(move |s| {
                let _ = s.touch_agent_activity(&recipient_touch, Utc::now());
            })
            .await;
        let cmd_tx = self.get_or_resume_driver(&batch.recipient_id).await?;
        self.wait_for_driver_ready(&batch.recipient_id).await?;
        let turn_id = format!("turn_{}", Uuid::new_v4().simple());

        // Pre-compute workspace context augmentation BEFORE persisting `AgentMessage` events so
        // there is no async gap between timeline persistence and driver dispatch.
        let prompt = if first_turn {
            let query = batch
                .entries
                .first()
                .map_or("", |entry| entry.body.as_str());
            self.with_first_turn_memory_for_agent(&ag, query, batch.wire_prompt)
                .await
        } else {
            batch.wire_prompt
        };
        let wire_prompt = self
            .augment_prompt_with_workspace_context(&batch.recipient_id, prompt)
            .await;

        // Persist structured `TimelinePayload::AgentMessage` cards for each entry in the coalesced batch
        if let Some(timers) = self.conditional_timers().await {
            for entry in &batch.entries {
                if matches!(
                    entry.source.kind,
                    orbit_protocol::AgentMessageKind::DirectMessage
                        | orbit_protocol::AgentMessageKind::FinishNotification
                ) {
                    timers
                        .notify_agent_message(
                            &batch.recipient_id,
                            entry.source.source_agent_id.as_deref(),
                        )
                        .await;
                }
            }
        }
        let blocking_turn_id = match ag.status {
            AgentStatus::Running { turn_id: ref tid }
            | AgentStatus::AwaitingPermission {
                turn_id: ref tid, ..
            } => Some(tid.clone()),
            AgentStatus::AutonomousWakeup {
                turn_id: ref tid, ..
            } if !ag.status.is_background_waiting() => Some(tid.clone()),
            _ => None,
        };
        let queued_at_ms = Utc::now().timestamp_millis();
        let message_ids: Vec<String> = batch
            .entries
            .iter()
            .map(|entry| entry.message_id.clone())
            .collect();
        {
            let mut qmap = self.notification_queued_at.write().await;
            for msg_id in &message_ids {
                if qmap.len() >= 4096
                    && !qmap.contains_key(msg_id)
                    && let Some(oldest_k) = qmap
                        .iter()
                        .min_by_key(|(_, ts)| *ts)
                        .map(|(k, _)| k.clone())
                {
                    qmap.remove(&oldest_k);
                }
                qmap.insert(msg_id.clone(), queued_at_ms);
            }
        }
        let payloads: Vec<TimelinePayload> = batch
            .entries
            .iter()
            .map(|entry| TimelinePayload::AgentMessage {
                message_id: entry.message_id.clone(),
                kind: entry.source.kind,
                source_agent_id: entry.source.source_agent_id.clone(),
                source_host_id: entry.source.source_host_id.clone(),
                source_title: entry.source.source_title.clone(),
                event: entry.source.event.clone(),
                text: entry.body.clone(),
                permission_context: entry.source.permission_context.clone(),
                delivery_status: Some(AgentMessageDeliveryStatus::Queued),
                delivery_turn_id: Some(turn_id.clone()),
                blocking_turn_id: blocking_turn_id.clone(),
                queued_at_ms: Some(queued_at_ms),
                dispatched_at_ms: None,
                settled_at_ms: None,
            })
            .collect();
        let rec_append = batch.recipient_id.clone();
        let tid_append = turn_id.clone();
        let saved_evs = self
            .try_store(move |s| -> anyhow::Result<Vec<TimelineEvent>> {
                let mut out = Vec::with_capacity(payloads.len());
                for payload in payloads {
                    out.push(s.append_timeline_event(
                        &rec_append,
                        1,
                        Some(&tid_append),
                        payload,
                    )?);
                }
                Ok(out)
            })
            .await?;
        for ev in saved_evs {
            let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(ev));
        }

        if blocking_turn_id.is_none() || batch.active_turn_behavior == ActiveTurnBehavior::Interrupt
        {
            let mut tracker = self.unfinalized_prompts.write().await;
            tracker.note_turn_started(&batch.recipient_id, &turn_id);
        }

        if cmd_tx
            .send(DriverCommand::SendPrompt {
                turn_id: turn_id.clone(),
                prompt: wire_prompt,
                behavior: batch.active_turn_behavior,
                origin: PromptOrigin::Agent,
                message_ids: message_ids.clone(),
                message_id: None,
                delivery_receipt: None,
            })
            .await
            .is_err()
        {
            let drop_ts = Utc::now().timestamp_millis();
            {
                let mut qmap = self.notification_queued_at.write().await;
                for msg_id in &message_ids {
                    qmap.remove(msg_id);
                }
            }
            let rec_drop = batch.recipient_id.clone();
            let tid_drop = turn_id.clone();
            if let Ok(dropped_evs) = self
                .with_store(move |s| {
                    let mut out = Vec::new();
                    for msg_id in message_ids {
                        if let Ok((saved_ev, mutated)) = s.append_timeline_event_deduped(
                            &rec_drop,
                            1,
                            Some(&tid_drop),
                            TimelinePayload::AgentMessageDeliveryUpdated {
                                message_id: msg_id,
                                status: AgentMessageDeliveryStatus::Dropped,
                                delivery_turn_id: Some(tid_drop.clone()),
                                blocking_turn_id: None,
                                timestamp_ms: drop_ts,
                            },
                        ) && mutated
                        {
                            out.push(saved_ev);
                        }
                    }
                    out
                })
                .await
            {
                for saved_ev in dropped_evs {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::TimelineLive(saved_ev));
                }
            }
            anyhow::bail!("agent session channel closed");
        }
        Ok(())
    }

    pub(super) async fn prepare_user_prompt_dispatch(
        &self,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        handoff_context: Option<String>,
        message_id: Option<String>,
    ) -> PreparedUserPromptDispatch {
        let turn_id = format!("turn_{}", Uuid::new_v4().simple());
        let msg_id = message_id.unwrap_or_else(|| format!("u_{}", Uuid::new_v4().simple()));
        let visible_text = display_prompt.unwrap_or_else(|| prompt.clone());
        let sanitized = sanitize_human_prompt_for_wire(&prompt, &msg_id);

        // Compute git checkpoint snapshot and prompt augmentations BEFORE appending `UserPrompt`
        // so there is ZERO async `.await` gap between persisting `UserPrompt` and sending
        // `DriverCommand::SendPrompt` to the driver.
        let aid_cwd = agent_id.to_string();
        let prompt_state = self
            .try_store(move |s| -> anyhow::Result<_> {
                let first_turn = !s.has_prompt_history(&aid_cwd)?;
                Ok(s.get_agent(&aid_cwd)?.map(|ag| (ag, first_turn)))
            })
            .await
            .ok()
            .flatten();
        let tree_oid = if let Some((ag, _)) = &prompt_state {
            capture_git_tree_snapshot(Path::new(&ag.cwd)).await
        } else {
            None
        };
        let with_handoff = match handoff_context {
            Some(ctx) => format!("{ctx}\n\n[Latest User Request]\n{sanitized}"),
            None => sanitized.clone(),
        };
        let with_handoff = match prompt_state {
            Some((ag, true)) => {
                self.with_first_turn_memory_for_agent(&ag, &prompt, with_handoff)
                    .await
            }
            _ => with_handoff,
        };
        let with_rules = self
            .augment_prompt_with_path_rules(agent_id, &badges, &sanitized, with_handoff)
            .await;
        let wire_prompt = self
            .augment_prompt_with_workspace_context(agent_id, with_rules)
            .await;
        PreparedUserPromptDispatch {
            turn_id,
            msg_id,
            visible_text,
            badges,
            tree_oid,
            wire_prompt,
        }
    }

    #[allow(clippy::type_complexity)]
    pub(super) async fn commit_prepared_user_prompt_dispatch(
        self: &Arc<Self>,
        agent_id: &str,
        prepared: PreparedUserPromptDispatch,
        behavior: ActiveTurnBehavior,
        record_human_prompt: bool,
    ) -> anyhow::Result<(
        Option<(TimelineEvent, Option<AgentSummary>)>,
        Option<orbit_store::StoredDriverDeferredPrompt>,
    )> {
        // Idempotent check against ALREADY-COMMITTED timeline events: a row only enters
        // `timeline_events` in Phase C AFTER Phase B confirmed driver delivery (R5-07).
        let aid_dup = agent_id.to_string();
        let msg_id_check = prepared.msg_id.clone();
        let duplicate_prompt = self
            .try_store(move |s| -> anyhow::Result<bool> {
                Ok(s.has_user_prompt_message_id(&aid_dup, &msg_id_check)?
                    || (!msg_id_check.starts_with("u_q_")
                        && s.has_user_prompt_message_id(&aid_dup, &format!("u_q_{msg_id_check}"))?))
            })
            .await
            .unwrap_or(false);
        if duplicate_prompt {
            tracing::debug!(
                agent_id,
                message_id = %prepared.msg_id,
                "Skipping duplicate UserPrompt persistence/dispatch (already recorded)"
            );
            let finalize_lock = self.prompt_finalize_lock(agent_id, &prepared.msg_id).await;
            let _finalize_guard = finalize_lock.lock().await;
            let files_to_delete = self
                .drain_buffered_events_strict(agent_id, &prepared.msg_id)
                .await?;
            let _ = self
                .finalize_prompt_phase_c3(
                    agent_id,
                    None,
                    &prepared.msg_id,
                    &prepared.turn_id,
                    files_to_delete,
                    None,
                )
                .await?;
            return Ok((None, None));
        }

        let sent_key = (agent_id.to_string(), prepared.msg_id.clone());
        let aid_pre = agent_id.to_string();
        let mid_pre = prepared.msg_id.clone();
        let pre_db_pending = self
            .try_store(move |s| s.get_pending_prompt_dispatch(&aid_pre, &mid_pre))
            .await
            .ok()
            .flatten();
        let pre_recovery = self
            .classify_pending_dispatch(agent_id, &prepared.msg_id, pre_db_pending.clone())
            .await?;
        if let PendingDispatchRecovery::UncertainAfterRestart { turn_id, state } = &pre_recovery {
            anyhow::bail!(
                "Prompt `{}` delivery outcome uncertain after restart (state={state}, turn_id={turn_id}); refusing to fabricate UserPrompt or duplicate send",
                prepared.msg_id
            );
        }
        let verified_intent_pre = match pre_recovery {
            PendingDispatchRecovery::VerifiedDelivered {
                intent,
                dispatched_after_seq,
                ..
            } => Some((intent, dispatched_after_seq)),
            PendingDispatchRecovery::KnownUnsent
            | PendingDispatchRecovery::InFlightAttachToShim { .. }
            | PendingDispatchRecovery::UncertainAfterRestart { .. } => None,
        };

        let (captured_live, mut permit_opt) = if verified_intent_pre.is_some() {
            (None, None)
        } else {
            let (captured_gen, cmd_tx) = {
                let live_guard = self.live_agents.read().await;
                let Some(entry) = live_guard.get(agent_id) else {
                    anyhow::bail!("agent session not active");
                };
                if entry.cmd_tx.is_closed() {
                    anyhow::bail!("agent session channel closed");
                }
                (entry.generation, entry.cmd_tx.clone())
            };
            // Reserve bounded channel slot BEFORE writing anything to `timeline_events` so a full
            // channel that closes while waiting NEVER leaves an un-delivered `UserPrompt` in SQLite
            // (R5-07).
            let permit = cmd_tx
                .clone()
                .reserve_owned()
                .await
                .map_err(|_| anyhow::anyhow!("agent session channel closed"))?;
            (Some((captured_gen, cmd_tx)), Some(permit))
        };

        // Phase A: atomically commit write-ahead `state = 'prepared'` in `pending_prompt_dispatches`
        // (0 rows in timeline/FTS) BEFORE Phase B `permit.send`, or return the existing row
        // untouched (`already_existed = true`) (R6-01 / R6-02 / R8-01 / N8-01).
        let (
            effective_turn_id,
            effective_visible_text,
            effective_badges,
            effective_tree_oid,
            should_run_phase_b,
            mut deferred_driver_prompt,
            verified_after_seq,
        ) = if let Some((intent, after_seq)) = verified_intent_pre {
            drop(permit_opt.take());
            (
                intent.turn_id,
                intent.visible_text,
                intent.badges,
                intent.tree_oid,
                false,
                intent.deferred_driver_prompt,
                after_seq,
            )
        } else {
            let aid_a = agent_id.to_string();
            let tid_a = pre_db_pending
                .as_ref()
                .map(|r| r.turn_id.clone())
                .unwrap_or_else(|| prepared.turn_id.clone());
            let mid_a = prepared.msg_id.clone();
            let vis_a = pre_db_pending
                .as_ref()
                .map(|r| r.visible_text.clone())
                .unwrap_or_else(|| prepared.visible_text.clone());
            let badges_a = pre_db_pending
                .as_ref()
                .map(|r| r.badges.clone())
                .unwrap_or_else(|| prepared.badges.clone());
            let tree_oid_a = pre_db_pending
                .as_ref()
                .map(|r| r.tree_oid.clone())
                .unwrap_or_else(|| prepared.tree_oid.clone());
            let (shim_gen_a, prep_seq_a) = {
                let live_guard = self.live_agents.read().await;
                live_guard
                    .get(agent_id)
                    .map(|e| {
                        (
                            e.shim_generation_id.clone(),
                            e.persisted_shim_seq.load(Ordering::Acquire),
                        )
                    })
                    .unwrap_or_default()
            };
            let shim_inst_a = self.live_shim_instance_id(agent_id).await;
            let claimed = match self
                .try_store(
                    move |s| -> anyhow::Result<orbit_store::StoredPendingPromptDispatch> {
                        let row = s.record_pending_prompt_dispatch_with_shim_identity(
                            &orbit_store::ProtectiveQueueCommitRequest {
                                agent_id: &aid_a,
                                queue_id: "",
                                turn_id: &tid_a,
                                message_id: &mid_a,
                                visible_text: &vis_a,
                                badges: badges_a,
                                tree_oid: tree_oid_a.as_deref(),
                            },
                            None,
                            &shim_gen_a,
                            &shim_inst_a,
                            prep_seq_a,
                        )?;
                        Ok(row)
                    },
                )
                .await
            {
                Ok(row) => row,
                Err(err) => {
                    drop(permit_opt);
                    return Err(err);
                }
            };
            if claimed.already_existed {
                match self
                    .classify_pending_dispatch(agent_id, &prepared.msg_id, Some(claimed.clone()))
                    .await?
                {
                    PendingDispatchRecovery::VerifiedDelivered {
                        intent,
                        dispatched_after_seq,
                        ..
                    } => {
                        drop(permit_opt.take());
                        if !claimed.is_delivered() {
                            let aid_m = agent_id.to_string();
                            let mid_m = prepared.msg_id.clone();
                            let def_m = intent.deferred_driver_prompt.clone();
                            self.try_store(move |s| -> anyhow::Result<()> {
                                s.mark_pending_prompt_dispatch_delivered_atomic(
                                    &aid_m,
                                    &mid_m,
                                    def_m.as_ref(),
                                )?;
                                Ok(())
                            })
                            .await?;
                        }
                        (
                            intent.turn_id,
                            intent.visible_text,
                            intent.badges,
                            intent.tree_oid,
                            false,
                            intent.deferred_driver_prompt,
                            dispatched_after_seq,
                        )
                    }
                    PendingDispatchRecovery::UncertainAfterRestart { turn_id, state } => {
                        drop(permit_opt);
                        anyhow::bail!(
                            "Prompt `{}` delivery outcome uncertain after restart (state={state}, turn_id={turn_id}); refusing to fabricate UserPrompt or duplicate send",
                            prepared.msg_id
                        );
                    }
                    PendingDispatchRecovery::KnownUnsent
                    | PendingDispatchRecovery::InFlightAttachToShim { .. } => (
                        claimed.turn_id,
                        claimed.visible_text,
                        claimed.badges,
                        claimed.tree_oid,
                        true,
                        None,
                        None,
                    ),
                }
            } else {
                (
                    claimed.turn_id,
                    claimed.visible_text,
                    claimed.badges,
                    claimed.tree_oid,
                    true,
                    None,
                    None,
                )
            }
        };

        // Phase B: enqueue `SendPrompt { ..., delivery_receipt: Some(receipt) }` while recording
        // `awaiting_ack`, release `live_agents` + `unfinalized_prompts`, and await receiver-loop
        // `PromptDeliveryReceipt` confirmation matching `message_id` BEFORE marking `sent` /
        // `'delivered'` or entering Phase C (R6-01 / R6-02 / R8-01 / R9-01).
        if should_run_phase_b {
            enum PhaseBStep {
                AlreadyDelivered(Option<orbit_store::StoredDriverDeferredPrompt>),
                AlreadyInFlight,
                SentAwaitingAck(
                    tokio::sync::oneshot::Receiver<Option<String>>,
                    mpsc::Sender<DriverCommand>,
                    Arc<std::sync::atomic::AtomicU8>,
                    Arc<std::sync::atomic::AtomicU8>,
                    Arc<std::sync::Mutex<Option<(String, bool)>>>,
                ),
                FailedBeforeSend,
            }
            let step = if let Some((captured_gen, ref cmd_tx)) = captured_live {
                let live_guard = self.live_agents.read().await;
                let cur_gen = self.current_generation(agent_id).await;
                let still_live = cur_gen == captured_gen
                    && live_guard.get(agent_id).is_some_and(|entry| {
                        entry.generation == captured_gen && entry.cmd_tx.same_channel(cmd_tx)
                    })
                    && !cmd_tx.is_closed();
                if !still_live {
                    PhaseBStep::FailedBeforeSend
                } else {
                    #[cfg(test)]
                    {
                        let barrier = self
                            .protective_flush_phase_b_live_read_barrier
                            .read()
                            .await
                            .clone();
                        if let Some(b) = barrier {
                            b.wait().await;
                            b.wait().await;
                        }
                    }
                    let mut tracker = self.unfinalized_prompts.write().await;
                    if let Some(existing_sent) = tracker.sent.get(&sent_key) {
                        let existing_deferred = existing_sent.deferred_driver_prompt.clone();
                        drop(permit_opt.take());
                        PhaseBStep::AlreadyDelivered(existing_deferred)
                    } else if tracker.awaiting_ack.contains_key(&sent_key) {
                        drop(permit_opt.take());
                        PhaseBStep::AlreadyInFlight
                    } else if cmd_tx.is_closed() {
                        drop(permit_opt.take());
                        PhaseBStep::FailedBeforeSend
                    } else if let Some(reserved_permit) = permit_opt.take() {
                        let evt_tx_opt = live_guard.get(agent_id).and_then(|e| e.evt_tx.clone());
                        let uses_event_stream_barrier = evt_tx_opt.is_some();
                        let (receipt, receipt_rx) = if let Some(evt_tx) = evt_tx_opt {
                            PromptDeliveryReceipt::pair_with_event_stream(
                                effective_turn_id.clone(),
                                Some(prepared.msg_id.clone()),
                                evt_tx,
                            )
                        } else {
                            PromptDeliveryReceipt::pair()
                        };
                        let acked_flag = receipt.acked_flag();
                        let barrier_emitted_flag = receipt.barrier_emitted_flag();
                        let dispatch_state_flag = receipt.dispatch_state_flag();
                        let deferred_priority_flag = receipt.deferred_priority_flag();
                        let rejected_slot = receipt.rejected_slot();
                        tracker.begin_awaiting_ack(
                            agent_id,
                            &prepared.msg_id,
                            UnfinalizedSentPrompt {
                                turn_id: effective_turn_id.clone(),
                                visible_text: effective_visible_text.clone(),
                                badges: effective_badges.clone(),
                                tree_oid: effective_tree_oid.clone(),
                                deferred_driver_prompt: None,
                            },
                            acked_flag,
                            barrier_emitted_flag,
                            uses_event_stream_barrier,
                        );
                        reserved_permit.send(DriverCommand::SendPrompt {
                            turn_id: effective_turn_id.clone(),
                            prompt: prepared.wire_prompt.clone(),
                            behavior,
                            origin: PromptOrigin::Human,
                            message_ids: Vec::new(),
                            message_id: Some(prepared.msg_id.clone()),
                            delivery_receipt: Some(receipt),
                        });
                        PhaseBStep::SentAwaitingAck(
                            receipt_rx,
                            cmd_tx.clone(),
                            dispatch_state_flag,
                            deferred_priority_flag,
                            rejected_slot,
                        )
                    } else {
                        PhaseBStep::FailedBeforeSend
                    }
                }
            } else {
                PhaseBStep::FailedBeforeSend
            };

            match step {
                PhaseBStep::AlreadyDelivered(existing_deferred) => {
                    deferred_driver_prompt = existing_deferred;
                    let aid_m = agent_id.to_string();
                    let mid_m = prepared.msg_id.clone();
                    let def_c = deferred_driver_prompt.clone();
                    self.try_store(move |s| -> anyhow::Result<()> {
                        s.mark_pending_prompt_dispatch_delivered_atomic(
                            &aid_m,
                            &mid_m,
                            def_c.as_ref(),
                        )?;
                        Ok(())
                    })
                    .await?;
                }
                PhaseBStep::AlreadyInFlight => {
                    drop(permit_opt);
                    anyhow::bail!(
                        "Prompt `{}` delivery already in flight awaiting acknowledgment",
                        prepared.msg_id
                    );
                }
                PhaseBStep::SentAwaitingAck(
                    receipt_rx,
                    cmd_tx_watch,
                    dispatch_state_flag,
                    deferred_priority_flag,
                    rejected_slot,
                ) => {
                    deferred_driver_prompt = self
                        .await_prompt_delivery_receipt(
                            agent_id,
                            &prepared.msg_id,
                            &effective_turn_id,
                            receipt_rx,
                            cmd_tx_watch,
                            dispatch_state_flag,
                            deferred_priority_flag,
                            rejected_slot,
                            &prepared.wire_prompt,
                            PromptOrigin::Human,
                            behavior,
                            &[],
                        )
                        .await?;
                }
                PhaseBStep::FailedBeforeSend => {
                    drop(permit_opt);
                    {
                        let mut tracker = self.unfinalized_prompts.write().await;
                        tracker.record_failed_before_send(
                            agent_id,
                            &prepared.msg_id,
                            &effective_turn_id,
                        );
                    }
                    let aid_del = agent_id.to_string();
                    let mid_del = prepared.msg_id.clone();
                    let tid_del = effective_turn_id.clone();
                    if self
                        .try_store(move |s| -> anyhow::Result<bool> {
                            Ok(s.cancel_unsent_prompt_dispatch(&aid_del, &mid_del, &tid_del)?)
                        })
                        .await
                        .is_ok()
                    {
                        self.unfinalized_prompts
                            .write()
                            .await
                            .clear_failed_before_send(agent_id, &prepared.msg_id);
                    }
                    anyhow::bail!("agent session channel closed");
                }
            }
        } else {
            drop(permit_opt);
            let promoted_uncertain = self
                .confirm_uncertain_prompt_on_live_driver(
                    agent_id,
                    &effective_turn_id,
                    &prepared.msg_id,
                    verified_after_seq,
                )
                .await;
            if let Some(ref deferred) = deferred_driver_prompt {
                let aid_m = agent_id.to_string();
                let mid_m = prepared.msg_id.clone();
                let def_c = deferred.clone();
                self.try_store(move |s| -> anyhow::Result<()> {
                    s.mark_pending_prompt_dispatch_delivered_atomic(&aid_m, &mid_m, Some(&def_c))?;
                    Ok(())
                })
                .await?;
            }
            let mut tracker = self.unfinalized_prompts.write().await;
            if !tracker.sent.contains_key(&sent_key) {
                tracker.register_dispatched(
                    agent_id,
                    &prepared.msg_id,
                    UnfinalizedSentPrompt {
                        turn_id: effective_turn_id.clone(),
                        visible_text: effective_visible_text.clone(),
                        badges: effective_badges.clone(),
                        tree_oid: effective_tree_oid.clone(),
                        deferred_driver_prompt: deferred_driver_prompt.clone(),
                    },
                    promoted_uncertain,
                );
            } else if promoted_uncertain {
                tracker.note_turn_started(agent_id, &effective_turn_id);
            }
        }

        // Phase C1 (R10-03 / R10-04): idempotently commit `UserPrompt` (with exact original
        // `effective_turn_id`) + FTS5 + checkpoint + `read_seq`; leave `pending_prompt_dispatches`
        // and replay checkpoints intact until Phase C3 clears them after strict replay completes.
        let aid_persist = agent_id.to_string();
        let tid_persist = effective_turn_id;
        let msg_id = prepared.msg_id;
        let visible_text = effective_visible_text;
        let badges = effective_badges;
        let tree_oid = effective_tree_oid;
        let (outcome, read_ag_opt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let outcome = s.finalize_prompt_dispatch_step_c1(
                    orbit_store::ProtectiveQueueCommitRequest {
                        agent_id: &aid_persist,
                        queue_id: "",
                        turn_id: &tid_persist,
                        message_id: &msg_id,
                        visible_text: &visible_text,
                        badges,
                        tree_oid: tree_oid.as_deref(),
                    },
                )?;
                if record_human_prompt
                    && let orbit_store::ProtectiveQueueCommitOutcome::Committed(ref ev) = outcome
                {
                    let _ = s.touch_agent_human_prompt_at(&aid_persist, ev.timestamp);
                }
                let read_ag = s.get_agent(&aid_persist).ok().flatten();
                Ok((outcome, read_ag))
            })
            .await?;

        if let Some(timers) = self.conditional_timers().await {
            timers.notify_agent_message(agent_id, Some("user")).await;
        }
        match outcome {
            orbit_store::ProtectiveQueueCommitOutcome::Committed(ev) => {
                Ok((Some((*ev, read_ag_opt)), deferred_driver_prompt))
            }
            orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt
            | orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => {
                Ok((None, deferred_driver_prompt))
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn dispatch_user_prompt_with_handoff(
        self: &Arc<Self>,
        agent_id: &str,
        prompt: String,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        handoff_context: Option<String>,
        behavior: ActiveTurnBehavior,
        message_id: Option<String>,
        record_human_prompt: bool,
        _allow_redeliver_if_persisted: bool,
    ) -> anyhow::Result<()> {
        let prompt_for_blocked = prompt.clone();
        let prepared = self
            .prepare_user_prompt_dispatch(
                agent_id,
                prompt,
                display_prompt,
                badges,
                handoff_context,
                message_id,
            )
            .await;
        let committed_msg_id = prepared.msg_id.clone();
        let committed_turn_id = prepared.turn_id.clone();
        self.slots.with_state_mut(agent_id, |st| {
            st.turn_hit_quota = false;
            st.turn_last_assistant_text = None;
        });
        if record_human_prompt && let Some(mgr) = self.account_slots().await {
            mgr.record_blocked_prompt(agent_id, committed_msg_id.clone(), prompt_for_blocked)
                .await;
        }
        let (committed_opt, deferred_driver_prompt) = self
            .commit_prepared_user_prompt_dispatch(agent_id, prepared, behavior, record_human_prompt)
            .await?;
        if let Some((ev, read_ag_opt)) = committed_opt {
            if let Some(read_ag) = read_ag_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(read_ag));
            }
            let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(ev));
        }
        let finalize_lock = self.prompt_finalize_lock(agent_id, &committed_msg_id).await;
        let _finalize_guard = finalize_lock.lock().await;
        let files_to_delete = self
            .drain_buffered_events_strict(agent_id, &committed_msg_id)
            .await?;
        let _ = self
            .finalize_prompt_phase_c3(
                agent_id,
                None,
                &committed_msg_id,
                &committed_turn_id,
                files_to_delete,
                deferred_driver_prompt,
            )
            .await?;
        Ok(())
    }

    pub(super) fn format_handoff_tool_call(
        call_id: &str,
        status: orbit_protocol::ToolCallStatus,
        detail: &orbit_protocol::ToolCallDetail,
    ) -> Option<String> {
        let status_slug = match status {
            orbit_protocol::ToolCallStatus::Running => "running",
            orbit_protocol::ToolCallStatus::Completed => "completed",
            orbit_protocol::ToolCallStatus::Failed => "failed",
            orbit_protocol::ToolCallStatus::Denied => "denied",
        };
        let clip = |raw: &str, cap: usize| -> String {
            let trimmed = raw.trim();
            if trimmed.chars().count() <= cap {
                trimmed.to_string()
            } else {
                let prefix: String = trimmed.chars().take(cap.saturating_sub(14)).collect();
                format!("{prefix} ...[clipped]")
            }
        };
        match detail {
            orbit_protocol::ToolCallDetail::Shell {
                command,
                exit_code,
                output_preview,
                ..
            } => {
                let mut line = format!(
                    "Tool call [{call_id}] ({status_slug}) Shell: `{}`",
                    clip(command, 240)
                );
                if let Some(code) = exit_code {
                    line.push_str(&format!(" -> rc={code}"));
                }
                if let Some(out) = output_preview.as_deref().filter(|s| !s.trim().is_empty()) {
                    line.push_str(&format!(" | {}", clip(out, 400)));
                }
                Some(line)
            }
            orbit_protocol::ToolCallDetail::FileRead {
                path,
                start_line,
                end_line,
            } => {
                let range = match (start_line, end_line) {
                    (Some(s), Some(e)) => format!(":{s}-{e}"),
                    (Some(s), None) => format!(":{s}"),
                    _ => String::new(),
                };
                Some(format!(
                    "Tool call [{call_id}] ({status_slug}) FileRead: {path}{range}"
                ))
            }
            orbit_protocol::ToolCallDetail::FileEdit { path, unified_diff } => {
                let mut line = format!("Tool call [{call_id}] ({status_slug}) FileEdit: {path}");
                if let Some(diff) = unified_diff.as_deref().filter(|s| !s.trim().is_empty()) {
                    line.push_str(&format!("\n{}", clip(diff, 600)));
                }
                Some(line)
            }
            orbit_protocol::ToolCallDetail::Search { query, scope } => {
                let sc = scope
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or("*");
                Some(format!(
                    "Tool call [{call_id}] ({status_slug}) Search `{}` in {sc}",
                    clip(query, 200)
                ))
            }
            orbit_protocol::ToolCallDetail::Subagent {
                role,
                prompt_preview,
                ..
            } => Some(format!(
                "Tool call [{call_id}] ({status_slug}) Subagent({role}): {}",
                clip(prompt_preview, 240)
            )),
            orbit_protocol::ToolCallDetail::Generic {
                tool_name,
                arguments_json,
            } => Some(format!(
                "Tool call [{call_id}] ({status_slug}) {tool_name} {}",
                clip(arguments_json, 320)
            )),
        }
    }

    pub(super) fn build_handoff_context_from_store(
        store: &OrbitStore,
        agent_id: &str,
    ) -> Option<String> {
        const TAIL_FETCH_LIMIT: usize = 2_000;
        const MAX_HANDOFF_CHARS: usize = 65_536;
        const HEADER: &str = "[Prior Conversation Context in this Workspace]\n";
        const RECENT_CAP: usize = 4_000;
        const OLDER_CAP: usize = 600;

        let (events, total_events) = store.fetch_timeline_tail(agent_id, TAIL_FETCH_LIMIT).ok()?;
        let pre_window_omitted = total_events.saturating_sub(events.len());
        let mut entries: Vec<String> = Vec::new();
        for ev in events {
            match ev.payload {
                TimelinePayload::UserPrompt { text, badges, .. } => {
                    let body = if !text.trim().is_empty() {
                        text.trim().to_string()
                    } else if !badges.is_empty() {
                        let summary: Vec<&str> = badges.iter().map(|b| b.label.as_str()).collect();
                        summary.join(" ")
                    } else {
                        continue;
                    };
                    entries.push(format!("User: {body}"));
                }
                TimelinePayload::AssistantMessage {
                    text,
                    streaming: false,
                    ..
                } => {
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        entries.push(format!("Assistant: {trimmed}"));
                    }
                }
                TimelinePayload::ToolCall {
                    call_id,
                    status,
                    detail,
                    ..
                } => {
                    if let Some(formatted) =
                        Self::format_handoff_tool_call(&call_id, status, &detail)
                    {
                        entries.push(formatted);
                    }
                }
                TimelinePayload::PermissionRequest {
                    plan_approval: Some(plan),
                    ..
                } => {
                    let title = plan
                        .plan_title
                        .as_deref()
                        .filter(|s| !s.trim().is_empty())
                        .unwrap_or("Implementation Plan");
                    let body = plan.plan_markdown.trim();
                    if !body.is_empty() {
                        entries.push(format!("Plan ({title}): {body}"));
                    }
                }
                _ => {}
            }
        }
        if entries.is_empty() {
            return None;
        }

        // Pack newest entries first (tail-first) within strict char budget, then reverse back to
        // chronological order so the most recent turns, tools, and plans are never dropped.
        let omission_reserve = 96usize;
        let budget = MAX_HANDOFF_CHARS
            .saturating_sub(HEADER.chars().count())
            .saturating_sub(omission_reserve)
            .max(256);

        let mut kept_rev: Vec<String> = Vec::new();
        let mut used_chars = 0usize;
        for (rev_idx, raw_entry) in entries.iter().rev().enumerate() {
            let entry_cap = if rev_idx < 16 { RECENT_CAP } else { OLDER_CAP };
            let entry = if raw_entry.chars().count() <= entry_cap {
                raw_entry.clone()
            } else {
                let prefix: String = raw_entry
                    .chars()
                    .take(entry_cap.saturating_sub(14))
                    .collect();
                format!("{prefix} ...[clipped]")
            };
            let sep_chars = if kept_rev.is_empty() { 0 } else { 2 };
            let entry_chars = entry.chars().count();
            if used_chars + sep_chars + entry_chars > budget {
                if kept_rev.is_empty() {
                    let hard_cap = budget.saturating_sub(14).max(32);
                    let clipped: String = entry.chars().take(hard_cap).collect();
                    kept_rev.push(format!("{clipped} ...[clipped]"));
                }
                break;
            }
            kept_rev.push(entry);
            used_chars += sep_chars + entry_chars;
        }

        let packed_omitted = entries.len().saturating_sub(kept_rev.len());
        let total_omitted = pre_window_omitted.saturating_add(packed_omitted);
        let mut ordered: Vec<String> = Vec::with_capacity(kept_rev.len() + 1);
        if total_omitted > 0 {
            ordered.push(format!(
                "[... omitted {total_omitted} earlier timeline items due to handoff budget ...]"
            ));
        }
        ordered.extend(kept_rev.into_iter().rev());

        let mut out = format!("{HEADER}{}", ordered.join("\n\n"));
        if out.chars().count() > MAX_HANDOFF_CHARS {
            // Hard clamp preserving tail context strictly under MAX_HANDOFF_CHARS.
            let body_cap = MAX_HANDOFF_CHARS.saturating_sub(HEADER.chars().count() + 48);
            let joined = ordered.join("\n\n");
            let total_c = joined.chars().count();
            let skip = total_c.saturating_sub(body_cap);
            let tail: String = joined.chars().skip(skip).collect();
            out = format!("{HEADER}[... omitted earlier prefix ...]\n\n{tail}");
            if out.chars().count() > MAX_HANDOFF_CHARS {
                out = out.chars().take(MAX_HANDOFF_CHARS).collect();
            }
        }
        Some(out)
    }

    #[cfg(test)]
    pub(super) fn build_handoff_context(&self, agent_id: &str) -> Option<String> {
        Self::build_handoff_context_from_store(&self.store, agent_id)
    }

    /// Match workspace/user path-scoped glob rules against mentioned/edited paths and `@rule:` tokens,
    /// deduplicating unchanged rules across turns within the same session so prompt prefixes stay clean.
    pub(super) async fn augment_prompt_with_path_rules(
        &self,
        agent_id: &str,
        badges: &[PromptBadge],
        signal_source: &str,
        prompt: String,
    ) -> String {
        if prompt.trim_start().starts_with("<WORKSPACE_RULES>") {
            return prompt;
        }
        let aid = agent_id.to_string();
        let Ok(Some((agent, edited_paths))) = self
            .with_store(move |s| {
                let agent = s.get_agent(&aid).ok().flatten()?;
                if agent.background {
                    return None;
                }
                let edited_paths: Vec<String> = s
                    .list_active_workspace_events(&agent.workspace_id, 24)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|ev| ev.kind == WorkspaceEventKind::FileEdited)
                    .filter_map(|ev| ev.file_path)
                    .collect();
                Some((agent, edited_paths))
            })
            .await
        else {
            return prompt;
        };
        let (active_paths, manual_rules) = crate::rules::extract_prompt_rule_signals(
            signal_source,
            badges,
            &agent.cwd,
            &edited_paths,
        );

        let mut prior_hashes = self
            .slots
            .with_existing_state(agent_id, |st| st.injected_rule_hashes.clone())
            .unwrap_or_default();
        let home_dir = self.home_dir.clone();
        let cwd = PathBuf::from(&agent.cwd);
        let (matched, updated_hashes) = tokio::task::spawn_blocking(move || {
            let res = crate::rules::match_rules_for_workspace_dedup(
                &home_dir,
                Some(&cwd),
                &active_paths,
                &manual_rules,
                &mut prior_hashes,
            );
            (res, prior_hashes)
        })
        .await
        .unwrap_or_default();

        if !updated_hashes.is_empty() {
            self.slots.with_state_mut(agent_id, |st| {
                st.injected_rule_hashes = updated_hashes;
            });
        }

        if matched.injected_markdown.is_empty() {
            prompt
        } else {
            format!("{}\n\n{prompt}", matched.injected_markdown)
        }
    }

    pub(super) async fn with_first_turn_memory_for_agent(
        &self,
        agent: &AgentSummary,
        query: &str,
        prompt: String,
    ) -> String {
        if !agent.is_personal_router() {
            return self.with_first_turn_memory(&agent.cwd, query, prompt).await;
        }
        let router_mem_dir = self.home_dir.join("router_memory");
        let mut sections: Vec<String> = Vec::new();
        if router_mem_dir.is_dir() {
            let root = router_mem_dir.to_string_lossy().to_string();
            if let Ok(ctx) = self
                .memory
                .build_confirmed_memory_context(
                    &root,
                    query,
                    self.memory.config.auto_inject_budget_tokens,
                )
                .await
                && !ctx.is_empty()
            {
                sections.push(ctx);
            }
        }
        let share_hermes = if let Some(router) = self.personal_router().await {
            router.config().await.share_host_hermes_memory
        } else {
            true
        };
        if share_hermes && let Some(home) = crate::platform::resolve_user_home_dir() {
            let hermes_memories_dir = home.join(".hermes/memories");
            if let Some(hermes_ctx) = read_hermes_personal_memories(&hermes_memories_dir).await {
                sections.push(hermes_ctx);
            }
        }
        if sections.is_empty() {
            prompt
        } else {
            format!("{}\n\n{prompt}", sections.join("\n\n"))
        }
    }

    pub(super) async fn with_first_turn_memory(
        &self,
        cwd: &str,
        query: &str,
        prompt: String,
    ) -> String {
        match self
            .memory
            .build_confirmed_memory_context(
                cwd,
                query,
                self.memory.config.auto_inject_budget_tokens,
            )
            .await
        {
            Ok(context) if !context.is_empty() => format!("{context}\n\n{prompt}"),
            Err(error) => {
                tracing::warn!(%error,"could not load first-turn project memory");
                prompt
            }
            _ => prompt,
        }
    }

    /// Prepend either the full `<orbit-workspace>` block (Turn 1) or a compact `<orbit-workspace-delta>`
    /// block (Turn 2+) whenever structural peers, shared board, or high-signal events change.
    pub(super) async fn augment_prompt_with_workspace_context(
        &self,
        agent_id: &str,
        prompt: String,
    ) -> String {
        let aid = agent_id.to_string();
        let Ok(Some(agent)) = self.try_store(move |s| s.get_agent(&aid)).await else {
            return prompt;
        };
        if agent.background {
            return prompt;
        }
        if agent.is_personal_router() {
            if let Some(router) = self.personal_router().await
                && let Some(fleet_xml) = router.build_fleet_context_incremental(agent_id).await
            {
                return format!("{fleet_xml}\n\n{prompt}");
            }
            return prompt;
        }

        let prev_state = self
            .slots
            .with_existing_state(agent_id, |st| st.roster_state.clone())
            .flatten();
        let ws_id = agent.workspace_id.clone();
        let aid_ctx = agent_id.to_string();
        let home_dir = self.home_dir.clone();
        let Ok(Some((maybe_xml, next_state))) = self
            .with_store(move |s| {
                let ws = s.get_workspace(&ws_id).ok().flatten()?;
                let peers = s
                    .list_agents_filtered(Some(&ws.workspace_id), false, false, None)
                    .unwrap_or_default();
                let events = s
                    .list_active_workspace_events(&ws.workspace_id, 16)
                    .unwrap_or_default();
                let board = s.get_workspace_board(&ws.workspace_id).ok().flatten();
                build_workspace_roster_context_incremental(
                    s,
                    &home_dir,
                    &ws,
                    &aid_ctx,
                    &peers,
                    &events,
                    board.as_ref(),
                    prev_state.as_ref(),
                )
            })
            .await
        else {
            return prompt;
        };

        self.slots.with_state_mut(agent_id, |st| {
            st.roster_state = Some(next_state);
        });

        match maybe_xml {
            Some(xml) => format!("{xml}\n\n{prompt}"),
            None => prompt,
        }
    }

    #[inline(never)]
    pub(super) fn spawn_finalize_late_confirmed_prompt(
        self: &Arc<Self>,
        agent_id: String,
        row: orbit_store::StoredPendingPromptDispatch,
    ) {
        let this = Arc::clone(self);
        tokio::spawn(Box::pin(async move {
            this.finalize_late_confirmed_prompt(agent_id, row).await;
        }));
    }

    /// Autonomously finalizes a timed-out prompt once the driver/shim confirms late delivery via
    /// `DriverEvent::TurnActivated` (R23-01 recovery without requiring a client retry): commits
    /// `UserPrompt` (C1), strictly replays all buffered/spilled events in order (C2), and clears
    /// the pending dispatch + optional queue row (C3). Must always run on a detached task (never
    /// inline inside `ingest_task`) so `evt_rx` never stalls while draining.
    pub(super) async fn finalize_late_confirmed_prompt(
        self: Arc<Self>,
        agent_id: String,
        row: orbit_store::StoredPendingPromptDispatch,
    ) {
        let queue_lock = self.agent_queue_lock(&agent_id).await;
        let _queue_guard = queue_lock.lock().await;
        let finalize_lock = self.prompt_finalize_lock(&agent_id, &row.message_id).await;
        let _finalize_guard = finalize_lock.lock().await;

        let aid_c1 = agent_id.clone();
        let qid_c1 = row.queue_id.clone().unwrap_or_default();
        let tid_c1 = row.turn_id.clone();
        let mid_c1 = row.message_id.clone();
        let text_c1 = row.visible_text.clone();
        let badges_c1 = row.badges.clone();
        let tree_c1 = row.tree_oid.clone();
        let c1_res = self
            .try_store(move |s| -> anyhow::Result<_> {
                let outcome = s.finalize_prompt_dispatch_step_c1(
                    orbit_store::ProtectiveQueueCommitRequest {
                        agent_id: &aid_c1,
                        queue_id: &qid_c1,
                        turn_id: &tid_c1,
                        message_id: &mid_c1,
                        visible_text: &text_c1,
                        badges: badges_c1,
                        tree_oid: tree_c1.as_deref(),
                    },
                )?;
                if let orbit_store::ProtectiveQueueCommitOutcome::Committed(ref ev) = outcome {
                    let _ = s.touch_agent_human_prompt_at(&aid_c1, ev.timestamp);
                }
                let updated_agent = match &outcome {
                    orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => None,
                    orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt
                    | orbit_store::ProtectiveQueueCommitOutcome::Committed(_) => {
                        s.get_agent(&aid_c1).ok().flatten()
                    }
                };
                Ok((outcome, updated_agent))
            })
            .await;

        let (outcome, updated_agent_opt) = match c1_res {
            Ok(pair) => pair,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    message_id = %row.message_id,
                    turn_id = %row.turn_id,
                    %err,
                    "Autonomous late-delivery finalizer failed at Phase C1"
                );
                return;
            }
        };

        if row.queue_id.is_some() {
            self.slots.with_existing_state_mut(&agent_id, |st| {
                st.suppress_auto_drain = false;
            });
        }
        match outcome {
            orbit_store::ProtectiveQueueCommitOutcome::QueueItemMissing => {}
            orbit_store::ProtectiveQueueCommitOutcome::DuplicatePrompt => {
                if let Some(updated) = updated_agent_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
            orbit_store::ProtectiveQueueCommitOutcome::Committed(ev) => {
                if let Some(timers) = self.conditional_timers().await {
                    timers.notify_agent_message(&agent_id, Some("user")).await;
                }
                if let Some(updated) = updated_agent_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
                let _ = self.broadcast_tx.send(DaemonBroadcast::TimelineLive(*ev));
            }
        }

        let files_to_delete = match self
            .drain_buffered_events_strict(&agent_id, &row.message_id)
            .await
        {
            Ok(files) => files,
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    message_id = %row.message_id,
                    turn_id = %row.turn_id,
                    %err,
                    "Autonomous late-delivery finalizer failed at Phase C2"
                );
                return;
            }
        };

        match self
            .finalize_prompt_phase_c3(
                &agent_id,
                row.queue_id.as_deref(),
                &row.message_id,
                &row.turn_id,
                files_to_delete,
                None,
            )
            .await
        {
            Ok(Some(updated)) => {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
            Ok(None) => {}
            Err(err) => {
                tracing::warn!(
                    agent_id = %agent_id,
                    message_id = %row.message_id,
                    turn_id = %row.turn_id,
                    %err,
                    "Autonomous late-delivery finalizer failed at Phase C3"
                );
            }
        }
    }
}
