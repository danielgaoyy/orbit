//! Agent creation, HITL gates, rewind/fork, and side questions.

use super::*;

fn infer_project_cwd_from_managed_skills(
    skills: &[orbit_protocol::ManagedSkillRecord],
) -> Option<String> {
    for sk in skills {
        let p = sk.path.replace('\\', "/");
        for marker in [
            "/.orbit/",
            "/.claude/",
            "/.cursor/",
            "/.windsurf/",
            "/.github/",
            "/.opencode/",
            "/.agents/",
        ] {
            if let Some((prefix, _)) = p.split_once(marker)
                && !prefix.trim().is_empty()
            {
                return Some(prefix.to_string());
            }
        }
    }
    None
}

fn project_mcp_matches_cwd(source_path: &str, active_cwd: Option<&str>) -> bool {
    let Some(raw_cwd) = active_cwd
        .map(str::trim)
        .filter(|c| !c.is_empty() && *c != "~")
    else {
        return false;
    };
    let norm_source = source_path.trim().replace('\\', "/");
    let Some(parent_dir) = std::path::Path::new(&norm_source)
        .parent()
        .and_then(|p| p.to_str())
        .map(|s| s.trim_end_matches('/'))
        .filter(|s| !s.is_empty())
    else {
        return false;
    };
    let norm_cwd = raw_cwd.replace('\\', "/");
    let norm_cwd = norm_cwd.trim_end_matches('/');
    norm_cwd == parent_dir
        || norm_cwd
            .strip_prefix(parent_dir)
            .is_some_and(|rest| rest.starts_with('/'))
}

fn collect_cached_mcp_prompts(
    servers: &[orbit_protocol::ExternalMcpServerRecord],
    active_cwd: Option<&str>,
) -> Vec<crate::composer::RuntimeMcpPromptInput> {
    let mut out = Vec::new();
    for srv in servers {
        if !srv.enabled {
            continue;
        }
        if srv.scope == orbit_protocol::McpServerScope::ProjectDotMcp
            && !project_mcp_matches_cwd(&srv.source_path, active_cwd)
        {
            continue;
        }
        let Some(ref probe) = srv.last_probe else {
            continue;
        };
        if !probe.ok {
            continue;
        }
        for p in &probe.prompts {
            let pname = p.name.trim();
            if pname.is_empty() {
                continue;
            }
            out.push(crate::composer::RuntimeMcpPromptInput {
                server_name: srv.name.clone(),
                prompt_name: pname.to_string(),
                description: p.description.clone(),
                argument_hint: p.argument_hint.clone(),
            });
        }
    }
    out
}

fn collect_cached_provider_commands(
    h: &HostMemoryState,
    provider: Option<ProviderKind>,
    active_agent_id: Option<&str>,
    acp_agent_id: Option<&str>,
) -> Vec<crate::composer::RuntimeProviderCommandInput> {
    let target_agent_id = active_agent_id.map(str::trim).filter(|s| !s.is_empty());
    let mut target_acp_id = acp_agent_id.map(str::trim).filter(|s| !s.is_empty());
    if target_acp_id.is_none()
        && let Some(aid) = target_agent_id
        && let Some(ag) = h.agents.get(aid)
    {
        target_acp_id = ag
            .acp_agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
    }
    let inferred_single_acp: Option<&str> = if provider == Some(ProviderKind::Acp)
        && target_agent_id.is_none()
        && target_acp_id.is_none()
    {
        let mut distinct = HashSet::new();
        for ag in h.agents.values() {
            if ag.archived_at.is_none() && ag.provider == ProviderKind::Acp {
                distinct.insert(ag.acp_agent_id.as_deref().unwrap_or(""));
            }
        }
        if distinct.len() == 1 {
            distinct.into_iter().next().filter(|s| !s.is_empty())
        } else {
            return Vec::new();
        }
    } else {
        None
    };
    let effective_acp_id = target_acp_id.or(inferred_single_acp);

    let mut candidates: Vec<&AgentSummary> = h
        .agents
        .values()
        .filter(|ag| {
            if ag.archived_at.is_some() {
                return false;
            }
            if let Some(target_prov) = provider
                && ag.provider != target_prov
            {
                return false;
            }
            if provider == Some(ProviderKind::Acp) {
                if let Some(expected_acp) = effective_acp_id {
                    return ag.acp_agent_id.as_deref() == Some(expected_acp);
                }
                if let Some(aid) = target_agent_id {
                    return ag.agent_id == aid;
                }
                return false;
            }
            true
        })
        .collect();

    candidates.sort_by(|a, b| {
        let a_exact = Some(a.agent_id.as_str()) == target_agent_id;
        let b_exact = Some(b.agent_id.as_str()) == target_agent_id;
        b_exact
            .cmp(&a_exact)
            .then_with(|| b.updated_at.cmp(&a.updated_at))
            .then_with(|| a.agent_id.cmp(&b.agent_id))
    });

    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for ag in candidates {
        let Some(raw) = ag.labels.get(orbit_protocol::LABEL_PROVIDER_SLASH_COMMANDS) else {
            continue;
        };
        let Ok(cmds) = serde_json::from_str::<Vec<orbit_protocol::ProviderSlashCommand>>(raw)
        else {
            continue;
        };
        for cmd in cmds {
            let clean = cmd.name.trim().trim_start_matches('/').trim();
            if clean.is_empty() || !seen.insert(clean.to_ascii_lowercase()) {
                continue;
            }
            out.push(crate::composer::RuntimeProviderCommandInput {
                name: clean.to_string(),
                description: cmd.description,
                argument_hint: cmd.argument_hint,
            });
        }
    }
    out
}

impl OrbitAppCore {
    pub fn create_session(self: &Arc<Self>, req: crate::contract::CreateSessionRequest) -> String {
        self.create_agent_with_config(CreateAgentRequest {
            host_id: &req.host_id,
            cwd: &req.cwd,
            extra_dirs: req.extra_dirs,
            provider: req.provider,
            acp_agent_id: req.acp_agent_id,
            model: req.model,
            effort: req.effort,
            fast_mode: req.fast_mode,
            mode: req.mode,
            initial_prompt: &req.initial_prompt,
            initial_display_prompt: req.initial_display_prompt,
            initial_badges: req.initial_badges,
            worktree_branch: req.worktree_branch.as_deref(),
            workspace_id: req.workspace_id.as_deref(),
            handle: req.handle,
            auto_cluster: req.auto_cluster,
            account_slot_id: req.account_slot_id,
            command_invocation: req.command_invocation,
        })
    }

    pub fn resolve_model_selection(
        &self,
        req: &crate::contract::ModelSelectionRequest,
    ) -> crate::catalog::ResolvedModelSelectionView {
        if let Some(hid) = req.host_id.as_deref()
            && let Ok(guard) = self.hosts.read()
            && let Some(host_state) = guard.get(hid)
        {
            let cached = host_state.cached_effective_provider_catalogs.clone();
            if let Some(eff) = cached {
                drop(guard);
                return crate::catalog::resolve_model_selection(
                    &eff,
                    req.provider,
                    req.desired_model.as_deref(),
                    req.desired_effort,
                );
            }
            if host_state.provider_catalogs.is_empty() {
                drop(guard);
                return crate::catalog::resolve_model_selection(
                    crate::app_core::default_effective_provider_catalogs(),
                    req.provider,
                    req.desired_model.as_deref(),
                    req.desired_effort,
                );
            }
            let live_catalogs = host_state.provider_catalogs.clone();
            drop(guard);
            let effective = crate::catalog::effective_provider_catalogs(&live_catalogs);
            return crate::catalog::resolve_model_selection(
                &effective,
                req.provider,
                req.desired_model.as_deref(),
                req.desired_effort,
            );
        }
        crate::catalog::resolve_model_selection(
            crate::app_core::default_effective_provider_catalogs(),
            req.provider,
            req.desired_model.as_deref(),
            req.desired_effort,
        )
    }

    pub fn slash_commands(
        &self,
        platform: crate::composer::ClientPlatform,
        query: Option<&str>,
    ) -> Vec<crate::composer::SlashCommandView> {
        match query {
            Some(q) if !q.trim().is_empty() => crate::composer::filter_slash_commands(q, platform),
            _ => crate::composer::slash_commands(platform),
        }
    }

    pub fn compose_prompt_for_host(
        &self,
        req: &crate::composer::ComposePromptRequest,
    ) -> crate::composer::ComposedPromptView {
        // All implicit diff references in one prompt share the same host snapshot.
        let fallback_diff = std::cell::LazyCell::new(|| {
            let hid = req.host_id.as_deref().filter(|id| !id.is_empty())?;
            let cwd = req.cwd.as_deref().filter(|cwd| !cwd.trim().is_empty())?;
            Some(self.git_review(hid, cwd, None).raw_diff)
        });
        crate::composer::compose_prompt_with_diff(req, |_| fallback_diff.as_deref())
    }

    pub fn query_slash_commands(
        &self,
        mut req: crate::composer::CommandCatalogQuery,
    ) -> Vec<crate::composer::SlashCommandDescriptorView> {
        if let Some(hid) = req.host_id.as_deref().filter(|id| !id.is_empty())
            && let Ok(guard) = self.hosts.read()
            && let Some(h) = guard.get(hid)
        {
            req.supports_command_kernel_v2 |= h.supports_command_kernel_v2;
            if req.managed_skills.is_empty() && !h.managed_skills.is_empty() {
                req.managed_skills = h.managed_skills.clone();
            }
            let effective_cwd = req
                .cwd
                .clone()
                .or_else(|| {
                    req.agent_id
                        .as_deref()
                        .and_then(|aid| h.agents.get(aid))
                        .map(|ag| ag.cwd.clone())
                })
                .or_else(|| infer_project_cwd_from_managed_skills(&req.managed_skills));
            if req.mcp_prompts.is_empty() && !h.external_mcp_servers.is_empty() {
                req.mcp_prompts =
                    collect_cached_mcp_prompts(&h.external_mcp_servers, effective_cwd.as_deref());
            }
            if req.provider_commands.is_empty() {
                req.provider_commands = collect_cached_provider_commands(
                    h,
                    req.provider,
                    req.agent_id.as_deref(),
                    req.acp_agent_id.as_deref(),
                );
            }
        }
        crate::composer::query_slash_commands(&req)
    }

