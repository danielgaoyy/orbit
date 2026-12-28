import { Channel, invoke as tauriInvoke, type InvokeArgs, type InvokeOptions } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { DEFAULT_UI_ZOOM_STATE, isTauriRuntime, normalizeBinaryChunk } from "./helpers.ts";
import type * as T from "./types.ts";

class TauriIpcBackend implements T.OrbitTransportBackend {
  invoke<R>(command: string, args?: InvokeArgs, options?: InvokeOptions): Promise<R> {
    return tauriInvoke<R>(command, args, options);
  }
  async subscribe(handler: (event: T.CoreNotification) => void): Promise<void> {
    const channel = new Channel<T.CoreNotification>();
    channel.onmessage = handler;
    await this.invoke("subscribe_core_events", { onEvent: channel });
  }
}

const nativeBackend = new TauriIpcBackend();
let browserBackend: T.OrbitTransportBackend | undefined;

export function installWebBackend(backend: T.OrbitTransportBackend): void {
  browserBackend = backend;
}

export function isWebRuntime(): boolean {
  return !!browserBackend && !isTauriRuntime();
}

const transport = (): T.OrbitTransportBackend | undefined => (isTauriRuntime() ? nativeBackend : browserBackend);

function invoke<R>(command: string, args?: InvokeArgs, options?: InvokeOptions): Promise<R> {
  const backend = transport();
  return backend ? backend.invoke<R>(command, args, options) : Promise.reject(new Error("Orbit transport unavailable"));
}

const resolveFallback = <R>(fb: R | (() => R)): R => (typeof fb === "function" ? (fb as () => R)() : fb);
const invokeOrFallback = <R, F = R>(cmd: string, fb: F | (() => F), args?: InvokeArgs, opts?: InvokeOptions): Promise<R | F> =>
  transport() ? invoke<R>(cmd, args, opts) : Promise.resolve(resolveFallback(fb));
const invokeArray = <R>(cmd: string, args?: InvokeArgs): Promise<R[]> => invokeOrFallback<R[]>(cmd, () => [], args);
const invokeNullable = <R>(cmd: string, args?: InvokeArgs): Promise<R | null> =>
  transport() ? invoke<R | null>(cmd, args) : Promise.resolve(null);
const invokeVoid = (cmd: string, args?: InvokeArgs): Promise<void> => (transport() ? invoke<void>(cmd, args) : Promise.resolve());
const invokeRequired = <R>(cmd: string, args?: InvokeArgs, msg = "Desktop runtime unavailable"): Promise<R> =>
  transport() ? invoke<R>(cmd, args) : Promise.reject(new Error(msg));
const invokeTauriOrFallback = <R, F = R>(cmd: string, fb: F | (() => F), args?: InvokeArgs): Promise<R | F> =>
  isTauriRuntime() ? invoke<R>(cmd, args) : Promise.resolve(resolveFallback(fb));
const invokeTauriVoid = (cmd: string, args?: InvokeArgs): Promise<void> =>
  isTauriRuntime() ? invoke<void>(cmd, args) : Promise.resolve();
const invokeTry = async <R>(cmd: string, fb: R | (() => R), args?: InvokeArgs): Promise<R> => {
  if (!transport()) return resolveFallback(fb);
  try {
    return await invoke<R>(cmd, args);
  } catch {
    return resolveFallback(fb);
  }
};
const invokeTryVoid = async (cmd: string, args?: InvokeArgs): Promise<void> => {
  if (!transport()) return;
  try {
    await invoke<void>(cmd, args);
  } catch {
    // Best-effort persistence/sync must not interrupt UX.
  }
};
const listenTauri = async <P>(event: string, handler: (payload: P) => void): Promise<() => void> =>
  isTauriRuntime() ? listen<P>(event, (ev) => { if (ev.payload) handler(ev.payload); }) : () => {};

function withDefaults(obj: Record<string, unknown>, defaults: Record<string, unknown>): InvokeArgs {
  const out: Record<string, unknown> = { ...obj };
  for (const [k, v] of Object.entries(defaults)) out[k] = out[k] ?? v;
  return out;
}
const trimOrNull = (s?: string | null): string | null => (s?.trim() ? s.trim() : null);

type HostCwd = { hostId: string; cwd: string };
type GitPathsParams = HostCwd & { paths?: string[]; all?: boolean };
type GitStashRefParams = HostCwd & { stashRef: string; expectedOid?: string | null };
type LspPosParams = HostCwd & { path: string; line: number; col: number; content?: string | null };

const voidCmd = (cmd: string) => (): Promise<void> => invokeVoid(cmd);
const hostVoid = (cmd: string) => (hostId: string): Promise<void> => invokeVoid(cmd, { hostId });
const agentVoid = (cmd: string) => (hostId: string, agentId: string): Promise<void> => invokeVoid(cmd, { hostId, agentId });
const wsVoid = (cmd: string) => (hostId: string, workspaceId: string): Promise<void> => invokeVoid(cmd, { hostId, workspaceId });
const schedVoid = (cmd: string) => (hostId: string, scheduleId: string): Promise<void> => invokeVoid(cmd, { hostId, scheduleId });
const gitStashOp = (cmd: string, msg: string) => (p: GitStashRefParams): Promise<T.GitStashMutationResult> =>
  invokeRequired<T.GitStashMutationResult>(cmd, withDefaults(p, { expectedOid: null }), msg);

const emptyHooksSnapshot = (project_hooks_trusted = false, hooks: T.LifecycleHookRule[] = []): T.LifecycleHooksSnapshotView => ({
  hooks,
  recent_executions: [],
  project_hooks_trusted,
});
const emptyImSnapshot = (): T.ImChannelsSnapshotView => ({ channels: [], bindings: [], base_webhook_url: "http://127.0.0.1:7788" });
const emptyTriggersSnapshot = (): T.EventTriggersSnapshotView => ({ triggers: [], recent_deliveries: [], base_webhook_url: "http://127.0.0.1:6868" });
const emptyLspEdit = (): T.LspWorkspaceEditResult => ({ applied: false, modified_files: [], total_edits: 0 });
const defaultVoiceCapabilities = () => ({
  local_whisper: false,
  local_sense_voice: false,
  local_kokoro: false,
  system_native_tts: false,
  system_client_fallback: true,
});
const normalizeExportOpts = (options?: Partial<T.ExportOptions>) =>
  options
    ? {
        format: options.format ?? "markdown",
        include_thinking: options.include_thinking ?? true,
        include_tool_calls: options.include_tool_calls ?? true,
        include_timestamps: options.include_timestamps ?? true,
      }
    : null;
