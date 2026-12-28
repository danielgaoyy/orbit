import type { ComposerInlineDirective } from "@/lib/slash-commands";
import type { DraftPersistenceController } from "@/lib/draft-persistence";
import type { NotificationSoundTone } from "@/lib/notification-sound";
import type { ShortcutActionId } from "@/lib/shortcut-registry";
import type { FontSlot } from "@/lib/typography";
import type {
  BrowserActionRequest,
  BrowserActionResponseView,
  FleetOverviewView,
  GitReposInspectionView,
  GoalRunRecord,
  HostDetailView,
  ImChannelsSnapshotView,
  LspDiagnostic,
  PromptBadge,
  ProviderKind,
  PushDevicesSnapshotView,
  ReasoningEffort,
  ReleaseUpdateInfo,
  SessionMode,
  SideQuestionAttachment,
  SideQuestionQuote,
  SlashDirective,
  UiZoomState,
} from "@/lib/orbit-ipc";
import type {
  ActiveTurnSendBehavior,
  ComposerFocusOptions,
  ContextMentionItem,
  HostUpgradeOutcome,
  OrbitUiState,
  PendingDraftCreateState,
  PersistedPrefs,
  ReviewScope,
  SettingsSectionTarget,
  SidePanelOpenSource,
  SideQuestionModelOverride,
  SimpleSyncGate,
  StagePullGate,
  TerminalSplitDirection,
  TerminalStreamChannel,
  ThemeMode,
  ToastAction,
  UndoArchiveEntry,
  WindowedAgentStageView,
} from "./store-types";

export interface SideQuestionTarget {
  hostId: string;
  agentId: string | null;
  cwd: string;
  threadKey?: string | null;
}

export type SideQuestionWarmTarget = SideQuestionTarget & Partial<SideQuestionModelOverride>;

export interface SideQuestionSubmission {
  hostId: string;
  scopeKey?: string;
  threadKey?: string | null;
  isDraftNewSession: boolean;
  agentId: string | null;
  workspaceCwd: string;
  draftProvider?: ProviderKind;
  draftAcpAgentId?: string | null;
  draftModels?: Partial<Record<ProviderKind, string | null>>;
  forceFreshFork?: boolean;
}

/**
 * Compile-time checked subset of `orbitActions` invoked across slice boundaries.
 * Decouples individual domain slices from `orbit-store.ts` with zero circular imports.
 */
