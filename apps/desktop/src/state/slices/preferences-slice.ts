import { mergeSyncedDismissedGoalIds } from "@/components/composer/composer-goal-shelf-model";
import { mergeSyncedPaLastVisitMs } from "@/components/personal-agent/personal-agent-briefing-model";
import {
  type ComposerFooterMetricsPref,
  DEFAULT_COMPOSER_FOOTER_METRICS,
  composerFooterMetricsEqual,
  normalizeComposerFooterMetrics,
} from "@/lib/composer-footer-prefs";
import {
  type OrbitLocale,
  resolveLocale,
  setLocale as setI18nLocale,
} from "@/lib/i18n";
import {
  type ClientUiPreferencesPatch,
  type CloudSyncStatusView,
  type ExternalEditorKind,
  type ProviderKind,
  type ReasoningEffort,
  type UiZoomState,
  orbitIpc,
} from "@/lib/orbit-ipc";
import {
  type FontSlot,
  applyTypography,
  applyZoomCssVar,
  normalizeCodeFontSize,
  normalizeConversationFontSize,
  normalizeFontId,
  normalizeZoomPercent,
  resolveTypography,
  sanitizeFontName,
} from "@/lib/typography";
import {
  type ShortcutActionId,
  SHORTCUT_ACTION_MAP,
  isOsReservedChord,
  normalizeChord,
  sanitizeCustomKeybindings,
} from "@/lib/shortcut-registry";
import { waitForNextDevicePoll } from "../cloud-sync-device-poll";
import {
  applyDocumentTheme,
  clampHour,
  formatCloudSyncToast,
  loadPrefs,
  markOnboardingCompleted,
  normalizeStepDisplayPrefs,
  resolveSettingsSectionTarget,
  resolveTheme,
} from "../store-helpers";
import type { OrbitStoreContext } from "../store-runtime";
import type {
  ActiveTurnSendBehavior,
  InstructionsTarget,
  ResolvedTheme,
  SettingsSection,
  SettingsSectionTarget,
  TerminalCursorStyle,
  TerminalThemeMode,
  ThemeMode,
  ToastAction,
} from "../store-types";