    pub fn resolve_slash_input(
        &self,
        mut req: crate::composer::ResolveSlashInputRequest,
    ) -> crate::composer::ResolvedSlashPlanView {
        if let Some(hid) = req.host_id.as_deref().filter(|id| !id.is_empty())
            && let Ok(guard) = self.hosts.read()
            && let Some(h) = guard.get(hid)
        {
            req.supports_command_kernel_v2 |= h.supports_command_kernel_v2;
            if req.managed_skills.is_empty() && !h.managed_skills.is_empty() {
                req.managed_skills = h.managed_skills.clone();
            }
            let effective_cwd = req
                .cwd
                .clone()
                .or_else(|| {
                    req.agent_id
                        .as_deref()
                        .and_then(|aid| h.agents.get(aid))
                        .map(|ag| ag.cwd.clone())
                })
                .or_else(|| infer_project_cwd_from_managed_skills(&req.managed_skills));
            if req.mcp_prompts.is_empty() && !h.external_mcp_servers.is_empty() {
                req.mcp_prompts =
                    collect_cached_mcp_prompts(&h.external_mcp_servers, effective_cwd.as_deref());
            }
            if req.provider_commands.is_empty() {
                req.provider_commands = collect_cached_provider_commands(
                    h,
                    req.provider,
                    req.agent_id.as_deref(),
                    req.acp_agent_id.as_deref(),
                );
            }
        }
        let fallback_diff = std::cell::LazyCell::new(|| {
            let hid = req.host_id.as_deref().filter(|id| !id.is_empty())?;
            let cwd = req.cwd.as_deref().filter(|cwd| !cwd.trim().is_empty())?;
            Some(self.git_review(hid, cwd, None).raw_diff)
        });
        crate::composer::command_kernel::resolve_slash_input_with_diff(&req, |_| {
            fallback_diff.as_deref()
        })
    }

    pub fn suggest_workspace_verify_command(&self, host_id: &str, cwd: &str) -> Option<String> {
        let files = self.workspace_files(host_id, cwd);
        crate::composer::command_kernel::suggest_verify_command_from_workspace_files(&files)
    }

    pub fn rank_mention_candidates(
        &self,
        req: &crate::contract::MentionRankRequest,
    ) -> Vec<crate::composer::MentionCandidateView> {
        let files = self.workspace_files(&req.host_id, &req.cwd);
        let (git_files, workspace_peers, path_rules) = self
            .hosts
            .read()
            .ok()
            .and_then(|g| {
                let h = g.get(&req.host_id)?;
                let norm_cwd = h.canonical_git_cwd(&req.cwd);
                let gfiles = h
                    .git_statuses
                    .get(&norm_cwd)
                    .or_else(|| h.git_statuses.get(&req.cwd))
                    .map(|st| {
                        st.files
                            .iter()
                            .map(|f| (f.path.clone(), f.status.clone()))
                            .collect::<Vec<_>>()
                    })
                    .unwrap_or_default();

                let target_ws_id = req.workspace_id.as_deref().or_else(|| {
                    req.active_agent_id
                        .as_deref()
                        .and_then(|aid| h.agents.get(aid).map(|a| a.workspace_id.as_str()))
                });
                let peers: Vec<crate::composer::WorkspacePeerMentionInput> = match target_ws_id {
                    Some(ws_id) if !ws_id.is_empty() => h
                        .agents
                        .values()
                        .filter(|a| {
                            a.workspace_id == ws_id
                                && a.archived_at.is_none()
                                && !a.background
                                && req.active_agent_id.as_deref() != Some(a.agent_id.as_str())
                        })
                        .filter_map(|a| {
                            let handle = a.handle.clone()?;
                            let card = agent_to_card_view(a, None);
                            Some(crate::composer::WorkspacePeerMentionInput {
                                handle,
                                title: a.title.clone(),
                                status_label: card.status_label,
                            })
                        })
                        .collect(),
                    _ => Vec::new(),
                };
                let rules: Vec<crate::composer::PathRuleMentionInput> = h
                    .path_rules_by_cwd
                    .get(&req.cwd)
                    .or_else(|| {
                        h.path_rules_by_cwd
                            .iter()
                            .find(|(k, _)| cwd_paths_equivalent(k, &req.cwd))
                            .map(|(_, v)| v)
                    })
                    .map(|list| {
                        list.iter()
                            .filter(|r| r.enabled)
                            .map(|r| crate::composer::PathRuleMentionInput {
                                name: r.name.clone(),
                                description: r.description.clone(),
                                relative_path: r.relative_path.clone(),
                                trigger_label: match r.trigger_mode {
                                    RuleTriggerMode::Always => "Always".into(),
                                    RuleTriggerMode::GlobAutoAttach => "Glob".into(),
                                    RuleTriggerMode::AgentDecided => "Agent".into(),
                                    RuleTriggerMode::Manual => "Manual".into(),
                                },
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                Some((gfiles, peers, rules))
            })
            .unwrap_or_default();

        crate::composer::rank_mention_candidates_with_peers_and_rules(
            &req.query,
            &files,
            &git_files,
            &workspace_peers,
            &path_rules,
            req.limit,
        )
    }

    pub fn build_side_question_context(
        &self,
        host_id: &str,
        agent_id: &str,
        max_chars: Option<usize>,
    ) -> String {
        let mut items: Vec<TimelineItemView> = Vec::new();
        let mut cwd = String::new();
        self.ensure_stage_fresh_and_read(host_id, agent_id, |agent, cached| {
            if let Some(a) = agent {
                cwd = a.cwd.clone();
            }
            if let Some(c) = cached {
                items = c.items.iter().map(|it| (**it).clone()).collect();
            }
        });

        let (branch_name, git_status) = if let Ok(guard) = self.hosts.read()
            && let Some(state) = guard.get(host_id)
        {
            let gs = if cwd.is_empty() {
                None
            } else {
                let norm_cwd = state.canonical_git_cwd(&cwd);
                state
                    .git_statuses
                    .get(&norm_cwd)
                    .or_else(|| state.git_statuses.get(&cwd))
            };
            let branch = if cwd.is_empty() {
                None
            } else {
                crate::sidebar::active_git_branch_from_state(
                    gs,
                    &state.workspaces,
                    &state.discovered_projects,
                    &cwd,
                )
            };
            (branch, gs.cloned())
        } else {
            (None, None)
        };

        let summary = crate::stage::build_side_question_context_summary(
            &cwd,
            branch_name.as_deref(),
            &items,
            git_status.as_ref(),
        );
        match max_chars {
            Some(limit) if summary.len() > limit => truncate_utf8_tail(&summary, limit),
            _ => summary,
        }
    }

    pub fn set_agent_pinned(&self, host_id: &str, agent_id: &str, pinned: bool) {
        if agent_id.is_empty() {
            return;
        }
        let next_order = if pinned {
            self.pin_order_seq.fetch_add(1, Ordering::SeqCst) as i64
        } else {
            0
        };
        let mut changed = false;
        let mut persist_pin = false;
        let now_ms = unix_ms_now() as i64;
        if let Ok(mut prefs) = self.thread_prefs.write() {
            let key = (host_id.to_string(), agent_id.to_string());
            let prev_pinned = prefs.get(&key).is_some_and(|p| p.is_pinned);
            if prev_pinned != pinned {
                changed = true;
                persist_pin = true;
                let entry = prefs.entry(key).or_insert_with(|| ClientThreadPref {
                    host_id: host_id.to_string(),
                    agent_id: agent_id.to_string(),
                    seen_seq: 0,
                    is_pinned: pinned,
                    pinned_order: next_order,
                    updated_at_ms: now_ms,
                });
                entry.is_pinned = pinned;
                entry.pinned_order = if pinned { next_order } else { 0 };
                entry.updated_at_ms = now_ms;
            }
        }
        if persist_pin {
            let _ = self
                .store
                .set_client_thread_pinned(host_id, agent_id, pinned, next_order, now_ms);
        }
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
            && ag.is_pinned != pinned
        {
            ag.is_pinned = pinned;
            ag.pinned_order = if pinned { next_order } else { 0 };
            changed = true;
        }
        if changed && !agent_id.starts_with("opt_") {
            self.dispatch_wire_or_queue(
                host_id,
                WireMessage::SetAgentPinned {
                    request_id: Uuid::new_v4(),
                    agent_id: agent_id.to_string(),
                    pinned,
                    pinned_order: pinned.then_some(next_order),
                },
            );
        }
        if changed {
            self.emit(|revision| CoreNotification::FleetChanged { revision });
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: host_id.to_string(),
            });
        }
    }

    /// Legacy FFI-compatible wrapper (`orbit-ffi-uniffi` & `orbit-ffi-ohos`).
    pub fn create_agent(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        provider: ProviderKind,
        mode: SessionMode,
        initial_prompt: &str,
        worktree_branch: Option<&str>,
    ) {
        let _ = self.create_agent_with_config(CreateAgentRequest {
            host_id,
            cwd,
            extra_dirs: Vec::new(),
            provider,
            acp_agent_id: None,
            model: None,
            effort: None,
            fast_mode: None,
            mode,
            initial_prompt,
            initial_display_prompt: None,
            initial_badges: Vec::new(),
            worktree_branch,
            workspace_id: None,
            handle: None,
            auto_cluster: None,
            account_slot_id: None,
            command_invocation: None,
        });
    }

    /// Full Paseo-style multi-directory + model-selectable `0ms` optimistic session launcher.
    #[allow(clippy::too_many_arguments)]
    pub fn create_agent_ext(
        self: &Arc<Self>,
        host_id: &str,
        cwd: &str,
        extra_dirs: Vec<String>,
        provider: ProviderKind,
        model: Option<String>,
        mode: SessionMode,
        initial_prompt: &str,
        worktree_branch: Option<&str>,
    ) -> String {
        self.create_agent_with_config(CreateAgentRequest {
            host_id,
            cwd,
            extra_dirs,
            provider,
            acp_agent_id: None,
            model,
            effort: None,
            fast_mode: None,
            mode,
            initial_prompt,
            initial_display_prompt: None,
            initial_badges: Vec::new(),
            worktree_branch,
            workspace_id: None,
            handle: None,
            auto_cluster: None,
            account_slot_id: None,
            command_invocation: None,
        })
    }

    pub fn create_agent_with_config(self: &Arc<Self>, req: CreateAgentRequest<'_>) -> String {
        self.create_agent_with_profile(req, None)
    }

    pub fn create_agent_with_profile(
        self: &Arc<Self>,
        req: CreateAgentRequest<'_>,
        profile_id: Option<String>,
    ) -> String {
        let clean_branch = req.worktree_branch.map(str::trim).filter(|b| !b.is_empty());
        let use_auto_worktree = clean_branch == Some("auto");
        let explicit_ws = req
            .workspace_id
            .map(str::trim)
            .filter(|w| !w.is_empty())
            .map(ToOwned::to_owned);
        let use_worktree = use_auto_worktree || clean_branch.is_some();

        let req_id = Uuid::new_v4();
        let opt_id = format!("opt_{req_id}");
        let now = Utc::now();
        let clean_model = req.model.filter(|m| !m.trim().is_empty());
        let clean_acp_agent_id = req
            .acp_agent_id
            .map(|id| id.trim().to_string())
            .filter(|id| !id.is_empty());
        let clean_handle = req
            .handle
            .map(|h| h.trim().trim_start_matches('@').to_string())
            .filter(|h| !h.is_empty());
        let visible_seed = req
            .initial_display_prompt
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| req.initial_badges.first().map(|b| b.label.as_str()))
            .unwrap_or(req.initial_prompt);
        let first_line = visible_seed.lines().next().unwrap_or("").trim();
        let title: String = {
            let chars: Vec<char> = first_line.chars().collect();
            if chars.is_empty() {
                "New Session".to_string()
            } else if chars.len() > 48 {
                format!("{}…", chars[..48].iter().collect::<String>())
            } else {
                first_line.to_string()
            }
        };

        let clean_account_slot_id = req
            .account_slot_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let mut initial_wire_labels = HashMap::new();
        if let Some(ref slot_id) = clean_account_slot_id {
            initial_wire_labels.insert(
                orbit_protocol::LABEL_ACCOUNT_SLOT_ID.to_string(),
                slot_id.clone(),
            );
        }

        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(req.host_id)
        {
            let opt_fast_mode = req.fast_mode.unwrap_or_else(|| {
                profile_id
                    .as_deref()
                    .and_then(|pid| {
                        h.profiles
                            .iter()
                            .find(|p| p.profile_id == pid || p.name == pid)
                            .map(|p| p.fast_mode)
                    })
                    .unwrap_or(false)
            });
            let opt_agent = AgentSummary {
                agent_id: opt_id.clone(),
                workspace_id: explicit_ws
                    .clone()
                    .unwrap_or_else(|| format!("ws_{opt_id}")),
                cwd: req.cwd.to_string(),
                title,
                provider: req.provider,
                model: clean_model.clone(),
                effort: req.effort,
                fast_mode: opt_fast_mode,
                mode: req.mode.clone(),
                status: AgentStatus::Initializing,
                parent_agent_id: None,
                parent_host_id: None,
                profile_id: profile_id.clone(),
                background: false,
                auto_archive: false,
                attention: AttentionState::None,
                archived_at: None,
                last_activity_at: Some(now),
                last_human_prompt_at: None,
                queued_prompts: Vec::new(),
                labels: initial_wire_labels.clone(),
                latest_seq: 0,
                read_seq: 0,
                is_pinned: false,
                pinned_order: 0,
                handle: clean_handle.clone(),
                cluster_suggestion: None,
                task_summary: None,
                forked_from_agent_id: None,
                forked_at_seq: None,
                acp_agent_id: clean_acp_agent_id.clone(),
                has_pending_async_work: false,
                waiting_on: None,
                foreground_started_at_ms: None,
                foreground_phase: None,
                timeline_epoch: 0,
                created_at: now,
                updated_at: now,
            };
            h.optimistic_by_req_id.insert(req_id, opt_id.clone());
            h.last_created_agent_id = Some(opt_id.clone());
            h.agents.insert(opt_id.clone(), opt_agent);
            let visible_text = req
                .initial_display_prompt
                .clone()
                .unwrap_or_else(|| req.initial_prompt.to_string());
            h.timelines.insert(
                opt_id.clone(),
                vec![TimelineEvent {
                    seq: 0,
                    epoch: 1,
                    agent_id: opt_id.clone(),
                    turn_id: None,
                    timestamp: now,
                    payload: TimelinePayload::UserPrompt {
                        message_id: format!("opt_msg_{req_id}"),
                        text: visible_text,
                        badges: req.initial_badges.clone(),
                    },
                }]
                .into(),
            );
            h.mark_stage_dirty(&opt_id, 0, true);
            // Clear cached new-session draft text after submit (preserving config) so a queued
            // coalescer frame can never resurrect the submitted prompt on peer devices.
            let draft_scope = orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE;
            h.last_sent_composer_draft.remove(draft_scope);
            if let Some(existing_draft) = h.synced_composer_drafts.get_mut(draft_scope) {
                existing_draft.text.clear();
            }
        }
        self.cancel_non_empty_pending_composer_draft(
            req.host_id,
            orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE,
        );

        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: req.host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: req.host_id.to_string(),
            agent_id: opt_id.clone(),
        });

