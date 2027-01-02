mod app_menu;
mod commands;
mod notifications;
mod qr;
mod shell_prefs;
mod tray;
mod updater;
mod window_state;
mod zoom;

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use orbit_client_core::app_core::{
    CoreEventSubscriber, CoreNotification, OrbitAppCore, SubscribeOptions,
};
use orbit_client_core::desktop_ops::resolve_user_home;
use tauri::{Manager, State, ipc::Channel};

pub(crate) use crate::commands::terminal::DETACHED_TERMINAL_WINDOW_PREFIX;
use crate::commands::{automations, desktop_ops, fleet, git, stage, terminal, workspace};
use crate::updater::CURRENT_APP_VERSION;

static NEXT_LOCAL_ID: AtomicU64 = AtomicU64::new(1);

pub(crate) fn next_unique_local_tag(prefix: &str) -> String {
    let seq = NEXT_LOCAL_ID.fetch_add(1, Ordering::Relaxed);
    let ts = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    format!("{prefix}-{ts}-{seq}")
}

pub(crate) type ReattachAckSender = tokio::sync::oneshot::Sender<Result<(), String>>;

pub(crate) struct DesktopAppState {
    pub(crate) core: Arc<OrbitAppCore>,
    pub(crate) window_terminal_subs: Arc<Mutex<HashMap<String, Vec<String>>>>,
    pub(crate) pending_terminal_reattach_acks: Arc<Mutex<HashMap<String, ReattachAckSender>>>,
    window_theme_override: Mutex<Option<tauri::Theme>>,
}

impl DesktopAppState {
    fn new(core: Arc<OrbitAppCore>) -> Self {
        Self {
            core,
            window_terminal_subs: Arc::new(Mutex::new(HashMap::new())),
            pending_terminal_reattach_acks: Arc::new(Mutex::new(HashMap::new())),
            window_theme_override: Mutex::new(None),
        }
    }

    pub(crate) fn window_theme_override(&self) -> Option<tauri::Theme> {
        self.window_theme_override
            .lock()
            .ok()
            .and_then(|guard| *guard)
    }

    pub(crate) fn set_window_theme_override(&self, theme: Option<tauri::Theme>) {
        if let Ok(mut guard) = self.window_theme_override.lock() {
            *guard = theme;
        }
    }

    pub(crate) fn register_window_terminal_subscription(
        &self,
        window_label: &str,
        subscription_id: &str,
    ) {
        if let Ok(mut map) = self.window_terminal_subs.lock() {
            let entry = map.entry(window_label.to_string()).or_default();
            if !entry.iter().any(|id| id == subscription_id) {
                entry.push(subscription_id.to_string());
            }
        }
    }

    pub(crate) fn unregister_window_terminal_subscription(&self, subscription_id: &str) {
        remove_window_terminal_subscription(&self.window_terminal_subs, subscription_id);
    }

    pub(crate) fn cleanup_window_terminal_subscriptions(&self, window_label: &str) -> usize {
        let sub_ids = self
            .window_terminal_subs
            .lock()
            .ok()
            .and_then(|mut map| map.remove(window_label))
            .unwrap_or_default();
        let count = sub_ids.len();
        for sub_id in sub_ids {
            self.core.unsubscribe_terminal_binary(&sub_id);
        }
        count
    }
}

pub(crate) fn remove_window_terminal_subscription(
    subs_by_window: &Mutex<HashMap<String, Vec<String>>>,
    subscription_id: &str,
) {
    if let Ok(mut map) = subs_by_window.lock() {
        map.retain(|_, ids| {
            ids.retain(|id| id != subscription_id);
            !ids.is_empty()
        });
    }
}

struct TauriChannelSubscriber {
    channel: Channel<CoreNotification>,
}

impl CoreEventSubscriber for TauriChannelSubscriber {
    fn on_notification(&self, event: CoreNotification) {
        let _ = self.channel.send(event);
    }
}

#[tauri::command]
fn subscribe_core_events(state: State<'_, DesktopAppState>, on_event: Channel<CoreNotification>) {
    state.core.replace_subscribers(
        SubscribeOptions {
            min_interval_ms: 33,
            // PTY output streams over the dedicated raw binary IPC channel (`subscribe_terminal_binary`)
            // so high-throughput terminal builds never churn JSON arrays or the main store.
            include_terminal_raw_bytes: false,
        },
        Arc::new(TauriChannelSubscriber { channel: on_event }),
    );
}

