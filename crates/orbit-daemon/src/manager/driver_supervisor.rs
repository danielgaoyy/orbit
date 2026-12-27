//! Driver spawn, cold shim reattach hydration, attribution validation, and ingest loop supervision.

#[allow(unused_imports)]
use super::*;

/// Compact static reactive-orchestration directive injected into Antigravity (`agy`) sessions
/// with Orbit MCP enabled. Antigravity exposes external MCP tools lazily and writes server
/// `instructions` to disk (`instructions.md`) rather than injecting them into context, so this
/// static append ensures the model receives the same reactive no-polling contract as native
/// Antigravity subagents without affecting Claude `/btw` prompt-cache parity, Codex
/// `developer_instructions`, or generic ACP first-turn prompts.
pub(crate) const ORBIT_MCP_REACTIVE_WAKEUP_PROMPT: &str = "\
<orbit_mcp_orchestration>\n\
Orbit MCP tools (`create_agent`, `send_agent_prompt`, `spawn_workspace_peer`) run subagents and peers asynchronously with no preset wall-clock timeout and durable finish notifications (`notify_on_finish: true` by default).\n\
- Always spawn subagents via Orbit MCP `create_agent` rather than shelling out to `orbit run`; if a detached background script (`systemd-run`/`nohup`/`cron`) must invoke `orbit run`, pass `--parent \"$ORBIT_AGENT_ID\"` so it stays attached as a hidden Subagent.\n\
- NEVER poll `orbit_agent(action=\"status\")`, `orbit_agent(action=\"activity\")`, `orbit_agent(action=\"list\")`, or `workspace_peers` in a loop while waiting.\n\
- After launching subagent(s), continue independent work or simply end your turn (call no more tools). Orbit monitors worker liveness automatically and wakes this session with an `<orbit-system>` notification on completion, permission requests, or stall/loop advisories.\n\
- Finish notifications queue while your turn is active and deliver once your turn ends, so staying in a polling loop delays delivery.\n\
- Only pass `wait=true` or call `orbit_agent(action=\"wait\")` when you explicitly need a blocking barrier inside the current turn; `outcome: \"still_running\"` means the worker is still alive (do not kill active workers).\n\
- Leave finished subagents unarchived so the user can inspect them in Overview (Orbit reclaims idle runtimes automatically); only call `orbit_agent(action=\"archive\")` if the user asks to hide them, and reserve `kill` for force-stopping an active runaway turn.\n\
</orbit_mcp_orchestration>";

pub(crate) fn resolve_effective_system_prompt_append(
    provider: ProviderKind,
    mcp_enabled: bool,
    is_personal_router: bool,
    router_prompt: Option<String>,
    profile_prompt: Option<String>,
) -> Option<String> {
    let base_prompt = if is_personal_router
        && let Some(rp) = router_prompt
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    {
        Some(rp.to_string())
    } else if mcp_enabled && provider == ProviderKind::Antigravity {
        Some(ORBIT_MCP_REACTIVE_WAKEUP_PROMPT.to_string())
    } else {
        None
    };
    match base_prompt {
        Some(base) => match profile_prompt
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(prof) => Some(format!("{base}\n\n{prof}")),
            None => Some(base),
        },
        None => profile_prompt,
    }
}

pub(super) fn pending_attribution_journal_prefix(
    agent_id: &str,
    shim_generation_id: &str,
) -> String {
    let hash = spill_stem(agent_id, shim_generation_id);
    format!("pending_attr_{hash}")
}

/// Strictly verifies EVERY record in a shim control-response ledger file against the complete
/// 6-tuple `(agent_id, shim_generation_id, shim_instance_id, op_id, sub_index, rpc_key)` in
/// SQLite BEFORE migrating any legacy `(raw + .seal)` pair, settling any operation, or pruning
/// disk files (`R44-02`).
pub(super) fn validate_shim_control_response_records_against_store(
    store: &orbit_store::OrbitStore,
    agent_id: &str,
    shim_generation_id: Option<&str>,
    shim_instance_id: &str,
    records: &[orbit_shim::ShimControlResponseRecord],
) -> std::io::Result<()> {
    let norm_inst = shim_instance_id.trim();
    for rec in records {
        let rk = rec.control_rpc_key.trim();
        let rec_inst = rec.shim_instance_id.trim();
        let Some((cwid_inst, cwid_op_id, cwid_sub_index, cwid_rk)) =
            orbit_shim::parse_control_write_id(&rec.control_write_id)
        else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record missing or malformed control_write_id",
            ));
        };
        if rec_inst != norm_inst || cwid_inst != norm_inst || cwid_rk != rk {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record physical instance or rpc_key mismatch",
            ));
        }
        let expected_cwid = orbit_providers::driver::control_write_idempotency_key(
            &cwid_inst,
            &cwid_op_id,
            cwid_sub_index,
            &cwid_rk,
        );
        if rec.control_write_id.trim() != expected_cwid {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record non-canonical control_write_id",
            ));
        }
        let binding_ok = store
            .verify_control_op_item_binding(
                &cwid_op_id,
                cwid_sub_index,
                agent_id,
                shim_generation_id,
                norm_inst,
                &cwid_rk,
            )
            .map_err(|e| {
                std::io::Error::other(format!("shim control-response binding query failed: {e}"))
            })?;
        if !binding_ok {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "shim control-response record failed SQLite 6-tuple operation binding check",
            ));
        }
    }
    Ok(())
}