export interface OrbitCrossSliceActions {
  init(): Promise<void>;
  refreshSidebarView(): void;
  reloadFleetOnly(): Promise<void>;
  reconnectHost(hostId: string): Promise<void>;
  checkFleetUpdates(opts?: { silent?: boolean }): Promise<ReleaseUpdateInfo | null>;
  installDesktopAppUpdate(explicitRelease?: ReleaseUpdateInfo | null): Promise<boolean>;
  upgradeHostDaemon(
    hostId: string,
    opts?: {
      force?: boolean;
      silent?: boolean;
      targetVersion?: string | null;
      skipReload?: boolean;
    },
  ): Promise<HostUpgradeOutcome>;
  upgradeAllConnectedHosts(opts?: {
    force?: boolean;
    includeDesktopApp?: boolean;
    onlyHostIds?: string[];
  }): Promise<void>;
  reloadFleetAndHosts(initialBootstrap?: boolean, fleetOverviewOnly?: boolean): Promise<void>;
  reloadHostDetail(hostId: string, includeFleetOverview?: boolean): Promise<void>;
  refreshHostCapabilities(hostId: string, force?: boolean): Promise<void>;
  pullStageDelta(hostId: string, agentId: string, forceFull?: boolean): Promise<void>;
  loadEarlierStageTurns(
    hostId: string,
    agentId: string,
    targetTurnIndex?: number,
  ): Promise<number>;
  selectHost(hostId: string, opts?: { keepDraft?: boolean }): void;
  selectAgent(
    hostId: string,
    agentId: string,
    jumpToSeq?: number | null,
    transitionDirection?: "prev" | "next" | null,
  ): void;
  startNewThreadDraft(
    hostId?: string,
    cwd?: string,
    prefillPrompt?: string,
    prefillSlash?: ComposerInlineDirective | null,
    workspaceId?: string | null,
  ): void;
  focusComposer(opts?: ComposerFocusOptions): void;
  setDraftConfig(
    patch: {
      provider?: ProviderKind;
      acpAgentId?: string | null;
      model?: string | null;
      effort?: ReasoningEffort;
      fastMode?: boolean;
      mode?: SessionMode;
      profileId?: string | null;
      useWorktree?: boolean;
      worktreeBranch?: string;
      worktreeRepoPath?: string | null;
      workspaceId?: string | null;
    },
    opts?: { fromRemote?: boolean; syncLiveDraft?: boolean },
  ): void;
  setDraftAccountSlot(hostId: string, provider: ProviderKind, slotId: string | null): void;
  setProjectAccountSlot(
    hostId: string,
    cwd: string,
    provider: ProviderKind,
    slotId: string | null,
  ): void;
  toggleActiveFastMode(action?: "toggle" | "enable" | "disable" | boolean): void;
  setComposerDraft(text: string, opts?: { fromRemote?: boolean; immediate?: boolean }): void;
  syncComposerDraftScope(scopeKey: string, text: string, immediate?: boolean): void;
  hydrateSyncedComposerDraftsForHost(hostId: string): Promise<void>;
  applyRemoteComposerDraft(
    hostId: string,
    scopeKey: string,
    draft: import("../lib/orbit-ipc").ComposerDraftState | null,
  ): void;
  ensureWorkspaceFiles(
    hostId: string,
    cwd: string,
    force?: boolean,
    maxAgeMs?: number,
  ): Promise<void>;
  addContextMention(item: ContextMentionItem): void;
  captureActiveTerminalTail(): { label: string; lineCount: number; content: string } | null;
  submitComposer(steerImmediately?: boolean): Promise<void>;
  _submitComposerUnlocked(
    hostId: string,
    key: string,
    steerImmediately: boolean,
    rawDraft: string,
    storedDirective: SlashDirective | null,
    options?: { replaceExistingGoalConfirmed?: boolean },
  ): Promise<void>;
  forkAgent(opts: {
    hostId: string;
    sourceAgentId: string;
    upToSeq?: number | null;
    worktree?: boolean;
    branch?: string;
    baseRef?: string;
    title?: string;
    initialPrompt?: string;
  }): Promise<boolean>;
  archiveThread(hostId: string, agentId: string): void;
  restoreArchivedThread(hostId: string, agentId: string, options?: { open?: boolean }): void;
  addProjectDirectory(hostId: string, dirPath: string, name?: string): Promise<void>;
  toggleSidePanel(openOverride?: boolean): void;
  openSidePanelNewTab(opts?: { skipUnsavedGuard?: boolean }): void;
  markOpenFilesStaleForWorkspace(hostId: string, cwd: string): void;
  focusSidePanelTab(tabId: string, opts?: { skipUnsavedGuard?: boolean }): void;
  closeSidePanelTab(tabId: string, opts?: { skipUnsavedGuard?: boolean }): void;
  reopenClosedSidePanelTab(): void;
  reorderSidePanelTabs(sourceTabId: string, targetTabId: string, position: "before" | "after"): void;
  splitSidePanelTab(tabId?: string | null): void;
  closeSidePanelSplit(): void;
  setSidePanelSplitRatio(ratio: number): void;
  setSidePanelSecondaryTab(tabId: string): void;
  openGlobalOverview(): void;
  openAutomations(): void;
  rewindAgent(
    hostId: string,
    agentId: string,
    toBeforeSeq: number,
    restoreFiles: boolean,
    fallbackPromptText?: string,
    fallbackBadges?: readonly PromptBadge[],
    restorePaths?: string[] | null,
  ): Promise<boolean>;
  setPrimaryRouterHostId(hostId: string | null): void;
  refreshPrimaryRouterSelection(): Promise<string | null>;
  setCustomKeybinding(actionId: ShortcutActionId, chord: string | null): void;
  setCustomKeybindings(next: Record<string, string>): void;
  resetCustomKeybinding(actionId: ShortcutActionId): void;
  resetAllCustomKeybindings(): void;
  openReviewTab(opts?: {
    path?: string | null;
    scope?: ReviewScope;
    source?: SidePanelOpenSource;
    activate?: boolean;
  }): void;
  toggleReviewTab(openOverride?: boolean): void;
  openFilesExplorerTab(opts?: { source?: SidePanelOpenSource; activate?: boolean }): void;
  openExportDialog(hostId: string, agentId: string): void;
  openCopyCodeBlocksModal(hostId: string, agentId: string): Promise<void>;
  openFileInSidePanel(
    rawPath: string,
    opts?: {
      focusLine?: number | null;
      focusEndLine?: number | null;
      hostId?: string;
      cwd?: string;
      fallbackPath?: string;
      initialMode?: "view" | "edit";
      skipUnsavedGuard?: boolean;
      source?: SidePanelOpenSource;
      activate?: boolean;
    },
  ): void;
  prefetchWorkspaceFile(
    rawPath: string,
    opts?: {
      hostId?: string;
      cwd?: string;
      fallbackPath?: string;
      intent?: "hover" | "press";
    },
  ): void;
  loadWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    forceReload?: boolean,
  ): Promise<void>;
  revalidateWorkspaceFileSilent(
    hostId: string,
    cwd: string,
    path: string,
  ): Promise<void>;
  enterFileEditMode(hostId: string, cwd: string, path: string): void;
  discardFileEditorDraft(hostId: string, cwd: string, path: string): void;
  saveWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    force?: boolean,
  ): Promise<"saved" | "conflict" | "error">;
  loadImChannels(hostId: string): Promise<ImChannelsSnapshotView | null>;
  loadPushDevices(hostId: string): Promise<PushDevicesSnapshotView | null>;
  loadFileDiagnostics(
    hostId: string,
    cwd: string,
    path: string,
    silent?: boolean,
  ): Promise<LspDiagnostic[]>;
  startGoalRun(req: {
    hostId: string;
    agentId: string;
    objective: string;
    criteria?: string[];
    verifyCommand?: string | null;
    maxIterations?: number | null;
    maxDurationSecs?: number | null;
    replaceExisting?: boolean;
    dispatchInitialPrompt?: boolean | null;
    silentToast?: boolean;
  }): Promise<GoalRunRecord | null>;
  updateGoalRun(req: {
    hostId: string;
    goalId: string;
    objective?: string | null;
    criteria?: string[] | null;
    verifyCommand?: string | null;
    maxIterations?: number | null;
    maxDurationSecs?: number | null;
  }): Promise<GoalRunRecord | null>;
  controlGoalRun(
    hostId: string,
    goalId: string,
    action: "pause" | "resume" | "cancel" | "verify_now",
  ): Promise<GoalRunRecord | null>;
  openGoalEditDialog(hostId: string, goal: GoalRunRecord): void;
  closeGoalEditDialog(): void;
  openGoalReplaceConfirm(target: {
    hostId: string;
    agentId: string;
    currentGoal: GoalRunRecord;
    newObjective: string;
    onConfirm: () => Promise<void>;
  }): void;
  closeGoalReplaceConfirm(): void;
  executeBrowserAction(
    hostId: string,
    sessionId: string,
    action: BrowserActionRequest,
  ): Promise<BrowserActionResponseView | null>;
  openTerminalTab(opts?: {
    spawnIfEmpty?: boolean;
    source?: SidePanelOpenSource;
    activate?: boolean;
  }): void;
  toggleTerminalTab(openOverride?: boolean): void;
  splitActiveTerminalPane(direction: TerminalSplitDirection): void;
  setTerminalSplitRatios(splitId: string, ratios: number[]): void;
  reorderTerminalTabs(hostId: string, fromHostIndex: number, toHostIndex: number): void;
  runCommandInTerminal(
    command: string,
    opts?: { execute?: boolean; hostId?: string; cwd?: string },
  ): Promise<boolean>;
  onTerminalTabAttached(hostId: string, tabKey: string, terminalId: string): void;
  openBrowserTab(
    initialUrl?: string,
    opts?: { source?: SidePanelOpenSource; activate?: boolean },
  ): void;
  openSideQuestionTab(opts?: {
    entryId?: string;
    threadKey?: string | null;
    newThread?: boolean;
    title?: string;
    skipWarm?: boolean;
    source?: SidePanelOpenSource;
    activate?: boolean;
  }): { tabId: string; threadKey: string | null; scopeKey: string };
  hydrateSideQuestionThread(
    scopeOverride?: string,
    targetOverride?: SideQuestionTarget,
  ): Promise<void>;
  warmSideQuestionSession(
    scopeOverride?: string,
    targetOverride?: SideQuestionWarmTarget,
  ): Promise<void>;
  resetSideQuestionThread(
    clearHistory: boolean,
    scopeOverride?: string,
    targetOverride?: SideQuestionTarget,
  ): Promise<void>;
  promoteSideQuestionToSession(opts?: {
    scopeOverride?: string;
    hostId?: string;
    agentId?: string | null;
    cwd?: string;
    threadKey?: string | null;
    worktree?: boolean;
    branch?: string | null;
    baseRef?: string | null;
    title?: string | null;
    initialPrompt?: string | null;
  }): Promise<string | null>;
  setSideQuestionModelOverride(
    override: SideQuestionModelOverride | null,
    scopeOverride?: string,
  ): void;
  addSideQuestionQuote(quote: SideQuestionQuote, scopeOverride?: string): void;
  removeSideQuestionQuote(index: number, scopeOverride?: string): void;
  addSideQuestionAttachment(attachment: SideQuestionAttachment, scopeOverride?: string): void;
  removeSideQuestionAttachment(index: number, scopeOverride?: string): void;
  askSideQuestionWithQuote(quote: SideQuestionQuote, prompt?: string): void;
  sendSideQuestionToMainChat(
    text: string,
    opts?: { sendImmediately?: boolean; scopeOverride?: string },
  ): void;
  submitSideQuestion(
    rawQuestion?: string,
    targetOverride?: SideQuestionSubmission,
  ): Promise<void>;
  openProviderSubagentTimeline(
    hostId: string,
    parentAgentId: string,
    subagentId: string,
  ): Promise<void>;
  refreshGit(
    hostId: string,
    cwd: string,
    path: string | null,
    staged: boolean,
  ): Promise<void>;
  loadGitReviewSnapshot(hostId: string, cwd: string, path: string | null): Promise<void>;
  spawnNewTerminalTab(hostId: string, cwd: string): void;
  openSettings(section?: SettingsSectionTarget): void;
  closeSettings(): void;
  closeOnboardingGuide(markCompleted?: boolean): void;
  setTheme(theme: ThemeMode): void;
  setConversationFontSize(size: number): void;
  setCodeFontSize(size: number): void;
  setFontChoice(slot: FontSlot, id: string, custom?: string | null): void;
  applyUiZoomState(state: Pick<UiZoomState, "zoom_percent">): void;
  setActiveTurnSendBehavior(behavior: ActiveTurnSendBehavior): void;
  setStepDisplayMode(mode: "always_collapsed" | "expand_active" | "always_expanded"): void;
  refreshSessionTelemetry(hostId: string, agentId: string): Promise<import("@/lib/orbit-ipc").SessionTelemetrySnapshot | null>;
  syncCachedSessionTelemetry(hostId: string, agentId: string): Promise<void>;
  inspectGitRepos(
    hostId: string,
    path: string,
    extraDirs?: string[],
  ): Promise<GitReposInspectionView | null>;
  openPeerSplitTab(
    hostId: string,
    peerAgentId: string,
    title?: string,
    opts?: { source?: SidePanelOpenSource; activate?: boolean },
  ): void;
  openSubagentTab(opts: {
    callId: string;
    role: string;
    promptPreview?: string;
    childAgentId?: string | null;
    childHostId?: string | null;
    parentHostId?: string | null;
    providerSubagentId?: string | null;
    parentAgentId?: string | null;
    source?: SidePanelOpenSource;
    activate?: boolean;
  }): void;
  fetchWorkspaceBoardAndEvents(hostId: string, workspaceId: string): Promise<void>;
  showToast(msg: string, action?: ToastAction | null): void;
  hydrateSyncedPreferencesFromCore(): Promise<void>;
}

