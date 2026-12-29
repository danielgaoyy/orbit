import path from "node:path";
import { fileURLToPath } from "node:url";
import { withChrome, withPage } from "./chrome.mjs";
import { exerciseHermesAndUpdates, exerciseLocalSettings, exerciseMultiHostSettings } from "./smoke-settings.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DIST_DIR = path.resolve(__dirname, "..", "dist");

const MOCK_TAURI_INIT_SCRIPT = `(() => {
  try {
    window.localStorage?.clear?.();
    window.sessionStorage?.clear?.();
  } catch {}

  let nextCallbackId = 1;
  let nextEventId = 1;
  const callbacks = new Map();
  const eventListeners = new Map();
  let mockZoomPercent = 100;
  window.smokeZoomCalls = [];
  let smokeWorkspaceArchived = false;
  window.smokeArchiveWorkspaceCalls = [];

  const buildZoomState = (percent) => ({
    zoom_percent: percent,
    min_percent: 80,
    max_percent: 150,
    step_percent: 10,
  });

  const emitMockEvent = (eventName, payload) => {
    const listeners = eventListeners.get(eventName);
    if (!listeners) return;
    for (const [eventId, handlerId] of listeners.entries()) {
      const entry = callbacks.get(handlerId);
      if (!entry) continue;
      if (entry.once) callbacks.delete(handlerId);
      entry.cb({ event: eventName, id: eventId, payload });
    }
  };

  window.__TAURI_EVENT_PLUGIN_INTERNALS__ = {
    unregisterListener(eventName, eventId) {
      eventListeners.get(eventName)?.delete(eventId);
    },
  };

  const mockHost = {
    host_id: "host_smoke_1",
    display_name: "Smoke Host",
    hostname: "smoke.local",
    custom_name: null,
    is_local: true,
    ssh_alias: null,
    route_mode: "direct",
    remote_daemon_port: 6868,
    custom_direct_endpoint: null,
    via_ssh_tunnel: false,
    last_ping_ms: 1,
    daemon_version: "0.17.0",
    os_arch: "darwin/aarch64",
    daemon_pubkey_b64: "",
    direct_endpoints: ["127.0.0.1:6868"],
    relay_url: null,
    connection_state: "online_direct",
    last_error: null,
    available_providers: ["codex"],
    workspace_count: 1,
    agent_count: 1,
    pending_approval_count: 0,
    supports_server_queue: true,
  };

  const mockWorkspace = {
    workspace_id: "ws_smoke_1",
    cwd: "/tmp/smoke",
    source_cwd: "/tmp/smoke",
    project_root: "/tmp/smoke",
    title: "Smoke Workspace",
    is_worktree: false,
    is_curated: true,
    background: false,
    git_branch: "main",
    archived_at: null,
  };
  const routerHost = {
    host_id: mockHost.host_id, host_name: mockHost.display_name, is_local: true, online: true,
    hermes_installed: false, hermes_has_existing_memory: false, hermes_acp_ready: false,
    hermes_gateway_running: false, available_providers: ["codex"], router_enabled: false,
    recommended_score: 0,
  };

  const mockAgent = {
    agent_id: "ag_smoke_1",
    workspace_id: "ws_smoke_1",
    cwd: "/tmp/smoke",
    title: "Smoke Session",
    provider: "codex",
    provider_label: "Codex",
    model: null,
    effort: null,
    mode: "auto",
    status_label: "Idle",
    is_running: false,
    has_armed_timers: false,
    is_awaiting_permission: false,
    parent_agent_id: null,
    latest_seq: 0,
    updated_at_rfc3339: "2026-11-23T00:00:00Z",
    is_pinned: false,
    seen_seq: 0,
    is_unread: false,
  };

  const emptyInsights = {
    touched_files: [],
    background_tasks: [],
    subagents: [],
    ancestor_lineage: [],
    detected_local_urls: [],
  };

  const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const voiceConfigsByHost = new Map();
  const defaultVoiceConfig = () => ({
    enabled: false,
    stt_backend: "local_whisper",
    tts_backend: "system_native",
    language: null,
    vad_threshold: 0.012,
    preroll_ms: 300,
    silence_hangover_ms: 750,
    auto_speak_responses: false,
    voice_id: null,
    openai_endpoint_url: null,
    openai_api_key_env: null,
    stt_model_id: "whisper-base-q5",
    tts_model_id: "kokoro-82m-q8",
  });

  window.__TAURI_INTERNALS__ = {
    metadata: { currentWindow: { label: "main" } },
    transformCallback(cb, once = false) {
      const id = nextCallbackId++;
      callbacks.set(id, { cb, once });
      return id;
    },
    unregisterCallback(id) {
      callbacks.delete(id);
    },
    convertFileSrc(filePath) {
      return filePath;
    },
    async invoke(cmd, args = {}) {
      switch (cmd) {
        case "plugin:event|listen": {
          const eventName = String(args.event ?? "");
          const id = nextEventId++;
          if (!eventListeners.has(eventName)) eventListeners.set(eventName, new Map());
          eventListeners.get(eventName).set(id, args.handler);
          return id;
        }
        case "plugin:event|unlisten": {
          eventListeners.get(String(args.event ?? ""))?.delete(args.eventId);
          return null;
        }
        case "get_ui_zoom": {
          window.smokeZoomCalls.push({ cmd, args });
          return buildZoomState(mockZoomPercent);
        }
        case "set_window_theme": {
          return null;
        }
        case "step_ui_zoom": {
          window.smokeZoomCalls.push({ cmd, args });
          const delta = args.delta === 1 ? 1 : args.delta === -1 ? -1 : 0;
          if (!delta) throw new Error("Invalid zoom step delta");
          mockZoomPercent = Math.max(80, Math.min(150, mockZoomPercent + delta * 10));
          const state = buildZoomState(mockZoomPercent);
          emitMockEvent("orbit://zoom-changed", { ...state, source: args.source || "settings" });
          return state;
        }
        case "set_ui_zoom": {
          window.smokeZoomCalls.push({ cmd, args });
          const raw = Number(args.zoomPercent ?? 100);
          const snapped = Math.round(raw / 10) * 10;
          mockZoomPercent = Math.max(80, Math.min(150, snapped));
          const state = buildZoomState(mockZoomPercent);
          emitMockEvent("orbit://zoom-changed", { ...state, source: args.source || "settings" });
          return state;
        }
        case "subscribe_core_events":
          return null;
        case "reveal_main_window": window.smokeRevealed = true; return;
        case "open_system_microphone_settings": return;
        case "get_last_update_status": return null;
        case "toggle_window_fullscreen": return (window.__TAURI_INTERNALS__.fullscreen = !window.__TAURI_INTERNALS__.fullscreen);
        case "resolve_host_home_dir": return "/home/smoke";
        case "start_terminal":
        case "send_terminal_input_slot":
        case "write_terminal_input": return;
        case "ack_terminal_reattach": {
          const acks = (window.__TAURI_INTERNALS__.terminalReattachAcks ||= []);
          acks.push({
            requestId: args.requestId ?? null,
            ok: Boolean(args.ok),
            error: args.error ?? null,
          });
          return;
        }
        case "install_cli_to_path": {
          const status = window.smokeCliStatus || "already_on_path";
          window.__TAURI_INTERNALS__.cliInstalled = status === "already_on_path";
          return { status, installed_path: "/mock/bin/orbit", bin_dir: "/mock/bin", message: "UNTRANSLATED" };
        }
        case "get_desktop_shell_prefs":
        case "set_desktop_shell_prefs":
          window.__TAURI_INTERNALS__.closeToTray = args.closeToTray ?? window.__TAURI_INTERNALS__.closeToTray ?? false;
          window.__TAURI_INTERNALS__.launchAtLogin = args.launchAtLogin ?? window.__TAURI_INTERNALS__.launchAtLogin ?? false;
          return { close_to_tray: window.__TAURI_INTERNALS__.closeToTray, launch_at_login: window.__TAURI_INTERNALS__.launchAtLogin,
            cli_on_path: Boolean(window.__TAURI_INTERNALS__.cliInstalled), platform: navigator.platform };
        case "get_bridge_info":
          return { protocol_version: 2, core_version: "0.17.0", capabilities: [] };
        case "check_app_update":
          return { latest_version: mockHost.daemon_version, has_newer_version: false };
        case "get_app_version":
          return "0.17.0";
        case "export_host_pairing_uri":
          return "orbit://pair/smoke-fixture";
        case "render_qr_svg":
          return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 8 8"><path d="M1 1h3v3H1z"/></svg>';
        case "suggest_workspace_verify_command":
          return null;
        case "list_external_editors":
        case "list_external_mcp_servers":
        case "list_acp_agents":
        case "list_ssh_hosts":
        case "get_fallback_provider_catalogs":
        case "get_slash_commands":
        case "query_slash_commands":
        case "list_managed_skills":
        case "list_provider_subagents":
        case "list_conditional_timers":
        case "list_goal_runs":
        case "list_monitor_watches":
        case "list_artifacts":
        case "get_workspace_files":
        case "list_lsp_servers":
        case "lsp_query_symbols":
        case "lsp_get_diagnostics":
        case "lsp_goto_definition":
        case "lsp_references":
        case "lsp_completion":
        case "lsp_code_action":
        case "restart_lsp_server":
          return [];
        case "read_mcp_resource":
          return {
            uri: typeof args?.uri === "string" ? args.uri : "ui://smoke/app",
            mime_type: "text/html;profile=mcp-app",
            text: "<div>Smoke MCP App</div>",
            blob_base64: null,
          };
        case "call_artifact_mcp_tool":
          return {
            ok: true,
            is_error: false,
            content: [{ type: "text", text: "ok" }],
            structured_content: null,
            error: null,
          };
        case "lsp_hover":
          return null;
        case "lsp_rename":
        case "lsp_apply_workspace_edit":
          return { applied: false, modified_files: [], total_edits: 0 };
        case "get_cloud_sync_status":
          return null;
        case "cloud_sync_generate_passphrase":
          return "orbit-AAAA-BBBB-CCCC-DDDD-EEEE";
        case "cloud_sync_enable_manual_passphrase":
        case "cloud_sync_set_manual_passphrase_mode":
          return null;
        case "discover_fleet_router_hosts":
          return [routerHost];
        case "get_personal_agent_briefing":
          return {
            personal_agent: null,
            needs_you: [],
            missions: [],
            other_active: [],
            waiting: [],
            hosts: [
              {
                host_id: mockHost.host_id,
                name: mockHost.display_name,
                online: true,
                is_personal_agent_host: false,
              },
            ],
            counts: {
              needs_you: 0,
              running: 0,
              done_recent: 0,
              hosts_online: 1,
              hosts_total: 1,
            },
            since_last_visit: {
              completed: 0,
              auto_handled: 0,
            },
          };
        case "list_personal_agent_activity":
          return [];
        case "get_personal_router_status":
          return {
            config: { enabled: false, provider: "codex", scope: "global_fleet",
              pre_review_mode: "medium_risk_only", share_host_hermes_memory: false,
              has_external_webhook_secret: false },
            host_capabilities: routerHost, managed_workers_count: 0, pending_approvals_count: 0,
          };
        case "list_instruction_files":
          return { host_id: args.hostId, cwd: args.cwd, files: [], total_tokens: 0, merged_preview: "" };
        case "list_push_devices":
          return { devices: [], preferences: {
            enabled: true, notify_permission_required: true, notify_turn_completed: true,
            notify_agent_error: true, notify_goal_finished: true, notify_timer_fired: true,
            include_message_preview: false, quiet_hours_enabled: false, quiet_start_hour: 23,
            quiet_end_hour: 7, push_gateway_url: null, has_gateway_auth_token: false,
          } };
        case "get_usage_insights":
          return { days: args.days, total_cost_usd: 0, total_cache_savings_usd: 0, total_input_tokens: 0,
            total_output_tokens: 0, total_cache_read_tokens: 0, total_turns: 0,
            daily: [], by_model: [], by_project: [], forecasts: [] };
        case "preview_rewind_agent":
          return {
            agent_id: typeof args?.agentId === "string" ? args.agentId : "ag_smoke_1",
            to_seq: typeof args?.toSeq === "number" ? args.toSeq : 0,
            checkpoint_kind: "none",
            files: [],
            external_conflicts: [],
          };
        case "send_native_approval_notification":
          return {
            delivered: true,
            interactive: false,
            actions_mode: "open_to_review_only",
            backend: "smoke_mock",
          };
        case "get_fleet_overview":
          return {
            revision: 1,
            total_pending_approvals: 0,
            hosts: [mockHost],
            projects: [],
          };
        case "get_host_detail":
          return {
            revision: smokeWorkspaceArchived ? 2 : 1,
            host: mockHost,
            discovered_projects: [],
            directory_listing: null,
            models_by_provider: {},
            workspaces: [
              {
                ...mockWorkspace,
                archived_at: smokeWorkspaceArchived ? "2026-12-10T00:00:00Z" : null,
              },
            ],
            agents: [
              {
                ...mockAgent,
                archived_at_rfc3339: smokeWorkspaceArchived ? "2026-12-10T00:00:00Z" : null,
              },
            ],
            last_created_agent_id: null,
            replaced_optimistic_agents: {},
            quotas: [],
            terminals: [],
            active_terminal_id: null,
            active_terminal_slot: 0,
            artifacts: [],
            goal_runs: [],
            monitor_watches: [],
            workflow_runs: [],
            provider_subagents: {},
            effective_task_routes: [],
            account_slots: [],
            account_capabilities: [],
            account_failover_policy: {
              mode: "manual",
              opt_in_confirmed: false,
              max_burst_retries: 3,
              spare_probe_interval_secs: 900,
            },
            active_failovers: [],
            active_account_logins: [],
          };
        case "get_fleet_sidebar": {
          const smokeConv = {
            host_id: mockHost.host_id,
            agent: mockAgent,
            is_worktree: false,
            is_pinned: false,
            is_unread: false,
            seen_seq: 0,
          };
          return {
            revision: smokeWorkspaceArchived ? 2 : 1,
            projects: [
              {
                id: "host_smoke_1::/tmp/smoke",
                host_id: mockHost.host_id,
                name: "smoke",
                primary_cwd: "/tmp/smoke",
                directories: ["/tmp/smoke"],
                git_branch: "main",
                is_git_repo: true,
                pinned_project_id: null,
                is_home_workspace: false,
                sort_weight_ms: 1,
                scope_key: "host_smoke_1::/tmp/smoke",
                is_collapsed: false,
                conversations: smokeWorkspaceArchived ? [] : [smokeConv],
                workspaces: smokeWorkspaceArchived
                  ? []
                  : [
                      {
                        workspace_id: mockWorkspace.workspace_id,
                        title: mockWorkspace.title,
                        cwd: mockWorkspace.cwd,
                        git_branch: mockWorkspace.git_branch,
                        is_worktree: false,
                        board_revision: 0,
                        has_conflict: false,
                        peer_count: 1,
                        running_count: 0,
                        awaiting_count: 0,
                        unread_count: 0,
                        is_multi_agent: false,
                        is_curated: true,
                        conversations: [smokeConv],
                      },
                    ],
                unclassified_conversations: [],
              },
            ],
            launchpad_projects: [],
            needs_attention: [],
            pinned_conversations: [],
          };
        }
        case "archive_workspace_v2":
          window.smokeArchiveWorkspaceCalls.push({
            hostId: args.hostId,
            workspaceId: args.workspaceId,
            keepAgentsUnclassified: Boolean(args.keepAgentsUnclassified),
          });
          if (args.workspaceId === mockWorkspace.workspace_id) {
            smokeWorkspaceArchived = true;
          }
          return null;
        case "get_agent_stage":
          await delay(80);
          return {
            revision: 1,
            host_id: "host_smoke_1",
            agent: mockAgent,
            turns: [],
            pending_permissions: [],
            pending_questions: [],
            pending_plan_approval: null,
            session_turn_diffs: [],
            insights: emptyInsights,
            latest_seq: 0,
          };
        case "get_agent_stage_delta":
          await delay(80);
          return {
            revision: 1,
            host_id: "host_smoke_1",
            agent: mockAgent,
            replace_from_turn_index: 0,
            window_start_turn_index: 0,
            changed_turns: [],
            total_turn_count: 0,
            has_older_turns: false,
            has_older_history: false,
            oldest_loaded_seq: 0,
            pending_permissions: [],
            pending_questions: [],
            pending_plan_approval: null,
            session_turn_diffs: [],
            insights: emptyInsights,
            latest_seq: 0,
            reset: true,
            aux_revision: 1,
            aux_unchanged: false,
          };
        case "get_agent_stage_turns_slice":
          return [];
        case "get_agent_stage_prepend_delta":
          return {
            revision: 0,
            host_id: args?.req?.host_id ?? "host-local",
            agent: null,
            fallback_full: true,
            replace_head_count: 0,
            prepended_turns: [],
            tail_replace_from_turn_index: 0,
            tail_changed_turns: [],
            total_turn_count: 0,
            window_start_turn_index: 0,
            has_older_turns: false,
            has_older_history: false,
            oldest_loaded_seq: 0,
            latest_seq: 0,
            aux_revision: 1,
            aux_unchanged: true,
            pending_permissions: [],
            pending_questions: [],
            session_turn_diffs: [],
            insights: { touched_files: [], background_tasks: [], subagents: [], detected_local_urls: [] },
          };
        case "resolve_media_url":
        case "save_media_file":
        case "save_local_file":
        case "save_exported_transcript":
          return null;
        case "harvest_conversation":
        case "reset_workspace_board":
        case "resolve_plan_approval":
          return null;
        case "list_permission_rules":
          return [];
        case "list_account_slots":
          return {
            slots: [],
            capabilities: [],
            policy: {
              mode: "manual",
              opt_in_confirmed: false,
              max_burst_retries: 3,
              spare_probe_interval_secs: 900,
            },
            active_failovers: [],
          };
        case "start_account_slot_login":
          return {
            session_id: "alogin_smoke",
            provider: args?.provider ?? "antigravity",
            slot_id: args?.slotId ?? "slot_1",
            status: "waiting_for_browser",
            auth_url: "https://accounts.google.com/o/oauth2/auth?mock=1",
            device_code: null,
            needs_code_input: false,
            account_email: null,
            duplicate_of_slot_id: null,
            detail: "Waiting for browser authorization",
            error: null,
            updated_at: new Date().toISOString(),
          };
        case "submit_account_slot_login_code":
        case "cancel_account_slot_login":
          return {
            session_id: args?.sessionId ?? "alogin_smoke",
            provider: "antigravity",
            slot_id: "slot_1",
            status: cmd === "cancel_account_slot_login" ? "cancelled" : "waiting_for_browser",
            auth_url: null,
            device_code: null,
            needs_code_input: false,
            account_email: null,
            duplicate_of_slot_id: null,
            detail: null,
            error: null,
            updated_at: new Date().toISOString(),
          };
        case "get_task_routing_policy":
        case "update_task_routing_policy":
        case "refresh_recommended_task_routing":
          return {
            policy: {
              version: 2,
              enabled: true,
              preset: "auto_zero_config",
              role_rules: [],
              project_pins: [],
            },
            effective_routes: [],
            ready_provider_count: 0,
            distinct_family_count: 0,
            recommended_source: {
              source: cmd === "refresh_recommended_task_routing" ? "remote" : "builtin",
              revision: "2026-12-12.1",
              manifest_updated_at: "2026-12-12T00:00:00Z",
              fetched_at: cmd === "refresh_recommended_task_routing" ? new Date().toISOString() : null,
              source_url: null,
              notes: null,
            },
          };
        case "list_cli_harnesses":
          return [
            {
              harness_id: "claude_code",
              provider: "claude_code",
              acp_agent_id: null,
              display_name: "Claude Code",
              binary_name: "claude",
              installed: true,
              executable_path: "/usr/local/bin/claude",
              installed_version: "2.1.296",
              update_method: "self_update",
              can_update: true,
              update_command_preview: "claude update",
              install_hint: "npm install -g @anthropic-ai/claude-code",
            },
          ];
        case "update_cli_harnesses":
          return {
            results: [],
            upgraded_count: 0,
            up_to_date_count: 1,
            failed_count: 0,
            skipped_count: 0,
            models_refreshed: true,
          };
        case "refresh_provider_models_now":
          return [];
        case "refresh_host_capabilities":
          return { available_providers: ["claude_code", "codex", "antigravity"], readiness: [] };
        case "install_cli_harness":
          return { job_id: "job_smoke_1", harness_id: args.harnessId ?? "claude_code" };
        case "cancel_cli_harness_install":
          return null;
        case "uninstall_cli_harness":
          return true;
        case "retry_local_bootstrap":
          return null;
        case "upsert_permission_rule":
          return {
            id: args.rule?.id ?? "pr_smoke_1",
            scope_kind: args.rule?.scope_kind ?? "project",
            project_cwd: args.rule?.project_cwd ?? "/tmp/smoke",
            provider: args.rule?.provider ?? null,
            tool_kind: args.rule?.tool_kind ?? "shell",
            pattern_kind: args.rule?.pattern_kind ?? "command_prefix",
            pattern: args.rule?.pattern ?? "cargo test",
            decision: args.rule?.decision ?? "allow",
            source: args.rule?.source ?? "manual",
            note: args.rule?.note ?? null,
            created_at: "2026-11-24T00:00:00Z",
            last_matched_at: null,
            match_count: 0,
          };
        case "delete_permission_rule":
          return true;
        case "resolve_permissions_batch":
          return { resolved_count: 0, skipped_count: 0, skipped_reasons: [] };
        case "load_older_agent_timeline":
          return true;
        case "get_local_machine_info":
          return {
            hostname: "mock-mac",
            host_id: null,
            os_arch: "macos / aarch64",
          };
        case "get_git_review":
          return {
            revision: 1,
            host_id: args.hostId ?? "host_smoke_1",
            cwd: args.cwd ?? "/tmp/smoke",
            status: null,
            selected_path: args.path ?? null,
            raw_diff: "",
            diff_files: [],
          };
        case "git_stash_list":
          return { entries: [] };
        case "git_stash_push":
        case "git_stash_apply":
        case "git_stash_pop":
        case "git_stash_drop":
          return {
            action: cmd.replace("git_stash_", ""),
            stash_ref: args.stashRef ?? "stash@{0}",
            summary: "ok",
            had_conflicts: false,
          };
        case "git_rebase_status":
          return {
            in_progress: false,
            kind: "none",
            conflicted_files: [],
            merge_in_progress: false,
            cherry_pick_in_progress: false,
          };
        case "git_rebase_start":
        case "git_rebase_continue":
        case "git_rebase_abort":
        case "git_rebase_skip":
          return {
            action: cmd.replace("git_rebase_", ""),
            status: {
              in_progress: false,
              kind: "none",
              conflicted_files: [],
              merge_in_progress: false,
              cherry_pick_in_progress: false,
            },
            summary: "ok",
          };
        case "git_list_conflicts":
          return { files: [] };
        case "git_resolve_conflict":
          return {
            path: args.path ?? "",
            remaining_blocks: 0,
            staged: true,
            summary: "ok",
          };
        case "git_pr_status":
          return {
            availability: "no_pull_request",
            is_draft: false,
            checks: [],
            passing_checks: 0,
            failing_checks: 0,
            pending_checks: 0,
            review_comments: [],
            unresolved_comment_count: 0,
          };
        case "get_fim_config":
          return {
            mode: "off",
            endpoint_url: null,
            model: null,
            api_key_env: null,
            max_tokens: 128,
            timeout_ms: 1800,
            allow_fast_cli_fallback: false,
          };
        case "update_fim_config":
          return (
            args.config ?? {
              mode: "off",
              endpoint_url: null,
              model: null,
              api_key_env: null,
              max_tokens: 128,
              timeout_ms: 1800,
              allow_fast_cli_fallback: false,
            }
          );
        case "predict_inline_edit":
          return {
            request_id: "00000000-0000-0000-0000-000000000000",
            completion: "",
            latency_ms: 0,
            source: "off",
          };
        case "run_pr_patrol":
          return {
            repo_root: args.cwd ?? "/tmp/smoke",
            base_ref: args.baseRef ?? "main",
            head_ref: args.headRef ?? "HEAD",
            pr_number: args.prNumber ?? null,
            files_reviewed: 0,
            candidates_found: 0,
            findings: [],
            dropped_false_positives: 0,
            summary: "Static scan only. 0 verified findings in 0 reviewed files. 0 files skipped.",
            duration_ms: 12,
          };
        case "git_generate_commit_message":
          return {
            message: "chore: update workspace",
            subject: "chore: update workspace",
            body: null,
            commit_type: "chore",
            scope: null,
            diff_source: "staged",
            files_analyzed: 1,
            generator: "deterministic",
          };
        case "list_path_rules":
          return {
            host_id: args.hostId ?? "host_smoke_1",
            cwd: args.cwd ?? "/tmp/smoke",
            rules: [],
            total_always_tokens: 0,
            token_budget_warning: false,
          };
        case "search_messages":
          return [];
        case "search_messages_remote":
          return { hits: [], remote_hosts_queried: 0, remote_hosts_failed: 0 };
        case "get_context_occupancy":
          return {
            agent_id: args.agentId ?? "ag_smoke_1",
            model: "default",
            context_window_tokens: 200000,
            total_used_tokens: 0,
            occupancy_percent: 0,
            segments: [],
          };
        case "get_cached_session_telemetry":
        case "get_session_telemetry": {
          const aid = args.agentId ?? "ag_smoke_1";
          return {
            agent_id: aid,
            last_turn: {
              output_tps: 248,
              ttft_ms: 600,
              active_generation_ms: 4200,
              total_duration_ms: 19400,
              steps: 14,
              model_duration_ms: 8200,
              tool_duration_ms: 11200,
              ttft_sum_ms: 8400,
              ttft_samples: 14,
              input_tokens: 14200,
              output_tokens: 288,
              cache_read_tokens: 11200,
              cache_write_tokens: 400,
              estimated_cost_usd: 0.042,
              cost_is_official: true,
              is_streaming: false,
              is_estimated: false,
              model: "claude-sonnet-4-6",
              updated_at_ms: 1760000000000,
            },
            session_usage: {
              agent_id: aid,
              turns: 4,
              input_tokens: 48200,
              output_tokens: 1420,
              cache_read_tokens: 34600,
              cache_write_tokens: 1200,
              estimated_cost_usd: 0.148,
              cache_savings_usd: 0.092,
            },
            session_stats: {
              turns: 4,
              steps: 42,
              model_duration_ms: 106000,
              tool_duration_ms: 333000,
              active_generation_ms: 8000,
              ttft_sum_ms: 25200,
              ttft_samples: 42,
              output_tps: 248,
              input_tokens: 74236,
              output_tokens: 19713,
              cache_read_tokens: 2702592,
              cache_write_tokens: 0,
              cost_usd: 0.18,
              cache_savings_usd: 0.09,
              cost_is_official: false,
            },
          };
        }
        case "get_guardian_config":
        case "update_guardian_config":
          return {
            config: args.config ?? {
              enabled: true,
              auto_approve_max_risk: "low",
              use_ai_classifier_for_medium: true,
              classifier_timeout_ms: 4000,
              allow_read_only_tools: true,
              allow_workspace_tests: true,
              blocked_command_patterns: [],
              trusted_command_prefixes: [],
              llm_tier2_enabled: true,
              llm_provider: null,
              llm_model: null,
              llm_timeout_ms: 8000,
            },
            recent_audits: [],
          };
        case "list_lifecycle_hooks":
        case "upsert_lifecycle_hook":
        case "delete_lifecycle_hook":
        case "set_project_hooks_trust":
          return {
            hooks: [],
            recent_executions: [],
            project_hooks_trusted: false,
          };
        case "list_im_channels":
        case "upsert_im_channel":
        case "delete_im_channel":
          return {
            channels: [],
            bindings: [],
            base_webhook_url: "http://127.0.0.1:6868",
          };
        case "list_browser_sessions":
          return {
            host_id: args.hostId ?? "host_smoke_1",
            sessions: [],
            policy: {
              enabled: true,
              headless: true,
              allow_localhost: true,
              allowed_domains: [],
              blocked_domains: [],
              block_password_inputs: true,
              max_sessions: 4,
            },
            chrome_binary: null,
          };
        case "open_remote_preview_tunnel":
          return {
            host_id: args.hostId ?? "host_smoke_1",
            target_port: args.targetPort ?? 5173,
            proxy_host: args.proxyHost ?? null,
            local_port: args.targetPort ?? 5173,
            local_url: "http://127.0.0.1:" + (args.targetPort ?? 5173),
            is_tunneled: false,
          };
        case "close_remote_preview_tunnel":
          return true;
        case "get_sandbox_config":
        case "update_sandbox_config":
          return args.sandboxPolicy ?? {
            mode: "workspace_write",
            writable_roots: [],
            denied_read_paths: ["~/.ssh", "~/.aws"],
            allow_network: false,
            allowed_domains: [],
            denied_domains: [],
          };
        case "get_audit_chain_status":
          return {
            verified_entries: 42,
            broken_seq: null,
            signed_checkpoints: 4,
          };
        case "export_audit_chain":
          return { jsonl: "", next_after_seq: null };
        case "export_diagnostic_bundle":
          return { ok: true, host_id: args.hostId ?? "host_smoke_1", redacted: true };
        case "compact_agent_context":
          return null;
        case "resolve_slash_input": {
          const raw = String(args.req?.raw_text ?? "").trim();
          return {
            kind: raw.startsWith("/") ? "send_prompt" : "not_slash",
            leading_command: null,
            subaction: null,
            wire_prompt: raw,
            display_prompt: raw,
            badges: [],
            command_invocation: null,
            effective_mode_override: null,
            force_queue_if_busy_non_plan: false,
            target_mode: null,
            target_model: null,
            target_effort: null,
            fast_mode_enabled: null,
            argument_text: "",
            focus: null,
            follow_up_prompt: null,
            fork_worktree: false,
            fork_branch: null,
            rewind_steps: null,
            cron_expr: null,
            loop_prompt: null,
            max_runs: null,
            interval_label: null,
            duration_secs: null,
            monitor_note: null,
            panel: null,
            terminal_command: null,
            browser_url: null,
            diff_staged: false,
            error_message: null,
          };
        }
        case "inspect_external_ide_migration":
        case "execute_external_ide_migration":
          return [];
        case "list_project_memories":
        case "recall_project_memory":
          return [];
        case "delete_project_memory":
          return true;
        case "list_plugins":
          return [];
        case "set_plugin_enabled":
        case "uninstall_plugin":
          return null;
        case "invoke_plugin_op":
          return { ok: true };
        case "render_plugin_ui":
          return { root: { type: "badge", text: "OK", tone: "success" } };
        case "get_voice_config":
        case "update_voice_config":
        case "download_voice_model":
        case "delete_voice_model": {
          const voiceHost = typeof args.hostId === "string" ? args.hostId : mockHost.host_id;
          if (cmd === "update_voice_config" && args.config) {
            voiceConfigsByHost.set(voiceHost, { ...defaultVoiceConfig(), ...args.config });
          }
          const voiceConfig = voiceConfigsByHost.get(voiceHost) ?? defaultVoiceConfig();
          return {
            config: voiceConfig,
            models: [],
            capabilities: {
              local_whisper: false,
              local_sense_voice: false,
              local_kokoro: false,
              system_native_tts: true,
              system_client_fallback: true,
            },
          };
        }
        case "transcribe_voice_audio":
        case "parse_voice_transcript":
          return {
            text: typeof args.text === "string" ? args.text : "",
            language: args.language ?? null,
            duration_ms: 0,
            backend_used: "system_client_fallback",
            parsed_intent: null,
          };
        case "approve_voice_permission":
          return "requires_visual_confirmation";
        case "synthesize_voice_speech":
          return {
            audio_wav_base64: "",
            mime_type: "audio/wav",
            duration_ms: 0,
            backend_used: "system_native",
          };
        default:
          return null;
      }
    },
  };
})();`;

