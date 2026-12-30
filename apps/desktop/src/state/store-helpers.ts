import { preferenceDefaults } from "./preference-defaults";
import { normalizeComposerFooterMetrics } from "@/lib/composer-footer-prefs";
import {
  type SettingsSection,
  type SettingsSectionTarget,
  resolveSettingsSectionTarget as resolveConsolidatedSettingsTarget,
} from "@/components/settings/settings-routes";
import { getLocale, resolveLocale } from "@/lib/i18n";
import { detectRichMediaKind } from "@/lib/media-utils";
import {
  type CloudSyncResultView,
  type HostDetailView,
  PROVIDER_LIST,
  type ProviderKind,
  type ReleaseUpdateInfo,
  compareSemver,
  isAgentForegroundRunning,
  normalizeSemver,
  orbitIpc,
} from "@/lib/orbit-ipc";
import { isBareHomeDir } from "@/lib/projects";
import { sanitizeCustomKeybindings } from "@/lib/shortcut-registry";
import {
  ZOOM_DEFAULT_PERCENT,
  normalizeCodeFontSize,
  normalizeConversationFontSize,
  normalizeFontId,
  sanitizeFontName,
} from "@/lib/typography";
import {
  SIDEBAR_DEFAULT_WIDTH_PX,
  SIDE_PANEL_DEFAULT_WIDTH_PX,
  clampSidebarPrefWidth,
} from "@/lib/workspace-layout";
import {
  doesSideQuestionScopeBelongToBase,
  parseSideQuestionStateScopeKey,
} from "./side-panel-scope";
import type {
  FileViewCacheEntry,
  OrbitUiState,
  PersistedPrefs,
  ResolvedTheme,
  SidePanelTab,
  SimpleSyncGate,
  StageRunningSubagentRef,
  TerminalTabSession,
  ThemeMode,
  UndoArchiveEntry,
  WindowedAgentStageView,
  WorkspaceLineEnding,
} from "./store-types";

export const PREFS_STORAGE_KEY = "orbit.desktop.prefs.v3";
export const THREAD_PREF_MIGRATION_KEY = "orbit.desktop.prefs.migrated_v2";
export const ONBOARDING_COMPLETED_STORAGE_KEY = "orbit:onboarding_completed_v1";

export const COMPACT_VIEWPORT_COLLAPSE_PX = 800;
export const COMPACT_VIEWPORT_EXPAND_PX = 824;
export const DUAL_SIDEBAR_YIELD_PX = 1040;
export const DUAL_SIDEBAR_RESTORE_PX = 1080;

export const BOOTSTRAP_TIMEOUT_MS = 6000;
export const SEEN_REPORT_DEBOUNCE_MS = 1500;
export const MAX_NOTIFIED_TERMINAL_GOALS = 512;
export const PENDING_DRAFT_CREATE_TTL_MS = 30_000;
export const MAX_ATTACHMENT_BYTES = 25 * 1024 * 1024;
export const MAX_FILE_CACHE_ENTRIES = 20;
export const MAX_FILE_CACHE_BYTES = 64 * 1024 * 1024;
export const MAX_FILE_LOAD_SEQ_ENTRIES = 512;
export const MAX_GIT_REVIEW_CACHE_ENTRIES = 24;
export const MAX_GIT_REPOS_CACHE_ENTRIES = 32;
export const MAX_WORKSPACE_FILES_CACHE_ENTRIES = 24;
export const MAX_SESSION_TELEMETRY_ENTRIES = 96;
export const MAX_SIDE_QUESTION_SCOPES = 48;
export const MAX_SESSION_CREATED_PR_SCOPES = 64;

/**
 * Bound a string-keyed dictionary to at most `maxEntries` entries in insertion order
 * (promoting `touchedKey` to most-recent and preserving any `pinnedKeys`).
 */
export function capRecordEntries<T>(
  rec: Record<string, T>,
  maxEntries: number,
  touchedKey?: string | null,
  pinnedKeys?: ReadonlySet<string>,
): Record<string, T> {
  const keys = Object.keys(rec);
  if (keys.length <= maxEntries) {
    return rec;
  }
  const out: Record<string, T> = {};
  const excess = keys.length - maxEntries;
  let evicted = 0;
  for (const k of keys) {
    if (
      evicted < excess &&
      k !== touchedKey &&
      !(pinnedKeys && pinnedKeys.has(k))
    ) {
      evicted += 1;
      continue;
    }
    if (k !== touchedKey) {
      out[k] = rec[k];
    }
  }
  if (touchedKey && Object.prototype.hasOwnProperty.call(rec, touchedKey)) {
    out[touchedKey] = rec[touchedKey];
  }
  return out;
}

export function capGitReposCache<T>(
  cache: Record<string, T>,
  scope: {
    selectedHostId: string | null;
    selectedWorkspaceCwd: string | null;
    sidePanelTabs: readonly SidePanelTab[];
  },
  touchedKey?: string | null,
  extraPinnedKeys?: ReadonlySet<string>,
): Record<string, T> {
  const pinned = new Set<string>(extraPinnedKeys);
  if (touchedKey) {
    pinned.add(touchedKey);
  }
  if (scope.selectedHostId && scope.selectedWorkspaceCwd) {
    pinned.add(`${scope.selectedHostId}::${scope.selectedWorkspaceCwd}`);
  }
  for (const tab of scope.sidePanelTabs) {
    const tabHost = tab.hostId ?? scope.selectedHostId;
    const tabCwd = tab.cwd ?? scope.selectedWorkspaceCwd;
    if (tabHost && tabCwd) {
      pinned.add(`${tabHost}::${tabCwd}`);
    }
  }
  return capRecordEntries(cache, MAX_GIT_REPOS_CACHE_ENTRIES, touchedKey, pinned);
}

export interface TimelineStreamCoalescerEntry {
  lastDispatchedAt: number;
  timerId: ReturnType<typeof setTimeout> | null;
  gcTimerId: ReturnType<typeof setTimeout> | null;
}

export interface TimelineStreamCoalescerController {
  schedule(key: string, dispatch: () => void): void;
  cancel(key: string): void;
  clear(): void;
  size(): number;
  has(key: string): boolean;
}

export function createTimelineStreamCoalescer(opts: {
  coalesceMs: number;
  gcMs: number;
  now?: () => number;
  setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  clearTimer?: (id: ReturnType<typeof setTimeout>) => void;
  isDisposed?: () => boolean;
}): TimelineStreamCoalescerController {
  const entries = new Map<string, TimelineStreamCoalescerEntry>();
  const getNow =
    opts.now ?? (() => (typeof performance !== "undefined" ? performance.now() : Date.now()));
  const setTimer = opts.setTimer ?? ((fn, ms) => setTimeout(fn, ms));
  const clearTimer = opts.clearTimer ?? ((id) => clearTimeout(id));
  const isDisposed = opts.isDisposed ?? (() => false);

  const scheduleGc = (key: string, entry: TimelineStreamCoalescerEntry): void => {
    if (entry.gcTimerId !== null) {
      clearTimer(entry.gcTimerId);
    }
    entry.gcTimerId = setTimer(() => {
      entry.gcTimerId = null;
      if (entries.get(key) !== entry) return;
      if (entry.timerId !== null) return;
      if (getNow() - entry.lastDispatchedAt >= opts.coalesceMs) {
        entries.delete(key);
      }
    }, opts.gcMs);
  };

  return {
    schedule(key: string, dispatch: () => void): void {
      const now = getNow();
      let entry = entries.get(key);
      if (!entry) {
        entry = { lastDispatchedAt: 0, timerId: null, gcTimerId: null };
        entries.set(key, entry);
      }
      const elapsed = now - entry.lastDispatchedAt;
      if (entry.timerId === null && elapsed >= opts.coalesceMs) {
        entry.lastDispatchedAt = now;
        scheduleGc(key, entry);
        dispatch();
        return;
      }
      if (entry.timerId !== null) return;
      const capturedEntry = entry;
      const delay = Math.max(1, Math.ceil(opts.coalesceMs - elapsed));
      capturedEntry.timerId = setTimer(() => {
        if (entries.get(key) !== capturedEntry) return;
        capturedEntry.timerId = null;
        capturedEntry.lastDispatchedAt = getNow();
        scheduleGc(key, capturedEntry);
        if (isDisposed()) return;
        dispatch();
      }, delay);
    },
    cancel(key: string): void {
      const entry = entries.get(key);
      if (!entry) return;
      if (entry.timerId !== null) clearTimer(entry.timerId);
      if (entry.gcTimerId !== null) clearTimer(entry.gcTimerId);
      entry.timerId = null;
      entry.gcTimerId = null;
      entries.delete(key);
    },
    clear(): void {
      for (const entry of entries.values()) {
        if (entry.timerId !== null) clearTimer(entry.timerId);
        if (entry.gcTimerId !== null) clearTimer(entry.gcTimerId);
      }
      entries.clear();
    },
    size(): number {
      return entries.size;
    },
    has(key: string): boolean {
      return entries.has(key);
    },
  };
}

