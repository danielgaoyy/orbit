use std::collections::HashSet;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use orbit_protocol::{MeshScope, ProviderKind, WireMessage};
use orbit_store::StoredMeshToken;
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::im_channels::{ImChannelsSnapshotData, UpsertImChannelSpec};
use crate::manager::DaemonBroadcast;
use crate::push::{PushManager, PushSnapshotData};
use crate::server::auth::{MAX_ACTIVE_MESH_TOKENS, MeshTokenRevocationEvent, SessionAuth};
use crate::server::policy::is_agent_id_visible_to_session_async;
use crate::server::session::{
    RpcCtx, SessionFrame, resolve_scoped_mesh_id, rpc_blocking_map, rpc_dispatch_ack,
    rpc_dispatch_blocking, rpc_dispatch_blocking_inline, rpc_dispatch_map, rpc_dispatch_spawn,
    rpc_dispatch_wire, rpc_err, rpc_map, rpc_store_map, run_blocking_ok, run_blocking_rpc,
    run_blocking_store,
};
use crate::server::upgrade::authorize_optional_skills_cwd;
use crate::skills_manager::{SkillManagerError, SkillWritePrecondition};
use crate::{DaemonPersistedConfig, DaemonRuntime, diagnostics, ide_migrate, resolve_user_home};

fn im_snap(request_id: Uuid, s: ImChannelsSnapshotData) -> WireMessage {
    WireMessage::ImChannelsSnapshot {
        request_id,
        channels: s.channels,
        bindings: s.bindings,
        base_webhook_url: s.base_webhook_url,
    }
}

fn push_snap(request_id: Uuid, s: PushSnapshotData) -> WireMessage {
    WireMessage::PushDevicesSnapshot {
        request_id,
        devices: s.devices,
        preferences: s.preferences,
    }
}

fn spawn_push_snapshot(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    err_code: &'static str,
    work: impl FnOnce(&PushManager) -> Result<PushSnapshotData, String> + Send + 'static,
) -> Option<WireMessage> {
    let push = Arc::clone(&ctx.runtime.push);
    ctx.spawn_blocking_res(
        request_id,
        err_code,
        move || work(&push),
        move |s| push_snap(request_id, s),
    )
}

fn spawn_account_slot_mutation<
    T: Send,
    E: std::fmt::Display + Send,
    Fut: Future<Output = Result<T, E>> + Send + 'static,
>(
    ctx: &RpcCtx<'_>,
    request_id: Uuid,
    err_code: &'static str,
    run: impl FnOnce(Arc<DaemonRuntime>) -> Fut + Send + 'static,
) -> Option<WireMessage> {
    let rt = Arc::clone(ctx.runtime);
    ctx.spawn_wire(async move {
        let outcome = run(Arc::clone(&rt))
            .await
            .map(|_| ())
            .map_err(|e| e.to_string());
        match outcome {
            Ok(()) => {
                rt.side_sessions
                    .invalidate_account_workers(None, None)
                    .await;
                let _ = rt
                    .orchestrator
                    .broadcast_tx
                    .send(DaemonBroadcast::AccountSlotsUpdated);
                rt.build_account_slots_snapshot(Some(request_id)).await
            }
            Err(e) => rpc_err(request_id, err_code, e),
        }
    })
}

async fn run_managed_skill_rpc<T: Send + 'static>(
    runtime: &DaemonRuntime,
    request_id: Uuid,
    cwd: Option<String>,
    err_code: &str,
    work: impl FnOnce(PathBuf, PathBuf, Option<String>) -> Result<T, SkillManagerError> + Send + 'static,
    ok: impl FnOnce(T) -> WireMessage,
) -> Option<WireMessage> {
    let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
        Ok(c) => c,
        Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
    };
    let (orbit_home, user_home) = (runtime.home_dir.clone(), resolve_user_home());
    match tokio::task::spawn_blocking(move || work(orbit_home, user_home, authorized_cwd)).await {
        Ok(Ok(val)) => Some(ok(val)),
        Ok(Err(e)) => Some(rpc_err(request_id, e.rpc_code(), e)),
        Err(e) => Some(rpc_err(request_id, err_code, e)),
    }
}

macro_rules! dispatch_push_table {
    ($ctx:expr, $req:expr; $( $var:ident { request_id: $rid:ident $(, $f:ident)* } => $code:expr => |$p:ident| $call:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => return Ok(spawn_push_snapshot($ctx, $rid, $code, move |$p| $call)), )*
            other => other,
        }
    };
}

macro_rules! dispatch_skill_table {
    ($rt:expr, $req:expr; $( $var:ident { request_id: $rid:ident, cwd $(, $f:ident)* } => $code:expr => |$oh:ident, $uh:ident, $dir:ident| $call:expr => |$val:ident| $reply:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid, cwd $(, $f)* } => return Ok(run_managed_skill_rpc($rt, $rid, cwd, $code, move |$oh, $uh, $dir| $call, |$val| $reply).await), )*
            other => other,
        }
    };
}