const MOCK_SIDE_QUESTION_SCRIPT = MOCK_TAURI_INIT_SCRIPT + `(() => {
  const hostId = "host_smoke_1";
  const agentId = "ag_smoke_1";
  const tab = {
    id: "tab:side_question:t1", kind: "side_question", title: "Side Question",
    hostId, agentId, cwd: "/tmp/smoke", sideQuestionThreadKey: "t1",
  };
  localStorage.setItem("orbit.desktop.sidePanel.v1", JSON.stringify({
    version: 1, byScope: { [hostId + "::" + agentId]: {
      open: true, tabs: [tab], activeTabId: tab.id, split: null, userDismissed: false,
      closedTabs: [], unseenTabIds: [], lastUsedAt: Date.now(),
    } },
  }));
  const invoke = window.__TAURI_INTERNALS__.invoke;
  window.__TAURI_INTERNALS__.invoke = async (cmd, args) => {
    if (cmd === "get_side_question_thread") {
      const common = { provider: "codex", strategy: "context_snapshot", synced_parent_seq: 6, updated_at_ms: 123 };
      return {
        ...common, scope_key: "agent:" + agentId + "::t1", side_thread_id: "thread",
        cwd: tab.cwd, warm: false, parent_latest_seq: 6,
        entries: ["cancelled", "done", "error", "streaming"].map((status, i) => ({
          ...common, entry_id: status, seq: i + 1, question: status, answer: "Partial text",
          status, created_at_ms: 100, provider_label: "Codex",
          steps: [{ step_id: "read", kind: "read", status: "running", label: "Open README.md" }],
        })),
      };
    }
    const result = await invoke(cmd, args);
    if (cmd === "get_fleet_overview") result.hosts[0].supports_rich_side_sessions = true;
    return result;
  };
})();`;