mod boot_snapshot;
mod ingest_loop;
mod reattach;
use boot_snapshot::DriverBootStoreSnapshot;
use ingest_loop::IngestLoopCtx;
use reattach::HydratedDriverReattach;

impl AgentOrchestrator {
    pub(super) fn claude_runtime_dir(&self) -> PathBuf {
        let dir = self.home_dir.join("runtime");
        let abs = if dir.is_absolute() {
            dir
        } else {
            std::env::current_dir()
                .map(|cwd| cwd.join(&dir))
                .unwrap_or(dir)
        };
        crate::platform::canonicalize_clean(&abs)
            .unwrap_or_else(|_| crate::platform::strip_windows_verbatim_prefix(&abs))
    }

    /// Resolve a Unix Domain Socket path guaranteed to fit within platform `sun_path` limits
    /// (104 bytes on Darwin, 108 bytes on Linux), falling back to a verified per-UID `0700` dir.
    pub(super) fn shim_socket_path(&self, kind_prefix: &str, id: &str) -> std::io::Result<PathBuf> {
        use sha2::{Digest, Sha256};
        let mut h = Sha256::new();
        h.update(id.as_bytes());
        let dig = h.finalize();
        let short_id: String = dig[..8].iter().map(|b| format!("{b:02x}")).collect();
        let filename = format!("{kind_prefix}_{short_id}.sock");

        let mut hh = Sha256::new();
        hh.update(self.home_dir.to_string_lossy().as_bytes());
        let hdig = hh.finalize();
        let home_tag: String = hdig[..4].iter().map(|b| format!("{b:02x}")).collect();

        orbit_shim::resolve_private_shim_socket_path(&self.home_dir, &filename, &home_tag)
    }

    pub(super) fn legacy_shim_socket_path(&self, legacy_prefix: &str, id: &str) -> PathBuf {
        self.home_dir
            .join("shims")
            .join(format!("{legacy_prefix}_{id}.sock"))
    }

    /// Awaits asynchronous driver boot readiness (`initialize`, `session/load`, initial config
    /// sync) before starting the prompt delivery acknowledgment clock, preventing false 5s/15s
    /// `send_prompt_failed` timeouts during cold-start/resume handshakes.
    pub(super) async fn wait_for_driver_ready(&self, agent_id: &str) -> anyhow::Result<()> {
        let cur_gen = self.current_generation(agent_id).await;
        let maybe_rx = self
            .slots
            .with_existing_state(agent_id, |st| {
                st.driver_readiness
                    .as_ref()
                    .filter(|(g, _)| *g == cur_gen)
                    .map(|(_, rx)| rx.clone())
            })
            .flatten();
        let Some(mut rx) = maybe_rx else {
            return Ok(());
        };
        let deadline = tokio::time::Instant::now() + DRIVER_BOOT_READY_TIMEOUT;
        loop {
            match &*rx.borrow_and_update() {
                orbit_providers::DriverReadiness::Ready => return Ok(()),
                orbit_providers::DriverReadiness::Failed(reason) => {
                    anyhow::bail!("agent driver failed during startup: {reason}");
                }
                orbit_providers::DriverReadiness::Booting => {}
            }
            match tokio::time::timeout_at(deadline, rx.changed()).await {
                Ok(Ok(())) => continue,
                Ok(Err(_)) => {
                    return match &*rx.borrow() {
                        orbit_providers::DriverReadiness::Ready => Ok(()),
                        orbit_providers::DriverReadiness::Failed(reason) => {
                            anyhow::bail!("agent driver failed during startup: {reason}");
                        }
                        orbit_providers::DriverReadiness::Booting => {
                            anyhow::bail!("agent driver exited before finishing startup");
                        }
                    };
                }
                Err(_) => {
                    anyhow::bail!(
                        "timed out after {}s waiting for agent driver startup to complete",
                        DRIVER_BOOT_READY_TIMEOUT.as_secs()
                    );
                }
            }
        }
    }

