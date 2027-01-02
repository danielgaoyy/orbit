//! Agent create, fork, archive, delete, rewind, settings/control ops, and startup recovery.

#[allow(unused_imports)]
use super::*;

pub(super) async fn resolve_git_main_checkout_root(path: &Path) -> Option<PathBuf> {
    let out = crate::platform::headless_tokio_command("git")
        .args([
            "-C",
            &path.to_string_lossy(),
            "rev-parse",
            "--path-format=absolute",
            "--git-common-dir",
        ])
        .output()
        .await
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let common_raw = String::from_utf8_lossy(&out.stdout).trim().to_string();
    if common_raw.is_empty() {
        return None;
    }
    let common_path = PathBuf::from(&common_raw);
    if common_path.file_name().and_then(|n| n.to_str()) == Some(".git") {
        return common_path.parent().map(Path::to_path_buf);
    }
    None
}

pub(super) fn has_turn_partial_output_or_mutating_tool(store: &OrbitStore, agent_id: &str) -> bool {
    let Ok((events, _)) = store.fetch_timeline_tail(agent_id, 60) else {
        return false;
    };
    for ev in events.iter().rev() {
        match &ev.payload {
            TimelinePayload::UserPrompt { .. } => break,
            TimelinePayload::AssistantMessage { text, .. }
                if !text.trim().is_empty()
                    && orbit_providers::is_assistant_quota_exhaustion_message(
                        ProviderKind::Antigravity,
                        text,
                    )
                    .is_none() =>
            {
                return true;
            }
            TimelinePayload::ToolCall { detail, .. } => match detail {
                orbit_protocol::ToolCallDetail::FileRead { .. }
                | orbit_protocol::ToolCallDetail::Search { .. } => {}
                _ => return true,
            },
            _ => {}
        }
    }
    false
}

pub(super) fn derive_human_seed(
    display_prompt: Option<&str>,
    badges: &[PromptBadge],
    fallback_wire: &str,
) -> String {
    if let Some(dp) = display_prompt {
        let trimmed = dp.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    if let Some(slash) = badges.iter().find(|b| b.kind == "slash") {
        return match slash.label.as_str() {
            "/review" => "Code review".to_string(),
            "/plan" => "Implementation plan".to_string(),
            "/compact" => "Compact context".to_string(),
            other => other.to_string(),
        };
    }
    if let Some(first) = badges.first() {
        return first.label.clone();
    }
    fallback_wire.to_string()
}

pub(super) fn summarize_prompt_title(prompt: &str) -> String {
    let first_line = prompt
        .lines()
        .find(|l| !l.trim().is_empty())
        .unwrap_or("New Session");
    let trimmed = first_line.trim();
    if trimmed.chars().count() <= 48 {
        trimmed.to_string()
    } else {
        let mut s: String = trimmed.chars().take(48).collect();
        s.push('…');
        s
    }
}

pub(super) fn auto_worktree_branch(prompt: &str) -> String {
    let mut slug = String::new();
    let mut prev_dash = false;
    for ch in prompt.chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch.to_ascii_lowercase());
            prev_dash = false;
        } else if !slug.is_empty() && !prev_dash {
            slug.push('-');
            prev_dash = true;
        }
        if slug.len() >= 20 {
            break;
        }
    }
    let clean = slug.trim_matches('-');
    let short_id = &Uuid::new_v4().simple().to_string()[..4];
    if clean.is_empty() {
        format!("orbit/task-{short_id}")
    } else {
        format!("orbit/{clean}-{short_id}")
    }
}

impl AgentOrchestrator {
    /// Reclaims `0600` self-sealed shim control-response ledger files belonging
    /// to confirmed-dead physical shim instances once their corresponding operations have reached
    /// terminal `'applied'` / `'rejected'` states in SQLite (`R41-04` / `R41-05`).
    /// Strictly refuses to modify or delete any unreadable, 0-byte truncated, or seal-mismatched
    /// ledger file and returns `true` if any ledger I/O or integrity error was observed.
    pub(super) async fn reclaim_dead_shim_control_response_ledgers(
        &self,
        agent_id: Option<&str>,
        keep_gen_inst: Option<(&str, &str)>,
    ) -> bool {
        let aid_opt = agent_id.map(ToOwned::to_owned);
        let Ok(unreclaimed) = self
            .try_store(move |s| s.list_unreclaimed_settled_control_ops(aid_opt.as_deref(), None))
            .await
        else {
            return false;
        };
        if unreclaimed.is_empty() {
            return false;
        }
        let mut pairs: Vec<(String, String, String)> = Vec::new();
        let mut seen_pairs: std::collections::HashSet<(String, String, String)> =
            std::collections::HashSet::new();
        for item in unreclaimed {
            let inst = item.shim_instance_id.trim().to_string();
            let sgen = item.shim_generation_id.trim().to_string();
            if inst.is_empty() {
                continue;
            }
            if let Some((_, keep_inst)) = keep_gen_inst
                && inst == keep_inst.trim()
            {
                continue;
            }
            if seen_pairs.insert((item.agent_id.clone(), sgen.clone(), inst.clone())) {
                pairs.push((item.agent_id, sgen, inst));
            }
        }
        let mut had_io_error = false;
        let home_shims = self.home_dir.join("shims");
        for (aid, sgen, sinst) in pairs {
            // Protect any shim instance that is still live (its live actor reclaims via
            // `AckControlResponses` / `AckControlResponsesAck` on attach/retry).
            let aid_inst = aid.clone();
            let current_inst = self
                .try_store(move |s| Ok::<_, anyhow::Error>(s.get_agent_shim_instance_id(&aid_inst)))
                .await
                .unwrap_or_default();
            if current_inst.trim() == sinst {
                let primary_sock = self.shim_socket_path("a", &aid).ok();
                let legacy_sock = self.legacy_shim_socket_path("agent", &aid);
                let live_in_mem = self.live_agents.read().await.contains_key(&aid);
                let still_alive = live_in_mem
                    || primary_sock
                        .as_ref()
                        .is_some_and(|p| p.exists() || orbit_shim::is_recorded_shim_alive(p))
                    || legacy_sock.exists()
                    || orbit_shim::is_recorded_shim_alive(&legacy_sock);
                if still_alive {
                    continue;
                }
            }

            let mut candidate_dirs: Vec<PathBuf> = Vec::new();
            if let Ok(sock_p) = self.shim_socket_path("a", &aid)
                && let Some(parent) = sock_p.parent()
            {
                candidate_dirs.push(parent.to_path_buf());
            }
            if !candidate_dirs.contains(&home_shims) {
                candidate_dirs.push(home_shims.clone());
            }

            let aid_keys = aid.clone();
            let inst_keys = sinst.clone();
            let Ok(settled_keys) = self
                .try_store(move |s| {
                    s.list_settled_control_rpc_keys_for_instance(Some(&aid_keys), &inst_keys)
                })
                .await
            else {
                continue;
            };

            let mut inst_io_error = false;
            let mut any_file_remaining = false;
            for dir in &candidate_dirs {
                match orbit_shim::list_control_response_ledger_files(dir, &sinst) {
                    Ok(files) => {
                        for file_path in files {
                            let fp_c = file_path.clone();
                            let aid_v = aid.clone();
                            let sgen_v = sgen.clone();
                            let sinst_v = sinst.clone();
                            let settled_c = settled_keys.clone();
                            let res = self
                                .try_store(move |s| -> Result<(Vec<String>, bool), anyhow::Error> {
                                    let gen_opt = (!sgen_v.is_empty()).then_some(sgen_v.as_str());
                                    let recs = orbit_shim::read_control_response_ledger_file_strict_with_validator(
                                        &fp_c,
                                        |records| {
                                            validate_shim_control_response_records_against_store(
                                                s, &aid_v, gen_opt, &sinst_v, records,
                                            )
                                        },
                                    )?;
                                    let reclaimable: std::collections::HashSet<String> = recs
                                        .iter()
                                        .map(|r| r.control_rpc_key.trim())
                                        .filter(|k| !k.is_empty() && settled_c.contains(*k))
                                        .map(ToOwned::to_owned)
                                        .collect();
                                    let mut reclaimed_vec = Vec::new();
                                    if !reclaimable.is_empty() {
                                        orbit_shim::prune_control_response_ledger_file_with_validator(
                                            &fp_c,
                                            &reclaimable,
                                            |records| {
                                                validate_shim_control_response_records_against_store(
                                                    s, &aid_v, gen_opt, &sinst_v, records,
                                                )
                                            },
                                        )?;
                                        reclaimed_vec = reclaimable.into_iter().collect();
                                        let _ = s.mark_shim_control_responses_reclaimed(
                                            &aid_v,
                                            &sinst_v,
                                            &reclaimed_vec,
                                        );
                                    }
                                    let remaining = fp_c.exists()
                                        || orbit_shim::legacy_control_response_seal_path(&fp_c)
                                            .exists();
                                    Ok((reclaimed_vec, remaining))
                                })
                                .await;
                            match res {
                                Ok((_reclaimed, remaining)) => {
                                    if remaining {
                                        any_file_remaining = true;
                                    }
                                }
                                Err(err) => {
                                    tracing::warn!(
                                        agent_id = %aid,
                                        path = %file_path.display(),
                                        %err,
                                        "R41-04/R41-05/R44-02: dead shim control-response ledger failed strict binding/seal check or prune; preserving untouched"
                                    );
                                    inst_io_error = true;
                                    had_io_error = true;
                                    any_file_remaining = true;
                                }
                            }
                        }
                    }
                    Err(err) => {
                        tracing::warn!(
                            agent_id = %aid,
                            dir = %dir.display(),
                            %err,
                            "R41-04/R41-05: failed to list shim control-response ledgers"
                        );
                        inst_io_error = true;
                        had_io_error = true;
                        any_file_remaining = true;
                    }
                }
            }
            if !inst_io_error && !any_file_remaining {
                let aid_m = aid.clone();
                let inst_m = sinst.clone();
                let _ = self
                    .try_store(move |s| {
                        s.mark_all_settled_shim_control_responses_reclaimed(&aid_m, &inst_m)
                    })
                    .await;
            }
        }
        had_io_error
    }