const MOCK_TAURI_MULTI_HOST_INIT_SCRIPT = MOCK_TAURI_INIT_SCRIPT + `(() => {
  const invoke = window.__TAURI_INTERNALS__.invoke;
  const remoteId = "host:ipv6:2001:db8::2";
  const mcpServers = new Map();
  const asRemote = (host) => ({
    ...host,
    host_id: remoteId,
    display_name: "Remote Build Host",
    hostname: "build.example",
    is_local: false,
    ssh_alias: "build",
    direct_endpoints: [],
    workspace_count: 0,
    agent_count: 0,
  });
  window.__TAURI_INTERNALS__.invoke = async (cmd, args = {}) => {
    const result = await invoke(cmd, args);
    if (cmd === "get_fleet_overview") {
      return { ...result, hosts: [...result.hosts, asRemote(result.hosts[0])] };
    }
    if (cmd === "get_host_detail" && args.hostId === remoteId) {
      return { ...result, host: asRemote(result.host), workspaces: [], agents: [] };
    }
    if (cmd === "get_voice_config") window.smokeVoiceHost = args.hostId;
    if (cmd === "list_external_mcp_servers") return mcpServers.get(args.hostId) ?? [];
    if (cmd === "upsert_external_mcp_server") {
      const { host_id, name, scope, transport, enabled, create_only } = args.request;
      const mockScope = scope === "project" ? "project_dot_mcp" : "orbit_user";
      if (create_only && (mcpServers.get(host_id) ?? []).some((s) => s.name === name && s.scope === mockScope)) {
        throw new Error("An MCP server named " + name + " already exists in this scope");
      }
      const servers = [
        ...(mcpServers.get(host_id) ?? []).filter((s) => s.name !== name),
        { id: name, name, transport, enabled, editable: true, env_keys: [], masked_env: {},
          source_path: "mcp.json", scope: scope === "project" ? "project_dot_mcp" : "orbit_user" },
      ];
      mcpServers.set(host_id, servers);
      return servers;
    }
    return result;
  };
})();`;