export interface OrbitStoreContext {
  getTerminalInputEpoch(): number;
  getInputScopeEpoch(): number;
  getState(): OrbitUiState;
  setState(updater: (prev: OrbitUiState) => OrbitUiState, persist?: boolean): void;
  replaceStateSilent(next: OrbitUiState): void;
  readonly actions: OrbitCrossSliceActions;

  isInitialized(): boolean;
  setInitialized(value: boolean): void;
  isDisposed(): boolean;
  readonly initialPrefs: PersistedPrefs;

  scheduleSavePrefs(): void;
  notifyToast(msg: string, undo?: UndoArchiveEntry | null, action?: ToastAction | null): void;
  dispatchDesktopNotification(opts: {
    title: string;
    body: string;
    hostId: string;
    agentId?: string | null;
    tag?: string;
    tone?: NotificationSoundTone;
    forceEvenIfVisible?: boolean;
    permissionRequestId?: string | null;
    isPlanApproval?: boolean;
    humanOnly?: boolean;
    riskLevel?: string | null;
    allowDecision?: string | null;
    denyDecision?: string | null;
  }): boolean;
  syncAttentionIndicators(
    overview: FleetOverviewView,
    details: Record<string, HostDetailView>,
  ): void;
  maybeAutoSyncOutdatedHosts(): void;
  subscribeCoreEvents(): Promise<void>;