export interface FileLoadSeqTracker {
  readonly seqByKey: Map<string, number>;
  markActive(key: string): void;
  unmarkActive(key: string): void;
  bump(key: string): number;
  get(key: string): number | undefined;
  clear(): void;
}

export function createFileLoadSeqTracker(opts: {
  maxEntries?: number;
  isKeyCached: (key: string) => boolean;
}): FileLoadSeqTracker {
  const maxEntries = opts.maxEntries ?? MAX_FILE_LOAD_SEQ_ENTRIES;
  const seqByKey = new Map<string, number>();
  const activeRefCounts = new Map<string, number>();
  let globalSeq = 0;

  return {
    seqByKey,
    markActive(key: string): void {
      activeRefCounts.set(key, (activeRefCounts.get(key) ?? 0) + 1);
    },
    unmarkActive(key: string): void {
      const next = (activeRefCounts.get(key) ?? 0) - 1;
      if (next <= 0) {
        activeRefCounts.delete(key);
      } else {
        activeRefCounts.set(key, next);
      }
    },
    bump(key: string): number {
      globalSeq += 1;
      const next = globalSeq;
      seqByKey.delete(key);
      seqByKey.set(key, next);
      if (seqByKey.size > maxEntries) {
        for (const existingKey of seqByKey.keys()) {
          if (seqByKey.size <= maxEntries) break;
          if (
            existingKey === key ||
            activeRefCounts.has(existingKey) ||
            opts.isKeyCached(existingKey)
          ) {
            continue;
          }
          seqByKey.delete(existingKey);
        }
      }
      return next;
    },
    get(key: string): number | undefined {
      return seqByKey.get(key);
    },
    clear(): void {
      seqByKey.clear();
      activeRefCounts.clear();
    },
  };
}

export interface AutoGitRefreshGateRecord {
  timerId: ReturnType<typeof setTimeout> | null;
  timerDueAt: number;
  trailingTimerId: ReturnType<typeof setTimeout> | null;
  inFlight: boolean;
  queued: boolean;
  lastStartedAt: number;
  lastFocusTriggerAt: number;
  cwd: string;
}

export interface AutoGitRefreshGateController {
  readonly gates: Map<string, AutoGitRefreshGateRecord>;
  schedule(
    gateKey: string,
    cwd: string,
    opts: {
      delayMs: number;
      minIntervalMs: number;
      reason: "stream" | "settled" | "focus";
      run: (targetCwd: string) => Promise<void>;
    },
  ): void;
  pruneIdle(now?: number, keepKey?: string): void;
  clear(): void;
}

export function createAutoGitRefreshGateController(opts: {
  idleGcMs: number;
  maxEntries: number;
  now?: () => number;
  setTimer?: (fn: () => void, ms: number) => ReturnType<typeof setTimeout>;
  clearTimer?: (id: ReturnType<typeof setTimeout>) => void;
  isDisposed?: () => boolean;
  isHidden?: () => boolean;
  isRefreshableCwd?: (cwd: string) => boolean;
}): AutoGitRefreshGateController {
  const gates = new Map<string, AutoGitRefreshGateRecord>();
  const getNow = opts.now ?? (() => Date.now());
  const setTimer = opts.setTimer ?? ((fn, ms) => setTimeout(fn, ms));
  const clearTimer = opts.clearTimer ?? ((id) => clearTimeout(id));
  const isDisposed = opts.isDisposed ?? (() => false);
  const isHidden = opts.isHidden ?? (() => false);
  const isRefreshableCwd = opts.isRefreshableCwd ?? (() => true);

  const pruneIdle = (now = getNow(), keepKey?: string): void => {
    if (gates.size <= opts.maxEntries) return;
    for (const [k, gate] of gates.entries()) {
      if (gates.size <= opts.maxEntries) break;
      if (k === keepKey) continue;
      if (
        !gate.inFlight &&
        !gate.queued &&
        gate.timerId === null &&
        gate.trailingTimerId === null &&
        now - gate.lastStartedAt >= opts.idleGcMs &&
        now - gate.lastFocusTriggerAt >= opts.idleGcMs
      ) {
        gates.delete(k);
      }
    }
  };

  const runGate = (gateKey: string, run: (targetCwd: string) => Promise<void>): void => {
    const gate = gates.get(gateKey);
    if (!gate || isDisposed()) return;
    if (gate.timerId !== null) {
      clearTimer(gate.timerId);
      gate.timerId = null;
      gate.timerDueAt = 0;
    }
    if (isHidden()) return;
    if (gate.inFlight) {
      gate.queued = true;
      return;
    }
    const targetCwd = gate.cwd;
    if (!isRefreshableCwd(targetCwd)) return;
    gate.inFlight = true;
    gate.queued = false;
    gate.lastStartedAt = getNow();
    const capturedGate = gate;
    void run(targetCwd)
      .catch(() => undefined)
      .finally(() => {
        capturedGate.inFlight = false;
        if (gates.get(gateKey) !== capturedGate) return;
        if (capturedGate.queued && !isDisposed()) {
          capturedGate.queued = false;
          runGate(gateKey, run);
        } else {
          pruneIdle(getNow(), gateKey);
        }
      });
  };

  return {
    gates,
    pruneIdle,
    schedule(gateKey, cwd, params): void {
      let gate = gates.get(gateKey);
      if (!gate) {
        gate = {
          timerId: null,
          timerDueAt: 0,
          trailingTimerId: null,
          inFlight: false,
          queued: false,
          lastStartedAt: 0,
          lastFocusTriggerAt: 0,
          cwd,
        };
        gates.set(gateKey, gate);
      } else {
        gate.cwd = cwd;
      }

      const now = getNow();
      pruneIdle(now, gateKey);

      if (params.reason === "focus") {
        if (now - gate.lastFocusTriggerAt < 3000) return;
        gate.lastFocusTriggerAt = now;
      }

      const cooldownRemaining =
        params.minIntervalMs > 0 && gate.lastStartedAt > 0
          ? Math.max(0, params.minIntervalMs - (now - gate.lastStartedAt))
          : 0;
      const effectiveDelay = Math.max(params.delayMs, cooldownRemaining);
      const targetDueAt = now + effectiveDelay;

      if (gate.timerId !== null) {
        if (targetDueAt < gate.timerDueAt) {
          clearTimer(gate.timerId);
          gate.timerId = null;
          gate.timerDueAt = 0;
        } else {
          return;
        }
      }

      const capturedGate = gate;
      gate.timerDueAt = targetDueAt;
      gate.timerId = setTimer(() => {
        if (gates.get(gateKey) !== capturedGate) return;
        capturedGate.timerId = null;
        capturedGate.timerDueAt = 0;
        runGate(gateKey, params.run);
      }, effectiveDelay);
    },
    clear(): void {
      for (const gate of gates.values()) {
        if (gate.timerId !== null) clearTimer(gate.timerId);
        if (gate.trailingTimerId !== null) clearTimer(gate.trailingTimerId);
      }
      gates.clear();
    },
  };
}