        let mesh_scope = MeshScope::new(self.active_mesh_id(), Vec::<String>::new());
        self.dispatch_wire_queued(
            req.host_id,
            WireMessage::CreateAgent(Box::new(orbit_protocol::CreateAgentRequest {
                request_id: req_id,
                cwd: req.cwd.to_string(),
                extra_dirs: req.extra_dirs,
                title: None,
                provider: req.provider,
                model: clean_model,
                effort: req.effort,
                fast_mode: req.fast_mode,
                mode: req.mode,
                initial_prompt: req.initial_prompt.to_string(),
                initial_display_prompt: req.initial_display_prompt,
                initial_badges: req.initial_badges,
                worktree: use_worktree,
                workspace_id: explicit_ws,
                parent_agent_id: None,
                parent_host_id: None,
                parent_title: None,
                profile_id,
                background: false,
                auto_archive: false,
                notify_on_finish: None,
                idempotency_key: None,
                base_ref: None,
                worktree_mode: WorktreeCreateMode::BranchOff,
                branch: clean_branch.filter(|b| *b != "auto").map(ToOwned::to_owned),
                handle: clean_handle,
                auto_cluster: req.auto_cluster,
                acp_agent_id: clean_acp_agent_id,
                labels: initial_wire_labels,
                mesh_scope,
                max_duration_secs: None,
                command_invocation: req.command_invocation,
            })),
        );