const MOCK_HERMES_UPDATES = MOCK_TAURI_MULTI_HOST_INIT_SCRIPT + `(() => {
  const invoke = window.__TAURI_INTERNALS__.invoke;
  window.smokeUpdates = [];
  window.smokeHarnessCalls = [];
  window.smokeHermesSwitch = null;
  window.smokeHermesDelete = null;
  let coreEvents;
  let hermesSignedIn = false;
  let hermesBusy = false;
  const hermesDynamicCapability = {
    provider: "acp",
    supported: true,
    max_slots: 0,
    isolation_kind: "env_dir",
    supported_isolation_kinds: ["env_dir", "api_key"],
    reason: null,
    alternatives: [],
    login_methods: [
      { id: "openai-codex", label: "ChatGPT or Codex Subscription", isolation_kind: "env_dir", accepts_code_input: false },
      { id: "nous", label: "Nous Portal", isolation_kind: "env_dir", accepts_code_input: false },
      { id: "google-ai-ultra", label: "Google AI Ultra", isolation_kind: "env_dir", accepts_code_input: true, requires_plugin: "google" },
      { id: "xai-oauth", label: "xAI Grok OAuth", isolation_kind: "env_dir", accepts_code_input: false },
      { id: "custom:lumina", label: "LUMINA Opus 5.5", isolation_kind: "api_key", accepts_code_input: true, is_custom: true },
      { id: "openrouter", label: "OpenRouter", isolation_kind: "api_key", accepts_code_input: true },
      { id: "gemini", label: "Google Gemini", isolation_kind: "api_key", accepts_code_input: true, requires_plugin: "google" },
      { id: "deepseek", label: "DeepSeek", isolation_kind: "api_key", accepts_code_input: true },
    ],
  };
  let hermesSlots = [
    {
      slot_id: "hermes:openai-codex:01c227",
      provider: "acp",
      label: "hermes-wechat",
      isolation_kind: "env_dir",
      account_email: null,
      is_system_default: false,
      principal_hash: "hermes:openai-codex:01c227",
      is_default: true,
      auth_state: "ready",
      cooldown_until: null,
      created_at: "1970-01-01T00:00:00Z",
      last_used_at: null,
    },
    {
      slot_id: "hermes:openai-codex:43bd2b",
      provider: "acp",
      label: "device_code",
      isolation_kind: "env_dir",
      account_email: null,
      is_system_default: false,
      principal_hash: "hermes:openai-codex:43bd2b",
      is_default: false,
      auth_state: "ready",
      cooldown_until: null,
      created_at: "1970-01-01T00:00:01Z",
      last_used_at: null,
    },
  ];
  const makeAccountSlotsSnap = (base) => ({
    ...base,
    slots: [...(base?.slots ?? []), ...hermesSlots.map((s) => ({ ...s }))],
    capabilities: [
      ...(base?.capabilities ?? []).filter((c) => c.provider !== "acp"),
      hermesDynamicCapability,
    ],
  });
  window.smokeSetHermesBusy = (busy) => {
    hermesBusy = busy;
    coreEvents.onmessage({kind: "host_changed", revision: busy ? 90 : 91, host_id: "host_smoke_1"});
  };
  window.__TAURI_INTERNALS__.invoke = async (cmd, args = {}) => {
    if (cmd === "subscribe_core_events") coreEvents = args.onEvent;
    if (cmd === "submit_account_slot_login_code") {
      if (args.code !== "test-only-key" || args.sessionId !== "alogin_smoke") throw new Error("Wrong login submission");
      hermesSignedIn = true;
      coreEvents.onmessage({ kind: "host_changed", revision: 101, host_id: args.hostId });
      return { session_id: args.sessionId, status: "starting", needs_code_input: false };
    }
    if (cmd === "set_default_account_slot" && args.provider === "acp") {
      window.smokeHermesSwitch = args.slotId;
      hermesSlots = hermesSlots.map((s) => ({
        ...s,
        is_default: s.slot_id === args.slotId,
      }));
      const base = await invoke("list_account_slots", args);
      return makeAccountSlotsSnap(base);
    }
    if (cmd === "delete_account_slot" && args.provider === "acp") {
      window.smokeHermesDelete = args.slotId;
      hermesSlots = hermesSlots.filter((s) => s.slot_id !== args.slotId);
      const base = await invoke("list_account_slots", args);
      return makeAccountSlotsSnap(base);
    }
    if (cmd === "check_app_update") return { has_newer_version: true, latest_version: "99.0.0", tag_name: "v99.0.0" };
    if (cmd === "perform_app_self_update") {
      window.smokeUpdates.push("desktop");
      throw new Error("mock download failure");
    }
    if (cmd === "upgrade_host_daemon_over_wire" || cmd === "sync_local_daemon") {
      window.smokeUpdates.push(args.hostId);
      return "ok";
    }
    if (cmd === "set_agent_config") window.smokeSession = args;
    if (cmd === "update_cli_harnesses") {
      window.smokeHarness = args;
      window.smokeHarnessCalls.push(args);
    }
    if (cmd === "cancel_account_slot_login") window.smokeCancelled = args.sessionId;
    if (cmd === "start_account_slot_login") {
      window.smokeLogin = [args.hostId, args.provider, args.slotId, args.isolationKind];
      return { session_id: "alogin_smoke", status: "starting", needs_code_input: true };
    }
    if (cmd === "configure_personal_router") {
      window.smokeRouter = args;
      return { ...await window.__TAURI_INTERNALS__.invoke("get_personal_router_status"), config: args.config };
    }
    const result = await invoke(cmd, args);
    if (cmd === "list_account_slots") return makeAccountSlotsSnap(result);
    if (cmd === "get_fleet_overview") result.hosts[1].daemon_protocol_version = 4;
    if (cmd === "get_fleet_overview" && window.smokeUpdates.length >= 2) result.hosts[1].daemon_version = "99.0.0";
    if (cmd === "get_host_detail" && window.smokeUpdates.includes(args.hostId)) {
      result.host.daemon_version = "99.0.0";
      result.revision++;
    }
    if (cmd === "get_host_detail" && result.agents[0]) {
      Object.assign(result.agents[0], {
        provider: "acp", acp_agent_id: "hermes", model: "openai-codex:gpt-6.3-astra",
        activity_state: hermesBusy ? "working" : "idle", is_running: hermesBusy,
      });
    }
    if (cmd === "get_host_detail") {
      result.account_slots = [...(result.account_slots ?? []), ...hermesSlots.map((s) => ({ ...s }))];
      result.account_capabilities = [
        ...(result.account_capabilities ?? []).filter((c) => c.provider !== "acp"),
        hermesDynamicCapability,
      ];
      result.acp_agents = [{
        installed: true, spec: { id: "hermes", name: "Hermes Agent", command: "hermes", args: ["acp"], enabled: true },
        available_models: [
          { id: "openai-codex:gpt-6.3-astra", label: "ChatGPT or Codex Subscription · gpt-6.3-astra" },
          { id: "nous:hermes-4-405b", label: "Nous Portal · hermes-4-405b" },
        ],
      }];
    }
    if (cmd === "get_host_detail" && hermesSignedIn) {
      result.revision = 101;
      result.active_account_logins = [{session_id: "alogin_smoke", status: "completed", needs_code_input: false}];
      result.acp_agents[0].available_models.push({ id: "openrouter:org/model:free", label: "OpenRouter · org/model:free" });
    }
    if (cmd === "list_cli_harnesses") result.push({
      harness_id: "acp:hermes", acp_agent_id: "hermes", display_name: "Hermes Agent",
      binary_name: "hermes", installed: true, can_update: true, update_command_preview: "hermes update --yes",
    });
    if (cmd === "get_personal_router_status") {
      result.host_capabilities.hermes_installed = true;
      Object.assign(result.config, { provider: "acp", acp_agent_id: "hermes", model: "openai-codex:gpt-6.3-astra" });
    }
    return result;
  };
})();`;