macro_rules! dispatch_slot_table {
    ($ctx:expr, $req:expr; $( $var:ident { request_id: $rid:ident $(, $f:ident)* } => $code:expr => |$rt:ident| $call:expr );* $(;)?) => {
        match $req {
            $( WireMessage::$var { request_id: $rid $(, $f)* } => return Ok(spawn_account_slot_mutation($ctx, $rid, $code, move |$rt| async move { $call.await })), )*
            other => other,
        }
    };
}

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_fleet_and_extensions(
    ctx: &RpcCtx<'_>,
    session_id: Uuid,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    req: WireMessage,
    subscribed_provider_subagents: &mut HashSet<(String, String)>,
) -> Option<WireMessage> {
    handle_wire_rpc_fleet_inner(
        ctx,
        session_id,
        auth,
        session_scope,
        req,
        subscribed_provider_subagents,
    )
    .await
    .unwrap_or(None)
}

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
async fn handle_wire_rpc_fleet_inner(
    ctx: &RpcCtx<'_>,
    session_id: Uuid,
    auth: &SessionAuth,
    session_scope: Option<&MeshScope>,
    req: WireMessage,
    subscribed_provider_subagents: &mut HashSet<(String, String)>,
) -> Result<Option<WireMessage>, ()> {
    let runtime = ctx.runtime;

    let req = dispatch_skill_table!(runtime, req;
        ReadManagedSkill { request_id: r, cwd, skill_id } => "read_managed_skill_failed" => |oh, uh, d| crate::skills_manager::read_managed_skill(&oh, &uh, &skill_id, d.as_deref()) => |o| WireMessage::ManagedSkillContentResponse { request_id: r, skill_id: o.skill_id, content: o.content, etag: o.etag };
        ToggleManagedSkill { request_id: r, cwd, skill_id, enabled } => "toggle_managed_skill_failed" => |oh, uh, d| crate::skills_manager::toggle_managed_skill(&oh, &uh, &skill_id, enabled, d.as_deref()) => |skills| WireMessage::ManagedSkillsSnapshot { request_id: r, skills };
        DeleteManagedSkill { request_id: r, cwd, skill_id } => "delete_managed_skill_failed" => |oh, uh, d| crate::skills_manager::delete_managed_skill(&oh, &uh, &skill_id, d.as_deref()) => |skills| WireMessage::ManagedSkillsSnapshot { request_id: r, skills };
        ImportManagedSkill { request_id: r, cwd, scope, source_markdown_or_path, slug_override, expected_etag, create_only } => "import_managed_skill_failed" => |oh, uh, d| crate::skills_manager::import_managed_skill(&oh, &uh, scope, d.as_deref(), &source_markdown_or_path, slug_override.as_deref(), SkillWritePrecondition::from_wire(create_only, expected_etag)) => |skills| WireMessage::ManagedSkillsSnapshot { request_id: r, skills };
    );

    let req = dispatch_push_table!(ctx, req;
        ListPushDevices { request_id: r } => "list_push_devices_failed" => |p| p.list_snapshot();
        RegisterPushDevice { request_id: r, device_id, platform, device_name, device_token, live_activity_token, sandbox } => "register_push_device_failed" => |p| p.register_device(device_id, platform, device_name, device_token, sandbox, live_activity_token);
        RegisterLiveActivityToken { request_id: r, device_id, live_activity_token } => "register_live_activity_failed" => |p| p.register_live_activity_token(&device_id, live_activity_token.as_deref());
        UnregisterPushDevice { request_id: r, device_id } => "unregister_push_device_failed" => |p| p.unregister_device(&device_id);
        UpdatePushPreferences { request_id: r, preferences, gateway_auth_token, keep_existing_gateway_token } => "update_push_preferences_failed" => |p| p.update_preferences(preferences, gateway_auth_token, keep_existing_gateway_token);
    );

    let req = dispatch_slot_table!(ctx, req;
        DeleteAccountSlot { request_id: r, provider, slot_id } => "delete_account_slot_failed" => |rt| async move {
            let is_hermes = provider == orbit_protocol::ProviderKind::Acp && slot_id.starts_with("hermes:");
            let removed_dir = rt.account_slots.remove_slot_from_registry(provider, &slot_id).await?;
            if is_hermes {
                crate::personal_router::refresh_acp_models(
                    rt.home_dir.clone(),
                    "hermes".into(),
                    &rt.orchestrator.broadcast_tx,
                )
                .await;
            } else {
                rt.side_sessions
                    .invalidate_account_workers(Some(provider), Some(&slot_id))
                    .await;
                let fallback_slot = rt.account_slots.default_slot_for(provider).await;
                rt.orchestrator
                    .cleanup_agents_for_deleted_slot(provider, &slot_id, fallback_slot.clone())
                    .await;
                for updated in rt
                    .account_slots
                    .clear_failovers_for_deleted_slot(provider, &slot_id, fallback_slot.as_deref())
                    .await
                {
                    let _ = rt.orchestrator.broadcast_tx.send(
                        DaemonBroadcast::ConversationFailoverUpdated(updated),
                    );
                }
                let quotas = rt.account_slots.cached_quotas().await;
                for updated in rt.account_slots.reconcile_active_failovers(&quotas).await {
                    let _ = rt.orchestrator.broadcast_tx.send(
                        DaemonBroadcast::ConversationFailoverUpdated(updated),
                    );
                }
                if provider == orbit_protocol::ProviderKind::Antigravity {
                    rt.invalidate_provider_catalog_cache().await;
                }
            }
            if let Some(dir) = removed_dir {
                let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir_all(&dir)).await;
            }
            Ok::<_, anyhow::Error>(())
        };
        SetDefaultAccountSlot { request_id: r, provider, slot_id, migration_scope } => "set_default_slot_failed" => |rt| async move {
            let is_hermes = provider == orbit_protocol::ProviderKind::Acp && slot_id.starts_with("hermes:");
            let prev_default = if is_hermes {
                None
            } else {
                rt.account_slots.default_slot_for(provider).await
            };
            rt.account_slots.set_default_slot(provider, &slot_id).await?;
            if is_hermes {
                let store = Arc::clone(&rt.store);
                let idle_hermes_ids: Vec<String> = tokio::task::spawn_blocking(move || {
                    store
                        .list_agents_filtered(None, false, true, None)
                        .unwrap_or_default()
                        .into_iter()
                        .filter(|a| {
                            a.provider == orbit_protocol::ProviderKind::Acp
                                && a.acp_agent_id.as_deref() == Some("hermes")
                                && matches!(a.status, orbit_protocol::AgentStatus::Idle)
                        })
                        .map(|a| a.agent_id)
                        .collect()
                })
                .await
                .unwrap_or_default();
                for aid in idle_hermes_ids {
                    let _ = rt.orchestrator.close_idle_runtime(&aid).await;
                }
                crate::personal_router::refresh_acp_models(
                    rt.home_dir.clone(),
                    "hermes".into(),
                    &rt.orchestrator.broadcast_tx,
                )
                .await;
            } else {
                if provider == orbit_protocol::ProviderKind::Antigravity {
                    rt.invalidate_provider_catalog_cache().await;
                }
                rt.orchestrator
                    .propagate_global_account_switch(
                        provider,
                        prev_default,
                        &slot_id,
                        migration_scope.unwrap_or(orbit_protocol::AccountSwitchMigrationScope::All),
                    )
                    .await;
            }
            Ok::<_, anyhow::Error>(())
        };
        RenameAccountSlot { request_id: r, provider, slot_id, label } => "rename_account_slot_failed" => |rt| async move {
            rt.account_slots.rename_slot(provider, &slot_id, &label).await?;
            Ok::<_, anyhow::Error>(())
        };
        SetAccountFailoverPolicy { request_id: r, policy } => "set_failover_policy_failed" => |rt| async move {
            rt.account_slots.set_policy(policy).await?;
            let quotas = rt.account_slots.cached_quotas().await;
            for updated in rt.account_slots.reconcile_active_failovers(&quotas).await {
                let _ = rt.orchestrator.broadcast_tx.send(
                    DaemonBroadcast::ConversationFailoverUpdated(updated),
                );
            }
            Ok::<_, anyhow::Error>(())
        };
    );

    let req = rpc_dispatch_ack!(req;
        UpdateConnectedHost { request_id: r, registration_id, label, enabled } => "update_connected_host_failed" => runtime.connected_hosts.update_registration_scoped(session_scope.map(|s| s.mesh_id.as_str()), &registration_id, label, enabled).await;
        CompactAgentContext { request_id: r, agent_id, focus, follow_up_prompt } => "compaction" => runtime.orchestrator.compact_agent_with_options(&agent_id, None, focus, follow_up_prompt).await;
    );

    let req = rpc_dispatch_map!(req;
        ExportDiagnosticBundle { request_id: r } => "diagnostics" => diagnostics::bundle(runtime).await => |bundle| WireMessage::DiagnosticBundleReady { request_id: r, bundle };
    );

    let req = rpc_dispatch_blocking_inline!(req;
        ListProviderSubagents { request_id: r, parent_agent_id } [s = Arc::clone(&runtime.store), paid = parent_agent_id.clone()] => "store_error" => s.list_provider_subagents(&paid) => |subagents| WireMessage::ProviderSubagentsSnapshot { request_id: r, parent_agent_id, subagents };
        GetAuditChainStatus { request_id: r } [s = Arc::clone(&runtime.store)] => "audit" => s.verify_audit_chain(s.audit_verifying_key().as_ref()) => |verification| WireMessage::AuditChainStatus { request_id: r, verification };
        ExportAuditChain { request_id: r, after_seq } [s = Arc::clone(&runtime.store)] => "audit" => s.export_audit_chain_jsonl(after_seq) => |(jsonl, next_after_seq)| WireMessage::AuditChainExport { request_id: r, jsonl, next_after_seq };
    );

    let req = rpc_dispatch_spawn!(ctx, req;
        ConfigurePersonalRouter { request_id: r, config, external_webhook_secret, activate } [pr = Arc::clone(&runtime.personal_router)] => "configure_personal_router_failed" => pr.configure(*config, external_webhook_secret, activate).await => |status| WireMessage::PersonalRouterStatusSnapshot { request_id: r, status: Box::new(status) };
        InspectProjectContext { request_id: r, cwd } [pr = Arc::clone(&runtime.personal_router)] => "inspect_project_context_failed" => pr.inspect_local_project_context(&cwd).await => |context| WireMessage::ProjectContextResponse { request_id: r, context: Box::new(context) };
        StageAttachmentChunk { request_id: r, upload_id, filename, chunk_index, total_chunks, data_b64 } [rt = Arc::clone(runtime)] => "stage_attachment_failed" => rt.attachments.ingest_chunk(upload_id, filename, chunk_index, total_chunks, data_b64).await => |res| WireMessage::AttachmentStaged { request_id: r, upload_id: res.upload_id, chunk_index: res.chunk_index, completed: res.completed, path: res.path, filename: res.filename, size_bytes: res.size_bytes };
        WarmSideSession { request_id: r, agent_id, cwd, thread_key, provider, acp_agent_id, model, effort, fast_mode } [ss = Arc::clone(&runtime.side_sessions)] => "warm_side_session_failed" => ss.warm_session(agent_id.as_deref(), &cwd, thread_key.as_deref(), provider, acp_agent_id.as_deref(), model.as_deref(), effort, fast_mode).await => |res| WireMessage::SideSessionWarmed { request_id: r, scope_key: res.scope_key, strategy: res.strategy, synced_parent_seq: res.synced_parent_seq, warm: res.warm };
        GetSideQuestionThread { request_id: r, agent_id, cwd, thread_key } [ss = Arc::clone(&runtime.side_sessions)] => "get_side_question_thread_failed" => ss.get_thread(agent_id.as_deref(), &cwd, thread_key.as_deref()).await => |thread| WireMessage::SideQuestionThreadLoaded { request_id: r, thread: thread.map(Box::new) };
        ResetSideQuestionThread { request_id: r, agent_id, cwd, thread_key, clear_history } [ss = Arc::clone(&runtime.side_sessions)] => "reset_side_question_thread_failed" => ss.reset_thread(agent_id.as_deref(), &cwd, thread_key.as_deref(), clear_history).await => |()| WireMessage::Ack { request_id: r };
        PromoteSideQuestionToSession { request_id: r, agent_id, cwd, thread_key, target, title, initial_prompt } [ss = Arc::clone(&runtime.side_sessions)] => "promote_side_question_failed" => ss.promote_to_session(agent_id.as_deref(), &cwd, thread_key.as_deref(), *target, title, initial_prompt).await => |(agent, workspace)| WireMessage::AgentForked { request_id: r, agent: Box::new(agent), workspace: workspace.map(Box::new) };
        ListImChannels { request_id: r } [im = Arc::clone(&runtime.im_channels)] => "list_im_channels_failed" => im.list_snapshot().await => |s| im_snap(r, s);
        DeleteImChannel { request_id: r, channel_id } [im = Arc::clone(&runtime.im_channels)] => "delete_im_channel_failed" => im.delete_channel(&channel_id).await => |s| im_snap(r, s);
        SwitchConversationAccount { request_id: r, agent_id, target_slot_id, resume_partial_turn, timing } [rt = Arc::clone(runtime), aid = agent_id.clone()] => "switch_conversation_account_failed" => rt.orchestrator.switch_conversation_account_with_timing(&agent_id, target_slot_id, resume_partial_turn, timing.unwrap_or_default()).await => |(from_slot_id, to_slot_id, generation, transfer_tier, deferred, state)| WireMessage::ConversationAccountSwitched { request_id: r, agent_id: aid, from_slot_id, to_slot_id, generation, transfer_tier, deferred, state: Box::new(state) };
    );

    let req = rpc_dispatch_blocking!(ctx, req;
        GetSessionUsage { request_id: r, agent_id } [s = Arc::clone(&runtime.store)] => "session_usage_failed" => s.session_usage(&agent_id) => |usage| WireMessage::SessionUsageResponse { request_id: r, usage };
        GetUsageInsights { request_id: r, days } [s = Arc::clone(&runtime.store)] => "usage_insights_failed" => crate::usage::build_usage_insights_snapshot(&s, days, chrono::Utc::now()) => |snapshot| WireMessage::UsageInsightsResponse { request_id: r, snapshot: Box::new(snapshot) };
    );

    let req = rpc_dispatch_wire!(ctx, req;
        DiscoverFleetRouterHosts { request_id: r } [pr = Arc::clone(&runtime.personal_router), scope = session_scope.cloned()] => WireMessage::FleetRouterHostsSnapshot { request_id: r, hosts: pr.discover_fleet_router_hosts_for_scope(scope.as_ref()).await };
        ListProviderModels { request_id: r, force_refresh } [rt = Arc::clone(runtime)] => {
            if force_refresh {
                let _ = rt.refresh_host_capabilities(true).await;
            }
            WireMessage::ProviderModelsSnapshot { request_id: r, catalogs: rt.get_or_probe_provider_catalogs(force_refresh).await }
        };
        RefreshHostCapabilities { request_id: r, force } [rt = Arc::clone(runtime)] => {
            let (available_providers, readiness, acp_installed_count) = rt.refresh_host_capabilities(force).await;
            WireMessage::HostCapabilitiesUpdated { request_id: Some(r), available_providers, readiness, acp_installed_count }
        };
        InstallCliHarness { request_id: r, harness_id, expose_in_local_bin } [rt = Arc::clone(runtime)] => {
            match rt.harness_installer.start_install(Arc::clone(&rt), harness_id, expose_in_local_bin).await {
                Ok((job_id, normalized_id)) => WireMessage::CliHarnessInstallStarted { request_id: r, job_id, harness_id: normalized_id },
                Err(e) => rpc_err(r, "install_cli_harness_failed", e),
            }
        };
        CancelCliHarnessInstall { request_id: r, job_id } [rt = Arc::clone(runtime)] => {
            let _ = rt.harness_installer.cancel_install(&job_id).await;
            WireMessage::Ack { request_id: r }
        };
        UninstallCliHarness { request_id: r, harness_id } [rt = Arc::clone(runtime)] => {
            match rt.harness_installer.uninstall(&rt, &harness_id).await {
                Ok(removed) => WireMessage::CliHarnessUninstalled { request_id: r, harness_id, removed },
                Err(e) => rpc_err(r, "uninstall_cli_harness_failed", e),
            }
        };
        CancelSideQuestion { request_id: r, target_request_id } [ss = Arc::clone(&runtime.side_sessions)] => { let _ = ss.cancel_request(target_request_id).await; WireMessage::Ack { request_id: r } };
        TestImChannel { request_id: r, channel_id, target_chat_id, message } [im = Arc::clone(&runtime.im_channels)] => { let (ok, detail) = im.test_channel(&channel_id, &target_chat_id, &message).await; WireMessage::ImChannelTestResponse { request_id: r, ok, detail } };
        TestPushNotification { request_id: r, device_id } [p = Arc::clone(&runtime.push)] => { let res = p.test_push(device_id.as_deref()).await; WireMessage::PushTestResponse { request_id: r, attempted: res.attempted, delivered: res.delivered, detail: res.detail } };
        GetTaskRoutingPolicy { request_id: r } [rt = Arc::clone(runtime)] => rt.build_task_routing_snapshot(r).await;
        UpdateTaskRoutingPolicy { request_id: r, policy } [rt = Arc::clone(runtime)] => match rt.task_router.update_policy(*policy).await { Ok(_) => rt.build_task_routing_snapshot(r).await, Err(e) => rpc_err(r, "update_task_routing_failed", e) };
        RefreshRecommendedTaskRouting { request_id: r, source_url, reset_custom_overrides } [rt = Arc::clone(runtime)] => match rt.task_router.refresh_recommended_from_remote(source_url, reset_custom_overrides).await { Ok(_) => rt.build_task_routing_snapshot(r).await, Err(e) => rpc_err(r, "refresh_recommended_task_routing_failed", e) };
        ListCliHarnesses { request_id: r, include_acp } [rt = Arc::clone(runtime)] => WireMessage::CliHarnessesSnapshot { request_id: r, harnesses: rt.list_cli_harnesses(include_acp).await };
        UpdateCliHarnesses { request_id: r, harness_ids, include_acp, refresh_models } [rt = Arc::clone(runtime)] => WireMessage::CliHarnessesUpdated { request_id: r, report: Box::new(rt.update_cli_harnesses(harness_ids, include_acp, refresh_models).await) };
        ResolveTaskRoute { request_id: r, prompt, explicit_role, workspace_cwd, parent_provider, parent_model, parent_account_slot_id } [rt = Arc::clone(runtime)] => WireMessage::TaskRouteResolved { request_id: r, decision: Box::new(rt.resolve_task_route_for_runtime(&prompt, explicit_role, workspace_cwd.as_deref(), None, None, None, None, parent_provider, parent_model.as_deref(), parent_account_slot_id.as_deref()).await) };
        ListAccountSlots { request_id: r } [rt = Arc::clone(runtime)] => rt.build_account_slots_snapshot(Some(r)).await;
    );

    let reply = match req {
        WireMessage::AddConnectedHost {
            request_id,
            label,
            pairing_uri,
            ssh_alias,
            remote_daemon_port,
            mesh_id,
            token_id,
        } => {
            let effective_req = match resolve_scoped_mesh_id(
                session_scope,
                request_id,
                mesh_id.as_deref(),
                "register connected host into mesh",
            ) {
                Ok(v) => v,
                Err(err) => return Ok(Some(err)),
            };
            let eff_mesh = match runtime
                .connected_hosts
                .resolve_effective_mesh_id(effective_req.as_deref())
            {
                Ok(m) => m,
                Err(e) => return Ok(Some(rpc_err(request_id, "mesh_id_required", e))),
            };
            let retired_check_mesh = eff_mesh.clone();
            if let Ok(Some(to_mesh_id)) = run_blocking_store(&runtime.store, move |s| {
                s.get_retired_mesh_target(&retired_check_mesh)
            })
            .await
            {
                return Ok(Some(rpc_err(
                    request_id,
                    "mesh_retired",
                    format!("mesh `{eff_mesh}` was retired in favor of `{to_mesh_id}`"),
                )));
            }
            rpc_map(
                request_id,
                "add_connected_host_failed",
                runtime
                    .connected_hosts
                    .add_from_pairing_uri_with_transport_scoped(
                        &eff_mesh,
                        label,
                        &pairing_uri,
                        token_id,
                        ssh_alias,
                        remote_daemon_port,
                        None,
                    )
                    .await,
                |host| WireMessage::ConnectedHostAdded {
                    request_id,
                    host: Box::new(host),
                },
            )
        }
        WireMessage::RemoveConnectedHost {
            request_id,
            registration_id,
        } => match runtime
            .connected_hosts
            .remove_registration_scoped(session_scope.map(|s| s.mesh_id.as_str()), &registration_id)
            .await
        {
            Ok(removed) => {
                if let Some((mesh_id, _)) = removed {
                    let _ = runtime.orchestrator.broadcast_tx.send(
                        DaemonBroadcast::ConnectedHostRemoved {
                            mesh_id,
                            registration_id,
                        },
                    );
                }
                Some(WireMessage::Ack { request_id })
            }
            Err(e) => Some(rpc_err(request_id, "remove_connected_host_failed", e)),
        },
        WireMessage::SyncMeshMembers {
            request_id,
            mesh_id,
            members,
            removed_hosts,
        } => {
            let clean_mesh_id = mesh_id.trim().to_string();
            if clean_mesh_id.is_empty() {
                return Ok(Some(rpc_err(
                    request_id,
                    "invalid_mesh_id",
                    "mesh_id cannot be empty in SyncMeshMembers",
                )));
            }
            if let Err(err) =
                resolve_scoped_mesh_id(session_scope, request_id, Some(&clean_mesh_id), "sync mesh")
            {
                return Ok(Some(err));
            }
            let retired_check_mesh = clean_mesh_id.clone();
            if let Ok(Some(to_mesh_id)) = run_blocking_store(&runtime.store, move |s| {
                s.get_retired_mesh_target(&retired_check_mesh)
            })
            .await
            {
                return Ok(Some(rpc_err(
                    request_id,
                    "mesh_retired",
                    format!("mesh `{clean_mesh_id}` was retired in favor of `{to_mesh_id}`"),
                )));
            }
            let active_session_meshes = runtime.snapshot_active_session_meshes();
            rpc_map(
                request_id,
                "sync_mesh_members_failed",
                runtime
                    .connected_hosts
                    .sync_mesh_members_with_cleanup(
                        &clean_mesh_id,
                        members,
                        removed_hosts,
                        &active_session_meshes,
                    )
                    .await,
                |(hosts, removed_reg_ids, cleanup)| {
                    for registration_id in removed_reg_ids {
                        let _ = runtime.orchestrator.broadcast_tx.send(
                            DaemonBroadcast::ConnectedHostRemoved {
                                mesh_id: clean_mesh_id.clone(),
                                registration_id,
                            },
                        );
                    }
                    for (removed_mesh_id, registration_id, _) in cleanup.removed_registrations {
                        let _ = runtime.orchestrator.broadcast_tx.send(
                            DaemonBroadcast::ConnectedHostRemoved {
                                mesh_id: removed_mesh_id,
                                registration_id,
                            },
                        );
                    }
                    let mut revoked_meshes: HashSet<String> = HashSet::new();
                    for (retired_mesh_id, _) in cleanup.retired_meshes {
                        revoked_meshes.insert(retired_mesh_id);
                    }
                    for revoked_mesh_id in cleanup.revoked_token_meshes {
                        revoked_meshes.insert(revoked_mesh_id);
                    }
                    for mesh_id in revoked_meshes {
                        runtime.notify_mesh_token_revoked(MeshTokenRevocationEvent::Scoped {
                            token_id: None,
                            mesh_id: Some(mesh_id),
                        });
                    }
                    for ag in cleanup.migrated_agents {
                        if ag.archived_at.is_none() {
                            let _ = runtime
                                .orchestrator
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(ag));
                        }
                    }
                    for sched in cleanup.migrated_schedules {
                        let _ = runtime
                            .orchestrator
                            .broadcast_tx
                            .send(DaemonBroadcast::ScheduleUpdated(sched));
                    }
                    WireMessage::ConnectedHostsSnapshot { request_id, hosts }
                },
            )
        }
        WireMessage::MigrateMeshScope {
            request_id,
            from_mesh_id,
            to_mesh_id,
        } => {
            let from_clean = from_mesh_id.trim().to_string();
            let to_clean = to_mesh_id.trim().to_string();
            if from_clean.is_empty() || to_clean.is_empty() {
                return Ok(Some(rpc_err(
                    request_id,
                    "invalid_mesh_id",
                    "from_mesh_id and to_mesh_id cannot be empty in MigrateMeshScope",
                )));
            }
            // Only a Master session can invoke MigrateMeshScope; allow when the Master session's
            // active scope matches either `to_mesh_id` (post-Hello) or `from_mesh_id` (pre-Hello).
            if let Some(sc) = session_scope
                && sc.mesh_id != to_clean
                && sc.mesh_id != from_clean
            {
                return Ok(Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot migrate mesh `{from_clean}` -> `{to_clean}` from session in `{}`",
                        sc.mesh_id
                    ),
                )));
            }
            if from_clean == to_clean {
                return Ok(Some(WireMessage::MeshScopeMigrated {
                    request_id,
                    from_mesh_id: from_clean,
                    to_mesh_id: to_clean,
                    migrated_agents: 0,
                    migrated_schedules: 0,
                }));
            }
            let from_arg = from_clean.clone();
            let to_arg = to_clean.clone();
            match run_blocking_store(&runtime.store, move |s| {
                s.migrate_mesh_scope_with_cleanup(&from_arg, &to_arg, chrono::Utc::now())
            })
            .await
            {
                Ok(outcome) => {
                    runtime
                        .connected_hosts
                        .stop_retired_registrations(&outcome.retired_registrations)
                        .await;
                    for (retired_mesh_id, registration_id, _) in &outcome.retired_registrations {
                        let _ = runtime.orchestrator.broadcast_tx.send(
                            DaemonBroadcast::ConnectedHostRemoved {
                                mesh_id: retired_mesh_id.clone(),
                                registration_id: registration_id.clone(),
                            },
                        );
                    }
                    runtime.notify_mesh_token_revoked(MeshTokenRevocationEvent::Scoped {
                        token_id: None,
                        mesh_id: Some(from_clean.clone()),
                    });
                    let migrated_agents = outcome.migrated_agents.len() as u32;
                    let migrated_schedules = outcome.migrated_schedules.len() as u32;
                    for ag in outcome.migrated_agents {
                        if ag.archived_at.is_none() {
                            let _ = runtime
                                .orchestrator
                                .broadcast_tx
                                .send(DaemonBroadcast::AgentUpdated(ag));
                        }
                    }
                    for sched in outcome.migrated_schedules {
                        let _ = runtime
                            .orchestrator
                            .broadcast_tx
                            .send(DaemonBroadcast::ScheduleUpdated(sched));
                    }
                    Some(WireMessage::MeshScopeMigrated {
                        request_id,
                        from_mesh_id: from_clean,
                        to_mesh_id: to_clean,
                        migrated_agents,
                        migrated_schedules,
                    })
                }
                Err(e) => Some(rpc_err(request_id, "migrate_mesh_scope_failed", e)),
            }
        }
        WireMessage::IssueMeshToken {
            request_id,
            mesh_id,
            peer_host_id,
            label,
            allowed_host_ids,
            ttl_secs,
        } => {
            let (clean_mesh_id, clean_peer_host_id) =
                (mesh_id.trim().to_string(), peer_host_id.trim().to_string());
            if clean_mesh_id.is_empty() || clean_peer_host_id.is_empty() {
                return Ok(Some(rpc_err(
                    request_id,
                    "invalid_mesh_token_request",
                    "mesh_id and peer_host_id must be non-empty",
                )));
            }
            if let Err(err) = resolve_scoped_mesh_id(
                session_scope,
                request_id,
                Some(&clean_mesh_id),
                "issue mesh token for",
            ) {
                return Ok(Some(err));
            }
            let now = chrono::Utc::now();
            let expires_at =
                ttl_secs.map(|s| now + chrono::Duration::seconds(s.min(365 * 86_400) as i64));
            let normalized_allowed: Vec<String> = {
                let set: std::collections::BTreeSet<String> = allowed_host_ids
                    .into_iter()
                    .map(|h| h.trim().to_string())
                    .filter(|h| !h.is_empty())
                    .collect();
                set.into_iter().collect()
            };
            let clean_label = label
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let mesh_for_ev = clean_mesh_id.clone();
            let store = Arc::clone(&runtime.store);
            match tokio::task::spawn_blocking(move || {
                let _ = store.prune_expired_mesh_tokens(now);
                if let Ok(Some(to_mesh_id)) = store.get_retired_mesh_target(&clean_mesh_id) {
                    return (
                        None,
                        Err((
                            "mesh_retired",
                            format!(
                                "mesh `{clean_mesh_id}` was retired in favor of `{to_mesh_id}`"
                            ),
                        )),
                    );
                }
                // Reuse or expand an existing active token for `(mesh_id, peer_host_id)` in place
                // so multi-device clients and fleet host additions converge on the same valid
                // secret instead of gratuitously revoking each other's cached tokens. Shrinking
                // `allowed_host_ids` or tightening TTL always revokes and rotates a fresh secret.
                if let Ok(Some(mut existing)) = store.find_active_mesh_token_for_peer(
                    &clean_mesh_id,
                    &clean_peer_host_id,
                    now,
                ) {
                    let old_set: std::collections::BTreeSet<&str> = existing
                        .allowed_host_ids
                        .iter()
                        .map(|s| s.trim())
                        .filter(|s| !s.is_empty())
                        .collect();
                    let new_set: std::collections::BTreeSet<&str> =
                        normalized_allowed.iter().map(String::as_str).collect();
                    let ttl_tightened = match (existing.expires_at, expires_at) {
                        (None, Some(_)) => true,
                        (Some(cur), Some(req)) => req < cur,
                        _ => false,
                    };
                    let scope_unchanged = old_set == new_set && !ttl_tightened;
                    let scope_expanded = !scope_unchanged
                        && !ttl_tightened
                        && !old_set.is_empty()
                        && (new_set.is_empty() || old_set.is_subset(&new_set));
                    if scope_unchanged || scope_expanded {
                        let mut mutated = false;
                        if scope_expanded {
                            existing.allowed_host_ids = normalized_allowed;
                            mutated = true;
                        }
                        if let Some(ref lbl) = clean_label
                            && existing.label != *lbl
                        {
                            existing.label = lbl.clone();
                            mutated = true;
                        }
                        if let Some(req_exp) = expires_at
                            && existing.expires_at.is_some_and(|cur| req_exp > cur)
                        {
                            existing.expires_at = Some(req_exp);
                            mutated = true;
                        }
                        if mutated && let Err(e) = store.upsert_mesh_token(&existing) {
                            return (
                                None,
                                Err(("issue_mesh_token_failed", e.to_string())),
                            );
                        }
                        let notify = scope_expanded.then(|| (Some(existing.token_id.clone()), true));
                        let secret = existing.secret.clone();
                        return (notify, Ok((existing.to_summary(), secret)));
                    }
                }

                let secret = orbit_crypto::generate_pairing_secret();
                let stored = StoredMeshToken {
                    token_id: format!("mt_{}", Uuid::new_v4().simple()),
                    mesh_id: clean_mesh_id.clone(),
                    peer_host_id: clean_peer_host_id.clone(),
                    label: clean_label.unwrap_or_else(|| clean_peer_host_id.clone()),
                    secret: secret.clone(),
                    allowed_host_ids: normalized_allowed,
                    created_at: now,
                    expires_at,
                    revoked_at: None,
                    last_used_at: None,
                };
                let revoked_prev = store
                    .revoke_mesh_tokens(None, Some(&clean_mesh_id), Some(&clean_peer_host_id), now)
                    .unwrap_or(0);
                let active_count = match store.list_active_mesh_tokens(now) {
                    Ok(list) => list.len(),
                    Err(e) => return (None, Err(("store_error", e.to_string()))),
                };
                if active_count >= MAX_ACTIVE_MESH_TOKENS {
                    let notify = (revoked_prev > 0).then_some((None, false));
                    return (
                        notify,
                        Err((
                            "too_many_mesh_tokens",
                            format!("maximum active scoped mesh tokens ({MAX_ACTIVE_MESH_TOKENS}) reached; revoke unused tokens first"),
                        )),
                    );
                }
                let notify = (revoked_prev > 0).then_some((None, false));
                match store.upsert_mesh_token(&stored) {
                    Ok(()) => (notify, Ok((stored.to_summary(), secret))),
                    Err(e) => (notify, Err(("issue_mesh_token_failed", e.to_string()))),
                }
            })
            .await
            {
                Ok((notify, outcome)) => {
                    if let Some((token_id, _scope_expanded)) = notify {
                        runtime.notify_mesh_token_revoked(MeshTokenRevocationEvent::Scoped {
                            token_id,
                            mesh_id: Some(mesh_for_ev),
                        });
                    }
                    match outcome {
                        Ok((token, secret)) => Some(WireMessage::MeshTokenIssued {
                            request_id,
                            token: Box::new(token),
                            secret,
                        }),
                        Err((code, msg)) => Some(rpc_err(request_id, code, msg)),
                    }
                }
                Err(e) => Some(rpc_err(request_id, "issue_mesh_token_failed", e)),
            }
        }
        WireMessage::ListMeshTokens {
            request_id,
            mesh_id,
        } => {
            let filter_mid = match resolve_scoped_mesh_id(
                session_scope,
                request_id,
                mesh_id.as_deref(),
                "list mesh tokens for",
            ) {
                Ok(v) => v,
                Err(err) => return Ok(Some(err)),
            };
            rpc_store_map(
                &runtime.store,
                request_id,
                "store_error",
                move |s| s.list_mesh_tokens(filter_mid.as_deref()),
                |tokens| WireMessage::MeshTokensSnapshot {
                    request_id,
                    tokens: tokens.into_iter().map(|t| t.to_summary()).collect(),
                },
            )
            .await
        }
        WireMessage::RevokeMeshToken {
            request_id,
            token_id,
            mesh_id,
            peer_host_id,
        } => {
            let eff_mesh = match resolve_scoped_mesh_id(
                session_scope,
                request_id,
                mesh_id.as_deref(),
                "revoke mesh tokens for",
            ) {
                Ok(v) => v,
                Err(err) => return Ok(Some(err)),
            };
            let (tid_ev, mesh_ev) = (token_id.clone(), eff_mesh.clone());
            rpc_map(
                request_id,
                "revoke_mesh_token_failed",
                run_blocking_store(&runtime.store, move |s| {
                    s.revoke_mesh_tokens(
                        token_id.as_deref(),
                        eff_mesh.as_deref(),
                        peer_host_id.as_deref(),
                        chrono::Utc::now(),
                    )
                })
                .await,
                |_| {
                    runtime.notify_mesh_token_revoked(MeshTokenRevocationEvent::Scoped {
                        token_id: tid_ev,
                        mesh_id: mesh_ev,
                    });
                    WireMessage::Ack { request_id }
                },
            )
        }
        WireMessage::GetOrchestrationConfig { request_id } => {
            Some(WireMessage::OrchestrationConfigSnapshot {
                request_id,
                config: runtime.orch_config.read().await.clone(),
            })
        }
        WireMessage::UpdateOrchestrationConfig {
            request_id,
            mut config,
        } => {
            {
                let mut cur = runtime.orch_config.write().await;
                if matches!(
                    config.default_session_mode,
                    Some(orbit_protocol::SessionMode::Plan)
                ) {
                    config.default_session_mode = None;
                }
                if config.default_session_mode.is_none()
                    || (cur.default_session_mode.is_some()
                        && config.default_session_mode_updated_at_ms
                            < cur.default_session_mode_updated_at_ms)
                {
                    config.default_session_mode = cur.default_session_mode.clone();
                    config.default_session_mode_updated_at_ms =
                        cur.default_session_mode_updated_at_ms;
                }
                config.max_concurrent_subagents = config
                    .max_concurrent_subagents
                    .min(crate::manager::subagent_scheduler::MAX_CONFIGURABLE_SUBAGENT_CONCURRENCY);
                config.max_subagent_depth = config
                    .max_subagent_depth
                    .min(crate::manager::subagent_scheduler::MAX_CONFIGURABLE_SUBAGENT_DEPTH);
                config.subagent_stall_warn_secs = config.subagent_stall_warn_secs.min(86_400);
                config.subagent_stall_pause_secs = config.subagent_stall_pause_secs.min(86_400);
                config.subagent_loop_warn_threshold = config.subagent_loop_warn_threshold.min(100);
                *cur = config.clone();
            }
            runtime
                .orchestrator
                .subagent_scheduler
                .notify_config_updated();
            runtime
                .keep_awake
                .set_enabled(config.keep_awake_while_running);
            rpc_map(
                request_id,
                "save_config_failed",
                DaemonPersistedConfig::update(&runtime.home_dir, |cfg| {
                    cfg.orchestration = config.clone()
                }),
                |()| {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::OrchestrationConfigUpdated(config.clone()));
                    WireMessage::OrchestrationConfigSnapshot { request_id, config }
                },
            )
        }
        WireMessage::SetAccountDefaultMode {
            request_id,
            mode,
            updated_at_ms,
        } => {
            if matches!(mode, orbit_protocol::SessionMode::Plan) {
                return Ok(Some(WireMessage::Ack { request_id }));
            }
            let updated_cfg = {
                let mut cur = runtime.orch_config.write().await;
                let apply = if updated_at_ms > 0 {
                    updated_at_ms >= cur.default_session_mode_updated_at_ms
                } else {
                    cur.default_session_mode.is_none()
                };
                apply.then(|| {
                    cur.default_session_mode = Some(mode.clone());
                    if updated_at_ms > 0 {
                        cur.default_session_mode_updated_at_ms = updated_at_ms;
                    }
                    cur.clone()
                })
            };
            let Some(broadcast_cfg) = updated_cfg else {
                return Ok(Some(WireMessage::Ack { request_id }));
            };
            rpc_map(
                request_id,
                "save_config_failed",
                DaemonPersistedConfig::update(&runtime.home_dir, |cfg| {
                    cfg.orchestration.default_session_mode = Some(mode.clone());
                    if updated_at_ms > 0 {
                        cfg.orchestration.default_session_mode_updated_at_ms = updated_at_ms;
                    }
                }),
                |()| {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::OrchestrationConfigUpdated(broadcast_cfg));
                    WireMessage::Ack { request_id }
                },
            )
        }
        WireMessage::SyncComposerDraft {
            scope_key,
            text,
            config,
            client_id,
            client_seq,
            updated_at_ms,
        } => {
            let allowed = !auth.is_mesh_token()
                || (scope_key != orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE
                    && is_agent_id_visible_to_session_async(
                        runtime,
                        auth,
                        session_scope,
                        &scope_key,
                    )
                    .await);
            if allowed {
                runtime.orchestrator.sync_live_composer_draft(
                    session_id,
                    &scope_key,
                    text,
                    config.map(|c| *c),
                    client_id,
                    client_seq,
                    updated_at_ms,
                );
            }
            None
        }
        WireMessage::ListComposerDrafts => {
            let mut drafts = runtime.orchestrator.snapshot_live_composer_drafts();
            if auth.is_mesh_token() {
                let mut visible = Vec::with_capacity(drafts.len());
                for d in drafts {
                    if d.scope_key != orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE
                        && is_agent_id_visible_to_session_async(
                            runtime,
                            auth,
                            session_scope,
                            &d.scope_key,
                        )
                        .await
                    {
                        visible.push(d);
                    }
                }
                drafts = visible;
            }
            Some(WireMessage::ComposerDraftsSnapshot { drafts })
        }
        WireMessage::GetPersonalRouterStatus { request_id } => {
            Some(WireMessage::PersonalRouterStatusSnapshot {
                request_id,
                status: Box::new(runtime.personal_router.status_snapshot().await),
            })
        }
        WireMessage::ProbeRouterCapabilities { request_id } => {
            Some(WireMessage::RouterCapabilitiesResponse {
                request_id,
                capabilities: Box::new(runtime.personal_router.probe_local_capabilities().await),
            })
        }
        WireMessage::ExportHermesBridgeConfig { request_id } => {
            Some(WireMessage::HermesBridgeConfigResponse {
                request_id,
                bundle: Box::new(runtime.personal_router.export_hermes_bridge_bundle().await),
            })
        }
        WireMessage::GetKeepAwakeStatus { request_id } => {
            Some(WireMessage::KeepAwakeStatusSnapshot {
                request_id,
                status: runtime.keep_awake.status(),
            })
        }
        WireMessage::ListOrchestrationSkills { request_id } => {
            Some(WireMessage::OrchestrationSkillsSnapshot {
                request_id,
                skills: crate::skills::inspect_orchestration_skills(&resolve_user_home()),
            })
        }
        WireMessage::SyncOrchestrationSkills {
            request_id,
            skill_ids,
        } => match crate::skills::sync_orchestration_skills(&resolve_user_home(), &skill_ids) {
            Ok(skills) => {
                let mut cfg = runtime.orch_config.write().await;
                cfg.installed_skills = skill_ids;
                let _ = DaemonPersistedConfig::update(&runtime.home_dir, |c| {
                    c.orchestration = cfg.clone()
                });
                Some(WireMessage::OrchestrationSkillsSnapshot { request_id, skills })
            }
            Err(e) => Some(rpc_err(request_id, "sync_skills_failed", e)),
        },
        WireMessage::ListManagedSkills { request_id, cwd } => {
            let auth_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Ok(Some(rpc_err(request_id, "skill_permission_denied", e))),
            };
            let (oh, uh) = (runtime.home_dir.clone(), resolve_user_home());
            rpc_map(
                request_id,
                "list_managed_skills_failed",
                run_blocking_ok(move || {
                    crate::skills_manager::list_managed_skills(&oh, &uh, auth_cwd.as_deref())
                })
                .await,
                |skills| WireMessage::ManagedSkillsSnapshot { request_id, skills },
            )
        }
        WireMessage::UpsertManagedSkill(boxed) => {
            let r = *boxed;
            run_managed_skill_rpc(
                runtime,
                r.request_id,
                r.cwd,
                "upsert_managed_skill_failed",
                move |oh, uh, cwd| {
                    crate::skills_manager::upsert_managed_skill(
                        &oh,
                        &uh,
                        crate::skills_manager::UpsertSkillParams {
                            scope: r.scope,
                            cwd,
                            slug: r.slug,
                            name: r.name,
                            description: r.description,
                            content: r.content,
                            enabled: r.enabled,
                            precondition: SkillWritePrecondition::from_wire(
                                r.create_only,
                                r.expected_etag,
                            ),
                        },
                    )
                },
                |skills| WireMessage::ManagedSkillsSnapshot {
                    request_id: r.request_id,
                    skills,
                },
            )
            .await
        }
        WireMessage::SubscribeProviderSubagent {
            request_id,
            parent_agent_id,
            subagent_id,
            since_seq,
            after_seq,
        } => {
            let page = orbit_protocol::ProviderSubagentPageCursor {
                since_seq,
                after_seq: after_seq.unwrap_or_default(),
            };
            subscribed_provider_subagents.insert((parent_agent_id.clone(), subagent_id.clone()));
            let (paid, sid) = (parent_agent_id.clone(), subagent_id.clone());
            rpc_store_map(
                &runtime.store,
                request_id,
                "store_error",
                move |s| s.fetch_provider_subagent_page(&paid, &sid, page, 1000),
                |(events, has_more)| WireMessage::ProviderSubagentTimelineCatchup {
                    request_id,
                    parent_agent_id,
                    subagent_id,
                    events,
                    has_more,
                    page: has_more.then_some(page),
                },
            )
            .await
        }
        WireMessage::RefreshQuotas { request_id } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                let (snapshots, _) = rt
                    .refresh_and_record_provider_quotas(true, Some(session_id))
                    .await;
                WireMessage::QuotaReport {
                    request_id: Some(request_id),
                    snapshots,
                }
            })
        }
        WireMessage::InspectExternalIdeMigration { .. }
        | WireMessage::ExecuteExternalIdeMigration { .. } => {
            let apply = matches!(&req, WireMessage::ExecuteExternalIdeMigration { .. });
            let (WireMessage::InspectExternalIdeMigration {
                request_id,
                from,
                cwd,
                conflict,
            }
            | WireMessage::ExecuteExternalIdeMigration {
                request_id,
                from,
                cwd,
                conflict,
            }) = req
            else {
                return Ok(None);
            };
            let cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Ok(Some(rpc_err(request_id, "migration", e))),
            };
            let home = runtime.home_dir.clone();
            let _lock = runtime.mcp_config_lock.lock().await;
            rpc_blocking_map(
                request_id,
                "migration",
                move || -> anyhow::Result<_> {
                    Ok(serde_json::to_value(ide_migrate::migrate(
                        &home,
                        &resolve_user_home(),
                        cwd.as_deref().map(Path::new),
                        from.as_deref(),
                        apply,
                        conflict,
                    )?)?)
                },
                |items| WireMessage::ExternalIdeMigrationResult { request_id, items },
            )
            .await
        }
        WireMessage::GetSandboxConfig { request_id } => {
            let home = runtime.home_dir.clone();
            rpc_map(
                request_id,
                "sandbox_config",
                run_blocking_ok(move || DaemonPersistedConfig::load(&home).sandbox_policy).await,
                |sandbox_policy| WireMessage::SandboxConfig {
                    request_id,
                    sandbox_policy,
                },
            )
        }
        WireMessage::UpdateSandboxConfig {
            request_id,
            sandbox_policy,
        } => {
            if let Some(ref policy) = sandbox_policy
                && policy
                    .writable_roots
                    .iter()
                    .chain(policy.denied_read_paths.iter())
                    .any(|p| p.trim().is_empty() || p.chars().any(char::is_control))
            {
                return Ok(Some(rpc_err(
                    request_id,
                    "sandbox_config",
                    "sandbox paths must be non-empty and free of control characters",
                )));
            }
            let (home, store, to_save) = (
                runtime.home_dir.clone(),
                Arc::clone(&runtime.store),
                sandbox_policy.clone(),
            );
            rpc_blocking_map(
                request_id,
                "sandbox_config",
                move || -> anyhow::Result<()> {
                    DaemonPersistedConfig::update(&home, |c| c.sandbox_policy = to_save.clone())?;
                    let mode_label = to_save
                        .as_ref()
                        .map(|p| format!("{:?}", p.mode))
                        .unwrap_or_else(|| "None".into());
                    let _ = store.append_audit_event(
                        "sandbox",
                        "update_config",
                        "client",
                        None,
                        "allow",
                        &serde_json::json!({
                            "mode": mode_label,
                            "allow_network": to_save.as_ref().is_some_and(|p| p.allow_network),
                        }),
                    );
                    Ok(())
                },
                |()| WireMessage::SandboxConfig {
                    request_id,
                    sandbox_policy,
                },
            )
            .await
        }
        WireMessage::GetContextOccupancy {
            request_id,
            agent_id,
        } => {
            let (store, orch, oh, uh) = (
                Arc::clone(&runtime.store),
                Arc::clone(&runtime.orchestrator),
                runtime.home_dir.clone(),
                resolve_user_home(),
            );
            ctx.spawn_res(
                request_id,
                "context_occupancy_failed",
                async move {
                    let tokens = orch.latest_single_call_prompt_tokens(&agent_id).await;
                    run_blocking_rpc(move || {
                        crate::usage::compute_context_occupancy(&store, &oh, &uh, &agent_id, tokens)
                    })
                    .await
                },
                move |breakdown| WireMessage::ContextOccupancyResponse {
                    request_id,
                    breakdown,
                },
            )
        }
        WireMessage::GetSessionTelemetry {
            request_id,
            agent_id,
        } => {
            let orch = Arc::clone(&runtime.orchestrator);
            ctx.spawn_res(
                request_id,
                "session_telemetry_failed",
                async move {
                    run_blocking_rpc(move || {
                        Ok::<_, String>(orch.build_session_telemetry_snapshot(&agent_id))
                    })
                    .await
                },
                move |telemetry| WireMessage::SessionTelemetryResponse {
                    request_id,
                    telemetry: Box::new(telemetry),
                },
            )
        }
        WireMessage::GetControlOperationStatus { request_id, op_id } => {
            let orch = Arc::clone(&runtime.orchestrator);
            ctx.spawn_wire(async move {
                match orch.get_control_operation_status(&op_id).await {
                    Ok(Some(status)) => WireMessage::ControlOperationStatus {
                        request_id,
                        status: status.into_protocol_view(),
                    },
                    Ok(None) => WireMessage::ControlOperationStatus {
                        request_id,
                        status: orbit_protocol::ControlOperationStatusView {
                            op_id,
                            found: false,
                            agent_id: None,
                            aggregate_status: "not_found".into(),
                            error: None,
                            items: Vec::new(),
                        },
                    },
                    Err(e) => rpc_err(request_id, "control_operation_status_failed", e),
                }
            })
        }
        WireMessage::AskSideQuestion(boxed) => {
            let r = *boxed;
            let (forward_tx, zstd, keep_awake, side_sessions) = (
                ctx.out_tx.clone(),
                ctx.zstd,
                runtime.keep_awake.clone(),
                Arc::clone(&runtime.side_sessions),
            );
            let (request_id, rich_events) = (r.request_id, r.rich_events);
            ctx.spawn_wire(async move {
                let _lease = keep_awake.acquire_lease(format!("side_question:{request_id}"));
                let (ev_tx, mut ev_rx) = mpsc::channel(256);
                let forward = async move {
                    while let Some((scope_key, side_thread_id, eid, event)) = ev_rx.recv().await {
                        let wire = if rich_events {
                            WireMessage::SideQuestionEvent {
                                request_id,
                                scope_key,
                                side_thread_id,
                                entry_id: eid,
                                event: Box::new(event),
                            }
                        } else if let orbit_protocol::SideQuestionEventPayload::TextDelta {
                            text_delta,
                        } = event
                        {
                            WireMessage::SideQuestionDelta {
                                request_id,
                                text_delta,
                            }
                        } else {
                            continue;
                        };
                        if forward_tx
                            .send(SessionFrame::Wire { msg: wire, zstd })
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                };
                let ask = side_sessions.ask_side_question(
                    crate::side_session::DaemonAskSideQuestionParams {
                        request_id,
                        agent_id: r.agent_id,
                        cwd: r.cwd,
                        thread_key: r.thread_key,
                        provider: r.provider,
                        acp_agent_id: r.acp_agent_id,
                        model: r.model,
                        effort: r.effort,
                        fast_mode: r.fast_mode,
                        question: r.question,
                        attachments: r.attachments,
                        quotes: r.quotes,
                        force_fresh_fork: r.force_fresh_fork,
                        entry_id: r.entry_id,
                    },
                    ev_tx,
                );
                // Drain both event formats before the tracked RPC emits its terminal reply.
                let (result, ()) = tokio::join!(ask, forward);
                if rich_events {
                    match result {
                        Ok(o) => WireMessage::SideQuestionEvent {
                            request_id,
                            scope_key: o.scope_key,
                            side_thread_id: o.side_thread_id,
                            entry_id: o.entry_id,
                            event: Box::new(orbit_protocol::SideQuestionEventPayload::Done {
                                full_text: o.full_text,
                                error: None,
                                cancelled: o.cancelled,
                                usage: o.usage,
                            }),
                        },
                        Err(fail) => WireMessage::SideQuestionEvent {
                            request_id,
                            scope_key: fail.scope_key,
                            side_thread_id: fail.side_thread_id,
                            entry_id: fail.entry_id,
                            event: Box::new(orbit_protocol::SideQuestionEventPayload::Done {
                                full_text: fail.partial_text,
                                error: Some(fail.error),
                                cancelled: false,
                                usage: None,
                            }),
                        },
                    }
                } else {
                    match result {
                        Ok(o) => WireMessage::SideQuestionDone {
                            request_id,
                            error: (o.cancelled && o.full_text.trim().is_empty())
                                .then(|| "Cancelled".to_string()),
                            full_text: o.full_text,
                        },
                        Err(fail) => WireMessage::SideQuestionDone {
                            request_id,
                            full_text: fail.partial_text,
                            error: Some(fail.error),
                        },
                    }
                }
            })
        }
        WireMessage::UpsertImChannel(boxed) => {
            let r = *boxed;
            let im = Arc::clone(&runtime.im_channels);
            let spec = UpsertImChannelSpec {
                channel_id: r.channel_id,
                name: r.name,
                platform: r.platform,
                enabled: r.enabled,
                transport_mode: r.transport_mode,
                app_id: r.app_id,
                primary_secret: r.primary_secret,
                signing_secret: r.signing_secret,
                app_token: r.app_token,
                public_key: r.public_key,
                keep_existing_secrets: r.keep_existing_secrets,
                allowed_chat_ids: r.allowed_chat_ids,
                allowed_user_ids: r.allowed_user_ids,
                default_workspace_cwd: r.default_workspace_cwd,
                default_provider: r.default_provider,
                default_mode: r.default_mode,
                forward_approvals: r.forward_approvals,
                routing_mode: r.routing_mode,
                router_mirror_policy: r.router_mirror_policy,
            };
            ctx.spawn_res(
                r.request_id,
                "upsert_im_channel_failed",
                async move { im.upsert_channel(spec).await },
                move |s| im_snap(r.request_id, s),
            )
        }
        WireMessage::NotifyFleetVaultChanged {
            request_id,
            vault_fingerprint,
            revision,
        } => {
            let _ = runtime
                .orchestrator
                .broadcast_tx
                .send(DaemonBroadcast::FleetVaultChanged {
                    origin_session_id: session_id,
                    vault_fingerprint,
                    revision,
                });
            Some(WireMessage::Ack { request_id })
        }
        WireMessage::CreateAccountSlot {
            request_id,
            provider,
            label,
            isolation_kind,
        } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                match rt
                    .account_slots
                    .create_slot(provider, label, isolation_kind)
                    .await
                {
                    Ok((slot, login_command, login_hint)) => {
                        let _ = rt
                            .orchestrator
                            .broadcast_tx
                            .send(DaemonBroadcast::AccountSlotsUpdated);
                        WireMessage::AccountSlotCreated {
                            request_id,
                            slot: Box::new(slot),
                            login_command,
                            login_hint,
                        }
                    }
                    Err(e) => rpc_err(request_id, "create_account_slot_failed", e),
                }
            })
        }
        WireMessage::ReconcileConversationFailover {
            request_id,
            agent_id,
            action,
        } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                let provider = rt.store.get_agent(&agent_id).ok().flatten().map(|a| a.provider).unwrap_or(ProviderKind::Codex);
                let pending_msg = rt.account_slots.get_failover_state(&agent_id).await.and_then(|s| s.pending_msg_id);
                let delivered = pending_msg
                    .as_deref()
                    .and_then(|mid| rt.store.has_user_prompt_message_id(&agent_id, mid).ok())
                    .unwrap_or(false);
                let state = rt.account_slots.reconcile_delivery(&agent_id, provider, action, delivered).await;
                let _ = rt.orchestrator.broadcast_tx.send(DaemonBroadcast::ConversationFailoverUpdated(state.clone()));
                if action == orbit_protocol::FailoverReconcileAction::ManualResend
                    && let Some(blocked) = rt.account_slots.take_blocked_prompt(&agent_id).await
                {
                    let resend_msg_id = format!("{}_resend_{}", blocked.msg_id, &Uuid::new_v4().simple().to_string()[..8]);
                    if let Err(err) = rt
                        .orchestrator
                        .send_prompt_with_options_with_human_flag(
                            &agent_id, blocked.prompt, None, Vec::new(),
                            orbit_protocol::ActiveTurnBehavior::Queue, Some(resend_msg_id), false,
                        )
                        .await
                    {
                        tracing::warn!(agent_id = %agent_id, error = %err, "manual resend after failover reconcile failed");
                    }
                }
                WireMessage::ConversationFailoverUpdated { request_id: Some(request_id), state: Box::new(state) }
            })
        }
        WireMessage::StartAccountSlotLogin {
            request_id,
            provider,
            slot_id,
            label,
            isolation_kind,
            remote_mode,
        } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                match rt
                    .account_login
                    .start_login(
                        Arc::clone(&rt.account_slots),
                        rt.orchestrator.broadcast_tx.clone(),
                        provider,
                        slot_id,
                        label,
                        isolation_kind,
                        remote_mode,
                    )
                    .await
                {
                    Ok(session) => WireMessage::AccountLoginSessionUpdated {
                        request_id: Some(request_id),
                        session: Box::new(session),
                    },
                    Err(e) => rpc_err(request_id, "start_account_slot_login_failed", e),
                }
            })
        }
        WireMessage::SubmitAccountSlotLoginCode {
            request_id,
            session_id,
            code,
        } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                match rt.account_login.submit_code(&session_id, &code).await {
                    Ok(session) => WireMessage::AccountLoginSessionUpdated {
                        request_id: Some(request_id),
                        session: Box::new(session),
                    },
                    Err(e) => rpc_err(request_id, "submit_account_slot_login_code_failed", e),
                }
            })
        }
        WireMessage::CancelAccountSlotLogin {
            request_id,
            session_id,
        } => {
            let rt = Arc::clone(runtime);
            ctx.spawn_wire(async move {
                match rt
                    .account_login
                    .cancel_login(
                        &rt.account_slots,
                        &rt.orchestrator.broadcast_tx,
                        &session_id,
                    )
                    .await
                {
                    Ok(session) => WireMessage::AccountLoginSessionUpdated {
                        request_id: Some(request_id),
                        session: Box::new(session),
                    },
                    Err(e) => rpc_err(request_id, "cancel_account_slot_login_failed", e),
                }
            })
        }
        _ => None,
    };
    Ok(reply)
}