        opt_id
    }

    pub(super) fn record_agent_request(&self, host_id: &str, req_id: Uuid, agent_id: &str) {
        if agent_id.starts_with("opt_") {
            return;
        }
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
        }
    }

    pub fn interrupt_agent(&self, host_id: &str, agent_id: &str) {
        self.interrupt_agent_with_options(host_id, agent_id, false);
    }

    pub fn interrupt_agent_and_continue(&self, host_id: &str, agent_id: &str) {
        self.interrupt_agent_with_options(host_id, agent_id, true);
    }

    pub fn interrupt_agent_with_options(
        &self,
        host_id: &str,
        agent_id: &str,
        preserve_queue: bool,
    ) {
        let mut resolved_agent_id = agent_id.to_string();
        if agent_id.starts_with("opt_") {
            let mut replaced_real_id: Option<String> = None;
            let mut cancelled_local = false;
            let mut notify_target = agent_id.to_string();
            if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
            {
                if let Some(real_id) = h.replaced_optimistic_agents.get(agent_id).cloned() {
                    h.cancelled_optimistic_agents.insert(real_id.clone());
                    if let Some(ag) = h.agents.get_mut(&real_id)
                        && ag.status.is_foreground_busy()
                    {
                        ag.status = AgentStatus::Idle;
                        ag.updated_at = Utc::now();
                        cancelled_local = true;
                    }
                    h.mark_stage_dirty(&real_id, 0, true);
                    notify_target = real_id.clone();
                    replaced_real_id = Some(real_id);
                } else {
                    let req_id_opt = agent_id
                        .strip_prefix("opt_")
                        .and_then(|s| Uuid::parse_str(s).ok())
                        .or_else(|| {
                            h.optimistic_by_req_id
                                .iter()
                                .find_map(|(rid, oid)| (oid == agent_id).then_some(*rid))
                        });
                    if let Some(req_id) = req_id_opt
                        && h.optimistic_by_req_id.contains_key(&req_id)
                    {
                        h.cancelled_optimistic_req_ids.insert(req_id);
                    }
                    if let Some(ag) = h.agents.get_mut(agent_id) {
                        ag.status = AgentStatus::Idle;
                        ag.updated_at = Utc::now();
                        cancelled_local = true;
                    }
                    h.mark_stage_dirty(agent_id, 0, true);
                }
            }
            if cancelled_local {
                self.emit(|revision| CoreNotification::FleetChanged { revision });
                self.emit(|revision| CoreNotification::HostChanged {
                    revision,
                    host_id: host_id.to_string(),
                });
                self.emit(|revision| CoreNotification::TimelineChanged {
                    revision,
                    host_id: host_id.to_string(),
                    agent_id: notify_target,
                });
            }
            if let Some(real_id) = replaced_real_id {
                resolved_agent_id = real_id;
            } else {
                return;
            }
        }
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && h.session.is_some()
        {
            h.agent_req_by_req_id
                .insert(req_id, resolved_agent_id.clone());
        }
        self.dispatch_wire(
            host_id,
            WireMessage::InterruptTurn {
                request_id: req_id,
                agent_id: resolved_agent_id,
                preserve_queue,
            },
        );
    }

    pub fn set_session_mode(self: &Arc<Self>, host_id: &str, agent_id: &str, mode: SessionMode) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if let Some(ag) = h.agents.get_mut(agent_id) {
                let prev = AgentConfigFieldsSnapshot {
                    provider: ag.provider,
                    acp_agent_id: ag.acp_agent_id.clone(),
                    model: ag.model.clone(),
                    effort: ag.effort,
                    fast_mode: ag.fast_mode,
                    mode: ag.mode.clone(),
                };
                ag.mode = mode.clone();
                if !agent_id.starts_with("opt_") {
                    upsert_pending_config_guard(
                        &mut h.pending_config_guards,
                        agent_id,
                        PendingAgentConfigGuard {
                            req_id,
                            set_at: std::time::Instant::now(),
                            prev,
                            provider: None,
                            acp_agent_id: None,
                            model: None,
                            effort: None,
                            fast_mode: None,
                            mode: Some(mode.clone()),
                        },
                    );
                }
            }
            h.mark_stage_meta_dirty(agent_id);
            if !agent_id.starts_with("opt_") {
                h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
            }
        }
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SetSessionMode {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                    mode,
                },
            );
        }
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });
    }

    pub fn set_agent_config(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
    ) {
        self.set_agent_config_with_fast_mode(host_id, agent_id, model, effort, None);
    }

    pub fn set_agent_config_with_fast_mode(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
    ) {
        let req_id = Uuid::new_v4();
        let clean_model = model.filter(|m| !m.trim().is_empty());
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if let Some(ag) = h.agents.get_mut(agent_id) {
                let prev = AgentConfigFieldsSnapshot {
                    provider: ag.provider,
                    acp_agent_id: ag.acp_agent_id.clone(),
                    model: ag.model.clone(),
                    effort: ag.effort,
                    fast_mode: ag.fast_mode,
                    mode: ag.mode.clone(),
                };
                ag.model = clean_model.clone();
                ag.effort = effort;
                if let Some(fm) = fast_mode {
                    ag.fast_mode = fm;
                }
                if !agent_id.starts_with("opt_") {
                    upsert_pending_config_guard(
                        &mut h.pending_config_guards,
                        agent_id,
                        PendingAgentConfigGuard {
                            req_id,
                            set_at: std::time::Instant::now(),
                            prev,
                            provider: None,
                            acp_agent_id: None,
                            model: Some(clean_model.clone()),
                            effort: Some(effort),
                            fast_mode,
                            mode: None,
                        },
                    );
                }
            }
            h.mark_stage_meta_dirty(agent_id);
            if !agent_id.starts_with("opt_") {
                h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
            }
        }
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SetAgentConfig {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                    model: clean_model,
                    effort,
                    fast_mode,
                },
            );
        }
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });
    }

    pub fn set_agent_model(self: &Arc<Self>, host_id: &str, agent_id: &str, model: Option<String>) {
        let req_id = Uuid::new_v4();
        let clean_model = model.filter(|m| !m.trim().is_empty());
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if let Some(ag) = h.agents.get_mut(agent_id) {
                let prev = AgentConfigFieldsSnapshot {
                    provider: ag.provider,
                    acp_agent_id: ag.acp_agent_id.clone(),
                    model: ag.model.clone(),
                    effort: ag.effort,
                    fast_mode: ag.fast_mode,
                    mode: ag.mode.clone(),
                };
                ag.model = clean_model.clone();
                if !agent_id.starts_with("opt_") {
                    upsert_pending_config_guard(
                        &mut h.pending_config_guards,
                        agent_id,
                        PendingAgentConfigGuard {
                            req_id,
                            set_at: std::time::Instant::now(),
                            prev,
                            provider: None,
                            acp_agent_id: None,
                            model: Some(clean_model.clone()),
                            effort: None,
                            fast_mode: None,
                            mode: None,
                        },
                    );
                }
            }
            h.mark_stage_meta_dirty(agent_id);
            if !agent_id.starts_with("opt_") {
                h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
            }
        }
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SetAgentModel {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                    model: clean_model,
                },
            );
        }
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });
    }

    pub fn switch_agent_provider(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        provider: ProviderKind,
    ) {
        self.switch_agent_provider_with_config(host_id, agent_id, provider, None, None, None);
    }

    pub fn switch_agent_provider_with_config(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        provider: ProviderKind,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        acp_agent_id: Option<String>,
    ) {
        let req_id = Uuid::new_v4();
        let clean_model = model.filter(|m| !m.trim().is_empty());
        let clean_acp_id = if provider == ProviderKind::Acp {
            acp_agent_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        } else {
            None
        };
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if let Some(ag) = h.agents.get_mut(agent_id) {
                let prev = AgentConfigFieldsSnapshot {
                    provider: ag.provider,
                    acp_agent_id: ag.acp_agent_id.clone(),
                    model: ag.model.clone(),
                    effort: ag.effort,
                    fast_mode: ag.fast_mode,
                    mode: ag.mode.clone(),
                };
                ag.provider = provider;
                ag.model = clean_model.clone();
                ag.effort = effort;
                ag.acp_agent_id = clean_acp_id.clone();
                if !agent_id.starts_with("opt_") {
                    upsert_pending_config_guard(
                        &mut h.pending_config_guards,
                        agent_id,
                        PendingAgentConfigGuard {
                            req_id,
                            set_at: std::time::Instant::now(),
                            prev,
                            provider: Some(provider),
                            acp_agent_id: Some(clean_acp_id.clone()),
                            model: Some(clean_model.clone()),
                            effort: Some(effort),
                            fast_mode: None,
                            mode: None,
                        },
                    );
                }
            }
            h.mark_stage_meta_dirty(agent_id);
            if !agent_id.starts_with("opt_") {
                h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
            }
        }
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::SwitchAgentProvider {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                    provider,
                    model: clean_model,
                    effort,
                    acp_agent_id: clean_acp_id,
                },
            );
        }
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });
    }

    pub(super) fn collect_and_mark_cross_host_subagents_archived(
        guard: &mut HashMap<String, HostMemoryState>,
        root_host_id: &str,
        root_agent_id: &str,
    ) -> Vec<(String, String)> {
        if root_agent_id.starts_with("opt_") {
            return Vec::new();
        }
        let mut cross_host_targets: Vec<(String, String)> = Vec::new();
        let mut visited: HashSet<(String, String)> = HashSet::new();
        visited.insert((root_host_id.to_string(), root_agent_id.to_string()));
        let mut queue: VecDeque<(String, String)> = VecDeque::new();
        queue.push_back((root_host_id.to_string(), root_agent_id.to_string()));

        while let Some((parent_host, parent_agent)) = queue.pop_front() {
            for (cand_host, h_state) in guard.iter() {
                if cand_host == &parent_host {
                    continue;
                }
                for ag in h_state.agents.values() {
                    if ag.archived_at.is_some()
                        || !ag.is_subagent()
                        || ag.parent_host_id.as_deref() != Some(parent_host.as_str())
                        || ag.parent_agent_id.as_deref() != Some(parent_agent.as_str())
                    {
                        continue;
                    }
                    let has_open_tab = ag
                        .labels
                        .iter()
                        .any(|(k, v)| k.starts_with("orbit.open_tab.") && v == "true");
                    if has_open_tab {
                        continue;
                    }
                    let key = (cand_host.clone(), ag.agent_id.clone());
                    if visited.insert(key.clone()) {
                        cross_host_targets.push(key.clone());
                        queue.push_back(key);
                    }
                }
            }
        }

        let now = Utc::now();
        for (child_host, child_id) in &cross_host_targets {
            if let Some(h) = guard.get_mut(child_host) {
                if let Some(ag) = h.agents.get_mut(child_id) {
                    ag.archived_at = Some(now);
                    ag.attention = AttentionState::None;
                    if matches!(
                        ag.status,
                        AgentStatus::Running { .. }
                            | AgentStatus::Initializing
                            | AgentStatus::AutonomousWakeup { .. }
                            | AgentStatus::Waiting { .. }
                            | AgentStatus::AwaitingPermission { .. }
                    ) {
                        ag.status = AgentStatus::Closed;
                    }
                }
                h.pending_permissions.retain(|p| p.agent_id != *child_id);
                h.mark_stage_meta_dirty(child_id);
            }
        }
        cross_host_targets
    }

    pub fn archive_agent(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        let req_id = Uuid::new_v4();
        let archived_now = Utc::now();
        let mut cross_host_children: Vec<(String, String, Uuid)> = Vec::new();
        let mut guarded_hosts: Vec<String> = Vec::new();
        if let Ok(mut guard) = self.hosts.write() {
            if let Some(h) = guard.get_mut(host_id) {
                if agent_id.starts_with("opt_") {
                    h.agents.remove(agent_id);
                    h.timelines.remove(agent_id);
                    h.full_outline_prompts.remove(agent_id);
                    h.pending_epoch_outline_fallback.remove(agent_id);
                    h.timeline_has_older.remove(agent_id);
                    h.timeline_loading_older.remove(agent_id);
                    h.pending_tail_catchups.remove(agent_id);
                    h.stage_cache.remove(agent_id);
                    h.stage_dirty.remove(agent_id);
                } else {
                    h.in_flight_outbox_enqueues += 1;
                    guarded_hosts.push(host_id.to_string());
                    h.pending_archive_guards.insert(
                        agent_id.to_string(),
                        PendingAgentArchiveGuard {
                            req_id,
                            archived_at: archived_now,
                            set_at: std::time::Instant::now(),
                        },
                    );
                    if let Some(ag) = h.agents.get_mut(agent_id) {
                        ag.archived_at = Some(archived_now);
                        ag.attention = AttentionState::None;
                        if matches!(
                            ag.status,
                            AgentStatus::Running { .. }
                                | AgentStatus::Initializing
                                | AgentStatus::AutonomousWakeup { .. }
                                | AgentStatus::Waiting { .. }
                                | AgentStatus::AwaitingPermission { .. }
                        ) {
                            ag.status = AgentStatus::Closed;
                        }
                    }
                    h.pending_permissions.retain(|p| p.agent_id != agent_id);
                    h.mark_stage_meta_dirty(agent_id);
                }
            }
            for (child_host, child_id) in
                Self::collect_and_mark_cross_host_subagents_archived(&mut guard, host_id, agent_id)
            {
                let child_req_id = Uuid::new_v4();
                if let Some(ch) = guard.get_mut(&child_host) {
                    ch.in_flight_outbox_enqueues += 1;
                    guarded_hosts.push(child_host.clone());
                    ch.pending_archive_guards.insert(
                        child_id.clone(),
                        PendingAgentArchiveGuard {
                            req_id: child_req_id,
                            archived_at: archived_now,
                            set_at: std::time::Instant::now(),
                        },
                    );
                }
                cross_host_children.push((child_host, child_id, child_req_id));
            }
        }
        let _outbox_guard = InFlightOutboxEnqueueGuard::new(self, guarded_hosts);
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::ArchiveAgent {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                },
            );
        }
        let mut extra_hosts: HashSet<String> = HashSet::new();
        for (child_host, child_id, child_req_id) in cross_host_children {
            extra_hosts.insert(child_host.clone());
            self.dispatch_wire_queued(
                &child_host,
                WireMessage::ArchiveAgent {
                    request_id: child_req_id,
                    agent_id: child_id,
                },
            );
        }
        drop(_outbox_guard);
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        for extra_host in extra_hosts {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: extra_host.clone(),
            });
        }
    }

    pub fn unarchive_agent(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.pending_archive_guards.remove(agent_id);
            if let Some(ag) = h.agents.get_mut(agent_id) {
                ag.archived_at = None;
            }
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UnarchiveAgent {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn delete_agent(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        let req_id = Uuid::new_v4();
        let archived_now = Utc::now();
        let mut cross_host_children: Vec<(String, String, Uuid)> = Vec::new();
        let mut guarded_hosts: Vec<String> = Vec::new();
        if let Ok(mut guard) = self.hosts.write() {
            if let Some(h) = guard.get_mut(host_id) {
                h.pending_archive_guards.remove(agent_id);
                if !agent_id.starts_with("opt_") {
                    h.in_flight_outbox_enqueues += 1;
                    guarded_hosts.push(host_id.to_string());
                    h.pending_delete_guards.insert(
                        agent_id.to_string(),
                        PendingAgentDeleteGuard {
                            req_id,
                            set_at: std::time::Instant::now(),
                        },
                    );
                }
                h.agents.remove(agent_id);
                h.timelines.remove(agent_id);
                h.full_outline_prompts.remove(agent_id);
                h.pending_epoch_outline_fallback.remove(agent_id);
                h.timeline_has_older.remove(agent_id);
                h.timeline_loading_older.remove(agent_id);
                h.pending_tail_catchups.remove(agent_id);
                h.subscribed_timelines.remove(agent_id);
                if h.active_timeline_agent_id.as_deref() == Some(agent_id) {
                    h.active_timeline_agent_id = None;
                }
                h.pending_gap_resubscribe.remove(agent_id);
                h.stage_cache.remove(agent_id);
                h.stage_dirty.remove(agent_id);
                h.pending_permissions.retain(|p| p.agent_id != agent_id);
            }
            for (child_host, child_id) in
                Self::collect_and_mark_cross_host_subagents_archived(&mut guard, host_id, agent_id)
            {
                let child_req_id = Uuid::new_v4();
                if let Some(ch) = guard.get_mut(&child_host) {
                    ch.in_flight_outbox_enqueues += 1;
                    guarded_hosts.push(child_host.clone());
                    ch.pending_archive_guards.insert(
                        child_id.clone(),
                        PendingAgentArchiveGuard {
                            req_id: child_req_id,
                            archived_at: archived_now,
                            set_at: std::time::Instant::now(),
                        },
                    );
                }
                cross_host_children.push((child_host, child_id, child_req_id));
            }
        }
        let _outbox_guard = InFlightOutboxEnqueueGuard::new(self, guarded_hosts);
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::DeleteAgent {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                },
            );
        }
        let mut extra_hosts: HashSet<String> = HashSet::new();
        for (child_host, child_id, child_req_id) in cross_host_children {
            extra_hosts.insert(child_host.clone());
            self.dispatch_wire_queued(
                &child_host,
                WireMessage::ArchiveAgent {
                    request_id: child_req_id,
                    agent_id: child_id,
                },
            );
        }
        drop(_outbox_guard);
        if let Ok(mut prefs) = self.thread_prefs.write() {
            prefs.remove(&(host_id.to_string(), agent_id.to_string()));
        }
        let _ = self.store.delete_client_thread_pref(host_id, agent_id);
        self.replica_writer.enqueue(ReplicaWriteOp::DeleteAgent {
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });
        #[cfg(test)]
        self.replica_writer.flush_sync();
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        for extra_host in extra_hosts {
            self.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: extra_host.clone(),
            });
        }
    }

    pub fn detach_agent(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if let Some(ag) = h.agents.get_mut(agent_id) {
                ag.parent_agent_id = None;
                ag.parent_host_id = None;
                ag.set_session_tier(orbit_protocol::SessionTier::Conversation);
            }
            h.mark_stage_dirty(agent_id, 0, true);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::DetachAgent {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn harvest_conversation(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        summary_note: Option<String>,
        append_to_workspace_board: bool,
    ) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            ag.archived_at = Some(chrono::Utc::now());
            h.pending_permissions.retain(|p| p.agent_id != agent_id);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::HarvestConversation {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
                summary_note,
                append_to_workspace_board,
            },
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn mark_agent_read(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        self.mark_agent_seen_internal(host_id, agent_id, 0, true);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        title: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        mode: Option<SessionMode>,
        labels: Option<HashMap<String, String>>,
    ) {
        self.update_agent_with_handle(host_id, agent_id, title, model, effort, mode, labels, None);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent_with_handle(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        title: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        mode: Option<SessionMode>,
        labels: Option<HashMap<String, String>>,
        handle: Option<String>,
    ) {
        self.update_agent_full(
            host_id, agent_id, title, model, effort, None, mode, labels, handle,
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent_full(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        title: Option<String>,
        model: Option<String>,
        effort: Option<ReasoningEffort>,
        fast_mode: Option<bool>,
        mode: Option<SessionMode>,
        labels: Option<HashMap<String, String>>,
        handle: Option<String>,
    ) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            if let Some(ag) = h.agents.get_mut(agent_id) {
                let prev = AgentConfigFieldsSnapshot {
                    provider: ag.provider,
                    acp_agent_id: ag.acp_agent_id.clone(),
                    model: ag.model.clone(),
                    effort: ag.effort,
                    fast_mode: ag.fast_mode,
                    mode: ag.mode.clone(),
                };
                if let Some(ref t) = title {
                    ag.title = t.clone();
                }
                if let Some(ref m) = model {
                    ag.model = Some(m.clone());
                }
                if let Some(e) = effort {
                    ag.effort = Some(e);
                }
                if let Some(fm) = fast_mode {
                    ag.fast_mode = fm;
                }
                if let Some(ref md) = mode {
                    ag.mode = md.clone();
                }
                if let Some(ref h_val) = handle {
                    let clean = h_val.trim().trim_start_matches('@');
                    if !clean.is_empty() {
                        ag.handle = Some(clean.to_string());
                    }
                }
                if !agent_id.starts_with("opt_")
                    && (model.is_some()
                        || effort.is_some()
                        || fast_mode.is_some()
                        || mode.is_some())
                {
                    upsert_pending_config_guard(
                        &mut h.pending_config_guards,
                        agent_id,
                        PendingAgentConfigGuard {
                            req_id,
                            set_at: std::time::Instant::now(),
                            prev,
                            provider: None,
                            acp_agent_id: None,
                            model: model.as_ref().map(|m| Some(m.clone())),
                            effort: effort.map(Some),
                            fast_mode,
                            mode: mode.clone(),
                        },
                    );
                }
            }
            h.mark_stage_meta_dirty(agent_id);
            if !agent_id.starts_with("opt_") {
                h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
            }
        }
        let stage_config_changed =
            model.is_some() || effort.is_some() || fast_mode.is_some() || mode.is_some();
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                    request_id: req_id,
                    agent_id: agent_id.to_string(),
                    title,
                    model,
                    effort,
                    fast_mode,
                    mode,
                    labels,
                    handle,
                    task_summary: None,
                })),
            );
        }
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        if stage_config_changed && !agent_id.starts_with("opt_") {
            self.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: host_id.to_string(),
                agent_id: agent_id.to_string(),
            });
        }
    }

    pub fn set_agent_fast_mode(self: &Arc<Self>, host_id: &str, agent_id: &str, fast_mode: bool) {
        self.update_agent_full(
            host_id,
            agent_id,
            None,
            None,
            None,
            Some(fast_mode),
            None,
            None,
            None,
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_agent_identity(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        handle: Option<String>,
        title: Option<String>,
        task_summary: Option<String>,
        lock_handle: bool,
        lock_title: bool,
    ) {
        let mut labels: HashMap<String, String> = HashMap::new();
        if lock_handle {
            labels.insert("orbit.handle_locked".into(), "1".into());
        }
        if lock_title {
            labels.insert("orbit.title_locked".into(), "1".into());
        }
        let clean_handle = handle.map(|h| h.trim().trim_start_matches('@').to_string());
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            if let Some(ref t) = title
                && !t.trim().is_empty()
            {
                ag.title = t.trim().to_string();
            }
            if let Some(ref hv) = clean_handle
                && !hv.is_empty()
            {
                ag.handle = Some(hv.clone());
            }
            if let Some(ref ts) = task_summary {
                let tr = ts.trim();
                ag.task_summary = (!tr.is_empty()).then(|| tr.to_string());
            }
            for (k, v) in &labels {
                ag.labels.insert(k.clone(), v.clone());
            }
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateAgent(Box::new(orbit_protocol::UpdateAgentRequest {
                request_id: Uuid::new_v4(),
                agent_id: agent_id.to_string(),
                title,
                model: None,
                effort: None,
                fast_mode: None,
                mode: None,
                labels: (!labels.is_empty()).then_some(labels),
                handle: clean_handle,
                task_summary,
            })),
        );
        self.emit(|revision| CoreNotification::FleetChanged { revision });
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn refresh_pending_permissions(self: &Arc<Self>, host_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListPendingPermissions {
                request_id: Uuid::new_v4(),
                agent_id: None,
            },
        );
    }

    pub fn resolve_permission(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        permission_request_id: &str,
        decision: &str,
    ) {
        let req_id = Uuid::new_v4();
        self.record_agent_request(host_id, req_id, agent_id);
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ResolvePermission {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                permission_request_id: permission_request_id.to_string(),
                decision: decision.to_string(),
                agent_originated: false,
            },
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn resolve_plan_approval_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        permission_request_id: &str,
        action: PlanApprovalAction,
        edited_plan_markdown: Option<String>,
        feedback: Option<String>,
        target_mode: Option<SessionMode>,
    ) -> Result<(), String> {
        let owned_agent_id = agent_id.to_string();
        let reg_agent_id = owned_agent_id.clone();
        let owned_perm_id = permission_request_id.to_string();
        self.send_rpc_with_hooks(
            host_id,
            move |h, req_id| {
                if !reg_agent_id.starts_with("opt_") {
                    h.agent_req_by_req_id.insert(req_id, reg_agent_id);
                }
            },
            |_, _| {},
            move |request_id| WireMessage::ResolvePlanApproval {
                request_id,
                agent_id: owned_agent_id,
                permission_request_id: owned_perm_id,
                action,
                edited_plan_markdown,
                feedback,
                target_mode,
            },
            "resolve plan approval",
            Duration::from_secs(60),
        )
        .await
    }

    pub fn answer_question(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        question_request_id: &str,
        answers: Vec<Vec<String>>,
    ) {
        let req_id = Uuid::new_v4();
        self.record_agent_request(host_id, req_id, agent_id);
        self.dispatch_wire_queued(
            host_id,
            WireMessage::AnswerQuestion {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                question_request_id: question_request_id.to_string(),
                answers,
            },
        );
    }

    pub async fn answer_question_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        question_request_id: &str,
        answers: Vec<Vec<String>>,
    ) -> Result<(), String> {
        let owned_agent_id = agent_id.to_string();
        let reg_agent_id = owned_agent_id.clone();
        let owned_qreq_id = question_request_id.to_string();
        self.send_rpc_with_hooks(
            host_id,
            move |h, req_id| {
                if !reg_agent_id.starts_with("opt_") {
                    h.agent_req_by_req_id.insert(req_id, reg_agent_id);
                }
            },
            |_, _| {},
            move |request_id| WireMessage::AnswerQuestion {
                request_id,
                agent_id: owned_agent_id,
                question_request_id: owned_qreq_id,
                answers,
            },
            "answer question",
            Duration::from_secs(60),
        )
        .await
    }

    /// Preview file-level rewind diff and external conflict status before executing a rewind.
    pub async fn preview_rewind_agent_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        to_seq: u64,
    ) -> Result<crate::contract::RewindPreviewView, String> {
        if agent_id.starts_with("opt_") {
            return Err("Wait for the session to finish initializing before rewinding".into());
        }
        let agent_id = agent_id.to_string();
        host_rpc!(self, host_id, 15, "preview rewind", |request_id| {
            WireMessage::PreviewRewindAgent {
                request_id,
                agent_id,
                to_seq,
            }
        })
    }

    /// Rewind an agent conversation (and optionally restore workspace files) to strictly before `to_before_seq`.
    pub async fn rewind_agent_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        to_before_seq: u64,
        restore_files: bool,
        restore_paths: Option<Vec<String>>,
    ) -> Result<RewindAgentResultView, String> {
        if agent_id.starts_with("opt_") {
            return Err("Wait for the session to finish initializing before rewinding".into());
        }
        let agent_id = agent_id.to_string();
        host_rpc!(self, host_id, 60, "rewind session", |request_id| {
            WireMessage::RewindAgent {
                request_id,
                agent_id,
                to_before_seq,
                restore_files,
                restore_paths,
            }
        })
    }

    /// Fork/branch an existing conversation on `req.host_id` (same directory or fresh git worktree).
    pub async fn fork_agent_on_host(
        self: &Arc<Self>,
        req: ForkAgentRequest,
    ) -> Result<ForkAgentResultView, String> {
        if req.source_agent_id.starts_with("opt_") {
            return Err("Wait for the session to finish initializing before forking".into());
        }
        host_rpc!(self, &req.host_id, 60, "fork session", |request_id| {
            WireMessage::ForkAgent(Box::new(orbit_protocol::ForkAgentRequest {
                request_id,
                source_agent_id: req.source_agent_id,
                up_to_seq: req.up_to_seq,
                target: req.target,
                title: req.title,
                initial_prompt: req.initial_prompt,
                parent_agent_id: None,
                parent_host_id: None,
            }))
        })
    }

    /// Server-verified safe batch permission resolution on a connected host.
    pub async fn resolve_permissions_batch_on_host(
        self: &Arc<Self>,
        host_id: &str,
        items: Vec<(String, String)>,
        decision: String,
    ) -> Result<ResolvePermissionsBatchResult, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ResolvePermissionsBatch {
                request_id: req_id,
                items,
                decision,
            },
            "batch resolve permissions",
            Duration::from_secs(20),
        )
        .await
    }

    /// Execute an ephemeral side question (`/btw`) on the target host and stream chunks via `event_tx`.
    /// Returns `Ok(request_id)` if dispatched to the host daemon, or `Err(reason)` if unavailable.
    pub async fn ask_side_question_on_host(
        self: &Arc<Self>,
        req: AskSideQuestionRequest,
        event_tx: tokio::sync::mpsc::UnboundedSender<SideQuestionStreamEvent>,
    ) -> Result<String, String> {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&req.host_id)
                .ok_or_else(|| format!("host `{}` not found", req.host_id))?;
            h.session.clone()
        };

        let Some(session) = session else {
            return Err("Host is disconnected; reconnect before asking a side question".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let req_id_str = req_id.to_string();

            let (register_err, rich_events) = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&req.host_id) {
                        Some(h) if h.session.is_some() => {
                            let rich = h.supports_rich_side_sessions;
                            h.pending_side_questions
                                .insert(req_id, PendingSideQuestionStream::new(event_tx));
                            (None, rich)
                        }
                        Some(_) => (
                            Some("Host disconnected before sending side question".into()),
                            false,
                        ),
                        None => (Some(format!("host `{}` removed", req.host_id)), false),
                    },
                    Err(_) => (Some("host state lock poisoned".into()), false),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let wire_msg = WireMessage::AskSideQuestion(Box::new(orbit_protocol::AskSideQuestionRequest {
                request_id: req_id,
                agent_id: req.agent_id,
                cwd: req.cwd,
                provider: req.provider,
                acp_agent_id: req.acp_agent_id,
                model: req.model,
                effort: req.effort,
                fast_mode: req.fast_mode,
                question: req.question,
                context_summary: req.context_summary,
                attachments: req.attachments,
                quotes: req.quotes,
                force_fresh_fork: req.force_fresh_fork,
                entry_id: req.entry_id,
                thread_key: req.thread_key,
                rich_events,
            }));

            if let Err(e) = session.send_wire(wire_msg).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&req.host_id)
                {
                    h.pending_side_questions.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send side question: {e}")));
                return;
            }

            let _ = res_tx.send(Ok(req_id_str));

            // Activity-aware orphan watchdog: extends idle timer whenever streamed side events
            // arrive while bounding total client wait below the 630s ceiling.
            const CLIENT_SIDE_QUESTION_IDLE_TIMEOUT: Duration = Duration::from_secs(150);
            const CLIENT_SIDE_QUESTION_MAX_TIMEOUT: Duration = Duration::from_secs(630);
            let host_for_timeout = req.host_id;
            let core_for_timeout = Arc::clone(&core);
            core.runtime.spawn(async move {
                loop {
                    let next_check = {
                        let Ok(guard) = core_for_timeout.hosts.read() else {
                            break;
                        };
                        let Some(h) = guard.get(&host_for_timeout) else {
                            break;
                        };
                        let Some(st) = h.pending_side_questions.get(&req_id) else {
                            break;
                        };
                        st.next_timeout_deadline(
                            CLIENT_SIDE_QUESTION_IDLE_TIMEOUT,
                            CLIENT_SIDE_QUESTION_MAX_TIMEOUT,
                        )
                    };
                    let (dl, _) = next_check;
                    let now = Instant::now();
                    if now < dl {
                        tokio::time::sleep(dl.saturating_duration_since(now)).await;
                        continue;
                    }
                    if let Ok(mut guard) = core_for_timeout.hosts.write() {
                        let Some(h) = guard.get_mut(&host_for_timeout) else {
                            break;
                        };
                        let Some(st) = h.pending_side_questions.get(&req_id) else {
                            break;
                        };
                        let (cur_dl, cur_max) = st.next_timeout_deadline(
                            CLIENT_SIDE_QUESTION_IDLE_TIMEOUT,
                            CLIENT_SIDE_QUESTION_MAX_TIMEOUT,
                        );
                        if Instant::now() < cur_dl {
                            continue;
                        }
                        if let Some(st) = h.pending_side_questions.remove(&req_id) {
                            let msg = if cur_max {
                                "Side question exceeded the 630s client watchdog limit".to_string()
                            } else {
                                "Timed out waiting for side question activity (ensure remote orbit daemon is up to date)"
                                    .to_string()
                            };
                            st.finish(&req_id.to_string(), String::new(), Some(msg), false, None);
                        }
                    }
                    break;
                }
            });
        });

        res_rx
            .await
            .map_err(|_| "side question dispatch cancelled".to_string())?
    }

    pub fn rewind_agent_blocking(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        to_before_seq: u64,
        restore_files: bool,
    ) -> Result<RewindAgentResultView, String> {
        self.run_mobile_rpc(self.rewind_agent_on_host(
            host_id,
            agent_id,
            to_before_seq,
            restore_files,
            None,
        ))
    }

    pub fn fork_agent_blocking(
        self: &Arc<Self>,
        req: ForkAgentRequest,
    ) -> Result<ForkAgentResultView, String> {
        self.run_mobile_rpc(self.fork_agent_on_host(req))
    }

    pub fn ask_side_question_with_callback<F>(
        self: &Arc<Self>,
        req: AskSideQuestionRequest,
        on_event: F,
    ) -> Result<String, String>
    where
        F: Fn(SideQuestionStreamEvent) + Send + Sync + 'static,
    {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let request_id = self.run_mobile_rpc(self.ask_side_question_on_host(req, tx))?;
        self.runtime.spawn(forward_coalesced_side_question_events(
            rx,
            Duration::from_millis(24),
            on_event,
        ));
        Ok(request_id)
    }

    fn supports_rich_side_sessions(&self, host_id: &str) -> bool {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.supports_rich_side_sessions))
            .unwrap_or(false)
    }

    /// Predictively pre-warm the host's resident `/btw` side worker (0 LLM tokens consumed).
    pub async fn warm_side_session_on_host(
        &self,
        req: WarmSideSessionRequest,
    ) -> Result<WarmSideSessionResultView, String> {
        if !self.supports_rich_side_sessions(&req.host_id) {
            return Ok(WarmSideSessionResultView {
                scope_key: orbit_protocol::canonical_side_question_scope_key_with_thread(
                    req.agent_id.as_deref(),
                    &req.cwd,
                    req.thread_key.as_deref(),
                ),
                strategy: orbit_protocol::SideQuestionContextStrategy::ContextSnapshot,
                synced_parent_seq: 0,
                warm: false,
            });
        }
        host_rpc_match!(
            self,
            &req.host_id,
            20,
            "warm_side_session",
            |request_id| WireMessage::WarmSideSession {
                request_id,
                agent_id: req.agent_id,
                cwd: req.cwd,
                thread_key: req.thread_key,
                provider: req.provider,
                acp_agent_id: req.acp_agent_id,
                model: req.model,
                effort: req.effort,
                fast_mode: req.fast_mode,
            },
            SideSessionWarmed { scope_key, strategy, synced_parent_seq, warm } => {
                WarmSideSessionResultView { scope_key, strategy, synced_parent_seq, warm }
            }
        )
    }

    pub fn warm_side_session_blocking(
        &self,
        req: WarmSideSessionRequest,
    ) -> Result<WarmSideSessionResultView, String> {
        self.run_mobile_rpc(self.warm_side_session_on_host(req))
    }

    /// Cancel an active `/btw` request on the remote/local host daemon in real time.
    pub async fn cancel_side_question_on_host(
        &self,
        host_id: &str,
        target_request_id: &str,
    ) -> Result<(), String> {
        let Ok(target_uuid) = Uuid::parse_str(target_request_id.trim()) else {
            return Ok(());
        };
        if !self.supports_rich_side_sessions(host_id) {
            if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
                && let Some(st) = h.pending_side_questions.remove(&target_uuid)
            {
                st.finish(&target_uuid.to_string(), String::new(), None, true, None);
            }
            return Ok(());
        }
        host_rpc_ack!(self, host_id, 8, "cancel_side_question", |request_id| {
            WireMessage::CancelSideQuestion {
                request_id,
                target_request_id: target_uuid,
            }
        })
    }

    pub fn cancel_side_question_blocking(
        &self,
        host_id: &str,
        target_request_id: &str,
    ) -> Result<(), String> {
        self.run_mobile_rpc(self.cancel_side_question_on_host(host_id, target_request_id))
    }

    /// Load the daemon-persisted `/btw` side thread snapshot (projected with native Markdown blocks).
    pub async fn get_side_question_thread_on_host(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
        thread_key: Option<String>,
    ) -> Result<Option<SideQuestionThreadView>, String> {
        if !self.supports_rich_side_sessions(host_id) {
            return Ok(None);
        }
        host_rpc_match!(
            self,
            host_id,
            10,
            "get_side_question_thread",
            |request_id| WireMessage::GetSideQuestionThread {
                request_id,
                agent_id,
                cwd,
                thread_key,
            },
            SideQuestionThreadLoaded { thread } => thread.map(|t| project_side_question_thread(*t))
        )
    }

    pub fn get_side_question_thread_blocking(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
    ) -> Result<Option<SideQuestionThreadView>, String> {
        self.run_mobile_rpc(self.get_side_question_thread_on_host(host_id, agent_id, cwd, None))
    }

    /// Reset the warm `/btw` side worker (re-fork fresh on next turn) and optionally clear persisted history.
    pub async fn reset_side_question_thread_on_host(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
        thread_key: Option<String>,
        clear_history: bool,
    ) -> Result<(), String> {
        if !self.supports_rich_side_sessions(host_id) {
            return Ok(());
        }
        host_rpc_ack!(
            self,
            host_id,
            10,
            "reset_side_question_thread",
            |request_id| {
                WireMessage::ResetSideQuestionThread {
                    request_id,
                    agent_id,
                    cwd,
                    thread_key,
                    clear_history,
                }
            }
        )
    }

    pub fn reset_side_question_thread_blocking(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
        clear_history: bool,
    ) -> Result<(), String> {
        self.run_mobile_rpc(self.reset_side_question_thread_on_host(
            host_id,
            agent_id,
            cwd,
            None,
            clear_history,
        ))
    }

    /// Promote a `/btw` side thread into a full read-write Orbit session (same directory or new git worktree).
    pub async fn promote_side_question_to_session_on_host(
        self: &Arc<Self>,
        req: PromoteSideQuestionRequest,
    ) -> Result<ForkAgentResultView, String> {
        {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&req.host_id)
                .ok_or_else(|| format!("host `{}` not found", req.host_id))?;
            if !h.supports_rich_side_sessions {
                return Err(
                    "Remote daemon does not yet support promoting /btw threads (upgrade orbit daemon)"
                        .into(),
                );
            }
        }
        host_rpc!(
            self,
            &req.host_id,
            30,
            "promote side thread",
            |request_id| {
                WireMessage::PromoteSideQuestionToSession {
                    request_id,
                    agent_id: req.agent_id,
                    cwd: req.cwd,
                    thread_key: req.thread_key,
                    target: Box::new(req.target),
                    title: req.title,
                    initial_prompt: req.initial_prompt,
                }
            }
        )
    }

    pub fn promote_side_question_to_session_blocking(
        self: &Arc<Self>,
        req: PromoteSideQuestionRequest,
    ) -> Result<ForkAgentResultView, String> {
        self.run_mobile_rpc(self.promote_side_question_to_session_on_host(req))
    }
}