/**
 * Structural comparator for `hostDetails` slices consumed by `FleetSidebar` & `TopBar`:
 * ignores `HostDetailView.revision` / `quotas` / `terminals` / `artifacts` / `schedules`
 * heartbeats whenever all sidebar/navigation-relevant stabilized sub-fields are `===`.
 */
export function areSidebarHostDetailsEqual(
  a: Record<string, HostDetailView>,
  b: Record<string, HostDetailView>,
): boolean {
  if (a === b) return true;
  const keysA = Object.keys(a);
  const keysB = Object.keys(b);
  if (keysA.length !== keysB.length) return false;
  for (let i = 0; i < keysA.length; i += 1) {
    const k = keysA[i];
    const da = a[k];
    const db = b[k];
    if (!db) return false;
    if (da === db) continue;
    if (
      da.host !== db.host ||
      da.agents !== db.agents ||
      da.workspaces !== db.workspaces ||
      da.discovered_projects !== db.discovered_projects ||
      da.git_repos_by_cwd !== db.git_repos_by_cwd ||
      da.provider_subagents !== db.provider_subagents ||
      da.workspace_organize_status !== db.workspace_organize_status
    ) {
      return false;
    }
  }
  return true;
}

export function resolveFleetTargetVersion(
  appVersion: string | null | undefined,
  releaseInfo: ReleaseUpdateInfo | null | undefined,
): string | null {
  const normApp = normalizeSemver(appVersion);
  const normLatest = normalizeSemver(releaseInfo?.latest_version);
  if (normApp && normLatest) {
    return compareSemver(normLatest, normApp) >= 0 ? normLatest : normApp;
  }
  return normLatest ?? normApp ?? null;
}

export function normalizeLineEndingKind(raw?: string | null): WorkspaceLineEnding {
  if (raw === "crlf" || raw === "mixed") return raw;
  return "lf";
}

export function normalizeEditorText(raw: string): string {
  return raw.replace(/\r\n/g, "\n");
}

export function threadScopeKey(hostId: string, agentId: string): string {
  return `${hostId}::${agentId}`;
}

export function subagentArchiveKey(
  hostId: string,
  parentAgentId: string,
  subagentId: string,
): string {
  return `${hostId}::${parentAgentId}::${subagentId}`;
}

export function isSubagentArchived(
  archivedSubagents: Record<string, true>,
  hostId: string,
  parentAgentId: string,
  target: {
    id?: string | null;
    providerSubagentId?: string | null;
    childAgentId?: string | null;
  },
): boolean {
  if (target.id && archivedSubagents[subagentArchiveKey(hostId, parentAgentId, target.id)]) {
    return true;
  }
  if (
    target.providerSubagentId &&
    archivedSubagents[subagentArchiveKey(hostId, parentAgentId, target.providerSubagentId)]
  ) {
    return true;
  }
  if (
    target.childAgentId &&
    archivedSubagents[subagentArchiveKey(hostId, parentAgentId, target.childAgentId)]
  ) {
    return true;
  }
  return false;
}

export function fileCacheKey(hostId: string, cwd: string, path: string): string {
  return `${hostId}::${cwd}::${path}`;
}

export function sideQuestionScopeKey(
  s: Pick<OrbitUiState, "selectedHostId" | "selectedAgentId" | "isDraftNewSession">,
): string {
  if (s.isDraftNewSession || !s.selectedAgentId) {
    return `draft::${s.selectedHostId ?? "none"}`;
  }
  return `${s.selectedHostId ?? "none"}::${s.selectedAgentId}`;
}

export function composerScopeKey(s: OrbitUiState): string {
  return sideQuestionScopeKey(s);
}

export function loadPrefs(): PersistedPrefs {
  if (typeof window === "undefined") return {};
  try {
    const raw = window.localStorage.getItem(PREFS_STORAGE_KEY);
    if (!raw) return {};
    return JSON.parse(raw) as PersistedPrefs;
  } catch {
    return {};
  }
}

export function buildPersistedPrefsPayload(snap: OrbitUiState): PersistedPrefs {
  return {
    locale: snap.locale,
    theme: snap.theme,
    enterToSend: snap.enterToSend,
    activeTurnSendBehavior: snap.activeTurnSendBehavior,
    customKeybindings: snap.customKeybindings,
    notifyOnApproval: snap.notifyOnApproval,
    notifyOnTurnComplete: snap.notifyOnTurnComplete,
    notifyOnAgentError: snap.notifyOnAgentError,
    notifyOnGoalFinished: snap.notifyOnGoalFinished,
    notifySoundEnabled: snap.notifySoundEnabled,
    notifyQuietHoursEnabled: snap.notifyQuietHoursEnabled,
    notifyQuietStartHour: snap.notifyQuietStartHour,
    notifyQuietEndHour: snap.notifyQuietEndHour,
    stepDisplayMode: snap.stepDisplayMode,
    coalesceExploration: snap.coalesceExploration,
    composerFooterMetrics: snap.composerFooterMetrics,
    worktreeBranchPrefix: snap.worktreeBranchPrefix,
    preferredEditor: snap.preferredEditor,
    voiceInputDeviceId: snap.voiceInputDeviceId,
    terminalFontSize: snap.terminalFontSize,
    terminalCursorStyle: snap.terminalCursorStyle,
    terminalScrollback: snap.terminalScrollback,
    terminalThemeMode: snap.terminalThemeMode,
    conversationFontSize: snap.conversationFontSize,
    codeFontSize: snap.codeFontSize,
    uiFontId: snap.uiFontId,
    contentFontId: snap.contentFontId,
    codeFontId: snap.codeFontId,
    uiFontCustom: snap.uiFontCustom,
    contentFontCustom: snap.contentFontCustom,
    codeFontCustom: snap.codeFontCustom,
    sidebarOpen: snap.sidebarDesktopOpenPref,
    sidebarWidth: snap.sidebarWidth,
    hiddenProjectKeys: snap.hiddenProjectKeys,
    threadCustomTitles: snap.threadCustomTitles,
    archivedThreads: snap.archivedThreads,
    archivedSubagents: snap.archivedSubagents,
    collapsedProjectIds: snap.collapsedProjectIds,
    collapsedWorkspaceIds: snap.collapsedWorkspaceIds,
    lastSelectedAgentByWorkspace: snap.lastSelectedAgentByWorkspace,
    threadManualOrder: snap.threadManualOrder,
    sidebarProjectSort: snap.sidebarProjectSort,
    sidebarThreadFilter: snap.sidebarThreadFilter,
    sidePanelWidth: snap.sidePanelWidth,
    overviewDesktopOpenPref: snap.overviewDesktopOpenPref,
    overviewCollapsedSections: snap.overviewCollapsedSections,
    diffLayout: snap.diffLayout,
    draftProvider: snap.draftProvider,
    draftAcpAgentId: snap.draftAcpAgentId,
    draftModels: snap.draftModels,
    draftEffort: snap.draftEffort,
    draftFastMode: snap.draftFastMode,
    draftMode: snap.draftMode,
    draftModeUpdatedAtMs: snap.draftModeUpdatedAtMs,
    draftUseWorktree: snap.draftUseWorktree,
    promptHistory: snap.promptHistory.slice(-30),
  };
}