const openBrowserUrl = async (cmd: string, url: string, args: InvokeArgs): Promise<void> => {
  if (!isTauriRuntime()) {
    if (!/^https?:\/\//i.test(url)) throw new Error("Unsupported browser URL");
    window.open(url, "_blank", "noopener,noreferrer");
    return;
  }
  await invoke<void>(cmd, args);
};
const runIdeMigration = async (
  cmd: string,
  hostId: string,
  source?: T.ExternalIdeSource | string | null,
  cwd?: string | null,
  conflict: T.MigrationConflict = "skip",
): Promise<T.ExternalIdeMigrationItem[]> => {
  if (!transport()) return [];
  const res = await invoke<unknown>(cmd, { hostId, source: source ?? null, cwd: cwd ?? null, conflict });
  return Array.isArray(res) ? (res as T.ExternalIdeMigrationItem[]) : [];
};

export interface InstallCliResult {
  status?: "installed_and_added_to_path" | "already_on_path" | "installed_manual_path_required";
  installed_path: string;
  bin_dir: string;
  already_on_path?: boolean;
  added_to_path?: boolean;
  restart_shell_required?: boolean;
  message?: string;
}

export interface DesktopShellPrefs {
  close_to_tray: boolean;
  launch_at_login: boolean;
  cli_on_path: boolean;
  platform: string;
}

export interface LastUpdateStatus {
  state: string;
  from_version: string;
  target_version: string;
  package_kind: string;
  message?: string | null;
  updated_at_ms: number;
}

const mockShell: DesktopShellPrefs = {
  close_to_tray: false, launch_at_login: false, cli_on_path: false, platform: "",
};
let mockFullscreen = false;

export const orbitIpc = {
  revealMainWindow: (): Promise<void> => invokeTauriOrFallback("reveal_main_window", () => undefined),
  installCliToPath: (): Promise<InstallCliResult | string> => invokeTauriOrFallback<InstallCliResult | string>("install_cli_to_path", () => {
    mockShell.cli_on_path = true;
    return { status: "already_on_path", installed_path: "~/.local/bin/orbit", bin_dir: "~/.local/bin" };
  }),
  getDesktopShellPrefs: (): Promise<DesktopShellPrefs> =>
    invokeTauriOrFallback("get_desktop_shell_prefs", () => ({ ...mockShell })),
  setDesktopShellPrefs: (args: { closeToTray?: boolean; launchAtLogin?: boolean }): Promise<DesktopShellPrefs> =>
    invokeTauriOrFallback("set_desktop_shell_prefs", () => {
      mockShell.close_to_tray = args.closeToTray ?? mockShell.close_to_tray;
      mockShell.launch_at_login = args.launchAtLogin ?? mockShell.launch_at_login;
      return { ...mockShell };
    }, args),
  getLastUpdateStatus: (): Promise<LastUpdateStatus | null> =>
    invokeTauriOrFallback("get_last_update_status", () => null),
  toggleWindowFullscreen: (): Promise<boolean> =>
    invokeTauriOrFallback("toggle_window_fullscreen", () => (mockFullscreen = !mockFullscreen)),
  openSystemMicrophoneSettings: (): Promise<void> =>
    invokeTauriOrFallback("open_system_microphone_settings", () => undefined),
  async subscribe(onNotification: (ev: T.CoreNotification) => void): Promise<void> {
    await transport()?.subscribe(onNotification);
  },

  // Fleet, Stage & Prompt Composition
  getFleetOverview: (): Promise<T.FleetOverviewView> =>
    invokeOrFallback("get_fleet_overview", () => ({ revision: 0, total_pending_approvals: 0, hosts: [], projects: [] })),
  getFleetSidebar: (req: T.FleetSidebarRequest): Promise<T.FleetSidebarView> =>
    invokeOrFallback("get_fleet_sidebar", () => ({ revision: 0, projects: [], launchpad_projects: [], needs_attention: [], pinned_conversations: [] }), { req }),
  getHostDetail: (hostId: string): Promise<T.HostDetailView | null> => invokeOrFallback("get_host_detail", null, { hostId }),
  getAgentStageDelta: (
    hostId: string,
    agentId: string,
    sinceRevision: number,
    sinceAuxRevision?: number | null,
    tailTurnLimit?: number | null,
    tailHint?: { turnKey: string; liveSegmentCount: number; displaySegmentCount?: number | null } | null,
  ): Promise<T.AgentStageDeltaView> =>
    invokeOrFallback(
      "get_agent_stage_delta",
      () => ({
        revision: 0, host_id: hostId, agent: null, replace_from_turn_index: 0, window_start_turn_index: 0,
        changed_turns: [], total_turn_count: 0, pending_permissions: [], pending_questions: [], session_turn_diffs: [],
        insights: { touched_files: [], background_tasks: [], subagents: [], detected_local_urls: [] },
        latest_seq: 0, reset: sinceRevision > 0, aux_revision: 0, aux_unchanged: false,
        has_older_turns: false, has_older_history: false, oldest_loaded_seq: 0,
      }),
      {
        hostId,
        agentId,
        sinceRevision,
        sinceAuxRevision: sinceAuxRevision ?? null,
        tailTurnLimit: tailTurnLimit ?? null,
        knownTailTurnKey: tailHint?.turnKey ?? null,
        knownTailLiveSegmentCount: tailHint?.liveSegmentCount ?? null,
        knownTailDisplaySegmentCount: tailHint?.displaySegmentCount ?? null,
      },
    ),
  getAgentStageTurnsSlice: (hostId: string, agentId: string, startTurnIndex: number, count: number): Promise<T.StageTurnView[]> =>
    invokeArray("get_agent_stage_turns_slice", { hostId, agentId, startTurnIndex, count }),
  getAgentStagePrependDelta: (req: T.AgentStagePrependRequest): Promise<T.AgentStagePrependDeltaView> =>
    invokeOrFallback(
      "get_agent_stage_prepend_delta",
      () => ({
        revision: 0,
        host_id: req.host_id,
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
        aux_revision: 0,
        aux_unchanged: true,
        pending_permissions: [],
        pending_questions: [],
        session_turn_diffs: [],
        insights: { touched_files: [], background_tasks: [], subagents: [], detected_local_urls: [] },
      }),
      { req },
    ),
  loadOlderAgentTimeline: (hostId: string, agentId: string, limitEvents = 300): Promise<boolean> =>
    invokeOrFallback("load_older_agent_timeline", false, { hostId, agentId, limitEvents }),
  getFallbackProviderCatalogs: (): Promise<T.ProviderModelCatalog[]> => invokeArray("get_fallback_provider_catalogs"),
  resolveModelSelection: (req: T.ModelSelectionRequest): Promise<T.ResolvedModelSelectionView | null> =>
    invokeOrFallback("resolve_model_selection", null, { req }),
  getSlashCommands: (platform: T.ClientPlatform = "desktop", query?: string | null): Promise<T.SlashCommandView[]> =>
    invokeArray("get_slash_commands", { platform, query: query ?? null }),
  querySlashCommands: (req: T.CommandCatalogQuery): Promise<T.SlashCommandDescriptorView[]> =>
    invokeArray("query_slash_commands", { req: { platform: "desktop", ...req } }),
  suggestWorkspaceVerifyCommand: (hostId: string, cwd: string): Promise<string | null> =>
    invokeOrFallback("suggest_workspace_verify_command", null, { hostId, cwd }),
  summarizeStageActivityWave: (
    req: T.StageActivityWaveInput,
  ): Promise<T.StageActivityWaveView | null> =>
    invokeOrFallback("summarize_stage_activity_wave", null, { req }),
  disambiguateFilePaths: (paths: string[]): Promise<string[]> =>
    invokeOrFallback("disambiguate_file_paths", paths, { paths }),
  collectOverviewSideQuestionEntries: (
    threads: T.OverviewSideQuestionThreadInput[],
  ): Promise<T.OverviewSideQuestionSummaryView> =>
    invokeOrFallback(
      "collect_overview_side_question_entries",
      { entries: [], any_streaming: false },
      { threads },
    ),
  classifyExternalLink: (rawUrl: string): Promise<T.ExternalLinkClassification> =>
    invokeOrFallback("classify_external_link", "unsupported", { rawUrl }),
  isValidHttpsReferenceUrl: (rawUrl: string): Promise<boolean> =>
    invokeOrFallback("is_valid_https_reference_url", false, { rawUrl }),
  parseOrbitLinkTarget: (rawHref: string): Promise<T.OrbitLinkTargetView | null> =>
    invokeOrFallback("parse_orbit_link_target", null, { rawHref }),
  extractInlineArtifactDirectives: (
    markdown: string,
  ): Promise<T.InlineArtifactDirectiveView[]> =>
    invokeOrFallback("extract_inline_artifact_directives", [], { markdown }),
  resolveComposerPromptDispatch: (
    req: T.ComposerPromptDispatchInput,
  ): Promise<T.ComposerPromptDispatchAction> =>
    invokeOrFallback("resolve_composer_prompt_dispatch", "send_idle", { req }),
  sanitizeComposerDraftUtf8: (
    rawText: string,
    maxBytes?: number | null,
  ): Promise<T.SanitizedComposerDraftView> =>
    invokeOrFallback(
      "sanitize_composer_draft_utf8",
      { text: rawText, original_bytes: rawText.length, sanitized_bytes: rawText.length, truncated: false },
      { rawText, maxBytes: maxBytes ?? null },
    ),
  estimateContextWindowLabel: (
    provider: T.ProviderKind,
    modelId?: string | null,
  ): Promise<string | null> =>
    invokeOrFallback("estimate_context_window_label", null, {
      provider,
      modelId: modelId ?? null,
    }),
  validateGitBranchName: (raw: string): Promise<T.GitBranchValidationView> =>
    invokeOrFallback(
      "validate_git_branch_name",
      () => ({ valid: false, normalized: null, error: "Requires native Orbit runtime" }),
      { raw },
    ),
  parseHunkHeader: (header: string): Promise<T.ParsedHunkHeaderView | null> =>
    invokeOrFallback("parse_hunk_header", null, { header }),
  normalizeAndValidatePatchPath: (filePath: string): Promise<string> =>
    invokeRequired(
      "normalize_and_validate_patch_path",
      { filePath },
      "Patch path validation requires native Orbit runtime",
    ),
  extractFileHunks: (file: T.DiffFileView): Promise<T.IndexedDiffHunkView[]> =>
    invokeOrFallback("extract_file_hunks", [], { file }),
  buildSingleHunkPatch: (filePath: string, hunk: T.DiffHunkInput): Promise<string> =>
    invokeRequired(
      "build_single_hunk_patch",
      { filePath, hunk },
      "Patch builder requires native Orbit runtime",
    ),
  deriveDefaultPrTitle: (
    branch?: string | null,
    lastCommitSummary?: string | null,
  ): Promise<string> =>
    invokeOrFallback("derive_default_pr_title", "", {
      branch: branch ?? null,
      lastCommitSummary: lastCommitSummary ?? null,
    }),
  parseBoardMarkdown: (raw: string): Promise<T.ParsedWorkspaceBoardView> =>
    invokeOrFallback(
      "parse_board_markdown",
      () => ({
        extracted_goal: null,
        sections: [],
        open_task_count: 0,
        done_task_count: 0,
        is_empty_or_boilerplate: true,
      }),
      { raw },
    ),
  validateCronExpr: (expr: string): Promise<T.CronValidationView> =>
    invokeOrFallback(
      "validate_cron_expr",
      () => ({
        valid: false,
        normalized: null,
        kind: null,
        description: null,
        error: "Requires native Orbit runtime",
      }),
      { expr },
    ),
  describeCronExpr: (expr: string): Promise<string | null> =>
    invokeOrFallback("describe_cron_expr", null, { expr }),
  isMathCodeFenceLang: (language: string, rawCode: string): Promise<boolean> =>
    invokeOrFallback("is_math_code_fence_lang", false, { language, rawCode }),
  preprocessMarkdownMath: (markdown: string): Promise<string> =>
    invokeOrFallback("preprocess_markdown_math", markdown, { markdown }),
  renderLatexToMathml: (latex: string, displayBlock: boolean): Promise<string> =>
    invokeOrFallback("render_latex_to_mathml", "", { latex, displayBlock }),
  latexToUnicodeFallback: (tex: string): Promise<T.MathUnicodeFallbackView> =>
    invokeOrFallback(
      "latex_to_unicode_fallback",
      () => ({ text: tex, complex: false }),
      { tex },
    ),
  resolveSlashInput: (req: T.ResolveSlashInputRequest): Promise<T.ResolvedSlashPlanView> =>
    invokeOrFallback<T.ResolvedSlashPlanView>(
      "resolve_slash_input",
      () => ({
        kind: req.raw_text.trim().startsWith("/") && !req.raw_text.trim().slice(1).includes("/") ? "send_prompt" : "not_slash",
        leading_command: null,
        subaction: null,
        wire_prompt: req.raw_text.trim(),
        display_prompt: req.raw_text.trim(),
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
      }),
      { req: { platform: "desktop", is_from_human: true, ...req } },
    ),
  compactAgentContext: (
    hostId: string,
    agentId: string,
    options?: { focus?: string | null; followUpPrompt?: string | null },
  ): Promise<void> =>
    invokeVoid("compact_agent_context", {
      hostId,
      agentId,
      focus: options?.focus ?? null,
      followUpPrompt: options?.followUpPrompt ?? null,
    }),
  async composePrompt(req: T.ComposePromptRequest): Promise<T.ComposedPromptView> {
    if (transport()) return invoke("compose_prompt", { req });
    const text = req.raw_text.trim();
    const parts = text.startsWith("/") && !req.explicit_directive && !req.contexts.length && !req.quotes.length && !req.pastes.length
      ? text.split(/\s+/) : null;
    const arg = parts?.[0]?.toLowerCase() === "/fast" ? (parts.length === 1 ? "" : parts.length === 2 ? parts[1].toLowerCase() : null) : null;
    const fastAction = arg === "" ? "toggle" : arg && ["on", "true", "enable", "1"].includes(arg) ? "enable" : arg && ["off", "false", "disable", "0"].includes(arg) ? "disable" : null;
    const base = {
      badges: [], is_compact: false, is_btw: false, btw_question: null,
      is_fork: false, fork_worktree: false, fork_branch: null, fork_prompt: null,
    };
    return fastAction
      ? { ...base, wire_prompt: "", display_prompt: "", effective_directive: null, fast_mode_action: fastAction, is_empty: false }
      : { ...base, wire_prompt: text, display_prompt: text, effective_directive: req.explicit_directive, fast_mode_action: null, is_empty: text.length === 0 };
  },
  rankMentionCandidates: (req: T.MentionRankRequest): Promise<T.MentionCandidateView[]> => invokeArray("rank_mention_candidates", { req }),
  buildSideQuestionContext: (hostId: string, agentId: string, maxChars = 3000): Promise<string> =>
    invokeOrFallback("build_side_question_context", "", { hostId, agentId, maxChars }),
  renderDiagram: (req: T.RenderDiagramRequest): Promise<T.RenderDiagramView> =>
    invokeOrFallback<T.RenderDiagramView>("render_diagram", () => ({
      kind: req.kind, theme: req.theme, svg: null, width: 0, height: 0,
      error: "Diagram rendering requires desktop native core", diagram_type_label: null,
    }), { req }),

  markAgentSeen: (hostId: string, agentId: string, seq: number): Promise<void> => invokeVoid("mark_agent_seen", { hostId, agentId, seq }),
  markAgentUnread: agentVoid("mark_agent_unread"),
  togglePinAgent: (hostId: string, agentId: string): Promise<boolean> => invokeOrFallback<boolean>("toggle_pin_agent", false, { hostId, agentId }),
  seedThreadPrefs: async (seeds: T.ClientThreadPrefSeed[]): Promise<void> => {
    if (transport() && seeds.length > 0) await invoke<void>("seed_thread_prefs", { seeds });
  },
  onAppForeground: voidCmd("on_app_foreground"),
  onAppBackground: voidCmd("on_app_background"),
  onNetworkChanged: voidCmd("on_network_changed"),
  getAgentTimeline: (hostId: string, agentId: string): Promise<T.AgentTimelineView> =>
    invokeOrFallback("get_agent_timeline", () => ({ revision: 0, host_id: hostId, agent: null, items: [] }), { hostId, agentId }),
  getGitReview: (hostId: string, cwd: string, path: string | null): Promise<T.GitReviewView> =>
    invokeOrFallback("get_git_review", () => ({ revision: 0, host_id: hostId, cwd, status: null, selected_path: path, raw_diff: "", diff_files: [] }), { hostId, cwd, path }),

  // Hosts, Projects & Preferences
  pairHost: (pairingUri: string): Promise<T.HostCardView> => invoke("pair_host", { pairingUri }),
  exportHostPairingUri: (hostId: string): Promise<string> => invoke("export_host_pairing_uri", { hostId }),
  pairSshHost: (sshAlias: string, remotePort?: number | null): Promise<T.HostCardView> =>
    invoke("pair_ssh_host", { sshAlias, remotePort: remotePort ?? null }),
  getLocalMachineInfo: (): Promise<T.LocalMachineInfo | null> => invokeNullable("get_local_machine_info"),
  pairLocalHost: (): Promise<T.HostCardView> => invoke("pair_local_host"),
  retryLocalBootstrap: voidCmd("retry_local_bootstrap"),
  updateHostConfig: (params: {
    hostId: string; customName?: string | null; routeMode?: T.HostRouteMode; sshAlias?: string | null;
    remoteDaemonPort?: number; customDirectEndpoint?: string | null; relayUrl?: string | null; reconnect?: boolean;
  }): Promise<T.HostCardView> => invoke("update_host_config", params),
  upgradeRemoteDaemon: (hostId: string, sshAlias: string, remotePort?: number | null): Promise<string> =>
    invoke("upgrade_remote_daemon", { hostId, sshAlias, remotePort: remotePort ?? null }),
  upsertProject: (params: { projectId?: string | null; hostId: string; name: string; directories: string[] }): Promise<T.ClientProjectView> =>
    invoke("upsert_project", params),
  removeProject: (projectId: string): Promise<void> => invokeVoid("remove_project", { projectId }),
  reorderProjects: (orderedKeys: string[]): Promise<string[]> => invokeOrFallback("reorder_projects", () => orderedKeys, { orderedKeys }),
  getUiPreferences: (): Promise<T.ClientUiPreferencesView | null> => invokeTry("get_ui_preferences", null),
  updateUiPreferences: (patch: T.ClientUiPreferencesPatch): Promise<T.ClientUiPreferencesView | null> => invokeTry("update_ui_preferences", null, { patch }),
  seedUiPreferences: (patch: T.ClientUiPreferencesPatch): Promise<T.ClientUiPreferencesView | null> => invokeTry("seed_ui_preferences", null, { patch }),
  reorderPinnedAgents: (orderedKeys: string[]): Promise<string[]> => invokeTry("reorder_pinned_agents", () => orderedKeys, { orderedKeys }),
  inspectGitRepos: (hostId: string, path: string, extraDirs?: string[]): Promise<T.GitReposInspectionView> =>
    invokeOrFallback("inspect_git_repos", () => ({ path, is_git_repo: false, git_branch: null, nested_git_repos: [] }), { hostId, path, extraDirs: extraDirs ?? [] }),
  resolveHostHomeDir: (hostId: string): Promise<string | null> =>
    invokeNullable<string>("resolve_host_home_dir", { hostId }),
  listDirectory: (hostId: string, path: string | null): Promise<void> => invokeVoid("list_directory", { hostId, path }),
  removeHost: hostVoid("remove_host"),
  updateHostRelay: (hostId: string, relayUrl: string | null): Promise<void> => invokeVoid("update_host_relay", { hostId, relayUrl }),
  applyRelayToAllHosts: (rawRelayUrl: string): Promise<number> => invokeOrFallback("apply_relay_to_all_hosts", 0, { rawRelayUrl }),
  connectHost: hostVoid("connect_host"),
  connectAllHosts: voidCmd("connect_all_hosts"),
  refreshHost: hostVoid("refresh_host"),
  refreshQuotas: hostVoid("refresh_quotas"),
  refreshProviderModels: (hostId: string, forceRefresh = false): Promise<void> => invokeVoid("refresh_provider_models", { hostId, forceRefresh }),
  refreshProviderModelsNow: (hostId: string, forceRefresh = true): Promise<T.ProviderModelCatalog[]> =>
    invokeArray("refresh_provider_models_now", { hostId, forceRefresh }),
  listCliHarnesses: (hostId: string, includeAcp = false): Promise<T.CliHarnessStatus[]> =>
    invokeArray("list_cli_harnesses", { hostId, includeAcp }),
  refreshHostCapabilities: (
    hostId: string,
    force = false,
  ): Promise<T.HostCapabilitiesSnapshotView> =>
    invokeOrFallback(
      "refresh_host_capabilities",
      () => ({ available_providers: [], readiness: [] }),
      { hostId, force },
    ),
  installCliHarness: (
    hostId: string,
    harnessId: string,
    exposeInLocalBin = true,
  ): Promise<T.CliHarnessInstallStartedView> =>
    invoke("install_cli_harness", { hostId, harnessId, exposeInLocalBin }),
  cancelCliHarnessInstall: (hostId: string, jobId: string): Promise<void> =>
    invokeVoid("cancel_cli_harness_install", { hostId, jobId }),
  uninstallCliHarness: (hostId: string, harnessId: string): Promise<boolean> =>
    invokeOrFallback("uninstall_cli_harness", false, { hostId, harnessId }),
  updateCliHarnesses: (
    hostId: string,
    options?: { harnessIds?: string[]; includeAcp?: boolean; refreshModels?: boolean },
  ): Promise<T.CliHarnessUpdateReport> =>
    invokeOrFallback("update_cli_harnesses", () => ({
      results: [],
      upgraded_count: 0,
      up_to_date_count: 0,
      failed_count: 0,
      skipped_count: 0,
      models_refreshed: false,
    }), {
      hostId,
      harnessIds: options?.harnessIds ?? [],
      includeAcp: options?.includeAcp ?? false,
      refreshModels: options?.refreshModels ?? true,
    }),

  // Agent Lifecycle & Prompt Queue
  createAgent: (params: {
    hostId: string; cwd: string; extraDirs?: string[]; provider: T.ProviderKind; acpAgentId?: string | null;
    model?: string | null; effort?: T.ReasoningEffort | null; fastMode?: boolean | null; mode: T.SessionMode;
    initialPrompt: string; initialDisplayPrompt?: string | null; initialBadges?: T.PromptBadge[];
    worktreeBranch: string | null; profileId?: string | null; workspaceId?: string | null; handle?: string | null; autoCluster?: boolean | null;
    accountSlotId?: string | null; commandInvocation?: T.SlashCommandInvocation | null;
  }): Promise<string> =>
    invokeOrFallback("create_agent", "", withDefaults(params, {
      acpAgentId: null, model: null, effort: null, fastMode: null, initialDisplayPrompt: null,
      initialBadges: [], profileId: null, workspaceId: null, handle: null, autoCluster: null,
      accountSlotId: null, commandInvocation: null,
    })),
  openAgentTimeline: agentVoid("open_agent_timeline"),
  sendPrompt: (
    hostId: string,
    agentId: string,
    prompt: string,
    meta?: {
      displayPrompt?: string;
      badges?: T.PromptBadge[];
      activeTurnBehavior?: T.ActiveTurnBehavior;
      commandInvocation?: T.SlashCommandInvocation | null;
    },
  ): Promise<void> =>
    invokeVoid("send_prompt", {
      hostId,
      agentId,
      prompt,
      displayPrompt: meta?.displayPrompt ?? null,
      badges: meta?.badges ?? [],
      activeTurnBehavior: meta?.activeTurnBehavior ?? null,
      commandInvocation: meta?.commandInvocation ?? null,
    }),
  enqueuePrompt: (
    hostId: string,
    agentId: string,
    prompt: string,
    meta?: {
      displayPrompt?: string;
      badges?: T.PromptBadge[];
      queueId?: string;
      commandInvocation?: T.SlashCommandInvocation | null;
    },
  ): Promise<string> =>
    invokeOrFallback("enqueue_prompt", () => meta?.queueId ?? `q_${Date.now()}`, {
      hostId,
      agentId,
      prompt,
      displayPrompt: meta?.displayPrompt ?? null,
      badges: meta?.badges ?? [],
      queueId: meta?.queueId ?? null,
      commandInvocation: meta?.commandInvocation ?? null,
    }),
  removeQueuedPrompt: (hostId: string, agentId: string, queueId: string): Promise<void> => invokeVoid("remove_queued_prompt", { hostId, agentId, queueId }),
  flushQueuedPromptNow: (hostId: string, agentId: string, queueId: string): Promise<void> => invokeVoid("flush_queued_prompt_now", { hostId, agentId, queueId }),
  reorderQueuedPrompts: (hostId: string, agentId: string, queueIds: string[]): Promise<void> => invokeVoid("reorder_queued_prompts", { hostId, agentId, queueIds }),
  interruptAgent: agentVoid("interrupt_agent"),
  interruptAgentAndContinue: agentVoid("interrupt_agent_and_continue"),
  setSessionMode: (hostId: string, agentId: string, mode: T.SessionMode): Promise<void> => invokeVoid("set_session_mode", { hostId, agentId, mode }),
  setAgentConfig: (hostId: string, agentId: string, model: string | null, effort: T.ReasoningEffort | null, fastMode?: boolean | null): Promise<void> =>
    invokeVoid("set_agent_config", { hostId, agentId, model, effort, ...(fastMode !== undefined ? { fastMode } : {}) }),
  archiveAgent: agentVoid("archive_agent"),
  unarchiveAgent: agentVoid("unarchive_agent"),
  deleteAgent: agentVoid("delete_agent"),
  detachAgent: agentVoid("detach_agent"),
  markAgentRead: agentVoid("mark_agent_read"),
  updateAgent: (params: {
    hostId: string; agentId: string; title?: string | null; model?: string | null; effort?: T.ReasoningEffort | null;
    fastMode?: boolean | null; mode?: T.SessionMode | null; labels?: Record<string, string> | null; handle?: string | null;
  }): Promise<void> =>
    invokeVoid("update_agent", withDefaults(params, { title: null, model: null, effort: null, fastMode: null, mode: null, labels: null, handle: null })),

  // Workspaces, Collaboration & Drafts
  fetchWorkspaceBoard: wsVoid("fetch_workspace_board"),
  updateWorkspaceBoard: (params: { hostId: string; workspaceId: string; content: string; section?: string | null; updatedBy?: string | null }): Promise<void> =>
    invokeVoid("update_workspace_board", withDefaults(params, { section: null, updatedBy: null })),
  fetchWorkspaceEvents: (hostId: string, workspaceId: string, limit?: number | null): Promise<void> =>
    invokeVoid("fetch_workspace_events", { hostId, workspaceId, limit: limit ?? null }),
  updateWorkspaceGoal: (hostId: string, workspaceId: string, goal: string): Promise<void> =>
    invokeVoid("update_workspace_goal", { hostId, workspaceId, goal }),
  resetWorkspaceBoard: (params: { hostId: string; workspaceId: string; newGoal?: string | null; keepNotes?: string | null }): Promise<void> =>
    invokeVoid("reset_workspace_board", withDefaults(params, { newGoal: null, keepNotes: null })),
  resolveWorkspaceConflict: (params: { hostId: string; workspaceId: string; filePath?: string | null; resolution?: string | null }): Promise<void> =>
    invokeVoid("resolve_workspace_conflict", withDefaults(params, { filePath: null, resolution: null })),
  harvestConversation: (params: { hostId: string; agentId: string; summaryNote?: string | null; appendToWorkspaceBoard?: boolean }): Promise<void> =>
    invokeVoid("harvest_conversation", withDefaults(params, { summaryNote: null, appendToWorkspaceBoard: false })),
  moveAgentToWorkspace: (hostId: string, agentId: string, targetWorkspaceId?: string | null, opts?: { newWorkspaceTitle?: string | null; makeUnclassified?: boolean }): Promise<void> =>
    invokeVoid("move_agent_to_workspace_v2", {
      hostId, agentId, targetWorkspaceId: targetWorkspaceId ?? null,
      newWorkspaceTitle: opts?.newWorkspaceTitle ?? null, makeUnclassified: Boolean(opts?.makeUnclassified),
    }),
  organizeProjectWorkspaces: (hostId: string, projectRoot: string, agentIds: string[] = [], autoApply = true): Promise<void> =>
    invokeVoid("organize_project_workspaces", { hostId, projectRoot, agentIds, autoApply }),
  summarizeAgent: agentVoid("summarize_agent"),
  updateAgentIdentity: (params: {
    hostId: string; agentId: string; handle?: string | null; title?: string | null;
    taskSummary?: string | null; lockHandle?: boolean; lockTitle?: boolean;
  }): Promise<void> =>
    invokeVoid("update_agent_identity", {
      ...withDefaults(params, { handle: null, title: null, taskSummary: null }),
      lockHandle: Boolean(params.lockHandle), lockTitle: Boolean(params.lockTitle),
    }),
  createMissionWorkspace: (params: {
    hostId: string; sourceCwd: string; title: string; missionGoal?: string | null;
    isolation?: T.WorkspaceIsolation; worktreeBranch?: string | null; baseRef?: string | null;
  }): Promise<void> =>
    invokeVoid("create_mission_workspace", withDefaults(params, { missionGoal: null, isolation: "local", worktreeBranch: null, baseRef: null })),
  mergeWorkspaces: (hostId: string, sourceWorkspaceId: string, targetWorkspaceId: string): Promise<void> =>
    invokeVoid("merge_workspaces", { hostId, sourceWorkspaceId, targetWorkspaceId }),
  dismissClusterSuggestion: agentVoid("dismiss_cluster_suggestion"),
  spawnWorkspacePeer: (req: T.SpawnWorkspacePeerRequest): Promise<string> => invokeOrFallback("spawn_workspace_peer", "", { req }),
  renameWorkspace: (hostId: string, workspaceId: string, title: string): Promise<void> => invokeVoid("rename_workspace", { hostId, workspaceId, title }),
  archiveWorkspace: (hostId: string, workspaceId: string, keepAgentsUnclassified = false): Promise<void> =>
    invokeVoid("archive_workspace_v2", { hostId, workspaceId, keepAgentsUnclassified }),
  previewWorktreeHandoff: (req: T.PreviewWorktreeHandoffRequest): Promise<T.WorktreeHandoffPreview> =>
    invokeRequired("preview_worktree_handoff", { req }, "Worktree handoff requires the Orbit desktop runtime"),
  executeWorktreeHandoff: (req: T.ExecuteWorktreeHandoffRequest): Promise<T.WorktreeHandoffOutcome> =>
    invokeRequired("execute_worktree_handoff", { req }, "Worktree handoff requires the Orbit desktop runtime"),
  getComposerDraft: (draftKey: string): Promise<string | null> => invokeTry("get_composer_draft", null, { draftKey }),
  setComposerDraft: (draftKey: string, draftJson: string): Promise<void> => invokeTryVoid("set_composer_draft", { draftKey, draftJson }),
  deleteComposerDraft: (draftKey: string): Promise<void> => invokeTryVoid("delete_composer_draft", { draftKey }),
  syncComposerDraft: (hostId: string, scopeKey: string, text: string, config?: T.ComposerDraftConfig | null, immediate = false): Promise<void> =>
    invokeTryVoid("sync_composer_draft", { hostId, scopeKey, text, config: config ?? null, immediate }),
  getSyncedComposerDraft: (hostId: string, scopeKey: string): Promise<T.ComposerDraftState | null> =>
    invokeTry("get_synced_composer_draft", null, { hostId, scopeKey }),
  listSyncedComposerDrafts: (hostId: string): Promise<T.ComposerDraftState[]> => invokeTry("list_synced_composer_drafts", () => [], { hostId }),
  listWorkspaceScripts: wsVoid("list_workspace_scripts"),
  startWorkspaceScript: (hostId: string, workspaceId: string, scriptName: string): Promise<void> =>
    invokeVoid("start_workspace_script", { hostId, workspaceId, scriptName }),
  stopWorkspaceScript: (hostId: string, workspaceId: string, scriptName: string): Promise<void> =>
    invokeVoid("stop_workspace_script", { hostId, workspaceId, scriptName }),
  upsertProfile: (hostId: string, profile: T.AgentProfile): Promise<void> => invokeVoid("upsert_profile", { hostId, profile }),
  deleteProfile: (hostId: string, profileId: string): Promise<void> => invokeVoid("delete_profile", { hostId, profileId }),

  // Artifacts, ACP & External MCP
  listArtifacts: (hostId: string, workspaceId?: string | null, agentId?: string | null): Promise<T.ArtifactSummary[]> =>
    invokeArray("list_artifacts", { hostId, workspaceId: workspaceId ?? null, agentId: agentId ?? null }),
  getArtifact: (hostId: string, artifactId: string, version?: number | null): Promise<T.ArtifactDetail> =>
    invokeRequired("get_artifact", { hostId, artifactId, version: version ?? null }),
  deleteArtifact: (hostId: string, artifactId: string): Promise<string> => invokeRequired("delete_artifact", { hostId, artifactId }),
  readMcpResource: (hostId: string, artifactId: string, artifactVersion: number | null, uri: string): Promise<T.McpResourceContent> =>
    invokeRequired("read_mcp_resource", { hostId, artifactId, artifactVersion: artifactVersion ?? null, uri }),
  callArtifactMcpTool: (hostId: string, artifactId: string, artifactVersion: number | null, toolName: string, argumentsObj: Record<string, unknown>): Promise<T.McpToolCallOutcome> =>
    invokeRequired("call_artifact_mcp_tool", { hostId, artifactId, artifactVersion: artifactVersion ?? null, toolName, arguments: argumentsObj }),
  refreshAcpAgents: hostVoid("refresh_acp_agents"),
  upsertCustomAcpAgent: (hostId: string, spec: T.AcpAgentSpec): Promise<T.AcpAgentAvailability[]> => invokeArray("upsert_custom_acp_agent", { hostId, spec }),
  deleteCustomAcpAgent: (hostId: string, agentId: string): Promise<T.AcpAgentAvailability[]> => invokeArray("delete_custom_acp_agent", { hostId, agentId }),
  testAcpAgent: (hostId: string, agentId: string, cwd?: string | null): Promise<T.AcpProbeResult> =>
    invokeOrFallback("test_acp_agent", () => ({
      agent_id: agentId, ok: false, capabilities_summary: [], auth_methods: [], latency_ms: 0, error: "Desktop runtime unavailable",
    }), { hostId, agentId, cwd: cwd ?? null }),
  refreshAcpRegistry: (hostId: string, registryUrl?: string | null): Promise<T.AcpRegistryRefreshView> =>
    invokeOrFallback("refresh_acp_registry", () => ({ agents: [], warning: null }), { hostId, registryUrl: registryUrl ?? null }),
  listExternalMcpServers: (hostId: string, cwd?: string | null): Promise<T.ExternalMcpServerRecord[]> =>
    invokeArray("list_external_mcp_servers", { hostId, cwd: cwd ?? null }),
  upsertExternalMcpServer: (request: T.UpsertExternalMcpServerRequest): Promise<T.ExternalMcpServerRecord[]> =>
    invokeRequired("upsert_external_mcp_server", { request }),
  toggleExternalMcpServer: (hostId: string, serverId: string, enabled: boolean, cwd?: string | null): Promise<T.ExternalMcpServerRecord[]> =>
    invokeRequired("toggle_external_mcp_server", { hostId, serverId, enabled, cwd: cwd ?? null }),
  deleteExternalMcpServer: (hostId: string, serverId: string, cwd?: string | null): Promise<T.ExternalMcpServerRecord[]> =>
    invokeRequired("delete_external_mcp_server", { hostId, serverId, cwd: cwd ?? null }),
  probeExternalMcpServer: (hostId: string, serverId: string, cwd?: string | null): Promise<T.McpProbeResult> =>
    invokeOrFallback("probe_external_mcp_server", () => ({
      ok: false, tools: [], latency_ms: 0, error: "Desktop runtime unavailable", probed_at_ms: Date.now(),
    }), { hostId, serverId, cwd: cwd ?? null }),

  // Schedules, Mesh, Orchestration & Managed Skills
  createSchedule: (params: {
    hostId: string; name: string; cronExpr: string; timezone?: string | null;
    prompt: string; target: T.ScheduleTarget; maxRuns?: number | null;
  }): Promise<void> => invokeVoid("create_schedule", withDefaults(params, { timezone: null, maxRuns: null })),
  updateSchedule: (params: {
    hostId: string; scheduleId: string; name?: string | null; cronExpr?: string | null;
    prompt?: string | null; maxRuns?: number | null; archiveOnFinish?: boolean | null;
  }): Promise<void> => invokeVoid("update_schedule", withDefaults(params, { name: null, cronExpr: null, prompt: null, maxRuns: null, archiveOnFinish: null })),
  pauseSchedule: schedVoid("pause_schedule"),
  resumeSchedule: schedVoid("resume_schedule"),
  runScheduleOnce: schedVoid("run_schedule_once"),
  deleteSchedule: schedVoid("delete_schedule"),
  fetchScheduleRuns: (hostId: string, scheduleId: string, limit?: number | null): Promise<void> =>
    invokeVoid("fetch_schedule_runs", { hostId, scheduleId, limit: limit ?? null }),
  getScheduleRuns: (hostId: string, scheduleId: string): Promise<T.ScheduleRunRecord[]> => invokeArray("get_schedule_runs", { hostId, scheduleId }),
  addConnectedHost: (hostId: string, pairingUri: string, label?: string | null): Promise<void> =>
    invokeVoid("add_connected_host", { hostId, label: label ?? null, pairingUri }),
  updateConnectedHost: (hostId: string, registrationId: string, params: { label?: string | null; enabled?: boolean | null }): Promise<void> =>
    invokeVoid("update_connected_host", { hostId, registrationId, label: params.label ?? null, enabled: params.enabled ?? null }),
  removeConnectedHost: (hostId: string, registrationId: string): Promise<void> => invokeVoid("remove_connected_host", { hostId, registrationId }),
  syncFleetConnectedHosts: (targetHostId: string): Promise<number> => invokeOrFallback("sync_fleet_connected_hosts", 0, { targetHostId }),
  setHostMeshParticipate: (hostId: string, participate: boolean): Promise<T.HostCardView | null> =>
    invokeNullable("set_host_mesh_participate", { hostId, participate }),
  updateOrchestrationConfig: (hostId: string, config: T.OrchestrationConfig): Promise<void> => invokeVoid("update_orchestration_config", { hostId, config }),
  setAccountDefaultMode: async (mode: T.SessionMode, updatedAtMs = 0): Promise<void> => {
    if (transport() && mode !== "plan") await invoke<void>("set_account_default_mode", { mode, updatedAtMs }).catch(() => {});
  },
  syncOrchestrationSkills: (hostId: string, skillIds: string[]): Promise<void> => invokeVoid("sync_orchestration_skills", { hostId, skillIds }),
  listManagedSkills: (hostId: string, cwd?: string | null): Promise<T.ManagedSkillRecord[]> => invokeArray("list_managed_skills", { hostId, cwd: cwd ?? null }),
  readManagedSkill: (hostId: string, skillId: string, cwd?: string | null): Promise<T.ManagedSkillContentView> =>
    invokeOrFallback("read_managed_skill", () => ({ skill_id: skillId, content: "", etag: "" }), { hostId, skillId, cwd: cwd ?? null }),
  upsertManagedSkill: (hostId: string, params: {
    scope: T.SkillWriteScope; cwd?: string | null; slug: string; name: string; description: string;
    content: string; enabled: boolean; expectedEtag?: string | null; createOnly?: boolean;
  }): Promise<T.ManagedSkillRecord[]> =>
    invokeArray("upsert_managed_skill", withDefaults({ hostId, ...params }, { cwd: null, expectedEtag: null, createOnly: false })),
  toggleManagedSkill: (hostId: string, skillId: string, enabled: boolean, cwd?: string | null): Promise<T.ManagedSkillRecord[]> =>
    invokeArray("toggle_managed_skill", { hostId, skillId, enabled, cwd: cwd ?? null }),
  deleteManagedSkill: (hostId: string, skillId: string, cwd?: string | null): Promise<T.ManagedSkillRecord[]> =>
    invokeArray("delete_managed_skill", { hostId, skillId, cwd: cwd ?? null }),
  importManagedSkill: (hostId: string, params: {
    scope: T.SkillWriteScope; cwd?: string | null; sourceMarkdownOrPath: string;
    slugOverride?: string | null; expectedEtag?: string | null; createOnly?: boolean;
  }): Promise<T.ManagedSkillRecord[]> =>
    invokeArray("import_managed_skill", withDefaults({ hostId, ...params }, { cwd: null, slugOverride: null, expectedEtag: null, createOnly: false })),

  // Subagents, Permissions, Rewind & Fork
  listProviderSubagents: (hostId: string, parentAgentId: string): Promise<void> => invokeVoid("list_provider_subagents", { hostId, parentAgentId }),
  openProviderSubagentTimeline: (hostId: string, parentAgentId: string, subagentId: string): Promise<void> =>
    invokeVoid("open_provider_subagent_timeline", { hostId, parentAgentId, subagentId }),
  getProviderSubagentTurns: (hostId: string, parentAgentId: string, subagentId: string, fallbackPrompt?: string | null): Promise<T.StageTurnView[]> =>
    invokeArray("get_provider_subagent_turns", { hostId, parentAgentId, subagentId, fallbackPrompt: fallbackPrompt ?? null }),
  refreshPendingPermissions: hostVoid("refresh_pending_permissions"),
  previewRewindAgent: (hostId: string, agentId: string, toSeq: number): Promise<T.RewindPreviewView> =>
    invokeTauriOrFallback("preview_rewind_agent", () => ({
      agent_id: agentId, to_seq: toSeq, checkpoint_kind: "none", files: [], external_conflicts: [],
    }), { hostId, agentId, toSeq }),
  rewindAgent: (hostId: string, agentId: string, toBeforeSeq: number, restoreFiles: boolean, restorePaths?: string[] | null): Promise<T.RewindAgentResultView> =>
    invokeRequired("rewind_agent", { hostId, agentId, toBeforeSeq, restoreFiles, restorePaths: restorePaths ?? null }, "Rewind is unavailable outside the desktop runtime"),
  sendNativeApprovalNotification: (req: T.NativeApprovalNotificationRequest): Promise<T.NativeNotificationDispatchResult> =>
    invokeTauriOrFallback("send_native_approval_notification", () => ({
      delivered: false, interactive: false, actions_mode: "open_to_review_only", backend: "web",
    }), { req }),
  forkAgent: (req: T.ForkAgentRequest): Promise<T.ForkAgentResultView> =>
    invokeRequired("fork_agent", { req }, "Fork is unavailable outside the desktop runtime"),
  resolvePermission: (hostId: string, agentId: string, permissionRequestId: string, decision: string): Promise<void> =>
    invokeVoid("resolve_permission", { hostId, agentId, permissionRequestId, decision }),
  resolvePlanApproval: (hostId: string, agentId: string, permissionRequestId: string, action: T.PlanApprovalAction, options?: {
    editedPlanMarkdown?: string | null; feedback?: string | null; targetMode?: T.SessionMode | null;
  }): Promise<void> =>
    invokeVoid("resolve_plan_approval", {
      hostId, agentId, permissionRequestId, action,
      editedPlanMarkdown: options?.editedPlanMarkdown ?? null, feedback: options?.feedback ?? null, targetMode: options?.targetMode ?? null,
    }),
  answerQuestion: (hostId: string, agentId: string, questionRequestId: string, answers: string[][]): Promise<void> =>
    invokeVoid("answer_question", { hostId, agentId, questionRequestId, answers }),

  // Git Operations
  fetchGitStatus: (hostId: string, cwd: string): Promise<void> => invokeVoid("fetch_git_status", { hostId, cwd }),
  fetchGitDiff: (hostId: string, cwd: string, path: string | null, staged: boolean): Promise<void> => invokeVoid("fetch_git_diff", { hostId, cwd, path, staged }),
  gitStageFiles: (p: GitPathsParams): Promise<T.GitMutationOutcome> =>
    invokeRequired("git_stage_files", withDefaults(p, { paths: [], all: false }), "Desktop runtime required to stage git files."),
  gitUnstageFiles: (p: GitPathsParams): Promise<T.GitMutationOutcome> =>
    invokeRequired("git_unstage_files", withDefaults(p, { paths: [], all: false }), "Desktop runtime required to unstage git files."),
  gitApplyHunk: (p: HostCwd & { patch: string; reverse?: boolean; cached?: boolean }): Promise<T.GitMutationOutcome> =>
    invokeRequired("git_apply_hunk", withDefaults(p, { reverse: false, cached: false }), "Desktop runtime required to apply git hunks."),
  gitDiscardFiles: (p: HostCwd & { paths: string[]; includeUntracked?: boolean }): Promise<T.GitMutationOutcome> =>
    invokeRequired("git_discard_files", withDefaults(p, { includeUntracked: false }), "Desktop runtime required to discard git changes."),
  gitCommit: (p: HostCwd & { message: string; amend?: boolean }): Promise<T.GitCommitResult> =>
    invokeRequired("git_commit", withDefaults(p, { amend: false }), "Desktop runtime required to create git commits."),
  gitPush: (p: HostCwd & { remote?: string | null; branch?: string | null; setUpstream?: boolean }): Promise<T.GitPushResult> =>
    invokeRequired("git_push", withDefaults(p, { remote: null, branch: null, setUpstream: false }), "Desktop runtime required to push git branches."),
  gitCreatePr: (p: HostCwd & { title: string; body?: string; base?: string | null; draft?: boolean }): Promise<T.GitCreatePrResult> =>
    invokeRequired("git_create_pr", withDefaults(p, { body: "", base: null, draft: false }), "Desktop runtime required to create pull requests."),
  gitStashList: (p: HostCwd): Promise<T.GitStashListResult> => invokeOrFallback("git_stash_list", () => ({ entries: [] }), p),
  gitStashPush: (p: HostCwd & { message?: string | null; includeUntracked?: boolean }): Promise<T.GitStashMutationResult> =>
    invokeRequired("git_stash_push", withDefaults(p, { message: null, includeUntracked: false }), "Desktop runtime required to stash changes."),
  gitStashApply: gitStashOp("git_stash_apply", "Desktop runtime required to apply stashes."),
  gitStashPop: gitStashOp("git_stash_pop", "Desktop runtime required to pop stashes."),
  gitStashDrop: gitStashOp("git_stash_drop", "Desktop runtime required to drop stashes."),
  gitRebaseStatus: (p: HostCwd): Promise<T.GitRebaseStatus> =>
    invokeOrFallback("git_rebase_status", () => ({
      in_progress: false, kind: "none", conflicted_files: [], merge_in_progress: false, cherry_pick_in_progress: false,
    }), p),
  gitRebaseStart: (p: HostCwd & { ontoRef: string }): Promise<T.GitRebaseActionResult> =>
    invokeRequired("git_rebase_start", p, "Desktop runtime required to start rebase."),
  gitRebaseContinue: (p: HostCwd): Promise<T.GitRebaseActionResult> =>
    invokeRequired("git_rebase_continue", p, "Desktop runtime required to continue rebase."),
  gitRebaseAbort: (p: HostCwd): Promise<T.GitRebaseActionResult> =>
    invokeRequired("git_rebase_abort", p, "Desktop runtime required to abort rebase."),
  gitRebaseSkip: (p: HostCwd & { expectedStep?: number | null }): Promise<T.GitRebaseActionResult> =>
    invokeRequired("git_rebase_skip", withDefaults(p, { expectedStep: null }), "Desktop runtime required to skip rebase commit."),
  gitListConflicts: (p: HostCwd): Promise<T.GitConflictListResult> => invokeOrFallback("git_list_conflicts", () => ({ files: [] }), p),
  gitResolveConflict: (p: HostCwd & {
    path: string; blockIndex?: number | null; resolution: T.GitConflictResolution; autoStage?: boolean; expectedSha256?: string | null;
  }): Promise<T.GitResolveConflictResult> =>
    invokeRequired("git_resolve_conflict", withDefaults(p, { blockIndex: null, autoStage: true, expectedSha256: null }), "Desktop runtime required to resolve conflicts."),
  gitPrStatus: (p: HostCwd): Promise<T.GitPrStatus> =>
    invokeOrFallback("git_pr_status", () => ({
      availability: "unavailable", is_draft: false, checks: [], passing_checks: 0,
      failing_checks: 0, pending_checks: 0, review_comments: [], unresolved_comment_count: 0,
    }), p),
  gitGenerateCommitMessage: (p: HostCwd): Promise<T.GitGeneratedCommitMessage> =>
    invokeRequired("git_generate_commit_message", p, "Desktop runtime required to generate commit message."),
  gitListBranches: (p: HostCwd): Promise<T.GitBranchListResult> =>
    invokeRequired("git_list_branches", p, "Desktop runtime required to list Git branches."),
  gitCheckoutBranch: (p: HostCwd & { branch: string; create?: boolean; startPoint?: string | null }): Promise<T.GitCheckoutBranchResult> =>
    invokeRequired(
      "git_checkout_branch",
      { hostId: p.hostId, cwd: p.cwd, branch: p.branch, create: p.create, startPoint: p.startPoint ?? null },
      "Desktop runtime required to switch Git branches.",
    ),

  // Terminals & Local Desktop
  startTerminal: (hostId: string, cwd: string, cols: number, rows: number): Promise<void> => invokeVoid("start_terminal", { hostId, cwd, cols, rows }),
  attachTerminal: (hostId: string, terminalId: string, slot: number): Promise<void> => invokeVoid("attach_terminal", { hostId, terminalId, slot }),
  killTerminal: (hostId: string, terminalId: string): Promise<void> => invokeVoid("kill_terminal", { hostId, terminalId }),
  subscribeTerminalBinary: async (hostId: string, terminalId: string, onChunk: (bytes: Uint8Array) => void, slot?: number): Promise<string | null> => {
    if (!isTauriRuntime()) return null;
    const channel = new Channel<ArrayBuffer | Uint8Array | number[]>();
    channel.onmessage = (payload) => { const bytes = normalizeBinaryChunk(payload); if (bytes) onChunk(bytes); };
    return invoke<string>("subscribe_terminal_binary", { hostId, terminalId, slot: slot ?? null, onChunk: channel });
  },
  unsubscribeTerminalBinary: async (subscriptionId: string): Promise<void> => {
    if (transport() && subscriptionId) await invoke<void>("unsubscribe_terminal_binary", { subscriptionId });
  },
  ensureTerminalSlot: (hostId: string, terminalId: string): Promise<number | null> =>
    isTauriRuntime()
      ? invokeRequired<number>("ensure_terminal_slot", { hostId, terminalId })
      : invokeNullable("ensure_terminal_slot", { hostId, terminalId }),
  writeTerminalInput: (hostId: string, terminalId: string, data: string): Promise<void> => invokeRequired<void>("write_terminal_input", { hostId, terminalId, data }),
  sendTerminalInputSlot: (hostId: string, slot: number, data: string): Promise<void> => invokeRequired<void>("send_terminal_input_slot", { hostId, slot, data }),
  resizeTerminal: (hostId: string, cols: number, rows: number, terminalId?: string | null): Promise<void> =>
    invokeVoid("resize_terminal", { hostId, cols, rows, terminalId: terminalId ?? null }),
  resizeTerminalSlot: (hostId: string, slot: number, cols: number, rows: number): Promise<void> =>
    invokeVoid("resize_terminal_slot", { hostId, slot, cols, rows }),
  openDetachedTerminalWindow: (hostId: string, terminalId: string, title: string, cwd?: string): Promise<string | null> =>
    invokeNullable("open_detached_terminal_window", { hostId, terminalId, title, cwd: cwd ?? null }),
  reattachDetachedTerminal: (hostId: string, terminalId: string, title: string, cwd?: string): Promise<void> =>
    invokeVoid("reattach_detached_terminal", { hostId, terminalId, title, cwd: cwd ?? null }),
  ackTerminalReattach: (requestId: string, ok: boolean, error?: string | null): Promise<void> =>
    invokeTauriVoid("ack_terminal_reattach", { requestId, ok, error: error ?? null }),
  onReattachTerminal: (handler: (payload: T.ReattachTerminalEvent) => void): Promise<() => void> => listenTauri("orbit://reattach-terminal", handler),
  listSshHosts: (): Promise<T.SshHostItem[]> => invokeArray("list_ssh_hosts"),
  listExternalEditors: (): Promise<T.ExternalEditorInfo[]> =>
    invokeOrFallback("list_external_editors", () => [
      { kind: "cursor", label: "Cursor", installed: true }, { kind: "zed", label: "Zed", installed: true },
      { kind: "vs_code", label: "VS Code", installed: true }, { kind: "terminal", label: "System Terminal", installed: true },
      { kind: "file_manager", label: "Finder", installed: true },
    ]),
  openInEditor: (editor: T.ExternalEditorKind, cwd: string, sshTarget: string | null): Promise<void> =>
    invokeVoid("open_in_editor", { editor, cwd, sshTarget }),
  pickProjectFolder: (initialDir?: string | null): Promise<string | null> => invokeNullable("pick_project_folder", { initialDir: initialDir ?? null }),

  // Files, Instructions, Path Rules & LSP
  getWorkspaceFiles: (hostId: string, cwd: string, force = false): Promise<string[]> => invokeArray("get_workspace_files", { hostId, cwd, force }),
  readWorkspaceFile: (hostId: string, cwd: string, path: string): Promise<T.WorkspaceFileView> =>
    invokeOrFallback("read_workspace_file", () => ({
      host_id: hostId, cwd, path, resolved_path: path, language: "text", content_kind: "text", mime_type: "text/plain",
      content: "// Desktop runtime required to read host files.", size_bytes: 0, truncated: false,
      etag: null, mtime_unix_ms: null, writable: false, line_ending: "lf",
      highlighted_lines: [{ line_number: 1, tokens: [{ text: "// Desktop runtime required to read host files.", fg_hex: "#94A3B8", light_fg_hex: "#6E7781", bold: false, italic: false }] }],
      markdown_blocks: [],
    }), { hostId, cwd, path }),
  resolveMediaUrl: (hostId: string, cwd: string, path: string): Promise<T.MediaUrlView | null> =>
    invokeOrFallback("resolve_media_url", null, { hostId, cwd, path }),
  saveMediaFile: (params: {
    hostId?: string | null;
    cwd?: string | null;
    path: string;
    suggestedFilename?: string | null;
    initialDir?: string | null;
  }): Promise<string | null> =>
    invokeRequired(
      "save_media_file",
      withDefaults(params, {
        hostId: null,
        cwd: null,
        suggestedFilename: null,
        initialDir: null,
      }),
      "Desktop runtime required to save files directly to disk.",
    ),
  saveLocalFile: (params: {
    suggestedFilename: string;
    content?: string | null;
    contentBase64?: string | null;
    initialDir?: string | null;
    dialogTitle?: string | null;
  }): Promise<string | null> =>
    invokeRequired(
      "save_local_file",
      withDefaults(params, {
        content: null,
        contentBase64: null,
        initialDir: null,
        dialogTitle: null,
      }),
      "Desktop runtime required to save files directly to disk.",
    ),
  searchWorkspaceSymbols: (hostId: string, cwd: string, query: string, limit = 30): Promise<T.WorkspaceSymbolsView> =>
    invokeOrFallback("search_workspace_symbols", () => ({ host_id: hostId, cwd, symbols: [], truncated: false }), { hostId, cwd, query, limit }),
  writeWorkspaceFile: (p: HostCwd & { path: string; content: string; expectedEtag?: string | null; force?: boolean }): Promise<T.WorkspaceFileWriteResult> =>
    invokeRequired("write_workspace_file", withDefaults(p, { expectedEtag: null, force: false }), "Desktop runtime required to save host files."),
  createWorkspaceEntry: (p: HostCwd & { path: string; isDir: boolean; initialContent?: string | null }): Promise<T.WorkspaceEntryMutationResult> =>
    invokeRequired("create_workspace_entry", withDefaults(p, { initialContent: null }), "Desktop runtime required to create workspace entries."),
  renameWorkspaceEntry: (p: HostCwd & { oldPath: string; newPath: string }): Promise<T.WorkspaceEntryMutationResult> =>
    invokeRequired("rename_workspace_entry", p, "Desktop runtime required to rename workspace entries."),
  deleteWorkspaceEntry: (p: HostCwd & { path: string }): Promise<T.WorkspaceEntryMutationResult> =>
    invokeRequired("delete_workspace_entry", p, "Desktop runtime required to delete workspace entries."),
  listInstructionFiles: (hostId: string, cwd: string): Promise<T.InstructionFilesSnapshotView> =>
    invokeOrFallback("list_instruction_files", () => ({ host_id: hostId, cwd, files: [], total_tokens: 0, merged_preview: "" }), { hostId, cwd }),
  readInstructionFile: (hostId: string, cwd: string, path: string): Promise<T.InstructionFileContentView> =>
    invokeOrFallback("read_instruction_file", () => ({ host_id: hostId, cwd, path, content: "", etag: null, exists: false }), { hostId, cwd, path }),
  saveInstructionFile: (p: HostCwd & { path: string; content: string; expectedEtag?: string | null }): Promise<T.InstructionFileSavedView> =>
    invokeRequired("save_instruction_file", withDefaults(p, { expectedEtag: null }), "Desktop runtime required to save instruction files."),
  listPathRules: (hostId: string, cwd: string): Promise<T.PathRulesSnapshotView> =>
    invokeOrFallback("list_path_rules", () => ({ host_id: hostId, cwd, rules: [], total_always_tokens: 0, token_budget_warning: false }), { hostId, cwd }),
  upsertPathRule: (p: T.UpsertPathRuleParams): Promise<T.PathRulesSnapshotView> =>
    invokeRequired("upsert_path_rule", withDefaults(p as unknown as Record<string, unknown>, { expectedEtag: null }), "Desktop runtime required to save path rules."),
  deletePathRule: (p: HostCwd & { path: string }): Promise<T.PathRulesSnapshotView> =>
    invokeRequired("delete_path_rule", p, "Desktop runtime required to delete path rules."),
  matchPathRules: (p: HostCwd & { activePaths: string[]; manualRuleNames: string[] }): Promise<T.MatchedPathRulesView> =>
    invokeOrFallback("match_path_rules", () => ({ host_id: p.hostId, cwd: p.cwd, matched: [], injected_markdown: "", total_tokens: 0 }), p),
  listLspServers: (hostId: string, cwd: string): Promise<T.LspServerStatus[]> => invokeArray("list_lsp_servers", { hostId, cwd }),
  lspGetDiagnostics: (hostId: string, cwd: string, path?: string | null): Promise<T.LspDiagnostic[]> =>
    invokeArray("lsp_get_diagnostics", { hostId, cwd, path: path ?? null }),
  lspGotoDefinition: (p: HostCwd & { path: string; line: number; col: number }): Promise<T.LspLocation[]> => invokeArray("lsp_goto_definition", p),
  lspHover: (p: LspPosParams): Promise<T.LspHoverInfo | null> => invokeNullable("lsp_hover", withDefaults(p, { content: null })),
  lspReferences: (p: LspPosParams & { includeDeclaration?: boolean }): Promise<T.LspReferenceLocation[]> =>
    invokeArray("lsp_references", withDefaults(p, { includeDeclaration: true, content: null })),
  lspCompletion: (p: LspPosParams & { triggerCharacter?: string | null }): Promise<T.LspCompletionItem[]> =>
    invokeArray("lsp_completion", withDefaults(p, { triggerCharacter: null, content: null })),
  lspCodeAction: (p: LspPosParams & { endLine: number; endCol: number; diagnostics?: T.LspDiagnostic[] }): Promise<T.LspCodeAction[]> =>
    invokeArray("lsp_code_action", withDefaults(p, { diagnostics: [], content: null })),
  lspRename: (p: LspPosParams & { newName: string }): Promise<T.LspWorkspaceEditResult> =>
    invokeOrFallback("lsp_rename", emptyLspEdit, withDefaults(p, { content: null })),
  lspApplyWorkspaceEdit: (p: HostCwd & { edit: T.LspWorkspaceEdit }): Promise<T.LspWorkspaceEditResult> =>
    invokeOrFallback("lsp_apply_workspace_edit", emptyLspEdit, p),
  restartLspServer: (hostId: string, cwd: string, serverId: string): Promise<T.LspServerStatus[]> =>
    invokeArray("restart_lsp_server", { hostId, cwd, serverId }),

  // Timers, Guardian, Permissions, IM Channels & Personal Router
  createConditionalTimer: (p: { hostId: string; agentId: string; durationSeconds: number; prompt: string; condition: T.TimerCondition }): Promise<T.ConditionalTimerRecord> =>
    invokeRequired("create_conditional_timer", p, "Tauri runtime unavailable"),
  listConditionalTimers: (hostId: string, agentId?: string | null, includeResolved = true): Promise<T.ConditionalTimerRecord[]> =>
    invokeArray("list_conditional_timers", { hostId, agentId: agentId ?? null, includeResolved }),
  cancelConditionalTimer: (hostId: string, timerId: string): Promise<T.ConditionalTimerRecord> =>
    invokeRequired("cancel_conditional_timer", { hostId, timerId }, "Tauri runtime unavailable"),
  fireConditionalTimerNow: (hostId: string, timerId: string): Promise<T.ConditionalTimerRecord> =>
    invokeRequired("fire_conditional_timer_now", { hostId, timerId }, "Tauri runtime unavailable"),
  getGuardianConfig: (hostId: string): Promise<T.GuardianConfigSnapshotView> =>
    invokeOrFallback("get_guardian_config", () => ({
      config: {
        enabled: true, auto_approve_max_risk: "low", use_ai_classifier_for_medium: true, classifier_timeout_ms: 4000,
        allow_read_only_tools: true, allow_workspace_tests: true, blocked_command_patterns: [], trusted_command_prefixes: [],
      },
      recent_audits: [],
    }), { hostId }),
  updateGuardianConfig: (hostId: string, config: T.GuardianPolicyConfig): Promise<T.GuardianConfigSnapshotView> =>
    invokeOrFallback("update_guardian_config", () => ({ config, recent_audits: [] }), { hostId, config }),
  listPermissionRules: (hostId: string, projectCwd?: string | null): Promise<T.PermissionRuleRecord[]> =>
    invokeArray("list_permission_rules", { hostId, projectCwd: projectCwd ?? null }),
  upsertPermissionRule: (hostId: string, rule: T.UpsertPermissionRuleInput): Promise<T.PermissionRuleRecord> =>
    invokeOrFallback("upsert_permission_rule", () => ({
      id: rule.id ?? `pr_mock_${Date.now()}`, scope_kind: rule.scope_kind,
      project_cwd: rule.scope_kind === "project" ? (rule.project_cwd ?? null) : null,
      provider: rule.provider ?? null, tool_kind: rule.tool_kind, pattern_kind: rule.pattern_kind,
      pattern: rule.pattern.trim(), decision: rule.decision, source: rule.source ?? "manual",
      note: rule.note ?? null, created_at: new Date().toISOString(), last_matched_at: null, match_count: 0,
    }), { hostId, rule }),
  deletePermissionRule: (hostId: string, ruleId: string): Promise<boolean> => invokeOrFallback("delete_permission_rule", true, { hostId, ruleId }),
  resolvePermissionsBatch: (hostId: string, items: Array<[string, string]>, decision = "allow"): Promise<T.ResolvePermissionsBatchResult> =>
    invokeOrFallback("resolve_permissions_batch", () => ({ resolved_count: 0, skipped_count: items.length, skipped_reasons: [] }), { hostId, items, decision }),
  listImChannels: (hostId: string): Promise<T.ImChannelsSnapshotView> => invokeOrFallback("list_im_channels", emptyImSnapshot, { hostId }),
  upsertImChannel: (hostId: string, request: T.UpsertImChannelRequest): Promise<T.ImChannelsSnapshotView> =>
    invokeOrFallback("upsert_im_channel", emptyImSnapshot, { hostId, request }),
  deleteImChannel: (hostId: string, channelId: string): Promise<T.ImChannelsSnapshotView> =>
    invokeOrFallback("delete_im_channel", emptyImSnapshot, { hostId, channelId }),
  testImChannel: (hostId: string, channelId: string, targetChatId: string, message: string): Promise<T.ImChannelTestResultView> =>
    invokeOrFallback("test_im_channel", () => ({ ok: false, detail: "Not running in Tauri runtime" }), { hostId, channelId, targetChatId, message }),
  getPersonalRouterStatus: (hostId: string): Promise<T.RouterStatusSnapshot> =>
    invokeRequired("get_personal_router_status", { hostId }, "Not running in Tauri runtime"),
  configurePersonalRouter: (hostId: string, config: T.PersonalRouterConfig, activate = true, externalWebhookSecret?: string | null): Promise<T.RouterStatusSnapshot> =>
    invokeRequired("configure_personal_router", { hostId, config, externalWebhookSecret: externalWebhookSecret ?? null, activate }, "Not running in Tauri runtime"),
  discoverFleetRouterHosts: (): Promise<T.RouterHostCapabilities[]> => invokeArray("discover_fleet_router_hosts"),
  exportHermesBridgeConfig: (hostId: string): Promise<T.HermesBridgeBundle> =>
    invokeRequired("export_hermes_bridge_config", { hostId }, "Not running in Tauri runtime"),
  getPrimaryRouterSelection: (): Promise<T.PrimaryRouterSelection | null> => invokeNullable("get_primary_router_selection"),
  setPrimaryRouterSelection: (selection: T.PrimaryRouterSelection | null): Promise<T.PrimaryRouterSelection | null> =>
    invokeOrFallback("set_primary_router_selection", () => selection, { selection }),
  getPersonalAgentBriefing: (primaryHostId?: string | null): Promise<T.PersonalAgentBriefingView> =>
    invokeOrFallback("get_personal_agent_briefing", () => ({
      personal_agent: null, needs_you: [], missions: [], other_active: [], waiting: [], hosts: [],
      counts: { needs_you: 0, running: 0, done_recent: 0, hosts_online: 0, hosts_total: 0 },
      since_last_visit: { completed: 0, auto_handled: 0 },
    }), { primaryRouterHostId: primaryHostId ?? null }),
  listPersonalAgentActivity: (hostId: string, limit = 50, sinceMs?: number | null): Promise<T.PersonalAgentActivityEntry[]> =>
    invokeArray("list_personal_agent_activity", { hostId, limit, sinceMs: sinceMs ?? null }),

  // Highlighting, Side Questions, Browser, Attachments & Relay/Updates
  highlightWorkspaceCode: (language: string, content: string, maxLines = 2500): Promise<T.HighlightedLineView[]> =>
    invokeOrFallback("highlight_workspace_code", () => content.split(/\r?\n/).map((line, i) => ({
      line_number: i + 1,
      tokens: [{ text: line, fg_hex: "#E2E8F0", light_fg_hex: "#24292F", bold: false, italic: false }],
    })), { language, content, maxLines }),
  askSideQuestion: async (params: {
    hostId: string; agentId: string | null; cwd: string; threadKey?: string | null; provider: T.ProviderKind; acpAgentId?: string | null;
    model: string | null; effort?: T.ReasoningEffort | null; fastMode?: boolean | null; question: string;
    contextSummary?: string; attachments?: T.SideQuestionAttachment[]; quotes?: T.SideQuestionQuote[];
    forceFreshFork?: boolean; entryId?: string | null;
  }, onEvent: (ev: T.SideQuestionStreamEvent) => void): Promise<string> => {
    if (!transport()) {
      const id = `mock_${Date.now()}`;
      setTimeout(() => onEvent({ kind: "done", request_id: id, full_text: "Side questions require an active Orbit runtime.", error: null }), 150);
      return id;
    }
    const ch = isTauriRuntime() ? Object.assign(new Channel<T.SideQuestionStreamEvent>(), { onmessage: onEvent }) : { onmessage: onEvent };
    return invoke<string>("ask_side_question", {
      ...withDefaults(params, { threadKey: null, acpAgentId: null, effort: null, fastMode: null, contextSummary: "", attachments: [], quotes: [], entryId: null }),
      forceFreshFork: Boolean(params.forceFreshFork), onEvent: ch,
    });
  },
  warmSideSession: (p: {
    hostId: string; agentId: string | null; cwd: string; threadKey?: string | null; provider: T.ProviderKind; acpAgentId?: string | null;
    model?: string | null; effort?: T.ReasoningEffort | null; fastMode?: boolean | null;
  }): Promise<T.WarmSideSessionResultView> =>
    invokeOrFallback("warm_side_session", () => {
      const base = p.agentId ? `agent:${p.agentId}` : `draft:${p.cwd}`;
      const tk = p.threadKey?.trim();
      return {
        scope_key: tk ? `${base}::${tk}` : base,
        strategy: "context_snapshot",
        synced_parent_seq: 0,
        warm: false,
      };
    }, withDefaults(p, { threadKey: null, acpAgentId: null, model: null, effort: null, fastMode: null })),
  cancelSideQuestion: (hostId: string, requestId: string): Promise<void> => invokeVoid("cancel_side_question", { hostId, requestId }),
  getSideQuestionThread: (hostId: string, agentId: string | null, cwd: string, threadKey?: string | null): Promise<T.SideQuestionThreadView | null> =>
    invokeNullable("get_side_question_thread", { hostId, agentId, cwd, threadKey: threadKey ?? null }),
  resetSideQuestionThread: (hostId: string, agentId: string | null, cwd: string, clearHistory: boolean, threadKey?: string | null): Promise<void> =>
    invokeVoid("reset_side_question_thread", { hostId, agentId, cwd, clearHistory, threadKey: threadKey ?? null }),
  promoteSideQuestionToSession: (p: {
    hostId: string; agentId: string | null; cwd: string; threadKey?: string | null; worktree?: boolean; branch?: string | null;
    baseRef?: string | null; title?: string | null; initialPrompt?: string | null;
  }): Promise<T.ForkAgentResultView> =>
    invokeRequired("promote_side_question_to_session", {
      ...withDefaults(p, { threadKey: null, branch: null, baseRef: null, title: null, initialPrompt: null }),
      worktree: Boolean(p.worktree),
    }, "Promote requires an active Orbit runtime."),
  parseMarkdownPreview: (markdown: string, streaming: boolean): Promise<T.RichBlockView[]> =>
    invokeArray("parse_markdown_preview", { markdown, streaming }),
  openBrowserPopoutWindow: (url: string, title?: string | null): Promise<void> =>
    openBrowserUrl("open_browser_popout_window", url, { url, title: title ?? null }),
  openExternalBrowserUrl: (url: string): Promise<void> => openBrowserUrl("open_external_browser_url", url, { url }),
  openLocalFileExternally: (hostId: string, cwd: string, path: string): Promise<void> =>
    invokeRequired("open_local_file_externally", { hostId, cwd, path }, "Desktop runtime required to open local files externally"),
  stageHostAttachmentBytes: (hostId: string, filename: string, bytes: Uint8Array): Promise<T.StagedAttachmentInfo> =>
    invokeOrFallback("stage_host_attachment_bytes", () => ({ path: `/tmp/${filename}`, filename, size_bytes: bytes.byteLength }), bytes, {
      headers: { "x-orbit-host-id": hostId, "x-orbit-filename": encodeURIComponent(filename) },
    }),
  readClipboardImages: (): Promise<T.ClipboardImagePayload[]> => invokeArray("read_clipboard_images"),
  provisionSshRelay: (params: { targetHostId: string; sshAlias: string; fallbackHostname: string; relayPort: number; applyToAllHosts?: boolean }): Promise<string> =>
    invoke("provision_ssh_relay", params),
  provisionCloudflareTunnelRelay: (params: {
    targetHostId: string; sshAlias: string; relayPort: number; publicHostname?: string | null; tunnelToken?: string | null; applyToAllHosts?: boolean;
  }): Promise<string> => invoke("provision_cloudflare_tunnel_relay", params),
  getAppVersion: (): Promise<string> => invokeOrFallback("get_app_version", "0.17.0"),
  checkAppUpdate: (): Promise<T.ReleaseUpdateInfo> => invoke("check_app_update"),
  performAppSelfUpdate: async (targetTag: string | null | undefined, onProgress: (ev: T.AppUpdateProgress) => void): Promise<void> => {
    if (!isTauriRuntime()) throw new Error("Native updates require Orbit Desktop");
    const ch = Object.assign(new Channel<T.AppUpdateProgress>(), { onmessage: onProgress });
    return invoke<void>("perform_app_self_update", { targetTag: targetTag ?? null, onProgress: ch });
  },
  syncLocalDaemon: (hostId?: string | null, force = false): Promise<T.LocalDaemonSyncResult> =>
    invokeOrFallback("sync_local_daemon", () => ({ status: "skipped_dev", daemon_version: null, source: "dev" }), { hostId: hostId ?? null, force }),
  upgradeHostDaemonOverWire: (hostId: string, targetVersion?: string | null): Promise<string> =>
    invokeOrFallback("upgrade_host_daemon_over_wire", "ok", { hostId, targetVersion: targetVersion ?? null }),

  // Cloud Sync
  getCloudSyncStatus: (): Promise<T.CloudSyncStatusView> =>
    invokeOrFallback("get_cloud_sync_status", () => ({
      state: "signed_out", provider: "orbit_cloud", server_configured: false, server_url_override: null, effective_server_url: null,
      auth_provider: null, account_id: null, account_login: null, account_name: null, account_avatar_url: null,
      remote_vault_exists: false, auto_sync_enabled: true, instant_unlock_enabled: true,
      last_synced_at_ms: null, last_vault_revision: 0, synced_host_count: 0, synced_project_count: 0, last_error: null,
    })),
  cloudSyncGeneratePassphrase: (): Promise<string> => invokeOrFallback("cloud_sync_generate_passphrase", "orbit-DEMO-KEY1-KEY2-KEY3-KEY4"),
  cloudSyncSetServerUrl: (serverUrl: string | null): Promise<T.CloudSyncStatusView> => invoke("cloud_sync_set_server_url", { serverUrl }),
  cloudSyncSetAutoSync: (enabled: boolean): Promise<T.CloudSyncStatusView> => invoke("cloud_sync_set_auto_sync", { enabled }),
  cloudSyncStartAuthFlow: (provider: T.CloudAuthProvider, serverUrlOverride?: string | null): Promise<T.CloudAuthFlowStartView> =>
    invoke("cloud_sync_start_auth_flow", { provider, serverUrlOverride: serverUrlOverride ?? null }),
  cloudSyncPollAuthFlow: (flowId: string, pollSecret: string, serverUrlOverride?: string | null): Promise<T.CloudSyncDevicePollView> =>
    invoke("cloud_sync_poll_auth_flow", { flowId, pollSecret, serverUrlOverride: serverUrlOverride ?? null }),
  cloudSyncUnlockWithPassphrase: (passphrase: string): Promise<T.CloudSyncResultView> => invoke("cloud_sync_unlock_with_passphrase", { passphrase }),
  cloudSyncNow: (): Promise<T.CloudSyncResultView> => invoke("cloud_sync_now"),
  cloudSyncExportDeviceLinkUri: (): Promise<string> => invoke("cloud_sync_export_device_link_uri"),
  cloudSyncImportDeviceLinkUri: (uri: string): Promise<T.CloudSyncResultView> => invoke("cloud_sync_import_device_link_uri", { uri }),
  cloudSyncEnableManualPassphrase: (passphrase: string): Promise<T.CloudSyncStatusView> => invoke("cloud_sync_enable_manual_passphrase", { passphrase }),
  cloudSyncSetManualPassphraseMode: (requireManual: boolean): Promise<T.CloudSyncStatusView> => invoke("cloud_sync_set_manual_passphrase_mode", { requireManual }),
  cloudSyncLogout: (clearLocalHosts = false): Promise<T.CloudSyncStatusView> => invoke("cloud_sync_logout", { clearLocalHosts }),
  cloudSyncGetPreferences: (): Promise<Record<string, unknown>> => invokeOrFallback("cloud_sync_get_preferences", () => ({})),

  // Search, Export, Usage, Routing & Account Slots
  searchMessages: async (query: string, limit = 20): Promise<T.ConversationSearchHit[]> => {
    const trimmed = query.trim();
    return transport() && trimmed ? invoke("search_messages", { query: trimmed, limit }) : [];
  },
  searchMessagesRemote: async (req: T.SearchMessagesRemoteRequest): Promise<T.SearchMessagesRemoteResponse> => {
    const trimmed = req.query.trim();
    return transport() && trimmed
      ? invoke("search_messages_remote", { query: trimmed, hostId: req.hostId ?? null, agentId: req.agentId ?? null, limit: req.limit ?? null })
      : { hits: [], remote_hosts_queried: 0, remote_hosts_failed: 0 };
  },
  exportAgentTranscript: (hostId: string, agentId: string, options?: Partial<T.ExportOptions>): Promise<T.ExportedTranscript> =>
    invokeRequired("export_agent_transcript", { hostId, agentId, options: normalizeExportOpts(options) }, "Transcript export requires the Orbit desktop runtime"),
  saveExportedTranscript: (hostId: string, agentId: string, options?: Partial<T.ExportOptions>, initialDir?: string | null): Promise<string | null> =>
    invokeNullable("save_exported_transcript", { hostId, agentId, options: normalizeExportOpts(options), initialDir: initialDir ?? null }),
  listAgentCodeBlocks: (hostId: string, agentId: string): Promise<T.ExtractedCodeBlock[]> => invokeArray("list_agent_code_blocks", { hostId, agentId }),
  getUsageInsights: (hostId: string, days = 7): Promise<T.UsageInsightsSnapshot> =>
    invokeOrFallback("get_usage_insights", () => ({
      days, total_cost_usd: 0, total_cache_savings_usd: 0, total_input_tokens: 0, total_output_tokens: 0,
      total_cache_read_tokens: 0, total_cache_write_tokens: 0, total_turns: 0, daily: [], by_model: [], by_project: [], forecasts: [],
    }), { hostId, days }),
  getTaskRoutingPolicy: (hostId: string): Promise<T.TaskRoutingPolicySnapshotView> =>
    invokeOrFallback("get_task_routing_policy", () => ({
      policy: {
        version: 2, enabled: true, preset: "auto_zero_config", role_rules: [], project_pins: [],
      },
      effective_routes: [], ready_provider_count: 0, distinct_family_count: 0,
    }), { hostId }),
  updateTaskRoutingPolicy: (hostId: string, policy: T.TaskRoutingPolicy): Promise<T.TaskRoutingPolicySnapshotView> =>
    invokeOrFallback("update_task_routing_policy", () => ({ policy, effective_routes: [], ready_provider_count: 0, distinct_family_count: 0 }), { hostId, policy }),
  refreshRecommendedTaskRouting: (
    hostId: string,
    options?: { sourceUrl?: string | null; resetCustomOverrides?: boolean },
  ): Promise<T.TaskRoutingPolicySnapshotView> =>
    invokeOrFallback("refresh_recommended_task_routing", () => ({
      policy: { version: 2, enabled: true, preset: "auto_zero_config", role_rules: [], project_pins: [] },
      effective_routes: [],
      ready_provider_count: 0,
      distinct_family_count: 0,
      recommended_source: null,
    }), {
      hostId,
      sourceUrl: options?.sourceUrl ?? null,
      resetCustomOverrides: options?.resetCustomOverrides ?? false,
    }),
  listAccountSlots: (hostId: string): Promise<T.AccountSlotsSnapshotView> =>
    invokeOrFallback("list_account_slots", () => ({
      slots: [], capabilities: [],
      policy: {
        mode: "manual",
        opt_in_confirmed: false,
        max_burst_retries: 3,
        spare_probe_interval_secs: 900,
        new_session_strategy: "default_slot",
      },
      active_failovers: [],
    }), { hostId }),
  createAccountSlot: (hostId: string, provider: T.ProviderKind, label: string, isolationKind?: T.AccountIsolationKind | null): Promise<T.AccountSlotCreatedView | null> =>
    invokeNullable("create_account_slot", { hostId, provider, label, isolationKind: isolationKind ?? null }),
  deleteAccountSlot: (hostId: string, provider: T.ProviderKind, slotId: string): Promise<T.AccountSlotsSnapshotView | null> =>
    invokeNullable("delete_account_slot", { hostId, provider, slotId }),
  setDefaultAccountSlot: (
    hostId: string,
    provider: T.ProviderKind,
    slotId: string,
    migrationScope?: T.AccountSwitchMigrationScope | null,
  ): Promise<T.AccountSlotsSnapshotView | null> =>
    invokeNullable("set_default_account_slot", {
      hostId,
      provider,
      slotId,
      ...(migrationScope ? { migrationScope } : {}),
    }),
  renameAccountSlot: (
    hostId: string,
    provider: T.ProviderKind,
    slotId: string,
    label: string,
  ): Promise<T.AccountSlotsSnapshotView | null> =>
    invokeNullable("rename_account_slot", { hostId, provider, slotId, label }),
  setAccountFailoverPolicy: (hostId: string, policy: T.AccountFailoverPolicy): Promise<T.AccountSlotsSnapshotView | null> =>
    invokeNullable("set_account_failover_policy", { hostId, policy }),
  switchConversationAccount: (
    hostId: string,
    agentId: string,
    targetSlotId?: string | null,
    resumePartialTurn = false,
    timing?: T.AccountSwitchTiming,
  ): Promise<T.ConversationAccountSwitchedView | null> =>
    invokeNullable("switch_conversation_account", {
      hostId,
      agentId,
      targetSlotId: targetSlotId ?? null,
      resumePartialTurn,
      ...(timing ? { timing } : {}),
    }),
  reconcileConversationFailover: (hostId: string, agentId: string, action: T.FailoverReconcileAction): Promise<T.ConversationFailoverState | null> =>
    invokeNullable("reconcile_conversation_failover", { hostId, agentId, action }),
  startAccountSlotLogin: (
    hostId: string,
    provider: T.ProviderKind,
    options?: {
      slotId?: string | null;
      label?: string | null;
      isolationKind?: T.AccountIsolationKind | null;
      remoteMode?: boolean;
    },
  ): Promise<T.AccountLoginSession | null> =>
    invokeNullable("start_account_slot_login", {
      hostId,
      provider,
      slotId: options?.slotId ?? null,
      label: options?.label ?? null,
      isolationKind: options?.isolationKind ?? null,
      remoteMode: options?.remoteMode ?? false,
    }),
  submitAccountSlotLoginCode: (hostId: string, sessionId: string, code: string): Promise<T.AccountLoginSession | null> =>
    invokeNullable("submit_account_slot_login_code", { hostId, sessionId, code }),
  cancelAccountSlotLogin: (hostId: string, sessionId: string): Promise<T.AccountLoginSession | null> =>
    invokeNullable("cancel_account_slot_login", { hostId, sessionId }),
  getContextOccupancy: (hostId: string, agentId: string): Promise<T.ContextOccupancyBreakdown> =>
    invokeOrFallback("get_context_occupancy", () => ({
      agent_id: agentId, model: "default", context_window_tokens: 200_000, total_used_tokens: 0, occupancy_percent: 0,
      segments: [{ category: "free", label: "Free", tokens: 200_000, percent: 100 }],
    }), { hostId, agentId }),
  getSessionTelemetry: (hostId: string, agentId: string): Promise<T.SessionTelemetrySnapshot> =>
    invokeOrFallback("get_session_telemetry", () => ({
      agent_id: agentId,
      last_turn: null,
      session_usage: {
        agent_id: agentId,
        turns: 0,
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        estimated_cost_usd: 0,
        cache_savings_usd: 0,
      },
      session_stats: {
        turns: 0,
        steps: 0,
        model_duration_ms: 0,
        tool_duration_ms: 0,
        active_generation_ms: 0,
        ttft_sum_ms: 0,
        ttft_samples: 0,
        output_tps: null,
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        cost_usd: 0,
        cache_savings_usd: 0,
        cost_is_official: false,
      },
    }), { hostId, agentId }),
  getCachedSessionTelemetry: (hostId: string, agentId: string): Promise<T.SessionTelemetrySnapshot | null> =>
    invokeOrFallback<T.SessionTelemetrySnapshot | null>("get_cached_session_telemetry", () => null, { hostId, agentId }),

  // Lifecycle Hooks, Goals, Monitors, Triggers, Browser & Workflows
  listLifecycleHooks: (hostId: string, cwd: string | null): Promise<T.LifecycleHooksSnapshotView> =>
    invokeOrFallback("list_lifecycle_hooks", () => emptyHooksSnapshot(), { hostId, cwd }),
  upsertLifecycleHook: (hostId: string, cwd: string | null, hook: T.LifecycleHookRule): Promise<T.LifecycleHooksSnapshotView> =>
    invokeOrFallback("upsert_lifecycle_hook", () => emptyHooksSnapshot(false, [hook]), { hostId, cwd, hook }),
  deleteLifecycleHook: (hostId: string, cwd: string | null, hookId: string, scope: T.HookScope): Promise<T.LifecycleHooksSnapshotView> =>
    invokeOrFallback("delete_lifecycle_hook", () => emptyHooksSnapshot(), { hostId, cwd, hookId, scope }),
  setProjectHooksTrust: (hostId: string, cwd: string, trusted: boolean): Promise<T.LifecycleHooksSnapshotView> =>
    invokeOrFallback("set_project_hooks_trust", () => emptyHooksSnapshot(trusted), { hostId, cwd, trusted }),
  testLifecycleHook: (hostId: string, cwd: string | null, hookId: string, samplePayload: Record<string, unknown>): Promise<T.HookExecutionRecord> =>
    invokeRequired("test_lifecycle_hook", { hostId, cwd, hookId, samplePayload }, "Hook testing requires the Orbit desktop runtime"),
  startGoalRun: (req: {
    hostId: string; agentId: string; objective: string; criteria?: string[]; verifyCommand?: string | null;
    maxIterations?: number | null; maxDurationSecs?: number | null; replaceExisting?: boolean; dispatchInitialPrompt?: boolean | null;
  }): Promise<T.GoalRunRecord> =>
    invoke("start_goal_run", {
      ...withDefaults(req, { criteria: null, maxIterations: null, maxDurationSecs: null, replaceExisting: false, dispatchInitialPrompt: null }),
      verifyCommand: trimOrNull(req.verifyCommand),
    }),
  updateGoalRun: (req: {
    hostId: string; goalId: string; objective?: string | null; criteria?: string[] | null;
    verifyCommand?: string | null; maxIterations?: number | null; maxDurationSecs?: number | null;
  }): Promise<T.GoalRunRecord> =>
    invoke("update_goal_run", withDefaults(req, { objective: null, criteria: null, verifyCommand: null, maxIterations: null, maxDurationSecs: null })),
  listGoalRuns: (hostId: string, agentId?: string | null): Promise<T.GoalRunRecord[]> => invokeArray("list_goal_runs", { hostId, agentId: agentId ?? null }),
  controlGoalRun: (hostId: string, goalId: string, action: T.GoalControlAction): Promise<T.GoalRunRecord> =>
    invoke("control_goal_run", { hostId, goalId, action }),
  startMonitorWatch: (req: { hostId: string; agentId: string; name: string; kind: T.MonitorKind; expiresInSecs?: number | null }): Promise<T.MonitorWatchRecord> =>
    invoke("start_monitor_watch", withDefaults(req, { expiresInSecs: null })),
  listMonitorWatches: (hostId: string, agentId?: string | null): Promise<T.MonitorWatchRecord[]> =>
    invokeArray("list_monitor_watches", { hostId, agentId: agentId ?? null }),
  stopMonitorWatch: (hostId: string, monitorId: string): Promise<T.MonitorWatchRecord> => invoke("stop_monitor_watch", { hostId, monitorId }),
  listEventTriggers: (hostId: string): Promise<T.EventTriggersSnapshotView> => invokeOrFallback("list_event_triggers", emptyTriggersSnapshot, { hostId }),
  upsertEventTrigger: (req: T.UpsertEventTriggerRequest): Promise<T.EventTriggersSnapshotView> =>
    invokeOrFallback("upsert_event_trigger", emptyTriggersSnapshot, { req }),
  deleteEventTrigger: (hostId: string, triggerId: string): Promise<T.EventTriggersSnapshotView> =>
    invokeOrFallback("delete_event_trigger", emptyTriggersSnapshot, { hostId, triggerId }),
  testEventTrigger: (hostId: string, triggerId: string, sampleEventType: string, samplePayload: Record<string, unknown>): Promise<T.EventTriggerDelivery> =>
    invokeRequired("test_event_trigger", { hostId, triggerId, sampleEventType, samplePayload }, "Trigger testing requires the Orbit desktop runtime"),
  listBrowserSessions: (hostId: string): Promise<T.BrowserSessionsSnapshotView> =>
    invokeOrFallback("list_browser_sessions", () => ({
      host_id: hostId, sessions: [], chrome_binary: null,
      policy: { enabled: true, headless: true, allow_localhost: true, allowed_domains: [], blocked_domains: [], block_password_inputs: true, max_sessions: 4 },
    }), { hostId }),
  createBrowserSession: (req: {
    hostId: string; agentId?: string | null; initialUrl?: string | null; headless?: boolean | null;
    viewportWidth?: number | null; viewportHeight?: number | null; workspaceRoot?: string | null;
  }): Promise<T.BrowserSessionSummary> =>
    invoke("create_browser_session", withDefaults(req, { agentId: null, initialUrl: null, headless: null, viewportWidth: null, viewportHeight: null, workspaceRoot: null })),
  executeBrowserAction: (req: { hostId: string; sessionId: string; action: T.BrowserActionRequest }): Promise<T.BrowserActionResponseView> =>
    invoke("execute_browser_action", req),
  closeBrowserSession: (hostId: string, sessionId: string): Promise<T.BrowserSessionsSnapshotView> =>
    invoke("close_browser_session", { hostId, sessionId }),
  updateBrowserPolicy: (hostId: string, policy: T.BrowserPolicyConfig): Promise<T.BrowserSessionsSnapshotView> =>
    invoke("update_browser_policy", { hostId, policy }),
  openRemotePreviewTunnel: (hostId: string, targetPort: number, proxyHost?: string | null): Promise<T.RemotePreviewTunnelView> =>
    invokeOrFallback("open_remote_preview_tunnel", () => ({
      host_id: hostId, target_port: targetPort, proxy_host: proxyHost ?? null,
      local_port: targetPort, local_url: `http://127.0.0.1:${targetPort}`, is_tunneled: false,
    }), { hostId, targetPort, proxyHost: proxyHost ?? null }),
  closeRemotePreviewTunnel: (hostId: string, targetPort: number, proxyHost?: string | null): Promise<boolean> =>
    invokeOrFallback("close_remote_preview_tunnel", false, { hostId, targetPort, proxyHost: proxyHost ?? null }),
  startBatchFanout: (req: {
    hostId: string; name: string; cwd: string; csvContent: string; promptTemplate: string;
    provider: T.ProviderKind; model?: string | null; mode: T.SessionMode; maxConcurrency?: number | null; isolatedWorktree?: boolean;
  }): Promise<T.WorkflowRunRecord> =>
    invoke("start_batch_fanout", { ...withDefaults(req, { maxConcurrency: null, isolatedWorktree: false }), model: trimOrNull(req.model) }),
  startDagWorkflow: (req: {
    hostId: string; name: string; cwd: string; steps: T.DagStepSpec[];
    defaultProvider: T.ProviderKind; defaultMode: T.SessionMode; maxConcurrency?: number | null;
  }): Promise<T.WorkflowRunRecord> => invoke("start_dag_workflow", withDefaults(req, { maxConcurrency: null })),
  startBestOfN: (req: {
    hostId: string; name: string; cwd: string; prompt: string; candidates: T.BestOfNCandidateSpec[];
    mode: T.SessionMode; verifyCommand?: string | null;
  }): Promise<T.WorkflowRunRecord> => invoke("start_best_of_n", { ...req, verifyCommand: trimOrNull(req.verifyCommand) }),
  listWorkflowRuns: (hostId: string, includeCompleted = true): Promise<T.WorkflowRunRecord[]> => invokeArray("list_workflow_runs", { hostId, includeCompleted }),
  cancelWorkflowRun: (hostId: string, runId: string): Promise<T.WorkflowRunRecord> => invoke("cancel_workflow_run", { hostId, runId }),
  selectBestOfNWinner: (hostId: string, runId: string, winnerStepId: string, applyToWorkspace = true): Promise<T.WorkflowRunRecord> =>
    invoke("select_best_of_n_winner", { hostId, runId, winnerStepId, applyToWorkspace }),

  // Window, Tray, Notifications, Zoom, Push, Security, Memory, Plugins, Voice & FIM
  focusMainWindow: async (): Promise<void> => {
    if (!transport()) { if (typeof window !== "undefined") window.focus(); return; }
    await invoke<void>("focus_main_window");
  },
  updateTrayStatus: (runningCount: number, pendingApprovals: number): Promise<void> =>
    invokeVoid("update_tray_status", { runningCount: Math.max(0, Math.floor(runningCount)), pendingApprovals: Math.max(0, Math.floor(pendingApprovals)) }),
  onTrayNewConversation: async (handler: () => void): Promise<() => void> =>
    isTauriRuntime() ? listen("orbit://tray-new-conversation", () => handler()) : () => {},
  onNativeNotificationOpen: (handler: (payload: T.NativeNotificationOpenPayload) => void): Promise<() => void> =>
    listenTauri("orbit://notification-open", handler),
  onNativeNotificationResolved: (handler: (payload: T.NativeNotificationResolvedPayload) => void): Promise<() => void> =>
    listenTauri("orbit://notification-action-resolved", handler),
  getUiZoom: (): Promise<T.UiZoomState> => invokeTauriOrFallback("get_ui_zoom", () => ({ ...DEFAULT_UI_ZOOM_STATE })),
  setWindowTheme: (theme: "light" | "dark" | null): Promise<void> => invokeTauriVoid("set_window_theme", { theme }),
  stepUiZoom: (delta: -1 | 1, source: "shortcut" | "settings"): Promise<T.UiZoomState> =>
    invokeTauriOrFallback("step_ui_zoom", () => ({ ...DEFAULT_UI_ZOOM_STATE }), { delta, source }),
  setUiZoom: (zoomPercent: number, source: "shortcut" | "settings"): Promise<T.UiZoomState> =>
    invokeTauriOrFallback("set_ui_zoom", () => ({ ...DEFAULT_UI_ZOOM_STATE }), { zoomPercent, source }),
  onUiZoomChanged: (handler: (payload: T.UiZoomChangedPayload) => void): Promise<() => void> => listenTauri("orbit://zoom-changed", handler),
  probeLocalProviderReadiness: (): Promise<T.ProviderReadinessInfo[]> => invokeArray("probe_local_provider_readiness"),
  renderQrSvg: (content: string): Promise<string> => invokeRequired("render_qr_svg", { content }, "QR rendering requires the Orbit Desktop runtime"),
  listPushDevices: (hostId: string): Promise<T.PushDevicesSnapshotView> =>
    invokeOrFallback("list_push_devices", () => ({
      devices: [],
      preferences: {
        enabled: true, notify_permission_required: true, notify_turn_completed: true, notify_agent_error: true,
        notify_goal_finished: true, notify_timer_fired: true, include_message_preview: false,
        quiet_hours_enabled: false, quiet_start_hour: 23, quiet_end_hour: 7, push_gateway_url: null, has_gateway_auth_token: false,
      },
    }), { hostId }),
  unregisterPushDevice: (hostId: string, deviceId: string): Promise<T.PushDevicesSnapshotView> => invoke("unregister_push_device", { hostId, deviceId }),
  updatePushPreferences: (hostId: string, request: T.UpdatePushPreferencesRequest): Promise<T.PushDevicesSnapshotView> =>
    invoke("update_push_preferences", { hostId, request }),
  testPushNotification: (hostId: string, deviceId?: string | null): Promise<T.PushTestResultView> =>
    invoke("test_push_notification", { hostId, deviceId: deviceId ?? null }),
  getSandboxConfig: (hostId: string): Promise<T.SandboxPolicy | null> => invokeNullable("get_sandbox_config", { hostId }),
  updateSandboxConfig: (hostId: string, sandboxPolicy: T.SandboxPolicy | null): Promise<T.SandboxPolicy | null> =>
    invokeOrFallback("update_sandbox_config", () => sandboxPolicy, { hostId, sandboxPolicy }),
  getAuditChainStatus: (hostId: string): Promise<T.AuditChainVerification> =>
    invokeOrFallback("get_audit_chain_status", () => ({ verified_entries: 0, broken_seq: null, signed_checkpoints: 0 }), { hostId }),
  exportAuditChain: (hostId: string, afterSeq = 0): Promise<T.AuditChainExportView> =>
    invokeOrFallback("export_audit_chain", () => ({ jsonl: "", next_after_seq: null }), { hostId, afterSeq }),
  exportDiagnosticBundle: (hostId: string): Promise<Record<string, unknown>> =>
    invokeOrFallback("export_diagnostic_bundle", () => ({}), { hostId }),
  inspectExternalIdeMigration: (hostId: string, source?: T.ExternalIdeSource | string | null, cwd?: string | null, conflict: T.MigrationConflict = "skip") =>
    runIdeMigration("inspect_external_ide_migration", hostId, source, cwd, conflict),
  executeExternalIdeMigration: (hostId: string, source?: T.ExternalIdeSource | string | null, cwd?: string | null, conflict: T.MigrationConflict = "skip") =>
    runIdeMigration("execute_external_ide_migration", hostId, source, cwd, conflict),
  listProjectMemories: (hostId: string, cwd: string, options?: {
    status?: T.MemoryStatus | null; category?: T.MemoryCategory | null; query?: string | null; limit?: number | null;
  }): Promise<T.ProjectMemoryItem[]> =>
    invokeArray("list_project_memories", {
      hostId, cwd, status: options?.status ?? null, category: options?.category ?? null, query: options?.query ?? null, limit: options?.limit ?? null,
    }),
  upsertProjectMemory: (req: T.UpsertProjectMemoryRequest): Promise<T.ProjectMemoryItem> =>
    invokeRequired("upsert_project_memory", {
      req: { ...req, id: req.id ?? null, status: req.status ?? null, file_paths: req.file_paths ?? [], tags: req.tags ?? [] },
    }, "Project memory requires an active Orbit host connection"),
  confirmProjectMemory: (hostId: string, cwd: string, memoryId: string): Promise<T.ProjectMemoryItem> =>
    invokeRequired("confirm_project_memory", { hostId, cwd, memoryId }, "Project memory requires an active Orbit host connection"),
  deleteProjectMemory: (hostId: string, cwd: string, memoryId: string): Promise<boolean> =>
    invokeOrFallback("delete_project_memory", false, { hostId, cwd, memoryId }),
  recallProjectMemory: (hostId: string, cwd: string, query: string, options?: { limit?: number | null; includeUnconfirmed?: boolean | null }): Promise<T.ProjectMemorySearchHit[]> =>
    invokeArray("recall_project_memory", {
      hostId, cwd, query, limit: options?.limit ?? null, includeUnconfirmed: options?.includeUnconfirmed ?? null,
    }),
  listPlugins: (hostId: string): Promise<T.InstalledPluginView[]> => invokeArray("list_plugins", { hostId }),
  installPlugin: (hostId: string, sourcePath: string, enable = false): Promise<T.InstalledPluginView> =>
    invokeRequired("install_plugin", { hostId, sourcePath, enable }, "Plugin installation requires an active Orbit host connection"),
  setPluginEnabled: (hostId: string, pluginId: string, enabled: boolean): Promise<void> => invokeVoid("set_plugin_enabled", { hostId, pluginId, enabled }),
  uninstallPlugin: (hostId: string, pluginId: string): Promise<void> => invokeVoid("uninstall_plugin", { hostId, pluginId }),
  invokePluginOp: (hostId: string, pluginId: string, op: string, argsJson: unknown = {}, cwd?: string | null): Promise<unknown> =>
    invokeNullable("invoke_plugin_op", { hostId, pluginId, op, argsJson, cwd: cwd ?? null }),
  renderPluginUi: (hostId: string, pluginId: string, slot: T.OrbitPluginUiSlot, options?: {
    cwd?: string | null; actionId?: string | null; payload?: unknown;
  }): Promise<T.OrbitPluginUiSpec> =>
    invokeOrFallback("render_plugin_ui", () => ({ root: { type: "badge", text: "Offline", tone: "neutral" } }), {
      hostId, pluginId, slot, cwd: options?.cwd ?? null, actionId: options?.actionId ?? null, payload: options?.payload ?? null,
    }),
  getVoiceConfig: (hostId: string): Promise<T.VoiceConfigState> =>
    invokeOrFallback("get_voice_config", () => ({
      config: {
        enabled: false, stt_backend: "system_client_fallback", tts_backend: "system_native", language: null,
        vad_threshold: 0.012, preroll_ms: 300, silence_hangover_ms: 750, auto_speak_responses: false,
        voice_id: null, openai_endpoint_url: null, openai_api_key_env: null, stt_model_id: "whisper-base-q5", tts_model_id: "kokoro-82m-q8",
      },
      models: [], capabilities: defaultVoiceCapabilities(),
    }), { hostId }),
  updateVoiceConfig: (hostId: string, config: T.VoiceConfig): Promise<T.VoiceConfigState> =>
    invokeOrFallback("update_voice_config", () => ({ config, models: [], capabilities: defaultVoiceCapabilities() }), { hostId, config }),
  transcribeVoiceAudio: (hostId: string, pcm16LeBase64: string, sampleRateHz: number, options?: { language?: string | null; agentId?: string | null }): Promise<T.VoiceTranscriptionResult> =>
    invokeOrFallback("transcribe_voice_audio", () => ({
      text: "", language: options?.language ?? null, duration_ms: 0, backend_used: "system_client_fallback", parsed_intent: null,
    }), { hostId, pcm16LeBase64, sampleRateHz, language: options?.language ?? null, agentId: options?.agentId ?? null }),
  parseVoiceTranscript: (hostId: string, text: string, options?: { language?: string | null; agentId?: string | null }): Promise<T.VoiceTranscriptionResult> =>
    invokeOrFallback("parse_voice_transcript", () => ({
      text, language: options?.language ?? null, duration_ms: 0, backend_used: "system_client_fallback",
      parsed_intent: text.trim() ? { kind: "send_prompt", text: text.trim() } : null,
    }), { hostId, text, language: options?.language ?? null, agentId: options?.agentId ?? null }),
  approveVoicePermission: (hostId: string, agentId: string, permissionRequestId: string, confirmed: boolean): Promise<T.VoiceApprovalSafety> =>
    invokeOrFallback("approve_voice_permission", "requires_visual_confirmation", { hostId, agentId, permissionRequestId, confirmed }),
  synthesizeVoiceSpeech: (hostId: string, text: string, options?: { language?: string | null; voiceId?: string | null }): Promise<T.VoiceSpeechResult> =>
    invokeRequired("synthesize_voice_speech", {
      hostId, text, language: options?.language ?? null, voiceId: options?.voiceId ?? null,
    }, JSON.stringify({ code: "voice_client_tts_required", message: "Use browser speech synthesis" })),
  listSystemAudioInputs: async (): Promise<T.SystemAudioInputDevice[]> => {
    if (!isTauriRuntime()) return [];
    try {
      const res = await invoke<T.SystemAudioInputDevice[]>("list_system_audio_inputs");
      return Array.isArray(res) ? res : [];
    } catch {
      return [];
    }
  },
  getFimConfig: (hostId: string): Promise<T.FimConfig> =>
    invokeOrFallback("get_fim_config", () => ({
      mode: "off", endpoint_url: null, model: null, api_key_env: null, max_tokens: 128, timeout_ms: 1800, allow_fast_cli_fallback: false,
    }), { hostId }),
  updateFimConfig: (hostId: string, config: T.FimConfig): Promise<T.FimConfig> => invokeOrFallback("update_fim_config", () => config, { hostId, config }),
  predictInlineEdit: (hostId: string, input: T.InlineEditInput): Promise<T.InlineEditResult> =>
    invokeOrFallback("predict_inline_edit", () => ({
      request_id: "00000000-0000-0000-0000-000000000000", completion: "", latency_ms: 0, source: "off",
    }), { hostId, input }),
  runPrPatrol: (req: {
    hostId: string; cwd: string; baseRef?: string | null; headRef?: string | null; prNumber?: number | null; postGithubComments?: boolean;
  }): Promise<T.PrPatrolReport> =>
    invokeOrFallback("run_pr_patrol", () => ({
      repo_root: req.cwd, base_ref: req.baseRef ?? "HEAD~1", head_ref: req.headRef ?? "HEAD", pr_number: req.prNumber ?? null,
      files_reviewed: 0, candidates_found: 0, findings: [], dropped_false_positives: 0,
      summary: "Patrol unavailable outside the Orbit runtime.", duration_ms: 0,
    }), { ...withDefaults(req, { baseRef: null, headRef: null, prNumber: null }), postGithubComments: Boolean(req.postGithubComments) }),
};