enum PendingSideDelta {
    Text { request_id: String, text: String },
    Thinking { request_id: String, text: String },
}

impl PendingSideDelta {
    fn into_event(self) -> SideQuestionStreamEvent {
        match self {
            Self::Text { request_id, text } => SideQuestionStreamEvent::Delta {
                request_id,
                text_delta: text,
            },
            Self::Thinking { request_id, text } => SideQuestionStreamEvent::ThinkingDelta {
                request_id,
                text_delta: text,
            },
        }
    }
}

/// Coalesces rapid consecutive `Delta` / `ThinkingDelta` chunks on a bounded window while
/// flushing immediately before any structural event (`SessionMeta`, `Step*`, `Blocks`, `Done`)
/// or channel close so UI/N-API crossings drop 4-8x during fast streaming with 0ms completion lag.
async fn forward_coalesced_side_question_events<F>(
    mut rx: tokio::sync::mpsc::UnboundedReceiver<SideQuestionStreamEvent>,
    coalesce_window: Duration,
    on_event: F,
) where
    F: Fn(SideQuestionStreamEvent) + Send + Sync + 'static,
{
    let mut pending: Option<PendingSideDelta> = None;
    let flush_pending = |slot: &mut Option<PendingSideDelta>, cb: &F| {
        if let Some(delta) = slot.take() {
            cb(delta.into_event());
        }
    };
    let push_event =
        |ev: SideQuestionStreamEvent, slot: &mut Option<PendingSideDelta>, cb: &F| match ev {
            SideQuestionStreamEvent::Delta {
                request_id,
                text_delta,
            } => {
                if let Some(PendingSideDelta::Text {
                    request_id: cur_id,
                    text,
                }) = slot.as_mut()
                    && *cur_id == request_id
                {
                    text.push_str(&text_delta);
                } else {
                    flush_pending(slot, cb);
                    *slot = Some(PendingSideDelta::Text {
                        request_id,
                        text: text_delta,
                    });
                }
            }
            SideQuestionStreamEvent::ThinkingDelta {
                request_id,
                text_delta,
            } => {
                if let Some(PendingSideDelta::Thinking {
                    request_id: cur_id,
                    text,
                }) = slot.as_mut()
                    && *cur_id == request_id
                {
                    text.push_str(&text_delta);
                } else {
                    flush_pending(slot, cb);
                    *slot = Some(PendingSideDelta::Thinking {
                        request_id,
                        text: text_delta,
                    });
                }
            }
            other => {
                flush_pending(slot, cb);
                cb(other);
            }
        };

    loop {
        if pending.is_none() {
            let Some(ev) = rx.recv().await else {
                break;
            };
            push_event(ev, &mut pending, &on_event);
            while let Ok(next_ev) = rx.try_recv() {
                push_event(next_ev, &mut pending, &on_event);
            }
            continue;
        }
        let sleep = tokio::time::sleep(coalesce_window);
        tokio::pin!(sleep);
        tokio::select! {
            biased;
            maybe_ev = rx.recv() => {
                match maybe_ev {
                    Some(ev) => {
                        push_event(ev, &mut pending, &on_event);
                        while let Ok(next_ev) = rx.try_recv() {
                            push_event(next_ev, &mut pending, &on_event);
                        }
                    }
                    None => {
                        flush_pending(&mut pending, &on_event);
                        break;
                    }
                }
            }
            () = &mut sleep => {
                flush_pending(&mut pending, &on_event);
            }
        }
    }
    flush_pending(&mut pending, &on_event);
}