export function detectSystemTheme(): ResolvedTheme {
  if (typeof window === "undefined" || !window.matchMedia) return "light";
  return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
}

export function resolveTheme(mode: ThemeMode): ResolvedTheme {
  return mode === "system" ? detectSystemTheme() : mode;
}

let themeSwitchRafId: number | null = null;
let themeSwitchRafId2: number | null = null;
let activeThemeMode: ThemeMode = "system";
let lastSyncedWindowTheme: "light" | "dark" | "system" | undefined;

function applyDocumentThemeDom(resolved: ResolvedTheme): void {
  if (typeof document === "undefined") return;
  const root = document.documentElement;
  const shouldBeDark = resolved === "dark";
  const isAlreadyApplied =
    typeof root.classList?.contains === "function" &&
    root.classList.contains("dark") === shouldBeDark &&
    root.style.colorScheme === resolved;
  if (isAlreadyApplied) return;

  // Toggle theme + zero-cost duration token override atomically without forcing
  // synchronous layout reflow (`offsetWidth`) or universal `*` selector invalidation.
  root.classList.add("orbit-theme-switching");
  if (shouldBeDark) {
    root.classList.add("dark");
    root.style.colorScheme = "dark";
  } else {
    root.classList.remove("dark");
    root.style.colorScheme = "light";
  }

  const raf =
    typeof window !== "undefined" && typeof window.requestAnimationFrame === "function"
      ? window.requestAnimationFrame.bind(window)
      : typeof globalThis.requestAnimationFrame === "function"
        ? globalThis.requestAnimationFrame.bind(globalThis)
        : null;
  const cancelRaf =
    typeof window !== "undefined" && typeof window.cancelAnimationFrame === "function"
      ? window.cancelAnimationFrame.bind(window)
      : typeof globalThis.cancelAnimationFrame === "function"
        ? globalThis.cancelAnimationFrame.bind(globalThis)
        : null;

  if (themeSwitchRafId !== null && cancelRaf) {
    cancelRaf(themeSwitchRafId);
    themeSwitchRafId = null;
  }
  if (themeSwitchRafId2 !== null && cancelRaf) {
    cancelRaf(themeSwitchRafId2);
    themeSwitchRafId2 = null;
  }

  if (raf) {
    // Wait two frames so the painted theme switch completes with 0ms transitions before restoring.
    themeSwitchRafId = raf(() => {
      themeSwitchRafId = null;
      themeSwitchRafId2 = raf(() => {
        themeSwitchRafId2 = null;
        root.classList.remove("orbit-theme-switching");
      });
    });
  } else {
    root.classList.remove("orbit-theme-switching");
  }
}

export function applyDocumentTheme(
  resolved: ResolvedTheme,
  mode?: ThemeMode,
  onSystemThemeUnlocked?: (freshResolved: ResolvedTheme) => void,
): Promise<void> {
  let synced = Promise.resolve();
  if (mode !== undefined) {
    activeThemeMode = mode;
  }
  const targetWindowTheme: "light" | "dark" | null =
    activeThemeMode === "system" ? null : resolved;
  const syncKey = targetWindowTheme ?? "system";
  if (typeof document !== "undefined" && lastSyncedWindowTheme !== syncKey) {
    lastSyncedWindowTheme = syncKey;
    const req = orbitIpc?.setWindowTheme?.(targetWindowTheme);
    if (req) {
      synced = req
        .then(() => {
          if (targetWindowTheme === null && activeThemeMode === "system") {
            const fresh = detectSystemTheme();
            applyDocumentThemeDom(fresh);
            onSystemThemeUnlocked?.(fresh);
          }
        })
        .catch(() => undefined);
    }
  }
  applyDocumentThemeDom(resolved);
  return synced;
}

export function hasVisibleActiveTerminal(s: {
  sidePanelOpen: boolean;
  sidePanelTabs: readonly SidePanelTab[];
  activeSidePanelTabId: string | null;
  terminalTabs: readonly TerminalTabSession[];
  activeTerminalTabKey: string | null;
}): boolean {
  if (!s.sidePanelOpen || !s.activeSidePanelTabId || !s.activeTerminalTabKey) {
    return false;
  }
  const activeSideTab = s.sidePanelTabs.find((t) => t.id === s.activeSidePanelTabId);
  if (activeSideTab?.kind !== "terminal") return false;
  return s.terminalTabs.some((t) => t.key === s.activeTerminalTabKey);
}

export function isAutoRefreshableCwd(cwd: string | null | undefined): cwd is string {
  if (!cwd) return false;
  const trimmed = cwd.trim();
  if (!trimmed || trimmed === "~" || isBareHomeDir(trimmed)) return false;
  return true;
}

export function scheduleCoalescedGate(gate: SimpleSyncGate, run: () => Promise<void>): void {
  if (gate.inFlight) {
    gate.queued = true;
    return;
  }
  if (gate.rafId !== null) return;

  const exec = async () => {
    gate.rafId = null;
    if (gate.inFlight) {
      gate.queued = true;
      return;
    }
    gate.inFlight = true;
    try {
      while (true) {
        gate.queued = false;
        await run();
        if (!gate.queued) break;
      }
    } finally {
      gate.inFlight = false;
    }
  };

  if (typeof window !== "undefined" && typeof window.requestAnimationFrame === "function") {
    gate.rafId = window.requestAnimationFrame(() => {
      void exec();
    });
  } else {
    void exec();
  }
}

export function collectChangedRecordKeys<T>(
  prev: Record<string, T>,
  next: Record<string, T>,
  out: Set<string>,
): void {
  if (prev === next) return;
  for (const k of Object.keys(next)) {
    if (prev[k] !== next[k]) out.add(k);
  }
  for (const k of Object.keys(prev)) {
    if (!(k in next)) out.add(k);
  }
}

export function withBootstrapTimeout<T>(promise: Promise<T>, label: string): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(new Error(`${label} timed out`));
    }, BOOTSTRAP_TIMEOUT_MS);
    promise.then(
      (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      (err) => {
        clearTimeout(timer);
        reject(err);
      },
    );
  });
}

export function isHourInQuietWindow(hour: number, startHour: number, endHour: number): boolean {
  const h = ((Math.floor(hour) % 24) + 24) % 24;
  const s = ((Math.floor(startHour) % 24) + 24) % 24;
  const e = ((Math.floor(endHour) % 24) + 24) % 24;
  if (s === e) return false;
  if (s < e) return h >= s && h < e;
  return h >= s || h < e;
}

export function isAgentErrorState(
  ag: { status_label?: string; attention?: string } | null | undefined,
): boolean {
  if (!ag) return false;
  return (
    ag.attention === "error" ||
    (typeof ag.status_label === "string" && ag.status_label.trim().toLowerCase() === "error")
  );
}

export function hasCompletedOnboarding(): boolean {
  if (typeof window === "undefined") return true;
  try {
    const val = window.localStorage.getItem(ONBOARDING_COMPLETED_STORAGE_KEY);
    return val === "true" || val === "1";
  } catch {
    return true;
  }
}

export function markOnboardingCompleted(): void {
  if (typeof window === "undefined") return;
  try {
    window.localStorage.setItem(ONBOARDING_COMPLETED_STORAGE_KEY, "true");
  } catch {
    // Ignore storage quota errors
  }
}

export function resolveAvailableDraftProvider(
  detail: HostDetailView | null | undefined,
  current: ProviderKind,
): ProviderKind {
  if (!detail) return current;
  const hasInstalledAcp = Boolean(
    detail.acp_agents?.some((a) => a.installed && a.spec.enabled),
  );
  if (current === "acp" && hasInstalledAcp) return "acp";
  const avail = detail.host.available_providers;
  if (avail.includes(current)) return current;
  if (avail.length > 0) return avail[0];
  if (hasInstalledAcp) return "acp";
  return current;
}