    /// Replays any DB-bound `0600` peer-confirmed control settlement handoff records (`R39-04` /
    /// `R40-05` / `R41-04` / `R41-05`) across primary + `.spill-*.jsonl` files, broadcasts
    /// authoritative `AgentUpdated` snapshots for every updated agent, and reclaims any dead
    /// shim `0600` control-response ledger files whose items are now terminal in SQLite.
    /// Returns `true` if any handoff or response ledger encountered a non-`NotFound` error.
    pub(super) async fn flush_control_settlement_handoff(&self, agent_id: Option<&str>) -> bool {
        let aid_opt = agent_id.map(ToOwned::to_owned);
        let Ok(report) = self
            .try_store(move |s| s.replay_control_settlement_handoff_report(aid_opt.as_deref()))
            .await
        else {
            return true;
        };
        for uid in report.updated_agents {
            let aid_fetch = uid.clone();
            if let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid_fetch)).await {
                let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
            }
        }
        let reclaim_err = self
            .reclaim_dead_shim_control_response_ledgers(agent_id, None)
            .await;
        report.had_io_error || reclaim_err
    }

    /// Converges pending control operations belonging to confirmed-dead physical shim instances
    /// of `agent_id` (`R39-03` / `R39-04` / `R40-03` / `R40-04` / `R40-05`):
    /// 1. Replays `R39-04` / `R40-05` `0600` peer-confirmed settlement handoff files first.
    /// 2. Scans BOTH `orbit-shim`'s persistent `0600` control-response ledger files (`R40-03`) AND
    ///    any leftover offline attribution journals for unconsumed peer control responses belonging
    ///    to dead instances and settles (or hands off) them first so confirmed control replies
    ///    (both `applied` and `rejected`) are NEVER overwritten to `'write_failed'`.
    /// 3. Strictly fail-closed (`R40-05`): if ANY handoff file or shim control-response ledger
    ///    reported a non-`NotFound` I/O / permission / parse error, pauses dead `write_failed`
    ///    cleanup and preserves pending rows untouched until the fault clears!
    /// 4. Otherwise atomically marks all remaining unprotected dead-instance `'dispatched'` items
    ///    as `'write_failed'` and `'reserved'` items as `'cancelled'`, skipping any live
    ///    `(keep_sgen, keep_inst)` or any `rpc_key` protected in the handoff log.
    pub(super) async fn finalize_dead_agent_control_ops(
        &self,
        agent_id: &str,
        keep_gen_inst: Option<(&str, &str)>,
        reason: &str,
    ) {
        let mut had_evidence_io_error = self.flush_control_settlement_handoff(Some(agent_id)).await;
        let aid_list = agent_id.to_string();
        let pending = self
            .with_store(move |s| s.list_all_pending_shim_control_operations_for_agent(&aid_list))
            .await
            .unwrap_or_default();
        if pending.is_empty() {
            let _ = self
                .reclaim_dead_shim_control_response_ledgers(Some(agent_id), keep_gen_inst)
                .await;
            return;
        }
        // Step 2: Check dead instances' persistent `0600` shim control-response ledgers (`R40-03`)
        // AND leftover offline attribution journals BEFORE failing anything as dead.
        let mut dead_dispatched_by_inst: HashMap<
            (String, String),
            HashMap<String, orbit_store::StoredShimControlOperationItem>,
        > = HashMap::new();
        for item in &pending {
            if item.status != "dispatched" {
                continue;
            }
            if let Some((kg, ki)) = keep_gen_inst
                && item.shim_generation_id == kg
                && item.shim_instance_id == ki
            {
                continue;
            }
            dead_dispatched_by_inst
                .entry((
                    item.shim_generation_id.clone(),
                    item.shim_instance_id.clone(),
                ))
                .or_default()
                .insert(item.rpc_key.clone(), item.clone());
        }
        if !dead_dispatched_by_inst.is_empty() {
            let mut candidate_shim_dirs: Vec<PathBuf> = Vec::new();
            if let Ok(sock_p) = self.shim_socket_path("a", agent_id)
                && let Some(parent) = sock_p.parent()
            {
                candidate_shim_dirs.push(parent.to_path_buf());
            }
            let home_shims = self.home_dir.join("shims");
            if !candidate_shim_dirs.contains(&home_shims) {
                candidate_shim_dirs.push(home_shims);
            }
            let spill_dir = self.spill_dir();
            let mut matched_replies: Vec<(
                orbit_store::StoredShimControlOperationItem,
                u64,
                Option<String>,
                Option<PathBuf>,
            )> = Vec::new();
            let mut seen_matched: std::collections::HashSet<(String, String, String)> =
                std::collections::HashSet::new();

            // (2a) Persistent `0600` shim control-response ledger files (`R40-03` / `R40-05` /
            // `R44-02`). Strictly validates EVERY record's complete 6-tuple identity
            // `(agent_id, shim_generation_id, shim_instance_id, op_id, sub_index, rpc_key)` against
            // SQLite BEFORE migrating any legacy pair OR settling any operation!
            for ((sgen, sinst), rpc_map) in &dead_dispatched_by_inst {
                let norm_inst = sinst.trim();
                if norm_inst.is_empty() {
                    continue;
                }
                for dir in &candidate_shim_dirs {
                    match orbit_shim::list_control_response_ledger_files(dir, norm_inst) {
                        Ok(files) => {
                            for file_path in files {
                                let fp_c = file_path.clone();
                                let aid_v = agent_id.to_string();
                                let sgen_v = sgen.clone();
                                let sinst_v = norm_inst.to_string();
                                let read_res = self
                                    .try_store(move |s| {
                                        let gen_opt =
                                            (!sgen_v.is_empty()).then_some(sgen_v.as_str());
                                        orbit_shim::read_control_response_ledger_file_strict_with_validator(
                                            &fp_c,
                                            |records| {
                                                validate_shim_control_response_records_against_store(
                                                    s, &aid_v, gen_opt, &sinst_v, records,
                                                )
                                            },
                                        )
                                        .map_err(anyhow::Error::from)
                                    })
                                    .await;
                                match read_res {
                                    Ok(recs) => {
                                        for rec in recs {
                                            if let Some((cwid_inst, cwid_op_id, cwid_sub_index, cwid_rk)) =
                                                orbit_shim::parse_control_write_id(&rec.control_write_id)
                                                && let Some((rpc_key, resp_err)) =
                                                    orbit_providers::driver::extract_control_rpc_response_from_stdout_line(
                                                        &rec.raw_response_json,
                                                    )
                                                && cwid_inst == norm_inst
                                                && cwid_rk == rpc_key
                                                && let Some(item) = rpc_map.get(&rpc_key)
                                                && item.op_id == cwid_op_id
                                                && item.sub_index == cwid_sub_index
                                                && item.shim_instance_id == cwid_inst
                                                && item.rpc_key == cwid_rk
                                                && seen_matched.insert((
                                                    sgen.clone(),
                                                    sinst.clone(),
                                                    rpc_key,
                                                ))
                                            {
                                                matched_replies.push((
                                                    item.clone(),
                                                    rec.frame_seq,
                                                    resp_err,
                                                    Some(file_path.clone()),
                                                ));
                                            }
                                        }
                                    }
                                    Err(err) => {
                                        tracing::warn!(
                                            agent_id,
                                            path = %file_path.display(),
                                            %err,
                                            "R40-03/R40-05/R44-02: shim control-response ledger unreadable or failed 6-tuple binding check; pausing dead control op failure (fail-closed)"
                                        );
                                        had_evidence_io_error = true;
                                    }
                                }
                            }
                        }
                        Err(err) => {
                            tracing::warn!(
                                agent_id,
                                dir = %dir.display(),
                                %err,
                                "R40-03/R40-05: failed to list shim control-response ledgers; pausing dead control op failure (fail-closed)"
                            );
                            had_evidence_io_error = true;
                        }
                    }
                }
            }

            // (2b) Leftover offline attribution journals (`pending_attr_*`).
            for ((sgen, sinst), rpc_map) in &dead_dispatched_by_inst {
                if sgen.trim().is_empty() {
                    continue;
                }
                let prefix = pending_attribution_journal_prefix(agent_id, sgen);
                let journals =
                    orbit_providers::driver::list_attribution_journals(&spill_dir, &prefix);
                for j in journals {
                    let hdr_inst = j
                        .header
                        .shim_instance_id
                        .as_deref()
                        .map(str::trim)
                        .unwrap_or("");
                    if !sinst.trim().is_empty() && !hdr_inst.is_empty() && hdr_inst != sinst.trim()
                    {
                        continue;
                    }
                    let Ok(raw) = std::fs::read_to_string(&j.path) else {
                        continue;
                    };
                    for raw_line in raw.lines().skip(1) {
                        let Ok(frame) = serde_json::from_str::<orbit_shim::ShimFrame>(raw_line)
                        else {
                            continue;
                        };
                        if let orbit_shim::ShimFrame::StdoutLine { line, seq } = frame
                            && let Some((rpc_key, resp_err)) =
                                orbit_providers::driver::extract_control_rpc_response_from_stdout_line(
                                    &line,
                                )
                            && let Some(item) = rpc_map.get(&rpc_key)
                            && seen_matched.insert((sgen.clone(), sinst.clone(), rpc_key))
                        {
                            matched_replies.push((
                                item.clone(),
                                seq.unwrap_or(0),
                                resp_err,
                                None,
                            ));
                        }
                    }
                }
            }

            let mut broadcast_needed = false;
            let mut acked_by_resp_file: HashMap<
                PathBuf,
                (String, String, std::collections::HashSet<String>),
            > = HashMap::new();
            for (item, seq, resp_err, source_resp_file) in matched_replies {
                let (status, err_msg) = match resp_err {
                    Some(e) => ("rejected".to_string(), e),
                    None => ("applied".to_string(), String::new()),
                };
                let aid_s = agent_id.to_string();
                let item_c = item.clone();
                let status_c = status.clone();
                let err_c = err_msg.clone();
                let res = self
                    .try_store(move |s| -> Result<(bool, bool, bool), anyhow::Error> {
                        match s.settle_shim_control_op_item_verified(
                            &item_c.op_id,
                            item_c.sub_index,
                            &aid_s,
                            &item_c.shim_generation_id,
                            &item_c.shim_instance_id,
                            &item_c.rpc_key,
                            &status_c,
                            &err_c,
                            seq,
                        ) {
                            Ok(Some(out)) => Ok((out.applied_to_agent, false, false)),
                            Ok(None) => Ok((false, true, true)),
                            Err(_e) => {
                                let handoff_err = s
                                    .persist_control_settlement_handoff(
                                        &orbit_store::DurableControlSettlementRecord {
                                            version: 1,
                                            agent_id: aid_s,
                                            shim_generation_id: item_c.shim_generation_id,
                                            shim_instance_id: item_c.shim_instance_id,
                                            op_id: item_c.op_id,
                                            sub_index: item_c.sub_index,
                                            rpc_key: item_c.rpc_key,
                                            frame_seq: seq,
                                            target_field: item_c.target_field,
                                            target_value: item_c.target_value,
                                            status: status_c,
                                            error_message: err_c,
                                        },
                                    )
                                    .is_err();
                                Ok((false, true, handoff_err))
                            }
                        }
                    })
                    .await;
                match res {
                    Ok((applied, settle_failed, handoff_err)) => {
                        if !settle_failed {
                            if applied {
                                broadcast_needed = true;
                            }
                            if let Some(resp_file) = source_resp_file {
                                acked_by_resp_file
                                    .entry(resp_file)
                                    .or_insert_with(|| {
                                        (
                                            item.shim_generation_id.clone(),
                                            item.shim_instance_id.clone(),
                                            std::collections::HashSet::new(),
                                        )
                                    })
                                    .2
                                    .insert(item.rpc_key.clone());
                            }
                        }
                        if handoff_err {
                            had_evidence_io_error = true;
                        }
                    }
                    Err(_) => {
                        had_evidence_io_error = true;
                    }
                }
            }
            for (resp_file, (sgen_m, sinst_m, acked_keys)) in acked_by_resp_file {
                let aid_m = agent_id.to_string();
                let prune_res = self
                    .try_store(move |s| -> Result<(), anyhow::Error> {
                        let gen_opt = (!sgen_m.is_empty()).then_some(sgen_m.as_str());
                        orbit_shim::prune_control_response_ledger_file_with_validator(
                            &resp_file,
                            &acked_keys,
                            |records| {
                                validate_shim_control_response_records_against_store(
                                    s, &aid_m, gen_opt, &sinst_m, records,
                                )
                            },
                        )?;
                        let keys_m: Vec<String> = acked_keys.into_iter().collect();
                        let _ = s.mark_shim_control_responses_reclaimed(&aid_m, &sinst_m, &keys_m);
                        Ok(())
                    })
                    .await;
                if prune_res.is_err() {
                    had_evidence_io_error = true;
                }
            }
            if self
                .reclaim_dead_shim_control_response_ledgers(Some(agent_id), keep_gen_inst)
                .await
            {
                had_evidence_io_error = true;
            }
            if broadcast_needed {
                let aid_fetch = agent_id.to_string();
                if let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid_fetch)).await {
                    let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
                }
            }
        }
        // Step 3: Fail-closed guard (`R40-05`) — NEVER mark pending ops `write_failed` while ANY
        // handoff file or shim control-response ledger is unreadable or errored!
        let aid_fin = agent_id.to_string();
        let keep_owned = keep_gen_inst.map(|(g, i)| (g.to_string(), i.to_string()));
        let reason_owned = reason.to_string();
        let _ = self
            .try_store(move |s| {
                let insp = s.inspect_control_settlement_handoff(Some(&aid_fin));
                if had_evidence_io_error || insp.had_io_error {
                    tracing::warn!(
                        agent_id = %aid_fin,
                        "R40-05: control settlement handoff or shim response ledger unreadable; deferring dead control op cleanup (fail-closed)"
                    );
                    return Ok(0);
                }
                let excluded: Vec<(String, String, String)> = insp
                    .records
                    .into_iter()
                    .map(|r| (r.shim_generation_id, r.shim_instance_id, r.rpc_key))
                    .collect();
                let keep_ref = keep_owned.as_ref().map(|(g, i)| (g.as_str(), i.as_str()));
                s.fail_pending_shim_control_ops_for_dead_agent(
                    &aid_fin,
                    keep_ref,
                    &excluded,
                    &reason_owned,
                )
            })
            .await;
    }

    /// Increment generation to fence off stale startup/ingestion tasks, shut down any live driver,
    /// wait (bounded) for the old driver ingestion loop to drain, and guarantee zero surviving shims.
    pub(super) async fn stop_and_wait_driver(&self, agent_id: &str) -> u64 {
        self.stop_and_wait_driver_with_cleanup(agent_id, PendingGateCleanup::ClearMemoryOnly)
            .await
    }

    pub(super) async fn stop_and_wait_driver_with_cleanup(
        &self,
        agent_id: &str,
        gate_cleanup: PendingGateCleanup,
    ) -> u64 {
        let start_lock = self.agent_start_lock(agent_id).await;
        let _start_guard = start_lock.lock().await;
        // Atomically bump generation and remove live entry under `live_agents.write()` so any
        // concurrent protective queue flush holding `live_agents.read()` either finishes enqueuing
        // `SendPrompt` BEFORE `Shutdown`, or observes retirement and aborts with 0 `SendPrompt`
        // (R4-03). Lock order matches driver startup: `live_agents` -> `agent_generations`.
        let (next_gen, removed) = {
            let mut live_guard = self.live_agents.write().await;
            let next_gen = self.bump_generation(agent_id).await;
            let removed = live_guard.remove(agent_id);
            (next_gen, removed)
        };
        // Note: intentionally do NOT clear `unfinalized_prompts.sent` / `buffered_events` on
        // driver stop — a delivery proof MUST survive driver retirement/replacement so retries
        // after a Phase C SQLite fault never re-send a second `SendPrompt` to a new driver
        // (R6-02). Only clear `current_live_turn_by_agent` because the stopped driver will emit
        // no further live turns.
        self.unfinalized_prompts
            .write()
            .await
            .clear_live_turn(agent_id);
        if let Some(entry) = removed {
            let notified = entry.done_notify.notified();
            let _ = entry.cmd_tx.send(DriverCommand::Shutdown).await;
            if tokio::time::timeout(Duration::from_secs(3), notified)
                .await
                .is_err()
            {
                entry.ingest_abort.abort();
            }
        }
        if let Ok(sock) = self.shim_socket_path("a", agent_id) {
            kill_existing_shim(&sock).await;
        }
        kill_existing_shim(&self.legacy_shim_socket_path("agent", agent_id)).await;
        match gate_cleanup {
            PendingGateCleanup::ClearMemoryOnly => {
                self.clear_pending_requests(agent_id).await;
            }
            PendingGateCleanup::ResolveInTimeline => {
                self.cancel_pending_permissions_and_questions(agent_id)
                    .await;
                self.clear_pending_requests(agent_id).await;
            }
        }
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.pending_initial_prompt = false;
            st.awaiting_initial_turn_start = false;
        });
        self.keep_awake.mark_agent_idle(agent_id);
        self.subagent_scheduler.release_slot(agent_id);
        next_gen
    }

    /// Re-attach to surviving agent shims across daemon hot-upgrades, and optionally
    /// resume previously `Running` agents if `orchestration.resume_on_startup` is enabled.
    /// Returns `Some(protected_agent_ids)` whose pre-snapshotted MCP configs must NOT be swept
    /// (live shims, transient reattach failures, archived agents with live/uncertain sockets,
    /// agents already registered in `live_agents`, or agents with uncertain socket/pid liveness),
    /// or `None` if reading the agent store failed (in which case startup reaping is skipped).
    pub(super) async fn reattach_or_recover_agents(
        self: &Arc<Self>,
    ) -> Option<std::collections::HashSet<String>> {
        self.flush_permission_delivery_journal(None).await;
        let protected_delivered_plan_requests = self
            .flush_delivered_plan_approval_sqlite_before_sweep()
            .await;
        self.flush_control_settlement_handoff(None).await;
        let mut protected_agents = std::collections::HashSet::new();
        let Ok(agents) = self
            .try_store(|s| s.list_agents_filtered(None, true, true, None))
            .await
        else {
            return None;
        };
        let cfg = self.orch_config.read().await.clone();

        enum StartupShimLiveness {
            /// Socket is present and probe succeeded — attempt reattach now.
            Attachable(PathBuf),
            /// Recorded shim process is still alive (or liveness could not be disproved as dead,
            /// e.g. socket momentarily absent/renamed or handshake transiently busy) — MUST
            /// preserve `status` (`AwaitingPermission`/`Running`/etc.), `attention` (`Permission`),
            /// running bg tool calls, and `shim_cursor_generation` (R18-01 / R19-02).
            AliveButBusy,
            /// Socket is absent/refused AND recorded PID is absent/exited — confirmed dead.
            ConfirmedDead,
        }

        for ag in agents {
            let primary = self.shim_socket_path("a", &ag.agent_id).ok();
            let legacy = self.legacy_shim_socket_path("agent", &ag.agent_id);
            let liveness = if let Some(ref p) = primary
                && p.exists()
                && probe_existing_shim(p).await
            {
                StartupShimLiveness::Attachable(p.clone())
            } else if legacy.exists() && probe_existing_shim(&legacy).await {
                StartupShimLiveness::Attachable(legacy.clone())
            } else if primary.is_none()
                || primary
                    .as_ref()
                    .is_some_and(|p| orbit_shim::is_recorded_shim_alive(p))
                || orbit_shim::is_recorded_shim_alive(&legacy)
            {
                StartupShimLiveness::AliveButBusy
            } else {
                StartupShimLiveness::ConfirmedDead
            };
            // Protect any agent whose shim is live OR whose socket/pid liveness could not be
            // disproved (path error or non-refused timeout leaving socket or `.pid` file on disk).
            if !matches!(liveness, StartupShimLiveness::ConfirmedDead)
                || primary
                    .as_ref()
                    .is_some_and(|p| p.exists() || orbit_shim::pid_file_path(p).exists())
                || legacy.exists()
                || orbit_shim::pid_file_path(&legacy).exists()
            {
                protected_agents.insert(ag.agent_id.clone());
            }
            if ag.archived_at.is_some() {
                if matches!(liveness, StartupShimLiveness::ConfirmedDead) {
                    self.finalize_dead_agent_control_ops(
                        &ag.agent_id,
                        None,
                        "shim/process exited before control response was received",
                    )
                    .await;
                    let aid_arch_sub = ag.agent_id.clone();
                    if let Ok(settled_subs) = self
                        .with_store(move |s| {
                            s.settle_running_provider_subagents_for_agent(
                                &aid_arch_sub,
                                orbit_protocol::ProviderSubagentStatus::Canceled,
                            )
                            .unwrap_or_default()
                        })
                        .await
                    {
                        self.broadcast_settled_provider_subagents(&ag.agent_id, settled_subs)
                            .await;
                    }
                }
                continue;
            }
            let was_running = ag.status.is_foreground_busy();
            let was_initializing = matches!(ag.status, AgentStatus::Initializing);
            let was_awaiting_permission =
                matches!(ag.status, AgentStatus::AwaitingPermission { .. });
            let persisted_perm_request_id = match &ag.status {
                AgentStatus::AwaitingPermission { request_id, .. } => Some(request_id.clone()),
                _ => None,
            };

            match liveness {
                StartupShimLiveness::AliveButBusy => {
                    // R19-02 / R20-03: Recorded shim PID is still alive while socket is momentarily
                    // unavailable/busy — preserve `status`, `attention`, pending permissions
                    // (hydrated from SQLite so `list_pending_permissions` still exposes them!),
                    // running bg tasks, and `shim_cursor_generation` untouched until reconnect!
                    self.hydrate_pending_permissions_from_store(Some(&ag.agent_id))
                        .await;
                    self.keep_awake
                        .notify_agent_status(&ag.agent_id, &ag.status);
                    tracing::warn!(
                        agent_id = %ag.agent_id,
                        "Surviving agent shim is AliveButBusy during startup recovery; preserving status, attention, and cursor generation"
                    );
                    continue;
                }
                StartupShimLiveness::Attachable(surviving_sock) => {
                    let reconciled_perms = self
                        .reconcile_pending_permissions_against_shim(&ag.agent_id, &surviving_sock)
                        .await;
                    let has_durable_perm_route = if was_awaiting_permission {
                        if !reconciled_perms.is_empty() {
                            true
                        } else {
                            let aid_perm = ag.agent_id.clone();
                            let persisted_req_chk = persisted_perm_request_id.clone();
                            self.try_store(move |s| {
                                if !s
                                    .list_pending_permission_requests(Some(&aid_perm))?
                                    .is_empty()
                                {
                                    return Ok::<bool, orbit_store::StoreError>(true);
                                }
                                if let Some(ref req_id) = persisted_req_chk {
                                    let (_, gen_id) =
                                        s.get_agent_shim_cursor_with_generation(&aid_perm);
                                    if !gen_id.is_empty()
                                        && s.list_resolved_permission_requests_for_generation(
                                            &aid_perm, &gen_id,
                                        )?
                                        .iter()
                                        .any(|r| r.request_id == *req_id)
                                    {
                                        return Ok(true);
                                    }
                                }
                                Ok(false)
                            })
                            .await
                            .unwrap_or(false)
                        }
                    } else {
                        false
                    };
                    // #116 + PR-3 (R20-03/R21-04): If a surviving shim paused in
                    // `AwaitingPermission` has NO durable `pending_permission_requests` route in
                    // SQLite (e.g., upgraded from a pre-durable-route daemon), its JSON-RPC /
                    // control correlation IDs are permanently gone. Stop only that legacy wedged
                    // shim and fall through to settle its stale gates and normalize status to
                    // `Closed` (preserving `persistence_ref`). When durable routes ARE present,
                    // hydrate and reattach normally so the live gate remains answerable!
                    if was_awaiting_permission && !has_durable_perm_route {
                        if let Some(ref p) = primary {
                            kill_existing_shim(p).await;
                        }
                        kill_existing_shim(&legacy).await;
                        let still_on_disk = primary
                            .as_ref()
                            .is_none_or(|p| p.exists() || orbit_shim::pid_file_path(p).exists())
                            || legacy.exists()
                            || orbit_shim::pid_file_path(&legacy).exists();
                        if !still_on_disk {
                            protected_agents.remove(&ag.agent_id);
                        }
                        warn!(
                            agent_id = %ag.agent_id,
                            request_id = ?persisted_perm_request_id,
                            "Stopped wedged legacy shim paused in AwaitingPermission with no durable route across daemon restart; settling stale gate"
                        );
                    } else {
                        self.hydrate_pending_permissions_from_store(Some(&ag.agent_id))
                            .await;
                        if let Ok((executable, _)) = self
                            .resolve_launch_executable(ag.provider, ag.acp_agent_id.as_deref())
                            .await
                        {
                            let aid = ag.agent_id.clone();
                            let resume_ref = self
                                .try_store(move |s| s.get_persistence_ref(&aid))
                                .await
                                .ok()
                                .flatten();
                            let launch_gen = self.bump_generation(&ag.agent_id).await;
                            self.keep_awake
                                .notify_agent_status(&ag.agent_id, &ag.status);
                            if self
                                .spawn_and_wire_driver(
                                    &ag, executable, resume_ref, None, false, None, true,
                                    launch_gen,
                                )
                                .await
                                .is_ok()
                            {
                                if was_initializing {
                                    let aid_notice = ag.agent_id.clone();
                                    if let Ok(Some(ev)) = self
                                        .with_store(move |s| {
                                            let recent =
                                                s.fetch_recent_timeline(&aid_notice, 5).ok()?;
                                            let latest_non_status = recent.iter().rev().find(|ev| {
                                                !matches!(
                                                    ev.payload,
                                                    TimelinePayload::StatusChanged { .. }
                                                )
                                            });
                                            if matches!(
                                                latest_non_status.map(|ev| &ev.payload),
                                                Some(
                                                    TimelinePayload::UserPrompt { .. }
                                                        | TimelinePayload::AgentMessage {
                                                            kind: orbit_protocol::AgentMessageKind::DirectMessage,
                                                            ..
                                                        }
                                                )
                                            ) {
                                                let notice = TimelinePayload::Notice {
                                                    level: "warning".into(),
                                                    message: "Daemon restarted while this session was still initializing; the previous message was not delivered. Please resend it.".into(),
                                                };
                                                if let Ok((ev, true)) = s
                                                    .append_timeline_event_deduped(
                                                        &aid_notice,
                                                        1,
                                                        None,
                                                        notice,
                                                    )
                                                {
                                                    return Some(ev);
                                                }
                                            }
                                            None
                                        })
                                        .await
                                    {
                                        let _ = self
                                            .broadcast_tx
                                            .send(DaemonBroadcast::TimelineLive(ev.into()));
                                    }
                                }
                                info!(agent_id = %ag.agent_id, "Reattached surviving agent shim across daemon restart");
                                continue;
                            }
                        }
                        // R18-01 / R19-02: If the surviving shim is STILL ALIVE (`AliveButBusy`
                        // under stdin/channel saturation or transient executable/attach error),
                        // preserve its process, status, attention, open segments, and cursor
                        // generation for retry!
                        let shim_still_alive = probe_existing_shim(&surviving_sock).await
                            || orbit_shim::is_recorded_shim_alive(&surviving_sock);
                        if shim_still_alive {
                            tracing::warn!(
                                agent_id = %ag.agent_id,
                                "Surviving agent shim is alive but transiently busy during cold reattach; preserving session state and cursor generation"
                            );
                            continue;
                        }
                        self.keep_awake.mark_agent_idle(&ag.agent_id);
                    }
                }
                StartupShimLiveness::ConfirmedDead => {}
            }

            // R39-03 / R39-04: Only confirmed-dead instances (or wedged legacy AwaitingPermission
            // shims stopped above) reach here (`AliveButBusy` and still-alive `Attachable` shims
            // hit `continue` above). Replay any persisted peer control receipts first, then
            // converge truly orphaned pending ops to terminal state (`write_failed` / `cancelled`)
            // regardless of whether `ag.status` was already Closed.
            self.finalize_dead_agent_control_ops(
                &ag.agent_id,
                None,
                "shim/process exited before control response was received",
            )
            .await;

            // No surviving live shim (or wedged legacy AwaitingPermission shim stopped above) ->
            // normalize stale transient statuses to `Closed`, settle any orphaned timeline
            // permission/question gates, clear orphaned `Permission` attention, and settle
            // orphaned `Running` background tool calls in place so ghost approvals or running
            // cards never resurrect.
            let should_close_status = matches!(
                ag.status,
                AgentStatus::Running { .. }
                    | AgentStatus::Initializing
                    | AgentStatus::AwaitingPermission { .. }
                    | AgentStatus::AutonomousWakeup { .. }
            );
            let clear_stale_permission =
                ag.attention == AttentionState::Permission || was_awaiting_permission;
            let subagent_terminal =
                if should_close_status || matches!(ag.status, AgentStatus::Error { .. }) {
                    orbit_protocol::ProviderSubagentStatus::Failed
                } else {
                    orbit_protocol::ProviderSubagentStatus::Completed
                };
            let aid_cleanup = ag.agent_id.clone();
            let epoch_cleanup = u32::try_from(ag.timeline_epoch.max(1)).unwrap_or(u32::MAX);
            let protected_plan_ids_for_agent: std::collections::HashSet<String> =
                protected_delivered_plan_requests
                    .iter()
                    .filter(|(aid, _)| aid == &ag.agent_id)
                    .map(|(_, rid)| rid.clone())
                    .collect();
            let settled_subs_res = self
                .with_store(move |s| {
                    if let Ok(stale_bg) = s.list_running_background_tool_calls(&aid_cleanup)
                        && !stale_bg.is_empty()
                    {
                        let settlements: Vec<(String, ToolCallStatus)> = stale_bg
                            .into_iter()
                            .map(|(cid, _, _)| (cid, ToolCallStatus::Failed))
                            .collect();
                        let _ = s.settle_timeline_tool_calls_in_place(&aid_cleanup, &settlements);
                    }
                    let settled_subs = s
                        .settle_running_provider_subagents_for_agent(
                            &aid_cleanup,
                            subagent_terminal,
                        )
                        .unwrap_or_default();
                    let mut cancelled_any_perm = false;
                    if let Ok((mut open_perms, open_questions)) =
                        s.list_unresolved_timeline_gates(&aid_cleanup)
                    {
                        if let Some(ref persisted_req_id) = persisted_perm_request_id
                            && !open_perms.iter().any(|id| id == persisted_req_id)
                            && !open_questions.iter().any(|id| id == persisted_req_id)
                        {
                            open_perms.push(persisted_req_id.clone());
                        }
                        for request_id in open_perms {
                            if protected_plan_ids_for_agent.contains(&request_id) {
                                continue;
                            }
                            cancelled_any_perm = true;
                            let _ = s.append_timeline_event(
                                &aid_cleanup,
                                epoch_cleanup,
                                None,
                                TimelinePayload::PermissionResolved {
                                    request_id,
                                    decision: "cancelled".into(),
                                },
                            );
                        }
                        for request_id in open_questions {
                            let _ = s.append_timeline_event(
                                &aid_cleanup,
                                epoch_cleanup,
                                None,
                                TimelinePayload::QuestionResolved {
                                    request_id,
                                    answers: Vec::new(),
                                },
                            );
                        }
                    }
                    if was_awaiting_permission && cancelled_any_perm {
                        let _ = s.append_timeline_event_deduped(
                            &aid_cleanup,
                            epoch_cleanup,
                            None,
                            TimelinePayload::Notice {
                                level: "warning".into(),
                                message: "Daemon restarted while awaiting approval; the pending request was cancelled. Send a follow-up message to continue.".into(),
                            },
                        );
                    }
                    if should_close_status {
                        let _ = s.update_agent_status(&aid_cleanup, &AgentStatus::Closed);
                    }
                    if clear_stale_permission && protected_plan_ids_for_agent.is_empty() {
                        let _ = s.set_agent_attention(&aid_cleanup, AttentionState::None);
                    }
                    if protected_plan_ids_for_agent.is_empty() {
                        let _ = s.clear_pending_permission_requests_for_agent(&aid_cleanup);
                    } else if let Ok(rows) =
                        s.list_pending_permission_requests(Some(&aid_cleanup))
                    {
                        for row in rows {
                            if !protected_plan_ids_for_agent.contains(&row.request_id) {
                                let _ = s.delete_pending_permission_request(
                                    &aid_cleanup,
                                    &row.request_id,
                                );
                            }
                        }
                    }
                    settled_subs
                })
                .await;
            if let Ok(settled_subs) = settled_subs_res {
                self.broadcast_settled_provider_subagents(&ag.agent_id, settled_subs)
                    .await;
            }
            self.clear_pending_requests(&ag.agent_id).await;
            if should_close_status {
                self.keep_awake.mark_agent_idle(&ag.agent_id);
                if was_running
                    && cfg.resume_on_startup
                    && !ag.background
                    && !protected_agents.contains(&ag.agent_id)
                {
                    let mgr = Arc::clone(self);
                    let ag_id = ag.agent_id.clone();
                    let resume_prompt = cfg.resume_prompt.clone();
                    tokio::spawn(async move {
                        if let Err(e) = mgr
                            .send_prompt_with_options_with_human_flag(
                                &ag_id,
                                resume_prompt,
                                None,
                                Vec::new(),
                                ActiveTurnBehavior::Steer,
                                None,
                                false,
                            )
                            .await
                        {
                            warn!(agent_id = %ag_id, error = %e, "Startup resume failed");
                        }
                    });
                }
            }
        }
        for live_id in self.live_agents.read().await.keys() {
            protected_agents.insert(live_id.clone());
        }
        self.recover_deferred_settlement_state().await;
        let orch_plan = Arc::clone(self);
        tokio::spawn(async move {
            orch_plan.replay_plan_approval_journals(None).await;
        });
        Some(protected_agents)
    }

    // --- Workspace Lifecycle ---

    pub async fn create_and_start_agent(
        self: &Arc<Self>,
        spec: CreateAgentSpec,
    ) -> anyhow::Result<AgentSummary> {
        self.create_and_start_agent_with_labels(spec, HashMap::new())
            .await
    }

    pub async fn create_and_start_agent_with_labels(
        self: &Arc<Self>,
        mut spec: CreateAgentSpec,
        initial_labels: HashMap<String, String>,
    ) -> anyhow::Result<AgentSummary> {
        // Normalize same-host `parent_host_id` (e.g. from CLI `ORBIT_HOST_ID` env var) to `None`.
        if spec.parent_host_id.as_deref() == Some(self.host_id.as_str()) {
            spec.parent_host_id = None;
        }
        // Resolve optional Profile defaults if profile_id is supplied
        let profile = match spec.profile_id.clone() {
            Some(pid) => {
                self.try_store(move |s| -> anyhow::Result<_> {
                    Ok(s.get_profile(&pid)?
                        .or_else(|| s.get_profile_by_name(&pid).ok().flatten()))
                })
                .await?
            }
            None => None,
        };

        let provider = profile
            .as_ref()
            .map(|p| p.provider)
            .unwrap_or(spec.provider);
        let acp_agent_id = if provider == ProviderKind::Acp {
            spec.acp_agent_id
                .or_else(|| profile.as_ref().and_then(|p| p.acp_agent_id.clone()))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        } else {
            None
        };
        let model = spec
            .model
            .or_else(|| profile.as_ref().and_then(|p| p.model.clone()));
        let effort = spec
            .effort
            .or_else(|| profile.as_ref().and_then(|p| p.effort));
        let supports_fast = self
            .model_supports_fast_mode(provider, model.as_deref())
            .await;
        let fast_mode = match spec.fast_mode {
            Some(true) => {
                if !supports_fast {
                    anyhow::bail!(
                        "Fast mode is not supported by {} model `{}`",
                        provider.display_name(),
                        model.as_deref().unwrap_or("default")
                    );
                }
                true
            }
            Some(false) => false,
            None => profile.as_ref().is_some_and(|p| p.fast_mode) && supports_fast,
        };
        let exact_from_label = initial_labels
            .get(LABEL_MODE_EXACT)
            .is_some_and(|v| v == "1");
        let mode = if !exact_from_label
            && matches!(
                spec.profile_mode_resolution,
                ProfileModeResolution::FallbackIfDefault
            )
            && profile.is_some()
            && matches!(spec.mode, SessionMode::Default)
        {
            profile
                .as_ref()
                .map(|p| p.mode.clone())
                .unwrap_or(spec.mode)
        } else {
            spec.mode
        };

        let (executable, _acp_spec) = self
            .resolve_launch_executable(provider, acp_agent_id.as_deref())
            .await?;

        let human_seed = derive_human_seed(
            spec.initial_display_prompt.as_deref(),
            &spec.initial_badges,
            &spec.initial_prompt,
        );

        // Inherit workspace & background visibility when invoked by a parent agent
        let mut routed_by_local_router: Option<String> = None;
        let mut parent_mesh_scope: Option<orbit_protocol::MeshScope> = None;
        let parent_agent = match spec.parent_agent_id.clone() {
            Some(pid) if spec.parent_host_id.is_none() => {
                let p = self
                    .try_store(move |s| s.get_agent(&pid))
                    .await
                    .ok()
                    .flatten();
                parent_mesh_scope = p.as_ref().and_then(AgentSummary::mesh_scope);
                if let Some(ref ag) = p
                    && ag.is_personal_router()
                {
                    // Sessions dispatched by PersonalRouter are top-level user-visible Conversations,
                    // NOT internal subagents! Move provenance to `orbit.routed_by_agent`.
                    routed_by_local_router = Some(ag.agent_id.clone());
                    spec.parent_agent_id = None;
                    None
                } else {
                    p
                }
            }
            _ => None,
        };
        let labels_scope = orbit_protocol::MeshScope::from_labels(&initial_labels);
        let scope_after_labels =
            attenuate_mesh_scope(parent_mesh_scope.as_ref(), labels_scope.as_ref())?;
        let effective_mesh_scope =
            attenuate_mesh_scope(scope_after_labels.as_ref(), spec.mesh_scope.as_ref())?;
        // Children of a non-background interactive session are already `SessionTier::Subagent`
        // (excluded from the Sidebar) and run asynchronously by default; never mark them
        // `background = true` across MCP, CLI (`orbit run`), or direct RPC so `ListAgents`
        // snapshots (`include_background: false`) never drop them from Overview.
        let parent_is_interactive = parent_agent.as_ref().is_some_and(|p| !p.background);
        let effective_background = if parent_is_interactive {
            false
        } else {
            spec.background || parent_agent.as_ref().is_some_and(|p| p.background)
        };

        let computed_title = spec
            .title
            .clone()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| summarize_prompt_title(&human_seed));

        // Derive logical `project_root`: if `extra_dirs` holds a parent project dir that contains
        // `spec.cwd` (e.g. a nested git repo inside a non-git parent project), anchor to that parent.
        let expanded_cwd = crate::expand_host_path(&spec.cwd);
        let expanded_cwd_str = expanded_cwd.to_string_lossy().to_string();
        let inferred_project_root = spec
            .extra_dirs
            .iter()
            .map(|d| crate::expand_host_path(d))
            .find(|p| expanded_cwd.starts_with(p) && *p != expanded_cwd)
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_else(|| expanded_cwd_str.clone());

        let mut agent_cwd_override: Option<String> = None;
        let mut agent_labels: HashMap<String, String> = initial_labels;
        if let Some(ref sc) = effective_mesh_scope {
            sc.write_labels(&mut agent_labels);
        }
        if let Some(router_id) = routed_by_local_router {
            agent_labels.insert(orbit_protocol::LABEL_ROUTED_BY_AGENT.into(), router_id);
        }
        let is_subagent_prelim = (spec.parent_agent_id.is_some()
            && !agent_labels.contains_key(orbit_protocol::LABEL_ROUTED_BY_AGENT))
            || effective_background
            || agent_labels
                .get(orbit_protocol::LABEL_SESSION_TIER)
                .map(String::as_str)
                == Some(orbit_protocol::SESSION_TIER_SUBAGENT);
        let mut cluster_suggestion = None;

        let ws = if let Some(ref ws_id) = spec.workspace_id {
            let ws_id_owned = ws_id.clone();
            let existing_ws = self
                .try_store(move |s| -> anyhow::Result<WorkspaceSummary> {
                    s.get_workspace(&ws_id_owned)?
                        .ok_or_else(|| anyhow::anyhow!("workspace `{ws_id_owned}` not found"))
                })
                .await?;
            // Support spawning an isolated worktree peer INSIDE the same logical Mission Workspace!
            if spec.worktree {
                let src_for_wt = if !spec.cwd.trim().is_empty() {
                    crate::expand_host_path(&spec.cwd)
                } else {
                    crate::expand_host_path(
                        existing_ws
                            .source_cwd
                            .as_deref()
                            .unwrap_or(&existing_ws.cwd),
                    )
                };
                if resolve_git_scope(&src_for_wt).await.is_none() {
                    anyhow::bail!(
                        "not_a_git_repo: `{}` is not a Git repository. Disable Worktree or pick a nested Git repository.",
                        src_for_wt.display()
                    );
                }
                let auto_branch = spec
                    .branch
                    .clone()
                    .unwrap_or_else(|| auto_worktree_branch(&human_seed));
                let (wt_path, created_br) = create_worktree_with_mode_pooled(
                    &self.home_dir,
                    &src_for_wt,
                    spec.worktree_mode,
                    Some(&auto_branch),
                    spec.base_ref.as_deref(),
                    spec.pr_number,
                    Some(&self.worktree_pool),
                )
                .await?;
                let wt_str = wt_path.to_string_lossy().to_string();
                let normalized_wt_source = resolve_git_main_checkout_root(&src_for_wt)
                    .await
                    .unwrap_or(src_for_wt);
                agent_labels.insert(
                    "orbit.worktree_source_cwd".into(),
                    normalized_wt_source.to_string_lossy().to_string(),
                );
                if let Some(br) = created_br {
                    agent_labels.insert("orbit.worktree_branch".into(), br);
                }
                agent_cwd_override = Some(wt_str);
            }
            // Promoting an unclassified container to a curated Mission Workspace when explicitly targeted by a primary Conversation
            if !existing_ws.is_curated && !effective_background && !is_subagent_prelim {
                let ws_id_promote = existing_ws.workspace_id.clone();
                let promoted = self
                    .try_store(move |s| s.set_workspace_curated(&ws_id_promote, true))
                    .await?
                    .unwrap_or(existing_ws);
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::WorkspaceUpdated(promoted.clone()));
                promoted
            } else {
                existing_ws
            }
        } else if spec.worktree {
            let auto_branch = spec
                .branch
                .clone()
                .unwrap_or_else(|| auto_worktree_branch(&human_seed));
            self.create_workspace_v2(CreateWorkspaceSpec {
                source_cwd: spec.cwd.clone(),
                title: Some(computed_title.clone()),
                worktree_branch: Some(auto_branch),
                base_ref: spec.base_ref.clone(),
                isolation: WorkspaceIsolation::Worktree,
                worktree_mode: spec.worktree_mode,
                pr_number: spec.pr_number,
                parent_workspace_id: parent_agent.as_ref().map(|p| p.workspace_id.clone()),
                background: effective_background,
                project_root: Some(inferred_project_root.clone()),
                mission_goal: None,
                allow_reuse_existing: false,
                is_curated: false,
            })
            .await?
        } else {
            let parent_ws_opt = if let Some(ref parent) = parent_agent
                && (spec.cwd.trim().is_empty() || spec.cwd == parent.cwd)
            {
                let pws_id = parent.workspace_id.clone();
                self.try_store(move |s| s.get_workspace(&pws_id))
                    .await
                    .ok()
                    .flatten()
            } else {
                None
            };
            if let Some(parent_ws) = parent_ws_opt {
                parent_ws
            } else {
                // Top-level local conversation: run two-stage Auto-Clustering when enabled
                let cfg_auto_cluster = self.orch_config.read().await.auto_cluster_enabled;
                let should_eval_cluster = !effective_background
                    && parent_agent.is_none()
                    && spec.auto_cluster.unwrap_or(cfg_auto_cluster)
                    && !human_seed.trim().is_empty();

                let git_branch_now = inspect_git_status(&expanded_cwd).await.branch;
                let (evaluated, auto_applied_ws) = if should_eval_cluster {
                    let project_root_cl = inferred_project_root.clone();
                    let cwd_cl = expanded_cwd_str.clone();
                    let seed_cl = human_seed.clone();
                    let badges_cl = spec.initial_badges.clone();
                    self.try_store(move |s| -> anyhow::Result<_> {
                        let mut evaluated = evaluate_auto_cluster(
                            s,
                            &project_root_cl,
                            &cwd_cl,
                            git_branch_now.as_deref(),
                            &seed_cl,
                            &badges_cl,
                            None,
                            true,
                        );
                        let applied_ws = if let Some(ref mut sug) = evaluated
                            && sug.auto_applied
                            && let Ok(Some(target_ws)) = s.get_workspace(&sug.target_workspace_id)
                            && (!target_ws.is_worktree
                                || crate::workspace_cluster::normalize_root_path(&target_ws.cwd)
                                    == crate::workspace_cluster::normalize_root_path(&cwd_cl))
                        {
                            let _ = s.update_workspace_goal(
                                &target_ws.workspace_id,
                                None,
                                None,
                                None,
                                Some(true),
                            );
                            sug.previous_workspace_id = None;
                            Some(
                                s.get_workspace(&target_ws.workspace_id)?
                                    .unwrap_or(target_ws),
                            )
                        } else {
                            None
                        };
                        Ok((evaluated, applied_ws))
                    })
                    .await?
                } else {
                    (None, None)
                };

                if let Some(applied_ws) = auto_applied_ws {
                    cluster_suggestion = evaluated;
                    applied_ws
                } else {
                    cluster_suggestion = evaluated;
                    self.create_workspace_v2(CreateWorkspaceSpec {
                        source_cwd: spec.cwd.clone(),
                        title: Some(computed_title.clone()),
                        worktree_branch: None,
                        base_ref: None,
                        isolation: WorkspaceIsolation::Local,
                        worktree_mode: WorktreeCreateMode::BranchOff,
                        pr_number: None,
                        parent_workspace_id: parent_agent.as_ref().map(|p| p.workspace_id.clone()),
                        background: effective_background,
                        project_root: Some(inferred_project_root.clone()),
                        mission_goal: None,
                        allow_reuse_existing: false,
                        is_curated: false,
                    })
                    .await?
                }
            }
        };

        let now = Utc::now();
        let agent_id = format!("ag_{}", Uuid::new_v4().simple());
        let final_cwd = agent_cwd_override.unwrap_or_else(|| ws.cwd.clone());

        // Evaluate PrePromptSubmit lifecycle hooks BEFORE persisting the agent, acquiring
        // keep-awake, emitting PeerJoined, or broadcasting AgentUpdated so a blocked initial
        // prompt leaves zero DB rows or ghost UI state behind.
        let mut initial_prompt = spec.initial_prompt;
        if !initial_prompt.trim().is_empty() {
            let hook_outcome = Box::pin(self.hooks.dispatch_event(
                orbit_protocol::HookEventKind::PrePromptSubmit,
                Some(Path::new(&final_cwd)),
                Some(provider.slug()),
                serde_json::json!({
                    "event": "pre_prompt_submit",
                    "agent_id": &agent_id,
                    "workspace_id": &ws.workspace_id,
                    "cwd": &final_cwd,
                    "provider": provider.slug(),
                    "prompt": &initial_prompt,
                }),
            ))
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
                initial_prompt = updated;
            }
        }

        let ws_id_peers = ws.workspace_id.clone();
        let existing_peers = self
            .try_store(move |s| s.list_agents_filtered(Some(&ws_id_peers), false, false, None))
            .await
            .unwrap_or_default();
        agent_labels.remove(LABEL_MODE_EXACT);
        agent_labels.remove(orbit_protocol::LABEL_ACCOUNT_SLOT_PINNED);
        if spec.handle.as_deref().is_some_and(|h| !h.trim().is_empty()) {
            agent_labels.insert("orbit.handle_locked".into(), "1".into());
        }
        if spec.title.as_deref().is_some_and(|t| !t.trim().is_empty()) {
            agent_labels.insert("orbit.title_locked".into(), "1".into());
        }
        let resolved_background = if parent_is_interactive {
            false
        } else {
            effective_background || ws.background
        };
        let resolved_tier = orbit_protocol::resolve_session_tier(
            resolved_background,
            spec.parent_agent_id.as_deref(),
            &agent_labels,
        );
        agent_labels.insert(
            orbit_protocol::LABEL_SESSION_TIER.into(),
            resolved_tier.slug().to_string(),
        );
        let startup_packs = crate::tools::default_startup_mcp_packs();
        agent_labels.insert(
            crate::tools::LABEL_MCP_PACKS.into(),
            crate::tools::format_mcp_packs_label(&startup_packs),
        );
        let explicit_account_slot = agent_labels
            .remove(orbit_protocol::LABEL_ACCOUNT_SLOT_ID)
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if let Some(explicit_slot_id) = explicit_account_slot {
            if provider == ProviderKind::Acp {
                anyhow::bail!("explicit account slot selection is not supported for ACP agents");
            }
            if let Some(mgr) = self.account_slots().await {
                let slot = mgr
                    .get_slot(provider, &explicit_slot_id)
                    .await
                    .ok_or_else(|| {
                        anyhow::anyhow!(
                            "account slot `{explicit_slot_id}` not found for {}",
                            provider.slug()
                        )
                    })?;
                if matches!(
                    slot.auth_state,
                    orbit_protocol::AccountSlotAuthState::AuthRequired
                        | orbit_protocol::AccountSlotAuthState::Unauthenticated
                ) {
                    anyhow::bail!("account slot `{explicit_slot_id}` requires authentication");
                }
            }
            agent_labels.insert(
                orbit_protocol::LABEL_ACCOUNT_SLOT_ID.into(),
                explicit_slot_id,
            );
            agent_labels.insert(orbit_protocol::LABEL_ACCOUNT_SLOT_PINNED.into(), "1".into());
        } else if provider != ProviderKind::Acp
            && let Some(mgr) = self.account_slots().await
        {
            let running_load = self.live_running_counts_by_provider_slot().await;
            if let Some(selected_slot) = mgr
                .select_slot_for_new_session_with_load(provider, model.as_deref(), &running_load)
                .await
            {
                agent_labels.insert(orbit_protocol::LABEL_ACCOUNT_SLOT_ID.into(), selected_slot);
            }
        }
        let allocated_handle = allocate_unique_handle(
            spec.handle.as_deref(),
            provider,
            profile.as_ref().map(|p| p.name.as_str()),
            Some(&human_seed),
            &existing_peers,
        );

        let extra_strs: Vec<String> = spec
            .extra_dirs
            .into_iter()
            .filter(|s| !s.trim().is_empty() && s.trim() != final_cwd)
            .collect();

        let summary = AgentSummary {
            agent_id: agent_id.clone(),
            workspace_id: ws.workspace_id.clone(),
            cwd: final_cwd,
            title: computed_title,
            provider,
            model,
            effort,
            fast_mode,
            mode,
            status: AgentStatus::Initializing,
            parent_agent_id: spec.parent_agent_id,
            parent_host_id: spec.parent_host_id,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: resolved_background,
            auto_archive: spec.auto_archive,
            profile_id: profile
                .as_ref()
                .map(|p| p.profile_id.clone())
                .or(spec.profile_id),
            labels: agent_labels,
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: Some(allocated_handle.clone()),
            cluster_suggestion,
            task_summary: None,
            forked_from_agent_id: None,
            forked_at_seq: None,
            acp_agent_id,
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };
        let summary_insert = summary.clone();
        let extra_dirs_insert = extra_strs;
        let emit_peer_joined = !existing_peers.is_empty()
            && !summary.background
            && (!summary.is_subagent() || summary.labels.contains_key("orbit.workspace_helper"));
        let ws_id_insert = ws.workspace_id.clone();
        let aid_insert = agent_id.clone();
        let handle_insert = allocated_handle.clone();
        let (peer_joined_ev, refreshed_ws_opt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                s.upsert_agent(&summary_insert, None)?;
                if !extra_dirs_insert.is_empty() {
                    let _ = s.set_agent_extra_dirs(&aid_insert, &extra_dirs_insert);
                }
                let (ev, refreshed_ws) = if emit_peer_joined {
                    let ev = s
                        .append_workspace_event(
                            &ws_id_insert,
                            Some(&aid_insert),
                            Some(&handle_insert),
                            WorkspaceEventKind::PeerJoined,
                            &format!(
                                "@{} ({}) joined workspace",
                                handle_insert,
                                provider.display_name()
                            ),
                            None,
                        )
                        .ok();
                    let refreshed_ws = s.get_workspace(&ws_id_insert).ok().flatten();
                    (ev, refreshed_ws)
                } else {
                    (None, None)
                };
                Ok((ev, refreshed_ws))
            })
            .await?;
        self.keep_awake
            .notify_agent_status(&agent_id, &summary.status);
        if let Some(ws_ev) = peer_joined_ev {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceEventRecorded(ws_ev));
        }
        if let Some(refreshed_ws) = refreshed_ws_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::WorkspaceUpdated(refreshed_ws));
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(summary.clone()));
        self.reconcile_workspace_watch(&summary.workspace_id).await;
        if let Some(ref pid) = summary.parent_agent_id {
            self.refresh_ancestors_async_work_flag(pid).await;
        }
        let launch_gen = self.bump_generation(&agent_id).await;

        // Fire SessionStart lifecycle hooks asynchronously (non-blocking).
        {
            let hooks = Arc::clone(&self.hooks);
            let cwd_hook = PathBuf::from(&summary.cwd);
            let prov_slug = summary.provider.slug().to_string();
            let payload = serde_json::json!({
                "event": "session_start",
                "agent_id": &summary.agent_id,
                "workspace_id": &summary.workspace_id,
                "cwd": &summary.cwd,
                "provider": &prov_slug,
                "model": &summary.model,
                "title": &summary.title,
            });
            tokio::spawn(async move {
                let _ = hooks
                    .dispatch_event(
                        orbit_protocol::HookEventKind::SessionStart,
                        Some(&cwd_hook),
                        Some(&prov_slug),
                        payload,
                    )
                    .await;
            });
        }

        let max_duration_secs = spec.max_duration_secs.filter(|&s| s > 0);
        let initial_rule_badges = spec.initial_badges.clone();
        // Persist the initial prompt IMMEDIATELY (`< 1ms`) so `AgentCreated` returns right away
        // and clients see the clean message + badges (or sourced agent dispatch bubble) at 0ms
        // without blocking the socket!
        let (initial_turn, final_agent_opt) = if !initial_prompt.trim().is_empty() {
            let tid = format!("turn_{}", Uuid::new_v4().simple());
            let visible_text = spec
                .initial_display_prompt
                .unwrap_or_else(|| initial_prompt.clone());
            let aid_p = agent_id.clone();
            let tid_p = tid.clone();
            let badges_p = spec.initial_badges;
            let initial_prompt_source = spec.initial_prompt_source;
            let record_initial_human_prompt = spec.initial_prompt_from_human
                && summary.parent_agent_id.is_none()
                && !summary.background
                && summary.is_primary_conversation()
                && initial_prompt_source.is_none();
            let mark_read = summary.parent_agent_id.is_none() && initial_prompt_source.is_none();
            let dispatched_ms = Utc::now().timestamp_millis();
            let (ev, final_ag) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let payload = if let Some(src) = initial_prompt_source {
                        TimelinePayload::AgentMessage {
                            message_id: format!("am_{}", Uuid::new_v4().simple()),
                            kind: src.kind,
                            source_agent_id: src.source_agent_id,
                            source_host_id: src.source_host_id,
                            source_title: src.source_title,
                            event: src.event.or_else(|| Some("initial_prompt".into())),
                            text: visible_text,
                            permission_context: src.permission_context,
                            delivery_status: Some(AgentMessageDeliveryStatus::Dispatched),
                            delivery_turn_id: Some(tid_p.clone()),
                            blocking_turn_id: None,
                            queued_at_ms: Some(dispatched_ms),
                            dispatched_at_ms: Some(dispatched_ms),
                            settled_at_ms: None,
                        }
                    } else {
                        TimelinePayload::UserPrompt {
                            message_id: format!("u_{}", Uuid::new_v4().simple()),
                            text: visible_text,
                            badges: badges_p,
                        }
                    };
                    let ev = s.append_timeline_event(&aid_p, 1, Some(&tid_p), payload)?;
                    let prompt_seq = ev.seq;
                    if record_initial_human_prompt {
                        let _ = s.touch_agent_human_prompt_at(&aid_p, ev.timestamp);
                    }
                    // Authoritative multi-device sync: human's own prompt is already read by the creator.
                    if mark_read {
                        let _ = s.mark_agent_read_seq(&aid_p, Some(prompt_seq));
                    }
                    let final_ag = s.get_agent(&aid_p)?;
                    Ok((ev, final_ag))
                })
                .await?;
            let prompt_seq = ev.seq;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
            (Some((tid, prompt_seq)), final_ag)
        } else {
            let aid_p = agent_id.clone();
            let final_ag = self.try_store(move |s| s.get_agent(&aid_p)).await?;
            (None, final_ag)
        };

        let mgr = Arc::clone(self);
        let summary_bg = summary.clone();
        let ag_id_bg = agent_id.clone();
        if initial_turn.is_some() {
            self.slots.with_state_mut(&ag_id_bg, |st| {
                st.pending_initial_prompt = true;
                st.awaiting_initial_turn_start = true;
            });
        }
        tokio::spawn(async move {
            let is_managed_subagent = summary_bg.parent_agent_id.is_some();
            if is_managed_subagent {
                let acquired = mgr
                    .subagent_scheduler
                    .acquire_slot(&ag_id_bg, || {
                        mgr.current_generation_sync(&ag_id_bg) != launch_gen
                    })
                    .await;
                if !acquired {
                    mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                        st.pending_initial_prompt = false;
                        st.awaiting_initial_turn_start = false;
                    });
                    return;
                }
            }
            if let Some((ref turn_id, prompt_seq)) = initial_turn
                && mgr.current_generation(&ag_id_bg).await == launch_gen
                && let Some(tree_oid) = capture_git_tree_snapshot(Path::new(&summary_bg.cwd)).await
                && mgr.current_generation(&ag_id_bg).await == launch_gen
            {
                let aid_cp = ag_id_bg.clone();
                let tid_cp = turn_id.clone();
                let _ = mgr
                    .with_store(move |s| {
                        let _ =
                            s.save_turn_checkpoint(&aid_cp, prompt_seq, Some(&tid_cp), &tree_oid);
                    })
                    .await;
            }
            if mgr.current_generation(&ag_id_bg).await != launch_gen {
                mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                    st.pending_initial_prompt = false;
                    st.awaiting_initial_turn_start = false;
                });
                mgr.subagent_scheduler.release_slot(&ag_id_bg);
                return;
            }

            // Transient startup retry (up to 2 retries with bounded 1s/3s backoff) plus a
            // launch-burst semaphore for managed subagents so simultaneous fan-out spawns never
            // stampede local OAuth/PTY startup.
            const RETRY_DELAYS_SECS: [u64; 2] = [1, 3];
            let mut attempt: usize = 0;
            let spawn_result = loop {
                let launch_permit = if is_managed_subagent {
                    match mgr
                        .subagent_scheduler
                        .acquire_launch_permit(|| {
                            mgr.current_generation_sync(&ag_id_bg) != launch_gen
                        })
                        .await
                    {
                        Some(p) => Some(p),
                        None => {
                            mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                                st.pending_initial_prompt = false;
                                st.awaiting_initial_turn_start = false;
                            });
                            mgr.subagent_scheduler.release_slot(&ag_id_bg);
                            return;
                        }
                    }
                } else {
                    None
                };

                let res = mgr
                    .spawn_and_wire_driver(
                        &summary_bg,
                        executable.clone(),
                        None,
                        None,
                        false,
                        None,
                        false,
                        launch_gen,
                    )
                    .await;
                drop(launch_permit);

                match res {
                    Ok(cmd_tx) => break Ok(cmd_tx),
                    Err(e) => {
                        let err_str = e.to_string();
                        if attempt < RETRY_DELAYS_SECS.len()
                            && mgr.current_generation(&ag_id_bg).await == launch_gen
                            && crate::manager::subagent_scheduler::is_transient_startup_error(
                                &err_str,
                            )
                        {
                            let delay_s = RETRY_DELAYS_SECS[attempt];
                            attempt += 1;
                            tracing::warn!(
                                agent_id = %ag_id_bg,
                                attempt,
                                delay_s,
                                error = %err_str,
                                "Transient initial driver startup failure; retrying after bounded backoff"
                            );
                            tokio::time::sleep(Duration::from_secs(delay_s)).await;
                            if mgr.current_generation(&ag_id_bg).await != launch_gen {
                                mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                                    st.pending_initial_prompt = false;
                                    st.awaiting_initial_turn_start = false;
                                });
                                mgr.subagent_scheduler.release_slot(&ag_id_bg);
                                return;
                            }
                            continue;
                        }
                        break Err(e);
                    }
                }
            };

            match spawn_result {
                Ok(cmd_tx) => {
                    if mgr.current_generation(&ag_id_bg).await != launch_gen {
                        mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                            st.pending_initial_prompt = false;
                            st.awaiting_initial_turn_start = false;
                        });
                        mgr.subagent_scheduler.release_slot(&ag_id_bg);
                        let _ = cmd_tx.send(DriverCommand::Shutdown).await;
                        return;
                    }
                    if let Some(secs) = max_duration_secs {
                        let mgr_wd = Arc::clone(&mgr);
                        let ag_id_wd = ag_id_bg.clone();
                        let mut bcast_rx = mgr_wd.broadcast_tx.subscribe();
                        tokio::spawn(async move {
                            mgr_wd
                                .run_subagent_max_duration_watchdog(
                                    &ag_id_wd,
                                    launch_gen,
                                    Duration::from_secs(secs),
                                    secs,
                                    &mut bcast_rx,
                                )
                                .await;
                        });
                    }
                    if let Some((turn_id, _)) = initial_turn {
                        let sanitized = sanitize_human_prompt_for_wire(&initial_prompt, &turn_id);
                        let enriched = mgr
                            .with_first_turn_memory(
                                &summary_bg.cwd,
                                &initial_prompt,
                                sanitized.clone(),
                            )
                            .await;
                        let with_rules = mgr
                            .augment_prompt_with_path_rules(
                                &ag_id_bg,
                                &initial_rule_badges,
                                &sanitized,
                                enriched,
                            )
                            .await;
                        let wire = mgr
                            .augment_prompt_with_workspace_context(&ag_id_bg, with_rules)
                            .await;
                        let should_dispatch = mgr.current_generation(&ag_id_bg).await == launch_gen
                            && mgr
                                .slots
                                .with_existing_state_mut(&ag_id_bg, |st| {
                                    std::mem::replace(&mut st.pending_initial_prompt, false)
                                })
                                .unwrap_or(false);
                        if !should_dispatch {
                            mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                                st.awaiting_initial_turn_start = false;
                            });
                            mgr.subagent_scheduler.release_slot(&ag_id_bg);
                            return;
                        }
                        mgr.unfinalized_prompts
                            .write()
                            .await
                            .note_turn_started(&ag_id_bg, &turn_id);
                        if cmd_tx
                            .send(DriverCommand::SendPrompt {
                                turn_id,
                                prompt: wire,
                                behavior: ActiveTurnBehavior::Steer,
                                origin: PromptOrigin::Human,
                                message_ids: Vec::new(),
                                message_id: None,
                                delivery_receipt: None,
                            })
                            .await
                            .is_err()
                        {
                            mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                                st.awaiting_initial_turn_start = false;
                            });
                            mgr.subagent_scheduler.release_slot(&ag_id_bg);
                        }
                    }
                }
                Err(e) => {
                    mgr.slots.with_existing_state_mut(&ag_id_bg, |st| {
                        st.pending_initial_prompt = false;
                        st.awaiting_initial_turn_start = false;
                    });
                    mgr.record_initial_driver_startup_error(&ag_id_bg, launch_gen, e.to_string())
                        .await;
                }
            }
        });

        Ok(final_agent_opt.unwrap_or(summary))
    }

    pub(crate) async fn run_subagent_max_duration_watchdog(
        &self,
        agent_id: &str,
        launch_gen: u64,
        timeout: Duration,
        reported_secs: u64,
        bcast_rx: &mut tokio::sync::broadcast::Receiver<DaemonBroadcast>,
    ) {
        let mut remaining = timeout;
        let mut active_since: Option<tokio::time::Instant> = Some(tokio::time::Instant::now());
        let mut saw_active = false;

        let apply_status = |status: &AgentStatus,
                            saw_active: &mut bool,
                            remaining: &mut Duration,
                            active_since: &mut Option<tokio::time::Instant>|
         -> bool {
            let now = tokio::time::Instant::now();
            match status {
                AgentStatus::Running { .. } | AgentStatus::AutonomousWakeup { .. } => {
                    *saw_active = true;
                    if active_since.is_none() {
                        *active_since = Some(now);
                    }
                    false
                }
                AgentStatus::Waiting { .. } | AgentStatus::AwaitingPermission { .. } => {
                    // Pause active-execution countdown while awaiting permission or subagent/timer waits.
                    *saw_active = true;
                    if let Some(started) = active_since.take() {
                        *remaining =
                            remaining.saturating_sub(now.saturating_duration_since(started));
                    }
                    false
                }
                AgentStatus::Idle if *saw_active => {
                    // Initial turn settled cleanly; disarm so follow-up turns on the
                    // reused driver are never killed by Turn 1's expired timer.
                    true
                }
                AgentStatus::Initializing | AgentStatus::Idle => {
                    if active_since.is_none() {
                        *active_since = Some(now);
                    }
                    false
                }
                AgentStatus::Error { .. } | AgentStatus::Closed => true,
            }
        };

        let aid_init = agent_id.to_string();
        if let Ok(Some(ag)) = self
            .with_store(move |s| s.get_agent(&aid_init).ok().flatten())
            .await
            && (ag.archived_at.is_some()
                || apply_status(
                    &ag.status,
                    &mut saw_active,
                    &mut remaining,
                    &mut active_since,
                ))
        {
            return;
        }
        loop {
            if self.current_generation(agent_id).await != launch_gen {
                return;
            }
            let wait_dur = if let Some(started) = active_since {
                let elapsed = tokio::time::Instant::now().saturating_duration_since(started);
                if elapsed >= remaining {
                    break;
                }
                remaining.saturating_sub(elapsed)
            } else {
                // Countdown paused (e.g. AwaitingPermission / Waiting): wait for state transitions.
                Duration::from_secs(30)
            };
            match tokio::time::timeout(wait_dur, bcast_rx.recv()).await {
                Ok(Ok(DaemonBroadcast::AgentUpdated(ag))) if ag.agent_id == agent_id => {
                    if ag.archived_at.is_some()
                        || apply_status(
                            &ag.status,
                            &mut saw_active,
                            &mut remaining,
                            &mut active_since,
                        )
                    {
                        return;
                    }
                }
                Ok(Ok(DaemonBroadcast::AgentDeleted(deleted_id))) if deleted_id == agent_id => {
                    return;
                }
                Ok(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => {
                    let aid_chk = agent_id.to_string();
                    let snap = self
                        .with_store(move |s| s.get_agent(&aid_chk).ok().flatten())
                        .await
                        .ok()
                        .flatten();
                    match snap {
                        None => return,
                        Some(ag)
                            if ag.archived_at.is_some()
                                || apply_status(
                                    &ag.status,
                                    &mut saw_active,
                                    &mut remaining,
                                    &mut active_since,
                                ) =>
                        {
                            return;
                        }
                        Some(_) => {}
                    }
                }
                Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => return,
                Ok(Ok(_)) => {}
                Err(_) => {
                    if active_since.is_some() {
                        break;
                    }
                }
            }
        }
        self.enforce_subagent_max_duration(agent_id, launch_gen, reported_secs)
            .await;
    }

    async fn enforce_subagent_max_duration(&self, agent_id: &str, launch_gen: u64, secs: u64) {
        if self.current_generation(agent_id).await != launch_gen {
            return;
        }
        let aid_check = agent_id.to_string();
        let still_active = self
            .with_store(move |s| {
                s.get_agent(&aid_check).ok().flatten().is_some_and(|ag| {
                    ag.archived_at.is_none()
                        && matches!(
                            ag.status,
                            AgentStatus::Initializing
                                | AgentStatus::Running { .. }
                                | AgentStatus::AutonomousWakeup { .. }
                        )
                })
            })
            .await
            .unwrap_or(false);
        if !still_active {
            return;
        }
        tracing::warn!(
            agent_id,
            max_duration_secs = secs,
            "Subagent exceeded max_duration_secs; stopping driver and marking Error"
        );
        self.cancel_deferred_finish(agent_id);
        self.sync_async_work_cache(agent_id, false, None);
        let _ = self
            .stop_and_wait_driver_with_cleanup(agent_id, PendingGateCleanup::ResolveInTimeline)
            .await;
        self.subagent_scheduler.release_slot(agent_id);
        let aid_err = agent_id.to_string();
        let err_msg = format!("Subagent timed out after {secs}s");
        if let Ok((ev_opt, ag_opt)) = self
            .with_store(move |s| {
                let Some(existing) = s.get_agent(&aid_err).ok().flatten() else {
                    return (None, None);
                };
                if existing.archived_at.is_some()
                    || matches!(
                        existing.status,
                        AgentStatus::Idle | AgentStatus::Error { .. } | AgentStatus::Closed
                    )
                {
                    return (None, None);
                }
                let ev = s
                    .append_timeline_event(
                        &aid_err,
                        1,
                        None,
                        TimelinePayload::StatusChanged {
                            status: AgentStatus::Error {
                                message: err_msg,
                                recoverable: true,
                            },
                        },
                    )
                    .ok();
                if !existing.background {
                    let _ = s.set_agent_attention(&aid_err, AttentionState::Error);
                }
                let ag = s.get_agent(&aid_err).ok().flatten();
                (ev, ag)
            })
            .await
        {
            if let Some(ev) = ev_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(ev.into()));
            }
            if let Some(ag) = ag_opt {
                let parent_id = ag.parent_agent_id.clone();
                let ws_id = ag.workspace_id.clone();
                let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
                if let Some(timers) = self.conditional_timers().await {
                    if let Some(ref pid) = parent_id {
                        let all_settled = self.are_all_subagents_settled_async(pid).await;
                        timers.notify_subagent_settled(pid, all_settled).await;
                    }
                    timers.notify_workspace_peer_settled(&ws_id, agent_id).await;
                }
                if let Some(ref pid) = parent_id {
                    self.notify_ancestors_async_dependency_settled(pid).await;
                }
            }
        }
    }

    async fn record_initial_driver_startup_error(
        &self,
        agent_id: &str,
        launch_gen: u64,
        err_msg: String,
    ) {
        self.subagent_scheduler.release_slot(agent_id);
        if self.current_generation(agent_id).await != launch_gen {
            return;
        }
        self.keep_awake.mark_agent_idle(agent_id);
        self.cancel_deferred_finish(agent_id);
        self.sync_async_work_cache(agent_id, false, None);
        let aid_err = agent_id.to_string();
        if let Ok((ev_opt, ag_opt)) = self
            .with_store(move |s| {
                let ev = s
                    .append_timeline_event(
                        &aid_err,
                        1,
                        None,
                        TimelinePayload::StatusChanged {
                            status: AgentStatus::Error {
                                message: err_msg,
                                recoverable: true,
                            },
                        },
                    )
                    .ok();
                let _ = s.set_agent_attention(&aid_err, AttentionState::Error);
                let ag = s.get_agent(&aid_err).ok().flatten();
                (ev, ag)
            })
            .await
        {
            if let Some(ev) = ev_opt {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::TimelineLive(ev.into()));
            }
            if let Some(ag) = ag_opt {
                let parent_id = ag.parent_agent_id.clone();
                let ws_id = ag.workspace_id.clone();
                let _ = self.broadcast_tx.send(DaemonBroadcast::AgentUpdated(ag));
                if let Some(timers) = self.conditional_timers().await {
                    if let Some(ref pid) = parent_id {
                        let all_settled = self.are_all_subagents_settled_async(pid).await;
                        timers.notify_subagent_settled(pid, all_settled).await;
                    }
                    timers.notify_workspace_peer_settled(&ws_id, agent_id).await;
                }
                if let Some(ref pid) = parent_id {
                    self.notify_ancestors_async_dependency_settled(pid).await;
                }
            }
        }
    }

    /// Fork/branch an existing conversation into a new session (either in the same directory
    /// or inside a freshly provisioned git worktree), atomically cloning timeline history up to
    /// `spec.up_to_seq` (inclusive, or the full timeline when `None`).
    ///
    /// - Full-tail forks (`up_to_seq` is `None` or `>= source.latest_seq`) attempt native upstream
    ///   session forking (`--resume <sid> --fork-session` on Claude, `thread/fork` on Codex,
    ///   `session/fork` when advertised on Antigravity) with graceful fallback to a fresh session
    ///   seeded with compact handoff context built from the cloned events.
    /// - Mid-thread forks (`up_to_seq < source.latest_seq`) ALWAYS start a fresh upstream session
    ///   seeded strictly with handoff context built from the cloned prefix (`<= up_to_seq`) so
    ///   post-fork turns from the parent never leak into the branch.
    pub async fn fork_agent(
        self: &Arc<Self>,
        spec: ForkAgentSpec,
    ) -> anyhow::Result<ForkAgentOutcome> {
        self.fork_agent_with_parent(spec, None, None).await
    }

    pub async fn fork_agent_with_parent(
        self: &Arc<Self>,
        spec: ForkAgentSpec,
        caller_parent_agent_id: Option<String>,
        caller_parent_host_id: Option<String>,
    ) -> anyhow::Result<ForkAgentOutcome> {
        let norm_parent_host =
            caller_parent_host_id.filter(|h| !h.trim().is_empty() && h != &self.host_id);
        let mut caller_mesh_scope: Option<orbit_protocol::MeshScope> = None;
        let parent_ag_opt = if norm_parent_host.is_none()
            && let Some(ref pid) = caller_parent_agent_id
        {
            let pid_q = pid.clone();
            self.try_store(move |s| s.get_agent(&pid_q))
                .await
                .ok()
                .flatten()
        } else {
            None
        };
        let (effective_parent_agent, local_routed_by) = if let (Some(pid), Some(parent_ag)) =
            (caller_parent_agent_id.as_ref(), parent_ag_opt)
        {
            caller_mesh_scope = parent_ag.mesh_scope();
            if parent_ag.is_personal_router() {
                (None, Some(pid.clone()))
            } else {
                (caller_parent_agent_id, None)
            }
        } else {
            (caller_parent_agent_id, None)
        };
        let is_agent_spawned_subagent = effective_parent_agent.is_some();
        // Preflight validations BEFORE creating any workspace/worktree or mutating SQLite
        if let Some(seq) = spec.up_to_seq {
            i64::try_from(seq).map_err(|_| anyhow::anyhow!("up_to_seq exceeds supported range"))?;
        }

        let src_aid = spec.source_agent_id.clone();
        let (source, source_ws) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let source = s
                    .get_agent(&src_aid)?
                    .ok_or_else(|| anyhow::anyhow!("source agent `{src_aid}` not found"))?;
                let source_ws = s.get_workspace(&source.workspace_id)?;
                Ok((source, source_ws))
            })
            .await?;
        let inherited_fork_mesh_scope =
            attenuate_mesh_scope(caller_mesh_scope.as_ref(), source.mesh_scope().as_ref())?;

        let initial_prompt_text = spec
            .initial_prompt
            .map(|p| p.trim().to_string())
            .filter(|p| !p.is_empty());

        let preflight_executable = if initial_prompt_text.is_some() {
            let (exe, _) = self
                .resolve_launch_executable(source.provider, source.acp_agent_id.as_deref())
                .await?;
            Some(exe)
        } else {
            None
        };

        let explicit_title = spec
            .title
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned);
        let derived_title = explicit_title.clone().unwrap_or_else(|| {
            let trimmed = source.title.trim();
            let base = trimmed
                .strip_suffix(" (fork)")
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(if trimmed.is_empty() {
                    "Session"
                } else {
                    trimmed
                });
            format!("{base} (fork)")
        });

        let (
            target_workspace_id,
            target_cwd,
            created_workspace,
            shared_curated_workspace,
            peer_wt_meta,
        ) = match spec.target {
            ForkTarget::SameDirectory => {
                let reuse_source_ws = source_ws
                    .as_ref()
                    .is_some_and(|w| w.is_curated || w.is_worktree);
                if reuse_source_ws {
                    let is_curated = source_ws.as_ref().is_some_and(|w| w.is_curated);
                    (
                        source.workspace_id.clone(),
                        source.cwd.clone(),
                        None,
                        is_curated,
                        None,
                    )
                } else {
                    // Standalone non-curated local thread: provision a dedicated non-curated
                    // local workspace (matching `create_and_start_agent`) so archiving one
                    // thread never archives the other.
                    let project_root = source_ws
                        .as_ref()
                        .and_then(|w| w.project_root.clone())
                        .or_else(|| Some(source.cwd.clone()));
                    let new_ws = self
                        .create_workspace_v2(CreateWorkspaceSpec {
                            source_cwd: source.cwd.clone(),
                            title: Some(derived_title.clone()),
                            worktree_branch: None,
                            base_ref: None,
                            isolation: WorkspaceIsolation::Local,
                            worktree_mode: WorktreeCreateMode::BranchOff,
                            pr_number: None,
                            parent_workspace_id: Some(source.workspace_id.clone()),
                            background: source.background,
                            project_root,
                            mission_goal: None,
                            allow_reuse_existing: false,
                            is_curated: false,
                        })
                        .await?;
                    (
                        new_ws.workspace_id.clone(),
                        new_ws.cwd.clone(),
                        Some(new_ws),
                        false,
                        None,
                    )
                }
            }
            ForkTarget::NewWorktree { branch, base_ref } => {
                let src_for_wt = source
                    .labels
                    .get("orbit.worktree_source_cwd")
                    .map(String::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| {
                        source_ws
                            .as_ref()
                            .and_then(|w| w.source_cwd.as_deref())
                            .filter(|s| !s.trim().is_empty())
                    })
                    .unwrap_or(&source.cwd);
                let expanded_src = crate::expand_host_path(src_for_wt);
                if resolve_git_scope(&expanded_src).await.is_none() {
                    anyhow::bail!(
                        "not_a_git_repo: `{}` is not a Git repository. Fork in the same directory instead.",
                        expanded_src.display()
                    );
                }
                let branch_name = match branch.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                    Some(b) => validate_git_branch_name(&expanded_src, b).await?,
                    None => {
                        format!("orbit/fork-{}", &Uuid::new_v4().simple().to_string()[..6])
                    }
                };
                let effective_base_ref =
                    match base_ref.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                        Some(b) => Some(validate_git_base_ref(&expanded_src, b).await?),
                        None => {
                            // If forking an agent already running inside a worktree, default
                            // `base_ref` to that worktree's branch so we branch from its commits
                            // instead of the main checkout's HEAD.
                            let peer_wt_branch = source
                                .labels
                                .get("orbit.worktree_branch")
                                .map(String::as_str)
                                .filter(|s| !s.trim().is_empty());
                            let ws_wt_branch = source_ws
                                .as_ref()
                                .filter(|w| w.is_worktree)
                                .and_then(|w| w.git_branch.as_deref())
                                .filter(|s| !s.trim().is_empty());
                            if let Some(wt_branch) = peer_wt_branch.or(ws_wt_branch) {
                                validate_git_base_ref(&expanded_src, wt_branch).await.ok()
                            } else {
                                None
                            }
                        }
                    };
                if source_ws.as_ref().is_some_and(|w| w.is_curated) {
                    // Inside a curated Mission Workspace, keep the forked peer in the SAME
                    // workspace while isolating its checkout onto an owned git worktree so
                    // sibling peers remain visible and can coordinate/merge via `handoff_worktree`.
                    let (wt_path, created_br) = create_worktree_with_mode_pooled(
                        &self.home_dir,
                        &expanded_src,
                        WorktreeCreateMode::BranchOff,
                        Some(&branch_name),
                        effective_base_ref.as_deref(),
                        None,
                        Some(&self.worktree_pool),
                    )
                    .await?;
                    let resolved_branch = created_br.or(Some(branch_name));
                    (
                        source.workspace_id.clone(),
                        wt_path.to_string_lossy().to_string(),
                        None,
                        true,
                        Some((expanded_src, resolved_branch)),
                    )
                } else {
                    let project_root = source_ws
                        .as_ref()
                        .and_then(|w| w.project_root.clone())
                        .or_else(|| Some(expanded_src.to_string_lossy().to_string()));
                    let new_ws = self
                        .create_workspace_v2(CreateWorkspaceSpec {
                            source_cwd: expanded_src.to_string_lossy().to_string(),
                            title: Some(derived_title.clone()),
                            worktree_branch: Some(branch_name),
                            base_ref: effective_base_ref,
                            isolation: WorkspaceIsolation::Worktree,
                            worktree_mode: WorktreeCreateMode::BranchOff,
                            pr_number: None,
                            parent_workspace_id: Some(source.workspace_id.clone()),
                            background: source.background,
                            project_root,
                            mission_goal: None,
                            allow_reuse_existing: false,
                            is_curated: false,
                        })
                        .await?;
                    (
                        new_ws.workspace_id.clone(),
                        new_ws.cwd.clone(),
                        Some(new_ws),
                        false,
                        None,
                    )
                }
            }
        };

        let now = Utc::now();
        let new_agent_id = format!("ag_{}", Uuid::new_v4().simple());
        let tgt_ws_peers = target_workspace_id.clone();
        let existing_peers = self
            .try_store(move |s| s.list_agents_filtered(Some(&tgt_ws_peers), false, false, None))
            .await
            .unwrap_or_default();
        let allocated_handle = allocate_unique_handle(
            None,
            source.provider,
            None,
            Some(&derived_title),
            &existing_peers,
        );

        let mut labels = HashMap::new();
        if let Some(ref sc) = inherited_fork_mesh_scope {
            sc.write_labels(&mut labels);
        }
        if explicit_title.is_some() {
            labels.insert("orbit.title_locked".into(), "1".into());
        }
        if let Some(packs) = source.labels.get(crate::tools::LABEL_MCP_PACKS) {
            labels.insert(crate::tools::LABEL_MCP_PACKS.into(), packs.clone());
        }
        if let Some(inherited_slot) = self
            .live_account_slot_id(&source.agent_id)
            .await
            .or_else(|| source.account_slot_id().map(ToOwned::to_owned))
        {
            labels.insert(orbit_protocol::LABEL_ACCOUNT_SLOT_ID.into(), inherited_slot);
            if source.is_account_slot_pinned() {
                labels.insert(orbit_protocol::LABEL_ACCOUNT_SLOT_PINNED.into(), "1".into());
            }
        }
        if let Some(ref ws) = created_workspace
            && ws.is_worktree
        {
            if let Some(ref br) = ws.git_branch {
                labels.insert("orbit.worktree_branch".into(), br.clone());
            }
            if let Some(ref src) = ws.source_cwd {
                labels.insert("orbit.worktree_source_cwd".into(), src.clone());
            }
        } else if let Some((ref src, ref br)) = peer_wt_meta {
            labels.insert(
                "orbit.worktree_source_cwd".into(),
                src.to_string_lossy().to_string(),
            );
            if let Some(branch) = br {
                labels.insert("orbit.worktree_branch".into(), branch.clone());
            }
        }

        if is_agent_spawned_subagent {
            labels.insert(
                orbit_protocol::LABEL_SESSION_TIER.into(),
                orbit_protocol::SESSION_TIER_SUBAGENT.into(),
            );
            labels.insert("orbit.workspace_helper".into(), "1".into());
        } else {
            if let Some(router_id) = local_routed_by {
                labels.insert(orbit_protocol::LABEL_ROUTED_BY_AGENT.into(), router_id);
            }
            labels.insert(
                orbit_protocol::LABEL_SESSION_TIER.into(),
                if source.background {
                    orbit_protocol::SESSION_TIER_AUTOMATION.into()
                } else {
                    orbit_protocol::SESSION_TIER_CONVERSATION.into()
                },
            );
        }

        let has_initial_prompt = initial_prompt_text.is_some();

        let initial_summary = AgentSummary {
            agent_id: new_agent_id.clone(),
            workspace_id: target_workspace_id.clone(),
            cwd: target_cwd.clone(),
            title: derived_title,
            provider: source.provider,
            model: source.model.clone(),
            effort: source.effort,
            fast_mode: source.fast_mode,
            mode: source.mode.clone(),
            status: if has_initial_prompt {
                AgentStatus::Initializing
            } else {
                AgentStatus::Idle
            },
            parent_agent_id: effective_parent_agent,
            parent_host_id: norm_parent_host,
            latest_seq: 0,
            timeline_epoch: 0,
            created_at: now,
            updated_at: now,
            archived_at: None,
            background: source.background,
            auto_archive: source.auto_archive,
            profile_id: source.profile_id.clone(),
            labels,
            attention: AttentionState::None,
            last_activity_at: Some(now),
            last_human_prompt_at: None,
            queued_prompts: Vec::new(),
            read_seq: 0,
            is_pinned: false,
            pinned_order: 0,
            handle: Some(allocated_handle.clone()),
            cluster_suggestion: None,
            task_summary: None,
            forked_from_agent_id: Some(source.agent_id.clone()),
            forked_at_seq: None,
            acp_agent_id: source.acp_agent_id.clone(),
            has_pending_async_work: false,
            waiting_on: None,
            foreground_started_at_ms: None,
            foreground_phase: None,
        };

        struct ForkInitialPromptEvent {
            turn_id: String,
            msg_id: String,
            prompt_seq: u64,
            event: TimelineEvent,
        }
        struct ForkDbSetup {
            final_summary: AgentSummary,
            handoff_context: Option<String>,
            fork_from_session_id: Option<String>,
            prompt_event: Option<ForkInitialPromptEvent>,
        }

        // Run all fallible DB writes inside a single `spawn_blocking` closure so any failure
        // cleanly rolls back both the inserted agent row AND any newly provisioned workspace/worktree!
        let setup_res: anyhow::Result<ForkDbSetup> = {
            let initial_summary_db = initial_summary.clone();
            let source_id_db = source.agent_id.clone();
            let new_agent_id_db = new_agent_id.clone();
            let up_to_seq_db = spec.up_to_seq;
            let initial_prompt_db = initial_prompt_text.clone();
            let initial_prompt_from_human_db = spec.initial_prompt_from_human;
            self.try_store(move |s| -> anyhow::Result<ForkDbSetup> {
                s.upsert_agent(&initial_summary_db, None)?;

                let source_extra_dirs = s.get_agent_extra_dirs(&source_id_db).unwrap_or_default();
                if !source_extra_dirs.is_empty() {
                    let _ = s.set_agent_extra_dirs(&new_agent_id_db, &source_extra_dirs);
                }

                let cloned =
                    s.clone_timeline_events_up_to(&source_id_db, &new_agent_id_db, up_to_seq_db)?;

                // Build handoff context STRICTLY from the newly cloned timeline (never the source's tail!).
                let handoff_context = Self::build_handoff_context_from_store(s, &new_agent_id_db);

                // Eliminate TOCTOU leak: native upstream session fork is ONLY eligible when the
                // atomic transaction cloned the true full tail AND the re-fetched source agent is
                // not currently foreground-busy.
                let source_now = s.get_agent(&source_id_db)?;
                let can_native_fork = cloned.cloned_full_tail
                    && source_now
                        .as_ref()
                        .is_some_and(|ag| !ag.status.is_foreground_busy());
                let fork_from_session_id = if can_native_fork {
                    s.get_persistence_ref(&source_id_db)?
                        .filter(|p| !p.trim().is_empty())
                } else {
                    None
                };

                let prompt_event = if let Some(ref prompt_text) = initial_prompt_db {
                    let turn_id = format!("turn_{}", Uuid::new_v4().simple());
                    let msg_id = format!("u_{}", Uuid::new_v4().simple());
                    let ev = s.append_timeline_event(
                        &new_agent_id_db,
                        1,
                        Some(&turn_id),
                        TimelinePayload::UserPrompt {
                            message_id: msg_id.clone(),
                            text: prompt_text.clone(),
                            badges: Vec::new(),
                        },
                    )?;
                    let prompt_seq = ev.seq;
                    if initial_prompt_from_human_db
                        && initial_summary_db.parent_agent_id.is_none()
                        && !initial_summary_db.background
                        && initial_summary_db.is_primary_conversation()
                    {
                        let _ = s.touch_agent_human_prompt_at(&new_agent_id_db, ev.timestamp);
                    }
                    let _ = s.mark_agent_read_seq(&new_agent_id_db, Some(prompt_seq));
                    Some(ForkInitialPromptEvent {
                        turn_id,
                        msg_id,
                        prompt_seq,
                        event: ev,
                    })
                } else {
                    None
                };

                let final_summary = s
                    .get_agent(&new_agent_id_db)?
                    .unwrap_or_else(|| initial_summary_db.clone());

                Ok(ForkDbSetup {
                    final_summary,
                    handoff_context,
                    fork_from_session_id,
                    prompt_event,
                })
            })
            .await
        };

        let ForkDbSetup {
            final_summary,
            handoff_context,
            fork_from_session_id,
            prompt_event,
        } = match setup_res {
            Ok(v) => v,
            Err(err) => {
                let del_id = new_agent_id.clone();
                let _ = self.try_store(move |s| s.delete_agent(&del_id)).await;
                if let Some(ref ws) = created_workspace {
                    let _ = self.archive_workspace(&ws.workspace_id).await;
                } else if let Some((ref src, ref br)) = peer_wt_meta {
                    teardown_and_remove_worktree(Some(src), Path::new(&target_cwd), br.as_deref())
                        .await;
                }
                return Err(err);
            }
        };

        // Emit PeerJoined when joining a curated multi-agent Mission Workspace
        if shared_curated_workspace && !final_summary.background {
            let joined_msg = if let Some((_, Some(ref br))) = peer_wt_meta {
                format!(
                    "@{} ({}) forked into isolated worktree (`{br}`) inside workspace",
                    allocated_handle,
                    final_summary.provider.display_name()
                )
            } else {
                format!(
                    "@{} ({}) forked into workspace",
                    allocated_handle,
                    final_summary.provider.display_name()
                )
            };
            let tgt_ws_ev = target_workspace_id.clone();
            let new_ag_ev = new_agent_id.clone();
            let handle_ev = allocated_handle.clone();
            if let Ok((ws_ev_opt, refreshed_ws_opt)) = self
                .with_store(move |s| {
                    let ev = s
                        .append_workspace_event(
                            &tgt_ws_ev,
                            Some(&new_ag_ev),
                            Some(&handle_ev),
                            WorkspaceEventKind::PeerJoined,
                            &joined_msg,
                            None,
                        )
                        .ok();
                    let refreshed = s.get_workspace(&tgt_ws_ev).ok().flatten();
                    (ev, refreshed)
                })
                .await
            {
                if let Some(ws_ev) = ws_ev_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::WorkspaceEventRecorded(ws_ev));
                }
                if let Some(refreshed_ws) = refreshed_ws_opt {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::WorkspaceUpdated(refreshed_ws));
                }
            }
        }

        // Defer AgentUpdated broadcast until all fallible creation/cloning/prompt steps succeed
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(final_summary.clone()));
        self.reconcile_workspace_watch(&final_summary.workspace_id)
            .await;

        if let (
            Some(prompt_text),
            Some(executable),
            Some(ForkInitialPromptEvent {
                turn_id,
                msg_id,
                prompt_seq,
                event: ev,
            }),
        ) = (initial_prompt_text, preflight_executable, prompt_event)
        {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
            self.keep_awake
                .notify_agent_status(&new_agent_id, &AgentStatus::Initializing);
            let launch_gen = self.bump_generation(&new_agent_id).await;
            let mgr = Arc::clone(self);
            let summary_bg = final_summary.clone();
            let ag_id_bg = new_agent_id.clone();
            tokio::spawn(async move {
                if mgr.current_generation(&ag_id_bg).await == launch_gen
                    && let Some(tree_oid) =
                        capture_git_tree_snapshot(Path::new(&summary_bg.cwd)).await
                    && mgr.current_generation(&ag_id_bg).await == launch_gen
                {
                    let aid_cp = ag_id_bg.clone();
                    let tid_cp = turn_id.clone();
                    let _ = mgr
                        .with_store(move |s| {
                            let _ = s.save_turn_checkpoint(
                                &aid_cp,
                                prompt_seq,
                                Some(&tid_cp),
                                &tree_oid,
                            );
                        })
                        .await;
                }
                if mgr.current_generation(&ag_id_bg).await != launch_gen {
                    return;
                }
                match mgr
                    .spawn_and_wire_driver(
                        &summary_bg,
                        executable,
                        None,
                        fork_from_session_id,
                        false,
                        handoff_context,
                        false,
                        launch_gen,
                    )
                    .await
                {
                    Ok(cmd_tx) => {
                        if mgr.current_generation(&ag_id_bg).await != launch_gen {
                            let _ = cmd_tx.send(DriverCommand::Shutdown).await;
                            return;
                        }
                        let sanitized = sanitize_human_prompt_for_wire(&prompt_text, &msg_id);
                        let enriched = mgr
                            .with_first_turn_memory(
                                &summary_bg.cwd,
                                &prompt_text,
                                sanitized.clone(),
                            )
                            .await;
                        let with_rules = mgr
                            .augment_prompt_with_path_rules(&ag_id_bg, &[], &sanitized, enriched)
                            .await;
                        let wire = mgr
                            .augment_prompt_with_workspace_context(&ag_id_bg, with_rules)
                            .await;
                        mgr.unfinalized_prompts
                            .write()
                            .await
                            .note_turn_started(&ag_id_bg, &turn_id);
                        let _ = cmd_tx
                            .send(DriverCommand::SendPrompt {
                                turn_id,
                                prompt: wire,
                                behavior: ActiveTurnBehavior::Steer,
                                origin: PromptOrigin::Human,
                                message_ids: Vec::new(),
                                message_id: None,
                                delivery_receipt: None,
                            })
                            .await;
                    }
                    Err(e) => {
                        mgr.record_initial_driver_startup_error(
                            &ag_id_bg,
                            launch_gen,
                            e.to_string(),
                        )
                        .await;
                    }
                }
            });
        } else if fork_from_session_id.is_some()
            && let Ok((executable, _)) = self
                .resolve_launch_executable(
                    final_summary.provider,
                    final_summary.acp_agent_id.as_deref(),
                )
                .await
        {
            // Eagerly snapshot the parent's upstream session for full-tail forks before the
            // parent thread diverges with new turns. `native_fork_only = true` ensures that if
            // upstream native fork fails or is unsupported, we NEVER persist a blank fallback
            // session ID — letting the user's first prompt spawn fresh with `handoff_context`.
            let launch_gen = self.bump_generation(&new_agent_id).await;
            let mgr = Arc::clone(self);
            let summary_bg = final_summary.clone();
            let ag_id_bg = new_agent_id.clone();
            tokio::spawn(async move {
                if mgr.current_generation(&ag_id_bg).await != launch_gen {
                    return;
                }
                if let Err(e) = mgr
                    .spawn_and_wire_driver(
                        &summary_bg,
                        executable,
                        None,
                        fork_from_session_id,
                        true,
                        handoff_context,
                        false,
                        launch_gen,
                    )
                    .await
                {
                    warn!(
                        agent_id = %ag_id_bg,
                        error = %e,
                        "eager native fork driver startup deferred; next user prompt will launch with handoff context"
                    );
                }
            });
        }

        Ok(ForkAgentOutcome {
            agent: final_summary,
            workspace: created_workspace,
        })
    }

    pub async fn interrupt_agent(&self, agent_id: &str) -> anyhow::Result<()> {
        self.interrupt_agent_with_options(agent_id, false).await
    }

    /// Interrupt the active turn on `agent_id`.
    /// When `preserve_queue` is `true`, accepted FIFO notifications and queued follow-ups stay
    /// intact and drain immediately after settlement (`Interrupt & continue`).
    pub async fn interrupt_agent_with_options(
        &self,
        agent_id: &str,
        preserve_queue: bool,
    ) -> anyhow::Result<()> {
        let aid_status = agent_id.to_string();
        let persisted_before = self
            .try_store(move |s| s.get_agent(&aid_status))
            .await
            .ok()
            .flatten();
        let has_live_gates = self.has_pending_human_gates(agent_id).await;
        let has_evaluating_perm = self
            .evaluating_permissions
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .iter()
            .any(|(aid, _)| aid == agent_id);
        let ghost_awaiting_gate = !has_live_gates
            && !has_evaluating_perm
            && persisted_before
                .as_ref()
                .is_some_and(|ag| matches!(ag.status, AgentStatus::AwaitingPermission { .. }));

        if preserve_queue {
            self.slots.with_existing_state_mut(agent_id, |st| {
                st.suppress_auto_drain = false;
            });
        } else {
            self.cancel_deferred_finish(agent_id);
            let has_active_or_gate = has_live_gates
                || persisted_before.as_ref().is_some_and(|ag| {
                    matches!(
                        ag.status,
                        AgentStatus::Initializing
                            | AgentStatus::Running { .. }
                            | AgentStatus::AwaitingPermission { .. }
                            | AgentStatus::AutonomousWakeup { .. }
                    )
                });
            if has_active_or_gate {
                self.slots.with_state_mut(agent_id, |st| {
                    st.suppress_auto_drain = true;
                });
            }
            // R15-01: Hard `Interrupt` discards driver-internal queues (`pending_human_steers`,
            // `pending_prompts`, `pending_interrupt_replacement`); clear persisted deferred rows
            // so a subsequent cold reattach never resurrects cancelled prompts.
            let aid_clear = agent_id.to_string();
            let _ = self
                .try_store(move |s| s.clear_driver_deferred_prompts(&aid_clear))
                .await;
        }
        let had_pending_initial = self
            .slots
            .with_existing_state_mut(agent_id, |st| {
                let pending = std::mem::replace(&mut st.pending_initial_prompt, false);
                let awaiting = std::mem::replace(&mut st.awaiting_initial_turn_start, false);
                pending || awaiting
            })
            .unwrap_or(false);
        if let Some(tx) = self.live_agent_tx(agent_id).await {
            if ghost_awaiting_gate {
                // Persisted status is `AwaitingPermission` with zero live pending/evaluating gates
                // in daemon memory — the driver cannot satisfy a missing gate on `Interrupt`. Tear
                // down the wedged runtime cleanly and settle to `Idle` so the user can continue.
                let _ = self
                    .stop_and_wait_driver_with_cleanup(
                        agent_id,
                        PendingGateCleanup::ResolveInTimeline,
                    )
                    .await;
                self.settle_initializing_agent_idle(agent_id).await;
            } else {
                let cmd = if preserve_queue {
                    DriverCommand::InterruptAndDrainQueue
                } else {
                    DriverCommand::Interrupt
                };
                let _ = tx.send(cmd).await;
                if had_pending_initial {
                    self.settle_initializing_agent_idle(agent_id).await;
                }
            }
        } else {
            let aid = agent_id.to_string();
            if let Ok(Some(persisted)) = self.try_store(move |s| s.get_agent(&aid)).await
                && matches!(
                    persisted.status,
                    AgentStatus::Initializing
                        | AgentStatus::Running { .. }
                        | AgentStatus::AwaitingPermission { .. }
                        | AgentStatus::AutonomousWakeup { .. }
                )
            {
                // Fence off any in-flight `create_and_start_agent` startup task and any concurrent
                // protective queue flush atomically under `live_agents.write()` before `Shutdown` (R4-03).
                let (_next_gen, removed) = {
                    let mut live_guard = self.live_agents.write().await;
                    let next_gen = self.bump_generation(agent_id).await;
                    let removed = live_guard.remove(agent_id);
                    (next_gen, removed)
                };
                // Intentionally keep `unfinalized_prompts` across driver retirement (R6-02).
                if let Some(entry) = removed {
                    let _ = entry.cmd_tx.send(DriverCommand::Shutdown).await;
                    entry.ingest_abort.abort();
                }
                self.settle_initializing_agent_idle(agent_id).await;
            }
        }
        self.cancel_pending_permissions_and_questions(agent_id)
            .await;
        Ok(())
    }

    pub(super) async fn settle_initializing_agent_idle(&self, agent_id: &str) {
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.suppress_auto_drain = false;
        });
        self.cancel_deferred_finish(agent_id);
        self.keep_awake.mark_agent_idle(agent_id);
        let aid_settle = agent_id.to_string();
        if let Ok(Some((ev, updated_opt))) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let Some(persisted) = s.get_agent(&aid_settle)? else {
                    return Ok(None);
                };
                if !matches!(
                    persisted.status,
                    AgentStatus::Initializing
                        | AgentStatus::Running { .. }
                        | AgentStatus::AwaitingPermission { .. }
                        | AgentStatus::AutonomousWakeup { .. }
                ) {
                    return Ok(None);
                }
                let epoch = u32::try_from(persisted.timeline_epoch.max(1)).unwrap_or(u32::MAX);
                let ev = s.append_timeline_event(
                    &aid_settle,
                    epoch,
                    None,
                    TimelinePayload::StatusChanged {
                        status: AgentStatus::Idle,
                    },
                )?;
                let _ = Self::clear_permission_attention_in_store(s, &aid_settle);
                let updated = s.get_agent(&aid_settle)?;
                Ok(Some((ev, updated)))
            })
            .await
        {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
            if let Some(mut updated) = updated_opt {
                let parent_id = updated.parent_agent_id.clone();
                let (pending, waiting_on) = self.cached_async_work_snapshot(&updated);
                updated.has_pending_async_work = pending;
                updated.waiting_on = waiting_on;
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
                if let Some(ref pid) = parent_id {
                    self.notify_ancestors_async_dependency_settled(pid).await;
                }
            }
        }
    }

    #[cfg(all(test, unix))]
    pub(super) async fn control_ack_timeout(&self) -> std::time::Duration {
        self.control_ack_timeout_for_provider(None).await
    }

    pub(super) async fn control_ack_timeout_for_provider(
        &self,
        provider: Option<ProviderKind>,
    ) -> std::time::Duration {
        #[cfg(test)]
        if let Some(custom) = *self.control_ack_timeout.read().await {
            return custom;
        }
        // Generic ACP agents (e.g. Hermes `session/set_model`) can perform synchronous cold
        // provider/model validation taking ~10s, so give ACP control commands a 25s budget.
        if matches!(provider, Some(ProviderKind::Acp)) {
            std::time::Duration::from_secs(25)
        } else {
            std::time::Duration::from_secs(10)
        }
    }

    pub(super) async fn reconcile_partial_control_delivery(
        &self,
        agent_id: &str,
        existing_mode: Option<&SessionMode>,
        applied: &orbit_providers::driver::ControlAppliedFields,
        persisted: &orbit_providers::driver::ControlPersistedFields,
    ) {
        if applied.is_empty() && !persisted.any() {
            return;
        }
        let write_model = if persisted.model {
            None
        } else {
            applied.model.clone()
        };
        let write_effort = if persisted.effort {
            None
        } else {
            applied.effort.map(Some)
        };
        let write_mode = if persisted.mode {
            None
        } else {
            applied.mode.clone()
        };
        let write_fast = if persisted.fast_mode {
            None
        } else {
            applied.fast_mode
        };
        if write_model.is_some()
            || write_effort.is_some()
            || write_mode.is_some()
            || write_fast.is_some()
        {
            let aid = agent_id.to_string();
            let _ = self
                .try_store(move |s| {
                    s.update_agent_fields(
                        &aid,
                        None,
                        write_model.as_deref().map(Some),
                        write_effort,
                        write_mode.as_ref(),
                        None,
                        None,
                        None,
                        write_fast,
                    )
                })
                .await;
        }
        let aid_get = agent_id.to_string();
        if let Ok(Some(updated)) = self.try_store(move |s| s.get_agent(&aid_get)).await {
            if applied.mode.is_some() || persisted.mode {
                if matches!(updated.mode, SessionMode::Plan) {
                    if let Some(prev) = existing_mode
                        && !matches!(prev, SessionMode::Plan)
                    {
                        self.slots.with_state_mut(agent_id, |st| {
                            st.pre_plan_mode = Some(prev.clone());
                        });
                    }
                } else {
                    self.slots.with_existing_state_mut(agent_id, |st| {
                        st.pre_plan_mode = None;
                    });
                }
            }
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
    }

    /// Queries the durable per-operation settlement state of a runtime control command by its
    /// `op_id` (`ctrl_...`), enabling callers that timed out while in flight to inspect final
    /// confirmation/rejection even across daemon restarts (`R37-02` / `R38-03` / `R38-05`).
    pub async fn get_control_operation_status(
        &self,
        op_id: &str,
    ) -> anyhow::Result<Option<ControlOperationStatus>> {
        self.flush_control_settlement_handoff(None).await;
        let oid = op_id.to_string();
        let items = self
            .try_store(move |s| s.get_shim_control_operation_by_op_id(&oid))
            .await?;
        if items.is_empty() {
            return Ok(None);
        }
        let status = orbit_store::compute_control_op_aggregate_status(&items).to_string();
        let error_message = items
            .iter()
            .find(|i| !i.error_message.trim().is_empty())
            .map(|i| i.error_message.clone());
        Ok(Some(ControlOperationStatus {
            op_id: op_id.to_string(),
            status,
            error_message,
            items,
        }))
    }

    /// Sends a live runtime control command (`SetMode` / `SetConfig` / `UpdateSettings`) to a real
    /// running driver and waits STRICTLY for an explicit `ControlCommandOutcome::Applied` receipt
    /// before allowing the caller to commit SQLite (`R36-01` / `R36-02` / `R37-01` / `N37-01` /
    /// `R38-02`). Returns which fields were ALREADY monotonically persisted by the SQLite control
    /// settlement TX so setters NEVER overwrite newer values with stale late confirmations.
    ///
    /// Computes ONE unified deadline BEFORE `tx.send(cmd)` covering BOTH channel backpressure wait
    /// AND execution/peer-confirmation wait (`N37-01`).
    pub(super) async fn dispatch_live_control_command(
        &self,
        agent_id: &str,
        tx: &mpsc::Sender<DriverCommand>,
        existing_provider: Option<ProviderKind>,
        existing_mode: Option<&SessionMode>,
        build_cmd: impl FnOnce(orbit_providers::driver::ControlCommandReceipt) -> DriverCommand,
    ) -> anyhow::Result<orbit_providers::driver::ControlPersistedFields> {
        let (receipt, mut handle) = orbit_providers::driver::ControlCommandReceipt::new();
        let op_id = handle.op_id().to_string();
        let timeout_dur = self
            .control_ack_timeout_for_provider(existing_provider)
            .await;
        let deadline = tokio::time::Instant::now() + timeout_dur;
        let cmd = build_cmd(receipt);
        match tokio::time::timeout_at(deadline, tx.send(cmd)).await {
            Ok(Ok(())) => {}
            Ok(Err(_closed)) => {
                anyhow::bail!(
                    "control command {op_id} failed: live driver channel closed before delivery"
                );
            }
            Err(_elapsed) => {
                let _ = handle.cancel_if_pending();
                anyhow::bail!(
                    "control command {op_id} timed out after {}ms waiting for live driver channel capacity (cancelled before dispatch)",
                    timeout_dur.as_millis()
                );
            }
        }
        match tokio::time::timeout_at(deadline, &mut handle.rx).await {
            Ok(Ok(orbit_providers::driver::ControlCommandOutcome::Applied { persisted })) => {
                Ok(persisted)
            }
            Ok(Ok(orbit_providers::driver::ControlCommandOutcome::Rejected { error })) => {
                anyhow::bail!("{error}")
            }
            Ok(Ok(orbit_providers::driver::ControlCommandOutcome::PartialDelivery {
                error,
                applied,
                persisted,
                transport_failure,
            })) => {
                self.reconcile_partial_control_delivery(
                    agent_id,
                    existing_mode,
                    &applied,
                    &persisted,
                )
                .await;
                if transport_failure {
                    anyhow::bail!(
                        "control command {op_id} partially applied before transport failure: {error}"
                    )
                } else {
                    anyhow::bail!("control command {op_id} partially applied: {error}")
                }
            }
            Ok(Err(_closed)) => {
                anyhow::bail!(
                    "control command {op_id} failed: driver exited before acknowledging control command"
                )
            }
            Err(_elapsed) => {
                if handle.cancel_if_pending() {
                    anyhow::bail!(
                        "control command {op_id} timed out after {}ms and was cancelled before dispatch",
                        timeout_dur.as_millis()
                    )
                }
                match handle.rx.try_recv() {
                    Ok(orbit_providers::driver::ControlCommandOutcome::Applied { persisted }) => {
                        Ok(persisted)
                    }
                    Ok(orbit_providers::driver::ControlCommandOutcome::Rejected { error }) => {
                        anyhow::bail!("{error}")
                    }
                    Ok(orbit_providers::driver::ControlCommandOutcome::PartialDelivery {
                        error,
                        applied,
                        persisted,
                        transport_failure,
                    }) => {
                        self.reconcile_partial_control_delivery(
                            agent_id,
                            existing_mode,
                            &applied,
                            &persisted,
                        )
                        .await;
                        if transport_failure {
                            anyhow::bail!(
                                "control command {op_id} partially applied before transport failure: {error}"
                            )
                        } else {
                            anyhow::bail!("control command {op_id} partially applied: {error}")
                        }
                    }
                    Err(tokio::sync::oneshot::error::TryRecvError::Closed) => {
                        anyhow::bail!(
                            "control command {op_id} failed: driver exited during dispatch before acknowledging"
                        )
                    }
                    Err(tokio::sync::oneshot::error::TryRecvError::Empty) => {
                        anyhow::bail!(
                            "control command {op_id} timed out after {}ms while in flight; reconcile using op_id={op_id}",
                            timeout_dur.as_millis()
                        )
                    }
                }
            }
        }
    }

    pub async fn set_session_mode(
        self: &Arc<Self>,
        agent_id: &str,
        mode: SessionMode,
    ) -> anyhow::Result<()> {
        let aid_prev = agent_id.to_string();
        let existing_prev = self.try_store(move |s| s.get_agent(&aid_prev)).await?;
        let existing_provider = existing_prev.as_ref().map(|a| a.provider);
        let existing_mode = existing_prev.map(|a| a.mode);
        let mut persisted = orbit_providers::driver::ControlPersistedFields::default();
        if let Some((tx, true)) = self.live_agent_tx_with_real_flag(agent_id).await {
            let mode_wire = mode.clone();
            persisted = self
                .dispatch_live_control_command(
                    agent_id,
                    &tx,
                    existing_provider,
                    existing_mode.as_ref(),
                    |receipt| DriverCommand::SetMode {
                        mode: mode_wire,
                        ack: Some(receipt),
                    },
                )
                .await?;
        }
        let prev_mode = if !persisted.mode {
            let aid = agent_id.to_string();
            let mode_db = mode.clone();
            self.try_store(move |s| -> anyhow::Result<Option<SessionMode>> {
                let prev = s.get_agent(&aid)?.map(|a| a.mode);
                s.update_agent_mode(&aid, &mode_db)?;
                Ok(prev)
            })
            .await?
        } else {
            existing_mode
        };
        if let Some((tx, false)) = self.live_agent_tx_with_real_flag(agent_id).await {
            let _ = tx
                .send(DriverCommand::SetMode {
                    mode: mode.clone(),
                    ack: None,
                })
                .await;
        }
        let aid_get = agent_id.to_string();
        let mut updated_opt = self
            .try_store(move |s| s.get_agent(&aid_get))
            .await
            .ok()
            .flatten();
        let effective_mode = updated_opt
            .as_ref()
            .map(|a| a.mode.clone())
            .unwrap_or_else(|| mode.clone());
        if matches!(effective_mode, SessionMode::Plan) {
            if let Some(prev) = prev_mode
                && !matches!(prev, SessionMode::Plan)
            {
                let prev_db = prev.clone();
                let aid_lbl = agent_id.to_string();
                if let Ok(Some(with_lbl)) = self
                    .try_store(move |s| s.set_agent_pre_plan_state(&aid_lbl, Some(&prev_db), None))
                    .await
                {
                    updated_opt = Some(with_lbl);
                }
                self.slots.with_state_mut(agent_id, |st| {
                    st.pre_plan_mode = Some(prev);
                });
            }
        } else {
            let aid_lbl = agent_id.to_string();
            if let Ok(Some(cleared)) = self
                .try_store(move |s| s.set_agent_pre_plan_state(&aid_lbl, None, Some(false)))
                .await
            {
                updated_opt = Some(cleared);
            }
            self.slots.with_existing_state_mut(agent_id, |st| {
                st.pre_plan_mode = None;
            });
        }
        let entered_full_access = matches!(effective_mode, SessionMode::FullAccess);
        if let Some(updated) = updated_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        if entered_full_access {
            Box::pin(self.reconcile_pending_permissions_on_full_access(agent_id)).await;
        }
        Ok(())
    }

    /// Enter turn-scoped `SessionMode::Plan` triggered by a `/plan` or `/grill-me` badge,
    /// persisting `orbit.pre_plan_mode` and `orbit.plan_from_slash = "1"` so `ApproveAndBuild`,
    /// `InterruptTurn`, or `rewind_agent` restores the prior mode across daemon restarts.
    ///
    /// Type-erased (`dyn Future + Send`) to break async auto-trait `Send` recursion through
    /// `send_prompt_with_options_with_human_flag` <-> `set_session_mode`.
    pub fn enter_slash_plan_mode<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<()>> + Send + 'a>> {
        Box::pin(async move {
            let aid = agent_id.to_string();
            let existing = self.try_store(move |s| s.get_agent(&aid)).await?;
            let Some(ag) = existing else {
                return Ok(());
            };
            if !matches!(ag.mode, SessionMode::Plan) {
                self.set_session_mode(agent_id, SessionMode::Plan).await?;
                let aid_mark = agent_id.to_string();
                let prev = ag.mode;
                if let Ok(Some(updated)) = self
                    .try_store(move |s| {
                        s.set_agent_pre_plan_state(&aid_mark, Some(&prev), Some(true))
                    })
                    .await
                {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
            Ok(())
        })
    }

    /// Restore `orbit.pre_plan_mode` when a turn-scoped `/plan` (`orbit.plan_from_slash == "1"`)
    /// turn is cancelled without a pending `PlanApproval` gate.
    pub fn restore_slash_plan_mode_if_active<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let aid = agent_id.to_string();
            let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid)).await else {
                return;
            };
            if !matches!(ag.mode, SessionMode::Plan)
                || ag
                    .labels
                    .get(orbit_protocol::LABEL_PLAN_FROM_SLASH)
                    .map(String::as_str)
                    != Some("1")
            {
                return;
            }
            let target = self
                .slots
                .with_existing_state_mut(agent_id, |st| st.pre_plan_mode.take())
                .flatten()
                .or_else(|| {
                    ag.labels
                        .get(orbit_protocol::LABEL_PRE_PLAN_MODE)
                        .and_then(|raw| serde_json::from_str::<SessionMode>(raw).ok())
                })
                .filter(|m| !matches!(m, SessionMode::Plan))
                .unwrap_or(SessionMode::Default);
            let _ = self.set_session_mode(agent_id, target).await;
        })
    }

    /// Activate a `/goal` objective after a queued `/goal` prompt is drained or flushed into an
    /// active turn (no-op if an active goal already exists on `agent_id`).
    pub(crate) fn activate_slash_goal_if_needed<'a>(
        &'a self,
        agent_id: &'a str,
        objective: String,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let Some(goals) = self.goals().await else {
                return;
            };
            let aid = agent_id.to_string();
            let has_active = self
                .try_store(move |s| s.get_active_goal_for_agent(&aid))
                .await
                .ok()
                .flatten()
                .is_some();
            if !has_active {
                let _ = goals
                    .start_goal(crate::goals::StartGoalSpec {
                        agent_id: agent_id.to_string(),
                        objective,
                        criteria: Vec::new(),
                        verify_command: None,
                        max_iterations: None,
                        max_duration_secs: None,
                        dispatch_initial_prompt: false,
                        replace_existing: false,
                        from_human: true,
                    })
                    .await;
            }
        })
    }

    pub(super) async fn model_supports_fast_mode(
        &self,
        provider: ProviderKind,
        model: Option<&str>,
    ) -> bool {
        let cached = self.provider_catalogs.read().await;
        provider_model_supports_fast_mode(provider, model, cached.as_deref())
    }

    pub(super) async fn clamp_effort_for_model(
        &self,
        provider: ProviderKind,
        model: Option<&str>,
        current_effort: Option<ReasoningEffort>,
    ) -> Option<Option<ReasoningEffort>> {
        let cached = self.provider_catalogs.read().await;
        clamp_provider_model_effort(provider, model, current_effort, cached.as_deref()).await
    }

    pub async fn set_agent_config(
        &self,
        agent_id: &str,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
    ) -> anyhow::Result<()> {
        self.set_agent_config_with_fast_mode(agent_id, model, effort, None)
            .await
    }

    pub async fn set_agent_config_with_fast_mode(
        &self,
        agent_id: &str,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        requested_fast_mode: Option<bool>,
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        let existing_opt = self.try_store(move |s| s.get_agent(&aid)).await?;
        let existing_provider = existing_opt.as_ref().map(|a| a.provider);
        let existing_acp_id = existing_opt.as_ref().and_then(|a| a.acp_agent_id.clone());
        let existing_is_idle = existing_opt
            .as_ref()
            .is_some_and(|a| matches!(a.status, AgentStatus::Idle));
        let existing_mode = existing_opt.as_ref().map(|a| a.mode.clone());
        let effective_fast = if let Some(existing) = existing_opt {
            let supports_fast = self
                .model_supports_fast_mode(existing.provider, model.as_deref())
                .await;
            match requested_fast_mode {
                Some(true) if !supports_fast => {
                    if existing.fast_mode {
                        Some(false)
                    } else {
                        None
                    }
                }
                Some(val) => Some(val),
                None => {
                    if existing.fast_mode && !supports_fast {
                        Some(false)
                    } else {
                        None
                    }
                }
            }
        } else {
            requested_fast_mode
        };
        let mut persisted = orbit_providers::driver::ControlPersistedFields::default();
        if let Some((tx, true)) = self.live_agent_tx_with_real_flag(agent_id).await {
            let model_wire = model.clone();
            match self
                .dispatch_live_control_command(
                    agent_id,
                    &tx,
                    existing_provider,
                    existing_mode.as_ref(),
                    |receipt| DriverCommand::SetConfig {
                        model: model_wire,
                        effort,
                        fast_mode: effective_fast,
                        ack: Some(receipt),
                    },
                )
                .await
            {
                Ok(p) => {
                    persisted = p;
                }
                Err(err) => {
                    let is_idle_hermes = existing_provider == Some(ProviderKind::Acp)
                        && existing_acp_id.as_deref() == Some("hermes")
                        && existing_is_idle;
                    let err_msg = err.to_string();
                    if is_idle_hermes
                        && is_recoverable_stale_hermes_config_error(&err_msg)
                        && self.close_idle_runtime(agent_id).await
                    {
                        tracing::warn!(
                            agent_id = %agent_id,
                            error = %err_msg,
                            "Recycled stale idle Hermes ACP runtime after model-switch internal error; new model will apply on next turn"
                        );
                    } else {
                        return Err(err);
                    }
                }
            }
        }
        let write_model = if persisted.model {
            None
        } else {
            Some(model.clone())
        };
        let write_effort = if persisted.effort { None } else { Some(effort) };
        let write_fast = if persisted.fast_mode {
            None
        } else {
            effective_fast
        };
        if write_model.is_some() || write_effort.is_some() || write_fast.is_some() {
            let aid_upd = agent_id.to_string();
            self.try_store(move |s| {
                s.update_agent_fields(
                    &aid_upd,
                    None,
                    write_model.as_ref().map(|m| m.as_deref()),
                    write_effort,
                    None,
                    None,
                    None,
                    None,
                    write_fast,
                )
            })
            .await?;
        }
        if let Some((tx, false)) = self.live_agent_tx_with_real_flag(agent_id).await {
            let _ = tx
                .send(DriverCommand::SetConfig {
                    model,
                    effort,
                    fast_mode: effective_fast,
                    ack: None,
                })
                .await;
        }
        let aid_get = agent_id.to_string();
        if let Ok(Some(updated)) = self.try_store(move |s| s.get_agent(&aid_get)).await {
            if updated.is_personal_router()
                && let Some(router) = self.personal_router().await
            {
                router
                    .sync_router_model_from_agent(
                        &updated.agent_id,
                        updated.model.clone(),
                        updated.effort,
                    )
                    .await;
            }
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    pub async fn set_agent_model(
        &self,
        agent_id: &str,
        model: Option<String>,
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        let existing_opt = self.try_store(move |s| s.get_agent(&aid)).await?;
        let existing_provider = existing_opt.as_ref().map(|a| a.provider);
        let existing_mode = existing_opt.as_ref().map(|a| a.mode.clone());
        let (clear_fast, clamped_effort) = if let Some(existing) = existing_opt {
            let supports_fast = self
                .model_supports_fast_mode(existing.provider, model.as_deref())
                .await;
            let clear_fast = if existing.fast_mode && !supports_fast {
                Some(false)
            } else {
                None
            };
            let clamped_effort = self
                .clamp_effort_for_model(existing.provider, model.as_deref(), existing.effort)
                .await;
            (clear_fast, clamped_effort)
        } else {
            (None, None)
        };
        let mut persisted = orbit_providers::driver::ControlPersistedFields::default();
        if let Some((tx, true)) = self.live_agent_tx_with_real_flag(agent_id).await {
            let model_wire = model.clone();
            let effort_wire = clamped_effort.flatten();
            persisted = self
                .dispatch_live_control_command(
                    agent_id,
                    &tx,
                    existing_provider,
                    existing_mode.as_ref(),
                    |receipt| DriverCommand::SetConfig {
                        model: model_wire,
                        effort: effort_wire,
                        fast_mode: clear_fast,
                        ack: Some(receipt),
                    },
                )
                .await?;
        }
        let write_model = if persisted.model {
            None
        } else {
            Some(model.clone())
        };
        let write_effort = if persisted.effort {
            None
        } else {
            clamped_effort
        };
        let write_fast = if persisted.fast_mode {
            None
        } else {
            clear_fast
        };
        if write_model.is_some() || write_effort.is_some() || write_fast.is_some() {
            let aid_upd = agent_id.to_string();
            self.try_store(move |s| {
                s.update_agent_fields(
                    &aid_upd,
                    None,
                    write_model.as_ref().map(|m| m.as_deref()),
                    write_effort,
                    None,
                    None,
                    None,
                    None,
                    write_fast,
                )
            })
            .await?;
        }
        if let Some((tx, false)) = self.live_agent_tx_with_real_flag(agent_id).await {
            let _ = tx
                .send(DriverCommand::SetConfig {
                    model,
                    effort: clamped_effort.flatten(),
                    fast_mode: clear_fast,
                    ack: None,
                })
                .await;
        }
        let aid_get = agent_id.to_string();
        if let Ok(Some(updated)) = self.try_store(move |s| s.get_agent(&aid_get)).await {
            if updated.is_personal_router()
                && let Some(router) = self.personal_router().await
            {
                router
                    .sync_router_model_from_agent(
                        &updated.agent_id,
                        updated.model.clone(),
                        updated.effort,
                    )
                    .await;
            }
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn update_agent(
        self: &Arc<Self>,
        agent_id: &str,
        title: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        mode: Option<SessionMode>,
        labels: Option<HashMap<String, String>>,
        handle: Option<String>,
        task_summary: Option<String>,
    ) -> anyhow::Result<AgentSummary> {
        let aid = agent_id.to_string();
        let existing = self
            .try_store(move |s| -> anyhow::Result<AgentSummary> {
                s.get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))
            })
            .await?;
        let effective_model = model.as_deref().or(existing.model.as_deref());
        let supports_fast = self
            .model_supports_fast_mode(existing.provider, effective_model)
            .await;
        let effective_fast_mode = match fast_mode {
            Some(true) => {
                if !supports_fast {
                    anyhow::bail!(
                        "Fast mode is not supported by {} model `{}`",
                        existing.provider.display_name(),
                        effective_model.unwrap_or("default")
                    );
                }
                Some(true)
            }
            Some(false) => Some(false),
            None => {
                if model.is_some() && existing.fast_mode && !supports_fast {
                    Some(false)
                } else {
                    None
                }
            }
        };

        let clamped_effort = if effort.is_none() && model.is_some() {
            self.clamp_effort_for_model(existing.provider, effective_model, existing.effort)
                .await
        } else {
            None
        };
        let effective_effort_db = effort.map(Some).or(clamped_effort);
        let driver_effort = effort.or_else(|| clamped_effort.flatten());

        let clean_handle = handle.map(|h| sanitize_handle(&h));
        let mut effective_labels = labels;
        if let Some(ref mut map) = effective_labels {
            // Mesh, role/router identity, routing ownership, MCP capability pack, and internal
            // create-time mode labels are strictly server-owned and immutable after creation.
            strip_server_owned_agent_labels(map);
        }
        // Explicit user/API title edits automatically lock the title against future AI auto-naming
        // unless the caller explicitly sets `orbit.title_locked` (e.g. `""` to unlock).
        if title.as_deref().is_some_and(|t| !t.trim().is_empty()) {
            let map = effective_labels.get_or_insert_with(HashMap::new);
            map.entry("orbit.title_locked".into())
                .or_insert_with(|| "1".into());
        }
        let aid_upd = agent_id.to_string();
        let model_db = model.clone();
        let mode_db = mode.clone();
        let live_driver_opt = self.live_agent_tx_with_real_flag(agent_id).await;
        let mut persisted = orbit_providers::driver::ControlPersistedFields::default();
        if let Some((ref tx, true)) = live_driver_opt {
            let has_config_change = model.is_some()
                || effort.is_some()
                || clamped_effort.is_some()
                || effective_fast_mode.is_some();
            if mode.is_some() && has_config_change {
                let mode_wire = mode.clone();
                let model_wire = model.clone();
                persisted = self
                    .dispatch_live_control_command(
                        agent_id,
                        tx,
                        Some(existing.provider),
                        Some(&existing.mode),
                        |receipt| DriverCommand::UpdateSettings {
                            mode: mode_wire,
                            model: model_wire,
                            effort: driver_effort,
                            fast_mode: effective_fast_mode,
                            ack: Some(receipt),
                        },
                    )
                    .await?;
            } else if let Some(ref md) = mode {
                let mode_wire = md.clone();
                persisted = self
                    .dispatch_live_control_command(
                        agent_id,
                        tx,
                        Some(existing.provider),
                        Some(&existing.mode),
                        |receipt| DriverCommand::SetMode {
                            mode: mode_wire,
                            ack: Some(receipt),
                        },
                    )
                    .await?;
            } else if has_config_change {
                let model_wire = model.clone();
                persisted = self
                    .dispatch_live_control_command(
                        agent_id,
                        tx,
                        Some(existing.provider),
                        Some(&existing.mode),
                        |receipt| DriverCommand::SetConfig {
                            model: model_wire,
                            effort: driver_effort,
                            fast_mode: effective_fast_mode,
                            ack: Some(receipt),
                        },
                    )
                    .await?;
            }
        }
        let write_model = if persisted.model { None } else { model_db };
        let write_effort = if persisted.effort {
            None
        } else {
            effective_effort_db
        };
        let write_mode = if persisted.mode { None } else { mode_db };
        let write_fast = if persisted.fast_mode {
            None
        } else {
            effective_fast_mode
        };
        if title.is_some()
            || write_model.is_some()
            || write_effort.is_some()
            || write_mode.is_some()
            || effective_labels.is_some()
            || clean_handle.is_some()
            || task_summary.is_some()
            || write_fast.is_some()
        {
            self.try_store(move |s| {
                s.update_agent_fields(
                    &aid_upd,
                    title.as_deref(),
                    write_model.as_deref().map(Some),
                    write_effort,
                    write_mode.as_ref(),
                    effective_labels.as_ref(),
                    clean_handle.as_deref(),
                    task_summary.as_deref(),
                    write_fast,
                )
            })
            .await?;
        }
        let has_model_or_effort_change =
            model.is_some() || effort.is_some() || clamped_effort.is_some();
        if let Some((tx, false)) = live_driver_opt {
            if let Some(ref md) = mode {
                let _ = tx
                    .send(DriverCommand::SetMode {
                        mode: md.clone(),
                        ack: None,
                    })
                    .await;
            }
            if has_model_or_effort_change || effective_fast_mode.is_some() {
                let _ = tx
                    .send(DriverCommand::SetConfig {
                        model,
                        effort: driver_effort,
                        fast_mode: effective_fast_mode,
                        ack: None,
                    })
                    .await;
            }
        }
        let aid_get = agent_id.to_string();
        let updated = self
            .try_store(move |s| -> anyhow::Result<AgentSummary> {
                s.get_agent(&aid_get)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid_get}` not found"))
            })
            .await?;
        if mode.is_some() {
            if matches!(updated.mode, SessionMode::Plan) {
                if !matches!(existing.mode, SessionMode::Plan) {
                    self.slots.with_state_mut(agent_id, |st| {
                        st.pre_plan_mode = Some(existing.mode.clone());
                    });
                }
            } else {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.pre_plan_mode = None;
                });
            }
        }
        let entered_full_access = mode.is_some() && matches!(updated.mode, SessionMode::FullAccess);
        if updated.is_personal_router()
            && has_model_or_effort_change
            && let Some(router) = self.personal_router().await
        {
            router
                .sync_router_model_from_agent(
                    &updated.agent_id,
                    updated.model.clone(),
                    updated.effort,
                )
                .await;
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(updated.clone()));
        if entered_full_access {
            Box::pin(self.reconcile_pending_permissions_on_full_access(agent_id)).await;
        }
        Ok(updated)
    }

    pub async fn switch_agent_provider(
        &self,
        agent_id: &str,
        provider: ProviderKind,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        acp_agent_id: Option<String>,
    ) -> anyhow::Result<()> {
        let (_, acp_spec) = self
            .resolve_launch_executable(provider, acp_agent_id.as_deref())
            .await?;

        let aid_prev = agent_id.to_string();
        let prev_fast_mode = self
            .try_store(move |s| s.get_agent(&aid_prev))
            .await?
            .map(|a| a.fast_mode)
            .unwrap_or(false);
        let supports_fast = self
            .model_supports_fast_mode(provider, model.as_deref())
            .await;
        let next_fast_mode = prev_fast_mode && supports_fast;
        if prev_fast_mode
            && !next_fast_mode
            && let Some(tx) = self.live_agent_tx(agent_id).await
        {
            let _ = tx
                .send(DriverCommand::SetConfig {
                    model: None,
                    effort: None,
                    fast_mode: Some(false),
                    ack: None,
                })
                .await;
        }

        let _ = self.stop_and_wait_driver(agent_id).await;
        let switched_label = acp_spec
            .as_ref()
            .map(|s| s.name.clone())
            .unwrap_or_else(|| provider.display_name().to_string());
        let aid_sw = agent_id.to_string();
        let (ev_opt, updated_opt) = self
            .try_store(move |s| -> anyhow::Result<_> {
                s.switch_agent_provider(
                    &aid_sw,
                    provider,
                    model.as_deref(),
                    effort,
                    next_fast_mode,
                    acp_agent_id.as_deref(),
                )?;
                let ev = s
                    .append_timeline_event(
                        &aid_sw,
                        1,
                        None,
                        TimelinePayload::Notice {
                            level: "info".into(),
                            message: format!(
                                "Switched to {switched_label} to continue this conversation"
                            ),
                        },
                    )
                    .ok();
                let updated = s.get_agent(&aid_sw).ok().flatten();
                Ok((ev, updated))
            })
            .await?;
        if let Some(ev) = ev_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
        }
        if let Some(updated) = updated_opt {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    /// Seamlessly switch a live conversation (`agent_id` unchanged) to another slot of the SAME
    /// harness without disturbing sibling running sessions (`Tier-1` native rollout/JSONL
    /// transfer with `Tier-2` tail-first structured handoff fallback).
    pub async fn switch_conversation_account(
        self: &Arc<Self>,
        agent_id: &str,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> anyhow::Result<(
        Option<String>,
        String,
        u64,
        String,
        bool,
        orbit_protocol::ConversationFailoverState,
    )> {
        self.switch_conversation_account_with_timing(
            agent_id,
            target_slot_id,
            resume_partial_turn,
            orbit_protocol::AccountSwitchTiming::DeferIfBusy,
        )
        .await
    }

    pub async fn switch_conversation_account_with_timing(
        self: &Arc<Self>,
        agent_id: &str,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
        timing: orbit_protocol::AccountSwitchTiming,
    ) -> anyhow::Result<(
        Option<String>,
        String,
        u64,
        String,
        bool,
        orbit_protocol::ConversationFailoverState,
    )> {
        let lock = {
            let slot = self.slots.get_or_create(agent_id);
            Arc::clone(&slot.account_switch_lock)
        };
        let guard = lock.lock().await;
        self.slots.with_state_mut(agent_id, |st| {
            st.account_switch_in_flight = true;
        });
        let res = self
            .switch_conversation_account_locked(
                &guard,
                agent_id,
                None,
                target_slot_id,
                resume_partial_turn,
                false,
                Some(true),
                timing,
            )
            .await;
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.account_switch_in_flight = false;
        });
        res
    }

    pub(crate) async fn switch_conversation_account_with_options(
        self: &Arc<Self>,
        agent_id: &str,
        from_slot_override: Option<String>,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
        allow_partial_slot_only_switch: bool,
        pin_override: Option<bool>,
    ) -> anyhow::Result<(
        Option<String>,
        String,
        u64,
        String,
        bool,
        orbit_protocol::ConversationFailoverState,
    )> {
        let lock = {
            let slot = self.slots.get_or_create(agent_id);
            Arc::clone(&slot.account_switch_lock)
        };
        let guard = lock.lock().await;
        self.slots.with_state_mut(agent_id, |st| {
            st.account_switch_in_flight = true;
        });
        let res = self
            .switch_conversation_account_locked(
                &guard,
                agent_id,
                from_slot_override,
                target_slot_id,
                resume_partial_turn,
                allow_partial_slot_only_switch,
                pin_override,
                orbit_protocol::AccountSwitchTiming::InterruptNow,
            )
            .await;
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.account_switch_in_flight = false;
        });
        res
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn switch_conversation_account_locked(
        self: &Arc<Self>,
        _switch_guard: &tokio::sync::MutexGuard<'_, ()>,
        agent_id: &str,
        from_slot_override: Option<String>,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
        allow_partial_slot_only_switch: bool,
        pin_override: Option<bool>,
        timing: orbit_protocol::AccountSwitchTiming,
    ) -> anyhow::Result<(
        Option<String>,
        String,
        u64,
        String,
        bool,
        orbit_protocol::ConversationFailoverState,
    )> {
        let mgr = self
            .account_slots()
            .await
            .ok_or_else(|| anyhow::anyhow!("account slots manager is unavailable"))?;
        let aid = agent_id.to_string();
        let summary = self
            .try_store(move |s| s.get_agent(&aid))
            .await?
            .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;
        let started_slot = self
            .slots
            .with_existing_state(agent_id, |st| st.started_account_slot_id.clone())
            .flatten();
        let from_slot_id = from_slot_override
            .or(started_slot)
            .or_else(|| summary.account_slot_id().map(ToOwned::to_owned))
            .or(mgr.default_slot_for(summary.provider).await);

        let lock_key = format!("{}:{agent_id}", summary.provider.slug());
        if !mgr.try_begin_single_flight(&lock_key).await {
            anyhow::bail!("account failover switch is already in progress for `{agent_id}`");
        }

        let res = self
            .switch_conversation_account_inner(
                &mgr,
                &summary,
                from_slot_id,
                target_slot_id,
                resume_partial_turn,
                allow_partial_slot_only_switch,
                pin_override,
                timing,
            )
            .await;
        mgr.finish_single_flight(&lock_key).await;
        res
    }

    #[allow(clippy::too_many_arguments)]
    fn resolve_slot_transfer_plan(
        mgr: &crate::account_slots::AccountSlotsManager,
        provider: ProviderKind,
        cwd: &str,
        from_slot_id: Option<&str>,
        to_slot_id: &str,
        pref: Option<&str>,
        resume_partial_turn: bool,
        is_default_credential_reload: bool,
    ) -> (String, bool) {
        if is_default_credential_reload {
            return ("tier2_credential_reload".to_string(), true);
        }
        let (Some(src_id), Some(session_ref)) = (from_slot_id, pref) else {
            return ("tier2_tail_handoff".to_string(), true);
        };
        let src_dir = if src_id == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID {
            match provider {
                ProviderKind::Codex => orbit_providers::resolve_default_codex_home_dir(),
                _ => mgr.slot_dir(provider, src_id),
            }
        } else {
            mgr.slot_dir(provider, src_id)
        };
        let dst_dir = if to_slot_id == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID {
            match provider {
                ProviderKind::Codex => orbit_providers::resolve_default_codex_home_dir(),
                _ => mgr.slot_dir(provider, to_slot_id),
            }
        } else {
            mgr.slot_dir(provider, to_slot_id)
        };
        let cwd_buf = PathBuf::from(cwd);
        match provider {
            ProviderKind::Codex => {
                match orbit_providers::transfer_codex_rollout(&src_dir, &dst_dir, session_ref) {
                    Ok(report) if !report.mid_tool_loop || resume_partial_turn => {
                        ("tier1_codex_rollout".to_string(), false)
                    }
                    Ok(report) => {
                        let _ = std::fs::remove_file(&report.target_rollout_path);
                        ("tier2_tail_handoff".to_string(), true)
                    }
                    Err(_) => ("tier2_tail_handoff".to_string(), true),
                }
            }
            ProviderKind::ClaudeCode
                if src_id != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID
                    && to_slot_id != orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID =>
            {
                match orbit_providers::transfer_claude_session(
                    &src_dir,
                    &dst_dir,
                    session_ref,
                    &cwd_buf,
                ) {
                    Ok(report) if !report.mid_tool_loop || resume_partial_turn => {
                        ("tier1_claude_jsonl".to_string(), false)
                    }
                    Ok(report) => {
                        let _ = std::fs::remove_file(&report.target_jsonl_path);
                        ("tier2_tail_handoff".to_string(), true)
                    }
                    Err(_) => ("tier2_tail_handoff".to_string(), true),
                }
            }
            _ => ("tier2_tail_handoff".to_string(), true),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) async fn switch_conversation_account_inner(
        self: &Arc<Self>,
        mgr: &Arc<crate::account_slots::AccountSlotsManager>,
        summary: &AgentSummary,
        from_slot_id: Option<String>,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
        allow_partial_slot_only_switch: bool,
        pin_override: Option<bool>,
        timing: orbit_protocol::AccountSwitchTiming,
    ) -> anyhow::Result<(
        Option<String>,
        String,
        u64,
        String,
        bool,
        orbit_protocol::ConversationFailoverState,
    )> {
        let agent_id = &summary.agent_id;
        if timing == orbit_protocol::AccountSwitchTiming::CancelPending {
            let had_mem_pending = self
                .slots
                .with_existing_state_mut(agent_id, |st| st.pending_account_slot_switch.take())
                .flatten()
                .is_some();
            let had_state_pending = mgr
                .get_failover_state(agent_id)
                .await
                .is_some_and(|s| s.pending_switch_slot_id.is_some());
            let state = mgr
                .set_pending_switch_slot(
                    agent_id,
                    summary.provider,
                    from_slot_id.as_deref(),
                    None,
                    summary.account_generation(),
                )
                .await;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ConversationFailoverUpdated(state.clone()));
            let tier = if had_mem_pending || had_state_pending {
                "cancelled_pending"
            } else {
                "no_pending_switch"
            };
            return Ok((
                from_slot_id.clone(),
                from_slot_id.unwrap_or_default(),
                summary.account_generation(),
                tier.to_string(),
                false,
                state,
            ));
        }

        let mut skip_blocked_replay = false;
        let failover_state = mgr.get_failover_state(agent_id).await;
        if let Some(ref state) = failover_state
            && state.status == orbit_protocol::ConversationFailoverStatus::PausedPartialTurn
            && !resume_partial_turn
        {
            if allow_partial_slot_only_switch {
                // Host-wide global switch moves the conversation to the new slot safely without
                // blindly re-executing a partially completed side-effecting turn.
                skip_blocked_replay = true;
            } else {
                anyhow::bail!(
                    "conversation `{agent_id}` paused after partial output or side-effecting tool; confirm `resume_partial_turn` to continue"
                );
            }
        }

        let quotas = mgr.cached_quotas().await;
        let target_slot = if let Some(explicit_id) = target_slot_id {
            let slot = mgr
                .get_slot(summary.provider, &explicit_id)
                .await
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "account slot `{explicit_id}` not found for {}",
                        summary.provider.slug()
                    )
                })?;
            if matches!(
                slot.auth_state,
                orbit_protocol::AccountSlotAuthState::AuthRequired
                    | orbit_protocol::AccountSlotAuthState::Unauthenticated
            ) {
                anyhow::bail!("target account slot `{explicit_id}` requires authentication");
            }
            slot
        } else {
            mgr.pick_best_spare_slot(summary.provider, from_slot_id.as_deref(), &quotas)
                .await
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "no ready spare account slot available for {}",
                        summary.provider.display_name()
                    )
                })?
        };

        let to_slot_id = target_slot.slot_id.clone();
        let is_default_credential_reload = to_slot_id == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID
            && from_slot_id
                .as_deref()
                .is_none_or(|s| s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
        let had_pending_switch = self
            .slots
            .with_existing_state(agent_id, |st| st.pending_account_slot_switch.is_some())
            .unwrap_or(false);
        if !is_default_credential_reload && from_slot_id.as_deref() == Some(to_slot_id.as_str()) {
            if had_pending_switch {
                self.slots.with_existing_state_mut(agent_id, |st| {
                    st.pending_account_slot_switch = None;
                });
                let state = mgr
                    .set_pending_switch_slot(
                        agent_id,
                        summary.provider,
                        from_slot_id.as_deref(),
                        None,
                        summary.account_generation(),
                    )
                    .await;
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::ConversationFailoverUpdated(state.clone()));
                return Ok((
                    from_slot_id,
                    to_slot_id,
                    summary.account_generation(),
                    "cancelled_pending".to_string(),
                    false,
                    state,
                ));
            }
            anyhow::bail!("conversation is already running on `{to_slot_id}`");
        }

        let is_quota_blocked = failover_state.as_ref().is_some_and(|s| {
            s.status.is_quota_blocked()
                || s.status == orbit_protocol::ConversationFailoverStatus::Switching
        });
        let is_errored = matches!(summary.status, AgentStatus::Error { .. });
        let is_actively_running_healthy = !is_quota_blocked
            && !is_errored
            && (summary.status.is_foreground_busy()
                || matches!(summary.status, AgentStatus::AwaitingPermission { .. })
                || summary.status.is_waiting());

        if timing == orbit_protocol::AccountSwitchTiming::DeferIfBusy && is_actively_running_healthy
        {
            self.slots.with_state_mut(agent_id, |st| {
                st.pending_account_slot_switch = Some(super::slots::PendingAccountSlotSwitch {
                    target_slot_id: to_slot_id.clone(),
                    pin_override,
                });
            });
            let state = mgr
                .set_pending_switch_slot(
                    agent_id,
                    summary.provider,
                    from_slot_id.as_deref(),
                    Some(&to_slot_id),
                    summary.account_generation(),
                )
                .await;
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ConversationFailoverUpdated(state.clone()));
            return Ok((
                from_slot_id,
                to_slot_id,
                summary.account_generation(),
                "deferred".to_string(),
                true,
                state,
            ));
        }

        // 1. Stop ONLY this agent's shim so source SQLite locks flush without evicting siblings.
        //    When interrupting a healthy busy/awaiting/waiting session, resolve pending human
        //    gates in the timeline instead of leaving orphaned approval cards behind.
        let _stopped_gen = if is_actively_running_healthy {
            self.stop_and_wait_driver_with_cleanup(agent_id, PendingGateCleanup::ResolveInTimeline)
                .await
        } else {
            self.stop_and_wait_driver(agent_id).await
        };
        if is_actively_running_healthy {
            self.cancel_deferred_finish(agent_id);
            self.sync_async_work_cache(agent_id, false, None);
        }
        self.slots.with_state_mut(agent_id, |st| {
            st.turn_hit_quota = false;
            st.turn_last_assistant_text = None;
            st.started_account_slot_id = None;
            st.pending_account_slot_switch = None;
        });

        let aid_pref = agent_id.to_string();
        let pref = self
            .try_store(move |s| s.get_persistence_ref(&aid_pref))
            .await?
            .filter(|s| !s.trim().is_empty());

        // 2. Attempt Tier-1 native session migration; fall back cleanly to Tier-2 tail handoff.
        let (transfer_tier, clear_persistence_ref) = Self::resolve_slot_transfer_plan(
            mgr,
            summary.provider,
            &summary.cwd,
            from_slot_id.as_deref(),
            &to_slot_id,
            pref.as_deref(),
            resume_partial_turn,
            is_default_credential_reload,
        );

        let next_generation = summary.account_generation().saturating_add(1);
        let aid_upd = agent_id.to_string();
        let to_slot_db = to_slot_id.clone();
        let prov_name = summary.provider.display_name().to_string();
        let slot_label = target_slot.label.clone();
        let divider_msg = if is_default_credential_reload {
            format!("Reloaded {prov_name} credentials · {slot_label}")
        } else if is_actively_running_healthy && transfer_tier == "tier2_tail_handoff" {
            format!(
                "Interrupted current turn and switched to {prov_name} · {slot_label} (context restored)"
            )
        } else if is_actively_running_healthy {
            format!("Interrupted current turn and switched to {prov_name} · {slot_label}")
        } else if transfer_tier == "tier2_tail_handoff" {
            format!("Switched to {prov_name} · {slot_label} (context restored)")
        } else {
            format!("Switched to {prov_name} · {slot_label}")
        };
        let settle_busy = is_actively_running_healthy;
        let (updated_agent, divider_ev, finalized_msgs, settled_subs, parent_fallback) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let mut finalized_msgs = Vec::new();
                let mut settled_subs = Vec::new();
                let mut parent_fallback = None;
                if settle_busy {
                    if let Ok(fin) = s.finalize_open_streaming_assistant_messages(&aid_upd, None) {
                        finalized_msgs = fin;
                    }
                    if let Ok(stale_bg) = s.list_running_background_tool_calls(&aid_upd)
                        && !stale_bg.is_empty()
                    {
                        let settlements: Vec<(String, ToolCallStatus)> = stale_bg
                            .into_iter()
                            .map(|(cid, _, _)| (cid, ToolCallStatus::Failed))
                            .collect();
                        let _ = s.settle_timeline_tool_calls_in_place(&aid_upd, &settlements);
                    }
                    settled_subs = s
                        .settle_running_provider_subagents_for_agent(
                            &aid_upd,
                            orbit_protocol::ProviderSubagentStatus::Failed,
                        )
                        .unwrap_or_default();
                    parent_fallback = s
                        .get_agent(&aid_upd)
                        .ok()
                        .flatten()
                        .and_then(|a| a.parent_agent_id);
                }
                let updated = s.update_agent_account_slot_with_options_ex(
                    &aid_upd,
                    &to_slot_db,
                    next_generation,
                    clear_persistence_ref,
                    false,
                    true,
                    settle_busy,
                    pin_override,
                )?;
                let ev = s
                    .append_timeline_event(
                        &aid_upd,
                        1,
                        None,
                        TimelinePayload::Notice {
                            level: "info".into(),
                            message: divider_msg,
                        },
                    )
                    .ok();
                Ok((updated, ev, finalized_msgs, settled_subs, parent_fallback))
            })
            .await?;

        for fin_ev in finalized_msgs {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(fin_ev.into()));
        }
        let had_settled_subs = !settled_subs.is_empty();
        if had_settled_subs {
            self.broadcast_settled_provider_subagents(agent_id, settled_subs)
                .await;
        }
        if let Some(ev) = divider_ev {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
        }
        if let Some(ref updated) = updated_agent {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated.clone()));
            if settle_busy && let Some(timers) = self.conditional_timers().await {
                if let Some(ref pid) = updated.parent_agent_id {
                    let all_settled = self.are_all_subagents_settled_async(pid).await;
                    timers.notify_subagent_settled(pid, all_settled).await;
                }
                timers
                    .notify_workspace_peer_settled(&updated.workspace_id, agent_id)
                    .await;
            }
            if settle_busy && let Some(ref pid) = updated.parent_agent_id {
                self.notify_ancestors_async_dependency_settled(pid).await;
            }
        } else if had_settled_subs && let Some(ref pid) = parent_fallback {
            self.notify_ancestors_async_dependency_settled(pid).await;
        }

        let state = mgr
            .record_completed_switch(agent_id, summary.provider, &to_slot_id, next_generation)
            .await;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::ConversationFailoverUpdated(state.clone()));

        let mut replayed_blocked_prompt = false;
        let blocked_opt = mgr.take_blocked_prompt(agent_id).await;
        if !skip_blocked_replay && let Some(blocked) = blocked_opt {
            let aid_h = agent_id.to_string();
            // Antigravity & ClaudeCode automatically arm `fallback_handoff_context` when booting
            // with `resume_session_id = None` and `latest_seq > 0`; skip duplicate inline prepend.
            let handoff_context = if clear_persistence_ref
                && !matches!(
                    summary.provider,
                    ProviderKind::Antigravity | ProviderKind::ClaudeCode
                ) {
                self.try_store(move |s| {
                    anyhow::Ok(Self::build_handoff_context_from_store(s, &aid_h))
                })
                .await
                .ok()
                .flatten()
            } else {
                None
            };
            let replay_msg_id = format!("{}_gen{}", blocked.msg_id, next_generation);
            let _ = self.get_or_resume_driver(agent_id).await?;
            self.wait_for_driver_ready(agent_id).await?;
            if let Err(err) = self
                .dispatch_user_prompt_with_handoff(
                    agent_id,
                    blocked.prompt,
                    None,
                    Vec::new(),
                    handoff_context,
                    ActiveTurnBehavior::Queue,
                    Some(replay_msg_id),
                    false,
                    true,
                )
                .await
            {
                tracing::warn!(
                    agent_id = %agent_id,
                    to_slot_id = %to_slot_id,
                    error = %err,
                    "failed to replay blocked prompt after account failover switch"
                );
            } else {
                replayed_blocked_prompt = true;
            }
        }

        if let Some(goals) = self.goals().await {
            goals
                .on_agent_account_switched(agent_id, replayed_blocked_prompt)
                .await;
        }

        // When interrupting a running turn directly (`InterruptNow` or quota-escalated deferred
        // switch), SQLite transitions straight to `Idle` without going through `ingest`'s
        // status-change hook — wake the queued prompt drain explicitly so follow-ups never stall.
        if settle_busy && !replayed_blocked_prompt {
            let aid_q = agent_id.to_string();
            let peeked_qid = self
                .try_store(move |s| s.peek_next_queued_prompt(&aid_q))
                .await
                .ok()
                .flatten()
                .map(|item| item.queue_id);
            if let Some(qid) = peeked_qid {
                self.spawn_queued_prompt_drain(agent_id.to_string(), qid);
            }
        }

        Ok((
            from_slot_id,
            to_slot_id,
            next_generation,
            transfer_tier,
            false,
            state,
        ))
    }

    /// Resume a quota-blocked conversation whose **own current account slot** has just reset and
    /// recovered quota (`clear_self_recovered_failovers`), replaying ONLY the exact blocked prompt
    /// captured at quota exhaustion (never a newer in-flight human prompt or an archived session),
    /// and waking an auto-paused goal without needlessly switching slots.
    pub async fn resume_self_recovered_agent(
        self: &Arc<Self>,
        agent_id: &str,
        expected_msg_id: Option<&str>,
    ) {
        let Some(mgr) = self.account_slots().await else {
            return;
        };
        let aid_check = agent_id.to_string();
        let Ok(Some(ag)) = self.try_store(move |s| s.get_agent(&aid_check)).await else {
            return;
        };
        if ag.archived_at.is_some()
            || matches!(
                ag.status,
                AgentStatus::Running { .. } | AgentStatus::Initializing
            )
        {
            return;
        }
        let lock = {
            let slot = self.slots.get_or_create(agent_id);
            Arc::clone(&slot.account_switch_lock)
        };
        let _guard = lock.lock().await;
        let mut replayed_blocked_prompt = false;
        if let Some(exp_id) = expected_msg_id
            && let Some(peeked) = mgr.peek_blocked_prompt(agent_id).await
            && peeked.msg_id == exp_id
            && self.get_or_resume_driver(agent_id).await.is_ok()
            && self.wait_for_driver_ready(agent_id).await.is_ok()
            && let Some(blocked) = mgr.take_blocked_prompt_matching(agent_id, exp_id).await
        {
            let replay_msg_id = format!("{}_reset", blocked.msg_id);
            if let Err(err) = self
                .dispatch_user_prompt_with_handoff(
                    agent_id,
                    blocked.prompt.clone(),
                    None,
                    Vec::new(),
                    None,
                    ActiveTurnBehavior::Queue,
                    Some(replay_msg_id),
                    false,
                    true,
                )
                .await
            {
                mgr.restore_blocked_prompt_if_absent(agent_id, blocked)
                    .await;
                tracing::warn!(
                    agent_id = %agent_id,
                    error = %err,
                    "failed to replay blocked prompt after account quota reset"
                );
            } else {
                replayed_blocked_prompt = true;
            }
        }
        if let Some(goals) = self.goals().await {
            goals
                .on_agent_account_switched(agent_id, replayed_blocked_prompt)
                .await;
        }
    }

    pub(super) fn has_pending_account_slot_switch(&self, agent_id: &str) -> bool {
        self.slots
            .with_existing_state(agent_id, |st| {
                st.pending_account_slot_switch.is_some() || st.account_switch_in_flight
            })
            .unwrap_or(false)
    }

    /// Apply any deferred manual or host-wide account switch queued for `agent_id` once its
    /// healthy turn has settled. Serialized per agent via `account_switch_lock` so concurrent
    /// prompt dispatch or goal continuations never race onto the old shim.
    pub(super) async fn apply_pending_account_slot_switch_if_any(
        self: &Arc<Self>,
        agent_id: &str,
    ) -> bool {
        if !self.has_pending_account_slot_switch(agent_id) {
            return false;
        }
        let lock = {
            let slot = self.slots.get_or_create(agent_id);
            Arc::clone(&slot.account_switch_lock)
        };
        let guard = lock.lock().await;
        self.apply_pending_account_slot_switch_locked(agent_id, &guard)
            .await
    }

    pub(super) async fn apply_pending_account_slot_switch_locked(
        self: &Arc<Self>,
        agent_id: &str,
        guard: &tokio::sync::MutexGuard<'_, ()>,
    ) -> bool {
        let aid_check = agent_id.to_string();
        let still_healthy_busy = self
            .try_store(move |s| s.get_agent(&aid_check))
            .await
            .ok()
            .flatten()
            .is_some_and(|ag| {
                ag.status.is_foreground_busy()
                    || matches!(ag.status, AgentStatus::AwaitingPermission { .. })
                    || ag.status.is_waiting()
            });
        if still_healthy_busy {
            return false;
        }
        let pending = self
            .slots
            .with_existing_state_mut(agent_id, |st| {
                let target = st.pending_account_slot_switch.take();
                if target.is_some() {
                    st.account_switch_in_flight = true;
                }
                target
            })
            .flatten();
        let Some(pending) = pending else {
            return false;
        };
        let res = self
            .switch_conversation_account_locked(
                guard,
                agent_id,
                None,
                Some(pending.target_slot_id.clone()),
                false,
                true,
                pending.pin_override,
                orbit_protocol::AccountSwitchTiming::InterruptNow,
            )
            .await;
        self.slots.with_existing_state_mut(agent_id, |st| {
            st.account_switch_in_flight = false;
        });
        match res {
            Ok(_) => true,
            Err(err) => {
                if let Some(mgr) = self.account_slots().await
                    && let Some(prev) = mgr.get_failover_state(agent_id).await
                {
                    let cleared = mgr
                        .set_pending_switch_slot(
                            agent_id,
                            prev.provider,
                            prev.current_slot_id.as_deref(),
                            None,
                            prev.generation,
                        )
                        .await;
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::ConversationFailoverUpdated(cleared));
                }
                tracing::warn!(
                    agent_id = %agent_id,
                    target_slot_id = %pending.target_slot_id,
                    error = %err,
                    "deferred account switch failed"
                );
                false
            }
        }
    }

    /// Propagate a host-wide account switch (`SetDefaultAccountSlot` or external default CLI
    /// re-login) to all non-archived same-provider sessions on this host:
    ///
    /// - Healthy running / waiting / awaiting-permission turns defer cleanly until turn settle
    ///   (or switch immediately if the in-flight turn hits quota exhaustion).
    /// - Live idle shims, quota-blocked sessions, errored sessions, and auto-paused `/goal`
    ///   sessions switch immediately (stopping old shims, transferring/handing off context,
    ///   replaying blocked prompts, and auto-resuming auto-paused goals).
    /// - Cold historical sessions update their target slot silently in SQLite without spawning
    ///   shims, spamming timeline notices, or disturbing `updated_at`.
    pub async fn propagate_global_account_switch(
        self: &Arc<Self>,
        provider: ProviderKind,
        prev_default_slot: Option<String>,
        target_slot_id: &str,
        scope: orbit_protocol::AccountSwitchMigrationScope,
    ) {
        if scope == orbit_protocol::AccountSwitchMigrationScope::NewOnly {
            return;
        }
        let Some(mgr) = self.account_slots().await else {
            return;
        };
        let Some(target_slot) = mgr.get_slot(provider, target_slot_id).await else {
            return;
        };
        if matches!(
            target_slot.auth_state,
            orbit_protocol::AccountSlotAuthState::AuthRequired
                | orbit_protocol::AccountSlotAuthState::Unauthenticated
        ) {
            return;
        }
        let agents: Vec<AgentSummary> = match self
            .try_store(|s| s.list_agents_filtered(None, false, true, None))
            .await
        {
            Ok(list) => list
                .into_iter()
                .filter(|a| a.provider == provider)
                .collect(),
            Err(_) => return,
        };
        if agents.is_empty() {
            return;
        }
        let live_ids: std::collections::HashSet<String> =
            self.live_agents.read().await.keys().cloned().collect();

        let mut immediate_targets: Vec<(String, Option<String>)> = Vec::new();
        for ag in agents {
            let aid = ag.agent_id.clone();
            let is_live = live_ids.contains(&aid);
            let started_slot = self
                .slots
                .with_existing_state(&aid, |st| st.started_account_slot_id.clone())
                .flatten();
            let failover_state = mgr.get_failover_state(&aid).await;
            let effective_current = started_slot
                .or_else(|| ag.account_slot_id().map(ToOwned::to_owned))
                .or_else(|| {
                    failover_state
                        .as_ref()
                        .filter(|s| s.status != orbit_protocol::ConversationFailoverStatus::Idle)
                        .and_then(|s| s.current_slot_id.clone())
                })
                .or_else(|| prev_default_slot.clone());
            let is_same_slot = effective_current.as_deref() == Some(target_slot_id);
            let is_default_reload = target_slot_id == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID
                && effective_current
                    .as_deref()
                    .is_none_or(|s| s == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID);
            let is_quota_blocked = failover_state.as_ref().is_some_and(|s| {
                s.status.is_quota_blocked()
                    || s.status == orbit_protocol::ConversationFailoverStatus::Switching
            });
            let aid_goal = aid.clone();
            let has_auto_paused_goal = self
                .try_store(move |s| s.get_active_goal_for_agent(&aid_goal))
                .await
                .ok()
                .flatten()
                .is_some_and(|(g, _)| {
                    g.status == orbit_protocol::GoalStatus::Paused && !g.paused_by_user
                });
            let is_errored = matches!(ag.status, AgentStatus::Error { .. });
            let is_actively_running_healthy = !is_quota_blocked
                && !is_errored
                && (ag.status.is_foreground_busy()
                    || matches!(ag.status, AgentStatus::AwaitingPermission { .. })
                    || ag.status.is_waiting());

            if is_same_slot && !is_default_reload {
                let had_pending = self
                    .slots
                    .with_existing_state_mut(&aid, |st| st.pending_account_slot_switch.take())
                    .flatten()
                    .is_some();
                if had_pending {
                    let cleared = mgr
                        .set_pending_switch_slot(
                            &aid,
                            ag.provider,
                            effective_current.as_deref(),
                            None,
                            ag.account_generation(),
                        )
                        .await;
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::ConversationFailoverUpdated(cleared));
                }
                continue;
            }
            if is_default_reload
                && !is_live
                && !is_quota_blocked
                && !is_errored
                && !has_auto_paused_goal
            {
                let had_pending = self
                    .slots
                    .with_existing_state_mut(&aid, |st| st.pending_account_slot_switch.take())
                    .flatten()
                    .is_some();
                if had_pending {
                    let cleared = mgr
                        .set_pending_switch_slot(
                            &aid,
                            ag.provider,
                            effective_current.as_deref(),
                            None,
                            ag.account_generation(),
                        )
                        .await;
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::ConversationFailoverUpdated(cleared));
                }
                continue;
            }

            if scope == orbit_protocol::AccountSwitchMigrationScope::BlockedAndIdle {
                if is_actively_running_healthy {
                    continue;
                }
                let is_needs_recovery = is_quota_blocked || is_errored || has_auto_paused_goal;
                let has_explicit_slot_pin = ag.is_account_slot_pinned();
                if !is_needs_recovery && has_explicit_slot_pin {
                    continue;
                }
            }

            if is_actively_running_healthy {
                self.slots.with_state_mut(&aid, |st| {
                    st.pending_account_slot_switch = Some(super::slots::PendingAccountSlotSwitch {
                        target_slot_id: target_slot_id.to_string(),
                        pin_override: Some(false),
                    });
                });
                let pending_state = mgr
                    .set_pending_switch_slot(
                        &aid,
                        ag.provider,
                        effective_current.as_deref(),
                        Some(target_slot_id),
                        ag.account_generation(),
                    )
                    .await;
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::ConversationFailoverUpdated(pending_state));
                continue;
            }

            if is_live || is_quota_blocked || is_errored || has_auto_paused_goal {
                self.slots.with_existing_state_mut(&aid, |st| {
                    st.pending_account_slot_switch = None;
                });
                immediate_targets.push((aid, effective_current));
                continue;
            }

            // Cold historical session: silently align its stored account slot & persistence_ref
            // without spawning shims, spamming timeline notices, or bumping `updated_at`.
            let aid_pref = aid.clone();
            let pref = self
                .try_store(move |s| s.get_persistence_ref(&aid_pref))
                .await
                .ok()
                .flatten()
                .filter(|s| !s.trim().is_empty());
            let (_tier, clear_persistence_ref) = Self::resolve_slot_transfer_plan(
                &mgr,
                ag.provider,
                &ag.cwd,
                effective_current.as_deref(),
                target_slot_id,
                pref.as_deref(),
                false,
                is_default_reload,
            );
            let next_gen = ag.account_generation().saturating_add(1);
            let aid_upd = aid.clone();
            let to_slot_owned = target_slot_id.to_string();
            if let Ok(Some(updated)) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let mut updated = s.update_agent_account_slot_with_options(
                        &aid_upd,
                        &to_slot_owned,
                        next_gen,
                        clear_persistence_ref,
                        true,
                        false,
                    )?;
                    if let Some(unpinned) = s.set_agent_account_slot_pinned(&aid_upd, false)? {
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

        if !immediate_targets.is_empty() {
            let orch = Arc::clone(self);
            let target_owned = target_slot_id.to_string();
            tokio::spawn(async move {
                for (aid, from_slot) in immediate_targets {
                    let lock = {
                        let slot = orch.slots.get_or_create(&aid);
                        Arc::clone(&slot.account_switch_lock)
                    };
                    let guard = lock.lock().await;
                    orch.slots.with_state_mut(&aid, |st| {
                        st.account_switch_in_flight = true;
                        st.pending_account_slot_switch = None;
                    });
                    let res = orch
                        .switch_conversation_account_locked(
                            &guard,
                            &aid,
                            from_slot,
                            Some(target_owned.clone()),
                            false,
                            true,
                            Some(false),
                            orbit_protocol::AccountSwitchTiming::InterruptNow,
                        )
                        .await;
                    orch.slots.with_existing_state_mut(&aid, |st| {
                        st.account_switch_in_flight = false;
                    });
                    if let Err(err) = res {
                        tracing::warn!(
                            agent_id = %aid,
                            target_slot_id = %target_owned,
                            error = %err,
                            "host-wide account switch failed for agent"
                        );
                    }
                }
            });
        }
    }

    /// Stop live runtimes bound to a deleted isolated account slot and reassign all affected
    /// agents in SQLite onto `fallback_slot_id` (or clear the label when `None`).
    pub async fn cleanup_agents_for_deleted_slot(
        self: &Arc<Self>,
        provider: ProviderKind,
        deleted_slot_id: &str,
        fallback_slot_id: Option<String>,
    ) {
        let deleted = deleted_slot_id.trim();
        if deleted.is_empty() || deleted == orbit_protocol::DEFAULT_ACCOUNT_SLOT_ID {
            return;
        }
        let all_agents = self
            .try_store(|s| s.list_agents_filtered(None, true, true, None))
            .await
            .unwrap_or_default();
        let live_ids: std::collections::HashSet<String> =
            self.live_agents.read().await.keys().cloned().collect();

        for ag in &all_agents {
            if ag.provider != provider {
                continue;
            }
            let started_slot = self
                .slots
                .with_existing_state(&ag.agent_id, |st| st.started_account_slot_id.clone())
                .flatten();
            self.slots.with_existing_state_mut(&ag.agent_id, |st| {
                if st
                    .pending_account_slot_switch
                    .as_ref()
                    .is_some_and(|p| p.target_slot_id == deleted)
                {
                    st.pending_account_slot_switch = None;
                }
            });
            let is_candidate = live_ids.contains(&ag.agent_id)
                || started_slot.as_deref() == Some(deleted)
                || ag.account_slot_id() == Some(deleted);
            if !is_candidate {
                continue;
            }
            let lock = {
                let slot = self.slots.get_or_create(&ag.agent_id);
                Arc::clone(&slot.account_switch_lock)
            };
            let _guard = lock.lock().await;
            let is_live_now = self.live_agents.read().await.contains_key(&ag.agent_id);
            let started_now = self
                .slots
                .with_existing_state(&ag.agent_id, |st| st.started_account_slot_id.clone())
                .flatten();
            let aid_check = ag.agent_id.clone();
            let fresh_slot = self
                .try_store(move |s| s.get_agent(&aid_check))
                .await
                .ok()
                .flatten()
                .and_then(|a| a.account_slot_id().map(ToOwned::to_owned));
            let runs_on_deleted = is_live_now
                && (started_now.as_deref() == Some(deleted)
                    || (started_now.is_none() && fresh_slot.as_deref() == Some(deleted)));
            let assigned_to_deleted = fresh_slot.as_deref() == Some(deleted);
            if runs_on_deleted || assigned_to_deleted {
                // Always fence off in-flight background startups (e.g. `fork_agent` eager native
                // fork or `create_agent` initial boot) and stop any live driver bound to the
                // deleted slot, so no background task can finish inserting a live shim on the
                // deleted slot after deletion returns.
                let _ = self.stop_and_wait_driver(&ag.agent_id).await;
                self.slots.with_existing_state_mut(&ag.agent_id, |st| {
                    st.started_account_slot_id = None;
                    if st
                        .pending_account_slot_switch
                        .as_ref()
                        .is_some_and(|p| p.target_slot_id == deleted)
                    {
                        st.pending_account_slot_switch = None;
                    }
                });
                let aid_upd = ag.agent_id.clone();
                let deleted_one = deleted.to_string();
                let fallback_one = fallback_slot_id.clone();
                if let Ok(Some(updated)) = self
                    .try_store(move |s| {
                        s.reassign_single_agent_for_deleted_slot(
                            &aid_upd,
                            &deleted_one,
                            fallback_one.as_deref(),
                            runs_on_deleted,
                            true,
                        )
                    })
                    .await
                {
                    let _ = self
                        .broadcast_tx
                        .send(DaemonBroadcast::AgentUpdated(updated));
                }
            }
        }

        let deleted_owned = deleted.to_string();
        let fallback_owned = fallback_slot_id;
        if let Ok(updated_agents) = self
            .try_store(move |s| {
                s.reassign_deleted_account_slot(
                    provider,
                    &deleted_owned,
                    fallback_owned.as_deref(),
                    true,
                )
            })
            .await
        {
            for updated in updated_agents {
                let _ = self.stop_and_wait_driver(&updated.agent_id).await;
                self.slots.with_existing_state_mut(&updated.agent_id, |st| {
                    st.started_account_slot_id = None;
                    if st
                        .pending_account_slot_switch
                        .as_ref()
                        .is_some_and(|p| p.target_slot_id == deleted)
                    {
                        st.pending_account_slot_switch = None;
                    }
                });
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
        }
    }

    /// Soft-archive an agent, closing its runtime and cascading to same-workspace non-open-tab subagents.
    pub fn archive_agent<'a>(
        self: &'a Arc<Self>,
        agent_id: &'a str,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = anyhow::Result<()>> + Send + 'a>> {
        Box::pin(async move {
            let aid_get = agent_id.to_string();
            let existing = self.try_store(move |s| s.get_agent(&aid_get)).await?;
            let parent_ws_id = existing.as_ref().map(|a| a.workspace_id.clone());

            // 1. Stop live runtime & resolve any open pending permissions/questions; capture the
            //    retired generation fence so a concurrent `unarchive_agent` + restart can never
            //    have its newer generation's slot state cleared below.
            let retired_gen = self
                .stop_and_wait_driver_with_cleanup(agent_id, PendingGateCleanup::ResolveInTimeline)
                .await;

            // 2. Retire any heartbeats, armed conditional timers, and stale failover state bound to this agent
            if let Some(timers) = self.conditional_timers().await {
                timers
                    .cancel_all_for_agent(agent_id, "Agent archived")
                    .await;
            }
            if let Some(mgr) = self.account_slots().await {
                mgr.clear_failover_for_archived_agent(agent_id).await;
            }
            // 3. Soft-archive record in SQLite, settle running provider subagents/bg tasks & delete heartbeats
            let aid_arch = agent_id.to_string();
            let (removed_hbs, settled_subs, children) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let hbs = s.delete_heartbeats_for_agent(&aid_arch).unwrap_or_default();
                    let settled = s
                        .settle_running_provider_subagents_for_agent(
                            &aid_arch,
                            orbit_protocol::ProviderSubagentStatus::Canceled,
                        )
                        .unwrap_or_default();
                    if let Ok(stale_bg) = s.list_running_background_tool_calls(&aid_arch)
                        && !stale_bg.is_empty()
                    {
                        let settlements: Vec<(String, ToolCallStatus)> = stale_bg
                            .into_iter()
                            .map(|(cid, _, _)| (cid, ToolCallStatus::Failed))
                            .collect();
                        let _ = s.settle_timeline_tool_calls_in_place(&aid_arch, &settlements);
                    }
                    s.archive_agent_soft(&aid_arch)?;
                    let children = s.list_child_agents(&aid_arch)?;
                    Ok((hbs, settled, children))
                })
                .await?;
            #[cfg(test)]
            if let Some(barrier) = self.archive_post_db_barrier.read().await.clone() {
                barrier.wait().await;
            }
            for hb_id in removed_hbs {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::ScheduleDeleted(hb_id));
            }
            let retired_deferred = self
                .slots
                .with_existing_state_mut(agent_id, |st| {
                    if st.generation == retired_gen && !st.account_switch_in_flight {
                        st.roster_state = None;
                        st.injected_rule_hashes.clear();
                        st.turn_last_assistant_text = None;
                        st.cached_telemetry_totals = None;
                        st.telemetry_totals_hydrated = false;
                        st.telemetry_totals_hydrating = false;
                        st.last_call_prompt_occupancy = None;
                        if st
                            .driver_readiness
                            .as_ref()
                            .is_some_and(|(g, _)| *g <= retired_gen)
                        {
                            st.driver_readiness = None;
                        }
                        if st
                            .live_shim_instance
                            .as_ref()
                            .is_some_and(|(g, _)| *g <= retired_gen)
                        {
                            st.live_shim_instance = None;
                        }
                        st.telemetry = Default::default();
                        // Atomically capture ONLY this retired generation's deferred-finish handle
                        // and reset `async_work_cache` (leaf lock) inside the exact same slot
                        // critical section so no concurrent unarchive+restart can interleave after
                        // the generation check (zero TOCTOU).
                        let deferred = st.deferred_finish.take();
                        self.sync_async_work_cache(agent_id, false, None);
                        deferred
                    } else {
                        None
                    }
                })
                .flatten();
            if let Some(deferred) = retired_deferred
                && let Some(abort) = deferred.grace_abort
            {
                abort.abort();
            }
            self.broadcast_settled_provider_subagents(agent_id, settled_subs)
                .await;
            if let Some(ref parent_id) = existing.as_ref().and_then(|a| a.parent_agent_id.clone()) {
                if let Some(timers) = self.conditional_timers().await {
                    let all_settled = self.are_all_subagents_settled_async(parent_id).await;
                    timers.notify_subagent_settled(parent_id, all_settled).await;
                }
                self.notify_ancestors_async_dependency_settled(parent_id)
                    .await;
            }
            if let Some(ref ws_id) = parent_ws_id
                && let Some(timers) = self.conditional_timers().await
            {
                timers.notify_workspace_peer_settled(ws_id, agent_id).await;
            }

            // 4. Resolve managed children BEFORE checking `still_used_wt` and tearing down any
            //    isolated worktree so child shims release directory handles first and `still_used_wt`
            //    sees archived same-workspace children accurately (keeping isolated-worktree /
            //    open-tab children as `SessionTier::Subagent` without promoting via `detach_agent`).
            for child in children {
                let cross_ws = parent_ws_id
                    .as_deref()
                    .is_some_and(|pws| pws != child.workspace_id);
                let has_open_tab = child
                    .labels
                    .iter()
                    .any(|(k, v)| k.starts_with("orbit.open_tab.") && v == "true");
                if !cross_ws && !has_open_tab {
                    let _ = self.archive_agent(&child.agent_id).await;
                }
            }

            let aid_post = agent_id.to_string();
            let (updated_opt, still_used_wt) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let updated = s.get_agent(&aid_post).ok().flatten();
                    let still_used = if let Some(ref ag) = updated
                        && ag.labels.contains_key("orbit.worktree_source_cwd")
                    {
                        s.list_agents_filtered(None, false, true, None)
                            .unwrap_or_default()
                            .iter()
                            .any(|a| a.cwd == ag.cwd)
                    } else {
                        true
                    };
                    Ok((updated, still_used))
                })
                .await?;
            let wt_teardown_src = updated_opt
                .as_ref()
                .and_then(|u| u.labels.get("orbit.worktree_source_cwd").cloned())
                .filter(|_| !still_used_wt);
            if let Some(ref ag) = existing {
                let hooks = Arc::clone(&self.hooks);
                let cwd_hook = wt_teardown_src
                    .as_deref()
                    .map(PathBuf::from)
                    .unwrap_or_else(|| PathBuf::from(&ag.cwd));
                let prov_slug = ag.provider.slug().to_string();
                let payload = serde_json::json!({
                    "event": "session_end",
                    "agent_id": agent_id,
                    "workspace_id": &ag.workspace_id,
                    "cwd": &ag.cwd,
                    "provider": &prov_slug,
                    "reason": "archived",
                });
                tokio::spawn(async move {
                    let _ = hooks
                        .dispatch_event(
                            orbit_protocol::HookEventKind::SessionEnd,
                            Some(&cwd_hook),
                            Some(&prov_slug),
                            payload,
                        )
                        .await;
                });
            }
            if let Some(updated) = updated_opt {
                let wt_branch = updated.labels.get("orbit.worktree_branch").cloned();
                let wt_cwd = updated.cwd.clone();
                let archived_ws_id = updated.workspace_id.clone();
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
                // Clean up peer-owned isolated worktree if no other active agent uses it
                if let Some(src) = wt_teardown_src {
                    teardown_and_remove_worktree(
                        Some(Path::new(&src)),
                        Path::new(&wt_cwd),
                        wt_branch.as_deref(),
                    )
                    .await;
                    self.reconcile_worktree_pool_after_archive(Path::new(&src))
                        .await;
                }
                self.auto_resolve_stale_workspace_conflicts(
                    &archived_ws_id,
                    "Conflicting peer archived",
                )
                .await;
                self.reconcile_workspace_watch(&archived_ws_id).await;
            }
            Ok(())
        })
    }

    pub async fn unarchive_agent(&self, agent_id: &str) -> anyhow::Result<AgentSummary> {
        let aid = agent_id.to_string();
        let updated = self
            .try_store(move |s| -> anyhow::Result<AgentSummary> {
                s.unarchive_agent(&aid)?;
                s.get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))
            })
            .await?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(updated.clone()));
        self.reconcile_workspace_watch(&updated.workspace_id).await;
        Ok(updated)
    }

    pub async fn detach_agent(&self, agent_id: &str) -> anyhow::Result<AgentSummary> {
        let aid = agent_id.to_string();
        let (prev_parent_id, updated) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let prev_parent = s.get_agent(&aid)?.and_then(|a| a.parent_agent_id);
                s.detach_agent(&aid)?;
                let updated = s
                    .get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                Ok((prev_parent, updated))
            })
            .await?;
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(updated.clone()));
        if let Some(ref parent_id) = prev_parent_id {
            if let Some(timers) = self.conditional_timers().await {
                let all_settled = self.are_all_subagents_settled_async(parent_id).await;
                timers.notify_subagent_settled(parent_id, all_settled).await;
            }
            self.notify_ancestors_async_dependency_settled(parent_id)
                .await;
        }
        Ok(updated)
    }

    /// Hard-recycle an agent's underlying CLI shim process while preserving the conversation,
    /// history, and persisted provider session handle (`persistence_ref`) so a wedged or stalled
    /// runtime (e.g. Hermes ACP after a hung subprocess or phantom turn) recovers cleanly to
    /// `Idle` ready for the user's next message.
    pub async fn restart_agent_runtime(&self, agent_id: &str) -> anyhow::Result<AgentSummary> {
        let aid_check = agent_id.to_string();
        let existing = self
            .try_store(move |s| s.get_agent(&aid_check))
            .await?
            .ok_or_else(|| anyhow::anyhow!("agent `{agent_id}` not found"))?;
        let epoch = u32::try_from(existing.timeline_epoch.max(1)).unwrap_or(u32::MAX);

        self.cancel_deferred_finish(agent_id);
        self.sync_async_work_cache(agent_id, false, None);
        self.subagent_scheduler.release_slot(agent_id);
        let _ = self
            .stop_and_wait_driver_with_cleanup(agent_id, PendingGateCleanup::ResolveInTimeline)
            .await;

        self.slots.with_existing_state_mut(agent_id, |st| {
            st.suppress_auto_drain = false;
            st.turn_hit_quota = false;
            st.turn_last_assistant_text = None;
            st.started_account_slot_id = None;
            st.failed_persist_turns.clear();
            st.gap_incomplete_turns.clear();
            st.gap_rebuild_staging.clear();
            st.conflict_blocked_turns.clear();
        });

        let aid = agent_id.to_string();
        let (updated, emitted_events, settled_subs) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let _ = s.clear_driver_deferred_prompts(&aid);
                let _ = s.clear_unverified_pending_prompt_dispatches(&aid);
                let mut events = s
                    .finalize_all_open_streaming_assistant_messages(&aid)
                    .unwrap_or_default();
                if let Ok(stale_bg) = s.list_running_background_tool_calls(&aid)
                    && !stale_bg.is_empty()
                {
                    let settlements: Vec<(String, ToolCallStatus)> = stale_bg
                        .into_iter()
                        .map(|(cid, _, _)| (cid, ToolCallStatus::Failed))
                        .collect();
                    let _ = s.settle_timeline_tool_calls_in_place(&aid, &settlements);
                }
                let settled_subs = s
                    .settle_running_provider_subagents_for_agent(
                        &aid,
                        orbit_protocol::ProviderSubagentStatus::Failed,
                    )
                    .unwrap_or_default();
                let current = s
                    .get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                if !matches!(current.status, AgentStatus::Idle)
                    && let Ok(ev) = s.append_timeline_event(
                        &aid,
                        epoch,
                        None,
                        TimelinePayload::StatusChanged {
                            status: AgentStatus::Idle,
                        },
                    )
                {
                    events.push(ev);
                }
                let _ = s.set_agent_attention(&aid, AttentionState::None);
                if let Ok(notice_ev) = s.append_timeline_event(
                    &aid,
                    epoch,
                    None,
                    TimelinePayload::Notice {
                        level: "info".into(),
                        message: "Restarted session runtime. Ready for your next message."
                            .to_string(),
                    },
                ) {
                    events.push(notice_ev);
                }
                let updated = s
                    .get_agent(&aid)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid}` not found"))?;
                Ok((updated, events, settled_subs))
            })
            .await?;

        for ev in emitted_events {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::TimelineLive(ev.into()));
        }
        for sub in settled_subs {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ProviderSubagentUpdated(sub));
        }
        let parent_id = updated.parent_agent_id.clone();
        let ws_id = updated.workspace_id.clone();
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(updated.clone()));
        if let Some(timers) = self.conditional_timers().await {
            if let Some(ref pid) = parent_id {
                let all_settled = self.are_all_subagents_settled_async(pid).await;
                timers.notify_subagent_settled(pid, all_settled).await;
            }
            timers.notify_workspace_peer_settled(&ws_id, agent_id).await;
        }
        if let Some(ref pid) = parent_id {
            self.notify_ancestors_async_dependency_settled(pid).await;
        }
        Ok(updated)
    }

    pub async fn kill_agent(&self, agent_id: &str) -> anyhow::Result<()> {
        self.cancel_deferred_finish(agent_id);
        self.sync_async_work_cache(agent_id, false, None);
        self.subagent_scheduler.release_slot(agent_id);
        let _ = self
            .stop_and_wait_driver_with_cleanup(agent_id, PendingGateCleanup::ResolveInTimeline)
            .await;
        let aid = agent_id.to_string();
        let updated_opt = self
            .try_store(move |s| -> anyhow::Result<Option<AgentSummary>> {
                s.update_agent_status(&aid, &AgentStatus::Closed)?;
                s.set_agent_attention(&aid, AttentionState::None)?;
                Ok(s.get_agent(&aid).ok().flatten())
            })
            .await?;
        if let Some(updated) = updated_opt {
            let parent_id = updated.parent_agent_id.clone();
            let ws_id = updated.workspace_id.clone();
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
            if let Some(timers) = self.conditional_timers().await {
                if let Some(ref pid) = parent_id {
                    let all_settled = self.are_all_subagents_settled_async(pid).await;
                    timers.notify_subagent_settled(pid, all_settled).await;
                }
                timers.notify_workspace_peer_settled(&ws_id, agent_id).await;
            }
            if let Some(ref pid) = parent_id {
                self.notify_ancestors_async_dependency_settled(pid).await;
            }
            self.auto_resolve_stale_workspace_conflicts(&ws_id, "Conflicting peer closed")
                .await;
            self.reconcile_workspace_watch(&ws_id).await;
        }
        Ok(())
    }

    pub async fn delete_agent(self: &Arc<Self>, agent_id: &str) -> anyhow::Result<()> {
        let aid_get = agent_id.to_string();
        let (existing, local_children) = self
            .try_store(move |s| {
                let ag = s.get_agent(&aid_get)?;
                let children = s.list_child_agents(&aid_get).unwrap_or_default();
                Ok::<_, orbit_store::StoreError>((ag, children))
            })
            .await
            .unwrap_or((None, Vec::new()));
        let prev_parent_id = existing.as_ref().and_then(|a| a.parent_agent_id.clone());
        let prev_ws_id = existing.map(|a| a.workspace_id);
        let _ = self.kill_agent(agent_id).await;
        // Mirror `archive_agent`: cascade-archive same-workspace non-open-tab local managed
        // subagents before deleting the parent so they never linger as orphaned awaiting workers.
        for child in local_children {
            let cross_ws = prev_ws_id
                .as_deref()
                .is_some_and(|pws| pws != child.workspace_id);
            let has_open_tab = child
                .labels
                .iter()
                .any(|(k, v)| k.starts_with("orbit.open_tab.") && v == "true");
            if !cross_ws && !has_open_tab {
                let _ = self.archive_agent(&child.agent_id).await;
            }
        }
        if let Some(timers) = self.conditional_timers().await {
            timers.cancel_all_for_agent(agent_id, "Agent deleted").await;
        }
        let aid_del = agent_id.to_string();
        let removed_hbs = self
            .try_store(move |s| -> anyhow::Result<Vec<String>> {
                let _ = s.delete_conditional_timers_for_agent(&aid_del);
                let hbs = s.delete_heartbeats_for_agent(&aid_del).unwrap_or_default();
                s.delete_agent(&aid_del)?;
                Ok(hbs)
            })
            .await?;
        for hb_id in removed_hbs {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::ScheduleDeleted(hb_id));
        }
        self.cancel_deferred_finish(agent_id);
        self.sync_async_work_cache(agent_id, false, None);
        if let Some(ref parent_id) = prev_parent_id {
            if let Some(timers) = self.conditional_timers().await {
                let all_settled = self.are_all_subagents_settled_async(parent_id).await;
                timers.notify_subagent_settled(parent_id, all_settled).await;
            }
            self.notify_ancestors_async_dependency_settled(parent_id)
                .await;
        }
        if let Some(ref ws_id) = prev_ws_id
            && let Some(timers) = self.conditional_timers().await
        {
            timers.notify_workspace_peer_settled(ws_id, agent_id).await;
        }
        // Atomically drop ALL 19 consolidated per-agent runtime fields via `AgentSlots::remove`
        // AND purge every remaining per-agent/pair map so deleting an agent leaks zero memory.
        self.slots.remove(agent_id);
        self.prompt_finalize_locks
            .remove_matching(|(aid, _)| aid == agent_id);
        self.guardian_auto_resolved_requests
            .write()
            .await
            .retain(|(aid, _)| aid != agent_id);
        self.post_tool_hook_dispatched
            .write()
            .await
            .retain(|(aid, _)| aid != agent_id);
        self.pre_tool_hook_evaluated
            .write()
            .await
            .retain(|(aid, _, _), _| aid != agent_id);
        self.pending_permissions
            .write()
            .await
            .retain(|(aid, _), _| aid != agent_id);
        self.pending_permission_routes
            .write()
            .await
            .retain(|(aid, _), _| aid != agent_id);
        self.in_flight_plan_approvals
            .write()
            .await
            .retain(|(aid, _), _| aid != agent_id);
        self.delivered_plan_approvals
            .write()
            .await
            .retain(|(aid, _), _| aid != agent_id);
        self.delivered_permission_decisions
            .write()
            .await
            .retain(|(aid, _), _| aid != agent_id);
        self.pending_questions.write().await.remove(agent_id);
        self.evaluating_permissions
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .retain(|(aid, _)| aid != agent_id);
        self.live_composer_drafts
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove_agent(agent_id);
        let spill_files_to_remove = {
            let mut tracker = self.unfinalized_prompts.write().await;
            tracker.remove_agent(agent_id)
        };
        for p in spill_files_to_remove {
            let _ = tokio::fs::remove_file(&p).await;
        }
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentDeleted(agent_id.to_string()));
        if let Some(ref ws_id) = prev_ws_id {
            self.reconcile_workspace_watch(ws_id).await;
        }
        Ok(())
    }

    pub async fn mark_agent_read(
        &self,
        agent_id: &str,
        seen_seq: Option<u64>,
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        let self_host_id = self.host_id.clone();
        if let Some((mut updated, changed, has_pending_in_store, waiting_in_store)) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let Some((updated, changed)) =
                    s.mark_agent_read_seq_with_changed(&aid, seen_seq)?
                else {
                    return Ok(None);
                };
                let (pending, waiting_on) = if updated.archived_at.is_some()
                    || matches!(
                        updated.status,
                        AgentStatus::Closed | AgentStatus::Error { .. }
                    ) {
                    (false, None)
                } else {
                    let work = Self::compute_pending_async_work_in_store_for_host(
                        s,
                        &aid,
                        &updated.status,
                        None,
                        Some(&self_host_id),
                    );
                    (work.any(), work.waiting_on())
                };
                Ok(Some((updated, changed, pending, waiting_on)))
            })
            .await?
        {
            // Only cancel deferred finish when all async work has already drained (e.g. during the
            // handoff grace window). If subagents/timers are still running, preserve deferred intent
            // so switching away and returning later still surfaces completion once background work ends.
            if updated.read_seq >= updated.latest_seq && !has_pending_in_store {
                self.cancel_deferred_finish(agent_id);
            }
            let effective_pending = has_pending_in_store || self.is_in_deferred_grace(agent_id);
            self.sync_async_work_cache(agent_id, effective_pending, waiting_in_store);
            if changed {
                updated.has_pending_async_work = effective_pending;
                updated.waiting_on = waiting_in_store;
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(updated));
            }
        }
        Ok(())
    }

    pub async fn mark_agent_unread(&self, agent_id: &str) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        if let Some(mut updated) = self.try_store(move |s| s.mark_agent_unread(&aid)).await? {
            updated.has_pending_async_work = self.cached_has_pending_async_work(&updated);
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    pub async fn set_agent_pinned(
        &self,
        agent_id: &str,
        pinned: bool,
        pinned_order: Option<i64>,
    ) -> anyhow::Result<()> {
        let aid = agent_id.to_string();
        if let Some(updated) = self
            .try_store(move |s| s.set_agent_pinned(&aid, pinned, pinned_order))
            .await?
        {
            let _ = self
                .broadcast_tx
                .send(DaemonBroadcast::AgentUpdated(updated));
        }
        Ok(())
    }

    // --- Host-Authoritative Multi-Device Sync (Projects & Order) ---

    /// Preview file-level changes and external conflicts before rewinding an agent session.
    /// Strictly read-only: never stops the driver, mutates SQLite, or writes workspace files.
    pub async fn preview_rewind_agent(
        &self,
        agent_id: &str,
        to_seq: u64,
    ) -> anyhow::Result<RewindPreviewOutcome> {
        if to_seq == 0 {
            anyhow::bail!("invalid rewind target sequence");
        }
        let aid_get = agent_id.to_string();
        let existing = self
            .try_store(move |s| -> anyhow::Result<AgentSummary> {
                s.get_agent(&aid_get)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid_get}` not found"))
            })
            .await?;

        let cwd_path = PathBuf::from(&existing.cwd);
        let existing_cwd = existing.cwd.clone();
        let aid_cp = agent_id.to_string();
        let (checkpoint_oid, from_events, shared_cwd_peer_handles, active_child_subagent_count) =
            self.try_store(move |s| -> anyhow::Result<_> {
                let cp = s.get_turn_checkpoint(&aid_cp, to_seq)?;
                let evs = s.fetch_timeline_from(&aid_cp, to_seq).unwrap_or_default();
                let cutoff_ms = evs.first().map(|ev| ev.timestamp.timestamp_millis());
                let all_agents = s.list_agents(None).unwrap_or_default();
                let mut peers = Vec::new();
                let mut child_count = 0u32;
                for ag in all_agents {
                    if ag.agent_id == aid_cp
                        || ag.archived_at.is_some()
                        || matches!(ag.status, AgentStatus::Closed)
                    {
                        continue;
                    }
                    if ag.parent_agent_id.as_deref() == Some(aid_cp.as_str())
                        && cutoff_ms.is_some_and(|cut| ag.created_at.timestamp_millis() >= cut)
                    {
                        child_count = child_count.saturating_add(1);
                    }
                    if !existing_cwd.trim().is_empty()
                        && ag.cwd == existing_cwd
                        && ag.parent_agent_id.as_deref() != Some(aid_cp.as_str())
                    {
                        let label =
                            ag.handle
                                .filter(|h| !h.trim().is_empty())
                                .unwrap_or_else(|| {
                                    if ag.title.trim().is_empty() {
                                        ag.agent_id.clone()
                                    } else {
                                        ag.title.clone()
                                    }
                                });
                        peers.push(label);
                    }
                }
                Ok((cp, evs, peers, child_count))
            })
            .await?;

        let shell_command_count: u32 = from_events
            .iter()
            .filter(|ev| {
                matches!(
                    &ev.payload,
                    TimelinePayload::ToolCall {
                        detail: ToolCallDetail::Shell { .. },
                        ..
                    }
                )
            })
            .count() as u32;

        let warnings = orbit_protocol::RewindSafetyWarnings {
            shared_cwd_peer_handles,
            shell_command_count,
            active_child_subagent_count,
        };
        let safety_warnings = (!warnings.is_empty()).then_some(warnings);

        let recorded_edits: Vec<(String, String)> = from_events
            .iter()
            .filter_map(|ev| match &ev.payload {
                TimelinePayload::ToolCall {
                    status: ToolCallStatus::Completed,
                    detail:
                        ToolCallDetail::FileEdit {
                            path,
                            unified_diff: Some(diff),
                        },
                    ..
                } if !diff.trim().is_empty() => Some((path.clone(), diff.clone())),
                _ => None,
            })
            .collect();

        if let Some(tree_oid) = checkpoint_oid {
            match preview_git_tree_snapshot_restore(&cwd_path, &tree_oid, &recorded_edits).await {
                Ok((files, external_conflicts)) => {
                    return Ok(RewindPreviewOutcome {
                        agent_id: agent_id.to_string(),
                        to_seq,
                        checkpoint_kind: orbit_protocol::RewindCheckpointKind::GitTree,
                        files,
                        external_conflicts,
                        safety_warnings,
                    });
                }
                Err(_) if !recorded_edits.is_empty() => {
                    let (files, external_conflicts) =
                        preview_file_edit_diffs_restore(&cwd_path, &recorded_edits).await;
                    return Ok(RewindPreviewOutcome {
                        agent_id: agent_id.to_string(),
                        to_seq,
                        checkpoint_kind: orbit_protocol::RewindCheckpointKind::RecordedDiffs,
                        files,
                        external_conflicts,
                        safety_warnings,
                    });
                }
                Err(_) => {
                    return Ok(RewindPreviewOutcome {
                        agent_id: agent_id.to_string(),
                        to_seq,
                        checkpoint_kind: orbit_protocol::RewindCheckpointKind::None,
                        files: Vec::new(),
                        external_conflicts: Vec::new(),
                        safety_warnings,
                    });
                }
            }
        }

        if !recorded_edits.is_empty() {
            let (files, external_conflicts) =
                preview_file_edit_diffs_restore(&cwd_path, &recorded_edits).await;
            return Ok(RewindPreviewOutcome {
                agent_id: agent_id.to_string(),
                to_seq,
                checkpoint_kind: orbit_protocol::RewindCheckpointKind::RecordedDiffs,
                files,
                external_conflicts,
                safety_warnings,
            });
        }

        Ok(RewindPreviewOutcome {
            agent_id: agent_id.to_string(),
            to_seq,
            checkpoint_kind: orbit_protocol::RewindCheckpointKind::None,
            files: Vec::new(),
            external_conflicts: Vec::new(),
            safety_warnings,
        })
    }

    /// Rewind an agent to strictly before `to_before_seq`:
    /// 1. Increments the agent's lifecycle generation, gracefully stops any live provider driver,
    ///    and awaits its shutdown/ingestion drain before touching workspace files or SQLite.
    /// 2. Optionally restores workspace files via the pre-turn Git tree snapshot (or falls back
    ///    to reverse-applying recorded `FileEdit` unified diffs for pre-checkpoint turns).
    /// 3. Atomically truncates SQLite `timeline_events` & `turn_checkpoints`, increments
    ///    `timeline_epoch`, clears `persistence_ref`, and broadcasts `DaemonBroadcast::AgentRewound`
    ///    to all other connected clients.
    pub async fn rewind_agent(
        &self,
        agent_id: &str,
        to_before_seq: u64,
        restore_files: bool,
        restore_paths: Option<Vec<String>>,
        origin_session_id: Uuid,
    ) -> anyhow::Result<RewindAgentOutcome> {
        if to_before_seq == 0 {
            anyhow::bail!("invalid rewind target sequence");
        }
        let aid_get = agent_id.to_string();
        let existing = self
            .try_store(move |s| -> anyhow::Result<AgentSummary> {
                s.get_agent(&aid_get)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid_get}` not found"))
            })
            .await?;

        let _ = self.stop_and_wait_driver(agent_id).await;

        // Stop any live child subagents spawned in the rewound sequence range and cancel any
        // active/paused GoalRunRecord started at or after the rewound turn cutoff so orphaned
        // children or zombie goals never continue mutating files or nudging the rewound session.
        let aid_cleanup = agent_id.to_string();
        let (children_to_stop, goal_id_to_cancel) = self
            .try_store(move |s| -> anyhow::Result<_> {
                let evs = s
                    .fetch_timeline_from(&aid_cleanup, to_before_seq)
                    .unwrap_or_default();
                let Some(cutoff_ms) = evs.first().map(|ev| ev.timestamp.timestamp_millis()) else {
                    return Ok((Vec::new(), None));
                };
                let cutoff_u64 = u64::try_from(cutoff_ms.max(0)).unwrap_or(0);
                let child_ids: Vec<String> = s
                    .list_agents(None)
                    .unwrap_or_default()
                    .into_iter()
                    .filter(|ag| {
                        ag.parent_agent_id.as_deref() == Some(aid_cleanup.as_str())
                            && ag.archived_at.is_none()
                            && !matches!(ag.status, AgentStatus::Closed)
                            && ag.created_at.timestamp_millis() >= cutoff_ms
                    })
                    .map(|ag| ag.agent_id)
                    .collect();
                let eligible_goal_id = s
                    .get_active_goal_for_agent(&aid_cleanup)
                    .ok()
                    .flatten()
                    .and_then(|(active_goal, _)| {
                        (active_goal.started_at_ms >= cutoff_u64).then_some(active_goal.goal_id)
                    });
                Ok((child_ids, eligible_goal_id))
            })
            .await?;

        for child_id in children_to_stop {
            let _ = self.stop_and_wait_driver(&child_id).await;
            let cid_close = child_id.clone();
            if let Ok(Some(closed_child)) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let _ = s.update_agent_status(&cid_close, &AgentStatus::Closed);
                    Ok(s.get_agent(&cid_close)?)
                })
                .await
            {
                let _ = self
                    .broadcast_tx
                    .send(DaemonBroadcast::AgentUpdated(closed_child));
            }
        }
        if let Some(goal_id) = goal_id_to_cancel {
            if let Some(goals_engine) = self.goals().await {
                let _ = goals_engine.cancel_goal_for_rewind(&goal_id).await;
            } else if let Ok(Some(cg)) = self
                .try_store(
                    move |s| -> anyhow::Result<Option<orbit_protocol::GoalRunRecord>> {
                        let Some((mut active_goal, failure_hash)) = s.get_goal_run(&goal_id)?
                        else {
                            return Ok(None);
                        };
                        if active_goal.status.is_terminal() {
                            return Ok(None);
                        }
                        let now_ms = chrono::Utc::now().timestamp_millis().max(0) as u64;
                        active_goal.status = orbit_protocol::GoalStatus::Canceled;
                        active_goal.paused_by_user = false;
                        active_goal.pause_reason = Some("Canceled by session rewind".to_string());
                        active_goal.finished_at_ms = Some(now_ms);
                        active_goal.updated_at_ms = now_ms;
                        s.upsert_goal_run(&active_goal, failure_hash.as_deref())?;
                        Ok(Some(active_goal))
                    },
                )
                .await
            {
                let _ = self.broadcast_tx.send(DaemonBroadcast::GoalRunEvent(cg));
            }
        }

        let mut restored_files: u32 = 0;
        let mut notice: Option<String> = None;

        if restore_files {
            let cwd_path = PathBuf::from(&existing.cwd);
            let aid_cp = agent_id.to_string();
            let (checkpoint_oid, from_events) = self
                .try_store(move |s| -> anyhow::Result<_> {
                    let cp = s.get_turn_checkpoint(&aid_cp, to_before_seq)?;
                    let evs = s
                        .fetch_timeline_from(&aid_cp, to_before_seq)
                        .unwrap_or_default();
                    Ok((cp, evs))
                })
                .await?;
            let fallback_edits: Vec<(String, String)> = from_events
                .iter()
                .filter_map(|ev| match &ev.payload {
                    TimelinePayload::ToolCall {
                        status: ToolCallStatus::Completed,
                        detail:
                            ToolCallDetail::FileEdit {
                                path,
                                unified_diff: Some(diff),
                            },
                        ..
                    } if !diff.trim().is_empty() => Some((path.clone(), diff.clone())),
                    _ => None,
                })
                .collect();

            if let Some(tree_oid) = checkpoint_oid {
                match restore_git_tree_snapshot_filtered(
                    &cwd_path,
                    &tree_oid,
                    restore_paths.as_deref(),
                )
                .await
                {
                    Ok(count) => {
                        restored_files = count;
                    }
                    Err(err) if err.to_string().contains("path traversal guard") => {
                        return Err(err);
                    }
                    Err(err) => {
                        if !fallback_edits.is_empty() {
                            restored_files = reverse_apply_file_edit_diffs_filtered(
                                &cwd_path,
                                &fallback_edits,
                                restore_paths.as_deref(),
                            )
                            .await?;
                            notice = Some(format!(
                                "Checkpoint unavailable ({err}); reverted {restored_files} file(s) from recorded diffs."
                            ));
                        } else {
                            notice = Some(format!(
                                "Conversation rewound, but workspace checkpoint could not be restored: {err}"
                            ));
                        }
                    }
                }
            } else if !fallback_edits.is_empty() {
                let expected_paths: std::collections::HashSet<&str> =
                    fallback_edits.iter().map(|(p, _)| p.as_str()).collect();
                restored_files = reverse_apply_file_edit_diffs_filtered(
                    &cwd_path,
                    &fallback_edits,
                    restore_paths.as_deref(),
                )
                .await?;
                let expected_count = restore_paths
                    .as_ref()
                    .map(Vec::len)
                    .unwrap_or(expected_paths.len());
                if (restored_files as usize) < expected_count {
                    notice = Some(format!(
                        "Reverted {restored_files} of {expected_count} edited file(s) from recorded diffs (some files changed externally)."
                    ));
                }
            } else {
                notice = Some(
                    "Conversation rewound. No pre-turn file checkpoint was recorded for this earlier turn."
                        .into(),
                );
            }
        }

        let aid_rw = agent_id.to_string();
        let mut rewound = self
            .try_store(move |s| -> anyhow::Result<_> {
                let mut res = s
                    .rewind_agent_timeline(&aid_rw, to_before_seq)?
                    .ok_or_else(|| anyhow::anyhow!("agent `{aid_rw}` not found"))?;
                if matches!(res.agent.mode, SessionMode::Plan)
                    && res
                        .agent
                        .labels
                        .get(orbit_protocol::LABEL_PLAN_FROM_SLASH)
                        .map(String::as_str)
                        == Some("1")
                {
                    let still_has_plan_turn = res.events.iter().any(|ev| {
                        matches!(
                            &ev.payload,
                            TimelinePayload::UserPrompt { badges, .. }
                                if orbit_protocol::badges_require_plan_mode(badges)
                        )
                    });
                    if !still_has_plan_turn {
                        let restored_mode = res
                            .agent
                            .labels
                            .get(orbit_protocol::LABEL_PRE_PLAN_MODE)
                            .and_then(|raw| serde_json::from_str::<SessionMode>(raw).ok())
                            .filter(|m| !matches!(m, SessionMode::Plan))
                            .unwrap_or(SessionMode::Default);
                        let _ = s.update_agent_mode(&aid_rw, &restored_mode);
                        if let Ok(Some(updated_ag)) =
                            s.set_agent_pre_plan_state(&aid_rw, None, Some(false))
                        {
                            res.agent = updated_ag;
                        }
                    }
                }
                Ok(res)
            })
            .await?;
        if !matches!(rewound.agent.mode, SessionMode::Plan) {
            self.slots.with_existing_state_mut(agent_id, |st| {
                st.pre_plan_mode = None;
            });
        }
        let _ = &mut rewound;

        let outcome = RewindAgentOutcome {
            agent: rewound.agent.clone(),
            to_before_seq,
            events: rewound.events,
            restored_files,
            restored_prompt: rewound.restored_prompt,
            notice,
        };

        let _ = self.broadcast_tx.send(DaemonBroadcast::AgentRewound {
            origin_session_id,
            outcome: outcome.clone(),
        });
        let _ = self
            .broadcast_tx
            .send(DaemonBroadcast::AgentUpdated(rewound.agent));
        self.reconcile_workspace_watch(&outcome.agent.workspace_id)
            .await;

        Ok(outcome)
    }
}