#[cfg(test)]
mod side_question_coalescer_tests {
    use super::*;

    #[tokio::test]
    async fn coalesces_rapid_deltas_and_flushes_before_structural_events() {
        let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
        let emitted = Arc::new(Mutex::new(Vec::<SideQuestionStreamEvent>::new()));
        let emitted_clone = Arc::clone(&emitted);

        let _ = tx.send(SideQuestionStreamEvent::ThinkingDelta {
            request_id: "r1".into(),
            text_delta: "step ".into(),
        });
        let _ = tx.send(SideQuestionStreamEvent::ThinkingDelta {
            request_id: "r1".into(),
            text_delta: "one".into(),
        });
        let _ = tx.send(SideQuestionStreamEvent::Delta {
            request_id: "r1".into(),
            text_delta: "Hel".into(),
        });
        let _ = tx.send(SideQuestionStreamEvent::Delta {
            request_id: "r1".into(),
            text_delta: "lo ".into(),
        });
        let _ = tx.send(SideQuestionStreamEvent::Delta {
            request_id: "r1".into(),
            text_delta: "world".into(),
        });
        let _ = tx.send(SideQuestionStreamEvent::Done {
            request_id: "r1".into(),
            full_text: "Hello world".into(),
            error: None,
            cancelled: false,
            usage: None,
            blocks: Vec::new(),
        });
        drop(tx);

        forward_coalesced_side_question_events(rx, Duration::from_millis(24), move |ev| {
            emitted_clone
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(ev);
        })
        .await;

        let out = emitted.lock().unwrap_or_else(|e| e.into_inner());
        assert_eq!(out.len(), 3);
        match &out[0] {
            SideQuestionStreamEvent::ThinkingDelta { text_delta, .. } => {
                assert_eq!(text_delta, "step one");
            }
            other => panic!("expected coalesced ThinkingDelta, got {other:?}"),
        }
        match &out[1] {
            SideQuestionStreamEvent::Delta { text_delta, .. } => {
                assert_eq!(text_delta, "Hello world");
            }
            other => panic!("expected coalesced Delta, got {other:?}"),
        }
        assert!(matches!(out[2], SideQuestionStreamEvent::Done { .. }));
    }

