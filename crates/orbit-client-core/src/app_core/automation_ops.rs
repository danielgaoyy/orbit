//! Schedules, hooks, triggers, timers, voice, M3/M4/M5, FIM, guardian, IM, push, routing, QA, accounts, goals, monitors, browser, and workflows.

use super::*;

impl OrbitAppCore {
    #[allow(clippy::too_many_arguments)]
    pub fn create_schedule(
        self: &Arc<Self>,
        host_id: &str,
        name: String,
        cron_expr: String,
        timezone: Option<String>,
        prompt: String,
        target: ScheduleTarget,
        max_runs: Option<u32>,
    ) {
        let mesh_scope = MeshScope::new(self.active_mesh_id(), Vec::<String>::new());
        self.dispatch_wire_queued(
            host_id,
            WireMessage::CreateSchedule(Box::new(orbit_protocol::CreateScheduleRequest {
                request_id: Uuid::new_v4(),
                name,
                cron_expr,
                timezone,
                prompt,
                target,
                max_runs,
                expires_at: None,
                created_by_agent: None,
                mesh_scope,
            })),
        );
    }

    #[allow(clippy::too_many_arguments)]
    pub fn update_schedule(
        self: &Arc<Self>,
        host_id: &str,
        schedule_id: &str,
        name: Option<String>,
        cron_expr: Option<String>,
        timezone: Option<String>,
        prompt: Option<String>,
        max_runs: Option<u32>,
        archive_on_finish: Option<bool>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::UpdateSchedule(Box::new(orbit_protocol::UpdateScheduleRequest {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
                name,
                cron_expr,
                timezone,
                prompt,
                max_runs,
                expires_at: None,
                archive_on_finish,
            })),
        );
    }

    pub fn pause_schedule(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::PauseSchedule {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
    }

    pub fn resume_schedule(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ResumeSchedule {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
    }

    pub fn run_schedule_once(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::RunScheduleOnce {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
    }

    pub fn delete_schedule(self: &Arc<Self>, host_id: &str, schedule_id: &str) {
        if let Ok(mut guard) = self.hosts.write()
            && let Some(h) = guard.get_mut(host_id)
        {
            h.schedules.retain(|s| s.schedule_id != schedule_id);
        }
        self.dispatch_wire_queued(
            host_id,
            WireMessage::DeleteSchedule {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
            },
        );
        self.emit(|revision| CoreNotification::HostChanged {
            revision,
            host_id: host_id.to_string(),
        });
    }

    pub fn fetch_schedule_runs(
        self: &Arc<Self>,
        host_id: &str,
        schedule_id: &str,
        limit: Option<u32>,
    ) {
        self.dispatch_wire_queued(
            host_id,
            WireMessage::ListScheduleRuns {
                request_id: Uuid::new_v4(),
                schedule_id: schedule_id.to_string(),
                limit,
            },
        );
    }

    pub async fn fetch_schedule_runs_confirmed(
        &self,
        host_id: &str,
        schedule_id: &str,
        limit: Option<u32>,
    ) -> Result<Vec<ScheduleRunRecord>, String> {
        let request_id = Uuid::new_v4();
        let WireMessage::ScheduleRunsSnapshot { schedule_id, runs, .. } = self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ListScheduleRuns { request_id, schedule_id: schedule_id.to_string(), limit },
                Duration::from_secs(15),
                move |m| matches!(m, WireMessage::ScheduleRunsSnapshot { request_id: rid, .. } if *rid == request_id),
            )
            .await?
        else {
            return Err("unexpected daemon reply for list_schedule_runs".into());
        };
        self.update_confirmed_host(host_id, |state| {
            state.schedule_runs.insert(schedule_id, runs.clone());
        });
        Ok(runs)
    }

    pub fn schedule_runs(&self, host_id: &str, schedule_id: &str) -> Vec<ScheduleRunRecord> {
        self.hosts
            .read()
            .ok()
            .and_then(|g| g.get(host_id)?.schedule_runs.get(schedule_id).cloned())
            .unwrap_or_default()
    }

    pub(super) async fn dispatch_lifecycle_hooks_snapshot_on_host<F>(
        self: &Arc<Self>,
        host_id: String,
        build_wire: F,
        op_label: &'static str,
    ) -> Result<LifecycleHooksSnapshotView, String>
    where
        F: FnOnce(Uuid) -> WireMessage + Send + 'static,
    {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Err(format!("Host is disconnected; reconnect to {op_label}"));
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some(format!("Host disconnected before {op_label}")),
                        None => Some(format!("host `{host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session.send_wire(build_wire(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to {op_label}: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(format!("Host disconnected while trying to {op_label}")),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(format!(
                        "Timed out waiting for daemon to {op_label} (ensure orbit daemon is up to date)"
                    ))
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    pub async fn list_lifecycle_hooks_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
    ) -> Result<LifecycleHooksSnapshotView, String> {
        self.dispatch_lifecycle_hooks_snapshot_on_host(
            host_id.to_string(),
            move |request_id| WireMessage::ListLifecycleHooks { request_id, cwd },
            "list lifecycle hooks",
        )
        .await
    }

    pub async fn upsert_lifecycle_hook_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
        hook: LifecycleHookRule,
    ) -> Result<LifecycleHooksSnapshotView, String> {
        self.dispatch_lifecycle_hooks_snapshot_on_host(
            host_id.to_string(),
            move |request_id| WireMessage::UpsertLifecycleHook {
                request_id,
                cwd,
                hook: Box::new(hook),
            },
            "save lifecycle hook",
        )
        .await
    }

    pub async fn delete_lifecycle_hook_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
        hook_id: String,
        scope: HookScope,
    ) -> Result<LifecycleHooksSnapshotView, String> {
        self.dispatch_lifecycle_hooks_snapshot_on_host(
            host_id.to_string(),
            move |request_id| WireMessage::DeleteLifecycleHook {
                request_id,
                cwd,
                hook_id,
                scope,
            },
            "delete lifecycle hook",
        )
        .await
    }

    pub async fn test_lifecycle_hook_on_host(
        self: &Arc<Self>,
        host_id: &str,
        cwd: Option<String>,
        hook_id: String,
        sample_payload: serde_json::Value,
    ) -> Result<HookExecutionRecord, String> {
        let host_id = host_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to test lifecycle hook".to_string());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before test lifecycle hook".to_string()),
                        None => Some(format!("host `{host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session
                .send_wire(WireMessage::TestLifecycleHook {
                    request_id: req_id,
                    cwd,
                    hook_id,
                    sample_payload,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to test lifecycle hook: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(35), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while waiting for hook dry-run test".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for lifecycle hook test result".to_string())
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| "test lifecycle hook task cancelled".to_string())?
    }

    pub(super) async fn dispatch_event_triggers_snapshot_on_host<F>(
        self: &Arc<Self>,
        host_id: String,
        build_msg: F,
        op_label: &'static str,
    ) -> Result<EventTriggersSnapshotView, String>
    where
        F: FnOnce(Uuid) -> WireMessage + Send + 'static,
    {
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Err(format!("Host is disconnected; reconnect to {op_label}"));
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some(format!("Host disconnected before {op_label}")),
                        None => Some(format!("host `{host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session.send_wire(build_msg(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to {op_label}: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(format!("Host disconnected while waiting to {op_label}")),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(format!(
                        "Timed out waiting for daemon to {op_label} (ensure orbit daemon is up to date)"
                    ))
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    pub async fn list_event_triggers_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<EventTriggersSnapshotView, String> {
        self.dispatch_event_triggers_snapshot_on_host(
            host_id.to_string(),
            move |request_id| WireMessage::ListEventTriggers { request_id },
            "list event triggers",
        )
        .await
    }

    pub async fn upsert_event_trigger_on_host(
        self: &Arc<Self>,
        req: UpsertEventTriggerRequest,
    ) -> Result<EventTriggersSnapshotView, String> {
        let host_id = req.host_id;
        self.dispatch_event_triggers_snapshot_on_host(
            host_id,
            move |request_id| {
                WireMessage::UpsertEventTrigger(Box::new(
                    orbit_protocol::UpsertEventTriggerRequest {
                        request_id,
                        trigger_id: req.trigger_id,
                        name: req.name,
                        source: req.source,
                        event_filters: req.event_filters,
                        prompt_template: req.prompt_template,
                        target: req.target,
                        secret: req.secret,
                        keep_existing_secret: req.keep_existing_secret,
                        github_poll: req.github_poll,
                        github_token: req.github_token,
                        keep_existing_token: req.keep_existing_token,
                        enabled: req.enabled,
                    },
                ))
            },
            "save event trigger",
        )
        .await
    }

    pub async fn delete_event_trigger_on_host(
        self: &Arc<Self>,
        host_id: &str,
        trigger_id: String,
    ) -> Result<EventTriggersSnapshotView, String> {
        self.dispatch_event_triggers_snapshot_on_host(
            host_id.to_string(),
            move |request_id| WireMessage::DeleteEventTrigger {
                request_id,
                trigger_id,
            },
            "delete event trigger",
        )
        .await
    }

    pub async fn test_event_trigger_on_host(
        self: &Arc<Self>,
        host_id: &str,
        trigger_id: String,
        sample_event_type: String,
        sample_payload: serde_json::Value,
    ) -> Result<EventTriggerDelivery, String> {
        let host_id = host_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?
                .session
                .clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to test event trigger".to_string());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();

        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();

            let register_err = {
                match core.hosts.write() {
                    Ok(mut guard) => match guard.get_mut(&host_id) {
                        Some(h) if h.session.is_some() => {
                            h.pending_rpcs.insert_typed(req_id, ack_tx);
                            None
                        }
                        Some(_) => Some("Host disconnected before test event trigger".to_string()),
                        None => Some(format!("host `{host_id}` removed")),
                    },
                    Err(_) => Some("host state lock poisoned".to_string()),
                }
            };

            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }

            if let Err(e) = session
                .send_wire(WireMessage::TestEventTrigger {
                    request_id: req_id,
                    trigger_id,
                    sample_event_type,
                    sample_payload,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to test event trigger: {e}")));
                return;
            }

            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while waiting for event trigger test".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for event trigger test result".to_string())
                }
            };
            let _ = res_tx.send(out);
        });

        res_rx
            .await
            .map_err(|_| "test event trigger task cancelled".to_string())?
    }

    /// Arm a new one-shot conditional timer on any connected host.
    pub async fn create_conditional_timer_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        duration_seconds: u64,
        prompt: String,
        condition: TimerCondition,
    ) -> Result<ConditionalTimerRecord, String> {
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::CreateConditionalTimer {
                request_id: req_id,
                agent_id,
                duration_seconds,
                prompt,
                condition,
            },
            "create conditional timer",
            Duration::from_secs(15),
        )
        .await
    }

    /// List armed (and optionally resolved) one-shot conditional timers on any connected host.
    pub async fn list_conditional_timers_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: Option<String>,
        include_resolved: bool,
    ) -> Result<Vec<ConditionalTimerRecord>, String> {
        let host_id = host_id.to_string();
        let update_host_cache = agent_id.is_none() && include_resolved;
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to list timers".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        if update_host_cache {
                            h.background_timer_list_reqs.insert(req_id);
                        }
                        None
                    }
                    Some(_) => Some("Host disconnected before listing timers".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ListConditionalTimers {
                    request_id: req_id,
                    agent_id,
                    include_resolved,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                    h.background_timer_list_reqs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to list conditional timers: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while listing timers".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                        h.background_timer_list_reqs.remove(&req_id);
                    }
                    Err("Timed out waiting for daemon to list timers".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "list conditional timers task cancelled".to_string())?
    }

    /// Manually cancel an armed conditional timer on any connected host.
    pub async fn cancel_conditional_timer_on_host(
        self: &Arc<Self>,
        host_id: &str,
        timer_id: &str,
    ) -> Result<ConditionalTimerRecord, String> {
        self.dispatch_conditional_timer_update_rpc(
            host_id.to_string(),
            {
                let timer_id = timer_id.to_string();
                move |request_id| WireMessage::CancelConditionalTimer {
                    request_id,
                    timer_id,
                }
            },
            "cancel conditional timer",
        )
        .await
    }

    /// Immediately fire an armed conditional timer on any connected host.
    pub async fn fire_conditional_timer_now_on_host(
        self: &Arc<Self>,
        host_id: &str,
        timer_id: &str,
    ) -> Result<ConditionalTimerRecord, String> {
        self.dispatch_conditional_timer_update_rpc(
            host_id.to_string(),
            {
                let timer_id = timer_id.to_string();
                move |request_id| WireMessage::FireConditionalTimerNow {
                    request_id,
                    timer_id,
                }
            },
            "fire conditional timer",
        )
        .await
    }

    pub(super) async fn dispatch_conditional_timer_update_rpc(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
    ) -> Result<ConditionalTimerRecord, String> {
        self.send_rpc(&host_id, build_wire, op_label, Duration::from_secs(15))
            .await
    }

    pub(super) async fn voice_rpc(
        &self,
        host_id: &str,
        msg: WireMessage,
    ) -> Result<WireMessage, VoiceRpcError> {
        let session = self
            .require_online_session(host_id)
            .map_err(VoiceRpcError::transport)?;
        self.runtime
            .spawn(async move { session.request_voice(msg).await })
            .await
            .map_err(|e| VoiceRpcError::transport(e.to_string()))?
    }

    pub(super) async fn voice_state_rpc(
        &self,
        host_id: &str,
        msg: WireMessage,
    ) -> Result<VoiceConfigState, VoiceRpcError> {
        match self.voice_rpc(host_id, msg).await? {
            WireMessage::VoiceConfigState { state, .. } => Ok(*state),
            _ => Err(VoiceRpcError::unexpected()),
        }
    }

    pub async fn get_voice_config(&self, host_id: &str) -> Result<VoiceConfigState, VoiceRpcError> {
        self.voice_state_rpc(
            host_id,
            WireMessage::GetVoiceConfig {
                request_id: Uuid::new_v4(),
            },
        )
        .await
    }

    pub async fn update_voice_config(
        &self,
        host_id: &str,
        config: VoiceConfig,
    ) -> Result<VoiceConfigState, VoiceRpcError> {
        self.voice_state_rpc(
            host_id,
            WireMessage::UpdateVoiceConfig {
                request_id: Uuid::new_v4(),
                config: Box::new(config),
            },
        )
        .await
    }

    pub async fn download_voice_model(
        &self,
        host_id: &str,
        model_id: String,
    ) -> Result<VoiceConfigState, VoiceRpcError> {
        self.voice_state_rpc(
            host_id,
            WireMessage::DownloadVoiceModel {
                request_id: Uuid::new_v4(),
                model_id,
            },
        )
        .await
    }

    pub async fn delete_voice_model(
        &self,
        host_id: &str,
        model_id: String,
    ) -> Result<VoiceConfigState, VoiceRpcError> {
        self.voice_state_rpc(
            host_id,
            WireMessage::DeleteVoiceModel {
                request_id: Uuid::new_v4(),
                model_id,
            },
        )
        .await
    }

    pub async fn transcribe_voice_audio(
        &self,
        host_id: &str,
        pcm16_le_base64: String,
        sample_rate_hz: u32,
        language: Option<String>,
        agent_id: Option<String>,
    ) -> Result<VoiceTranscriptionResult, VoiceRpcError> {
        match self
            .voice_rpc(
                host_id,
                WireMessage::TranscribeVoiceAudio {
                    request_id: Uuid::new_v4(),
                    pcm16_le_base64,
                    sample_rate_hz,
                    language,
                    agent_id,
                },
            )
            .await?
        {
            WireMessage::VoiceTranscriptionResult { result, .. } => Ok(result),
            _ => Err(VoiceRpcError::unexpected()),
        }
    }

    /// Apply the host's intent and permission policy to client-recognized speech.
    pub async fn parse_voice_transcript(
        &self,
        host_id: &str,
        text: String,
        language: Option<String>,
        agent_id: Option<String>,
    ) -> Result<VoiceTranscriptionResult, VoiceRpcError> {
        match self
            .voice_rpc(
                host_id,
                WireMessage::ParseVoiceTranscript {
                    request_id: Uuid::new_v4(),
                    text,
                    language,
                    agent_id,
                },
            )
            .await?
        {
            WireMessage::VoiceTranscriptionResult { result, .. } => Ok(result),
            _ => Err(VoiceRpcError::unexpected()),
        }
    }

    /// Recheck and claim the exact permission before dispatching a one-time approval.
    pub async fn approve_voice_permission(
        &self,
        host_id: &str,
        agent_id: String,
        permission_request_id: String,
        confirmed: bool,
    ) -> Result<VoiceApprovalSafety, VoiceRpcError> {
        match self
            .voice_rpc(
                host_id,
                WireMessage::ApproveVoicePermission {
                    request_id: Uuid::new_v4(),
                    agent_id,
                    permission_request_id,
                    confirmed,
                },
            )
            .await?
        {
            WireMessage::VoicePermissionResult { safety, .. } => Ok(safety),
            _ => Err(VoiceRpcError::unexpected()),
        }
    }

    pub async fn synthesize_voice_speech(
        &self,
        host_id: &str,
        text: String,
        language: Option<String>,
        voice_id: Option<String>,
    ) -> Result<VoiceSpeechResult, VoiceRpcError> {
        match self
            .voice_rpc(
                host_id,
                WireMessage::SynthesizeVoiceSpeech {
                    request_id: Uuid::new_v4(),
                    text,
                    language,
                    voice_id,
                },
            )
            .await?
        {
            WireMessage::VoiceSpeechResult { result, .. } => Ok(result),
            _ => Err(VoiceRpcError::unexpected()),
        }
    }

    // --- M3 Security, Audit Chain, Diagnostics, Context Compaction & IDE Migration ---

    pub async fn get_sandbox_config(&self, host_id: &str) -> Result<Option<SandboxPolicy>, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::GetSandboxConfig { request_id },
                Duration::from_secs(15),
                move |m| {
                    matches!(
                        m,
                        WireMessage::SandboxConfig { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::SandboxConfig { sandbox_policy, .. } => Ok(sandbox_policy),
            _ => Err("unexpected daemon reply for get_sandbox_config".into()),
        }
    }

    pub async fn update_sandbox_config(
        &self,
        host_id: &str,
        sandbox_policy: Option<SandboxPolicy>,
    ) -> Result<Option<SandboxPolicy>, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::UpdateSandboxConfig {
                    request_id,
                    sandbox_policy,
                },
                Duration::from_secs(15),
                move |m| {
                    matches!(
                        m,
                        WireMessage::SandboxConfig { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::SandboxConfig { sandbox_policy, .. } => Ok(sandbox_policy),
            _ => Err("unexpected daemon reply for update_sandbox_config".into()),
        }
    }

    pub async fn get_audit_chain_status(
        &self,
        host_id: &str,
    ) -> Result<AuditChainVerification, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::GetAuditChainStatus { request_id },
                Duration::from_secs(30),
                move |m| {
                    matches!(
                        m,
                        WireMessage::AuditChainStatus { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::AuditChainStatus { verification, .. } => Ok(verification),
            _ => Err("unexpected daemon reply for get_audit_chain_status".into()),
        }
    }

    pub async fn export_audit_chain(
        &self,
        host_id: &str,
        after_seq: u64,
    ) -> Result<AuditChainExportView, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ExportAuditChain {
                    request_id,
                    after_seq,
                },
                Duration::from_secs(30),
                move |m| {
                    matches!(
                        m,
                        WireMessage::AuditChainExport { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::AuditChainExport {
                jsonl,
                next_after_seq,
                ..
            } => Ok(AuditChainExportView {
                jsonl,
                next_after_seq,
            }),
            _ => Err("unexpected daemon reply for export_audit_chain".into()),
        }
    }

    pub async fn export_diagnostic_bundle(
        &self,
        host_id: &str,
    ) -> Result<serde_json::Value, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ExportDiagnosticBundle { request_id },
                Duration::from_secs(30),
                move |m| {
                    matches!(
                        m,
                        WireMessage::DiagnosticBundleReady { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::DiagnosticBundleReady { bundle, .. } => Ok(bundle),
            _ => Err("unexpected daemon reply for export_diagnostic_bundle".into()),
        }
    }

    pub async fn compact_agent_context(&self, host_id: &str, agent_id: &str) -> Result<(), String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::CompactAgentContext {
                    request_id,
                    agent_id: agent_id.to_string(),
                },
                Duration::from_secs(60),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => Ok(()),
            _ => Err("unexpected daemon reply for compact_agent_context".into()),
        }
    }

    pub async fn inspect_external_ide_migration(
        &self,
        host_id: &str,
        source: Option<String>,
        cwd: Option<String>,
        conflict: MigrationConflict,
    ) -> Result<serde_json::Value, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::InspectExternalIdeMigration {
                    request_id,
                    from: source,
                    cwd,
                    conflict,
                },
                Duration::from_secs(30),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ExternalIdeMigrationResult { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ExternalIdeMigrationResult { items, .. } => Ok(items),
            _ => Err("unexpected daemon reply for inspect_external_ide_migration".into()),
        }
    }

    pub async fn execute_external_ide_migration(
        &self,
        host_id: &str,
        source: Option<String>,
        cwd: Option<String>,
        conflict: MigrationConflict,
    ) -> Result<serde_json::Value, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ExecuteExternalIdeMigration {
                    request_id,
                    from: source,
                    cwd,
                    conflict,
                },
                Duration::from_secs(45),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ExternalIdeMigrationResult { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ExternalIdeMigrationResult { items, .. } => Ok(items),
            _ => Err("unexpected daemon reply for execute_external_ide_migration".into()),
        }
    }

    // --- M4 Project Memory ---

    pub async fn list_project_memories(
        &self,
        host_id: &str,
        cwd: &str,
        status: Option<MemoryStatus>,
        category: Option<MemoryCategory>,
        query: Option<String>,
        limit: Option<u32>,
    ) -> Result<Vec<ProjectMemoryItem>, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ListProjectMemories {
                    request_id,
                    cwd: cwd.to_string(),
                    status,
                    category,
                    query,
                    limit,
                },
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ProjectMemoriesList { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ProjectMemoriesList { items, .. } => Ok(items),
            _ => Err("unexpected daemon reply for list_project_memories".into()),
        }
    }

    pub async fn upsert_project_memory(
        &self,
        req: UpsertProjectMemoryRequest,
    ) -> Result<ProjectMemoryItem, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                &req.host_id,
                request_id,
                WireMessage::UpsertProjectMemory(Box::new(orbit_protocol::UpsertProjectMemoryRequest {
                    request_id,
                    cwd: req.cwd,
                    id: req.id,
                    title: req.title,
                    content: req.content,
                    category: req.category,
                    status: req.status,
                    file_paths: req.file_paths,
                    tags: req.tags,
                })),
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ProjectMemorySaved { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ProjectMemorySaved { item, .. } => Ok(*item),
            _ => Err("unexpected daemon reply for upsert_project_memory".into()),
        }
    }

    pub async fn confirm_project_memory(
        &self,
        host_id: &str,
        cwd: &str,
        memory_id: &str,
    ) -> Result<ProjectMemoryItem, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ConfirmProjectMemory {
                    request_id,
                    cwd: cwd.to_string(),
                    id: memory_id.to_string(),
                },
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ProjectMemorySaved { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ProjectMemorySaved { item, .. } => Ok(*item),
            _ => Err("unexpected daemon reply for confirm_project_memory".into()),
        }
    }

    pub async fn delete_project_memory(
        &self,
        host_id: &str,
        cwd: &str,
        memory_id: &str,
    ) -> Result<bool, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::DeleteProjectMemory {
                    request_id,
                    cwd: cwd.to_string(),
                    id: memory_id.to_string(),
                },
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ProjectMemoryDeleted { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ProjectMemoryDeleted { deleted, .. } => Ok(deleted),
            _ => Err("unexpected daemon reply for delete_project_memory".into()),
        }
    }

    pub async fn recall_project_memory(
        &self,
        host_id: &str,
        cwd: &str,
        query: &str,
        limit: Option<u32>,
        include_unconfirmed: Option<bool>,
    ) -> Result<Vec<ProjectMemorySearchHit>, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::RecallProjectMemories {
                    request_id,
                    cwd: cwd.to_string(),
                    query: query.to_string(),
                    limit,
                    include_unconfirmed,
                },
                Duration::from_secs(20),
                move |m| {
                    matches!(
                        m,
                        WireMessage::ProjectMemoryRecallResult { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::ProjectMemoryRecallResult { hits, .. } => Ok(hits),
            _ => Err("unexpected daemon reply for recall_project_memory".into()),
        }
    }

    // --- M5 WASM Plugins ---

    pub async fn list_plugins(&self, host_id: &str) -> Result<Vec<InstalledPluginView>, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::ListPlugins { request_id },
                Duration::from_secs(15),
                move |m| {
                    matches!(
                        m,
                        WireMessage::PluginsList { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::PluginsList { plugins, .. } => Ok(plugins),
            _ => Err("unexpected daemon reply for list_plugins".into()),
        }
    }

    pub async fn install_plugin(
        &self,
        host_id: &str,
        source_path: &str,
        enable: bool,
    ) -> Result<InstalledPluginView, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::InstallPlugin {
                    request_id,
                    source: source_path.to_string(),
                    enable,
                },
                Duration::from_secs(120),
                move |m| {
                    matches!(
                        m,
                        WireMessage::PluginInstalled { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::PluginInstalled { plugin, .. } => Ok(*plugin),
            _ => Err("unexpected daemon reply for install_plugin".into()),
        }
    }

    pub async fn set_plugin_enabled(
        &self,
        host_id: &str,
        plugin_id: &str,
        enabled: bool,
    ) -> Result<(), String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::SetPluginEnabled {
                    request_id,
                    plugin_id: plugin_id.to_string(),
                    enabled,
                },
                Duration::from_secs(15),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => Ok(()),
            _ => Err("unexpected daemon reply for set_plugin_enabled".into()),
        }
    }

    pub async fn uninstall_plugin(&self, host_id: &str, plugin_id: &str) -> Result<(), String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::UninstallPlugin {
                    request_id,
                    plugin_id: plugin_id.to_string(),
                },
                Duration::from_secs(15),
                move |m| matches!(m, WireMessage::Ack { request_id: rid } if *rid == request_id),
            )
            .await?
        {
            WireMessage::Ack { .. } => Ok(()),
            _ => Err("unexpected daemon reply for uninstall_plugin".into()),
        }
    }

    pub async fn invoke_plugin_op(
        &self,
        host_id: &str,
        plugin_id: &str,
        op: &str,
        args_json: serde_json::Value,
        cwd: Option<String>,
    ) -> Result<serde_json::Value, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::InvokePluginOp {
                    request_id,
                    plugin_id: plugin_id.to_string(),
                    op: op.to_string(),
                    cwd,
                    input: args_json,
                },
                Duration::from_secs(30),
                move |m| {
                    matches!(
                        m,
                        WireMessage::PluginOpResult { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::PluginOpResult { result, .. } => Ok(result),
            _ => Err("unexpected daemon reply for invoke_plugin_op".into()),
        }
    }

    pub async fn render_plugin_ui(
        &self,
        host_id: &str,
        plugin_id: &str,
        slot: OrbitPluginUiSlot,
        cwd: Option<String>,
        action_id: Option<String>,
        payload: Option<serde_json::Value>,
    ) -> Result<OrbitPluginUiSpec, String> {
        let request_id = Uuid::new_v4();
        match self
            .correlated_host_rpc(
                host_id,
                request_id,
                WireMessage::RenderPluginUi {
                    request_id,
                    plugin_id: plugin_id.to_string(),
                    slot,
                    cwd,
                    action_id,
                    payload,
                },
                Duration::from_secs(30),
                move |m| {
                    matches!(
                        m,
                        WireMessage::PluginUiRendered { request_id: rid, .. } if *rid == request_id
                    )
                },
            )
            .await?
        {
            WireMessage::PluginUiRendered { spec, .. } => Ok(spec),
            _ => Err("unexpected daemon reply for render_plugin_ui".into()),
        }
    }

    /// Fetch the policy for this host, allowing concurrent config reads and writes.
    pub async fn get_fim_config(self: &Arc<Self>, host_id: &str) -> Result<FimConfig, String> {
        self.fim_config_rpc(host_id, None).await
    }

    pub async fn update_fim_config(
        self: &Arc<Self>,
        host_id: &str,
        config: FimConfig,
    ) -> Result<FimConfig, String> {
        self.fim_config_rpc(host_id, Some(config)).await
    }

    pub(super) async fn fim_config_rpc(
        self: &Arc<Self>,
        host_id: &str,
        config: Option<FimConfig>,
    ) -> Result<FimConfig, String> {
        let op_label = if config.is_some() {
            "update FIM configuration"
        } else {
            "load FIM configuration"
        };
        self.send_rpc(
            host_id,
            move |request_id| match config {
                Some(config) => WireMessage::UpdateFimConfig { request_id, config },
                None => WireMessage::GetFimConfig { request_id },
            },
            op_label,
            Duration::from_secs(10),
        )
        .await
    }

    pub async fn predict_inline_edit(
        self: &Arc<Self>,
        host_id: &str,
        input: InlineEditInput,
    ) -> Result<InlineEditResult, String> {
        let InlineEditInput {
            cwd,
            file_path,
            language,
            prefix,
            suffix,
            cursor_line,
            cursor_col,
        } = input;
        self.send_rpc(
            host_id,
            move |request_id| WireMessage::PredictInlineEdit {
                request_id,
                cwd,
                file_path,
                language,
                prefix,
                suffix,
                cursor_line,
                cursor_col,
            },
            "predict inline edit",
            Duration::from_secs(7),
        )
        .await
    }

    pub async fn run_pr_patrol(
        self: &Arc<Self>,
        host_id: &str,
        cwd: String,
        base_ref: Option<String>,
        head_ref: Option<String>,
        pr_number: Option<u64>,
        post_github_comments: bool,
    ) -> Result<PrPatrolReport, String> {
        self.send_rpc(
            host_id,
            move |request_id| WireMessage::RunPrPatrol {
                request_id,
                cwd,
                base_ref,
                head_ref,
                pr_number,
                post_github_comments,
            },
            "run PR Patrol",
            Duration::from_secs(130),
        )
        .await
    }

    /// Fetch Guardian auto-approval policy and recent audit entries from any connected host.
    pub async fn get_guardian_config_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<GuardianConfigSnapshotView, String> {
        self.dispatch_guardian_config_rpc(
            host_id.to_string(),
            |request_id| WireMessage::GetGuardianConfig { request_id },
            "load Guardian configuration",
            Duration::from_secs(15),
        )
        .await
    }

    /// Persist updated Guardian auto-approval policy on any connected host.
    pub async fn update_guardian_config_on_host(
        self: &Arc<Self>,
        host_id: &str,
        config: GuardianPolicyConfig,
    ) -> Result<GuardianConfigSnapshotView, String> {
        self.dispatch_guardian_config_rpc(
            host_id.to_string(),
            move |request_id| WireMessage::UpdateGuardianConfig { request_id, config },
            "update Guardian configuration",
            Duration::from_secs(15),
        )
        .await
    }

    pub(super) async fn dispatch_guardian_config_rpc(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<GuardianConfigSnapshotView, String> {
        self.send_rpc(&host_id, build_wire, op_label, timeout).await
    }

    /// List persistent permission rules configured on a connected host (optionally filtered to a project).
    pub async fn list_permission_rules_on_host(
        self: &Arc<Self>,
        host_id: &str,
        project_cwd: Option<String>,
    ) -> Result<Vec<PermissionRuleRecord>, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::ListPermissionRules {
                request_id: req_id,
                project_cwd,
            },
            "list permission rules",
            Duration::from_secs(15),
        )
        .await
    }

    /// Create or update a persistent permission rule on a connected host.
    pub async fn upsert_permission_rule_on_host(
        self: &Arc<Self>,
        host_id: &str,
        rule: UpsertPermissionRuleInput,
    ) -> Result<PermissionRuleRecord, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::UpsertPermissionRule {
                request_id: req_id,
                rule,
            },
            "save permission rule",
            Duration::from_secs(15),
        )
        .await
    }

    /// Delete/revoke a persistent permission rule on a connected host.
    pub async fn delete_permission_rule_on_host(
        self: &Arc<Self>,
        host_id: &str,
        rule_id: String,
    ) -> Result<bool, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::DeletePermissionRule {
                request_id: req_id,
                rule_id,
            },
            "revoke permission rule",
            Duration::from_secs(15),
        )
        .await
    }

    /// List configured bidirectional IM channels and active thread bindings on any connected host.
    pub async fn list_im_channels_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<ImChannelsSnapshotView, String> {
        self.dispatch_im_channels_rpc(
            host_id.to_string(),
            |request_id| WireMessage::ListImChannels { request_id },
            "load IM channels",
            Duration::from_secs(15),
        )
        .await
    }

    /// Create or update an IM channel on any connected host.
    pub async fn upsert_im_channel_on_host(
        self: &Arc<Self>,
        host_id: &str,
        req: UpsertImChannelRequest,
    ) -> Result<ImChannelsSnapshotView, String> {
        self.dispatch_im_channels_rpc(
            host_id.to_string(),
            move |request_id| {
                WireMessage::UpsertImChannel(Box::new(orbit_protocol::UpsertImChannelRequest {
                    request_id,
                    channel_id: req.channel_id,
                    name: req.name,
                    platform: req.platform,
                    enabled: req.enabled,
                    transport_mode: req.transport_mode,
                    app_id: req.app_id,
                    primary_secret: req.primary_secret,
                    signing_secret: req.signing_secret,
                    app_token: req.app_token,
                    public_key: req.public_key,
                    keep_existing_secrets: req.keep_existing_secrets,
                    allowed_chat_ids: req.allowed_chat_ids,
                    allowed_user_ids: req.allowed_user_ids,
                    default_workspace_cwd: req.default_workspace_cwd,
                    default_provider: req.default_provider,
                    default_mode: req.default_mode,
                    forward_approvals: req.forward_approvals,
                    routing_mode: req.routing_mode,
                    router_mirror_policy: req.router_mirror_policy,
                }))
            },
            "save IM channel",
            Duration::from_secs(15),
        )
        .await
    }

    /// Delete an IM channel and its bindings on any connected host.
    pub async fn delete_im_channel_on_host(
        self: &Arc<Self>,
        host_id: &str,
        channel_id: String,
    ) -> Result<ImChannelsSnapshotView, String> {
        self.dispatch_im_channels_rpc(
            host_id.to_string(),
            move |request_id| WireMessage::DeleteImChannel {
                request_id,
                channel_id,
            },
            "delete IM channel",
            Duration::from_secs(15),
        )
        .await
    }

    /// Send a test message through an IM channel on any connected host.
    pub async fn test_im_channel_on_host(
        self: &Arc<Self>,
        host_id: &str,
        channel_id: String,
        target_chat_id: String,
        message: String,
    ) -> Result<ImChannelTestResultView, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::TestImChannel {
                request_id: req_id,
                channel_id,
                target_chat_id,
                message,
            },
            "test IM channel",
            Duration::from_secs(20),
        )
        .await
    }

    pub(super) async fn dispatch_im_channels_rpc(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<ImChannelsSnapshotView, String> {
        self.send_rpc(&host_id, build_wire, op_label, timeout).await
    }

    /// List registered mobile push devices and push preferences on any connected host.
    pub async fn list_push_devices_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<PushDevicesSnapshotView, String> {
        self.dispatch_push_snapshot_rpc(
            host_id.to_string(),
            |request_id| WireMessage::ListPushDevices { request_id },
            "load push notification settings",
            Duration::from_secs(15),
        )
        .await
    }

    /// Register or update a mobile push device token on any connected host.
    pub async fn register_push_device_on_host(
        self: &Arc<Self>,
        host_id: &str,
        req: RegisterPushDeviceRequest,
    ) -> Result<PushDevicesSnapshotView, String> {
        self.dispatch_push_snapshot_rpc(
            host_id.to_string(),
            move |request_id| WireMessage::RegisterPushDevice {
                request_id,
                device_id: req.device_id,
                platform: req.platform,
                device_name: req.device_name,
                device_token: req.device_token,
                live_activity_token: req.live_activity_token,
                sandbox: req.sandbox,
            },
            "register push device",
            Duration::from_secs(15),
        )
        .await
    }

    pub async fn register_live_activity_token(
        self: &Arc<Self>,
        host_id: &str,
        device_id: String,
        live_activity_token: Option<String>,
    ) -> Result<PushDevicesSnapshotView, String> {
        self.dispatch_push_snapshot_rpc(
            host_id.to_owned(),
            move |request_id| WireMessage::RegisterLiveActivityToken {
                request_id,
                device_id,
                live_activity_token,
            },
            "register live activity",
            Duration::from_secs(15),
        )
        .await
    }

    /// Unregister a mobile push device on any connected host.
    pub async fn unregister_push_device_on_host(
        self: &Arc<Self>,
        host_id: &str,
        device_id: String,
    ) -> Result<PushDevicesSnapshotView, String> {
        self.dispatch_push_snapshot_rpc(
            host_id.to_string(),
            move |request_id| WireMessage::UnregisterPushDevice {
                request_id,
                device_id,
            },
            "unregister push device",
            Duration::from_secs(15),
        )
        .await
    }

    /// Update push preferences and optional gateway auth token on any connected host.
    pub async fn update_push_preferences_on_host(
        self: &Arc<Self>,
        host_id: &str,
        req: UpdatePushPreferencesRequest,
    ) -> Result<PushDevicesSnapshotView, String> {
        self.dispatch_push_snapshot_rpc(
            host_id.to_string(),
            move |request_id| WireMessage::UpdatePushPreferences {
                request_id,
                preferences: req.preferences,
                gateway_auth_token: req.gateway_auth_token,
                keep_existing_gateway_token: req.keep_existing_gateway_token,
            },
            "update push preferences",
            Duration::from_secs(15),
        )
        .await
    }

    /// Trigger a test push notification on any connected host.
    pub async fn test_push_notification_on_host(
        self: &Arc<Self>,
        host_id: &str,
        device_id: Option<String>,
    ) -> Result<PushTestResultView, String> {
        self.send_rpc(
            host_id,
            move |req_id| WireMessage::TestPushNotification {
                request_id: req_id,
                device_id,
            },
            "send test push",
            Duration::from_secs(20),
        )
        .await
    }

    pub fn list_push_devices_blocking(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<PushDevicesSnapshotView, String> {
        let core = Arc::clone(self);
        let host = host_id.to_string();
        self.runtime
            .block_on(async move { core.list_push_devices_on_host(&host).await })
    }

    pub fn register_push_device_blocking(
        self: &Arc<Self>,
        host_id: &str,
        req: RegisterPushDeviceRequest,
    ) -> Result<PushDevicesSnapshotView, String> {
        let core = Arc::clone(self);
        let host = host_id.to_string();
        self.runtime
            .block_on(async move { core.register_push_device_on_host(&host, req).await })
    }

    pub fn unregister_push_device_blocking(
        self: &Arc<Self>,
        host_id: &str,
        device_id: &str,
    ) -> Result<PushDevicesSnapshotView, String> {
        let core = Arc::clone(self);
        let host = host_id.to_string();
        let dev = device_id.to_string();
        self.runtime
            .block_on(async move { core.unregister_push_device_on_host(&host, dev).await })
    }

    pub(super) async fn dispatch_push_snapshot_rpc(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout: Duration,
    ) -> Result<PushDevicesSnapshotView, String> {
        self.send_rpc(&host_id, build_wire, op_label, timeout).await
    }

    /// Fetch host-wide cost/token usage insights and quota depletion forecasts for any connected host.
    pub async fn get_usage_insights_on_host(
        self: &Arc<Self>,
        host_id: &str,
        days: u32,
    ) -> Result<UsageInsightsSnapshot, String> {
        let host_id = host_id.to_string();
        let days = days.clamp(1, 90);
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::GetUsageInsights {
                request_id: req_id,
                days,
            },
            "send usage insights request",
            Duration::from_secs(15),
        )
        .await
    }

    /// Inspect the host's persisted 10-role Task Routing policy and live effective routes.
    pub async fn get_task_routing_policy_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<TaskRoutingPolicySnapshotView, String> {
        let host_id = host_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        }
        .ok_or_else(|| {
            "Host is disconnected; reconnect to inspect task routing policy".to_string()
        })?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before reading task routing policy".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::GetTaskRoutingPolicy { request_id: req_id })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to request task routing policy: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while fetching task routing policy".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for task routing policy".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "task routing policy task cancelled".to_string())?
    }

    /// Update the host's persistent 10-role Task Routing policy and return recomputed effective routes.
    pub async fn update_task_routing_policy_on_host(
        self: &Arc<Self>,
        host_id: &str,
        policy: TaskRoutingPolicy,
    ) -> Result<TaskRoutingPolicySnapshotView, String> {
        let host_id = host_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        }
        .ok_or_else(|| {
            "Host is disconnected; reconnect to update task routing policy".to_string()
        })?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before updating task routing policy".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::UpdateTaskRoutingPolicy {
                    request_id: req_id,
                    policy,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to update task routing policy: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while updating task routing policy".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for updated task routing policy".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "update task routing policy task cancelled".to_string())?
    }

    /// Resolve a task role & target provider/model/slot via the daemon's 4-layer TaskRouter.
    #[allow(clippy::too_many_arguments)]
    pub async fn resolve_task_route_on_host(
        self: &Arc<Self>,
        host_id: &str,
        prompt: String,
        explicit_role: Option<TaskRole>,
        workspace_cwd: Option<String>,
        parent_provider: Option<ProviderKind>,
        parent_model: Option<String>,
        parent_account_slot_id: Option<String>,
    ) -> Result<TaskRouteDecision, String> {
        let host_id = host_id.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::ResolveTaskRoute {
                request_id: req_id,
                prompt,
                explicit_role,
                workspace_cwd,
                parent_provider,
                parent_model,
                parent_account_slot_id,
            },
            "resolve task route",
            Duration::from_secs(15),
        )
        .await
    }

    /// Run a revision-bound Verification / QA subagent pass on `host_id` for `agent_id`.
    pub async fn run_qa_verification_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        workspace_cwd: &str,
        criteria_override: Option<Vec<QaCheckCriterion>>,
        budget_override: Option<QaBudget>,
        deterministic_only: bool,
    ) -> Result<QaVerdictRecord, String> {
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        let workspace_cwd = workspace_cwd.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        }
        .ok_or_else(|| "Host is disconnected; reconnect to run QA verification".to_string())?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before starting QA verification".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::RunQaVerification {
                    request_id: req_id,
                    agent_id,
                    workspace_cwd,
                    criteria_override,
                    budget_override,
                    deterministic_only,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to start QA verification: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(120), ack_rx).await {
                Ok(Ok(Ok(Some(v)))) => Ok(v),
                Ok(Ok(Ok(None))) => Err("QA verification completed with empty verdict".to_string()),
                Ok(Ok(Err(e))) => Err(e),
                Ok(Err(_)) => Err("Host disconnected during QA verification".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for QA verification".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "run QA verification task cancelled".to_string())?
    }

    /// Fetch the latest QA verification verdict for `agent_id` (marking `Stale` if tree changed).
    pub async fn get_qa_verification_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<Option<QaVerdictRecord>, String> {
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::GetQaVerification {
                request_id: req_id,
                agent_id,
            },
            "fetch QA verdict",
            Duration::from_secs(15),
        )
        .await
    }

    /// List configured account slots, honest multi-account capabilities, and failover policy.
    pub async fn list_account_slots_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<AccountSlotsSnapshotView, String> {
        let host_id = host_id.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::ListAccountSlots { request_id: req_id },
            "list account slots",
            Duration::from_secs(15),
        )
        .await
    }

    /// Create a new isolated account slot (<= 3 per `(host, provider)`).
    pub async fn create_account_slot_on_host(
        self: &Arc<Self>,
        host_id: &str,
        provider: ProviderKind,
        label: &str,
        isolation_kind: Option<AccountIsolationKind>,
    ) -> Result<AccountSlotCreatedView, String> {
        let host_id = host_id.to_string();
        let label = label.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::CreateAccountSlot {
                request_id: req_id,
                provider,
                label,
                isolation_kind,
            },
            "create account slot",
            Duration::from_secs(15),
        )
        .await
    }

    /// Remove a configured account slot (monotonic counter is preserved so deleted IDs are never reused).
    pub async fn delete_account_slot_on_host(
        self: &Arc<Self>,
        host_id: &str,
        provider: ProviderKind,
        slot_id: &str,
    ) -> Result<AccountSlotsSnapshotView, String> {
        let host_id = host_id.to_string();
        let slot_id = slot_id.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::DeleteAccountSlot {
                request_id: req_id,
                provider,
                slot_id,
            },
            "delete account slot",
            Duration::from_secs(15),
        )
        .await
    }

    /// Promote a configured account slot as the default for new sessions of `provider`.
    pub async fn set_default_account_slot_on_host(
        self: &Arc<Self>,
        host_id: &str,
        provider: ProviderKind,
        slot_id: &str,
    ) -> Result<AccountSlotsSnapshotView, String> {
        let host_id = host_id.to_string();
        let slot_id = slot_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        }
        .ok_or_else(|| "Host is disconnected; reconnect to set default account slot".to_string())?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before setting default account slot".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::SetDefaultAccountSlot {
                    request_id: req_id,
                    provider,
                    slot_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to set default account slot: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while setting default account slot".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for default account slot update".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "set default account slot task cancelled".to_string())?
    }

    /// Persist the host's account failover policy (`Manual` vs `AutoAfterOptIn`).
    pub async fn set_account_failover_policy_on_host(
        self: &Arc<Self>,
        host_id: &str,
        policy: AccountFailoverPolicy,
    ) -> Result<AccountSlotsSnapshotView, String> {
        let host_id = host_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        }
        .ok_or_else(|| "Host is disconnected; reconnect to update failover policy".to_string())?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before updating failover policy".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::SetAccountFailoverPolicy {
                    request_id: req_id,
                    policy,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to update failover policy: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while updating failover policy".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for failover policy update".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "set account failover policy task cancelled".to_string())?
    }

    /// Seamlessly switch `agent_id` in place to `target_slot_id` (or auto-picked best spare slot).
    pub async fn switch_conversation_account_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        target_slot_id: Option<String>,
        resume_partial_turn: bool,
    ) -> Result<ConversationAccountSwitchedView, String> {
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        }
        .ok_or_else(|| {
            "Host is disconnected; reconnect to switch conversation account".to_string()
        })?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let reg_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before switching conversation account".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = reg_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::SwitchConversationAccount {
                    request_id: req_id,
                    agent_id,
                    target_slot_id,
                    resume_partial_turn,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to switch conversation account: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(45), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while switching conversation account".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for conversation account switch".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "switch conversation account task cancelled".to_string())?
    }

    /// Reconcile a `DeliveryUncertain` conversation failover state safely without duplicate sends.
    pub async fn reconcile_conversation_failover_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
        action: FailoverReconcileAction,
    ) -> Result<ConversationFailoverState, String> {
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        self.send_rpc(
            &host_id,
            move |req_id| WireMessage::ReconcileConversationFailover {
                request_id: req_id,
                agent_id,
                action,
            },
            "reconcile failover",
            Duration::from_secs(15),
        )
        .await
    }

    /// Fetch live context-window occupancy breakdown for an agent on any connected host.
    pub async fn get_context_occupancy_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: &str,
    ) -> Result<ContextOccupancyBreakdown, String> {
        let host_id = host_id.to_string();
        let agent_id = agent_id.to_string();
        if agent_id.starts_with("opt_") {
            return Ok(ContextOccupancyBreakdown {
                agent_id,
                model: String::new(),
                context_window_tokens: 0,
                total_used_tokens: 0,
                occupancy_percent: 0.0,
                level: orbit_protocol::ContextOccupancyLevel::Normal,
                segments: Vec::new(),
            });
        }
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err("Host is disconnected; reconnect to inspect context occupancy".into());
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs
                            .insert_typed::<ContextOccupancyBreakdown>(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before fetching context occupancy".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::GetContextOccupancy {
                    request_id: req_id,
                    agent_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!(
                    "failed to send context occupancy request: {e}"
                )));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while fetching context occupancy".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for context occupancy".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        let mut breakdown = res_rx
            .await
            .map_err(|_| "context occupancy task cancelled".to_string())??;
        breakdown.level =
            orbit_protocol::ContextOccupancyLevel::from_percent(breakdown.occupancy_percent);
        Ok(breakdown)
    }

    /// Queries the durable per-operation status of a runtime control command (`op_id = ctrl_...`)
    /// on any connected host over authenticated RPC (`R38-05`).
    pub async fn get_control_operation_status_on_host(
        self: &Arc<Self>,
        host_id: &str,
        op_id: &str,
    ) -> Result<orbit_protocol::ControlOperationStatusView, String> {
        let host_id = host_id.to_string();
        let op_id = op_id.trim().to_string();
        if op_id.is_empty() {
            return Ok(orbit_protocol::ControlOperationStatusView {
                found: false,
                op_id,
                agent_id: None,
                aggregate_status: "not_found".into(),
                error: None,
                items: Vec::new(),
            });
        }
        let session = {
            let guard = self
                .hosts
                .read()
                .map_err(|_| "host state lock poisoned".to_string())?;
            let h = guard
                .get(&host_id)
                .ok_or_else(|| format!("host `{host_id}` not found"))?;
            h.session.clone()
        };
        let Some(session) = session else {
            return Err(
                "Host is disconnected; reconnect to inspect control operation status".into(),
            );
        };

        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some(
                        "Host disconnected before fetching control operation status".to_string(),
                    ),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::GetControlOperationStatus {
                    request_id: req_id,
                    op_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!(
                    "failed to send control operation status request: {e}"
                )));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => {
                    Err("Host disconnected while fetching control operation status".to_string())
                }
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for control operation status".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "control operation status task cancelled".to_string())?
    }

    pub async fn start_goal_run_on_host(
        self: &Arc<Self>,
        req: StartGoalRunRequest,
    ) -> Result<GoalRunRecord, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before starting goal run".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::StartGoalRun {
                    request_id: req_id,
                    agent_id: req.agent_id,
                    objective: req.objective,
                    criteria: req.criteria,
                    verify_command: req.verify_command,
                    max_iterations: req.max_iterations,
                    max_duration_secs: req.max_duration_secs,
                    replace_existing: req.replace_existing,
                    dispatch_initial_prompt: req.dispatch_initial_prompt,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send StartGoalRun: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while starting goal run".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for StartGoalRun reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "StartGoalRun task cancelled".to_string())?
    }

    pub async fn list_goal_runs_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: Option<String>,
    ) -> Result<Vec<GoalRunRecord>, String> {
        let host_id = host_id.to_string();
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let is_unfiltered = agent_id.is_none();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs
                            .insert_typed::<Vec<GoalRunRecord>>(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before listing goal runs".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ListGoalRuns {
                    request_id: req_id,
                    agent_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ListGoalRuns: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(Ok(goals))) => {
                    if is_unfiltered {
                        let updated = if let Ok(mut guard) = core.hosts.write()
                            && let Some(h) = guard.get_mut(&host_id)
                        {
                            h.goal_runs = goals.clone();
                            true
                        } else {
                            false
                        };
                        if updated {
                            core.emit(|revision| CoreNotification::HostChanged {
                                revision,
                                host_id: host_id.clone(),
                            });
                        }
                    }
                    Ok(goals)
                }
                Ok(Ok(Err(e))) => Err(e),
                Ok(Err(_)) => Err("Host disconnected while listing goal runs".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for ListGoalRuns reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "ListGoalRuns task cancelled".to_string())?
    }

    pub async fn control_goal_run_on_host(
        self: &Arc<Self>,
        req: ControlGoalRunRequest,
    ) -> Result<GoalRunRecord, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before controlling goal run".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ControlGoalRun {
                    request_id: req_id,
                    goal_id: req.goal_id,
                    action: req.action,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ControlGoalRun: {e}")));
                return;
            }
            // VerifyNow can run up to verify timeout; allow generous wait
            let out = match tokio::time::timeout(Duration::from_secs(130), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while controlling goal run".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for ControlGoalRun reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "ControlGoalRun task cancelled".to_string())?
    }

    pub async fn update_goal_run_on_host(
        self: &Arc<Self>,
        req: UpdateGoalRunRequest,
    ) -> Result<GoalRunRecord, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before updating goal run".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::UpdateGoalRun {
                    request_id: req_id,
                    goal_id: req.goal_id,
                    objective: req.objective,
                    criteria: req.criteria,
                    verify_command: req.verify_command,
                    max_iterations: req.max_iterations,
                    max_duration_secs: req.max_duration_secs,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send UpdateGoalRun: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while updating goal run".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for UpdateGoalRun reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "UpdateGoalRun task cancelled".to_string())?
    }

    pub async fn start_monitor_watch_on_host(
        self: &Arc<Self>,
        req: StartMonitorWatchRequest,
    ) -> Result<MonitorWatchRecord, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before starting monitor".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::StartMonitorWatch {
                    request_id: req_id,
                    agent_id: req.agent_id,
                    name: req.name,
                    kind: req.kind,
                    expires_in_secs: req.expires_in_secs,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send StartMonitorWatch: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(20), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while starting monitor".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for StartMonitorWatch reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "StartMonitorWatch task cancelled".to_string())?
    }

    pub async fn list_monitor_watches_on_host(
        self: &Arc<Self>,
        host_id: &str,
        agent_id: Option<String>,
    ) -> Result<Vec<MonitorWatchRecord>, String> {
        let host_id = host_id.to_string();
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let is_unfiltered = agent_id.is_none();
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs
                            .insert_typed::<Vec<MonitorWatchRecord>>(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before listing monitors".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ListMonitorWatches {
                    request_id: req_id,
                    agent_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ListMonitorWatches: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(Ok(monitors))) => {
                    if is_unfiltered {
                        let updated = if let Ok(mut guard) = core.hosts.write()
                            && let Some(h) = guard.get_mut(&host_id)
                        {
                            h.monitor_watches = monitors.clone();
                            true
                        } else {
                            false
                        };
                        if updated {
                            core.emit(|revision| CoreNotification::HostChanged {
                                revision,
                                host_id: host_id.clone(),
                            });
                        }
                    }
                    Ok(monitors)
                }
                Ok(Ok(Err(e))) => Err(e),
                Ok(Err(_)) => Err("Host disconnected while listing monitors".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for ListMonitorWatches reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "ListMonitorWatches task cancelled".to_string())?
    }

    pub async fn stop_monitor_watch_on_host(
        self: &Arc<Self>,
        req: StopMonitorWatchRequest,
    ) -> Result<MonitorWatchRecord, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before stopping monitor".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::StopMonitorWatch {
                    request_id: req_id,
                    monitor_id: req.monitor_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send StopMonitorWatch: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while stopping monitor".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for StopMonitorWatch reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "StopMonitorWatch task cancelled".to_string())?
    }

    pub async fn list_browser_sessions_on_host(
        self: &Arc<Self>,
        host_id: &str,
    ) -> Result<BrowserSessionsSnapshotView, String> {
        let host_id = host_id.to_string();
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before listing browser sessions".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ListBrowserSessions {
                    request_id: req_id,
                    include_screenshots: true,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ListBrowserSessions: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while listing browser sessions".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for ListBrowserSessions reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "ListBrowserSessions task cancelled".to_string())?
    }

    pub async fn create_browser_session_on_host(
        self: &Arc<Self>,
        req: CreateBrowserSessionRequest,
    ) -> Result<BrowserSessionSummary, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before creating browser session".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::CreateBrowserSession {
                    request_id: req_id,
                    agent_id: req.agent_id,
                    initial_url: req.initial_url,
                    headless: req.headless,
                    viewport_width: req.viewport_width,
                    viewport_height: req.viewport_height,
                    workspace_root: req.workspace_root,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send CreateBrowserSession: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(30), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while creating browser session".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for CreateBrowserSession reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "CreateBrowserSession task cancelled".to_string())?
    }

    pub async fn execute_browser_action_on_host(
        self: &Arc<Self>,
        req: ExecuteBrowserActionRequest,
    ) -> Result<BrowserActionResponseView, String> {
        let host_id = req.host_id;
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => {
                        Some("Host disconnected before executing browser action".to_string())
                    }
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ExecuteBrowserAction {
                    request_id: req_id,
                    session_id: req.session_id,
                    action: req.action,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ExecuteBrowserAction: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(30), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while executing browser action".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for ExecuteBrowserAction reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "ExecuteBrowserAction task cancelled".to_string())?
    }

    pub async fn close_browser_session_on_host(
        self: &Arc<Self>,
        host_id: &str,
        session_id: &str,
    ) -> Result<BrowserSessionsSnapshotView, String> {
        let host_id = host_id.to_string();
        let session_id = session_id.to_string();
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before closing browser session".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::CloseBrowserSession {
                    request_id: req_id,
                    session_id,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send CloseBrowserSession: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while closing browser session".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for CloseBrowserSession reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "CloseBrowserSession task cancelled".to_string())?
    }

    pub async fn update_browser_policy_on_host(
        self: &Arc<Self>,
        host_id: &str,
        policy: BrowserPolicyConfig,
    ) -> Result<BrowserSessionsSnapshotView, String> {
        let host_id = host_id.to_string();
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before updating browser policy".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::UpdateBrowserPolicy {
                    request_id: req_id,
                    policy,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send UpdateBrowserPolicy: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err("Host disconnected while updating browser policy".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for UpdateBrowserPolicy reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "UpdateBrowserPolicy task cancelled".to_string())?
    }

    pub(super) async fn dispatch_workflow_update_rpc(
        self: &Arc<Self>,
        host_id: String,
        build_wire: impl FnOnce(Uuid) -> WireMessage + Send + 'static,
        op_label: &'static str,
        timeout_secs: u64,
    ) -> Result<WorkflowRunRecord, String> {
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs.insert_typed(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some(format!("Host disconnected before {op_label}")),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session.send_wire(build_wire(req_id)).await {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send {op_label}: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(timeout_secs), ack_rx).await {
                Ok(Ok(res)) => res,
                Ok(Err(_)) => Err(format!("Host disconnected during {op_label}")),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err(format!("Timed out waiting for {op_label} reply"))
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| format!("{op_label} task cancelled"))?
    }

    pub async fn start_batch_fanout_on_host(
        self: &Arc<Self>,
        req: StartBatchFanoutRequest,
    ) -> Result<WorkflowRunRecord, String> {
        self.dispatch_workflow_update_rpc(
            req.host_id,
            move |request_id| {
                WireMessage::StartBatchFanout(Box::new(orbit_protocol::StartBatchFanoutRequest {
                    request_id,
                    name: req.name,
                    cwd: req.cwd,
                    csv_content: req.csv_content,
                    prompt_template: req.prompt_template,
                    provider: req.provider,
                    model: req.model,
                    mode: req.mode,
                    max_concurrency: req.max_concurrency.unwrap_or(3).clamp(1, 8),
                    isolated_worktree: req.isolated_worktree,
                }))
            },
            "StartBatchFanout",
            30,
        )
        .await
    }

    pub async fn start_dag_workflow_on_host(
        self: &Arc<Self>,
        req: StartDagWorkflowRequest,
    ) -> Result<WorkflowRunRecord, String> {
        self.dispatch_workflow_update_rpc(
            req.host_id,
            move |request_id| WireMessage::StartDagWorkflow {
                request_id,
                name: req.name,
                cwd: req.cwd,
                steps: req.steps,
                default_provider: req.default_provider,
                default_mode: req.default_mode,
                max_concurrency: req.max_concurrency.unwrap_or(3).clamp(1, 8),
            },
            "StartDagWorkflow",
            30,
        )
        .await
    }

    pub async fn start_best_of_n_on_host(
        self: &Arc<Self>,
        req: StartBestOfNRequest,
    ) -> Result<WorkflowRunRecord, String> {
        self.dispatch_workflow_update_rpc(
            req.host_id,
            move |request_id| {
                WireMessage::StartBestOfN(Box::new(orbit_protocol::StartBestOfNRequest {
                    request_id,
                    name: req.name,
                    cwd: req.cwd,
                    prompt: req.prompt,
                    candidates: req.candidates,
                    mode: req.mode,
                    verify_command: req.verify_command,
                }))
            },
            "StartBestOfN",
            30,
        )
        .await
    }

    pub async fn list_workflow_runs_on_host(
        self: &Arc<Self>,
        host_id: &str,
        include_completed: bool,
    ) -> Result<Vec<WorkflowRunRecord>, String> {
        let host_id = host_id.to_string();
        let session = self.require_online_session(&host_id)?;
        let core = Arc::clone(self);
        let (res_tx, res_rx) = tokio::sync::oneshot::channel();
        self.runtime.spawn(async move {
            let req_id = Uuid::new_v4();
            let (ack_tx, ack_rx) = tokio::sync::oneshot::channel();
            let register_err = match core.hosts.write() {
                Ok(mut guard) => match guard.get_mut(&host_id) {
                    Some(h) if h.session.is_some() => {
                        h.pending_rpcs
                            .insert_typed::<Vec<WorkflowRunRecord>>(req_id, ack_tx);
                        None
                    }
                    Some(_) => Some("Host disconnected before listing workflow runs".to_string()),
                    None => Some(format!("host `{host_id}` removed")),
                },
                Err(_) => Some("host state lock poisoned".to_string()),
            };
            if let Some(err) = register_err {
                let _ = res_tx.send(Err(err));
                return;
            }
            if let Err(e) = session
                .send_wire(WireMessage::ListWorkflowRuns {
                    request_id: req_id,
                    include_completed,
                })
                .await
            {
                if let Ok(mut guard) = core.hosts.write()
                    && let Some(h) = guard.get_mut(&host_id)
                {
                    h.pending_rpcs.remove(&req_id);
                }
                let _ = res_tx.send(Err(format!("failed to send ListWorkflowRuns: {e}")));
                return;
            }
            let out = match tokio::time::timeout(Duration::from_secs(15), ack_rx).await {
                Ok(Ok(Ok(runs))) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        if include_completed {
                            h.workflow_runs = runs.clone();
                        } else {
                            for run in &runs {
                                upsert_cached_workflow_run(&mut h.workflow_runs, run.clone());
                            }
                        }
                    }
                    core.emit(|revision| CoreNotification::HostChanged {
                        revision,
                        host_id: host_id.clone(),
                    });
                    Ok(runs)
                }
                Ok(Ok(Err(e))) => Err(e),
                Ok(Err(_)) => Err("Host disconnected while listing workflow runs".to_string()),
                Err(_) => {
                    if let Ok(mut guard) = core.hosts.write()
                        && let Some(h) = guard.get_mut(&host_id)
                    {
                        h.pending_rpcs.remove(&req_id);
                    }
                    Err("Timed out waiting for ListWorkflowRuns reply".to_string())
                }
            };
            let _ = res_tx.send(out);
        });
        res_rx
            .await
            .map_err(|_| "ListWorkflowRuns task cancelled".to_string())?
    }

    pub async fn cancel_workflow_run_on_host(
        self: &Arc<Self>,
        req: CancelWorkflowRunRequest,
    ) -> Result<WorkflowRunRecord, String> {
        self.dispatch_workflow_update_rpc(
            req.host_id,
            move |request_id| WireMessage::CancelWorkflowRun {
                request_id,
                run_id: req.run_id,
            },
            "CancelWorkflowRun",
            20,
        )
        .await
    }

    pub async fn select_best_of_n_winner_on_host(
        self: &Arc<Self>,
        req: SelectBestOfNWinnerRequest,
    ) -> Result<WorkflowRunRecord, String> {
        self.dispatch_workflow_update_rpc(
            req.host_id,
            move |request_id| WireMessage::SelectBestOfNWinner {
                request_id,
                run_id: req.run_id,
                winner_step_id: req.winner_step_id,
                apply_to_workspace: req.apply_to_workspace,
            },
            "SelectBestOfNWinner",
            45,
        )
        .await
    }

    /// Trigger a non-blocking background Cloud Sync (used after local mutations or foreground resume).
    /// Coalesces concurrent bursts into a single-flight debounced task and respects API rate-limit backoff.
    pub fn schedule_cloud_auto_sync(self: &Arc<Self>, throttled: bool) {
        let cfg = load_sync_config_from_store(&self.store);
        if !cfg.auto_sync_enabled || !cfg.is_signed_in() || cfg.derived_key().is_none() {
            return;
        }
        if !throttled {
            self.cloud_sync_urgent_pending.store(true, Ordering::SeqCst);
        }
        if self
            .cloud_sync_auto_scheduled
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        let core = Arc::clone(self);
        self.runtime.spawn(async move {
            let mut urgent_debounce_until: Option<u64> = if !throttled {
                Some(unix_ms_now().saturating_add(CLOUD_AUTO_SYNC_URGENT_DEBOUNCE_MS))
            } else {
                None
            };
            loop {
                let latest_cfg = load_sync_config_from_store(&core.store);
                if !latest_cfg.auto_sync_enabled
                    || !latest_cfg.is_signed_in()
                    || latest_cfg.derived_key().is_none()
                {
                    core.cloud_sync_auto_scheduled
                        .store(false, Ordering::SeqCst);
                    core.cloud_sync_urgent_pending
                        .store(false, Ordering::SeqCst);
                    return;
                }
                let now = unix_ms_now();
                let is_urgent = core.cloud_sync_urgent_pending.load(Ordering::SeqCst);
                if is_urgent && urgent_debounce_until.is_none() {
                    urgent_debounce_until =
                        Some(now.saturating_add(CLOUD_AUTO_SYNC_URGENT_DEBOUNCE_MS));
                }
                let last = core.cloud_sync_last_auto_ms.load(Ordering::SeqCst);
                let backoff_until = core.cloud_sync_backoff_until_ms.load(Ordering::SeqCst);
                let min_interval = if is_urgent {
                    CLOUD_AUTO_SYNC_URGENT_MIN_INTERVAL_MS
                } else {
                    CLOUD_AUTO_SYNC_THROTTLED_MIN_INTERVAL_MS
                };
                let cooldown_target = if last == 0 {
                    now
                } else {
                    last.saturating_add(min_interval)
                };
                let debounce_target = urgent_debounce_until.unwrap_or(now);
                let target = cooldown_target.max(debounce_target).max(backoff_until);
                if now >= target {
                    break;
                }
                let remaining = target.saturating_sub(now);
                let slice_ms = if !is_urgent && backoff_until <= cooldown_target {
                    remaining.min(1_000)
                } else {
                    remaining.min(5_000)
                };
                tokio::time::sleep(Duration::from_millis(slice_ms)).await;
            }
            core.cloud_sync_last_auto_ms
                .store(unix_ms_now(), Ordering::SeqCst);
            core.cloud_sync_auto_scheduled
                .store(false, Ordering::SeqCst);
            core.cloud_sync_urgent_pending
                .store(false, Ordering::SeqCst);
            if let Err(err) = core.cloud_sync_now_async().await {
                tracing::debug!(error = %err, "Background cloud auto-sync skipped/failed");
            }
        });
    }
}