/// Returns true when a live Hermes ACP `session/set_model` rejection indicates a stale runtime
/// (e.g., pre-upgrade Python code skew, dropped gateway session `not_found`, or generic `-32603`
/// internal error) that can be safely healed on an idle session by retiring the stale shim so the
/// next turn boots fresh on the newly requested model. Explicit user/request rejections
/// (`session_busy`, `model_resolution_failed`, `model_switch_cancelled`, `-32602` invalid params)
/// are never recycled.
pub(crate) fn is_recoverable_stale_hermes_config_error(error_msg: &str) -> bool {
    let lower = error_msg.to_ascii_lowercase();
    if lower.contains("session is busy")
        || lower.contains("session_busy")
        || lower.contains("model_resolution_failed")
        || lower.contains("model_switch_cancelled")
        || lower.contains("invalid_params")
        || lower.contains("invalid params")
        || lower.contains("(-32602)")
    {
        return false;
    }
    lower.contains("(-32603)")
        || lower.contains("internal error")
        || lower.contains("not_found")
        || lower.contains("profile_mismatch")
        || lower.contains("gateway disconnected")
        || lower.contains("importerror")
        || lower.contains("modulenotfounderror")
        || lower.contains("attributeerror")
}

#[cfg(test)]
mod hermes_config_recovery_tests {
    use super::is_recoverable_stale_hermes_config_error;

    #[test]
    fn classifies_stale_hermes_internal_errors_without_masking_model_rejections() {
        assert!(is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32603): Internal error"
        ));
        assert!(is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32603): Internal error: not_found"
        ));
        assert!(is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32603): Internal error: ImportError: cannot import name"
        ));
        assert!(!is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32603): Internal error: model_resolution_failed"
        ));
        assert!(!is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32603): Session is busy; switch models while the session is idle"
        ));
        assert!(!is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32603): Internal error: model_switch_cancelled"
        ));
        assert!(!is_recoverable_stale_hermes_config_error(
            "session/set_model rejected (-32602): Invalid params: unknown model"
        ));
    }
}