function paginatedSessionScript({ longReplies = false, history = false, delayHistory = false } = {}) {
  const makeParagraph = (text) => [
    {
      kind: "paragraph",
      spans: [
        {
          text,
          bold: false,
          italic: false,
          strikethrough: false,
          inline_code: false,
          link_url: null,
        },
      ],
    },
  ];
  const zeroCounts = {
    edited_file_count: 0,
    created_file_count: 0,
    command_count: 0,
    read_file_count: 0,
    search_count: 0,
    subagent_count: 0,
    mcp_server_count: 0,
    other_tool_count: 0,
    thought_count: 0,
    narration_count: 0,
    action_steps: 0,
    total_steps: 0,
    failed_count: 0,
    denied_count: 0,
    unrecovered_failure_count: 0,
    additions: 0,
    deletions: 0,
  };
  const makeTurn = (idx) => {
    const promptSeq = idx * 3;
    const replySeq = idx * 3 + 1;
    const promptText = `Paginated prompt turn ${idx}`;
    const replyText = longReplies || (history && idx >= 118)
      ? `Paginated response ${idx}. `.repeat(200)
      : `Paginated response ${idx}`;
    const replyBlocks = makeParagraph(replyText);
    if (longReplies && idx === 119) {
      replyBlocks.push({
        kind: "code_block",
        language: "ts",
        raw_code: "const orbitZoom = 100;\nconst orbitTextSize = 15;",
        lines: [
          {
            line_number: 1,
            tokens: [
              { text: "const orbitZoom = 100;", fg_hex: "#d4d4d8", light_fg_hex: "#27272a", bold: false, italic: false },
            ],
          },
          {
            line_number: 2,
            tokens: [
              { text: "const orbitTextSize = 15;", fg_hex: "#d4d4d8", light_fg_hex: "#27272a", bold: false, italic: false },
            ],
          },
        ],
      });
    }
    const replyItem = {
      item_type: "assistant_message",
      seq: replySeq,
      item_id: `m_pag_${idx}`,
      text: replyText,
      streaming: false,
      blocks: replyBlocks,
      timestamp_ms: 1732360001000 + idx * 1000,
    };
    return {
      key: `turn-${idx}`,
      turn_index: history ? idx - 92 : idx,
      anchor_seq: promptSeq,
      user_prompt: {
        item_type: "user_prompt",
        seq: promptSeq,
        message_id: `u_pag_${idx}`,
        text: promptText,
        badges: [],
        blocks: makeParagraph(promptText),
        timestamp_ms: 1732360000000 + idx * 1000,
      },
      agent_message: null,
      is_compaction_command: false,
      folded_steps: [],
      work_counts: zeroCounts,
      work_summary_label: "",
      work_summary_live_label: "",
      work_summary_live_detail: null,
      work_summary_includes_failure: false,
      thought_duration_ms: null,
      work_duration_ms: null,
      turn_duration_ms: null,
      terminal_reply: replyItem,
      last_assistant_reply: {
        ...replyItem,
        blocks: [],
      },
      notices: [],
      compactions: [],
      live_segments: [
        {
          kind: "assistant_message",
          key: `seg_m_${idx}`,
          item: replyItem,
        },
      ],
      turn_diffs: [],
      has_error: false,
      has_unrecovered_error: false,
      has_active_item: false,
      started_at_ms: 1732360000000 + idx * 1000,
      completed_at_ms: 1732360001000 + idx * 1000,
      latest_activity_ms: 1732360001000 + idx * 1000,
      latest_visible_progress_ms: 1732360001000 + idx * 1000,
    };
  };
  const turns = [117, 118, 119].map(makeTurn);
  if (turns.length > 0) {
    turns[0].agent_message = {
      item_type: "agent_message",
      seq: 350,
      message_id: "am_smoke_queued_1",
      kind: "finish_notification",
      source_agent_id: "ag_smoke_worker",
      source_host_id: "host_smoke_1",
      source_title: "Codex Worker",
      event: "finished",
      text: "Worker finished cleanly while parent turn was running",
      permission_context: null,
      delivery_status: "queued",
      delivery_turn_id: null,
      blocking_turn_id: "turn_parent_1",
      queued_at_ms: 1732360000500,
      dispatched_at_ms: null,
      settled_at_ms: null,
      blocks: [],
      timestamp_ms: 1732360000500,
    };
  }
  const boundaryTurn = makeTurn(92);
  boundaryTurn.key = "turn-boundary";
  boundaryTurn.terminal_reply.blocks = makeParagraph("Earlier content merged into the first reply. ".repeat(50));
  const baseScript = MOCK_TAURI_INIT_SCRIPT.slice(0, -5);
  return `${baseScript}
  const older = ${JSON.stringify(history ? Array.from({ length: 25 }, (_, i) => makeTurn(92 + i)) : [])};
  let remotePage = false;
  window.historyRequests = [];
  const origInvoke = window.__TAURI_INTERNALS__.invoke;
  window.__TAURI_INTERNALS__.invoke = async (cmd, args = {}) => {
    if (cmd === "get_agent_stage_delta") {
      return {
        revision: 4,
        host_id: "host_smoke_1",
        agent: {
          agent_id: "ag_smoke_1",
          workspace_id: "ws_smoke_1",
          cwd: "/tmp/smoke",
          title: "Smoke Session",
          provider: "codex",
          provider_label: "Codex",
          model: null,
          effort: null,
          mode: "auto",
          status_label: "Idle",
          is_running: false,
          is_awaiting_permission: false,
          parent_agent_id: null,
          latest_seq: 358,
          updated_at_rfc3339: "2026-11-23T00:00:00Z",
          is_pinned: false,
          seen_seq: 358,
          is_unread: false,
        },
        replace_from_turn_index: ${history ? 25 : 117},
        window_start_turn_index: ${history ? 25 : 117},
        changed_turns: ${JSON.stringify(turns)},
        total_turn_count: ${history ? 28 : 120},
        has_older_turns: true,
        has_older_history: true,
        oldest_loaded_seq: ${history ? 276 : 350},
        pending_permissions: [],
        pending_questions: [],
        pending_plan_approval: null,
        session_turn_diffs: [],
        insights: {
          touched_files: [],
          background_tasks: [],
          subagents: [],
          ancestor_lineage: [],
          detected_local_urls: [],
        },
        latest_seq: 358,
        reset: true,
        aux_revision: 1,
        aux_unchanged: false,
      };
    }
    if (cmd === "get_agent_stage_turns_slice") {
      window.historyRequests.push(args.startTurnIndex);
      await new Promise(resolve => {
        if (${delayHistory}) window.releaseHistory = resolve;
        else setTimeout(resolve, 80);
      });
      return older.slice(args.startTurnIndex, args.startTurnIndex + args.count);
    }
    if (cmd === "load_older_agent_timeline") {
      window.historyRequests.push("remote");
      remotePage = ${history && !delayHistory};
      return remotePage;
    }
    if (cmd === "search_messages_remote" && ${delayHistory}) {
      return {
        hits: args.query === "Paginated prompt turn 93" ? [{
          host_id: "host_smoke_1", agent_id: "ag_smoke_1", seq: 279,
          role: "user", snippet: args.query, is_unloaded: true,
        }] : [],
        remote_hosts_queried: 1, remote_hosts_failed: 0,
      };
    }
    if (cmd === "get_agent_stage_prepend_delta") {
      return {
        revision: remotePage ? 5 : 0,
        host_id: args?.req?.host_id ?? "host-local",
        agent: null,
        fallback_full: !remotePage,
        replace_head_count: remotePage ? 1 : 0,
        prepended_turns: remotePage ? [${JSON.stringify(boundaryTurn)}] : [],
        tail_replace_from_turn_index: remotePage ? 28 : 0,
        tail_changed_turns: [],
        total_turn_count: remotePage ? 28 : 0,
        window_start_turn_index: 0,
        has_older_turns: false,
        has_older_history: false,
        oldest_loaded_seq: remotePage ? 273 : 0,
        latest_seq: remotePage ? 358 : 0,
        aux_revision: 1,
        aux_unchanged: true,
        pending_permissions: [],
        pending_questions: [],
        session_turn_diffs: [],
        insights: { touched_files: [], background_tasks: [], subagents: [], detected_local_urls: [] },
      };
    }
    if (cmd === "resolve_media_url") {
      return null;
    }
    return origInvoke(cmd, args);
  };
})();`;
}