export function slugifyPrefixedBranch(prefix: string, prompt: string): string {
  const cleanPrefix = prefix.trim().replace(/\/+$/, "");
  const slug = prompt
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 28);
  const suffix = Math.random().toString(36).slice(2, 6);
  return `${cleanPrefix}/${slug || "task"}-${suffix}`;
}

export function basenameFromPath(rawPath: string): string {
  const clean = rawPath.replace(/\\/g, "/").replace(/\/+$/, "");
  const idx = clean.lastIndexOf("/");
  return idx >= 0 ? clean.slice(idx + 1) : clean;
}

export function omitRecordKeys<T>(
  record: Record<string, T>,
  keysToRemove: ReadonlySet<string>,
): Record<string, T> {
  if (keysToRemove.size === 0) return record;
  let mutated = false;
  const next: Record<string, T> = {};
  for (const [k, v] of Object.entries(record)) {
    if (keysToRemove.has(k)) {
      mutated = true;
    } else {
      next[k] = v;
    }
  }
  return mutated ? next : record;
}

/**
 * Shared helper operating across the 6 parallel per-scope composer maps
 * (`composerDrafts`, `slashDirectives`, `inlineMentions`, `contextItems`,
 * `pastedAttachments`, `diffQuotes`) plus optional `sideQuestionDrafts`.
 */
export function omitSideQuestionScopeKeys<T>(
  record: Record<string, T>,
  baseKeys: ReadonlySet<string>,
): Record<string, T> {
  if (baseKeys.size === 0) return record;
  let next: Record<string, T> | null = null;
  for (const key of Object.keys(record)) {
    if (baseKeys.has(key) || baseKeys.has(parseSideQuestionStateScopeKey(key).baseScope)) {
      if (!next) next = { ...record };
      delete next[key];
    }
  }
  return next ?? record;
}

export function omitComposerScopeMaps(
  s: Pick<
    OrbitUiState,
    | "composerDrafts"
    | "slashDirectives"
    | "inlineMentions"
    | "contextItems"
    | "pastedAttachments"
    | "diffQuotes"
    | "sideQuestionDrafts"
  >,
  keysToRemove: ReadonlySet<string>,
) {
  return {
    composerDrafts: omitRecordKeys(s.composerDrafts, keysToRemove),
    slashDirectives: omitRecordKeys(s.slashDirectives, keysToRemove),
    inlineMentions: omitRecordKeys(s.inlineMentions, keysToRemove),
    contextItems: omitRecordKeys(s.contextItems, keysToRemove),
    pastedAttachments: omitRecordKeys(s.pastedAttachments, keysToRemove),
    diffQuotes: omitRecordKeys(s.diffQuotes, keysToRemove),
    sideQuestionDrafts: omitSideQuestionScopeKeys(s.sideQuestionDrafts, keysToRemove),
  };
}

export function revokeContextPreviewUrls(
  contextItems: OrbitUiState["contextItems"],
  keys: Iterable<string>,
): void {
  for (const key of keys) {
    for (const ctx of contextItems[key] ?? []) {
      if ((ctx.kind === "image" || ctx.kind === "file") && ctx.previewUrl?.startsWith("blob:")) {
        URL.revokeObjectURL(ctx.previewUrl);
      }
    }
  }
}

export function collectThreadAndChildAgents(
  hostDetails: OrbitUiState["hostDetails"],
  hostId: string,
  agentId: string,
): { keys: Set<string>; agents: Array<{ hostId: string; agentId: string }> } {
  const keys = new Set([threadScopeKey(hostId, agentId)]);
  const agents: Array<{ hostId: string; agentId: string }> = [{ hostId, agentId }];
  for (const [hId, hDetail] of Object.entries(hostDetails)) {
    for (const ag of hDetail.agents) {
      if (ag.parent_agent_id === agentId && (ag.parent_host_id ?? hId) === hostId) {
        agents.push({ hostId: hId, agentId: ag.agent_id });
        keys.add(threadScopeKey(hId, ag.agent_id));
      }
    }
  }
  return { keys, agents };
}

export function purgeThreadScopeMaps(
  s: OrbitUiState,
  keys: ReadonlySet<string>,
  opts?: { includeSideQuestions?: boolean },
) {
  return {
    archivedThreads: omitRecordKeys(s.archivedThreads, keys),
    threadCustomTitles: omitRecordKeys(s.threadCustomTitles, keys),
    stages: omitRecordKeys(s.stages, keys),
    sessionTelemetryByScope: omitRecordKeys(s.sessionTelemetryByScope, keys),
    stageRunningSubagentMeta: omitRecordKeys(s.stageRunningSubagentMeta, keys),
    ...omitComposerScopeMaps(s, keys),
    queuedPrompts: omitRecordKeys(s.queuedPrompts, keys),
    ...(opts?.includeSideQuestions
      ? {
          sideQuestionsByScope: omitSideQuestionScopeKeys(s.sideQuestionsByScope, keys),
          sideQuestionMetaByScope: omitSideQuestionScopeKeys(s.sideQuestionMetaByScope, keys),
          sideQuestionModelOverrideByScope: omitSideQuestionScopeKeys(
            s.sideQuestionModelOverrideByScope,
            keys,
          ),
          sideQuestionQuotesByScope: omitSideQuestionScopeKeys(s.sideQuestionQuotesByScope, keys),
          sideQuestionAttachmentsByScope: omitSideQuestionScopeKeys(
            s.sideQuestionAttachmentsByScope,
            keys,
          ),
          sessionCreatedPrs: omitRecordKeys(s.sessionCreatedPrs, keys),
          rewoundSessions: omitRecordKeys(s.rewoundSessions, keys),
        }
      : {}),
  };
}

export function captureUndoArchiveEntry(
  s: OrbitUiState,
  hostId: string,
  agentId: string,
  title: string,
): UndoArchiveEntry {
  const tKey = threadScopeKey(hostId, agentId);
  return {
    hostId,
    agentId,
    title,
    draft: s.composerDrafts[tKey] ?? "",
    slashDirective: s.slashDirectives[tKey] ?? null,
    inlineMentions: [...(s.inlineMentions[tKey] ?? [])],
    contexts: [...(s.contextItems[tKey] ?? [])],
    pastes: [...(s.pastedAttachments[tKey] ?? [])],
    quotes: [...(s.diffQuotes[tKey] ?? [])],
    sideQuestionDraft: s.sideQuestionDrafts[tKey] ?? "",
  };
}

export function prependUniqueBy<T>(
  incoming: readonly T[],
  current: readonly T[],
  keyOf: (item: T) => string,
): T[] {
  const seen = new Set(current.map(keyOf));
  return [...incoming.filter((item) => !seen.has(keyOf(item))), ...current];
}

export function clampHour(hour: number): number {
  return Math.min(23, Math.max(0, Math.round(hour)));
}

export type StepDisplayMode = OrbitUiState["stepDisplayMode"];

export function normalizeStepDisplayPrefs(
  mode: unknown,
  coalesce: unknown,
  fallbackMode: StepDisplayMode,
  fallbackCoalesce: boolean,
): { stepDisplayMode: StepDisplayMode; coalesceExploration: boolean } {
  if (mode === "always_collapsed" || mode === "expand_active" || mode === "always_expanded") {
    return { stepDisplayMode: mode, coalesceExploration: mode !== "always_expanded" };
  }
  if (typeof coalesce === "boolean") {
    const resolvedMode = !coalesce
      ? "always_expanded"
      : fallbackMode === "always_expanded"
        ? "expand_active"
        : fallbackMode;
    return { stepDisplayMode: resolvedMode, coalesceExploration: coalesce };
  }
  return { stepDisplayMode: fallbackMode, coalesceExploration: fallbackCoalesce };
}

