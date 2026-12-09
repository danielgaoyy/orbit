use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;

use orbit_protocol::{MeshScope, ProviderKind, WireMessage};
use orbit_store::StoredMeshToken;
use tokio::sync::mpsc;
use uuid::Uuid;

use crate::im_channels::UpsertImChannelSpec;
use crate::manager::DaemonBroadcast;
use crate::server::auth::{MAX_ACTIVE_MESH_TOKENS, MeshTokenRevocationEvent, SessionAuth};
use crate::server::policy::is_agent_id_visible_to_session_async;
use crate::server::session::{
    AbortTaskOnDrop, SessionContext, SessionFrame, rpc_err, run_blocking_store,
};
use crate::server::upgrade::authorize_optional_skills_cwd;
use crate::{DaemonPersistedConfig, DaemonRuntime, diagnostics, ide_migrate, resolve_user_home};

#[allow(clippy::too_many_lines, clippy::too_many_arguments)]
pub(crate) async fn handle_wire_rpc_fleet_and_extensions(
    runtime: &Arc<DaemonRuntime>,
    session_id: Uuid,
    session: &SessionContext,
    auth: &SessionAuth,
    session_scope: &Option<MeshScope>,
    req: WireMessage,
    use_zstd: &bool,
    subscribed_provider_subagents: &mut HashSet<(String, String)>,
    out_tx: &mpsc::Sender<SessionFrame>,
) -> Option<WireMessage> {
    match req {
        WireMessage::AddConnectedHost {
            request_id,
            label,
            pairing_uri,
            ssh_alias,
            remote_daemon_port,
            mesh_id,
            token_id,
        } => {
            if let (Some(sc), Some(req_mid)) = (session_scope.as_ref(), mesh_id.as_deref())
                && !req_mid.trim().is_empty()
                && req_mid.trim() != sc.mesh_id
            {
                return Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot register connected host into mesh `{req_mid}` from session in `{}`",
                        sc.mesh_id
                    ),
                ));
            }
            let effective_req = mesh_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| session_scope.as_ref().map(|s| s.mesh_id.as_str()));
            let eff_mesh = match runtime
                .connected_hosts
                .resolve_effective_mesh_id(effective_req)
            {
                Ok(m) => m,
                Err(e) => return Some(rpc_err(request_id, "mesh_id_required", e)),
            };
            match runtime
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
                .await
            {
                Ok(host) => Some(WireMessage::ConnectedHostAdded {
                    request_id,
                    host: Box::new(host),
                }),
                Err(e) => Some(rpc_err(request_id, "add_connected_host_failed", e)),
            }
        }
        WireMessage::UpdateConnectedHost {
            request_id,
            registration_id,
            label,
            enabled,
        } => match runtime
            .connected_hosts
            .update_registration_scoped(
                session_scope.as_ref().map(|s| s.mesh_id.as_str()),
                &registration_id,
                label,
                enabled,
            )
            .await
        {
            Ok(_) => Some(WireMessage::Ack { request_id }),
            Err(e) => Some(rpc_err(request_id, "update_connected_host_failed", e)),
        },
        WireMessage::RemoveConnectedHost {
            request_id,
            registration_id,
        } => {
            match runtime
                .connected_hosts
                .remove_registration_scoped(
                    session_scope.as_ref().map(|s| s.mesh_id.as_str()),
                    &registration_id,
                )
                .await
            {
                Ok(Some((mesh_id, _))) => {
                    let _ = runtime.orchestrator.broadcast_tx.send(
                        DaemonBroadcast::ConnectedHostRemoved {
                            mesh_id,
                            registration_id,
                        },
                    );
                    Some(WireMessage::Ack { request_id })
                }
                Ok(None) => Some(WireMessage::Ack { request_id }),
                Err(e) => Some(rpc_err(request_id, "remove_connected_host_failed", e)),
            }
        }
        WireMessage::SyncMeshMembers {
            request_id,
            mesh_id,
            members,
            removed_hosts,
        } => {
            let clean_mesh_id = mesh_id.trim().to_string();
            if clean_mesh_id.is_empty() {
                return Some(rpc_err(
                    request_id,
                    "invalid_mesh_id",
                    "mesh_id cannot be empty in SyncMeshMembers",
                ));
            }
            if let Some(ref sc) = *session_scope
                && sc.mesh_id != clean_mesh_id
            {
                return Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot sync mesh `{clean_mesh_id}` from session in `{}`",
                        sc.mesh_id
                    ),
                ));
            }
            match runtime
                .connected_hosts
                .sync_mesh_members(&clean_mesh_id, members, removed_hosts)
                .await
            {
                Ok((hosts, removed_reg_ids)) => {
                    for registration_id in removed_reg_ids {
                        let _ = runtime.orchestrator.broadcast_tx.send(
                            DaemonBroadcast::ConnectedHostRemoved {
                                mesh_id: clean_mesh_id.clone(),
                                registration_id,
                            },
                        );
                    }
                    Some(WireMessage::ConnectedHostsSnapshot { request_id, hosts })
                }
                Err(e) => Some(rpc_err(request_id, "sync_mesh_members_failed", e)),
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
            let clean_mesh_id = mesh_id.trim().to_string();
            let clean_peer_host_id = peer_host_id.trim().to_string();
            if clean_mesh_id.is_empty() || clean_peer_host_id.is_empty() {
                return Some(rpc_err(
                    request_id,
                    "invalid_mesh_token_request",
                    "mesh_id and peer_host_id must be non-empty",
                ));
            }
            if let Some(ref sc) = *session_scope
                && sc.mesh_id != clean_mesh_id
            {
                return Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot issue mesh token for `{clean_mesh_id}` from session in `{}`",
                        sc.mesh_id
                    ),
                ));
            }
            let now = chrono::Utc::now();
            let secret = orbit_crypto::generate_pairing_secret();
            let token_id = format!("mt_{}", Uuid::new_v4().simple());
            let expires_at =
                ttl_secs.map(|s| now + chrono::Duration::seconds(s.min(365 * 86_400) as i64));
            let mesh_for_ev = clean_mesh_id.clone();
            let stored = StoredMeshToken {
                token_id,
                mesh_id: clean_mesh_id.clone(),
                peer_host_id: clean_peer_host_id.clone(),
                label: label
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| clean_peer_host_id.clone()),
                secret: secret.clone(),
                allowed_host_ids,
                created_at: now,
                expires_at,
                revoked_at: None,
                last_used_at: None,
            };
            let store = Arc::clone(&runtime.store);
            let res = tokio::task::spawn_blocking(move || {
                let _ = store.prune_expired_mesh_tokens(now);
                let revoked_prev = store
                    .revoke_mesh_tokens(None, Some(&clean_mesh_id), Some(&clean_peer_host_id), now)
                    .unwrap_or(0);
                let active_count = match store.list_active_mesh_tokens(now) {
                    Ok(list) => list.len(),
                    Err(e) => return (revoked_prev, Err(("store_error", e.to_string()))),
                };
                if active_count >= MAX_ACTIVE_MESH_TOKENS {
                    return (
                        revoked_prev,
                        Err((
                            "too_many_mesh_tokens",
                            format!(
                                "maximum active scoped mesh tokens ({MAX_ACTIVE_MESH_TOKENS}) reached; revoke unused tokens first"
                            ),
                        )),
                    );
                }
                match store.upsert_mesh_token(&stored) {
                    Ok(()) => (revoked_prev, Ok(stored.to_summary())),
                    Err(e) => (revoked_prev, Err(("issue_mesh_token_failed", e.to_string()))),
                }
            })
            .await;
            match res {
                Ok((revoked_prev, outcome)) => {
                    if revoked_prev > 0 {
                        runtime.notify_mesh_token_revoked(MeshTokenRevocationEvent::Scoped {
                            token_id: None,
                            mesh_id: Some(mesh_for_ev),
                        });
                    }
                    match outcome {
                        Ok(token) => Some(WireMessage::MeshTokenIssued {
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
            if let (Some(sc), Some(req_mid)) = (session_scope.as_ref(), mesh_id.as_deref())
                && !req_mid.trim().is_empty()
                && req_mid.trim() != sc.mesh_id
            {
                return Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot list mesh tokens for `{req_mid}` from session in `{}`",
                        sc.mesh_id
                    ),
                ));
            }
            let filter_mid: Option<String> = mesh_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .or_else(|| session_scope.as_ref().map(|s| s.mesh_id.clone()));
            match run_blocking_store(&runtime.store, move |s| {
                s.list_mesh_tokens(filter_mid.as_deref())
            })
            .await
            {
                Ok(tokens) => Some(WireMessage::MeshTokensSnapshot {
                    request_id,
                    tokens: tokens.into_iter().map(|t| t.to_summary()).collect(),
                }),
                Err(e) => Some(rpc_err(request_id, "store_error", e)),
            }
        }
        WireMessage::RevokeMeshToken {
            request_id,
            token_id,
            mesh_id,
            peer_host_id,
        } => {
            if let (Some(sc), Some(req_mid)) = (session_scope.as_ref(), mesh_id.as_deref())
                && !req_mid.trim().is_empty()
                && req_mid.trim() != sc.mesh_id
            {
                return Some(rpc_err(
                    request_id,
                    "mesh_scope_forbidden",
                    format!(
                        "cannot revoke mesh tokens for `{req_mid}` from session in `{}`",
                        sc.mesh_id
                    ),
                ));
            }
            let eff_mesh: Option<String> = mesh_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .or_else(|| session_scope.as_ref().map(|s| s.mesh_id.clone()));
            let tid_ev = token_id.clone();
            let mesh_ev = eff_mesh.clone();
            match run_blocking_store(&runtime.store, move |s| {
                s.revoke_mesh_tokens(
                    token_id.as_deref(),
                    eff_mesh.as_deref(),
                    peer_host_id.as_deref(),
                    chrono::Utc::now(),
                )
            })
            .await
            {
                Ok(_) => {
                    runtime.notify_mesh_token_revoked(MeshTokenRevocationEvent::Scoped {
                        token_id: tid_ev,
                        mesh_id: mesh_ev,
                    });
                    Some(WireMessage::Ack { request_id })
                }
                Err(e) => Some(rpc_err(request_id, "revoke_mesh_token_failed", e)),
            }
        }

        // Host Orchestration Config & Bundled Skills
        WireMessage::GetOrchestrationConfig { request_id } => {
            let config = runtime.orch_config.read().await.clone();
            Some(WireMessage::OrchestrationConfigSnapshot { request_id, config })
        }
        WireMessage::UpdateOrchestrationConfig {
            request_id,
            mut config,
        } => {
            {
                let mut cur = runtime.orch_config.write().await;
                // Preserve existing account-wide default permission mode when an older client
                // or Host Settings panel sends an OrchestrationConfig without `default_session_mode`,
                // and never allow `SessionMode::Plan` to become the account-wide default.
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
                *cur = config.clone();
            }
            runtime
                .keep_awake
                .set_enabled(config.keep_awake_while_running);
            match DaemonPersistedConfig::update(&runtime.home_dir, |cfg| {
                cfg.orchestration = config.clone()
            }) {
                Ok(()) => {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::OrchestrationConfigUpdated(config.clone()));
                    Some(WireMessage::OrchestrationConfigSnapshot { request_id, config })
                }
                Err(e) => Some(rpc_err(request_id, "save_config_failed", e)),
            }
        }
        WireMessage::SetAccountDefaultMode {
            request_id,
            mode,
            updated_at_ms,
        } => {
            // Never allow transient Plan mode to become the account-wide default permission mode.
            if matches!(mode, orbit_protocol::SessionMode::Plan) {
                return Some(WireMessage::Ack { request_id });
            }
            let updated_cfg = {
                let mut cur = runtime.orch_config.write().await;
                let should_apply = if updated_at_ms > 0 {
                    updated_at_ms >= cur.default_session_mode_updated_at_ms
                } else {
                    // Cold-start / unversioned fallback (`0`) only seeds when host has no default yet.
                    cur.default_session_mode.is_none()
                };
                if should_apply {
                    cur.default_session_mode = Some(mode.clone());
                    if updated_at_ms > 0 {
                        cur.default_session_mode_updated_at_ms = updated_at_ms;
                    }
                    Some(cur.clone())
                } else {
                    None
                }
            };
            let Some(broadcast_cfg) = updated_cfg else {
                return Some(WireMessage::Ack { request_id });
            };
            match DaemonPersistedConfig::update(&runtime.home_dir, |cfg| {
                cfg.orchestration.default_session_mode = Some(mode.clone());
                if updated_at_ms > 0 {
                    cfg.orchestration.default_session_mode_updated_at_ms = updated_at_ms;
                }
            }) {
                Ok(()) => {
                    let _ = runtime
                        .orchestrator
                        .broadcast_tx
                        .send(DaemonBroadcast::OrchestrationConfigUpdated(broadcast_cfg));
                    Some(WireMessage::Ack { request_id })
                }
                Err(e) => Some(rpc_err(request_id, "save_config_failed", e)),
            }
        }
        WireMessage::SyncComposerDraft {
            scope_key,
            text,
            config,
            client_id,
            client_seq,
            updated_at_ms,
        } => {
            let allowed = if !auth.is_mesh_token() {
                true
            } else if scope_key == orbit_protocol::COMPOSER_DRAFT_NEW_SESSION_SCOPE {
                false
            } else {
                is_agent_id_visible_to_session_async(
                    runtime,
                    auth,
                    session_scope.as_ref(),
                    &scope_key,
                )
                .await
            };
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
                            session_scope.as_ref(),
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
            let status = runtime.personal_router.status_snapshot().await;
            Some(WireMessage::PersonalRouterStatusSnapshot {
                request_id,
                status: Box::new(status),
            })
        }
        WireMessage::ConfigurePersonalRouter {
            request_id,
            config,
            external_webhook_secret,
            activate,
        } => {
            let pr = Arc::clone(&runtime.personal_router);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match pr
                    .configure(*config, external_webhook_secret, activate)
                    .await
                {
                    Ok(status) => WireMessage::PersonalRouterStatusSnapshot {
                        request_id,
                        status: Box::new(status),
                    },
                    Err(e) => rpc_err(request_id, "configure_personal_router_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ProbeRouterCapabilities { request_id } => {
            let capabilities = runtime.personal_router.probe_local_capabilities().await;
            Some(WireMessage::RouterCapabilitiesResponse {
                request_id,
                capabilities: Box::new(capabilities),
            })
        }
        WireMessage::DiscoverFleetRouterHosts { request_id } => {
            let pr = Arc::clone(&runtime.personal_router);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let scope = session_scope.clone();
            session.spawn_tracked(async move {
                let hosts = pr
                    .discover_fleet_router_hosts_for_scope(scope.as_ref())
                    .await;
                let reply = WireMessage::FleetRouterHostsSnapshot { request_id, hosts };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ExportHermesBridgeConfig { request_id } => {
            let bundle = runtime.personal_router.export_hermes_bridge_bundle().await;
            Some(WireMessage::HermesBridgeConfigResponse {
                request_id,
                bundle: Box::new(bundle),
            })
        }
        WireMessage::InspectProjectContext { request_id, cwd } => {
            let pr = Arc::clone(&runtime.personal_router);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match pr.inspect_local_project_context(&cwd).await {
                    Ok(context) => WireMessage::ProjectContextResponse {
                        request_id,
                        context: Box::new(context),
                    },
                    Err(e) => rpc_err(request_id, "inspect_project_context_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GetKeepAwakeStatus { request_id } => {
            let status = runtime.keep_awake.status();
            Some(WireMessage::KeepAwakeStatusSnapshot { request_id, status })
        }
        WireMessage::ListOrchestrationSkills { request_id } => {
            let user_home = resolve_user_home();
            let skills = crate::skills::inspect_orchestration_skills(&user_home);
            Some(WireMessage::OrchestrationSkillsSnapshot { request_id, skills })
        }
        WireMessage::SyncOrchestrationSkills {
            request_id,
            skill_ids,
        } => {
            let user_home = resolve_user_home();
            match crate::skills::sync_orchestration_skills(&user_home, &skill_ids) {
                Ok(skills) => {
                    {
                        let mut cfg = runtime.orch_config.write().await;
                        cfg.installed_skills = skill_ids;
                        let _ = DaemonPersistedConfig::update(&runtime.home_dir, |c| {
                            c.orchestration = cfg.clone()
                        });
                    }
                    Some(WireMessage::OrchestrationSkillsSnapshot { request_id, skills })
                }
                Err(e) => Some(rpc_err(request_id, "sync_skills_failed", e)),
            }
        }
        WireMessage::ListManagedSkills { request_id, cwd } => {
            let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
            };
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            match tokio::task::spawn_blocking(move || {
                crate::skills_manager::list_managed_skills(
                    &orbit_home,
                    &user_home,
                    authorized_cwd.as_deref(),
                )
            })
            .await
            {
                Ok(skills) => Some(WireMessage::ManagedSkillsSnapshot { request_id, skills }),
                Err(e) => Some(rpc_err(request_id, "list_managed_skills_failed", e)),
            }
        }
        WireMessage::ReadManagedSkill {
            request_id,
            skill_id,
            cwd,
        } => {
            let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
            };
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            match tokio::task::spawn_blocking(move || {
                crate::skills_manager::read_managed_skill(
                    &orbit_home,
                    &user_home,
                    &skill_id,
                    authorized_cwd.as_deref(),
                )
            })
            .await
            {
                Ok(Ok(outcome)) => Some(WireMessage::ManagedSkillContentResponse {
                    request_id,
                    skill_id: outcome.skill_id,
                    content: outcome.content,
                    etag: outcome.etag,
                }),
                Ok(Err(e)) => Some(rpc_err(request_id, e.rpc_code(), e)),
                Err(e) => Some(rpc_err(request_id, "read_managed_skill_failed", e)),
            }
        }
        WireMessage::UpsertManagedSkill(__boxed_req) => {
            let orbit_protocol::UpsertManagedSkillRequest {
                request_id,
                scope,
                cwd,
                slug,
                name,
                description,
                content,
                enabled,
                expected_etag,
                create_only,
            } = *__boxed_req;

            let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
            };
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            let params = crate::skills_manager::UpsertSkillParams {
                scope,
                cwd: authorized_cwd,
                slug,
                name,
                description,
                content,
                enabled,
                precondition: crate::skills_manager::SkillWritePrecondition::from_wire(
                    create_only,
                    expected_etag,
                ),
            };
            match tokio::task::spawn_blocking(move || {
                crate::skills_manager::upsert_managed_skill(&orbit_home, &user_home, params)
            })
            .await
            {
                Ok(Ok(skills)) => Some(WireMessage::ManagedSkillsSnapshot { request_id, skills }),
                Ok(Err(e)) => Some(rpc_err(request_id, e.rpc_code(), e)),
                Err(e) => Some(rpc_err(request_id, "upsert_managed_skill_failed", e)),
            }
        }
        WireMessage::ToggleManagedSkill {
            request_id,
            skill_id,
            enabled,
            cwd,
        } => {
            let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
            };
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            match tokio::task::spawn_blocking(move || {
                crate::skills_manager::toggle_managed_skill(
                    &orbit_home,
                    &user_home,
                    &skill_id,
                    enabled,
                    authorized_cwd.as_deref(),
                )
            })
            .await
            {
                Ok(Ok(skills)) => Some(WireMessage::ManagedSkillsSnapshot { request_id, skills }),
                Ok(Err(e)) => Some(rpc_err(request_id, e.rpc_code(), e)),
                Err(e) => Some(rpc_err(request_id, "toggle_managed_skill_failed", e)),
            }
        }
        WireMessage::DeleteManagedSkill {
            request_id,
            skill_id,
            cwd,
        } => {
            let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
            };
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            match tokio::task::spawn_blocking(move || {
                crate::skills_manager::delete_managed_skill(
                    &orbit_home,
                    &user_home,
                    &skill_id,
                    authorized_cwd.as_deref(),
                )
            })
            .await
            {
                Ok(Ok(skills)) => Some(WireMessage::ManagedSkillsSnapshot { request_id, skills }),
                Ok(Err(e)) => Some(rpc_err(request_id, e.rpc_code(), e)),
                Err(e) => Some(rpc_err(request_id, "delete_managed_skill_failed", e)),
            }
        }
        WireMessage::ImportManagedSkill {
            request_id,
            scope,
            cwd,
            source_markdown_or_path,
            slug_override,
            expected_etag,
            create_only,
        } => {
            let authorized_cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "skill_permission_denied", e)),
            };
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            match tokio::task::spawn_blocking(move || {
                crate::skills_manager::import_managed_skill(
                    &orbit_home,
                    &user_home,
                    scope,
                    authorized_cwd.as_deref(),
                    &source_markdown_or_path,
                    slug_override.as_deref(),
                    crate::skills_manager::SkillWritePrecondition::from_wire(
                        create_only,
                        expected_etag,
                    ),
                )
            })
            .await
            {
                Ok(Ok(skills)) => Some(WireMessage::ManagedSkillsSnapshot { request_id, skills }),
                Ok(Err(e)) => Some(rpc_err(request_id, e.rpc_code(), e)),
                Err(e) => Some(rpc_err(request_id, "import_managed_skill_failed", e)),
            }
        }

        // Provider-Native Subagent Observability
        WireMessage::ListProviderSubagents {
            request_id,
            parent_agent_id,
        } => {
            let paid_bg = parent_agent_id.clone();
            match run_blocking_store(&runtime.store, move |s| s.list_provider_subagents(&paid_bg))
                .await
            {
                Ok(subagents) => Some(WireMessage::ProviderSubagentsSnapshot {
                    request_id,
                    parent_agent_id,
                    subagents,
                }),
                Err(e) => Some(rpc_err(request_id, "store_error", e)),
            }
        }
        WireMessage::SubscribeProviderSubagent {
            request_id,
            parent_agent_id,
            subagent_id,
            since_seq,
        } => {
            subscribed_provider_subagents.insert((parent_agent_id.clone(), subagent_id.clone()));
            let paid_bg = parent_agent_id.clone();
            let sid_bg = subagent_id.clone();
            match run_blocking_store(&runtime.store, move |s| {
                s.fetch_provider_subagent_events_since(&paid_bg, &sid_bg, since_seq, 1000)
            })
            .await
            {
                Ok((events, has_more)) => Some(WireMessage::ProviderSubagentTimelineCatchup {
                    request_id,
                    parent_agent_id,
                    subagent_id,
                    events,
                    has_more,
                }),
                Err(e) => Some(rpc_err(request_id, "store_error", e)),
            }
        }

        // Quotas & Provider Model Catalogs (spawned off-loop so slow CLI probes never block RPC or PTY!)
        WireMessage::RefreshQuotas { request_id } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let (snapshots, freshly_probed) =
                    rt.refresh_provider_quotas_with_spares(true).await;
                if freshly_probed {
                    let samples = crate::usage::quota_snapshots_to_samples(&snapshots);
                    if !samples.is_empty() {
                        let store = Arc::clone(&rt.store);
                        let _ = tokio::task::spawn_blocking(move || {
                            store.record_quota_samples(&samples)
                        })
                        .await;
                    }
                }
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::QuotaReport {
                            request_id: Some(request_id),
                            snapshots,
                        },
                        zstd,
                    })
                    .await;
            });
            None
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
                return None;
            };
            let cwd = match authorize_optional_skills_cwd(&runtime.store, cwd).await {
                Ok(c) => c,
                Err(e) => return Some(rpc_err(request_id, "migration", e)),
            };
            let home = runtime.home_dir.clone();
            let _lock = runtime.mcp_config_lock.lock().await;
            Some(
                match tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
                    Ok(serde_json::to_value(ide_migrate::migrate(
                        &home,
                        &resolve_user_home(),
                        cwd.as_deref().map(Path::new),
                        from.as_deref(),
                        apply,
                        conflict,
                    )?)?)
                })
                .await
                {
                    Ok(Ok(items)) => WireMessage::ExternalIdeMigrationResult { request_id, items },
                    Ok(Err(e)) => rpc_err(request_id, "migration", e),
                    Err(e) => rpc_err(request_id, "migration", e),
                },
            )
        }
        WireMessage::CompactAgentContext {
            request_id,
            agent_id,
        } => Some(
            match runtime.orchestrator.compact_agent(&agent_id, None).await {
                Ok(()) => WireMessage::Ack { request_id },
                Err(e) => rpc_err(request_id, "compaction", e),
            },
        ),
        WireMessage::GetSandboxConfig { request_id } => {
            let home = runtime.home_dir.clone();
            Some(
                match tokio::task::spawn_blocking(move || {
                    DaemonPersistedConfig::load(&home).sandbox_policy
                })
                .await
                {
                    Ok(sandbox_policy) => WireMessage::SandboxConfig {
                        request_id,
                        sandbox_policy,
                    },
                    Err(e) => rpc_err(request_id, "sandbox_config", e),
                },
            )
        }
        WireMessage::UpdateSandboxConfig {
            request_id,
            sandbox_policy,
        } => {
            if let Some(ref policy) = sandbox_policy {
                let bad_path = policy
                    .writable_roots
                    .iter()
                    .chain(policy.denied_read_paths.iter())
                    .any(|p| p.trim().is_empty() || p.chars().any(char::is_control));
                if bad_path {
                    return Some(rpc_err(
                        request_id,
                        "sandbox_config",
                        "sandbox paths must be non-empty and free of control characters",
                    ));
                }
            }
            let home = runtime.home_dir.clone();
            let store = runtime.store.clone();
            let policy_to_save = sandbox_policy.clone();
            Some(
                match tokio::task::spawn_blocking(move || -> anyhow::Result<()> {
                    DaemonPersistedConfig::update(&home, |c| {
                        c.sandbox_policy = policy_to_save.clone();
                    })?;
                    let mode_label = policy_to_save
                        .as_ref()
                        .map(|p| format!("{:?}", p.mode))
                        .unwrap_or_else(|| "None".to_string());
                    let _ = store.append_audit_event(
                        "sandbox",
                        "update_config",
                        "client",
                        None,
                        "allow",
                        &serde_json::json!({
                            "mode": mode_label,
                            "allow_network": policy_to_save.as_ref().is_some_and(|p| p.allow_network),
                        }),
                    );
                    Ok(())
                })
                .await
                {
                    Ok(Ok(())) => WireMessage::SandboxConfig {
                        request_id,
                        sandbox_policy,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "sandbox_config", e),
                    Err(e) => rpc_err(request_id, "sandbox_config", e),
                },
            )
        }
        WireMessage::GetAuditChainStatus { request_id } => {
            let s = runtime.store.clone();
            Some(
                match tokio::task::spawn_blocking(move || {
                    s.verify_audit_chain(s.audit_verifying_key().as_ref())
                })
                .await
                {
                    Ok(Ok(verification)) => WireMessage::AuditChainStatus {
                        request_id,
                        verification,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "audit", e),
                    Err(e) => rpc_err(request_id, "audit", e),
                },
            )
        }
        WireMessage::ExportAuditChain {
            request_id,
            after_seq,
        } => {
            let s = runtime.store.clone();
            Some(
                match tokio::task::spawn_blocking(move || s.export_audit_chain_jsonl(after_seq))
                    .await
                {
                    Ok(Ok((jsonl, next_after_seq))) => WireMessage::AuditChainExport {
                        request_id,
                        jsonl,
                        next_after_seq,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "audit", e),
                    Err(e) => rpc_err(request_id, "audit", e),
                },
            )
        }
        WireMessage::ExportDiagnosticBundle { request_id } => {
            Some(match diagnostics::bundle(runtime).await {
                Ok(bundle) => WireMessage::DiagnosticBundleReady { request_id, bundle },
                Err(e) => rpc_err(request_id, "diagnostics", e),
            })
        }
        WireMessage::GetSessionUsage {
            request_id,
            agent_id,
        } => {
            let store = Arc::clone(&runtime.store);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply =
                    match tokio::task::spawn_blocking(move || store.session_usage(&agent_id)).await
                    {
                        Ok(Ok(usage)) => WireMessage::SessionUsageResponse { request_id, usage },
                        Ok(Err(e)) => rpc_err(request_id, "session_usage_failed", e),
                        Err(e) => rpc_err(request_id, "session_usage_failed", e),
                    };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GetUsageInsights { request_id, days } => {
            let store = Arc::clone(&runtime.store);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    crate::usage::build_usage_insights_snapshot(&store, days, chrono::Utc::now())
                })
                .await
                {
                    Ok(Ok(snapshot)) => WireMessage::UsageInsightsResponse {
                        request_id,
                        snapshot: Box::new(snapshot),
                    },
                    Ok(Err(e)) => rpc_err(request_id, "usage_insights_failed", e),
                    Err(e) => rpc_err(request_id, "usage_insights_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GetContextOccupancy {
            request_id,
            agent_id,
        } => {
            let store = Arc::clone(&runtime.store);
            let orchestrator = Arc::clone(&runtime.orchestrator);
            let orbit_home = runtime.home_dir.clone();
            let user_home = resolve_user_home();
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let single_call_prompt = orchestrator
                    .latest_single_call_prompt_tokens(&agent_id)
                    .await;
                let reply = match tokio::task::spawn_blocking(move || {
                    crate::usage::compute_context_occupancy(
                        &store,
                        &orbit_home,
                        &user_home,
                        &agent_id,
                        single_call_prompt,
                    )
                })
                .await
                {
                    Ok(Ok(breakdown)) => WireMessage::ContextOccupancyResponse {
                        request_id,
                        breakdown,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "context_occupancy_failed", e),
                    Err(e) => rpc_err(request_id, "context_occupancy_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::GetControlOperationStatus { request_id, op_id } => {
            let orchestrator = Arc::clone(&runtime.orchestrator);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match orchestrator.get_control_operation_status(&op_id).await {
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
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ListProviderModels {
            request_id,
            force_refresh,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let catalogs = rt.get_or_probe_provider_catalogs(force_refresh).await;
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::ProviderModelsSnapshot {
                            request_id,
                            catalogs,
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::StageAttachmentChunk {
            request_id,
            upload_id,
            filename,
            chunk_index,
            total_chunks,
            data_b64,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt
                    .attachments
                    .ingest_chunk(upload_id, filename, chunk_index, total_chunks, data_b64)
                    .await
                {
                    Ok(res) => WireMessage::AttachmentStaged {
                        request_id,
                        upload_id: res.upload_id,
                        chunk_index: res.chunk_index,
                        completed: res.completed,
                        path: res.path,
                        filename: res.filename,
                        size_bytes: res.size_bytes,
                    },
                    Err(e) => rpc_err(request_id, "stage_attachment_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::WarmSideSession {
            request_id,
            agent_id,
            cwd,
            provider,
            acp_agent_id,
            model,
            effort,
            fast_mode,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let side_sessions = Arc::clone(&runtime.side_sessions);
            let _ = session.spawn_tracked(async move {
                let reply = match side_sessions
                    .warm_session(
                        agent_id.as_deref(),
                        &cwd,
                        provider,
                        acp_agent_id.as_deref(),
                        model.as_deref(),
                        effort,
                        fast_mode,
                    )
                    .await
                {
                    Ok(res) => WireMessage::SideSessionWarmed {
                        request_id,
                        scope_key: res.scope_key,
                        strategy: res.strategy,
                        synced_parent_seq: res.synced_parent_seq,
                        warm: res.warm,
                    },
                    Err(e) => rpc_err(request_id, "warm_side_session_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::CancelSideQuestion {
            request_id,
            target_request_id,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let side_sessions = Arc::clone(&runtime.side_sessions);
            session.spawn_tracked(async move {
                let _ = side_sessions.cancel_request(target_request_id).await;
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::Ack { request_id },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::GetSideQuestionThread {
            request_id,
            agent_id,
            cwd,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let side_sessions = Arc::clone(&runtime.side_sessions);
            session.spawn_tracked(async move {
                let reply = match side_sessions.get_thread(agent_id.as_deref(), &cwd).await {
                    Ok(thread) => WireMessage::SideQuestionThreadLoaded {
                        request_id,
                        thread: thread.map(Box::new),
                    },
                    Err(e) => rpc_err(request_id, "get_side_question_thread_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ResetSideQuestionThread {
            request_id,
            agent_id,
            cwd,
            clear_history,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let side_sessions = Arc::clone(&runtime.side_sessions);
            session.spawn_tracked(async move {
                let reply = match side_sessions
                    .reset_thread(agent_id.as_deref(), &cwd, clear_history)
                    .await
                {
                    Ok(()) => WireMessage::Ack { request_id },
                    Err(e) => rpc_err(request_id, "reset_side_question_thread_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::PromoteSideQuestionToSession {
            request_id,
            agent_id,
            cwd,
            target,
            title,
            initial_prompt,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let side_sessions = Arc::clone(&runtime.side_sessions);
            session.spawn_tracked(async move {
                let reply = match side_sessions
                    .promote_to_session(agent_id.as_deref(), &cwd, *target, title, initial_prompt)
                    .await
                {
                    Ok((agent, workspace)) => WireMessage::AgentForked {
                        request_id,
                        agent: Box::new(agent),
                        workspace: workspace.map(Box::new),
                    },
                    Err(e) => rpc_err(request_id, "promote_side_question_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::AskSideQuestion(__boxed_req) => {
            let orbit_protocol::AskSideQuestionRequest {
                request_id,
                agent_id,
                cwd,
                provider,
                acp_agent_id,
                model,
                effort,
                fast_mode,
                question,
                context_summary: _,
                attachments,
                quotes,
                force_fresh_fork,
                entry_id,
                rich_events,
            } = *__boxed_req;

            struct CancelSideOnDrop {
                side_sessions: Arc<crate::side_session::SideSessionManager>,
                request_id: Uuid,
                completed: bool,
            }
            impl Drop for CancelSideOnDrop {
                fn drop(&mut self) {
                    if !self.completed {
                        let mgr = Arc::clone(&self.side_sessions);
                        let rid = self.request_id;
                        tokio::spawn(async move {
                            let _ = mgr.cancel_request(rid).await;
                        });
                    }
                }
            }

            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let keep_awake = runtime.keep_awake.clone();
            let side_sessions = Arc::clone(&runtime.side_sessions);
            let fallback_scope =
                orbit_protocol::canonical_side_question_scope_key(agent_id.as_deref(), &cwd);
            let fallback_entry_id = entry_id
                .clone()
                .unwrap_or_else(|| format!("sqe_{}", Uuid::new_v4().simple()));
            let _ = session.spawn_tracked(async move {
                let _keep_awake_lease =
                    keep_awake.acquire_lease(format!("side_question:{request_id}"));
                let mut cancel_guard = CancelSideOnDrop {
                    side_sessions: Arc::clone(&side_sessions),
                    request_id,
                    completed: false,
                };
                let (ev_tx, mut ev_rx) = mpsc::channel::<(
                    String,
                    String,
                    String,
                    orbit_protocol::SideQuestionEventPayload,
                )>(256);
                let forward_tx = tx.clone();
                // Aborted immediately by `forward_abort` if the outer tracked task is cancelled.
                let forward_task = tokio::spawn(async move {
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
                });
                let forward_abort = AbortTaskOnDrop(forward_task.abort_handle());

                let result = side_sessions
                    .ask_side_question(
                        crate::side_session::DaemonAskSideQuestionParams {
                            request_id,
                            agent_id,
                            cwd,
                            provider,
                            acp_agent_id,
                            model,
                            effort,
                            fast_mode,
                            question,
                            attachments,
                            quotes,
                            force_fresh_fork,
                            entry_id: Some(fallback_entry_id.clone()),
                        },
                        ev_tx,
                    )
                    .await;
                cancel_guard.completed = true;
                std::mem::forget(forward_abort);
                let _ = forward_task.await;

                let done_msg = if rich_events {
                    match result {
                        Ok(outcome) => WireMessage::SideQuestionEvent {
                            request_id,
                            scope_key: outcome.scope_key,
                            side_thread_id: outcome.side_thread_id,
                            entry_id: outcome.entry_id,
                            event: Box::new(orbit_protocol::SideQuestionEventPayload::Done {
                                full_text: outcome.full_text,
                                error: None,
                                cancelled: outcome.cancelled,
                                usage: outcome.usage,
                            }),
                        },
                        Err(err) => WireMessage::SideQuestionEvent {
                            request_id,
                            scope_key: fallback_scope,
                            side_thread_id: String::new(),
                            entry_id: fallback_entry_id,
                            event: Box::new(orbit_protocol::SideQuestionEventPayload::Done {
                                full_text: String::new(),
                                error: Some(err),
                                cancelled: false,
                                usage: None,
                            }),
                        },
                    }
                } else {
                    match result {
                        Ok(outcome) => {
                            let error = if outcome.cancelled && outcome.full_text.trim().is_empty()
                            {
                                Some("Cancelled".to_string())
                            } else {
                                None
                            };
                            WireMessage::SideQuestionDone {
                                request_id,
                                full_text: outcome.full_text,
                                error,
                            }
                        }
                        Err(err) => WireMessage::SideQuestionDone {
                            request_id,
                            full_text: String::new(),
                            error: Some(err),
                        },
                    }
                };
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: done_msg,
                        zstd,
                    })
                    .await;
            });
            None
        }

        // Bidirectional IM Channels (Lark / Feishu, Telegram, Slack, Discord + Remote Approvals)
        WireMessage::ListImChannels { request_id } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let im = Arc::clone(&runtime.im_channels);
            session.spawn_tracked(async move {
                let reply = match im.list_snapshot().await {
                    Ok(snap) => WireMessage::ImChannelsSnapshot {
                        request_id,
                        channels: snap.channels,
                        bindings: snap.bindings,
                        base_webhook_url: snap.base_webhook_url,
                    },
                    Err(e) => rpc_err(request_id, "list_im_channels_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpsertImChannel(__boxed_req) => {
            let orbit_protocol::UpsertImChannelRequest {
                request_id,
                channel_id,
                name,
                platform,
                enabled,
                transport_mode,
                app_id,
                primary_secret,
                signing_secret,
                app_token,
                public_key,
                keep_existing_secrets,
                allowed_chat_ids,
                allowed_user_ids,
                default_workspace_cwd,
                default_provider,
                default_mode,
                forward_approvals,
                routing_mode,
                router_mirror_policy,
            } = *__boxed_req;

            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let im = Arc::clone(&runtime.im_channels);
            session.spawn_tracked(async move {
                let spec = UpsertImChannelSpec {
                    channel_id,
                    name,
                    platform,
                    enabled,
                    transport_mode,
                    app_id,
                    primary_secret,
                    signing_secret,
                    app_token,
                    public_key,
                    keep_existing_secrets,
                    allowed_chat_ids,
                    allowed_user_ids,
                    default_workspace_cwd,
                    default_provider,
                    default_mode,
                    forward_approvals,
                    routing_mode,
                    router_mirror_policy,
                };
                let reply = match im.upsert_channel(spec).await {
                    Ok(snap) => WireMessage::ImChannelsSnapshot {
                        request_id,
                        channels: snap.channels,
                        bindings: snap.bindings,
                        base_webhook_url: snap.base_webhook_url,
                    },
                    Err(e) => rpc_err(request_id, "upsert_im_channel_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteImChannel {
            request_id,
            channel_id,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let im = Arc::clone(&runtime.im_channels);
            session.spawn_tracked(async move {
                let reply = match im.delete_channel(&channel_id).await {
                    Ok(snap) => WireMessage::ImChannelsSnapshot {
                        request_id,
                        channels: snap.channels,
                        bindings: snap.bindings,
                        base_webhook_url: snap.base_webhook_url,
                    },
                    Err(e) => rpc_err(request_id, "delete_im_channel_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::TestImChannel {
            request_id,
            channel_id,
            target_chat_id,
            message,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let im = Arc::clone(&runtime.im_channels);
            session.spawn_tracked(async move {
                let (ok, detail) = im
                    .test_channel(&channel_id, &target_chat_id, &message)
                    .await;
                let reply = WireMessage::ImChannelTestResponse {
                    request_id,
                    ok,
                    detail,
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ListPushDevices { request_id } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let push = Arc::clone(&runtime.push);
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || push.list_snapshot()).await {
                    Ok(Ok(snap)) => WireMessage::PushDevicesSnapshot {
                        request_id,
                        devices: snap.devices,
                        preferences: snap.preferences,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "list_push_devices_failed", e),
                    Err(e) => rpc_err(request_id, "list_push_devices_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::RegisterPushDevice {
            request_id,
            device_id,
            platform,
            device_name,
            device_token,
            live_activity_token,
            sandbox,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let push = Arc::clone(&runtime.push);
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    push.register_device(
                        device_id,
                        platform,
                        device_name,
                        device_token,
                        sandbox,
                        live_activity_token,
                    )
                })
                .await
                {
                    Ok(Ok(snap)) => WireMessage::PushDevicesSnapshot {
                        request_id,
                        devices: snap.devices,
                        preferences: snap.preferences,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "register_push_device_failed", e),
                    Err(e) => rpc_err(request_id, "register_push_device_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::RegisterLiveActivityToken {
            request_id,
            device_id,
            live_activity_token,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let push = Arc::clone(&runtime.push);
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    push.register_live_activity_token(&device_id, live_activity_token.as_deref())
                })
                .await
                {
                    Ok(Ok(snap)) => WireMessage::PushDevicesSnapshot {
                        request_id,
                        devices: snap.devices,
                        preferences: snap.preferences,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "register_live_activity_failed", e),
                    Err(e) => rpc_err(request_id, "register_live_activity_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UnregisterPushDevice {
            request_id,
            device_id,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let push = Arc::clone(&runtime.push);
            session.spawn_tracked(async move {
                let reply =
                    match tokio::task::spawn_blocking(move || push.unregister_device(&device_id))
                        .await
                    {
                        Ok(Ok(snap)) => WireMessage::PushDevicesSnapshot {
                            request_id,
                            devices: snap.devices,
                            preferences: snap.preferences,
                        },
                        Ok(Err(e)) => rpc_err(request_id, "unregister_push_device_failed", e),
                        Err(e) => rpc_err(request_id, "unregister_push_device_failed", e),
                    };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpdatePushPreferences {
            request_id,
            preferences,
            gateway_auth_token,
            keep_existing_gateway_token,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let push = Arc::clone(&runtime.push);
            session.spawn_tracked(async move {
                let reply = match tokio::task::spawn_blocking(move || {
                    push.update_preferences(
                        preferences,
                        gateway_auth_token,
                        keep_existing_gateway_token,
                    )
                })
                .await
                {
                    Ok(Ok(snap)) => WireMessage::PushDevicesSnapshot {
                        request_id,
                        devices: snap.devices,
                        preferences: snap.preferences,
                    },
                    Ok(Err(e)) => rpc_err(request_id, "update_push_preferences_failed", e),
                    Err(e) => rpc_err(request_id, "update_push_preferences_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::TestPushNotification {
            request_id,
            device_id,
        } => {
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            let push = Arc::clone(&runtime.push);
            session.spawn_tracked(async move {
                let res = push.test_push(device_id.as_deref()).await;
                let reply = WireMessage::PushTestResponse {
                    request_id,
                    attempted: res.attempted,
                    delivered: res.delivered,
                    detail: res.detail,
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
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
        WireMessage::GetTaskRoutingPolicy { request_id } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = rt.build_task_routing_snapshot(request_id).await;
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::UpdateTaskRoutingPolicy { request_id, policy } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt.task_router.update_policy(policy).await {
                    Ok(_) => rt.build_task_routing_snapshot(request_id).await,
                    Err(e) => rpc_err(request_id, "update_task_routing_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ResolveTaskRoute {
            request_id,
            prompt,
            explicit_role,
            workspace_cwd,
            parent_provider,
            parent_model,
            parent_account_slot_id,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let decision = rt
                    .resolve_task_route_for_runtime(
                        &prompt,
                        explicit_role,
                        workspace_cwd.as_deref(),
                        None,
                        None,
                        None,
                        None,
                        parent_provider,
                        parent_model.as_deref(),
                        parent_account_slot_id.as_deref(),
                    )
                    .await;
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::TaskRouteResolved {
                            request_id,
                            decision: Box::new(decision),
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        WireMessage::GetQaVerification {
            request_id,
            agent_id,
        } => {
            let verdict = runtime.qa_verifier.get_verdict(&agent_id).await;
            Some(WireMessage::QaVerificationSnapshot {
                request_id: Some(request_id),
                agent_id,
                verdict: verdict.map(Box::new),
            })
        }
        WireMessage::RunQaVerification {
            request_id,
            agent_id,
            workspace_cwd,
            criteria_override,
            budget_override,
            deterministic_only,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt
                    .run_qa_verification_for_agent(
                        &agent_id,
                        &workspace_cwd,
                        criteria_override,
                        budget_override,
                        deterministic_only,
                    )
                    .await
                {
                    Ok(verdict) => WireMessage::QaVerificationSnapshot {
                        request_id: Some(request_id),
                        agent_id,
                        verdict: Some(Box::new(verdict)),
                    },
                    Err(message) => WireMessage::RpcError {
                        request_id: Some(request_id),
                        code: "qa_unauthorized".to_string(),
                        message,
                    },
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ListAccountSlots { request_id } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = rt.build_account_slots_snapshot(Some(request_id)).await;
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::CreateAccountSlot {
            request_id,
            provider,
            label,
            isolation_kind,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt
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
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::DeleteAccountSlot {
            request_id,
            provider,
            slot_id,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt.account_slots.delete_slot(provider, &slot_id).await {
                    Ok(()) => {
                        let _ = rt
                            .orchestrator
                            .broadcast_tx
                            .send(DaemonBroadcast::AccountSlotsUpdated);
                        rt.build_account_slots_snapshot(Some(request_id)).await
                    }
                    Err(e) => rpc_err(request_id, "delete_account_slot_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SetDefaultAccountSlot {
            request_id,
            provider,
            slot_id,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt.account_slots.set_default_slot(provider, &slot_id).await {
                    Ok(()) => {
                        let _ = rt
                            .orchestrator
                            .broadcast_tx
                            .send(DaemonBroadcast::AccountSlotsUpdated);
                        rt.build_account_slots_snapshot(Some(request_id)).await
                    }
                    Err(e) => rpc_err(request_id, "set_default_slot_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SetAccountFailoverPolicy { request_id, policy } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt.account_slots.set_policy(policy).await {
                    Ok(_) => {
                        let _ = rt
                            .orchestrator
                            .broadcast_tx
                            .send(DaemonBroadcast::AccountSlotsUpdated);
                        rt.build_account_slots_snapshot(Some(request_id)).await
                    }
                    Err(e) => rpc_err(request_id, "set_failover_policy_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::SwitchConversationAccount {
            request_id,
            agent_id,
            target_slot_id,
            resume_partial_turn,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let reply = match rt
                    .orchestrator
                    .switch_conversation_account(&agent_id, target_slot_id, resume_partial_turn)
                    .await
                {
                    Ok((from_slot_id, to_slot_id, generation, transfer_tier, state)) => {
                        WireMessage::ConversationAccountSwitched {
                            request_id,
                            agent_id,
                            from_slot_id,
                            to_slot_id,
                            generation,
                            transfer_tier,
                            state: Box::new(state),
                        }
                    }
                    Err(e) => rpc_err(request_id, "switch_conversation_account_failed", e),
                };
                let _ = tx.send(SessionFrame::Wire { msg: reply, zstd }).await;
            });
            None
        }
        WireMessage::ReconcileConversationFailover {
            request_id,
            agent_id,
            action,
        } => {
            let rt = Arc::clone(runtime);
            let tx = out_tx.clone();
            let zstd = *use_zstd;
            session.spawn_tracked(async move {
                let agent = rt.store.get_agent(&agent_id).ok().flatten();
                let provider = agent
                    .as_ref()
                    .map(|a| a.provider)
                    .unwrap_or(ProviderKind::Codex);
                let pending_msg = rt
                    .account_slots
                    .get_failover_state(&agent_id)
                    .await
                    .and_then(|s| s.pending_msg_id);
                let delivered = match pending_msg.as_deref() {
                    Some(mid) => rt
                        .store
                        .has_user_prompt_message_id(&agent_id, mid)
                        .unwrap_or(false),
                    None => false,
                };
                let state = rt
                    .account_slots
                    .reconcile_delivery(&agent_id, provider, action, delivered)
                    .await;
                let _ = rt
                    .orchestrator
                    .broadcast_tx
                    .send(DaemonBroadcast::ConversationFailoverUpdated(state.clone()));
                if action == orbit_protocol::FailoverReconcileAction::ManualResend
                    && let Some(blocked) = rt.account_slots.take_blocked_prompt(&agent_id).await
                {
                    let resend_msg_id = format!(
                        "{}_resend_{}",
                        blocked.msg_id,
                        &Uuid::new_v4().simple().to_string()[..8]
                    );
                    if let Err(err) = rt
                        .orchestrator
                        .send_prompt_with_options_with_human_flag(
                            &agent_id,
                            blocked.prompt,
                            None,
                            Vec::new(),
                            orbit_protocol::ActiveTurnBehavior::Queue,
                            Some(resend_msg_id),
                            false,
                        )
                        .await
                    {
                        tracing::warn!(
                            agent_id = %agent_id,
                            error = %err,
                            "manual resend after failover reconcile failed"
                        );
                    }
                }
                let _ = tx
                    .send(SessionFrame::Wire {
                        msg: WireMessage::ConversationFailoverUpdated {
                            request_id: Some(request_id),
                            state: Box::new(state),
                        },
                        zstd,
                    })
                    .await;
            });
            None
        }
        _ => None,
    }
}