function formatRemoteObject(arg) {
  if (!arg || typeof arg !== "object") return String(arg);
  if (arg.value !== undefined) return String(arg.value);
  if (arg.description !== undefined) return String(arg.description);
  if (arg.unserializableValue !== undefined) return String(arg.unserializableValue);
  return `[${arg.type || "object"}]`;
}

async function runPass({ port, serverUrl, name, initScript, assertHealth, exercise, colorScheme, platform = "MacIntel" }) {
  return withPage(port, async (cdp) => {
    const exceptions = [];
    const allConsoleErrors = [];

    cdp.on("Runtime.exceptionThrown", (params) => {
      const details = params?.exceptionDetails;
      const text =
        details?.exception?.description ||
        details?.text ||
        JSON.stringify(params);
      exceptions.push(text);
    });

    cdp.on("Runtime.consoleAPICalled", (params) => {
      if (params?.type !== "error") return;
      const formatted = Array.isArray(params.args)
        ? params.args.map(formatRemoteObject).join(" ")
        : "";
      allConsoleErrors.push(formatted);
    });

    cdp.on("Log.entryAdded", (params) => {
      const entry = params?.entry;
      if (entry?.level === "error" && entry?.source === "javascript") {
        const text = entry.text || JSON.stringify(entry);
        allConsoleErrors.push(text);
      }
    });

    await cdp.send("Page.enable");
    await cdp.send("Runtime.enable");
    await cdp.send("Log.enable");

    if (exercise) {
      const { userAgent } = await cdp.send("Browser.getVersion");
      await cdp.send("Emulation.setUserAgentOverride", { userAgent, platform, acceptLanguage: "en-US" });
      await cdp.send("Emulation.setDeviceMetricsOverride", {
        width: 1512, height: 850, deviceScaleFactor: 1, mobile: false,
      });
      await cdp.send("Emulation.setEmulatedMedia", {
        features: [{ name: "prefers-color-scheme", value: colorScheme }],
      });
    }

    if (initScript) {
      await cdp.send("Page.addScriptToEvaluateOnNewDocument", {
        source: initScript,
      });
    }

    const loadedPromise = cdp.waitForEvent("Page.loadEventFired", 15_000);
    await cdp.send("Page.navigate", { url: serverUrl });
    await loadedPromise;

    const evalRes = await cdp.send("Runtime.evaluate", {
      awaitPromise: true,
      returnByValue: true,
      expression: `new Promise((resolve) => {
        setTimeout(() => {
          requestAnimationFrame(() => {
            requestAnimationFrame(() => {
              const root = document.getElementById("root");
              const bodyText = document.body?.innerText || "";
              const errorPre = document.querySelector("pre")?.innerText || "";
              resolve({
                hasErrorBoundary: bodyText.includes("Orbit UI Render Error"),
                errorText: errorPre || bodyText.slice(0, 400),
                bodyText: bodyText.slice(0, 600),
                htmlLen: root?.innerHTML?.length || 0,
                hasMain: Boolean(document.querySelector("main")),
                hasTextarea: Boolean(document.querySelector("textarea")),
              });
            });
          });
        }, 1500);
      })`,
    });

    const health = evalRes?.result?.value;
    if (!health || typeof health !== "object") {
      throw new Error(`[${name}] Failed to evaluate DOM health: ${JSON.stringify(evalRes)}`);
    }

    const failures = [];
    if (exercise) {
      try {
        await exercise(cdp);
      } catch (error) {
        failures.push(error.message);
      }
    }
    if (exceptions.length > 0) {
      failures.push(
        `Uncaught page exceptions (${exceptions.length}):\n  - ${exceptions.join("\n  - ")}`,
      );
    }
    if (allConsoleErrors.length > 0) {
      failures.push(
        `Console errors (${allConsoleErrors.length}):\n  - ${allConsoleErrors.join("\n  - ")}`,
      );
    }
    if (health.hasErrorBoundary) {
      failures.push(`RootErrorBoundary rendered 'Orbit UI Render Error': ${health.errorText}`);
    }
    if (health.htmlLen < 200) {
      failures.push(`#root innerHTML length too small (${health.htmlLen} < 200).`);
    }
    for (const err of assertHealth(health)) {
      failures.push(err);
    }

    return {
      name,
      ok: failures.length === 0,
      failures,
      health,
      consoleErrorCount: allConsoleErrors.length,
    };
  });
}

async function runStageExercise(cdp, exercise) {
  const result = await cdp.send("Runtime.evaluate", {
    awaitPromise: true,
    returnByValue: true,
    expression: `(${exercise})()`,
  });
  if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description ?? result.exceptionDetails.text);
}

async function exerciseStageHistory(cdp) {
  await runStageExercise(cdp, async function () {
    const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
    const rows = () => [...document.querySelectorAll('[data-orbit-turn-index]')];
    const viewport = rows()[0].closest('[data-slot="scroll-area-viewport"]');
    const promptY = idx => {
      const row = rows().find(el => el.textContent.includes('Paginated prompt turn ' + idx));
      return row && row.getBoundingClientRect().top + parseFloat(getComputedStyle(row).paddingTop);
    };
    const errors = [];
    for (const [idx, requests] of [[117, [1]], [93, [1, 0]], [93, [1, 0, 'remote']]]) {
      viewport.scrollTop = 0;
      await new Promise(requestAnimationFrame);
      const before = promptY(idx);
      await wait(450);
      const after = promptY(idx);
      if (before == null || after == null || Math.abs(before - after) > 2 || viewport.scrollTop <= 0 ||
          JSON.stringify(window.historyRequests) !== JSON.stringify(requests)) {
        errors.push({ idx, before, after, top: viewport.scrollTop, requests: [...window.historyRequests] });
      }
    }
    const list = rows();
    const first = list.find(el => el.getBoundingClientRect().bottom > viewport.getBoundingClientRect().top);
    const next = list[list.indexOf(first) + 1];
    first.style.minHeight = (first.getBoundingClientRect().height + 500) + 'px';
    await new Promise(requestAnimationFrame);
    await new Promise(requestAnimationFrame);
    const overlap = first.getBoundingClientRect().bottom - next.getBoundingClientRect().top;
    if (overlap > 1) errors.push({ overlap });
    if (errors.length) throw new Error(`Stage history: ${JSON.stringify(errors)}`);
  });
}