export function collectRemotelyArchivedDraftScopes(
  s: OrbitUiState,
  details: Iterable<readonly [string, HostDetailView]>,
  activeScopeKey: string | null,
): Set<string> {
  const keysToPrune = new Set<string>();
  for (const [hostId, detail] of details) {
    for (const ag of detail.agents) {
      if (!ag.archived_at_rfc3339 || isAgentForegroundRunning(ag)) continue;
      const scopeKey = threadScopeKey(hostId, ag.agent_id);
      if (scopeKey === activeScopeKey) continue;
      const hasSideDraft = Object.keys(s.sideQuestionDrafts).some((k) =>
        doesSideQuestionScopeBelongToBase(k, scopeKey),
      );
      if (
        scopeKey in s.composerDrafts ||
        scopeKey in s.slashDirectives ||
        scopeKey in s.pastedAttachments ||
        scopeKey in s.diffQuotes ||
        hasSideDraft
      ) {
        keysToPrune.add(scopeKey);
      }
    }
  }
  return keysToPrune;
}

export function collectRemotelyArchivedAgentScopes(
  details: Iterable<readonly [string, HostDetailView]>,
  activeScopeKey: string | null,
): {
  keys: Set<string>;
  agents: Array<{ hostId: string; agentId: string }>;
} {
  const keys = new Set<string>();
  const agents: Array<{ hostId: string; agentId: string }> = [];
  for (const [hostId, detail] of details) {
    for (const ag of detail.agents) {
      if (!ag.archived_at_rfc3339 || isAgentForegroundRunning(ag)) continue;
      const scopeKey = threadScopeKey(hostId, ag.agent_id);
      if (scopeKey === activeScopeKey) continue;
      keys.add(scopeKey);
      agents.push({ hostId, agentId: ag.agent_id });
    }
  }
  return { keys, agents };
}

export function resolveSettingsSectionTarget(
  s: OrbitUiState,
  section?: SettingsSectionTarget,
): SettingsSection {
  const targetHostId = s.selectedHostId ?? s.fleet.hosts[0]?.host_id ?? null;
  return resolveConsolidatedSettingsTarget(section, targetHostId, s.settingsSection);
}

export function isLikelyTextFile(file: File, bytes: Uint8Array): boolean {
  if (file.size > 64 * 1024) return false;
  if (detectRichMediaKind(file.name, file.type) !== null) return false;
  const mime = (file.type || "").toLowerCase();
  if (
    mime === "application/pdf" ||
    mime === "application/zip" ||
    mime.startsWith("audio/") ||
    mime.startsWith("video/") ||
    mime.startsWith("image/")
  ) {
    return false;
  }
  const probeLen = Math.min(bytes.length, 4096);
  for (let i = 0; i < probeLen; i += 1) {
    if (bytes[i] === 0) return false;
  }
  return true;
}

export function isOfflineUploadError(errText: string): boolean {
  return /disconnected|reconnect|offline/i.test(errText);
}

export function estimateFileCacheEntryBytes(entry: FileViewCacheEntry): number {
  return (entry.data?.content.length ?? 0) + 4096;
}

export function formatCloudSyncToast(res: CloudSyncResultView): string {
  const parts: string[] = [];
  if (res.hosts_added > 0) parts.push(`+${res.hosts_added} host${res.hosts_added === 1 ? "" : "s"}`);
  if (res.hosts_updated > 0) parts.push(`${res.hosts_updated} updated`);
  if (res.hosts_removed > 0) parts.push(`-${res.hosts_removed} removed`);
  if (res.projects_added > 0)
    parts.push(`+${res.projects_added} project${res.projects_added === 1 ? "" : "s"}`);
  if (res.preferences_updated > 0) parts.push(`${res.preferences_updated} pref synced`);
  if (parts.length === 0) {
    return res.pushed_remote
      ? `Cloud Sync uploaded (rev #${res.vault_revision})`
      : `Cloud Sync up to date (rev #${res.vault_revision})`;
  }
  return `Cloud Synced: ${parts.join(", ")}`;
}

export function upsertLruRecord<T>(
  record: Record<string, T>,
  key: string,
  value: T,
  maxEntries: number,
): Record<string, T> {
  const next: Record<string, T> = {};
  const entries = Object.entries(record).filter(([k]) => k !== key);
  const start = Math.max(0, entries.length - (maxEntries - 1));
  for (let i = start; i < entries.length; i += 1) {
    next[entries[i][0]] = entries[i][1];
  }
  next[key] = value;
  return next;
}