fn default_desktop_db_path() -> PathBuf {
    if let Some(home) = resolve_user_home() {
        let dir = home.join(".orbit");
        let _ = fs::create_dir_all(&dir);
        return dir.join("desktop-client.sqlite");
    }
    PathBuf::from("orbit-desktop-client.sqlite")
}

fn init_desktop_file_logging() {
    let log_path = resolve_user_home()
        .map(|home| home.join(".orbit").join("logs").join("desktop.log"))
        .unwrap_or_else(|| PathBuf::from("orbit-desktop.log"));

    let mut env_filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    for directive in ["tungstenite=info", "tokio_tungstenite=info"] {
        if let Ok(parsed) = directive.parse() {
            env_filter = env_filter.add_directive(parsed);
        }
    }

    if let Ok(writer) = orbit_client_core::logging::RotatingLogWriter::open(
        log_path,
        orbit_client_core::logging::DEFAULT_LOG_MAX_BYTES,
        orbit_client_core::logging::DEFAULT_LOG_MAX_BACKUPS,
        cfg!(debug_assertions),
    ) {
        let _ = tracing_subscriber::fmt()
            .with_ansi(false)
            .with_env_filter(env_filter)
            .with_writer(move || writer.clone())
            .try_init();
    } else {
        let _ = tracing_subscriber::fmt()
            .with_env_filter(env_filter)
            .try_init();
    }
}

/// Decides whether `WindowEvent::CloseRequested` for `"main"` should hide to tray.
/// Requires an actually initialized tray icon so systems without a tray daemon never hide
/// the window with no restore path (`R1-#24`).
pub(crate) fn should_intercept_close_to_tray(
    is_quitting: bool,
    close_to_tray_pref: bool,
    tray_available: bool,
) -> bool {
    !is_quitting && close_to_tray_pref && tray_available
}