async function exerciseStageFindCancellation(cdp) {
  await runStageExercise(cdp, async function () {
    const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
    const until = async (read, label) => {
      const deadline = performance.now() + 3000;
      while (performance.now() < deadline) {
        const value = read();
        if (value) return value;
        await wait(20);
      }
      throw new Error(`Timed out waiting for ${label}`);
    };
    window.dispatchEvent(new KeyboardEvent('keydown', {
      key: 'f', code: 'KeyF', metaKey: true, ctrlKey: true, bubbles: true, cancelable: true,
    }));
    const input = await until(() => document.querySelector('[data-orbit-stage-find] input'), 'stage find');
    const setQuery = value => {
      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(input, value);
      input.dispatchEvent(new Event('input', { bubbles: true }));
    };
    setQuery('Paginated prompt turn 93');
    const release = await until(() => window.releaseHistory, 'older history request');
    setQuery('Paginated prompt turn 119');
    await wait(450);
    const getRows = () => [...document.querySelectorAll('[data-orbit-turn-index]')];
    const scroller = getRows()[0].closest('[data-slot="scroll-area-viewport"]');
    const describe = () => ({
      top: scroller.scrollTop,
      rows: getRows().map(el => el.textContent.match(/Paginated prompt turn \d+/)?.[0]),
    });
    const before = describe();
    release();
    await wait(450);
    const row = getRows().find(el =>
      el.textContent.includes('Paginated prompt turn 119'));
    const viewport = row?.closest('[data-slot="scroll-area-viewport"]');
    const rowTop = row?.getBoundingClientRect().top;
    if (!viewport || rowTop > viewport.getBoundingClientRect().bottom ||
        row.getBoundingClientRect().bottom < viewport.getBoundingClientRect().top ||
        window.historyRequests.length !== 1) {
      throw new Error(`A stale search moved the viewport: ${JSON.stringify({ before, after: describe(), rowTop, requests: window.historyRequests })}`);
    }
  });
}

async function exerciseWorkspaceArchiveDialog(cdp) {
  async function evalVal(expr) {
    const res = await cdp.send("Runtime.evaluate", {
      awaitPromise: true,
      returnByValue: true,
      expression: expr,
    });
    if (res.exceptionDetails) {
      throw new Error(res.exceptionDetails.exception?.description || res.exceptionDetails.text);
    }
    return res.result.value;
  }

  async function waitFor(label, expr) {
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      const value = await evalVal(expr);
      if (value) return value;
      await new Promise((r) => setTimeout(r, 40));
    }
    throw new Error(`Timed out waiting for ${label}`);
  }

  async function clickPoint(point) {
    await cdp.send("Input.dispatchMouseEvent", { type: "mouseMoved", ...point });
    await cdp.send("Input.dispatchMouseEvent", {
      type: "mousePressed",
      ...point,
      button: "left",
      clickCount: 1,
    });
    await cdp.send("Input.dispatchMouseEvent", {
      type: "mouseReleased",
      ...point,
      button: "left",
      clickCount: 1,
    });
  }

  // Regression: Sidebar right-click context menu must NOT click through to `z-20` sidebar controls.
  // 1) Right-click the expanded project header -> menu opens, backdrop covers the sidebar header.
  // 2) First left-click on the project header outside the menu ONLY dismisses the menu (project stays expanded).
  // 3) Second left-click on the project header collapses the project directory.
  // 4) Re-expand, then verify clicking the project `⋯` button twice opens and cleanly closes without re-open bounce.
  const projPoint = await waitFor(
    "expanded project header row in sidebar",
    `(() => {
      const wsBtn = [...document.querySelectorAll("button")].find((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      const collapseGrid = wsBtn?.closest(".orbit-collapse-grid");
      const projSection = collapseGrid?.parentElement;
      const projBtn = projSection?.querySelector("button");
      if (!projBtn || collapseGrid?.getAttribute("data-open") !== "true") return null;
      const r = projBtn.getBoundingClientRect();
      return r.width > 0 && r.height > 0 ? { x: r.left + 28, y: r.top + r.height / 2 } : null;
    })()`,
  );
  await cdp.send("Input.dispatchMouseEvent", { type: "mouseMoved", ...projPoint });
  await evalVal(`(() => {
    const wsBtn = [...document.querySelectorAll("button")].find((b) =>
      b.textContent?.includes("Smoke Workspace")
    );
    const projBtn = wsBtn.closest(".orbit-collapse-grid").parentElement.querySelector("button");
    const r = projBtn.getBoundingClientRect();
    projBtn.dispatchEvent(new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: r.left + 80,
      clientY: r.top + r.height,
    }));
    return true;
  })()`);

  await waitFor(
    "project context menu open with InternalBackdrop shielding sidebar",
    `(() => {
      const menu = document.querySelector('[data-slot="dropdown-menu-content"]');
      if (!menu) return false;
      const hit = document.elementFromPoint(${projPoint.x}, ${projPoint.y});
      return Boolean(hit && hit.getAttribute("role") === "presentation" && hit.hasAttribute("data-base-ui-inert"));
    })()`,
  );

  // First click on project header outside menu: closes menu, keeps project expanded!
  await clickPoint(projPoint);
  await waitFor(
    "first outside click closes project menu without collapsing project",
    `(() => {
      if (document.querySelector('[data-slot="dropdown-menu-content"]')) return false;
      const wsBtn = [...document.querySelectorAll("button")].find((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      const collapseGrid = wsBtn?.closest(".orbit-collapse-grid");
      if (collapseGrid?.getAttribute("data-open") !== "true") {
        throw new Error("First click outside context menu unexpectedly collapsed the project directory");
      }
      return true;
    })()`,
  );

  // Second click on project header: collapses project directory!
  await clickPoint(projPoint);
  await waitFor(
    "second click collapses project directory",
    `(() => {
      const wsBtn = [...document.querySelectorAll("button")].find((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      const collapseGrid = wsBtn?.closest(".orbit-collapse-grid");
      return collapseGrid?.getAttribute("data-open") === "false";
    })()`,
  );

  // Re-expand project directory for subsequent checks (wait until collapse grid finishes expanding).
  await clickPoint(projPoint);
  await waitFor(
    "third click re-expands project directory",
    `(() => {
      const wsBtn = [...document.querySelectorAll("button")].find((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      const grid = wsBtn?.closest(".orbit-collapse-grid");
      const inner = wsBtn?.closest(".orbit-collapse-inner");
      return (
        grid?.getAttribute("data-open") === "true" &&
        (inner?.getBoundingClientRect().height ?? 0) >= 28 &&
        (wsBtn?.getBoundingClientRect().height ?? 0) >= 24
      );
    })()`,
  );

  // Hover project header, click `⋯` options button to open menu, then click `⋯` again to close cleanly.
  await cdp.send("Input.dispatchMouseEvent", { type: "mouseMoved", ...projPoint });
  const projMorePoint = await waitFor(
    "project options ellipsis button",
    `(() => {
      const wsBtn = [...document.querySelectorAll("button")].find((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      const projSection = wsBtn?.closest(".orbit-collapse-grid")?.parentElement;
      const btn = projSection?.querySelector('button[data-proj-action="true"][aria-label*="project options" i]');
      if (!btn || !btn.parentElement) return null;
      if (getComputedStyle(btn.parentElement).pointerEvents === "none") return null;
      const r = btn.getBoundingClientRect();
      return r.width > 0 && r.height > 0 ? { x: r.left + r.width / 2, y: r.top + r.height / 2 } : null;
    })()`,
  );
  await clickPoint(projMorePoint);
  await waitFor(
    "project menu opened via ellipsis button",
    `Boolean(document.querySelector('[data-slot="dropdown-menu-content"]'))`,
  );
  await clickPoint(projMorePoint);
  await waitFor(
    "second click on ellipsis button closes project menu without re-open bounce",
    `!document.querySelector('[data-slot="dropdown-menu-content"]')`,
  );
  const stayedClosed = await evalVal(
    `new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => {
      resolve(!document.querySelector('[data-slot="dropdown-menu-content"]'));
    })))`,
  );
  if (!stayedClosed) {
    throw new Error("Project options menu bounced back open after second click on ellipsis button");
  }

  // Right-click the curated workspace row in the sidebar to open LazySharedWorkspaceMenu.
  const wsPoint = await waitFor(
    "curated workspace row in sidebar",
    `(() => {
      const btn = [...document.querySelectorAll("button")].find((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      if (!btn) return null;
      const r = btn.getBoundingClientRect();
      return r.width > 0 && r.height > 0 ? { x: r.left + r.width / 2, y: r.top + r.height / 2 } : null;
    })()`,
  );
  await cdp.send("Input.dispatchMouseEvent", { type: "mouseMoved", ...wsPoint });
  await evalVal(`(() => {
    const btn = [...document.querySelectorAll("button")].find((b) =>
      b.textContent?.includes("Smoke Workspace")
    );
    const r = btn.getBoundingClientRect();
    btn.dispatchEvent(new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: r.left + r.width / 2,
      clientY: r.top + r.height / 2,
    }));
    return true;
  })()`);

  // Click "Archive all" in the workspace dropdown menu.
  const archiveMenuItemPoint = await waitFor(
    "Archive all menu item",
    `(() => {
      const item = [...document.querySelectorAll('[data-slot="dropdown-menu-item"]')].find((el) =>
        el.textContent?.trim() === "Archive all"
      );
      if (!item) return null;
      const r = item.getBoundingClientRect();
      return r.width > 0 && r.height > 0 ? { x: r.left + r.width / 2, y: r.top + r.height / 2 } : null;
    })()`,
  );
  await clickPoint(archiveMenuItemPoint);

  // ConfirmDialog MUST mount and stay open even after the dropdown menu closes and unmounts.
  const confirmBtnPoint = await waitFor(
    "Archive workspace ConfirmDialog",
    `(() => {
      const dialog = document.querySelector('[data-slot="confirm-dialog"]');
      if (!dialog) return null;
      const btn = [...dialog.querySelectorAll("button")].find((b) =>
        b.textContent?.trim() === "Archive all"
      );
      if (!btn) return null;
      const r = btn.getBoundingClientRect();
      return r.width > 0 && r.height > 0 ? { x: r.left + r.width / 2, y: r.top + r.height / 2 } : null;
    })()`,
  );
  await clickPoint(confirmBtnPoint);

  // Verify IPC fired, ConfirmDialog closed, and the workspace disappeared from the sidebar.
  await waitFor(
    "archive_workspace_v2 invocation and sidebar removal",
    `(() => {
      const calls = window.smokeArchiveWorkspaceCalls || [];
      const dialogOpen = Boolean(document.querySelector('[data-slot="confirm-dialog"]'));
      const stillInSidebar = [...document.querySelectorAll("button")].some((b) =>
        b.textContent?.includes("Smoke Workspace")
      );
      return (
        calls.length === 1 &&
        calls[0].hostId === "host_smoke_1" &&
        calls[0].workspaceId === "ws_smoke_1" &&
        calls[0].keepAgentsUnclassified === false &&
        !dialogOpen &&
        !stillInSidebar
      );
    })()`,
  );
}