  scheduleAutoRefreshGit(
    hostId: string | null | undefined,
    cwd: string | null | undefined,
    opts?: {
      delayMs?: number;
      minIntervalMs?: number;
      reason?: "stream" | "settled" | "focus";
    },
  ): void;
  drainPromptQueueIfIdle(hostId: string, detail: HostDetailView): Promise<void>;

  readonly draftPersistence: DraftPersistenceController;
  emitComposerDraftChange(): void;
  emitDraftPresenceChange(): void;
  readonly composerFocusListeners: Set<(opts?: ComposerFocusOptions) => void>;

  readonly terminalChannels: Map<string, TerminalStreamChannel>;
  readonly detachedTerminalIds: Set<string>;

  readonly stagePullGates: Map<string, StagePullGate>;
  readonly hostSyncGates: Map<string, SimpleSyncGate>;
  readonly fleetSyncGate: SimpleSyncGate;
  readonly sidebarSyncGate: SimpleSyncGate;

  applyStageCacheUpdate(
    s: OrbitUiState,
    tlKey: string,
    nextStage: WindowedAgentStageView,
  ): Record<string, WindowedAgentStageView>;
  recordStageKeyAccess(tlKey: string): void;
  pruneStageKeyAccess(keysToRemove: ReadonlySet<string>): void;

  flushPendingSeenMarks(onlyKey?: string): void;
  markThreadSeenInCore(hostId: string, agentId: string, seq: number, force?: boolean): void;
  readonly lastReportedSeenSeq: Map<string, number>;

  getPendingDraftCreate(): PendingDraftCreateState | null;
  setPendingDraftCreate(next: PendingDraftCreateState | null): void;

  readonly notifiedTerminalGoals: Set<string>;
  trackNotifiedTerminalGoal(key: string): void;

  readonly fileLoadSeqByKey: Map<string, number>;
  bumpFileLoadSeq(cKey: string): number;
  waitForTimelineSignal(tlKey: string, timeoutMs: number): Promise<void>;
}