    #[test]
    fn mcp_prompts_and_acp_provider_commands_respect_workspace_and_harness_scoping() {
        let srv_global = orbit_protocol::ExternalMcpServerRecord {
            id: "user:sentry".into(),
            name: "Sentry".into(),
            scope: orbit_protocol::McpServerScope::OrbitUser,
            transport: orbit_protocol::McpTransportKind::Stdio {
                command: "sentry-mcp".into(),
                args: Vec::new(),
            },
            env_keys: Vec::new(),
            masked_env: Default::default(),
            masked_headers: Default::default(),
            enabled: true,
            editable: true,
            source_path: "/home/dev/.orbit/mcp.json".into(),
            last_probe: Some(orbit_protocol::McpProbeResult {
                ok: true,
                server_name: Some("Sentry".into()),
                server_version: None,
                protocol_version: None,
                tools: Vec::new(),
                prompts: vec![orbit_protocol::McpPromptSummary {
                    name: "triage".into(),
                    description: "Triage issue".into(),
                    argument_hint: None,
                }],
                latency_ms: 5,
                error: None,
                probed_at_ms: 1,
            }),
        };
        let mut srv_proj_a = srv_global.clone();
        srv_proj_a.id = "proj:repo-a".into();
        srv_proj_a.name = "RepoAMcp".into();
        srv_proj_a.scope = orbit_protocol::McpServerScope::ProjectDotMcp;
        srv_proj_a.source_path = "/work/repo-a/.mcp.json".into();

        let servers = vec![srv_global, srv_proj_a];
        let in_a = collect_cached_mcp_prompts(&servers, Some("/work/repo-a/crates/foo"));
        assert_eq!(in_a.len(), 2);
        let in_b = collect_cached_mcp_prompts(&servers, Some("/work/repo-b"));
        assert_eq!(in_b.len(), 1);
        assert_eq!(in_b[0].server_name, "Sentry");

        let mut host = HostMemoryState::new(SavedHostProfile {
            host_id: "h1".into(),
            hostname: "local".into(),
            custom_name: None,
            ssh_alias: None,
            route_mode: HostRouteMode::Auto,
            remote_daemon_port: 6868,
            custom_direct_endpoint: None,
            daemon_pubkey_b64: String::new(),
            direct_endpoints: Vec::new(),
            relay_url: None,
            pairing_secret: String::new(),
            pairing_secret_updated_at_ms: 0,
            mesh_participate: true,
            state: HostConnectionState::OnlineDirect,
        });
        let make_acp = |id: &str, acp_id: &str, cmd_name: &str| -> AgentSummary {
            let mut ag: AgentSummary = serde_json::from_value(serde_json::json!({
                "agent_id": id,
                "workspace_id": "ws1",
                "cwd": "/work/repo-a",
                "title": id,
                "provider": "acp",
                "acp_agent_id": acp_id,
                "model": null,
                "mode": "default",
                "status": { "state": "idle" },
                "parent_agent_id": null,
                "latest_seq": 0,
                "created_at": "2026-12-28T00:00:00Z",
                "updated_at": "2026-12-28T00:00:00Z"
            }))
            .expect("agent summary");
            ag.labels.insert(
                orbit_protocol::LABEL_PROVIDER_SLASH_COMMANDS.into(),
                serde_json::to_string(&vec![orbit_protocol::ProviderSlashCommand {
                    name: cmd_name.into(),
                    description: String::new(),
                    argument_hint: None,
                }])
                .expect("provider slash commands json"),
            );
            ag
        };
        host.agents.insert(
            "ag_goose".into(),
            make_acp("ag_goose", "goose", "goose-only"),
        );
        host.agents
            .insert("ag_kiro".into(), make_acp("ag_kiro", "kiro", "kiro-only"));

        let goose_cmds =
            collect_cached_provider_commands(&host, Some(ProviderKind::Acp), None, Some("goose"));
        assert_eq!(goose_cmds.len(), 1);
        assert_eq!(goose_cmds[0].name, "goose-only");

        let unscoped_ambiguous =
            collect_cached_provider_commands(&host, Some(ProviderKind::Acp), None, None);
        assert!(
            unscoped_ambiguous.is_empty(),
            "distinct ACP harnesses must never cross-pollute when acp_agent_id is omitted"
        );
    }
}