async function main() {
  await withChrome(DIST_DIR, async ({ port, serverUrl }) => {
    const passes = [
      await runPass({
        port,
        serverUrl,
        name: "bare-browser-empty-host",
        initScript: null,
        assertHealth: (health) => {
          const errs = [];
          if (!health.hasMain) {
            errs.push("Expected <main> landmark in bare browser render.");
          }
          if (!health.bodyText.includes("Pair or select an Orbit host to begin.")) {
            errs.push(
              `Expected empty-host onboarding prompt in bare browser render, got: ${JSON.stringify(health.bodyText)}`,
            );
          }
          return errs;
        },
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-windows-shell",
        platform: "Win32",
        initScript: MOCK_TAURI_INIT_SCRIPT,
        colorScheme: "dark",
        assertHealth: health => health.hasTextarea ? [] : ["Missing Windows composer"],
        exercise: cdp => runStageExercise(cdp, async function () {
          if (!window.smokeRevealed || !document.documentElement.classList.contains("orbit-windows")) {
            throw new Error("Windows main window did not reveal after theme initialization");
          }
          const chrome = document.createElement("button");
          chrome.style.userSelect = "none";
          const dialog = document.createElement("div");
          dialog.setAttribute("role", "dialog");
          dialog.append(chrome);
          document.body.append(dialog);
          const dispatch = (key, modifiers = {}) => chrome.dispatchEvent(
            new KeyboardEvent("keydown", { key, ...modifiers, bubbles: true, cancelable: true }),
          );
          const print = new KeyboardEvent("keydown", {
            key: "p", ctrlKey: true, bubbles: true, cancelable: true,
          });
          chrome.dispatchEvent(print);
          if (!print.defaultPrevented) throw new Error("Ctrl+P leaked to browser print behind a dialog");
          for (const key of ["F5", "F7", "F11", "r", "u", "ArrowLeft", "ArrowRight"]) {
            if (dispatch(key, { ctrlKey: key.length === 1, altKey: key.startsWith("Arrow") })) {
              throw new Error("Unblocked browser accelerator " + key);
            }
          }
          if (!window.__TAURI_INTERNALS__.fullscreen) throw new Error("Fullscreen command missing");
          if (!dispatch("F5", { isComposing: true })) throw new Error("Blocked composing key");
          const menu = el => el.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true }));
          if (menu(chrome) || !menu(document.querySelector("textarea"))) throw new Error("Context menu ownership failed");
          if (!dispatch("p", { ctrlKey: true, keyCode: 229 })) throw new Error("Blocked composing print chord");
          await new Promise(resolve => setTimeout(resolve, 350));
          const quickOpen = () => document.querySelector('[role="dialog"] input[data-quick-open-search]');
          if (quickOpen()) throw new Error("Quick Open appeared behind a dialog");
          for (const key of ["r", "u", "p", "ArrowLeft", "ArrowRight"]) {
            if (!dispatch(key, { ctrlKey: key.length === 1, altKey: key.startsWith("Arrow"), shiftKey: true })) {
              throw new Error("Blocked shifted shortcut " + key);
            }
          }
          dialog.remove();
          const terminal = document.createElement("div");
          terminal.className = "xterm";
          document.body.append(terminal);
          if (!terminal.dispatchEvent(new KeyboardEvent("keydown", {
            key: "p", ctrlKey: true, bubbles: true, cancelable: true,
          }))) throw new Error("Stole Ctrl+P from xterm");
          terminal.remove();
          const wheel = () => new WheelEvent("wheel", { ctrlKey: true, deltaY: -70, bubbles: true, cancelable: true });
          const before = window.smokeZoomCalls.length;
          if (document.body.dispatchEvent(wheel()) ||
              !window.smokeZoomCalls.slice(before).some(call => call.cmd === "step_ui_zoom" && call.args.delta === 1)) {
            throw new Error("Ctrl+wheel did not step native zoom");
          }
          document.body.dispatchEvent(new KeyboardEvent("keydown", {
            key: "p", ctrlKey: true, bubbles: true, cancelable: true,
          }));
          await new Promise(resolve => setTimeout(resolve, 350));
          if (!quickOpen()) throw new Error("Native print guard blocked Quick Open");
        }),
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-active-session",
        initScript: MOCK_TAURI_INIT_SCRIPT,
        colorScheme: "light",
        exercise: exerciseWorkspaceArchiveDialog,
        assertHealth: (health) => {
          const errs = [];
          if (!health.hasMain || !health.hasTextarea) {
            errs.push(
              `Expected active conversation landmarks missing (hasMain=${health.hasMain}, hasTextarea=${health.hasTextarea}).`,
            );
          }
          return errs;
        },
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-paginated-large-session",
        initScript: paginatedSessionScript(),
        assertHealth: (health) => {
          const errs = [];
          if (!health.hasMain || !health.hasTextarea) {
            errs.push(
              `Expected paginated conversation landmarks missing (hasMain=${health.hasMain}, hasTextarea=${health.hasTextarea}).`,
            );
          }
          if (!health.bodyText.includes("Paginated response 119")) {
            errs.push(
              `Expected tail paginated assistant response to render in DOM, got: ${JSON.stringify(health.bodyText)}`,
            );
          }
          return errs;
        },
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-history-scroll",
        initScript: paginatedSessionScript({ history: true }),
        colorScheme: "light",
        exercise: exerciseStageHistory,
        assertHealth: () => [],
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-stage-find-cancellation",
        initScript: paginatedSessionScript({ history: true, delayHistory: true }),
        colorScheme: "light",
        exercise: exerciseStageFindCancellation,
        assertHealth: () => [],
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-side-question-history",
        initScript: MOCK_SIDE_QUESTION_SCRIPT,
        colorScheme: "dark",
        exercise: cdp => runStageExercise(cdp, async function () {
          const rows = [...document.querySelectorAll("[data-side-question-id]")];
          if (rows.length !== 4) throw new Error("Expected four restored side questions");
          for (const row of rows) row.querySelector('[data-slot="trace-collapsible-trigger"]').click();
          await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
          for (const row of rows) {
            const status = row.dataset.sideQuestionId;
            const details = row.querySelector('[data-slot="trace-collapsible-content"]');
            if (!details?.textContent.includes("Open README.md")) throw new Error("Missing step for " + status);
            const running = Boolean(details.querySelector('[data-status="running"]'));
            const spinner = Boolean(details.querySelector(".orbit-spinner-reduced"));
            if (running !== (status === "streaming") || spinner !== running) {
              throw new Error("Unexpected step activity for " + status + " answer");
            }
          }
        }),
        assertHealth: () => [],
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-local-settings",
        initScript: paginatedSessionScript({ longReplies: true }),
        colorScheme: "light",
        exercise: exerciseLocalSettings,
        assertHealth: () => [],
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-hermes-and-updates",
        initScript: MOCK_HERMES_UPDATES,
        colorScheme: "light",
        exercise: exerciseHermesAndUpdates,
        assertHealth: () => [],
      }),
      await runPass({
        port,
        serverUrl,
        name: "mocked-tauri-multi-host-settings",
        initScript: MOCK_TAURI_MULTI_HOST_INIT_SCRIPT,
        colorScheme: "dark",
        exercise: exerciseMultiHostSettings,
        assertHealth: () => [],
      }),
    ];

    let anyFailed = false;
    for (const pass of passes) {
      if (pass.ok) {
        console.log(
          `[smoke-render] PASS (${pass.name}): htmlLen=${pass.health.htmlLen}, hasMain=${pass.health.hasMain}, hasTextarea=${pass.health.hasTextarea}, hasErrorBoundary=${pass.health.hasErrorBoundary}, consoleErrors=${pass.consoleErrorCount}`,
        );
      } else {
        anyFailed = true;
        console.error(`[smoke-render] FAIL (${pass.name}):`);
        for (const f of pass.failures) {
          console.error(`  ${f}`);
        }
      }
    }

    if (anyFailed) {
      process.exitCode = 1;
    }
  });
}

main().catch((err) => {
  console.error("[smoke-render] ERROR:", err);
  process.exit(1);
});
