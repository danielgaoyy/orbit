import { mergeSyncedDismissedGoalIds } from "@/components/composer/composer-goal-shelf-model";
import { mergeSyncedPaLastVisitMs } from "@/components/personal-agent/personal-agent-briefing-model";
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
  formatCloudSyncToast,
  loadPrefs,
  markOnboardingCompleted,
  resolveSettingsSectionTarget,
  resolveTheme,
} from "../store-helpers";
import type { OrbitStoreContext } from "../store-runtime";
import type {
  ActiveTurnSendBehavior,
  InstructionsTarget,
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
      const nextResolved = resolveTheme(nextTheme);
      applyDocumentTheme(nextResolved, nextTheme, (unlockedResolved) => {
        if (getState().theme === "system" && getState().resolvedTheme !== unlockedResolved) {
          setState((s) =>
            s.theme === "system" ? { ...s, resolvedTheme: unlockedResolved } : s,
          );
        }
      });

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
        nextCodeFontCustom === cur.codeFontCustom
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
      }));
    },


    openSettings(section?: SettingsSectionTarget): void {
      void orbitIpc.listSshHosts().then((sshList) => {
        setState((s) => ({ ...s, sshHosts: sshList }));
      });
      setState((s) => ({
        ...s,
        activeView: "settings",
        settingsSection: resolveSettingsSectionTarget(s, section),
        commandPaletteOpen: false,
      }));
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
      const resolved = resolveTheme(theme);
      applyDocumentTheme(resolved, theme, (unlockedResolved) => {
        if (getState().theme === "system" && getState().resolvedTheme !== unlockedResolved) {
          setState((s) =>
            s.theme === "system" ? { ...s, resolvedTheme: unlockedResolved } : s,
          );
        }
      });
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
      setState(
        (s) => ({
          ...s,
          notifyOnApproval: patch.notifyOnApproval ?? s.notifyOnApproval,
          notifyOnTurnComplete: patch.notifyOnTurnComplete ?? s.notifyOnTurnComplete,
          notifyOnAgentError: patch.notifyOnAgentError ?? s.notifyOnAgentError,
          notifyOnGoalFinished: patch.notifyOnGoalFinished ?? s.notifyOnGoalFinished,
          notifySoundEnabled: patch.notifySoundEnabled ?? s.notifySoundEnabled,
          notifyQuietHoursEnabled: patch.notifyQuietHoursEnabled ?? s.notifyQuietHoursEnabled,
          notifyQuietStartHour:
            patch.notifyQuietStartHour !== undefined
              ? Math.min(23, Math.max(0, Math.round(patch.notifyQuietStartHour)))
              : s.notifyQuietStartHour,
          notifyQuietEndHour:
            patch.notifyQuietEndHour !== undefined
              ? Math.min(23, Math.max(0, Math.round(patch.notifyQuietEndHour)))
              : s.notifyQuietEndHour,
        }),
        true,
      );
      void pushUiPrefPatch({
        ...(patch.notifyOnApproval !== undefined
          ? { notify_on_approval: patch.notifyOnApproval }
          : {}),
        ...(patch.notifyOnTurnComplete !== undefined
          ? { notify_on_turn_complete: patch.notifyOnTurnComplete }
          : {}),
        ...(patch.notifyOnAgentError !== undefined
          ? { notify_on_agent_error: patch.notifyOnAgentError }
          : {}),
        ...(patch.notifyOnGoalFinished !== undefined
          ? { notify_on_goal_finished: patch.notifyOnGoalFinished }
          : {}),
        ...(patch.notifySoundEnabled !== undefined
          ? { notify_sound_enabled: patch.notifySoundEnabled }
          : {}),
        ...(patch.notifyQuietHoursEnabled !== undefined
          ? { notify_quiet_hours_enabled: patch.notifyQuietHoursEnabled }
          : {}),
        ...(patch.notifyQuietStartHour !== undefined
          ? { notify_quiet_start_hour: Math.min(23, Math.max(0, Math.round(patch.notifyQuietStartHour))) }
          : {}),
        ...(patch.notifyQuietEndHour !== undefined
          ? { notify_quiet_end_hour: Math.min(23, Math.max(0, Math.round(patch.notifyQuietEndHour))) }
          : {}),
      });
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
          let nextLocale: OrbitLocale | null = null;
          if (ui.locale === "en" || ui.locale === "zh-CN" || ui.locale === "ja") {
            nextLocale = ui.locale;
          }
          if (nextLocale && nextLocale !== getState().locale) {
            setI18nLocale(nextLocale);
          }
          const nextTheme: ThemeMode =
            ui.theme_mode === "light" || ui.theme_mode === "dark" || ui.theme_mode === "system"
              ? ui.theme_mode
              : getState().theme;
          if (nextTheme !== getState().theme) {
            applyDocumentTheme(resolveTheme(nextTheme), nextTheme, (unlockedResolved) => {
              if (getState().theme === "system" && getState().resolvedTheme !== unlockedResolved) {
                setState((s) =>
                  s.theme === "system" ? { ...s, resolvedTheme: unlockedResolved } : s,
                );
              }
            });
          }

          const prevSnap = getState();
          const nextCollapsedProjects: Record<string, boolean> = {};
          for (const id of ui.collapsed_project_ids) {
            nextCollapsedProjects[id] = true;
          }
          const nextCollapsedWorkspaces: Record<string, boolean> = {};
          for (const id of ui.collapsed_workspace_ids) {
            nextCollapsedWorkspaces[id] = true;
          }
          const nextHiddenProjects: Record<string, boolean> = {};
          for (const key of ui.hidden_project_keys) {
            nextHiddenProjects[key] = true;
          }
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
            if (scope !== "__pinned__") {
              prevManualWithoutPinned[scope] = ids;
            }
          }
          const sidebarChanged =
            prevSnap.sidebarProjectSort !== ui.sidebar_sort_mode ||
            prevSnap.sidebarThreadFilter !== ui.sidebar_filter_mode ||
            JSON.stringify(prevSnap.collapsedProjectIds) !==
              JSON.stringify(nextCollapsedProjects) ||
            JSON.stringify(prevSnap.collapsedWorkspaceIds) !==
              JSON.stringify(nextCollapsedWorkspaces) ||
            JSON.stringify(prevSnap.hiddenProjectKeys) !== JSON.stringify(nextHiddenProjects) ||
            JSON.stringify(prevManualWithoutPinned) !==
              JSON.stringify(ui.thread_manual_order);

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
              stepDisplayMode:
                ui.step_display_mode === "always_collapsed" ||
                ui.step_display_mode === "expand_active" ||
                ui.step_display_mode === "always_expanded"
                  ? ui.step_display_mode
                  : ui.coalesce_exploration === false
                    ? "always_expanded"
                    : "expand_active",
              coalesceExploration:
                ui.step_display_mode === "always_expanded"
                  ? false
                  : ui.step_display_mode === "always_collapsed" ||
                      ui.step_display_mode === "expand_active"
                    ? true
                    : ui.coalesce_exploration,
              worktreeBranchPrefix: ui.worktree_branch_prefix,
              draftUseWorktree: ui.default_use_worktree,
              draftMode:
                ui.default_session_mode === "default" ||
                ui.default_session_mode === "auto" ||
                ui.default_session_mode === "accept_edits" ||
                ui.default_session_mode === "full_access"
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
          if (ui.dismissed_goal_ids.length > 0) {
            mergeSyncedDismissedGoalIds(ui.dismissed_goal_ids);
          }
          if (Object.keys(ui.pa_last_visit_ms).length > 0) {
            mergeSyncedPaLastVisitMs(ui.pa_last_visit_ms);
          }
          if (sidebarChanged) {
            ctx.actions.refreshSidebarView();
          }
          return;
        }

        // Legacy fallback when talking to an older runtime without `get_ui_preferences`
        const prefs = await orbitIpc.cloudSyncGetPreferences();
        if (!prefs || Object.keys(prefs).length === 0) return;
        let nextLocale: OrbitLocale | null = null;
        if (prefs.locale === "en" || prefs.locale === "zh-CN" || prefs.locale === "ja") {
          nextLocale = prefs.locale;
        }
        if (nextLocale) {
          setI18nLocale(nextLocale);
        }
        let nextTheme: ThemeMode | null = null;
        if (prefs.theme === "system" || prefs.theme === "light" || prefs.theme === "dark") {
          nextTheme = prefs.theme;
        }
        if (nextTheme) {
          const syncedTheme = nextTheme;
          applyDocumentTheme(resolveTheme(syncedTheme), syncedTheme, (unlockedResolved) => {
            if (getState().theme === "system" && getState().resolvedTheme !== unlockedResolved) {
              setState((s) =>
                s.theme === "system" ? { ...s, resolvedTheme: unlockedResolved } : s,
              );
            }
          });
        }
        const cloudUpdatedAt =
          typeof prefs.draftModeUpdatedAtMs === "number" && Number.isFinite(prefs.draftModeUpdatedAtMs)
            ? Math.trunc(prefs.draftModeUpdatedAtMs)
            : 0;
        const validCloudDraftMode =
          prefs.draftMode === "default" ||
          prefs.draftMode === "auto" ||
          prefs.draftMode === "accept_edits" ||
          prefs.draftMode === "full_access"
            ? prefs.draftMode
            : null;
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
              enterToSend: typeof prefs.enterToSend === "boolean" ? prefs.enterToSend : s.enterToSend,
              activeTurnSendBehavior:
                prefs.activeTurnSendBehavior === "steer" || prefs.activeTurnSendBehavior === "queue"
                  ? prefs.activeTurnSendBehavior
                  : s.activeTurnSendBehavior,
              notifyOnApproval:
                typeof prefs.notifyOnApproval === "boolean"
                  ? prefs.notifyOnApproval
                  : s.notifyOnApproval,
              notifyOnTurnComplete:
                typeof prefs.notifyOnTurnComplete === "boolean"
                  ? prefs.notifyOnTurnComplete
                  : s.notifyOnTurnComplete,
              notifyOnAgentError:
                typeof prefs.notifyOnAgentError === "boolean"
                  ? prefs.notifyOnAgentError
                  : s.notifyOnAgentError,
              notifyOnGoalFinished:
                typeof prefs.notifyOnGoalFinished === "boolean"
                  ? prefs.notifyOnGoalFinished
                  : s.notifyOnGoalFinished,
              notifySoundEnabled:
                typeof prefs.notifySoundEnabled === "boolean"
                  ? prefs.notifySoundEnabled
                  : s.notifySoundEnabled,
              notifyQuietHoursEnabled:
                typeof prefs.notifyQuietHoursEnabled === "boolean"
                  ? prefs.notifyQuietHoursEnabled
                  : s.notifyQuietHoursEnabled,
              notifyQuietStartHour:
                typeof prefs.notifyQuietStartHour === "number"
                  ? Math.min(23, Math.max(0, Math.round(prefs.notifyQuietStartHour)))
                  : s.notifyQuietStartHour,
              notifyQuietEndHour:
                typeof prefs.notifyQuietEndHour === "number"
                  ? Math.min(23, Math.max(0, Math.round(prefs.notifyQuietEndHour)))
                  : s.notifyQuietEndHour,
              stepDisplayMode:
                prefs.stepDisplayMode === "always_collapsed" ||
                prefs.stepDisplayMode === "expand_active" ||
                prefs.stepDisplayMode === "always_expanded"
                  ? prefs.stepDisplayMode
                  : typeof prefs.coalesceExploration === "boolean"
                    ? prefs.coalesceExploration
                      ? s.stepDisplayMode === "always_expanded"
                        ? "expand_active"
                        : s.stepDisplayMode
                      : "always_expanded"
                    : s.stepDisplayMode,
              coalesceExploration:
                prefs.stepDisplayMode === "always_expanded"
                  ? false
                  : prefs.stepDisplayMode === "always_collapsed" ||
                      prefs.stepDisplayMode === "expand_active"
                    ? true
                    : typeof prefs.coalesceExploration === "boolean"
                      ? prefs.coalesceExploration
                      : s.coalesceExploration,
              worktreeBranchPrefix:
                typeof prefs.worktreeBranchPrefix === "string"
                  ? prefs.worktreeBranchPrefix
                  : s.worktreeBranchPrefix,
              draftUseWorktree:
                typeof prefs.draftUseWorktree === "boolean"
                  ? prefs.draftUseWorktree
                  : s.draftUseWorktree,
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
                cloudSyncError: null,
              }));
              // Bring Orbit Desktop back to the foreground as soon as GitHub approves.
              void orbitIpc.focusMainWindow().catch(() => undefined);
              if (status.state === "ready") {
                await ctx.actions.reloadFleetAndHosts();
                await ctx.actions.hydrateSyncedPreferencesFromCore();
              }
              notifyToast(
                status.account_login
                  ? `Signed in to GitHub as @${status.account_login}`
                  : "Signed in to GitHub",
              );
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
          cloudSyncError: null,
          cloudSyncDeviceFlow: null,
        }));
        if (status.state === "ready") {
          await ctx.actions.reloadFleetAndHosts();
          await ctx.actions.hydrateSyncedPreferencesFromCore();
        }
        notifyToast(
          status.account_login
            ? `Signed in to GitHub as @${status.account_login}`
            : "Signed in to GitHub",
        );
        return true;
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
      abortActiveDeviceFlow();
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const result = await orbitIpc.cloudSyncImportDeviceLinkUri(uri.trim());
        const status = await orbitIpc.getCloudSyncStatus();
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncLastResult: result,
          cloudSyncError: null,
          cloudSyncDeviceFlow: null,
        }));
        await ctx.actions.reloadFleetAndHosts();
        await ctx.actions.hydrateSyncedPreferencesFromCore();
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
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncError: String(err),
        }));
        return false;
      }
    },


    async unlockCloudSyncWithPassphrase(passphrase: string): Promise<boolean> {
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        // Seed current local syncable prefs before first unlock so a brand-new vault captures them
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
        const result = await orbitIpc.cloudSyncUnlockWithPassphrase(passphrase);
        const status = await orbitIpc.getCloudSyncStatus();
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncLastResult: result,
          cloudSyncError: null,
        }));
        await ctx.actions.reloadFleetAndHosts();
        await ctx.actions.hydrateSyncedPreferencesFromCore();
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
    },


    async syncCloudNow(): Promise<boolean> {
      setState((s) => ({ ...s, cloudSyncBusy: true, cloudSyncError: null }));
      try {
        const result = await orbitIpc.cloudSyncNow();
        const status = await orbitIpc.getCloudSyncStatus();
        setState((s) => ({
          ...s,
          cloudSyncBusy: false,
          cloudSyncStatus: status,
          cloudSyncLastResult: result,
          cloudSyncError: null,
        }));
        await ctx.actions.reloadFleetAndHosts();
        await ctx.actions.hydrateSyncedPreferencesFromCore();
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