export function createDefaultInitialState(
  initialPrefs: PersistedPrefs,
  initialTheme: ThemeMode,
  initialResolvedTheme: ResolvedTheme,
  initialDrafts: {
    composerDrafts: OrbitUiState["composerDrafts"];
    slashDirectives: OrbitUiState["slashDirectives"];
    inlineMentions: OrbitUiState["inlineMentions"];
    contextItems: OrbitUiState["contextItems"];
    pastedAttachments: OrbitUiState["pastedAttachments"];
    diffQuotes: OrbitUiState["diffQuotes"];
    sideQuestionDrafts: OrbitUiState["sideQuestionDrafts"];
  },
  initialSidePanelByScope: OrbitUiState["sidePanelByScope"] = {},
): OrbitUiState {
  const initialDesktopSidebarOpenPref = initialPrefs.sidebarOpen ?? true;
  const initialIsCompactViewport =
    typeof window !== "undefined" ? window.innerWidth < COMPACT_VIEWPORT_COLLAPSE_PX : false;
  const initialIsTightForDualSidebars =
    typeof window !== "undefined" ? window.innerWidth < DUAL_SIDEBAR_YIELD_PX : false;

  return {
    fleet: { revision: 0, total_pending_approvals: 0, hosts: [], projects: [] },
    fleetHydrated: false,
    bootstrapError: null,
    hostDetails: {},
    primaryRouterHostId: null,
    selectedHostId: null,
    instructionsTarget: null,
    selectedAgentId: null,
    selectedWorkspaceCwd: "",
    isDraftNewSession: false,
    sessionScrollNonce: 0,
    pendingJumpTarget: null,

    draftProvider: initialPrefs.draftProvider ?? preferenceDefaults.draftProvider,
    draftAcpAgentId: initialPrefs.draftAcpAgentId ?? null,
    draftModels: {
      ...Object.fromEntries(
        [...PROVIDER_LIST.map((p) => p.id), "acp" as const].map((id) => [id, null]),
      ),
      ...(initialPrefs.draftModels ?? {}),
    },
    draftAccountSlots: {},
    projectAccountSlots: {},
    draftEffort: initialPrefs.draftEffort ?? "medium",
    draftFastMode: initialPrefs.draftFastMode ?? false,
    draftMode:
      initialPrefs.draftMode && initialPrefs.draftMode !== "plan"
        ? initialPrefs.draftMode
        : preferenceDefaults.draftMode,
    draftModeUpdatedAtMs:
      typeof initialPrefs.draftModeUpdatedAtMs === "number" &&
      Number.isFinite(initialPrefs.draftModeUpdatedAtMs) &&
      initialPrefs.draftModeUpdatedAtMs > 0
        ? Math.trunc(initialPrefs.draftModeUpdatedAtMs)
        : initialPrefs.draftMode &&
            initialPrefs.draftMode !== "plan" &&
            initialPrefs.draftMode !== preferenceDefaults.draftMode
          ? Date.now()
          : 0,
    draftProfileId: null,
    draftUseWorktree: initialPrefs.draftUseWorktree ?? preferenceDefaults.draftUseWorktree,
    draftUseWorktreeOverride: null,
    draftWorktreeBranch: "",
    draftWorktreeRepoPath: null,
    draftWorkspaceId: null,
    gitReposCache: {},

    composerDrafts: initialDrafts.composerDrafts,
    slashDirectives: initialDrafts.slashDirectives,
    inlineMentions: initialDrafts.inlineMentions,
    contextItems: initialDrafts.contextItems,
    pastedAttachments: initialDrafts.pastedAttachments,
    diffQuotes: initialDrafts.diffQuotes,
    queuedPrompts: {},
    workspaceFilesCache: {},
    workspaceEmptyDirsCache: {},
    promptHistory: initialPrefs.promptHistory ?? [],

    stages: {},
    sessionTelemetryByScope: {},
    sidebarView: null,
    stageRunningSubagentMeta: {},
    slashCommands: [],
    rewoundSessions: {},

    sidePanelOpen: false,
    sidePanelWidth:
      initialPrefs.sidePanelWidth ?? initialPrefs.inspectorWidth ?? SIDE_PANEL_DEFAULT_WIDTH_PX,
    sidePanelTabs: [],
    activeSidePanelTabId: null,
    sidePanelSplit: null,
    sidePanelByScope: initialSidePanelByScope,
    sidePanelScopeKey: null,
    sidePanelUserDismissed: false,
    sidePanelClosedTabs: [],
    sidePanelUnseenTabIds: [],
    sidePanelCollapsedByResize: false,
    sidePanelScopeSwitchNonce: 0,
    fileViewCache: {},
    fileEditorDrafts: {},
    pendingUnsavedFileAction: null,
    sideQuestionsByScope: {},
    sideQuestionDrafts: initialDrafts.sideQuestionDrafts,
    sideQuestionMetaByScope: {},
    sideQuestionModelOverrideByScope: {},
    sideQuestionQuotesByScope: {},
    sideQuestionAttachmentsByScope: {},
    sideQuestionFocusNonce: 0,
    sidePanelLaunchpadFocusNonce: 0,

    reviewScope: "working_tree",
    diffStaged: false,
    diffLayout: initialPrefs.diffLayout ?? preferenceDefaults.diffLayout,
    selectedDiffPath: null,
    gitReviews: {},
    lspServersByWorkspace: {},
    lspDiagnosticsByFile: {},
    lifecycleHooksByScope: {},
    browserByHost: {},
    guardianByHost: {},
    permissionRulesByHost: {},
    eventTriggersByHost: {},
    imChannelsByHost: {},

    overviewDesktopOpenPref: initialPrefs.overviewDesktopOpenPref ?? true,
    overviewPopoverOpen: false,
    stageCanDockOverview: false,
    overviewCollapsedSections: {
      pull_requests: initialPrefs.overviewCollapsedSections?.pull_requests ?? false,
      subagents: initialPrefs.overviewCollapsedSections?.subagents ?? false,
      side_questions: initialPrefs.overviewCollapsedSections?.side_questions ?? false,
      goals: initialPrefs.overviewCollapsedSections?.goals ?? false,
      tasks: initialPrefs.overviewCollapsedSections?.tasks ?? false,
      artifacts: initialPrefs.overviewCollapsedSections?.artifacts ?? false,
      links: initialPrefs.overviewCollapsedSections?.links ?? false,
      touched_files: initialPrefs.overviewCollapsedSections?.touched_files ?? true,
      briefing_needs_you: initialPrefs.overviewCollapsedSections?.briefing_needs_you ?? false,
      briefing_in_progress: initialPrefs.overviewCollapsedSections?.briefing_in_progress ?? false,
      briefing_waiting: initialPrefs.overviewCollapsedSections?.briefing_waiting ?? false,
      briefing_completed: initialPrefs.overviewCollapsedSections?.briefing_completed ?? false,
      briefing_handled: initialPrefs.overviewCollapsedSections?.briefing_handled ?? false,
      briefing_hosts: initialPrefs.overviewCollapsedSections?.briefing_hosts ?? false,
    },
    sessionCreatedPrs: {},
    quickOpenFilesOpen: false,

    sidebarOpen: initialIsCompactViewport ? false : initialDesktopSidebarOpenPref,
    sidebarDesktopOpenPref: initialDesktopSidebarOpenPref,
    sidebarAutoYieldedForSidePanel: false,
    isCompactViewport: initialIsCompactViewport,
    isTightForDualSidebars: initialIsTightForDualSidebars,
    sidebarWidth:
      initialPrefs.sidebarWidth &&
      initialPrefs.sidebarWidth !== 248 &&
      initialPrefs.sidebarWidth !== 256 &&
      initialPrefs.sidebarWidth !== 260 &&
      initialPrefs.sidebarWidth !== 276
        ? clampSidebarPrefWidth(initialPrefs.sidebarWidth)
        : SIDEBAR_DEFAULT_WIDTH_PX,
    collapsedProjectIds: initialPrefs.collapsedProjectIds ?? {},
    collapsedWorkspaceIds: initialPrefs.collapsedWorkspaceIds ?? {},
    lastSelectedAgentByWorkspace: initialPrefs.lastSelectedAgentByWorkspace ?? {},
    hiddenProjectKeys: initialPrefs.hiddenProjectKeys ?? {},
    threadCustomTitles: initialPrefs.threadCustomTitles ?? {},
    archivedThreads: initialPrefs.archivedThreads ?? {},
    archivedSubagents: initialPrefs.archivedSubagents ?? {},
    threadManualOrder: initialPrefs.threadManualOrder ?? {},
    sidebarProjectSort: initialPrefs.sidebarProjectSort ?? "recent",
    sidebarThreadFilter: initialPrefs.sidebarThreadFilter ?? "all",
    sidebarFilterFocusNonce: 0,
    stageFindFocusNonce: 0,
    workspaceDirectoryOpenNonce: 0,
    stageTransitionDirection: null,
    stageTransitionNonce: 0,

    terminalTabs: [],
    terminalSplits: [],
    activeTerminalTabKey: null,
    terminalFocused: false,

    activeView: "workspace",
    workspacePanel: "conversation",
    settingsSection: "general",
    commandPaletteOpen: false,
    onboardingOpen: false,
    remoteFolderPickerHostId: null,
    exportDialogTarget: null,
    goalEditDialogTarget: null,
    goalReplaceConfirmTarget: null,
    copyCodeBlocksTarget: null,
    handoffDialogTarget: null,
    mediaPreviewTarget: null,
    sshHosts: [],
    externalEditors: [],
    externalMcpServersByHost: {},
    toastNotice: null,
    toastAction: null,
    lastArchivedUndo: null,
    appVersion: null,
    isBrowserOffline: typeof navigator !== "undefined" ? !navigator.onLine : false,
    dismissedVersionMismatchHosts: {},
    hostUpgradeStates: {},
    releaseUpdateInfo: null,
    checkingReleaseUpdate: false,
    releaseCheckError: null,
    fleetUpdate: {
      phase: "idle",
      targetVersion: null,
      desktopStatus: null,
      desktopProgress: null,
      desktopError: null,
      startedAt: null,
      summaryMessage: null,
      pendingDesktopUpdate: false,
    },

    cloudSyncStatus: null,
    pathRulesByScope: {},
    cloudSyncBusy: false,
    cloudSyncError: null,
    cloudSyncAuthFlow: null,
    cloudSyncLastResult: null,

    locale: initialPrefs.locale ? resolveLocale(initialPrefs.locale) : getLocale(),
    theme: initialTheme,
    resolvedTheme: initialResolvedTheme,
    enterToSend: initialPrefs.enterToSend ?? preferenceDefaults.enterToSend,
    activeTurnSendBehavior:
      initialPrefs.activeTurnSendBehavior === "steer" ||
      initialPrefs.activeTurnSendBehavior === "queue"
        ? initialPrefs.activeTurnSendBehavior
        : preferenceDefaults.activeTurnSendBehavior,
    notifyOnApproval: initialPrefs.notifyOnApproval ?? preferenceDefaults.notifyOnApproval,
    notifyOnTurnComplete: initialPrefs.notifyOnTurnComplete ?? preferenceDefaults.notifyOnTurnComplete,
    notifyOnAgentError: initialPrefs.notifyOnAgentError ?? preferenceDefaults.notifyOnAgentError,
    notifyOnGoalFinished: initialPrefs.notifyOnGoalFinished ?? preferenceDefaults.notifyOnGoalFinished,
    notifySoundEnabled: initialPrefs.notifySoundEnabled ?? preferenceDefaults.notifySoundEnabled,
    notifyQuietHoursEnabled: initialPrefs.notifyQuietHoursEnabled ?? preferenceDefaults.notifyQuietHoursEnabled,
    notifyQuietStartHour:
      typeof initialPrefs.notifyQuietStartHour === "number"
        ? clampHour(initialPrefs.notifyQuietStartHour)
        : preferenceDefaults.notifyQuietStartHour,
    notifyQuietEndHour:
      typeof initialPrefs.notifyQuietEndHour === "number"
        ? clampHour(initialPrefs.notifyQuietEndHour)
        : preferenceDefaults.notifyQuietEndHour,
    ...normalizeStepDisplayPrefs(
      initialPrefs.stepDisplayMode,
      initialPrefs.coalesceExploration,
      preferenceDefaults.stepDisplayMode,
      preferenceDefaults.coalesceExploration,
    ),
    composerFooterMetrics: normalizeComposerFooterMetrics(initialPrefs.composerFooterMetrics),
    worktreeBranchPrefix: initialPrefs.worktreeBranchPrefix ?? preferenceDefaults.worktreeBranchPrefix,
    preferredEditor: initialPrefs.preferredEditor ?? preferenceDefaults.preferredEditor,
    voiceInputDeviceId:
      typeof initialPrefs.voiceInputDeviceId === "string" &&
      initialPrefs.voiceInputDeviceId.trim().length > 0 &&
      initialPrefs.voiceInputDeviceId !== "default"
        ? initialPrefs.voiceInputDeviceId
        : preferenceDefaults.voiceInputDeviceId,
    voiceEnabledByHost: {},
    terminalFontSize: preferenceDefaults.terminalFontSize,
    terminalCursorStyle: preferenceDefaults.terminalCursorStyle,
    terminalScrollback: preferenceDefaults.terminalScrollback,
    terminalThemeMode: preferenceDefaults.terminalThemeMode,
    customKeybindings: sanitizeCustomKeybindings(initialPrefs.customKeybindings),
    conversationFontSize: normalizeConversationFontSize(initialPrefs.conversationFontSize),
    codeFontSize: normalizeCodeFontSize(initialPrefs.codeFontSize),
    uiFontId: normalizeFontId("ui", initialPrefs.uiFontId),
    contentFontId: normalizeFontId("content", initialPrefs.contentFontId),
    codeFontId: normalizeFontId("code", initialPrefs.codeFontId),
    uiFontCustom: sanitizeFontName(initialPrefs.uiFontCustom),
    contentFontCustom: sanitizeFontName(initialPrefs.contentFontCustom),
    codeFontCustom: sanitizeFontName(initialPrefs.codeFontCustom),
    uiZoomPercent: ZOOM_DEFAULT_PERCENT,
  };
}

