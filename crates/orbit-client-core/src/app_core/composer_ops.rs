//! Agent creation, prompting, queue operations, HITL gates, drafts, attachments, rewind/fork, and side questions.

use super::*;

pub(super) struct AttachmentUploadTarget<'a> {
    pub(super) host_id: &'a str,
    pub(super) session: HostSessionHandle,
    pub(super) daemon_version: Option<&'a str>,
    pub(super) daemon_protocol_version: Option<u32>,
}

pub(super) fn version_supports_remote_attachments(raw: &str) -> bool {
    let clean = raw
        .trim()
        .trim_start_matches('v')
        .split(['-', '+'])
        .next()
        .unwrap_or("");
    let mut parts = clean.split('.').map(|s| s.parse::<u32>());
    let (Some(Ok(maj)), Some(Ok(min)), Some(Ok(pat))) = (parts.next(), parts.next(), parts.next())
    else {
        return true;
    };
    (maj, min, pat) >= (0, 3, 3)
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
        })
    }

    pub fn send_prompt_request(self: &Arc<Self>, req: crate::contract::SendPromptRequest) {
        self.send_prompt_with_meta(
            &req.host_id,
            &req.agent_id,
            &req.prompt,
            req.display_prompt,
            req.badges,
        );
    }

    pub fn resolve_model_selection(
        &self,
        req: &crate::contract::ModelSelectionRequest,
    ) -> crate::catalog::ResolvedModelSelectionView {
        let live_catalogs = req
            .host_id
            .as_deref()
            .and_then(|hid| {
                self.hosts
                    .read()
                    .ok()
                    .and_then(|g| g.get(hid).map(|h| h.provider_catalogs.clone()))
            })
            .unwrap_or_default();
        let effective = crate::catalog::effective_provider_catalogs(&live_catalogs);
        crate::catalog::resolve_model_selection(
            &effective,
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
        let fallback_diff = match (req.host_id.as_deref(), req.cwd.as_deref()) {
            (Some(hid), Some(cwd)) if !hid.is_empty() && !cwd.trim().is_empty() => {
                let raw = self.git_review(hid, cwd, None).raw_diff;
                (!raw.trim().is_empty()).then_some(raw)
            }
            _ => None,
        };

        crate::composer::compose_prompt(req, fallback_diff.as_deref(), fallback_diff.as_deref())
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
                labels: HashMap::new(),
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
                labels: std::collections::HashMap::new(),
                mesh_scope,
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

    pub fn send_prompt(self: &Arc<Self>, host_id: &str, agent_id: &str, prompt: &str) {
        self.send_prompt_with_meta(host_id, agent_id, prompt, None, Vec::new());
    }

    pub fn send_prompt_with_meta(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
    ) {
        self.send_prompt_with_behavior(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            ActiveTurnBehavior::Steer,
        );
    }

    /// Async variant of `send_prompt_with_meta` that awaits the daemon's `request_id`-matched
    /// `Ack` or `RpcError` on the active connection generation. On transport failure, disconnect,
    /// timeout, or daemon rejection, removes the unconfirmed optimistic `seq == 0` `UserPrompt`
    /// so legacy local-queue auto-drain can safely retain the queued item and its attachments (R3-07).
    pub async fn send_prompt_with_meta_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
    ) -> Result<(), String> {
        self.send_prompt_with_meta_and_id_async(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            None,
        )
        .await
    }

    /// Stable-`message_id` async variant of `send_prompt_with_meta_async` (R4-08).
    /// Reuses caller-supplied `stable_message_id` across retries so daemon-side deduplication
    /// (`has_user_prompt_message_id`) prevents double execution after a lost Ack, and first checks
    /// the authoritative (`seq > 0`) timeline so retries against older daemons after reconnect also
    /// settle idempotently without re-sending an already-persisted prompt.
    pub async fn send_prompt_with_meta_and_id_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        stable_message_id: Option<String>,
    ) -> Result<(), String> {
        self.send_prompt_with_behavior_and_id_async(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            ActiveTurnBehavior::Steer,
            stable_message_id,
        )
        .await
    }

    /// Ack-awaited `SendPrompt` with explicit `ActiveTurnBehavior` and stable `message_id`
    /// (R4-08 / R6-04). Waits for daemon `request_id`-matched `Ack` or `RpcError` (rolling back
    /// the optimistic timeline bubble on rejection, disconnect, or timeout).
    #[allow(clippy::too_many_arguments)]
    pub async fn send_prompt_with_behavior_and_id_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
        stable_message_id: Option<String>,
    ) -> Result<(), String> {
        let now = Utc::now();
        let req_id = Uuid::new_v4();
        let visible_text = display_prompt.clone().unwrap_or_else(|| prompt.to_string());
        let opt_msg_id = stable_message_id
            .map(|id| id.trim().to_string())
            .filter(|id| !id.is_empty())
            .unwrap_or_else(|| format!("u_{}", Uuid::new_v4().simple()));
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_prompt = prompt.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let (session, prev_status) = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        // Authoritative timeline dedup check before re-sending (R4-08): if a
                        // previous attempt already persisted `UserPrompt { message_id }` (seq > 0)
                        // on the daemon before the Ack was lost, treat retry as already delivered.
                        let already_persisted =
                            h.timelines.get(&owned_agent_id).is_some_and(|evs| {
                                evs.iter().any(|ev| {
                                    ev.seq > 0
                                        && matches!(
                                            &ev.payload,
                                            TimelinePayload::UserPrompt { message_id, .. }
                                                if message_id == &opt_msg_id
                                        )
                                })
                            });
                        if already_persisted {
                            let _ = res_tx.send(Ok(()));
                            return;
                        }
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx
                                .send(Err("Host is disconnected; reconnect before sending prompt"
                                    .to_string()));
                            return;
                        };
                        h.cancelled_optimistic_agents.remove(&owned_agent_id);
                        let prev_status = h.agents.get(&owned_agent_id).map(|ag| ag.status.clone());
                        if let Some(ag) = h.agents.get_mut(&owned_agent_id) {
                            ag.status = AgentStatus::Running {
                                turn_id: "pending".into(),
                            };
                            ag.archived_at = None;
                            ag.updated_at = now;
                        }
                        if !owned_agent_id.starts_with("opt_") {
                            h.subscribed_timelines.insert(owned_agent_id.clone());
                            h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                        }
                        let list = h.timelines.entry(owned_agent_id.clone()).or_default();
                        let push_idx = list.len();
                        list.push(TimelineEvent {
                            seq: 0,
                            epoch: 1,
                            agent_id: owned_agent_id.clone(),
                            turn_id: None,
                            timestamp: now,
                            payload: TimelinePayload::UserPrompt {
                                message_id: opt_msg_id.clone(),
                                text: visible_text,
                                badges: badges.clone(),
                            },
                        });
                        h.mark_stage_dirty(&owned_agent_id, push_idx, false);
                        h.mark_stage_meta_dirty(&owned_agent_id);
                        h.last_sent_composer_draft.remove(&owned_agent_id);
                        h.synced_composer_drafts.remove(&owned_agent_id);
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        (session, prev_status)
                    }
                    None => {
                        let _ = res_tx.send(Err(format!("host `{owned_host_id}` not found")));
                        return;
                    }
                },
                Err(_) => {
                    let _ = res_tx.send(Err("host state lock poisoned".to_string()));
                    return;
                }
            };
            core.cancel_non_empty_pending_composer_draft(&owned_host_id, &owned_agent_id);

            core.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: owned_host_id.clone(),
            });
            core.emit(|revision| CoreNotification::TimelineChanged {
                revision,
                host_id: owned_host_id.clone(),
                agent_id: owned_agent_id.clone(),
            });

            let rollback_optimistic =
                |core: &Arc<OrbitAppCore>,
                 host_id: &str,
                 agent_id: &str,
                 msg_id: &str,
                 prev_status: Option<AgentStatus>| {
                    let mut mutated_timeline = false;
                    let mut mutated_host = false;
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                        h.agent_req_by_req_id.remove(&req_id);
                        if let Some(list) = h.timelines.get_mut(agent_id) {
                            let before_len = list.len();
                            list.retain_local(|ev| {
                                !matches!(
                                    &ev.payload,
                                    TimelinePayload::UserPrompt { message_id, .. }
                                        if message_id == msg_id
                                )
                            });
                            if list.len() != before_len {
                                mutated_timeline = true;
                                h.mark_stage_dirty(agent_id, 0, true);
                            }
                        }
                        if let Some(prev) = prev_status
                            && let Some(ag) = h.agents.get_mut(agent_id)
                            && matches!(
                                &ag.status,
                                AgentStatus::Running { turn_id } if turn_id == "pending"
                            )
                        {
                            ag.status = prev;
                            mutated_host = true;
                        }
                        if mutated_timeline || mutated_host {
                            h.mark_stage_meta_dirty(agent_id);
                        }
                    }
                    if mutated_host {
                        core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: host_id.to_string(),
                        });
                    }
                    if mutated_timeline {
                        core.emit(|revision| CoreNotification::TimelineChanged {
                            revision,
                            host_id: host_id.to_string(),
                            agent_id: agent_id.to_string(),
                        });
                    }
                };

            if let Err(e) = session
                .send_wire(WireMessage::SendPrompt(Box::new(
                    orbit_protocol::SendPromptRequest {
                        request_id: req_id,
                        agent_id: owned_agent_id.clone(),
                        prompt: owned_prompt,
                        display_prompt,
                        badges,
                        active_turn_behavior,
                        message_id: Some(opt_msg_id.clone()),
                        caller_agent_id: None,
                        caller_host_id: None,
                        caller_title: None,
                        notify_on_finish: None,
                    },
                )))
                .await
            {
                rollback_optimistic(
                    &core,
                    &owned_host_id,
                    &owned_agent_id,
                    &opt_msg_id,
                    prev_status,
                );
                let _ = res_tx.send(Err(format!("failed to send prompt: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => {
                    rollback_optimistic(
                        &core,
                        &owned_host_id,
                        &owned_agent_id,
                        &opt_msg_id,
                        prev_status,
                    );
                    Err(rpc_err)
                }
                Ok(Err(_)) => {
                    rollback_optimistic(
                        &core,
                        &owned_host_id,
                        &owned_agent_id,
                        &opt_msg_id,
                        prev_status,
                    );
                    Err("Host disconnected while sending prompt".to_string())
                }
                Err(_) => {
                    rollback_optimistic(
                        &core,
                        &owned_host_id,
                        &owned_agent_id,
                        &opt_msg_id,
                        prev_status,
                    );
                    Err("Timed out waiting for daemon to confirm prompt".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Send prompt task canceled".to_string())?
    }

    pub fn send_prompt_with_behavior(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
    ) {
        self.send_prompt_with_behavior_and_id(
            host_id,
            agent_id,
            prompt,
            display_prompt,
            badges,
            active_turn_behavior,
            None,
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn send_prompt_with_behavior_and_id(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        active_turn_behavior: ActiveTurnBehavior,
        stable_message_id: Option<String>,
    ) {
        let now = Utc::now();
        let req_id = Uuid::new_v4();
        let visible_text = display_prompt.clone().unwrap_or_else(|| prompt.to_string());
        let opt_msg_id = stable_message_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| format!("u_{}", Uuid::new_v4().simple()));
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.cancelled_optimistic_agents.remove(agent_id);
            if let Some(ag) = h.agents.get_mut(agent_id) {
                if !matches!(ag.status, AgentStatus::AwaitingPermission { .. }) {
                    ag.status = AgentStatus::Running {
                        turn_id: "pending".into(),
                    };
                }
                ag.archived_at = None;
                ag.updated_at = now;
            }
            if !agent_id.starts_with("opt_") {
                h.subscribed_timelines.insert(agent_id.to_string());
                h.agent_req_by_req_id.insert(req_id, agent_id.to_string());
            }
            let list = h.timelines.entry(agent_id.to_string()).or_default();
            let push_idx = list.len();
            list.push(TimelineEvent {
                seq: 0,
                epoch: 1,
                agent_id: agent_id.to_string(),
                turn_id: None,
                timestamp: now,
                payload: TimelinePayload::UserPrompt {
                    message_id: opt_msg_id.clone(),
                    text: visible_text,
                    badges: badges.clone(),
                },
            });
            h.mark_stage_dirty(agent_id, push_idx, false);
            h.mark_stage_meta_dirty(agent_id);
            h.last_sent_composer_draft.remove(agent_id);
            h.synced_composer_drafts.remove(agent_id);
        }
        self.cancel_non_empty_pending_composer_draft(host_id, agent_id);

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
        self.emit(|revision| CoreNotification::TimelineChanged {
            revision,
            host_id: host_id.to_string(),
            agent_id: agent_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::SendPrompt(Box::new(orbit_protocol::SendPromptRequest {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                prompt: prompt.to_string(),
                display_prompt,
                badges,
                active_turn_behavior,
                message_id: Some(opt_msg_id),
                caller_agent_id: None,
                caller_host_id: None,
                caller_title: None,
                notify_on_finish: None,
            })),
        );
    }

    pub fn enqueue_prompt(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        prompt: &str,
        display_prompt: Option<String>,
        badges: Vec<PromptBadge>,
        queue_id: Option<String>,
    ) -> String {
        let qid = queue_id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("q_{}", Uuid::new_v4().simple()));
        let now = Utc::now();
        let req_id = Uuid::new_v4();
        let visible_text = display_prompt.clone().unwrap_or_else(|| prompt.to_string());

        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            let qv = QueuedPromptView {
                queue_id: qid.clone(),
                display_text: visible_text,
                badges: badges.clone(),
                created_at: now,
            };
            if !ag.queued_prompts.iter().any(|q| q.queue_id == qid) {
                ag.queued_prompts.push(qv.clone());
            }
            if let Some(rems) = h.pending_queue_removals.get_mut(agent_id) {
                rems.retain(|(_, rem_id, _)| rem_id != &qid);
            }
            if let Some(rejs) = h.rejected_queue_add_ids.get_mut(agent_id) {
                rejs.retain(|id| id != &qid);
                if rejs.is_empty() {
                    h.rejected_queue_add_ids.remove(agent_id);
                }
            }
            h.pending_queue_adds
                .entry(agent_id.to_string())
                .or_default()
                .push((req_id, qv));
            h.optimistic_queue_add_ids
                .entry(agent_id.to_string())
                .or_default()
                .insert(qid.clone());
            h.mark_stage_meta_dirty(agent_id);
            h.last_sent_composer_draft.remove(agent_id);
            h.synced_composer_drafts.remove(agent_id);
        }
        self.cancel_non_empty_pending_composer_draft(host_id, agent_id);

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::EnqueuePrompt {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                prompt: prompt.to_string(),
                display_prompt,
                badges,
                queue_id: Some(qid.clone()),
            },
        );
        qid
    }

    pub fn remove_queued_prompt(self: &Arc<Self>, host_id: &str, agent_id: &str, queue_id: &str) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            let removed_with_idx = ag
                .queued_prompts
                .iter()
                .position(|q| q.queue_id == queue_id)
                .map(|idx| (idx, ag.queued_prompts.remove(idx)));
            if let Some(adds) = h.pending_queue_adds.get_mut(agent_id) {
                adds.retain(|(_, qv)| qv.queue_id != queue_id);
            }
            if let Some(opt_ids) = h.optimistic_queue_add_ids.get_mut(agent_id) {
                opt_ids.remove(queue_id);
                if opt_ids.is_empty() {
                    h.optimistic_queue_add_ids.remove(agent_id);
                }
            }
            h.pending_queue_removals
                .entry(agent_id.to_string())
                .or_default()
                .push((req_id, queue_id.to_string(), removed_with_idx));
            h.mark_stage_meta_dirty(agent_id);
        }

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::RemoveQueuedPrompt {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                queue_id: queue_id.to_string(),
            },
        );
    }

    /// Async queue removal awaiting daemon `request_id`-matched `Ack` or `RpcError` on the active
    /// connection generation, rolling back the removed item if the daemon rejects or disconnects (R3-06).
    pub async fn remove_queued_prompt_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<(), String> {
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_queue_id = queue_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let session = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx.send(Err(
                                "Host is disconnected; reconnect before removing queued prompt"
                                    .to_string(),
                            ));
                            return;
                        };
                        if let Some(ag) = h.agents.get_mut(&owned_agent_id) {
                            let removed_with_idx = ag
                                .queued_prompts
                                .iter()
                                .position(|q| q.queue_id == owned_queue_id)
                                .map(|idx| (idx, ag.queued_prompts.remove(idx)));
                            if let Some(adds) = h.pending_queue_adds.get_mut(&owned_agent_id) {
                                adds.retain(|(_, qv)| qv.queue_id != owned_queue_id);
                            }
                            if let Some(opt_ids) =
                                h.optimistic_queue_add_ids.get_mut(&owned_agent_id)
                            {
                                opt_ids.remove(&owned_queue_id);
                                if opt_ids.is_empty() {
                                    h.optimistic_queue_add_ids.remove(&owned_agent_id);
                                }
                            }
                            h.pending_queue_removals
                                .entry(owned_agent_id.clone())
                                .or_default()
                                .push((req_id, owned_queue_id.clone(), removed_with_idx));
                            h.mark_stage_meta_dirty(&owned_agent_id);
                        }
                        if !owned_agent_id.starts_with("opt_") {
                            h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                        }
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        session
                    }
                    None => {
                        let _ = res_tx.send(Err(format!("host `{owned_host_id}` not found")));
                        return;
                    }
                },
                Err(_) => {
                    let _ = res_tx.send(Err("host state lock poisoned".to_string()));
                    return;
                }
            };

            core.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: owned_host_id.clone(),
            });

            if let Err(e) = session
                .send_wire(WireMessage::RemoveQueuedPrompt {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    queue_id: owned_queue_id,
                })
                .await
            {
                let mut rolled_back = false;
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                    rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
                }
                if rolled_back {
                    core.emit(|revision| CoreNotification::HostChanged {
                        revision,
                        host_id: owned_host_id.clone(),
                    });
                }
                let _ = res_tx.send(Err(format!("failed to remove queued prompt: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => {
                    let mut rolled_back = false;
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
                    }
                    if rolled_back {
                        core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: owned_host_id.clone(),
                        });
                    }
                    Err("Host disconnected while removing queued prompt".to_string())
                }
                Err(_) => {
                    let mut rolled_back = false;
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                        rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
                    }
                    if rolled_back {
                        core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: owned_host_id.clone(),
                        });
                    }
                    Err("Timed out waiting for daemon to remove queued prompt".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Remove queued prompt task canceled".to_string())?
    }

    pub fn flush_queued_prompt_now(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) {
        let req_id = Uuid::new_v4();
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            ag.queued_prompts.retain(|q| q.queue_id != queue_id);
            if let Some(adds) = h.pending_queue_adds.get_mut(agent_id) {
                adds.retain(|(_, qv)| qv.queue_id != queue_id);
            }
            if let Some(opt_ids) = h.optimistic_queue_add_ids.get_mut(agent_id) {
                opt_ids.remove(queue_id);
                if opt_ids.is_empty() {
                    h.optimistic_queue_add_ids.remove(agent_id);
                }
            }
            h.pending_queue_removals
                .entry(agent_id.to_string())
                .or_default()
                .push((req_id, queue_id.to_string(), None));
            h.mark_stage_meta_dirty(agent_id);
        }

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });

        self.dispatch_wire_queued(
            host_id,
            WireMessage::FlushQueuedPromptNow {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                queue_id: queue_id.to_string(),
                steer_only_if_no_pending_gates: false,
            },
        );
    }

    /// Non-destructive server-side steer by `queue_id` that refuses to cancel pending human
    /// permissions/questions on BOTH client and daemon, reserves outbound channel capacity outside
    /// `hosts` lock, then re-verifies `(session_gen, session, supports_safe_queue_flush)` and
    /// pending gates under a single write lock before synchronously committing to the reserved
    /// slot — guaranteeing a superseded/old channel receives 0 flush frames (R3-01 / R4-02).
    pub fn flush_queued_prompt_now_preserving_gates(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<(), String> {
        let (session, captured_gen, mut gen_rx) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let Some(h) = guard.get(host_id) else {
                return Err(format!("host `{host_id}` not found"));
            };
            Self::validate_safe_queue_flush_locked(h, agent_id)?;
            let Some(session) = h.session.clone() else {
                return Err(
                    "Host is disconnected; reconnect before steering queued prompts".to_string(),
                );
            };
            if session.is_closed() {
                return Err(
                    "Host is disconnected; reconnect before steering queued prompts".to_string(),
                );
            }
            (session, h.session_gen, h.session_gen_tx.subscribe())
        };
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_queue_id = queue_id.to_string();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        self.runtime.spawn(async move {
            let mut check_interval = tokio::time::interval(Duration::from_millis(25));
            check_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            check_interval.tick().await;
            let permit = loop {
                tokio::select! {
                    biased;
                    _ = gen_rx.changed() => return,
                    _ = tokio::time::sleep_until(deadline) => return,
                    permit_res = session.reserve_wire_permit() => {
                        match permit_res {
                            Ok(p) => break p,
                            Err(_) => return,
                        }
                    }
                    _ = check_interval.tick() => {
                        let still_valid = core.hosts.read().ok().is_some_and(|guard| {
                            guard.get(&owned_host_id).is_some_and(|h| {
                                h.session_gen == captured_gen
                                    && h.session
                                        .as_ref()
                                        .is_some_and(|live| live.same_channel(&session))
                                    && !session.is_closed()
                                    && Self::validate_safe_queue_flush_locked(h, &owned_agent_id).is_ok()
                            })
                        });
                        if !still_valid {
                            return;
                        }
                    }
                }
            };
            let req_id = Uuid::new_v4();
            if let Ok(mut guard) = core.hosts.write()
                && let Some(h) = guard.get_mut(&owned_host_id)
                && h.session_gen == captured_gen
                && h.session
                    .as_ref()
                    .is_some_and(|live| live.same_channel(&session))
                && !session.is_closed()
                && Self::validate_safe_queue_flush_locked(h, &owned_agent_id).is_ok()
            {
                if !owned_agent_id.starts_with("opt_") {
                    h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                }
                permit.send(crate::OutboundPayload::Wire(
                    WireMessage::FlushQueuedPromptNow {
                        request_id: req_id,
                        agent_id: owned_agent_id,
                        queue_id: owned_queue_id,
                        steer_only_if_no_pending_gates: true,
                    },
                ));
            }
        });
        Ok(())
    }

    pub(super) fn validate_safe_queue_flush_locked(
        h: &HostMemoryState,
        agent_id: &str,
    ) -> Result<(), String> {
        if !h.supports_safe_queue_flush {
            return Err(
                "Host daemon does not support gate-preserving queue flush; upgrade daemon or wait for the current turn to finish"
                    .to_string(),
            );
        }
        let awaiting_agent = h
            .agents
            .get(agent_id)
            .is_some_and(|ag| matches!(ag.status, AgentStatus::AwaitingPermission { .. }));
        let has_pending_perm = h.pending_permissions.iter().any(|p| p.agent_id == agent_id);
        let has_pending_question = host_agent_has_unresolved_questions(h, agent_id);
        if awaiting_agent || has_pending_perm || has_pending_question {
            return Err("Resolve pending approval before steering queued prompts".to_string());
        }
        Ok(())
    }

    /// Async variant of `flush_queued_prompt_now_preserving_gates` that reserves outbound channel
    /// capacity OUTSIDE `hosts` lock with generation-change cancellation (`session_gen_tx`) and
    /// one overall operation deadline covering BOTH permit reservation and daemon Ack, then
    /// atomically re-verifies `(session_gen, session identity, supports_safe_queue_flush)` and
    /// pending human gates under a single `hosts.write()` lock before synchronously submitting
    /// on the reserved permit (R3-01 / R4-02 / R5-02).
    pub async fn flush_queued_prompt_now_preserving_gates_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_id: &str,
    ) -> Result<(), String> {
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_queue_id = queue_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
            // Phase 1: snapshot candidate `(session, session_gen, gen_rx)` and validate capability + gates.
            let candidate = match core.hosts.read() {
                Ok(guard) => match guard.get(&owned_host_id) {
                    Some(h) => {
                        if let Err(err) = Self::validate_safe_queue_flush_locked(h, &owned_agent_id)
                        {
                            Err(err)
                        } else if let Some(session) = h.session.clone() {
                            if session.is_closed() {
                                Err(
                                    "Host is disconnected; reconnect before steering queued prompts"
                                        .to_string(),
                                )
                            } else {
                                Ok((session, h.session_gen, h.session_gen_tx.subscribe()))
                            }
                        } else {
                            Err(
                                "Host is disconnected; reconnect before steering queued prompts"
                                    .to_string(),
                            )
                        }
                    }
                    None => Err(format!("host `{owned_host_id}` not found")),
                },
                Err(_) => Err("host state lock poisoned".to_string()),
            };
            let (session, captured_gen, mut gen_rx) = match candidate {
                Ok(triple) => triple,
                Err(err) => {
                    let _ = res_tx.send(Err(err));
                    return;
                }
            };

            // Phase 2: reserve outbound slot OUTSIDE `hosts` lock while racing against generation
            // changes (`gen_rx.changed()` + defensive 25ms check) and the unified overall `deadline`
            // so a full old channel NEVER hangs past a reconnect/generation swap (R5-02).
            let mut check_interval = tokio::time::interval(Duration::from_millis(25));
            check_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            check_interval.tick().await;
            let permit = loop {
                tokio::select! {
                    biased;
                    _ = gen_rx.changed() => {
                        let _ = res_tx.send(Err(
                            "Host connection changed while steering queued prompt; retry safely"
                                .to_string(),
                        ));
                        return;
                    }
                    _ = tokio::time::sleep_until(deadline) => {
                        let _ = res_tx.send(Err(
                            "Timed out waiting for outbound connection capacity to steer queued prompt"
                                .to_string(),
                        ));
                        return;
                    }
                    permit_res = session.reserve_wire_permit() => {
                        match permit_res {
                            Ok(p) => break p,
                            Err(e) => {
                                let _ = res_tx.send(Err(format!("failed to send steer request: {e}")));
                                return;
                            }
                        }
                    }
                    _ = check_interval.tick() => {
                        let still_valid = core.hosts.read().ok().is_some_and(|guard| {
                            guard.get(&owned_host_id).is_some_and(|h| {
                                h.session_gen == captured_gen
                                    && h.session
                                        .as_ref()
                                        .is_some_and(|live| live.same_channel(&session))
                                    && !session.is_closed()
                                    && Self::validate_safe_queue_flush_locked(h, &owned_agent_id).is_ok()
                            })
                        });
                        if !still_valid {
                            let _ = res_tx.send(Err(
                                "Host connection changed while steering queued prompt; retry safely"
                                    .to_string(),
                            ));
                            return;
                        }
                    }
                }
            };

            // Phase 3: under ONE write lock, re-verify generation, channel identity, capability,
            // and pending gates, then register Ack and synchronously commit to the reserved permit.
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let req_id = Uuid::new_v4();
            let commit_res: Result<(), String> = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        if h.session_gen != captured_gen
                            || !h
                                .session
                                .as_ref()
                                .is_some_and(|live| live.same_channel(&session))
                            || session.is_closed()
                        {
                            drop(permit);
                            Err(
                                "Host connection changed while steering queued prompt; retry safely"
                                    .to_string(),
                            )
                        } else if let Err(err) =
                            Self::validate_safe_queue_flush_locked(h, &owned_agent_id)
                        {
                            drop(permit);
                            Err(err)
                        } else {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            if !owned_agent_id.starts_with("opt_") {
                                h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                            }
                            permit.send(crate::OutboundPayload::Wire(
                                WireMessage::FlushQueuedPromptNow {
                                    request_id: req_id,
                                    agent_id: owned_agent_id,
                                    queue_id: owned_queue_id,
                                    steer_only_if_no_pending_gates: true,
                                },
                            ));
                            Ok(())
                        }
                    }
                    None => {
                        drop(permit);
                        Err(format!("host `{owned_host_id}` not found"))
                    }
                },
                Err(_) => {
                    drop(permit);
                    Err("host state lock poisoned".to_string())
                }
            };
            if let Err(err) = commit_res {
                let _ = res_tx.send(Err(err));
                return;
            }

            let outcome = match tokio::time::timeout_at(deadline, ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while steering queued prompt".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for daemon to confirm queued prompt steer".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Queued prompt steer task canceled".to_string())?
    }

    pub fn reorder_queued_prompts(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_ids: Vec<String>,
    ) {
        let req_id = Uuid::new_v4();
        self.apply_optimistic_queue_reorder(host_id, agent_id, req_id, &queue_ids);
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ReorderQueuedPrompts {
                request_id: req_id,
                agent_id: agent_id.to_string(),
                queue_ids,
            },
        );
    }

    pub(super) fn apply_optimistic_queue_reorder(
        &self,
        host_id: &str,
        agent_id: &str,
        req_id: Uuid,
        queue_ids: &[String],
    ) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
            && let Some(ag) = h.agents.get_mut(agent_id)
            && ag.queued_prompts.len() >= 2
        {
            let previous_order = ag.queued_prompts.clone();
            let mut by_id: std::collections::HashMap<String, orbit_protocol::QueuedPromptView> = ag
                .queued_prompts
                .drain(..)
                .map(|q| (q.queue_id.clone(), q))
                .collect();
            let mut reordered = Vec::with_capacity(by_id.len());
            for qid in queue_ids {
                if let Some(item) = by_id.remove(qid) {
                    reordered.push(item);
                }
            }
            // Append any concurrently received items not present in `queue_ids`
            let mut remaining: Vec<_> = by_id.into_values().collect();
            remaining.sort_by_key(|q| q.created_at);
            reordered.extend(remaining);
            ag.queued_prompts = reordered;
            h.pending_queue_reorders.insert(
                agent_id.to_string(),
                (req_id, queue_ids.to_vec(), previous_order),
            );
            h.mark_stage_meta_dirty(agent_id);
        }

        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    /// Async queue reorder awaiting the daemon's `request_id`-matched `Ack` or `RpcError`,
    /// rolling back `ag.queued_prompts` to its pre-reorder order if the daemon rejects or
    /// disconnects before confirming.
    pub async fn reorder_queued_prompts_async(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        queue_ids: Vec<String>,
    ) -> Result<(), String> {
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let session = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx.send(Err(
                                "Host is disconnected; reconnect before reordering queued prompts"
                                    .to_string(),
                            ));
                            return;
                        };
                        if let Some(ag) = h.agents.get_mut(&owned_agent_id)
                            && ag.queued_prompts.len() >= 2
                        {
                            let previous_order = ag.queued_prompts.clone();
                            let mut by_id: std::collections::HashMap<
                                String,
                                orbit_protocol::QueuedPromptView,
                            > = ag
                                .queued_prompts
                                .drain(..)
                                .map(|q| (q.queue_id.clone(), q))
                                .collect();
                            let mut reordered = Vec::with_capacity(by_id.len());
                            for qid in &queue_ids {
                                if let Some(item) = by_id.remove(qid) {
                                    reordered.push(item);
                                }
                            }
                            let mut remaining: Vec<_> = by_id.into_values().collect();
                            remaining.sort_by_key(|q| q.created_at);
                            reordered.extend(remaining);
                            ag.queued_prompts = reordered;
                            h.pending_queue_reorders.insert(
                                owned_agent_id.clone(),
                                (req_id, queue_ids.clone(), previous_order),
                            );
                            h.mark_stage_meta_dirty(&owned_agent_id);
                        }
                        if !owned_agent_id.starts_with("opt_") {
                            h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                        }
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        session
                    }
                    None => {
                        let _ = res_tx.send(Err(format!("host `{owned_host_id}` not found")));
                        return;
                    }
                },
                Err(_) => {
                    let _ = res_tx.send(Err("host state lock poisoned".to_string()));
                    return;
                }
            };

            core.emit(|revision| CoreNotification::HostChanged {
                revision,
                host_id: owned_host_id.clone(),
            });

            if let Err(e) = session
                .send_wire(WireMessage::ReorderQueuedPrompts {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    queue_ids,
                })
                .await
            {
                let mut rolled_back = false;
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                    rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
                }
                if rolled_back {
                    core.emit(|revision| CoreNotification::HostChanged {
                        revision,
                        host_id: owned_host_id.clone(),
                    });
                }
                let _ = res_tx.send(Err(format!("failed to send queue reorder: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => {
                    let mut rolled_back = false;
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
                    }
                    if rolled_back {
                        core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: owned_host_id.clone(),
                        });
                    }
                    Err("Host disconnected while reordering queued prompts".to_string())
                }
                Err(_) => {
                    let mut rolled_back = false;
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                        rolled_back = clear_pending_queue_op_by_req(h, req_id, true);
                    }
                    if rolled_back {
                        core.emit(|revision| CoreNotification::HostChanged {
                            revision,
                            host_id: owned_host_id.clone(),
                        });
                    }
                    Err("Timed out waiting for daemon to confirm queue reorder".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Queue reorder task canceled".to_string())?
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
                    ag.status = AgentStatus::Closed;
                }
                h.pending_permissions.retain(|p| p.agent_id != *child_id);
                h.mark_stage_meta_dirty(child_id);
            }
        }
        cross_host_targets
    }

    pub fn archive_agent(self: &Arc<Self>, host_id: &str, agent_id: &str) {
        let mut cross_host_children: Vec<(String, String)> = Vec::new();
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
                    if let Some(ag) = h.agents.get_mut(agent_id) {
                        ag.archived_at = Some(Utc::now());
                        ag.attention = AttentionState::None;
                        ag.status = AgentStatus::Closed;
                    }
                    h.pending_permissions.retain(|p| p.agent_id != agent_id);
                    h.mark_stage_meta_dirty(agent_id);
                }
            }
            cross_host_children =
                Self::collect_and_mark_cross_host_subagents_archived(&mut guard, host_id, agent_id);
        }
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::ArchiveAgent {
                    request_id: Uuid::new_v4(),
                    agent_id: agent_id.to_string(),
                },
            );
        }
        let mut extra_hosts: HashSet<String> = HashSet::new();
        for (child_host, child_id) in cross_host_children {
            extra_hosts.insert(child_host.clone());
            self.dispatch_wire_queued(
                &child_host,
                WireMessage::ArchiveAgent {
                    request_id: Uuid::new_v4(),
                    agent_id: child_id,
                },
            );
        }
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
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            ag.archived_at = None;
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
        let mut cross_host_children: Vec<(String, String)> = Vec::new();
        if let Ok(mut guard) = self.hosts.write() {
            if let Some(h) = guard.get_mut(host_id) {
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
            cross_host_children =
                Self::collect_and_mark_cross_host_subagents_archived(&mut guard, host_id, agent_id);
        }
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
        if !agent_id.starts_with("opt_") {
            self.dispatch_wire_queued(
                host_id,
                WireMessage::DeleteAgent {
                    request_id: Uuid::new_v4(),
                    agent_id: agent_id.to_string(),
                },
            );
        }
        let mut extra_hosts: HashSet<String> = HashSet::new();
        for (child_host, child_id) in cross_host_children {
            extra_hosts.insert(child_host.clone());
            self.dispatch_wire_queued(
                &child_host,
                WireMessage::ArchiveAgent {
                    request_id: Uuid::new_v4(),
                    agent_id: child_id,
                },
            );
        }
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
            && let Some(ag) = h.agents.get_mut(agent_id)
        {
            ag.parent_agent_id = None;
            ag.parent_host_id = None;
            ag.set_session_tier(orbit_protocol::SessionTier::Conversation);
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

    pub(super) fn cancel_pending_composer_draft(&self, host_id: &str, scope_key: &str) {
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            pending.remove(&(host_id.to_string(), scope_key.to_string()));
        }
    }

    /// Cancels a queued non-empty typing frame when submitting/enqueuing a prompt, while
    /// preserving an explicit immediate clear (`text.is_empty()`) queued right before submit so
    /// peer devices clear their composer immediately without waiting for `SendPrompt` Ack.
    pub(super) fn cancel_non_empty_pending_composer_draft(&self, host_id: &str, scope_key: &str) {
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            let key = (host_id.to_string(), scope_key.to_string());
            if pending
                .get(&key)
                .is_some_and(|entry| !entry.text.is_empty())
            {
                pending.remove(&key);
            }
        }
    }

    pub(super) fn cancel_pending_composer_drafts_for_host(&self, host_id: &str) {
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            pending.retain(|(hid, _), _| hid != host_id);
        }
    }

    /// Publish a live composer draft (text and/or pre-creation config) to `orbit-daemon`
    /// using an adaptive trailing-edge throttle (80ms normal typing, 250ms >4 KiB pastes,
    /// 0ms immediate on clear/config-change/explicit immediate). Safe no-op against older daemons.
    pub fn sync_composer_draft(
        self: &Arc<Self>,
        host_id: &str,
        scope_key: &str,
        text: &str,
        config: Option<orbit_protocol::ComposerDraftConfig>,
        immediate: bool,
    ) {
        let clean_host = host_id.trim();
        let clean_scope = scope_key.trim();
        if clean_host.is_empty()
            || clean_scope.is_empty()
            || clean_scope.len() > 256
            || clean_scope.starts_with("opt_")
        {
            return;
        }
        let bounded_text = orbit_protocol::truncate_utf8_bytes(
            text,
            orbit_protocol::MAX_SYNCED_COMPOSER_DRAFT_BYTES,
        );
        let now_ms = Utc::now().timestamp_millis();
        let (supported, config_changed, unchanged) = {
            let Ok(mut guard) = self.hosts.write() else {
                return;
            };
            let Some(h) = guard.get_mut(clean_host) else {
                return;
            };
            let supported = h.composer_draft_sync_supported && h.session.is_some();
            let prev_sent = h.last_sent_composer_draft.get(clean_scope);
            let unchanged = prev_sent.is_some_and(|(pt, pc)| pt == &bounded_text && pc == &config);
            let config_changed = prev_sent.map(|(_, pc)| pc) != Some(&config);
            if bounded_text.is_empty() && config.is_none() {
                h.synced_composer_drafts.remove(clean_scope);
            } else {
                let prev_rev = h
                    .synced_composer_drafts
                    .get(clean_scope)
                    .map(|d| d.revision)
                    .unwrap_or(0);
                h.synced_composer_drafts.insert(
                    clean_scope.to_string(),
                    orbit_protocol::ComposerDraftState {
                        scope_key: clean_scope.to_string(),
                        text: bounded_text.clone(),
                        config: config.clone(),
                        revision: prev_rev,
                        updated_at_ms: now_ms,
                        origin_client_id: Some(self.client_instance_id.clone()),
                    },
                );
            }
            (supported, config_changed, unchanged)
        };
        if !supported || unchanged {
            // Cancel any queued coalescer entry for this scope so rapid type-then-delete-all
            // returning to `last_sent` never flushes the stale deleted text 80ms later.
            self.cancel_pending_composer_draft(clean_host, clean_scope);
            return;
        }
        let flush_now = immediate || bounded_text.is_empty() || config_changed;
        let delay = if flush_now {
            Duration::ZERO
        } else if bounded_text.len() > COMPOSER_DRAFT_LARGE_PASTE_BYTES {
            Duration::from_millis(COMPOSER_DRAFT_LARGE_INTERVAL_MS)
        } else {
            Duration::from_millis(COMPOSER_DRAFT_SYNC_INTERVAL_MS)
        };
        let now_inst = std::time::Instant::now();
        let target_due = now_inst + delay;
        if let Ok(mut pending) = self.draft_coalescer.pending.lock() {
            let key = (clean_host.to_string(), clean_scope.to_string());
            let effective_due = if flush_now {
                now_inst
            } else if let Some(existing) = pending.get(&key) {
                // Keep earliest deadline so continuous typing streams every 80ms instead of starving.
                existing.due_at.min(target_due)
            } else {
                target_due
            };
            pending.insert(
                key,
                PendingComposerDraftSend {
                    scope_key: clean_scope.to_string(),
                    text: bounded_text,
                    config,
                    updated_at_ms: now_ms,
                    due_at: effective_due,
                },
            );
        }
        self.draft_coalescer.notify.notify_one();
    }

    pub(super) fn flush_composer_draft_wire(
        self: &Arc<Self>,
        host_id: &str,
        scope_key: &str,
        text: String,
        config: Option<orbit_protocol::ComposerDraftConfig>,
        updated_at_ms: i64,
    ) {
        let maybe_send = {
            let Ok(mut guard) = self.hosts.write() else {
                return;
            };
            let Some(h) = guard.get_mut(host_id) else {
                return;
            };
            if !h.composer_draft_sync_supported {
                return;
            }
            let Some(session) = h.session.clone() else {
                return;
            };
            if h.last_sent_composer_draft
                .get(scope_key)
                .is_some_and(|(pt, pc)| pt == &text && pc == &config)
            {
                return;
            }
            let seq = h
                .composer_draft_client_seq
                .entry(scope_key.to_string())
                .and_modify(|v| *v = v.saturating_add(1))
                .or_insert(1);
            let client_seq = *seq;
            h.last_sent_composer_draft
                .insert(scope_key.to_string(), (text.clone(), config.clone()));
            let msg = WireMessage::SyncComposerDraft {
                scope_key: scope_key.to_string(),
                text,
                config: config.map(Box::new),
                client_id: self.client_instance_id.clone(),
                client_seq,
                updated_at_ms,
            };
            Some((session, msg))
        };
        if let Some((session, msg)) = maybe_send {
            self.runtime.spawn(async move {
                let _ = session.send_wire(msg).await;
            });
        }
    }

    /// Read the latest daemon-synced live composer draft for `(host_id, scope_key)` from RAM (O(1)).
    pub fn synced_composer_draft(
        &self,
        host_id: &str,
        scope_key: &str,
    ) -> Option<orbit_protocol::ComposerDraftState> {
        let guard = self.hosts.read().ok()?;
        guard
            .get(host_id.trim())?
            .synced_composer_drafts
            .get(scope_key.trim())
            .cloned()
    }

    /// List all currently cached live composer drafts for `host_id` from RAM.
    pub fn list_synced_composer_drafts(
        &self,
        host_id: &str,
    ) -> Vec<orbit_protocol::ComposerDraftState> {
        let Ok(guard) = self.hosts.read() else {
            return Vec::new();
        };
        let Some(h) = guard.get(host_id.trim()) else {
            return Vec::new();
        };
        let mut out: Vec<orbit_protocol::ComposerDraftState> =
            h.synced_composer_drafts.values().cloned().collect();
        out.sort_by_key(|d| d.revision);
        out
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
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to resolve plan approval".into());
        };

        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_perm_id = permission_request_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before resolving plan approval".to_string()),
                    None => Some(format!("host `{owned_host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            core.record_agent_request(&owned_host_id, req_id, &owned_agent_id);
            if let Err(e) = session
                .send_wire(WireMessage::ResolvePlanApproval {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    permission_request_id: owned_perm_id,
                    action,
                    edited_plan_markdown,
                    feedback,
                    target_mode,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send plan approval response: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while resolving plan approval".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(
                        "Timed out waiting for daemon to resolve plan approval (ensure orbit daemon is up to date)"
                            .to_string(),
                    )
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Plan approval task canceled".to_string())?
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
        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let owned_qreq_id = question_request_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let session = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                    Some(h) => {
                        let Some(session) = h.session.clone() else {
                            let _ = res_tx.send(Err(
                                "Host is disconnected; reconnect before answering question"
                                    .to_string(),
                            ));
                            return;
                        };
                        if !owned_agent_id.starts_with("opt_") {
                            h.agent_req_by_req_id.insert(req_id, owned_agent_id.clone());
                        }
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        session
                    }
                    None => {
                        let _ = res_tx.send(Err(format!("host `{owned_host_id}` not found")));
                        return;
                    }
                },
                Err(_) => {
                    let _ = res_tx.send(Err("host state lock poisoned".to_string()));
                    return;
                }
            };

            if let Err(e) = session
                .send_wire(WireMessage::AnswerQuestion {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    question_request_id: owned_qreq_id,
                    answers,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send question answer: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(()))) => Ok(()),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while answering question".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for daemon to confirm question answer".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Answer question task canceled".to_string())?
    }

    pub fn stage_attachment(
        self: &Arc<Self>,
        host_id: &str,
        filename: &str,
        _mime_type: Option<&str>,
        bytes: Vec<u8>,
    ) -> Result<StagedAttachmentView, ClientCoreError> {
        if bytes.is_empty() {
            return Err(ClientCoreError::Transport("Attachment is empty".into()));
        }
        let info = self
            .runtime
            .block_on(self.stage_attachment_on_host(host_id, filename, bytes))
            .map_err(ClientCoreError::Transport)?;
        Ok(StagedAttachmentView {
            path: info.path,
            filename: info.filename,
            size_bytes: info.size_bytes as u64,
        })
    }

    pub async fn stage_attachment_b64_on_host(
        self: &Arc<Self>,
        host_id: &str,
        filename: &str,
        data_b64: &str,
    ) -> Result<StagedAttachmentInfo, String> {
        let bytes = B64
            .decode(data_b64.trim())
            .map_err(|e| format!("invalid base64 attachment payload: {e}"))?;
        self.stage_attachment_on_host(host_id, filename, bytes)
            .await
    }

    pub async fn stage_attachment_on_host(
        self: &Arc<Self>,
        host_id: &str,
        filename: &str,
        bytes: Vec<u8>,
    ) -> Result<StagedAttachmentInfo, String> {
        const MAX_BYTES: usize = 25 * 1024 * 1024;
        const CHUNK_BYTES: usize = 512 * 1024;

        if bytes.len() > MAX_BYTES {
            return Err("Attachment exceeds 25 MiB limit".into());
        }

        let (session, is_local, daemon_version, daemon_protocol_version) = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            (
                h.session.clone(),
                h.is_local,
                h.daemon_version.clone(),
                h.daemon_protocol_version,
            )
        };

        let Some(session) = session else {
            if is_local {
                return stage_local_attachment(filename, &bytes);
            }
            return Err(
                "Remote host is disconnected; reconnect before uploading attachments".into(),
            );
        };

        let supports_remote_attachments = daemon_protocol_version.is_some_and(|pv| pv >= 2);
        if !supports_remote_attachments
            && let Some(ref ver) = daemon_version
            && !version_supports_remote_attachments(ver)
        {
            return Err(format!(
                "Remote orbit daemon (v{ver}) does not support remote attachment upload; please upgrade it to v0.3.3+"
            ));
        }

        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_filename = filename.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let result = core
                .upload_attachment_chunks(
                    AttachmentUploadTarget {
                        host_id: &owned_host_id,
                        session,
                        daemon_version: daemon_version.as_deref(),
                        daemon_protocol_version,
                    },
                    &owned_filename,
                    &bytes,
                    CHUNK_BYTES,
                )
                .await;
            let _ = res_tx.send(result);
        });

        res_rx
            .await
            .map_err(|_| "attachment upload task cancelled".to_string())?
    }

    pub(super) async fn upload_attachment_chunks(
        self: &Arc<Self>,
        target: AttachmentUploadTarget<'_>,
        filename: &str,
        bytes: &[u8],
        chunk_size: usize,
    ) -> Result<StagedAttachmentInfo, String> {
        let AttachmentUploadTarget {
            host_id,
            session,
            daemon_version,
            daemon_protocol_version,
        } = target;
        let chunks: Vec<&[u8]> = if bytes.is_empty() {
            vec![&[]]
        } else {
            bytes.chunks(chunk_size).collect()
        };
        let total_chunks = chunks.len() as u32;
        let upload_id = Uuid::new_v4().simple().to_string();

        for (idx, slice) in chunks.into_iter().enumerate() {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            {
                let mut guard = self
                    .hosts
                    .write()
                    .map_err(|_| "host state lock poisoned".to_string())?;
                let Some(h) = guard.get_mut(host_id) else {
                    return Err(format!("host `{host_id}` removed during attachment upload"));
                };
                if h.session.is_none() {
                    return Err("Host disconnected during attachment upload".into());
                }
                h.pending_rpcs.insert_typed(req_id, ack_tx);
            }

            let wire_msg = WireMessage::StageAttachmentChunk {
                request_id: req_id,
                upload_id: upload_id.clone(),
                filename: filename.to_string(),
                chunk_index: idx as u32,
                total_chunks,
                data_b64: B64.encode(slice),
            };

            if let Err(e) = session.send_wire(wire_msg).await {
                if let Ok(mut guard) = self.hosts.write()
                    && let Some(h) = guard.get_mut(host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                return Err(format!("failed to send attachment chunk: {e}"));
            }

            let ack: AttachmentStageAck = match tokio::time::timeout(
                Duration::from_secs(30),
                ack_rx,
            )
            .await
            {
                Ok(Ok(Ok(ack))) => ack,
                Ok(Ok(Err(rpc_err))) => return Err(rpc_err),
                Ok(Err(_)) => return Err("Host disconnected during attachment upload".into()),
                Err(_) => {
                    if let Ok(mut guard) = self.hosts.write()
                        && let Some(h) = guard.get_mut(host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    if !daemon_protocol_version.is_some_and(|pv| pv >= 2)
                        && let Some(ver) = daemon_version
                        && !version_supports_remote_attachments(ver)
                    {
                        return Err(format!(
                            "Remote orbit daemon (v{ver}) does not support remote attachment upload; please upgrade it to v0.3.3+"
                        ));
                    }
                    return Err("Timed out waiting for host to acknowledge attachment chunk".into());
                }
            };

            if idx + 1 == total_chunks as usize {
                if !ack.completed {
                    return Err("Daemon did not mark final attachment chunk as completed".into());
                }
                let remote_path = ack
                    .path
                    .ok_or_else(|| "Daemon did not return staged attachment path".to_string())?;
                return Ok(StagedAttachmentInfo {
                    path: remote_path,
                    filename: ack.filename.unwrap_or_else(|| filename.to_string()),
                    size_bytes: ack.size_bytes.map(|n| n as usize).unwrap_or(bytes.len()),
                });
            }
        }

        Err("Attachment upload ended without confirmation".into())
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
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to preview rewind".into());
        };

        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before previewing rewind".to_string()),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session
                .send_wire(WireMessage::PreviewRewindAgent {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    to_seq,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send rewind preview request: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(Ok(view))) => Ok(view),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while previewing rewind".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for daemon rewind preview".to_string())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "rewind preview task cancelled".to_string())?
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
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to rewind this session".into());
        };

        let core = Arc::clone(self);
        let owned_host_id = host_id.to_string();
        let owned_agent_id = agent_id.to_string();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before rewinding session".to_string()),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session
                .send_wire(WireMessage::RewindAgent {
                    request_id: req_id,
                    agent_id: owned_agent_id,
                    to_before_seq,
                    restore_files,
                    restore_paths,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send rewind request: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(view))) => Ok(view),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while rewinding session".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(
                        "Timed out waiting for daemon to rewind session (ensure orbit daemon is up to date)"
                            .to_string(),
                    )
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Rewind task terminated unexpectedly".to_string())?
    }

    /// Fork/branch an existing conversation on `req.host_id` (same directory or fresh git worktree).
    pub async fn fork_agent_on_host(
        self: &Arc<Self>,
        req: ForkAgentRequest,
    ) -> Result<ForkAgentResultView, String> {
        if req.source_agent_id.starts_with("opt_") {
            return Err("Wait for the session to finish initializing before forking".into());
        }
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
            return Err("Host is disconnected; reconnect to fork this session".into());
        };

        let core = Arc::clone(self);
        let owned_host_id = req.host_id.clone();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before forking session".to_string()),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session
                .send_wire(WireMessage::ForkAgent(Box::new(orbit_protocol::ForkAgentRequest {
                    request_id: req_id,
                    source_agent_id: req.source_agent_id,
                    up_to_seq: req.up_to_seq,
                    target: req.target,
                    title: req.title,
                    initial_prompt: req.initial_prompt,
                    parent_agent_id: None,
                    parent_host_id: None,
                })))
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send fork request: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(60), ack_rx).await {
                Ok(Ok(Ok(view))) => Ok(view),
                Ok(Ok(Err(rpc_err))) => Err(rpc_err),
                Ok(Err(_)) => Err("Host disconnected while forking session".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(
                        "Timed out waiting for daemon to fork session (ensure orbit daemon is up to date)"
                            .to_string(),
                    )
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "Fork task terminated unexpectedly".to_string())?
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

    /// Persist a per-conversation composer draft in SQLite (`composer_drafts`).
    pub fn set_composer_draft(&self, draft_key: &str, draft_json: &str) -> Result<(), String> {
        self.store
            .set_composer_draft(draft_key, draft_json, unix_ms_now() as i64)
            .map_err(|e| e.to_string())
    }

    /// Load a previously persisted composer draft from SQLite (`composer_drafts`).
    pub fn get_composer_draft(&self, draft_key: &str) -> Result<Option<String>, String> {
        self.store
            .get_composer_draft(draft_key)
            .map_err(|e| e.to_string())
    }

    /// Delete a persisted composer draft from SQLite (`composer_drafts`).
    pub fn delete_composer_draft(&self, draft_key: &str) -> Result<(), String> {
        self.store
            .delete_composer_draft(draft_key)
            .map_err(|e| e.to_string())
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

            // Reap orphaned pending side-question channels if an older remote daemon never replies.
            let host_for_timeout = req.host_id;
            let core_for_timeout = Arc::clone(&core);
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(135)).await;
                if let Ok(mut guard) = core_for_timeout.hosts.write()
                    && let Some(h) = guard.get_mut(&host_for_timeout)
                    && let Some(st) = h.pending_side_questions.remove(&req_id)
                {
                    st.finish(
                        &req_id.to_string(),
                        String::new(),
                        Some(
                            "Timed out waiting for side question response (ensure remote orbit daemon is up to date)"
                                .to_string(),
                        ),
                        false,
                        None,
                    );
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
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        let request_id = self
            .runtime
            .block_on(self.ask_side_question_on_host(req, tx))?;
        self.runtime.spawn(async move {
            while let Some(ev) = rx.recv().await {
                on_event(ev);
            }
        });
        Ok(request_id)
    }

    /// Predictively pre-warm the host's resident `/btw` side worker (0 LLM tokens consumed).
    pub async fn warm_side_session_on_host(
        &self,
        req: WarmSideSessionRequest,
    ) -> Result<WarmSideSessionResultView, String> {
        let supported = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(&req.host_id).map(|h| h.supports_rich_side_sessions))
            .unwrap_or(false);
        if !supported {
            return Ok(WarmSideSessionResultView {
                scope_key: orbit_protocol::canonical_side_question_scope_key(
                    req.agent_id.as_deref(),
                    &req.cwd,
                ),
                strategy: orbit_protocol::SideQuestionContextStrategy::ContextSnapshot,
                synced_parent_seq: 0,
                warm: false,
            });
        }
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                &req.host_id,
                request_id,
                WireMessage::WarmSideSession {
                    request_id,
                    agent_id: req.agent_id,
                    cwd: req.cwd,
                    provider: req.provider,
                    acp_agent_id: req.acp_agent_id,
                    model: req.model,
                    effort: req.effort,
                    fast_mode: req.fast_mode,
                },
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::SideSessionWarmed { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::SideSessionWarmed {
                scope_key,
                strategy,
                synced_parent_seq,
                warm,
                ..
            } => Ok(WarmSideSessionResultView {
                scope_key,
                strategy,
                synced_parent_seq,
                warm,
            }),
            _ => Err("unexpected daemon reply for warm_side_session".into()),
        }
    }

    pub fn warm_side_session_blocking(
        &self,
        req: WarmSideSessionRequest,
    ) -> Result<WarmSideSessionResultView, String> {
        self.runtime.block_on(self.warm_side_session_on_host(req))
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
        let supported = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.supports_rich_side_sessions))
            .unwrap_or(false);
        if !supported {
            if let Ok(mut guard) = self.hosts.write()
                && let Some(h) = guard.get_mut(host_id)
                && let Some(st) = h.pending_side_questions.remove(&target_uuid)
            {
                st.finish(&target_uuid.to_string(), String::new(), None, true, None);
            }
            return Ok(());
        }
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::CancelSideQuestion {
                    request_id,
                    target_request_id: target_uuid,
                },
                Duration::from_secs(8),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => Ok(()),
            _ => Err("unexpected daemon reply for cancel_side_question".into()),
        }
    }

    pub fn cancel_side_question_blocking(
        &self,
        host_id: &str,
        target_request_id: &str,
    ) -> Result<(), String> {
        self.runtime
            .block_on(self.cancel_side_question_on_host(host_id, target_request_id))
    }

    /// Load the daemon-persisted `/btw` side thread snapshot (projected with native Markdown blocks).
    pub async fn get_side_question_thread_on_host(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
    ) -> Result<Option<SideQuestionThreadView>, String> {
        let supported = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.supports_rich_side_sessions))
            .unwrap_or(false);
        if !supported {
            return Ok(None);
        }
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::GetSideQuestionThread {
                    request_id,
                    agent_id,
                    cwd,
                },
                Duration::from_secs(10),
                move |m| {
                    matches!(
                        m,
                        WireMessage::SideQuestionThreadLoaded { request_id: rid, .. }
                            if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::SideQuestionThreadLoaded { thread, .. } => {
                Ok(thread.map(|t| project_side_question_thread(*t)))
            }
            _ => Err("unexpected daemon reply for get_side_question_thread".into()),
        }
    }

    pub fn get_side_question_thread_blocking(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
    ) -> Result<Option<SideQuestionThreadView>, String> {
        self.runtime
            .block_on(self.get_side_question_thread_on_host(host_id, agent_id, cwd))
    }

    /// Reset the warm `/btw` side worker (re-fork fresh on next turn) and optionally clear persisted history.
    pub async fn reset_side_question_thread_on_host(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
        clear_history: bool,
    ) -> Result<(), String> {
        let supported = self
            .hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id).map(|h| h.supports_rich_side_sessions))
            .unwrap_or(false);
        if !supported {
            return Ok(());
        }
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ResetSideQuestionThread {
                    request_id,
                    agent_id,
                    cwd,
                    clear_history,
                },
                Duration::from_secs(10),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => Ok(()),
            _ => Err("unexpected daemon reply for reset_side_question_thread".into()),
        }
    }

    pub fn reset_side_question_thread_blocking(
        &self,
        host_id: &str,
        agent_id: Option<String>,
        cwd: String,
        clear_history: bool,
    ) -> Result<(), String> {
        self.runtime
            .block_on(self.reset_side_question_thread_on_host(
                host_id,
                agent_id,
                cwd,
                clear_history,
            ))
    }

    /// Promote a `/btw` side thread into a full read-write Orbit session (same directory or new git worktree).
    pub async fn promote_side_question_to_session_on_host(
        self: &Arc<Self>,
        req: PromoteSideQuestionRequest,
    ) -> Result<ForkAgentResultView, String> {
        let session = {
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
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to promote this side thread".into());
        };

        let core = Arc::clone(self);
        let owned_host_id = req.host_id.clone();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&owned_host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before promoting side thread".into()),
                        None => Some(format!("host `{owned_host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".into()),
                }
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            let wire_msg = WireMessage::PromoteSideQuestionToSession {
                request_id: req_id,
                agent_id: req.agent_id,
                cwd: req.cwd,
                target: Box::new(req.target),
                title: req.title,
                initial_prompt: req.initial_prompt,
            };
            if let Err(e) = session.send_wire(wire_msg).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&owned_host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to promote side thread: {e}")));
                return;
            }

            let outcome = match tokio::time::timeout(Duration::from_secs(30), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while promoting side thread".into()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&owned_host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for side thread promotion".into())
                }
            };
            let _ = res_tx.send(outcome);
        });

        res_rx
            .await
            .map_err(|_| "promote side question task aborted".to_string())?
    }

    pub fn promote_side_question_to_session_blocking(
        self: &Arc<Self>,
        req: PromoteSideQuestionRequest,
    ) -> Result<ForkAgentResultView, String> {
        self.runtime
            .block_on(self.promote_side_question_to_session_on_host(req))
    }
}