pub fn run() {
    init_desktop_file_logging();

    let builder = tauri::Builder::default();
    // W-P0-07 / R1-#25: Single-instance plugin MUST be registered first on Builder on Windows
    // BEFORE opening SQLite, connecting hosts, or running updater maintenance (all moved into
    // `.setup(...)` so secondary launches exit immediately without touching shared state).
    #[cfg(target_os = "windows")]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
        let _ = tray::focus_main_window_impl(app);
    }));
    // W-P3-03: Native launch-at-login autostart management.
    let builder = builder.plugin(tauri_plugin_autostart::init(
        tauri_plugin_autostart::MacosLauncher::LaunchAgent,
        None,
    ));

    #[cfg(all(target_os = "windows", not(debug_assertions)))]
    let builder = builder.plugin(
        tauri::plugin::Builder::<_, ()>::new("orbit-webview2-hardening")
            .js_init_script(shell_prefs::windows_webview2_hardening_init_script())
            .build(),
    );

    let app = builder
        .manage(tray::TrayMenuState::default())
        .manage(shell_prefs::ShellPrefsState::load_default())
        .on_window_event(|window, event| match event {
            tauri::WindowEvent::CloseRequested { api, .. } if window.label() == "main" => {
                if should_intercept_close_to_tray(
                    shell_prefs::is_app_quitting(),
                    shell_prefs::should_close_to_tray(window.app_handle()),
                    tray::is_tray_available(),
                ) {
                    window_state::flush_on_exit(window.app_handle());
                    api.prevent_close();
                    let _ = window.hide();
                }
            }
            tauri::WindowEvent::ThemeChanged(theme) if window.label() == "main" => {
                tray::sync_windows_tray_icon_theme(window.app_handle(), Some(*theme));
                if let Some(app_state) = window.try_state::<DesktopAppState>()
                    && app_state.window_theme_override().is_none()
                    && let Some(webview_win) = window.app_handle().get_webview_window("main")
                {
                    shell_prefs::apply_window_theme_and_background(&webview_win, None);
                }
            }
            tauri::WindowEvent::Destroyed => {
                if let Some(app_state) = window.try_state::<DesktopAppState>() {
                    app_state.cleanup_window_terminal_subscriptions(window.label());
                }
            }
            _ => {}
        })
        .on_page_load(|webview, payload| {
            if matches!(payload.event(), tauri::webview::PageLoadEvent::Finished) {
                zoom::reapply_for_webview(webview);
            }
        })
        .on_menu_event(app_menu::on_menu_event)
        .setup(|app| {
            // Primary-instance initialization (runs strictly AFTER single-instance ownership is established).
            let db_path = default_desktop_db_path();
            tracing::info!(
                version = CURRENT_APP_VERSION,
                db_path = %db_path.display(),
                "Starting Orbit Desktop"
            );
            let core = OrbitAppCore::open_with_options(
                &db_path,
                orbit_client_core::app_core::OrbitCoreOpenOptions {
                    auto_discover_local_daemon: false,
                    worker_threads: Some(
                        orbit_client_core::app_core::default_desktop_worker_threads(),
                    ),
                    ..Default::default()
                },
            )
            .or_else(|err| {
                tracing::error!(
                    error = %err,
                    "Failed to open desktop replica SQLite; falling back to in-memory store"
                );
                OrbitAppCore::open_in_memory_with_discovery(false)
            })?;
            core.connect_all_hosts();
            core.ensure_local_daemon_ready_async(false);
            app.manage(DesktopAppState::new(core));

            updater::sweep_stale_update_staging_dirs();
            let initial_update_tx = updater::reconcile_update_transaction_on_startup();
            updater::spawn_update_transaction_reconciler_if_pending(initial_update_tx.as_ref());

            let percent = window_state::setup_main_window_state(app);
            let persist = window_state::zoom_persistence(app);
            app.manage(zoom::ZoomController::new(percent, persist));
            if let Some(main_win) = app.get_webview_window("main") {
                shell_prefs::apply_window_theme_and_background(&main_win, None);
            }
            #[cfg(target_os = "windows")]
            {
                let _ = notifications::register_windows_aumid(app.handle());
                shell_prefs::schedule_windows_reveal_watchdog(app.handle());
            }
            #[cfg(not(target_os = "windows"))]
            {
                let _ = shell_prefs::reveal_main_window_impl(app.handle());
            }
            #[cfg(target_os = "macos")]
            {
                let (menu, items) = app_menu::build_app_menu(app.handle())?;
                app.set_menu(menu)?;
                app.manage(items);
                app_menu::sync(&app.state::<app_menu::ZoomMenuItems>(), percent);
            }
            tray::setup_system_tray(app);
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            // --- Core event channel & Zoom ---
            subscribe_core_events,
            zoom::get_ui_zoom,
            zoom::step_ui_zoom,
            zoom::set_ui_zoom,
            // --- Fleet, Hosts, Profiles, Projects, Mesh, Cloud Sync & Updates ---
            fleet::get_fleet_overview,
            fleet::get_fleet_sidebar,
            fleet::get_host_detail,
            fleet::on_app_foreground,
            fleet::on_app_background,
            fleet::on_network_changed,
            fleet::pair_host,
            fleet::export_host_pairing_uri,
            fleet::pair_ssh_host,
            fleet::pair_local_host,
            fleet::retry_local_bootstrap,
            fleet::remove_host,
            fleet::update_host_config,
            fleet::set_host_mesh_participate,
            fleet::update_host_relay,
            fleet::apply_relay_to_all_hosts,
            fleet::upgrade_remote_daemon,
            fleet::upsert_project,
            fleet::remove_project,
            fleet::reorder_projects,
            fleet::get_ui_preferences,
            fleet::update_ui_preferences,
            fleet::seed_ui_preferences,
            fleet::reorder_pinned_agents,
            fleet::connect_host,
            fleet::connect_all_hosts,
            fleet::refresh_host,
            fleet::refresh_quotas,
            fleet::refresh_provider_models,
            fleet::upsert_profile,
            fleet::delete_profile,
            fleet::add_connected_host,
            fleet::update_connected_host,
            fleet::remove_connected_host,
            fleet::sync_fleet_connected_hosts,
            fleet::provision_ssh_relay,
            fleet::provision_cloudflare_tunnel_relay,
            fleet::get_app_version,
            fleet::check_app_update,
            fleet::perform_app_self_update,
            fleet::get_last_update_status,
            fleet::sync_local_daemon,
            fleet::upgrade_host_daemon_over_wire,
            fleet::get_cloud_sync_status,
            fleet::cloud_sync_generate_passphrase,
            fleet::cloud_sync_set_server_url,
            fleet::cloud_sync_set_auto_sync,
            fleet::cloud_sync_start_auth_flow,
            fleet::cloud_sync_poll_auth_flow,
            fleet::cloud_sync_unlock_with_passphrase,
            fleet::cloud_sync_now,
            fleet::cloud_sync_export_device_link_uri,
            fleet::cloud_sync_import_device_link_uri,
            fleet::cloud_sync_enable_manual_passphrase,
            fleet::cloud_sync_set_manual_passphrase_mode,
            fleet::cloud_sync_logout,
            fleet::cloud_sync_get_preferences,
            // --- Stage, Agents, Prompts, Permissions, Rewind, Search, Drafts & Side Questions ---
            stage::search_messages,
            stage::search_messages_remote,
            stage::export_agent_transcript,
            stage::save_exported_transcript,
            stage::list_agent_code_blocks,
            stage::get_agent_stage_delta,
            stage::get_agent_stage_turns_slice,
            stage::get_agent_stage_prepend_delta,
            stage::load_older_agent_timeline,
            stage::get_agent_timeline,
            stage::open_agent_timeline,
            stage::get_fallback_provider_catalogs,
            stage::resolve_model_selection,
            stage::get_slash_commands,
            stage::query_slash_commands,
            stage::resolve_slash_input,
            stage::suggest_workspace_verify_command,
            stage::compose_prompt,
            stage::compact_agent_context,
            stage::restart_agent_runtime,
            stage::rank_mention_candidates,
            stage::build_side_question_context,
            stage::summarize_stage_activity_wave,
            stage::disambiguate_file_paths,
            stage::collect_overview_side_question_entries,
            stage::classify_external_link,
            stage::is_valid_https_reference_url,
            stage::parse_orbit_link_target,
            stage::extract_inline_artifact_directives,
            stage::resolve_composer_prompt_dispatch,
            stage::sanitize_composer_draft_utf8,
            stage::estimate_context_window_label,
            stage::validate_git_branch_name,
            stage::parse_hunk_header,
            stage::normalize_and_validate_patch_path,
            stage::extract_file_hunks,
            stage::build_single_hunk_patch,
            stage::derive_default_pr_title,
            stage::parse_board_markdown,
            stage::validate_cron_expr,
            stage::describe_cron_expr,
            stage::is_math_code_fence_lang,
            stage::preprocess_markdown_math,
            stage::render_latex_to_mathml,
            stage::latex_to_unicode_fallback,
            stage::mark_agent_seen,
            stage::mark_agent_unread,
            stage::mark_agent_read,
            stage::toggle_pin_agent,
            stage::seed_thread_prefs,
            stage::create_agent,
            stage::send_prompt,
            stage::enqueue_prompt,
            stage::remove_queued_prompt,
            stage::flush_queued_prompt_now,
            stage::reorder_queued_prompts,
            stage::interrupt_agent,
            stage::interrupt_agent_and_continue,
            stage::set_session_mode,
            stage::set_agent_config,
            stage::sync_composer_draft,
            stage::get_synced_composer_draft,
            stage::list_synced_composer_drafts,
            stage::get_composer_draft,
            stage::set_composer_draft,
            stage::delete_composer_draft,
            stage::archive_agent,
            stage::unarchive_agent,
            stage::delete_agent,
            stage::detach_agent,
            stage::harvest_conversation,
            stage::update_agent,
            stage::summarize_agent,
            stage::update_agent_identity,
            stage::list_provider_subagents,
            stage::open_provider_subagent_timeline,
            stage::get_provider_subagent_turns,
            stage::refresh_pending_permissions,
            stage::preview_rewind_agent,
            stage::rewind_agent,
            stage::fork_agent,
            stage::resolve_permission,
            stage::resolve_plan_approval,
            stage::resolve_permissions_batch,
            stage::answer_question,
            stage::get_context_occupancy,
            stage::get_cached_session_telemetry,
            stage::get_session_telemetry,
            stage::ask_side_question,
            stage::warm_side_session,
            stage::cancel_side_question,
            stage::get_side_question_thread,
            stage::reset_side_question_thread,
            stage::promote_side_question_to_session,
            // --- Workspaces, Files, Boards, Scripts, Instructions, Rules, LSP, FIM & Memory ---
            workspace::list_directory,
            workspace::resolve_host_home_dir,
            workspace::fetch_workspace_board,
            workspace::update_workspace_board,
            workspace::fetch_workspace_events,
            workspace::update_workspace_goal,
            workspace::reset_workspace_board,
            workspace::resolve_workspace_conflict,
            workspace::move_agent_to_workspace_v2,
            workspace::organize_project_workspaces,
            workspace::merge_workspaces,
            workspace::dismiss_cluster_suggestion,
            workspace::spawn_workspace_peer,
            workspace::create_mission_workspace,
            workspace::rename_workspace,
            workspace::archive_workspace_v2,
            workspace::list_workspace_scripts,
            workspace::start_workspace_script,
            workspace::stop_workspace_script,
            workspace::preview_worktree_handoff,
            workspace::execute_worktree_handoff,
            workspace::get_workspace_files,
            workspace::read_workspace_file,
            workspace::resolve_media_url,
            workspace::save_media_file,
            workspace::save_local_file,
            workspace::search_workspace_symbols,
            workspace::write_workspace_file,
            workspace::create_workspace_entry,
            workspace::rename_workspace_entry,
            workspace::delete_workspace_entry,
            workspace::highlight_workspace_code,
            workspace::list_instruction_files,
            workspace::read_instruction_file,
            workspace::save_instruction_file,
            workspace::list_path_rules,
            workspace::upsert_path_rule,
            workspace::delete_path_rule,
            workspace::match_path_rules,
            workspace::list_lsp_servers,
            workspace::lsp_get_diagnostics,
            workspace::lsp_goto_definition,
            workspace::lsp_hover,
            workspace::lsp_references,
            workspace::lsp_completion,
            workspace::lsp_code_action,
            workspace::lsp_rename,
            workspace::lsp_apply_workspace_edit,
            workspace::restart_lsp_server,
            workspace::get_fim_config,
            workspace::update_fim_config,
            workspace::predict_inline_edit,
            workspace::list_project_memories,
            workspace::upsert_project_memory,
            workspace::confirm_project_memory,
            workspace::delete_project_memory,
            workspace::recall_project_memory,
            // --- Git ---
            git::get_git_review,
            git::inspect_git_repos,
            git::fetch_git_status,
            git::fetch_git_diff,
            git::git_stage_files,
            git::git_unstage_files,
            git::git_apply_hunk,
            git::git_discard_files,
            git::git_commit,
            git::git_push,
            git::git_create_pr,
            git::git_stash_list,
            git::git_stash_push,
            git::git_stash_apply,
            git::git_stash_pop,
            git::git_stash_drop,
            git::git_rebase_status,
            git::git_rebase_start,
            git::git_rebase_continue,
            git::git_rebase_abort,
            git::git_rebase_skip,
            git::git_list_conflicts,
            git::git_resolve_conflict,
            git::git_pr_status,
            git::git_generate_commit_message,
            git::git_list_branches,
            git::git_checkout_branch,
            git::run_pr_patrol,
            // --- Terminals ---
            terminal::subscribe_terminal_binary,
            terminal::unsubscribe_terminal_binary,
            terminal::ensure_terminal_slot,
            terminal::start_terminal,
            terminal::attach_terminal,
            terminal::kill_terminal,
            terminal::write_terminal_input,
            terminal::send_terminal_input_slot,
            terminal::resize_terminal,
            terminal::resize_terminal_slot,
            terminal::open_detached_terminal_window,
            terminal::reattach_detached_terminal,
            terminal::ack_terminal_reattach,
            // --- Automations, Capabilities, Extensions, Plugins & Voice ---
            automations::list_artifacts,
            automations::get_artifact,
            automations::delete_artifact,
            automations::read_mcp_resource,
            automations::call_artifact_mcp_tool,
            automations::refresh_acp_agents,
            automations::upsert_custom_acp_agent,
            automations::delete_custom_acp_agent,
            automations::test_acp_agent,
            automations::refresh_acp_registry,
            automations::list_external_mcp_servers,
            automations::upsert_external_mcp_server,
            automations::toggle_external_mcp_server,
            automations::delete_external_mcp_server,
            automations::probe_external_mcp_server,
            automations::create_schedule,
            automations::update_schedule,
            automations::pause_schedule,
            automations::resume_schedule,
            automations::run_schedule_once,
            automations::delete_schedule,
            automations::fetch_schedule_runs,
            automations::get_schedule_runs,
            automations::update_orchestration_config,
            automations::set_account_default_mode,
            automations::sync_orchestration_skills,
            automations::list_managed_skills,
            automations::read_managed_skill,
            automations::upsert_managed_skill,
            automations::toggle_managed_skill,
            automations::delete_managed_skill,
            automations::import_managed_skill,
            automations::create_conditional_timer,
            automations::list_conditional_timers,
            automations::cancel_conditional_timer,
            automations::fire_conditional_timer_now,
            automations::get_usage_insights,
            automations::get_task_routing_policy,
            automations::update_task_routing_policy,
            automations::refresh_recommended_task_routing,
            automations::list_cli_harnesses,
            automations::update_cli_harnesses,
            automations::refresh_host_capabilities,
            automations::install_cli_harness,
            automations::cancel_cli_harness_install,
            automations::uninstall_cli_harness,
            automations::refresh_provider_models_now,
            automations::list_account_slots,
            automations::create_account_slot,
            automations::delete_account_slot,
            automations::set_default_account_slot,
            automations::rename_account_slot,
            automations::set_account_failover_policy,
            automations::switch_conversation_account,
            automations::reconcile_conversation_failover,
            automations::start_account_slot_login,
            automations::submit_account_slot_login_code,
            automations::cancel_account_slot_login,
            automations::list_lifecycle_hooks,
            automations::upsert_lifecycle_hook,
            automations::delete_lifecycle_hook,
            automations::set_project_hooks_trust,
            automations::test_lifecycle_hook,
            automations::list_event_triggers,
            automations::upsert_event_trigger,
            automations::delete_event_trigger,
            automations::test_event_trigger,
            automations::get_guardian_config,
            automations::update_guardian_config,
            automations::list_permission_rules,
            automations::upsert_permission_rule,
            automations::delete_permission_rule,
            automations::list_im_channels,
            automations::upsert_im_channel,
            automations::delete_im_channel,
            automations::test_im_channel,
            automations::get_personal_router_status,
            automations::configure_personal_router,
            automations::discover_fleet_router_hosts,
            automations::export_hermes_bridge_config,
            automations::get_primary_router_selection,
            automations::set_primary_router_selection,
            automations::get_personal_agent_briefing,
            automations::list_personal_agent_activity,
            automations::send_native_approval_notification,
            automations::list_push_devices,
            automations::unregister_push_device,
            automations::update_push_preferences,
            automations::test_push_notification,
            automations::start_goal_run,
            automations::list_goal_runs,
            automations::control_goal_run,
            automations::update_goal_run,
            automations::start_monitor_watch,
            automations::list_monitor_watches,
            automations::stop_monitor_watch,
            automations::list_browser_sessions,
            automations::create_browser_session,
            automations::execute_browser_action,
            automations::close_browser_session,
            automations::update_browser_policy,
            automations::open_remote_preview_tunnel,
            automations::close_remote_preview_tunnel,
            automations::start_batch_fanout,
            automations::start_dag_workflow,
            automations::start_best_of_n,
            automations::list_workflow_runs,
            automations::cancel_workflow_run,
            automations::select_best_of_n_winner,
            automations::list_plugins,
            automations::install_plugin,
            automations::set_plugin_enabled,
            automations::uninstall_plugin,
            automations::invoke_plugin_op,
            automations::render_plugin_ui,
            automations::get_voice_config,
            automations::update_voice_config,
            automations::transcribe_voice_audio,
            automations::parse_voice_transcript,
            automations::approve_voice_permission,
            automations::synthesize_voice_speech,
            // --- Desktop OS Operations, Shell Parity, Rendering, Diagnostics, Sandbox & Audio ---
            shell_prefs::reveal_main_window,
            shell_prefs::install_cli_to_path,
            shell_prefs::get_desktop_shell_prefs,
            shell_prefs::set_desktop_shell_prefs,
            shell_prefs::toggle_window_fullscreen,
            shell_prefs::open_system_microphone_settings,
            desktop_ops::set_window_theme,
            desktop_ops::focus_main_window,
            desktop_ops::update_tray_status,
            desktop_ops::get_local_machine_info,
            desktop_ops::probe_local_provider_readiness,
            desktop_ops::list_ssh_hosts,
            desktop_ops::list_external_editors,
            desktop_ops::open_in_editor,
            desktop_ops::pick_project_folder,
            desktop_ops::open_browser_popout_window,
            desktop_ops::open_external_browser_url,
            desktop_ops::open_local_file_externally,
            desktop_ops::render_qr_svg,
            desktop_ops::render_diagram,
            desktop_ops::parse_markdown_preview,
            desktop_ops::read_clipboard_images,
            desktop_ops::stage_host_attachment_bytes,
            desktop_ops::get_sandbox_config,
            desktop_ops::update_sandbox_config,
            desktop_ops::get_audit_chain_status,
            desktop_ops::export_audit_chain,
            desktop_ops::export_diagnostic_bundle,
            desktop_ops::inspect_external_ide_migration,
            desktop_ops::execute_external_ide_migration,
            desktop_ops::list_system_audio_inputs,
        ])
        .build(tauri::generate_context!());
    match app {
        Ok(app) => app.run(|handle, event| {
            if let tauri::RunEvent::Exit = event {
                window_state::flush_on_exit(handle);
            }
        }),
        Err(error) => {
            tracing::error!(%error, "Failed to build Orbit Tauri desktop application");
            std::process::exit(1);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn window_destroyed_cleans_up_only_that_windows_terminal_subscriptions() {
        let core = OrbitAppCore::open_in_memory().expect("open core");
        let state = DesktopAppState::new(Arc::clone(&core));

        let mut rx_a1 = core.subscribe_terminal_binary("h1", "term-a1");
        let mut rx_a2 = core.subscribe_terminal_binary("h1", "term-a2");
        let rx_b1 = core.subscribe_terminal_binary("h1", "term-b1");

        state.register_window_terminal_subscription("orbit-terminal-a", rx_a1.subscription_id());
        state.register_window_terminal_subscription("orbit-terminal-a", rx_a2.subscription_id());
        state.register_window_terminal_subscription("orbit-terminal-b", rx_b1.subscription_id());
        assert_eq!(core.active_terminal_binary_subscriber_count(), 3);

        // Destroying window A unsubscribes & closes only window A's idle subscriptions
        let cleaned = state.cleanup_window_terminal_subscriptions("orbit-terminal-a");
        assert_eq!(cleaned, 2);
        assert_eq!(core.active_terminal_binary_subscriber_count(), 1);

        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .expect("rt");
        rt.block_on(async {
            assert_eq!(rx_a1.recv().await, None);
            assert_eq!(rx_a2.recv().await, None);
        });

        // Window B's subscription remains live until unregistered/destroyed
        state.unregister_window_terminal_subscription(rx_b1.subscription_id());
        assert_eq!(
            state.cleanup_window_terminal_subscriptions("orbit-terminal-b"),
            0
        );
        core.unsubscribe_terminal_binary(rx_b1.subscription_id());
        assert_eq!(core.active_terminal_binary_subscriber_count(), 0);
    }

    #[test]
    fn close_to_tray_requires_live_tray_availability() {
        assert!(!should_intercept_close_to_tray(false, true, false));
        assert!(!should_intercept_close_to_tray(true, true, true));
        assert!(!should_intercept_close_to_tray(false, false, true));
        assert!(should_intercept_close_to_tray(false, true, true));

        tray::set_tray_available_for_test(false);
        assert!(!tray::is_tray_available());
        tray::set_tray_available_for_test(true);
        assert!(tray::is_tray_available());
        tray::set_tray_available_for_test(false);
    }

    #[test]
    fn webview2_hardening_plugin_builder_typechecks() {
        let _plugin: tauri::plugin::TauriPlugin<tauri::Wry, ()> =
            tauri::plugin::Builder::<tauri::Wry, ()>::new("orbit-webview2-hardening")
                .js_init_script(shell_prefs::windows_webview2_hardening_init_script())
                .build();
    }
}