    pub(super) fn get_or_resume_driver<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
    ) -> std::pin::Pin<
        Box<
            dyn std::future::Future<Output = anyhow::Result<mpsc::Sender<DriverCommand>>>
                + Send
                + 'a,
        >,
    > {
        Box::pin(async move {
            if let Some(tx) = self.live_agent_tx(agent_id).await {
                return Ok(tx);
            }

            let start_lock = self.agent_start_lock(agent_id).await;
            let _start_guard = start_lock.lock().await;

            // Re-check after acquiring the per-agent startup lock so concurrent eager-fork startup
            // and user `send_prompt` share the same live shim without socket collision.
            //
            // R13-01 / R14-01: If a naturally exited provider's closed `cmd_tx` still sits in
            // `live_agents`, DO NOT abort `ingest_task` or bump generation while it is still
            // draining `evt_rx`! Wait across poll windows monitoring `ingest_progress`: as long as
            // the old consumer keeps advancing `ingest_progress`, keep waiting until EOF + clean
            // exit. Even if truly stalled with zero progress for the entire patience window, return
            // a retryable error WITHOUT aborting or evicting the draining consumer (preserving
            // every queued event). Only synthetic test entries without an event stream (`evt_tx:
            // None`) use the 50 ms fallback eviction; explicit stops continue to use
            // `stop_and_wait_driver`'s immediate cancellation policy.
            const NATURAL_EXIT_PROGRESS_POLL_WINDOW: std::time::Duration =
                std::time::Duration::from_secs(2);
            const NATURAL_EXIT_MAX_STALLED_WINDOWS: usize = 15;
            const SYNTHETIC_ENTRY_DRAIN_TIMEOUT: std::time::Duration =
                std::time::Duration::from_millis(50);

            let drain_target = {
                let live_guard = self.live_agents.read().await;
                if let Some(entry) = live_guard.get(agent_id) {
                    if !entry.cmd_tx.is_closed() {
                        return Ok(entry.cmd_tx.clone());
                    }
                    Some((
                        entry.generation,
                        Arc::clone(&entry.done_notify),
                        Arc::clone(&entry.ingest_progress),
                        entry.evt_tx.is_some(),
                    ))
                } else {
                    None
                }
            };
            if let Some((stale_gen, done_notify, ingest_progress, has_evt_stream)) = drain_target {
                if has_evt_stream {
                    let mut stalled_windows = 0usize;
                    loop {
                        let notified = done_notify.notified();
                        tokio::pin!(notified);
                        notified.as_mut().enable();
                        let still_present = self
                            .live_agents
                            .read()
                            .await
                            .get(agent_id)
                            .is_some_and(|e| e.generation == stale_gen);
                        if !still_present {
                            break;
                        }
                        let progress_before = ingest_progress.load(Ordering::Acquire);
                        match tokio::time::timeout(NATURAL_EXIT_PROGRESS_POLL_WINDOW, notified)
                            .await
                        {
                            Ok(()) => continue,
                            Err(_) => {
                                let progress_after = ingest_progress.load(Ordering::Acquire);
                                if progress_after != progress_before {
                                    stalled_windows = 0;
                                    continue;
                                }
                                stalled_windows += 1;
                                if stalled_windows >= NATURAL_EXIT_MAX_STALLED_WINDOWS {
                                    anyhow::bail!(
                                        "previous agent session is still draining pending events into storage; please retry shortly"
                                    );
                                }
                            }
                        }
                    }
                } else {
                    let notified = done_notify.notified();
                    tokio::pin!(notified);
                    notified.as_mut().enable();
                    let still_present = self
                        .live_agents
                        .read()
                        .await
                        .get(agent_id)
                        .is_some_and(|e| e.generation == stale_gen);
                    if still_present {
                        let _ = tokio::time::timeout(SYNTHETIC_ENTRY_DRAIN_TIMEOUT, notified).await;
                    }
                    let leftover = {
                        let mut live_guard = self.live_agents.write().await;
                        if live_guard
                            .get(agent_id)
                            .is_some_and(|e| e.generation == stale_gen && e.cmd_tx.is_closed())
                        {
                            live_guard.remove(agent_id)
                        } else {
                            None
                        }
                    };
                    if let Some(stale) = leftover {
                        stale.ingest_abort.abort();
                        self.unfinalized_prompts
                            .write()
                            .await
                            .clear_live_turn(agent_id);
                        self.clear_pending_requests(agent_id).await;
                        self.keep_awake.mark_agent_idle(agent_id);
                        stale.done_notify.notify_waiters();
                    }
                }
            }

            let aid = agent_id.to_string();
            let (summary, resume_ref) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let summary = s
                        .get_agent(&aid)?
                        .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                    let resume_ref = s.get_persistence_ref(&aid)?;
                    Ok((summary, resume_ref))
                })
                .await?;
            let (executable, _) = self
                .resolve_launch_executable(summary.provider, summary.acp_agent_id.as_deref())
                .await?;
            // R18-01: If a surviving shim is STILL ALIVE on disk (e.g. a previous cold reattach
            // deferred because the shim was `AliveButBusy`), reattach to it preserving its PID and
            // `shim_cursor_generation` instead of resetting generation and killing the live process!
            let surviving_alive = match self.shim_socket_path("a", agent_id).ok() {
                Some(ref sock) if sock.exists() || orbit_shim::pid_file_path(sock).exists() => {
                    probe_existing_shim(sock).await || orbit_shim::is_recorded_shim_alive(sock)
                }
                _ => false,
            };
            let launch_gen = self.bump_generation(agent_id).await;

            Box::pin(self.spawn_and_wire_driver_locked(
                &summary,
                executable,
                resume_ref,
                None,
                false,
                None,
                surviving_alive,
                launch_gen,
            ))
            .await
        })
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn spawn_and_wire_driver(
        self: &Arc<Self>,
        summary: &AgentSummary,
        executable: PathBuf,
        resume_session_id: Option<String>,
        fork_from_session_id: Option<String>,
        native_fork_only: bool,
        explicit_handoff_context: Option<String>,
        reattach_existing_shim: bool,
        expected_gen: u64,
    ) -> anyhow::Result<mpsc::Sender<DriverCommand>> {
        let res = {
            let start_lock = self.agent_start_lock(&summary.agent_id).await;
            let _start_guard = start_lock.lock().await;
            if self.current_generation(&summary.agent_id).await != expected_gen {
                anyhow::bail!("agent session was reset before startup");
            }
            Box::pin(self.spawn_and_wire_driver_locked(
                summary,
                executable,
                resume_session_id,
                fork_from_session_id,
                native_fork_only,
                explicit_handoff_context,
                reattach_existing_shim,
                expected_gen,
            ))
            .await
        };
        if res.is_ok() {
            let orch = Arc::clone(self);
            let aid = summary.agent_id.clone();
            tokio::spawn(async move {
                orch.replay_plan_approval_journals(Some(&aid)).await;
            });
        }
        res
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn spawn_and_wire_driver_locked(
        self: &Arc<Self>,
        summary: &AgentSummary,
        executable: PathBuf,
        resume_session_id: Option<String>,
        fork_from_session_id: Option<String>,
        native_fork_only: bool,
        explicit_handoff_context: Option<String>,
        reattach_existing_shim: bool,
        expected_gen: u64,
    ) -> anyhow::Result<mpsc::Sender<DriverCommand>> {
        let primary_sock = self.shim_socket_path("a", &summary.agent_id)?;
        let legacy_sock = self.legacy_shim_socket_path("agent", &summary.agent_id);
        let shim_socket =
            if reattach_existing_shim && !primary_sock.exists() && legacy_sock.exists() {
                legacy_sock
            } else {
                primary_sock
            };

        if !reattach_existing_shim && resume_session_id.is_none() {
            self.slots.with_existing_state_mut(&summary.agent_id, |st| {
                st.roster_state = None;
                st.injected_rule_hashes.clear();
            });
        }

        let aid_boot = summary.agent_id.clone();
        let profile_id_boot = summary.profile_id.clone();
        let latest_seq_boot = summary.latest_seq;
        let status_boot = summary.status.clone();
        let generated_shim_gen_id = format!("sgen_{}", Uuid::new_v4().simple());
        let generated_shim_gen_boot = generated_shim_gen_id.clone();
        let need_fallback_handoff = explicit_handoff_context.is_none()
            && !reattach_existing_shim
            && (resume_session_id.is_some()
                || fork_from_session_id.is_some()
                || latest_seq_boot > 0);
        // R21-01 / R21-04 / R39-04: Flush any peer-delivered permission journal AND peer-confirmed
        // control settlement handoff log for this agent BEFORE loading boot state, and clear stale
        // per-turn persist-failure latches from any previous driver generation.
        self.flush_permission_delivery_journal(Some(&summary.agent_id))
            .await;
        self.flush_control_settlement_handoff(Some(&summary.agent_id))
            .await;
        if !reattach_existing_shim {
            self.finalize_dead_agent_control_ops(
                &summary.agent_id,
                None,
                "shim/process exited before control response was received",
            )
            .await;
        }
        self.slots.with_existing_state_mut(&summary.agent_id, |st| {
            st.failed_persist_turns.clear();
            st.gap_incomplete_turns.clear();
            st.gap_rebuild_staging.clear();
            st.conflict_blocked_turns.clear();
        });

        // Phase 1: Probe surviving shim socket, inspect write ledger, and run Pass-1 attribution
        // journal validation + atomic gap persistence before mutating any pending dispatch state.
        let probe = self
            .probe_or_reattach_shim(
                summary,
                &shim_socket,
                reattach_existing_shim,
                &generated_shim_gen_id,
            )
            .await?;

        // Phase 2: Load & reconcile authoritative SQLite boot snapshot under `try_store`.
        let boot = self
            .load_driver_boot_store_snapshot(
                aid_boot,
                profile_id_boot,
                latest_seq_boot,
                status_boot,
                generated_shim_gen_boot,
                need_fallback_handoff,
                reattach_existing_shim,
                &probe.shim_reattach_state,
                &probe.extra_queried_dispatched,
                probe.reattach_write_statuses,
            )
            .await?;

        let DriverBootStoreSnapshot {
            extra_dir_strs,
            profile,
            persisted_running_bg_tasks,
            shim_after_seq: confirmed_shim_after_seq,
            shim_generation_id,
            persisted_shim_instance_id,
            persisted_active_turn_id,
            persisted_prior_settled_turn_id,
            delivered_pending_dispatches,
            persisted_turn_step_seq,
            persisted_turn_step_seqs,
            persisted_historical_open_segments,
            persisted_pending_permissions,
            persisted_open_assistant_segments: raw_open_segments,
            main_finalized_item_ids,
            persisted_deferred_prompts,
            persisted_in_flight_prompts,
            persisted_settled_turn_ids,
            settled_within_confirmed_cursor,
            acked_reconciled_message_ids,
            active_replay_checkpoints,
            extra_checkpoint_tails,
            store_fallback_handoff,
            effective_boot_status,
            max_settled_shim_seq,
            active_pending_dispatch_turn_ids,
            healed_phantom_broadcast,
        } = *boot;
        if let Some((healed_ev, mut healed_ag)) = healed_phantom_broadcast {
            let (pending, waiting_on) = self.cached_async_work_snapshot(&healed_ag);
            healed_ag.has_pending_async_work = pending;
            healed_ag.waiting_on = waiting_on;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(healed_ev.into()));
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(healed_ag));
        }

        // Phase 3: Merge 3-source open streaming segments, guard ring-evicted ambiguity, hydrate
        // gap rebuild staging & conflict fences, and assemble `ReattachPersistenceContext`.
        let HydratedDriverReattach {
            persisted_reattach_state,
            persisted_open_assistant_segments,
            persisted_turn_step_seq,
            replay_shim_after_seq,
            has_reattach_frame_gap,
            fallback_fresh_shim_generation_id,
        } = self
            .hydrate_driver_reattach_state(
                summary,
                &shim_socket,
                reattach_existing_shim,
                confirmed_shim_after_seq,
                &shim_generation_id,
                persisted_active_turn_id.as_deref(),
                &delivered_pending_dispatches,
                persisted_turn_step_seq,
                persisted_turn_step_seqs,
                persisted_historical_open_segments,
                persisted_pending_permissions,
                raw_open_segments,
                &main_finalized_item_ids,
                persisted_in_flight_prompts,
                settled_within_confirmed_cursor,
                acked_reconciled_message_ids,
                &active_replay_checkpoints,
                &extra_checkpoint_tails,
                &effective_boot_status,
                max_settled_shim_seq,
                active_pending_dispatch_turn_ids,
                probe.shim_reattach_state,
                probe.extra_queried_dispatched,
                probe.pre_audit,
            )
            .await?;

        let mut extra_dirs: Vec<PathBuf> = extra_dir_strs
            .into_iter()
            .map(|s| crate::expand_host_path(&s))
            .collect();

        let attachments_dir = self.home_dir.join("attachments");
        let _ = tokio::fs::create_dir_all(&attachments_dir).await;
        if !extra_dirs.contains(&attachments_dir) {
            extra_dirs.push(attachments_dir.clone());
        }

        let orch_cfg = self.orch_config.read().await.clone();
        let mcp_enabled = orch_cfg.mcp_inject_enabled
            && profile
                .as_ref()
                .map(|p| p.mcp_policy.enabled)
                .unwrap_or(true);
        let daemon_port = *self.listen_port.read().await;

        let mcp_spec = if mcp_enabled && daemon_port > 0 {
            Some(OrbitMcpLaunchSpec {
                server_name: "orbit".to_string(),
                http_url: format!(
                    "http://127.0.0.1:{daemon_port}/mcp/agents?caller_agent_id={}",
                    summary.agent_id
                ),
                bearer_token: crate::mcp::issue_agent_mcp_token(&self.mcp_token, &summary.agent_id),
                stdio_command: self.effective_orbit_exe(),
                stdio_args: vec![
                    "--home".into(),
                    self.home_dir.to_string_lossy().to_string(),
                    "mcp".into(),
                    "--caller-agent-id".into(),
                    summary.agent_id.clone(),
                ],
            })
        } else {
            None
        };

        let mut extra_env = HashMap::new();
        extra_env.insert("ORBIT_AGENT_ID".into(), summary.agent_id.clone());
        extra_env.insert("ORBIT_WORKSPACE_ID".into(), summary.workspace_id.clone());
        extra_env.insert("ORBIT_HOST_ID".into(), self.host_id.clone());
        if let Some(ref parent_id) = summary.parent_agent_id {
            extra_env.insert("ORBIT_PARENT_AGENT_ID".into(), parent_id.clone());
        }
        if let Some(ref parent_host) = summary.parent_host_id {
            extra_env.insert("ORBIT_PARENT_HOST_ID".into(), parent_host.clone());
        }
        extra_env.insert(
            "ORBIT_HOME".into(),
            self.home_dir.to_string_lossy().to_string(),
        );
        if daemon_port > 0 {
            extra_env.insert(
                "ORBIT_SERVER".into(),
                format!("ws://127.0.0.1:{daemon_port}/ws"),
            );
        }
        #[cfg(windows)]
        let mut isolated = summary
            .account_slot_id()
            .is_some_and(|s| s != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
        let mut started_account_principal_hash: Option<String> = None;
        let mut started_account_slot_id: Option<String> = None;
        let mut fell_back_from_missing_slot = false;
        if summary.provider != ProviderKind::Acp
            && let Some(mgr) = self.account_slots().await
        {
            let explicit_slot = match summary.account_slot_id() {
                Some(explicit) if explicit != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID => {
                    if mgr.get_slot(summary.provider, explicit).await.is_some() {
                        Some(explicit.to_owned())
                    } else {
                        tracing::warn!(
                            agent_id = %summary.agent_id,
                            provider = %summary.provider.slug(),
                            missing_slot_id = %explicit,
                            "configured account slot no longer exists; falling back to provider default"
                        );
                        fell_back_from_missing_slot = true;
                        None
                    }
                }
                Some(explicit) => Some(explicit.to_owned()),
                None => None,
            };
            let effective_slot = match explicit_slot {
                Some(explicit) => Some(explicit),
                None => {
                    let running_load = self.live_running_counts_by_provider_slot().await;
                    mgr.select_slot_for_new_session_with_load(
                        summary.provider,
                        summary.model.as_deref(),
                        &running_load,
                    )
                    .await
                }
            };
            started_account_slot_id = effective_slot.clone();
            let is_default_slot = effective_slot
                .as_deref()
                .is_none_or(|s| s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
            #[cfg(windows)]
            {
                isolated = !is_default_slot;
            }
            if is_default_slot {
                if let Some((_, hash)) = mgr.detected_default_identity(summary.provider).await {
                    started_account_principal_hash = hash;
                }
            } else if let Some(ref sid) = effective_slot {
                let slot_env = mgr.slot_env_for(summary.provider, sid).await;
                extra_env.extend(slot_env);
            }
        }
        #[cfg(windows)]
        orbit_providers::readiness::authorize_session_env(
            summary.provider,
            summary.model.as_deref(),
            isolated,
            &mut extra_env,
            |key| std::env::var(key).ok(),
        );
        if matches!(summary.provider, ProviderKind::ClaudeCode) && daemon_port > 0 {
            extra_env.insert("ORBIT_PRE_TOOL_HOOK".into(), "1".into());
        } else if matches!(summary.provider, ProviderKind::Codex) {
            let cwd_path = PathBuf::from(&summary.cwd);
            let cwd_rules = summary.cwd.clone();
            let has_deny_rule = self
                .try_store(move |s| s.list_permission_rules(Some(&cwd_rules)))
                .await
                .ok()
                .is_some_and(|rules| {
                    rules
                        .iter()
                        .any(|r| matches!(r.decision, orbit_protocol::PermissionRuleDecision::Deny))
                });
            let has_pre_hook = self
                .hooks
                .list_snapshot(Some(&cwd_path))
                .await
                .ok()
                .is_some_and(|snap| {
                    snap.hooks
                        .iter()
                        .any(|h| h.enabled && h.event == orbit_protocol::HookEventKind::PreToolUse)
                });
            if has_deny_rule || has_pre_hook {
                extra_env.insert("ORBIT_STRICT_TOOL_GATING".into(), "1".into());
            }
        }

        let persisted_bg_wait = effective_boot_status.is_waiting();
        let persisted_initializing = matches!(&effective_boot_status, AgentStatus::Initializing);

        let initial_confirmed_shim_seq = confirmed_shim_after_seq
            .filter(|&seq| seq < u64::MAX)
            .unwrap_or(0);
        let initial_replay_shim_seq = replay_shim_after_seq
            .filter(|&seq| seq < u64::MAX)
            .unwrap_or(0);
        // Provider-side tracker passed to `SessionLaunchConfig` (only used internally by the
        // provider during boot/handshake). Daemon cursor persistence NEVER reads this directly
        // (R13-02); instead, `ingest_task` advances the separate consumer-owned
        // `persisted_shim_seq` strictly after ordered `DriverEvent::ShimFrameBoundary` barriers
        // pass through `evt_rx` and all derived events are durably persisted.
        let provider_shim_seq_tracker = Arc::new(AtomicU64::new(initial_replay_shim_seq));
        let persisted_shim_seq = Arc::new(AtomicU64::new(initial_confirmed_shim_seq));
        let deferred_shim_seq = Arc::new(AtomicU64::new(0));
        let persist_error_latched =
            Arc::new(std::sync::atomic::AtomicBool::new(has_reattach_frame_gap));
        let control_settlement_fence = Arc::new(ControlSettlementFence::new());
        let ingest_progress = Arc::new(AtomicU64::new(0));
        let fallback_handoff_context = explicit_handoff_context.or(store_fallback_handoff);

        let acp_spec = if summary.provider == ProviderKind::Acp {
            summary
                .acp_agent_id
                .as_deref()
                .and_then(|id| orbit_providers::get_acp_agent_spec(&self.home_dir, id))
        } else {
            None
        };

        let boundary = crate::sandbox::Boundary::for_shim(
            &self.home_dir,
            Some(&summary.agent_id),
            !matches!(
                summary.provider,
                ProviderKind::ClaudeCode
                    | ProviderKind::Codex
                    | ProviderKind::Antigravity
                    | ProviderKind::Pi
            ),
        )
        .await?;
        let router_prompt = if summary.is_personal_router()
            && let Some(router) = self.personal_router().await
        {
            Some(router.router_system_prompt_for_launch().await)
        } else {
            None
        };
        let effective_system_prompt = resolve_effective_system_prompt_append(
            summary.provider,
            mcp_spec.is_some(),
            summary.is_personal_router(),
            router_prompt,
            profile.and_then(|p| p.system_prompt_append),
        );
        let persisted_active_turn_id_for_hydrate = persisted_active_turn_id.clone();
        let handle = Box::pin(spawn_provider_session(SessionLaunchConfig {
            sandbox: boundary.policy.clone(),
            egress_proxy_url: boundary.url(),
            agent_id: summary.agent_id.clone(),
            provider: summary.provider,
            executable,
            orbit_exe: self.effective_orbit_exe(),
            shim_socket,
            runtime_dir: self.claude_runtime_dir(),
            cwd: PathBuf::from(&summary.cwd),
            extra_dirs,
            attachments_dir: Some(attachments_dir),
            model: summary.model.clone(),
            effort: summary.effort,
            fast_mode: summary.fast_mode,
            mode: summary.mode.clone(),
            resume_session_id,
            fork_from_session_id,
            native_fork_only,
            mcp_spec,
            system_prompt_append: effective_system_prompt,
            extra_env,
            reattach_existing_shim,
            shim_after_seq: replay_shim_after_seq,
            shim_seq_tracker: provider_shim_seq_tracker,
            persisted_active_turn_id,
            persisted_turn_step_seq,
            persisted_open_assistant_segments,
            persisted_deferred_prompts,
            persisted_settled_turn_ids,
            persisted_reattach_state,
            fallback_handoff_context,
            persisted_running_bg_tasks,
            persisted_bg_wait,
            persisted_initializing,
            acp_agent_id: summary.acp_agent_id.clone(),
            acp_spec,
        }))
        .await
        .map_err(|e| anyhow::anyhow!(e))?;

        if self.current_generation(&summary.agent_id).await != expected_gen {
            let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
            anyhow::bail!("agent session was reset during startup");
        }

        // R27-03: Bind the live agent strictly to the ACTUAL physical shim instance! Whenever
        // `reattach_existing_shim == true` fell back inside the provider (`acp_generic.rs:164`
        // etc.) to spawning a FRESH shim (`!handle.reattached_existing_shim`), OR the reattached
        // physical `shim_instance_id` differs from the recorded instance, IMMEDIATELY mint a
        // brand-new `shim_generation_id` and reset the SQLite shim generation BEFORE registering
        // `LiveAgentEntry` so the fresh shim's empty ledger can NEVER cancel an older shim's
        // `'prepared'` intent!
        let actual_shim_instance_id = handle.shim_instance_id.clone().unwrap_or_default();
        let physical_instance_changed = !handle.reattached_existing_shim
            || (!persisted_shim_instance_id.trim().is_empty()
                && !actual_shim_instance_id.trim().is_empty()
                && persisted_shim_instance_id.trim() != actual_shim_instance_id.trim());
        let effective_shim_generation_id = if reattach_existing_shim && physical_instance_changed {
            let new_gen = fallback_fresh_shim_generation_id
                .unwrap_or_else(|| format!("sgen_{}", Uuid::new_v4().simple()));
            let aid_rst = summary.agent_id.clone();
            let new_gen_db = new_gen.clone();
            let inst_db = actual_shim_instance_id.clone();
            self.finalize_dead_agent_control_ops(
                &summary.agent_id,
                Some((&new_gen, &actual_shim_instance_id)),
                "shim/process exited before control response was received",
            )
            .await;
            self.try_store(move |s| {
                s.reset_agent_shim_generation_with_instance(&aid_rst, &new_gen_db, &inst_db)
            })
            .await?;
            persisted_shim_seq.store(0, Ordering::Release);
            new_gen
        } else {
            if !actual_shim_instance_id.trim().is_empty() {
                let aid_inst = summary.agent_id.clone();
                let sgen_inst = shim_generation_id.clone();
                let inst_db = actual_shim_instance_id.clone();
                let _ = self
                    .try_store(move |s| {
                        s.set_agent_shim_instance_id_for_generation(&aid_inst, &sgen_inst, &inst_db)
                    })
                    .await;
            }
            shim_generation_id
        };

        // R14-02 / R15-03: Hydrate active turn attribution and ALL delivered-but-unfinalized spill
        // buffers into `unfinalized_prompts` BEFORE spawning `ingest_task`, without allowing an
        // older unfinalized turn A to overwrite a newer active turn B.
        if reattach_existing_shim
            && handle.reattached_existing_shim
            && !physical_instance_changed
            && (persisted_active_turn_id_for_hydrate.is_some()
                || persisted_prior_settled_turn_id.is_some()
                || !delivered_pending_dispatches.is_empty())
        {
            let spill_dir = self.spill_dir();
            self.unfinalized_prompts
                .write()
                .await
                .hydrate_reattached_turn(
                    &summary.agent_id,
                    persisted_active_turn_id_for_hydrate.as_deref(),
                    persisted_prior_settled_turn_id.as_deref(),
                    &delivered_pending_dispatches,
                    &spill_dir,
                );
        }

        let cmd_tx = handle.cmd_tx.clone();
        let evt_tx_live = handle.evt_tx.clone();
        let ready_rx = handle.ready_rx;
        let done_notify = Arc::new(tokio::sync::Notify::new());

        // Phase 4: Spawn the unified per-generation ingest & shim-cursor supervisor task.
        let ingest_ctx = IngestLoopCtx {
            mgr: Arc::clone(self),
            ag_id: summary.agent_id.clone(),
            expected_gen,
            shim_gen_id: effective_shim_generation_id.clone(),
            persist_error_latched: Arc::clone(&persist_error_latched),
            control_settlement_fence: Arc::clone(&control_settlement_fence),
            last_persisted_shim_seq: persisted_shim_seq.load(Ordering::Acquire),
            persisted_shim_seq: Arc::clone(&persisted_shim_seq),
            deferred_shim_seq: Arc::clone(&deferred_shim_seq),
            ingest_progress: Arc::clone(&ingest_progress),
            clean_journal_epoch: 0,
        };
        let ingest_task = Self::spawn_ingest_loop(
            ingest_ctx,
            handle.evt_rx,
            boundary,
            Arc::clone(&done_notify),
        );

        let fresh_boot_slot_to_persist = if !handle.reattached_existing_shim
            && (summary.account_slot_id().is_none() || fell_back_from_missing_slot)
        {
            started_account_slot_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToOwned::to_owned)
        } else {
            None
        };

        {
            let mut live_guard = self.live_agents.write().await;
            if self.current_generation(&summary.agent_id).await != expected_gen {
                drop(live_guard);
                ingest_task.abort();
                let _ = cmd_tx.send(DriverCommand::Shutdown).await;
                anyhow::bail!("agent session was reset during startup");
            }
            self.slots.with_state_mut(&summary.agent_id, |st| {
                if !actual_shim_instance_id.trim().is_empty() {
                    st.live_shim_instance = Some((expected_gen, actual_shim_instance_id));
                }
                st.driver_readiness = ready_rx.map(|rx| (expected_gen, rx));
                st.started_account_principal_hash = started_account_principal_hash;
                st.started_account_slot_id = started_account_slot_id;
            });
            live_guard.insert(
                summary.agent_id.clone(),
                LiveAgentEntry {
                    generation: expected_gen,
                    shim_generation_id: effective_shim_generation_id,
                    cmd_tx: cmd_tx.clone(),
                    evt_tx: Some(evt_tx_live),
                    done_notify,
                    ingest_abort: ingest_task.abort_handle(),
                    persisted_shim_seq,
                    deferred_shim_seq,
                    persist_error_latched,
                    control_settlement_fence,
                    ingest_progress,
                },
            );
        }

        // Persist the resolved account slot on fresh shim boot when the conversation had no
        // explicit `orbit.account_slot_id` yet (preserving `account_generation`, `persistence_ref`,
        // and `updated_at`) so both daemon restarts and all clients stay aligned with the exact
        // account serving this conversation.
        if let Some(booted_slot) = fresh_boot_slot_to_persist {
            let aid_slot = summary.agent_id.clone();
            let gen_slot = summary.account_generation();
            let clear_pin = fell_back_from_missing_slot;
            if let Ok(Some(updated)) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let mut updated = s.update_agent_account_slot_with_options(
                        &aid_slot,
                        &booted_slot,
                        gen_slot,
                        clear_pin,
                        true,
                        false,
                    )?;
                    if clear_pin
                        && let Some(unpinned) = s.set_agent_account_slot_pinned(&aid_slot, false)?
                    {
                        updated = Some(unpinned);
                    }
                    Ok(updated)
                })
                .await
            {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
        }

        // Ensure OS filesystem watching is active whenever a driver starts or resumes (e.g.,
        // waking a previously `Closed` session whose workspace watch was released while idle).
        if summary.archived_at.is_none()
            && !summary.workspace_id.trim().is_empty()
            && let Some(watcher) = self.workspace_watcher.read().await.clone()
        {
            let ws_id = summary.workspace_id.clone();
            let fallback_cwd = summary.cwd.clone();
            let watch_cwd = self
                .with_store(move |s| {
                    s.get_workspace(&ws_id)
                        .ok()
                        .flatten()
                        .filter(|ws| ws.archived_at.is_none())
                        .map(|ws| ws.cwd)
                })
                .await
                .ok()
                .flatten()
                .unwrap_or(fallback_cwd);
            watcher.watch_workspace_async(&summary.workspace_id, Path::new(&watch_cwd));
        }

        Ok(cmd_tx)
    }

    pub(super) async fn advance_spill_checkpoint_if_needed(
        &self,
        agent_id: &str,
        spill_checkpoint: Option<&SpillReplayCheckpointArg>,
    ) -> anyhow::Result<()> {
        let Some(cp) = spill_checkpoint else {
            return Ok(());
        };
        let aid = agent_id.to_string();
        let mid = cp.message_id.clone();
        let tid = cp.turn_id.clone();
        let spill_index = cp.spill_index;
        let next_byte_offset = cp.next_byte_offset;
        self.try_store(move |s| {
            s.upsert_turn_replay_checkpoint(&aid, &mid, &tid, spill_index, next_byte_offset)
        })
        .await
    }
}
