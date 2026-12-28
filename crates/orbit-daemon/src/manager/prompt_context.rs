//! Assemble handoff, path rules, memory, and workspace context for prompts.

use super::*;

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
        let mut last_assistant_entry_idx: Option<usize> = None;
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
                    last_assistant_entry_idx = None;
                }
                TimelinePayload::AssistantMessage {
                    text, streaming, ..
                } => {
                    let trimmed = text.trim();
                    if !trimmed.is_empty() {
                        last_assistant_entry_idx = Some(entries.len());
                        if streaming {
                            entries
                                .push(format!("Assistant (interrupted partial output): {trimmed}"));
                        } else {
                            entries.push(format!("Assistant: {trimmed}"));
                        }
                    }
                }
                TimelinePayload::Notice { message, .. }
                    if message.starts_with("Interrupted current turn and switched") =>
                {
                    if let Some(idx) = last_assistant_entry_idx.take()
                        && let Some(entry) = entries.get_mut(idx)
                        && let Some(rest) = entry.strip_prefix("Assistant: ")
                    {
                        *entry = format!("Assistant (interrupted partial output): {rest}");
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
        if prompt.trim_start().starts_with("<WORKSPACE_RULES>")
            || orbit_protocol::is_compaction_command(&prompt, badges)
        {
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
        if orbit_protocol::is_compaction_command(&prompt, &[]) {
            return prompt;
        }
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
        if orbit_protocol::is_compaction_command(&prompt, &[]) {
            return prompt;
        }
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
        if orbit_protocol::is_compaction_command(&prompt, &[]) {
            return prompt;
        }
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
}