function runningSubagentRefsEqual(
  a: readonly StageRunningSubagentRef[] | undefined,
  b: readonly StageRunningSubagentRef[],
): boolean {
  if (!a) return b.length === 0;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (
      (a[i].child_agent_id ?? null) !== (b[i].child_agent_id ?? null) ||
      (a[i].provider_subagent_id ?? null) !== (b[i].provider_subagent_id ?? null)
    ) {
      return false;
    }
  }
  return true;
}

/**
 * Incrementally synchronizes `stageRunningSubagentMeta` (on the low-frequency `fleet` topic)
 * whenever a stage's `insights.subagents` or evicted stage keys change.
 * Returns the exact previous object reference when nothing changed so high-frequency token
 * deltas emit ZERO `fleet` topic notifications.
 */
export function syncStageRunningSubagentMeta(
  prevMap: Record<string, readonly StageRunningSubagentRef[]>,
  nextStages: Record<string, WindowedAgentStageView>,
  tlKey: string,
  nextStage: WindowedAgentStageView,
  reusePrevAux: boolean,
): Record<string, readonly StageRunningSubagentRef[]> {
  let evictedChanged = false;
  for (const existingKey of Object.keys(prevMap)) {
    if (!(existingKey in nextStages)) {
      evictedChanged = true;
      break;
    }
  }

  let nextRefsForKey: StageRunningSubagentRef[] | null = null;
  let keyChanged = false;
  if (!reusePrevAux) {
    const subs = nextStage.insights?.subagents ?? [];
    const running: StageRunningSubagentRef[] = [];
    for (let i = 0; i < subs.length; i += 1) {
      const sa = subs[i];
      if (sa.status === "running") {
        running.push({
          child_agent_id: sa.child_agent_id ?? null,
          provider_subagent_id: sa.provider_subagent_id ?? null,
        });
      }
    }
    nextRefsForKey = running;
    keyChanged = !runningSubagentRefsEqual(prevMap[tlKey], running);
  }

  if (!evictedChanged && !keyChanged) {
    return prevMap;
  }

  const nextMap: Record<string, readonly StageRunningSubagentRef[]> = {};
  for (const [k, refs] of Object.entries(prevMap)) {
    if (k in nextStages && k !== tlKey) {
      nextMap[k] = refs;
    }
  }
  if (reusePrevAux) {
    if (prevMap[tlKey] && tlKey in nextStages) {
      nextMap[tlKey] = prevMap[tlKey];
    }
  } else if (nextRefsForKey && nextRefsForKey.length > 0 && tlKey in nextStages) {
    nextMap[tlKey] = nextRefsForKey;
  }
  return nextMap;
}

const MAX_TERMINAL_TAIL_CHUNKS = 96;
const MAX_TERMINAL_TAIL_BYTES = 128 * 1024;

export function pushBoundedTerminalChunk(
  ch: { chunks: Uint8Array[]; totalBytes?: number },
  bytes: Uint8Array,
): void {
  ch.chunks.push(bytes);
  let total = (ch.totalBytes ?? 0) + bytes.byteLength;
  while (
    ch.chunks.length > 1 &&
    (ch.chunks.length > MAX_TERMINAL_TAIL_CHUNKS || total > MAX_TERMINAL_TAIL_BYTES)
  ) {
    const dropped = ch.chunks.shift();
    if (dropped) {
      total = Math.max(0, total - dropped.byteLength);
    }
  }
  ch.totalBytes = total;
}

export function createTimelineSignalBus(): {
  notify(hostId: string, agentId: string): void;
  wait(tlKey: string, timeoutMs: number): Promise<void>;
} {
  const waiters = new Map<string, Set<() => void>>();
  return {
    notify(hostId, agentId) {
      const tlKey = `${hostId}::${agentId}`;
      const set = waiters.get(tlKey);
      if (!set || set.size === 0) return;
      waiters.delete(tlKey);
      for (const wake of set) wake();
    },
    wait(tlKey, timeoutMs) {
      if (timeoutMs <= 0) return Promise.resolve();
      return new Promise((resolve) => {
        let settled = false;
        const finish = () => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          const cur = waiters.get(tlKey);
          if (cur) {
            cur.delete(finish);
            if (cur.size === 0) waiters.delete(tlKey);
          }
          resolve();
        };
        const timer = setTimeout(finish, timeoutMs);
        let set = waiters.get(tlKey);
        if (!set) {
          set = new Set();
          waiters.set(tlKey, set);
        }
        set.add(finish);
      });
    },
  };
}