export function createPreferencesSlice(ctx: OrbitStoreContext) {
  const {
    getState,
    notifyToast,
    setState,
  } = ctx;

  let cloudDeviceFlowPollToken = 0;
  let cloudDeviceFlowAbort: AbortController | null = null;
  const voiceConfigReqSeqByHost = new Map<string, number>();

  function abortActiveDeviceFlow(): void {
    cloudDeviceFlowPollToken += 1;
    cloudDeviceFlowAbort?.abort();
    cloudDeviceFlowAbort = null;
  }

  async function pushUiPrefPatch(patch: ClientUiPreferencesPatch): Promise<void> {
    await orbitIpc.updateUiPreferences(patch);
  }

  const applyThemeWithUnlockSync = (theme: ThemeMode): ResolvedTheme => {
    const resolved = resolveTheme(theme);
    applyDocumentTheme(resolved, theme, (unlockedResolved) => {
      if (getState().theme === "system" && getState().resolvedTheme !== unlockedResolved) {
        setState((s) => (s.theme === "system" ? { ...s, resolvedTheme: unlockedResolved } : s));
      }
    });
    return resolved;
  };

  const toTrueMap = (keys: readonly string[]): Record<string, boolean> => {
    const out: Record<string, boolean> = {};
    for (const k of keys) out[k] = true;
    return out;
  };

  const isValidLocale = (v: unknown): v is OrbitLocale =>
    v === "en" || v === "zh-CN" || v === "ja";
  const isValidTheme = (v: unknown): v is ThemeMode =>
    v === "light" || v === "dark" || v === "system";
  const isValidDraftMode = (v: unknown): v is "default" | "auto" | "accept_edits" | "full_access" =>
    v === "default" || v === "auto" || v === "accept_edits" || v === "full_access";

  async function refreshCloudAndPrefs(): Promise<void> {
    await ctx.actions.reloadFleetAndHosts();
    await ctx.actions.hydrateSyncedPreferencesFromCore();
  }

  async function runCloudSyncResultOp(
    fn: () => Promise<import("@/lib/orbit-ipc").CloudSyncResultView>,
    opts?: { abortDeviceFlow?: boolean },
  ): Promise<boolean> {
    if (opts?.abortDeviceFlow) abortActiveDeviceFlow();
    setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
    try {
      const result = await fn();
      const status = await orbitIpc.getCloudSyncStatus();
      setState((s) => ({
        ...s,
        cloudSyncBusy: false,
        cloudSyncStatus: status,
        cloudSyncLastResult: result,
        cloudSyncError: null,
        ...(opts?.abortDeviceFlow ? { cloudSyncDeviceFlow: null } : {}),
      }));
      await refreshCloudAndPrefs();
      notifyToast(formatCloudSyncToast(result));
      return true;
    } catch (err) {
      const status = await orbitIpc.getCloudSyncStatus().catch(() => getState().cloudSyncStatus);
      setState((s) => ({
        ...s,
        cloudSyncBusy: false,
        cloudSyncStatus: status,
        cloudSyncError: String(err),
      }));
      return false;
    }
  }

  return {


    /**
     * Re-read persisted appearance & terminal typography preferences from localStorage
     * so secondary floating windows stay live-synced when Settings change in the main window.
     */
    syncAppearanceFromStorage(): void {
      const fresh = loadPrefs();
      const cur = getState();
      const nextLocale = fresh.locale ? resolveLocale(fresh.locale) : cur.locale;
      if (nextLocale !== cur.locale) {
        setI18nLocale(nextLocale);
      }
      const nextTheme: ThemeMode = fresh.theme ?? cur.theme;
      const nextResolved = applyThemeWithUnlockSync(nextTheme);

      const nextConversationFontSize = normalizeConversationFontSize(
        fresh.conversationFontSize ?? cur.conversationFontSize,
      );
      const nextCodeFontSize = normalizeCodeFontSize(fresh.codeFontSize ?? cur.codeFontSize);
      const nextUiFontId = normalizeFontId("ui", fresh.uiFontId ?? cur.uiFontId);
      const nextContentFontId = normalizeFontId("content", fresh.contentFontId ?? cur.contentFontId);
      const nextCodeFontId = normalizeFontId("code", fresh.codeFontId ?? cur.codeFontId);
      const nextUiFontCustom =
        fresh.uiFontCustom !== undefined ? sanitizeFontName(fresh.uiFontCustom) : cur.uiFontCustom;
      const nextContentFontCustom =
        fresh.contentFontCustom !== undefined
          ? sanitizeFontName(fresh.contentFontCustom)
          : cur.contentFontCustom;
      const nextCodeFontCustom =
        fresh.codeFontCustom !== undefined
          ? sanitizeFontName(fresh.codeFontCustom)
          : cur.codeFontCustom;
      const nextFooterMetrics = normalizeComposerFooterMetrics(
        fresh.composerFooterMetrics ?? cur.composerFooterMetrics,
      );

      applyTypography(
        resolveTypography({
          conversationFontSize: nextConversationFontSize,
          codeFontSize: nextCodeFontSize,
          uiFontId: nextUiFontId,
          contentFontId: nextContentFontId,
          codeFontId: nextCodeFontId,
          uiFontCustom: nextUiFontCustom,
          contentFontCustom: nextContentFontCustom,
          codeFontCustom: nextCodeFontCustom,
        }),
      );

      if (
        nextLocale === cur.locale &&
        nextTheme === cur.theme &&
        nextResolved === cur.resolvedTheme &&
        nextConversationFontSize === cur.conversationFontSize &&
        nextCodeFontSize === cur.codeFontSize &&
        nextUiFontId === cur.uiFontId &&
        nextContentFontId === cur.contentFontId &&
        nextCodeFontId === cur.codeFontId &&
        nextUiFontCustom === cur.uiFontCustom &&
        nextContentFontCustom === cur.contentFontCustom &&
        nextCodeFontCustom === cur.codeFontCustom &&
        composerFooterMetricsEqual(nextFooterMetrics, cur.composerFooterMetrics)
      ) {
        return;
      }
      setState((s) => ({
        ...s,
        locale: nextLocale,
        theme: nextTheme,
        resolvedTheme: nextResolved,
        conversationFontSize: nextConversationFontSize,
        codeFontSize: nextCodeFontSize,
        uiFontId: nextUiFontId,
        contentFontId: nextContentFontId,
        codeFontId: nextCodeFontId,
        uiFontCustom: nextUiFontCustom,
        contentFontCustom: nextContentFontCustom,
        codeFontCustom: nextCodeFontCustom,
        composerFooterMetrics: nextFooterMetrics,
      }));
    },


    openSettings(section?: SettingsSectionTarget): void {
      const snap = getState();
      void orbitIpc.listSshHosts().then((sshList) => {
        setState((s) => ({ ...s, sshHosts: sshList }));
      });
      if (snap.externalEditors.length === 0) {
        void orbitIpc
          .listExternalEditors()
          .then((editors) => setState((s) => ({ ...s, externalEditors: editors })))
          .catch(() => {});
      }
      if (snap.cloudSyncStatus === null) {
        void orbitIpc
          .getCloudSyncStatus()
          .then((status) => setState((s) => ({ ...s, cloudSyncStatus: status })))
          .catch(() => {});
      }
      if (snap.appVersion === null) {
        void orbitIpc
          .getAppVersion()
          .then((version) => setState((s) => (s.appVersion === null ? { ...s, appVersion: version } : s)))
          .catch(() => {});
      }
      setState((s) => ({
        ...s,
        activeView: "settings",
        settingsSection: resolveSettingsSectionTarget(s, section),
        commandPaletteOpen: false,
      }));
    },

    async refreshExternalEditors(): Promise<void> {
      const editors = await orbitIpc.listExternalEditors().catch(() => []);
      setState((s) => ({ ...s, externalEditors: editors }));
    },

    async ensureSlashCommandsLoaded(): Promise<void> {
      if (getState().slashCommands.length > 0) return;
      const slashCommands = await orbitIpc.getSlashCommands("desktop").catch(() => []);
      if (slashCommands.length > 0) {
        setState((s) => (s.slashCommands.length > 0 ? s : { ...s, slashCommands }));
      }
    },


    openProjectInstructions(target?: InstructionsTarget | null): void {
      setState((s) => ({
        ...s,
        activeView: "settings",
        settingsSection: "instructions",
        instructionsTarget: target ?? null,
        commandPaletteOpen: false,
        overviewPopoverOpen: false,
      }));
    },


    setInstructionsTarget(target: InstructionsTarget | null): void {
      setState((s) => ({ ...s, instructionsTarget: target }));
    },


    closeSettings(): void {
      setState((s) => ({ ...s, activeView: "workspace", instructionsTarget: null }));
    },


    toggleSettings(section?: SettingsSectionTarget): void {
      const resolved = section ? resolveSettingsSectionTarget(getState(), section) : null;
      if (getState().activeView === "settings" && (!resolved || getState().settingsSection === resolved)) {
        ctx.actions.closeSettings();
      } else {
        ctx.actions.openSettings(section);
      }
    },


    setSettingsSection(section: SettingsSection): void {
      setState((s) => ({ ...s, settingsSection: section }));
    },


    setCommandPaletteOpen(open: boolean): void {
      setState((s) => ({ ...s, commandPaletteOpen: open }));
    },


    openOnboardingGuide(): void {
      setState((s) => ({
        ...s,
        activeView: "workspace",
        commandPaletteOpen: false,
        onboardingOpen: true,
      }));
    },


    closeOnboardingGuide(markCompleted = true): void {
      if (markCompleted) {
        markOnboardingCompleted();
      }
      setState((s) => (s.onboardingOpen ? { ...s, onboardingOpen: false } : s));
    },


    setPairDialogOpen(open: boolean): void {
      if (open) {
        ctx.actions.openSettings("add_host");
      } else {
        setState((s) => ({ ...s, pairDialogOpen: false }));
      }
    },


    async openRelayDialog(): Promise<void> {
      ctx.actions.openSettings("hosts");
    },


    setRelayDialogOpen(open: boolean): void {
      setState((s) => ({ ...s, relayDialogOpen: open }));
    },


    setLocale(locale: OrbitLocale): void {
      const resolved = resolveLocale(locale);
      setI18nLocale(resolved);
      setState((s) => ({ ...s, locale: resolved }), true);
      void pushUiPrefPatch({ locale: resolved });
    },


    setTheme(theme: ThemeMode): void {
      const resolved = applyThemeWithUnlockSync(theme);
      setState((s) => ({ ...s, theme, resolvedTheme: resolved }), true);
      void pushUiPrefPatch({ theme_mode: theme });
    },


    cycleTheme(): void {
      const order: ThemeMode[] = ["system", "light", "dark"];
      const next = order[(order.indexOf(getState().theme) + 1) % order.length];
      ctx.actions.setTheme(next);
    },


    setConversationFontSize(size: number): void {
      const normalized = normalizeConversationFontSize(size);
      const cur = getState();
      if (cur.conversationFontSize === normalized) return;
      applyTypography(resolveTypography({ ...cur, conversationFontSize: normalized }));
      setState((s) => ({ ...s, conversationFontSize: normalized }), true);
    },


    setCodeFontSize(size: number): void {
      const normalized = normalizeCodeFontSize(size);
      const cur = getState();
      if (cur.codeFontSize === normalized) return;
      applyTypography(resolveTypography({ ...cur, codeFontSize: normalized }));
      setState((s) => ({ ...s, codeFontSize: normalized }), true);
    },


    setFontChoice(slot: FontSlot, id: string, custom?: string | null): void {
      const normalizedId = normalizeFontId(slot, id);
      const cur = getState();
      const nextCustom =
        custom !== undefined
          ? sanitizeFontName(custom)
          : slot === "ui"
            ? cur.uiFontCustom
            : slot === "content"
              ? cur.contentFontCustom
              : cur.codeFontCustom;
      const patch =
        slot === "ui"
          ? { uiFontId: normalizedId, uiFontCustom: nextCustom }
          : slot === "content"
            ? { contentFontId: normalizedId, contentFontCustom: nextCustom }
            : { codeFontId: normalizedId, codeFontCustom: nextCustom };
      applyTypography(resolveTypography({ ...cur, ...patch }));
      setState((s) => ({ ...s, ...patch }), true);
    },


    applyUiZoomState(zoom: Pick<UiZoomState, "zoom_percent">): void {
      const normalized = normalizeZoomPercent(zoom.zoom_percent);
      applyZoomCssVar(normalized);
      setState((s) => (s.uiZoomPercent === normalized ? s : { ...s, uiZoomPercent: normalized }));
    },


    setEnterToSend(enabled: boolean): void {
      setState((s) => ({ ...s, enterToSend: enabled }), true);
      void pushUiPrefPatch({ enter_to_send: enabled });
    },


    setActiveTurnSendBehavior(behavior: ActiveTurnSendBehavior): void {
      const normalized: ActiveTurnSendBehavior = behavior === "steer" ? "steer" : "queue";
      setState((s) => ({ ...s, activeTurnSendBehavior: normalized }), true);
      void pushUiPrefPatch({ active_turn_send_behavior: normalized });
    },


    setCustomKeybinding(actionId: ShortcutActionId, chord: string | null): void {
      const def = SHORTCUT_ACTION_MAP[actionId];
      if (!def) return;
      let nextBindings: Record<string, string> = {};
      setState((s) => {
        const next = { ...s.customKeybindings };
        if (!chord) {
          delete next[actionId];
        } else {
          const norm = normalizeChord(chord);
          if (!norm || isOsReservedChord(norm)) return s;
          if (norm === def.defaultChord) {
            delete next[actionId];
          } else {
            next[actionId] = norm;
          }
        }
        nextBindings = next;
        return { ...s, customKeybindings: next };
      }, true);
      void pushUiPrefPatch({ custom_keybindings: nextBindings });
    },


    setCustomKeybindings(next: Record<string, string>): void {
      // Reject the entire swap if either assignment would be discarded.
      if (Object.values(next).some(chord => !normalizeChord(chord) || isOsReservedChord(chord))) return;
      const sanitized = sanitizeCustomKeybindings(next);
      setState((s) => ({ ...s, customKeybindings: sanitized }), true);
      void pushUiPrefPatch({ custom_keybindings: sanitized });
    },


    resetCustomKeybinding(actionId: ShortcutActionId): void {
      let nextBindings: Record<string, string> = {};
      setState((s) => {
        if (!(actionId in s.customKeybindings)) {
          nextBindings = s.customKeybindings;
          return s;
        }
        const next = { ...s.customKeybindings };
        delete next[actionId];
        nextBindings = next;
        return { ...s, customKeybindings: next };
      }, true);
      void pushUiPrefPatch({ custom_keybindings: nextBindings });
    },


    resetAllCustomKeybindings(): void {
      setState((s) => ({ ...s, customKeybindings: {} }), true);
      void pushUiPrefPatch({ custom_keybindings: {} });
    },


    setNotificationPrefs(patch: {
      notifyOnApproval?: boolean;
      notifyOnTurnComplete?: boolean;
      notifyOnAgentError?: boolean;
      notifyOnGoalFinished?: boolean;
      notifySoundEnabled?: boolean;
      notifyQuietHoursEnabled?: boolean;
      notifyQuietStartHour?: number;
      notifyQuietEndHour?: number;
    }): void {
      const startHour =
        patch.notifyQuietStartHour !== undefined ? clampHour(patch.notifyQuietStartHour) : undefined;
      const endHour =
        patch.notifyQuietEndHour !== undefined ? clampHour(patch.notifyQuietEndHour) : undefined;
      setState(
        (s) => ({
          ...s,
          notifyOnApproval: patch.notifyOnApproval ?? s.notifyOnApproval,
          notifyOnTurnComplete: patch.notifyOnTurnComplete ?? s.notifyOnTurnComplete,
          notifyOnAgentError: patch.notifyOnAgentError ?? s.notifyOnAgentError,
          notifyOnGoalFinished: patch.notifyOnGoalFinished ?? s.notifyOnGoalFinished,
          notifySoundEnabled: patch.notifySoundEnabled ?? s.notifySoundEnabled,
          notifyQuietHoursEnabled: patch.notifyQuietHoursEnabled ?? s.notifyQuietHoursEnabled,
          notifyQuietStartHour: startHour ?? s.notifyQuietStartHour,
          notifyQuietEndHour: endHour ?? s.notifyQuietEndHour,
        }),
        true,
      );
      const wire: ClientUiPreferencesPatch = {};
      if (patch.notifyOnApproval !== undefined) wire.notify_on_approval = patch.notifyOnApproval;
      if (patch.notifyOnTurnComplete !== undefined) wire.notify_on_turn_complete = patch.notifyOnTurnComplete;
      if (patch.notifyOnAgentError !== undefined) wire.notify_on_agent_error = patch.notifyOnAgentError;
      if (patch.notifyOnGoalFinished !== undefined) wire.notify_on_goal_finished = patch.notifyOnGoalFinished;
      if (patch.notifySoundEnabled !== undefined) wire.notify_sound_enabled = patch.notifySoundEnabled;
      if (patch.notifyQuietHoursEnabled !== undefined) wire.notify_quiet_hours_enabled = patch.notifyQuietHoursEnabled;
      if (startHour !== undefined) wire.notify_quiet_start_hour = startHour;
      if (endHour !== undefined) wire.notify_quiet_end_hour = endHour;
      void pushUiPrefPatch(wire);
    },


    setStepDisplayMode(mode: "always_collapsed" | "expand_active" | "always_expanded"): void {
      const coalesces = mode !== "always_expanded";
      setState(
        (s) => ({
          ...s,
          stepDisplayMode: mode,
          coalesceExploration: coalesces,
        }),
        true,
      );
      void pushUiPrefPatch({
        step_display_mode: mode,
        coalesce_exploration: coalesces,
      });
    },


    setComposerFooterMetrics(patch: Partial<ComposerFooterMetricsPref>): void {
      setState((s) => {
        const next = normalizeComposerFooterMetrics({
          ...s.composerFooterMetrics,
          ...patch,
        });
        if (composerFooterMetricsEqual(s.composerFooterMetrics, next)) return s;
        return { ...s, composerFooterMetrics: next };
      }, true);
    },


    resetComposerFooterMetrics(): void {
      setState((s) => {
        if (composerFooterMetricsEqual(s.composerFooterMetrics, DEFAULT_COMPOSER_FOOTER_METRICS)) {
          return s;
        }
        return { ...s, composerFooterMetrics: { ...DEFAULT_COMPOSER_FOOTER_METRICS } };
      }, true);
    },

    setWorktreePrefs(patch: {
      worktreeBranchPrefix?: string;
      coalesceExploration?: boolean;
      stepDisplayMode?: "always_collapsed" | "expand_active" | "always_expanded";
    }): void {
      let resolvedMode: "always_collapsed" | "expand_active" | "always_expanded" | undefined =
        patch.stepDisplayMode;
      let resolvedCoalesce: boolean | undefined = patch.coalesceExploration;
      if (resolvedMode !== undefined) {
        resolvedCoalesce = resolvedMode !== "always_expanded";
      } else if (resolvedCoalesce !== undefined) {
        const curMode = getState().stepDisplayMode;
        resolvedMode = !resolvedCoalesce
          ? "always_expanded"
          : curMode === "always_expanded"
            ? "expand_active"
            : curMode;
      }
      setState(
        (s) => ({
          ...s,
          worktreeBranchPrefix: patch.worktreeBranchPrefix ?? s.worktreeBranchPrefix,
          stepDisplayMode: resolvedMode ?? s.stepDisplayMode,
          coalesceExploration: resolvedCoalesce ?? s.coalesceExploration,
        }),
        true,
      );
      void pushUiPrefPatch({
        ...(patch.worktreeBranchPrefix !== undefined
          ? { worktree_branch_prefix: patch.worktreeBranchPrefix }
          : {}),
        ...(resolvedMode !== undefined ? { step_display_mode: resolvedMode } : {}),
        ...(resolvedCoalesce !== undefined ? { coalesce_exploration: resolvedCoalesce } : {}),
      });
    },


    setPreferredEditor(editor: ExternalEditorKind | null): void {
      setState((s) => ({ ...s, preferredEditor: editor }), true);
    },


    setVoiceInputDeviceId(deviceId: string | null): void {
      const normalized =
        typeof deviceId === "string" && deviceId.trim().length > 0 && deviceId !== "default"
          ? deviceId.trim()
          : null;
      setState((s) => ({ ...s, voiceInputDeviceId: normalized }), true);
    },


    setHostVoiceEnabled(hostId: string, enabled: boolean): void {
      if (!hostId) return;
      voiceConfigReqSeqByHost.set(hostId, (voiceConfigReqSeqByHost.get(hostId) ?? 0) + 1);
      const normalized = Boolean(enabled);
      setState((s) => {
        if (s.voiceEnabledByHost[hostId] === normalized) return s;
        return {
          ...s,
          voiceEnabledByHost: {
            ...s.voiceEnabledByHost,
            [hostId]: normalized,
          },
        };
      });
    },


    async refreshHostVoiceEnabled(hostId: string): Promise<boolean | null> {
      if (!hostId) return null;
      const seq = (voiceConfigReqSeqByHost.get(hostId) ?? 0) + 1;
      voiceConfigReqSeqByHost.set(hostId, seq);
      try {
        const next = await orbitIpc.getVoiceConfig(hostId);
        if (voiceConfigReqSeqByHost.get(hostId) !== seq) return null;
        const enabled = Boolean(next.config.enabled);
        setState((s) => {
          if (s.voiceEnabledByHost[hostId] === enabled) return s;
          return {
            ...s,
            voiceEnabledByHost: {
              ...s.voiceEnabledByHost,
              [hostId]: enabled,
            },
          };
        });
        return enabled;
      } catch {
        return null;
      }
    },


    setTerminalPrefs(_patch: {
      fontSize?: number;
      cursorStyle?: TerminalCursorStyle;
      scrollback?: number;
      themeMode?: TerminalThemeMode;
    }): void {
      // Terminal always uses Orbit's curated factory defaults and is not user-configurable.
    },


    showToast(msg: string, action?: ToastAction | null): void {
      notifyToast(msg, null, action ?? null);
    },


    // --- Zero-Server E2EE Cloud Sync Actions ---

    async refreshCloudSyncStatus(): Promise<CloudSyncStatusView | null> {
      try {
        const status = await orbitIpc.getCloudSyncStatus();
        setState((s) => ({ ...s, cloudSyncStatus: status }));
        return status;
      } catch {
        return null;
      }
    },


    async hydrateSyncedPreferencesFromCore(): Promise<void> {
      try {
        const ui = await orbitIpc.getUiPreferences();
        if (ui && ui.updated_at_ms > 0) {
          const nextLocale = isValidLocale(ui.locale) ? ui.locale : null;
          if (nextLocale && nextLocale !== getState().locale) setI18nLocale(nextLocale);
          const nextTheme: ThemeMode = isValidTheme(ui.theme_mode)
            ? ui.theme_mode
            : getState().theme;
          if (nextTheme !== getState().theme) applyThemeWithUnlockSync(nextTheme);

          const prevSnap = getState();
          const nextCollapsedProjects = toTrueMap(ui.collapsed_project_ids);
          const nextCollapsedWorkspaces = toTrueMap(ui.collapsed_workspace_ids);
          const nextHiddenProjects = toTrueMap(ui.hidden_project_keys);
          const nextDraftModels: Partial<Record<ProviderKind, string | null>> = {};
          for (const key of Object.keys(prevSnap.draftModels) as ProviderKind[]) {
            nextDraftModels[key] = null;
          }
          for (const [prov, modelId] of Object.entries(ui.default_model_by_provider)) {
            nextDraftModels[prov as ProviderKind] = modelId;
          }
          const effectiveProvider = (ui.default_provider ?? prevSnap.draftProvider) as ProviderKind;
          const syncedEffort = ui.default_effort_by_provider[effectiveProvider] as
            | ReasoningEffort
            | undefined;
          const syncedFast = ui.default_fast_mode_by_provider[effectiveProvider];

          const prevManualWithoutPinned: Record<string, string[]> = {};
          for (const [scope, ids] of Object.entries(prevSnap.threadManualOrder)) {
            if (scope !== "__pinned__") prevManualWithoutPinned[scope] = ids;
          }
          const sidebarChanged =
            prevSnap.sidebarProjectSort !== ui.sidebar_sort_mode ||
            prevSnap.sidebarThreadFilter !== ui.sidebar_filter_mode ||
            JSON.stringify(prevSnap.collapsedProjectIds) !==
              JSON.stringify(nextCollapsedProjects) ||
            JSON.stringify(prevSnap.collapsedWorkspaceIds) !==
              JSON.stringify(nextCollapsedWorkspaces) ||
            JSON.stringify(prevSnap.hiddenProjectKeys) !== JSON.stringify(nextHiddenProjects) ||
            JSON.stringify(prevManualWithoutPinned) !== JSON.stringify(ui.thread_manual_order);

          setState(
            (s) => ({
              ...s,
              sidebarProjectSort: ui.sidebar_sort_mode,
              sidebarThreadFilter: ui.sidebar_filter_mode,
              collapsedProjectIds: nextCollapsedProjects,
              collapsedWorkspaceIds: nextCollapsedWorkspaces,
              hiddenProjectKeys: nextHiddenProjects,
              threadManualOrder: {
                ...(s.threadManualOrder.__pinned__
                  ? { __pinned__: s.threadManualOrder.__pinned__ }
                  : {}),
                ...ui.thread_manual_order,
              },
              locale: nextLocale ?? s.locale,
              theme: nextTheme,
              resolvedTheme: resolveTheme(nextTheme),
              enterToSend: ui.enter_to_send,
              activeTurnSendBehavior:
                ui.active_turn_send_behavior === "steer" ? "steer" : "queue",
              notifyOnApproval: ui.notify_on_approval,
              notifyOnTurnComplete: ui.notify_on_turn_complete,
              notifyOnAgentError: ui.notify_on_agent_error,
              notifyOnGoalFinished: ui.notify_on_goal_finished,
              notifySoundEnabled: ui.notify_sound_enabled,
              notifyQuietHoursEnabled: ui.notify_quiet_hours_enabled,
              notifyQuietStartHour: ui.notify_quiet_start_hour,
              notifyQuietEndHour: ui.notify_quiet_end_hour,
              ...normalizeStepDisplayPrefs(
                ui.step_display_mode,
                ui.coalesce_exploration,
                "expand_active",
                ui.coalesce_exploration,
              ),
              worktreeBranchPrefix: ui.worktree_branch_prefix,
              draftUseWorktree: ui.default_use_worktree,
              draftMode: isValidDraftMode(ui.default_session_mode)
                ? ui.default_session_mode
                : s.draftMode,
              draftModeUpdatedAtMs:
                typeof ui.updated_at_ms === "number" &&
                Number.isFinite(ui.updated_at_ms) &&
                ui.updated_at_ms > s.draftModeUpdatedAtMs
                  ? Math.trunc(ui.updated_at_ms)
                  : s.draftModeUpdatedAtMs,
              draftProvider: effectiveProvider,
              draftModels: nextDraftModels,
              draftEffort: syncedEffort ?? s.draftEffort,
              draftFastMode: syncedFast ?? s.draftFastMode,
              customKeybindings: sanitizeCustomKeybindings(ui.custom_keybindings),
            }),
            true,
          );
          if (ui.dismissed_goal_ids.length > 0) mergeSyncedDismissedGoalIds(ui.dismissed_goal_ids);
          if (Object.keys(ui.pa_last_visit_ms).length > 0) mergeSyncedPaLastVisitMs(ui.pa_last_visit_ms);
          if (sidebarChanged) ctx.actions.refreshSidebarView();
          return;
        }

        // Legacy fallback ONLY when cloud sync is actively signed in and `get_ui_preferences`
        // returned no core record (avoids eager boot IPC on local-only installs).
        if (ui !== null || !getState().cloudSyncStatus?.account_login) return;
        const prefs = await orbitIpc.cloudSyncGetPreferences();
        if (!prefs || Object.keys(prefs).length === 0) return;
        const nextLocale = isValidLocale(prefs.locale) ? prefs.locale : null;
        if (nextLocale) setI18nLocale(nextLocale);
        const nextTheme = isValidTheme(prefs.theme) ? prefs.theme : null;
        if (nextTheme) applyThemeWithUnlockSync(nextTheme);
        const cloudUpdatedAt =
          typeof prefs.draftModeUpdatedAtMs === "number" &&
          Number.isFinite(prefs.draftModeUpdatedAtMs)
            ? Math.trunc(prefs.draftModeUpdatedAtMs)
            : 0;
        const validCloudDraftMode = isValidDraftMode(prefs.draftMode) ? prefs.draftMode : null;
        const boolOr = (val: unknown, fb: boolean) => (typeof val === "boolean" ? val : fb);
        setState(
          (s) => {
            const acceptCloudMode =
              validCloudDraftMode !== null &&
              (cloudUpdatedAt > 0
                ? cloudUpdatedAt >= s.draftModeUpdatedAtMs
                : s.draftModeUpdatedAtMs === 0);
            return {
              ...s,
              locale: nextLocale ?? s.locale,
              theme: nextTheme ?? s.theme,
              resolvedTheme: nextTheme ? resolveTheme(nextTheme) : s.resolvedTheme,
              enterToSend: boolOr(prefs.enterToSend, s.enterToSend),
              activeTurnSendBehavior:
                prefs.activeTurnSendBehavior === "steer" ||
                prefs.activeTurnSendBehavior === "queue"
                  ? prefs.activeTurnSendBehavior
                  : s.activeTurnSendBehavior,
              notifyOnApproval: boolOr(prefs.notifyOnApproval, s.notifyOnApproval),
              notifyOnTurnComplete: boolOr(prefs.notifyOnTurnComplete, s.notifyOnTurnComplete),
              notifyOnAgentError: boolOr(prefs.notifyOnAgentError, s.notifyOnAgentError),
              notifyOnGoalFinished: boolOr(prefs.notifyOnGoalFinished, s.notifyOnGoalFinished),
              notifySoundEnabled: boolOr(prefs.notifySoundEnabled, s.notifySoundEnabled),
              notifyQuietHoursEnabled: boolOr(
                prefs.notifyQuietHoursEnabled,
                s.notifyQuietHoursEnabled,
              ),
              notifyQuietStartHour:
                typeof prefs.notifyQuietStartHour === "number"
                  ? clampHour(prefs.notifyQuietStartHour)
                  : s.notifyQuietStartHour,
              notifyQuietEndHour:
                typeof prefs.notifyQuietEndHour === "number"
                  ? clampHour(prefs.notifyQuietEndHour)
                  : s.notifyQuietEndHour,
              ...normalizeStepDisplayPrefs(
                prefs.stepDisplayMode,
                prefs.coalesceExploration,
                s.stepDisplayMode,
                s.coalesceExploration,
              ),
              worktreeBranchPrefix:
                typeof prefs.worktreeBranchPrefix === "string"
                  ? prefs.worktreeBranchPrefix
                  : s.worktreeBranchPrefix,
              draftUseWorktree: boolOr(prefs.draftUseWorktree, s.draftUseWorktree),
              draftMode: acceptCloudMode ? validCloudDraftMode : s.draftMode,
              draftModeUpdatedAtMs:
                acceptCloudMode && cloudUpdatedAt > 0 ? cloudUpdatedAt : s.draftModeUpdatedAtMs,
              customKeybindings:
                prefs.customKeybindings && typeof prefs.customKeybindings === "object"
                  ? sanitizeCustomKeybindings(prefs.customKeybindings)
                  : s.customKeybindings,
            };
          },
          true,
        );
        if (validCloudDraftMode !== null) {
          const snap = getState();
          void orbitIpc.setAccountDefaultMode(snap.draftMode, snap.draftModeUpdatedAtMs);
        }
      } catch {
        // Ignore preference hydration errors
      }
    },


    async startGithubCloudLogin(clientIdOverride?: string | null): Promise<void> {
      abortActiveDeviceFlow();
      const pollToken = cloudDeviceFlowPollToken;
      const abortController = new AbortController();
      cloudDeviceFlowAbort = abortController;
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const started = await orbitIpc.cloudSyncStartGithubDeviceFlow(clientIdOverride ?? null);
        if (pollToken !== cloudDeviceFlowPollToken) return;

        // Copy the user_code BEFORE launching the browser while Orbit still holds window focus.
        let clipboardCopied = false;
        try {
          if (typeof navigator !== "undefined" && navigator.clipboard?.writeText) {
            await navigator.clipboard.writeText(started.user_code);
            clipboardCopied = true;
          }
        } catch {
          clipboardCopied = false;
        }
        if (pollToken !== cloudDeviceFlowPollToken) return;

        const startedAtMs = Date.now();
        const expiresAtMs = startedAtMs + Math.max(1, started.expires_in_secs) * 1000;
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncDeviceFlow: {
            ...started,
            startedAtMs,
            expiresAtMs,
            clipboardCopied,
          },
          cloudSyncError: null,
        }));

        // Automatically open GitHub's device verification page — no second click needed.
        void orbitIpc.openExternalBrowserUrl(started.verification_uri).catch(() => undefined);

        // Poll GitHub Device Flow until authorized, cancelled, or expired.
        // Window focus / visibilitychange accelerates wakeups without violating RFC 8628 intervals.
        let intervalMs = Math.max(2000, started.interval_secs * 1000);
        let lastPollAtMs = startedAtMs;
        while (pollToken === cloudDeviceFlowPollToken && Date.now() < expiresAtMs) {
          const wake = await waitForNextDevicePoll({
            minIntervalMs: intervalMs,
            lastPollAtMs,
            deadlineMs: expiresAtMs,
            signal: abortController.signal,
          });
          if (pollToken !== cloudDeviceFlowPollToken || wake === "aborted") return;
          if (wake === "expired") break;
          try {
            const polled = await orbitIpc.cloudSyncPollGithubDeviceFlow(
              started.device_code,
              clientIdOverride ?? null,
            );
            lastPollAtMs = Date.now();
            if (pollToken !== cloudDeviceFlowPollToken) return;
            if (polled.status === "pending") {
              continue;
            }
            if (polled.status === "slow_down") {
              intervalMs = Math.max(intervalMs + 5000, (polled.interval_secs ?? 10) * 1000);
              continue;
            }
            if (polled.status === "authorized") {
              const status = polled.sync_status ?? (await orbitIpc.getCloudSyncStatus());
              setState((s) => ({
                ...s,
                cloudSyncDeviceFlow: null,
                cloudSyncStatus: status,
                cloudSyncError: status.state === "error" ? (status.last_error ?? null) : null,
              }));
              // Bring Orbit Desktop back to the foreground as soon as GitHub approves.
              void orbitIpc.focusMainWindow().catch(() => undefined);
              if (status.state === "ready") {
                await ctx.actions.reloadFleetAndHosts();
                await ctx.actions.hydrateSyncedPreferencesFromCore();
                notifyToast(
                  status.account_login
                    ? `Signed in to GitHub as @${status.account_login}`
                    : "Signed in to GitHub",
                );
              } else if (status.state === "error" && status.last_error) {
                notifyToast(status.last_error);
              } else {
                notifyToast(
                  status.account_login
                    ? `Signed in to GitHub as @${status.account_login}`
                    : "Signed in to GitHub",
                );
              }
              return;
            }
            setState((s) => ({
              ...s,
              cloudSyncDeviceFlow: null,
              cloudSyncError: polled.error ?? "GitHub authorization did not complete.",
            }));
            return;
          } catch (err) {
            if (pollToken !== cloudDeviceFlowPollToken) return;
            setState((s) => ({
              ...s,
              cloudSyncDeviceFlow: null,
              cloudSyncError: String(err),
            }));
            return;
          }
        }
        if (pollToken === cloudDeviceFlowPollToken) {
          setState((s) => ({
            ...s,
            cloudSyncDeviceFlow: null,
            cloudSyncError: "GitHub verification code expired — please start again.",
          }));
        }
      } catch (err) {
        if (pollToken !== cloudDeviceFlowPollToken) return;
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncDeviceFlow: null,
          cloudSyncError: String(err),
        }));
      } finally {
        if (cloudDeviceFlowAbort === abortController) {
          cloudDeviceFlowAbort = null;
        }
      }
    },


    cancelGithubCloudLogin(): void {
      abortActiveDeviceFlow();
      setState((s) => ({
        ...s,
        cloudSyncBusy: false,
        cloudSyncDeviceFlow: null,
        cloudSyncError: null,
      }));
    },


    async loginCloudSyncWithToken(token: string): Promise<boolean> {
      abortActiveDeviceFlow();
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const status = await orbitIpc.cloudSyncLoginWithToken(token.trim());
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncError: status.state === "error" ? (status.last_error ?? null) : null,
          cloudSyncDeviceFlow: null,
        }));
        if (status.state === "ready") {
          await ctx.actions.reloadFleetAndHosts();
          await ctx.actions.hydrateSyncedPreferencesFromCore();
        }
        notifyToast(
          status.state === "error" && status.last_error
            ? status.last_error
            : status.account_login
              ? `Signed in to GitHub as @${status.account_login}`
              : "Signed in to GitHub",
        );
        return status.state !== "error";
      } catch (err) {
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncError: String(err),
        }));
        return false;
      }
    },

    async importCloudSyncDeviceLinkUri(uri: string): Promise<boolean> {
      return runCloudSyncResultOp(() => orbitIpc.cloudSyncImportDeviceLinkUri(uri.trim()), {
        abortDeviceFlow: true,
      });
    },

    async enableCloudSyncManualPassphrase(
      passphrase: string,
    ): Promise<{ ok: boolean; error?: string }> {
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const status = await orbitIpc.cloudSyncEnableManualPassphrase(passphrase);
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncError: null,
        }));
        notifyToast("Manual passphrase mode enabled for new devices");
        return { ok: true };
      } catch (err) {
        const error = String(err);
        const status = await orbitIpc.getCloudSyncStatus().catch(() => getState().cloudSyncStatus);
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncError: error,
        }));
        return { ok: false, error };
      }
    },

    async setCloudSyncManualPassphraseMode(requireManual: boolean): Promise<boolean> {
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const status = await orbitIpc.cloudSyncSetManualPassphraseMode(requireManual);
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncError: null,
        }));
        notifyToast(
          status.instant_unlock_enabled
            ? "Instant zero-passphrase auto-unlock enabled"
            : "Manual passphrase mode enabled for new devices",
        );
        return true;
      } catch (err) {
        setState((s) => ({ ...s, cloudSyncBusy: false, cloudSyncError: String(err) }));
        return false;
      }
    },

    async unlockCloudSyncWithPassphrase(passphrase: string): Promise<boolean> {
      return runCloudSyncResultOp(async () => {
        const cur = getState();
        await orbitIpc.seedUiPreferences({
          sidebar_sort_mode: cur.sidebarProjectSort,
          sidebar_filter_mode: cur.sidebarThreadFilter,
          collapsed_project_ids: cur.collapsedProjectIds,
          collapsed_workspace_ids: cur.collapsedWorkspaceIds,
          hidden_project_keys: cur.hiddenProjectKeys,
          locale: cur.locale,
          theme_mode: cur.theme,
          enter_to_send: cur.enterToSend,
          active_turn_send_behavior: cur.activeTurnSendBehavior,
          notify_on_approval: cur.notifyOnApproval,
          notify_on_turn_complete: cur.notifyOnTurnComplete,
          notify_on_agent_error: cur.notifyOnAgentError,
          notify_on_goal_finished: cur.notifyOnGoalFinished,
          notify_sound_enabled: cur.notifySoundEnabled,
          notify_quiet_hours_enabled: cur.notifyQuietHoursEnabled,
          notify_quiet_start_hour: cur.notifyQuietStartHour,
          notify_quiet_end_hour: cur.notifyQuietEndHour,
          step_display_mode: cur.stepDisplayMode,
          coalesce_exploration: cur.coalesceExploration,
          worktree_branch_prefix: cur.worktreeBranchPrefix,
          default_use_worktree: cur.draftUseWorktree,
          default_session_mode:
            typeof cur.draftMode === "string" && cur.draftMode !== "plan"
              ? cur.draftMode
              : undefined,
        });
        return orbitIpc.cloudSyncUnlockWithPassphrase(passphrase);
      });
    },

    async syncCloudNow(): Promise<boolean> {
      return runCloudSyncResultOp(() => orbitIpc.cloudSyncNow());
    },


    async setCloudAutoSync(enabled: boolean): Promise<void> {
      try {
        const status = await orbitIpc.cloudSyncSetAutoSync(enabled);
        setState((s) => ({ ...s, cloudSyncStatus: status }));
      } catch (err) {
        notifyToast(`Failed to update auto-sync: ${String(err)}`);
      }
    },


    async setCloudGithubClientId(clientId: string | null): Promise<void> {
      try {
        const status = await orbitIpc.cloudSyncSetGithubClientId(clientId);
        setState((s) => ({ ...s, cloudSyncStatus: status, cloudSyncError: null }));
      } catch (err) {
        setState((s) => ({ ...s, cloudSyncError: String(err) }));
      }
    },


    async logoutCloudSync(clearLocalHosts = false): Promise<void> {
      abortActiveDeviceFlow();
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const status = await orbitIpc.cloudSyncLogout(clearLocalHosts);
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncDeviceFlow: null,
          cloudSyncLastResult: null,
          cloudSyncError: null,
        }));
        if (clearLocalHosts) {
          await ctx.actions.reloadFleetAndHosts();
        }
        notifyToast("Signed out of Cloud Sync");
      } catch (err) {
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncError: String(err),
        }));
      }
    },
  };
}
