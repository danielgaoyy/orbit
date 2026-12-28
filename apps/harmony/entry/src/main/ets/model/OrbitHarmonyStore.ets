import { common } from '@kit.AbilityKit';
import { UIContext, UIUtils } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import { notifyOrbitAppBackground, notifyOrbitAppForeground } from './OrbitAutoRevalidate';
import {
  OrbitPromptImageEntry,
  OrbitSentImagePreviewMeta,
  getCachedPromptImage,
  invalidatePromptImageCacheEntry,
  isPromptImageTempPathReferenced,
  loadPromptImage,
  recordRecentSentTurnImages,
  trimPromptImageCache
} from '../components/stage/OrbitPromptImageCache';
import { isDirectImagePreviewPath } from '../components/stage/StageLinkLogic';
import {
  AcpAgentAvailabilityDto,
  AcpAgentSpecDto,
  AcpAgentTestResultDto,
  AgentCardDto,
  AgentStageDeltaDto,
  AskSideQuestionRequestDto,
  BriefingDecisionDto,
  PromoteSideQuestionRequestDto,
  SideQuestionEntryDto,
  SideQuestionStepDto,
  SideQuestionThreadDto,
  SideQuestionWriteBlockDto,
  WarmSideSessionRequestDto,
  CancelWorkflowRunRequestDto,
  ClientProjectDto,
  ClientUiPreferencesDto,
  CliHarnessStatusDto,
  CliHarnessUpdateReportDto,
  CloudAuthFlowStartDto,
  CloudSyncResultDto,
  CloudSyncStatusDto,
  ComposePromptRequestDto,
  ComposedPromptDto,
  ComposerAttachmentItem,
  ComposerContextInputDto,
  ComposerDraftConfigDto,
  ComposerQuoteInputDto,
  ConditionalTimerRecordDto,
  ConnectedHostSummaryDto,
  ContextOccupancyBreakdownDto,
  ControlGoalRunRequestDto,
  ControlOperationStatusDto,
  ConversationSearchHitDto,
  CreateSchedulePayloadDto,
  CreateSessionRequestDto,
  CreateWorkspaceEntryRequestDto,
  CreateWorkspaceV2RequestDto,
  DagStepSpecDto,
  DeleteWorkspaceEntryRequestDto,
  DiffFileDto,
  DiffLineDto,
  ExecuteWorktreeHandoffRequestDto,
  ExportOptionsDto,
  ExportedTranscriptDto,
  ExternalMcpServerRecordDto,
  FleetOverviewDto,
  FleetSidebarDto,
  ForkAgentRequestDto,
  ForkAgentResultDto,
  GitCommitResultDto,
  GitConflictEntryDto,
  GitCreatePrResultDto,
  GitDiscardFilesRequestDto,
  GitGeneratedCommitMessageDto,
  GitPrStatusDto,
  GitPushRequestDto,
  GitPushResultDto,
  GitRebaseStatusDto,
  GitReviewDto,
  GitStashEntryDto,
  GitStatusSnapshotDto,
  GoalRunRecordDto,
  GuardianPolicyConfigDto,
  HighlightWorkspaceCodeRequestDto,
  HighlightedCodeDto,
  HostCardDto,
  HostDetailDto,
  InlineMentionRegistration,
  InstalledPluginDto,
  LaunchpadProjectDto,
  ManagedSkillRecordDto,
  MentionCandidateDto,
  MentionRankRequestDto,
  ModelOptionDto,
  ModelSelectionRequestDto,
  MonitorWatchRecordDto,
  OrbitMeshPeerRow,
  OrbitProjectDirectoryGroupInput,
  OrbitScopedActionOutcome,
  OrbitWorkspaceBoardDraft,
  PendingPlanApprovalDto,
  PendingPermissionSummaryDto,
  PermissionRuleRecordDto,
  PersistedContextItemDto,
  PersistedDiffQuoteDto,
  PersistedInlineMentionDto,
  PersonalAgentActivityEntryDto,
  PersonalAgentBriefingDto,
  PersonalRouterConfigDto,
  PreviewWorktreeHandoffRequestDto,
  ProjectMemoryItemDto,
  PromptBadgeDto,
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ProviderSubagentDescriptorDto,
  PushPreferencesDto,
  PushPreferenceField,
  QueuedPromptDto,
  QueuedPromptItem,
  QuotedDiffSnippet,
  MediaUrlDto,
  PrimaryRouterSelectionDto,
  ReadWorkspaceFileRequestDto,
  RegisterPushDeviceRequestDto,
  RenameWorkspaceEntryRequestDto,
  RenderDiagramRequestDto,
  RenderDiagramViewDto,
  ResolvedModelSelectionDto,
  RewindAgentResultDto,
  RewindPreviewDto,
  RichBlockDto,
  RouterHostCapabilitiesDto,
  RouterRecommendationDto,
  RouterStatusSnapshotDto,
  SandboxPolicyDto,
  ScheduleRunRecordDto,
  ScheduleSpecDto,
  SearchMessagesRequestDto,
  SearchMessagesResponseDto,
  SendPromptWithBehaviorRequestDto,
  SessionBackgroundTaskDto,
  SessionPlanStepDto,
  SessionSubagentEntryDto,
  SessionUsageDto,
  SidebarProjectGroupDto,
  SlashCommandDto,
  SpawnWorkspacePeerRequestDto,
  StagedAttachmentDto,
  StartDagWorkflowRequestDto,
  StartGoalRunRequestDto,
  StartMonitorWatchRequestDto,
  StopMonitorWatchRequestDto,
  StageTurnDto,
  SyncComposerDraftRequestDto,
  SyncedComposerDraftDto,
  TaskRoutingPolicySnapshotDto,
  TerminalRowDto,
  TerminalScreenDeltaDto,
  TerminalScreenDto,
  ThreadPrefSeedDto,
  TimelineItemDto,
  TimerConditionDto,
  ToolStepDescriptorDto,
  UpdateAgentRequestDto,
  UpdateGoalRunRequestDto,
  UpdateWorkspaceBoardCasRequestDto,
  UpsertPermissionRuleInputDto,
  UsageInsightsSnapshotDto,
  WorkflowRunRecordDto,
  WorkspaceBoardCasResultDto,
  WorkspaceBoardSnapshotDto,
  WorkspaceDto,
  WorkspaceEventRecordDto,
  WorkspaceFileViewDto,
  inferMediaModalityFromPath,
  WorkspaceFileWriteResultDto,
  WorkspaceScriptInfoDto,
  WorktreeHandoffOutcomeDto,
  WorktreeHandoffPreviewDto,
  WriteWorkspaceFileRequestDto,
  basenameOfPath,
  clipCodeForSyncHighlightPreview,
  cwdPathsEquivalent,
  formatEffortLabel,
  formatModeLabel,
  gitStatusMayHaveDiffForSlot,
  hasBoardCasConflict,
  isHostConnectionOnline,
  isSubagentSettledStatus,
  isWorkspaceFileEditable,
  modelSupportsFastMode,
  nonBlankPath,
  resolveScopedCwd,
  normalizeAbsoluteCwd,
  normalizeModeSlug,
  normalizeStepDisplayMode,
  normalizeWorkspaceRelPath,
  parseProviderSubagentTimelineJson,
  parseRfc3339Ms,
  resolveAuthoritativeProjectWorkspaces,
  resolveSubagentActualHostId,
  resolveSubagentDirectParentAgentId,
  resolveSubagentDirectParentHostId,
  shouldConnectHostOnRefresh,
  OrbitCrossHostFileTarget,
  OrbitHostRootEntry,
  StepDisplayMode,
  resolveUniqueCrossHostFileTarget,
  stepDisplayModeCoalesces
} from './OrbitTypes';
import {
  evictMapByHost,
  evictSetByHost,
  trimMapRetainingKey
} from './stores/OrbitStoreCacheEviction';
import {
  ArchivedSessionDeleteTarget,
  ArchivedSessionEntryDto,
  ComposedPromptWithActionsDto,
  ComposerDraftExtras,
  DraftModelSelection,
  EMPTY_BACKGROUND_TASKS,
  EMPTY_DIFF_FILES,
  EMPTY_PLAN_STEPS,
  EMPTY_STAGE_ROWS,
  EMPTY_STAGE_ROWS_DATA_SOURCE,
  EMPTY_STAGE_TURNS,
  EMPTY_SUBAGENTS,
  EMPTY_TIMELINE_MODELS,
  FrozenAttachmentScope,
  OrbitGitDiffModeState,
  OrbitHydratedRootResult,
  OrbitScopedAutomationsData,
  OrbitScopedBoardData,
  OrbitScopedBoardSaveOutcome,
  OrbitScopedGitCollabData,
  OrbitScopedSideQuestionState,
  OrbitSideQuestionEntryItem,
  OrbitSubagentBatchArchiveOutcome,
  OrbitWorkspaceFileWriteOutcome,
  OrbitWorktreeHandoffContext,
  PendingIdleDraftSnapshot,
  agentCardsEquivalent
} from './stores/OrbitStoreContracts';
import { OrbitLiveClockController } from './stores/OrbitLiveClockController';
import {
  OrbitVoiceDictationController,
  OrbitVoiceDictationHost
} from './stores/OrbitVoiceDictationController';
import {
  OrbitSideQuestionHost,
  OrbitSideQuestionStore
} from './stores/OrbitSideQuestionStore';
import {
  LocalModelTriggerSelection,
  resolveActiveModelSpec,
  resolveLocalModelTriggerSelection,
  resolveLocalSupportedEffort,
  sanitizeModelSlugForProvider,
  stripAgyEffortSuffix
} from '../components/composer/ModelPickerLogic';
import {
  OrbitSettingsExtensionsHost,
  OrbitSettingsExtensionsService
} from './stores/OrbitSettingsExtensionsService';
import {
  OrbitCloudSyncAndPushHost,
  OrbitCloudSyncAndPushStore
} from './stores/OrbitCloudSyncAndPushStore';
import {
  OrbitGitReviewHost,
  OrbitGitReviewStore
} from './stores/OrbitGitReviewStore';
import {
  OrbitWorkspaceToolsHost,
  OrbitWorkspaceToolsStore
} from './stores/OrbitWorkspaceToolsStore';
import {
  OrbitAutomationsHost,
  OrbitAutomationsStore
} from './stores/OrbitAutomationsStore';
import {
  OrbitSubagentCrewHost,
  OrbitSubagentCrewStore
} from './stores/OrbitSubagentCrewStore';
import {
  LIGHT_PALETTE,
  OrbitThemePalette,
  OrbitTokens,
  resolveOrbitPalette
} from '../theme/OrbitTokens';
import { OrbitDiagramSvgCache } from '../components/stage/DiagramSvgCache';
import { trimDiagramMemCache } from '../components/stage/DiagramBlockView';
import { releaseAuroraTextureAtlas } from '../components/composer/OrbitEffortSlider';
import { clearTableMetricsFallbackCache } from '../components/stage/RichMarkdownTableLayout';
import { clearStyledTextCaches } from '../components/stage/OrbitStyledTextCache';
import {
  buildDiagramLightboxHtml,
  buildMathLightboxHtml
} from '../components/stage/OrbitLightboxHtml';
import {
  ActiveTurnSendBehavior,
  ServerQueueItemSyncState,
  buildCrossDeviceUniqueQueueId,
  generateRandomHexNonce,
  isAgentBackgroundWaiting,
  isAgentForegroundRunning,
  reconcileServerQueueMirrorItem,
  resolvePromptDispatchMode,
  rollbackQueueOrderPreservingNewItems,
  shouldShowLocalQueueMirrorItem
} from '../components/composer/ComposerDispatchLogic';
import {
  GoalReadStartSnapshot,
  PendingServerGoalCandidate,
  addDismissedGoalId,
  applyPendingServerGoalOnWriteFailure,
  mergeGoalRunsPreservingNewerWrites,
  selectSessionGoalRun
} from '../components/composer/ComposerGoalShelfModel';
import { QuestionDraftCoordinator } from '../components/stage/DecisionDockLogic';
import { isAgentCardForegroundRunning } from '../components/stage/StageActivityWaveLogic';
import { mapProviderSubagentStatus } from './OrbitAgentDisplayModel';
import { OrbitCoreBridge } from './OrbitCoreBridge';
import { OrbitVoiceErrorKey, OrbitVoiceInputController } from './OrbitVoiceInput';
import { orbitLogInfo, orbitLogWarn } from './OrbitLogger';
import {
  OrbitHostDefaultAgentPrefs,
  OrbitKeyValuePrefsBackend,
  OrbitPreferencesStore
} from './OrbitPreferences';
import { OrbitPerfProbe } from './OrbitPerfProbe';
import {
  OrbitEventFlushHandler,
  OrbitEventFrameScheduler,
  isStageScopeVisibleForEvent
} from './OrbitEventFrameScheduler';
import {
  orbitApplyAppColorMode,
  orbitApplyWindowSystemBars,
  orbitBindThemeApplicationContext,
  orbitNormalizeThemeMode,
  orbitSetThemeModePreference
} from './OrbitWindowTheme';
import {
  OrbitStageDeltaAppliedCallback,
  OrbitStageSession,
  OrbitStageStore,
  resolveStageTailLimit
} from './stores/OrbitStageStore';
import {
  OrbitStageTurnModel,
  OrbitTimelineItemModel,
  invalidateStageResourceCache,
  setStageResourceResolver
} from './viewmodels/OrbitStageModels';
import { OrbitStageRow, OrbitStageRowsDataSource } from './viewmodels/OrbitStageRows';
import { OrbitFleetStore, projectHiddenScopeKey } from './stores/OrbitFleetStore';
import {
  OrbitBriefingAppliedCallback,
  OrbitPersonalAgentStore,
  OrbitPersonalAgentVisitStorage
} from './stores/OrbitPersonalAgentStore';
import {
  OrbitComposerStore,
  OrbitComposerToastSink,
  composerDraftScopeKey
} from './stores/OrbitComposerStore';
import {
  OrbitAgentParentEdge,
  OrbitAgentParentLookup,
  OrbitOpenSidePanelTabOptions,
  OrbitSidePanelKind,
  OrbitSidePanelStore,
  OrbitSidePanelTab,
  OrbitSidePanelVisibilityListener,
  canonicalCwdToolTabId,
  canonicalFileTabId,
  canonicalManagedSubagentTabId,
  canonicalPeerTabId,
  canonicalProviderSubagentTabId,
  canonicalSideQuestionTabId,
  encodeSidePanelKeyTuple
} from './stores/OrbitSidePanelStore';
import {
  OrbitBreakpoint,
  OrbitModalRoute,
  OrbitShellStore
} from './stores/OrbitShellStore';
import {
  DeepLinkAgentValidation,
  parseOrbitOpenDeepLink,
  resolveDeepLinkPostNavigationAction,
  validateDeepLinkAgentInDetail
} from './OrbitDeepLink';
import { buildDecisionFocusTarget } from './OrbitDecisionFocusModel';
import {
  gitTargetPathsEqual,
  isGitCollabResponseCurrent,
  shouldApplyGitDiffForTarget
} from './OrbitDiffInspectorModel';
import {
  DEFAULT_LOCAL_NOTIFICATION_COPY,
  LocalNotificationCopyStrings,
  NotificationVisibilityContext,
  OrbitLocalNotificationPayload,
  OrbitNotificationEngine,
  clonePushPreferences,
  defaultPushPreferences
} from './OrbitNotificationEngine';
import {
  BatchApprovalHostOutcome,
  FrozenBatchApprovalTarget,
  aggregateBatchApprovalOutcomes,
  classifyBatchApprovalFeedback,
  intersectFrozenBatchTargets,
  normalizePersonalRouterConfig,
  parseBatchApprovalHostResponse,
  reconcileBriefingPresentationOnResize,
  resolvePaIdentityArrivalPresentation,
  resolvePaSessionSelectPresentation,
  snapshotBatchApprovalTargets
} from '../components/personal-agent/PersonalAgentBriefingModel';
import {
  OrbitHapticPreset,
  applyNativeAppLanguage,
  checkHarmonyNotificationEnabled,
  normalizeOrbitAppLanguage,
  publishOrbitDeepLinkNotification,
  readAuthorizedClipboardImagePngAsync,
  readAuthorizedClipboardText,
  readUriBytesAsync,
  registerHarmonyPushToken,
  requestHarmonyNotificationPermission,
  scanPairingQrCode,
  setHarmonyAppBadgeNumber,
  triggerNativeHaptic,
  unlinkTempClipboardPreview,
  writeClipboardText
} from './OrbitDeviceBridge';

export {
  ArchivedSessionDeleteTarget,
  ArchivedSessionEntryDto,
  FrozenAttachmentScope,
  OrbitGitDiffModeState,
  OrbitHydratedRootResult,
  OrbitScopedAutomationsData,
  OrbitScopedBoardData,
  OrbitScopedBoardSaveOutcome,
  OrbitScopedGitCollabData,
  OrbitScopedSideQuestionState,
  OrbitSideQuestionEntryItem,
  OrbitSubagentBatchArchiveOutcome,
  OrbitWorkspaceFileWriteOutcome,
  OrbitWorktreeHandoffContext
};

class OrbitStoreParentLookupAdapter implements OrbitAgentParentLookup {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  hasCachedHostDetail(hostId: string): boolean {
    const clean = hostId.trim();
    return clean.length > 0 && this.owner.fleetStore.getCachedHostDetail(clean) !== null;
  }

  hasAgentCard(hostId: string, agentId: string): boolean {
    const detail = this.owner.fleetStore.getCachedHostDetail(hostId);
    if (detail === null) {
      return false;
    }
    for (let i = 0; i < detail.agents.length; i++) {
      if (detail.agents[i].agent_id === agentId) {
        return true;
      }
    }
    return false;
  }

  getParentEdge(hostId: string, agentId: string): OrbitAgentParentEdge | null {
    // Pure cache read (no sync N-API in lookup path); preserves cross-host `parent_host_id`.
    const detail = this.owner.fleetStore.getCachedHostDetail(hostId);
    if (detail === null) {
      return null;
    }
    for (let i = 0; i < detail.agents.length; i++) {
      const ag = detail.agents[i];
      if (ag.agent_id === agentId) {
        const archived = (
          ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0
        ) || ag.status.state === 'closed';
        const resolvedParentHost = (
          ag.parent_host_id !== undefined &&
          ag.parent_host_id !== null &&
          ag.parent_host_id.trim().length > 0
        )
          ? ag.parent_host_id.trim()
          : hostId;
        return {
          parentHostId: resolvedParentHost,
          parentAgentId: ag.parent_agent_id,
          archived: archived
        };
      }
    }
    return null;
  }
}

class OrbitStoreSidePanelVisibilityAdapter implements OrbitSidePanelVisibilityListener {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  onSidePanelVisibilityChanged(isOpen: boolean): void {
    this.owner.shellStore.onSidePanelOpenChanged(isOpen);
    this.owner.syncLiveClockState();
  }

  onSidePanelTabClosed(_scopeKey: string, closedTab: OrbitSidePanelTab): void {
    if (closedTab.kind === 'review') {
      this.owner.releaseGitDiffTrackerIfUnused(closedTab.hostId, closedTab.cwd, closedTab.path);
    }
  }
}

class OrbitStoreEventFlushAdapter implements OrbitEventFlushHandler {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  getSelectedHostId(): string {
    return this.owner.fleetStore.selectedHostId;
  }

  isStageScopeVisible(hostId: string, agentId: string): boolean {
    if (hostId.length === 0 || agentId.length === 0) {
      return false;
    }
    if (
      isStageScopeVisibleForEvent(
        this.owner.isInBackgroundMode(),
        this.owner.isNewSessionDraft,
        this.owner.fleetStore.selectedHostId,
        this.owner.selectedAgentId,
        hostId,
        agentId
      )
    ) {
      return true;
    }
    if (!this.owner.isInBackgroundMode() && this.owner.isSidePanelActuallyVisible()) {
      const cleanHost = hostId.trim();
      const cleanAgent = agentId.trim();
      const tab = this.owner.sidePanelStore.activeTab;
      if (tab !== null && (tab.kind === 'subagent' || tab.kind === 'peer')) {
        const tabHost = tab.hostId.trim();
        const tabAgent = tab.agentId !== null ? tab.agentId.trim() : '';
        const tabChild = (tab.childAgentId !== undefined && tab.childAgentId !== null)
          ? tab.childAgentId.trim()
          : '';
        if (tabHost === cleanHost && (tabAgent === cleanAgent || tabChild === cleanAgent)) {
          return true;
        }
        // Provider-native subagent timelines refresh when their direct parent receives timeline updates.
        const hasProviderId = (
          tab.providerSubagentId !== undefined &&
          tab.providerSubagentId !== null &&
          tab.providerSubagentId.trim().length > 0
        );
        if (hasProviderId) {
          const directParentHost = (
            tab.directParentHostId !== undefined &&
            tab.directParentHostId !== null &&
            tab.directParentHostId.trim().length > 0
          )
            ? tab.directParentHostId.trim()
            : ((tab.parentHostId !== null && tab.parentHostId.trim().length > 0)
              ? tab.parentHostId.trim()
              : tabHost);
          const directParentAgent = (
            tab.directParentAgentId !== undefined &&
            tab.directParentAgentId !== null &&
            tab.directParentAgentId.trim().length > 0
          )
            ? tab.directParentAgentId.trim()
            : ((tab.parentAgentId !== undefined && tab.parentAgentId !== null)
              ? tab.parentAgentId.trim()
              : '');
          if (directParentHost === cleanHost && directParentAgent === cleanAgent) {
            return true;
          }
        }
      }
    }
    return false;
  }

  isGitScopeVisible(hostId: string, cwd: string): boolean {
    return (
      this.owner.isReviewScopeVisible(hostId, cwd) ||
      this.owner.isFilesScopeVisible(hostId, cwd)
    );
  }

  isTerminalScopeVisible(hostId: string, slot: number): boolean {
    if (!this.owner.isSidePanelActuallyVisible() || hostId.length === 0) {
      return false;
    }
    const tab = this.owner.sidePanelStore.activeTab;
    if (tab === null || tab.kind !== 'terminal' || tab.hostId !== hostId) {
      return false;
    }
    const tabSlot = (tab.terminalSlot !== undefined && tab.terminalSlot !== null && tab.terminalSlot > 0)
      ? tab.terminalSlot
      : 1;
    return slot === tabSlot;
  }

  onFleetDirty(): void {
    this.owner.handleSchedulerFleetDirty();
  }

  onBriefingDirty(): void {
    this.owner.handleSchedulerBriefingDirty();
  }

  onSelectedHostDirty(hostId: string): void {
    this.owner.handleSchedulerSelectedHostDirty(hostId);
  }

  onBackgroundHostDirty(hostId: string): void {
    this.owner.handleSchedulerBackgroundHostDirty(hostId);
  }

  onVisibleTimelineDirty(hostId: string, agentId: string): void {
    this.owner.handleSchedulerVisibleTimelineDirty(hostId, agentId);
  }

  onBackgroundTimelineDirty(hostId: string, agentId: string): void {
    this.owner.handleSchedulerBackgroundTimelineDirty(hostId, agentId);
  }

  onVisibleGitDirty(hostId: string, cwd: string): void {
    this.owner.handleSchedulerVisibleGitDirty(hostId, cwd);
  }

  onBackgroundGitDirty(hostId: string, cwd: string): void {
    this.owner.handleSchedulerBackgroundGitDirty(hostId, cwd);
  }

  onVisibleTerminalDirty(hostId: string, slot: number): void {
    this.owner.handleSchedulerVisibleTerminalDirty(hostId, slot);
  }

  onComposerDraftDirty(hostId: string, scopeKey: string): void {
    this.owner.handleSchedulerComposerDraftDirty(hostId, scopeKey);
  }

  onUiPreferencesDirty(): void {
    this.owner.handleSchedulerUiPreferencesDirty();
  }

  onResync(): void {
    this.owner.handleSchedulerResync();
  }
}

class OrbitStoreStageDeltaAdapter implements OrbitStageDeltaAppliedCallback {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  onDeltaApplied(
    session: OrbitStageSession,
    delta: AgentStageDeltaDto,
    startedConfigWriteSeq?: number
  ): void {
    this.owner.handleStageDeltaAppliedFromStore(session, delta, startedConfigWriteSeq);
  }

  getAgentConfigWriteSeq(hostId: string, agentId: string): number {
    return this.owner.getAgentConfigWriteSeqForScope(hostId, agentId);
  }
}

class OrbitStoreComposerToastAdapter implements OrbitComposerToastSink {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  onDraftToast(message: string, isError: boolean): void {
    this.owner.showToast(message, isError);
  }

  onDraftTruncated(): void {
    this.owner.showToastResource($r('app.string.composer_draft_truncated_toast'), false);
  }
}

class OrbitStoreBriefingAppliedAdapter implements OrbitBriefingAppliedCallback {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  onBriefingApplied(briefing: PersonalAgentBriefingDto): void {
    this.owner.handleBriefingApplied(briefing);
  }
}

class OrbitStorePaVisitStorageAdapter implements OrbitPersonalAgentVisitStorage {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  getLastVisitMs(hostId: string, agentId: string): number {
    return this.owner.readPersistedPersonalAgentVisitMs(hostId, agentId);
  }

  setLastVisitMs(hostId: string, agentId: string, tsMs: number): void {
    this.owner.writePersistedPersonalAgentVisitMs(hostId, agentId, tsMs);
  }
}

class OrbitStoreVoiceDictationHostAdapter implements OrbitVoiceDictationHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getSelectedHostId(): string { return this.owner.selectedHostId; }
  getSelectedAgentId(): string { return this.owner.selectedAgentId; }
  getActiveDraftScopeKey(): string { return this.owner.activeComposerDraftScopeKey(); }
  appendTranscriptToComposer(text: string): void { this.owner.appendVoiceTranscriptToComposer(text); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
  showToastResource(res: Resource, isError: boolean, detail?: string): void { this.owner.showToastResource(res, isError, detail); }
}

class OrbitStoreSideQuestionHostAdapter implements OrbitSideQuestionHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  getSidePanelStore(): OrbitSidePanelStore { return this.owner.sidePanelStore; }
  getAppCacheDir(): string { return this.owner.getAppCacheDir(); }
  getSelectedHostId(): string { return this.owner.selectedHostId; }
  getSelectedAgentId(): string { return this.owner.selectedAgentId; }
  isNewSessionDraft(): boolean { return this.owner.isNewSessionDraft; }
  getActiveCwd(): string { return this.owner.activeCwd; }
  getComposerProvider(): string { return this.owner.composerProvider; }
  getComposerModel(): string { return this.owner.composerModel; }
  getComposerEffort(): string { return this.owner.composerEffort; }
  getComposerFastMode(): boolean { return this.owner.composerFastMode; }
  getHosts(): HostCardDto[] { return this.owner.hosts; }
  getHostRemovalEpoch(hostId: string): number { return this.owner.getHostRemovalEpoch(hostId); }
  resolveCurrentScopeTuple(): [string, string | null, string] { return this.owner.resolveCurrentSideQuestionScopeTuple(); }
  resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null] { return this.owner.resolveModelSnapshotForScope(hostId, agentId); }
  resolveExecutionDefaultsForScope(hostId: string, agentId: string | null): [string, string | null, string, boolean] { return this.owner.resolveExecutionDefaultsForScope(hostId, agentId); }
  resolveModelSelectionForHost(
    hostId: string,
    provider: string,
    desiredModel: string,
    desiredEffort: string,
    agentId?: string | null
  ): ResolvedModelSelectionDto | null {
    if (provider.trim().toLowerCase() === 'acp') {
      return this.owner.resolveAcpModelSelectionForHost(hostId, agentId ?? null, desiredModel, desiredEffort);
    }
    return this.owner.resolveModelSelectionFromCore(provider, desiredModel, desiredEffort, hostId);
  }
  providerModelSupportsFastModeForHost(hostId: string, provider: string, modelId: string): boolean { return this.owner.providerModelSupportsFastMode(provider, modelId, hostId); }
  reloadHostAfterPromote(hostId: string): void { this.owner.reloadHost(hostId); }
  selectAgentAfterPromote(agentId: string): void { this.owner.selectAgent(agentId); }
  showToast(message: string, isError: boolean): void { this.owner.showToast(message, isError); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
}

class OrbitStoreSettingsExtHostAdapter implements OrbitSettingsExtensionsHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  reloadFleetAfterMutation(): void { this.owner.reloadFleet(); }
  reloadHostAfterMutationAsync(hostId: string): Promise<void> { return this.owner.reloadHostAndApplyAsync(hostId); }
}

class OrbitStoreCloudSyncHostAdapter implements OrbitCloudSyncAndPushHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  getPrefsStore(): OrbitPreferencesStore { return this.owner.getPrefsStoreRef(); }
  getHosts(): HostCardDto[] { return this.owner.hosts; }
  getSelectedHostId(): string { return this.owner.selectedHostId; }
  getHostSelectionEpoch(): number { return this.owner.hostSelectionEpoch; }
  isFoldableDevice(): boolean { return this.owner.isFoldableDevice; }
  reloadFleet(): void { this.owner.reloadFleet(); }
  showToast(message: string, isError: boolean): void { this.owner.showToast(message, isError); }
  showToastResource(res: Resource, isError: boolean, detail?: string): void { this.owner.showToastResource(res, isError, detail); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
  copyToClipboard(text: string, message?: string): void { this.owner.copyToClipboard(text, message); }
  onCloudSyncStatusChanged(status: CloudSyncStatusDto | null): void { this.owner.syncCloudSyncStatusFromStore(status); }
}

class OrbitStoreGitReviewHostAdapter implements OrbitGitReviewHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  getSelectedHostId(): string { return this.owner.selectedHostId; }
  getActiveCwd(): string { return this.owner.activeCwd; }
  isSidePanelActuallyVisible(): boolean { return this.owner.isSidePanelActuallyVisible(); }
  getSidePanelStore(): OrbitSidePanelStore { return this.owner.sidePanelStore; }
  bumpPanelDataRevision(): void { this.owner.bumpPanelDataRevisionFromStore(); }
  onGitPanelRevisionBumped(rev: number): void { this.owner.syncGitPanelRevisionFromStore(rev); }
  onGitStatusSynced(status: GitStatusSnapshotDto | null): void { this.owner.syncGitStatusFromStore(status); }
  showToast(message: string, isError: boolean): void { this.owner.showToast(message, isError); }
  showToastResource(res: Resource, isError: boolean, detail?: string): void { this.owner.showToastResource(res, isError, detail); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
}

class OrbitStoreWorkspaceToolsHostAdapter implements OrbitWorkspaceToolsHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  getFleetStore(): OrbitFleetStore { return this.owner.fleetStore; }
  getShellStore(): OrbitShellStore { return this.owner.shellStore; }
  getSelectedHostId(): string { return this.owner.selectedHostId; }
  getActiveCwd(): string { return this.owner.activeCwd; }
  getCurrentAgent(): AgentCardDto | null { return this.owner.currentAgent; }
  getComposerProvider(): string { return this.owner.composerProvider; }
  getScopedHostDetail(hostId: string): HostDetailDto | null { return this.owner.getScopedHostDetail(hostId); }
  ensureScopedHostDetailAsync(hostId: string): void { this.owner.ensureScopedHostDetailAsync(hostId); }
  reloadHostAsync(hostId: string): void { this.owner.reloadHostAsync(hostId); }
  resolveInheritedNonPlanMode(): string { return this.owner.resolveInheritedNonPlanMode(); }
  bumpGitPanelRevision(): void { this.owner.bumpGitPanelRevisionFromStore(); }
  bumpTerminalPanelRevision(): void { this.owner.bumpTerminalPanelRevisionFromStore(); }
  bumpPanelDataRevision(): void { this.owner.bumpPanelDataRevisionFromStore(); }
  attachFileBadge(relPath: string): void { this.owner.attachFileBadge(relPath); }
  appendQuotedSnippet(snippet: QuotedDiffSnippet): void { this.owner.appendQuotedSnippetToComposer(snippet); }
  showToast(message: string, isError: boolean): void { this.owner.showToast(message, isError); }
  showToastResource(res: Resource, isError: boolean, detail?: string): void { this.owner.showToastResource(res, isError, detail); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
}

class OrbitStoreAutomationsHostAdapter implements OrbitAutomationsHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  getScopedHostDetail(hostId: string): HostDetailDto | null { return this.owner.getScopedHostDetail(hostId); }
  ensureScopedHostDetailAsync(hostId: string): void { this.owner.ensureScopedHostDetailAsync(hostId); }
  reloadHostAsync(hostId: string, force?: boolean): void { this.owner.reloadHostAsync(hostId, force); }
  resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null] { return this.owner.resolveModelSnapshotForScope(hostId, agentId); }
  resolveInheritedNonPlanMode(): string { return this.owner.resolveInheritedNonPlanMode(); }
  showToast(message: string, isError: boolean): void { this.owner.showToast(message, isError); }
  showToastResource(res: Resource, isError: boolean, detail?: string): void { this.owner.showToastResource(res, isError, detail); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
  onAutomationSubmitRevisionBumped(rev: number): void { this.owner.syncAutomationSubmitRevisionFromStore(rev); }
}

class OrbitStoreSubagentCrewHostAdapter implements OrbitSubagentCrewHost {
  private readonly owner: OrbitHarmonyStore;
  constructor(owner: OrbitHarmonyStore) { this.owner = owner; }
  getBridge(): OrbitCoreBridge | null { return this.owner.getBridgeRef(); }
  getFleetStore(): OrbitFleetStore { return this.owner.fleetStore; }
  getStageStore(): OrbitStageStore { return this.owner.stageStore; }
  getSidePanelStore(): OrbitSidePanelStore { return this.owner.sidePanelStore; }
  getShellStore(): OrbitShellStore { return this.owner.shellStore; }
  getSelectedHostId(): string { return this.owner.selectedHostId; }
  getSelectedAgentId(): string { return this.owner.selectedAgentId; }
  getCurrentAgent(): AgentCardDto | null { return this.owner.currentAgent; }
  isNewSessionDraft(): boolean { return this.owner.isNewSessionDraft; }
  isAppInBackground(): boolean { return this.owner.isAppInBackground; }
  isNetworkOffline(): boolean { return this.owner.isNetworkOffline; }
  getProviderSubagentRevision(): number { return this.owner.providerSubagentRevision; }
  stageTailLimit(): number { return this.owner.stageTailLimit(); }
  findAgentCardOnHost(hostId: string, agentId: string): AgentCardDto | null { return this.owner.findAgentCardOnHost(hostId, agentId); }
  getScopedHostDetail(hostId: string): HostDetailDto | null { return this.owner.getScopedHostDetail(hostId); }
  reloadHostAsync(hostId: string): void { this.owner.reloadHostAsync(hostId); }
  refreshSidebarAsync(): void { this.owner.refreshSidebarAsync(); }
  bumpPanelDataRevision(): void { this.owner.bumpPanelDataRevisionFromStore(); }
  showToast(message: string, isError: boolean): void { this.owner.showToast(message, isError); }
  triggerHapticPreset(preset: OrbitHapticPreset): void { this.owner.triggerHapticPreset(preset); }
}

@ObservedV2
export class OrbitHarmonyStore {
  private static instance: OrbitHarmonyStore | null = null;
  private bridge: OrbitCoreBridge | null = null;
  private abilityContext: common.Context | undefined = undefined;
  @Trace public isAppInBackground: boolean = false;
  private notificationSeq: number = 1000;
  private readonly notificationEngine: OrbitNotificationEngine = new OrbitNotificationEngine();
  private routerDiscoveryInFlight: Promise<void> | null = null;
  private prefsStore: OrbitPreferencesStore = new OrbitPreferencesStore();
  private pendingDeepLink: string = '';
  private pendingDeepLinkEventKind: string = '';
  private pendingDeepLinkNavSeq: number = 0;
  private pendingDeepLinkRequestId: string = '';
  private pendingDeepLinkSeq: number = 0;
  private pendingOpenHostId: string = '';
  private pendingOpenAgentId: string = '';
  private pendingOpenEventKind: string = '';
  private pendingOpenNavSeq: number = 0;
  private pendingOpenRequestId: string = '';
  private pendingOpenSeq: number = 0;
  private pendingAgentValidationHostId: string = '';
  private pendingAgentValidationAgentId: string = '';
  private pendingAgentValidationEventKind: string = '';
  private pendingAgentValidationRequestId: string = '';
  private pendingAgentValidationSeq: number = 0;
  private pendingAgentValidationNavSeq: number = 0;
  private pendingReplayHostId: string = '';
  private pendingReplayAgentId: string = '';
  private pendingReplayFramesJson: string = '';
  private replayFinishTimerId: number = -1;
  private pullRefreshSettleTimerId: number = -1;
  private gitDirty: boolean = false;
  private gitCollabRequestSeq: number = 0;
  private briefingDismissedByUserForPaKey: string = '';
  private automationsRefreshSeq: number = 0;
  private sideQuestionGen: number = 0;
  private readonly lastMarkedSeenSeqByScope: Map<string, number> = new Map<string, number>();

  // Domain Stores (composition root)
  public readonly stageStore: OrbitStageStore = new OrbitStageStore();
  public readonly fleetStore: OrbitFleetStore = new OrbitFleetStore();
  public readonly personalAgentStore: OrbitPersonalAgentStore = new OrbitPersonalAgentStore();
  public readonly composerStore: OrbitComposerStore = new OrbitComposerStore();
  public readonly sidePanelStore: OrbitSidePanelStore = new OrbitSidePanelStore();
  public readonly shellStore: OrbitShellStore = new OrbitShellStore();
  public readonly liveClock: OrbitLiveClockController = new OrbitLiveClockController();
  public readonly voiceDictation: OrbitVoiceDictationController;
  public readonly sideQuestionStore: OrbitSideQuestionStore;
  public readonly settingsExtService: OrbitSettingsExtensionsService;
  public readonly cloudSyncStore: OrbitCloudSyncAndPushStore;
  public readonly gitReviewStore: OrbitGitReviewStore;
  public readonly workspaceToolsStore: OrbitWorkspaceToolsStore;
  public readonly automationsStore: OrbitAutomationsStore;
  public readonly subagentCrewStore: OrbitSubagentCrewStore;
  public readonly eventScheduler: OrbitEventFrameScheduler;

  @Trace public isNewSessionDraft: boolean = false;
  @Trace public isNetworkOffline: boolean = false;
  @Trace public directoryBrowserHostId: string = '';
  @Trace public keyProtectionMode: string = 'huks_hardware';
  @Trace public showGlobalOverview: boolean = false;
  @Trace public showPersonalAgentSetup: boolean = false;
  @Trace public briefingViewingOpen: boolean = false;
  @Trace public showBriefingPanel: boolean = true;
  @Trace public showBriefingSheet: boolean = false;
  @Trace public decisionFocusRevision: number = 0;
  @Trace public pendingFocusDecisionHostId: string = '';
  @Trace public pendingFocusDecisionAgentId: string = '';
  @Trace public pendingFocusDecisionEventKind: string = '';
  @Trace public pendingFocusDecisionRequestId: string = '';
  @Trace public pendingFocusDecisionSeq: number = 0;
  @Trace public panelDataRevision: number = 0;
  @Trace public gitPanelRevision: number = 0;
  @Trace public terminalPanelRevision: number = 0;
  @Trace public providerSubagentRevision: number = 0;
  @Trace public providerSubagentResyncRevision: number = 0;
  @Trace public automationSubmitRevision: number = 0;
  private navigationSeq: number = 0;
  private inFlightAgentHydrationNavSeq: number = 0;
  private readonly createdOptimisticAgentKeys: Set<string> = new Set<string>();
  private draftSelectionByProvider: Map<string, DraftModelSelection> = new Map<string, DraftModelSelection>();
  private hasUserCustomizedDraftModel: boolean = false;
  private cachedLocalNotificationCopy: LocalNotificationCopyStrings | null = null;
  private readonly effortDescriptionCache: Map<string, string> = new Map<string, string>();
  private readonly modelSelectionCache: Map<string, ResolvedModelSelectionDto> = new Map<string, ResolvedModelSelectionDto>();
  private composerDraftPublishTimerId: number = -1;
  private pendingComposerDraftHostId: string = '';
  private pendingComposerDraftAgentId: string = '';
  private pendingComposerDraftText: string = '';
  private pendingSeenMarkTimerId: number = -1;
  private pendingSeenMarkHostId: string = '';
  private pendingSeenMarkAgentId: string = '';
  private pendingSeenMarkSeq: number = -1;
  private pendingWorkspaceFilesFetchScope: string = '';
  private hostDefaultPrefsByHost: Map<string, OrbitHostDefaultAgentPrefs> = new Map<string, OrbitHostDefaultAgentPrefs>();
  @Trace public hostDefaultPrefsRevision: number = 0;

  // Theme & Window Safe Area State
  @Trace public themeMode: string = 'system';
  @Trace public appLanguage: string = 'system';
  @Trace public activeTurnSendBehavior: ActiveTurnSendBehavior = 'queue';
  @Trace public enterToSend: boolean = true;
  @Trace public stepDisplayMode: StepDisplayMode = 'expand_active';
  @Trace public coalesceExploration: boolean = true;
  @Trace public systemIsDark: boolean = false;
  @Trace public palette: OrbitThemePalette = LIGHT_PALETTE;
  private appContext: common.ApplicationContext | null = null;
  @Trace public safeTopVp: number = 0;
  @Trace public safeBottomVp: number = 0;
  @Trace public safeLeftVp: number = 0;
  @Trace public safeRightVp: number = 0;
  @Trace public keyboardHeightVp: number = 0;
  private boundUiContext: UIContext | null = null;
  private lastKeyboardShowAtMs: number = 0;

  // Composer model popover visibility (non-sheet popup anchored to OmniComposer)
  private diffInspectorOpenedByUser: boolean = false;
  @Trace public showModelPickerSheet: boolean = false;
  @Trace public activeSessionUsage: SessionUsageDto | null = null;
  @Trace public inspectedSubagentId: string = '';
  @Trace public inspectedSubagentTitle: string = '';
  @Trace public inspectedSubagentItems: TimelineItemDto[] = [];
  @Trace public terminalRawMode: boolean = true;
  @Trace public inspectedFilePath: string = '';
  @Trace public inspectedFileView: WorkspaceFileViewDto | null = null;
  @Trace public fileExplorerBusy: boolean = false;
  @Trace public gitWriteBusy: boolean = false;
  @Trace public gitPrStatus: GitPrStatusDto | null = null;
  @Trace public gitStashes: GitStashEntryDto[] = [];
  @Trace public gitConflicts: GitConflictEntryDto[] = [];
  @Trace public gitRebaseStatus: GitRebaseStatusDto | null = null;
  @Trace public globalSearchQuery: string = '';
  @Trace public globalSearchHits: ConversationSearchHitDto[] = [];
  @Trace public globalSearchBusy: boolean = false;
  @Trace public globalSearchRemoteQueried: number = 0;
  @Trace public globalSearchRemoteFailed: number = 0;
  public globalSearchScopedAgentId: string = '';
  private globalSearchSeq: number = 0;
  @Trace public scheduleRunsById: Record<string, ScheduleRunRecordDto[]> = {};
  @Trace public collapsedProjectIds: string[] = [];
  @Trace public collapsedWorkspaceIds: string[] = [];
  private applyingUiPreferences: boolean = false;
  @Trace public slashCommands: SlashCommandDto[] = [];
  private baseSlashCommands: SlashCommandDto[] = [];
  private slashCommandsByScope: Map<string, SlashCommandDto[]> = new Map<string, SlashCommandDto[]>();
  private cachedFallbackCatalogs: ProviderModelCatalogDto[] = [];
  private diagramRenderCache: Map<string, RenderDiagramViewDto> = new Map<string, RenderDiagramViewDto>();
  private diagramRenderOrder: string[] = [];
  private pinnedThreadsFilePath: string = '';
  private draftPrefsFilePath: string = '';
  private draftPrefsLoaded: boolean = false;
  private deferredCloudSyncTimerId: number = -1;
  private readonly lastSilentQuotaRefreshMsByHost: Map<string, number> = new Map<string, number>();
  private appCacheDir: string = '';

  // PR-3 Stage & Composer State (Clock, Occupancy, Goal Shelf)
  private static readonly PERMISSION_RESOLVE_TIMEOUT_MS: number = 15_000;
  @Trace public appBackgroundSeq: number = 0;
  @Trace public dismissedGoalIds: string[] = [];
  @Trace public contextOccupancy: ContextOccupancyBreakdownDto | null = null;
  @Trace public contextOccupancyHostId: string = '';
  @Trace public contextOccupancyAgentId: string = '';
  @Trace public contextOccupancyBusy: boolean = false;
  @Trace public contextOccupancyStale: boolean = false;
  @Trace public compactContextBusy: boolean = false;
  @Trace public rewindInFlight: boolean = false;
  @Trace public isForkingSession: boolean = false;
  @Trace public goalControlBusyId: string = '';
  @Trace public resolvingPermissionKeysRevision: number = 0;
  @Trace public composerHasVoiceOrigin: boolean = false;
  private resolvingPermissions: Map<string, string> = new Map<string, string>();
  private resolvingPermissionTimers: Map<string, number> = new Map<string, number>();
  private contextOccupancySeq: number = 0;
  private composerAttachmentGeneration: number = 0;
  private activeStagingCount: number = 0;
  @Trace public draftUseWorktree: boolean = false;
  @Trace public sideQuestionActive: boolean = false;
  @Trace public sideQuestionStreaming: boolean = false;
  @Trace public sideQuestionPrompt: string = '';
  @Trace public sideQuestionAnswer: string = '';
  @Trace public sideQuestionError: string = '';

  // Wave 7 Parity State: Automations, Shared Board, Cloud Sync, Push & Fast Mode
  @Trace public composerFastMode: boolean = false;
  @Trace public schedules: ScheduleSpecDto[] = [];
  @Trace public conditionalTimers: ConditionalTimerRecordDto[] = [];
  @Trace public goalRuns: GoalRunRecordDto[] = [];
  @Trace public monitorWatches: MonitorWatchRecordDto[] = [];
  @Trace public workflowRuns: WorkflowRunRecordDto[] = [];
  @Trace public automationsLoading: boolean = false;
  @Trace public workspaceBoardContent: string = '';
  @Trace public workspaceBoardRevision: number = 0;
  @Trace public workspaceBoardUpdatedBy: string = '';
  @Trace public workspaceBoardPath: string = '';
  @Trace public workspaceEvents: WorkspaceEventRecordDto[] = [];
  @Trace public cloudSyncStatus: CloudSyncStatusDto | null = null;

  // Multi-Host Fleet & Workspace Facade State
  @Trace public nativeAvailable: boolean = false;
  @Trace public selectedAgentId: string = '';
  @Trace public currentAgent: AgentCardDto | null = null;
  @Trace public activeCwd: string = '~';
  // R7-P1-1: Isolate active workspace directory per hostId so switching hosts never leaks h1's activeCwd to h2/h3.
  private hostActiveCwdMap: Map<string, string> = new Map<string, string>();
  private activeCwdHostId: string = '';
  // R3-P1-4: Monotonic epoch bumped on every host switch so late Archive/Restore/Rename
  // outcomes from h1 never surface toast/haptics/sheet-close after h1->h2 or h1->h2->h1.
  @Trace public hostSelectionEpoch: number = 0;

  // OmniComposer & Context State (draft text & slash directive delegated to OrbitComposerStore)
  @Trace public composerProvider: string = 'antigravity';
  @Trace public composerModel: string = '';
  @Trace public composerEffort: string = '';
  @Trace public composerMode: string = 'accept_edits';
  @Trace public defaultPermissionMode: string = 'accept_edits';
  private defaultPermissionModeUpdatedAtMs: number = 0;
  private agentConfigWriteSeqByScope: Map<string, number> = new Map<string, number>();
  @Trace public composerBadges: PromptBadgeDto[] = [];
  @Trace public stagedAttachments: ComposerAttachmentItem[] = [];
  @Trace public inlineMentions: InlineMentionRegistration[] = [];
  @Trace public isStagingAttachment: boolean = false;
  @Trace public composerOverlayVisible: boolean = false;
  private composerOverlayDismisser: (() => boolean) | null = null;
  private lastIdleBriefingRefreshMs: number = 0;
  @Trace public sidePanelFileEditorDirty: boolean = false;
  @Trace public sidePanelGitCommitDirty: boolean = false;
  @Trace public sidePanelBoardDirty: boolean = false;
  private fileViewerBackHandler: (() => boolean) | null = null;
  private fileEditDrafts: Map<string, string> = new Map<string, string>();
  private gitCommitMessageDrafts: Map<string, string> = new Map<string, string>();
  private terminalLineInputDrafts: Map<string, string> = new Map<string, string>();
  private filesSearchQueryByScope: Map<string, string> = new Map<string, string>();
  private filesCurrentDirByScope: Map<string, string> = new Map<string, string>();
  @Trace public quotedSnippets: QuotedDiffSnippet[] = [];
  @Trace public worktreeBranch: string = '';
  @Trace public workspaceFiles: string[] = [];
  @Trace public activeQueuedPrompts: QueuedPromptItem[] = [];
  @Trace public queueOpsRevision: number = 0;
  public queuedPromptsByAgent: Map<string, QueuedPromptItem[]> = new Map<string, QueuedPromptItem[]>();
  public readonly questionDrafts: QuestionDraftCoordinator = new QuestionDraftCoordinator();
  private inFlightFlushQueueKeys: Set<string> = new Set<string>();
  private inFlightRemoveQueueKeys: Set<string> = new Set<string>();
  private inFlightLegacyDrainAgents: Set<string> = new Set<string>();
  private serverQueueSyncStateByKey: Map<string, ServerQueueItemSyncState> =
    new Map<string, ServerQueueItemSyncState>();
  private queueReorderGenByAgent: Map<string, number> = new Map<string, number>();
  private goalWriteVersionByKey: Map<string, number> = new Map<string, number>();
  private goalCommittedVersionByKey: Map<string, number> = new Map<string, number>();
  private inFlightGoalWritesByKey: Map<string, number> = new Map<string, number>();
  private pendingServerGoalByKey: Map<string, PendingServerGoalCandidate> =
    new Map<string, PendingServerGoalCandidate>();
  private lastAppliedGoalListReadSeqByHost: Map<string, number> = new Map<string, number>();
  private goalListReadSeq: number = 0;
  private inFlightQuestionAnswerKeys: Set<string> = new Set<string>();
  private draftExtrasByScope: Map<string, ComposerDraftExtras> =
    new Map<string, ComposerDraftExtras>();
  private readonly storeInstanceNonce: string = OrbitHarmonyStore.generateEntropyHex(8);
  private queueIdCounter: number = 0;
  private outboundPromptCounter: number = 0;

  // Git Working Tree Inspector State (independent target scope so decision Diff previews
  // are never overwritten by unrelated PA Stage deltas).
  @Trace public diffTargetHostId: string = '';
  @Trace public diffTargetCwd: string = '';
  @Trace public isDiffTargetPinned: boolean = false;
  @Trace public gitStatus: GitStatusSnapshotDto | null = null;
  @Trace public gitDiffFiles: DiffFileDto[] = [];
  @Trace public gitSelectedPath: string = '';
  @Trace public gitStagedMode: boolean = false;

  // Detached PTY Multi-Terminal State
  @Trace public terminalScreen: TerminalScreenDto | null = null;
  @Trace public terminalRows: TerminalRowDto[] = [];
  @Trace public terminalCols: number = 84;
  @Trace public terminalGridRows: number = 28;
  @Trace public ctrlSticky: boolean = false;
  @Trace public altSticky: boolean = false;

  // Status & Non-Intrusive Feedback
  @Trace public lastError: string = '';
  @Trace public statusNote: string = '';
  @Trace public toastMessage: string = '';
  @Trace public toastResource: Resource | null = null;
  @Trace public toastIsError: boolean = false;
  @Trace public toastRevision: number = 0;
  private toastTimerId: number = -1;
  private applyingRemoteComposerDraft: boolean = false;
  private remoteSyncedComposerScopesByHost: Map<string, Set<string>> = new Map<string, Set<string>>();
  private sessionUsageReqSeq: number = 0;
  private inspectedFileReqSeq: number = 0;
  private workspaceImagePreviewReqSeq: number = 0;
  private routerStatusReqSeq: number = 0;
  private hostRemovalEpochByHost: Map<string, number> = new Map<string, number>();

  constructor() {
    this.eventScheduler = new OrbitEventFrameScheduler(new OrbitStoreEventFlushAdapter(this));
    this.voiceDictation = new OrbitVoiceDictationController(new OrbitStoreVoiceDictationHostAdapter(this));
    this.sideQuestionStore = new OrbitSideQuestionStore(new OrbitStoreSideQuestionHostAdapter(this));
    this.settingsExtService = new OrbitSettingsExtensionsService(new OrbitStoreSettingsExtHostAdapter(this));
    this.cloudSyncStore = new OrbitCloudSyncAndPushStore(new OrbitStoreCloudSyncHostAdapter(this));
    this.gitReviewStore = new OrbitGitReviewStore(new OrbitStoreGitReviewHostAdapter(this));
    this.workspaceToolsStore = new OrbitWorkspaceToolsStore(new OrbitStoreWorkspaceToolsHostAdapter(this));
    this.automationsStore = new OrbitAutomationsStore(new OrbitStoreAutomationsHostAdapter(this));
    this.subagentCrewStore = new OrbitSubagentCrewStore(new OrbitStoreSubagentCrewHostAdapter(this));
    this.stageStore.setDeltaAppliedCallback(new OrbitStoreStageDeltaAdapter(this));
    this.stageStore.setRefetchScheduler((hostId: string, agentId: string, _limit: number): void => {
      if (hostId.length === 0 || agentId.length === 0) {
        return;
      }
      this.eventScheduler.enqueue(
        `{"kind":"timeline_changed","host_id":${JSON.stringify(hostId)},"agent_id":${JSON.stringify(agentId)}}`
      );
    });
    this.composerStore.setToastSink(new OrbitStoreComposerToastAdapter(this));
    this.sidePanelStore.bindParentLookup(new OrbitStoreParentLookupAdapter(this));
    this.sidePanelStore.setVisibilityListener(new OrbitStoreSidePanelVisibilityAdapter(this));
    this.personalAgentStore.setBriefingAppliedCallback(new OrbitStoreBriefingAppliedAdapter(this));
    this.personalAgentStore.bindVisitStorage(new OrbitStorePaVisitStorageAdapter(this));
  }

  // --- Sub-Store Composition Facade Bridge Accessors ---

  public getBridgeRef(): OrbitCoreBridge | null {
    return this.bridge;
  }

  public getPrefsStoreRef(): OrbitPreferencesStore {
    return this.prefsStore;
  }

  public getHostRemovalEpoch(hostId: string): number {
    return this.hostRemovalEpochByHost.get(hostId) ?? 0;
  }

  public appendVoiceTranscriptToComposer(clean: string): void {
    const prefix = this.composerText.trim().length > 0 ? `${this.composerText.trimEnd()} ` : '';
    this.composerText = `${prefix}${clean}`;
    this.composerHasVoiceOrigin = true;
  }

  public appendQuotedSnippetToComposer(next: QuotedDiffSnippet): void {
    this.quotedSnippets = this.quotedSnippets.concat([next]);
    this.syncActiveDraftExtrasToComposerStore();
  }

  public resolveCurrentSideQuestionScopeTuple(): [string, string | null, string] {
    const hostId = this.selectedHostId.trim();
    const agentId = !this.isNewSessionDraft && this.selectedAgentId.trim().length > 0
      ? this.selectedAgentId.trim()
      : null;
    const cwd = this.activeCwd;
    return [hostId, agentId, cwd];
  }

  public syncCloudSyncStatusFromStore(status: CloudSyncStatusDto | null): void {
    this.cloudSyncStatus = status;
  }

  public bumpGitPanelRevisionFromStore(): void {
    this.gitPanelRevision += 1;
  }

  public syncGitPanelRevisionFromStore(rev: number): void {
    this.gitPanelRevision = Math.max(this.gitPanelRevision + 1, rev);
  }

  public syncGitStatusFromStore(status: GitStatusSnapshotDto | null): void {
    this.gitStatus = status;
  }

  public bumpTerminalPanelRevisionFromStore(): void {
    this.terminalPanelRevision += 1;
  }

  public bumpPanelDataRevisionFromStore(): void {
    this.panelDataRevision += 1;
  }

  public syncAutomationSubmitRevisionFromStore(rev: number): void {
    this.automationSubmitRevision = Math.max(this.automationSubmitRevision + 1, rev);
  }

  // Delegating accessors preserving existing public OrbitHarmonyStore API
  public get liveClockSec(): number { return this.liveClock.liveClockSec; }
  public set liveClockSec(val: number) { this.liveClock.liveClockSec = val; }
  public get liveClockMin(): number { return this.liveClock.liveClockMin; }
  public set liveClockMin(val: number) { this.liveClock.liveClockMin = val; }
  public get isVoiceRecording(): boolean { return this.voiceDictation.isVoiceRecording; }
  public set isVoiceRecording(val: boolean) { this.voiceDictation.isVoiceRecording = val; }
  public get voiceInterimTranscript(): string { return this.voiceDictation.voiceInterimTranscript; }
  public set voiceInterimTranscript(val: string) { this.voiceDictation.voiceInterimTranscript = val; }
  public get voiceElapsedSeconds(): number { return this.voiceDictation.voiceElapsedSeconds; }
  public set voiceElapsedSeconds(val: number) { this.voiceDictation.voiceElapsedSeconds = val; }
  public get sideQuestionRevision(): number { return this.sideQuestionStore.revision; }
  public set sideQuestionRevision(val: number) { this.sideQuestionStore.revision = val; }
  public get archivedSubagentKeys(): string[] { return this.subagentCrewStore.archivedSubagentKeys; }
  public set archivedSubagentKeys(val: string[]) { this.subagentCrewStore.archivedSubagentKeys = val; }
  public get cloudSyncBusy(): boolean { return this.cloudSyncStore.cloudSyncBusy; }
  public set cloudSyncBusy(val: boolean) { this.cloudSyncStore.cloudSyncBusy = val; }
  public get deviceLinkUri(): string { return this.cloudSyncStore.deviceLinkUri; }
  public set deviceLinkUri(val: string) { this.cloudSyncStore.deviceLinkUri = val; }
  public get cloudAuthFlow(): CloudAuthFlowStartDto | null { return this.cloudSyncStore.cloudAuthFlow; }
  public set cloudAuthFlow(val: CloudAuthFlowStartDto | null) { this.cloudSyncStore.cloudAuthFlow = val; }
  public get pushToken(): string { return this.cloudSyncStore.pushToken; }
  public set pushToken(val: string) { this.cloudSyncStore.pushToken = val; }
  public get pushStatusMessage(): string { return this.cloudSyncStore.pushStatusMessage; }
  public set pushStatusMessage(val: string) { this.cloudSyncStore.pushStatusMessage = val; }
  public get pushSyncedHostIds(): string[] { return this.cloudSyncStore.pushSyncedHostIds; }
  public set pushSyncedHostIds(val: string[]) { this.cloudSyncStore.pushSyncedHostIds = val; }
  public get notificationsEnabled(): boolean { return this.cloudSyncStore.notificationsEnabled; }
  public set notificationsEnabled(val: boolean) { this.cloudSyncStore.notificationsEnabled = val; }
  public get pushPrefs(): PushPreferencesDto { return this.cloudSyncStore.pushPrefs; }
  public set pushPrefs(val: PushPreferencesDto) { this.cloudSyncStore.pushPrefs = val; }

  public isSidePanelActuallyVisible(): boolean {
    if (!this.sidePanelStore.isOpen) {
      return false;
    }
    const layout = this.shellStore.resolveLayout(true);
    if (!layout.sidePanelInline && this.shellStore.isModalSheetPresented) {
      return false;
    }
    return true;
  }

  public isHostVisibleInSidePanel(hostId: string): boolean {
    const cleanHost = hostId.trim();
    if (!this.isSidePanelActuallyVisible() || cleanHost.length === 0) {
      return false;
    }
    const tab = this.sidePanelStore.activeTab;
    if (tab === null) {
      return false;
    }
    if (tab.hostId.trim() === cleanHost) {
      return true;
    }
    if (tab.kind === 'subagent') {
      const directParentHost = (tab.directParentHostId !== undefined && tab.directParentHostId !== null)
        ? tab.directParentHostId.trim()
        : '';
      const parentHost = tab.parentHostId !== null ? tab.parentHostId.trim() : '';
      if (directParentHost === cleanHost || parentHost === cleanHost) {
        return true;
      }
    }
    return false;
  }

  private resolveActiveProviderSubagentDirectParentHost(): string {
    if (!this.isSidePanelActuallyVisible()) {
      return '';
    }
    const tab = this.sidePanelStore.activeTab;
    if (
      tab === null ||
      tab.kind !== 'subagent' ||
      tab.providerSubagentId === undefined ||
      tab.providerSubagentId === null ||
      tab.providerSubagentId.trim().length === 0
    ) {
      return '';
    }
    if (
      tab.directParentHostId !== undefined &&
      tab.directParentHostId !== null &&
      tab.directParentHostId.trim().length > 0
    ) {
      return tab.directParentHostId.trim();
    }
    if (tab.parentHostId !== null && tab.parentHostId.trim().length > 0) {
      return tab.parentHostId.trim();
    }
    return tab.hostId.trim();
  }

  private bumpVisibleProviderSubagentRevisionForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const directParentHost = this.resolveActiveProviderSubagentDirectParentHost();
    if (directParentHost.length > 0 && directParentHost === cleanHost) {
      this.providerSubagentRevision += 1;
    }
  }

  public readPersistedPersonalAgentVisitMs(hostId: string, agentId: string): number {
    return this.prefsStore.getPersonalAgentLastVisitMs(hostId, agentId);
  }

  public writePersistedPersonalAgentVisitMs(hostId: string, agentId: string, tsMs: number): void {
    this.prefsStore.setPersonalAgentLastVisitMs(hostId, agentId, tsMs);
  }

  public markPersonalAgentVisitedNow(hostId: string, agentId: string): void {
    this.personalAgentStore.recordPersonalAgentVisitNow(hostId, agentId, Date.now());
  }

  public clearPendingDecisionFocus(): void {
    this.pendingFocusDecisionHostId = '';
    this.pendingFocusDecisionAgentId = '';
    this.pendingFocusDecisionEventKind = '';
    this.pendingFocusDecisionRequestId = '';
    this.pendingFocusDecisionSeq = 0;
  }

  public resolveResourceText(res: Resource, fallback: string = ''): string {
    if (this.abilityContext === undefined) {
      return fallback;
    }
    try {
      const text = this.abilityContext.resourceManager.getStringSync(res.id);
      if (typeof text === 'string' && text.trim().length > 0) {
        return text;
      }
    } catch (_err) {
      // Fall back cleanly when running outside a full ability resource context
    }
    return fallback;
  }

  public showLocalizedToast(
    res: Resource,
    fallback: string,
    isError: boolean = false,
    args?: (string | number)[]
  ): void {
    let text = this.resolveResourceText(res, fallback);
    if (args !== undefined && args.length > 0) {
      let argIdx = 0;
      text = text.replace(/%([1-9][0-9]*\$)?[sd]/g, (_m: string, posGroup: string | undefined): string => {
        if (posGroup !== undefined && posGroup.length > 1) {
          const slot = Number.parseInt(posGroup.substring(0, posGroup.length - 1), 10) - 1;
          if (slot >= 0 && slot < args.length) {
            return String(args[slot]);
          }
        }
        if (argIdx < args.length) {
          const val = String(args[argIdx]);
          argIdx += 1;
          return val;
        }
        return _m;
      });
    }
    this.showToast(text, isError);
  }

  private resolveLocalNotificationCopyStrings(): LocalNotificationCopyStrings {
    if (this.cachedLocalNotificationCopy !== null) {
      return this.cachedLocalNotificationCopy;
    }
    const copy: LocalNotificationCopyStrings = {
      permissionTitle: this.resolveResourceText(
        $r('app.string.notify_permission_title'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.permissionTitle
      ),
      permissionBody: this.resolveResourceText(
        $r('app.string.notify_permission_body'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.permissionBody
      ),
      turnCompletedTitle: this.resolveResourceText(
        $r('app.string.notify_turn_completed_title'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.turnCompletedTitle
      ),
      turnCompletedBody: this.resolveResourceText(
        $r('app.string.notify_turn_completed_body'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.turnCompletedBody
      ),
      agentErrorTitle: this.resolveResourceText(
        $r('app.string.notify_agent_error_title'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.agentErrorTitle
      ),
      agentErrorBody: this.resolveResourceText(
        $r('app.string.notify_agent_error_body'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.agentErrorBody
      ),
      goalFinishedTitle: this.resolveResourceText(
        $r('app.string.notify_goal_finished_title'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.goalFinishedTitle
      ),
      goalFinishedBody: this.resolveResourceText(
        $r('app.string.notify_goal_finished_body'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.goalFinishedBody
      ),
      timerFiredTitle: this.resolveResourceText(
        $r('app.string.notify_timer_fired_title'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.timerFiredTitle
      ),
      timerFiredBody: this.resolveResourceText(
        $r('app.string.notify_timer_fired_body'),
        DEFAULT_LOCAL_NOTIFICATION_COPY.timerFiredBody
      )
    };
    this.cachedLocalNotificationCopy = copy;
    return copy;
  }

  private buildNotificationVisibilityContext(): NotificationVisibilityContext {
    return {
      isAppInBackground: this.isAppInBackground,
      isNewSessionDraft: this.isNewSessionDraft,
      showPersonalAgentSetup: this.showPersonalAgentSetup,
      selectedHostId: this.selectedHostId,
      selectedAgentId: this.selectedAgentId
    };
  }

  private hydratePushPreferencesFromStorage(): void {
    this.cloudSyncStore.hydratePushPreferencesFromStorage();
  }

  public getPushPreferencesForHost(hostId: string): PushPreferencesDto {
    return this.cloudSyncStore.getPushPreferencesForHost(hostId);
  }

  private isBriefingSurfaceActive(): boolean {
    if (
      (this.showBriefingPanel && this.isCurrentSessionPersonalAgent()) ||
      this.shellStore.modalRoute?.kind === 'pa_briefing'
    ) {
      return true;
    }
    if (this.isSidePanelActuallyVisible() && this.sidePanelStore.activeTab?.kind === 'briefing') {
      return true;
    }
    return this.isCurrentSessionPersonalAgent();
  }

  private refreshBriefingThrottled(force: boolean = false): void {
    const now = Date.now();
    if (!force && !this.isBriefingSurfaceActive()) {
      // Avoid running synchronous `personalAgentBriefingJson` twice every 10s on the UI thread
      // while the user is idle on a regular chat with Briefing closed (BUG-026).
      if (now - this.lastIdleBriefingRefreshMs < 30000) {
        return;
      }
    }
    this.lastIdleBriefingRefreshMs = now;
    this.personalAgentStore.refreshBriefing(force);
  }

  public setComposerOverlayState(visible: boolean, dismisser: (() => boolean) | null): void {
    if (this.composerOverlayVisible !== visible) {
      this.composerOverlayVisible = visible;
    }
    this.composerOverlayDismisser = visible ? dismisser : null;
  }

  public registerFileViewerBackHandler(handler: () => boolean): void {
    this.fileViewerBackHandler = handler;
  }

  public clearFileViewerBackHandler(handler: () => boolean): void {
    if (this.fileViewerBackHandler === handler) {
      this.fileViewerBackHandler = null;
    }
  }

  public tryConsumeFileViewerBack(): boolean {
    if (this.fileViewerBackHandler !== null) {
      return this.fileViewerBackHandler();
    }
    return false;
  }

  public hasUnsavedSidePanelDraft(): boolean {
    return this.sidePanelFileEditorDirty || this.sidePanelGitCommitDirty || this.sidePanelBoardDirty;
  }

  public clearUnsavedSidePanelDraftFlags(): void {
    this.sidePanelFileEditorDirty = false;
    this.sidePanelGitCommitDirty = false;
    this.sidePanelBoardDirty = false;
  }

  public getFileEditDraft(scopeFileKey: string): string | null {
    const val = this.fileEditDrafts.get(scopeFileKey);
    return val !== undefined ? val : null;
  }

  public setFileEditDraft(scopeFileKey: string, content: string | null): void {
    if (content === null) {
      this.fileEditDrafts.delete(scopeFileKey);
    } else {
      this.fileEditDrafts.set(scopeFileKey, content);
    }
    this.sidePanelFileEditorDirty = this.fileEditDrafts.size > 0;
  }

  public getGitCommitDraft(scopeKey: string): string {
    return this.gitCommitMessageDrafts.get(scopeKey) ?? '';
  }

  public setGitCommitDraft(scopeKey: string, message: string): void {
    if (message.trim().length === 0) {
      this.gitCommitMessageDrafts.delete(scopeKey);
    } else {
      this.gitCommitMessageDrafts.set(scopeKey, message);
    }
    this.sidePanelGitCommitDirty = this.gitCommitMessageDrafts.size > 0;
  }

  public getTerminalLineInputDraft(ptyKey: string): string {
    return this.terminalLineInputDrafts.get(ptyKey) ?? '';
  }

  public setTerminalLineInputDraft(ptyKey: string, text: string): void {
    if (text.length === 0) {
      this.terminalLineInputDrafts.delete(ptyKey);
    } else {
      this.terminalLineInputDrafts.set(ptyKey, text);
    }
  }

  public getFilesSearchQuery(scopeKey: string): string {
    return this.filesSearchQueryByScope.get(scopeKey) ?? '';
  }

  public setFilesSearchQuery(scopeKey: string, query: string): void {
    if (query.length === 0) {
      this.filesSearchQueryByScope.delete(scopeKey);
    } else {
      this.filesSearchQueryByScope.set(scopeKey, query);
    }
  }

  public getFilesCurrentDir(scopeKey: string): string {
    return this.filesCurrentDirByScope.get(scopeKey) ?? '';
  }

  public setFilesCurrentDir(scopeKey: string, dirPath: string): void {
    if (dirPath.length === 0) {
      this.filesCurrentDirByScope.delete(scopeKey);
    } else {
      this.filesCurrentDirByScope.set(scopeKey, dirPath);
    }
  }

  public handleSchedulerFleetDirty(): void {
    this.reloadFleetAsync();
    this.refreshBriefingThrottled(false);
    if (this.isSidePanelActuallyVisible()) {
      const kind = this.sidePanelStore.activeTab?.kind;
      if (kind === 'briefing' || kind === 'board') {
        this.panelDataRevision += 1;
      }
    }
  }

  public handleSchedulerBriefingDirty(): void {
    this.refreshBriefingThrottled(false);
    if (this.isSidePanelActuallyVisible() && this.sidePanelStore.activeTab?.kind === 'briefing') {
      this.panelDataRevision += 1;
    }
  }

  public handleSchedulerSelectedHostDirty(hostId: string): void {
    this.reloadHostAsync(hostId);
    // Provider-native subagent catchup/live frames notify via `HostChanged` without mutating
    // `HostDetailDto` JSON, so bump `providerSubagentRevision` before HostDetail deduplication.
    this.bumpVisibleProviderSubagentRevisionForHost(hostId);
    if (this.isHostVisibleInSidePanel(hostId)) {
      this.panelDataRevision += 1;
    }
    if (
      this.isFilesScopeVisible(hostId, this.activeCwd) ||
      this.showContextPickerSheet ||
      this.pendingWorkspaceFilesFetchScope === `${hostId}::${this.activeCwd}`
    ) {
      this.reloadWorkspaceFiles();
    }
    this.refreshBriefingThrottled(false);
  }

  public handleSchedulerBackgroundHostDirty(hostId: string): void {
    // Strictly avoid polling full HostDetail for unselected background hosts (§3.3),
    // except when that host is actively visible inside the right side panel or an active modal.
    if (this.shellStore.sidebarOpen || this.shellStore.breakpoint !== 'sm') {
      this.refreshSidebarAsync();
    }
    this.refreshBriefingThrottled(false);
    this.bumpVisibleProviderSubagentRevisionForHost(hostId);
    const modalRoute = this.shellStore.modalRoute;
    const isHostActiveInModal = modalRoute !== null && (
      modalRoute.hostId === hostId || modalRoute.kind === 'archived'
    );
    const isHostActiveInDirBrowser = this.showDirBrowser && this.directoryBrowserHostId === hostId;
    const isVisibleInPanel = this.isHostVisibleInSidePanel(hostId);
    if (isVisibleInPanel) {
      this.panelDataRevision += 1;
    }
    if (
      hostId.length > 0 &&
      (isVisibleInPanel || isHostActiveInModal || isHostActiveInDirBrowser)
    ) {
      this.reloadHostAsync(hostId);
    }
  }

  public handleSchedulerBackgroundTimelineDirty(hostId: string, agentId: string): void {
    // Strictly comply with §3.3: invisible timeline events ONLY mark the row dirty (0 HostDetail RPCs).
    this.fleetStore.markConversationDirty(hostId, agentId);
  }

  public isInBackgroundMode(): boolean {
    return this.isAppInBackground;
  }

  public handleBriefingApplied(briefing: PersonalAgentBriefingDto): void {
    const pa = briefing.personal_agent;
    if (pa !== null && pa.host_id.length > 0 && pa.agent_id.length > 0) {
      this.fleetStore.setPersonalAgentKey(pa.host_id, pa.agent_id);
      if (
        !this.isNewSessionDraft &&
        this.selectedHostId === pa.host_id &&
        this.selectedAgentId === pa.agent_id
      ) {
        if (!this.personalAgentStore.activeVisitKeyMatches(pa.host_id, pa.agent_id)) {
          // Hydrate persisted previous-visit timestamp when cold-start deep link selected the PA
          // before the initial briefing snapshot arrived.
          this.personalAgentStore.enterPersonalAgentVisit(pa.host_id, pa.agent_id);
        }
        const paKey = `${pa.host_id}::${pa.agent_id}`;
        const userOpenedDiff = this.showInlineDiffInspector &&
          (this.diffInspectorOpenedByUser || this.isDiffTargetPinned);
        const arrived = resolvePaIdentityArrivalPresentation(
          this.windowWidthVp,
          true,
          this.briefingViewingOpen,
          this.showBriefingPanel,
          this.showBriefingSheet,
          userOpenedDiff,
          this.briefingDismissedByUserForPaKey === paKey,
          OrbitTokens.BP_EXPANDED_MIN
        );
        this.briefingViewingOpen = arrived.briefingViewingOpen;
        this.showBriefingPanel = arrived.showBriefingPanel;
        this.showBriefingSheet = arrived.showBriefingSheet;
        if (arrived.shouldCloseDefaultDiffInspector && !userOpenedDiff) {
          this.showInlineDiffInspector = false;
        }
      }
    } else {
      this.fleetStore.setPersonalAgentKey('', '');
    }
    const needsCount = briefing.counts !== undefined && briefing.counts !== null
      ? briefing.counts.needs_you
      : 0;
    setHarmonyAppBadgeNumber(needsCount).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'setHarmonyAppBadgeNumber failed', err);
    });

    const payloads = this.notificationEngine.observeBriefing(
      briefing,
      this.buildNotificationVisibilityContext(),
      (hid: string): PushPreferencesDto => this.getPushPreferencesForHost(hid),
      this.resolveLocalNotificationCopyStrings()
    );
    this.dispatchLocalNotificationPayloads(payloads);
  }

  private nextNotificationId(): number {
    this.notificationSeq += 1;
    if (this.notificationSeq >= 999999) {
      this.notificationSeq = 1000;
    }
    return this.notificationSeq;
  }

  private dispatchLocalNotificationPayloads(payloads: readonly OrbitLocalNotificationPayload[]): void {
    if (this.abilityContext === undefined || payloads.length === 0) {
      return;
    }
    for (let i = 0; i < payloads.length; i += 1) {
      const p = payloads[i];
      if (!this.getPushPreferencesForHost(p.hostId).enabled || p.hostId.length === 0) {
        continue;
      }
      publishOrbitDeepLinkNotification(
        this.abilityContext,
        this.nextNotificationId(),
        p.title,
        p.body,
        p.hostId,
        p.agentId,
        p.eventKind,
        p.requestId,
        p.seq
      ).catch((err: Object) => {
        orbitLogWarn('OrbitStore', 'dispatchLocalNotificationPayloads failed', err);
      });
    }
  }

  private observeHostDetailForNotifications(hostId: string, detail: HostDetailDto): void {
    const prefs = this.getPushPreferencesForHost(hostId);
    const payloads = this.notificationEngine.observeHostDetail(
      hostId,
      detail,
      this.buildNotificationVisibilityContext(),
      prefs,
      this.resolveLocalNotificationCopyStrings()
    );
    this.dispatchLocalNotificationPayloads(payloads);
  }

  public handleSchedulerVisibleTimelineDirty(hostId: string, agentId: string): void {
    const session = this.stageStore.getOrCreateSession(hostId, agentId);
    this.stageStore.fetchIncremental(session, this.stageTailLimit()).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'Incremental stage fetch failed', err);
    });
    if (this.isSidePanelActuallyVisible()) {
      const cleanHost = hostId.trim();
      const cleanAgent = agentId.trim();
      const tab = this.sidePanelStore.activeTab;
      if (
        tab !== null &&
        tab.kind === 'subagent' &&
        tab.providerSubagentId !== undefined &&
        tab.providerSubagentId !== null &&
        tab.providerSubagentId.trim().length > 0
      ) {
        const directParentHost = (
          tab.directParentHostId !== undefined &&
          tab.directParentHostId !== null &&
          tab.directParentHostId.trim().length > 0
        )
          ? tab.directParentHostId.trim()
          : ((tab.parentHostId !== null && tab.parentHostId.trim().length > 0)
            ? tab.parentHostId.trim()
            : tab.hostId.trim());
        const directParentAgent = (
          tab.directParentAgentId !== undefined &&
          tab.directParentAgentId !== null &&
          tab.directParentAgentId.trim().length > 0
        )
          ? tab.directParentAgentId.trim()
          : ((tab.parentAgentId !== undefined && tab.parentAgentId !== null)
            ? tab.parentAgentId.trim()
            : '');
        if (directParentHost === cleanHost && directParentAgent === cleanAgent) {
          this.providerSubagentRevision += 1;
        }
      }
    }
  }

  public isReviewScopeVisible(hostId: string, cwd: string): boolean {
    if (!this.isSidePanelActuallyVisible() || hostId.length === 0) {
      return false;
    }
    const tab = this.sidePanelStore.activeTab;
    if (tab === null || tab.kind !== 'review' || tab.hostId !== hostId) {
      return false;
    }
    const tabCwd = tab.cwd !== null ? tab.cwd : '';
    return cwd.length === 0 || tabCwd.length === 0 || cwdPathsEquivalent(cwd, tabCwd);
  }

  public isFilesScopeVisible(hostId: string, cwd: string): boolean {
    if (!this.isSidePanelActuallyVisible() || hostId.length === 0) {
      return false;
    }
    const tab = this.sidePanelStore.activeTab;
    if (tab === null || tab.kind !== 'files' || tab.hostId !== hostId) {
      return false;
    }
    const tabCwd = tab.cwd !== null ? tab.cwd : '';
    return cwd.length === 0 || tabCwd.length === 0 || cwdPathsEquivalent(cwd, tabCwd);
  }

  public handleSchedulerVisibleGitDirty(hostId: string, cwd: string): void {
    const reviewVisible = this.isReviewScopeVisible(hostId, cwd);
    const filesVisible = this.isFilesScopeVisible(hostId, cwd);
    if (!reviewVisible && !filesVisible) {
      this.handleSchedulerBackgroundGitDirty(hostId, cwd);
      return;
    }
    if (reviewVisible) {
      this.gitDirty = false;
      this.onScopedGitDirtyArrived(hostId, cwd);
      this.gitPanelRevision += 1;
      this.panelDataRevision += 1;
      return;
    }
    // R5-P1-1: Only `Files` is visible while `Review` is hidden — mark hidden Review trackers dirty
    // with ZERO synchronous `gitReviewJson` calls, and refresh only the directory listing.
    this.gitDirty = true;
    this.markHiddenGitTrackersDirty(hostId, cwd);
    this.panelDataRevision += 1;
    if (hostId === this.selectedHostId && cwd.length > 0 && cwdPathsEquivalent(cwd, this.activeCwd)) {
      this.reloadWorkspaceFiles();
    }
  }

  public handleSchedulerBackgroundGitDirty(hostId: string, cwd: string): void {
    // §3.3 (R5-P1-1): Invisible Git scope marks dirty with ZERO synchronous `gitReviewJson` calls.
    this.gitDirty = true;
    this.markHiddenGitTrackersDirty(hostId, cwd);
  }

  public handleSchedulerVisibleTerminalDirty(hostId: string, slot: number): void {
    this.terminalPanelRevision += 1;
    this.panelDataRevision += 1;
    if (hostId === this.selectedHostId && slot === 1) {
      this.reloadTerminal();
    }
  }

  // Shell & Single-Modal Route Facade Accessors (delegating cleanly to OrbitShellStore & OrbitSidePanelStore)

  public get windowWidthVp(): number {
    return this.shellStore.windowWidthVp;
  }

  public set windowWidthVp(val: number) {
    this.shellStore.windowWidthVp = val;
  }

  public get windowHeightVp(): number {
    return this.shellStore.windowHeightVp;
  }

  public set windowHeightVp(val: number) {
    this.shellStore.windowHeightVp = val;
  }

  public get isFoldableDevice(): boolean {
    return this.shellStore.isFoldableDevice;
  }

  public set isFoldableDevice(val: boolean) {
    this.shellStore.isFoldableDevice = val;
  }

  public get reducedMotion(): boolean {
    return this.shellStore.reducedMotion;
  }

  public get foldPosture(): string {
    return this.shellStore.foldPosture;
  }

  public set foldPosture(val: string) {
    this.shellStore.foldPosture = val;
  }

  public get breakpoint(): OrbitBreakpoint {
    return this.shellStore.breakpoint;
  }

  public get sidebarOpen(): boolean {
    return this.shellStore.sidebarOpen;
  }

  public set sidebarOpen(val: boolean) {
    this.shellStore.sidebarOpen = val;
  }

  public get isSidebarCollapsed(): boolean {
    return this.shellStore.isSidebarCollapsed;
  }

  public set isSidebarCollapsed(val: boolean) {
    this.shellStore.isSidebarCollapsed = val;
  }

  public get modalRoute(): OrbitModalRoute | null {
    return this.shellStore.modalRoute;
  }

  public get showHostSettingsSheet(): boolean {
    return this.shellStore.isModalKindOpen('host_settings');
  }

  public set showHostSettingsSheet(val: boolean) {
    if (val) {
      this.openHostSettings();
    } else if (this.shellStore.isModalKindOpen('host_settings')) {
      this.shellStore.closeModal();
    }
  }

  public get showGlobalSearchSheet(): boolean {
    return this.shellStore.isModalKindOpen('global_search');
  }

  public set showGlobalSearchSheet(val: boolean) {
    if (val) {
      this.openGlobalSearch();
    } else if (this.shellStore.isModalKindOpen('global_search')) {
      this.shellStore.closeModal();
    }
  }

  public get showArchivedSessionsSheet(): boolean {
    return this.shellStore.isModalKindOpen('archived');
  }

  public set showArchivedSessionsSheet(val: boolean) {
    if (val) {
      this.openArchivedSessions();
    } else if (this.shellStore.isModalKindOpen('archived')) {
      this.shellStore.closeModal();
    }
  }

  public get showExportTranscriptSheet(): boolean {
    return this.shellStore.isModalKindOpen('export_transcript');
  }

  public set showExportTranscriptSheet(val: boolean) {
    if (val) {
      this.openExportTranscriptSheet();
    } else if (this.shellStore.isModalKindOpen('export_transcript')) {
      this.shellStore.closeModal();
    }
  }

  public get showDirBrowser(): boolean {
    return this.shellStore.isModalKindOpen('directory_browser');
  }

  public set showDirBrowser(val: boolean) {
    if (val) {
      const targetHost = this.directoryBrowserHostId.trim().length > 0
        ? this.directoryBrowserHostId.trim()
        : this.selectedHostId;
      this.directoryBrowserHostId = targetHost;
      this.shellStore.openModal({
        kind: 'directory_browser',
        hostId: targetHost,
        cwd: this.getActiveCwdForHost(targetHost) || this.activeCwd
      });
    } else {
      this.directoryBrowserHostId = '';
      if (this.shellStore.isModalKindOpen('directory_browser')) {
        this.shellStore.closeModal();
      }
    }
  }

  public get showContextPickerSheet(): boolean {
    return this.shellStore.isModalKindOpen('work_picker');
  }

  public set showContextPickerSheet(val: boolean) {
    if (val) {
      this.shellStore.openModal({
        kind: 'work_picker',
        hostId: this.selectedHostId,
        cwd: this.activeCwd
      });
    } else if (this.shellStore.isModalKindOpen('work_picker')) {
      this.shellStore.closeModal();
    }
  }

  public get showRouterMeshSheet(): boolean {
    return (
      this.shellStore.isModalKindOpen('host_settings') &&
      this.shellStore.modalRoute?.initialPath === 'router_mesh'
    );
  }

  public set showRouterMeshSheet(val: boolean) {
    if (val) {
      this.openRouterMeshSheet();
    } else if (this.showRouterMeshSheet) {
      this.shellStore.closeModal();
    }
  }

  public get showInlineDiffInspector(): boolean {
    return (
      this.sidePanelStore.isOpen &&
      this.sidePanelStore.activeTab?.kind === 'review' &&
      this.shellStore.breakpoint !== 'sm'
    );
  }

  public set showInlineDiffInspector(val: boolean) {
    if (val) {
      this.openSidePanelToolTab('review', null, 'user');
    } else if (this.sidePanelStore.activeTab?.kind === 'review') {
      this.sidePanelStore.dismissPanel();
    }
  }

  public get showGitDiffSheet(): boolean {
    return (
      this.sidePanelStore.isOpen &&
      this.sidePanelStore.activeTab?.kind === 'review' &&
      this.shellStore.breakpoint === 'sm'
    );
  }

  public set showGitDiffSheet(val: boolean) {
    if (val) {
      this.openSidePanelToolTab('review', null, 'user');
    } else if (this.sidePanelStore.activeTab?.kind === 'review') {
      this.sidePanelStore.dismissPanel();
    }
  }

  public get showPtySheet(): boolean {
    return this.sidePanelStore.isOpen && this.sidePanelStore.activeTab?.kind === 'terminal';
  }

  public set showPtySheet(val: boolean) {
    if (val) {
      this.openSidePanelToolTab('terminal', null, 'user');
    } else if (this.sidePanelStore.activeTab?.kind === 'terminal') {
      this.sidePanelStore.dismissPanel();
    }
  }

  public get showFileExplorerSheet(): boolean {
    const kind = this.sidePanelStore.activeTab?.kind;
    return this.sidePanelStore.isOpen && (kind === 'files' || kind === 'file');
  }

  public set showFileExplorerSheet(val: boolean) {
    if (val) {
      this.openSidePanelToolTab('files', null, 'user');
    } else {
      const kind = this.sidePanelStore.activeTab?.kind;
      if (kind === 'files' || kind === 'file') {
        this.sidePanelStore.dismissPanel();
      }
    }
  }

  public get showWorkspaceBoardSheet(): boolean {
    return this.sidePanelStore.isOpen && this.sidePanelStore.activeTab?.kind === 'board';
  }

  public set showWorkspaceBoardSheet(val: boolean) {
    if (val) {
      this.openSidePanelToolTab('board', null, 'user');
    } else if (this.sidePanelStore.activeTab?.kind === 'board') {
      this.sidePanelStore.dismissPanel();
    }
  }

  public get showSideQuestionSheet(): boolean {
    return this.sidePanelStore.isOpen && this.sidePanelStore.activeTab?.kind === 'side_question';
  }

  public set showSideQuestionSheet(val: boolean) {
    if (val) {
      this.openSidePanelToolTab('side_question', null, 'user');
    } else if (this.sidePanelStore.activeTab?.kind === 'side_question') {
      this.sidePanelStore.dismissPanel();
    }
  }

  public get showAutomationsSheet(): boolean {
    return this.shellStore.isModalKindOpen('automations');
  }

  public set showAutomationsSheet(val: boolean) {
    if (val) {
      this.openAutomationsSheet();
    } else if (this.shellStore.isModalKindOpen('automations')) {
      this.shellStore.closeModal();
    }
  }

  public get showSubagentSheet(): boolean {
    return this.sidePanelStore.isOpen && this.sidePanelStore.activeTab?.kind === 'subagent';
  }

  public set showSubagentSheet(val: boolean) {
    if (!val && this.sidePanelStore.activeTab?.kind === 'subagent') {
      this.sidePanelStore.dismissPanel();
    }
  }

  public handleSchedulerResync(): void {
    this.handleFullResync();
  }

  public handleSchedulerUiPreferencesDirty(): void {
    this.hydrateUiPreferencesFromCore(true);
  }

  public handleSchedulerComposerDraftDirty(hostId: string, scopeKey: string): void {
    const cleanHost = hostId.trim();
    const cleanScope = scopeKey.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    try {
      if (cleanScope === '*') {
        const raw = this.bridge.listSyncedComposerDraftsJson(cleanHost);
        const list = JSON.parse(raw) as SyncedComposerDraftDto[];
        const liveScopes: Set<string> = new Set<string>();
        for (let i = 0; i < list.length; i++) {
          const itemScope = list[i].scope_key.trim();
          if (itemScope.length > 0) {
            liveScopes.add(itemScope);
          }
          this.applyRemoteSyncedComposerDraft(cleanHost, list[i]);
        }
        const prevScopes = this.remoteSyncedComposerScopesByHost.get(cleanHost);
        if (prevScopes !== undefined) {
          const removedScopes: string[] = [];
          prevScopes.forEach((s: string): void => {
            if (!liveScopes.has(s)) {
              removedScopes.push(s);
            }
          });
          for (let i = 0; i < removedScopes.length; i++) {
            this.applyRemoteClearedComposerDraft(cleanHost, removedScopes[i]);
          }
        }
        this.remoteSyncedComposerScopesByHost.set(cleanHost, liveScopes);
        return;
      }
      if (cleanScope.length === 0) {
        return;
      }
      const raw = this.bridge.syncedComposerDraftJson(cleanHost, cleanScope);
      if (raw !== null && raw.length > 0) {
        const draft = JSON.parse(raw) as SyncedComposerDraftDto;
        let known = this.remoteSyncedComposerScopesByHost.get(cleanHost);
        if (known === undefined) {
          known = new Set<string>();
          this.remoteSyncedComposerScopesByHost.set(cleanHost, known);
        }
        known.add(cleanScope);
        this.applyRemoteSyncedComposerDraft(cleanHost, draft);
      } else {
        // Explicit clear/removal broadcast (`text == "" && config == null`): clear local scope!
        const known = this.remoteSyncedComposerScopesByHost.get(cleanHost);
        if (known !== undefined) {
          known.delete(cleanScope);
        }
        this.applyRemoteClearedComposerDraft(cleanHost, cleanScope);
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'handleSchedulerComposerDraftDirty failed', err as Object);
    }
  }

  private applyRemoteClearedComposerDraft(hostId: string, wireScope: string): void {
    const cleanHost = hostId.trim();
    const cleanScope = wireScope.trim();
    if (cleanHost.length === 0 || cleanScope.length === 0) {
      return;
    }
    const isDraftScope = cleanScope === '__draft__';
    const localScopeKey = composerDraftScopeKey(cleanHost, isDraftScope ? '' : cleanScope);
    if (localScopeKey.length === 0) {
      return;
    }
    this.applyingRemoteComposerDraft = true;
    try {
      this.composerStore.applyRemoteTextForScope(localScopeKey, '');
    } finally {
      this.applyingRemoteComposerDraft = false;
    }
  }

  private currentLiveComposerDraftConfig(): ComposerDraftConfigDto {
    const cleanProvider = this.composerProvider.trim();
    const cleanModel = this.composerModel.trim();
    const cleanEffort = this.composerEffort.trim();
    const cleanMode = normalizeModeSlug(this.composerMode);
    return {
      provider: cleanProvider.length > 0 ? cleanProvider : null,
      acp_agent_id: null,
      model: cleanModel.length > 0 ? cleanModel : null,
      effort: cleanEffort.length > 0 ? cleanEffort : null,
      fast_mode: this.composerFastMode,
      mode: cleanMode.length > 0 ? cleanMode : null
    };
  }

  private sendLiveComposerDraftToBridge(
    hostId: string,
    agentId: string,
    text: string,
    immediate: boolean
  ): void {
    if (this.applyingRemoteComposerDraft || this.bridge === null) {
      return;
    }
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const cleanAgent = agentId.trim();
    if (cleanAgent.startsWith('opt_')) {
      return;
    }
    const isDraftScope = cleanAgent.length === 0;
    const wireScope = isDraftScope ? '__draft__' : cleanAgent;
    const req: SyncComposerDraftRequestDto = {
      host_id: cleanHost,
      scope_key: wireScope,
      text: text,
      config: isDraftScope ? this.currentLiveComposerDraftConfig() : null,
      immediate: immediate
    };
    try {
      this.bridge.syncComposerDraftJson(JSON.stringify(req));
    } catch (err) {
      orbitLogWarn('OrbitStore', 'publishLiveComposerDraftForScope failed', err as Object);
    }
  }

  private flushPendingComposerDraftPublish(immediate: boolean = true): void {
    if (this.composerDraftPublishTimerId !== -1) {
      clearTimeout(this.composerDraftPublishTimerId);
      this.composerDraftPublishTimerId = -1;
    }
    const pendingHost = this.pendingComposerDraftHostId;
    const pendingAgent = this.pendingComposerDraftAgentId;
    const pendingText = this.pendingComposerDraftText;
    this.pendingComposerDraftHostId = '';
    this.pendingComposerDraftAgentId = '';
    this.pendingComposerDraftText = '';
    if (pendingHost.length > 0) {
      this.sendLiveComposerDraftToBridge(pendingHost, pendingAgent, pendingText, immediate);
    }
  }

  private publishLiveComposerDraftForScope(
    hostId: string,
    agentId: string,
    text: string,
    immediate: boolean
  ): void {
    if (this.applyingRemoteComposerDraft || this.bridge === null) {
      return;
    }
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const cleanAgent = agentId.trim();
    if (cleanAgent.startsWith('opt_')) {
      return;
    }
    if (immediate) {
      if (
        this.pendingComposerDraftHostId.length > 0 &&
        (this.pendingComposerDraftHostId !== cleanHost || this.pendingComposerDraftAgentId !== cleanAgent)
      ) {
        this.flushPendingComposerDraftPublish(false);
      } else {
        if (this.composerDraftPublishTimerId !== -1) {
          clearTimeout(this.composerDraftPublishTimerId);
          this.composerDraftPublishTimerId = -1;
        }
        this.pendingComposerDraftHostId = '';
        this.pendingComposerDraftAgentId = '';
        this.pendingComposerDraftText = '';
      }
      this.sendLiveComposerDraftToBridge(cleanHost, cleanAgent, text, true);
      return;
    }
    if (
      this.pendingComposerDraftHostId.length > 0 &&
      (this.pendingComposerDraftHostId !== cleanHost || this.pendingComposerDraftAgentId !== cleanAgent)
    ) {
      this.flushPendingComposerDraftPublish(false);
    }
    this.pendingComposerDraftHostId = cleanHost;
    this.pendingComposerDraftAgentId = cleanAgent;
    this.pendingComposerDraftText = text;
    if (this.composerDraftPublishTimerId !== -1) {
      clearTimeout(this.composerDraftPublishTimerId);
    }
    this.composerDraftPublishTimerId = setTimeout((): void => {
      this.composerDraftPublishTimerId = -1;
      this.flushPendingComposerDraftPublish(false);
    }, 120);
  }

  private publishLiveComposerDraft(text: string, immediate: boolean): void {
    const isDraftScope = this.isNewSessionDraft || this.selectedAgentId.trim().length === 0;
    this.publishLiveComposerDraftForScope(
      this.selectedHostId,
      isDraftScope ? '' : this.selectedAgentId,
      text,
      immediate
    );
  }

  private applyRemoteSyncedComposerDraft(hostId: string, draft: SyncedComposerDraftDto): void {
    const cleanHost = hostId.trim();
    const wireScope = draft.scope_key.trim();
    if (cleanHost.length === 0 || wireScope.length === 0) {
      return;
    }
    const isDraftScope = wireScope === '__draft__';
    const localScopeKey = composerDraftScopeKey(cleanHost, isDraftScope ? '' : wireScope);
    if (localScopeKey.length === 0) {
      return;
    }
    this.applyingRemoteComposerDraft = true;
    try {
      this.composerStore.applyRemoteTextForScope(localScopeKey, draft.text ?? '');
      if (
        isDraftScope &&
        draft.config !== undefined &&
        draft.config !== null &&
        cleanHost === this.selectedHostId.trim() &&
        (this.isNewSessionDraft || this.selectedAgentId.trim().length === 0)
      ) {
        const cfg = draft.config;
        const nextProvider =
          cfg.provider !== undefined && cfg.provider !== null && cfg.provider.trim().length > 0
            ? cfg.provider.trim()
            : this.composerProvider;
        const providerChanged = nextProvider !== this.composerProvider;
        const desiredModel =
          cfg.model !== undefined
            ? (cfg.model !== null ? cfg.model.trim() : '')
            : (providerChanged ? '' : this.composerModel);
        const desiredEffort =
          cfg.effort !== undefined
            ? (cfg.effort !== null ? cfg.effort.trim() : '')
            : (providerChanged ? '' : this.composerEffort);
        const resolved = this.resolveDefaultModelAndEffort(
          nextProvider,
          desiredModel,
          desiredEffort
        );
        if (this.composerProvider !== nextProvider) {
          this.composerProvider = nextProvider;
        }
        const resolvedModel =
          desiredModel.length > 0 && resolved.model.length === 0 ? desiredModel : resolved.model;
        if (this.composerModel !== resolvedModel) {
          this.composerModel = resolvedModel;
        }
        const resolvedEffort =
          desiredEffort.length > 0 && resolved.effort.length === 0 ? desiredEffort : resolved.effort;
        if (this.composerEffort !== resolvedEffort) {
          this.composerEffort = resolvedEffort;
        }
        // Protect remote-synced `__draft__` selection from being clobbered by local host defaults
        // on the very next `host_changed` / `onHostDetailLoaded` refresh (P0-5).
        this.hasUserCustomizedDraftModel = true;
        this.draftSelectionByProvider.set(this.composerProvider, {
          model: this.composerModel,
          effort: this.composerEffort
        });
        if (cfg.mode !== undefined && cfg.mode !== null && cfg.mode.trim().length > 0) {
          const nextMode = normalizeModeSlug(cfg.mode);
          if (this.composerMode !== nextMode) {
            this.composerMode = nextMode;
          }
        }
        if (cfg.fast_mode !== undefined && cfg.fast_mode !== null) {
          const nextFast =
            cfg.fast_mode === true &&
            this.providerModelSupportsFastMode(this.composerProvider, this.composerModel);
          if (this.composerFastMode !== nextFast) {
            this.composerFastMode = nextFast;
          }
        }
      }
    } finally {
      this.applyingRemoteComposerDraft = false;
    }
  }

  private hydrateSyncedDraftForScope(hostId: string, agentId: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    const wireScope = agentId.trim().length > 0 ? agentId.trim() : '__draft__';
    try {
      const raw = this.bridge.syncedComposerDraftJson(cleanHost, wireScope);
      if (raw !== null && raw.length > 0) {
        const draft = JSON.parse(raw) as SyncedComposerDraftDto;
        if (draft.updated_at_ms > 0) {
          let known = this.remoteSyncedComposerScopesByHost.get(cleanHost);
          if (known === undefined) {
            known = new Set<string>();
            this.remoteSyncedComposerScopesByHost.set(cleanHost, known);
          }
          known.add(wireScope);
          this.applyRemoteSyncedComposerDraft(cleanHost, draft);
        }
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'hydrateSyncedDraftForScope failed', err as Object);
    }
  }

  private agentConfigScopeKey(hostId: string, agentId: string): string {
    return `${hostId.trim()}::${agentId.trim()}`;
  }

  public getAgentConfigWriteSeqForScope(hostId: string, agentId: string): number {
    if (hostId.trim().length === 0 || agentId.trim().length === 0) {
      return 0;
    }
    return this.agentConfigWriteSeqByScope.get(this.agentConfigScopeKey(hostId, agentId)) ?? 0;
  }

  private bumpAgentConfigWriteSeq(hostId: string, agentId: string): void {
    if (hostId.trim().length === 0 || agentId.trim().length === 0) {
      return;
    }
    const key = this.agentConfigScopeKey(hostId, agentId);
    this.agentConfigWriteSeqByScope.set(key, (this.agentConfigWriteSeqByScope.get(key) ?? 0) + 1);
  }

  private snapshotAgentConfigWriteSeqs(): Map<string, number> {
    const copy: Map<string, number> = new Map<string, number>();
    this.agentConfigWriteSeqByScope.forEach((seq: number, key: string): void => {
      copy.set(key, seq);
    });
    return copy;
  }

  private applyAuthoritativeAgentConfigToComposer(
    agent: AgentCardDto,
    forceModelSync: boolean,
    skipComposerConfigSync: boolean = false
  ): boolean {
    const prevAgent = this.currentAgent;
    const incomingModel = (agent.model ?? '').trim();
    const incomingEffort = (agent.effort ?? '').trim();
    const preserveInFlightConfig =
      skipComposerConfigSync &&
      !forceModelSync &&
      this.selectedAgentId === agent.agent_id;
    if (preserveInFlightConfig) {
      agent.provider = this.composerProvider;
      agent.model = this.composerModel.trim().length > 0 ? this.composerModel.trim() : null;
      agent.effort = this.composerEffort.trim().length > 0 ? this.composerEffort.trim() : null;
      agent.fast_mode = this.composerFastMode;
    }
    const modelChanged =
      !preserveInFlightConfig &&
      (forceModelSync ||
        prevAgent === null ||
        prevAgent.agent_id !== agent.agent_id ||
        prevAgent.provider !== agent.provider ||
        prevAgent.model !== agent.model ||
        prevAgent.effort !== agent.effort ||
        this.composerProvider !== agent.provider ||
        (incomingModel.length > 0 && this.composerModel !== incomingModel) ||
        (incomingEffort.length > 0 && this.composerEffort !== incomingEffort));
    const agentCardChanged = !agentCardsEquivalent(prevAgent, agent);
    if (agentCardChanged) {
      this.currentAgent = agent;
    }
    if (modelChanged) {
      if (this.composerProvider !== agent.provider) {
        this.composerProvider = agent.provider;
      }
      const resolved = this.resolveDefaultModelAndEffort(
        agent.provider,
        agent.model ?? '',
        agent.effort ?? ''
      );
      const nextModel = (
        agent.model !== null &&
        agent.model !== undefined &&
        agent.model.trim().length > 0 &&
        resolved.model.length === 0
      )
        ? agent.model
        : resolved.model;
      if (this.composerModel !== nextModel) {
        this.composerModel = nextModel;
      }
      const nextEffort = (
        agent.effort !== null &&
        agent.effort !== undefined &&
        agent.effort.trim().length > 0 &&
        resolved.effort.length === 0
      )
        ? agent.effort
        : resolved.effort;
      if (this.composerEffort !== nextEffort) {
        this.composerEffort = nextEffort;
      }
    }
    const nextMode = normalizeModeSlug(agent.mode);
    if (this.composerMode !== nextMode) {
      this.composerMode = nextMode;
    }
    if (!preserveInFlightConfig) {
      const nextFast =
        agent.fast_mode === true &&
        this.providerModelSupportsFastMode(this.composerProvider, this.composerModel);
      if (this.composerFastMode !== nextFast) {
        this.composerFastMode = nextFast;
      }
    }
    return agentCardChanged;
  }

  public handleStageDeltaAppliedFromStore(
    session: OrbitStageSession,
    delta: AgentStageDeltaDto,
    startedConfigWriteSeq: number = -1
  ): void {
    this.onStageDeltaApplied(session, delta, startedConfigWriteSeq);
  }

  // Facade accessors delegating cleanly to domain sub-stores

  public get hosts(): HostCardDto[] {
    return this.fleetStore.hosts;
  }

  public get projects(): ClientProjectDto[] {
    return this.fleetStore.projects;
  }

  public get totalPendingApprovals(): number {
    return this.fleetStore.totalPendingApprovals;
  }

  public get selectedHostId(): string {
    return this.fleetStore.selectedHostId;
  }

  public get currentHostDetail(): HostDetailDto | null {
    return this.fleetStore.currentHostDetail;
  }

  public get sidebarView(): FleetSidebarDto | null {
    return this.fleetStore.sidebarView;
  }

  public get sidebarProjectSort(): string {
    return this.fleetStore.sidebarProjectSort;
  }

  public set sidebarProjectSort(val: string) {
    this.fleetStore.sidebarProjectSort = val;
  }

  public get sidebarThreadFilter(): string {
    return this.fleetStore.sidebarThreadFilter;
  }

  public set sidebarThreadFilter(val: string) {
    this.fleetStore.sidebarThreadFilter = val;
  }

  public get sidebarSearchQuery(): string {
    return this.fleetStore.sidebarSearchQuery;
  }

  public set sidebarSearchQuery(val: string) {
    this.fleetStore.sidebarSearchQuery = val;
  }

  public get stageRevision(): number {
    return this.stageStore.activeRevision;
  }

  public get activeStageTurnKey(): string {
    return this.stageStore.activeTurnKey;
  }

  public get stageTurns(): OrbitStageTurnModel[] {
    return this.stageStore.activeSession !== null
      ? this.stageStore.activeSession.turns
      : EMPTY_STAGE_TURNS;
  }

  public get stageRows(): OrbitStageRow[] {
    return this.stageStore.activeSession !== null
      ? this.stageStore.activeSession.stageRows
      : EMPTY_STAGE_ROWS;
  }

  public get hasStageRows(): boolean {
    return this.stageStore.activeSession !== null && this.stageStore.activeSession.hasStageRows;
  }

  public get stageRowsDataSource(): OrbitStageRowsDataSource {
    return this.stageStore.activeSession !== null
      ? this.stageStore.activeSession.stageRowsDataSource
      : EMPTY_STAGE_ROWS_DATA_SOURCE;
  }

  public get pendingPermissions(): OrbitTimelineItemModel[] {
    return this.stageStore.activeSession !== null
      ? this.stageStore.activeSession.pendingPermissions
      : EMPTY_TIMELINE_MODELS;
  }

  public get pendingQuestions(): OrbitTimelineItemModel[] {
    return this.stageStore.activeSession !== null
      ? this.stageStore.activeSession.pendingQuestions
      : EMPTY_TIMELINE_MODELS;
  }

  public get stagePendingPlanApproval(): PendingPlanApprovalDto | null {
    return this.stageStore.activePendingPlanApproval;
  }

  public get stagePlanSteps(): SessionPlanStepDto[] {
    const insights = this.stageStore.activeSession?.insights ?? null;
    return insights !== null && insights.plan_steps !== undefined
      ? insights.plan_steps
      : EMPTY_PLAN_STEPS;
  }

  public get stageSubagents(): SessionSubagentEntryDto[] {
    const insights = this.stageStore.activeSession?.insights ?? null;
    return insights !== null && insights.subagents !== undefined
      ? insights.subagents
      : EMPTY_SUBAGENTS;
  }

  public get stageBackgroundTasks(): SessionBackgroundTaskDto[] {
    const insights = this.stageStore.activeSession?.insights ?? null;
    return insights !== null && insights.background_tasks !== undefined
      ? insights.background_tasks
      : EMPTY_BACKGROUND_TASKS;
  }

  public getScopedBackgroundTasksForSession(
    hostId: string,
    agentId: string
  ): SessionBackgroundTaskDto[] {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return EMPTY_BACKGROUND_TASKS;
    }
    const sess = this.stageStore.getSession(cleanHost, cleanAgent);
    const insights = sess !== null ? sess.insights : null;
    return insights !== null && insights.background_tasks !== undefined
      ? insights.background_tasks
      : EMPTY_BACKGROUND_TASKS;
  }

  public getScopedArmedConditionalTimerCount(hostId: string, agentId: string): number {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return 0;
    }
    const timers: ConditionalTimerRecordDto[] =
      cleanHost === this.selectedHostId
        ? this.conditionalTimers
        : (this.fleetStore.getCachedHostDetail(cleanHost)?.conditional_timers ?? []);
    let armed = 0;
    for (let i = 0; i < timers.length; i += 1) {
      if (
        timers[i].agent_id === cleanAgent &&
        timers[i].state.trim().toLowerCase() === 'armed'
      ) {
        armed += 1;
      }
    }
    return armed;
  }

  public hasScopedStandaloneActiveGoal(
    hostId: string,
    agentId: string,
    excludeVisibleShelfGoal: boolean
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return false;
    }
    let visibleShelfGoalId = '';
    if (
      excludeVisibleShelfGoal &&
      cleanHost === this.selectedHostId &&
      cleanAgent === this.selectedAgentId
    ) {
      const activeShelfGoal = this.activeSessionGoal();
      if (
        activeShelfGoal !== null &&
        (activeShelfGoal.status === 'running' || activeShelfGoal.status === 'verifying')
      ) {
        let isDismissed = false;
        for (let d = 0; d < this.dismissedGoalIds.length; d += 1) {
          if (this.dismissedGoalIds[d] === activeShelfGoal.goal_id) {
            isDismissed = true;
            break;
          }
        }
        if (!isDismissed) {
          visibleShelfGoalId = activeShelfGoal.goal_id;
        }
      }
    }
    const goals: GoalRunRecordDto[] =
      cleanHost === this.selectedHostId
        ? this.goalRuns
        : (this.fleetStore.getCachedHostDetail(cleanHost)?.goal_runs ?? []);
    for (let i = 0; i < goals.length; i += 1) {
      const g = goals[i];
      if (
        g.agent_id === cleanAgent &&
        (g.status === 'running' || g.status === 'verifying') &&
        g.goal_id !== visibleShelfGoalId
      ) {
        return true;
      }
    }
    return false;
  }

  public get stageHasOlderHistory(): boolean {
    const sess = this.stageStore.activeSession;
    return sess !== null ? (sess.hasOlderTurns || sess.hasOlderHistory) : false;
  }

  public get stageLoadingOlder(): boolean {
    return this.stageStore.activeSession !== null ? this.stageStore.activeSession.loadingOlder : false;
  }

  public get stageOldestLoadedSeq(): number {
    return this.stageStore.activeSession !== null ? this.stageStore.activeSession.oldestLoadedSeq : 0;
  }

  public get sessionDiffs(): DiffFileDto[] {
    return this.stageStore.activeSession !== null
      ? this.stageStore.activeSession.sessionDiffs
      : EMPTY_DIFF_FILES;
  }

  public get briefing(): PersonalAgentBriefingDto | null {
    return this.personalAgentStore.briefing;
  }

  public get briefingNeedsYou(): BriefingDecisionDto[] {
    return this.personalAgentStore.needsYou;
  }

  public get personalAgentActivity(): PersonalAgentActivityEntryDto[] {
    return this.personalAgentStore.activity;
  }

  public get routerHosts(): RouterHostCapabilitiesDto[] {
    return this.personalAgentStore.routerHosts;
  }

  public set routerHosts(val: RouterHostCapabilitiesDto[]) {
    this.personalAgentStore.setRouterHosts(val);
  }

  public get activeRouterStatus(): RouterStatusSnapshotDto | null {
    return this.personalAgentStore.activeRouterStatus;
  }

  public set activeRouterStatus(val: RouterStatusSnapshotDto | null) {
    this.personalAgentStore.activeRouterStatus = val;
  }

  public get primaryRouterHostId(): string {
    return this.personalAgentStore.primaryRouterHostId;
  }

  public set primaryRouterHostId(val: string) {
    this.personalAgentStore.primaryRouterHostId = val;
  }

  public get fleetMeshPeers(): OrbitMeshPeerRow[] {
    return this.personalAgentStore.fleetMeshPeers;
  }

  public set fleetMeshPeers(val: OrbitMeshPeerRow[]) {
    this.personalAgentStore.fleetMeshPeers = val;
  }

  public get routerMeshBusy(): boolean {
    return this.personalAgentStore.busy;
  }

  public set routerMeshBusy(val: boolean) {
    this.personalAgentStore.busy = val;
  }

  public get composerText(): string {
    return this.composerStore.text;
  }

  public set composerText(val: string) {
    const changed = this.composerStore.text !== val;
    this.composerStore.setText(val);
    if (changed && !this.applyingRemoteComposerDraft) {
      this.publishLiveComposerDraft(val, val.length === 0);
    }
  }

  public get activeSlashDirective(): string {
    return this.composerStore.slashDirective;
  }

  public set activeSlashDirective(val: string) {
    this.composerStore.setSlashDirective(val);
  }

  public flushComposerDraftNow(): void {
    this.flushPendingComposerDraftPublish(true);
    this.composerStore.flushNow();
  }

  public stageTailLimit(): number {
    return resolveStageTailLimit(this.windowWidthVp);
  }

  public bindUIContext(ctx: UIContext | null): void {
    this.boundUiContext = ctx;
    this.eventScheduler.bindUIContext(ctx);
  }

  public static getInstance(): OrbitHarmonyStore {
    if (OrbitHarmonyStore.instance === null) {
      OrbitHarmonyStore.instance = new OrbitHarmonyStore();
    }
    return OrbitHarmonyStore.instance;
  }

  public initializeWithTestBridge(bridge: OrbitCoreBridge): void {
    if (this.bridge !== null) {
      if (this.pendingDeepLink.length > 0) {
        const uri = this.pendingDeepLink;
        const evKind = this.pendingDeepLinkEventKind;
        const linkNavSeq = this.pendingDeepLinkNavSeq;
        this.pendingDeepLink = '';
        this.pendingDeepLinkEventKind = '';
        this.pendingDeepLinkNavSeq = 0;
        if (linkNavSeq === this.navigationSeq) {
          this.handleDeepLinkUri(uri, evKind);
        }
      }
      return;
    }
    this.initializeWithBridgeInternal(bridge, false);
  }

  public initialize(dbPath: string, masterKeyB64: string = ''): void {
    if (this.pinnedThreadsFilePath.length === 0 && dbPath.length > 0) {
      this.pinnedThreadsFilePath = `${dbPath}.pinned_threads.json`;
    }
    if (this.draftPrefsFilePath.length === 0 && dbPath.length > 0) {
      this.draftPrefsFilePath = `${dbPath}.draft_prefs.json`;
      if (!this.draftPrefsLoaded) {
        this.loadDraftPrefsFromDisk();
      }
    }
    if (this.bridge !== null) {
      if (this.pendingDeepLink.length > 0) {
        const uri = this.pendingDeepLink;
        const evKind = this.pendingDeepLinkEventKind;
        const linkNavSeq = this.pendingDeepLinkNavSeq;
        const reqId = this.pendingDeepLinkRequestId;
        const seq = this.pendingDeepLinkSeq;
        this.pendingDeepLink = '';
        this.pendingDeepLinkEventKind = '';
        this.pendingDeepLinkNavSeq = 0;
        this.pendingDeepLinkRequestId = '';
        this.pendingDeepLinkSeq = 0;
        if (linkNavSeq === this.navigationSeq) {
          this.handleDeepLinkUri(uri, evKind, reqId, seq);
        }
      }
      return;
    }
    try {
      const opened = OrbitCoreBridge.openWithMasterKeyOrFallback(dbPath, masterKeyB64);
      this.initializeWithBridgeInternal(opened, true);
    } catch (e) {
      this.nativeAvailable = false;
      const msg = (e as Error).message;
      this.statusNote = msg !== undefined && msg.length > 0
        ? `Preview mode (${msg})`
        : 'Preview mode (liborbit_ohos.so not loaded)';
    }
  }

  private initializeWithBridgeInternal(bridge: OrbitCoreBridge, migrateLegacyPrefs: boolean): void {
    this.bridge = bridge;
    this.nativeAvailable = true;
    this.stageStore.bindBridge(this.bridge);
    this.stageStore.setTailLimit(this.stageTailLimit());
    this.fleetStore.bindBridge(this.bridge);
    this.personalAgentStore.bindBridge(this.bridge);
    this.composerStore.bindBridge(this.bridge);

    // Subscribe to Rust core events and launch TCP/TLS/Noise host handshakes IMMEDIATELY
    // so network latency overlaps completely with local SQLite/catalog/UI-prefs hydration.
    this.bridge.subscribeEvents((err: Error | null, payloadJson: string) => {
      if (err !== null || payloadJson.length === 0) {
        return;
      }
      this.eventScheduler.enqueue(payloadJson);
    });
    if (!this.draftPrefsLoaded) {
      this.loadDraftPrefsFromDisk();
    }
    this.seedLegacyUiPreferencesToCore();
    this.hydrateUiPreferencesFromCore(false);
    if (this.defaultPermissionMode !== 'plan') {
      try {
        this.bridge.setAccountDefaultMode(
          this.defaultPermissionMode,
          this.defaultPermissionModeUpdatedAtMs
        );
      } catch (err) {
        orbitLogWarn('OrbitStore', 'Failed to sync default permission mode on bootstrap', err as Object);
      }
    }
    this.bridge.connectAllHosts();

    this.composerStore.hydrate();
    if (this.composerStore.consumeLastSanitizeTruncated()) {
      this.showToastResource($r('app.string.composer_draft_truncated_toast'), false);
    }

    if (migrateLegacyPrefs && !this.prefsStore.hasMigratedThreadPrefsV1()) {
      const legacyPinned = this.prefsStore.loadPinnedThreads(this.pinnedThreadsFilePath);
      if (legacyPinned.length > 0) {
        const nowMs = Date.now();
        const seeds: ThreadPrefSeedDto[] = [];
        for (let i = 0; i < legacyPinned.length; i++) {
          const composite = legacyPinned[i];
          const sep = composite.indexOf('::');
          if (sep > 0 && sep + 2 < composite.length) {
            seeds.push({
              host_id: composite.substring(0, sep),
              agent_id: composite.substring(sep + 2),
              seen_seq: 0,
              is_pinned: true,
              pinned_order: i,
              updated_at_ms: nowMs
            });
          }
        }
        if (seeds.length > 0) {
          this.bridge.seedThreadPrefsJson(JSON.stringify(seeds));
        }
      }
      this.prefsStore.markMigratedThreadPrefsV1();
    }

    try {
      this.cachedFallbackCatalogs = JSON.parse(
        this.bridge.fallbackProviderCatalogsJson()
      ) as ProviderModelCatalogDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'Failed to parse fallback catalogs', err as Object);
    }
    try {
      const fetchedSlash = JSON.parse(
        this.bridge.slashCommandsJson('harmony', null)
      ) as SlashCommandDto[];
      this.baseSlashCommands = fetchedSlash;
      this.slashCommands = fetchedSlash;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'Failed to parse slash commands', err as Object);
    }

    this.reloadFleet();
    this.refreshSidebar();
    this.hydratePrimaryRouterSelection(true);
    this.personalAgentStore.refreshBriefing(true);
    if (this.deferredCloudSyncTimerId !== -1) {
      clearTimeout(this.deferredCloudSyncTimerId);
    }
    this.deferredCloudSyncTimerId = setTimeout((): void => {
      this.deferredCloudSyncTimerId = -1;
      if (!this.isAppInBackground) {
        this.refreshCloudSyncStatus();
      }
    }, 120);
    if (this.pushToken.length > 0) {
      this.syncPushTokenToAllHosts(false);
    }
    if (this.pendingDeepLink.length > 0) {
      const uri = this.pendingDeepLink;
      const evKind = this.pendingDeepLinkEventKind;
      const linkNavSeq = this.pendingDeepLinkNavSeq;
      const reqId = this.pendingDeepLinkRequestId;
      const seq = this.pendingDeepLinkSeq;
      this.pendingDeepLink = '';
      this.pendingDeepLinkEventKind = '';
      this.pendingDeepLinkNavSeq = 0;
      this.pendingDeepLinkRequestId = '';
      this.pendingDeepLinkSeq = 0;
      if (linkNavSeq === this.navigationSeq) {
        this.handleDeepLinkUri(uri, evKind, reqId, seq);
      }
      // Pre-warm remaining paired hosts after the deep-link target host starts loading
      // so cold-start deep links never issue a duplicate `hostDetailJsonAsync` for TARGET.
      this.fleetStore.ensureAllHostsDetailsAsync();
    }
    if (this.pendingReplayFramesJson.length > 0) {
      const rHost = this.pendingReplayHostId;
      const rAgent = this.pendingReplayAgentId;
      const rFrames = this.pendingReplayFramesJson;
      this.pendingReplayHostId = '';
      this.pendingReplayAgentId = '';
      this.pendingReplayFramesJson = '';
      this.startDebugStageReplay(rHost, rAgent, rFrames);
    }
  }

  // Theme & Layout Management

  public bindPreferencesBackendForTest(backend: OrbitKeyValuePrefsBackend | null): void {
    this.prefsStore.bindTestBackend(backend);
    this.draftPrefsLoaded = false;
    this.loadDraftPrefsFromDisk();
  }

  public unbindAbilityContext(ctx: common.Context): void {
    if (this.abilityContext === ctx) {
      this.abilityContext = undefined;
    }
  }

  public bindContext(ctx: common.Context): void {
    this.abilityContext = ctx;
    this.cachedLocalNotificationCopy = null;
    setStageResourceResolver((res: Resource): string => this.resolveResourceText(res, ''));
    this.prefsStore.init(ctx);
    this.primaryRouterHostId = this.prefsStore.getPrimaryRouterHostId();
    this.appCacheDir = ctx.cacheDir;
    OrbitDiagramSvgCache.getInstance().init(ctx.cacheDir);
    this.appLanguage = normalizeOrbitAppLanguage(this.prefsStore.getAppLanguage());
    this.activeTurnSendBehavior = this.prefsStore.getActiveTurnSendBehavior();
    this.enterToSend = this.prefsStore.getEnterToSend();
    this.stepDisplayMode = this.prefsStore.getStepDisplayMode();
    this.coalesceExploration = stepDisplayModeCoalesces(this.stepDisplayMode);
    this.dismissedGoalIds = this.prefsStore.loadDismissedGoalIds();
    this.shellStore.bindWidthStorage(this.prefsStore);
    this.sidePanelStore.bindStorage(this.prefsStore);
    this.sidePanelStore.setCompactViewport(this.shellStore.breakpoint === 'sm');
    this.sidePanelStore.hydrate();
    this.sidePanelStore.setDefaultWidthVp(this.shellStore.sidePanelWidthVp);
    this.hydratePushPreferencesFromStorage();
    this.loadDraftPrefsFromDisk();
  }

  public bindApplicationContext(ctx: common.ApplicationContext): void {
    this.appContext = ctx;
    orbitBindThemeApplicationContext(ctx);
  }

  public applyPersistedThemeMode(): void {
    const saved = orbitNormalizeThemeMode(this.prefsStore.getThemeMode());
    this.themeMode = saved;
    this.palette = resolveOrbitPalette(this.themeMode, this.systemIsDark);
    orbitSetThemeModePreference(saved);
    orbitApplyAppColorMode();
    // Read `this.palette.isDark` after `orbitApplyAppColorMode()` because
    // `setColorMode()` can synchronously trigger `onConfigurationUpdate()` and
    // update `this.palette` to the resolved system color mode.
    orbitApplyWindowSystemBars(this.palette.isDark);
    if (this.appLanguage !== 'system') {
      applyNativeAppLanguage(this.appLanguage, this.appContext);
    }
  }

  private pushUiPreferencesPatch(patch: Record<string, Object>): void {
    if (this.applyingUiPreferences || this.bridge === null) {
      return;
    }
    try {
      this.bridge.updateUiPreferencesJson(JSON.stringify(patch));
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updateUiPreferencesJson failed', err as Object);
    }
  }

  private wireLocaleFromHarmonyLanguage(lang: string): string | null {
    if (lang === 'system') {
      return 'system';
    }
    if (lang === 'zh_CN') {
      return 'zh-CN';
    }
    if (lang === 'ja_JP') {
      return 'ja';
    }
    if (lang === 'en') {
      return 'en';
    }
    return null;
  }

  private harmonyLanguageFromWireLocale(wire: string): string | null {
    const clean = wire.trim();
    if (clean === 'system' || clean === '') {
      return 'system';
    }
    if (clean === 'zh-CN' || clean === 'zh_CN' || clean === 'zh-Hans') {
      return 'zh_CN';
    }
    if (clean === 'ja' || clean === 'ja_JP' || clean === 'ja-JP') {
      return 'ja_JP';
    }
    if (clean === 'en') {
      return 'en';
    }
    return null;
  }

  private seedLegacyUiPreferencesToCore(): void {
    if (this.bridge === null) {
      return;
    }
    try {
      const patch: Record<string, Object> = {};
      let hasAny = false;
      const loadedDraft = this.prefsStore.loadDraftPrefs(this.draftPrefsFilePath);
      if (loadedDraft !== null) {
        if (loadedDraft.sidebarProjectSort === 'name' || loadedDraft.sidebarProjectSort === 'alphabetical') {
          patch['sidebar_sort_mode'] = 'alphabetical';
          hasAny = true;
        } else if (loadedDraft.sidebarProjectSort === 'manual' || loadedDraft.sidebarProjectSort === 'recent') {
          patch['sidebar_sort_mode'] = loadedDraft.sidebarProjectSort;
          hasAny = true;
        }
        if (loadedDraft.sidebarThreadFilter === 'all' || loadedDraft.sidebarThreadFilter === 'active_unread') {
          patch['sidebar_filter_mode'] = loadedDraft.sidebarThreadFilter;
          hasAny = true;
        }
        if (loadedDraft.permissionMode === 'worktree' || loadedDraft.permissionMode === 'local') {
          patch['default_use_worktree'] = loadedDraft.permissionMode === 'worktree';
          hasAny = true;
        }
      }
      const savedSend = this.prefsStore.getSavedActiveTurnSendBehavior();
      if (savedSend !== null) {
        patch['active_turn_send_behavior'] = savedSend;
        hasAny = true;
      }
      const savedStepMode = this.prefsStore.getSavedStepDisplayMode();
      if (savedStepMode !== null) {
        patch['step_display_mode'] = savedStepMode;
        patch['coalesce_exploration'] = stepDisplayModeCoalesces(savedStepMode);
        hasAny = true;
      }
      const savedTheme = this.prefsStore.getSavedThemeMode();
      if (savedTheme === 'system' || savedTheme === 'light' || savedTheme === 'dark') {
        patch['theme_mode'] = savedTheme;
        hasAny = true;
      }
      const savedLang = this.prefsStore.getSavedAppLanguage();
      if (savedLang !== null) {
        const wireLocale = this.wireLocaleFromHarmonyLanguage(savedLang);
        if (wireLocale !== null) {
          patch['locale'] = wireLocale;
          hasAny = true;
        }
      }
      if (this.dismissedGoalIds.length > 0) {
        patch['dismissed_goal_ids_add'] = this.dismissedGoalIds.slice();
        hasAny = true;
      }
      if (hasAny) {
        this.bridge.seedUiPreferencesJson(JSON.stringify(patch));
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'seedUiPreferencesJson failed', err as Object);
    }
  }

  public hydrateUiPreferencesFromCore(refreshSidebarAfter: boolean = true): void {
    if (this.bridge === null) {
      return;
    }
    try {
      const raw = this.bridge.getUiPreferencesJson();
      if (raw.length === 0) {
        return;
      }
      const prefs = JSON.parse(raw) as ClientUiPreferencesDto;
      if (typeof prefs.updated_at_ms !== 'number' || prefs.updated_at_ms <= 0) {
        return;
      }
      this.applyingUiPreferences = true;
      try {
        let sidebarChanged = false;
        let draftPrefsChanged = false;
        const nextSort = prefs.sidebar_sort_mode === 'alphabetical' || prefs.sidebar_sort_mode === 'manual'
          ? prefs.sidebar_sort_mode
          : 'recent';
        if (this.sidebarProjectSort !== nextSort) {
          this.sidebarProjectSort = nextSort;
          sidebarChanged = true;
          draftPrefsChanged = true;
        }
        const nextFilter = prefs.sidebar_filter_mode === 'active_unread' ? 'active_unread' : 'all';
        if (this.sidebarThreadFilter !== nextFilter) {
          this.sidebarThreadFilter = nextFilter;
          sidebarChanged = true;
          draftPrefsChanged = true;
        }
        const nextCollapsedProjects = Array.isArray(prefs.collapsed_project_ids) ? prefs.collapsed_project_ids : [];
        const nextCollapsedWorkspaces = Array.isArray(prefs.collapsed_workspace_ids) ? prefs.collapsed_workspace_ids : [];
        const nextHiddenKeys = Array.isArray(prefs.hidden_project_keys) ? prefs.hidden_project_keys : [];
        const treeChanged = this.fleetStore.applySyncedUiPrefsState(
          nextCollapsedProjects,
          nextCollapsedWorkspaces,
          nextHiddenKeys
        );
        if (treeChanged) {
          this.collapsedProjectIds = nextCollapsedProjects.slice();
          this.collapsedWorkspaceIds = nextCollapsedWorkspaces.slice();
          sidebarChanged = true;
        }
        const nextSend: ActiveTurnSendBehavior = prefs.active_turn_send_behavior === 'steer' ? 'steer' : 'queue';
        if (this.activeTurnSendBehavior !== nextSend) {
          this.activeTurnSendBehavior = nextSend;
          this.prefsStore.setActiveTurnSendBehavior(nextSend);
        }
        const parsedStepMode = normalizeStepDisplayMode(prefs.step_display_mode);
        const nextStepMode: StepDisplayMode = parsedStepMode !== null
          ? parsedStepMode
          : (prefs.coalesce_exploration === false ? 'always_expanded' : 'expand_active');
        const nextCoalesce = stepDisplayModeCoalesces(nextStepMode);
        if (this.stepDisplayMode !== nextStepMode || this.coalesceExploration !== nextCoalesce) {
          this.stepDisplayMode = nextStepMode;
          this.coalesceExploration = nextCoalesce;
          this.prefsStore.setStepDisplayMode(nextStepMode);
        }
        if (typeof prefs.default_use_worktree === 'boolean' && this.draftUseWorktree !== prefs.default_use_worktree) {
          this.draftUseWorktree = prefs.default_use_worktree;
          draftPrefsChanged = true;
        }
        if (
          typeof prefs.default_session_mode === 'string' &&
          prefs.default_session_mode.length > 0 &&
          prefs.default_session_mode !== 'plan' &&
          (this.isNewSessionDraft || this.selectedAgentId.length === 0)
        ) {
          const normMode = normalizeModeSlug(prefs.default_session_mode);
          if (this.composerMode !== normMode) {
            this.composerMode = normMode;
          }
        }
        if (prefs.theme_mode === 'system' || prefs.theme_mode === 'light' || prefs.theme_mode === 'dark') {
          if (this.themeMode !== prefs.theme_mode) {
            this.themeMode = prefs.theme_mode;
            this.palette = resolveOrbitPalette(this.themeMode, this.systemIsDark);
            this.prefsStore.setThemeMode(prefs.theme_mode);
            orbitSetThemeModePreference(prefs.theme_mode);
            orbitApplyAppColorMode();
            orbitApplyWindowSystemBars(this.palette.isDark);
          }
        }
        if (typeof prefs.locale === 'string') {
          const mappedLang = this.harmonyLanguageFromWireLocale(prefs.locale);
          if (mappedLang !== null && this.appLanguage !== mappedLang) {
            this.appLanguage = mappedLang;
            this.prefsStore.setAppLanguage(mappedLang);
            applyNativeAppLanguage(mappedLang, this.appContext);
          }
        }
        if (Array.isArray(prefs.dismissed_goal_ids) && prefs.dismissed_goal_ids.length > 0) {
          let merged = this.dismissedGoalIds.slice();
          let dismissedChanged = false;
          for (let i = 0; i < prefs.dismissed_goal_ids.length; i += 1) {
            const gid = prefs.dismissed_goal_ids[i].trim();
            if (gid.length > 0 && merged.indexOf(gid) < 0) {
              merged = addDismissedGoalId(merged, gid);
              dismissedChanged = true;
            }
          }
          if (dismissedChanged) {
            this.dismissedGoalIds = merged;
            this.prefsStore.saveDismissedGoalIds(merged);
          }
        }
        if (draftPrefsChanged) {
          this.saveDraftPrefsToDisk();
        }
        if (refreshSidebarAfter && sidebarChanged) {
          this.refreshSidebar();
        }
        this.hydratePrimaryRouterSelection(false);
      } finally {
        this.applyingUiPreferences = false;
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'hydrateUiPreferencesFromCore failed', err as Object);
    }
  }

  public setThemeMode(mode: string): void {
    const normalized = orbitNormalizeThemeMode(mode);
    this.themeMode = normalized;
    this.palette = resolveOrbitPalette(this.themeMode, this.systemIsDark);
    this.prefsStore.setThemeMode(normalized);
    orbitSetThemeModePreference(normalized);
    orbitApplyAppColorMode();
    orbitApplyWindowSystemBars(this.palette.isDark);
    const themePatch: Record<string, Object> = {};
    themePatch['theme_mode'] = normalized;
    this.pushUiPreferencesPatch(themePatch);
    this.triggerHaptic('selection');
  }

  public setAppLanguage(lang: string): void {
    const normalized = normalizeOrbitAppLanguage(lang);
    this.appLanguage = normalized;
    this.prefsStore.setAppLanguage(normalized);
    applyNativeAppLanguage(normalized, this.appContext);
    invalidateStageResourceCache();
    clearStyledTextCaches();
    const wireLocale = this.wireLocaleFromHarmonyLanguage(normalized);
    if (wireLocale !== null) {
      const localePatch: Record<string, Object> = {};
      localePatch['locale'] = wireLocale;
      this.pushUiPreferencesPatch(localePatch);
    }
    this.triggerHaptic('selection');
  }

  public onLocaleUpdated(): void {
    this.cachedLocalNotificationCopy = null;
    invalidateStageResourceCache();
    clearStyledTextCaches();
  }

  private flushPendingSeenMark(): void {
    if (this.pendingSeenMarkTimerId !== -1) {
      clearTimeout(this.pendingSeenMarkTimerId);
      this.pendingSeenMarkTimerId = -1;
    }
    const hostId = this.pendingSeenMarkHostId;
    const agentId = this.pendingSeenMarkAgentId;
    const seq = this.pendingSeenMarkSeq;
    this.pendingSeenMarkHostId = '';
    this.pendingSeenMarkAgentId = '';
    this.pendingSeenMarkSeq = -1;
    if (this.bridge !== null && hostId.length > 0 && agentId.length > 0 && seq >= 0) {
      try {
        this.bridge.markAgentSeen(hostId, agentId, seq);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'markAgentSeen failed', err as Object);
      }
    }
  }

  private scheduleMarkAgentSeen(
    hostId: string,
    agentId: string,
    seq: number,
    immediate: boolean,
    force: boolean = false
  ): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || seq < 0) {
      return;
    }
    const scopeKey = `${cleanHost}::${cleanAgent}`;
    const prevSeq = this.lastMarkedSeenSeqByScope.get(scopeKey) ?? -1;
    const hasPendingForScope =
      this.pendingSeenMarkHostId === cleanHost &&
      this.pendingSeenMarkAgentId === cleanAgent &&
      this.pendingSeenMarkSeq >= 0;
    const targetSeq = hasPendingForScope ? Math.max(this.pendingSeenMarkSeq, seq) : seq;
    if (!force && targetSeq <= prevSeq && !(immediate && hasPendingForScope)) {
      return;
    }
    if (targetSeq > prevSeq) {
      this.lastMarkedSeenSeqByScope.set(scopeKey, targetSeq);
    }
    if (
      this.pendingSeenMarkHostId.length > 0 &&
      (this.pendingSeenMarkHostId !== cleanHost || this.pendingSeenMarkAgentId !== cleanAgent)
    ) {
      this.flushPendingSeenMark();
    }
    if (immediate) {
      if (this.pendingSeenMarkTimerId !== -1) {
        clearTimeout(this.pendingSeenMarkTimerId);
        this.pendingSeenMarkTimerId = -1;
      }
      this.pendingSeenMarkHostId = '';
      this.pendingSeenMarkAgentId = '';
      this.pendingSeenMarkSeq = -1;
      try {
        this.bridge.markAgentSeen(cleanHost, cleanAgent, targetSeq);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'markAgentSeen failed', err as Object);
      }
      return;
    }
    this.pendingSeenMarkHostId = cleanHost;
    this.pendingSeenMarkAgentId = cleanAgent;
    this.pendingSeenMarkSeq = targetSeq;
    if (this.pendingSeenMarkTimerId === -1) {
      this.pendingSeenMarkTimerId = setTimeout((): void => {
        this.pendingSeenMarkTimerId = -1;
        this.flushPendingSeenMark();
      }, 1200);
    }
  }

  public onAppPageHide(): void {
    this.flushPendingSeenMark();
    this.appBackgroundSeq += 1;
  }

  public setActiveTurnSendBehavior(behavior: string): void {
    const normalized: ActiveTurnSendBehavior = behavior === 'steer' ? 'steer' : 'queue';
    this.activeTurnSendBehavior = normalized;
    this.prefsStore.setActiveTurnSendBehavior(normalized);
    const patch: Record<string, Object> = {};
    patch['active_turn_send_behavior'] = normalized;
    this.pushUiPreferencesPatch(patch);
    this.triggerHaptic('selection');
  }

  public setEnterToSend(enabled: boolean): void {
    this.enterToSend = enabled;
    this.prefsStore.setEnterToSend(enabled);
    this.triggerHaptic('selection');
  }

  public setStepDisplayMode(mode: string): void {
    const normalized: StepDisplayMode = normalizeStepDisplayMode(mode) ?? 'expand_active';
    const coalesces = stepDisplayModeCoalesces(normalized);
    this.stepDisplayMode = normalized;
    this.coalesceExploration = coalesces;
    this.prefsStore.setStepDisplayMode(normalized);
    const patch: Record<string, Object> = {};
    patch['step_display_mode'] = normalized;
    patch['coalesce_exploration'] = coalesces;
    this.pushUiPreferencesPatch(patch);
    this.triggerHaptic('selection');
  }

  public setAccountDefaultPermissionMode(mode: string): OrbitScopedActionOutcome<string> {
    const normalized = normalizeModeSlug(mode);
    if (normalized === 'plan') {
      return { ok: false, data: null, errorDetail: 'Plan mode cannot be the default permission mode' };
    }
    const nowMs = Date.now();
    this.defaultPermissionMode = normalized;
    this.defaultPermissionModeUpdatedAtMs = nowMs;
    this.prefsStore.saveDefaultPermissionMode(normalized, nowMs);
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      this.composerMode = normalized;
    }
    if (this.bridge === null) {
      return { ok: false, data: null, errorDetail: 'Native core unavailable' };
    }
    try {
      this.bridge.setAccountDefaultMode(normalized, nowMs);
      const modePatch: Record<string, Object> = {};
      modePatch['default_session_mode'] = normalized;
      this.pushUiPreferencesPatch(modePatch);
      return { ok: true, data: normalized, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to update default permission mode'
      };
    }
  }

  private hydrateDefaultPermissionModeFromPrefs(): void {
    const savedMode = this.prefsStore.getDefaultPermissionMode();
    let savedTs = this.prefsStore.getDefaultPermissionModeUpdatedAtMs();
    if (savedMode.length > 0 && savedMode !== 'plan') {
      if (savedTs === 0 && savedMode !== 'accept_edits') {
        savedTs = Date.now();
        this.prefsStore.saveDefaultPermissionMode(savedMode, savedTs);
      }
      this.defaultPermissionMode = savedMode;
      this.defaultPermissionModeUpdatedAtMs = savedTs;
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.composerMode = savedMode;
      }
    }
  }

  public resolveInheritedNonPlanMode(): string {
    if (this.composerMode !== 'plan' && this.composerMode.trim().length > 0) {
      return normalizeModeSlug(this.composerMode);
    }
    return normalizeModeSlug(this.defaultPermissionMode);
  }

  public setSystemDark(isDark: boolean): void {
    this.systemIsDark = isDark;
    this.palette = resolveOrbitPalette(this.themeMode, this.systemIsDark);
  }

  public showToast(message: string, isError: boolean = false): void {
    const clean = message.trim();
    if (clean.length === 0) {
      return;
    }
    if (this.toastTimerId !== -1) {
      clearTimeout(this.toastTimerId);
      this.toastTimerId = -1;
    }
    this.toastResource = null;
    this.toastIsError = isError;
    this.toastMessage = clean;
    this.toastRevision += 1;
    if (isError) {
      this.lastError = clean;
    } else {
      this.statusNote = clean;
    }
    this.toastTimerId = setTimeout(() => {
      this.toastMessage = '';
      this.toastResource = null;
      this.toastTimerId = -1;
    }, 2600);
  }

  public showToastResource(resource: Resource, isError: boolean = false, errorSummary: string = ''): void {
    if (this.toastTimerId !== -1) {
      clearTimeout(this.toastTimerId);
      this.toastTimerId = -1;
    }
    const cleanSummary = errorSummary.trim();
    this.toastIsError = isError;
    this.toastResource = resource;
    this.toastMessage = cleanSummary;
    this.toastRevision += 1;
    if (isError && cleanSummary.length > 0) {
      this.lastError = cleanSummary;
    } else if (!isError && cleanSummary.length > 0) {
      this.statusNote = cleanSummary;
    }
    this.toastTimerId = setTimeout(() => {
      this.toastMessage = '';
      this.toastResource = null;
      this.toastTimerId = -1;
    }, 2600);
  }

  public showActionErrorToast(
    errorDetail: string,
    fallbackResource?: Resource,
    detailResource?: Resource
  ): void {
    const clean = errorDetail.trim();
    if (clean.length > 0 && detailResource !== undefined) {
      this.showToastResource(detailResource, true, clean);
    } else if (clean.length > 0) {
      this.showToastResource($r('app.string.settings_action_failed_detail', clean), true, clean);
    } else {
      this.showToastResource(fallbackResource ?? $r('app.string.settings_action_failed'), true);
    }
  }

  public onMemoryPressure(isCritical: boolean = false, keepRecentSessions: number = 0): void {
    this.subagentCrewStore.cancelSidebarSessionPrewarm();
    this.subagentCrewStore.cancelActiveSessionSubagentPrewarm();
    this.stageStore.trimBackgroundCaches(isCritical ? 0 : keepRecentSessions);
    if (this.stageStore.activeSession !== null) {
      this.stageStore.rewindowExpandedSessions(this.stageStore.activeSession.key);
    } else {
      this.stageStore.rewindowExpandedSessions();
    }
    OrbitDiagramSvgCache.getInstance().trimOnMemoryPressure();
    trimDiagramMemCache(isCritical ? 0 : 8);
    if (isCritical) {
      trimPromptImageCache(0);
      releaseAuroraTextureAtlas();
    } else {
      trimPromptImageCache();
    }
    clearStyledTextCaches();
    clearTableMetricsFallbackCache();
    this.modelSelectionCache.clear();
    this.subagentCrewStore.onMemoryPressure();
    this.markdownPreviewCache.clear();
    this.diagramRenderCache.clear();
    this.diagramRenderOrder = [];
    trimMapRetainingKey(this.slashCommandsByScope, this.sidePanelStore.activeScopeKey);
    this.sideQuestionStore.evictInactiveOnMemoryPressure(this.sidePanelStore.activeScopeKey);
    this.gitReviewStore.onMemoryPressure();
    if (isCritical) {
      this.fleetStore.trimBackgroundHosts(this.selectedHostId);
    }
    if (!this.showGitDiffSheet && !this.showInlineDiffInspector) {
      this.gitDiffFiles = [];
    }
    if (!this.showPtySheet) {
      this.terminalRows = [];
    }
    if (this.bridge !== null) {
      try {
        this.bridge.onMemoryPressure(isCritical ? 2 : 1);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onMemoryPressure native trim failed', err as Object);
      }
    }
  }

  public dispose(): void {
    if (this.deferredCloudSyncTimerId !== -1) {
      clearTimeout(this.deferredCloudSyncTimerId);
      this.deferredCloudSyncTimerId = -1;
    }
    this.flushPendingSeenMark();
    this.flushPendingComposerDraftPublish(false);
    this.modelSelectionCache.clear();
    this.liveClock.dispose();
    this.voiceDictation.dispose();
    this.sideQuestionStore.dispose();
    this.gitReviewStore.dispose();
    this.subagentCrewStore.dispose();
    this.clearAllResolvingPermissions();
    if (this.toastTimerId !== -1) {
      clearTimeout(this.toastTimerId);
      this.toastTimerId = -1;
    }
    if (this.replayFinishTimerId !== -1) {
      clearTimeout(this.replayFinishTimerId);
      this.replayFinishTimerId = -1;
    }
    if (this.pullRefreshSettleTimerId !== -1) {
      clearTimeout(this.pullRefreshSettleTimerId);
      this.pullRefreshSettleTimerId = -1;
    }
    OrbitDiagramSvgCache.getInstance().dispose();
    releaseAuroraTextureAtlas();
    this.stageStore.dispose();
    this.sidePanelStore.dispose();
    this.composerStore.dispose();
    this.personalAgentStore.dispose();
    this.eventScheduler.dispose();
  }

  public updateFoldPosture(isFoldable: boolean, posture: string): void {
    this.shellStore.updateFoldPosture(isFoldable, posture, this.sidePanelStore.isOpen);
    this.sidePanelStore.setCompactViewport(this.shellStore.breakpoint === 'sm');
  }

  public updateFoldCreaseHeight(heightVp: number): void {
    this.shellStore.updateFoldCreaseHeight(heightVp);
  }

  public updateWindowStatus(slug: string): void {
    this.shellStore.updateWindowStatus(slug);
  }

  public updateTitleButtonAvoidWidth(rightAvoidVp: number, decorHidden: boolean): void {
    this.shellStore.updateTitleButtonAvoidWidth(rightAvoidVp, decorHidden);
  }

  public effectiveSidebarWidth(): number {
    const layout = this.shellStore.resolveLayout(this.sidePanelStore.isOpen);
    return layout.sidebarVisible ? layout.sidebarWidthVp : 0;
  }

  public canShowInlineDiffInspector(): boolean {
    return this.shellStore.breakpoint !== 'sm';
  }

  public toggleSidebar(): void {
    this.shellStore.toggleSidebar(this.sidePanelStore.isOpen, (): void => {
      this.sidePanelStore.dismissPanel();
    });
    this.triggerHapticPreset('selection');
  }

  public threadKey(hostId: string, agentId: string): string {
    return `${hostId}::${agentId}`;
  }

  public otherHostsPendingApprovals(): number {
    return this.fleetStore.otherHostsPendingApprovals();
  }

  public refreshSidebar(): void {
    this.refreshSidebarAsync();
  }

  public refreshSidebarAsync(): void {
    if (this.bridge === null) {
      return;
    }
    const activeAgent = (!this.isNewSessionDraft && this.selectedAgentId.length > 0)
      ? this.selectedAgentId
      : null;
    const activeCwdArg = this.activeCwd.length > 0 ? this.activeCwd : null;
    this.fleetStore.refreshSidebarAsync(activeAgent, activeCwdArg).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'refreshSidebarAsync failed', err);
    });
  }

  public setSidebarSearchQuery(query: string): void {
    this.fleetStore.setSidebarSearchQuery(query);
    this.refreshSidebar();
  }

  public setSidebarProjectSort(sort: string): void {
    const normalized = (sort === 'name' || sort === 'alphabetical')
      ? 'alphabetical'
      : (sort === 'manual' ? 'manual' : 'recent');
    this.sidebarProjectSort = normalized;
    this.saveDraftPrefsToDisk();
    const patch: Record<string, Object> = {};
    patch['sidebar_sort_mode'] = normalized;
    this.pushUiPreferencesPatch(patch);
    this.refreshSidebar();
    this.triggerHapticPreset('selection');
  }

  public setSidebarThreadFilter(filter: string): void {
    const normalized = filter === 'active_unread' ? 'active_unread' : 'all';
    this.sidebarThreadFilter = normalized;
    this.saveDraftPrefsToDisk();
    const patch: Record<string, Object> = {};
    patch['sidebar_filter_mode'] = normalized;
    this.pushUiPreferencesPatch(patch);
    this.refreshSidebar();
    this.triggerHapticPreset('selection');
  }

  private loadDraftPrefsFromDisk(): void {
    this.draftPrefsLoaded = true;
    const perHostMap = this.prefsStore.getHostDefaultAgentPrefsMap();
    const hostKeys = Object.keys(perHostMap);
    for (let i = 0; i < hostKeys.length; i++) {
      const k = hostKeys[i];
      const entry = perHostMap[k];
      if (entry !== undefined && entry !== null) {
        this.hostDefaultPrefsByHost.set(k, {
          provider: typeof entry.provider === 'string' ? entry.provider.trim() : '',
          model: typeof entry.model === 'string' ? entry.model.trim() : '',
          effort: typeof entry.effort === 'string' ? entry.effort.trim() : ''
        });
      }
    }
    const loaded = this.prefsStore.loadDraftPrefs(this.draftPrefsFilePath);
    if (loaded !== null) {
      if (loaded.sidebarProjectSort === 'name' || loaded.sidebarProjectSort === 'alphabetical') {
        this.sidebarProjectSort = 'alphabetical';
      } else if (loaded.sidebarProjectSort === 'manual') {
        this.sidebarProjectSort = 'manual';
      } else if (loaded.sidebarProjectSort === 'recent') {
        this.sidebarProjectSort = 'recent';
      }
      if (loaded.sidebarThreadFilter === 'all' || loaded.sidebarThreadFilter === 'active_unread') {
        this.sidebarThreadFilter = loaded.sidebarThreadFilter;
      }
      if (loaded.permissionMode === 'worktree') {
        this.draftUseWorktree = true;
      }
      if (loaded.provider.trim().length > 0) {
        this.composerProvider = loaded.provider.trim();
      }
      if (loaded.model.trim().length > 0 || loaded.effort.trim().length > 0) {
        const cleanModel = loaded.model.trim();
        const cleanEffort = loaded.effort.trim();
        this.composerModel = cleanModel;
        this.composerEffort = cleanEffort;
        this.hasUserCustomizedDraftModel = true;
        this.draftSelectionByProvider.set(this.composerProvider, {
          model: cleanModel,
          effort: cleanEffort
        });
      }
    }
    this.hydrateDefaultPermissionModeFromPrefs();
    this.applyPersistedHostDefaultsToDraft(this.selectedHostId);
    this.hostDefaultPrefsRevision += 1;
  }

  private applyPersistedHostDefaultsToDraft(hostId: string): void {
    if (!this.isNewSessionDraft && this.selectedAgentId.length > 0) {
      return;
    }
    const cleanHost = hostId.trim();
    const saved = (cleanHost.length > 0 ? this.hostDefaultPrefsByHost.get(cleanHost) : undefined) ??
      this.hostDefaultPrefsByHost.get('__default__');
    if (saved === undefined) {
      return;
    }
    if (saved.provider.length > 0) {
      this.composerProvider = saved.provider;
    }
    if (saved.model.length > 0 || saved.effort.length > 0) {
      this.composerModel = saved.model;
      this.composerEffort = saved.effort;
      this.hasUserCustomizedDraftModel = true;
      this.draftSelectionByProvider.set(this.composerProvider, {
        model: saved.model,
        effort: saved.effort
      });
    }
  }

  private saveDraftPrefsToDisk(overrideDefaults?: OrbitHostDefaultAgentPrefs): void {
    this.prefsStore.saveDraftPrefs({
      provider: overrideDefaults !== undefined ? overrideDefaults.provider : this.composerProvider,
      model: overrideDefaults !== undefined ? overrideDefaults.model : this.composerModel,
      effort: overrideDefaults !== undefined ? overrideDefaults.effort : this.composerEffort,
      permissionMode: this.draftUseWorktree ? 'worktree' : 'local',
      sidebarProjectSort: this.sidebarProjectSort,
      sidebarThreadFilter: this.sidebarThreadFilter
    });
  }

  public setDraftUseWorktree(useWorktree: boolean): void {
    this.draftUseWorktree = useWorktree;
    this.saveDraftPrefsToDisk();
    const patch: Record<string, Object> = {};
    patch['default_use_worktree'] = useWorktree;
    this.pushUiPreferencesPatch(patch);
    this.triggerHapticPreset('selection');
  }

  public activeGitBranch(): string {
    return this.resolveWorkspaceBranch(this.activeCwd);
  }

  public launchpadProjects(): LaunchpadProjectDto[] {
    const hid = this.selectedHostId;
    if (hid.length === 0 || this.sidebarView === null) {
      return [];
    }
    const results: LaunchpadProjectDto[] = [];
    const list = this.sidebarView.launchpad_projects;
    for (let i = 0; i < list.length; i++) {
      const item = list[i];
      if (item.host_id === undefined || item.host_id === hid) {
        results.push(item);
      }
    }
    return results;
  }

  public isProjectCollapsed(projectId: string): boolean {
    return this.fleetStore.isProjectCollapsed(projectId);
  }

  public toggleProjectCollapsed(projectId: string): void {
    this.fleetStore.toggleProjectCollapsed(projectId);
    const nextCollapsed = this.fleetStore.isProjectCollapsed(projectId);
    if (nextCollapsed) {
      if (this.collapsedProjectIds.indexOf(projectId) < 0) {
        this.collapsedProjectIds = this.collapsedProjectIds.concat([projectId]);
      }
    } else {
      this.collapsedProjectIds = this.collapsedProjectIds.filter((id: string) => id !== projectId);
    }
    const collapseMap: Record<string, boolean> = {};
    collapseMap[projectId] = nextCollapsed;
    const patch: Record<string, Object> = {};
    patch['collapsed_project_ids'] = collapseMap;
    this.pushUiPreferencesPatch(patch);
    this.triggerHapticPreset('selection');
  }

  public isWorkspaceCollapsed(workspaceId: string): boolean {
    return this.fleetStore.isWorkspaceCollapsed(workspaceId);
  }

  public toggleWorkspaceCollapsed(workspaceId: string): void {
    const nextCollapsed = this.fleetStore.toggleWorkspaceCollapsed(workspaceId);
    if (nextCollapsed) {
      if (this.collapsedWorkspaceIds.indexOf(workspaceId) < 0) {
        this.collapsedWorkspaceIds = this.collapsedWorkspaceIds.concat([workspaceId]);
      }
    } else {
      this.collapsedWorkspaceIds = this.collapsedWorkspaceIds.filter((id: string) => id !== workspaceId);
    }
    const collapseMap: Record<string, boolean> = {};
    collapseMap[workspaceId] = nextCollapsed;
    const patch: Record<string, Object> = {};
    patch['collapsed_workspace_ids'] = collapseMap;
    this.pushUiPreferencesPatch(patch);
    this.triggerHapticPreset('selection');
  }

  public toggleProjectMoreExpanded(projectId: string): void {
    this.fleetStore.toggleProjectMoreExpanded(projectId);
    this.triggerHapticPreset('selection');
  }

  public isThreadPinned(hostId: string, agentId: string): boolean {
    if (this.sidebarView === null || hostId.length === 0 || agentId.length === 0) {
      return false;
    }
    const pinned = this.sidebarView.pinned_conversations;
    for (let i = 0; i < pinned.length; i++) {
      if (pinned[i].host_id === hostId && pinned[i].agent.agent_id === agentId) {
        return true;
      }
    }
    return false;
  }

  public togglePinThread(hostId: string, agentId: string): void {
    if (this.bridge === null || hostId.length === 0 || agentId.length === 0) {
      return;
    }
    this.bridge.togglePinAgent(hostId, agentId);
    this.refreshSidebar();
    this.triggerHapticPreset('selection');
  }

  public markAgentRead(hostId: string, agentId: string): void {
    if (this.bridge === null || hostId.length === 0 || agentId.length === 0) {
      return;
    }
    try {
      this.bridge.markAgentRead(hostId, agentId);
      this.refreshSidebarAsync();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'markAgentRead failed', err as Object);
    }
  }

  public markAgentUnread(hostId: string, agentId: string): void {
    if (this.bridge === null || hostId.length === 0 || agentId.length === 0) {
      return;
    }
    this.bridge.markAgentUnread(hostId, agentId);
    this.refreshSidebar();
    this.triggerHapticPreset('selection');
  }

  public isThreadUnread(hostId: string, agent: AgentCardDto): boolean {
    if (
      this.selectedHostId === hostId &&
      !this.isNewSessionDraft &&
      this.selectedAgentId === agent.agent_id
    ) {
      return false;
    }
    if (agent.is_running || agent.is_awaiting_permission) {
      return false;
    }
    if (this.sidebarView === null) {
      return false;
    }
    for (let i = 0; i < this.sidebarView.pinned_conversations.length; i++) {
      const conv = this.sidebarView.pinned_conversations[i];
      if (conv.host_id === hostId && conv.agent.agent_id === agent.agent_id) {
        return conv.is_unread;
      }
    }
    for (let i = 0; i < this.sidebarView.projects.length; i++) {
      const grp = this.sidebarView.projects[i];
      if (grp.host_id !== hostId) {
        continue;
      }
      for (let j = 0; j < grp.conversations.length; j++) {
        if (grp.conversations[j].agent.agent_id === agent.agent_id) {
          return grp.conversations[j].is_unread;
        }
      }
    }
    return false;
  }

  public updateWindowSize(widthVp: number, heightVp: number): void {
    const prevWidthVp = this.windowWidthVp;
    this.shellStore.updateWindowSize(widthVp, heightVp, this.sidePanelStore.isOpen);
    this.sidePanelStore.setCompactViewport(this.shellStore.breakpoint === 'sm');
    if (widthVp > 0) {
      this.stageStore.setTailLimit(resolveStageTailLimit(widthVp));
    }
    const reconciledBriefing = reconcileBriefingPresentationOnResize(
      prevWidthVp,
      widthVp,
      this.isCurrentSessionPersonalAgent(),
      this.showBriefingSheet,
      this.showBriefingPanel,
      OrbitTokens.BP_EXPANDED_MIN,
      this.briefingViewingOpen
    );
    this.briefingViewingOpen = reconciledBriefing.briefingViewingOpen;
    this.showBriefingSheet = reconciledBriefing.showBriefingSheet;
    this.showBriefingPanel = reconciledBriefing.showBriefingPanel;
    if (reconciledBriefing.showBriefingSheet) {
      if (this.shellStore.modalRoute?.kind !== 'pa_briefing') {
        this.shellStore.openModal({ kind: 'pa_briefing' });
      }
    } else if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
      this.shellStore.closeModal();
    }
  }

  public updateWindowWidth(widthVp: number): void {
    this.updateWindowSize(widthVp, this.shellStore.windowHeightVp);
  }

  public updateSafeArea(
    topVp: number,
    bottomVp: number,
    keyboardVp: number,
    leftVp: number = 0,
    rightVp: number = 0
  ): void {
    this.safeTopVp = Math.max(0, Math.round(topVp));
    this.safeBottomVp = Math.max(0, Math.round(bottomVp));
    const nextKeyboardVp = Math.max(0, Math.round(keyboardVp));
    if (this.keyboardHeightVp === 0 && nextKeyboardVp > 0) {
      this.lastKeyboardShowAtMs = Date.now();
    } else if (nextKeyboardVp === 0) {
      this.lastKeyboardShowAtMs = 0;
    }
    this.keyboardHeightVp = nextKeyboardVp;
    this.safeLeftVp = Math.max(0, Math.round(leftVp));
    this.safeRightVp = Math.max(0, Math.round(rightVp));
    this.shellStore.updateHorizontalInsets(this.safeLeftVp, this.safeRightVp);
  }

  public updateKeyboardAvoidance(keyboardVp: number, animParam: AnimateParam | null): void {
    const nextHeight = Math.max(0, Math.round(keyboardVp));
    if (nextHeight === this.keyboardHeightVp) {
      return;
    }
    if (this.keyboardHeightVp === 0 && nextHeight > 0) {
      this.lastKeyboardShowAtMs = Date.now();
    } else if (nextHeight === 0) {
      this.lastKeyboardShowAtMs = 0;
    }
    const shouldAnimate =
      !this.reducedMotion &&
      animParam !== null &&
      this.boundUiContext !== null &&
      !(animParam.duration === 0 && animParam.curve === Curve.Linear);
    if (shouldAnimate && this.boundUiContext !== null && animParam !== null) {
      // Flush any queued ArkUI V2 updates before entering animateTo so the start geometry is
      // settled, then apply keyboardHeightVp synchronously inside animateTo via UIUtils.applySync
      // so the entire layout subtree (Stage, Composer dock, Sidebar, Briefing, SidePanel) animates
      // together in one 120Hz RenderService transaction.
      try {
        UIUtils.flushUIUpdates();
      } catch (_flushErr) {
        // Fallback when called outside normal flush context
      }
      this.boundUiContext.animateTo(animParam, () => {
        try {
          UIUtils.applySync(() => {
            this.keyboardHeightVp = nextHeight;
          });
        } catch (_syncErr) {
          this.keyboardHeightVp = nextHeight;
        }
      });
      return;
    }
    this.keyboardHeightVp = nextHeight;
  }

  public canDismissKeyboardOnTap(): boolean {
    const active = this.keyboardHeightVp > 0 || this.shellStore.isTextInputFocused;
    return active && (Date.now() - this.lastKeyboardShowAtMs) >= 200;
  }

  public setReducedMotion(enabled: boolean): void {
    this.shellStore.setReducedMotion(enabled);
  }

  // Lifecycle & Network Hooks

  public onAppForeground(): void {
    this.isAppInBackground = false;
    this.appBackgroundSeq += 1;
    this.subagentCrewStore.resetPrewarmCooldowns();
    this.eventScheduler.setBackgroundMode(false);
    this.syncLiveClockState();
    if (this.bridge !== null) {
      try {
        this.bridge.onAppForeground();
        this.reloadFleetAsync();
        this.personalAgentStore.refreshBriefing(false);
        if (this.selectedHostId.length > 0) {
          this.reloadHostAsync(this.selectedHostId);
        }
        if (this.selectedAgentId.length > 0 && !this.isNewSessionDraft) {
          this.reloadStage();
        }
        if (this.resolveActiveProviderSubagentDirectParentHost().length > 0) {
          this.providerSubagentRevision += 1;
        }
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onAppForeground failed', err as Object);
      }
    }
    notifyOrbitAppForeground();
  }

  private flushArkTsBackgroundState(): void {
    this.liveClock.stopAll();
    this.voiceDictation.stopOnBackground();
    this.subagentCrewStore.onAppBackground();
    this.isAppInBackground = true;
    notifyOrbitAppBackground();
    this.appBackgroundSeq += 1;
    this.eventScheduler.setBackgroundMode(true);
    this.stageStore.rewindowExpandedSessions();
    if (this.isCurrentSessionPersonalAgent()) {
      this.markPersonalAgentVisitedNow(this.selectedHostId, this.selectedAgentId);
    }
    this.flushPendingComposerDraftPublish(true);
    this.composerStore.flushNow();
    this.sidePanelStore.flushNow();
    this.prefsStore.flushNow();
  }

  public onAppBackground(): void {
    this.flushArkTsBackgroundState();
    if (this.bridge !== null) {
      try {
        this.bridge.onAppBackground();
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onAppBackground failed', err as Object);
      }
    }
  }

  public async onAppBackgroundAsync(): Promise<void> {
    this.flushArkTsBackgroundState();
    if (this.bridge !== null) {
      try {
        await this.bridge.onAppBackgroundAsync();
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onAppBackgroundAsync failed', err as Object);
      }
    }
  }

  public setNetworkOffline(offline: boolean): void {
    this.isNetworkOffline = offline;
  }

  public onNetworkChanged(): void {
    if (this.bridge !== null) {
      try {
        this.bridge.onNetworkChanged();
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onNetworkChanged failed', err as Object);
      }
    }
  }

  public onNetworkStateChanged(isOnline: boolean, isCellular: boolean): void {
    if (this.bridge !== null) {
      try {
        this.bridge.onNetworkStateChanged(isOnline, isCellular);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onNetworkStateChanged failed', err as Object);
      }
    }
  }

  public handleDeepLinkUri(
    uri: string,
    eventKind: string = '',
    requestId: string = '',
    targetSeq: number = 0
  ): void {
    const trimmed = uri.trim();
    const hashIdx = trimmed.indexOf('#');
    const clean = hashIdx >= 0 ? trimmed.substring(0, hashIdx).trim() : trimmed;
    const lower = clean.toLowerCase();
    if (!lower.startsWith('orbit://')) {
      return;
    }
    if (this.bridge === null) {
      this.navigationSeq += 1;
      this.pendingDeepLink = clean;
      this.pendingDeepLinkEventKind = eventKind;
      this.pendingDeepLinkNavSeq = this.navigationSeq;
      this.pendingDeepLinkRequestId = requestId;
      this.pendingDeepLinkSeq = targetSeq;
      return;
    }
    const isOpenRoute =
      lower === 'orbit://open' ||
      lower.startsWith('orbit://open?') ||
      lower.startsWith('orbit://open/');
    const isPairRoute =
      lower === 'orbit://pair' ||
      lower.startsWith('orbit://pair?') ||
      lower.startsWith('orbit://pair/');
    const isDeviceLinkRoute =
      lower.startsWith('orbit://sync') ||
      lower.startsWith('orbit://link') ||
      lower.startsWith('orbit://cloud-sync');

    if (isDeviceLinkRoute) {
      this.importCloudSyncDeviceLinkUri(clean);
      return;
    }

    if (isOpenRoute) {
      const parsedOpen = parseOrbitOpenDeepLink(clean, eventKind, requestId, targetSeq);
      if (parsedOpen !== null) {
        this.openSessionFromDeepLink(
          parsedOpen.hostId,
          parsedOpen.agentId,
          parsedOpen.eventKind,
          parsedOpen.requestId,
          parsedOpen.targetSeq
        );
      } else {
        this.showToast('Missing host in Orbit link', true);
      }
      return;
    }
    if (isPairRoute) {
      this.pairHost(clean);
      return;
    }
    this.showToast('Unsupported Orbit link', true);
  }

  /**
   * Tri-state validation for deep-linked agent targets:
   * - `'selected'`: target agent verified and selected.
   * - `'pending'`: host detail not yet cached/online; caller must defer side effects until loaded.
   * - `'not_found'`: host is online and cached, and agent does NOT exist; caller MUST abort.
   */
  public validateDeepLinkAgentInDetail(
    detail: HostDetailDto | null,
    hostId: string,
    agentId: string
  ): DeepLinkAgentValidation {
    return validateDeepLinkAgentInDetail(detail, hostId, agentId);
  }

  public openSessionFromDeepLink(
    hostId: string,
    agentId: string,
    eventKind: string = '',
    requestId: string = '',
    targetSeq: number = 0
  ): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    const cleanEvent = eventKind.trim().toLowerCase();
    const cleanReqId = requestId.trim();
    const cleanSeq = Number.isFinite(targetSeq) && targetSeq > 0 ? Math.floor(targetSeq) : 0;
    if (cleanHost.length === 0) {
      return;
    }
    this.navigationSeq += 1;
    const navSeq = this.navigationSeq;
    if (this.bridge === null) {
      this.pendingOpenHostId = cleanHost;
      this.pendingOpenAgentId = cleanAgent;
      this.pendingOpenEventKind = cleanEvent;
      this.pendingOpenNavSeq = navSeq;
      this.pendingOpenRequestId = cleanReqId;
      this.pendingOpenSeq = cleanSeq;
      return;
    }
    const hostExists = this.hosts.some((h: HostCardDto): boolean => h.host_id === cleanHost);
    if (!hostExists) {
      this.pendingOpenHostId = cleanHost;
      this.pendingOpenAgentId = cleanAgent;
      this.pendingOpenEventKind = cleanEvent;
      this.pendingOpenNavSeq = navSeq;
      this.pendingOpenRequestId = cleanReqId;
      this.pendingOpenSeq = cleanSeq;
      this.reloadFleet();
      return;
    }
    this.pendingOpenHostId = '';
    this.pendingOpenAgentId = '';
    this.pendingOpenEventKind = '';
    this.pendingOpenNavSeq = 0;
    this.pendingOpenRequestId = '';
    this.pendingOpenSeq = 0;

    // Validate target agent BEFORE switching stage or emitting side effects (`markAgentRead`).
    if (cleanAgent.length > 0) {
      const targetDetail = this.fleetStore.getCachedHostDetail(cleanHost);
      const validation = this.validateDeepLinkAgentInDetail(targetDetail, cleanHost, cleanAgent);
      if (validation === 'not_found') {
        this.showLocalizedToast($r('app.string.briefing_sessionNotFound'), 'Session not found', true);
        return;
      }
      if (validation === 'pending') {
        this.pendingAgentValidationHostId = cleanHost;
        this.pendingAgentValidationAgentId = cleanAgent;
        this.pendingAgentValidationEventKind = cleanEvent;
        this.pendingAgentValidationRequestId = cleanReqId;
        this.pendingAgentValidationSeq = cleanSeq;
        this.pendingAgentValidationNavSeq = navSeq;
        if (this.selectedHostId !== cleanHost) {
          this.selectHostInternal(cleanHost, false, false);
        } else {
          this.reloadHostAsync(cleanHost, false);
        }
        return;
      }
    }

    this.pendingAgentValidationHostId = '';
    this.pendingAgentValidationAgentId = '';
    this.pendingAgentValidationEventKind = '';
    this.pendingAgentValidationRequestId = '';
    this.pendingAgentValidationSeq = 0;
    this.pendingAgentValidationNavSeq = 0;
    this.showGlobalOverview = false;
    this.showPersonalAgentSetup = false;
    this.showBriefingSheet = false;
    if (this.selectedHostId !== cleanHost) {
      // `openSessionFromDeepLink` already incremented `navigationSeq` above; suppress
      // automatic `agents[0]` selection when an explicit target `cleanAgent` follows.
      this.selectHostInternal(cleanHost, false, cleanAgent.length === 0);
    }
    if (cleanAgent.length > 0) {
      this.selectAgent(cleanAgent);
      this.markAgentRead(cleanHost, cleanAgent);
    }
    const focusTarget = buildDecisionFocusTarget(
      cleanEvent,
      cleanHost,
      cleanAgent,
      cleanReqId,
      cleanSeq
    );
    if (focusTarget !== null) {
      this.pendingFocusDecisionHostId = focusTarget.hostId;
      this.pendingFocusDecisionAgentId = focusTarget.agentId;
      this.pendingFocusDecisionEventKind = focusTarget.eventKind;
      this.pendingFocusDecisionRequestId = focusTarget.requestId;
      this.pendingFocusDecisionSeq = focusTarget.seq;
      this.decisionFocusRevision += 1;
    } else {
      this.clearPendingDecisionFocus();
    }
    const postAction = resolveDeepLinkPostNavigationAction(cleanEvent, cleanAgent);
    if (postAction === 'permission_required') {
      this.reloadStage();
      this.decisionFocusRevision += 1;
      this.showLocalizedToast(
        $r('app.string.briefing_approvalWaiting'),
        'Approval waiting for your decision',
        false
      );
    } else if (postAction === 'automations') {
      this.openAutomationsSheet();
    } else if (postAction === 'agent_error') {
      this.reloadStage();
      this.showLocalizedToast(
        $r('app.string.briefing_agentStoppedError'),
        'Agent stopped with an error',
        true
      );
    }
  }

  // Haptics, Clipboard & Native ScanKit QR Pairing

  public triggerHaptic(presetOrMs: OrbitHapticPreset | number = 'selection'): void {
    triggerNativeHaptic(presetOrMs);
  }

  public triggerHapticPreset(preset: OrbitHapticPreset): void {
    triggerNativeHaptic(preset);
  }

  public copyToClipboard(content: string, label?: ResourceStr): void {
    if (content.length === 0) {
      return;
    }
    if (writeClipboardText(content)) {
      if (label === undefined || label === 'Copied to clipboard') {
        this.showToastResource($r('app.string.toast_copied_clipboard'), false);
      } else if (typeof label === 'string') {
        this.showToast(label, false);
      } else {
        this.showToastResource(label, false);
      }
      this.triggerHapticPreset('selection');
    } else {
      this.showToastResource($r('app.string.toast_copy_failed'), true);
      this.triggerHapticPreset('warning');
    }
  }

  public pasteAuthorizedPairingUri(
    onFilled?: (uri: string) => void,
    onPaired?: () => void
  ): void {
    readAuthorizedClipboardText().then((raw: string) => {
      if (raw.length === 0) {
        this.showToastResource($r('app.string.toast_clipboard_empty'), true);
        return;
      }
      const match = /orbit:\/\/pair[^\s"'<>]*/.exec(raw);
      if (match !== null && match[0].length > 'orbit://pair'.length) {
        const candidate = match[0].trim();
        if (onFilled !== undefined) {
          onFilled(candidate);
        }
        if (this.pairHost(candidate) && onPaired !== undefined) {
          onPaired();
        }
      } else if (onFilled !== undefined) {
        onFilled(raw);
      } else {
        this.showToastResource($r('app.string.toast_no_pair_uri_clipboard'), true);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'pasteAuthorizedPairingUri failed', err);
      this.showToastResource($r('app.string.toast_clipboard_read_failed'), true);
    });
  }

  public openHostSettings(initialPath?: string, hostId?: string): void {
    const targetHost = hostId !== undefined && hostId.trim().length > 0 ? hostId.trim() : this.selectedHostId;
    const cleanPath = initialPath !== undefined ? initialPath.trim() : '';
    this.shellStore.openModal({
      kind: 'host_settings',
      hostId: targetHost,
      initialPath: cleanPath.length > 0 ? cleanPath : undefined
    });
    this.triggerHaptic('selection');
  }

  public openImageViewerModal(imageUri: string, imageLabel: string = ''): void {
    const cleanUri = imageUri.trim();
    if (cleanUri.length === 0) {
      return;
    }
    this.shellStore.openModal({
      kind: 'image_viewer',
      imageUri: cleanUri,
      imageLabel: imageLabel
    });
    this.triggerHapticPreset('selection');
  }

  public resolveMediaUrl(hostId: string, cwd: string, path: string): MediaUrlDto | null {
    const cleanHost = hostId.trim();
    const cleanPath = nonBlankPath(path);
    if (cleanHost.length === 0 || cleanPath.length === 0) {
      return null;
    }
    const cleanCwd = nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~';
    const bridge = this.bridge;
    if (bridge === null) {
      return null;
    }
    try {
      const rawJson = bridge.resolveMediaUrlJson(cleanHost, cleanCwd, cleanPath);
      if (rawJson.length === 0) {
        return null;
      }
      const parsed = JSON.parse(rawJson) as MediaUrlDto;
      if (parsed !== null && typeof parsed.url === 'string' && parsed.url.length > 0) {
        return parsed;
      }
    } catch (_err) {
      // Graceful fallback to legacy Base64 path when unavailable
    }
    return null;
  }

  public openMediaViewerModal(mediaUrl: string, title: string = '', mediaKind: string = 'video'): void {
    const cleanUrl = mediaUrl.trim();
    if (cleanUrl.length === 0) {
      return;
    }
    this.shellStore.openModal({
      kind: 'media_viewer',
      mediaUrl: cleanUrl,
      mediaKind: mediaKind,
      title: title
    });
    this.triggerHapticPreset('selection');
  }

  public openWorkspaceImagePreview(
    hostId: string,
    cwd: string,
    filePath: string,
    fallbackToSidePanelOnNonImage: boolean = true
  ): void {
    const effHost = hostId.trim().length > 0 ? hostId.trim() : this.selectedHostId.trim();
    const effCwd = resolveScopedCwd(effHost, cwd, this.selectedHostId, this.activeCwd);
    const cleanPath = nonBlankPath(filePath);
    if (effHost.length === 0 || cleanPath.length === 0) {
      return;
    }
    const label = basenameOfPath(cleanPath);
    const cached = getCachedPromptImage(effHost, cleanPath, effCwd);
    if (cached !== null && cached.status === 'ready' && cached.uri.length > 0) {
      this.openImageViewerModal(cached.uri, label);
      return;
    }
    if (cached !== null && cached.detailStatus === 'not_image' && fallbackToSidePanelOnNonImage) {
      this.openSidePanelFileTab(effHost, effCwd, cleanPath, null, null, true);
      return;
    }
    const directMedia = this.resolveMediaUrl(effHost, effCwd, cleanPath);
    if (directMedia !== null && directMedia.modality === 'image' && directMedia.url.length > 0) {
      this.openImageViewerModal(directMedia.url, label);
      return;
    }
    const presId = this.shellStore.openModal({
      kind: 'image_viewer',
      imageUri: '',
      imageLabel: label,
      imageRetryHostId: effHost,
      imageRetryCwd: effCwd,
      imageRetryPath: cleanPath
    });
    this.triggerHapticPreset('selection');
    this.fetchWorkspaceImageIntoLightbox(
      effHost,
      effCwd,
      cleanPath,
      label,
      presId,
      fallbackToSidePanelOnNonImage
    );
  }

  public retryWorkspaceImagePreview(
    hostId: string,
    cwd: string,
    filePath: string,
    presentationId: number
  ): void {
    const effHost = hostId.trim();
    const cleanPath = nonBlankPath(filePath);
    if (effHost.length === 0 || cleanPath.length === 0) {
      return;
    }
    if (
      !this.shellStore.isLightboxPresented ||
      (presentationId > 0 && this.shellStore.activeLightboxPresentationId !== presentationId)
    ) {
      return;
    }
    const effCwd = resolveScopedCwd(effHost, cwd, this.selectedHostId, this.activeCwd);
    const label = basenameOfPath(cleanPath);
    invalidatePromptImageCacheEntry(effHost, cleanPath, effCwd);
    const activePresId = this.shellStore.activeLightboxPresentationId;
    this.shellStore.modalRoute = {
      kind: 'image_viewer',
      imageUri: '',
      imageLabel: label,
      imageRetryHostId: effHost,
      imageRetryCwd: effCwd,
      imageRetryPath: cleanPath
    };
    this.triggerHapticPreset('selection');
    this.fetchWorkspaceImageIntoLightbox(effHost, effCwd, cleanPath, label, activePresId, true);
  }

  private fetchWorkspaceImageIntoLightbox(
    hostId: string,
    cwd: string,
    filePath: string,
    label: string,
    presId: number,
    fallbackToSidePanelOnNonImage: boolean
  ): void {
    this.workspaceImagePreviewReqSeq += 1;
    const reqSeq = this.workspaceImagePreviewReqSeq;
    void loadPromptImage(hostId, cwd, filePath).then((entry: OrbitPromptImageEntry): void => {
      if (
        reqSeq !== this.workspaceImagePreviewReqSeq ||
        !this.shellStore.isLightboxPresented ||
        this.shellStore.activeLightboxPresentationId !== presId
      ) {
        return;
      }
      if (entry.status === 'ready' && entry.uri.length > 0) {
        this.shellStore.modalRoute = {
          kind: 'image_viewer',
          imageUri: entry.uri,
          imageLabel: label
        };
        return;
      }
      if (entry.detailStatus === 'not_image' && fallbackToSidePanelOnNonImage) {
        this.shellStore.closeModalByPresentationId(presId);
        this.openSidePanelFileTab(hostId, cwd, filePath, null, null, true);
        return;
      }
      const errRes: Resource = entry.detailStatus === 'too_large'
        ? $r('app.string.files_image_too_large')
        : $r('app.string.files_image_load_failed');
      this.shellStore.modalRoute = {
        kind: 'image_viewer',
        imageUri: '',
        imageLabel: label,
        imageError: errRes,
        imageRetryHostId: entry.detailStatus === 'too_large' ? '' : hostId,
        imageRetryCwd: entry.detailStatus === 'too_large' ? '' : cwd,
        imageRetryPath: entry.detailStatus === 'too_large' ? '' : filePath
      };
    }).catch((err: Object): void => {
      orbitLogWarn('OrbitStore', 'fetchWorkspaceImageIntoLightbox failed', err);
      if (
        reqSeq !== this.workspaceImagePreviewReqSeq ||
        !this.shellStore.isLightboxPresented ||
        this.shellStore.activeLightboxPresentationId !== presId
      ) {
        return;
      }
      this.shellStore.modalRoute = {
        kind: 'image_viewer',
        imageUri: '',
        imageLabel: label,
        imageError: $r('app.string.files_image_load_failed'),
        imageRetryHostId: hostId,
        imageRetryCwd: cwd,
        imageRetryPath: filePath
      };
    });
  }

  public openImageGalleryModal(uris: string[], labels: string[], initialIndex: number = 0): void {
    const cleanUris: string[] = [];
    const cleanLabels: string[] = [];
    for (let i = 0; i < uris.length; i++) {
      const u = uris[i].trim();
      if (u.length > 0) {
        cleanUris.push(u);
        cleanLabels.push(i < labels.length ? labels[i] : '');
      }
    }
    if (cleanUris.length === 0) {
      return;
    }
    const clampedIdx = Math.max(0, Math.min(cleanUris.length - 1, initialIndex));
    this.shellStore.openModal({
      kind: 'image_viewer',
      imageUri: cleanUris[clampedIdx],
      imageLabel: cleanLabels[clampedIdx],
      imageGalleryUris: cleanUris,
      imageGalleryLabels: cleanLabels,
      imageGalleryIndex: clampedIdx
    });
    this.triggerHapticPreset('selection');
  }

  private seedSentPromptImagesForTurn(
    hostId: string,
    agentId: string | null,
    displayPrompt: string,
    attachments: ComposerAttachmentItem[],
    cwd?: string
  ): void {
    if (hostId.trim().length === 0 || attachments.length === 0) {
      return;
    }
    const imgs: OrbitSentImagePreviewMeta[] = [];
    for (let i = 0; i < attachments.length; i++) {
      const att = attachments[i];
      if (!att.isImage) {
        continue;
      }
      imgs.push({
        label: att.filename,
        path: att.path.trim().length > 0 ? att.path.trim() : null,
        localUri: att.localUri.trim().length > 0 ? att.localUri.trim() : null
      });
    }
    if (imgs.length > 0) {
      const resolvedCwd = cwd !== undefined && cwd.trim().length > 0
        ? cwd.trim()
        : this.activeCwd;
      recordRecentSentTurnImages(hostId, agentId, displayPrompt, imgs, resolvedCwd);
    }
  }

  public openDiagramViewerModal(
    kind: string,
    language: string,
    source: string,
    svg: string,
    title: string = ''
  ): number {
    // OrbitWebviewHost builds lightbox HTML lazily from `diagramSvg` when present (P1-16 / M2 #13).
    const presentationId = this.shellStore.openModal({
      kind: 'diagram_viewer',
      title: title,
      diagramKind: kind,
      diagramLanguage: language,
      diagramSource: source,
      diagramSvg: svg,
      lightboxContentKind: 'diagram',
      lightboxHtml: ''
    });
    this.triggerHapticPreset('selection');
    return presentationId;
  }

  public openExternalBrowserUrl(url: string): void {
    const clean = url.trim();
    if (clean.length === 0) {
      return;
    }
    this.shellStore.openExternalBrowser(clean);
    this.triggerHapticPreset('selection');
  }

  public handlePageBackPress(): boolean {
    if (this.shellStore.isExternalBrowserPresented) {
      if (this.shellStore.tryConsumeExternalBrowserBack()) {
        return true;
      }
      this.shellStore.closeExternalBrowser();
      return true;
    }
    if (this.shellStore.tryConsumeFullScreenSubpageBack()) {
      return true;
    }
    if (this.shellStore.isModalSheetPresented) {
      this.shellStore.closeModal();
      return true;
    }
    if (this.showModelPickerSheet) {
      this.showModelPickerSheet = false;
      return true;
    }
    if (this.composerOverlayVisible) {
      const dismissed =
        this.composerOverlayDismisser !== null && this.composerOverlayDismisser();
      this.composerOverlayVisible = false;
      this.composerOverlayDismisser = null;
      if (dismissed) {
        return true;
      }
    }
    const layout = this.shellStore.resolveLayout(this.sidePanelStore.isOpen);
    const sidePanelIsSheet = this.shellStore.breakpoint === 'sm' || !layout.sidePanelInline;
    if (this.sidePanelStore.isOpen && this.fileViewerBackHandler !== null) {
      if (this.fileViewerBackHandler()) {
        return true;
      }
    }
    if (sidePanelIsSheet && this.sidePanelStore.isOpen) {
      this.sidePanelStore.dismissPanel();
      return true;
    }
    if (this.shellStore.breakpoint === 'sm' && this.shellStore.sidebarOpen) {
      this.shellStore.sidebarOpen = false;
      return true;
    }
    // Pop focused subagent session back to its parent session on Main Stage (matches `<` header button).
    if (
      !this.isNewSessionDraft &&
      !this.showPersonalAgentSetup &&
      this.currentAgent !== null &&
      this.currentAgent.parent_agent_id !== null &&
      this.currentAgent.parent_agent_id.trim().length > 0
    ) {
      const parentAgent = this.currentAgent.parent_agent_id.trim();
      const rawParentHost =
        this.currentAgent.parent_host_id !== undefined && this.currentAgent.parent_host_id !== null
          ? this.currentAgent.parent_host_id.trim()
          : '';
      const parentHost = rawParentHost.length > 0 ? rawParentHost : this.selectedHostId.trim();
      if (parentHost.length > 0 && parentAgent.length > 0) {
        this.openSessionFromDeepLink(parentHost, parentAgent, '');
        this.triggerHapticPreset('selection');
        return true;
      }
    }
    return false;
  }

  public scanQrAndPair(context: common.Context | undefined, onPaired?: () => void): void {
    scanPairingQrCode(context).then((outcome) => {
      if (outcome.cancelled) {
        return;
      }
      if (outcome.uri.length > 0) {
        if (this.pairHost(outcome.uri) && onPaired !== undefined) {
          onPaired();
        }
      } else if (outcome.errorMessage.length > 0) {
        this.triggerHapticPreset('warning');
        this.showActionErrorToast(outcome.errorMessage, $r('app.string.toast_qr_scanner_unavailable'));
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'scanQrAndPair failed', err);
      this.triggerHapticPreset('warning');
      this.showToastResource($r('app.string.toast_qr_scanner_unavailable'), true);
    });
  }

  // Core Event Loop & Performance Replay Hooks

  private handleFullResync(): void {
    this.subagentCrewStore.resetPrewarmCooldowns();
    this.reloadFleetAsync();
    this.personalAgentStore.refreshBriefing(true);
    if (this.selectedHostId.length > 0) {
      this.reloadHostAsync(this.selectedHostId);
    }
    if (!this.isNewSessionDraft && this.selectedHostId.length > 0 && this.selectedAgentId.length > 0) {
      const session = this.stageStore.getOrCreateSession(this.selectedHostId, this.selectedAgentId);
      this.stageStore.reloadFull(session, { limit: this.stageTailLimit() }, 'resync').catch((err: Object) => {
        orbitLogWarn('OrbitStore', 'Resync stage reload failed', err);
      });
    }
    // Resync strictly against the currently visible side-panel tab's own target (host/agent/cwd/slot).
    if (this.isSidePanelActuallyVisible()) {
      const tab = this.sidePanelStore.activeTab;
      if (tab !== null && tab.hostId.length > 0) {
        if (tab.hostId !== this.selectedHostId) {
          this.reloadHostAsync(tab.hostId);
        }
        const tabCwd = tab.cwd !== null ? tab.cwd : '';
        if (tab.kind === 'review' && tabCwd.length > 0 && this.bridge !== null) {
          const staged = tab.gitStaged === true;
          this.gitReviewStore.requestScopedGitReviewFetch(tab.hostId, tabCwd, staged, tab.path);
          this.gitPanelRevision += 1;
        } else if (tab.kind === 'files' && tabCwd.length > 0 && this.bridge !== null) {
          try {
            this.bridge.fetchWorkspaceFiles(tab.hostId, tabCwd);
          } catch (_err) {
            // Best-effort resync trigger
          }
          this.gitPanelRevision += 1;
        } else if (tab.kind === 'terminal') {
          this.terminalPanelRevision += 1;
        } else if (tab.kind === 'board') {
          const hostDetail = this.getScopedHostDetail(tab.hostId);
          const verifiedWs = hostDetail !== null
            ? this.verifyScopedWorkspace(hostDetail, tabCwd, tab.workspaceId ?? '', tab.agentId)
            : null;
          const wsId = verifiedWs !== null ? verifiedWs.workspace_id : '';
          if (wsId.length > 0 && this.bridge !== null) {
            try {
              this.bridge.fetchWorkspaceBoard(tab.hostId, wsId);
              this.bridge.fetchWorkspaceEvents(tab.hostId, wsId, 30);
            } catch (_err) {
              // Best-effort resync trigger
            }
          }
          this.panelDataRevision += 1;
        } else if (tab.kind === 'subagent' || tab.kind === 'peer') {
          const managedId = (tab.childAgentId !== undefined && tab.childAgentId !== null && tab.childAgentId.length > 0)
            ? tab.childAgentId
            : (tab.kind === 'peer' ? (tab.agentId ?? '') : '');
          if (managedId.length > 0) {
            const subSess = this.stageStore.getOrCreateSession(tab.hostId, managedId);
            this.stageStore.reloadFull(subSess, { limit: this.stageTailLimit() }, 'resync').catch((err: Object) => {
              orbitLogWarn('OrbitStore', 'Resync panel agent reload failed', err);
            });
          } else if (tab.providerSubagentId !== undefined && tab.providerSubagentId !== null && tab.providerSubagentId.length > 0) {
            this.providerSubagentRevision += 1;
            this.providerSubagentResyncRevision += 1;
          }
        } else {
          this.panelDataRevision += 1;
        }
      }
    }
  }

  public scheduleDebugStageReplay(hostId: string, agentId: string, framesJson: string): void {
    if (this.bridge === null) {
      this.pendingReplayHostId = hostId;
      this.pendingReplayAgentId = agentId;
      this.pendingReplayFramesJson = framesJson;
      return;
    }
    this.startDebugStageReplay(hostId, agentId, framesJson);
  }

  public startDebugStageReplay(hostId: string, agentId: string, framesJson: string): void {
    if (this.bridge === null || hostId.length === 0 || agentId.length === 0) {
      return;
    }
    if (this.replayFinishTimerId !== -1) {
      clearTimeout(this.replayFinishTimerId);
      this.replayFinishTimerId = -1;
    }
    this.fleetStore.injectSyntheticHostIfEmpty(hostId, 'Perf Replay');
    this.fleetStore.setSelectedHostId(hostId);
    this.showGlobalOverview = false;
    this.isNewSessionDraft = false;
    this.selectedAgentId = agentId;
    this.stageStore.activateSession(hostId, agentId);
    try {
      OrbitPerfProbe.setEnabled(true);
      OrbitPerfProbe.mark('perf.replay_started');
      this.bridge.debugReplayStageDeltasJson(hostId, agentId, framesJson);
      // 500 frames @ 40 fps = 12.5s; flush OrbitPerf metrics and release replay state after 15.5s.
      this.replayFinishTimerId = setTimeout((): void => {
        this.replayFinishTimerId = -1;
        OrbitPerfProbe.mark('perf.replay_finished');
        OrbitPerfProbe.flushNow();
        try {
          this.bridge?.debugReplayStageDeltasJson(hostId, agentId, '[]');
        } catch (_cleanupErr) {
          // Ignore cleanup errors on shutdown
        }
      }, 15500);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'debugReplayStageDeltasJson failed', err as Object);
    }
  }

  // Fleet, Host & Directory Operations

  private shouldNotifyFleetOverviewLoaded(snap: FleetOverviewDto): boolean {
    if (this.fleetStore.didLastFleetOverviewChange()) {
      return true;
    }
    if (this.pendingOpenHostId.length > 0) {
      return true;
    }
    return this.selectedHostId.length === 0 && snap.hosts.length > 0;
  }

  public reloadFleet(): void {
    if (this.bridge === null) {
      return;
    }
    const snap = this.fleetStore.reloadFleetSync();
    if (snap !== null && this.shouldNotifyFleetOverviewLoaded(snap)) {
      this.onFleetOverviewLoaded(snap);
    }
  }

  public reloadFleetAsync(): void {
    if (this.bridge === null) {
      return;
    }
    this.fleetStore.reloadFleetAsync().then((snap: FleetOverviewDto | null): void => {
      if (snap !== null && this.shouldNotifyFleetOverviewLoaded(snap)) {
        this.onFleetOverviewLoaded(snap);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'reloadFleetAsync failed', err);
    });
  }

  private onFleetOverviewLoaded(snap: FleetOverviewDto): void {
    const hasValidPendingDeepLink =
      this.pendingDeepLink.length > 0 && this.pendingDeepLinkNavSeq === this.navigationSeq;
    if (this.pendingOpenHostId.length > 0) {
      const targetHost = this.pendingOpenHostId;
      const targetAgent = this.pendingOpenAgentId;
      const targetEvent = this.pendingOpenEventKind;
      const targetNavSeq = this.pendingOpenNavSeq;
      const targetReq = this.pendingOpenRequestId;
      const targetSeq = this.pendingOpenSeq;
      this.pendingOpenHostId = '';
      this.pendingOpenAgentId = '';
      this.pendingOpenEventKind = '';
      this.pendingOpenNavSeq = 0;
      this.pendingOpenRequestId = '';
      this.pendingOpenSeq = 0;
      // Only replay a queued deep-link if NO newer user navigation superseded it (R3-P1-2).
      if (targetNavSeq === this.navigationSeq) {
        if (snap.hosts.some((h: HostCardDto): boolean => h.host_id === targetHost)) {
          this.openSessionFromDeepLink(targetHost, targetAgent, targetEvent, targetReq, targetSeq);
        } else {
          this.showToast('Host not found', true);
          if (this.selectedHostId.length === 0 && snap.hosts.length > 0 && !hasValidPendingDeepLink) {
            // Default first-host selection is initialization, NOT user navigation (never bumps navigationSeq).
            this.selectHostInternal(snap.hosts[0].host_id, false);
          } else {
            this.refreshSidebarAsync();
          }
        }
      } else {
        this.refreshSidebarAsync();
      }
    } else if (this.selectedHostId.length === 0 && snap.hosts.length > 0) {
      if (!hasValidPendingDeepLink) {
        // Default first-host selection during cold start MUST NOT bump `navigationSeq` or cancel
        // a valid queued launch URI (R3-P1-2).
        this.selectHostInternal(snap.hosts[0].host_id, false);
      } else {
        this.refreshSidebarAsync();
      }
    } else {
      this.refreshSidebarAsync();
    }
    if (!hasValidPendingDeepLink) {
      this.fleetStore.ensureAllHostsDetailsAsync();
    }
    this.personalAgentStore.refreshBriefing(false);
    if (this.pushToken.length > 0) {
      this.syncPushTokenToAllHosts(false);
    }
  }

  private agentQueueKey(hostId: string, agentId: string): string {
    return `${hostId}::${agentId}`;
  }

  private selectedHostSupportsServerQueue(): boolean {
    if (this.currentHostDetail !== null && this.currentHostDetail.host.host_id === this.selectedHostId) {
      return this.currentHostDetail.host.supports_server_queue === true;
    }
    for (let i = 0; i < this.hosts.length; i++) {
      if (this.hosts[i].host_id === this.selectedHostId) {
        return this.hosts[i].supports_server_queue === true;
      }
    }
    return false;
  }

  private hostSupportsServerQueueById(hostId: string): boolean {
    if (this.currentHostDetail !== null && this.currentHostDetail.host.host_id === hostId) {
      return this.currentHostDetail.host.supports_server_queue === true;
    }
    for (let i = 0; i < this.hosts.length; i++) {
      if (this.hosts[i].host_id === hostId) {
        return this.hosts[i].supports_server_queue === true;
      }
    }
    return false;
  }

  public selectedHostSupportsSafeQueueFlush(): boolean {
    return this.hostSupportsSafeQueueFlushById(this.selectedHostId);
  }

  private hostSupportsSafeQueueFlushById(hostId: string): boolean {
    if (this.currentHostDetail !== null && this.currentHostDetail.host.host_id === hostId) {
      return this.currentHostDetail.host.supports_safe_queue_flush === true;
    }
    for (let i = 0; i < this.hosts.length; i++) {
      if (this.hosts[i].host_id === hostId) {
        return this.hosts[i].supports_safe_queue_flush === true;
      }
    }
    return false;
  }

  /**
   * Returns `true` only when immediate tray Send/Steer can execute safely without risking
   * cancelling a pending human permission or question gate:
   * - Never allowed while awaiting permission or question;
   * - On server-queue hosts, requires explicit daemon capability `supports_safe_queue_flush === true`
   *   so connecting to an older v4 daemon never silently degrades to destructive Interrupt (P0-A).
   */
  public canSafelyFlushActiveQueuedPrompt(): boolean {
    if (this.isActiveAgentAwaitingPermission()) {
      return false;
    }
    if (this.selectedHostSupportsServerQueue()) {
      return this.selectedHostSupportsSafeQueueFlush();
    }
    return true;
  }

  private syncActiveQueuedPrompts(): void {
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      this.activeQueuedPrompts = [];
      return;
    }
    const key = this.agentQueueKey(this.selectedHostId, this.selectedAgentId);
    const localList = this.queuedPromptsByAgent.get(key);
    if (this.selectedHostSupportsServerQueue()) {
      let activeAgent: AgentCardDto | null = null;
      if (this.currentHostDetail !== null) {
        for (let i = 0; i < this.currentHostDetail.agents.length; i++) {
          if (this.currentHostDetail.agents[i].agent_id === this.selectedAgentId) {
            activeAgent = this.currentHostDetail.agents[i];
            break;
          }
        }
      }
      const serverList: QueuedPromptDto[] | undefined =
        activeAgent !== null ? activeAgent.queued_prompts : undefined;
      const merged: QueuedPromptItem[] = [];
      const seenServerIds: Set<string> = new Set<string>();
      if (serverList !== undefined) {
        for (let i = 0; i < serverList.length; i++) {
          const sq = serverList[i];
          seenServerIds.add(sq.queue_id);
          let cached: QueuedPromptItem | null = null;
          if (localList !== undefined) {
            for (let j = 0; j < localList.length; j++) {
              if (localList[j].id === sq.queue_id) {
                cached = localList[j];
                break;
              }
            }
          }
          if (cached !== null) {
            merged.push(cached);
          } else {
            const sqBadges: PromptBadgeDto[] = sq.badges !== undefined ? sq.badges : [];
            merged.push({
              id: sq.queue_id,
              messageId: `u_q_${sq.queue_id}`,
              hostKey: key,
              rawText: sq.display_text,
              displayPrompt: sq.display_text,
              wirePrompt: sq.display_text,
              badgesJson: sqBadges.length > 0 ? JSON.stringify(sqBadges) : null,
              badges: sqBadges,
              quotedSnippets: [],
              stagedAttachments: [],
              inlineMentions: [],
              createdAtMs: Date.now()
            });
          }
        }
      }
      // Keep locally enqueued items awaiting confirmation or retained in retryable-failed state
      // visible in the tray so stale/empty HostDetails never hide them (R3-06 / R4-06).
      if (localList !== undefined) {
        for (let i = 0; i < localList.length; i++) {
          const localItem = localList[i];
          const flightKey = `${key}::${localItem.id}`;
          const inFlightOp =
            this.inFlightFlushQueueKeys.has(flightKey) ||
            this.inFlightRemoveQueueKeys.has(flightKey);
          const syncState = this.serverQueueSyncStateByKey.get(flightKey);
          if (shouldShowLocalQueueMirrorItem(seenServerIds.has(localItem.id), inFlightOp, syncState)) {
            merged.push(localItem);
          }
        }
      }
      this.activeQueuedPrompts = merged;
      return;
    }
    if (localList === undefined || localList.length === 0) {
      this.activeQueuedPrompts = [];
      return;
    }
    const copy: QueuedPromptItem[] = [];
    for (let i = 0; i < localList.length; i++) {
      copy.push(localList[i]);
    }
    this.activeQueuedPrompts = copy;
  }

  private hasPendingGatesForTargetAgent(hostId: string, agent: AgentCardDto): boolean {
    if (
      agent.is_awaiting_permission ||
      agent.status.state === 'awaiting_permission'
    ) {
      return true;
    }
    const detail = this.currentHostDetail;
    if (detail !== null && detail.host.host_id === hostId && detail.pending_permissions !== undefined) {
      for (let i = 0; i < detail.pending_permissions.length; i++) {
        if (detail.pending_permissions[i].agent_id === agent.agent_id) {
          return true;
        }
      }
    }
    const targetSession = this.stageStore.getSession(hostId, agent.agent_id);
    if (
      targetSession !== null &&
      (targetSession.pendingPermissions.length > 0 || targetSession.pendingQuestions.length > 0)
    ) {
      return true;
    }
    if (
      hostId === this.selectedHostId &&
      agent.agent_id === this.selectedAgentId &&
      (this.pendingPermissions.length > 0 || this.pendingQuestions.length > 0)
    ) {
      return true;
    }
    return false;
  }

  private isQueueItemOpInFlight(flightKey: string): boolean {
    return this.inFlightFlushQueueKeys.has(flightKey) || this.inFlightRemoveQueueKeys.has(flightKey);
  }

  private markQueueItemFlushInFlight(flightKey: string): void {
    this.inFlightFlushQueueKeys.add(flightKey);
    this.queueOpsRevision += 1;
  }

  private clearQueueItemFlushInFlight(flightKey: string): void {
    if (this.inFlightFlushQueueKeys.delete(flightKey)) {
      this.queueOpsRevision += 1;
    }
  }

  private markQueueItemRemoveInFlight(flightKey: string): void {
    this.inFlightRemoveQueueKeys.add(flightKey);
    this.queueOpsRevision += 1;
  }

  private clearQueueItemRemoveInFlight(flightKey: string): void {
    if (this.inFlightRemoveQueueKeys.delete(flightKey)) {
      this.queueOpsRevision += 1;
    }
  }

  public isActiveQueueItemBusy(itemId: string): boolean {
    // Subscribe ArkUI views to reactive `queueOpsRevision` updates when in-flight sets change (R7-05).
    const rev = this.queueOpsRevision;
    if (rev < 0 || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return false;
    }
    const flightKey = `${this.agentQueueKey(this.selectedHostId, this.selectedAgentId)}::${itemId}`;
    return this.isQueueItemOpInFlight(flightKey);
  }

  private drainQueuedPromptsForAgentIfIdle(hostId: string, agent: AgentCardDto): void {
    if (this.bridge === null || hostId.length === 0 || agent.agent_id.length === 0) {
      return;
    }
    if (this.hostSupportsServerQueueById(hostId)) {
      return;
    }
    if (
      agent.is_running ||
      agent.status.state === 'running' ||
      agent.status.state === 'initializing' ||
      agent.status.state === 'closed' ||
      this.hasPendingGatesForTargetAgent(hostId, agent)
    ) {
      return;
    }
    const key = this.agentQueueKey(hostId, agent.agent_id);
    if (this.inFlightLegacyDrainAgents.has(key)) {
      return;
    }
    const queue = this.queuedPromptsByAgent.get(key);
    if (queue === undefined || queue.length === 0) {
      return;
    }
    const nextItem = queue[0];
    const flightKey = `${key}::${nextItem.id}`;
    if (this.isQueueItemOpInFlight(flightKey)) {
      return;
    }
    this.inFlightLegacyDrainAgents.add(key);
    this.markQueueItemFlushInFlight(flightKey);
    void this.executeLegacyQueueDrainItem(hostId, agent.agent_id, key, flightKey, nextItem);
  }

  private resolveStableQueueMessageId(item: QueuedPromptItem): string {
    if (item.messageId !== undefined && item.messageId.trim().length > 0) {
      return item.messageId.trim();
    }
    return `u_q_${item.id}`;
  }

  private hasConfirmedAuthoritativePromptMessageId(
    hostId: string,
    agentId: string,
    messageId: string
  ): boolean {
    if (messageId.length === 0) {
      return false;
    }
    const session = this.stageStore.getSession(hostId, agentId);
    if (session === null) {
      return false;
    }
    const expectedKey = `user_prompt:${messageId}`;
    for (let i = 0; i < session.turns.length; i++) {
      const prompt = session.turns[i].userPrompt;
      if (prompt !== null && prompt.seq > 0 && prompt.itemKey === expectedKey) {
        return true;
      }
    }
    return false;
  }

  private async executeLegacyQueueDrainItem(
    hostId: string,
    agentId: string,
    key: string,
    flightKey: string,
    nextItem: QueuedPromptItem
  ): Promise<void> {
    if (this.bridge === null) {
      this.inFlightLegacyDrainAgents.delete(key);
      this.clearQueueItemFlushInFlight(flightKey);
      return;
    }
    const stableMessageId = this.resolveStableQueueMessageId(nextItem);
    // Keep the pending queued mirror and original staged attachments intact until daemon
    // Ack confirms delivery; reuse stable `messageId` and skip re-sending if the authoritative
    // timeline already recorded this `UserPrompt` (`seq > 0`) before a lost Ack (R3-07 / R4-08).
    if (!this.hasConfirmedAuthoritativePromptMessageId(hostId, agentId, stableMessageId)) {
      try {
        if (
          nextItem.commandInvocationJson !== undefined &&
          nextItem.commandInvocationJson !== null &&
          nextItem.commandInvocationJson.length > 0
        ) {
          const parsedInv = JSON.parse(nextItem.commandInvocationJson) as Object;
          const drainReq: SendPromptWithBehaviorRequestDto = {
            host_id: hostId,
            agent_id: agentId,
            prompt: nextItem.wirePrompt,
            display_prompt: nextItem.displayPrompt,
            badges_json: nextItem.badgesJson,
            behavior: 'queue',
            message_id: stableMessageId,
            command_invocation: parsedInv
          };
          await this.bridge.sendPromptWithBehaviorJson(JSON.stringify(drainReq));
        } else {
          await this.bridge.sendPromptWithMeta(
            hostId,
            agentId,
            nextItem.wirePrompt,
            nextItem.displayPrompt,
            nextItem.badgesJson,
            stableMessageId
          );
        }
      } catch (e) {
        this.inFlightLegacyDrainAgents.delete(key);
        this.clearQueueItemFlushInFlight(flightKey);
        this.syncActiveQueuedPrompts();
        this.showToast((e as Error).message || 'Failed to send queued prompt', true);
        return;
      }
    }
    this.inFlightLegacyDrainAgents.delete(key);
    this.clearQueueItemFlushInFlight(flightKey);
    const latestQueue = this.queuedPromptsByAgent.get(key);
    let removedAttachments: ComposerAttachmentItem[] = [];
    if (latestQueue !== undefined) {
      const rest: QueuedPromptItem[] = [];
      let removed = false;
      for (let i = 0; i < latestQueue.length; i++) {
        if (!removed && latestQueue[i].id === nextItem.id) {
          removed = true;
          removedAttachments = latestQueue[i].stagedAttachments;
        } else {
          rest.push(latestQueue[i]);
        }
      }
      if (rest.length > 0) {
        this.queuedPromptsByAgent.set(key, rest);
      } else {
        this.queuedPromptsByAgent.delete(key);
      }
    }
    this.syncActiveQueuedPrompts();
    this.cleanupStagedAttachmentTempPreviews(removedAttachments);
    if (hostId === this.selectedHostId && agentId === this.selectedAgentId) {
      this.reloadStage();
    }
    this.showToast('Sent queued prompt', false);
  }

  public resolveWorkspaceBranch(cwd: string): string {
    if (cwd.trim().length === 0) {
      return '';
    }
    const st = this.gitStatus;
    if (
      st !== null &&
      st.branch !== null &&
      st.branch.trim().length > 0 &&
      st.cwd.trim().length > 0 &&
      cwdPathsEquivalent(cwd, st.cwd)
    ) {
      return st.branch.trim();
    }
    const detail = this.currentHostDetail;
    if (detail !== null) {
      const activeWsId = (this.currentAgent?.workspace_id ?? '').trim();
      if (activeWsId.length > 0) {
        for (let i = 0; i < detail.workspaces.length; i++) {
          const ws = detail.workspaces[i];
          if (
            ws.workspace_id === activeWsId &&
            cwdPathsEquivalent(ws.cwd, cwd) &&
            ws.git_branch !== null &&
            ws.git_branch.trim().length > 0
          ) {
            return ws.git_branch.trim();
          }
        }
      }
      for (let i = 0; i < detail.discovered_projects.length; i++) {
        const dp = detail.discovered_projects[i];
        if (
          cwdPathsEquivalent(dp.path, cwd) &&
          dp.git_branch !== null &&
          dp.git_branch.trim().length > 0
        ) {
          return dp.git_branch.trim();
        }
      }
      for (let i = 0; i < detail.workspaces.length; i++) {
        const ws = detail.workspaces[i];
        if (
          cwdPathsEquivalent(ws.cwd, cwd) &&
          ws.git_branch !== null &&
          ws.git_branch.trim().length > 0
        ) {
          return ws.git_branch.trim();
        }
      }
    }
    return '';
  }

  public selectHost(hostId: string): void {
    this.selectHostInternal(hostId, true, true);
  }

  private selectHostInternal(
    hostId: string,
    bumpNavigation: boolean,
    autoSelectFirstAgent: boolean = true
  ): void {
    if (hostId.length === 0) {
      return;
    }
    if (bumpNavigation) {
      this.navigationSeq += 1;
    }
    // Capture source draft scope BEFORE mutating `selectedHostId` so host A's badges/quotes/
    // attachments are saved into host A's scope and NEVER leak into host B (P0 · R5-01).
    const prevScopeKey = this.currentComposerDraftExtrasScopeKey();
    const prevWasPa = this.isCurrentSessionPersonalAgent();
    const prevHostId = this.selectedHostId;
    const prevAgentId = this.selectedAgentId;
    const changed = this.fleetStore.setSelectedHostId(hostId);
    if (changed || bumpNavigation) {
      this.hostSelectionEpoch += 1;
    }
    this.pushPrefs = clonePushPreferences(this.getPushPreferencesForHost(hostId));
    if (changed) {
      this.saveActiveDraftExtrasToScopeKey(prevScopeKey);
      const prevHostKey = prevHostId.trim();
      if (
        prevHostKey.length > 0 &&
        this.activeCwdHostId === prevHostKey &&
        this.activeCwd.length > 0
      ) {
        this.hostActiveCwdMap.set(prevHostKey, this.activeCwd);
      }
      const nextHostKey = hostId.trim();
      this.activeCwd = this.hostActiveCwdMap.get(nextHostKey) ?? '~';
      this.activeCwdHostId = nextHostKey;
      if (prevWasPa && prevHostId.length > 0 && prevAgentId.length > 0) {
        this.markPersonalAgentVisitedNow(prevHostId, prevAgentId);
        this.personalAgentStore.clearActiveVisitKey();
      }
      this.briefingViewingOpen = false;
      this.showBriefingSheet = false;
      this.briefingDismissedByUserForPaKey = '';
      if (this.isDiffTargetPinned) {
        this.closeGitInspector();
      } else {
        this.resetGitCollabState();
      }
      this.clearPendingDecisionFocus();
      this.automationsRefreshSeq += 1;
      this.sideQuestionGen += 1;
      this.sideQuestionStreaming = false;
      this.invalidateComposerTransientState(false);
      this.clearContextOccupancy();
      this.selectedAgentId = '';
      this.isNewSessionDraft = false;
      this.currentAgent = null;
      this.stageStore.clearActiveSession();
      this.composerStore.setActiveScope(hostId, '');
      this.loadDraftExtrasForScope(hostId, '');
      this.sidePanelStore.switchScope(hostId, null);
      this.schedules = [];
      this.conditionalTimers = [];
      this.goalRuns = [];
      this.pendingServerGoalByKey.clear();
      this.monitorWatches = [];
      this.workflowRuns = [];
      this.automationsLoading = false;
      this.resetWorkspaceBoardState();
      this.syncActiveQueuedPrompts();
      this.preloadSlashCommandsForCurrentScope();
      this.syncLiveClockState();
    }
    this.reloadHostAsync(hostId, autoSelectFirstAgent);
    this.refreshSidebarAsync();
    if (this.bridge !== null) {
      const hostState = this.resolveHostConnectionState(hostId);
      if (shouldConnectHostOnRefresh(hostState)) {
        this.bridge.connectHost(hostId);
      }
      this.bridge.refreshHost(hostId);
      this.refreshQuotasForHostSilent(hostId, false, false);
      this.bridge.refreshProviderModels(hostId, false);
    }
  }

  public reloadHost(hostId: string): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    const detail = this.fleetStore.reloadHostSync(hostId);
    if (detail !== null) {
      this.applyReplacedOptimisticMappings(hostId, detail);
      if (hostId === this.selectedHostId) {
        this.onHostDetailLoaded(hostId, detail, true, goalReadStart);
      }
      if (this.isHostVisibleInSidePanel(hostId)) {
        this.panelDataRevision += 1;
      }
    }
  }

  public reloadHostAsync(hostId: string, autoSelectFirstAgent: boolean = true): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    const configWriteSeqSnapshot = this.snapshotAgentConfigWriteSeqs();
    this.fleetStore.reloadHostAsync(hostId).then((detail: HostDetailDto | null): void => {
      if (detail === null) {
        return;
      }
      this.applyReplacedOptimisticMappings(hostId, detail);
      if (hostId === this.selectedHostId) {
        this.onHostDetailLoaded(
          hostId,
          detail,
          autoSelectFirstAgent,
          goalReadStart,
          configWriteSeqSnapshot
        );
      }
      if (this.isHostVisibleInSidePanel(hostId)) {
        this.panelDataRevision += 1;
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'reloadHostAsync failed', err);
    });
  }

  private applyReplacedOptimisticMappings(hostId: string, detail: HostDetailDto): void {
    const replacedMap = detail.replaced_optimistic_agents;
    if (replacedMap === undefined || replacedMap === null) {
      return;
    }
    const optIds = Object.keys(replacedMap);
    for (let i = 0; i < optIds.length; i++) {
      const oldOptId = optIds[i];
      const newAgentId = replacedMap[oldOptId];
      if (
        typeof newAgentId !== 'string' ||
        newAgentId.trim().length === 0 ||
        oldOptId === newAgentId
      ) {
        continue;
      }
      const stillHasOpt = detail.agents.some((a: AgentCardDto) => a.agent_id === oldOptId);
      if (stillHasOpt) {
        continue;
      }
      const oldKey = this.agentQueueKey(hostId, oldOptId);
      const newKey = this.agentQueueKey(hostId, newAgentId);
      this.createdOptimisticAgentKeys.delete(this.optimisticAgentKey(hostId, oldOptId));
      const pendingQueue = this.queuedPromptsByAgent.get(oldKey);
      if (pendingQueue !== undefined && pendingQueue.length > 0) {
        const existing = this.queuedPromptsByAgent.get(newKey) ?? [];
        this.queuedPromptsByAgent.delete(oldKey);
        this.queuedPromptsByAgent.set(newKey, existing.concat(pendingQueue));
      }
      const oldDraftKey = composerDraftScopeKey(hostId, oldOptId);
      const newDraftKey = composerDraftScopeKey(hostId, newAgentId);
      const oldExtras = this.draftExtrasByScope.get(oldDraftKey);
      if (oldExtras !== undefined) {
        this.draftExtrasByScope.delete(oldDraftKey);
        this.draftExtrasByScope.set(newDraftKey, oldExtras);
      }
      this.composerStore.remapScope(hostId, oldOptId, hostId, newAgentId);
      this.sidePanelStore.remapOptimisticScopes(hostId, oldOptId, newAgentId);
      this.remapScopedSideQuestion(
        this.sidePanelStore.scopeKeyFor(hostId, oldOptId),
        this.sidePanelStore.scopeKeyFor(hostId, newAgentId),
        newAgentId
      );
      this.stageStore.dropSession(hostId, oldOptId);

      if (hostId === this.selectedHostId && this.selectedAgentId === oldOptId) {
        this.selectedAgentId = newAgentId;
        this.isNewSessionDraft = false;
        this.stageStore.activateSession(hostId, newAgentId);
        this.syncActiveQueuedPrompts();
        if (this.bridge !== null) {
          this.bridge.openAgentTimeline(hostId, this.selectedAgentId);
        }
        this.reloadStage();
      }
    }
  }

  private onHostDetailLoaded(
    hostId: string,
    detail: HostDetailDto,
    autoSelectFirstAgent: boolean = true,
    goalReadStart: GoalReadStartSnapshot | null = null,
    configWriteSeqSnapshot: Map<string, number> | null = null
  ): void {
    if (this.bridge === null) {
      return;
    }
    try {
      this.schedules = detail.schedules ?? [];
      this.conditionalTimers = detail.conditional_timers ?? [];
      const effectiveGoalReadStart =
        goalReadStart !== null ? goalReadStart : this.snapshotGoalReadStartForHost(hostId);
      const nextGoals = detail.goal_runs ?? [];
      this.goalRuns = mergeGoalRunsPreservingNewerWrites(
        hostId,
        this.goalRuns,
        nextGoals,
        this.goalWriteVersionByKey,
        this.goalCommittedVersionByKey,
        effectiveGoalReadStart,
        this.inFlightGoalWritesByKey,
        this.pendingServerGoalByKey,
        this.lastAppliedGoalListReadSeqByHost
      );
      this.monitorWatches = detail.monitor_watches ?? [];
      this.workflowRuns = detail.workflow_runs ?? [];
      this.syncActiveWorkspaceBoardFromDetail(detail);

      // Consume every explicit optimistic -> real replacement map entry for this host
      // (even when the user already switched away from the optimistic scope).
      this.applyReplacedOptimisticMappings(hostId, detail);

      if (hostId === this.selectedHostId && (this.activeCwd === '~' || this.activeCwd.length === 0)) {
        if (detail.workspaces.length > 0) {
          this.setActiveCwd(detail.workspaces[0].cwd);
        } else if (detail.discovered_projects.length > 0) {
          this.setActiveCwd(detail.discovered_projects[0].path);
        } else if (detail.agents.length > 0) {
          this.setActiveCwd(detail.agents[0].cwd);
        }
      }

      const hasPendingDeepLinkOrOpen =
        (this.pendingDeepLink.length > 0 && this.pendingDeepLinkNavSeq === this.navigationSeq) ||
        (this.pendingOpenHostId.length > 0 && this.pendingOpenNavSeq === this.navigationSeq) ||
        (this.pendingAgentValidationHostId.length > 0 &&
          this.pendingAgentValidationAgentId.length > 0 &&
          this.pendingAgentValidationNavSeq === this.navigationSeq);
      const hasInFlightAgentHydration =
        this.inFlightAgentHydrationNavSeq > 0 &&
        this.inFlightAgentHydrationNavSeq === this.navigationSeq;

      if (this.selectedAgentId.length > 0) {
        let matchedAgent: AgentCardDto | null = null;
        for (let i = 0; i < detail.agents.length; i++) {
          if (detail.agents[i].agent_id === this.selectedAgentId) {
            matchedAgent = detail.agents[i];
            break;
          }
        }
        if (matchedAgent === null) {
          this.currentAgent = null;
        } else if (!this.isNewSessionDraft && hostId === this.selectedHostId) {
          const prevSeq = this.currentAgent?.latest_seq ?? -1;
          const scopeKey = this.agentConfigScopeKey(hostId, matchedAgent.agent_id);
          const skipComposerConfigSync =
            configWriteSeqSnapshot !== null &&
            (configWriteSeqSnapshot.get(scopeKey) ?? 0) !==
              this.getAgentConfigWriteSeqForScope(hostId, matchedAgent.agent_id);
          // Let `applyAuthoritativeAgentConfigToComposer` diff against the prior `this.currentAgent`
          // BEFORE updating `this.currentAgent`, so remote provider/model/effort changes apply live (P0-4).
          this.applyAuthoritativeAgentConfigToComposer(matchedAgent, false, skipComposerConfigSync);
          this.scheduleMarkAgentSeen(
            hostId,
            this.selectedAgentId,
            matchedAgent.latest_seq,
            !matchedAgent.is_running,
            matchedAgent.is_unread === true
          );
          if (!matchedAgent.is_running && matchedAgent.latest_seq !== prevSeq) {
            void this.refreshContextOccupancy();
          }
        } else {
          this.currentAgent = matchedAgent;
        }
        this.syncActiveQueuedPrompts();
      } else if (
        autoSelectFirstAgent &&
        !hasPendingDeepLinkOrOpen &&
        !hasInFlightAgentHydration &&
        !this.isNewSessionDraft &&
        detail.agents.length > 0 &&
        this.stageTurns.length === 0 &&
        !this.hasComposerDraftContent()
      ) {
        // Automatic default first-agent selection MUST NOT bump `navigationSeq` (R3-P1-2).
        this.selectAgentInternal(detail.agents[0].agent_id, false);
      }

      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        if (!this.hasUserCustomizedDraftModel) {
          this.applyPersistedHostDefaultsToDraft(hostId);
        }
        const available = detail.host.available_providers;
        const targetProvider =
          available.length > 0 && !available.includes(this.composerProvider)
            ? available[0]
            : this.composerProvider;
        this.syncDefaultModelAndEffort(targetProvider);
      }
      this.refreshSidebarAsync();

      if (detail.host.supports_server_queue === true) {
        // Authoritative daemon detail arrived: clean up temp clipboard previews ONLY for locally
        // mirrored queued prompts confirmed consumed/deleted on server, NEVER wiping newer
        // unconfirmed optimistic enqueues when a stale/empty HostDetail arrives (R3-06 / P1-13 / R7-04).
        const attachmentsToCleanup: ComposerAttachmentItem[] = [];
        for (let i = 0; i < detail.agents.length; i++) {
          const ag = detail.agents[i];
          const key = this.agentQueueKey(hostId, ag.agent_id);
          const localList = this.queuedPromptsByAgent.get(key);
          if (localList === undefined || localList.length === 0) {
            continue;
          }
          const authoritativeServerIds: Set<string> = new Set<string>();
          const optimisticServerIds: Set<string> = new Set<string>();
          const hostConnected =
            detail.host.connection_state === 'online_direct' ||
            detail.host.connection_state === 'online_relay';
          const sq = ag.queued_prompts ?? [];
          for (let sIdx = 0; sIdx < sq.length; sIdx++) {
            if (sq[sIdx].is_optimistic === true || !hostConnected) {
              optimisticServerIds.add(sq[sIdx].queue_id);
            } else {
              authoritativeServerIds.add(sq[sIdx].queue_id);
            }
          }
          const rejectedServerIds: Set<string> = new Set<string>();
          const rejs = ag.rejected_queue_ids ?? [];
          for (let rIdx = 0; rIdx < rejs.length; rIdx++) {
            rejectedServerIds.add(rejs[rIdx]);
          }
          const surviving: QueuedPromptItem[] = [];
          for (let lIdx = 0; lIdx < localList.length; lIdx++) {
            const item = localList[lIdx];
            const flightKey = `${key}::${item.id}`;
            const inAuthoritativeQueue = authoritativeServerIds.has(item.id);
            const inOptimisticQueue = optimisticServerIds.has(item.id);
            const isServerRejected = rejectedServerIds.has(item.id);
            const inFlightOp = this.isQueueItemOpInFlight(flightKey);
            const syncState = this.serverQueueSyncStateByKey.get(flightKey);
            const stableMsgId = this.resolveStableQueueMessageId(item);
            const confirmedInTimeline =
              !inAuthoritativeQueue &&
              !inOptimisticQueue &&
              !inFlightOp &&
              (syncState === 'pending_server_confirm' || syncState === 'failed_retryable') &&
              this.hasConfirmedAuthoritativePromptMessageId(hostId, ag.agent_id, stableMsgId);
            const action = reconcileServerQueueMirrorItem(
              inAuthoritativeQueue,
              inFlightOp,
              syncState,
              confirmedInTimeline,
              inOptimisticQueue,
              isServerRejected
            );
            if (action === 'mark_failed_retryable') {
              this.serverQueueSyncStateByKey.set(flightKey, 'failed_retryable');
              surviving.push(item);
            } else if (action === 'keep_confirmed') {
              this.serverQueueSyncStateByKey.set(flightKey, 'confirmed_queued');
              surviving.push(item);
            } else if (action === 'keep_unchanged') {
              surviving.push(item);
            } else {
              this.serverQueueSyncStateByKey.delete(flightKey);
              for (let aIdx = 0; aIdx < item.stagedAttachments.length; aIdx++) {
                attachmentsToCleanup.push(item.stagedAttachments[aIdx]);
              }
            }
          }
          if (surviving.length > 0) {
            this.queuedPromptsByAgent.set(key, surviving);
          } else {
            this.queuedPromptsByAgent.delete(key);
          }
        }
        if (hostId === this.selectedHostId && this.selectedAgentId.length > 0) {
          this.syncActiveQueuedPrompts();
        }
        if (attachmentsToCleanup.length > 0) {
          this.cleanupStagedAttachmentTempPreviews(attachmentsToCleanup);
        }
      }

      this.observeHostDetailForNotifications(hostId, detail);

      if (this.pendingAgentValidationHostId === hostId && this.pendingAgentValidationAgentId.length > 0) {
        const valResult = this.validateDeepLinkAgentInDetail(
          detail,
          hostId,
          this.pendingAgentValidationAgentId
        );
        if (valResult !== 'pending') {
          const pHost = this.pendingAgentValidationHostId;
          const pAgent = this.pendingAgentValidationAgentId;
          const pEvent = this.pendingAgentValidationEventKind;
          const pReq = this.pendingAgentValidationRequestId;
          const pSeq = this.pendingAgentValidationSeq;
          const pNavSeq = this.pendingAgentValidationNavSeq;
          this.pendingAgentValidationHostId = '';
          this.pendingAgentValidationAgentId = '';
          this.pendingAgentValidationEventKind = '';
          this.pendingAgentValidationRequestId = '';
          this.pendingAgentValidationSeq = 0;
          this.pendingAgentValidationNavSeq = 0;
          if (pNavSeq === this.navigationSeq) {
            if (valResult === 'selected') {
              this.openSessionFromDeepLink(pHost, pAgent, pEvent, pReq, pSeq);
            } else {
              this.showLocalizedToast($r('app.string.briefing_sessionNotFound'), 'Session not found', true);
            }
          }
        }
      }

      for (let i = 0; i < detail.agents.length; i++) {
        this.drainQueuedPromptsForAgentIfIdle(hostId, detail.agents[i]);
      }
    } catch (e) {
      orbitLogWarn('OrbitStore', 'onHostDetailLoaded failed', e as Object);
    }
  }

  /**
   * Returns the exact (untrimmed) active workspace directory owned strictly by `hostId`,
   * or `''` when `hostId` has no recorded non-default (`~`) active directory.
   * NEVER returns another host's `activeCwd`.
   */
  public getActiveCwdForHost(hostId: string): string {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return '';
    }
    const mapped = this.hostActiveCwdMap.get(cleanHost);
    if (mapped !== undefined) {
      const exactMapped = nonBlankPath(mapped);
      if (exactMapped.length > 0 && exactMapped !== '~') {
        return exactMapped;
      }
      return '';
    }
    if (cleanHost === this.selectedHostId.trim() && cleanHost === this.activeCwdHostId.trim()) {
      const exactLive = nonBlankPath(this.activeCwd);
      if (exactLive.length > 0 && exactLive !== '~') {
        return exactLive;
      }
    }
    return '';
  }

  public setActiveCwd(cwd: string): void {
    if (cwd.length === 0) {
      return;
    }
    const targetHost = this.selectedHostId.trim();
    const changed = this.activeCwd !== cwd || this.activeCwdHostId !== targetHost;
    this.activeCwd = cwd;
    if (targetHost.length > 0) {
      this.hostActiveCwdMap.set(targetHost, cwd);
      this.activeCwdHostId = targetHost;
    }
    if (changed && (this.isNewSessionDraft || this.selectedAgentId.length === 0) && this.selectedHostId.length > 0) {
      const nextWsId = this.resolveScopedWorkspaceId(this.selectedHostId, cwd, null);
      this.sidePanelStore.rebindDraftCwd(this.selectedHostId, cwd, nextWsId);
    }
    if (changed) {
      this.refreshSidebar();
      if (this.currentHostDetail !== null) {
        this.syncActiveWorkspaceBoardFromDetail(this.currentHostDetail);
      } else {
        this.resetWorkspaceBoardState();
      }
    }
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      const canUpdateGitDiff = shouldApplyGitDiffForTarget(
        this.isDiffTargetPinned,
        this.diffTargetHostId,
        this.diffTargetCwd,
        this.selectedHostId,
        cwd,
        this.resolveHostHomeDir(this.selectedHostId)
      );
      try {
        if (canUpdateGitDiff) {
          this.bridge.fetchGitStatus(this.selectedHostId, cwd);
        }
        this.bridge.fetchWorkspaceFiles(this.selectedHostId, cwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'setActiveCwd fetch failed', err as Object);
      }
      if (canUpdateGitDiff) {
        this.gitDirty = true;
      }
      this.pendingWorkspaceFilesFetchScope = `${this.selectedHostId}::${cwd}`;
      this.reloadWorkspaceFiles();
    }
  }

  public startNewSessionDraft(cwd?: string, hostId?: string): void {
    this.navigationSeq += 1;
    const requestedHost = hostId !== undefined ? hostId.trim() : '';
    if (requestedHost.length > 0 && requestedHost !== this.selectedHostId) {
      this.selectHostInternal(requestedHost, false, false);
    }
    if (this.isCurrentSessionPersonalAgent() && this.selectedHostId.length > 0 && this.selectedAgentId.length > 0) {
      this.markPersonalAgentVisitedNow(this.selectedHostId, this.selectedAgentId);
      this.personalAgentStore.clearActiveVisitKey();
    }
    this.briefingViewingOpen = false;
    this.showBriefingSheet = false;
    if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
      this.shellStore.closeModal();
    }
    this.briefingDismissedByUserForPaKey = '';
    if (this.isDiffTargetPinned) {
      this.closeGitInspector();
    }
    this.clearPendingDecisionFocus();
    this.showGlobalOverview = false;
    const prevScopeKey = this.currentComposerDraftExtrasScopeKey();
    this.saveActiveDraftExtrasToScopeKey(prevScopeKey);
    this.invalidateComposerTransientState(false);
    this.clearContextOccupancy();
    this.showPersonalAgentSetup = false;
    this.isNewSessionDraft = true;
    this.selectedAgentId = '';
    this.currentAgent = null;
    this.stageStore.clearActiveSession();
    this.composerStore.setActiveScope(this.selectedHostId, '');
    this.loadDraftExtrasForScope(this.selectedHostId, '');
    if (this.selectedHostId.length > 0) {
      this.sidePanelStore.switchScope(this.selectedHostId, null);
    }
    this.activeSessionUsage = null;
    this.composerMode = this.defaultPermissionMode;
    this.applyPersistedHostDefaultsToDraft(this.selectedHostId);
    this.syncDefaultModelAndEffort(this.composerProvider);
    this.hydrateSyncedDraftForScope(this.selectedHostId, '');
    this.syncActiveQueuedPrompts();
    this.preloadSlashCommandsForCurrentScope();
    if (cwd !== undefined && cwd.length > 0) {
      this.setActiveCwd(cwd);
    } else if (this.currentHostDetail !== null) {
      this.syncActiveWorkspaceBoardFromDetail(this.currentHostDetail);
    } else {
      this.resetWorkspaceBoardState();
    }
    this.refreshSidebarAsync();
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.syncLiveClockState();
    this.triggerHapticPreset('action');
  }

  public buildManagedSubagentTab(
    childHostId: string,
    childAgentId: string,
    rootHostId: string,
    rootAgentId: string,
    directParentHostId: string,
    directParentAgentId: string,
    titleOverride: string = '',
    cwdOverride: string | null = null
  ): OrbitSidePanelTab {
    const cleanChildHost = childHostId.trim();
    const cleanChildAgent = childAgentId.trim();
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    const cleanDirectHost = directParentHostId.trim().length > 0 ? directParentHostId.trim() : cleanRootHost;
    const cleanDirectAgent = directParentAgentId.trim().length > 0 ? directParentAgentId.trim() : cleanRootAgent;
    const childCard = this.findAgentCardOnHost(cleanChildHost, cleanChildAgent);
    const title = titleOverride.trim().length > 0
      ? titleOverride.trim()
      : (childCard !== null && childCard.title.trim().length > 0 ? childCard.title.trim() : 'Subagent');
    const cwd = (cwdOverride !== null && cwdOverride.trim().length > 0)
      ? cwdOverride.trim()
      : (childCard !== null && childCard.cwd.length > 0 ? childCard.cwd : null);
    return {
      tabId: canonicalManagedSubagentTabId(cleanChildHost, cleanChildAgent),
      kind: 'subagent',
      hostId: cleanChildHost,
      agentId: cleanChildAgent,
      cwd: cwd,
      path: null,
      parentHostId: cleanRootHost,
      title: title,
      closable: true,
      parentAgentId: cleanRootAgent,
      directParentHostId: cleanDirectHost,
      directParentAgentId: cleanDirectAgent,
      childAgentId: cleanChildAgent
    };
  }

  public async resolveRootScopeHydratingChainAsync(
    startHostId: string,
    startAgentId: string,
    requireStartCardExists: boolean = false,
    isStillCurrent?: () => boolean
  ): Promise<OrbitHydratedRootResult> {
    const cleanStartHost = startHostId.trim();
    const cleanStartAgent = startAgentId.trim();
    if (cleanStartHost.length === 0 || cleanStartAgent.length === 0) {
      return {
        status: 'failed',
        hostId: '',
        rootAgentId: '',
        unresolvedHostId: null
      };
    }
    let resolved = this.sidePanelStore.resolveRootScope(cleanStartHost, cleanStartAgent, requireStartCardExists);
    const attemptedHosts: Set<string> = new Set<string>();
    for (let hops = 0; hops < 8; hops++) {
      if (isStillCurrent !== undefined && !isStillCurrent()) {
        return {
          status: 'failed',
          hostId: '',
          rootAgentId: '',
          unresolvedHostId: null
        };
      }
      const missingHost = resolved.unresolvedHostId !== undefined && resolved.unresolvedHostId !== null
        ? resolved.unresolvedHostId.trim()
        : '';
      const isMissingCard = resolved.missingAgentCard === true;
      if (missingHost.length === 0 && !isMissingCard) {
        break;
      }
      const targetHostToFetch = missingHost.length > 0 ? missingHost : resolved.hostId.trim();
      if (targetHostToFetch.length === 0 || attemptedHosts.has(targetHostToFetch)) {
        return {
          status: 'failed',
          hostId: '',
          rootAgentId: '',
          unresolvedHostId: targetHostToFetch.length > 0 ? targetHostToFetch : null
        };
      }
      attemptedHosts.add(targetHostToFetch);
      // Follow superseding same-host detail refreshes (e.g. concurrent `host_changed(TARGET)`)
      // instead of treating a superseded `null` as a terminal host failure (R3-P1-2).
      const loaded = await this.fleetStore.awaitLatestHostDetailAsync(
        targetHostToFetch,
        isMissingCard
      );
      if (isStillCurrent !== undefined && !isStillCurrent()) {
        return {
          status: 'failed',
          hostId: '',
          rootAgentId: '',
          unresolvedHostId: null
        };
      }
      if (loaded === null) {
        return {
          status: 'failed',
          hostId: '',
          rootAgentId: '',
          unresolvedHostId: targetHostToFetch
        };
      }
      resolved = this.sidePanelStore.resolveRootScope(cleanStartHost, cleanStartAgent, requireStartCardExists);
    }
    const remainingUnresolved = resolved.unresolvedHostId !== undefined && resolved.unresolvedHostId !== null
      ? resolved.unresolvedHostId.trim()
      : '';
    if (remainingUnresolved.length > 0 || resolved.missingAgentCard === true) {
      return {
        status: 'failed',
        hostId: '',
        rootAgentId: '',
        unresolvedHostId: remainingUnresolved.length > 0 ? remainingUnresolved : resolved.hostId.trim()
      };
    }
    const finalHost = resolved.hostId.trim();
    const finalAgent = resolved.rootAgentId !== null ? resolved.rootAgentId.trim() : '';
    if (finalHost.length === 0 || finalAgent.length === 0) {
      return {
        status: 'failed',
        hostId: '',
        rootAgentId: '',
        unresolvedHostId: null
      };
    }
    return {
      status: 'resolved',
      hostId: finalHost,
      rootAgentId: finalAgent,
      unresolvedHostId: null
    };
  }

  private commitManagedChildSelection(
    childHostId: string,
    childAgentId: string,
    rootHostId: string,
    rootAgentId: string,
    directParentHostId: string,
    directParentAgentId: string,
    switchPrimaryStageToRoot: boolean,
    titleOverride: string = '',
    cwdOverride: string | null = null
  ): void {
    if (switchPrimaryStageToRoot) {
      if (this.selectedHostId !== rootHostId) {
        this.selectHostInternal(rootHostId, false, false);
      }
      if (this.selectedAgentId !== rootAgentId || this.isNewSessionDraft || this.showGlobalOverview) {
        this.selectRootAgentDirectly(rootHostId, rootAgentId);
      }
    }
    const subTab = this.buildManagedSubagentTab(
      childHostId,
      childAgentId,
      rootHostId,
      rootAgentId,
      directParentHostId,
      directParentAgentId,
      titleOverride,
      cwdOverride
    );
    this.sidePanelStore.openSubagentTab(
      rootHostId,
      rootAgentId,
      subTab,
      { source: 'user', activate: true }
    );
    if (this.bridge !== null) {
      this.bridge.openAgentTimelineAsync(childHostId, childAgentId).catch((err: Object): void => {
        orbitLogWarn('OrbitStore', 'openAgentTimelineAsync for subagent failed', err);
      });
    }
    this.triggerHapticPreset('selection');
  }

  private optimisticAgentKey(hostId: string, agentId: string): string {
    return encodeSidePanelKeyTuple(['opt_agent', hostId.trim(), agentId.trim()]);
  }

  private clearOptimisticAgentKeysForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0 || this.createdOptimisticAgentKeys.size === 0) {
      return;
    }
    const prefix = encodeSidePanelKeyTuple(['opt_agent', cleanHost, '']).slice(0, -3);
    const toRemove: string[] = [];
    this.createdOptimisticAgentKeys.forEach((k: string): void => {
      if (k.startsWith(prefix)) {
        toRemove.push(k);
      }
    });
    for (let i = 0; i < toRemove.length; i++) {
      this.createdOptimisticAgentKeys.delete(toRemove[i]);
    }
  }

  public selectAgent(agentId: string): void {
    this.selectAgentInternal(agentId, true);
  }

  private selectAgentInternal(agentId: string, bumpNavigation: boolean): void {
    if (agentId.length === 0) {
      return;
    }
    if (bumpNavigation) {
      this.navigationSeq += 1;
    }
    const navSeq = this.navigationSeq;

    // Subagent Force-Routing & Start-Card Invariant (P0-4 + R3-P1-2):
    // Require authoritative start-card verification whenever selecting an agent unless this store
    // holds explicit local creation credentials for that optimistic session (`createdOptimisticAgentKeys`).
    // If cached host detail omits the card, refresh once asynchronously under `navigationSeq` before
    // deciding whether it is a verified root, a managed child, or missing (fail closed).
    if (this.selectedHostId.length > 0) {
      const childHostId = this.selectedHostId;
      const isLocalOptimistic = this.createdOptimisticAgentKeys.has(
        this.optimisticAgentKey(childHostId, agentId)
      );
      const requireStartCard = !isLocalOptimistic;
      const childCard = this.findAgentCardOnHost(childHostId, agentId);
      const hasDirectParent = childCard !== null &&
        childCard.parent_agent_id !== null &&
        childCard.parent_agent_id.trim().length > 0;
      const directParentHostId = hasDirectParent && childCard !== null
        ? ((childCard.parent_host_id !== undefined && childCard.parent_host_id !== null && childCard.parent_host_id.trim().length > 0)
          ? childCard.parent_host_id.trim()
          : childHostId)
        : childHostId;
      const directParentAgentId = hasDirectParent && childCard !== null && childCard.parent_agent_id !== null
        ? childCard.parent_agent_id.trim()
        : '';

      const root = this.sidePanelStore.resolveRootScope(childHostId, agentId, requireStartCard);
      const hasUnresolvedHost = root.unresolvedHostId !== undefined &&
        root.unresolvedHostId !== null &&
        root.unresolvedHostId.trim().length > 0;
      const needsHydration = hasUnresolvedHost || root.missingAgentCard === true;

      if (needsHydration) {
        this.inFlightAgentHydrationNavSeq = navSeq;
        if (this.bridge !== null && !isLocalOptimistic && this.isHostOnlineForHydration(childHostId)) {
          // Overlap local SQLite prehydrate + remote SubscribeTimeline RTT with cross-host
          // ancestor-chain hydration without overwriting `active_timeline_agent_id`.
          this.bridge
            .prewarmAgentTimelineAsync(childHostId, agentId, true, true)
            .catch((_err: Object): void => {});
        }
        this.resolveRootScopeHydratingChainAsync(
          childHostId,
          agentId,
          requireStartCard,
          (): boolean => navSeq === this.navigationSeq
        ).then((hydrated: OrbitHydratedRootResult): void => {
          if (navSeq !== this.navigationSeq) {
            if (this.inFlightAgentHydrationNavSeq === navSeq) {
              this.inFlightAgentHydrationNavSeq = 0;
            }
            return;
          }
          if (hydrated.status !== 'resolved') {
            if (this.inFlightAgentHydrationNavSeq === navSeq) {
              this.inFlightAgentHydrationNavSeq = 0;
            }
            this.showToast('Unable to load parent session host — tap to retry', true);
            return;
          }
          const finalRootHost = hydrated.hostId;
          const finalRootAgent = hydrated.rootAgentId;
          if (finalRootHost === childHostId && finalRootAgent === agentId) {
            this.selectRootAgentDirectly(childHostId, agentId);
            if (this.inFlightAgentHydrationNavSeq === navSeq) {
              this.inFlightAgentHydrationNavSeq = 0;
            }
            return;
          }
          const hydratedCard = this.findAgentCardOnHost(childHostId, agentId);
          const hydratedDirectHost = (
            hydratedCard !== null &&
            hydratedCard.parent_host_id !== undefined &&
            hydratedCard.parent_host_id !== null &&
            hydratedCard.parent_host_id.trim().length > 0
          )
            ? hydratedCard.parent_host_id.trim()
            : directParentHostId;
          const hydratedDirectAgent = (
            hydratedCard !== null &&
            hydratedCard.parent_agent_id !== null &&
            hydratedCard.parent_agent_id.trim().length > 0
          )
            ? hydratedCard.parent_agent_id.trim()
            : (directParentAgentId.length > 0 ? directParentAgentId : finalRootAgent);
          const hydratedTitle = hydratedCard !== null ? hydratedCard.title : '';
          const hydratedCwd = hydratedCard !== null && hydratedCard.cwd.length > 0
            ? hydratedCard.cwd
            : this.activeCwd;
          this.commitManagedChildSelection(
            childHostId,
            agentId,
            finalRootHost,
            finalRootAgent,
            hydratedDirectHost,
            hydratedDirectAgent,
            true,
            hydratedTitle,
            hydratedCwd
          );
          if (this.inFlightAgentHydrationNavSeq === navSeq) {
            this.inFlightAgentHydrationNavSeq = 0;
          }
        }).catch((err: Object) => {
          if (this.inFlightAgentHydrationNavSeq === navSeq) {
            this.inFlightAgentHydrationNavSeq = 0;
          }
          orbitLogWarn('OrbitStore', 'Async parent chain resolution failed', err);
        });
        return;
      }

      if (
        root.rootAgentId !== null &&
        root.rootAgentId.length > 0 &&
        (root.rootAgentId !== agentId || root.hostId !== childHostId)
      ) {
        this.commitManagedChildSelection(
          childHostId,
          agentId,
          root.hostId,
          root.rootAgentId,
          directParentHostId,
          directParentAgentId.length > 0 ? directParentAgentId : root.rootAgentId,
          true,
          childCard !== null ? childCard.title : '',
          childCard !== null && childCard.cwd.length > 0 ? childCard.cwd : this.activeCwd
        );
        return;
      }
    }

    this.selectRootAgentDirectly(this.selectedHostId, agentId);
  }

  private selectRootAgentDirectly(hostId: string, agentId: string): void {
    const prevWasPa = this.isCurrentSessionPersonalAgent();
    const prevHostId = this.selectedHostId;
    const prevAgentId = this.selectedAgentId;
    const sameSession = !this.isNewSessionDraft && prevHostId === hostId && prevAgentId === agentId;
    const prevScopeKey = this.currentComposerDraftExtrasScopeKey();
    if (!sameSession) {
      this.saveActiveDraftExtrasToScopeKey(prevScopeKey);
      this.invalidateComposerTransientState(false);
      this.clearContextOccupancy();
    }
    if (prevWasPa && !sameSession && prevHostId.length > 0 && prevAgentId.length > 0) {
      this.markPersonalAgentVisitedNow(prevHostId, prevAgentId);
      this.personalAgentStore.clearActiveVisitKey();
    }
    if (this.isDiffTargetPinned && !sameSession) {
      this.closeGitInspector();
    }
    if (
      this.pendingFocusDecisionHostId !== hostId ||
      this.pendingFocusDecisionAgentId !== agentId
    ) {
      this.clearPendingDecisionFocus();
    }
    this.showGlobalOverview = false;
    this.showPersonalAgentSetup = false;
    this.isNewSessionDraft = false;
    this.selectedAgentId = agentId;
    this.activeSessionUsage = null;
    if (hostId.length > 0) {
      this.fleetStore.clearConversationDirty(hostId, agentId);
      this.composerStore.setActiveScope(hostId, agentId);
      if (!sameSession) {
        this.loadDraftExtrasForScope(hostId, agentId);
      }
      const activatedSession = this.stageStore.activateSession(hostId, agentId);
      if (activatedSession !== null) {
        this.reconcileResolvingPermissionsForSession(
          hostId,
          agentId,
          activatedSession.pendingPermissions
        );
      }
      const eagerAgent =
        this.findAgentCardOnHost(hostId, agentId) ??
        (activatedSession !== null ? activatedSession.agent : null);
      if (eagerAgent !== null) {
        this.applyAuthoritativeAgentConfigToComposer(eagerAgent, !sameSession);
        if (
          eagerAgent.cwd.trim().length > 0 &&
          (this.activeCwd !== eagerAgent.cwd || this.activeCwdHostId !== hostId.trim())
        ) {
          this.activeCwd = eagerAgent.cwd;
          const activeHost = hostId.trim();
          if (activeHost.length > 0) {
            this.hostActiveCwdMap.set(activeHost, eagerAgent.cwd);
            this.activeCwdHostId = activeHost;
          }
        }
      } else if (this.currentAgent !== null && this.currentAgent.agent_id !== agentId) {
        this.currentAgent = null;
      }
      if (!sameSession) {
        this.hydrateSyncedDraftForScope(hostId, agentId);
      }
      this.sidePanelStore.switchScope(hostId, agentId);
    }
    // Unified PA visit & Briefing presentation lifecycle across ALL session navigation entries
    // (including cold-start deep links, sidebar taps, and cross-host switches).
    if (this.isCurrentSessionPersonalAgent()) {
      const paKey = `${hostId}::${agentId}`;
      const userDismissedCurrentPa = this.briefingDismissedByUserForPaKey === paKey;
      const userOpenedDiff = this.showInlineDiffInspector &&
        (this.diffInspectorOpenedByUser || this.isDiffTargetPinned);
      if (
        !prevWasPa ||
        !sameSession ||
        !this.personalAgentStore.activeVisitKeyMatches(hostId, agentId)
      ) {
        this.personalAgentStore.enterPersonalAgentVisit(hostId, agentId);
      }
      if (!sameSession) {
        this.briefingDismissedByUserForPaKey = '';
      }
      const nextPres = resolvePaSessionSelectPresentation(
        this.windowWidthVp,
        sameSession,
        this.briefingViewingOpen,
        this.showBriefingPanel,
        this.showBriefingSheet,
        userDismissedCurrentPa,
        userOpenedDiff,
        OrbitTokens.BP_EXPANDED_MIN
      );
      this.briefingViewingOpen = nextPres.briefingViewingOpen;
      this.showBriefingPanel = nextPres.showBriefingPanel;
      this.showBriefingSheet = nextPres.showBriefingSheet;
      if (nextPres.shouldCloseDefaultDiffInspector && !userOpenedDiff) {
        this.showInlineDiffInspector = false;
      }
    } else {
      this.briefingViewingOpen = false;
      this.showBriefingSheet = false;
      if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
        this.shellStore.closeModal();
      }
      this.briefingDismissedByUserForPaKey = '';
    }
    this.preloadSlashCommandsForCurrentScope();
    if (this.bridge !== null && hostId.length > 0) {
      const agents = this.currentHostDetail?.agents ?? [];
      let matchedSeq = 0;
      for (let i = 0; i < agents.length; i++) {
        if (agents[i].agent_id === agentId) {
          matchedSeq = agents[i].latest_seq;
          break;
        }
      }
      this.scheduleMarkAgentSeen(hostId, agentId, matchedSeq, true, true);
    }
    this.syncActiveQueuedPrompts();
    this.cancelSidebarSessionPrewarm();
    if (!sameSession) {
      this.cancelActiveSessionSubagentPrewarm();
    }
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    if (this.bridge !== null && hostId.length > 0) {
      const targetHost = hostId;
      const targetAgent = agentId;
      // Run SQLite prehydrate + SubscribeTimeline enqueue off the ArkUI main thread so drawer
      // spring frames never stall, then fetch the stage delta once prehydration lands (avoiding
      // duplicate concurrent SQLite reads on the same session).
      this.bridge.openAgentTimelineAsync(targetHost, targetAgent).then((): void => {
        if (
          this.bridge !== null &&
          !this.isNewSessionDraft &&
          this.selectedHostId === targetHost &&
          this.selectedAgentId === targetAgent
        ) {
          this.reloadStage();
        }
      }).catch((err: Object): void => {
        orbitLogWarn('OrbitStore', 'openAgentTimelineAsync failed', err);
        if (
          this.bridge !== null &&
          !this.isNewSessionDraft &&
          this.selectedHostId === targetHost &&
          this.selectedAgentId === targetAgent
        ) {
          this.reloadStage();
        }
      });
      this.bridge.listProviderSubagents(hostId, agentId);
      this.refreshSessionUsage();
      void this.refreshContextOccupancy();
      if (this.currentHostDetail !== null) {
        this.syncActiveWorkspaceBoardFromDetail(this.currentHostDetail);
      } else {
        this.resetWorkspaceBoardState();
      }
      // `FleetSidebar.isRowSelected` already reflects `selectedAgentId` synchronously; defer the
      // ~25ms off-thread sidebar rebuild slightly so the libuv worker pool prioritizes the Stage.
      this.scheduleDeferredSidebarRefresh();
    }
    this.syncLiveClockState();
    this.triggerHapticPreset('selection');
  }

  public reloadStage(forceFull: boolean = false): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    const session = this.stageStore.activateSession(this.selectedHostId, this.selectedAgentId);
    if (session === null) {
      return;
    }
    const limit = this.stageTailLimit();
    if (forceFull) {
      this.stageStore.reloadFull(session, { limit: limit }, 'reload').catch((err: Object) => {
        orbitLogWarn('OrbitStore', 'reloadStage full failed', err);
      });
    } else {
      this.stageStore.fetchIncremental(session, limit).catch((err: Object) => {
        orbitLogWarn('OrbitStore', 'reloadStage incremental failed', err);
      });
    }
  }

  private onStageDeltaApplied(
    session: OrbitStageSession,
    delta: AgentStageDeltaDto,
    startedConfigWriteSeq: number = -1
  ): void {
    if (this.bridge === null) {
      return;
    }
    // Always reconcile pending / failed_retryable server-queue mirrors against newly arrived
    // authoritative timeline turns even for non-selected sessions (R5-06 / R7-04).
    this.reconcilePendingQueueMirrorsWithTimeline(session.hostId, session.agentId);
    this.reconcileResolvingPermissionsForSession(
      session.hostId,
      session.agentId,
      session.pendingPermissions
    );
    if (session.hostId !== this.selectedHostId || session.agentId !== this.selectedAgentId) {
      if (
        this.hasVisibleScopedRunningSession() ||
        this.liveClock.isSecondTimerRunning() ||
        (delta.agent !== null &&
          (isAgentForegroundRunning(
            delta.agent.is_running,
            delta.agent.has_background_tasks,
            delta.agent.status_label
          ) ||
            delta.agent.is_awaiting_permission ||
            delta.agent.status.state === 'awaiting_permission'))
      ) {
        this.syncLiveClockState();
      }
      return;
    }
    if (delta.agent !== null) {
      const skipComposerConfigSync =
        startedConfigWriteSeq >= 0 &&
        startedConfigWriteSeq !== this.getAgentConfigWriteSeqForScope(session.hostId, session.agentId);
      const agentCardChanged = this.applyAuthoritativeAgentConfigToComposer(
        delta.agent,
        false,
        skipComposerConfigSync
      );
      if (this.activeCwd !== delta.agent.cwd || this.activeCwdHostId !== this.selectedHostId.trim()) {
        this.activeCwd = delta.agent.cwd;
        const activeHost = this.selectedHostId.trim();
        if (activeHost.length > 0) {
          this.hostActiveCwdMap.set(activeHost, delta.agent.cwd);
          this.activeCwdHostId = activeHost;
        }
      }
      if (!this.isNewSessionDraft && this.selectedAgentId === delta.agent.agent_id) {
        const seenScope = `${this.selectedHostId}::${delta.agent.agent_id}`;
        const nextSeenSeq = Math.max(delta.agent.latest_seq, delta.latest_seq);
        const prevSeenSeq = this.lastMarkedSeenSeqByScope.get(seenScope) ?? -1;
        if (nextSeenSeq > prevSeenSeq || !delta.agent.is_running) {
          this.scheduleMarkAgentSeen(
            this.selectedHostId,
            delta.agent.agent_id,
            nextSeenSeq,
            !delta.agent.is_running
          );
        }
        if (!delta.agent.is_running && (agentCardChanged || nextSeenSeq > prevSeenSeq)) {
          this.refreshSidebarAsync();
          void this.refreshContextOccupancy();
        }
      }
      // Unified stage-delta notification observation via OrbitNotificationEngine (zero duplicate state machine)
      const stageHostCard = this.fleetStore.getHostById(session.hostId);
      const stageHostLabel = stageHostCard !== null && stageHostCard.display_name.trim().length > 0
        ? stageHostCard.display_name.trim()
        : session.hostId;
      const stagePayloads = this.notificationEngine.observeStageDelta(
        session.hostId,
        stageHostLabel,
        delta.agent,
        delta.pending_permissions ?? [],
        this.buildNotificationVisibilityContext(),
        this.getPushPreferencesForHost(session.hostId),
        this.resolveLocalNotificationCopyStrings()
      );
      this.dispatchLocalNotificationPayloads(stagePayloads);
      this.drainQueuedPromptsForAgentIfIdle(this.selectedHostId, delta.agent);
    } else if (!this.isNewSessionDraft && this.selectedAgentId.length > 0) {
      const isRunning = this.currentAgent?.is_running === true;
      this.scheduleMarkAgentSeen(
        this.selectedHostId,
        this.selectedAgentId,
        delta.latest_seq,
        !isRunning
      );
    }
    this.syncLiveClockState();
    const isActivelyRunning =
      (delta.agent !== null && delta.agent.is_running) ||
      (this.currentAgent !== null && this.currentAgent.agent_id === session.agentId && this.currentAgent.is_running);
    if (!isActivelyRunning && !this.isAppInBackground && !this.isNewSessionDraft) {
      this.scheduleActiveSessionSubagentPrewarm(session.hostId, session.agentId);
    }
  }

  private reconcilePendingQueueMirrorsWithTimeline(hostId: string, agentId: string): void {
    if (!this.hostSupportsServerQueueById(hostId)) {
      return;
    }
    const key = this.agentQueueKey(hostId, agentId);
    const localList = this.queuedPromptsByAgent.get(key);
    if (localList === undefined || localList.length === 0) {
      return;
    }
    let mutated = false;
    const surviving: QueuedPromptItem[] = [];
    const attachmentsToCleanup: ComposerAttachmentItem[] = [];
    for (let i = 0; i < localList.length; i++) {
      const item = localList[i];
      const flightKey = `${key}::${item.id}`;
      const syncState = this.serverQueueSyncStateByKey.get(flightKey);
      const inFlightOp = this.isQueueItemOpInFlight(flightKey);
      const stableMsgId = this.resolveStableQueueMessageId(item);
      if (
        !inFlightOp &&
        (syncState === 'pending_server_confirm' || syncState === 'failed_retryable') &&
        this.hasConfirmedAuthoritativePromptMessageId(hostId, agentId, stableMsgId)
      ) {
        this.serverQueueSyncStateByKey.delete(flightKey);
        for (let aIdx = 0; aIdx < item.stagedAttachments.length; aIdx++) {
          attachmentsToCleanup.push(item.stagedAttachments[aIdx]);
        }
        mutated = true;
      } else {
        surviving.push(item);
      }
    }
    if (mutated) {
      if (surviving.length > 0) {
        this.queuedPromptsByAgent.set(key, surviving);
      } else {
        this.queuedPromptsByAgent.delete(key);
      }
      if (hostId === this.selectedHostId && agentId === this.selectedAgentId) {
        this.syncActiveQueuedPrompts();
      }
      if (attachmentsToCleanup.length > 0) {
        this.cleanupStagedAttachmentTempPreviews(attachmentsToCleanup);
      }
    }
  }

  public describeToolStepFallback(item: TimelineItemDto): ToolStepDescriptorDto | null {
    return item.step_descriptor ?? null;
  }

  // Pairing, Host Configuration & Projects

  public pairHost(uri: string): boolean {
    const clean = uri.trim();
    if (clean.length === 0) {
      return false;
    }
    if (this.bridge === null) {
      this.showToastResource($r('app.string.toast_native_core_unavailable'), true);
      this.triggerHapticPreset('warning');
      return false;
    }
    try {
      const card = JSON.parse(this.bridge.pairHostJson(clean)) as HostCardDto;
      this.lastError = '';
      this.showLocalizedToast(
        $r('app.string.toast_pair_host_success'),
        'Paired %s',
        false,
        [card.display_name]
      );
      this.reloadFleet();
      this.selectHost(card.host_id);
      this.showHostSettingsSheet = false;
      this.triggerHapticPreset('success');
      return true;
    } catch (e) {
      const detail = (e as Error).message ? (e as Error).message.trim() : '';
      this.showActionErrorToast(
        detail,
        $r('app.string.toast_pair_host_failed'),
        detail.length > 0 ? $r('app.string.toast_pair_host_failed_detail', detail) : undefined
      );
      this.triggerHapticPreset('warning');
      return false;
    }
  }

  public discoverAndPairLocalDaemon(): void {
    if (this.bridge === null) {
      return;
    }
    try {
      const uri = this.bridge.discoverLocalDaemonUri();
      if (uri !== null && uri.length > 0) {
        this.pairHost(uri);
      } else {
        this.showToast('No local daemon found on loopback', false);
      }
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  public updateHostConfig(
    hostId: string,
    customName: string,
    routeMode: string,
    sshAlias: string,
    remotePort: number,
    customDirectEndpoint: string,
    relayUrl: string,
    reconnect: boolean = true
  ): HostCardDto | null {
    if (this.bridge === null || hostId.length === 0) {
      return null;
    }
    try {
      const rawCard = this.bridge.updateHostConfigJson(
        hostId,
        customName.trim(),
        routeMode,
        sshAlias.trim().length > 0 ? sshAlias.trim() : null,
        remotePort > 0 ? remotePort : 6868,
        customDirectEndpoint.trim(),
        relayUrl.trim(),
        reconnect
      );
      this.lastError = '';
      this.showToastResource(
        reconnect
          ? $r('app.string.toast_host_route_saved')
          : $r('app.string.toast_host_config_saved'),
        false
      );
      this.reloadFleet();
      if (hostId === this.selectedHostId) {
        this.reloadHost(hostId);
      }
      this.triggerHapticPreset('success');
      if (rawCard.trim().length > 0) {
        return JSON.parse(rawCard) as HostCardDto;
      }
      for (let i = 0; i < this.hosts.length; i += 1) {
        if (this.hosts[i].host_id === hostId) {
          return this.hosts[i];
        }
      }
      return null;
    } catch (e) {
      this.triggerHapticPreset('warning');
      this.showToast((e as Error).message, true);
      return null;
    }
  }

  public reconnectHost(hostId: string): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      this.bridge.connectHost(hostId);
      this.bridge.refreshHost(hostId);
      this.refreshQuotasForHostSilent(hostId, false, false);
      this.bridge.refreshProviderModels(hostId, false);
      this.reloadFleet();
      if (hostId === this.selectedHostId) {
        this.reloadHost(hostId);
      }
      this.showToast('Reconnecting to host…', false);
      this.triggerHaptic('action');
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  public refreshQuotasForHostSilent(
    hostId: string,
    force: boolean = false,
    reloadAfter: boolean = true
  ): void {
    const clean = hostId.trim();
    if (this.bridge === null || clean.length === 0) {
      return;
    }
    const nowMs = Date.now();
    const cachedDetail = this.hostDetailFor(clean);
    const hasQuotas = cachedDetail !== null && Array.isArray(cachedDetail.quotas) && cachedDetail.quotas.length > 0;
    const lastMs = this.lastSilentQuotaRefreshMsByHost.get(clean) ?? 0;
    if (!force && hasQuotas && (nowMs - lastMs) < 60_000) {
      return;
    }
    this.lastSilentQuotaRefreshMsByHost.set(clean, nowMs);
    try {
      this.bridge.refreshQuotas(clean);
      if (reloadAfter) {
        this.reloadHost(clean);
      }
    } catch (_e) {
      // Best-effort silent refresh for settings scope.
    }
  }

  public refreshActiveQuotas(): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    this.bridge.refreshQuotas(this.selectedHostId);
    this.reloadHost(this.selectedHostId);
  }

  public refreshModelsAndQuotas(forceModels: boolean = true): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    this.bridge.refreshQuotas(this.selectedHostId);
    this.bridge.refreshProviderModels(this.selectedHostId, forceModels);
    this.reloadHost(this.selectedHostId);
  }

  public removeHost(hostId: string): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      this.bridge.removeHost(hostId);
      this.hostRemovalEpochByHost.set(hostId, (this.hostRemovalEpochByHost.get(hostId) ?? 0) + 1);
      this.routerStatusReqSeq += 1;
      this.revokeSideQuestionsForHost(hostId);
      this.releaseGitDiffTrackersForHost(hostId);
      this.clearOptimisticAgentKeysForHost(hostId);
      this.clearResolvingPermissionsForHost(hostId);
      this.stageStore.dropSessionsForHost(hostId);
      this.sidePanelStore.evictHost(hostId);
      this.personalAgentStore.evictHost(hostId);
      this.composerStore.evictHost(hostId);
      clearStyledTextCaches();
      this.fleetStore.removeCachedHost(hostId);
      this.disposeAllDraftExtrasForHost(hostId);
      this.evictStoreScopedCachesForHost(hostId);
      evictMapByHost(this.agentConfigWriteSeqByScope, hostId);
      if (this.selectedHostId === hostId) {
        this.sessionUsageReqSeq += 1;
        this.inspectedFileReqSeq += 1;
        this.activeSessionUsage = null;
        this.inspectedFileView = null;
        this.invalidateComposerTransientState(false);
        this.fleetStore.setSelectedHostId('');
        this.selectedAgentId = '';
        this.isNewSessionDraft = false;
        this.currentAgent = null;
        this.stageStore.clearActiveSession();
        this.composerStore.setActiveScope('', '');
        this.loadDraftExtrasForScope('', '');
        this.pendingServerGoalByKey.clear();
      }
      if (this.primaryRouterHostId === hostId) {
        this.primaryRouterHostId = '';
        this.activeRouterStatus = null;
      }
      this.syncLiveClockState();
      this.reloadFleet();
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  private evictStoreScopedCachesForHost(hostId: string): void {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return;
    }
    this.notificationEngine.evictHost(clean);
    if (this.liveClock.evictHost(clean)) {
      this.syncLiveClockState();
    }
    this.cloudSyncStore.evictHost(clean);
    this.gitReviewStore.evictHost(clean);
    this.workspaceToolsStore.evictHost(clean);
    this.automationsStore.evictHost(clean);
    this.subagentCrewStore.evictHost(clean);
    this.hostActiveCwdMap.delete(clean);
    this.hostDefaultPrefsByHost.delete(clean);
    this.modelSelectionCache.clear();
    this.remoteSyncedComposerScopesByHost.delete(clean);
    this.lastAppliedGoalListReadSeqByHost.delete(clean);
    evictMapByHost(this.slashCommandsByScope, clean);
    evictMapByHost(this.fileEditDrafts, clean);
    evictMapByHost(this.gitCommitMessageDrafts, clean);
    evictMapByHost(this.terminalLineInputDrafts, clean);
    evictMapByHost(this.filesSearchQueryByScope, clean);
    evictMapByHost(this.filesCurrentDirByScope, clean);
    if (this.pendingSeenMarkHostId === clean) {
      if (this.pendingSeenMarkTimerId !== -1) {
        clearTimeout(this.pendingSeenMarkTimerId);
        this.pendingSeenMarkTimerId = -1;
      }
      this.pendingSeenMarkHostId = '';
      this.pendingSeenMarkAgentId = '';
      this.pendingSeenMarkSeq = -1;
    }
    if (this.pendingWorkspaceFilesFetchScope.startsWith(`${clean}::`)) {
      this.pendingWorkspaceFilesFetchScope = '';
    }
    evictMapByHost(this.lastMarkedSeenSeqByScope, clean);
    evictMapByHost(this.serverQueueSyncStateByKey, clean);
    evictMapByHost(this.queueReorderGenByAgent, clean);
    evictMapByHost(this.goalWriteVersionByKey, clean);
    evictMapByHost(this.goalCommittedVersionByKey, clean);
    evictMapByHost(this.inFlightGoalWritesByKey, clean);
    evictMapByHost(this.pendingServerGoalByKey, clean);
    evictSetByHost(this.inFlightFlushQueueKeys, clean);
    evictSetByHost(this.inFlightRemoveQueueKeys, clean);
    evictSetByHost(this.inFlightLegacyDrainAgents, clean);
    evictSetByHost(this.inFlightQuestionAnswerKeys, clean);
    const queuedKeysToDelete: string[] = [];
    const attachmentsToClean: ComposerAttachmentItem[] = [];
    this.queuedPromptsByAgent.forEach((items: QueuedPromptItem[], qk: string): void => {
      if (qk === clean || qk.startsWith(`${clean}::`)) {
        queuedKeysToDelete.push(qk);
        for (let i = 0; i < items.length; i += 1) {
          const itemAtts = items[i].stagedAttachments;
          if (itemAtts !== undefined && itemAtts.length > 0) {
            for (let j = 0; j < itemAtts.length; j += 1) {
              attachmentsToClean.push(itemAtts[j]);
            }
          }
        }
      }
    });
    for (let i = 0; i < queuedKeysToDelete.length; i += 1) {
      this.queuedPromptsByAgent.delete(queuedKeysToDelete[i]);
    }
    if (attachmentsToClean.length > 0) {
      this.cleanupStagedAttachmentTempPreviews(attachmentsToClean);
    }
  }

  public pinDirectoryAsProject(dirPath: string, hostId?: string): void {
    const targetHost = (hostId !== undefined && hostId.trim().length > 0)
      ? hostId.trim()
      : this.selectedHostId;
    if (this.bridge === null || targetHost.length === 0 || dirPath.trim().length === 0) {
      return;
    }
    try {
      const name = basenameOfPath(dirPath);
      this.bridge.upsertProjectJson(null, targetHost, name, JSON.stringify([dirPath]));
      this.fleetStore.unhideProjectPath(targetHost, dirPath);
      const unhideMap: Record<string, boolean> = {};
      unhideMap[projectHiddenScopeKey(targetHost, dirPath)] = false;
      const unhidePatch: Record<string, Object> = {};
      unhidePatch['hidden_project_keys'] = unhideMap;
      this.pushUiPreferencesPatch(unhidePatch);
      this.reloadFleet();
      if (targetHost === this.selectedHostId) {
        this.setActiveCwd(dirPath);
      } else {
        this.hostActiveCwdMap.set(targetHost, dirPath);
      }
      const displayName = name.trim().length > 0 ? name.trim() : name;
      this.showToast(`Pinned ${displayName}`, false);
      this.triggerHapticPreset('success');
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  public openRenameProjectSheet(project: SidebarProjectGroupDto): void {
    const cleanHost = project.host_id.trim();
    if (cleanHost.length === 0 || project.primary_cwd.trim().length === 0) {
      return;
    }
    const dirs = project.directories.length > 0 ? project.directories.slice() : [project.primary_cwd];
    this.shellStore.openModal({
      kind: 'rename_project',
      hostId: cleanHost,
      projectId: project.pinned_project_id ?? '',
      cwd: project.primary_cwd,
      projectDirectories: dirs,
      title: project.name
    });
  }

  public renameProject(
    hostId: string,
    pinnedProjectId: string,
    directories: string[],
    nextName: string
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanName = nextName.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanName.length === 0 || directories.length === 0) {
      return false;
    }
    try {
      const pid = pinnedProjectId.trim().length > 0 ? pinnedProjectId.trim() : null;
      this.bridge.upsertProjectJson(pid, cleanHost, cleanName, JSON.stringify(directories));
      this.reloadFleet();
      this.refreshSidebarAsync();
      this.showToastResource($r('app.string.store_projectRenamed', cleanName), false);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      const detail = err instanceof Error ? err.message : String(err);
      this.showToastResource($r('app.string.store_failedRenameProject', detail), true, detail);
      return false;
    }
  }

  public organizeProjectWorkspaces(hostId: string, projectRoot: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || projectRoot.trim().length === 0) {
      return;
    }
    try {
      this.bridge.organizeProjectWorkspaces(cleanHost, projectRoot, [], true);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'organizeProjectWorkspaces failed', err as Object);
      this.showToast(err instanceof Error ? err.message : String(err), true);
    }
  }

  public deleteProject(project: SidebarProjectGroupDto): void {
    const cleanHost = project.host_id.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    try {
      const dirs = project.directories.length > 0 ? project.directories : [project.primary_cwd];
      const deletedAgentIds: Set<string> = new Set<string>();
      for (let i = 0; i < project.conversations.length; i += 1) {
        const ag = project.conversations[i].agent;
        deletedAgentIds.add(ag.agent_id);
        if (ag.is_awaiting_permission || ag.status.state === 'running' || ag.has_running_subagents === true) {
          try {
            this.bridge.interruptAgent(cleanHost, ag.agent_id);
          } catch (_e) {
            // Continue deleting remaining conversations even if interrupt fails on idle agent.
          }
        }
        try {
          this.bridge.deleteAgent(cleanHost, ag.agent_id);
        } catch (_e) {
          // Best-effort delete across all project agents.
        }
      }

      const curatedWsIds: Set<string> = new Set<string>();
      const projectWorkspaces = project.workspaces;
      if (projectWorkspaces !== undefined) {
        for (let i = 0; i < projectWorkspaces.length; i += 1) {
          const ws = projectWorkspaces[i];
          if (ws.is_curated === true && ws.workspace_id.trim().length > 0) {
            curatedWsIds.add(ws.workspace_id.trim());
          }
        }
      }
      curatedWsIds.forEach((wsId: string): void => {
        this.archiveWorkspaceV2(cleanHost, wsId, false);
      });

      const removedPinnedIds: Set<string> = new Set<string>();
      if (project.pinned_project_id !== null && project.pinned_project_id.trim().length > 0) {
        removedPinnedIds.add(project.pinned_project_id.trim());
      }
      for (let i = 0; i < this.projects.length; i += 1) {
        const pinned = this.projects[i];
        if (pinned.host_id !== cleanHost) {
          continue;
        }
        for (let j = 0; j < pinned.directories.length; j += 1) {
          let matched = cwdPathsEquivalent(project.primary_cwd, pinned.directories[j]);
          if (!matched) {
            for (let k = 0; k < dirs.length; k += 1) {
              if (cwdPathsEquivalent(dirs[k], pinned.directories[j])) {
                matched = true;
                break;
              }
            }
          }
          if (matched) {
            removedPinnedIds.add(pinned.project_id);
            break;
          }
        }
      }
      removedPinnedIds.forEach((pid: string): void => {
        try {
          this.bridge?.removeProject(pid);
        } catch (_e) {
          // Ignore individual removeProject errors.
        }
      });

      this.fleetStore.clearCollapsedProject(project.id);
      this.fleetStore.hideProjectPaths(cleanHost, project.primary_cwd, dirs);
      const hideMap: Record<string, boolean> = {};
      hideMap[projectHiddenScopeKey(cleanHost, project.primary_cwd)] = true;
      for (let i = 0; i < dirs.length; i += 1) {
        hideMap[projectHiddenScopeKey(cleanHost, dirs[i])] = true;
      }
      const uncollapseMap: Record<string, boolean> = {};
      uncollapseMap[project.id] = false;
      const deletePatch: Record<string, Object> = {};
      deletePatch['hidden_project_keys'] = hideMap;
      deletePatch['collapsed_project_ids'] = uncollapseMap;
      this.pushUiPreferencesPatch(deletePatch);

      const wasSelectedAgent =
        !this.isNewSessionDraft &&
        this.selectedHostId === cleanHost &&
        this.selectedAgentId.length > 0 &&
        deletedAgentIds.has(this.selectedAgentId);
      let wasSelectedCwd = this.selectedHostId === cleanHost && cwdPathsEquivalent(project.primary_cwd, this.activeCwd);
      if (!wasSelectedCwd && this.selectedHostId === cleanHost) {
        for (let k = 0; k < dirs.length; k += 1) {
          if (cwdPathsEquivalent(dirs[k], this.activeCwd)) {
            wasSelectedCwd = true;
            break;
          }
        }
      }
      if (wasSelectedAgent || wasSelectedCwd) {
        let nextCwd = '';
        let nextHostId = '';
        const remaining = this.fleetStore.sidebarProjectListRows;
        for (let i = 0; i < remaining.length; i += 1) {
          const rowProj = remaining[i].project;
          if (rowProj !== null && rowProj.id !== project.id) {
            nextCwd = rowProj.primary_cwd;
            nextHostId = rowProj.host_id;
            break;
          }
        }
        this.startNewSessionDraft(
          nextCwd.length > 0 ? nextCwd : '~',
          nextHostId.length > 0 ? nextHostId : cleanHost
        );
      }

      this.reloadFleet();
      this.refreshSidebarAsync();
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteProject failed', err as Object);
      this.showToast(err instanceof Error ? err.message : String(err), true);
    }
  }

  public findPinnedProjectIdForCwd(cwd: string, hostId?: string): string {
    const targetHost = (hostId !== undefined && hostId.trim().length > 0)
      ? hostId.trim()
      : this.selectedHostId;
    if (cwd.trim().length === 0 || targetHost.length === 0) {
      return '';
    }
    for (let i = 0; i < this.projects.length; i++) {
      const proj = this.projects[i];
      if (proj.host_id !== targetHost) {
        continue;
      }
      for (let j = 0; j < proj.directories.length; j++) {
        if (cwdPathsEquivalent(proj.directories[j], cwd)) {
          return proj.project_id;
        }
      }
    }
    return '';
  }

  public unpinWorkspaceByCwd(cwd: string, hostId?: string): void {
    const projId = this.findPinnedProjectIdForCwd(cwd, hostId);
    if (projId.length === 0) {
      return;
    }
    this.removePinnedProject(projId);
    this.showToast(`Unpinned ${basenameOfPath(cwd)}`, false);
    this.triggerHapticPreset('selection');
  }

  public removePinnedProject(projectId: string): void {
    if (this.bridge === null || projectId.length === 0) {
      return;
    }
    try {
      this.bridge.removeProject(projectId);
      this.reloadFleet();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'removePinnedProject failed', err as Object);
    }
  }

  public browseDirectory(path: string | null, hostId?: string): void {
    const targetHost = (hostId !== undefined && hostId.trim().length > 0)
      ? hostId.trim()
      : (this.showDirBrowser && this.directoryBrowserHostId.trim().length > 0
        ? this.directoryBrowserHostId.trim()
        : this.selectedHostId);
    if (this.bridge === null || targetHost.length === 0) {
      return;
    }
    const alreadyOpen = this.showDirBrowser;
    this.directoryBrowserHostId = targetHost;
    this.fleetStore.ensureHostDetailAsync(targetHost);
    if (!alreadyOpen) {
      this.shellStore.openModal({
        kind: 'directory_browser',
        hostId: targetHost,
        cwd: path !== null && path.trim().length > 0
          ? path
          : (this.getActiveCwdForHost(targetHost) || '~')
      });
    }
    try {
      this.bridge.listDirectory(targetHost, path);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'browseDirectory failed', err as Object);
    }
  }

  // Composer Context, Provider/Model/Effort & Prompt Submission

  public reloadWorkspaceFiles(): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.activeCwd.length === 0) {
      return;
    }
    try {
      const files = JSON.parse(
        this.bridge.workspaceFilesJson(this.selectedHostId, this.activeCwd)
      ) as string[];
      this.workspaceFiles = files;
      if (
        files.length > 0 &&
        this.pendingWorkspaceFilesFetchScope === `${this.selectedHostId}::${this.activeCwd}`
      ) {
        this.pendingWorkspaceFilesFetchScope = '';
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'reloadWorkspaceFiles failed', err as Object);
    }
  }

  public ensureWorkspaceFilesLoaded(): void {
    if (
      this.workspaceFiles.length === 0 &&
      this.bridge !== null &&
      this.selectedHostId.length > 0 &&
      this.activeCwd.length > 0
    ) {
      this.pendingWorkspaceFilesFetchScope = `${this.selectedHostId}::${this.activeCwd}`;
      try {
        this.bridge.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'ensureWorkspaceFilesLoaded failed', err as Object);
      }
      this.reloadWorkspaceFiles();
    }
  }

  public openContextPicker(): void {
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      this.bridge.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
      this.reloadWorkspaceFiles();
    }
    this.showContextPickerSheet = true;
    this.triggerHapticPreset('selection');
  }

  private addUniqueComposerBadge(kind: string, label: string): void {
    for (let i = 0; i < this.composerBadges.length; i++) {
      if (this.composerBadges[i].label === label) {
        return;
      }
    }
    const next: PromptBadgeDto[] = [];
    for (let i = 0; i < this.composerBadges.length; i++) {
      next.push(this.composerBadges[i]);
    }
    next.push({ kind: kind, label: label });
    this.composerBadges = next;
    this.syncActiveDraftExtrasToComposerStore();
  }

  public attachFileBadge(relPath: string): void {
    this.addUniqueComposerBadge('file', `@${relPath}`);
    this.triggerHapticPreset('selection');
  }

  public attachWorkingTreeDiffBadge(): void {
    this.addUniqueComposerBadge('diff', '@diff');
    this.triggerHapticPreset('selection');
  }

  public attachStagedDiffBadge(): void {
    this.addUniqueComposerBadge('staged', '@staged');
    this.triggerHapticPreset('selection');
  }

  public attachTerminalOutputBadge(): void {
    if (this.terminalRows.length === 0 && this.bridge !== null && this.selectedHostId.length > 0) {
      this.reloadTerminal();
    }
    this.addUniqueComposerBadge('terminal', '@terminal');
    this.triggerHapticPreset('selection');
  }

  public preloadSlashCommandsForCurrentScope(): void {
    const scopeKey = `${this.selectedHostId}::${this.selectedAgentId}::${this.isNewSessionDraft ? 'draft' : 'active'}`;
    if (this.bridge !== null) {
      try {
        const detail = this.selectedHostId.length > 0 ? this.hostDetailFor(this.selectedHostId) : null;
        const supportsV2 = detail !== null && detail.host.supports_command_kernel_v2 === true;
        const managedSkills: Object[] = detail !== null && detail.managed_skills !== undefined
          ? (detail.managed_skills as Object[])
          : [];
        const isDraftSession = this.isNewSessionDraft || this.selectedAgentId.length === 0;
        const activeAgentId = isDraftSession ? null : this.selectedAgentId;
        const activeAgent = activeAgentId !== null && detail !== null
          ? detail.agents.find((ag: AgentCardDto): boolean => ag.agent_id === activeAgentId) ?? null
          : null;
        const activeGoal = activeAgentId !== null
          ? selectSessionGoalRun(this.goalRuns, activeAgentId)
          : null;
        const hasActiveGoal = activeGoal !== null &&
          (activeGoal.status === 'running' || activeGoal.status === 'paused' || activeGoal.status === 'verifying');
        let activeLoopCount = 0;
        if (activeAgentId !== null) {
          for (let i = 0; i < this.schedules.length; i++) {
            const sc = this.schedules[i];
            if (
              sc.kind === 'heartbeat' &&
              (sc.status === 'active' || sc.status === 'paused') &&
              sc.target.type === 'existing_agent' &&
              sc.target.agent_id === activeAgentId
            ) {
              activeLoopCount += 1;
            }
          }
        }
        const queryReq: Record<string, Object | null> = {
          'host_id': this.selectedHostId.length > 0 ? this.selectedHostId : null,
          'cwd': this.activeCwd.length > 0 ? this.activeCwd : null,
          'agent_id': activeAgentId,
          'acp_agent_id': activeAgent !== null && activeAgent.acp_agent_id !== undefined ? activeAgent.acp_agent_id : null,
          'query': '',
          'platform': 'harmony',
          'is_draft_session': isDraftSession,
          'provider': this.composerProvider,
          'model': this.composerModel.trim().length > 0 ? this.composerModel.trim() : null,
          'active_mode': normalizeModeSlug(this.composerMode),
          'fast_mode_enabled': this.composerFastMode,
          'has_active_goal': hasActiveGoal,
          'active_loop_count': activeLoopCount,
          'supports_command_kernel_v2': supportsV2,
          'managed_skills': managedSkills
        };
        const descriptors = JSON.parse(
          this.bridge.querySlashCommandsJson(JSON.stringify(queryReq))
        ) as Array<Record<string, Object | null>>;
        if (descriptors.length > 0) {
          const isDraft = this.isNewSessionDraft || this.selectedAgentId.length === 0;
          const mapped: SlashCommandDto[] = [];
          for (let i = 0; i < descriptors.length; i++) {
            const d = descriptors[i];
            const avail = d['available_in_draft'] as boolean;
            if (isDraft && avail === false) {
              continue;
            }
            const kw = (d['keywords'] as string[] | null) ?? [];
            const al = (d['aliases'] as string[] | null) ?? [];
            const mergedKw: string[] = [];
            for (let k = 0; k < kw.length; k++) mergedKw.push(kw[k]);
            for (let a = 0; a < al.length; a++) mergedKw.push(al[a]);
            mapped.push({
              id: (d['id'] as string) ?? '',
              command: (d['command'] as string) ?? '',
              label: (d['label'] as string) ?? '',
              description: (d['description'] as string) ?? '',
              shortcut_key: (d['shortcut_key'] as string | null) ?? null,
              icon_key: (d['icon_key'] as string) ?? 'terminal',
              keywords: mergedKw,
              desktop_only: false
            });
          }
          this.baseSlashCommands = mapped;
          this.slashCommandsByScope.set(scopeKey, mapped);
          this.slashCommands = mapped;
          return;
        }
      } catch (err) {
        orbitLogWarn('OrbitStore', 'querySlashCommandsJson fallback', err as Object);
      }
    }
    const cached = this.slashCommandsByScope.get(scopeKey);
    if (cached !== undefined) {
      this.slashCommands = cached;
      return;
    }
    if (this.baseSlashCommands.length > 0) {
      this.slashCommandsByScope.set(scopeKey, this.baseSlashCommands);
      this.slashCommands = this.baseSlashCommands;
      return;
    }
    if (this.bridge !== null) {
      try {
        const fetched = JSON.parse(
          this.bridge.slashCommandsJson('harmony', null)
        ) as SlashCommandDto[];
        this.baseSlashCommands = fetched;
        this.slashCommandsByScope.set(scopeKey, fetched);
        this.slashCommands = fetched;
        return;
      } catch (err) {
        orbitLogWarn('OrbitStore', 'preloadSlashCommandsForCurrentScope failed', err as Object);
      }
    }
    this.slashCommandsByScope.set(scopeKey, this.slashCommands);
  }

  /**
   * Pure in-memory filter over preloaded `this.slashCommands` (ZERO FFI calls and
   * ZERO `@Trace` mutations inside `@Computed` / `build()`).
   */
  public filterSlashCommands(query: string): SlashCommandDto[] {
    const source = this.slashCommands;
    const clean = query.trim().toLowerCase();
    const allowFastCmd = this.currentModelSupportsFastMode() || this.composerFastMode;
    const filtered: SlashCommandDto[] = [];
    for (let i = 0; i < source.length; i++) {
      const cmd = source[i];
      if (cmd.desktop_only) {
        continue;
      }
      const cmdLower = cmd.command.toLowerCase();
      const idLower = cmd.id.toLowerCase();
      if (!allowFastCmd && (cmdLower === '/fast' || idLower === 'fast')) {
        continue;
      }
      if (clean.length === 0) {
        filtered.push(cmd);
        continue;
      }
      const descLower = cmd.description.toLowerCase();
      const labelLower = cmd.label.toLowerCase();
      let keywordMatch = false;
      for (let k = 0; k < cmd.keywords.length; k++) {
        if (cmd.keywords[k].toLowerCase().indexOf(clean) >= 0) {
          keywordMatch = true;
          break;
        }
      }
      if (
        cmdLower.indexOf(clean) >= 0 ||
        idLower.indexOf(clean) >= 0 ||
        labelLower.indexOf(clean) >= 0 ||
        descLower.indexOf(clean) >= 0 ||
        keywordMatch
      ) {
        filtered.push(cmd);
      }
    }
    return filtered;
  }

  public rankMentionCandidates(query: string, limit: number = 11): MentionCandidateDto[] {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return [];
    }
    try {
      const req: MentionRankRequestDto = {
        host_id: this.selectedHostId,
        cwd: this.activeCwd,
        query: query,
        limit: limit
      };
      return JSON.parse(
        this.bridge.rankMentionCandidatesJson(JSON.stringify(req))
      ) as MentionCandidateDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'rankMentionCandidates failed', err as Object);
      return [];
    }
  }

  public attachInlineMention(candidate: MentionCandidateDto, strippedText: string): void {
    this.composerText = strippedText;
    if (candidate.kind === 'git_diff' || candidate.kind === 'diff') {
      this.attachWorkingTreeDiffBadge();
    } else if (candidate.kind === 'staged') {
      this.attachStagedDiffBadge();
    } else if (candidate.kind === 'terminal') {
      this.attachTerminalOutputBadge();
    } else if (candidate.kind === 'file' && candidate.file_path.length > 0) {
      this.attachFileBadge(candidate.file_path);
    }
  }

  public registerInlineMention(
    token: string,
    kind: string,
    path: string = '',
    staged: boolean = false,
    label: string = ''
  ): void {
    if (token.trim().length === 0) {
      return;
    }
    const next: InlineMentionRegistration[] = [];
    for (let i = 0; i < this.inlineMentions.length; i++) {
      if (this.inlineMentions[i].token !== token) {
        next.push(this.inlineMentions[i]);
      }
    }
    next.push({
      token: token,
      kind: kind,
      path: path,
      staged: staged,
      label: label
    });
    this.inlineMentions = next;
    this.syncActiveDraftExtrasToComposerStore();
    if (kind === 'terminal' && this.terminalRows.length === 0 && this.bridge !== null && this.selectedHostId.length > 0) {
      this.reloadTerminal();
    }
    this.triggerHapticPreset('selection');
  }

  public setSlashDirective(slash: string): void {
    this.activeSlashDirective = slash.trim();
    this.triggerHapticPreset('selection');
  }

  public clearSlashDirective(): void {
    if (this.activeSlashDirective.length > 0) {
      this.activeSlashDirective = '';
      this.triggerHapticPreset('selection');
    }
  }

  public applyQuickWorkflow(slash: string): void {
    const clean = slash.trim().toLowerCase();
    if (clean === '/compact') {
      this.submitSlashCompact('');
      return;
    }
    this.setSlashDirective(clean);
  }

  private getLastAssistantReplyText(): string {
    const session = this.stageStore.activeSession;
    if (session === null || session.turns.length === 0) {
      return '';
    }
    for (let i = session.turns.length - 1; i >= 0; i--) {
      const turn = session.turns[i];
      const footer = turn.footerReplyText.trim();
      if (footer.length > 0) {
        return footer;
      }
      if (turn.lastAssistantReply !== null) {
        const text = turn.lastAssistantReply.rawText.trim();
        if (text.length > 0) {
          return text;
        }
      }
      if (turn.terminalReply !== null) {
        const text = turn.terminalReply.rawText.trim();
        if (text.length > 0) {
          return text;
        }
      }
      if (turn.agentMessage !== null) {
        const text = turn.agentMessage.rawText.trim();
        if (text.length > 0) {
          return text;
        }
      }
    }
    return '';
  }

  private applyFastModeChange(next: boolean): boolean {
    if (next && (this.isActiveAgentPersonalAgent() || !this.currentModelSupportsFastMode())) {
      return false;
    }
    this.composerFastMode = next;
    if (
      this.bridge !== null &&
      this.selectedHostId.length > 0 &&
      this.selectedAgentId.length > 0 &&
      !this.isNewSessionDraft
    ) {
      this.bumpAgentConfigWriteSeq(this.selectedHostId, this.selectedAgentId);
      try {
        this.bridge.setAgentFastMode(this.selectedHostId, this.selectedAgentId, next);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'setAgentFastMode failed', err as Object);
      }
    } else if (this.bridge !== null && this.selectedHostId.length > 0) {
      this.publishLiveComposerDraft(this.composerText, true);
    }
    return true;
  }

  private applyFastModeSlashAction(action: string): void {
    const clean = action.trim().toLowerCase();
    let next: boolean = !this.composerFastMode;
    if (clean === 'enable' || clean === 'on') {
      next = true;
    } else if (clean === 'disable' || clean === 'off') {
      next = false;
    }
    if (!this.applyFastModeChange(next)) {
      this.showToastResource($r('app.string.slash_unsupported_toast', '/fast'), false);
      return;
    }
    this.showToastResource($r('app.string.slash_fast_toggled_toast'), false);
    this.triggerHapticPreset('selection');
  }

  private tryHandleLocalComposedSlashAction(composed: ComposedPromptWithActionsDto): boolean {
    if (composed.is_fork === true) {
      this.composerText = '';
      this.activeSlashDirective = '';
      this.composerHasVoiceOrigin = false;
      this.bumpAttachmentGenerationOnDraftClear();
      void this.forkCurrentSessionAtSeq(
        null,
        composed.fork_worktree === true,
        composed.fork_branch ?? null,
        composed.fork_prompt ?? null
      );
      return true;
    }
    const fastAction = composed.fast_mode_action;
    if (fastAction !== undefined && fastAction !== null && fastAction.trim().length > 0) {
      this.composerText = '';
      this.activeSlashDirective = '';
      this.composerHasVoiceOrigin = false;
      this.applyFastModeSlashAction(fastAction);
      return true;
    }
    return false;
  }

  public executeSlashCommand(
    cmd: SlashCommandDto,
    onOpenTerminal?: () => void,
    onOpenSettings?: () => void
  ): void {
    if (cmd.id === 'fork') {
      void this.forkCurrentSessionAtSeq(null, false);
      return;
    }
    if (cmd.id === 'plan') {
      this.setSlashDirective('/plan');
      return;
    }
    if (cmd.id === 'goal') {
      this.setSlashDirective('/goal');
      return;
    }
    if (cmd.id === 'review') {
      this.setSlashDirective('/review');
      return;
    }
    if (
      cmd.id === 'orbit' ||
      cmd.id === 'orbit-handoff' ||
      cmd.id === 'orbit-committee' ||
      cmd.id === 'orbit-advisor'
    ) {
      this.setSlashDirective(`/${cmd.id}`);
      return;
    }
    if (cmd.id === 'export') {
      if (
        this.selectedHostId.length === 0 ||
        this.selectedAgentId.length === 0 ||
        this.isNewSessionDraft
      ) {
        this.showToastResource($r('app.string.slash_unsupported_toast', '/export'), false);
        return;
      }
      this.openExportTranscriptSheet();
      return;
    }
    if (cmd.id === 'copy') {
      const lastReply = this.getLastAssistantReplyText();
      if (lastReply.length > 0) {
        this.copyToClipboard(lastReply, $r('app.string.slash_copied_toast'));
      } else {
        this.showToastResource($r('app.string.toast_clipboard_empty'), false);
      }
      return;
    }
    if (cmd.id === 'fast') {
      this.applyFastModeSlashAction('toggle');
      return;
    }
    if (cmd.id === 'diff') {
      this.toggleTopBarGitDiff();
      return;
    }
    if (cmd.id === 'compact') {
      this.submitSlashCompact('');
      return;
    }
    if (cmd.id === 'btw') {
      this.openSideQuestionSheet();
      return;
    }
    if (cmd.id === 'ask' || cmd.id === 'supervised') {
      this.setSessionMode('default');
      this.showToast('Permissions: Always Ask', false);
      return;
    }
    if (cmd.id === 'auto') {
      this.setSessionMode('auto');
      this.showToast('Permissions: Auto (Guardian)', false);
      return;
    }
    if (cmd.id === 'edits') {
      this.setSessionMode('accept_edits');
      this.showToast('Permissions: Accept Edits', false);
      return;
    }
    if (cmd.id === 'full') {
      this.setSessionMode('full_access');
      this.showToast('Permissions: Full Access', false);
      return;
    }
    if (cmd.id === 'terminal') {
      if (onOpenTerminal !== undefined) {
        onOpenTerminal();
      } else {
        this.showPtySheet = !this.showPtySheet;
      }
      return;
    }
    if (cmd.id === 'new' || cmd.id === 'clear') {
      this.composerText = '';
      this.activeSlashDirective = '';
      this.startNewSessionDraft();
      return;
    }
    if (cmd.id === 'settings' || cmd.id === 'skills' || cmd.id === 'mcp' || cmd.id === 'doctor' || cmd.id === 'learn') {
      if (onOpenSettings !== undefined) {
        onOpenSettings();
      } else {
        this.showHostSettingsSheet = true;
      }
      return;
    }
    const rawCmd = cmd.command.trim();
    const displayCmd = rawCmd.startsWith('/') ? rawCmd : `/${cmd.id}`;
    const existing = this.composerText.trim();
    this.composerText = existing.length > 0 ? `${displayCmd} ${existing}` : `${displayCmd} `;
    this.triggerHapticPreset('selection');
  }

  public async attachPhotoUri(uri: string, originScope?: FrozenAttachmentScope): Promise<void> {
    await this.stageUriAttachment(uri, 'photo.jpg', 'image/jpeg', true, originScope);
  }

  public async attachDocumentUri(uri: string, originScope?: FrozenAttachmentScope): Promise<void> {
    await this.stageUriAttachment(uri, 'attachment.txt', 'application/octet-stream', false, originScope);
  }

  public removeStagedAttachment(id: string): void {
    const next: ComposerAttachmentItem[] = [];
    const removed: ComposerAttachmentItem[] = [];
    for (let i = 0; i < this.stagedAttachments.length; i++) {
      const att = this.stagedAttachments[i];
      if (att.id !== id) {
        next.push(att);
      } else {
        removed.push(att);
      }
    }
    this.stagedAttachments = next;
    // Persist the updated attachment list back to the active scope snapshot BEFORE checking
    // remaining references so removing the last image from a reloaded draft immediately drops
    // its stale snapshot reference and unlinks the temporary PNG (R8-04).
    this.saveActiveDraftExtrasToScopeKey(this.currentComposerDraftExtrasScopeKey());
    this.cleanupStagedAttachmentTempPreviews(removed);
    this.triggerHapticPreset('selection');
  }

  private normalizeAttachmentLocalPath(localUriOrPath: string): string {
    const clean = localUriOrPath.trim();
    if (clean.length === 0) {
      return '';
    }
    return clean.startsWith('file://') ? clean.substring('file://'.length) : clean;
  }

  private isAttachmentLocalPathStillReferenced(localUriOrPath: string): boolean {
    const target = this.normalizeAttachmentLocalPath(localUriOrPath);
    if (target.length === 0) {
      return false;
    }
    for (let i = 0; i < this.stagedAttachments.length; i++) {
      if (this.normalizeAttachmentLocalPath(this.stagedAttachments[i].localUri) === target) {
        return true;
      }
    }
    let referencedInDrafts = false;
    this.draftExtrasByScope.forEach((extras: ComposerDraftExtras): void => {
      if (referencedInDrafts) {
        return;
      }
      for (let i = 0; i < extras.stagedAttachments.length; i++) {
        if (this.normalizeAttachmentLocalPath(extras.stagedAttachments[i].localUri) === target) {
          referencedInDrafts = true;
          return;
        }
      }
    });
    if (referencedInDrafts) {
      return true;
    }
    let referencedInQueues = false;
    this.queuedPromptsByAgent.forEach((items: QueuedPromptItem[]): void => {
      if (referencedInQueues) {
        return;
      }
      for (let i = 0; i < items.length; i++) {
        const atts = items[i].stagedAttachments;
        for (let j = 0; j < atts.length; j++) {
          if (this.normalizeAttachmentLocalPath(atts[j].localUri) === target) {
            referencedInQueues = true;
            return;
          }
        }
      }
    });
    if (referencedInQueues) {
      return true;
    }
    for (let i = 0; i < this.activeQueuedPrompts.length; i++) {
      const atts = this.activeQueuedPrompts[i].stagedAttachments;
      for (let j = 0; j < atts.length; j++) {
        if (this.normalizeAttachmentLocalPath(atts[j].localUri) === target) {
          return true;
        }
      }
    }
    if (isPromptImageTempPathReferenced(target)) {
      return true;
    }
    return false;
  }

  private unlinkAttachmentIfUnreferenced(localUriOrPath: string): void {
    const target = this.normalizeAttachmentLocalPath(localUriOrPath);
    if (target.length === 0) {
      return;
    }
    if (this.isAttachmentLocalPathStillReferenced(target)) {
      return;
    }
    unlinkTempClipboardPreview(target, this.appCacheDir);
  }

  private cleanupStagedAttachmentTempPreviews(items: ComposerAttachmentItem[]): void {
    const seen: Set<string> = new Set<string>();
    for (let i = 0; i < items.length; i++) {
      const norm = this.normalizeAttachmentLocalPath(items[i].localUri);
      if (norm.length === 0 || seen.has(norm)) {
        continue;
      }
      seen.add(norm);
      this.unlinkAttachmentIfUnreferenced(norm);
    }
  }

  public activeComposerDraftScopeKey(): string {
    return `${this.selectedHostId}::${this.isNewSessionDraft ? '__draft__' : this.selectedAgentId}`;
  }

  public currentComposerAttachmentGeneration(): number {
    return this.composerAttachmentGeneration;
  }

  public getComposerAttachmentGeneration(): number {
    return this.composerAttachmentGeneration;
  }

  private bumpAttachmentGenerationOnDraftClear(): void {
    this.composerAttachmentGeneration += 1;
    this.activeStagingCount = 0;
    this.isStagingAttachment = false;
  }

  private matchesFrozenAttachmentScope(scope: FrozenAttachmentScope): boolean {
    return (
      scope.attachmentGen === this.composerAttachmentGeneration &&
      scope.hostId === this.selectedHostId &&
      scope.agentId === this.selectedAgentId &&
      scope.cwd === this.activeCwd
    );
  }

  private static generateEntropyHex(hexChars: number): string {
    try {
      const uuid = util.generateRandomUUID(true);
      if (typeof uuid === 'string' && uuid.length > 0) {
        const clean = uuid.replace(/-/g, '').toLowerCase();
        if (clean.length >= hexChars) {
          return clean.slice(0, hexChars);
        }
      }
    } catch (_err) {
      // Fall back to pure JS entropy generator in host test environments.
    }
    return generateRandomHexNonce(hexChars);
  }

  private nextUniqueQueueId(nowMs: number): string {
    this.queueIdCounter += 1;
    return buildCrossDeviceUniqueQueueId(
      nowMs,
      this.storeInstanceNonce,
      this.queueIdCounter,
      OrbitHarmonyStore.generateEntropyHex(12)
    );
  }

  private currentComposerDraftExtrasScopeKey(): string {
    return composerDraftScopeKey(
      this.selectedHostId,
      this.isNewSessionDraft ? '' : this.selectedAgentId
    );
  }

  private saveActiveDraftExtrasToScopeKey(scopeKey: string): void {
    if (scopeKey.length === 0) {
      return;
    }
    const hasExtras =
      this.composerBadges.length > 0 ||
      this.quotedSnippets.length > 0 ||
      this.stagedAttachments.length > 0 ||
      this.inlineMentions.length > 0 ||
      this.worktreeBranch.length > 0;
    if (!hasExtras) {
      this.draftExtrasByScope.delete(scopeKey);
      return;
    }
    this.draftExtrasByScope.set(scopeKey, {
      badges: this.composerBadges.slice(),
      quotedSnippets: this.quotedSnippets.slice(),
      stagedAttachments: this.stagedAttachments.slice(),
      inlineMentions: this.inlineMentions.slice(),
      worktreeBranch: this.worktreeBranch
    });
  }

  private disposeAllDraftExtrasForHost(hostId: string): void {
    if (hostId.length === 0) {
      return;
    }
    const agentPrefix = `${hostId}::`;
    const draftKey = composerDraftScopeKey(hostId, '');
    const toRemove: string[] = [];
    const attachmentsToClean: ComposerAttachmentItem[] = [];
    this.draftExtrasByScope.forEach((extras: ComposerDraftExtras, key: string): void => {
      if (key === draftKey || key.startsWith(agentPrefix)) {
        for (let i = 0; i < extras.stagedAttachments.length; i++) {
          attachmentsToClean.push(extras.stagedAttachments[i]);
        }
        toRemove.push(key);
      }
    });
    for (let i = 0; i < toRemove.length; i++) {
      this.draftExtrasByScope.delete(toRemove[i]);
    }
    if (attachmentsToClean.length > 0) {
      this.cleanupStagedAttachmentTempPreviews(attachmentsToClean);
    }
  }

  private syncActiveDraftExtrasToComposerStore(): void {
    const contextItems: PersistedContextItemDto[] = [];
    for (let i = 0; i < this.composerBadges.length; i++) {
      const badge = this.composerBadges[i];
      const badgePath =
        badge.path !== undefined && badge.path !== null && badge.path.length > 0
          ? badge.path
          : (badge.kind === 'file' && badge.label.startsWith('@')
              ? badge.label.substring(1)
              : undefined);
      contextItems.push({
        id: `badge:${i}:${badge.kind}:${badge.label}`,
        kind: badge.kind,
        label: badge.label,
        path: badgePath
      });
    }
    const diffQuotes: PersistedDiffQuoteDto[] = [];
    for (let i = 0; i < this.quotedSnippets.length; i++) {
      const snip = this.quotedSnippets[i];
      if (snip.kind === 'reply' || snip.path.trim().length === 0) {
        contextItems.push({
          id: snip.id.length > 0 ? snip.id : `reply_${i}`,
          kind: 'assistant_quote',
          label: snip.lineLabel,
          content: snip.content
        });
      } else {
        diffQuotes.push({
          id: snip.id,
          path: snip.path,
          lineNumber: this.parseQuoteLineNumber(snip.lineLabel),
          code: snip.content
        });
      }
    }
    const mentions: PersistedInlineMentionDto[] = [];
    for (let i = 0; i < this.inlineMentions.length; i++) {
      const m = this.inlineMentions[i];
      mentions.push({
        token: m.token,
        kind: m.kind,
        path: m.path.length > 0 ? m.path : undefined,
        staged: m.staged,
        label: m.label.length > 0 ? m.label : undefined
      });
    }
    this.composerStore.setContextItems(contextItems);
    this.composerStore.setDiffQuotes(diffQuotes);
    this.composerStore.setInlineMentions(mentions);
  }

  private loadDraftExtrasForScope(hostId: string, agentId: string): void {
    const scopeKey = composerDraftScopeKey(hostId, agentId);
    const saved = scopeKey.length > 0 ? this.draftExtrasByScope.get(scopeKey) : undefined;
    if (saved === undefined) {
      const restoredBadges: PromptBadgeDto[] = [];
      const restoredQuotes: QuotedDiffSnippet[] = [];
      const restoredMentions: InlineMentionRegistration[] = [];
      if (scopeKey.length > 0) {
        const persisted = this.composerStore.getDraftForScope(scopeKey);
        const persistedCtx =
          scopeKey === this.composerStore.activeScopeKey
            ? this.composerStore.contextItems
            : (persisted?.contextItems ?? []);
        const persistedQuotes =
          scopeKey === this.composerStore.activeScopeKey
            ? this.composerStore.diffQuotes
            : (persisted?.diffQuotes ?? []);
        const persistedMentions =
          scopeKey === this.composerStore.activeScopeKey
            ? this.composerStore.inlineMentions
            : (persisted?.inlineMentions ?? []);
        for (let i = 0; i < persistedCtx.length; i++) {
          const item = persistedCtx[i];
          if (item.kind === 'assistant_quote') {
            restoredQuotes.push({
              id: item.id,
              path: '',
              lineLabel: item.label ?? 'Reply',
              content: item.content ?? '',
              kind: 'reply'
            });
          } else if (item.kind !== 'image' && item.kind !== 'staged_file') {
            const label =
              item.label !== undefined && item.label.length > 0
                ? item.label
                : (item.path !== undefined && item.path.length > 0 ? `@${item.path}` : '');
            if (label.length > 0) {
              restoredBadges.push({
                kind: item.kind === 'workspace_file' ? 'file' : item.kind,
                label: label,
                path: item.path !== undefined ? item.path : null
              });
            }
          }
        }
        for (let i = 0; i < persistedQuotes.length; i++) {
          const q = persistedQuotes[i];
          const isFileQuote = q.id.startsWith('file_quote_');
          const isTerminalQuote = q.id.startsWith('term_');
          const kind = isFileQuote ? 'file_quote' : (isTerminalQuote ? 'terminal' : 'context');
          const lineLabel = isTerminalQuote
            ? q.path
            : (q.lineNumber !== null && q.lineNumber > 0
                ? `${basenameOfPath(q.path)}:L${q.lineNumber}`
                : basenameOfPath(q.path));
          restoredQuotes.push({
            id: q.id,
            path: q.path,
            lineLabel: lineLabel,
            content: q.code,
            kind: kind
          });
        }
        for (let i = 0; i < persistedMentions.length; i++) {
          const m = persistedMentions[i];
          restoredMentions.push({
            token: m.token,
            kind: m.kind,
            path: m.path ?? '',
            staged: m.staged === true,
            label: m.label ?? ''
          });
        }
      }
      this.composerBadges = restoredBadges;
      this.quotedSnippets = restoredQuotes;
      this.stagedAttachments = [];
      this.inlineMentions = restoredMentions;
      this.worktreeBranch = '';
      if (
        scopeKey.length > 0 &&
        (restoredBadges.length > 0 || restoredQuotes.length > 0 || restoredMentions.length > 0)
      ) {
        this.draftExtrasByScope.set(scopeKey, {
          badges: restoredBadges.slice(),
          quotedSnippets: restoredQuotes.slice(),
          stagedAttachments: [],
          inlineMentions: restoredMentions.slice(),
          worktreeBranch: ''
        });
      }
      return;
    }
    this.composerBadges = saved.badges.slice();
    this.quotedSnippets = saved.quotedSnippets.slice();
    this.stagedAttachments = saved.stagedAttachments.slice();
    this.inlineMentions = saved.inlineMentions.slice();
    this.worktreeBranch = saved.worktreeBranch;
  }

  private disposeDraftExtrasForScope(hostId: string, agentId: string): void {
    const scopeKey = composerDraftScopeKey(hostId, agentId);
    if (scopeKey.length === 0) {
      return;
    }
    const saved = this.draftExtrasByScope.get(scopeKey);
    if (saved !== undefined) {
      this.draftExtrasByScope.delete(scopeKey);
      this.cleanupStagedAttachmentTempPreviews(saved.stagedAttachments);
    }
  }

  private restoreContentIntoDraftScope(
    targetHostId: string,
    targetAgentId: string,
    rawText: string,
    slashDirective: string,
    badges: PromptBadgeDto[],
    quotes: QuotedDiffSnippet[],
    attachments: ComposerAttachmentItem[],
    mentions: InlineMentionRegistration[],
    worktreeBranch: string,
    prepend: boolean
  ): void {
    this.composerStore.mergeTextIntoScope(
      targetHostId,
      targetAgentId,
      rawText,
      prepend,
      slashDirective
    );
    const targetScopeKey = composerDraftScopeKey(targetHostId, targetAgentId);
    if (targetScopeKey.length === 0) {
      return;
    }
    const isCurrentlyActive = targetScopeKey === this.currentComposerDraftExtrasScopeKey();
    if (isCurrentlyActive) {
      this.publishLiveComposerDraftForScope(targetHostId, targetAgentId, this.composerText, true);
    } else {
      const mergedText = this.composerStore.getDraftForScope(targetScopeKey)?.text ?? '';
      this.publishLiveComposerDraftForScope(targetHostId, targetAgentId, mergedText, true);
    }
    const baseExtras: ComposerDraftExtras = isCurrentlyActive
      ? {
          badges: this.composerBadges.slice(),
          quotedSnippets: this.quotedSnippets.slice(),
          stagedAttachments: this.stagedAttachments.slice(),
          inlineMentions: this.inlineMentions.slice(),
          worktreeBranch: this.worktreeBranch
        }
      : (this.draftExtrasByScope.get(targetScopeKey) ?? {
          badges: [],
          quotedSnippets: [],
          stagedAttachments: [],
          inlineMentions: [],
          worktreeBranch: ''
        });

    const mergedBadges: PromptBadgeDto[] = [];
    const primaryBadges = prepend ? badges : baseExtras.badges;
    const secondaryBadges = prepend ? baseExtras.badges : badges;
    for (let i = 0; i < primaryBadges.length; i++) {
      mergedBadges.push(primaryBadges[i]);
    }
    for (let i = 0; i < secondaryBadges.length; i++) {
      let exists = false;
      for (let j = 0; j < mergedBadges.length; j++) {
        if (mergedBadges[j].label === secondaryBadges[i].label) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        mergedBadges.push(secondaryBadges[i]);
      }
    }

    const mergedQuotes: QuotedDiffSnippet[] = prepend
      ? quotes.concat(baseExtras.quotedSnippets)
      : baseExtras.quotedSnippets.concat(quotes);
    const mergedAttachments: ComposerAttachmentItem[] = [];
    const seenAttachmentIds: Set<string> = new Set<string>();
    const orderedAttachments = prepend
      ? attachments.concat(baseExtras.stagedAttachments)
      : baseExtras.stagedAttachments.concat(attachments);
    for (let i = 0; i < orderedAttachments.length; i++) {
      const att = orderedAttachments[i];
      if (!seenAttachmentIds.has(att.id)) {
        seenAttachmentIds.add(att.id);
        mergedAttachments.push(att);
      }
    }
    const mergedMentions: InlineMentionRegistration[] = prepend
      ? mentions.concat(baseExtras.inlineMentions)
      : baseExtras.inlineMentions.concat(mentions);
    const mergedWorktree = baseExtras.worktreeBranch.length > 0
      ? baseExtras.worktreeBranch
      : worktreeBranch;

    const updatedExtras: ComposerDraftExtras = {
      badges: mergedBadges,
      quotedSnippets: mergedQuotes,
      stagedAttachments: mergedAttachments,
      inlineMentions: mergedMentions,
      worktreeBranch: mergedWorktree
    };
    const hasExtras =
      updatedExtras.badges.length > 0 ||
      updatedExtras.quotedSnippets.length > 0 ||
      updatedExtras.stagedAttachments.length > 0 ||
      updatedExtras.inlineMentions.length > 0 ||
      updatedExtras.worktreeBranch.length > 0;
    if (hasExtras) {
      this.draftExtrasByScope.set(targetScopeKey, updatedExtras);
    } else {
      this.draftExtrasByScope.delete(targetScopeKey);
    }
    if (isCurrentlyActive) {
      this.composerBadges = mergedBadges;
      this.quotedSnippets = mergedQuotes;
      this.stagedAttachments = mergedAttachments;
      this.inlineMentions = mergedMentions;
      this.worktreeBranch = mergedWorktree;
      this.syncActiveDraftExtrasToComposerStore();
    }
  }

  private invalidateComposerTransientState(clearStaged: boolean): void {
    this.composerAttachmentGeneration += 1;
    this.activeStagingCount = 0;
    this.isStagingAttachment = false;
    this.composerHasVoiceOrigin = false;
    if (this.voiceDictation.isActive()) {
      this.voiceDictation.cancel(false);
    }
    if (clearStaged && this.stagedAttachments.length > 0) {
      const toClean = this.stagedAttachments.slice();
      this.stagedAttachments = [];
      this.saveActiveDraftExtrasToScopeKey(this.currentComposerDraftExtrasScopeKey());
      this.cleanupStagedAttachmentTempPreviews(toClean);
    }
  }

  private async stageUriAttachment(
    uri: string,
    fallbackName: string,
    fallbackMime: string,
    forceImage: boolean,
    originScope?: FrozenAttachmentScope
  ): Promise<void> {
    if (uri.trim().length === 0) {
      return;
    }
    if (originScope !== undefined && !this.matchesFrozenAttachmentScope(originScope)) {
      return;
    }
    if (this.bridge === null || this.selectedHostId.length === 0) {
      this.showToast('Select a host first to attach files', true);
      return;
    }
    const targetHostId = originScope !== undefined ? originScope.hostId : this.selectedHostId;
    const targetScopeKey = this.activeComposerDraftScopeKey();
    const targetGen =
      originScope !== undefined ? originScope.attachmentGen : this.composerAttachmentGeneration;
    this.activeStagingCount += 1;
    this.isStagingAttachment = true;
    try {
      const loaded = await readUriBytesAsync(uri, fallbackName, fallbackMime);
      if (
        targetGen !== this.composerAttachmentGeneration ||
        targetScopeKey !== this.activeComposerDraftScopeKey() ||
        targetHostId !== this.selectedHostId ||
        (originScope !== undefined && !this.matchesFrozenAttachmentScope(originScope))
      ) {
        return;
      }
      const isImage = forceImage || loaded.mimeType.startsWith('image/');
      const rawJson = await this.bridge.stageAttachmentJson(
        targetHostId,
        loaded.filename,
        loaded.mimeType,
        loaded.bytes
      );
      if (
        targetGen !== this.composerAttachmentGeneration ||
        targetScopeKey !== this.activeComposerDraftScopeKey() ||
        targetHostId !== this.selectedHostId ||
        (originScope !== undefined && !this.matchesFrozenAttachmentScope(originScope))
      ) {
        return;
      }
      const staged = JSON.parse(rawJson) as StagedAttachmentDto;
      const item: ComposerAttachmentItem = {
        id: `att_${Date.now()}_${this.stagedAttachments.length}`,
        path: staged.path,
        filename: staged.filename.length > 0 ? staged.filename : loaded.filename,
        sizeBytes: staged.size_bytes,
        isImage: isImage,
        localUri: isImage ? uri : ''
      };
      this.stagedAttachments = this.stagedAttachments.concat([item]);
      this.triggerHapticPreset('action');
    } catch (e) {
      orbitLogWarn('OrbitStore', 'stageUriAttachment failed', e as Object);
      if (
        targetGen === this.composerAttachmentGeneration &&
        targetHostId === this.selectedHostId &&
        (originScope === undefined || this.matchesFrozenAttachmentScope(originScope))
      ) {
        this.showToast((e as Error).message || 'Failed to attach file', true);
      }
    } finally {
      if (targetGen === this.composerAttachmentGeneration) {
        this.activeStagingCount = Math.max(0, this.activeStagingCount - 1);
        this.isStagingAttachment = this.activeStagingCount > 0;
      }
    }
  }

  public removeComposerBadge(label: string): void {
    const next: PromptBadgeDto[] = [];
    for (let i = 0; i < this.composerBadges.length; i++) {
      if (this.composerBadges[i].label !== label) {
        next.push(this.composerBadges[i]);
      }
    }
    this.composerBadges = next;
    this.syncActiveDraftExtrasToComposerStore();
  }

  public quoteDiffLineIntoComposer(filePath: string, line: DiffLineDto): void {
    const lineNum = line.new_line !== null ? line.new_line : line.old_line !== null ? line.old_line : 0;
    const lineLabel = lineNum > 0 ? `${basenameOfPath(filePath)}:L${lineNum}` : basenameOfPath(filePath);
    const id = `${filePath}_${lineNum}_${this.quotedSnippets.length}`;
    const snippet: QuotedDiffSnippet = {
      id: id,
      path: filePath,
      lineLabel: lineLabel,
      content: line.content,
      kind: line.kind
    };
    const next: QuotedDiffSnippet[] = [];
    for (let i = 0; i < this.quotedSnippets.length; i++) {
      next.push(this.quotedSnippets[i]);
    }
    next.push(snippet);
    this.quotedSnippets = next;
    this.syncActiveDraftExtrasToComposerStore();
    this.showToast(`Quoted ${lineLabel} into composer`, false);
    if (!this.canShowInlineDiffInspector()) {
      this.showGitDiffSheet = false;
    }
    this.triggerHapticPreset('success');
  }

  public quoteAssistantReplyIntoComposer(replyText: string, turnIndex: number): void {
    const clean = replyText.trim();
    if (clean.length === 0) {
      return;
    }
    const firstLineRaw = clean.split('\n')[0].trim();
    const compactPreview = firstLineRaw.length > 26
      ? `${firstLineRaw.substring(0, 26)}…`
      : firstLineRaw;
    const lineLabel = compactPreview.length > 0
      ? `Reply #${turnIndex + 1}: ${compactPreview}`
      : `Reply #${turnIndex + 1}`;
    const cappedContent = clean.length > 800 ? `${clean.substring(0, 800)}…` : clean;
    const id = `reply_${turnIndex}_${this.quotedSnippets.length}`;
    const snippet: QuotedDiffSnippet = {
      id: id,
      path: '',
      lineLabel: lineLabel,
      content: cappedContent,
      kind: 'reply'
    };
    const next: QuotedDiffSnippet[] = [];
    for (let i = 0; i < this.quotedSnippets.length; i++) {
      next.push(this.quotedSnippets[i]);
    }
    next.push(snippet);
    this.quotedSnippets = next;
    this.syncActiveDraftExtrasToComposerStore();
    this.showToastResource($r('app.string.stage_quoted_reply_toast'), false);
    this.triggerHapticPreset('success');
  }

  public removeQuotedSnippet(id: string): void {
    const next: QuotedDiffSnippet[] = [];
    for (let i = 0; i < this.quotedSnippets.length; i++) {
      if (this.quotedSnippets[i].id !== id) {
        next.push(this.quotedSnippets[i]);
      }
    }
    this.quotedSnippets = next;
    this.syncActiveDraftExtrasToComposerStore();
  }

  public setSessionMode(mode: string): void {
    const normalized = mode === 'plan' || mode.length === 0 ? 'default' : mode;
    this.composerMode = normalized;
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      const nowMs = Date.now();
      this.defaultPermissionMode = normalized;
      this.defaultPermissionModeUpdatedAtMs = nowMs;
      this.prefsStore.saveDefaultPermissionMode(normalized, nowMs);
      if (this.bridge !== null) {
        this.bridge.setAccountDefaultMode(normalized, nowMs);
        this.publishLiveComposerDraft(this.composerText, true);
      }
    } else if (this.bridge !== null && this.selectedHostId.length > 0 && this.selectedAgentId.length > 0) {
      this.bridge.setSessionMode(this.selectedHostId, this.selectedAgentId, normalized);
    }
    this.triggerHapticPreset('selection');
  }

  public cycleSessionMode(): void {
    const order: string[] = ['default', 'auto', 'accept_edits', 'full_access'];
    const normalized = normalizeModeSlug(this.composerMode);
    const curIdx = order.indexOf(normalized);
    const nextMode = curIdx >= 0 ? order[(curIdx + 1) % order.length] : 'accept_edits';
    this.setSessionMode(nextMode);
  }

  private resolveCatalogFromHostDetail(
    detail: HostDetailDto | null,
    provider: string,
    memoryOnly: boolean = false
  ): ProviderModelCatalogDto | null {
    if (detail !== null) {
      for (let i = 0; i < detail.provider_catalogs.length; i++) {
        if (detail.provider_catalogs[i].provider === provider && detail.provider_catalogs[i].models.length > 0) {
          return detail.provider_catalogs[i];
        }
      }
    }
    return this.fallbackCatalogForProvider(provider, memoryOnly);
  }

  private resolveModelsFromHostDetail(
    detail: HostDetailDto | null,
    provider: string,
    activeAcpId: string,
    memoryOnly: boolean = false
  ): ProviderModelSpecDto[] {
    if (provider === 'acp') {
      const acpAgents = detail?.acp_agents ?? [];
      const cleanAcpId = activeAcpId.trim();
      if (cleanAcpId.length > 0) {
        for (let i = 0; i < acpAgents.length; i++) {
          if (acpAgents[i].spec.id === cleanAcpId) {
            return acpAgents[i].available_models ?? [];
          }
        }
        return [];
      }
      for (let i = 0; i < acpAgents.length; i++) {
        if (acpAgents[i].installed && (acpAgents[i].available_models?.length ?? 0) > 0) {
          return acpAgents[i].available_models ?? [];
        }
      }
      return [];
    }
    const cat = this.resolveCatalogFromHostDetail(detail, provider, memoryOnly);
    if (cat !== null && cat.models.length > 0) {
      return cat.models;
    }
    if (detail !== null) {
      let legacy: ModelOptionDto[] | undefined = undefined;
      if (provider === 'antigravity') {
        legacy = detail.models_by_provider.antigravity;
      } else if (provider === 'codex') {
        legacy = detail.models_by_provider.codex;
      } else if (provider === 'claude_code') {
        legacy = detail.models_by_provider.claude_code;
      }
      if (legacy !== undefined && legacy.length > 0) {
        const mapped: ProviderModelSpecDto[] = [];
        for (let i = 0; i < legacy.length; i++) {
          const item = legacy[i];
          const spec: ProviderModelSpecDto = {
            id: item.id,
            label: item.label,
            description: item.description ?? '',
            is_default: item.is_default,
            default_effort: 'high',
            thinking_options: []
          };
          mapped.push(spec);
        }
        return mapped;
      }
    }
    return [];
  }

  public catalogForProvider(
    provider: string,
    memoryOnly: boolean = false
  ): ProviderModelCatalogDto | null {
    return this.resolveCatalogFromHostDetail(this.currentHostDetail, provider, memoryOnly);
  }

  private fallbackCatalogForProvider(
    provider: string,
    memoryOnly: boolean = false
  ): ProviderModelCatalogDto | null {
    for (let i = 0; i < this.cachedFallbackCatalogs.length; i++) {
      if (this.cachedFallbackCatalogs[i].provider === provider) {
        return this.cachedFallbackCatalogs[i];
      }
    }
    if (!memoryOnly && this.bridge !== null) {
      try {
        const parsed = JSON.parse(
          this.bridge.fallbackProviderCatalogJson(provider)
        ) as ProviderModelCatalogDto | null;
        if (parsed !== null && parsed.provider.length > 0) {
          this.cachedFallbackCatalogs.push(parsed);
          return parsed;
        }
      } catch (err) {
        orbitLogWarn('OrbitStore', 'fallbackProviderCatalogJson failed', err as Object);
      }
    }
    return null;
  }

  /**
   * Returns the ProviderModelCatalog strictly scoped to `hostId`.
   * When `hostId` differs from `selectedHostId`, NEVER reads `this.currentHostDetail`.
   */
  public catalogForHostProvider(
    hostId: string,
    provider: string,
    memoryOnly: boolean = false
  ): ProviderModelCatalogDto | null {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return this.catalogForProvider(provider, memoryOnly);
    }
    const detail = this.hostDetailFor(cleanHost);
    if (detail !== null) {
      return this.resolveCatalogFromHostDetail(detail, provider, memoryOnly);
    }
    if (cleanHost === this.selectedHostId.trim()) {
      return this.catalogForProvider(provider, memoryOnly);
    }
    return this.fallbackCatalogForProvider(provider, memoryOnly);
  }

  public resolveAcpModelSelectionForHost(
    hostId: string,
    agentId: string | null,
    desiredModel: string,
    desiredEffort: string
  ): ResolvedModelSelectionDto {
    const models = this.modelsForHostProvider(hostId, 'acp', agentId, true);
    const catalog: ProviderModelCatalogDto = {
      provider: 'acp',
      configured_default_model: null,
      configured_default_effort: null,
      models: models
    };
    const resolved = resolveLocalModelTriggerSelection(
      'acp',
      models,
      catalog,
      desiredModel,
      desiredEffort,
      'ACP Agent'
    );
    const activeSpec = resolveActiveModelSpec('acp', models, resolved.modelId);
    return {
      provider: 'acp',
      catalog: catalog,
      selected_model_id: resolved.modelId.length > 0 ? resolved.modelId : null,
      selected_model_label: resolved.modelLabel,
      selected_effort: resolved.effortSlug.length > 0 ? resolved.effortSlug : null,
      selected_effort_label: resolved.effortLabel.length > 0 ? resolved.effortLabel : null,
      thinking_options: activeSpec !== null ? activeSpec.thinking_options : [],
      supports_fast_mode: false
    };
  }

  public resolveModelSelectionFromCore(
    provider: string,
    desiredModel: string,
    desiredEffort: string,
    hostIdOverride?: string
  ): ResolvedModelSelectionDto | null {
    if (this.bridge === null) {
      return null;
    }
    const targetHostId =
      hostIdOverride !== undefined && hostIdOverride.trim().length > 0
        ? hostIdOverride.trim()
        : this.selectedHostId;
    const cleanModel = desiredModel.trim();
    const cleanEffort = desiredEffort.trim();
    const cacheKey = `${targetHostId}|${this.fleetStore.hostDetailRevision}|${provider}|${cleanModel}|${cleanEffort}`;
    const cached = this.modelSelectionCache.get(cacheKey);
    if (cached !== undefined) {
      return cached;
    }
    try {
      const req: ModelSelectionRequestDto = {
        host_id: targetHostId.length > 0 ? targetHostId : null,
        provider: provider,
        desired_model: cleanModel.length > 0 ? cleanModel : null,
        desired_effort: cleanEffort.length > 0 ? cleanEffort : null
      };
      const resolved = JSON.parse(
        this.bridge.resolveModelSelectionJson(JSON.stringify(req))
      ) as ResolvedModelSelectionDto;
      if (this.modelSelectionCache.size >= 32) {
        this.modelSelectionCache.clear();
      }
      this.modelSelectionCache.set(cacheKey, resolved);
      return resolved;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resolveModelSelectionJson failed', err as Object);
      return null;
    }
  }

  public effortDescriptionText(effort: string): string {
    const clean = effort.trim();
    if (clean.length === 0) {
      return '';
    }
    const cached = this.effortDescriptionCache.get(clean);
    if (cached !== undefined) {
      return cached;
    }
    if (this.bridge !== null) {
      try {
        const desc = this.bridge.defaultEffortDescription(clean);
        if (this.effortDescriptionCache.size < 32) {
          this.effortDescriptionCache.set(clean, desc);
        }
        return desc;
      } catch (err) {
        orbitLogWarn('OrbitStore', 'defaultEffortDescription failed', err as Object);
      }
    }
    return formatEffortLabel(clean);
  }

  public resolveDefaultModelAndEffort(
    provider: string,
    desiredModel: string,
    desiredEffort: string,
    hostId?: string
  ): DraftModelSelection {
    const cleanHost = hostId !== undefined ? hostId.trim() : '';
    const useHostOverride = cleanHost.length > 0 && cleanHost !== this.selectedHostId.trim();
    const cleanProvider = provider.trim().toLowerCase();
    if (!useHostOverride && cleanProvider !== 'acp') {
      const fromCore = this.resolveModelSelectionFromCore(provider, desiredModel, desiredEffort);
      if (fromCore !== null) {
        return {
          model: fromCore.selected_model_id ?? '',
          effort: fromCore.selected_effort ?? ''
        };
      }
    }

    const models = cleanHost.length > 0
      ? this.modelsForHostProvider(cleanHost, provider)
      : this.modelsForProvider(provider);
    const catalog = cleanHost.length > 0
      ? this.catalogForHostProvider(cleanHost, provider)
      : this.catalogForProvider(provider);
    const configuredDefault = catalog !== null ? catalog.configured_default_model : null;
    const catalogDefaultEffort = catalog !== null ? catalog.configured_default_effort : null;
    const cleanDesiredModel = sanitizeModelSlugForProvider(provider, desiredModel, models);
    const spec = resolveActiveModelSpec(provider, models, cleanDesiredModel);

    let resolvedModel = '';
    if (spec !== null) {
      resolvedModel = spec.id;
    } else if (cleanDesiredModel.length > 0) {
      resolvedModel = cleanDesiredModel;
    } else if (configuredDefault !== null && configuredDefault.trim().length > 0) {
      resolvedModel = configuredDefault.trim();
    }

    let cleanDesiredEffort = desiredEffort.trim();
    if (cleanDesiredEffort.length === 0 && cleanProvider === 'antigravity' && cleanDesiredModel.length > 0) {
      cleanDesiredEffort = stripAgyEffortSuffix(cleanDesiredModel).inferredEffort;
    }

    const resolvedEffort = resolveLocalSupportedEffort(
      spec,
      cleanDesiredEffort,
      catalogDefaultEffort,
      cleanProvider !== 'acp'
    );
    return { model: resolvedModel, effort: resolvedEffort };
  }

  public syncDefaultModelAndEffort(provider?: string): void {
    const targetProvider = provider !== undefined && provider.length > 0 ? provider : this.composerProvider;
    const saved = this.draftSelectionByProvider.get(targetProvider);
    const desiredModel = (this.hasUserCustomizedDraftModel && this.composerProvider === targetProvider)
      ? this.composerModel
      : (saved !== undefined ? saved.model : '');
    const desiredEffort = (this.hasUserCustomizedDraftModel && this.composerProvider === targetProvider)
      ? this.composerEffort
      : (saved !== undefined ? saved.effort : '');
    const resolved = this.resolveDefaultModelAndEffort(targetProvider, desiredModel, desiredEffort);
    this.composerProvider = targetProvider;
    this.composerModel = resolved.model;
    this.composerEffort = resolved.effort;
  }

  public switchDraftProvider(provider: string): void {
    if (provider.length === 0) {
      return;
    }
    const prevSel: DraftModelSelection = {
      model: this.composerModel,
      effort: this.composerEffort
    };
    this.draftSelectionByProvider.set(this.composerProvider, prevSel);
    this.hasUserCustomizedDraftModel = true;
    const saved = this.draftSelectionByProvider.get(provider);
    const resolved = this.resolveDefaultModelAndEffort(
      provider,
      saved !== undefined ? saved.model : '',
      saved !== undefined ? saved.effort : ''
    );
    this.draftSelectionByProvider.set(provider, resolved);
    this.applyProviderModelEffort(provider, resolved.model, resolved.effort);
  }

  public getHostDefaultProvider(hostId: string): string {
    const cleanHost = hostId.trim();
    const saved = cleanHost.length > 0
      ? this.hostDefaultPrefsByHost.get(cleanHost)
      : this.hostDefaultPrefsByHost.get('__default__');
    if (saved !== undefined && saved.provider.length > 0) {
      return saved.provider;
    }
    const detail = cleanHost.length > 0 ? this.hostDetailFor(cleanHost) : null;
    if (cleanHost.length === 0 || cleanHost === this.selectedHostId.trim()) {
      if (
        detail !== null &&
        detail.host.available_providers.length > 0 &&
        !detail.host.available_providers.includes(this.composerProvider)
      ) {
        return detail.host.available_providers[0];
      }
      return this.composerProvider;
    }
    if (detail !== null && detail.host.available_providers.length > 0) {
      return detail.host.available_providers[0];
    }
    if (detail !== null && detail.provider_catalogs.length > 0) {
      return detail.provider_catalogs[0].provider;
    }
    return this.composerProvider;
  }

  public getHostDefaultModel(hostId: string): string {
    const cleanHost = hostId.trim();
    const saved = cleanHost.length > 0
      ? this.hostDefaultPrefsByHost.get(cleanHost)
      : this.hostDefaultPrefsByHost.get('__default__');
    if (saved !== undefined && saved.model.length > 0) {
      return saved.model;
    }
    if (cleanHost.length === 0 || cleanHost === this.selectedHostId.trim()) {
      return this.composerModel;
    }
    const prov = this.getHostDefaultProvider(cleanHost);
    const resolved = this.resolveDefaultModelAndEffort(prov, '', '', cleanHost);
    return resolved.model;
  }

  public getHostDefaultEffort(hostId: string): string {
    const cleanHost = hostId.trim();
    const saved = cleanHost.length > 0
      ? this.hostDefaultPrefsByHost.get(cleanHost)
      : this.hostDefaultPrefsByHost.get('__default__');
    if (saved !== undefined && saved.effort.length > 0) {
      return saved.effort;
    }
    if (cleanHost.length === 0 || cleanHost === this.selectedHostId.trim()) {
      return this.composerEffort;
    }
    const prov = this.getHostDefaultProvider(cleanHost);
    const model = this.getHostDefaultModel(cleanHost);
    const resolved = this.resolveDefaultModelAndEffort(prov, model, '', cleanHost);
    return resolved.effort;
  }

  private persistHostDefaultAgentPrefs(
    hostId: string,
    provider: string,
    model: string,
    effort: string
  ): void {
    const cleanHost = hostId.trim();
    const scopeKey = cleanHost.length > 0 ? cleanHost : '__default__';
    const nextPrefs: OrbitHostDefaultAgentPrefs = {
      provider: provider.trim(),
      model: model.trim(),
      effort: effort.trim()
    };
    this.hostDefaultPrefsByHost.set(scopeKey, nextPrefs);
    this.prefsStore.saveHostDefaultAgentPrefs(scopeKey, nextPrefs);
    this.hostDefaultPrefsRevision += 1;

    const matchesSelectedHost = cleanHost.length === 0 || cleanHost === this.selectedHostId.trim();
    if (matchesSelectedHost) {
      this.saveDraftPrefsToDisk(nextPrefs);
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.composerProvider = nextPrefs.provider;
        this.composerModel = nextPrefs.model;
        this.composerEffort = nextPrefs.effort;
        this.hasUserCustomizedDraftModel = true;
        this.draftSelectionByProvider.set(nextPrefs.provider, {
          model: nextPrefs.model,
          effort: nextPrefs.effort
        });
      }
    }
  }

  /**
   * Settings-only host-scoped default provider selection.
   * Persists to Preferences for `hostId` without EVER invoking `switchAgentProvider` on a live agent.
   */
  public setHostDefaultProvider(hostId: string, provider: string): void {
    const cleanProvider = provider.trim();
    if (cleanProvider.length === 0) {
      return;
    }
    const cleanHost = hostId.trim();
    const resolved = this.resolveDefaultModelAndEffort(cleanProvider, '', '', cleanHost);
    const hostModels = this.modelsForHostProvider(cleanHost, cleanProvider);
    let safeModel = resolved.model;
    if (hostModels.length > 0) {
      const inTarget = safeModel.length > 0 && hostModels.some((m: ProviderModelSpecDto): boolean => m.id === safeModel);
      if (!inTarget) {
        safeModel = hostModels[0].id;
      }
    }
    const finalSelection = safeModel === resolved.model
      ? resolved
      : this.resolveDefaultModelAndEffort(cleanProvider, safeModel, resolved.effort, cleanHost);
    this.persistHostDefaultAgentPrefs(cleanHost, cleanProvider, finalSelection.model, finalSelection.effort);
    this.triggerHapticPreset('selection');
  }

  /**
   * Settings-only host-scoped default model selection.
   * Persists to Preferences for `hostId` without mutating any active session on another host.
   */
  public setHostDefaultModel(hostId: string, modelId: string): void {
    const cleanHost = hostId.trim();
    const curProvider = this.getHostDefaultProvider(cleanHost);
    const curEffort = this.getHostDefaultEffort(cleanHost);
    const resolved = this.resolveDefaultModelAndEffort(curProvider, modelId, curEffort, cleanHost);
    this.persistHostDefaultAgentPrefs(cleanHost, curProvider, resolved.model, resolved.effort);
    this.triggerHapticPreset('selection');
  }

  /**
   * Settings-only host-scoped default effort selection.
   * Persists to Preferences for `hostId` without mutating any active session on another host.
   */
  public setHostDefaultEffort(hostId: string, effort: string): void {
    const cleanHost = hostId.trim();
    const curProvider = this.getHostDefaultProvider(cleanHost);
    const curModel = this.getHostDefaultModel(cleanHost);
    const resolved = this.resolveDefaultModelAndEffort(curProvider, curModel, effort, cleanHost);
    this.persistHostDefaultAgentPrefs(cleanHost, curProvider, resolved.model, resolved.effort);
    this.triggerHapticPreset('selection');
  }

  public setComposerProvider(provider: string): void {
    this.switchDraftProvider(provider);
  }

  public setComposerModel(modelId: string, hostId?: string): void {
    if (hostId !== undefined && hostId.trim().length > 0 && hostId.trim() !== this.selectedHostId.trim()) {
      this.setHostDefaultModel(hostId, modelId);
      return;
    }
    this.applyProviderModelEffort(this.composerProvider, modelId, this.composerEffort, hostId);
  }

  public setComposerEffort(effort: string, hostId?: string): void {
    if (hostId !== undefined && hostId.trim().length > 0 && hostId.trim() !== this.selectedHostId.trim()) {
      this.setHostDefaultEffort(hostId, effort);
      return;
    }
    this.applyProviderModelEffort(this.composerProvider, this.composerModel, effort, hostId);
  }

  private resolveAcpAgentIdForHost(
    detail: HostDetailDto | null,
    cleanHost: string,
    agentIdOverride?: string | null
  ): string {
    const targetAgentId = agentIdOverride !== undefined && agentIdOverride !== null
      ? agentIdOverride.trim()
      : '';
    if (targetAgentId.length > 0) {
      if (detail !== null) {
        for (let i = 0; i < detail.agents.length; i++) {
          if (detail.agents[i].agent_id === targetAgentId) {
            return (detail.agents[i].acp_agent_id ?? '').trim();
          }
        }
      }
      if (
        cleanHost === this.selectedHostId.trim() &&
        this.currentAgent !== null &&
        this.currentAgent.agent_id === targetAgentId
      ) {
        return (this.currentAgent.acp_agent_id ?? '').trim();
      }
      return '';
    }
    if (
      cleanHost === this.selectedHostId.trim() &&
      !this.isNewSessionDraft &&
      this.currentAgent !== null
    ) {
      return (this.currentAgent.acp_agent_id ?? '').trim();
    }
    return '';
  }

  public modelsForHostProvider(
    hostId: string,
    provider: string,
    agentIdOverride?: string | null,
    memoryOnly: boolean = false
  ): ProviderModelSpecDto[] {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return this.modelsForProvider(provider, memoryOnly);
    }
    const detail = this.hostDetailFor(cleanHost);
    if (detail !== null) {
      const activeAcpId = this.resolveAcpAgentIdForHost(detail, cleanHost, agentIdOverride);
      return this.resolveModelsFromHostDetail(detail, provider, activeAcpId, memoryOnly);
    }
    if (cleanHost === this.selectedHostId.trim()) {
      return this.modelsForProvider(provider, memoryOnly);
    }
    const fallback = this.fallbackCatalogForProvider(provider, memoryOnly);
    return fallback !== null ? fallback.models : [];
  }

  public refreshModelsForHostSilent(hostId: string, forceRefresh: boolean = true): void {
    const clean = hostId.trim();
    if (this.bridge === null || clean.length === 0) {
      return;
    }
    try {
      this.bridge.refreshProviderModels(clean, forceRefresh);
      this.reloadHost(clean);
    } catch (_e) {
      // Best-effort silent refresh scoped to settings target host.
    }
  }

  public refreshActiveModels(forceRefresh: boolean = true): void {
    this.refreshModelsAndQuotas(forceRefresh);
  }

  public hostDetailFor(hostId: string): HostDetailDto | null {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return null;
    }
    if (clean === this.selectedHostId && this.currentHostDetail !== null) {
      return this.currentHostDetail;
    }
    return this.fleetStore.getCachedHostDetail(clean);
  }

  public selectEffort(effort: string): void {
    this.applyProviderModelEffort(this.composerProvider, this.composerModel, effort);
  }

  public applyModelSelection(modelId: string, effort: string): void {
    this.applyProviderModelEffort(this.composerProvider, modelId, effort);
  }

  public applyProviderModelEffort(
    provider: string,
    model: string,
    effort: string,
    hostId?: string
  ): void {
    const prevProvider = this.composerProvider;
    const cleanHost = hostId !== undefined ? hostId.trim() : '';
    const resolved = this.resolveDefaultModelAndEffort(provider, model, effort, hostId);
    this.composerProvider = provider;
    this.composerModel = resolved.model;
    this.composerEffort = resolved.effort;
    let fastModeCleared = false;
    if (!this.providerModelSupportsFastMode(provider, resolved.model) && this.composerFastMode) {
      this.composerFastMode = false;
      fastModeCleared = true;
    }
    const matchesSelectedHost = cleanHost.length === 0 || cleanHost === this.selectedHostId.trim();
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      this.hasUserCustomizedDraftModel = true;
      this.draftSelectionByProvider.set(provider, resolved);
      const scopeHost = cleanHost.length > 0 ? cleanHost : this.selectedHostId.trim();
      const prefsKey = scopeHost.length > 0 ? scopeHost : '__default__';
      const nextPrefs: OrbitHostDefaultAgentPrefs = {
        provider: provider.trim(),
        model: resolved.model.trim(),
        effort: resolved.effort.trim()
      };
      this.hostDefaultPrefsByHost.set(prefsKey, nextPrefs);
      this.prefsStore.saveHostDefaultAgentPrefs(prefsKey, nextPrefs);
      this.saveDraftPrefsToDisk(nextPrefs);
      this.hostDefaultPrefsRevision += 1;
      if (matchesSelectedHost) {
        this.publishLiveComposerDraft(this.composerText, true);
      }
    }
    if (
      matchesSelectedHost &&
      this.bridge !== null &&
      this.selectedHostId.length > 0 &&
      this.selectedAgentId.length > 0 &&
      !this.isNewSessionDraft
    ) {
      this.bumpAgentConfigWriteSeq(this.selectedHostId, this.selectedAgentId);
      const modelOpt = resolved.model.trim().length > 0 ? resolved.model.trim() : null;
      const effortOpt = resolved.effort.trim().length > 0 ? resolved.effort.trim() : null;
      try {
        if (prevProvider !== provider) {
          this.bridge.switchAgentProvider(
            this.selectedHostId,
            this.selectedAgentId,
            provider,
            modelOpt,
            effortOpt,
            null
          );
        } else {
          this.bridge.setAgentConfig(
            this.selectedHostId,
            this.selectedAgentId,
            modelOpt,
            effortOpt,
            fastModeCleared ? false : null
          );
        }
      } catch (err) {
        orbitLogWarn('OrbitStore', 'applyProviderModelEffort bridge call failed', err as Object);
      }
    }
    this.triggerHapticPreset('action');
  }

  private currentModelTriggerSelection(): LocalModelTriggerSelection {
    return resolveLocalModelTriggerSelection(
      this.composerProvider,
      this.modelsForProvider(this.composerProvider, true),
      this.catalogForProvider(this.composerProvider, true),
      this.composerModel,
      this.composerEffort,
      'Default'
    );
  }

  public currentModelDisplayLabel(): string {
    return this.currentModelTriggerSelection().modelLabel;
  }

  public currentEffortDisplayLabel(): string {
    return this.currentModelTriggerSelection().effortLabel;
  }

  public currentModelPillLabel(): string {
    return this.currentModelTriggerSelection().pillLabel;
  }

  public currentModePillLabel(): string {
    return formatModeLabel(this.composerMode);
  }

  public modelsForProvider(
    provider: string,
    memoryOnly: boolean = false
  ): ProviderModelSpecDto[] {
    const activeAcpId =
      !this.isNewSessionDraft && this.currentAgent !== null
        ? (this.currentAgent.acp_agent_id ?? '')
        : '';
    return this.resolveModelsFromHostDetail(this.currentHostDetail, provider, activeAcpId, memoryOnly);
  }

  public isActiveAgentPersonalAgent(): boolean {
    if (this.isCurrentSessionPersonalAgent()) {
      return true;
    }
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0 || this.currentAgent === null) {
      return false;
    }
    return this.currentAgent.labels !== undefined && this.currentAgent.labels['orbit.role'] === 'personal_router';
  }

  /**
   * Pure in-memory Desktop-parity Fast Mode support check (ZERO FFI calls in `build()`).
   * Mirrors `apps/desktop/src/lib/model-catalog.ts:63-71`.
   */
  public providerModelSupportsFastMode(
    provider: string,
    modelId: string,
    hostIdOverride?: string
  ): boolean {
    const cleanProvider = provider.trim();
    const cleanHost = hostIdOverride !== undefined ? hostIdOverride.trim() : '';
    const models = cleanHost.length > 0
      ? this.modelsForHostProvider(cleanHost, cleanProvider, null, true)
      : this.modelsForProvider(cleanProvider, true);
    const activeSpec = resolveActiveModelSpec(cleanProvider, models, modelId);
    return modelSupportsFastMode(cleanProvider, activeSpec);
  }

  public currentModelSupportsFastMode(): boolean {
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return false;
    }
    return this.providerModelSupportsFastMode(this.composerProvider, this.composerModel);
  }

  public isActiveAgentForegroundRunning(): boolean {
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      return false;
    }
    const agent = this.currentAgent ?? this.stageStore.activeSession?.agent ?? null;
    if (agent !== null) {
      return isAgentCardForegroundRunning(agent);
    }
    if (this.stageStore.activeTurnKey.length > 0) {
      return !this.isActiveAgentAwaitingPermission();
    }
    const turns = this.stageTurns;
    for (let i = 0; i < turns.length; i++) {
      if (turns[i].hasActiveItem) {
        return !this.isActiveAgentAwaitingPermission();
      }
    }
    return false;
  }

  public canForkCurrentSessionInWorktree(): boolean {
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      return false;
    }
    const agent = this.currentAgent ?? this.stageStore.activeSession?.agent ?? null;
    const detail = this.currentHostDetail;
    let activeWs: WorkspaceDto | null = null;
    if (detail !== null && agent !== null && agent.workspace_id.length > 0) {
      for (let i = 0; i < detail.workspaces.length; i++) {
        if (detail.workspaces[i].workspace_id === agent.workspace_id) {
          activeWs = detail.workspaces[i];
          break;
        }
      }
    }
    if (
      activeWs !== null &&
      ((activeWs.git_branch !== null && activeWs.git_branch.trim().length > 0) ||
        activeWs.is_worktree === true)
    ) {
      return true;
    }
    const targetCwd =
      activeWs !== null && activeWs.cwd.trim().length > 0
        ? activeWs.cwd
        : (agent !== null && agent.cwd.trim().length > 0 ? agent.cwd : this.activeCwd);
    if (this.resolveWorkspaceBranch(targetCwd).length > 0) {
      return true;
    }
    if (detail !== null && targetCwd.trim().length > 0) {
      for (let i = 0; i < detail.discovered_projects.length; i++) {
        const dp = detail.discovered_projects[i];
        if (dp.is_git_repo && cwdPathsEquivalent(dp.path, targetCwd)) {
          return true;
        }
      }
    }
    const sidebar = this.fleetStore.sidebarView;
    if (sidebar !== null) {
      for (let i = 0; i < sidebar.projects.length; i++) {
        const proj = sidebar.projects[i];
        if (
          proj.host_id !== this.selectedHostId ||
          proj.git_branch === null ||
          proj.git_branch.trim().length === 0
        ) {
          continue;
        }
        for (let j = 0; j < proj.conversations.length; j++) {
          if (proj.conversations[j].agent.agent_id === this.selectedAgentId) {
            return true;
          }
        }
      }
    }
    return false;
  }

  public isActiveAgentRunning(): boolean {
    return this.isActiveAgentForegroundRunning();
  }

  public hasComposerDraftContent(): boolean {
    return (
      this.composerText.trim().length > 0 ||
      this.activeSlashDirective.length > 0 ||
      this.stagedAttachments.length > 0 ||
      this.composerBadges.length > 0 ||
      this.quotedSnippets.length > 0
    );
  }

  private extractRecentTerminalText(): string {
    if (this.terminalRows.length === 0) {
      return '';
    }
    const lines: string[] = [];
    for (let i = 0; i < this.terminalRows.length; i++) {
      const row = this.terminalRows[i];
      let text = '';
      for (let j = 0; j < row.spans.length; j++) {
        text += row.spans[j].text;
      }
      const trimmedRight = text.replace(/\s+$/, '');
      if (trimmedRight.length > 0) {
        lines.push(trimmedRight);
      }
    }
    if (lines.length === 0) {
      return '';
    }
    const tail = lines.length > 30 ? lines.slice(lines.length - 30) : lines;
    return tail.join('\n');
  }

  private parseSlashDirectiveEnum(rawDirective: string): string | null {
    const clean = rawDirective.trim().toLowerCase().replace(/^\//, '');
    if (
      clean === 'plan' ||
      clean === 'goal' ||
      clean === 'review' ||
      clean === 'verify' ||
      clean === 'compact' ||
      clean === 'orbit' ||
      clean === 'orbit-handoff' ||
      clean === 'orbit-committee' ||
      clean === 'orbit-advisor'
    ) {
      return clean;
    }
    return null;
  }

  private parseQuoteLineNumber(lineLabel: string): number | null {
    const marker = lineLabel.lastIndexOf(':L');
    if (marker < 0) {
      return null;
    }
    const num = Number.parseInt(lineLabel.substring(marker + 2), 10);
    return Number.isFinite(num) && num > 0 ? num : null;
  }

  private buildComposeContextsAndQuotes(
    rawInput: string,
    explicitDirectiveRaw: string,
    sourceBadges: PromptBadgeDto[],
    sourceQuotes: QuotedDiffSnippet[],
    sourceAttachments: ComposerAttachmentItem[],
    sourceInlineMentions: InlineMentionRegistration[],
    outContexts: ComposerContextInputDto[],
    outQuotes: ComposerQuoteInputDto[]
  ): string | null {
    let effectiveExplicit = this.parseSlashDirectiveEnum(explicitDirectiveRaw);
    for (let i = 0; i < sourceAttachments.length; i++) {
      const att = sourceAttachments[i];
      if (att.isImage) {
        outContexts.push({ kind: 'image', path: att.path, filename: att.filename });
      } else {
        outContexts.push({ kind: 'staged_file', path: att.path, filename: att.filename });
      }
    }

    const termSnap = this.extractRecentTerminalText();
    for (let i = 0; i < sourceBadges.length; i++) {
      const b = sourceBadges[i];
      if (b.kind === 'file') {
        const cleanPath = b.label.startsWith('@') ? b.label.substring(1) : b.label;
        if (cleanPath.length > 0) {
          outContexts.push({ kind: 'workspace_file', path: cleanPath });
        }
      } else if (b.kind === 'diff') {
        outContexts.push({
          kind: 'git_diff',
          staged: false,
          label: 'Working Tree Diff',
          diff_text: null
        });
      } else if (b.kind === 'staged') {
        outContexts.push({
          kind: 'git_diff',
          staged: true,
          label: 'Staged Diff',
          diff_text: null
        });
      } else if (b.kind === 'terminal') {
        outContexts.push({
          kind: 'terminal_output',
          label: 'Terminal',
          content: termSnap
        });
      } else if (b.kind === 'command' && effectiveExplicit === null) {
        effectiveExplicit = this.parseSlashDirectiveEnum(b.label);
      }
    }

    for (let i = 0; i < sourceInlineMentions.length; i++) {
      const m = sourceInlineMentions[i];
      if (!rawInput.includes(m.token)) {
        continue;
      }
      if (m.kind === 'file' && m.path.length > 0) {
        outContexts.push({ kind: 'workspace_file', path: m.path });
      } else if (m.kind === 'git_diff') {
        outContexts.push({
          kind: 'git_diff',
          staged: m.staged,
          label: m.staged ? 'Staged Diff' : 'Working Tree Diff',
          diff_text: null
        });
      } else if (m.kind === 'terminal') {
        outContexts.push({
          kind: 'terminal_output',
          label: 'Terminal',
          content: termSnap
        });
      }
    }

    for (let i = 0; i < sourceQuotes.length; i++) {
      const snip = sourceQuotes[i];
      if (snip.kind === 'reply') {
        outContexts.push({
          kind: 'assistant_quote',
          label: snip.lineLabel,
          content: snip.content
        });
      } else if (snip.kind === 'file_quote') {
        outQuotes.push({
          path: snip.path.length > 0 ? snip.path : snip.lineLabel,
          line_number: null,
          code: snip.content
        });
      } else {
        const prefix = snip.kind === 'added' ? '+' : snip.kind === 'removed' ? '-' : ' ';
        outQuotes.push({
          path: snip.path.length > 0 ? snip.path : snip.lineLabel,
          line_number: this.parseQuoteLineNumber(snip.lineLabel),
          code: `${prefix}${snip.content}`
        });
      }
    }
    return effectiveExplicit;
  }

  private composePromptViaCore(
    rawInput: string,
    explicitDirectiveRaw: string,
    sourceBadges: PromptBadgeDto[],
    sourceQuotes: QuotedDiffSnippet[],
    sourceAttachments: ComposerAttachmentItem[],
    sourceInlineMentions: InlineMentionRegistration[]
  ): ComposedPromptWithActionsDto | null {
    if (this.bridge === null) {
      return null;
    }
    const contexts: ComposerContextInputDto[] = [];
    const quotes: ComposerQuoteInputDto[] = [];
    const effectiveExplicit = this.buildComposeContextsAndQuotes(
      rawInput,
      explicitDirectiveRaw,
      sourceBadges,
      sourceQuotes,
      sourceAttachments,
      sourceInlineMentions,
      contexts,
      quotes
    );

    const req: ComposePromptRequestDto = {
      provider: this.composerProvider,
      raw_text: rawInput,
      explicit_directive: effectiveExplicit,
      host_id: this.selectedHostId.length > 0 ? this.selectedHostId : null,
      cwd: this.activeCwd.length > 0 ? this.activeCwd : null,
      contexts: contexts,
      quotes: quotes,
      pastes: []
    };
    try {
      return JSON.parse(
        this.bridge.composePromptJson(JSON.stringify(req))
      ) as ComposedPromptWithActionsDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'composePromptJson failed', err as Object);
      return null;
    }
  }

  private normalizeCompactComposedForQueue(
    composed: ComposedPromptDto | null,
    rawFallback: string
  ): ComposedPromptDto {
    const fallbackBadges: PromptBadgeDto[] = [
      { kind: 'slash', label: '/compact', path: null }
    ];
    const finalWire =
      composed !== null && composed.wire_prompt.trim().length > 0
        ? composed.wire_prompt
        : rawFallback;
    const finalDisplay =
      composed !== null && composed.display_prompt.trim().length > 0
        ? composed.display_prompt
        : '/compact';
    const finalBadges =
      composed !== null && composed.badges.length > 0
        ? composed.badges
        : fallbackBadges;
    return {
      wire_prompt: finalWire,
      display_prompt: finalDisplay,
      badges: finalBadges,
      effective_directive:
        composed !== null && composed.effective_directive !== undefined && composed.effective_directive !== null
          ? composed.effective_directive
          : 'compact',
      is_empty: false,
      is_btw: false,
      btw_question: null,
      is_compact: true
    };
  }

  public submitSlashCompact(extraFocus: string = ''): void {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.isNewSessionDraft ||
      this.selectedAgentId.length === 0
    ) {
      this.showToast('Start an active session first to compact context', false);
      return;
    }
    const cleanFocus = extraFocus.trim();
    const provider = this.currentAgent !== null ? this.currentAgent.provider : this.composerProvider;
    const rawCompact = cleanFocus.length > 0 ? `/compact ${cleanFocus}` : '/compact';
    if (this.isActiveAgentAwaitingPermission() || this.isActiveAgentRunning()) {
      // Directly persist the composed `/compact` prompt into the queue WITHOUT re-entering
      // `submitComposerWithBehavior` / `enqueueCurrentDraft` (prevents P0-B infinite recursion).
      let compactComposed: ComposedPromptDto | null = null;
      const compactReq: ComposePromptRequestDto = {
        provider: provider,
        raw_text: cleanFocus,
        explicit_directive: 'compact',
        host_id: this.selectedHostId,
        cwd: this.activeCwd.length > 0 ? this.activeCwd : null,
        contexts: [],
        quotes: [],
        pastes: []
      };
      try {
        compactComposed = JSON.parse(
          this.bridge.composePromptJson(JSON.stringify(compactReq))
        ) as ComposedPromptDto;
      } catch (_err) {
        compactComposed = null;
      }
      const queuePayload = this.normalizeCompactComposedForQueue(compactComposed, rawCompact);
      this.enqueueComposedPromptItem(queuePayload, rawCompact, false, false);
      return;
    }
    if (cleanFocus.length === 0) {
      void this.compactActiveAgentContext(this.selectedHostId, this.selectedAgentId);
      return;
    }
    const detailForCompact = this.hostDetailFor(this.selectedHostId);
    if (detailForCompact !== null && detailForCompact.host.supports_command_kernel_v2 === true) {
      const compactReq: Record<string, Object | null> = {
        'host_id': this.selectedHostId,
        'agent_id': this.selectedAgentId,
        'focus': cleanFocus,
        'follow_up_prompt': null
      };
      void this.bridge.compactAgentContextV2Json(JSON.stringify(compactReq)).then((): void => {
        this.reloadStage();
        this.triggerHapticPreset('success');
      }).catch((err: Object): void => {
        this.showToast((err as Error).message || 'Failed to compact context', true);
      });
      return;
    }
    const req: ComposePromptRequestDto = {
      provider: provider,
      raw_text: cleanFocus,
      explicit_directive: 'compact',
      host_id: this.selectedHostId,
      cwd: this.activeCwd.length > 0 ? this.activeCwd : null,
      contexts: [],
      quotes: [],
      pastes: []
    };
    try {
      const composed = JSON.parse(this.bridge.composePromptJson(JSON.stringify(req))) as ComposedPromptDto;
      const badgesJson = composed.badges.length > 0 ? JSON.stringify(composed.badges) : null;
      const targetHostId = this.selectedHostId;
      const targetAgentId = this.selectedAgentId;
      Promise.resolve(
        this.bridge.sendPromptWithMeta(
          targetHostId,
          targetAgentId,
          composed.wire_prompt,
          composed.display_prompt,
          badgesJson
        )
      ).then((): void => {
        if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
          this.reloadStage();
        }
        this.triggerHapticPreset('success');
      }).catch((err: Object): void => {
        this.showToast((err as Error).message || 'Failed to compact context', true);
      });
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  private enqueueComposedPromptItem(
    composed: ComposedPromptDto,
    rawInput: string,
    clearActiveDraft: boolean,
    discardDraftAttachments: boolean = false,
    commandInvocationJson: string | null = null
  ): void {
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const copiedBadges: PromptBadgeDto[] = [];
    for (let i = 0; i < composed.badges.length; i++) {
      copiedBadges.push(composed.badges[i]);
    }
    const copiedQuotes: QuotedDiffSnippet[] = [];
    const copiedAttachments: ComposerAttachmentItem[] = [];
    const copiedMentions: InlineMentionRegistration[] = [];
    if (clearActiveDraft && !discardDraftAttachments) {
      for (let i = 0; i < this.quotedSnippets.length; i++) {
        copiedQuotes.push(this.quotedSnippets[i]);
      }
      for (let i = 0; i < this.stagedAttachments.length; i++) {
        copiedAttachments.push(this.stagedAttachments[i]);
      }
      for (let i = 0; i < this.inlineMentions.length; i++) {
        copiedMentions.push(this.inlineMentions[i]);
      }
    }

    const key = this.agentQueueKey(targetHostId, targetAgentId);
    const existing = this.queuedPromptsByAgent.get(key);
    const nextList: QueuedPromptItem[] = [];
    if (existing !== undefined) {
      for (let i = 0; i < existing.length; i++) {
        nextList.push(existing[i]);
      }
    }
    const nowMs = Date.now();
    const queueId = this.nextUniqueQueueId(nowMs);
    const item: QueuedPromptItem = {
      id: queueId,
      messageId: `u_q_${queueId}`,
      hostKey: key,
      rawText: rawInput,
      displayPrompt: composed.display_prompt,
      wirePrompt: composed.wire_prompt,
      badgesJson: copiedBadges.length > 0 ? JSON.stringify(copiedBadges) : null,
      badges: copiedBadges,
      quotedSnippets: copiedQuotes,
      stagedAttachments: copiedAttachments,
      inlineMentions: copiedMentions,
      commandInvocationJson: commandInvocationJson,
      createdAtMs: nowMs
    };
    nextList.push(item);
    this.queuedPromptsByAgent.set(key, nextList);
    if (this.selectedHostSupportsServerQueue() && this.bridge !== null) {
      const flightKey = `${key}::${item.id}`;
      this.serverQueueSyncStateByKey.set(flightKey, 'pending_server_confirm');
      this.fleetStore.bumpHostDetailGeneration(targetHostId);
      try {
        this.bridge.enqueuePrompt(
          targetHostId,
          targetAgentId,
          item.wirePrompt,
          item.displayPrompt,
          item.badgesJson,
          item.id,
          item.commandInvocationJson ?? null
        );
      } catch (_err) {
        // Explicit retryable failure state: NEVER deleted or unlinked on unrelated HostDetail
        // snapshots or `latest_seq` advances (R4-06).
        this.serverQueueSyncStateByKey.set(flightKey, 'failed_retryable');
      }
    }
    this.syncActiveQueuedPrompts();

    if (clearActiveDraft) {
      const discardedAttachments: ComposerAttachmentItem[] = discardDraftAttachments
        ? this.stagedAttachments.slice()
        : [];
      this.bumpAttachmentGenerationOnDraftClear();
      this.composerStore.clearActiveDraft(true);
      this.publishLiveComposerDraft('', true);
      this.composerHasVoiceOrigin = false;
      this.composerBadges = [];
      this.stagedAttachments = [];
      this.inlineMentions = [];
      this.quotedSnippets = [];
      // Clear active draft & sync its scope snapshot BEFORE checking attachment references so
      // `/compact` enqueue with discarded draft images releases the last reference and unlinks
      // the temporary PNG immediately (R8-04).
      this.saveActiveDraftExtrasToScopeKey(this.currentComposerDraftExtrasScopeKey());
      if (discardedAttachments.length > 0) {
        this.cleanupStagedAttachmentTempPreviews(discardedAttachments);
      }
    }
    this.showToast('Queued next prompt', false);
    this.triggerHapticPreset('action');

    // On legacy non-server-queue hosts, if an idle agent queued via voice (P1-6), drain immediately.
    if (
      !this.selectedHostSupportsServerQueue() &&
      this.currentAgent !== null &&
      !this.isActiveAgentRunning() &&
      !this.isActiveAgentAwaitingPermission()
    ) {
      this.drainQueuedPromptsForAgentIfIdle(targetHostId, this.currentAgent);
    }
  }

  private resolveSlashInputPlanForCurrentDraft(
    rawInput: string
  ): Record<string, Object | null> | null {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return null;
    }
    const trimmedForKernel = rawInput.trim();
    const hasSlashPrefix = this.activeSlashDirective.trim().length > 0 || trimmedForKernel.startsWith('/');
    if (!hasSlashPrefix) {
      return null;
    }
    const detail = this.hostDetailFor(this.selectedHostId);
    const supportsV2 = detail !== null && detail.host.supports_command_kernel_v2 === true;
    const managedSkills: Object[] = detail !== null && detail.managed_skills !== undefined
      ? (detail.managed_skills as Object[])
      : [];
    const kernelContexts: ComposerContextInputDto[] = [];
    const kernelQuotes: ComposerQuoteInputDto[] = [];
    this.buildComposeContextsAndQuotes(
      rawInput,
      this.activeSlashDirective,
      this.composerBadges,
      this.quotedSnippets,
      this.stagedAttachments,
      this.inlineMentions,
      kernelContexts,
      kernelQuotes
    );
    const slashRaw = this.activeSlashDirective.trim().length > 0
      ? (trimmedForKernel.length > 0 ? `${this.activeSlashDirective.trim()} ${rawInput}` : this.activeSlashDirective.trim())
      : rawInput;
    try {
      const isDraftSession = this.isNewSessionDraft || this.selectedAgentId.length === 0;
      const activeAgentId = isDraftSession ? null : this.selectedAgentId;
      const activeAgent = activeAgentId !== null && detail !== null
        ? detail.agents.find((ag: AgentCardDto): boolean => ag.agent_id === activeAgentId) ?? null
        : null;
      const resolveReq: Record<string, Object | null> = {
        'host_id': this.selectedHostId,
        'cwd': this.activeCwd.length > 0 ? this.activeCwd : null,
        'agent_id': activeAgentId,
        'acp_agent_id': activeAgent !== null && activeAgent.acp_agent_id !== undefined ? activeAgent.acp_agent_id : null,
        'raw_text': slashRaw,
        'contexts': kernelContexts as Object,
        'quotes': kernelQuotes as Object,
        'pastes': [] as Object,
        'platform': 'harmony',
        'is_draft_session': this.isNewSessionDraft || this.selectedAgentId.length === 0,
        'is_from_human': true,
        'provider': this.composerProvider,
        'active_mode': normalizeModeSlug(this.composerMode),
        'fast_mode_enabled': this.composerFastMode,
        'supports_command_kernel_v2': supportsV2,
        'managed_skills': managedSkills
      };
      return JSON.parse(
        this.bridge.resolveSlashInputJson(JSON.stringify(resolveReq))
      ) as Record<string, Object | null>;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resolveSlashInputJson fallback', err as Object);
      return null;
    }
  }

  private handleLocalSlashPlanFromKernel(
    plan: Record<string, Object | null>,
    supportsV2: boolean,
    isBusyTurn: boolean,
    rawInput: string
  ): boolean {
    const planKind = (plan['kind'] as string | null) ?? 'not_slash';
    if (planKind === 'send_prompt' || planKind === 'not_slash') {
      return false;
    }
    if (planKind === 'error') {
      this.showToast(((plan['error_message'] as string | null) ?? 'Invalid command'), true);
      return true;
    }
    if (planKind === 'set_mode') {
      const targetMode = (plan['target_mode'] as string | null) ?? null;
      this.composerText = '';
      this.activeSlashDirective = '';
      if (targetMode !== null && targetMode.length > 0) {
        this.setSessionMode(targetMode);
        this.showToast(`Mode: ${targetMode}`, false);
      } else {
        this.showHostSettingsSheet = true;
      }
      return true;
    }
    if (planKind === 'set_model') {
      const targetModel = ((plan['target_model'] as string | null) ?? '').trim();
      this.composerText = '';
      this.activeSlashDirective = '';
      if (targetModel.length > 0) {
        this.setComposerModel(targetModel);
        this.showToast(`Model: ${targetModel}`, false);
      } else {
        this.showHostSettingsSheet = true;
      }
      return true;
    }
    if (planKind === 'set_effort') {
      const targetEffort = ((plan['target_effort'] as string | null) ?? '').trim();
      this.composerText = '';
      this.activeSlashDirective = '';
      if (targetEffort.length > 0) {
        this.setComposerEffort(targetEffort);
        this.showToast(`Effort: ${targetEffort}`, false);
      } else {
        this.showHostSettingsSheet = true;
      }
      return true;
    }
    if (planKind === 'set_fast_mode') {
      this.composerText = '';
      this.activeSlashDirective = '';
      const en = plan['fast_mode_enabled'] as boolean | null;
      this.applyFastModeSlashAction(en === true ? 'enable' : en === false ? 'disable' : 'toggle');
      return true;
    }
    if (planKind === 'ask_btw') {
      const q = ((plan['argument_text'] as string | null) ?? '').trim();
      this.composerText = '';
      this.activeSlashDirective = '';
      this.composerHasVoiceOrigin = false;
      this.submitBtwFromComposer(q);
      return true;
    }
    if (planKind === 'fork') {
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.showToastResource($r('app.string.slash_unsupported_toast', '/fork'), false);
        return true;
      }
      this.composerText = '';
      this.activeSlashDirective = '';
      void this.forkCurrentSessionAtSeq(
        null,
        (plan['fork_worktree'] as boolean | null) === true,
        (plan['fork_branch'] as string | null) ?? null,
        (plan['follow_up_prompt'] as string | null) ?? null
      );
      return true;
    }
    if (planKind === 'copy_last_reply') {
      this.composerText = '';
      this.activeSlashDirective = '';
      const lastReply = this.getLastAssistantReplyText();
      if (lastReply.length > 0) {
        this.copyToClipboard(lastReply, $r('app.string.slash_copied_toast'));
      } else {
        this.showToastResource($r('app.string.toast_clipboard_empty'), false);
      }
      return true;
    }
    if (planKind === 'new_session') {
      this.composerText = '';
      this.activeSlashDirective = '';
      this.startNewSessionDraft();
      return true;
    }
    if (planKind === 'rewind') {
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.showToast('Start an active session first to rewind', false);
        return true;
      }
      const activeSess = this.stageStore.getSession(this.selectedHostId, this.selectedAgentId);
      const turns = activeSess !== null ? activeSess.turns : [];
      if (turns.length === 0) {
        this.showToast('No completed turns available to rewind', false);
        return true;
      }
      this.composerText = '';
      this.activeSlashDirective = '';
      const rawSteps = (plan['rewind_steps'] as number | null) ?? 1;
      const clampedSteps = Math.max(1, Math.min(turns.length, Math.floor(rawSteps)));
      const anchor = turns[Math.max(0, turns.length - clampedSteps)].anchorSeq;
      void this.rewindAgent(anchor, true);
      return true;
    }
    if (planKind === 'compact') {
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.showToast('Start an active session first to compact context', false);
        return true;
      }
      const focusOpt = (plan['focus'] as string | null) ?? null;
      const followOpt = (plan['follow_up_prompt'] as string | null) ?? null;
      if (isBusyTurn) {
        const cleanFocus = focusOpt !== null ? focusOpt.trim() : '';
        const provider = this.currentAgent !== null ? this.currentAgent.provider : this.composerProvider;
        const rawCompact = cleanFocus.length > 0 ? `/compact ${cleanFocus}` : '/compact';
        let compactComposed: ComposedPromptDto | null = null;
        if (this.bridge !== null) {
          const compactReq: ComposePromptRequestDto = {
            provider: provider,
            raw_text: cleanFocus,
            explicit_directive: 'compact',
            host_id: this.selectedHostId,
            cwd: this.activeCwd.length > 0 ? this.activeCwd : null,
            contexts: [],
            quotes: [],
            pastes: []
          };
          try {
            compactComposed = JSON.parse(
              this.bridge.composePromptJson(JSON.stringify(compactReq))
            ) as ComposedPromptDto;
          } catch (_err) {
            compactComposed = null;
          }
        }
        const queuePayload = this.normalizeCompactComposedForQueue(
          compactComposed,
          rawInput.trim().length > 0 ? rawInput.trim() : rawCompact
        );
        this.enqueueComposedPromptItem(queuePayload, rawCompact, true, true, null);
        if (followOpt !== null && followOpt.trim().length > 0) {
          const followText = followOpt.trim();
          const emptyBadges: PromptBadgeDto[] = [];
          const followPayload: ComposedPromptDto = {
            wire_prompt: followText,
            display_prompt: followText,
            badges: emptyBadges,
            effective_directive: null,
            is_compact: false,
            is_btw: false,
            btw_question: null,
            is_empty: false
          };
          this.enqueueComposedPromptItem(followPayload, followText, false, false, null);
        }
        return true;
      }
      if (supportsV2 || (focusOpt === null && followOpt === null)) {
        this.composerText = '';
        this.activeSlashDirective = '';
        if (this.bridge !== null) {
          const cReq: Record<string, Object | null> = {
            'host_id': this.selectedHostId,
            'agent_id': this.selectedAgentId,
            'focus': focusOpt,
            'follow_up_prompt': followOpt
          };
          void this.bridge.compactAgentContextV2Json(JSON.stringify(cReq)).then((): void => {
            this.reloadStage();
            this.triggerHapticPreset('success');
          }).catch((err: Object): void => {
            this.showToast((err as Error).message || 'Failed to compact context', true);
          });
        }
        return true;
      }
      return false;
    }
    if (planKind === 'loop_action') {
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.showToast('Start an active session first to schedule /loop', false);
        return true;
      }
      const sub = (plan['subaction'] as string | null) ?? 'create';
      const cronExpr = (plan['cron_expr'] as string | null) ?? null;
      const loopPrompt = (plan['loop_prompt'] as string | null) ?? null;
      this.composerText = '';
      this.activeSlashDirective = '';
      if (sub === 'create' && cronExpr !== null && loopPrompt !== null && this.bridge !== null) {
        const label = ((plan['interval_label'] as string | null) ?? cronExpr);
        const schedPayload: Record<string, Object | null> = {
          'host_id': this.selectedHostId,
          'name': `Loop (${label})`,
          'cron_expr': cronExpr,
          'prompt': loopPrompt,
          'existing_agent_id': this.selectedAgentId,
          'max_runs': (plan['max_runs'] as number | null) ?? null
        };
        this.bridge.createScheduleJson(JSON.stringify(schedPayload));
        this.reloadHost(this.selectedHostId);
        this.showToast(`Started loop (${label})`, false);
      } else if (sub === 'list') {
        this.showAutomationsSheet = true;
      } else {
        let matchedCount = 0;
        for (let i = 0; i < this.schedules.length; i++) {
          const sc = this.schedules[i];
          if (sc.target.type === 'existing_agent' && sc.target.agent_id === this.selectedAgentId) {
            matchedCount += 1;
            if (sub === 'pause') {
              this.pauseSchedule(sc.schedule_id);
            } else if (sub === 'resume') {
              this.resumeSchedule(sc.schedule_id);
            } else if (sub === 'stop') {
              this.deleteSchedule(sc.schedule_id);
            }
          }
        }
        if (matchedCount === 0) {
          this.showToast('No active loop on this session', false);
        }
      }
      return true;
    }
    if (planKind === 'monitor_action') {
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        this.showToast('Start an active session first to arm /monitor', false);
        return true;
      }
      const sub = (plan['subaction'] as string | null) ?? 'create';
      const dur = (plan['duration_secs'] as number | null) ?? null;
      const note = (plan['monitor_note'] as string | null) ?? null;
      this.composerText = '';
      this.activeSlashDirective = '';
      if (sub === 'create' && dur !== null && note !== null) {
        void this.createConditionalTimer(dur, note, 'never');
      } else {
        let canceledAny = false;
        for (let i = 0; i < this.conditionalTimers.length; i++) {
          const tm = this.conditionalTimers[i];
          if (tm.agent_id === this.selectedAgentId && tm.state === 'armed') {
            canceledAny = true;
            void this.cancelConditionalTimer(tm.timer_id);
          }
        }
        if (!canceledAny) {
          this.showToast('No armed monitor on this session', false);
        }
      }
      return true;
    }
    if (planKind === 'open_panel') {
      const panel = (plan['panel'] as string | null) ?? 'settings';
      this.composerText = '';
      this.activeSlashDirective = '';
      if (panel === 'diff') {
        this.toggleTopBarGitDiff();
      } else if (panel === 'terminal') {
        this.showPtySheet = !this.showPtySheet;
      } else if (panel === 'export') {
        if (!this.isNewSessionDraft && this.selectedAgentId.length > 0) {
          this.openExportTranscriptSheet();
        }
      } else if (panel === 'schedule' || panel === 'arena') {
        this.showAutomationsSheet = true;
      } else {
        this.showHostSettingsSheet = true;
      }
      return true;
    }
    if (planKind === 'open_goal_panel') {
      this.composerText = '';
      this.activeSlashDirective = '';
      let activeGoal: GoalRunRecordDto | null = null;
      for (let i = 0; i < this.goalRuns.length; i++) {
        const g = this.goalRuns[i];
        if (
          g.agent_id === this.selectedAgentId &&
          (g.status === 'running' || g.status === 'paused' || g.status === 'verifying')
        ) {
          activeGoal = g;
          break;
        }
      }
      const sub = (plan['subaction'] as string | null) ?? 'status';
      if (activeGoal !== null) {
        if (sub === 'stop') {
          void this.controlGoalRun(activeGoal.goal_id, 'cancel');
        } else if (sub === 'pause') {
          void this.controlGoalRun(activeGoal.goal_id, 'pause');
        } else if (sub === 'resume') {
          void this.controlGoalRun(activeGoal.goal_id, 'resume');
        } else {
          this.showAutomationsSheet = true;
        }
      } else {
        this.showToast('No active goal on this session', false);
      }
      return true;
    }
    this.composerText = '';
    this.activeSlashDirective = '';
    return true;
  }

  public enqueueCurrentDraft(): void {
    const rawInput = this.composerText.trim();
    if (!this.hasComposerDraftContent()) {
      return;
    }
    const detail = this.hostDetailFor(this.selectedHostId);
    const supportsV2 = detail !== null && detail.host.supports_command_kernel_v2 === true;
    const plan = this.resolveSlashInputPlanForCurrentDraft(rawInput);
    if (plan !== null && this.handleLocalSlashPlanFromKernel(plan, supportsV2, true, rawInput)) {
      return;
    }
    let resolvedCommandInvocationJson: string | null = null;
    let composedFromPlan: ComposedPromptWithActionsDto | null = null;
    if (plan !== null && ((plan['kind'] as string | null) ?? '') === 'send_prompt') {
      const invObj = (plan['command_invocation'] as Object | null) ?? null;
      resolvedCommandInvocationJson = supportsV2 && invObj !== null ? JSON.stringify(invObj) : null;
      const wireFromPlan = (plan['wire_prompt'] as string | null) ?? '';
      const displayFromPlan = (plan['display_prompt'] as string | null) ?? '';
      const badgesFromPlan = (plan['badges'] as PromptBadgeDto[] | null) ?? [];
      composedFromPlan = {
        wire_prompt: wireFromPlan,
        display_prompt: displayFromPlan,
        badges: badgesFromPlan,
        effective_directive: this.parseSlashDirectiveEnum(
          ((plan['leading_command'] as string | null) ?? this.activeSlashDirective)
        ),
        is_empty:
          wireFromPlan.trim().length === 0 &&
          displayFromPlan.trim().length === 0 &&
          badgesFromPlan.length === 0 &&
          resolvedCommandInvocationJson === null,
        is_btw: false,
        btw_question: null,
        is_compact: false
      };
    }
    const composed = composedFromPlan !== null
      ? composedFromPlan
      : this.composePromptViaCore(
          rawInput,
          this.activeSlashDirective,
          this.composerBadges,
          this.quotedSnippets,
          this.stagedAttachments,
          this.inlineMentions
        );
    if (composed === null || composed.is_empty) {
      return;
    }
    if (this.tryHandleLocalComposedSlashAction(composed)) {
      return;
    }
    if (composed.is_btw) {
      const q = (composed.btw_question ?? '').trim();
      this.composerText = '';
      this.activeSlashDirective = '';
      if (q.length > 0) {
        this.askSideQuestion(q);
      } else {
        this.openSideQuestionSheet();
      }
      return;
    }
    if (composed.is_compact) {
      // Forward the already-composed DTO directly into the queue without re-composing or
      // double-stripping leading `/compact` from legitimate focus like `/compact syntax` (R3-02).
      const queuePayload = this.normalizeCompactComposedForQueue(composed, rawInput);
      this.enqueueComposedPromptItem(queuePayload, rawInput, true, true, null);
      return;
    }
    this.enqueueComposedPromptItem(composed, rawInput, true, false, resolvedCommandInvocationJson);
  }

  public async removeQueuedPrompt(itemId: string): Promise<void> {
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const key = this.agentQueueKey(targetHostId, targetAgentId);
    const flightKey = `${key}::${itemId}`;
    // Mutual exclusion across Edit / Remove / Send / Steer on the same `queue_id` (R7-05).
    if (this.isQueueItemOpInFlight(flightKey)) {
      return;
    }
    const syncState = this.serverQueueSyncStateByKey.get(flightKey);
    if (
      this.hostSupportsServerQueueById(targetHostId) &&
      this.bridge !== null &&
      syncState !== 'failed_retryable'
    ) {
      this.markQueueItemRemoveInFlight(flightKey);
      // Confirm bridge / daemon removal BEFORE removing local entry or unlinking PNG previews (R3-06).
      try {
        await this.bridge.removeQueuedPrompt(targetHostId, targetAgentId, itemId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'removeQueuedPrompt failed', err as Object);
        this.showToast((err as Error).message || 'Failed to remove queued prompt', true);
        return;
      } finally {
        this.clearQueueItemRemoveInFlight(flightKey);
      }
      this.fleetStore.bumpHostDetailGeneration(targetHostId);
    }
    this.serverQueueSyncStateByKey.delete(flightKey);
    const existing = this.queuedPromptsByAgent.get(key);
    let removedItem: QueuedPromptItem | null = null;
    if (existing !== undefined) {
      const nextList: QueuedPromptItem[] = [];
      for (let i = 0; i < existing.length; i++) {
        if (existing[i].id !== itemId) {
          nextList.push(existing[i]);
        } else {
          removedItem = existing[i];
        }
      }
      if (nextList.length > 0) {
        this.queuedPromptsByAgent.set(key, nextList);
      } else {
        this.queuedPromptsByAgent.delete(key);
      }
    }
    if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
      this.syncActiveQueuedPrompts();
    }
    if (removedItem !== null) {
      this.cleanupStagedAttachmentTempPreviews(removedItem.stagedAttachments);
    }
    this.syncActiveQueuedPrompts();
    this.triggerHapticPreset('selection');
  }

  public async editQueuedPrompt(itemId: string): Promise<void> {
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const key = this.agentQueueKey(targetHostId, targetAgentId);
    const flightKey = `${key}::${itemId}`;
    // Mutual exclusion: block Edit while Steer / Send / Remove is in flight for the same item so
    // an in-flight Steer Ack can never race with draft ownership handoff (R7-05).
    if (this.isQueueItemOpInFlight(flightKey)) {
      return;
    }
    const syncState = this.serverQueueSyncStateByKey.get(flightKey);
    let target: QueuedPromptItem | null = null;
    for (let i = 0; i < this.activeQueuedPrompts.length; i++) {
      if (this.activeQueuedPrompts[i].id === itemId) {
        target = this.activeQueuedPrompts[i];
        break;
      }
    }
    if (target === null) {
      return;
    }
    if (
      this.hostSupportsServerQueueById(targetHostId) &&
      this.bridge !== null &&
      syncState !== 'failed_retryable'
    ) {
      this.markQueueItemRemoveInFlight(flightKey);
      try {
        await this.bridge.removeQueuedPrompt(targetHostId, targetAgentId, itemId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'editQueuedPrompt remove failed', err as Object);
        this.showToast((err as Error).message || 'Failed to edit queued prompt', true);
        return;
      } finally {
        this.clearQueueItemRemoveInFlight(flightKey);
      }
      this.fleetStore.bumpHostDetailGeneration(targetHostId);
    }
    this.serverQueueSyncStateByKey.delete(flightKey);
    const existing = this.queuedPromptsByAgent.get(key);
    if (existing !== undefined) {
      const nextList: QueuedPromptItem[] = [];
      for (let i = 0; i < existing.length; i++) {
        if (existing[i].id !== itemId) {
          nextList.push(existing[i]);
        }
      }
      if (nextList.length > 0) {
        this.queuedPromptsByAgent.set(key, nextList);
      } else {
        this.queuedPromptsByAgent.delete(key);
      }
    }
    // Unconditionally hand off text, badges, quotes, mentions, and staged attachments (with live
    // PNG preview ownership) back to the captured origin scope `(targetHostId, targetAgentId)`,
    // even if the user switched sessions while awaiting removal Ack (R4-07).
    this.restoreContentIntoDraftScope(
      targetHostId,
      targetAgentId,
      target.rawText,
      '',
      target.badges,
      target.quotedSnippets,
      target.stagedAttachments,
      target.inlineMentions,
      '',
      false
    );
    if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
      this.syncActiveQueuedPrompts();
      this.triggerHapticPreset('selection');
    }
  }

  public async sendQueuedPromptNow(itemId: string): Promise<void> {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0
    ) {
      return;
    }
    if (this.isActiveAgentAwaitingPermission()) {
      this.showToast('Resolve pending approval before sending queued prompt', false);
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const key = this.agentQueueKey(targetHostId, targetAgentId);
    const flightKey = `${key}::${itemId}`;
    // Mutual exclusion across Edit / Remove / Send / Steer on the same `queue_id` (R7-05).
    if (this.isQueueItemOpInFlight(flightKey)) {
      return;
    }
    const syncState = this.serverQueueSyncStateByKey.get(flightKey);
    if (this.hostSupportsServerQueueById(targetHostId) && syncState !== 'failed_retryable') {
      if (!this.hostSupportsSafeQueueFlushById(targetHostId)) {
        this.showToast('Upgrade host daemon to send queued prompts safely', false);
        return;
      }
      this.markQueueItemFlushInFlight(flightKey);
      try {
        // Await daemon `request_id`-matched Ack before clearing pending mirror or attachments (P1-5).
        await this.bridge.flushQueuedPromptNow(targetHostId, targetAgentId, itemId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'sendQueuedPromptNow flush failed', err as Object);
        this.showToast((err as Error).message || 'Could not send queued prompt', true);
        return;
      } finally {
        this.clearQueueItemFlushInFlight(flightKey);
      }
      this.serverQueueSyncStateByKey.delete(flightKey);
      this.fleetStore.bumpHostDetailGeneration(targetHostId);
      const existingLocal = this.queuedPromptsByAgent.get(key);
      const removedAttachments: ComposerAttachmentItem[] = [];
      if (existingLocal !== undefined) {
        const restLocal: QueuedPromptItem[] = [];
        for (let i = 0; i < existingLocal.length; i++) {
          if (existingLocal[i].id !== itemId) {
            restLocal.push(existingLocal[i]);
          } else {
            for (let aIdx = 0; aIdx < existingLocal[i].stagedAttachments.length; aIdx++) {
              removedAttachments.push(existingLocal[i].stagedAttachments[aIdx]);
            }
          }
        }
        if (restLocal.length > 0) {
          this.queuedPromptsByAgent.set(key, restLocal);
        } else {
          this.queuedPromptsByAgent.delete(key);
        }
      }
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.syncActiveQueuedPrompts();
        this.reloadStage();
      }
      if (removedAttachments.length > 0) {
        this.cleanupStagedAttachmentTempPreviews(removedAttachments);
      }
      this.syncActiveQueuedPrompts();
      this.triggerHapticPreset('warning');
      return;
    }
    const existing = this.queuedPromptsByAgent.get(key);
    if (existing === undefined) {
      return;
    }
    let target: QueuedPromptItem | null = null;
    for (let i = 0; i < existing.length; i++) {
      if (existing[i].id === itemId && target === null) {
        target = existing[i];
      }
    }
    if (target === null) {
      return;
    }
    const stableMessageId = this.resolveStableQueueMessageId(target);
    this.markQueueItemFlushInFlight(flightKey);
    try {
      if (!this.hasConfirmedAuthoritativePromptMessageId(targetHostId, targetAgentId, stableMessageId)) {
        if (!this.hostSupportsServerQueueById(targetHostId) && this.isActiveAgentRunning()) {
          this.bridge.interruptAgent(targetHostId, targetAgentId);
        }
        if (
          target.commandInvocationJson !== undefined &&
          target.commandInvocationJson !== null &&
          target.commandInvocationJson.length > 0
        ) {
          const parsedInv = JSON.parse(target.commandInvocationJson) as Object;
          const flushReq: SendPromptWithBehaviorRequestDto = {
            host_id: targetHostId,
            agent_id: targetAgentId,
            prompt: target.wirePrompt,
            display_prompt: target.displayPrompt,
            badges_json: target.badgesJson,
            behavior: 'queue',
            message_id: stableMessageId,
            command_invocation: parsedInv
          };
          await this.bridge.sendPromptWithBehaviorJson(JSON.stringify(flushReq));
        } else {
          await this.bridge.sendPromptWithMeta(
            targetHostId,
            targetAgentId,
            target.wirePrompt,
            target.displayPrompt,
            target.badgesJson,
            stableMessageId
          );
        }
      }
    } catch (e) {
      this.showToast((e as Error).message || 'Failed to send queued prompt', true);
      return;
    } finally {
      this.clearQueueItemFlushInFlight(flightKey);
    }
    this.serverQueueSyncStateByKey.delete(flightKey);
    const latest = this.queuedPromptsByAgent.get(key);
    let removedFromMirror = false;
    if (latest !== undefined) {
      const nextList: QueuedPromptItem[] = [];
      for (let i = 0; i < latest.length; i++) {
        if (latest[i].id !== itemId) {
          nextList.push(latest[i]);
        } else {
          removedFromMirror = true;
        }
      }
      if (nextList.length > 0) {
        this.queuedPromptsByAgent.set(key, nextList);
      } else {
        this.queuedPromptsByAgent.delete(key);
      }
    }
    if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
      this.syncActiveQueuedPrompts();
      this.reloadStage();
    }
    if (removedFromMirror) {
      this.cleanupStagedAttachmentTempPreviews(target.stagedAttachments);
    }
    this.triggerHapticPreset('success');
  }

  public submitComposerPrompt(overridePrompt?: string, isVoice: boolean = false): void {
    const effectiveVoice = isVoice || (overridePrompt === undefined && this.composerHasVoiceOrigin);
    this.submitComposerWithBehavior(this.activeTurnSendBehavior, overridePrompt, effectiveVoice);
  }

  private dispatchIdlePrompt(overridePrompt?: string): void {
    const rawInput = (overridePrompt !== undefined ? overridePrompt : this.composerText).trim();
    if (overridePrompt === undefined && !this.hasComposerDraftContent()) {
      return;
    }
    if (overridePrompt !== undefined && rawInput.length === 0) {
      return;
    }
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    const detailForIdle = this.hostDetailFor(this.selectedHostId);
    const supportsV2 = detailForIdle !== null && detailForIdle.host.supports_command_kernel_v2 === true;
    let resolvedCommandInvocation: Object | null = null;
    let resolvedModeOverride: string | null = null;
    let composedFromPlan: ComposedPromptWithActionsDto | null = null;
    if (overridePrompt === undefined) {
      const plan = this.resolveSlashInputPlanForCurrentDraft(rawInput);
      if (plan !== null) {
        if (this.handleLocalSlashPlanFromKernel(plan, supportsV2, false, rawInput)) {
          return;
        }
        const planKind = (plan['kind'] as string | null) ?? 'not_slash';
        if (planKind === 'send_prompt') {
          const invObj = (plan['command_invocation'] as Object | null) ?? null;
          resolvedCommandInvocation = supportsV2 ? invObj : null;
          resolvedModeOverride = (plan['effective_mode_override'] as string | null) ?? null;
          const wireFromPlan = (plan['wire_prompt'] as string | null) ?? '';
          const displayFromPlan = (plan['display_prompt'] as string | null) ?? '';
          const badgesFromPlan = (plan['badges'] as PromptBadgeDto[] | null) ?? [];
          composedFromPlan = {
            wire_prompt: wireFromPlan,
            display_prompt: displayFromPlan,
            badges: badgesFromPlan,
            effective_directive: this.parseSlashDirectiveEnum(
              ((plan['leading_command'] as string | null) ?? this.activeSlashDirective)
            ),
            is_empty:
              wireFromPlan.trim().length === 0 &&
              displayFromPlan.trim().length === 0 &&
              badgesFromPlan.length === 0 &&
              resolvedCommandInvocation === null,
            is_btw: false,
            btw_question: null,
            is_compact: false
          };
        }
      }
    }

    const composed = composedFromPlan !== null
      ? composedFromPlan
      : this.composePromptViaCore(
          rawInput,
          overridePrompt === undefined ? this.activeSlashDirective : '',
          overridePrompt === undefined ? this.composerBadges : [],
          overridePrompt === undefined ? this.quotedSnippets : [],
          overridePrompt === undefined ? this.stagedAttachments : [],
          overridePrompt === undefined ? this.inlineMentions : []
        );
    if (composed === null || composed.is_empty) {
      return;
    }
    if (overridePrompt === undefined && this.tryHandleLocalComposedSlashAction(composed)) {
      return;
    }
    if (overridePrompt === undefined && composed.is_btw) {
      const q = (composed.btw_question ?? '').trim();
      this.composerText = '';
      this.activeSlashDirective = '';
      this.composerHasVoiceOrigin = false;
      this.submitBtwFromComposer(q);
      return;
    }
    if (overridePrompt === undefined && composed.is_compact) {
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        const toClean = this.stagedAttachments.slice();
        this.bumpAttachmentGenerationOnDraftClear();
        this.composerStore.clearActiveDraft(true);
        this.publishLiveComposerDraft('', true);
        this.composerHasVoiceOrigin = false;
        this.composerBadges = [];
        this.stagedAttachments = [];
        this.inlineMentions = [];
        this.quotedSnippets = [];
        this.saveActiveDraftExtrasToScopeKey(this.currentComposerDraftExtrasScopeKey());
        this.cleanupStagedAttachmentTempPreviews(toClean);
        this.showToast('Start an active session first to compact context', false);
        return;
      }
      const targetHostId = this.selectedHostId;
      const targetAgentId = this.selectedAgentId;
      const compactSnapshot: PendingIdleDraftSnapshot = {
        hostId: targetHostId,
        agentId: targetAgentId,
        rawText: this.composerText,
        slashDirective: this.activeSlashDirective,
        badges: this.composerBadges.slice(),
        quotedSnippets: this.quotedSnippets.slice(),
        stagedAttachments: this.stagedAttachments.slice(),
        inlineMentions: this.inlineMentions.slice(),
        worktreeBranch: this.worktreeBranch
      };
      this.bumpAttachmentGenerationOnDraftClear();
      this.composerStore.clearActiveDraft(true);
      this.publishLiveComposerDraft('', true);
      this.composerHasVoiceOrigin = false;
      this.composerBadges = [];
      this.stagedAttachments = [];
      this.inlineMentions = [];
      this.quotedSnippets = [];
      this.draftExtrasByScope.delete(composerDraftScopeKey(targetHostId, targetAgentId));
      if (composed.display_prompt.trim().length === 0) {
        // Keep bare `/compact` snapshot & PNG alive until `compactActiveAgentContext` settles;
        // release PNG only when it returns true, and restore losslessly on false/rejection (R5-09).
        void this.compactActiveAgentContext(targetHostId, targetAgentId).then((ok: boolean): void => {
          if (ok) {
            this.cleanupStagedAttachmentTempPreviews(compactSnapshot.stagedAttachments);
          } else {
            this.restoreContentIntoDraftScope(
              compactSnapshot.hostId,
              compactSnapshot.agentId,
              compactSnapshot.rawText,
              compactSnapshot.slashDirective,
              compactSnapshot.badges,
              compactSnapshot.quotedSnippets,
              compactSnapshot.stagedAttachments,
              compactSnapshot.inlineMentions,
              compactSnapshot.worktreeBranch,
              true
            );
          }
        }).catch((): void => {
          this.restoreContentIntoDraftScope(
            compactSnapshot.hostId,
            compactSnapshot.agentId,
            compactSnapshot.rawText,
            compactSnapshot.slashDirective,
            compactSnapshot.badges,
            compactSnapshot.quotedSnippets,
            compactSnapshot.stagedAttachments,
            compactSnapshot.inlineMentions,
            compactSnapshot.worktreeBranch,
            true
          );
        });
        return;
      }
      const compactBadgesJson = composed.badges.length > 0 ? JSON.stringify(composed.badges) : null;
      this.outboundPromptCounter += 1;
      const compactMsgId = `u_c_${Date.now()}_${this.storeInstanceNonce}_${this.outboundPromptCounter}_${OrbitHarmonyStore.generateEntropyHex(8)}`;
      Promise.resolve(
        this.bridge.sendPromptWithMeta(
          targetHostId,
          targetAgentId,
          composed.wire_prompt,
          composed.display_prompt,
          compactBadgesJson,
          compactMsgId
        )
      ).then((): void => {
        this.cleanupStagedAttachmentTempPreviews(compactSnapshot.stagedAttachments);
        if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
          this.reloadStage();
        }
        this.triggerHapticPreset('action');
      }).catch((err: Object): void => {
        this.restoreContentIntoDraftScope(
          compactSnapshot.hostId,
          compactSnapshot.agentId,
          compactSnapshot.rawText,
          compactSnapshot.slashDirective,
          compactSnapshot.badges,
          compactSnapshot.quotedSnippets,
          compactSnapshot.stagedAttachments,
          compactSnapshot.inlineMentions,
          compactSnapshot.worktreeBranch,
          true
        );
        this.showToast((err as Error).message || 'Failed to compact context', true);
      });
      return;
    }

    const badgesJson = composed.badges.length > 0 ? JSON.stringify(composed.badges) : null;

    try {
      if (this.selectedAgentId.length > 0 && !this.isNewSessionDraft) {
        const targetHostId = this.selectedHostId;
        const targetAgentId = this.selectedAgentId;
        const pendingSnapshot: PendingIdleDraftSnapshot | null = overridePrompt === undefined
          ? {
              hostId: targetHostId,
              agentId: targetAgentId,
              rawText: this.composerText,
              slashDirective: this.activeSlashDirective,
              badges: this.composerBadges.slice(),
              quotedSnippets: this.quotedSnippets.slice(),
              stagedAttachments: this.stagedAttachments.slice(),
              inlineMentions: this.inlineMentions.slice(),
              worktreeBranch: this.worktreeBranch
            }
          : null;
        // Retain pending draft & PNG previews until daemon Ack confirms delivery; restore
        // losslessly into origin scope (prepending before any newly typed text) on failure (R4-09).
        if (pendingSnapshot !== null) {
          const scopedCwd =
            this.currentAgent !== null && this.currentAgent.cwd.trim().length > 0
              ? this.currentAgent.cwd
              : this.activeCwd;
          this.seedSentPromptImagesForTurn(
            targetHostId,
            targetAgentId,
            composed.display_prompt,
            pendingSnapshot.stagedAttachments,
            scopedCwd
          );
          this.bumpAttachmentGenerationOnDraftClear();
          this.composerStore.clearActiveDraft(true);
          this.publishLiveComposerDraftForScope(targetHostId, targetAgentId, '', true);
          this.composerHasVoiceOrigin = false;
          this.composerBadges = [];
          this.stagedAttachments = [];
          this.inlineMentions = [];
          this.quotedSnippets = [];
          this.worktreeBranch = '';
          this.draftExtrasByScope.delete(composerDraftScopeKey(targetHostId, targetAgentId));
        }
        this.outboundPromptCounter += 1;
        const stableMsgId = `u_p_${Date.now()}_${this.storeInstanceNonce}_${this.outboundPromptCounter}_${OrbitHarmonyStore.generateEntropyHex(8)}`;
        let sendPromise: Promise<void>;
        try {
          if (resolvedCommandInvocation !== null) {
            const sendReq: SendPromptWithBehaviorRequestDto = {
              host_id: targetHostId,
              agent_id: targetAgentId,
              prompt: composed.wire_prompt,
              display_prompt: composed.display_prompt,
              badges_json: badgesJson,
              behavior: 'queue',
              message_id: stableMsgId,
              command_invocation: resolvedCommandInvocation
            };
            sendPromise = Promise.resolve(
              this.bridge.sendPromptWithBehaviorJson(JSON.stringify(sendReq))
            );
          } else {
            sendPromise = Promise.resolve(
              this.bridge.sendPromptWithMeta(
                targetHostId,
                targetAgentId,
                composed.wire_prompt,
                composed.display_prompt,
                badgesJson,
                stableMsgId
              )
            );
          }
        } catch (syncErr) {
          if (pendingSnapshot !== null) {
            this.restoreContentIntoDraftScope(
              pendingSnapshot.hostId,
              pendingSnapshot.agentId,
              pendingSnapshot.rawText,
              pendingSnapshot.slashDirective,
              pendingSnapshot.badges,
              pendingSnapshot.quotedSnippets,
              pendingSnapshot.stagedAttachments,
              pendingSnapshot.inlineMentions,
              pendingSnapshot.worktreeBranch,
              true
            );
          }
          this.showToast((syncErr as Error).message || 'Failed to send prompt', true);
          return;
        }
        sendPromise.then((): void => {
          if (pendingSnapshot !== null) {
            this.cleanupStagedAttachmentTempPreviews(pendingSnapshot.stagedAttachments);
          }
          if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
            this.reloadStage();
          }
        }).catch((err: Object): void => {
          if (pendingSnapshot !== null) {
            this.restoreContentIntoDraftScope(
              pendingSnapshot.hostId,
              pendingSnapshot.agentId,
              pendingSnapshot.rawText,
              pendingSnapshot.slashDirective,
              pendingSnapshot.badges,
              pendingSnapshot.quotedSnippets,
              pendingSnapshot.stagedAttachments,
              pendingSnapshot.inlineMentions,
              pendingSnapshot.worktreeBranch,
              true
            );
          }
          this.showToast((err as Error).message || 'Failed to send prompt', true);
        });
        this.reloadStage();
        this.triggerHapticPreset('success');
        return;
      }
      const modelOpt = this.composerModel.trim().length > 0 ? this.composerModel.trim() : null;
      const effortOpt = this.composerEffort.trim().length > 0 ? this.composerEffort.trim() : null;
      const wtOpt = this.worktreeBranch.trim().length > 0
        ? this.worktreeBranch.trim()
        : (this.draftUseWorktree ? 'auto' : null);
      const createReq: CreateSessionRequestDto = {
        host_id: this.selectedHostId,
        cwd: this.activeCwd,
        extra_dirs: [],
        provider: this.composerProvider,
        acp_agent_id: null,
        model: modelOpt,
        effort: effortOpt,
        fast_mode: this.currentModelSupportsFastMode() ? this.composerFastMode : false,
        mode: !supportsV2 && resolvedModeOverride !== null && resolvedModeOverride.length > 0
          ? resolvedModeOverride
          : normalizeModeSlug(this.composerMode),
        initial_prompt: composed.wire_prompt,
        initial_display_prompt: composed.display_prompt,
        initial_badges: composed.badges,
        worktree_branch: wtOpt,
        workspace_id: null,
        handle: null,
        auto_cluster: null,
        command_invocation: supportsV2 ? resolvedCommandInvocation : null
      };
      const optId = this.bridge.createSessionJson(JSON.stringify(createReq));
      if (optId.trim().length > 0) {
        this.createdOptimisticAgentKeys.add(this.optimisticAgentKey(this.selectedHostId, optId));
      }
      const promotedWsId = this.resolveScopedWorkspaceId(this.selectedHostId, this.activeCwd, optId);
      const draftScopeKey = this.sidePanelStore.scopeKeyFor(this.selectedHostId, null);
      const targetScopeKey = this.sidePanelStore.scopeKeyFor(this.selectedHostId, optId);
      this.sidePanelStore.promoteDraftScope(this.selectedHostId, optId, this.activeCwd, promotedWsId);
      this.remapScopedSideQuestion(draftScopeKey, targetScopeKey, optId, this.activeCwd);
      if (overridePrompt === undefined) {
        const draftKey = this.currentComposerDraftExtrasScopeKey();
        const toClean = this.stagedAttachments.slice();
        this.seedSentPromptImagesForTurn(
          this.selectedHostId,
          optId.trim().length > 0 ? optId.trim() : null,
          composed.display_prompt,
          toClean,
          this.activeCwd
        );
        this.bumpAttachmentGenerationOnDraftClear();
        this.composerStore.clearActiveDraft(true);
        this.publishLiveComposerDraftForScope(this.selectedHostId, '', '', true);
        this.composerHasVoiceOrigin = false;
        this.composerBadges = [];
        this.stagedAttachments = [];
        this.inlineMentions = [];
        this.quotedSnippets = [];
        this.worktreeBranch = '';
        if (draftKey.length > 0) {
          this.draftExtrasByScope.delete(draftKey);
        }
        this.cleanupStagedAttachmentTempPreviews(toClean);
      }
      this.selectedAgentId = optId;
      this.isNewSessionDraft = false;
      this.composerStore.setActiveScope(this.selectedHostId, optId);
      this.loadDraftExtrasForScope(this.selectedHostId, optId);
      this.stageStore.activateSession(this.selectedHostId, optId);
      this.syncActiveQueuedPrompts();
      this.reloadHostAsync(this.selectedHostId);
      this.reloadStage();
      this.triggerHapticPreset('action');
    } catch (e) {
      this.showToast((e as Error).message, true);
      this.triggerHaptic('warning');
    }
  }

  // Native Pull-to-Refresh Actions

  public pullRefreshSettleMs: number = 220;

  private resolveHostConnectionState(hostId: string): string {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return '';
    }
    for (let i = 0; i < this.hosts.length; i++) {
      if (this.hosts[i].host_id === clean) {
        return typeof this.hosts[i].connection_state === 'string'
          ? this.hosts[i].connection_state
          : '';
      }
    }
    const cachedDetail = this.fleetStore.getCachedHostDetail(clean);
    if (cachedDetail !== null) {
      return typeof cachedDetail.host.connection_state === 'string'
        ? cachedDetail.host.connection_state
        : '';
    }
    if (this.currentHostDetail !== null && this.currentHostDetail.host.host_id === clean) {
      return typeof this.currentHostDetail.host.connection_state === 'string'
        ? this.currentHostDetail.host.connection_state
        : '';
    }
    return '';
  }

  private async reloadFleetAndApplyAsync(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    try {
      const snap = await this.fleetStore.reloadFleetAsync();
      if (snap !== null && this.shouldNotifyFleetOverviewLoaded(snap)) {
        this.onFleetOverviewLoaded(snap);
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'reloadFleetAndApplyAsync failed', err as Object);
    }
  }

  public async revalidateFleetAsync(pingOnlineHosts: boolean = false): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    try {
      if (pingOnlineHosts) {
        const snapshotHosts = this.hosts.slice();
        let dispatchedAny = false;
        for (let i = 0; i < snapshotHosts.length; i++) {
          const host = snapshotHosts[i];
          try {
            if (isHostConnectionOnline(host.connection_state)) {
              this.bridge.refreshHost(host.host_id);
              dispatchedAny = true;
            }
          } catch (err) {
            orbitLogWarn('OrbitStore', 'revalidateFleetAsync host sync failed', err as Object);
          }
        }
        if (dispatchedAny) {
          await this.waitPullRefreshSettleAsync();
        }
      }
      await this.reloadFleetAndApplyAsync();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'revalidateFleetAsync failed', err as Object);
    }
  }

  public async revalidateHostDetailAsync(hostId: string): Promise<void> {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      const hostState = this.resolveHostConnectionState(hostId);
      if (isHostConnectionOnline(hostState)) {
        this.bridge.refreshHost(hostId);
        await this.waitPullRefreshSettleAsync();
      }
      await this.reloadFleetAndApplyAsync();
      await this.reloadHostAndApplyAsync(hostId);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'revalidateHostDetailAsync failed', err as Object);
    }
  }

  public async reloadHostAndApplyAsync(
    hostId: string,
    autoSelectFirstAgent: boolean = true
  ): Promise<void> {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    const configWriteSeqSnapshot = this.snapshotAgentConfigWriteSeqs();
    try {
      const detail = await this.fleetStore.reloadHostAsync(hostId);
      if (detail === null) {
        return;
      }
      this.applyReplacedOptimisticMappings(hostId, detail);
      if (hostId === this.selectedHostId) {
        this.onHostDetailLoaded(
          hostId,
          detail,
          autoSelectFirstAgent,
          goalReadStart,
          configWriteSeqSnapshot
        );
      }
      if (this.isHostVisibleInSidePanel(hostId)) {
        this.panelDataRevision += 1;
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'reloadHostAndApplyAsync failed', err as Object);
    }
  }

  private async waitPullRefreshSettleAsync(): Promise<void> {
    const delayMs = this.pullRefreshSettleMs;
    if (delayMs <= 0) {
      return;
    }
    await new Promise<void>((resolve: () => void): void => {
      if (this.pullRefreshSettleTimerId !== -1) {
        clearTimeout(this.pullRefreshSettleTimerId);
      }
      this.pullRefreshSettleTimerId = setTimeout((): void => {
        this.pullRefreshSettleTimerId = -1;
        resolve();
      }, delayMs);
    });
  }

  private dispatchStagePullRefresh(hostId: string, agentId: string, hostState: string): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    if (shouldConnectHostOnRefresh(hostState)) {
      try {
        this.bridge.connectHost(hostId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'pullRefreshStage connectHost failed', err as Object);
      }
      return;
    }
    if (!isHostConnectionOnline(hostState)) {
      // Host is already connecting; let the in-flight handshake finish undisturbed.
      return;
    }
    try {
      this.bridge.refreshHost(hostId);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshStage host refresh failed', err as Object);
    }
    if (agentId.length > 0 && !this.isNewSessionDraft) {
      try {
        this.bridge.openAgentTimeline(hostId, agentId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'pullRefreshStage timeline open failed', err as Object);
      }
    }
    this.refreshGitReview(
      this.gitStagedMode,
      this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
    );
    try {
      this.bridge.fetchWorkspaceFiles(hostId, this.activeCwd);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshStage workspace files failed', err as Object);
    }
  }

  public async pullRefreshFleetAsync(): Promise<void> {
    this.triggerHaptic('selection');
    if (this.bridge === null) {
      return;
    }
    try {
      await this.reloadFleetAndApplyAsync();
      const snapshotHosts = this.hosts.slice();
      let dispatchedAny = false;
      for (let i = 0; i < snapshotHosts.length; i++) {
        const host = snapshotHosts[i];
        try {
          if (shouldConnectHostOnRefresh(host.connection_state)) {
            this.bridge.connectHost(host.host_id);
            dispatchedAny = true;
          } else if (isHostConnectionOnline(host.connection_state)) {
            this.bridge.refreshHost(host.host_id);
            dispatchedAny = true;
          }
        } catch (err) {
          orbitLogWarn('OrbitStore', 'pullRefreshFleetAsync host sync failed', err as Object);
        }
      }
      if (dispatchedAny) {
        await this.waitPullRefreshSettleAsync();
      }
      await this.reloadFleetAndApplyAsync();
      if (this.selectedHostId.length > 0) {
        await this.reloadHostAndApplyAsync(this.selectedHostId);
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshFleetAsync failed', err as Object);
    }
  }

  public async pullRefreshStageAsync(): Promise<void> {
    this.triggerHaptic('selection');
    if (this.bridge === null) {
      return;
    }
    try {
      await this.reloadFleetAndApplyAsync();
      const targetHostId = this.selectedHostId;
      const targetAgentId = this.selectedAgentId;
      if (targetHostId.length === 0) {
        return;
      }
      const hostState = this.resolveHostConnectionState(targetHostId);
      this.dispatchStagePullRefresh(targetHostId, targetAgentId, hostState);
      await this.waitPullRefreshSettleAsync();
      await this.reloadFleetAndApplyAsync();
      if (this.selectedHostId === targetHostId) {
        await this.reloadHostAndApplyAsync(targetHostId);
        if (
          targetAgentId.length > 0 &&
          !this.isNewSessionDraft &&
          this.selectedAgentId === targetAgentId
        ) {
          this.reloadStage();
        }
        this.reloadWorkspaceFiles();
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshStageAsync failed', err as Object);
    }
  }

  public pullRefreshStage(): void {
    this.triggerHaptic('selection');
    if (this.bridge === null) {
      return;
    }
    this.reloadFleet();
    if (this.selectedHostId.length > 0) {
      const hostState = this.resolveHostConnectionState(this.selectedHostId);
      this.dispatchStagePullRefresh(this.selectedHostId, this.selectedAgentId, hostState);
      this.reloadHost(this.selectedHostId);
      if (this.selectedAgentId.length > 0 && !this.isNewSessionDraft) {
        this.reloadStage();
      }
      this.reloadWorkspaceFiles();
    }
  }

  public pullRefreshGitReview(): void {
    this.triggerHapticPreset('action');
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return;
    }
    const hostState = this.resolveHostConnectionState(targetHost);
    if (shouldConnectHostOnRefresh(hostState)) {
      try {
        this.bridge.connectHost(targetHost);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'pullRefreshGitReview connectHost failed', err as Object);
      }
      return;
    }
    if (!isHostConnectionOnline(hostState)) {
      return;
    }
    try {
      this.bridge.refreshHost(targetHost);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshGitReview host refresh failed', err as Object);
    }
    this.refreshGitReview(
      this.gitStagedMode,
      this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
    );
    if (!this.isDiffTargetPinned) {
      try {
        this.bridge.fetchWorkspaceFiles(targetHost, targetCwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'pullRefreshGitReview workspace files failed', err as Object);
      }
      this.reloadWorkspaceFiles();
    }
  }

  public interruptCurrentAgent(): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    try {
      this.bridge.interruptAgent(this.selectedHostId, this.selectedAgentId);
      this.triggerHaptic('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'interruptCurrentAgent failed', err as Object);
      this.showToast('Failed to stop agent', true);
    }
  }

  public archiveSession(agentId: string, hostIdOverride?: string): boolean {
    const targetHost = (hostIdOverride !== undefined && hostIdOverride.trim().length > 0)
      ? hostIdOverride.trim()
      : this.selectedHostId;
    if (this.bridge === null || targetHost.length === 0 || agentId.length === 0) {
      return false;
    }
    try {
      this.bridge.archiveAgent(targetHost, agentId);
      this.disposeDraftExtrasForScope(targetHost, agentId);
      const scopeKey = this.sidePanelStore.scopeKeyFor(targetHost, agentId);
      this.dropScopeAndRevokeSideQuestion(scopeKey);
      this.sidePanelStore.removeSubagentTabs(targetHost, agentId);
      if (this.selectedHostId === targetHost && this.selectedAgentId === agentId) {
        this.startNewSessionDraft();
      }
      this.reloadHost(targetHost);
      this.showToastResource($r('app.string.archive_done_toast'), false);
      this.triggerHaptic('warning');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'archiveSession failed', err as Object);
      this.showToast('Failed to archive session', true);
      return false;
    }
  }

  public detachSession(agentId: string, hostIdOverride?: string): void {
    const targetHost = (hostIdOverride !== undefined && hostIdOverride.trim().length > 0)
      ? hostIdOverride.trim()
      : this.selectedHostId;
    if (this.bridge === null || targetHost.length === 0 || agentId.length === 0) {
      return;
    }
    try {
      this.bridge.detachAgent(targetHost, agentId);
      this.reloadHost(targetHost);
      this.showToastResource($r('app.string.header_subagent_detached'), false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'detachSession failed', err as Object);
      this.showToast((err as Error).message || 'Failed to detach subagent', true);
    }
  }

  public openRenameSessionSheet(hostId: string, agentId: string, currentTitle: string = ''): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return;
    }
    this.shellStore.openModal({
      kind: 'rename_session',
      hostId: cleanHost,
      agentId: cleanAgent,
      title: currentTitle
    });
  }

  public renameSession(hostId: string, agentId: string, newTitle: string): boolean {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    const cleanTitle = newTitle.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanTitle.length === 0) {
      return false;
    }
    try {
      const req: UpdateAgentRequestDto = {
        host_id: cleanHost,
        agent_id: cleanAgent,
        title: cleanTitle
      };
      this.bridge.updateAgentJson(JSON.stringify(req));
      this.reloadHostAsync(cleanHost, false);
      this.refreshSidebarAsync();
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renameSession failed', err as Object);
      this.showToast((err as Error).message || 'Failed to rename session', true);
      return false;
    }
  }

  // Sticky Decision Dock Actions

  private permissionResolveKey(hostId: string, agentId: string, requestId: string): string {
    return `${hostId.trim()}|${agentId.trim()}|${requestId.trim()}`;
  }

  public isPermissionResolving(hostId: string, agentId: string, requestId: string): boolean {
    const rev = this.resolvingPermissionKeysRevision;
    if (rev < 0) {
      return false;
    }
    return this.resolvingPermissions.has(this.permissionResolveKey(hostId, agentId, requestId));
  }

  public getResolvingPermissionDecision(
    hostId: string,
    agentId: string,
    requestId: string
  ): string {
    const rev = this.resolvingPermissionKeysRevision;
    if (rev < 0) {
      return '';
    }
    return this.resolvingPermissions.get(this.permissionResolveKey(hostId, agentId, requestId)) ?? '';
  }

  private markPermissionResolving(
    hostId: string,
    agentId: string,
    requestId: string,
    decision: string
  ): void {
    const key = this.permissionResolveKey(hostId, agentId, requestId);
    const prevTimer = this.resolvingPermissionTimers.get(key);
    if (prevTimer !== undefined) {
      clearTimeout(prevTimer);
      this.resolvingPermissionTimers.delete(key);
    }
    this.resolvingPermissions.set(key, decision);
    const timerId = setTimeout((): void => {
      this.resolvingPermissionTimers.delete(key);
      if (this.resolvingPermissions.delete(key)) {
        this.resolvingPermissionKeysRevision += 1;
      }
    }, OrbitHarmonyStore.PERMISSION_RESOLVE_TIMEOUT_MS);
    this.resolvingPermissionTimers.set(key, timerId);
    this.resolvingPermissionKeysRevision += 1;
  }

  private clearResolvingPermission(hostId: string, agentId: string, requestId: string): void {
    const key = this.permissionResolveKey(hostId, agentId, requestId);
    const prevTimer = this.resolvingPermissionTimers.get(key);
    if (prevTimer !== undefined) {
      clearTimeout(prevTimer);
      this.resolvingPermissionTimers.delete(key);
    }
    if (this.resolvingPermissions.delete(key)) {
      this.resolvingPermissionKeysRevision += 1;
    }
  }

  private reconcileResolvingPermissionsForSession(
    hostId: string,
    agentId: string,
    pending: OrbitTimelineItemModel[]
  ): void {
    if (this.resolvingPermissions.size === 0) {
      return;
    }
    const prefix = `${hostId.trim()}|${agentId.trim()}|`;
    const activeIds: Set<string> = new Set<string>();
    for (let i = 0; i < pending.length; i++) {
      const item = pending[i];
      if (item.requestId.trim().length > 0) {
        activeIds.add(item.requestId.trim());
      }
      if (item.permissionContext !== null && item.permissionContext.request_id.trim().length > 0) {
        activeIds.add(item.permissionContext.request_id.trim());
      }
      if (item.itemKey.trim().length > 0) {
        activeIds.add(item.itemKey.trim());
      }
    }
    const staleKeys: string[] = [];
    this.resolvingPermissions.forEach((_decision: string, key: string): void => {
      if (key.startsWith(prefix)) {
        const reqId = key.substring(prefix.length);
        if (!activeIds.has(reqId)) {
          staleKeys.push(key);
        }
      }
    });
    if (staleKeys.length === 0) {
      return;
    }
    for (let i = 0; i < staleKeys.length; i++) {
      const k = staleKeys[i];
      const timerId = this.resolvingPermissionTimers.get(k);
      if (timerId !== undefined) {
        clearTimeout(timerId);
        this.resolvingPermissionTimers.delete(k);
      }
      this.resolvingPermissions.delete(k);
    }
    this.resolvingPermissionKeysRevision += 1;
  }

  private clearResolvingPermissionsForHost(hostId: string): void {
    if (this.resolvingPermissions.size === 0 || hostId.trim().length === 0) {
      return;
    }
    const prefix = `${hostId.trim()}|`;
    const staleKeys: string[] = [];
    this.resolvingPermissions.forEach((_decision: string, key: string): void => {
      if (key.startsWith(prefix)) {
        staleKeys.push(key);
      }
    });
    if (staleKeys.length === 0) {
      return;
    }
    for (let i = 0; i < staleKeys.length; i++) {
      const k = staleKeys[i];
      const timerId = this.resolvingPermissionTimers.get(k);
      if (timerId !== undefined) {
        clearTimeout(timerId);
        this.resolvingPermissionTimers.delete(k);
      }
      this.resolvingPermissions.delete(k);
    }
    this.resolvingPermissionKeysRevision += 1;
  }

  private clearAllResolvingPermissions(): void {
    this.resolvingPermissionTimers.forEach((timerId: number): void => {
      clearTimeout(timerId);
    });
    this.resolvingPermissionTimers.clear();
    if (this.resolvingPermissions.size > 0) {
      this.resolvingPermissions.clear();
      this.resolvingPermissionKeysRevision += 1;
    }
  }

  private removePendingPermissionOptimistically(
    session: OrbitStageSession,
    requestId: string
  ): void {
    const cleanId = requestId.trim();
    if (cleanId.length === 0 || session.pendingPermissions.length === 0) {
      return;
    }
    const next: OrbitTimelineItemModel[] = [];
    let removed = false;
    for (let i = 0; i < session.pendingPermissions.length; i++) {
      const item = session.pendingPermissions[i];
      const itemReqId = item.requestId.trim().length > 0
        ? item.requestId.trim()
        : (item.permissionContext !== null ? item.permissionContext.request_id.trim() : '');
      if (itemReqId === cleanId || item.itemKey.trim() === cleanId) {
        removed = true;
      } else {
        next.push(item);
      }
    }
    if (removed) {
      session.pendingPermissions = next;
      session.auxRevision += 1;
      if (this.stageStore.activeSession === session) {
        this.stageStore.activeAuxRevision = session.auxRevision;
      }
    }
  }

  public resolvePermission(
    requestId: string,
    decision: string,
    hostIdOverride?: string,
    agentIdOverride?: string
  ): void {
    const targetHostId =
      hostIdOverride !== undefined && hostIdOverride.trim().length > 0
        ? hostIdOverride.trim()
        : this.selectedHostId;
    const targetAgentId =
      agentIdOverride !== undefined && agentIdOverride.trim().length > 0
        ? agentIdOverride.trim()
        : this.selectedAgentId;
    if (this.bridge === null || targetHostId.length === 0 || targetAgentId.length === 0) {
      return;
    }
    if (this.isPermissionResolving(targetHostId, targetAgentId, requestId)) {
      return;
    }
    this.markPermissionResolving(targetHostId, targetAgentId, requestId, decision);
    try {
      this.bridge.resolvePermission(targetHostId, targetAgentId, requestId, decision);
      const lower = decision.trim().toLowerCase();
      this.triggerHaptic(lower.includes('deny') || lower.includes('reject') ? 'warning' : 'success');
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.reloadStage();
      } else {
        const scopedSession = this.stageStore.getSession(targetHostId, targetAgentId);
        if (scopedSession !== null) {
          this.stageStore.fetchIncremental(scopedSession, 24).catch((_err: Object) => {
            // Best-effort refresh for scoped subagent/peer session
          });
        }
      }
    } catch (err) {
      this.clearResolvingPermission(targetHostId, targetAgentId, requestId);
      orbitLogWarn('OrbitStore', 'resolvePermission failed', err as Object);
      this.showToast('Failed to send approval decision', true);
    }
  }

  public async answerQuestion(
    requestId: string,
    answers: string[][],
    hostIdOverride?: string,
    agentIdOverride?: string
  ): Promise<boolean> {
    const targetHostId =
      hostIdOverride !== undefined && hostIdOverride.length > 0
        ? hostIdOverride
        : this.selectedHostId;
    const targetAgentId =
      agentIdOverride !== undefined && agentIdOverride.length > 0
        ? agentIdOverride
        : this.selectedAgentId;
    if (this.bridge === null || targetHostId.length === 0 || targetAgentId.length === 0) {
      return false;
    }
    const flightKey = `${targetHostId}::${targetAgentId}::${requestId}`;
    if (this.inFlightQuestionAnswerKeys.has(flightKey)) {
      return false;
    }
    this.inFlightQuestionAnswerKeys.add(flightKey);
    try {
      await this.bridge.answerQuestion(
        targetHostId,
        targetAgentId,
        requestId,
        JSON.stringify(answers)
      );
      this.triggerHapticPreset('success');
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.reloadStage();
      } else {
        const scopedSession = this.stageStore.getSession(targetHostId, targetAgentId);
        if (scopedSession !== null) {
          this.stageStore.fetchIncremental(scopedSession, 24).catch((_err: Object) => {
            // Best-effort refresh for scoped subagent/peer session
          });
        }
      }
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'answerQuestion failed', err as Object);
      this.showToast((err as Error).message || 'Failed to submit answer', true);
      return false;
    } finally {
      this.inFlightQuestionAnswerKeys.delete(flightKey);
    }
  }

  // Git Working Tree Diff Actions

  private resolveHostHomeDir(_hostId: string): string {
    // Only expand `~` when an authoritative daemon home directory is explicitly provided by the host;
    // never guess from arbitrary sidebar `/home/<user>` groups when multiple users may coexist on a host.
    return '';
  }

  public resolvedDiffHostId(): string {
    return this.isDiffTargetPinned && this.diffTargetHostId.length > 0
      ? this.diffTargetHostId
      : this.selectedHostId;
  }

  public resolvedDiffCwd(): string {
    return this.isDiffTargetPinned && this.diffTargetCwd.length > 0
      ? this.diffTargetCwd
      : this.activeCwd;
  }

  private resetGitCollabState(): void {
    this.gitCollabRequestSeq += 1;
    this.gitPrStatus = null;
    this.gitStashes = [];
    this.gitConflicts = [];
    this.gitRebaseStatus = null;
  }

  public closeGitInspector(): void {
    this.showInlineDiffInspector = false;
    this.showGitDiffSheet = false;
    this.diffInspectorOpenedByUser = false;
    this.isDiffTargetPinned = false;
    this.diffTargetHostId = '';
    this.diffTargetCwd = '';
    this.resetGitCollabState();
  }

  public toggleTopBarGitDiff(): void {
    if (this.sidePanelStore.isOpen && this.sidePanelStore.activeTab?.kind === 'review') {
      this.sidePanelStore.dismissPanel();
      this.triggerHapticPreset('selection');
      return;
    }
    // Reuse `openGitInspector()` so wide-screen right-rail mutual exclusion (yielding docked
    // Briefing panel and marking `diffInspectorOpenedByUser = true`) stays strictly uniform.
    this.openGitInspector();
  }

  public openGitInspector(focusPath?: string, cwdOverride?: string, hostIdOverride?: string): void {
    this.diffInspectorOpenedByUser = true;
    if (this.isCurrentSessionPersonalAgent()) {
      this.briefingDismissedByUserForPaKey = `${this.selectedHostId}::${this.selectedAgentId}`;
    }
    this.briefingViewingOpen = false;
    this.showBriefingPanel = false;
    this.showBriefingSheet = false;
    if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
      this.shellStore.closeModal();
    }
    if (focusPath !== undefined) {
      this.gitSelectedPath = focusPath;
    }
    const cleanCwd = cwdOverride !== undefined && cwdOverride.trim().length > 0 ? cwdOverride : undefined;
    const cleanHost = hostIdOverride !== undefined && hostIdOverride.trim().length > 0 ? hostIdOverride.trim() : undefined;
    const normPath = focusPath !== undefined ? this.normalizeGitFocusPath(focusPath) : null;
    const prevTab = this.sidePanelStore.activeTab;
    const wasOpen = this.sidePanelStore.isOpen;
    this.openSidePanelToolTab(
      'review',
      normPath,
      'user',
      cleanCwd,
      cleanHost
    );
    // Avoid issuing a duplicate global `refreshGitReview` when mounting/switching to a Review tab
    // (which triggers `OrbitScopedGitTabView`'s own tracked fetch). Only refresh directly if the
    // exact same Review tab was already mounted & active.
    const nextTab = this.sidePanelStore.activeTab;
    if (
      wasOpen &&
      prevTab !== null &&
      nextTab !== null &&
      prevTab.kind === 'review' &&
      nextTab.kind === 'review' &&
      prevTab.tabId === nextTab.tabId &&
      nextTab.cwd !== null &&
      nextTab.cwd.trim().length > 0
    ) {
      this.requestScopedGitReviewFetch(
        nextTab.hostId,
        nextTab.cwd,
        nextTab.gitStaged === true,
        nextTab.path,
        true
      );
    }
    this.triggerHapticPreset('selection');
  }

  public setGitStagedMode(staged: boolean): void {
    this.gitStagedMode = staged;
    this.refreshGitReview(staged, this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null);
    this.triggerHapticPreset('selection');
  }

  public selectGitFileFilter(path: string): void {
    this.gitSelectedPath = path;
    this.refreshGitReview(this.gitStagedMode, path.length > 0 ? path : null);
    this.triggerHapticPreset('selection');
  }

  public refreshGitReview(staged: boolean, path: string | null): void {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return;
    }
    try {
      this.bridge.fetchGitStatus(targetHost, targetCwd);
      this.bridge.fetchGitDiff(
        targetHost,
        targetCwd,
        this.normalizeGitFocusPath(path),
        staged
      );
    } catch (err) {
      orbitLogWarn('OrbitStore', 'refreshGitReview failed', err as Object);
    }
    if (this.isReviewScopeVisible(targetHost, targetCwd)) {
      this.reloadGitDiff(targetCwd, targetHost);
    }
  }

  public reloadGitDiff(cwd: string, hostId?: string): void {
    const targetHost = (hostId !== undefined && hostId.trim().length > 0)
      ? hostId.trim()
      : this.selectedHostId;
    if (this.bridge === null || targetHost.length === 0) {
      return;
    }
    if (
      !shouldApplyGitDiffForTarget(
        this.isDiffTargetPinned,
        this.diffTargetHostId,
        this.diffTargetCwd,
        targetHost,
        cwd,
        this.resolveHostHomeDir(targetHost)
      )
    ) {
      return;
    }
    try {
      const pathOpt = this.gitSelectedPath.length > 0 ? this.normalizeGitFocusPath(this.gitSelectedPath) : null;
      const gr = JSON.parse(
        this.bridge.gitReviewJson(targetHost, cwd, pathOpt, this.gitStagedMode)
      ) as GitReviewDto;
      if (this.isDiffTargetPinned) {
        const hostHomeDir = this.resolveHostHomeDir(targetHost);
        const respHost = (gr.host_id ?? '').trim();
        const respCwd = gr.cwd ?? '';
        const respStatus = gr.status;
        const hostMismatch = respHost.length === 0 || respHost !== this.diffTargetHostId.trim();
        const cwdMismatch =
          respCwd.length === 0 || !gitTargetPathsEqual(respCwd, this.diffTargetCwd, hostHomeDir);
        let statusCwdMismatch = false;
        if (respStatus !== null && respStatus !== undefined) {
          const statusCwd = respStatus.cwd ?? '';
          statusCwdMismatch =
            statusCwd.length === 0 || !gitTargetPathsEqual(statusCwd, this.diffTargetCwd, hostHomeDir);
        }
        if (hostMismatch || cwdMismatch || statusCwdMismatch) {
          this.gitStatus = null;
          this.gitDiffFiles = [];
          return;
        }
      }
      this.gitStatus = gr.status;
      this.gitDiffFiles = gr.diff_files;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'reloadGitDiff failed', err as Object);
    }
  }

  public totalDiffFileCount(): number {
    if (this.isDiffTargetPinned) {
      return this.gitDiffFiles.length;
    }
    // Report actual live working-tree changes only (never fall back to already-committed
    // historical `sessionDiffs`, which caused menu badges to claim 14-15 files on clean repos; BUG-017).
    if (this.gitDiffFiles.length > 0) {
      return this.gitDiffFiles.length;
    }
    if (this.gitStatus !== null && this.gitStatus.files.length > 0) {
      return this.gitStatus.files.length;
    }
    return 0;
  }

  public hasLiveWorkingTreeChangeForPath(relPath: string): boolean {
    const clean = nonBlankPath(relPath);
    if (clean.length === 0) {
      return false;
    }
    for (let i = 0; i < this.gitDiffFiles.length; i++) {
      const p = this.gitDiffFiles[i].path;
      if (p === clean || p.endsWith(`/${clean}`) || clean.endsWith(`/${p}`)) {
        return true;
      }
    }
    if (this.gitStatus !== null) {
      for (let i = 0; i < this.gitStatus.files.length; i++) {
        const p = this.gitStatus.files[i].path;
        if (p === clean || p.endsWith(`/${clean}`) || clean.endsWith(`/${p}`)) {
          return true;
        }
      }
    }
    return false;
  }

  public openTurnChangedFile(
    relPath: string,
    hostIdOverride?: string,
    cwdOverride?: string
  ): void {
    const cleanHost = hostIdOverride !== undefined && hostIdOverride.trim().length > 0
      ? hostIdOverride.trim()
      : '';
    const cleanCwd = cwdOverride !== undefined ? nonBlankPath(cwdOverride) : '';
    const isScopedOther =
      (cleanHost.length > 0 && cleanHost !== this.selectedHostId) ||
      (cleanCwd.length > 0 && !cwdPathsEquivalent(cleanCwd, this.activeCwd));
    const effHost = cleanHost.length > 0 ? cleanHost : this.selectedHostId;
    const effCwd = resolveScopedCwd(effHost, cleanCwd, this.selectedHostId, this.activeCwd);
    const rawPath = nonBlankPath(relPath);
    if (rawPath.length === 0) {
      this.openGitInspector(undefined, cleanCwd.length > 0 ? cleanCwd : undefined, cleanHost.length > 0 ? cleanHost : undefined);
      return;
    }
    if (isDirectImagePreviewPath(rawPath)) {
      this.openWorkspaceImagePreview(effHost, effCwd, rawPath, true);
      return;
    }
    if (isScopedOther) {
      this.openFileExplorerScoped(effHost, effCwd, rawPath);
      return;
    }
    if (this.hasLiveWorkingTreeChangeForPath(rawPath)) {
      this.openGitInspector(rawPath);
      return;
    }
    // Historical turn change already committed or clean in working tree: open current file
    // directly in File Viewer instead of dumping user onto an empty 0-file Git Review (BUG-017).
    void this.openWorkspaceFileInViewer(rawPath);
  }

  private markdownPreviewCache: Map<string, RichBlockDto[]> = new Map<string, RichBlockDto[]>();

  public parseMarkdownBlocksForPreview(markdown: string): RichBlockDto[] {
    if (this.bridge === null || markdown.trim().length === 0) {
      return [];
    }
    const cached = this.markdownPreviewCache.get(markdown);
    if (cached !== undefined) {
      return cached;
    }
    try {
      const parsed = JSON.parse(this.bridge.parseMarkdownPreviewJson(markdown, false)) as RichBlockDto[];
      if (this.markdownPreviewCache.size >= 160) {
        this.markdownPreviewCache.clear();
      }
      this.markdownPreviewCache.set(markdown, parsed);
      return parsed;
    } catch (_err) {
      return [];
    }
  }

  public activeTerminalCount(): number {
    return this.currentHostDetail !== null ? this.currentHostDetail.terminals.length : 0;
  }

  public openFullGitDiffSheet(): void {
    this.openGitInspector();
  }

  // Detached PTY Multi-Terminal Operations

  public inspectGitDiffForCwd(cwd: string, hostIdOverride?: string): void {
    const cleanCwd = nonBlankPath(cwd);
    const cleanHost = hostIdOverride !== undefined && hostIdOverride.trim().length > 0
      ? hostIdOverride.trim()
      : undefined;
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    this.openGitInspector('', cleanCwd.length > 0 ? cleanCwd : undefined, cleanHost);
  }

  /**
   * Opens Git Diff for a specific `(hostId, cwd)` targeted from a Briefing decision card.
   * Routes into PR-4's scoped Review tab for `(hostId, cwd)` while yielding the docked Briefing rail.
   */
  public openDecisionDiffForHostCwd(hostId: string, cwd: string): void {
    const cleanHost = hostId.trim();
    const trimmedCwdCheck = cwd.trim();
    if (cleanHost.length === 0 || trimmedCwdCheck.length === 0 || trimmedCwdCheck === '~') {
      this.showLocalizedToast(
        $r('app.string.briefing_diffTargetUnavailable'),
        'Workspace path unavailable for this request',
        true
      );
      return;
    }
    this.diffTargetHostId = cleanHost;
    this.diffTargetCwd = cwd;
    this.isDiffTargetPinned = true;
    this.openGitInspector('', cwd, cleanHost);
  }

  public openPtyTerminalInCwd(cwd: string, hostIdOverride?: string): void {
    const clean = nonBlankPath(cwd);
    const cleanHost = hostIdOverride !== undefined && hostIdOverride.trim().length > 0
      ? hostIdOverride.trim()
      : undefined;
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    this.openSidePanelToolTab('terminal', null, 'user', clean.length > 0 ? clean : undefined, cleanHost);
    const targetHost = cleanHost ?? this.selectedHostId;
    if (this.bridge !== null && targetHost.length > 0) {
      const detail = this.getScopedHostDetail(targetHost);
      let matchedTermId = '';
      if (detail !== null && clean.length > 0) {
        for (let i = 0; i < detail.terminals.length; i++) {
          if (cwdPathsEquivalent(detail.terminals[i].cwd, clean)) {
            matchedTermId = detail.terminals[i].terminal_id;
            break;
          }
        }
      }
      if (matchedTermId.length > 0) {
        this.attachScopedTerminal(targetHost, matchedTermId, 1);
      } else {
        this.startScopedTerminal(targetHost, clean.length > 0 ? clean : this.activeCwd);
      }
    }
    this.triggerHapticPreset('action');
  }

  public openPtyTerminal(): void {
    this.openSidePanelToolTab('terminal', null, 'user');
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      const detail = this.currentHostDetail;
      if (detail === null || detail.terminals.length === 0) {
        this.startNewTerminal();
      } else if (detail.active_terminal_id === null && detail.terminals.length > 0) {
        this.attachTerminal(detail.terminals[0].terminal_id, 1);
      } else {
        this.reloadTerminal();
      }
    }
    this.triggerHapticPreset('action');
  }

  public startNewTerminal(): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      this.bridge.startTerminal(
        this.selectedHostId,
        this.activeCwd,
        this.terminalCols,
        this.terminalGridRows
      );
      this.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startNewTerminal failed', err as Object);
      this.showToast('Failed to start terminal', true);
    }
  }

  public attachTerminal(terminalId: string, slot: number = 1): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || terminalId.length === 0) {
      return;
    }
    try {
      this.bridge.attachTerminal(this.selectedHostId, terminalId, Math.max(1, slot));
      this.reloadHost(this.selectedHostId);
      this.reloadTerminal();
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'attachTerminal failed', err as Object);
    }
  }

  public killTerminal(terminalId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || terminalId.length === 0) {
      return;
    }
    try {
      this.bridge.killTerminal(this.selectedHostId, terminalId);
      this.reloadHost(this.selectedHostId);
      this.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'killTerminal failed', err as Object);
    }
  }

  public resizeTerminalIfChanged(cols: number, rows: number): void {
    const clampedCols = Math.max(32, Math.min(240, cols));
    const clampedRows = Math.max(8, Math.min(100, rows));
    if (clampedCols === this.terminalCols && clampedRows === this.terminalGridRows) {
      return;
    }
    this.terminalCols = clampedCols;
    this.terminalGridRows = clampedRows;
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      try {
        this.bridge.resizeTerminal(this.selectedHostId, clampedCols, clampedRows);
        this.reloadTerminal();
      } catch (err) {
        orbitLogWarn('OrbitStore', 'resizeTerminal failed', err as Object);
      }
    }
  }

  public reloadTerminal(): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      const screen = JSON.parse(
        this.bridge.terminalScreenJson(this.selectedHostId)
      ) as TerminalScreenDto | null;
      this.terminalScreen = screen;
      if (screen !== null) {
        this.terminalRows = screen.rows_data;
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'reloadTerminal failed', err as Object);
    }
  }

  public extractVisibleTerminalSnapshot(): string {
    if (this.terminalRows.length === 0) {
      this.reloadTerminal();
    }
    if (this.terminalRows.length === 0) {
      return '';
    }
    const lines: string[] = [];
    for (let i = 0; i < this.terminalRows.length; i++) {
      const row = this.terminalRows[i];
      let text = '';
      for (let j = 0; j < row.spans.length; j++) {
        text += row.spans[j].text;
      }
      lines.push(text.replace(/\s+$/, ''));
    }
    while (lines.length > 0 && lines[lines.length - 1].length === 0) {
      lines.pop();
    }
    return lines.join('\n').trim();
  }

  public copyTerminalSnapshot(): void {
    const snapshot = this.extractVisibleTerminalSnapshot();
    if (snapshot.length === 0) {
      this.showToast('Terminal output is empty', false);
      this.triggerHapticPreset('selection');
      return;
    }
    this.copyToClipboard(snapshot, 'Copied terminal output');
  }

  public quoteTerminalIntoComposer(): void {
    this.attachTerminalOutputBadge();
    this.showPtySheet = false;
    this.showToast('Attached @terminal to composer', false);
  }

  private encodeCtrlByte(ch: string): string | null {
    if (ch.length !== 1) {
      return null;
    }
    const upper = ch.toUpperCase().charCodeAt(0);
    if (upper >= 64 && upper <= 95) {
      return String.fromCharCode(upper - 64);
    }
    if (ch === ' ') {
      return '\x00';
    }
    if (ch === '/') {
      return '\x1f';
    }
    if (ch === '?') {
      return '\x7f';
    }
    return null;
  }

  public sendTerminalKeys(rawKeys: string): void {
    this.sendTerminalRawUtf8(rawKeys);
  }

  public sendTerminalRawUtf8(rawKeys: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || rawKeys.length === 0) {
      return;
    }
    let out = rawKeys;
    const ctrlArmed = this.ctrlSticky;
    const altArmed = this.altSticky;
    if (ctrlArmed) {
      const ctrlSeq = this.encodeCtrlByte(rawKeys);
      if (ctrlSeq !== null) {
        out = ctrlSeq;
      }
      this.ctrlSticky = false;
    }
    if (altArmed) {
      out = `\x1b${out}`;
      this.altSticky = false;
    }
    try {
      const slot = this.currentHostDetail !== null && this.currentHostDetail.active_terminal_slot > 0
        ? this.currentHostDetail.active_terminal_slot
        : 1;
      const encoder = new util.TextEncoder();
      const bytes = encoder.encodeInto(out);
      this.bridge.sendTerminalBytes(this.selectedHostId, slot, bytes);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'sendTerminalRawUtf8 failed', err as Object);
    }
  }

  public sendTerminalRawBytes(bytes: Uint8Array): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || bytes.length === 0) {
      return;
    }
    try {
      const slot = this.currentHostDetail !== null && this.currentHostDetail.active_terminal_slot > 0
        ? this.currentHostDetail.active_terminal_slot
        : 1;
      this.bridge.sendTerminalBytes(this.selectedHostId, slot, bytes);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'sendTerminalRawBytes failed', err as Object);
    }
  }

  // Client Bridge Contract v2 Wrappers

  public async rewindAgent(toBeforeSeq: number, restoreFiles: boolean): Promise<RewindAgentResultDto | null> {
    if (
      this.rewindInFlight ||
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0
    ) {
      return null;
    }
    const originHostId = this.selectedHostId;
    const originAgentId = this.selectedAgentId;
    this.rewindInFlight = true;
    try {
      const json = await this.bridge.rewindAgentJson(
        originHostId,
        originAgentId,
        toBeforeSeq,
        restoreFiles
      );
      const result = JSON.parse(json) as RewindAgentResultDto;
      this.reloadHostAsync(originHostId);
      if (this.selectedHostId === originHostId && this.selectedAgentId === originAgentId) {
        this.reloadStage();
        if (result.restored_prompt !== null && result.restored_prompt.length > 0) {
          this.composerText = result.restored_prompt;
        }
        if (result.notice !== null && result.notice.length > 0) {
          this.showToast(result.notice, false);
        }
      }
      return result;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'rewindAgentJson failed', err as Object);
      if (this.selectedHostId === originHostId && this.selectedAgentId === originAgentId) {
        const errMsg = ((err as Error).message ?? '').trim();
        if (errMsg.length > 0) {
          this.showToast(errMsg, true);
        } else {
          this.showToastResource($r('app.string.stage_rewind_failed'), true);
        }
      }
      return null;
    } finally {
      this.rewindInFlight = false;
    }
  }

  public async readWorkspaceFile(path: string, cwdOverride?: string): Promise<WorkspaceFileViewDto | null> {
    if (this.bridge === null || this.selectedHostId.length === 0 || path.trim().length === 0) {
      return null;
    }
    const targetCwd = cwdOverride !== undefined && cwdOverride.length > 0 ? cwdOverride : this.activeCwd;
    try {
      const json = await this.bridge.readWorkspaceFileJson(this.selectedHostId, targetCwd, path);
      return JSON.parse(json) as WorkspaceFileViewDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readWorkspaceFileJson failed', err as Object);
      this.showToast((err as Error).message, true);
      return null;
    }
  }

  public buildSideQuestionContext(maxChars: number = 4000): string {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return '';
    }
    try {
      return this.bridge.buildSideQuestionContext(this.selectedHostId, this.selectedAgentId, maxChars);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'buildSideQuestionContext failed', err as Object);
      return '';
    }
  }

  public askSideQuestion(question: string, _contextSummary?: string): string {
    return this.submitBtwFromComposer(question);
  }

  public detectDiagramKind(language: string, source: string): string | null {
    if (this.bridge === null) {
      return null;
    }
    try {
      return this.bridge.detectDiagramKind(language, source);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'detectDiagramKind failed', err as Object);
      return null;
    }
  }

  public async renderDiagram(
    kind: string,
    source: string,
    isDark: boolean,
    bypassCache: boolean = false
  ): Promise<RenderDiagramViewDto | null> {
    if (this.bridge === null || kind.length === 0) {
      return null;
    }
    const themeStr = isDark ? 'dark' : 'light';
    const cacheKey = `${kind}::${themeStr}::${source}`;
    if (bypassCache) {
      if (this.diagramRenderCache.delete(cacheKey)) {
        const prevIdx = this.diagramRenderOrder.indexOf(cacheKey);
        if (prevIdx >= 0) {
          this.diagramRenderOrder.splice(prevIdx, 1);
        }
      }
    } else {
      const hit = this.diagramRenderCache.get(cacheKey);
      if (hit !== undefined) {
        return hit;
      }
    }
    const req: RenderDiagramRequestDto = {
      kind: kind,
      source: source,
      theme: themeStr
    };
    try {
      const json = await this.bridge.renderDiagramJson(JSON.stringify(req));
      const view = JSON.parse(json) as RenderDiagramViewDto;
      if (!(view.error !== null && view.svg === null)) {
        const existingIdx = this.diagramRenderOrder.indexOf(cacheKey);
        if (existingIdx >= 0) {
          this.diagramRenderOrder.splice(existingIdx, 1);
        } else if (this.diagramRenderOrder.length >= 96) {
          const oldest = this.diagramRenderOrder.shift();
          if (oldest !== undefined) {
            this.diagramRenderCache.delete(oldest);
          }
        }
        this.diagramRenderCache.set(cacheKey, view);
        this.diagramRenderOrder.push(cacheKey);
      }
      return view;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renderDiagramJson failed', err as Object);
      return null;
    }
  }

  // --- Wave 7 Parity Actions ---

  // 1. Session Controls: Fast Mode, Fork / Branch, Export Markdown

  public toggleFastMode(): void {
    const next = !this.composerFastMode;
    if (!this.applyFastModeChange(next)) {
      return;
    }
    this.triggerHapticPreset('selection');
  }

  public async forkCurrentSession(useWorktree: boolean): Promise<void> {
    await this.forkCurrentSessionAtSeq(null, useWorktree);
  }

  public async forkCurrentSessionAtSeq(
    upToSeq: number | null,
    useWorktree: boolean,
    branch: string | null = null,
    initialPrompt: string | null = null
  ): Promise<void> {
    if (this.isForkingSession) {
      return;
    }
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      this.isNewSessionDraft
    ) {
      this.showToast('Open a conversation to fork', true);
      return;
    }
    const hostId = this.selectedHostId;
    const cleanBranch = branch !== null && branch.trim().length > 0 ? branch.trim() : null;
    const cleanInitialPrompt =
      initialPrompt !== null && initialPrompt.trim().length > 0 ? initialPrompt.trim() : null;
    const req: ForkAgentRequestDto = {
      host_id: hostId,
      source_agent_id: this.selectedAgentId,
      up_to_seq: upToSeq !== null && upToSeq > 0 ? upToSeq : null,
      target: useWorktree
        ? { kind: 'new_worktree', branch: cleanBranch, base_ref: null }
        : { kind: 'same_directory' },
      title: null,
      initial_prompt: cleanInitialPrompt
    };
    this.isForkingSession = true;
    try {
      const json = await this.bridge.forkAgentJson(JSON.stringify(req));
      const res = JSON.parse(json) as ForkAgentResultDto;
      if (this.selectedHostId !== hostId) {
        return;
      }
      this.reloadHost(hostId);
      if (res.agent !== undefined && res.agent.agent_id.length > 0) {
        this.selectAgent(res.agent.agent_id);
      }
      this.showToast(
        useWorktree ? 'Forked into new worktree' : 'Forked conversation',
        false
      );
      this.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'forkAgentJson failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Fork failed', true);
      }
    } finally {
      this.isForkingSession = false;
    }
  }

  public exportCurrentSessionMarkdown(): void {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      this.isNewSessionDraft
    ) {
      this.showToast('Open a conversation to export', true);
      return;
    }
    const opts: ExportOptionsDto = {
      format: 'markdown',
      include_thinking: false,
      include_tool_calls: true,
      include_timestamps: true
    };
    try {
      const json = this.bridge.exportAgentTranscriptJson(
        this.selectedHostId,
        this.selectedAgentId,
        JSON.stringify(opts)
      );
      const exported = JSON.parse(json) as ExportedTranscriptDto;
      if (exported.content.length === 0) {
        this.showToast('Nothing to export yet', false);
        return;
      }
      this.copyToClipboard(
        exported.content,
        $r('app.string.header_copied_transcript')
      );
    } catch (err) {
      orbitLogWarn('OrbitStore', 'exportAgentTranscriptJson failed', err as Object);
      this.showToast((err as Error).message || 'Export failed', true);
    }
  }

  // 2. Side Question (`/btw`) Sheet

  public openSideQuestionSheet(): void {
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    this.openSidePanelToolTab('side_question', null, 'user');
    this.triggerHapticPreset('selection');
  }

  public clearSideQuestion(): void {
    this.sideQuestionGen += 1;
    this.sideQuestionActive = false;
    this.sideQuestionStreaming = false;
    this.sideQuestionPrompt = '';
    this.sideQuestionAnswer = '';
    this.sideQuestionError = '';
  }

  // 3. Archived Sessions

  public openArchivedSessions(): void {
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    if (this.bridge !== null) {
      void this.refreshAllHostsForArchivedAsync();
    }
    this.shellStore.openModal({
      kind: 'archived',
      hostId: this.selectedHostId
    });
    this.triggerHapticPreset('selection');
  }

  public allArchivedSessions(): ArchivedSessionEntryDto[] {
    // Establish reactive V2 dependencies on host details and fleet host list.
    const _rev = this.fleetStore.hostDetailRevision;
    const _hostCount = this.hosts.length;
    if (_rev < 0 || _hostCount < 0) {
      return [];
    }
    const result: ArchivedSessionEntryDto[] = [];
    const seen: Set<string> = new Set<string>();
    const hosts = this.hosts;
    for (let h = 0; h < hosts.length; h += 1) {
      const host = hosts[h];
      const detail = this.fleetStore.getCachedHostDetail(host.host_id);
      if (detail === null) {
        continue;
      }
      for (let i = 0; i < detail.agents.length; i += 1) {
        const ag = detail.agents[i];
        const hasArchivedTs = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0;
        if (!hasArchivedTs && ag.status.state !== 'closed') {
          continue;
        }
        const key = `${host.host_id}::${ag.agent_id}`;
        if (seen.has(key)) {
          continue;
        }
        seen.add(key);
        result.push({
          hostId: host.host_id,
          hostName: host.display_name,
          agent: ag
        });
      }
    }
    if (hosts.length === 0 && this.currentHostDetail !== null && this.selectedHostId.length > 0) {
      const fallbackHostName = this.currentHostDetail.host.display_name;
      for (let i = 0; i < this.currentHostDetail.agents.length; i += 1) {
        const ag = this.currentHostDetail.agents[i];
        const hasArchivedTs = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0;
        if (hasArchivedTs || ag.status.state === 'closed') {
          result.push({
            hostId: this.selectedHostId,
            hostName: fallbackHostName,
            agent: ag
          });
        }
      }
    }
    result.sort((a: ArchivedSessionEntryDto, b: ArchivedSessionEntryDto): number => {
      const bMs = parseRfc3339Ms(b.agent.archived_at_rfc3339 ?? b.agent.updated_at_rfc3339);
      const aMs = parseRfc3339Ms(a.agent.archived_at_rfc3339 ?? a.agent.updated_at_rfc3339);
      return bMs - aMs;
    });
    return result;
  }

  public totalArchivedSessionsCount(): number {
    const _rev = this.fleetStore.hostDetailRevision;
    const _hostCount = this.hosts.length;
    if (_rev < 0 || _hostCount < 0) {
      return 0;
    }
    let count = 0;
    const seen: Set<string> = new Set<string>();
    const hosts = this.hosts;
    for (let h = 0; h < hosts.length; h += 1) {
      const host = hosts[h];
      const detail = this.fleetStore.getCachedHostDetail(host.host_id);
      if (detail === null) {
        continue;
      }
      for (let i = 0; i < detail.agents.length; i += 1) {
        const ag = detail.agents[i];
        const hasArchivedTs = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0;
        if (!hasArchivedTs && ag.status.state !== 'closed') {
          continue;
        }
        const key = `${host.host_id}::${ag.agent_id}`;
        if (seen.has(key)) {
          continue;
        }
        seen.add(key);
        count += 1;
      }
    }
    if (hosts.length === 0 && this.currentHostDetail !== null && this.selectedHostId.length > 0) {
      for (let i = 0; i < this.currentHostDetail.agents.length; i += 1) {
        const ag = this.currentHostDetail.agents[i];
        const hasArchivedTs = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0;
        if (hasArchivedTs || ag.status.state === 'closed') {
          count += 1;
        }
      }
    }
    return count;
  }

  public archivedAgents(): AgentCardDto[] {
    const detail = this.currentHostDetail;
    if (detail === null) {
      return [];
    }
    const result: AgentCardDto[] = [];
    for (let i = 0; i < detail.agents.length; i++) {
      const ag = detail.agents[i];
      const hasArchivedTs = ag.archived_at_rfc3339 !== undefined &&
        ag.archived_at_rfc3339 !== null &&
        ag.archived_at_rfc3339.length > 0;
      if (hasArchivedTs || ag.status.state === 'closed') {
        result.push(ag);
      }
    }
    return result;
  }

  public async refreshAllHostsForArchivedAsync(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    const hostIds: string[] = [];
    for (let i = 0; i < this.hosts.length; i += 1) {
      const id = this.hosts[i].host_id.trim();
      if (id.length > 0 && hostIds.indexOf(id) < 0) {
        hostIds.push(id);
      }
    }
    if (hostIds.length === 0 && this.selectedHostId.trim().length > 0) {
      hostIds.push(this.selectedHostId.trim());
    }
    if (hostIds.length === 0) {
      return;
    }
    const jobs: Promise<HostDetailDto | null>[] = [];
    for (let i = 0; i < hostIds.length; i += 1) {
      jobs.push(this.fleetStore.reloadHostAsync(hostIds[i]));
    }
    await Promise.all(jobs);
    this.syncLiveClockState();
  }

  public unarchiveSession(
    agentId: string,
    hostIdOverride?: string,
    silentToast: boolean = false
  ): boolean {
    const targetHost = (hostIdOverride !== undefined && hostIdOverride.trim().length > 0)
      ? hostIdOverride.trim()
      : this.selectedHostId;
    if (this.bridge === null || targetHost.length === 0 || agentId.length === 0) {
      return false;
    }
    try {
      this.bridge.unarchiveAgent(targetHost, agentId);
      this.clearArchivedSubagentLocalMark(targetHost, agentId);
      this.reloadHost(targetHost);
      this.refreshSidebarAsync();
      if (!silentToast) {
        this.showToastResource($r('app.string.archived_toast_restored'), false);
      }
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'unarchiveSession failed', err as Object);
      this.showToastResource($r('app.string.archived_toast_restore_failed'), true);
      return false;
    }
  }

  public restoreAndOpenArchivedSession(agentId: string, hostIdOverride?: string): boolean {
    const targetHost = (hostIdOverride !== undefined && hostIdOverride.trim().length > 0)
      ? hostIdOverride.trim()
      : this.selectedHostId;
    const ok = this.unarchiveSession(agentId, targetHost, false);
    if (!ok) {
      return false;
    }
    if (
      this.shellStore.isModalKindOpen('archived') ||
      this.shellStore.isModalKindOpen('host_settings')
    ) {
      this.shellStore.closeModal();
    }
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    this.selectAgentOnHost(targetHost, agentId, true);
    return true;
  }

  public deleteSessionPermanently(
    agentId: string,
    hostIdOverride?: string,
    silentToast: boolean = false
  ): boolean {
    const targetHost = (hostIdOverride !== undefined && hostIdOverride.trim().length > 0)
      ? hostIdOverride.trim()
      : this.selectedHostId;
    if (this.bridge === null || targetHost.length === 0 || agentId.length === 0) {
      return false;
    }
    try {
      this.bridge.deleteAgent(targetHost, agentId);
      this.disposeDraftExtrasForScope(targetHost, agentId);
      const scopeKey = this.sidePanelStore.scopeKeyFor(targetHost, agentId);
      this.dropScopeAndRevokeSideQuestion(scopeKey);
      this.sidePanelStore.removeSubagentTabs(targetHost, agentId);
      if (this.selectedHostId === targetHost && this.selectedAgentId === agentId) {
        this.startNewSessionDraft();
      }
      this.reloadHost(targetHost);
      this.refreshSidebarAsync();
      if (!silentToast) {
        this.showToastResource($r('app.string.archived_toast_deleted'), false);
      }
      this.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteSessionPermanently failed', err as Object);
      this.showToastResource($r('app.string.archived_toast_delete_failed'), true);
      return false;
    }
  }

  public deleteArchivedSessionsBatch(targets: ArchivedSessionDeleteTarget[]): number {
    if (this.bridge === null || targets.length === 0) {
      return 0;
    }
    let deletedCount = 0;
    const touchedHosts: Set<string> = new Set<string>();
    let resetActiveSession = false;
    for (let i = 0; i < targets.length; i += 1) {
      const targetHost = targets[i].hostId.trim();
      const agentId = targets[i].agentId.trim();
      if (targetHost.length === 0 || agentId.length === 0) {
        continue;
      }
      try {
        this.bridge.deleteAgent(targetHost, agentId);
        this.disposeDraftExtrasForScope(targetHost, agentId);
        const scopeKey = this.sidePanelStore.scopeKeyFor(targetHost, agentId);
        this.dropScopeAndRevokeSideQuestion(scopeKey);
        this.sidePanelStore.removeSubagentTabs(targetHost, agentId);
        if (this.selectedHostId === targetHost && this.selectedAgentId === agentId) {
          resetActiveSession = true;
        }
        touchedHosts.add(targetHost);
        deletedCount += 1;
      } catch (err) {
        orbitLogWarn('OrbitStore', `deleteArchivedSessionsBatch failed for ${agentId}`, err as Object);
      }
    }
    if (resetActiveSession) {
      this.startNewSessionDraft();
    }
    touchedHosts.forEach((hId: string): void => {
      this.reloadHost(hId);
    });
    if (deletedCount > 0) {
      this.refreshSidebarAsync();
      this.showToastResource(
        deletedCount === 1
          ? $r('app.string.archived_toast_deleted')
          : $r('app.string.archived_toast_deleted_batch', deletedCount),
        false
      );
      this.triggerHapticPreset('warning');
    } else {
      this.showToastResource($r('app.string.archived_toast_delete_failed'), true);
    }
    return deletedCount;
  }

  // 4. Mission Workspace Shared Board (`BOARD.md`) & Peers

  public activeWorkspaceId(): string {
    if (this.currentAgent !== null && this.currentAgent.workspace_id.length > 0) {
      return this.currentAgent.workspace_id;
    }
    const detail = this.currentHostDetail;
    if (detail !== null) {
      for (let i = 0; i < detail.workspaces.length; i++) {
        if (cwdPathsEquivalent(detail.workspaces[i].cwd, this.activeCwd)) {
          return detail.workspaces[i].workspace_id;
        }
      }
      if (detail.workspaces.length > 0) {
        return detail.workspaces[0].workspace_id;
      }
    }
    return '';
  }

  public activeWorkspaceInfo(): WorkspaceDto | null {
    const wsId = this.activeWorkspaceId();
    const detail = this.currentHostDetail;
    if (detail === null || wsId.length === 0) {
      return null;
    }
    for (let i = 0; i < detail.workspaces.length; i++) {
      if (detail.workspaces[i].workspace_id === wsId) {
        return detail.workspaces[i];
      }
    }
    return null;
  }

  public activeWorkspacePeers(): AgentCardDto[] {
    const wsId = this.activeWorkspaceId();
    const detail = this.currentHostDetail;
    if (detail === null || wsId.length === 0) {
      return [];
    }
    const peers: AgentCardDto[] = [];
    for (let i = 0; i < detail.agents.length; i++) {
      const ag = detail.agents[i];
      const archived = ag.archived_at_rfc3339 !== undefined &&
        ag.archived_at_rfc3339 !== null &&
        ag.archived_at_rfc3339.length > 0;
      if (ag.workspace_id === wsId && !archived && ag.status.state !== 'closed') {
        peers.push(ag);
      }
    }
    return peers;
  }

  private resetWorkspaceBoardState(): void {
    this.workspaceBoardContent = '';
    this.workspaceBoardRevision = 0;
    this.workspaceBoardUpdatedBy = '';
    this.workspaceBoardPath = '';
    this.workspaceEvents = [];
  }

  private syncActiveWorkspaceBoardFromDetail(detail: HostDetailDto): void {
    const wsId = this.activeWorkspaceId();
    if (wsId.length === 0) {
      this.resetWorkspaceBoardState();
      return;
    }
    if (detail.workspace_boards !== undefined && detail.workspace_boards[wsId] !== undefined) {
      const snap = detail.workspace_boards[wsId];
      this.workspaceBoardContent = snap.content;
      this.workspaceBoardRevision = snap.revision;
      this.workspaceBoardUpdatedBy = snap.updated_by ?? '';
      this.workspaceBoardPath = snap.board_path ?? '';
    } else {
      this.workspaceBoardContent = '';
      this.workspaceBoardRevision = 0;
      this.workspaceBoardUpdatedBy = '';
      this.workspaceBoardPath = '';
    }
    if (detail.workspace_events !== undefined && detail.workspace_events[wsId] !== undefined) {
      this.workspaceEvents = detail.workspace_events[wsId];
    } else {
      this.workspaceEvents = [];
    }
  }

  public openWorkspaceBoard(): void {
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    this.openSidePanelToolTab('board', null, 'user');
    this.triggerHapticPreset('selection');
  }

  public refreshWorkspaceBoard(): void {
    const wsId = this.activeWorkspaceId();
    if (this.bridge === null || this.selectedHostId.length === 0 || wsId.length === 0) {
      this.resetWorkspaceBoardState();
      return;
    }
    try {
      this.bridge.fetchWorkspaceBoard(this.selectedHostId, wsId);
      this.bridge.fetchWorkspaceEvents(this.selectedHostId, wsId, 30);
      const snapJson = this.bridge.workspaceBoardJson(this.selectedHostId, wsId);
      const snap = JSON.parse(snapJson) as WorkspaceBoardSnapshotDto | null;
      if (snap !== null) {
        this.workspaceBoardContent = snap.content;
        this.workspaceBoardRevision = snap.revision;
        this.workspaceBoardUpdatedBy = snap.updated_by ?? '';
        this.workspaceBoardPath = snap.board_path ?? '';
      } else {
        this.workspaceBoardContent = '';
        this.workspaceBoardRevision = 0;
        this.workspaceBoardUpdatedBy = '';
        this.workspaceBoardPath = '';
      }
      const eventsJson = this.bridge.workspaceEventsJson(this.selectedHostId, wsId);
      this.workspaceEvents = JSON.parse(eventsJson) as WorkspaceEventRecordDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'refreshWorkspaceBoard failed', err as Object);
    }
  }

  public saveWorkspaceBoard(content: string): void {
    const wsId = this.activeWorkspaceId();
    if (this.bridge === null || this.selectedHostId.length === 0 || wsId.length === 0) {
      this.showToast('No active workspace selected', true);
      return;
    }
    try {
      this.bridge.updateWorkspaceBoard(
        this.selectedHostId,
        wsId,
        content,
        null,
        'harmony-user'
      );
      this.workspaceBoardContent = content;
      this.workspaceBoardRevision += 1;
      this.showToast('Saved BOARD.md', false);
      this.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'saveWorkspaceBoard failed', err as Object);
      this.showToast('Failed to save BOARD.md', true);
    }
  }

  public resolveWorkspaceConflict(
    workspaceId: string,
    filePath?: string | null,
    resolution?: string | null,
    hostId?: string | null
  ): void {
    const resolvedHost = (hostId !== undefined && hostId !== null && hostId.trim().length > 0)
      ? hostId.trim()
      : this.selectedHostId;
    const cleanWsId = workspaceId.trim();
    if (this.bridge === null || resolvedHost.length === 0 || cleanWsId.length === 0) {
      return;
    }
    const cleanFile = filePath !== undefined && filePath !== null && filePath.trim().length > 0
      ? filePath.trim()
      : null;
    const cleanRes = resolution !== undefined && resolution !== null && resolution.trim().length > 0
      ? resolution.trim()
      : null;
    try {
      this.bridge.resolveWorkspaceConflict(resolvedHost, cleanWsId, cleanFile, cleanRes);
      this.bridge.fetchWorkspaceEvents(resolvedHost, cleanWsId, 60);
      this.showToastResource($r('app.string.board_conflictResolvedToast'), false);
      this.triggerHapticPreset('selection');
      if (resolvedHost === this.selectedHostId && cleanWsId === this.activeWorkspaceId()) {
        this.refreshWorkspaceBoard();
      }
      this.panelDataRevision += 1;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resolveWorkspaceConflict failed', err as Object);
    }
  }

  public spawnWorkspacePeer(handle: string, prompt: string, provider: string): boolean {
    const wsId = this.activeWorkspaceId();
    const cleanPrompt = prompt.trim();
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      wsId.length === 0 ||
      cleanPrompt.length === 0
    ) {
      this.showToast(wsId.length === 0 ? 'No active workspace selected' : 'Enter a prompt to spawn a peer', true);
      return false;
    }
    const cleanHandle = handle.trim();
    const req: SpawnWorkspacePeerRequestDto = {
      host_id: this.selectedHostId,
      workspace_id: wsId,
      cwd: this.activeCwd,
      provider: provider.length > 0 ? provider : this.composerProvider,
      model: null,
      effort: null,
      mode: this.resolveInheritedNonPlanMode(),
      initial_prompt: cleanPrompt,
      handle: cleanHandle.length > 0 ? cleanHandle : null
    };
    try {
      const optId = this.bridge.spawnWorkspacePeerJson(JSON.stringify(req));
      this.reloadHost(this.selectedHostId);
      if (optId.length > 0) {
        this.showToast(
          cleanHandle.length > 0 ? `Spawned @${cleanHandle}` : 'Spawned workspace peer',
          false
        );
      }
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'spawnWorkspacePeer failed', err as Object);
      this.showToast((err as Error).message || 'Failed to spawn peer', true);
      return false;
    }
  }

  // 5. Automations: Schedules, Conditional Timers, Goals, Monitors & Workflows

  public openAutomationsSheet(hostId?: string): void {
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    const targetHost = hostId !== undefined && hostId.trim().length > 0
      ? hostId.trim()
      : this.selectedHostId;
    this.shellStore.openModal({
      kind: 'automations',
      hostId: targetHost,
      agentId: this.selectedAgentId.trim().length > 0 ? this.selectedAgentId : undefined,
      cwd: this.activeCwd.trim().length > 0 ? this.activeCwd : undefined
    });
    this.triggerHapticPreset('selection');
  }

  private async settleAutomationJson(promise: Promise<string>, label: string): Promise<string | null> {
    try {
      return await promise;
    } catch (err) {
      orbitLogWarn('OrbitStore', `${label} failed`, err as Object);
      return null;
    }
  }

  public async refreshAutomations(): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    const hostId = this.selectedHostId;
    const seq = ++this.automationsRefreshSeq;
    this.automationsLoading = true;
    try {
      this.bridge.refreshHost(hostId);
      this.reloadHost(hostId);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'refreshAutomations host refresh failed', err as Object);
    }

    // Snapshot every goal's write + committed versions AND allocate a shared per-host monotonic
    // `readSeq` AFTER the synchronous `reloadHost(hostId)` and immediately BEFORE dispatching the
    // async `listGoalRunsJson` RPC so `HostDetail` and `automations` reads strictly order against
    // each other (R3-05 / R4-05 / R7-06).
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    const bridgeRef = this.bridge;
    const settled: (string | null)[] = await Promise.all<string | null>([
      this.settleAutomationJson(
        bridgeRef.listConditionalTimersJson(hostId, null, true),
        'listConditionalTimersJson'
      ),
      this.settleAutomationJson(
        bridgeRef.listGoalRunsJson(hostId, null),
        'listGoalRunsJson'
      ),
      this.settleAutomationJson(
        bridgeRef.listMonitorWatchesJson(hostId, null),
        'listMonitorWatchesJson'
      ),
      this.settleAutomationJson(
        bridgeRef.listWorkflowRunsJson(hostId, true),
        'listWorkflowRunsJson'
      )
    ]);

    if (this.selectedHostId !== hostId || seq !== this.automationsRefreshSeq) {
      return;
    }

    if (settled[0] !== null) {
      try {
        this.conditionalTimers = JSON.parse(settled[0]) as ConditionalTimerRecordDto[];
      } catch (err) {
        orbitLogWarn('OrbitStore', 'parse conditionalTimers failed', err as Object);
      }
    }
    if (settled[1] !== null) {
      try {
        const refreshedGoals = JSON.parse(settled[1]) as GoalRunRecordDto[];
        this.goalRuns = mergeGoalRunsPreservingNewerWrites(
          hostId,
          this.goalRuns,
          refreshedGoals,
          this.goalWriteVersionByKey,
          this.goalCommittedVersionByKey,
          goalReadStart,
          this.inFlightGoalWritesByKey,
          this.pendingServerGoalByKey,
          this.lastAppliedGoalListReadSeqByHost
        );
      } catch (err) {
        orbitLogWarn('OrbitStore', 'parse goalRuns failed', err as Object);
      }
    }
    if (settled[2] !== null) {
      try {
        this.monitorWatches = JSON.parse(settled[2]) as MonitorWatchRecordDto[];
      } catch (err) {
        orbitLogWarn('OrbitStore', 'parse monitorWatches failed', err as Object);
      }
    }
    if (settled[3] !== null) {
      try {
        this.workflowRuns = JSON.parse(settled[3]) as WorkflowRunRecordDto[];
      } catch (err) {
        orbitLogWarn('OrbitStore', 'parse workflowRuns failed', err as Object);
      }
    }

    this.automationsLoading = false;
  }

  public createSchedule(
    name: string,
    cronExpr: string,
    prompt: string,
    provider: string,
    useWorktree: boolean
  ): boolean {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      this.showToast('Select a host first', true);
      return false;
    }
    const cleanName = name.trim();
    const cleanCron = cronExpr.trim();
    const cleanPrompt = prompt.trim();
    if (cleanName.length === 0 || cleanCron.length === 0 || cleanPrompt.length === 0) {
      this.showToast('Name, cron expression, and prompt are required', true);
      return false;
    }
    const payload: CreateSchedulePayloadDto = {
      host_id: this.selectedHostId,
      name: cleanName,
      cron_expr: cleanCron,
      prompt: cleanPrompt,
      cwd: this.activeCwd,
      provider: provider.length > 0 ? provider : this.composerProvider,
      model: this.composerModel.trim().length > 0 ? this.composerModel.trim() : null,
      effort: this.composerEffort.trim().length > 0 ? this.composerEffort.trim() : null,
      mode: this.resolveInheritedNonPlanMode(),
      worktree: useWorktree,
      archive_on_finish: true,
      max_runs: null
    };
    try {
      this.bridge.createScheduleJson(JSON.stringify(payload));
      this.showToast(`Created schedule "${cleanName}"`, false);
      this.bridge.refreshHost(this.selectedHostId);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createScheduleJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to create schedule', true);
      return false;
    }
  }

  public pauseSchedule(scheduleId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.pauseSchedule(this.selectedHostId, scheduleId);
      this.showToast('Schedule paused', false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pauseSchedule failed', err as Object);
      this.showToast((err as Error).message || 'Failed to pause schedule', true);
    }
  }

  public resumeSchedule(scheduleId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.resumeSchedule(this.selectedHostId, scheduleId);
      this.showToast('Schedule resumed', false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resumeSchedule failed', err as Object);
      this.showToast((err as Error).message || 'Failed to resume schedule', true);
    }
  }

  public runScheduleOnce(scheduleId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.runScheduleOnce(this.selectedHostId, scheduleId);
      this.showToast('Triggered schedule run', false);
      this.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'runScheduleOnce failed', err as Object);
      this.showToast((err as Error).message || 'Failed to trigger schedule', true);
    }
  }

  public deleteSchedule(scheduleId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.deleteSchedule(this.selectedHostId, scheduleId);
      this.reloadHost(this.selectedHostId);
      this.showToast('Schedule deleted', false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteSchedule failed', err as Object);
      this.showToast((err as Error).message || 'Failed to delete schedule', true);
    }
  }

  public async cancelConditionalTimer(timerId: string): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || timerId.length === 0) {
      return;
    }
    const hostId = this.selectedHostId;
    try {
      const json = await this.bridge.cancelConditionalTimerJson(hostId, timerId);
      if (this.selectedHostId !== hostId) {
        return;
      }
      const updated = JSON.parse(json) as ConditionalTimerRecordDto;
      const next: ConditionalTimerRecordDto[] = [];
      for (let i = 0; i < this.conditionalTimers.length; i++) {
        if (this.conditionalTimers[i].timer_id === updated.timer_id) {
          next.push(updated);
        } else {
          next.push(this.conditionalTimers[i]);
        }
      }
      this.conditionalTimers = next;
      this.showToast('Timer canceled', false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cancelConditionalTimer failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to cancel timer', true);
      }
    }
  }

  public async fireConditionalTimerNow(timerId: string): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || timerId.length === 0) {
      return;
    }
    const hostId = this.selectedHostId;
    try {
      await this.bridge.fireConditionalTimerNowJson(hostId, timerId);
      if (this.selectedHostId !== hostId) {
        return;
      }
      this.showToast('Timer fired', false);
      this.triggerHapticPreset('action');
      await this.refreshAutomations();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'fireConditionalTimerNow failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to fire timer', true);
      }
    }
  }

  public async controlGoalRun(goalId: string, action: string): Promise<void> {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      goalId.length === 0 ||
      this.goalControlBusyId === goalId
    ) {
      return;
    }
    const hostId = this.selectedHostId;
    this.goalControlBusyId = goalId;
    const writeVersion = this.bumpGoalWriteVersion(hostId, goalId);
    const vKey = this.goalVersionKey(hostId, goalId);
    this.inFlightGoalWritesByKey.set(vKey, (this.inFlightGoalWritesByKey.get(vKey) ?? 0) + 1);
    let writeCommitted = false;
    const req: ControlGoalRunRequestDto = {
      host_id: hostId,
      goal_id: goalId,
      action: action
    };
    try {
      const json = await this.bridge.controlGoalRunJson(JSON.stringify(req));
      if (this.selectedHostId !== hostId || !this.isLatestGoalWriteVersion(hostId, goalId, writeVersion)) {
        return;
      }
      const updated = JSON.parse(json) as GoalRunRecordDto;
      const next: GoalRunRecordDto[] = [];
      let replaced = false;
      for (let i = 0; i < this.goalRuns.length; i++) {
        if (this.goalRuns[i].goal_id === updated.goal_id) {
          next.push(updated);
          replaced = true;
        } else {
          next.push(this.goalRuns[i]);
        }
      }
      if (!replaced) {
        next.push(updated);
      }
      this.goalRuns = next;
      this.syncLiveClockState();
      this.pendingServerGoalByKey.delete(vKey);
      this.bumpGoalCommittedVersion(hostId, goalId);
      writeCommitted = true;
      const label = action === 'pause'
        ? 'Goal paused'
        : (action === 'resume' ? 'Goal resumed' : (action === 'cancel' ? 'Goal stopped' : 'Goal verifying'));
      this.showToast(label, false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'controlGoalRun failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to update goal', true);
      }
    } finally {
      if (this.goalControlBusyId === goalId) {
        this.goalControlBusyId = '';
      }
      const rem = (this.inFlightGoalWritesByKey.get(vKey) ?? 1) - 1;
      if (rem > 0) {
        this.inFlightGoalWritesByKey.set(vKey, rem);
      } else {
        this.inFlightGoalWritesByKey.delete(vKey);
      }
      if (rem <= 0 && !writeCommitted && this.selectedHostId === hostId) {
        this.goalRuns = applyPendingServerGoalOnWriteFailure(
          hostId,
          goalId,
          this.goalRuns,
          this.goalCommittedVersionByKey,
          this.inFlightGoalWritesByKey,
          this.pendingServerGoalByKey,
          this.lastAppliedGoalListReadSeqByHost
        );
      }
    }
  }

  public async stopMonitorWatch(monitorId: string): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || monitorId.length === 0) {
      return;
    }
    const hostId = this.selectedHostId;
    const req: StopMonitorWatchRequestDto = {
      host_id: hostId,
      monitor_id: monitorId
    };
    try {
      const json = await this.bridge.stopMonitorWatchJson(JSON.stringify(req));
      if (this.selectedHostId !== hostId) {
        return;
      }
      const updated = JSON.parse(json) as MonitorWatchRecordDto;
      const next: MonitorWatchRecordDto[] = [];
      for (let i = 0; i < this.monitorWatches.length; i++) {
        if (this.monitorWatches[i].monitor_id === updated.monitor_id) {
          next.push(updated);
        } else {
          next.push(this.monitorWatches[i]);
        }
      }
      this.monitorWatches = next;
      this.showToast('Monitor stopped', false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'stopMonitorWatch failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to stop monitor', true);
      }
    }
  }

  public async cancelWorkflowRun(runId: string): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || runId.length === 0) {
      return;
    }
    const hostId = this.selectedHostId;
    const req: CancelWorkflowRunRequestDto = {
      host_id: hostId,
      run_id: runId
    };
    try {
      const json = await this.bridge.cancelWorkflowRunJson(JSON.stringify(req));
      if (this.selectedHostId !== hostId) {
        return;
      }
      const updated = JSON.parse(json) as WorkflowRunRecordDto;
      const next: WorkflowRunRecordDto[] = [];
      for (let i = 0; i < this.workflowRuns.length; i++) {
        if (this.workflowRuns[i].run_id === updated.run_id) {
          next.push(updated);
        } else {
          next.push(this.workflowRuns[i]);
        }
      }
      this.workflowRuns = next;
      this.showToast('Workflow canceled', false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cancelWorkflowRun failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to cancel workflow', true);
      }
    }
  }

  // 6. Cloud Sync (Orbit Cloud Sync E2EE) & 7. Push Kit (delegated to OrbitCloudSyncAndPushStore)

  public refreshCloudSyncStatus(): void {
    this.cloudSyncStore.refreshCloudSyncStatus();
  }

  public generateCloudSyncPassphrase(): string {
    return this.cloudSyncStore.generateCloudSyncPassphrase();
  }

  public cloudSyncSetServerUrl(serverUrl: string | null): boolean {
    return this.cloudSyncStore.cloudSyncSetServerUrl(serverUrl);
  }

  public async cloudSyncUnlockWithPassphrase(passphrase: string): Promise<boolean> {
    return await this.cloudSyncStore.cloudSyncUnlockWithPassphrase(passphrase);
  }

  public async cloudSyncNow(): Promise<void> {
    await this.cloudSyncStore.cloudSyncNow();
  }

  public cloudSyncSetAutoSync(enabled: boolean): void {
    this.cloudSyncStore.cloudSyncSetAutoSync(enabled);
  }

  public cloudSyncDisconnect(clearLocalHosts: boolean): void {
    this.cloudSyncStore.cloudSyncDisconnect(clearLocalHosts);
  }

  public registerPushTokenSilently(): void {
    this.cloudSyncStore.registerPushTokenSilently();
  }

  public async syncPushTokenToAllHosts(force: boolean = false): Promise<void> {
    await this.cloudSyncStore.syncPushTokenToAllHosts(force);
  }

  public async loadPushPreferencesScoped(hostId: string): Promise<OrbitScopedActionOutcome<PushPreferencesDto>> {
    return await this.cloudSyncStore.loadPushPreferencesScoped(hostId);
  }

  public async updatePushPreferences(
    hostId: string,
    field: PushPreferenceField,
    value: boolean
  ): Promise<OrbitScopedActionOutcome<PushPreferencesDto>> {
    return await this.cloudSyncStore.updatePushPreferences(hostId, field, value);
  }

  public async sendTestPushNotificationScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.cloudSyncStore.sendTestPushNotificationScoped(hostId);
  }

  public async sendTestPushNotification(): Promise<void> {
    const targetHost = this.selectedHostId.trim();
    const originEpoch = this.hostSelectionEpoch;
    if (this.bridge === null || targetHost.length === 0) {
      this.showToastResource($r('app.string.toast_connect_host_first'), true);
      return;
    }
    const res = await this.cloudSyncStore.sendTestPushNotificationScoped(targetHost);
    if (this.selectedHostId.trim() !== targetHost || this.hostSelectionEpoch !== originEpoch) {
      return;
    }
    if (res.ok) {
      this.showToastResource($r('app.string.toast_test_push_sent'), false);
      this.triggerHapticPreset('action');
    } else {
      this.showToastResource($r('app.string.toast_test_push_failed'), true, res.errorDetail);
      this.triggerHapticPreset('warning');
    }
  }

  public async probeNotificationPermission(): Promise<void> {
    await this.cloudSyncStore.probeNotificationPermission();
  }

  public async requestNotificationPermission(context: common.Context | undefined): Promise<void> {
    await this.cloudSyncStore.requestNotificationPermission(context);
  }

  public async configurePushAndNotifications(context: common.Context | undefined): Promise<void> {
    await this.cloudSyncStore.configurePushAndNotifications(context);
  }

  public async notifyDeepLinkForActiveSession(
    context: common.Context | undefined,
    title: string,
    body: string
  ): Promise<void> {
    await this.cloudSyncStore.notifyDeepLinkForActiveSession(context, title, body, this.selectedAgentId);
  }

  // 8. Global Personal Agent Briefing & Safe Batch Approval

  public openGlobalOverview(): void {
    this.navigationSeq += 1;
    this.openPersonalAgentHome();
  }

  public isCurrentSessionPersonalAgent(): boolean {
    if (this.isNewSessionDraft || this.showPersonalAgentSetup) {
      return false;
    }
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return false;
    }
    const pa = this.personalAgentStore.briefing?.personal_agent ?? null;
    if (pa !== null && pa.host_id === this.selectedHostId && pa.agent_id === this.selectedAgentId) {
      return true;
    }
    const routerStatus = this.personalAgentStore.activeRouterStatus;
    if (
      routerStatus !== null &&
      this.primaryRouterHostId === this.selectedHostId &&
      routerStatus.config.router_agent_id !== null &&
      routerStatus.config.router_agent_id === this.selectedAgentId
    ) {
      return true;
    }
    return false;
  }

  public selectAgentOnHost(hostId: string, agentId: string, markRead: boolean = true): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    const targetHost = cleanHost.length > 0 ? cleanHost : this.selectedHostId;
    if (targetHost.length === 0 || cleanAgent.length === 0) {
      return;
    }
    this.showPersonalAgentSetup = false;
    this.showGlobalOverview = false;
    if (this.selectedHostId !== targetHost) {
      this.selectHostInternal(targetHost, true, false);
    }
    this.selectAgent(cleanAgent);
    if (markRead) {
      this.markAgentRead(targetHost, cleanAgent);
    }
    if (this.isCurrentSessionPersonalAgent()) {
      // Reuse fresh briefing if already loaded on entry (zero trailing duplicate RPC).
      this.personalAgentStore.ensureFreshBriefing();
      this.refreshPersonalAgentActivity(targetHost, 50, null, false);
    }
  }

  public openPersonalAgentHome(): void {
    this.navigationSeq += 1;
    // Reuse fresh briefing when available; fetch once only when missing/stale/invalidated.
    this.personalAgentStore.ensureFreshBriefing();
    const pa = this.personalAgentStore.briefing?.personal_agent ?? null;
    if (pa !== null && pa.host_id.length > 0 && pa.agent_id.length > 0) {
      this.showPersonalAgentSetup = false;
      this.showGlobalOverview = false;
      this.selectAgentOnHost(pa.host_id, pa.agent_id, true);
      if (this.shellStore.breakpoint === 'sm') {
        this.sidebarOpen = false;
      }
      this.triggerHapticPreset('selection');
      return;
    }
    this.showPersonalAgentSetup = true;
    this.showGlobalOverview = false;
    this.briefingViewingOpen = false;
    this.showBriefingSheet = false;
    if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
      this.shellStore.closeModal();
    }
    // Discovery is owned by PersonalAgentSetupCard.aboutToAppear() via coalesced refreshRouterAndMesh().
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.triggerHapticPreset('selection');
  }

  public toggleBriefingPanel(): void {
    const nextOpen = !this.showBriefingPanel;
    this.briefingViewingOpen = nextOpen;
    this.showBriefingPanel = nextOpen;
    if (nextOpen) {
      this.briefingDismissedByUserForPaKey = '';
      this.closeGitInspector();
      if (this.sidePanelStore.isOpen) {
        this.sidePanelStore.dismissPanel();
      }
      this.showBriefingSheet = false;
      if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
        this.shellStore.closeModal();
      }
      this.personalAgentStore.ensureFreshBriefing();
    } else if (this.isCurrentSessionPersonalAgent()) {
      this.briefingDismissedByUserForPaKey = `${this.selectedHostId}::${this.selectedAgentId}`;
    }
    this.triggerHapticPreset('selection');
  }

  public closeBriefingPanel(): void {
    if (this.isCurrentSessionPersonalAgent()) {
      this.briefingDismissedByUserForPaKey = `${this.selectedHostId}::${this.selectedAgentId}`;
    }
    this.briefingViewingOpen = false;
    this.showBriefingPanel = false;
    this.showBriefingSheet = false;
  }

  public openBriefingSheet(): void {
    this.briefingDismissedByUserForPaKey = '';
    this.briefingViewingOpen = true;
    if (this.windowWidthVp >= OrbitTokens.BP_EXPANDED_MIN) {
      // Wide screen uses the 304 vp docked rail exclusively; never open Sheet simultaneously.
      this.showBriefingSheet = false;
      this.closeGitInspector();
      this.showBriefingPanel = true;
      this.personalAgentStore.ensureFreshBriefing();
      this.triggerHapticPreset('selection');
      return;
    }
    this.showBriefingPanel = false;
    this.showBriefingSheet = true;
    this.shellStore.openModal({ kind: 'pa_briefing' });
    this.personalAgentStore.ensureFreshBriefing();
    const pa = this.personalAgentStore.briefing?.personal_agent ?? null;
    if (pa !== null && pa.host_id.length > 0) {
      this.refreshPersonalAgentActivity(pa.host_id, 50, null, false);
    }
    this.triggerHapticPreset('selection');
  }

  public closeBriefingSheet(): void {
    this.showBriefingSheet = false;
    if (this.shellStore.modalRoute?.kind === 'pa_briefing') {
      this.shellStore.closeModal();
    }
    // Only mark user-dismissed when closing on compact width; programmatic Sheet close during
    // a 1023 -> 1024 vp promotion MUST preserve `briefingViewingOpen = true` for the docked rail.
    if (this.windowWidthVp < OrbitTokens.BP_EXPANDED_MIN) {
      if (this.isCurrentSessionPersonalAgent()) {
        this.briefingDismissedByUserForPaKey = `${this.selectedHostId}::${this.selectedAgentId}`;
      }
      this.briefingViewingOpen = false;
      this.showBriefingPanel = false;
    }
  }

  public archiveAgentOnHost(hostId: string, agentId: string): void {
    if (this.bridge === null || hostId.length === 0 || agentId.length === 0) {
      return;
    }
    try {
      this.bridge.archiveAgent(hostId, agentId);
      if (this.selectedHostId === hostId && this.selectedAgentId === agentId) {
        this.startNewSessionDraft();
      }
      this.reloadHostAsync(hostId);
      this.refreshSidebarAsync();
      this.personalAgentStore.refreshBriefing(true);
      this.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'archiveAgentOnHost failed', err as Object);
      this.showToast('Failed to archive session', true);
    }
  }

  public providerCatalogsForHost(hostId: string): ProviderModelCatalogDto[] {
    const detail = hostId.length > 0
      ? this.fleetStore.getCachedHostDetail(hostId)
      : this.currentHostDetail;
    if (detail !== null && detail.provider_catalogs !== undefined && detail.provider_catalogs.length > 0) {
      return detail.provider_catalogs;
    }
    return this.cachedFallbackCatalogs;
  }

  public ensureFreshPersonalAgentBriefing(): void {
    this.personalAgentStore.ensureFreshBriefing();
  }

  public refreshPersonalAgentBriefing(force: boolean = false): void {
    this.personalAgentStore.refreshBriefing(force);
  }

  public async refreshPersonalAgentActivity(
    hostId?: string,
    limit: number = 50,
    sinceMs: number | null = null,
    force: boolean = false
  ): Promise<void> {
    const targetHost = (hostId !== undefined && hostId.trim().length > 0)
      ? hostId.trim()
      : (this.primaryRouterHostId.length > 0 ? this.primaryRouterHostId : this.selectedHostId);
    if (targetHost.length === 0) {
      return;
    }
    await this.personalAgentStore.refreshActivity(targetHost, limit, sinceMs, force);
  }

  public resolveBriefingDecision(item: BriefingDecisionDto, decision: string): void {
    if (this.bridge === null || item.request_id === null || item.request_id.length === 0) {
      return;
    }
    try {
      this.bridge.resolvePermission(item.host_id, item.agent_id, item.request_id, decision);
      this.triggerHapticPreset('action');
      this.reloadFleetAsync();
      this.personalAgentStore.refreshBriefing(true);
      if (this.selectedHostId === item.host_id && this.selectedAgentId === item.agent_id) {
        this.reloadStage();
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resolveBriefingDecision failed', err as Object);
      this.showToast((err as Error).message || 'Approval failed', true);
    }
  }

  public async approveSafeBatchPermissions(
    frozenTargets?: readonly FrozenBatchApprovalTarget[]
  ): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    const liveDecisions = this.personalAgentStore.needsYou;
    const confirmedTargets = frozenTargets !== undefined
      ? frozenTargets
      : snapshotBatchApprovalTargets(liveDecisions);
    const byHost = intersectFrozenBatchTargets(confirmedTargets, liveDecisions);
    if (byHost.size === 0) {
      this.showLocalizedToast(
        $r('app.string.briefing_batchNothingEligible'),
        'No confirmed requests remain eligible',
        false
      );
      return;
    }
    const outcomes: BatchApprovalHostOutcome[] = [];
    const hostIds = Array.from(byHost.keys());
    for (let i = 0; i < hostIds.length; i++) {
      const hid = hostIds[i];
      const batch = byHost.get(hid) ?? [];
      if (batch.length === 0) {
        continue;
      }
      try {
        const rawReceipt = await this.bridge.resolvePermissionsBatchJson(hid, JSON.stringify(batch), 'allow');
        outcomes.push(parseBatchApprovalHostResponse(hid, rawReceipt));
      } catch (err) {
        orbitLogWarn('OrbitStore', `resolvePermissionsBatchJson failed on ${hid}`, err as Object);
        outcomes.push({
          hostId: hid,
          resolvedCount: 0,
          skippedCount: 0,
          firstSkipReason: '',
          failed: true
        });
      }
    }
    const summary = aggregateBatchApprovalOutcomes(outcomes);
    const feedback = classifyBatchApprovalFeedback(summary);
    this.reloadFleetAsync();
    this.personalAgentStore.refreshBriefing(true);
    if (this.selectedAgentId.length > 0) {
      this.reloadStage();
    }
    if (feedback.kind === 'approved_all') {
      this.showLocalizedToast(
        $r('app.string.briefing_batchApprovedCount', feedback.resolvedCount),
        `Approved ${feedback.resolvedCount} safe request(s)`,
        false,
        [feedback.resolvedCount]
      );
      this.triggerHapticPreset('success');
    } else if (feedback.kind === 'approved_with_skipped') {
      this.showLocalizedToast(
        $r('app.string.briefing_batchApprovedWithSkipped', feedback.resolvedCount, feedback.skippedCount),
        `Approved ${feedback.resolvedCount}, skipped ${feedback.skippedCount}`,
        false,
        [feedback.resolvedCount, feedback.skippedCount]
      );
      this.triggerHapticPreset('success');
    } else if (feedback.kind === 'partial_failure') {
      this.showLocalizedToast(
        $r(
          'app.string.briefing_batchPartialFailure',
          feedback.resolvedCount,
          feedback.skippedCount,
          feedback.failedHostCount
        ),
        `Approved ${feedback.resolvedCount}, skipped ${feedback.skippedCount}; ${feedback.failedHostCount} host(s) failed`,
        true,
        [feedback.resolvedCount, feedback.skippedCount, feedback.failedHostCount]
      );
    } else if (feedback.kind === 'skipped_and_failed') {
      const baseMsg = this.resolveResourceText(
        $r('app.string.briefing_batchSkippedAndFailed', feedback.skippedCount, feedback.failedHostCount),
        `Skipped ${feedback.skippedCount} request(s); ${feedback.failedHostCount} host(s) failed`
      )
        .replace(/%1\$d/g, String(feedback.skippedCount))
        .replace(/%2\$d/g, String(feedback.failedHostCount));
      const fullMsg = feedback.firstSkipReason.length > 0
        ? `${baseMsg} (${feedback.firstSkipReason})`
        : baseMsg;
      this.showToast(fullMsg, true);
    } else if (feedback.kind === 'all_skipped') {
      const baseMsg = this.resolveResourceText(
        $r('app.string.briefing_batchAllSkipped'),
        'Skipped %d request(s); none approved'
      ).replace(/%([1-9][0-9]*\$)?d/g, String(feedback.skippedCount));
      const fullMsg = feedback.firstSkipReason.length > 0
        ? `${baseMsg} (${feedback.firstSkipReason})`
        : baseMsg;
      this.showToast(fullMsg, true);
    } else if (feedback.kind === 'failed') {
      this.showLocalizedToast(
        $r('app.string.briefing_batchFailed'),
        'Batch approval failed',
        true
      );
    }
  }

  public submitPersonalAgentPrompt(promptText: string): void {
    const clean = promptText.trim();
    if (clean.length === 0) {
      return;
    }
    // Route to configured Primary Personal Router when available
    if (this.primaryRouterHostId.length > 0) {
      const targetRouter = this.routerHosts.find(
        (h: RouterHostCapabilitiesDto): boolean => h.host_id === this.primaryRouterHostId
      );
      if (targetRouter !== undefined && targetRouter.active_router_agent_id !== undefined &&
        targetRouter.active_router_agent_id !== null && targetRouter.active_router_agent_id.length > 0) {
        this.selectHostInternal(targetRouter.host_id, true, false);
        this.selectAgent(targetRouter.active_router_agent_id);
        this.composerText = clean;
        this.submitComposerPrompt(clean);
        return;
      }
    }
    // Otherwise start a fresh conversation on the active host
    this.startNewSessionDraft();
    this.composerText = clean;
    this.submitComposerPrompt(clean);
  }

  // 9. Codex-Style Voice Dictation in Composer

  public startVoiceDictation(context: common.Context | undefined): void {
    this.voiceDictation.start(context);
  }

  public finishVoiceDictation(): void {
    this.voiceDictation.finish();
  }

  public cancelVoiceDictation(): void {
    this.voiceDictation.cancel(true);
  }

  // 10. Stage Tail Pagination, Plan Approval, Subagents, Stall Recovery & Usage

  public loadOlderHistory(): number {
    const active = this.stageStore.activeSession;
    if (active === null) {
      return 0;
    }
    return this.stageStore.loadOlder(active);
  }

  public async loadOlderHistoryAsync(): Promise<number> {
    const active = this.stageStore.activeSession;
    if (active === null) {
      return 0;
    }
    return await this.stageStore.loadOlderAsync(active);
  }

  public async resolvePlanApproval(
    requestId: string,
    action: string,
    editedPlanMarkdown: string | null,
    feedback: string | null,
    targetMode: string | null,
    hostIdOverride?: string,
    agentIdOverride?: string
  ): Promise<boolean> {
    const originHostId =
      hostIdOverride !== undefined && hostIdOverride.trim().length > 0
        ? hostIdOverride.trim()
        : this.selectedHostId;
    const originAgentId =
      agentIdOverride !== undefined && agentIdOverride.trim().length > 0
        ? agentIdOverride.trim()
        : this.selectedAgentId;
    if (
      this.bridge === null ||
      originHostId.length === 0 ||
      originAgentId.length === 0
    ) {
      return false;
    }
    try {
      await this.bridge.resolvePlanApprovalJson(
        originHostId,
        originAgentId,
        requestId,
        JSON.stringify(action),
        editedPlanMarkdown,
        feedback,
        JSON.stringify(targetMode)
      );
      const stillSameSession =
        this.selectedHostId === originHostId && this.selectedAgentId === originAgentId;
      this.clearResolvingPermission(originHostId, originAgentId, requestId);
      const scopedSession = this.stageStore.getSession(originHostId, originAgentId);
      if (stillSameSession) {
        if (this.stageStore.activeSession !== null) {
          this.stageStore.activeSession.pendingPlanApproval = null;
          this.removePendingPermissionOptimistically(this.stageStore.activeSession, requestId);
        }
        if (scopedSession !== null && scopedSession !== this.stageStore.activeSession) {
          scopedSession.pendingPlanApproval = null;
          this.removePendingPermissionOptimistically(scopedSession, requestId);
        }
        this.stageStore.activePendingPlanApproval = null;
        this.reloadStage();
      } else if (scopedSession !== null) {
        scopedSession.pendingPlanApproval = null;
        this.removePendingPermissionOptimistically(scopedSession, requestId);
        this.stageStore.fetchIncremental(scopedSession, 24).catch((_err: Object): void => {
          // Best-effort refresh for scoped subagent/peer session
        });
      }
      this.showToast(
        action === 'approve_and_build'
          ? 'Plan approved · Building'
          : (action === 'request_changes' ? 'Requested plan revisions' : 'Plan dismissed'),
        false
      );
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resolvePlanApprovalJson failed', err as Object);
      this.showToast((err as Error).message || 'Plan resolution failed', true);
      return false;
    }
  }

  public interruptAndContinueCurrentAgent(hostIdOverride?: string, agentIdOverride?: string): void {
    const targetHostId =
      hostIdOverride !== undefined && hostIdOverride.trim().length > 0
        ? hostIdOverride.trim()
        : this.selectedHostId;
    const targetAgentId =
      agentIdOverride !== undefined && agentIdOverride.trim().length > 0
        ? agentIdOverride.trim()
        : this.selectedAgentId;
    if (this.bridge === null || targetHostId.length === 0 || targetAgentId.length === 0) {
      return;
    }
    try {
      this.bridge.interruptAgentAndContinue(targetHostId, targetAgentId);
      this.showToast('Interrupted & continuing turn', false);
      this.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'interruptAgentAndContinue failed', err as Object);
      this.showToast((err as Error).message || 'Interrupt failed', true);
    }
  }

  public async refreshSessionUsage(): Promise<void> {
    this.sessionUsageReqSeq += 1;
    const reqSeq = this.sessionUsageReqSeq;
    const targetHost = this.selectedHostId;
    const targetAgent = this.selectedAgentId;
    if (this.bridge === null || targetHost.length === 0 || targetAgent.length === 0) {
      this.activeSessionUsage = null;
      return;
    }
    try {
      const json = await this.bridge.getSessionUsageJson(targetHost, targetAgent);
      if (
        reqSeq !== this.sessionUsageReqSeq ||
        targetHost !== this.selectedHostId ||
        targetAgent !== this.selectedAgentId
      ) {
        return;
      }
      this.activeSessionUsage = JSON.parse(json) as SessionUsageDto;
    } catch (_err) {
      if (
        reqSeq === this.sessionUsageReqSeq &&
        targetHost === this.selectedHostId &&
        targetAgent === this.selectedAgentId
      ) {
        this.activeSessionUsage = null;
      }
    }
  }

  public inspectSubagent(sub: SessionSubagentEntryDto): void {
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    const root = this.sidePanelStore.resolveRootScope(this.selectedHostId, this.selectedAgentId);
    const rootHost = root.hostId.length > 0 ? root.hostId : this.selectedHostId;
    const rootAgent = root.rootAgentId !== null ? root.rootAgentId : this.selectedAgentId;
    this.openSubagentEntryInRootScope(rootHost, rootAgent, sub, this.activeCwd);
  }

  public openSubagentEntryInRootScope(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto,
    fallbackCwd: string | null = null
  ): void {
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return;
    }
    this.navigationSeq += 1;
    const navSeq = this.navigationSeq;
    const root = this.sidePanelStore.resolveRootScope(cleanRootHost, cleanRootAgent, true);
    const resolvedRootHost = root.hostId.length > 0 ? root.hostId : cleanRootHost;
    const resolvedRootAgent = root.rootAgentId !== null ? root.rootAgentId : cleanRootAgent;

    const managedChildId = (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0)
      ? sub.child_agent_id.trim()
      : null;
    const providerSubId = (
      sub.provider_subagent_id !== undefined &&
      sub.provider_subagent_id !== null &&
      sub.provider_subagent_id.trim().length > 0
    )
      ? sub.provider_subagent_id.trim()
      : (managedChildId === null ? sub.id : null);

    // Preserve actual child host and direct parent separately from root scope (P0-4).
    const directParentHost = resolveSubagentDirectParentHostId(sub, resolvedRootHost);
    const directParentAgent = resolveSubagentDirectParentAgentId(sub, resolvedRootAgent);
    const actualChildHost = managedChildId !== null
      ? resolveSubagentActualHostId(sub, resolvedRootHost)
      : directParentHost;
    const childCard = managedChildId !== null
      ? this.findAgentCardOnHost(actualChildHost, managedChildId)
      : null;
    const effectiveCwd = (childCard !== null && childCard.cwd.length > 0)
      ? childCard.cwd
      : fallbackCwd;

    const title = sub.role.trim().length > 0 ? sub.role.trim() : 'Subagent';
    // Kick off timeline catchup immediately on tap so network RTT overlaps sheet presentation
    // (and any ancestor-chain hydration) instead of waiting for `aboutToAppear()`.
    this.prewarmSubagentTimelineOnTap(
      actualChildHost,
      managedChildId,
      directParentHost,
      directParentAgent,
      providerSubId
    );
    const hasUnresolvedHost = root.unresolvedHostId !== undefined &&
      root.unresolvedHostId !== null &&
      root.unresolvedHostId.trim().length > 0;
    if (hasUnresolvedHost || root.missingAgentCard === true) {
      this.resolveRootScopeHydratingChainAsync(cleanRootHost, cleanRootAgent, true).then((hydrated: OrbitHydratedRootResult): void => {
        if (navSeq !== this.navigationSeq) {
          return;
        }
        if (hydrated.status !== 'resolved') {
          this.showToast('Unable to load parent session host — tap to retry', true);
          return;
        }
        const finalRootHost = hydrated.hostId;
        const finalRootAgent = hydrated.rootAgentId;
        const tabId = managedChildId !== null
          ? canonicalManagedSubagentTabId(actualChildHost, managedChildId)
          : canonicalProviderSubagentTabId(directParentHost, directParentAgent, providerSubId ?? sub.id);
        const asyncTab: OrbitSidePanelTab = {
          tabId: tabId,
          kind: 'subagent',
          hostId: actualChildHost,
          agentId: managedChildId !== null ? managedChildId : (providerSubId ?? sub.id),
          cwd: effectiveCwd,
          path: null,
          parentHostId: finalRootHost,
          title: title,
          closable: true,
          parentAgentId: finalRootAgent,
          directParentHostId: directParentHost,
          directParentAgentId: directParentAgent,
          childAgentId: managedChildId,
          providerSubagentId: providerSubId,
          subagentCallId: sub.id
        };
        this.sidePanelStore.openSubagentTab(finalRootHost, finalRootAgent, asyncTab, { source: 'user', activate: true });
        this.triggerHapticPreset('selection');
      }).catch((err: Object) => {
        orbitLogWarn('OrbitStore', 'openSubagentEntryInRootScope chain resolution failed', err);
      });
      return;
    }

    const tabId = managedChildId !== null
      ? canonicalManagedSubagentTabId(actualChildHost, managedChildId)
      : canonicalProviderSubagentTabId(directParentHost, directParentAgent, providerSubId ?? sub.id);

    const subTab: OrbitSidePanelTab = {
      tabId: tabId,
      kind: 'subagent',
      hostId: actualChildHost,
      agentId: managedChildId !== null ? managedChildId : (providerSubId ?? sub.id),
      cwd: effectiveCwd,
      path: null,
      parentHostId: resolvedRootHost,
      title: title,
      closable: true,
      parentAgentId: resolvedRootAgent,
      directParentHostId: directParentHost,
      directParentAgentId: directParentAgent,
      childAgentId: managedChildId,
      providerSubagentId: providerSubId,
      subagentCallId: sub.id
    };

    // Subagent Force-Routing Invariant: NEVER switch main Stage away from root agent.
    this.sidePanelStore.openSubagentTab(
      resolvedRootHost,
      resolvedRootAgent,
      subTab,
      { source: 'user', activate: true }
    );
    this.triggerHapticPreset('selection');
  }

  // 11. File Explorer & Code Viewer (Read / Edit / Create / Rename / Delete)

  public getCachedWorkspaceFilesForActiveCwd(): string[] {
    return this.getCachedWorkspaceFilesForScope(this.selectedHostId, this.activeCwd);
  }

  public getCachedWorkspaceFilesForScope(hostId: string, cwd: string): string[] {
    const cleanHost = hostId.trim().length > 0 ? hostId.trim() : this.selectedHostId.trim();
    const cleanCwd = nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : nonBlankPath(this.activeCwd);
    if (
      cleanHost === this.selectedHostId.trim() &&
      cleanCwd === nonBlankPath(this.activeCwd) &&
      this.workspaceFiles.length > 0
    ) {
      return this.workspaceFiles;
    }
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return [];
    }
    try {
      return JSON.parse(this.bridge.workspaceFilesJson(cleanHost, cleanCwd)) as string[];
    } catch (_err) {
      return [];
    }
  }

  public openFileExplorer(
    initialPath?: string,
    cwdOverride?: string,
    hostIdOverride?: string,
    focusLine?: number | null,
    focusEndLine?: number | null
  ): void {
    const cleanCwd = nonBlankPath(cwdOverride);
    const cleanHost = hostIdOverride !== undefined && hostIdOverride.trim().length > 0 ? hostIdOverride.trim() : undefined;
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    const cleanPath = nonBlankPath(initialPath);
    if (cleanPath.length > 0) {
      const targetHost = cleanHost ?? this.selectedHostId;
      const targetCwd = cleanCwd.length > 0 ? cleanCwd : this.activeCwd;
      if ((focusLine === undefined || focusLine === null) && isDirectImagePreviewPath(cleanPath)) {
        this.openWorkspaceImagePreview(targetHost, targetCwd, cleanPath, true);
        return;
      }
      this.openSidePanelFileTab(
        targetHost,
        targetCwd,
        cleanPath,
        focusLine,
        focusEndLine
      );
    } else {
      this.openSidePanelToolTab('files', null, 'user', cleanCwd.length > 0 ? cleanCwd : undefined, cleanHost);
    }
    this.triggerHapticPreset('selection');
  }

  public openFileExplorerScoped(
    hostId: string,
    cwd: string,
    initialPath?: string,
    focusLine?: number | null,
    focusEndLine?: number | null
  ): void {
    const effHost = hostId.trim().length > 0 ? hostId.trim() : this.selectedHostId.trim();
    const effCwd = resolveScopedCwd(effHost, cwd, this.selectedHostId, this.activeCwd);
    if (effHost.length === 0) {
      return;
    }
    if (this.shellStore.breakpoint === 'sm') {
      this.sidebarOpen = false;
    }
    const cleanPath = nonBlankPath(initialPath);
    if (cleanPath.length > 0) {
      if ((focusLine === undefined || focusLine === null) && isDirectImagePreviewPath(cleanPath)) {
        this.openWorkspaceImagePreview(effHost, effCwd, cleanPath, true);
        return;
      }
      this.openSidePanelFileTab(
        effHost,
        effCwd,
        cleanPath,
        focusLine,
        focusEndLine
      );
    } else {
      this.openSidePanelToolTab('files', null, 'user', effCwd.length > 0 ? effCwd : undefined, effHost);
    }
    this.triggerHapticPreset('selection');
  }

  public async openWorkspaceFileInViewer(path: string): Promise<void> {
    this.inspectedFileReqSeq += 1;
    const reqSeq = this.inspectedFileReqSeq;
    const targetHost = this.selectedHostId;
    const targetCwd = this.activeCwd;
    this.inspectedFilePath = path;
    this.fileExplorerBusy = true;
    try {
      const view = await this.readWorkspaceFile(path);
      if (
        reqSeq !== this.inspectedFileReqSeq ||
        targetHost !== this.selectedHostId ||
        targetCwd !== this.activeCwd
      ) {
        return;
      }
      this.inspectedFileView = view;
    } finally {
      if (reqSeq === this.inspectedFileReqSeq) {
        this.fileExplorerBusy = false;
      }
    }
  }

  public async saveWorkspaceFile(path: string, content: string): Promise<boolean> {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    if (this.inspectedFileView !== null && !isWorkspaceFileEditable(this.inspectedFileView)) {
      this.showToast('This file is read-only, binary, or truncated', true);
      return false;
    }
    this.fileExplorerBusy = true;
    try {
      const expectedEtag = this.inspectedFileView?.etag ?? null;
      const outcome = await this.saveScopedWorkspaceFile(
        this.selectedHostId,
        this.activeCwd,
        path,
        content,
        expectedEtag,
        false
      );
      if (outcome.ok) {
        await this.openWorkspaceFileInViewer(path);
        return true;
      }
      return false;
    } finally {
      this.fileExplorerBusy = false;
    }
  }

  public async createWorkspaceEntry(
    path: string,
    isDir: boolean,
    initialContent: string | null
  ): Promise<boolean> {
    const clean = path.trim();
    if (this.bridge === null || this.selectedHostId.length === 0 || clean.length === 0) {
      return false;
    }
    this.fileExplorerBusy = true;
    try {
      const req: CreateWorkspaceEntryRequestDto = {
        host_id: this.selectedHostId,
        cwd: this.activeCwd,
        path: clean,
        is_dir: isDir,
        initial_content: initialContent
      };
      await this.bridge.createWorkspaceEntryJson(JSON.stringify(req));
      this.bridge?.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
      this.reloadWorkspaceFiles();
      this.showToast(`Created ${basenameOfPath(clean)}`, false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createWorkspaceEntryJson failed', err as Object);
      this.showToast((err as Error).message || 'Create failed', true);
      return false;
    } finally {
      this.fileExplorerBusy = false;
    }
  }

  public async renameWorkspaceEntry(oldPath: string, newPath: string): Promise<boolean> {
    const cleanNew = newPath.trim();
    if (this.bridge === null || this.selectedHostId.length === 0 || cleanNew.length === 0) {
      return false;
    }
    this.fileExplorerBusy = true;
    try {
      const req: RenameWorkspaceEntryRequestDto = {
        host_id: this.selectedHostId,
        cwd: this.activeCwd,
        old_path: oldPath,
        new_path: cleanNew
      };
      await this.bridge.renameWorkspaceEntryJson(JSON.stringify(req));
      this.bridge?.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
      this.reloadWorkspaceFiles();
      this.inspectedFilePath = cleanNew;
      await this.openWorkspaceFileInViewer(cleanNew);
      this.showToast(`Renamed to ${basenameOfPath(cleanNew)}`, false);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renameWorkspaceEntryJson failed', err as Object);
      this.showToast((err as Error).message || 'Rename failed', true);
      return false;
    } finally {
      this.fileExplorerBusy = false;
    }
  }

  public async deleteWorkspaceEntry(path: string): Promise<boolean> {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.fileExplorerBusy = true;
    try {
      const req: DeleteWorkspaceEntryRequestDto = {
        host_id: this.selectedHostId,
        cwd: this.activeCwd,
        path: path
      };
      await this.bridge.deleteWorkspaceEntryJson(JSON.stringify(req));
      if (this.inspectedFilePath === path) {
        this.inspectedFilePath = '';
        this.inspectedFileView = null;
      }
      this.bridge?.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
      this.reloadWorkspaceFiles();
      this.showToast(`Deleted ${basenameOfPath(path)}`, false);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteWorkspaceEntryJson failed', err as Object);
      this.showToast((err as Error).message || 'Delete failed', true);
      return false;
    } finally {
      this.fileExplorerBusy = false;
    }
  }

  // 12. Git Write / Commit / PR / Stash / Conflicts / Rebase

  public async gitStagePaths(paths: string[], all: boolean): Promise<boolean> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitStagePathsJson(targetHost, targetCwd, paths, all);
      if (this.isDiffTargetPinned || (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd))) {
        this.pullRefreshGitReview();
      }
      this.showToast(all ? 'Staged all changes' : 'Staged file', false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitStagePathsJson failed', err as Object);
      this.showToast((err as Error).message || 'Stage failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitUnstagePaths(paths: string[], all: boolean): Promise<boolean> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitUnstagePathsJson(targetHost, targetCwd, paths, all);
      if (this.isDiffTargetPinned || (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd))) {
        this.pullRefreshGitReview();
      }
      this.showToast(all ? 'Unstaged all changes' : 'Unstaged file', false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitUnstagePathsJson failed', err as Object);
      this.showToast((err as Error).message || 'Unstage failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitGenerateCommitMessage(): Promise<string> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return '';
    }
    this.gitWriteBusy = true;
    try {
      const json = await this.bridge.gitGenerateCommitMessageJson(targetHost, targetCwd);
      const parsed = JSON.parse(json) as GitGeneratedCommitMessageDto;
      if (parsed.message !== undefined && parsed.message.trim().length > 0) {
        return parsed.message.trim();
      }
      if (parsed.subject !== undefined && parsed.subject.trim().length > 0) {
        const body = (parsed.body ?? '').trim();
        return body.length > 0 ? `${parsed.subject.trim()}\n\n${body}` : parsed.subject.trim();
      }
      return '';
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitGenerateCommitMessageJson failed', err as Object);
      this.showToast((err as Error).message || 'Unable to generate commit message', true);
      return '';
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitCommit(message: string, amend: boolean): Promise<boolean> {
    const clean = message.trim();
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0 || clean.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      const json = await this.bridge.gitCommitJson(targetHost, targetCwd, clean, amend);
      const res = JSON.parse(json) as GitCommitResultDto;
      if (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd)) {
        this.pullRefreshGitReview();
        this.refreshGitCollabStatus();
      }
      this.showToast(`Committed ${res.short_sha}`, false);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitCommitJson failed', err as Object);
      this.showToast((err as Error).message || 'Commit failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async refreshGitCollabStatus(): Promise<void> {
    const hid = this.resolvedDiffHostId();
    if (this.bridge === null || hid.length === 0) {
      return;
    }
    const cwd = this.resolvedDiffCwd();
    this.gitCollabRequestSeq += 1;
    const reqSeq = this.gitCollabRequestSeq;
    const stillCurrent = (): boolean => isGitCollabResponseCurrent(
      reqSeq,
      this.gitCollabRequestSeq,
      hid,
      this.resolvedDiffHostId(),
      cwd,
      this.resolvedDiffCwd(),
      this.resolveHostHomeDir(hid)
    );
    try {
      const prJson = await this.bridge.gitPrStatusJson(hid, cwd);
      if (!stillCurrent()) {
        return;
      }
      this.gitPrStatus = JSON.parse(prJson) as GitPrStatusDto;
    } catch (_e) {
      if (!stillCurrent()) {
        return;
      }
      this.gitPrStatus = null;
    }
    try {
      const stashJson = await this.bridge.gitStashListJson(hid, cwd);
      if (!stillCurrent()) {
        return;
      }
      this.gitStashes = JSON.parse(stashJson) as GitStashEntryDto[];
    } catch (_e) {
      if (!stillCurrent()) {
        return;
      }
      this.gitStashes = [];
    }
    try {
      const confJson = await this.bridge.gitConflictsJson(hid, cwd);
      if (!stillCurrent()) {
        return;
      }
      this.gitConflicts = JSON.parse(confJson) as GitConflictEntryDto[];
    } catch (_e) {
      if (!stillCurrent()) {
        return;
      }
      this.gitConflicts = [];
    }
    try {
      const rebJson = await this.bridge.gitRebaseStatusJson(hid, cwd);
      if (!stillCurrent()) {
        return;
      }
      this.gitRebaseStatus = JSON.parse(rebJson) as GitRebaseStatusDto;
    } catch (_e) {
      if (!stillCurrent()) {
        return;
      }
      this.gitRebaseStatus = null;
    }
  }

  public async gitCreatePr(
    title: string,
    body: string,
    base: string | null,
    draft: boolean
  ): Promise<GitCreatePrResultDto | null> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0 || title.trim().length === 0) {
      return null;
    }
    this.gitWriteBusy = true;
    try {
      const json = await this.bridge.gitCreatePrJson(
        targetHost,
        targetCwd,
        title.trim(),
        body.trim(),
        base !== null && base.trim().length > 0 ? base.trim() : null,
        draft
      );
      const res = JSON.parse(json) as GitCreatePrResultDto;
      if (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd)) {
        this.refreshGitCollabStatus();
      }
      this.showToast(`Created PR: ${res.title}`, false);
      this.triggerHapticPreset('success');
      return res;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitCreatePrJson failed', err as Object);
      this.showToast((err as Error).message || 'Create PR failed', true);
      return null;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitSaveStash(message: string | null, includeUntracked: boolean): Promise<boolean> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitStashSaveJson(targetHost, targetCwd, message, includeUntracked);
      if (this.isDiffTargetPinned || (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd))) {
        this.pullRefreshGitReview();
        this.refreshGitCollabStatus();
      }
      this.showToast('Saved working tree stash', false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Stash failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitPopStash(stashRef: string, expectedOid: string | null): Promise<boolean> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitStashPopJson(targetHost, targetCwd, stashRef, expectedOid);
      if (this.isDiffTargetPinned || (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd))) {
        this.pullRefreshGitReview();
        this.refreshGitCollabStatus();
      }
      this.showToast(`Popped ${stashRef}`, false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Pop stash failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitRebaseContinue(): Promise<boolean> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitRebaseContinueJson(targetHost, targetCwd);
      if (this.isDiffTargetPinned || (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd))) {
        this.pullRefreshGitReview();
        this.refreshGitCollabStatus();
      }
      this.showToast('Continued rebase', false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Rebase continue failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  public async gitRebaseAbort(): Promise<boolean> {
    const targetHost = this.resolvedDiffHostId();
    const targetCwd = this.resolvedDiffCwd();
    if (this.bridge === null || targetHost.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitRebaseAbortJson(targetHost, targetCwd);
      if (this.isDiffTargetPinned || (this.selectedHostId === targetHost && cwdPathsEquivalent(this.activeCwd, targetCwd))) {
        this.pullRefreshGitReview();
        this.refreshGitCollabStatus();
      }
      this.showToast('Aborted rebase', false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Rebase abort failed', true);
      return false;
    } finally {
      this.gitWriteBusy = false;
    }
  }

  // 13. Global Cross-Host Search

  public openGlobalSearch(scopeAgentId?: string): void {
    const cleanAgentId = scopeAgentId !== undefined ? scopeAgentId.trim() : '';
    this.shellStore.openModal({
      kind: 'global_search',
      hostId: this.selectedHostId,
      agentId: cleanAgentId
    });
    this.triggerHapticPreset('selection');
  }

  public runLocalGlobalSearch(query: string): void {
    this.globalSearchSeq += 1;
    const reqSeq = this.globalSearchSeq;
    this.globalSearchQuery = query;
    this.globalSearchScopedAgentId = '';
    const clean = query.trim();
    if (this.bridge === null || clean.length === 0) {
      this.globalSearchHits = [];
      this.globalSearchRemoteQueried = 0;
      this.globalSearchRemoteFailed = 0;
      this.globalSearchBusy = false;
      return;
    }
    const bridgeRef = this.bridge;
    bridgeRef.searchMessagesJsonAsync(clean, 40).then((json: string): void => {
      if (reqSeq !== this.globalSearchSeq) {
        return;
      }
      try {
        this.globalSearchHits = JSON.parse(json) as ConversationSearchHitDto[];
      } catch (err) {
        orbitLogWarn('OrbitStore', 'searchMessagesJsonAsync parse failed', err as Object);
      }
    }).catch((err: Object): void => {
      if (reqSeq !== this.globalSearchSeq) {
        return;
      }
      orbitLogWarn('OrbitStore', 'searchMessagesJsonAsync failed', err);
    });
  }

  public async runRemoteGlobalSearch(
    query: string,
    scopeHostId?: string | null,
    scopeAgentId?: string | null
  ): Promise<void> {
    const clean = query.trim();
    const cleanHost = scopeHostId !== undefined && scopeHostId !== null ? scopeHostId.trim() : '';
    const cleanAgent = scopeAgentId !== undefined && scopeAgentId !== null ? scopeAgentId.trim() : '';
    this.globalSearchSeq += 1;
    const reqSeq = this.globalSearchSeq;
    this.globalSearchQuery = query;
    this.globalSearchScopedAgentId = cleanAgent;
    if (this.bridge === null || clean.length === 0) {
      this.globalSearchBusy = false;
      return;
    }
    this.globalSearchBusy = true;
    try {
      const req: SearchMessagesRequestDto = {
        query: clean,
        host_id: cleanHost.length > 0 ? cleanHost : null,
        agent_id: cleanAgent.length > 0 ? cleanAgent : null,
        limit: 50
      };
      const json = await this.bridge.searchMessagesRemoteJson(JSON.stringify(req));
      if (reqSeq !== this.globalSearchSeq) {
        return;
      }
      const res = JSON.parse(json) as SearchMessagesResponseDto;
      this.globalSearchHits = res.hits ?? [];
      this.globalSearchRemoteQueried = res.remote_hosts_queried ?? 0;
      this.globalSearchRemoteFailed = res.remote_hosts_failed ?? 0;
    } catch (err) {
      if (reqSeq !== this.globalSearchSeq) {
        return;
      }
      orbitLogWarn('OrbitStore', 'searchMessagesRemoteJson failed', err as Object);
      this.showToast((err as Error).message || 'Remote search failed', true);
    } finally {
      if (reqSeq === this.globalSearchSeq) {
        this.globalSearchBusy = false;
      }
    }
  }

  public jumpToSearchHit(hit: ConversationSearchHitDto): void {
    this.showGlobalSearchSheet = false;
    this.openSessionFromDeepLink(hit.host_id, hit.agent_id, '');
    if (hit.is_unloaded) {
      this.loadOlderHistory();
    }
  }

  // 14. Personal Router & Fleet Mesh

  public openRouterMeshSheet(): void {
    this.shellStore.openModal({
      kind: 'host_settings',
      hostId: this.selectedHostId,
      initialPath: 'personal_agent'
    });
    this.refreshRouterAndMesh();
    this.triggerHaptic('selection');
  }

  public async refreshRouterAndMesh(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    if (this.routerDiscoveryInFlight !== null) {
      return this.routerDiscoveryInFlight;
    }
    const work = this.executeRouterAndMeshRefresh();
    this.routerDiscoveryInFlight = work;
    try {
      await work;
    } finally {
      if (this.routerDiscoveryInFlight === work) {
        this.routerDiscoveryInFlight = null;
      }
    }
  }

  private async executeRouterAndMeshRefresh(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    this.routerMeshBusy = true;
    try {
      try {
        const routersJson = await this.bridge.discoverFleetRouterHostsJson();
        this.routerHosts = JSON.parse(routersJson) as RouterHostCapabilitiesDto[];
      } catch (err) {
        orbitLogWarn('OrbitStore', 'discoverFleetRouterHostsJson failed', err as Object);
      }

      const targetHost = this.primaryRouterHostId.length > 0
        ? this.primaryRouterHostId
        : (this.routerHosts.length > 0 ? this.routerHosts[0].host_id : this.selectedHostId);
      if (targetHost.length > 0) {
        await this.loadRouterStatusForHost(targetHost);
      }

      try {
        const meshJson = await this.bridge.getFleetMeshSnapshotJson();
        const meshMap = JSON.parse(meshJson) as Record<string, ConnectedHostSummaryDto[]>;
        const rows: OrbitMeshPeerRow[] = [];
        const keys = Object.keys(meshMap);
        for (let i = 0; i < keys.length; i++) {
          const ownerId = keys[i];
          const peers = meshMap[ownerId] ?? [];
          const ownerCard = this.hosts.find((h: HostCardDto): boolean => h.host_id === ownerId);
          const ownerName = ownerCard !== undefined ? ownerCard.display_name : ownerId;
          for (let j = 0; j < peers.length; j++) {
            rows.push({
              owner_host_id: ownerId,
              owner_host_name: ownerName,
              peer: peers[j]
            });
          }
        }
        this.fleetMeshPeers = rows;
      } catch (err) {
        orbitLogWarn('OrbitStore', 'getFleetMeshSnapshotJson failed', err as Object);
      }
    } finally {
      this.routerMeshBusy = false;
    }
  }

  /**
   * Fetches the target host's current `PersonalRouterConfigDto` without mutating
   * `primaryRouterHostId`. Throws on RPC/parse failure so setup flows never overwrite an
   * existing host's security/webhook configuration with fallback defaults.
   */
  public async fetchHostRouterConfig(hostId: string): Promise<PersonalRouterConfigDto | null> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return null;
    }
    const json = await this.bridge.getRouterConfigJson(cleanHost);
    const snap = JSON.parse(json) as RouterStatusSnapshotDto;
    if (snap === null || snap === undefined || snap.config === undefined || snap.config === null) {
      throw new Error('Missing router config in host response');
    }
    return normalizePersonalRouterConfig(snap.config);
  }

  private hydratePrimaryRouterSelection(migrateLocalIfUnset: boolean): void {
    if (this.bridge === null) {
      return;
    }
    try {
      const raw = this.bridge.getPrimaryRouterSelectionJson();
      const parsed = JSON.parse(raw) as PrimaryRouterSelectionDto | null;
      if (parsed !== null && typeof parsed.host_id === 'string' && parsed.host_id.trim().length > 0) {
        const syncedHostId = parsed.host_id.trim();
        this.primaryRouterHostId = syncedHostId;
        this.prefsStore.setPrimaryRouterHostId(syncedHostId);
      } else if (migrateLocalIfUnset && this.primaryRouterHostId.trim().length > 0) {
        this.persistPrimaryRouterSelection(this.primaryRouterHostId.trim(), null);
      } else if (!migrateLocalIfUnset && this.primaryRouterHostId.trim().length > 0) {
        this.primaryRouterHostId = '';
        this.prefsStore.setPrimaryRouterHostId('');
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'getPrimaryRouterSelectionJson failed', err as Object);
    }
  }

  private persistPrimaryRouterSelection(hostId: string, agentId: string | null): void {
    if (this.bridge === null) {
      return;
    }
    try {
      const cleanHost = hostId.trim();
      if (cleanHost.length === 0) {
        this.bridge.setPrimaryRouterSelectionJson(null);
      } else {
        const payload: PrimaryRouterSelectionDto = {
          host_id: cleanHost,
          agent_id: agentId,
          updated_at_ms: Date.now(),
        };
        this.bridge.setPrimaryRouterSelectionJson(JSON.stringify(payload));
      }
    } catch (err) {
      orbitLogWarn('OrbitStore', 'setPrimaryRouterSelectionJson failed', err as Object);
    }
  }

  public async loadRouterStatusForHost(hostId: string): Promise<void> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    this.routerStatusReqSeq += 1;
    const reqSeq = this.routerStatusReqSeq;
    const removalEpoch = this.hostRemovalEpochByHost.get(cleanHost) ?? 0;
    try {
      const json = await this.bridge.getRouterConfigJson(cleanHost);
      if (
        reqSeq !== this.routerStatusReqSeq ||
        (this.hostRemovalEpochByHost.get(cleanHost) ?? 0) !== removalEpoch
      ) {
        return;
      }
      const snap = JSON.parse(json) as RouterStatusSnapshotDto;
      this.activeRouterStatus = snap;
      this.primaryRouterHostId = cleanHost;
      this.prefsStore.setPrimaryRouterHostId(cleanHost);
      this.persistPrimaryRouterSelection(cleanHost, snap.config?.router_agent_id ?? null);
    } catch (err) {
      orbitLogWarn('OrbitStore', `getRouterConfigJson failed for ${cleanHost}`, err as Object);
    }
  }

  public async saveRouterConfig(
    hostId: string,
    config: PersonalRouterConfigDto,
    activate: boolean
  ): Promise<boolean> {
    if (this.bridge === null || hostId.length === 0) {
      return false;
    }
    const originRemovalEpoch = this.hostRemovalEpochByHost.get(hostId) ?? 0;
    this.routerStatusReqSeq += 1;
    const reqSeq = this.routerStatusReqSeq;
    this.routerMeshBusy = true;
    try {
      const json = await this.bridge.updateRouterConfigJson(
        hostId,
        JSON.stringify(config),
        null,
        activate
      );
      if (
        reqSeq !== this.routerStatusReqSeq ||
        (this.hostRemovalEpochByHost.get(hostId) ?? 0) !== originRemovalEpoch
      ) {
        return true;
      }
      const snap = JSON.parse(json) as RouterStatusSnapshotDto;
      this.activeRouterStatus = snap;
      this.primaryRouterHostId = hostId;
      this.prefsStore.setPrimaryRouterHostId(hostId);
      this.persistPrimaryRouterSelection(hostId, snap.config?.router_agent_id ?? null);
      this.showLocalizedToast(
        $r('app.string.briefing_settingsSaved'),
        'Personal Agent settings saved',
        false
      );
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updateRouterConfigJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update router', true);
      return false;
    } finally {
      this.routerMeshBusy = false;
    }
  }

  public async toggleMeshPeerEnabled(
    ownerHostId: string,
    registrationId: string,
    label: string,
    enabled: boolean
  ): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    try {
      await this.bridge.updateMeshPeerJson(ownerHostId, registrationId, label, enabled);
      await this.refreshRouterAndMesh();
      this.showToast(enabled ? `Enabled ${label}` : `Paused ${label}`, false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updateMeshPeerJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update mesh peer', true);
    }
  }

  // 15. Zero-Passphrase Cloud Sync + Device Link QR + GitHub Device Flow + Daemon Upgrade

  public exportCloudSyncDeviceLinkUri(): string {
    return this.cloudSyncStore.exportCloudSyncDeviceLinkUri();
  }

  public async importCloudSyncDeviceLinkUri(uri: string): Promise<boolean> {
    return await this.cloudSyncStore.importCloudSyncDeviceLinkUri(uri);
  }

  public scanDeviceLinkQr(context: common.Context | undefined): void {
    this.cloudSyncStore.scanDeviceLinkQr(context);
  }

  public async setCloudSyncUnlockMode(passphrase: string | null): Promise<boolean> {
    return await this.cloudSyncStore.setCloudSyncUnlockMode(passphrase);
  }

  public async startCloudAuthFlow(
    provider: string,
    serverUrlOverride: string | null = null
  ): Promise<CloudAuthFlowStartDto | null> {
    return await this.cloudSyncStore.startCloudAuthFlow(provider, serverUrlOverride);
  }

  public async pollCloudAuthFlow(serverUrlOverride: string | null = null): Promise<string> {
    return await this.cloudSyncStore.pollCloudAuthFlow(serverUrlOverride);
  }

  public cancelCloudAuthFlow(): void {
    this.cloudSyncStore.cancelCloudAuthFlow();
  }

  public async upgradeHostDaemon(hostId: string): Promise<void> {
    await this.cloudSyncStore.upgradeHostDaemon(hostId);
  }

  // 16. Automations Creation & Schedule Run History

  public loadScheduleRuns(scheduleId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      this.bridge.fetchScheduleRuns(this.selectedHostId, scheduleId, 10);
      const raw = this.bridge.scheduleRunsJson(this.selectedHostId, scheduleId);
      const parsed = JSON.parse(raw) as ScheduleRunRecordDto[];
      const next: Record<string, ScheduleRunRecordDto[]> = {};
      const keys = Object.keys(this.scheduleRunsById);
      for (let i = 0; i < keys.length; i++) {
        next[keys[i]] = this.scheduleRunsById[keys[i]];
      }
      next[scheduleId] = parsed;
      this.scheduleRunsById = next;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'scheduleRunsJson failed', err as Object);
    }
  }

  public async createConditionalTimer(
    durationSeconds: number,
    prompt: string,
    conditionKind: string
  ): Promise<boolean> {
    const cleanPrompt = prompt.trim();
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      cleanPrompt.length === 0
    ) {
      this.showToast('Select an active session to arm a timer', true);
      return false;
    }
    const targetHost = this.selectedHostId;
    const targetAgent = this.selectedAgentId;
    const opKey = `${targetHost}::timer_create::${targetAgent}`;
    if (this.automationsStore.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.automationsStore.inFlightAutomationOps.add(opKey);
    try {
      const condObj: TimerConditionDto = { kind: conditionKind };
      const condJson = JSON.stringify(condObj);
      await this.bridge.createTimerJson(
        targetHost,
        targetAgent,
        Math.max(10, Math.round(durationSeconds)),
        cleanPrompt,
        condJson
      );
      await this.refreshAutomations();
      this.showToast('Conditional timer armed', false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createTimerJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to arm timer', true);
      return false;
    } finally {
      this.automationsStore.inFlightAutomationOps.delete(opKey);
    }
  }

  public async startGoalRun(
    objective: string,
    criteriaLines: string[],
    verifyCmd: string | null,
    maxIterations: number
  ): Promise<boolean> {
    const cleanObj = objective.trim();
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      cleanObj.length === 0
    ) {
      this.showToast('Select an active session to start a goal', true);
      return false;
    }
    const targetHost = this.selectedHostId;
    const targetAgent = this.selectedAgentId;
    const opKey = `${targetHost}::goal_start::${targetAgent}`;
    if (this.automationsStore.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.automationsStore.inFlightAutomationOps.add(opKey);
    try {
      const req: StartGoalRunRequestDto = {
        host_id: targetHost,
        agent_id: targetAgent,
        objective: cleanObj,
        criteria: criteriaLines,
        verify_command: verifyCmd !== null && verifyCmd.trim().length > 0 ? verifyCmd.trim() : null,
        max_iterations: Math.max(1, maxIterations),
        max_duration_secs: 7200
      };
      await this.bridge.startGoalJson(JSON.stringify(req));
      await this.refreshAutomations();
      this.showToast('Goal loop started', false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startGoalJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to start goal', true);
      return false;
    } finally {
      this.automationsStore.inFlightAutomationOps.delete(opKey);
    }
  }

  public async createMonitorWatch(
    name: string,
    kind: string,
    target: string,
    pattern: string | null
  ): Promise<boolean> {
    const cleanName = name.trim();
    const cleanTarget = kind === 'log_file_tail' ? nonBlankPath(target) : target.trim();
    if (kind === 'log_file_tail' && (pattern === null || pattern.trim().length === 0)) {
      this.showToastResource($r('app.string.automations_ph_log_regex'), true);
      return false;
    }
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      cleanName.length === 0 ||
      cleanTarget.length === 0
    ) {
      this.showToast('Select an active session and provide a target', true);
      return false;
    }
    const targetHost = this.selectedHostId;
    const targetAgent = this.selectedAgentId;
    const opKey = `${targetHost}::monitor_create::${targetAgent}::${cleanName}`;
    if (this.automationsStore.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.automationsStore.inFlightAutomationOps.add(opKey);
    try {
      const req: StartMonitorWatchRequestDto = {
        host_id: targetHost,
        agent_id: targetAgent,
        name: cleanName,
        kind: kind === 'http_health'
          ? { kind: 'http_health', url: cleanTarget }
          : (kind === 'log_file_tail'
            ? { kind: 'log_file_tail', path: cleanTarget, pattern: pattern }
            : { kind: 'command_stream', command: cleanTarget, pattern: pattern }),
        parse_command_line: kind === 'command_stream',
        expires_in_secs: 3600
      };
      await this.bridge.createMonitorJson(JSON.stringify(req));
      await this.refreshAutomations();
      this.showToast('Monitor watch started', false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createMonitorJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to start monitor', true);
      return false;
    } finally {
      this.automationsStore.inFlightAutomationOps.delete(opKey);
    }
  }

  public async startDagWorkflow(name: string, stepPrompt: string): Promise<boolean> {
    const cleanName = name.trim();
    const cleanPrompt = stepPrompt.trim();
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      cleanName.length === 0 ||
      cleanPrompt.length === 0
    ) {
      return false;
    }
    const targetHost = this.selectedHostId;
    const opKey = `${targetHost}::workflow_start::${cleanName}`;
    if (this.automationsStore.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.automationsStore.inFlightAutomationOps.add(opKey);
    try {
      const step: DagStepSpecDto = {
        step_id: 'step_1',
        name: cleanName,
        prompt_template: cleanPrompt,
        depends_on: []
      };
      const req: StartDagWorkflowRequestDto = {
        host_id: targetHost,
        name: cleanName,
        cwd: this.activeCwd,
        steps: [step],
        default_provider: this.composerProvider,
        default_mode: this.resolveInheritedNonPlanMode(),
        max_concurrency: 2
      };
      await this.bridge.startWorkflowJson(JSON.stringify(req));
      await this.refreshAutomations();
      this.showToast('Workflow started', false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startWorkflowJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to start workflow', true);
      return false;
    } finally {
      this.automationsStore.inFlightAutomationOps.delete(opKey);
    }
  }

  // 17. Transcript Export (Markdown / JSON / HTML)

  public openExportTranscriptSheet(): void {
    this.shellStore.openModal({
      kind: 'export_transcript',
      hostId: this.selectedHostId,
      agentId: this.selectedAgentId
    });
    this.triggerHapticPreset('selection');
  }

  public openContextOccupancySheet(): void {
    if (
      this.isNewSessionDraft ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0
    ) {
      return;
    }
    this.shellStore.openModal({
      kind: 'context_occupancy',
      hostId: this.selectedHostId,
      agentId: this.selectedAgentId
    });
    this.triggerHapticPreset('selection');
  }

  // 18. Side Panel Tab Openers & Strictly Scoped Data-Isolation Helpers (PR-4)
  // Every scoped helper below reads ONLY its explicit `hostId`/`agentId`/`cwd`/`path` arguments
  // and NEVER falls back to global `this.selectedHostId` or `this.activeCwd`.

  /**
   * Pure observable cache read (ZERO synchronous N-API calls, safe inside `@Computed` and `build()`).
   * Call `ensureScopedHostDetailAsync(hostId)` from lifecycle hooks to populate cache misses.
   */
  public getScopedHostDetail(hostId: string): HostDetailDto | null {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return null;
    }
    const _rev = this.fleetStore.hostDetailRevision;
    if (_rev < 0) {
      return null;
    }
    return this.fleetStore.getCachedHostDetail(cleanHost);
  }

  public ensureScopedHostDetailAsync(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    this.fleetStore.ensureHostDetailAsync(cleanHost);
  }

  public findAgentCardOnHost(hostId: string, agentId: string): AgentCardDto | null {
    const detail = this.getScopedHostDetail(hostId);
    if (detail === null || agentId.trim().length === 0) {
      return null;
    }
    for (let i = 0; i < detail.agents.length; i++) {
      if (detail.agents[i].agent_id === agentId) {
        return detail.agents[i];
      }
    }
    return null;
  }

  private resolveCurrentScopeTuple(): [string, string | null, string] {
    const hostId = this.selectedHostId.trim();
    if (hostId.length === 0) {
      return ['', null, ''];
    }
    if (this.isNewSessionDraft || this.selectedAgentId.trim().length === 0) {
      return [hostId, null, this.activeCwd];
    }
    const root = this.sidePanelStore.resolveRootScope(hostId, this.selectedAgentId);
    const resolvedHost = root.hostId.length > 0 ? root.hostId : hostId;
    const resolvedAgent = root.rootAgentId;
    const card = resolvedAgent !== null ? this.findAgentCardOnHost(resolvedHost, resolvedAgent) : null;
    const cwd = card !== null && card.cwd.length > 0 ? card.cwd : this.activeCwd;
    return [resolvedHost, resolvedAgent, cwd];
  }

  public openSidePanelToolTab(
    kind: OrbitSidePanelKind,
    path: string | null = null,
    source: 'user' | 'auto' = 'user',
    cwdOverride?: string,
    hostIdOverride?: string
  ): void {
    const tuple = this.resolveCurrentScopeTuple();
    const scopeHostId = tuple[0];
    const rootAgentId = tuple[1];
    const hasExplicitHost = hostIdOverride !== undefined && hostIdOverride.trim().length > 0;
    const tabHostId = hasExplicitHost ? hostIdOverride!.trim() : scopeHostId;
    const hasExplicitCwd = cwdOverride !== undefined && cwdOverride.trim().length > 0;
    const resolvedCwd = resolveScopedCwd(tabHostId, cwdOverride ?? '', scopeHostId, tuple[2]);
    if (tabHostId.length === 0) {
      return;
    }
    const effectiveScopeHost = scopeHostId.length > 0 ? scopeHostId : tabHostId;
    const scopeKey = this.sidePanelStore.scopeKeyFor(effectiveScopeHost, rootAgentId);
    if (this.sidePanelStore.activeScopeKey !== scopeKey) {
      this.sidePanelStore.switchScopeByKey(scopeKey);
    }

    const explicitTargetDifferent =
      (hasExplicitCwd && !cwdPathsEquivalent(resolvedCwd, tuple[2])) ||
      (hasExplicitHost && tabHostId !== scopeHostId);

    let title = 'Panel';
    let tabId = `${kind}:${scopeKey}`;
    if (kind === 'review') {
      title = explicitTargetDifferent && resolvedCwd.length > 0
        ? `Git · ${basenameOfPath(resolvedCwd)}`
        : 'Git Review';
      if (explicitTargetDifferent) {
        tabId = canonicalCwdToolTabId('review', tabHostId, resolvedCwd);
      }
    } else if (kind === 'files') {
      title = explicitTargetDifferent && resolvedCwd.length > 0
        ? `Files · ${basenameOfPath(resolvedCwd)}`
        : 'Files';
      if (explicitTargetDifferent) {
        tabId = canonicalCwdToolTabId('files', tabHostId, resolvedCwd);
      }
    } else if (kind === 'file') {
      const cleanPath = nonBlankPath(path);
      title = cleanPath.length > 0 ? basenameOfPath(cleanPath) : 'File';
      tabId = canonicalFileTabId(tabHostId, resolvedCwd, cleanPath);
    } else if (kind === 'terminal') {
      title = explicitTargetDifferent && resolvedCwd.length > 0
        ? `Terminal · ${basenameOfPath(resolvedCwd)}`
        : 'Terminal';
      if (explicitTargetDifferent) {
        tabId = canonicalCwdToolTabId('terminal', tabHostId, resolvedCwd);
      }
    } else if (kind === 'board') {
      title = 'Board';
    } else if (kind === 'side_question') {
      title = 'Side Q&A';
      tabId = canonicalSideQuestionTabId(scopeKey);
    } else if (kind === 'briefing') {
      title = 'Briefing';
    } else if (kind === 'subagent') {
      title = 'Subagent Crew';
      tabId = `crew:${scopeKey}`;
    }

    const boardAgentForResolve = explicitTargetDifferent ? null : rootAgentId;
    const wsId = kind === 'board'
      ? this.resolveScopedWorkspaceId(tabHostId, resolvedCwd, boardAgentForResolve)
      : null;

    const tab: OrbitSidePanelTab = {
      tabId: tabId,
      kind: kind,
      hostId: tabHostId,
      agentId: kind === 'briefing' ? null : (explicitTargetDifferent ? null : rootAgentId),
      cwd: resolvedCwd.length > 0 ? resolvedCwd : null,
      path: path,
      parentHostId: effectiveScopeHost,
      title: title,
      closable: true,
      parentAgentId: rootAgentId,
      workspaceId: wsId !== null && wsId.length > 0 ? wsId : null,
      terminalSlot: kind === 'terminal' ? 1 : null,
      openNonce: kind === 'files' ? this.nextSidePanelOpenNonce() : undefined
    };

    const opts: OrbitOpenSidePanelTabOptions = {
      source: source,
      activate: true
    };
    this.sidePanelStore.openTab(tab, opts);
  }

  private sidePanelOpenNonceCounter: number = 0;

  private nextSidePanelOpenNonce(): number {
    this.sidePanelOpenNonceCounter += 1;
    return this.sidePanelOpenNonceCounter;
  }

  public openSidePanelFileTab(
    hostId: string,
    cwd: string,
    filePath: string,
    focusLine?: number | null,
    focusEndLine?: number | null,
    forceFileViewer: boolean = false
  ): void {
    const cleanHost = hostId.trim();
    const cleanPath = nonBlankPath(filePath);
    if (cleanHost.length === 0 || cleanPath.length === 0) {
      return;
    }
    const rawCwd = nonBlankPath(cwd);
    const cleanCwd = rawCwd.length > 0 ? rawCwd : '~';
    if (!forceFileViewer && (focusLine === undefined || focusLine === null)) {
      if (isDirectImagePreviewPath(cleanPath)) {
        this.openWorkspaceImagePreview(cleanHost, cleanCwd, cleanPath, true);
        return;
      }
      const modality = inferMediaModalityFromPath(cleanPath);
      if (modality === 'video' || modality === 'audio') {
        const resolved = this.resolveMediaUrl(cleanHost, cleanCwd, cleanPath);
        if (resolved !== null) {
          let mediaUrl = resolved.url;
          if (modality === 'video' && /^http:\/\/127\.0\.0\.1:\d+\/m\//i.test(mediaUrl)) {
            mediaUrl = mediaUrl.includes('?') ? `${mediaUrl}&stream=preview` : `${mediaUrl}?stream=preview`;
          }
          this.openMediaViewerModal(mediaUrl, basenameOfPath(cleanPath), modality);
          return;
        }
      }
    }
    const tab: OrbitSidePanelTab = {
      tabId: canonicalFileTabId(cleanHost, cleanCwd, cleanPath),
      kind: 'file',
      hostId: cleanHost,
      agentId: this.isNewSessionDraft ? null : (this.selectedAgentId.length > 0 ? this.selectedAgentId : null),
      cwd: cleanCwd,
      path: cleanPath,
      parentHostId: cleanHost,
      title: basenameOfPath(cleanPath),
      closable: true,
      focusLine: focusLine !== undefined ? focusLine : null,
      focusEndLine: focusEndLine !== undefined ? focusEndLine : null,
      openNonce: this.nextSidePanelOpenNonce()
    };
    this.sidePanelStore.openTab(tab, { source: 'user', activate: true });
    this.triggerHapticPreset('selection');
  }

  public openSubagentCrewPanel(hostId?: string, rootAgentId?: string): void {
    const targetHost = hostId !== undefined && hostId.trim().length > 0
      ? hostId.trim()
      : this.selectedHostId.trim();
    const targetAgent = rootAgentId !== undefined && rootAgentId.trim().length > 0
      ? rootAgentId.trim()
      : this.selectedAgentId.trim();
    if (targetHost.length === 0 || targetAgent.length === 0) {
      return;
    }
    this.navigationSeq += 1;
    const navSeq = this.navigationSeq;
    const root = this.sidePanelStore.resolveRootScope(targetHost, targetAgent, true);
    const hasUnresolvedHost = root.unresolvedHostId !== undefined &&
      root.unresolvedHostId !== null &&
      root.unresolvedHostId.trim().length > 0;
    if (hasUnresolvedHost || root.missingAgentCard === true) {
      this.resolveRootScopeHydratingChainAsync(targetHost, targetAgent, true).then((hydrated: OrbitHydratedRootResult): void => {
        if (navSeq !== this.navigationSeq) {
          return;
        }
        if (hydrated.status !== 'resolved') {
          this.showToast('Unable to load parent session host — tap to retry', true);
          return;
        }
        const resolvedHost = hydrated.hostId;
        const resolvedAgent = hydrated.rootAgentId;
        this.prewarmCrewSubagentsForScope(resolvedHost, resolvedAgent);
        const card = this.findAgentCardOnHost(resolvedHost, resolvedAgent);
        const scopeKey = this.sidePanelStore.scopeKeyFor(resolvedHost, resolvedAgent);
        const crewTab: OrbitSidePanelTab = {
          tabId: `crew:${scopeKey}`,
          kind: 'subagent',
          hostId: resolvedHost,
          agentId: resolvedAgent,
          cwd: card !== null && card.cwd.length > 0 ? card.cwd : null,
          path: null,
          parentHostId: resolvedHost,
          title: 'Subagent Crew',
          closable: true,
          parentAgentId: resolvedAgent
        };
        this.sidePanelStore.openSubagentTab(
          resolvedHost,
          resolvedAgent,
          crewTab,
          { source: 'user', activate: true }
        );
        this.triggerHapticPreset('selection');
      }).catch((err: Object) => {
        orbitLogWarn('OrbitStore', 'openSubagentCrewPanel async parent resolution failed', err);
      });
      return;
    }
    const resolvedHost = root.hostId.length > 0 ? root.hostId : targetHost;
    const resolvedAgent = root.rootAgentId !== null ? root.rootAgentId : targetAgent;
    this.prewarmCrewSubagentsForScope(resolvedHost, resolvedAgent);
    const card = this.findAgentCardOnHost(resolvedHost, resolvedAgent);
    const scopeKey = this.sidePanelStore.scopeKeyFor(resolvedHost, resolvedAgent);
    const crewTab: OrbitSidePanelTab = {
      tabId: `crew:${scopeKey}`,
      kind: 'subagent',
      hostId: resolvedHost,
      agentId: resolvedAgent,
      cwd: card !== null && card.cwd.length > 0 ? card.cwd : null,
      path: null,
      parentHostId: resolvedHost,
      title: 'Subagent Crew',
      closable: true,
      parentAgentId: resolvedAgent
    };
    this.sidePanelStore.openSubagentTab(
      resolvedHost,
      resolvedAgent,
      crewTab,
      { source: 'user', activate: true }
    );
    this.triggerHapticPreset('selection');
  }

  /**
   * Opens a peer card in the side panel. If the card is itself a child subagent, enforces the
   * mandatory "child click -> root agent scope + subagent tab" invariant (P1-6 / P0-4 / R3-P1-2).
   * Always bumps unified `navigationSeq` even for synchronous peer opens so any older in-flight
   * cross-host hydration cannot commit afterward and steal the Stage.
   */
  public openPeerPanelTab(hostId: string, peer: AgentCardDto, originParentHostId?: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0 || peer.agent_id.trim().length === 0) {
      return;
    }
    this.navigationSeq += 1;
    const navSeq = this.navigationSeq;
    const label = peer.title.trim().length > 0
      ? peer.title.trim()
      : ((peer.handle !== undefined && peer.handle !== null && peer.handle.trim().length > 0)
        ? `@${peer.handle.trim().replace(/^@+/, '')}`
        : peer.provider_label);

    if (peer.parent_agent_id !== null && peer.parent_agent_id.trim().length > 0) {
      const directParentHost = (
        peer.parent_host_id !== undefined &&
        peer.parent_host_id !== null &&
        peer.parent_host_id.trim().length > 0
      )
        ? peer.parent_host_id.trim()
        : cleanHost;
      const directParentAgent = peer.parent_agent_id.trim();
      const root = this.sidePanelStore.resolveRootScope(directParentHost, directParentAgent, true);
      const hasUnresolvedHost = root.unresolvedHostId !== undefined &&
        root.unresolvedHostId !== null &&
        root.unresolvedHostId.trim().length > 0;
      if (hasUnresolvedHost || root.missingAgentCard === true) {
        this.resolveRootScopeHydratingChainAsync(directParentHost, directParentAgent, true).then((hydrated: OrbitHydratedRootResult): void => {
          if (navSeq !== this.navigationSeq) {
            return;
          }
          if (hydrated.status !== 'resolved') {
            this.showToast('Unable to load parent session host — tap to retry', true);
            return;
          }
          this.commitManagedChildSelection(
            cleanHost,
            peer.agent_id,
            hydrated.hostId,
            hydrated.rootAgentId,
            directParentHost,
            directParentAgent,
            false,
            label,
            peer.cwd.length > 0 ? peer.cwd : null
          );
        }).catch((err: Object) => {
          orbitLogWarn('OrbitStore', 'openPeerPanelTab async parent resolution failed', err);
        });
        return;
      }
      const resolvedRootHost = root.hostId.length > 0 ? root.hostId : directParentHost;
      const resolvedRootAgent = root.rootAgentId !== null ? root.rootAgentId : directParentAgent;
      this.commitManagedChildSelection(
        cleanHost,
        peer.agent_id,
        resolvedRootHost,
        resolvedRootAgent,
        directParentHost,
        directParentAgent,
        false,
        label,
        peer.cwd.length > 0 ? peer.cwd : null
      );
      return;
    }

    const parentHost = (originParentHostId !== undefined && originParentHostId.trim().length > 0)
      ? originParentHostId.trim()
      : (this.selectedHostId.length > 0 ? this.selectedHostId : cleanHost);
    const tab: OrbitSidePanelTab = {
      tabId: canonicalPeerTabId(cleanHost, peer.agent_id),
      kind: 'peer',
      hostId: cleanHost,
      agentId: peer.agent_id,
      cwd: peer.cwd.length > 0 ? peer.cwd : null,
      path: null,
      parentHostId: parentHost,
      title: label,
      closable: true
    };
    this.sidePanelStore.openTab(tab, { source: 'user', activate: true });
    this.triggerHapticPreset('selection');
  }

  public openBriefingPanelTab(): void {
    this.openSidePanelToolTab('briefing', null, 'user');
    this.triggerHapticPreset('selection');
  }

  public getScopedBriefing(hostId: string, agentId: string | null = null): PersonalAgentBriefingDto | null {
    return this.personalAgentStore.fetchScopedBriefing(hostId, agentId);
  }

  /**
   * Resolves the EXACT, UNAMBIGUOUS workspace ID matching `(hostId, cwd, agentId)`.
   * Returns `''` on mismatch, ambiguity, or missing host detail — NEVER falls back to
   * `detail.workspaces[0]` and NEVER strips `/home/<user>` prefixes (P0-3 + R3-P0-1).
   */
  public resolveScopedWorkspaceId(hostId: string, cwd: string, agentId: string | null): string {
    const detail = this.getScopedHostDetail(hostId);
    if (detail === null) {
      return '';
    }
    const verified = this.verifyScopedWorkspace(detail, cwd, '', agentId);
    return verified !== null ? verified.workspace_id : '';
  }

  // --- Scoped Git Review, Collab & Write Helpers (delegated to OrbitGitReviewStore) ---

  private normalizeGitFocusPath(focusPath: string | null): string | null {
    return this.gitReviewStore.normalizeGitFocusPath(focusPath);
  }

  private requestScopedGitReviewFetch(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    includeStatus: boolean = true
  ): void {
    this.gitReviewStore.requestScopedGitReviewFetch(hostId, cwd, staged, focusPath, includeStatus);
  }

  public releaseGitDiffTrackerIfUnused(hostId: string, cwd: string | null, focusPath: string | null): void {
    this.gitReviewStore.releaseGitDiffTrackerIfUnused(hostId, cwd, focusPath);
  }

  private releaseGitDiffTrackersForHost(hostId: string): void {
    this.gitReviewStore.releaseGitDiffTrackersForHost(hostId);
  }

  public get gitDiffTrackerCount(): number {
    return this.gitReviewStore.gitDiffTrackerCount;
  }

  public hasCachedGitDiffPayload(hostId: string, cwd: string, focusPath: string | null, staged?: boolean): boolean {
    return this.gitReviewStore.hasCachedGitDiffPayload(hostId, cwd, focusPath, staged);
  }

  private markHiddenGitTrackersDirty(hostId: string, cwd: string): void {
    this.gitReviewStore.markHiddenGitTrackersDirty(hostId, cwd);
  }

  private onScopedGitDirtyArrived(hostId: string, cwd: string): void {
    this.gitReviewStore.onScopedGitDirtyArrived(hostId, cwd);
  }

  public getScopedGitDiffModeState(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null
  ): OrbitGitDiffModeState {
    return this.gitReviewStore.getScopedGitDiffModeState(hostId, cwd, staged, focusPath);
  }

  public isScopedGitDiffConfirmed(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null
  ): boolean {
    return this.gitReviewStore.isScopedGitDiffConfirmed(hostId, cwd, staged, focusPath);
  }

  public loadScopedGitReview(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    triggerRemoteFetch: boolean = false,
    includeStatus: boolean = true,
    reuseInFlight: boolean = false
  ): GitReviewDto | null {
    return this.gitReviewStore.loadScopedGitReview(
      hostId,
      cwd,
      staged,
      focusPath,
      triggerRemoteFetch,
      includeStatus,
      reuseInFlight
    );
  }

  public async loadScopedGitCollabStatus(hostId: string, cwd: string): Promise<OrbitScopedGitCollabData> {
    return await this.gitReviewStore.loadScopedGitCollabStatus(hostId, cwd);
  }

  public async gitStageScopedPaths(hostId: string, cwd: string, paths: string[], all: boolean): Promise<boolean> {
    return await this.gitReviewStore.gitStageScopedPaths(hostId, cwd, paths, all);
  }

  public async gitUnstageScopedPaths(hostId: string, cwd: string, paths: string[], all: boolean): Promise<boolean> {
    return await this.gitReviewStore.gitUnstageScopedPaths(hostId, cwd, paths, all);
  }

  public async gitGenerateScopedCommitMessage(hostId: string, cwd: string): Promise<string> {
    return await this.gitReviewStore.gitGenerateScopedCommitMessage(hostId, cwd);
  }

  public async gitCommitScoped(hostId: string, cwd: string, message: string, amend: boolean): Promise<boolean> {
    return await this.gitReviewStore.gitCommitScoped(hostId, cwd, message, amend);
  }

  public async gitCreateScopedPr(
    hostId: string,
    cwd: string,
    title: string,
    body: string,
    base: string | null,
    draft: boolean
  ): Promise<GitCreatePrResultDto | null> {
    return await this.gitReviewStore.gitCreateScopedPr(hostId, cwd, title, body, base, draft);
  }

  public async gitSaveScopedStash(
    hostId: string,
    cwd: string,
    message: string | null,
    includeUntracked: boolean
  ): Promise<boolean> {
    return await this.gitReviewStore.gitSaveScopedStash(hostId, cwd, message, includeUntracked);
  }

  public async gitPopScopedStash(
    hostId: string,
    cwd: string,
    stashRef: string,
    expectedOid: string | null
  ): Promise<boolean> {
    return await this.gitReviewStore.gitPopScopedStash(hostId, cwd, stashRef, expectedOid);
  }

  public async gitRebaseContinueScoped(hostId: string, cwd: string): Promise<boolean> {
    return await this.gitReviewStore.gitRebaseContinueScoped(hostId, cwd);
  }

  public async gitRebaseAbortScoped(hostId: string, cwd: string): Promise<boolean> {
    return await this.gitReviewStore.gitRebaseAbortScoped(hostId, cwd);
  }

  public async gitPushScoped(
    hostId: string,
    cwd: string,
    remote: string | null,
    branch: string | null,
    setUpstream: boolean
  ): Promise<OrbitScopedActionOutcome<GitPushResultDto>> {
    return await this.gitReviewStore.gitPushScoped(hostId, cwd, remote, branch, setUpstream);
  }

  public async gitDiscardScopedFiles(
    hostId: string,
    cwd: string,
    paths: string[],
    includeUntracked: boolean
  ): Promise<OrbitScopedActionOutcome<number>> {
    return await this.gitReviewStore.gitDiscardScopedFiles(hostId, cwd, paths, includeUntracked);
  }

  public highlightScopedWorkspaceCode(
    language: string,
    code: string,
    maxLines: number = 250
  ): HighlightedCodeDto | null {
    return this.gitReviewStore.highlightScopedWorkspaceCode(language, code, maxLines);
  }

  public async highlightScopedWorkspaceCodeAsync(
    language: string,
    code: string,
    maxLines: number = 250
  ): Promise<HighlightedCodeDto | null> {
    return await this.gitReviewStore.highlightScopedWorkspaceCodeAsync(language, code, maxLines);
  }

  // --- Scoped Workspace Files, PTY, Board & Worktree Helpers (delegated to OrbitWorkspaceToolsStore) ---

  public loadScopedWorkspaceFiles(
    hostId: string,
    cwd: string,
    triggerRemoteFetch: boolean = false
  ): string[] {
    return this.workspaceToolsStore.loadScopedWorkspaceFiles(hostId, cwd, triggerRemoteFetch);
  }

  public async readScopedWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    rethrowTransient: boolean = false
  ): Promise<WorkspaceFileViewDto | null> {
    return await this.workspaceToolsStore.readScopedWorkspaceFile(hostId, cwd, path, rethrowTransient);
  }

  public async readScopedWorkspaceFileOutcome(
    hostId: string,
    cwd: string,
    path: string
  ): Promise<OrbitScopedActionOutcome<WorkspaceFileViewDto>> {
    return await this.workspaceToolsStore.readScopedWorkspaceFileOutcome(hostId, cwd, path);
  }

  public resolveUniqueCrossHostFileTargetForPath(
    rawPath: string,
    excludeHostId?: string
  ): OrbitCrossHostFileTarget | null {
    return this.workspaceToolsStore.resolveUniqueCrossHostFileTargetForPath(rawPath, excludeHostId);
  }

  public async readScopedWorkspaceFileChunk(
    req: ReadWorkspaceFileRequestDto
  ): Promise<OrbitScopedActionOutcome<WorkspaceFileViewDto>> {
    return await this.workspaceToolsStore.readScopedWorkspaceFileChunk(req);
  }

  public async saveScopedWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    content: string,
    expectedEtag: string | null = null,
    force: boolean = false
  ): Promise<OrbitWorkspaceFileWriteOutcome> {
    return await this.workspaceToolsStore.saveScopedWorkspaceFile(
      hostId,
      cwd,
      path,
      content,
      expectedEtag,
      force
    );
  }

  public async createScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    path: string,
    isDir: boolean,
    initialContent: string | null
  ): Promise<boolean> {
    return await this.workspaceToolsStore.createScopedWorkspaceEntry(hostId, cwd, path, isDir, initialContent);
  }

  public async renameScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    oldPath: string,
    newPath: string
  ): Promise<boolean> {
    return await this.workspaceToolsStore.renameScopedWorkspaceEntry(hostId, cwd, oldPath, newPath);
  }

  public async deleteScopedWorkspaceEntry(hostId: string, cwd: string, path: string): Promise<boolean> {
    return await this.workspaceToolsStore.deleteScopedWorkspaceEntry(hostId, cwd, path);
  }

  public quoteScopedFileIntoComposer(
    hostId: string,
    cwd: string,
    filePath: string,
    loadedContent: string
  ): void {
    this.workspaceToolsStore.quoteScopedFileIntoComposer(hostId, cwd, filePath, loadedContent);
  }

  public loadScopedTerminalScreen(hostId: string, slot: number): TerminalScreenDto | null {
    return this.workspaceToolsStore.loadScopedTerminalScreen(hostId, slot);
  }

  public loadScopedTerminalDelta(
    hostId: string,
    slot: number,
    sinceRevision: number
  ): TerminalScreenDeltaDto | null {
    return this.workspaceToolsStore.loadScopedTerminalDelta(hostId, slot, sinceRevision);
  }

  public sendScopedTerminalBytes(hostId: string, slot: number, bytes: Uint8Array): void {
    this.workspaceToolsStore.sendScopedTerminalBytes(hostId, slot, bytes);
  }

  public sendScopedTerminalUtf8(hostId: string, slot: number, raw: string): void {
    this.workspaceToolsStore.sendScopedTerminalUtf8(hostId, slot, raw);
  }

  public resizeScopedTerminalIfChanged(hostId: string, slot: number, cols: number, rows: number): void {
    this.workspaceToolsStore.resizeScopedTerminalIfChanged(hostId, slot, cols, rows);
  }

  public startScopedTerminal(
    hostId: string,
    cwd: string,
    cols?: number,
    rows?: number,
    slot: number = 1
  ): void {
    this.workspaceToolsStore.startScopedTerminal(hostId, cwd, cols, rows, slot);
  }

  public attachScopedTerminal(hostId: string, terminalId: string, slot: number): void {
    this.workspaceToolsStore.attachScopedTerminal(hostId, terminalId, slot);
  }

  public killScopedTerminal(hostId: string, terminalId: string): void {
    this.workspaceToolsStore.killScopedTerminal(hostId, terminalId);
  }

  public extractTerminalScreenPlainText(screen: TerminalScreenDto | null): string {
    return this.workspaceToolsStore.extractTerminalScreenPlainText(screen);
  }

  public quoteScopedTerminalIntoComposer(screen: TerminalScreenDto | null, cwd: string): void {
    this.workspaceToolsStore.quoteScopedTerminalIntoComposer(screen, cwd);
  }

  private verifyScopedWorkspace(
    detail: HostDetailDto,
    cwd: string,
    explicitWorkspaceId: string,
    agentId: string | null
  ): WorkspaceDto | null {
    return this.workspaceToolsStore.verifyScopedWorkspace(detail, cwd, explicitWorkspaceId, agentId);
  }

  public loadScopedWorkspaceBoard(
    hostId: string,
    cwd: string,
    workspaceId: string,
    agentId: string | null,
    triggerRemoteFetch: boolean = false
  ): OrbitScopedBoardData {
    return this.workspaceToolsStore.loadScopedWorkspaceBoard(
      hostId,
      cwd,
      workspaceId,
      agentId,
      triggerRemoteFetch
    );
  }

  public getWorkspaceBoardDraft(targetKey: string): OrbitWorkspaceBoardDraft | null {
    return this.workspaceToolsStore.getWorkspaceBoardDraft(targetKey);
  }

  public setWorkspaceBoardDraft(targetKey: string, content: string, baseRevision: number): void {
    this.workspaceToolsStore.setWorkspaceBoardDraft(targetKey, content, baseRevision);
  }

  public clearWorkspaceBoardDraft(targetKey: string): void {
    this.workspaceToolsStore.clearWorkspaceBoardDraft(targetKey);
  }

  public isHostBoardCasSupported(hostId: string): boolean {
    return this.workspaceToolsStore.isHostBoardCasSupported(hostId);
  }

  public async saveScopedWorkspaceBoardWithCas(
    hostId: string,
    workspaceId: string,
    content: string,
    expectedRevision: number,
    force: boolean = false,
    expectedCwd: string = '',
    expectedAgentId: string | null = null
  ): Promise<OrbitScopedBoardSaveOutcome> {
    return await this.workspaceToolsStore.saveScopedWorkspaceBoardWithCas(
      hostId,
      workspaceId,
      content,
      expectedRevision,
      force,
      expectedCwd,
      expectedAgentId
    );
  }

  public async saveScopedWorkspaceBoard(
    hostId: string,
    workspaceId: string,
    content: string,
    expectedCwd: string = '',
    expectedAgentId: string | null = null
  ): Promise<boolean> {
    return await this.workspaceToolsStore.saveScopedWorkspaceBoard(
      hostId,
      workspaceId,
      content,
      expectedCwd,
      expectedAgentId
    );
  }

  public async previewScopedWorktreeHandoff(
    req: PreviewWorktreeHandoffRequestDto
  ): Promise<OrbitScopedActionOutcome<WorktreeHandoffPreviewDto>> {
    return await this.workspaceToolsStore.previewScopedWorktreeHandoff(req);
  }

  public async executeScopedWorktreeHandoff(
    req: ExecuteWorktreeHandoffRequestDto
  ): Promise<OrbitScopedActionOutcome<WorktreeHandoffOutcomeDto>> {
    return await this.workspaceToolsStore.executeScopedWorktreeHandoff(req);
  }

  public createWorkspaceV2(req: CreateWorkspaceV2RequestDto): boolean {
    return this.workspaceToolsStore.createWorkspaceV2(req);
  }

  public async archiveWorkspaceV2(
    hostId: string,
    workspaceId: string,
    keepAgentsUnclassified: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.workspaceToolsStore.archiveWorkspaceV2(hostId, workspaceId, keepAgentsUnclassified);
  }

  public async unarchiveWorkspace(
    hostId: string,
    workspaceId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.workspaceToolsStore.unarchiveWorkspace(hostId, workspaceId);
  }

  public async renameWorkspace(
    hostId: string,
    workspaceId: string,
    title: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.workspaceToolsStore.renameWorkspace(hostId, workspaceId, title);
  }

  public requestWorkspaceScripts(hostId: string, workspaceId: string): boolean {
    return this.workspaceToolsStore.requestWorkspaceScripts(hostId, workspaceId);
  }

  public getWorkspaceScripts(hostId: string, workspaceId: string): WorkspaceScriptInfoDto[] {
    return this.workspaceToolsStore.getWorkspaceScripts(hostId, workspaceId);
  }

  public startWorkspaceScript(hostId: string, workspaceId: string, scriptName: string): boolean {
    return this.workspaceToolsStore.startWorkspaceScript(hostId, workspaceId, scriptName);
  }

  public stopWorkspaceScript(hostId: string, workspaceId: string, scriptName: string): boolean {
    return this.workspaceToolsStore.stopWorkspaceScript(hostId, workspaceId, scriptName);
  }

  public resolveProjectWorkspaces(
    hostId: string,
    projectCwd: string,
    projectDirectories?: string[],
    targetGroupId?: string
  ): WorkspaceDto[] {
    return this.workspaceToolsStore.resolveProjectWorkspaces(
      hostId,
      projectCwd,
      projectDirectories,
      targetGroupId
    );
  }

  public resolveActiveWorktreeWorkspace(): OrbitWorktreeHandoffContext | null {
    return this.workspaceToolsStore.resolveActiveWorktreeWorkspace();
  }

  public openWorktreeHandoffSheet(
    hostId: string,
    workspaceId: string,
    sourceAgentId: string | null,
    cwd: string,
    title: string = ''
  ): void {
    this.workspaceToolsStore.openWorktreeHandoffSheet(hostId, workspaceId, sourceAgentId, cwd, title);
  }

  public openWorkspaceScriptsSheet(hostId: string, workspaceId: string, title: string = ''): void {
    this.workspaceToolsStore.openWorkspaceScriptsSheet(hostId, workspaceId, title);
  }

  public openCreateWorkspaceV2Sheet(hostId: string, sourceCwd: string, title: string = ''): void {
    this.workspaceToolsStore.openCreateWorkspaceV2Sheet(hostId, sourceCwd, title);
  }

  public openRenameWorkspaceSheet(hostId: string, workspaceId: string, currentTitle: string = ''): void {
    this.workspaceToolsStore.openRenameWorkspaceSheet(hostId, workspaceId, currentTitle);
  }

  public spawnScopedWorkspacePeer(
    hostId: string,
    workspaceId: string,
    cwd: string,
    handle: string,
    prompt: string,
    provider: string = ''
  ): boolean {
    return this.workspaceToolsStore.spawnScopedWorkspacePeer(hostId, workspaceId, cwd, handle, prompt, provider);
  }

  // --- Unified Scoped Side Question (/btw) State Machine (delegated to OrbitSideQuestionStore) ---

  public resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null] {
    if (agentId !== null && agentId.trim().length > 0) {
      const card = this.findAgentCardOnHost(hostId, agentId.trim());
      if (card !== null && card.provider.trim().length > 0) {
        const modelVal = (card.model !== null && card.model.trim().length > 0) ? card.model.trim() : null;
        return [card.provider.trim(), modelVal];
      }
    }
    const detail = this.getScopedHostDetail(hostId);
    const defaultProvider = (
      detail !== null &&
      detail.host.available_providers.length > 0 &&
      hostId !== this.selectedHostId
    )
      ? detail.host.available_providers[0]
      : this.composerProvider;
    const defaultModel = hostId === this.selectedHostId && this.composerModel.trim().length > 0
      ? this.composerModel.trim()
      : null;
    return [defaultProvider, defaultModel];
  }

  public resolveExecutionDefaultsForScope(
    hostId: string,
    agentId: string | null
  ): [string, string | null, string, boolean] {
    if (agentId !== null && agentId.trim().length > 0) {
      const card = this.findAgentCardOnHost(hostId, agentId.trim());
      if (card !== null && card.provider.trim().length > 0) {
        const provider = card.provider.trim();
        const modelVal = (card.model !== null && card.model.trim().length > 0) ? card.model.trim() : null;
        const effortVal =
          card.effort !== undefined && card.effort !== null && card.effort.trim().length > 0
            ? card.effort.trim()
            : (hostId === this.selectedHostId && agentId.trim() === this.selectedAgentId
              ? this.composerEffort.trim()
              : '');
        const fastVal =
          card.fast_mode !== undefined && card.fast_mode !== null
            ? card.fast_mode
            : (hostId === this.selectedHostId && agentId.trim() === this.selectedAgentId
              ? this.composerFastMode
              : false);
        return [provider, modelVal, effortVal, fastVal];
      }
    }
    const snap = this.resolveModelSnapshotForScope(hostId, agentId);
    const effortVal = hostId === this.selectedHostId ? this.composerEffort.trim() : '';
    const fastVal = hostId === this.selectedHostId ? this.composerFastMode : false;
    return [snap[0], snap[1], effortVal, fastVal];
  }

  public getScopedSideQuestionState(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): OrbitScopedSideQuestionState {
    return this.sideQuestionStore.getState(scopeKey, hostId, agentId, cwd);
  }

  public selectScopedSideQuestionProvider(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    provider: string
  ): void {
    this.sideQuestionStore.selectProvider(scopeKey, hostId, agentId, cwd, provider);
  }

  public selectScopedSideQuestionModelEffort(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    provider: string,
    model: string,
    effort: string
  ): void {
    this.sideQuestionStore.selectModelAndEffort(scopeKey, hostId, agentId, cwd, provider, model, effort);
  }

  public selectScopedSideQuestionEffort(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    effort: string
  ): void {
    this.sideQuestionStore.selectEffort(scopeKey, hostId, agentId, cwd, effort);
  }

  public toggleScopedSideQuestionFastMode(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): void {
    this.sideQuestionStore.toggleFastMode(scopeKey, hostId, agentId, cwd);
  }

  public async attachScopedSideQuestionPhotoUri(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    uri: string
  ): Promise<boolean> {
    return await this.sideQuestionStore.attachUri(
      scopeKey,
      hostId,
      agentId,
      cwd,
      uri,
      'photo.jpg',
      'image/jpeg',
      true
    );
  }

  public async attachScopedSideQuestionDocumentUri(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    uri: string
  ): Promise<boolean> {
    return await this.sideQuestionStore.attachUri(
      scopeKey,
      hostId,
      agentId,
      cwd,
      uri,
      'attachment.txt',
      'application/octet-stream',
      false
    );
  }

  public async pasteScopedSideQuestionClipboardImage(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): Promise<boolean> {
    return await this.sideQuestionStore.pasteClipboardImage(scopeKey, hostId, agentId, cwd);
  }

  public removeScopedSideQuestionAttachment(scopeKey: string, attachmentId: string): void {
    this.sideQuestionStore.removeAttachment(scopeKey, attachmentId);
  }

  public hydrateAndWarmScopedSideQuestion(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): void {
    this.sideQuestionStore.hydrateAndWarm(scopeKey, hostId, agentId, cwd);
  }

  public cancelScopedSideQuestion(scopeKey: string): void {
    this.sideQuestionStore.cancel(scopeKey);
  }

  public hostSupportsRichSideSessions(hostId: string): boolean {
    return this.sideQuestionStore.hostSupportsRichSideSessions(hostId);
  }

  public async promoteScopedSideQuestionToSession(
    scopeKey: string,
    useWorktree: boolean
  ): Promise<void> {
    await this.sideQuestionStore.promoteToSession(scopeKey, useWorktree);
  }

  public setScopedSideQuestionDraft(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    draft: string
  ): void {
    this.sideQuestionStore.setDraft(scopeKey, hostId, agentId, cwd, draft);
  }

  public clearScopedSideQuestion(scopeKey: string): void {
    this.sideQuestionStore.clear(scopeKey);
  }

  public revokeScopedSideQuestion(scopeKey: string): void {
    this.sideQuestionStore.revoke(scopeKey);
  }

  public dropScopeAndRevokeSideQuestion(scopeKey: string): void {
    this.sideQuestionStore.revoke(scopeKey);
    this.sidePanelStore.dropScope(scopeKey);
  }

  private revokeSideQuestionsForHost(hostId: string): void {
    this.sideQuestionStore.revokeForHost(hostId);
  }

  private remapScopedSideQuestion(
    oldScopeKey: string,
    newScopeKey: string,
    newAgentId: string,
    newCwd?: string
  ): void {
    this.sideQuestionStore.remapScope(oldScopeKey, newScopeKey, newAgentId, newCwd);
  }

  public submitBtwFromComposer(question: string): string {
    return this.sideQuestionStore.submitFromComposer(question);
  }

  public submitScopedSideQuestion(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    question: string,
    source: 'user' | 'auto' = 'user',
    modelSnapshot?: [string, string | null]
  ): string {
    return this.sideQuestionStore.submit(scopeKey, hostId, agentId, cwd, question, source, modelSnapshot);
  }

  // --- Cross-Host Subagent Crew, Timelines, Steer & Archive (delegated to OrbitSubagentCrewStore) ---

  public clearArchivedSubagentLocalMark(hostId: string, agentId: string): void {
    this.subagentCrewStore.clearArchivedSubagentLocalMark(hostId, agentId);
  }

  public isSubagentArchivedLocally(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto
  ): boolean {
    return this.subagentCrewStore.isSubagentArchivedLocally(rootHostId, rootAgentId, sub);
  }

  public isSessionFocusedOnMainStage(hostId: string, agentId: string): boolean {
    return this.subagentCrewStore.isSessionFocusedOnMainStage(hostId, agentId);
  }

  public getScopedSubagentsForSession(hostId: string, agentId: string): SessionSubagentEntryDto[] {
    return this.subagentCrewStore.getScopedSubagentsForSession(hostId, agentId);
  }

  public isHostOnlineForHydration(hostId: string): boolean {
    return this.subagentCrewStore.isHostOnlineForHydration(hostId);
  }

  private prewarmSubagentTimelineOnTap(
    actualChildHost: string,
    managedChildId: string | null,
    directParentHost: string,
    directParentAgent: string,
    providerSubId: string | null
  ): void {
    this.subagentCrewStore.prewarmSubagentTimelineOnTap(
      actualChildHost,
      managedChildId,
      directParentHost,
      directParentAgent,
      providerSubId
    );
  }

  private cancelDeferredSidebarRefresh(): void {
    this.subagentCrewStore.cancelDeferredSidebarRefresh();
  }

  private scheduleDeferredSidebarRefresh(): void {
    this.subagentCrewStore.scheduleDeferredSidebarRefresh();
  }

  public cancelSidebarSessionPrewarm(): void {
    this.subagentCrewStore.cancelSidebarSessionPrewarm();
  }

  public scheduleSidebarSessionPrewarm(): void {
    this.subagentCrewStore.scheduleSidebarSessionPrewarm();
  }

  private cancelActiveSessionSubagentPrewarm(): void {
    this.subagentCrewStore.cancelActiveSessionSubagentPrewarm();
  }

  private scheduleActiveSessionSubagentPrewarm(hostId: string, agentId: string): void {
    this.subagentCrewStore.scheduleActiveSessionSubagentPrewarm(hostId, agentId);
  }

  private prewarmCrewSubagentsForScope(rootHostId: string, rootAgentId: string): void {
    this.subagentCrewStore.prewarmCrewSubagentsForScope(rootHostId, rootAgentId);
  }

  public prewarmCrewProviderSubagents(
    rootHostId: string,
    rootAgentId: string,
    subagents: SessionSubagentEntryDto[]
  ): void {
    this.subagentCrewStore.prewarmCrewProviderSubagents(rootHostId, rootAgentId, subagents);
  }

  public bindScopedManagedSession(
    hostId: string,
    agentId: string,
    forceSubscribe: boolean = false
  ): OrbitStageSession | null {
    return this.subagentCrewStore.bindScopedManagedSession(hostId, agentId, forceSubscribe);
  }

  public loadScopedProviderSubagentTurnsJson(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    fallbackPrompt: string | null = null,
    subscribe: boolean = false,
    forceSubscribe: boolean = false
  ): string {
    return this.subagentCrewStore.loadScopedProviderSubagentTurnsJson(
      directParentHostId,
      directParentAgentId,
      providerSubagentId,
      fallbackPrompt,
      subscribe,
      forceSubscribe
    );
  }

  public loadScopedProviderSubagentTurns(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    fallbackPrompt: string | null = null,
    subscribe: boolean = false
  ): StageTurnDto[] {
    return this.subagentCrewStore.loadScopedProviderSubagentTurns(
      directParentHostId,
      directParentAgentId,
      providerSubagentId,
      fallbackPrompt,
      subscribe
    );
  }

  public loadScopedProviderSubagentTimeline(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    subscribe: boolean = false
  ): TimelineItemDto[] {
    return this.subagentCrewStore.loadScopedProviderSubagentTimeline(
      directParentHostId,
      directParentAgentId,
      providerSubagentId,
      subscribe
    );
  }

  public async steerScopedAgent(
    hostId: string, agentId: string, prompt: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.subagentCrewStore.steerScopedAgent(hostId, agentId, prompt);
  }

  public archiveScopedSubagent(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto
  ): boolean {
    return this.subagentCrewStore.archiveScopedSubagent(rootHostId, rootAgentId, sub);
  }

  public archiveSettledSubagentsForSession(
    rootHostId: string,
    rootAgentId: string,
    subagents: SessionSubagentEntryDto[]
  ): OrbitSubagentBatchArchiveOutcome {
    return this.subagentCrewStore.archiveSettledSubagentsForSession(rootHostId, rootAgentId, subagents);
  }

  // --- Scoped Automations Helpers (delegated to OrbitAutomationsStore) ---

  public async loadScopedAutomations(
    hostId: string,
    refreshHostDetail: boolean = false
  ): Promise<OrbitScopedAutomationsData> {
    return await this.automationsStore.loadScopedAutomations(hostId, refreshHostDetail);
  }

  public async createScopedSchedule(
    hostId: string,
    cwd: string,
    name: string,
    cronExpr: string,
    prompt: string,
    useWorktree: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.automationsStore.createScopedSchedule(hostId, cwd, name, cronExpr, prompt, useWorktree);
  }

  public pauseScopedSchedule(hostId: string, scheduleId: string): void {
    this.automationsStore.pauseScopedSchedule(hostId, scheduleId);
  }

  public resumeScopedSchedule(hostId: string, scheduleId: string): void {
    this.automationsStore.resumeScopedSchedule(hostId, scheduleId);
  }

  public runScopedScheduleOnce(hostId: string, scheduleId: string): void {
    this.automationsStore.runScopedScheduleOnce(hostId, scheduleId);
  }

  public deleteScopedSchedule(hostId: string, scheduleId: string): void {
    this.automationsStore.deleteScopedSchedule(hostId, scheduleId);
  }

  public loadScopedScheduleRuns(
    hostId: string,
    scheduleId: string,
    fetchRemote: boolean = true
  ): ScheduleRunRecordDto[] {
    return this.automationsStore.loadScopedScheduleRuns(hostId, scheduleId, fetchRemote);
  }

  public async createScopedConditionalTimer(
    hostId: string,
    agentId: string | null,
    durationSeconds: number,
    prompt: string,
    conditionKind: string
  ): Promise<boolean> {
    return await this.automationsStore.createScopedConditionalTimer(
      hostId,
      agentId,
      durationSeconds,
      prompt,
      conditionKind
    );
  }

  public async cancelScopedConditionalTimer(hostId: string, timerId: string): Promise<boolean> {
    return await this.automationsStore.cancelScopedConditionalTimer(hostId, timerId);
  }

  public async fireScopedConditionalTimerNow(hostId: string, timerId: string): Promise<boolean> {
    return await this.automationsStore.fireScopedConditionalTimerNow(hostId, timerId);
  }

  public async startScopedGoalRun(
    hostId: string,
    agentId: string | null,
    objective: string,
    verifyCmd: string | null,
    maxIterations: number
  ): Promise<boolean> {
    return await this.automationsStore.startScopedGoalRun(
      hostId,
      agentId,
      objective,
      verifyCmd,
      maxIterations
    );
  }

  public async controlScopedGoalRun(hostId: string, goalId: string, action: string): Promise<boolean> {
    return await this.automationsStore.controlScopedGoalRun(hostId, goalId, action);
  }

  public async createScopedMonitorWatch(
    hostId: string,
    agentId: string | null,
    name: string,
    kind: string,
    target: string,
    pattern: string | null
  ): Promise<boolean> {
    return await this.automationsStore.createScopedMonitorWatch(hostId, agentId, name, kind, target, pattern);
  }

  public async stopScopedMonitorWatch(hostId: string, monitorId: string): Promise<boolean> {
    return await this.automationsStore.stopScopedMonitorWatch(hostId, monitorId);
  }

  public async startScopedDagWorkflow(
    hostId: string,
    cwd: string,
    name: string,
    stepPrompt: string
  ): Promise<boolean> {
    return await this.automationsStore.startScopedDagWorkflow(hostId, cwd, name, stepPrompt);
  }

  public async cancelScopedWorkflowRun(hostId: string, runId: string): Promise<boolean> {
    return await this.automationsStore.cancelScopedWorkflowRun(hostId, runId);
  }

  public automationSubmitLockKey(
    scopeKey: string,
    tabId: string,
    hostId: string,
    agentId: string | null,
    cwd: string | null,
    formKind: string
  ): string {
    return this.automationsStore.automationSubmitLockKey(scopeKey, tabId, hostId, agentId, cwd, formKind);
  }

  public isAutomationFormSubmitting(lockKey: string): boolean {
    return this.automationsStore.isAutomationFormSubmitting(lockKey);
  }

  public acquireAutomationSubmitToken(lockKey: string): number {
    return this.automationsStore.acquireAutomationSubmitToken(lockKey);
  }

  public releaseAutomationSubmitToken(lockKey: string, token: number): boolean {
    return this.automationsStore.releaseAutomationSubmitToken(lockKey, token);
  }

  public exportCurrentSessionTranscript(
    format: string,
    includeThinking: boolean,
    includeTools: boolean,
    includeTimestamps: boolean,
    hostId?: string,
    agentId?: string
  ): ExportedTranscriptDto | null {
    const targetHostId = hostId !== undefined && hostId.trim().length > 0
      ? hostId.trim()
      : this.selectedHostId;
    const targetAgentId = agentId !== undefined && agentId.trim().length > 0
      ? agentId.trim()
      : this.selectedAgentId;
    if (this.bridge === null || targetHostId.length === 0 || targetAgentId.length === 0) {
      return null;
    }
    try {
      const opts: ExportOptionsDto = {
        format: format,
        include_thinking: includeThinking,
        include_tool_calls: includeTools,
        include_timestamps: includeTimestamps
      };
      const raw = this.bridge.exportAgentTranscriptJson(
        targetHostId,
        targetAgentId,
        JSON.stringify(opts)
      );
      return JSON.parse(raw) as ExportedTranscriptDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'exportAgentTranscriptJson failed', err as Object);
      this.showToast((err as Error).message || 'Export failed', true);
      return null;
    }
  }

  // 18. PR-3 Stage & Composer Parity Helpers (Clock, Lightbox, Occupancy, Steer/Queue, Goal Shelf)

  public getAppCacheDir(): string {
    return this.appCacheDir;
  }

  public setScopedRunningTickActive(key: string, running: boolean): void {
    if (this.liveClock.setScopedRunningTickActive(key, running)) {
      this.syncLiveClockState();
    }
  }

  private hasVisibleScopedRunningSession(): boolean {
    if (this.liveClock.hasScopedRunningRegistrations()) {
      return true;
    }
    if (this.isSidePanelActuallyVisible()) {
      const tab = this.sidePanelStore.activeTab;
      if (tab !== null && (tab.kind === 'subagent' || tab.kind === 'peer')) {
        const candidateAgentId =
          tab.childAgentId !== undefined && tab.childAgentId !== null && tab.childAgentId.length > 0
            ? tab.childAgentId
            : (tab.agentId !== null ? tab.agentId : '');
        if (tab.hostId.length > 0 && candidateAgentId.length > 0) {
          const sess = this.stageStore.getSession(tab.hostId, candidateAgentId);
          if (sess !== null && sess.agent !== null) {
            if (
              isAgentForegroundRunning(
                sess.agent.is_running,
                sess.agent.has_background_tasks,
                sess.agent.status_label
              ) ||
              sess.agent.is_awaiting_permission ||
              sess.agent.status.state === 'awaiting_permission'
            ) {
              return true;
            }
          }
        }
      }
    }
    return false;
  }

  private hasActiveRunningGoal(): boolean {
    const goal = this.activeSessionGoal();
    return goal !== null && (goal.status === 'running' || goal.status === 'verifying');
  }

  public syncLiveClockState(): void {
    const shouldTick =
      this.isActiveAgentRunning() ||
      this.isActiveAgentAwaitingPermission() ||
      this.hasVisibleScopedRunningSession() ||
      this.hasActiveRunningGoal();
    this.liveClock.sync(shouldTick, this.isAppInBackground);
  }

  public findRouterRecommendation(
    requestId: string,
    agentId?: string,
    hostId?: string
  ): RouterRecommendationDto | null {
    const cleanId = requestId.trim();
    const targetHost = hostId !== undefined && hostId.trim().length > 0
      ? hostId.trim()
      : this.selectedHostId.trim();
    const detail = targetHost.length > 0
      ? this.getScopedHostDetail(targetHost)
      : this.currentHostDetail;
    if (cleanId.length === 0 || detail === null) {
      return null;
    }
    const cleanAgent = (agentId ?? this.selectedAgentId).trim();
    const summaries: PendingPermissionSummaryDto[] = detail.pending_permissions ?? [];
    for (let i = 0; i < summaries.length; i++) {
      if (
        summaries[i].request_id === cleanId &&
        (cleanAgent.length === 0 || summaries[i].agent_id === cleanAgent)
      ) {
        const rec = summaries[i].router_recommendation;
        return rec !== undefined && rec !== null ? rec : null;
      }
    }
    return null;
  }

  public openDiagramLightbox(
    title: string,
    svg: string,
    source: string,
    isDark: boolean
  ): number {
    if (svg.trim().length === 0) {
      return 0;
    }
    const presentationId = this.shellStore.openModal({
      kind: 'diagram_viewer',
      title: title,
      diagramSource: source,
      diagramSvg: svg,
      lightboxContentKind: 'diagram',
      lightboxHtml: buildDiagramLightboxHtml(svg, isDark)
    });
    this.triggerHapticPreset('selection');
    return presentationId;
  }

  public openMathLightbox(tex: string, mathMl: string, isDark: boolean): number {
    const presentationId = this.shellStore.openModal({
      kind: 'diagram_viewer',
      diagramSource: tex,
      diagramSvg: '',
      lightboxContentKind: 'math',
      lightboxHtml: buildMathLightboxHtml(tex, mathMl, isDark)
    });
    this.triggerHapticPreset('selection');
    return presentationId;
  }

  public closeWebviewLightbox(presentationId?: number): boolean {
    if (presentationId !== undefined && presentationId > 0) {
      return this.shellStore.closeModalByPresentationId(presentationId);
    }
    if (this.shellStore.isLightboxPresented) {
      this.shellStore.closeModal();
      return true;
    }
    return false;
  }

  public isActiveAgentAwaitingPermission(): boolean {
    if (this.pendingPermissions.length > 0 || this.pendingQuestions.length > 0) {
      return true;
    }
    if (this.currentAgent !== null) {
      return (
        this.currentAgent.is_awaiting_permission ||
        this.currentAgent.status.state === 'awaiting_permission'
      );
    }
    return false;
  }

  public submitComposerWithBehavior(
    behavior: ActiveTurnSendBehavior,
    overridePrompt?: string,
    isVoice: boolean = false
  ): void {
    const rawInput = (overridePrompt !== undefined ? overridePrompt : this.composerText).trim();
    if (overridePrompt === undefined && !this.hasComposerDraftContent()) {
      return;
    }
    if (overridePrompt !== undefined && rawInput.length === 0) {
      return;
    }
    if (this.bridge === null || this.selectedHostId.length === 0) {
      this.showToast(
        this.selectedHostId.length === 0
          ? 'Pair or select a host first'
          : 'Native core unavailable in previewer',
        true
      );
      return;
    }

    const hasActiveAgent = this.selectedAgentId.length > 0 && !this.isNewSessionDraft;
    const agent = this.currentAgent;
    const effectiveVoice = isVoice || (overridePrompt === undefined && this.composerHasVoiceOrigin);
    const mode = resolvePromptDispatchMode({
      hasActiveAgent: hasActiveAgent,
      isRunning: this.isActiveAgentRunning(),
      statusState: agent !== null ? agent.status.state : 'idle',
      statusLabel: agent !== null ? agent.status_label : '',
      isAwaitingPermission: agent !== null ? agent.is_awaiting_permission : false,
      hasPendingPermissions: this.pendingPermissions.length > 0,
      hasPendingQuestions: this.pendingQuestions.length > 0,
      hasBackgroundTasks: agent !== null ? agent.has_background_tasks : undefined,
      hasArmedTimers: agent !== null && agent.has_armed_timers === true,
      supportsServerQueue: this.selectedHostSupportsServerQueue(),
      wantsSteer: behavior === 'steer',
      isVoice: effectiveVoice
    });

    if (mode === 'send_idle') {
      this.dispatchIdlePrompt(overridePrompt);
      return;
    }
    if (mode === 'enqueue_server' || mode === 'enqueue_local') {
      if (overridePrompt !== undefined) {
        this.composerText = overridePrompt;
      }
      this.enqueueCurrentDraft();
      return;
    }
    if (this.isActiveAgentAwaitingPermission()) {
      if (overridePrompt !== undefined) {
        this.composerText = overridePrompt;
      }
      this.enqueueCurrentDraft();
      return;
    }

    // Active-turn steer or interrupt dispatch via core `send_prompt_with_behavior_json`
    const detailForSteer = this.hostDetailFor(this.selectedHostId);
    const supportsV2 = detailForSteer !== null && detailForSteer.host.supports_command_kernel_v2 === true;
    let resolvedCommandInvocation: Object | null = null;
    let composedFromPlan: ComposedPromptWithActionsDto | null = null;
    if (overridePrompt === undefined) {
      const plan = this.resolveSlashInputPlanForCurrentDraft(rawInput);
      if (plan !== null) {
        if (this.handleLocalSlashPlanFromKernel(plan, supportsV2, true, rawInput)) {
          return;
        }
        const planKind = (plan['kind'] as string | null) ?? 'not_slash';
        if (planKind === 'send_prompt') {
          if (
            (plan['force_queue_if_busy_non_plan'] as boolean | null) === true &&
            normalizeModeSlug(this.composerMode) !== 'plan'
          ) {
            this.enqueueCurrentDraft();
            return;
          }
          const invObj = (plan['command_invocation'] as Object | null) ?? null;
          resolvedCommandInvocation = supportsV2 ? invObj : null;
          const wireFromPlan = (plan['wire_prompt'] as string | null) ?? '';
          const displayFromPlan = (plan['display_prompt'] as string | null) ?? '';
          const badgesFromPlan = (plan['badges'] as PromptBadgeDto[] | null) ?? [];
          composedFromPlan = {
            wire_prompt: wireFromPlan,
            display_prompt: displayFromPlan,
            badges: badgesFromPlan,
            effective_directive: this.parseSlashDirectiveEnum(
              ((plan['leading_command'] as string | null) ?? this.activeSlashDirective)
            ),
            is_empty:
              wireFromPlan.trim().length === 0 &&
              displayFromPlan.trim().length === 0 &&
              badgesFromPlan.length === 0 &&
              resolvedCommandInvocation === null,
            is_btw: false,
            btw_question: null,
            is_compact: false
          };
        }
      }
    }

    const composed = composedFromPlan !== null
      ? composedFromPlan
      : this.composePromptViaCore(
          rawInput,
          overridePrompt === undefined ? this.activeSlashDirective : '',
          overridePrompt === undefined ? this.composerBadges : [],
          overridePrompt === undefined ? this.quotedSnippets : [],
          overridePrompt === undefined ? this.stagedAttachments : [],
          overridePrompt === undefined ? this.inlineMentions : []
        );
    if (composed === null || composed.is_empty) {
      return;
    }
    if (overridePrompt === undefined && this.tryHandleLocalComposedSlashAction(composed)) {
      return;
    }
    if (overridePrompt === undefined && composed.is_btw) {
      const q = (composed.btw_question ?? '').trim();
      this.composerText = '';
      this.activeSlashDirective = '';
      this.composerHasVoiceOrigin = false;
      if (q.length > 0) {
        this.askSideQuestion(q);
      } else {
        this.openSideQuestionSheet();
      }
      return;
    }
    if (overridePrompt === undefined && composed.is_compact) {
      // Forward the already-composed DTO directly into the queue without re-composing or
      // stripping legitimate focus like `/compact syntax` (R3-02).
      const queuePayload = this.normalizeCompactComposedForQueue(composed, rawInput);
      this.enqueueComposedPromptItem(queuePayload, rawInput, true, true);
      return;
    }

    const badgesJson = composed.badges.length > 0 ? JSON.stringify(composed.badges) : null;
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const stableMsgId = `u_${this.nextUniqueQueueId(Date.now())}`;
    const draftSnapshot: PendingIdleDraftSnapshot | null = overridePrompt === undefined
      ? {
          hostId: targetHostId,
          agentId: targetAgentId,
          rawText: this.composerText,
          slashDirective: this.activeSlashDirective,
          badges: this.composerBadges.slice(),
          quotedSnippets: this.quotedSnippets.slice(),
          stagedAttachments: this.stagedAttachments.slice(),
          inlineMentions: this.inlineMentions.slice(),
          worktreeBranch: this.worktreeBranch
        }
      : null;
    if (draftSnapshot !== null) {
      const scopedCwd =
        this.currentAgent !== null && this.currentAgent.cwd.trim().length > 0
          ? this.currentAgent.cwd
          : this.activeCwd;
      this.seedSentPromptImagesForTurn(
        targetHostId,
        targetAgentId,
        composed.display_prompt,
        draftSnapshot.stagedAttachments,
        scopedCwd
      );
      this.bumpAttachmentGenerationOnDraftClear();
      this.composerStore.clearActiveDraft(true);
      this.publishLiveComposerDraft('', true);
      this.composerHasVoiceOrigin = false;
      this.composerBadges = [];
      this.stagedAttachments = [];
      this.inlineMentions = [];
      this.quotedSnippets = [];
      this.draftExtrasByScope.delete(composerDraftScopeKey(targetHostId, targetAgentId));
    }
    const req: SendPromptWithBehaviorRequestDto = {
      host_id: targetHostId,
      agent_id: targetAgentId,
      prompt: composed.wire_prompt,
      display_prompt: composed.display_prompt,
      badges_json: badgesJson,
      behavior: 'steer',
      message_id: stableMsgId,
      command_invocation: resolvedCommandInvocation
    };
    // Await remote Ack/RpcError BEFORE unlinking temporary clipboard previews or showing success
    // toast, restoring the full draft snapshot losslessly on rejection (R6-04 parity).
    void Promise.resolve(this.bridge.sendPromptWithBehaviorJson(JSON.stringify(req))).then((): void => {
      if (draftSnapshot !== null) {
        this.cleanupStagedAttachmentTempPreviews(draftSnapshot.stagedAttachments);
      }
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.reloadStage();
      } else {
        const scopedSession = this.stageStore.getSession(targetHostId, targetAgentId);
        if (scopedSession !== null) {
          this.stageStore.fetchIncremental(scopedSession, 24).catch((_err: Object) => {
            // Best-effort refresh for scoped subagent/peer session
          });
        }
      }
      this.showToast('Steering active turn', false);
      this.triggerHapticPreset('success');
    }).catch((e: Object): void => {
      if (draftSnapshot !== null) {
        this.restoreContentIntoDraftScope(
          draftSnapshot.hostId,
          draftSnapshot.agentId,
          draftSnapshot.rawText,
          draftSnapshot.slashDirective,
          draftSnapshot.badges,
          draftSnapshot.quotedSnippets,
          draftSnapshot.stagedAttachments,
          draftSnapshot.inlineMentions,
          draftSnapshot.worktreeBranch,
          true
        );
      }
      this.showToast((e as Error).message || 'Failed to send prompt', true);
    });
  }

  public async reorderQueuedPrompts(orderedIds: string[]): Promise<void> {
    if (this.selectedHostId.length === 0 || this.selectedAgentId.length === 0 || orderedIds.length === 0) {
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const key = this.agentQueueKey(targetHostId, targetAgentId);
    const prevOrderIds: string[] = [];
    for (let i = 0; i < this.activeQueuedPrompts.length; i++) {
      prevOrderIds.push(this.activeQueuedPrompts[i].id);
    }
    const current = this.activeQueuedPrompts;
    const byId: Map<string, QueuedPromptItem> = new Map<string, QueuedPromptItem>();
    for (let i = 0; i < current.length; i++) {
      byId.set(current[i].id, current[i]);
    }
    const reordered: QueuedPromptItem[] = [];
    for (let i = 0; i < orderedIds.length; i++) {
      const found = byId.get(orderedIds[i]);
      if (found !== undefined) {
        reordered.push(found);
        byId.delete(orderedIds[i]);
      }
    }
    byId.forEach((leftover: QueuedPromptItem): void => {
      reordered.push(leftover);
    });
    const nextReorderGen = (this.queueReorderGenByAgent.get(key) ?? 0) + 1;
    this.queueReorderGenByAgent.set(key, nextReorderGen);
    this.queuedPromptsByAgent.set(key, reordered);
    this.activeQueuedPrompts = reordered;

    if (this.hostSupportsServerQueueById(targetHostId) && this.bridge !== null) {
      this.fleetStore.bumpHostDetailGeneration(targetHostId);
      try {
        await this.bridge.reorderQueuedPrompts(
          targetHostId,
          targetAgentId,
          JSON.stringify(orderedIds)
        );
      } catch (err) {
        orbitLogWarn('OrbitStore', 'reorderQueuedPrompts failed', err as Object);
        // Rollback ONLY relative order of still-present pre-reorder items while preserving any
        // items concurrently enqueued while the reorder was in flight (e.g. item C, R3-06).
        if (this.queueReorderGenByAgent.get(key) === nextReorderGen) {
          const currentStored = this.queuedPromptsByAgent.get(key);
          if (currentStored !== undefined) {
            const restoredStored = rollbackQueueOrderPreservingNewItems(
              currentStored,
              prevOrderIds,
              (it: QueuedPromptItem): string => it.id
            );
            this.queuedPromptsByAgent.set(key, restoredStored);
          }
          if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
            this.activeQueuedPrompts = rollbackQueueOrderPreservingNewItems(
              this.activeQueuedPrompts,
              prevOrderIds,
              (it: QueuedPromptItem): string => it.id
            );
          }
        }
        this.showToast((err as Error).message || 'Failed to reorder queue', true);
        return;
      }
    }
    this.triggerHapticPreset('selection');
  }

  public reorderQueuedPromptByIndex(fromIndex: number, toIndex: number): void {
    const items = this.activeQueuedPrompts;
    if (
      fromIndex === toIndex ||
      fromIndex < 0 ||
      toIndex < 0 ||
      fromIndex >= items.length ||
      toIndex >= items.length
    ) {
      return;
    }
    if (
      this.isActiveQueueItemBusy(items[fromIndex].id) ||
      this.isActiveQueueItemBusy(items[toIndex].id)
    ) {
      return;
    }
    const ids: string[] = [];
    for (let i = 0; i < items.length; i++) {
      ids.push(items[i].id);
    }
    const removed = ids.splice(fromIndex, 1);
    if (removed.length === 0) {
      return;
    }
    ids.splice(toIndex, 0, removed[0]);
    void this.reorderQueuedPrompts(ids);
  }

  public moveQueuedPrompt(itemId: string, delta: number): void {
    if (this.isActiveQueueItemBusy(itemId)) {
      return;
    }
    const items = this.activeQueuedPrompts;
    let idx = -1;
    for (let i = 0; i < items.length; i++) {
      if (items[i].id === itemId) {
        idx = i;
        break;
      }
    }
    if (idx < 0) {
      return;
    }
    this.reorderQueuedPromptByIndex(idx, idx + delta);
  }

  public async steerQueuedPromptNow(itemId: string): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    if (this.isActiveAgentAwaitingPermission()) {
      this.showToast('Resolve pending approval before steering', false);
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetAgentId = this.selectedAgentId;
    const key = this.agentQueueKey(targetHostId, targetAgentId);
    const flightKey = `${key}::${itemId}`;
    // Mutual exclusion across Edit / Remove / Send / Steer on the same `queue_id` (R7-05).
    if (this.isQueueItemOpInFlight(flightKey)) {
      return;
    }
    const syncState = this.serverQueueSyncStateByKey.get(flightKey);
    if (this.hostSupportsServerQueueById(targetHostId) && syncState !== 'failed_retryable') {
      if (!this.hostSupportsSafeQueueFlushById(targetHostId)) {
        this.showToast('Upgrade host daemon to steer queued prompts safely', false);
        return;
      }
      this.markQueueItemFlushInFlight(flightKey);
      // Delegate atomically to daemon and await `request_id`-matched Ack before clearing
      // pending mirror, attachments, or displaying success toast (P1-5 / P0-A).
      try {
        await this.bridge.flushQueuedPromptNow(targetHostId, targetAgentId, itemId);
      } catch (e) {
        this.showToast((e as Error).message || 'Steer failed', true);
        return;
      } finally {
        this.clearQueueItemFlushInFlight(flightKey);
      }
      this.serverQueueSyncStateByKey.delete(flightKey);
      this.fleetStore.bumpHostDetailGeneration(targetHostId);
      const existingLocal = this.queuedPromptsByAgent.get(key);
      const removedAttachments: ComposerAttachmentItem[] = [];
      if (existingLocal !== undefined) {
        const restLocal: QueuedPromptItem[] = [];
        for (let i = 0; i < existingLocal.length; i++) {
          if (existingLocal[i].id !== itemId) {
            restLocal.push(existingLocal[i]);
          } else {
            for (let aIdx = 0; aIdx < existingLocal[i].stagedAttachments.length; aIdx++) {
              removedAttachments.push(existingLocal[i].stagedAttachments[aIdx]);
            }
          }
        }
        if (restLocal.length > 0) {
          this.queuedPromptsByAgent.set(key, restLocal);
        } else {
          this.queuedPromptsByAgent.delete(key);
        }
      }
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.syncActiveQueuedPrompts();
        this.reloadStage();
      }
      if (removedAttachments.length > 0) {
        this.cleanupStagedAttachmentTempPreviews(removedAttachments);
      }
      this.showToast('Steering queued prompt', false);
      this.triggerHapticPreset('action');
      return;
    }

    let target: QueuedPromptItem | null = null;
    const localMirror = this.queuedPromptsByAgent.get(key);
    if (localMirror !== undefined) {
      for (let i = 0; i < localMirror.length; i++) {
        if (localMirror[i].id === itemId) {
          target = localMirror[i];
          break;
        }
      }
    }
    if (target === null) {
      for (let i = 0; i < this.activeQueuedPrompts.length; i++) {
        if (this.activeQueuedPrompts[i].id === itemId) {
          target = this.activeQueuedPrompts[i];
          break;
        }
      }
    }
    if (target === null) {
      return;
    }
    const stableMessageId = this.resolveStableQueueMessageId(target);
    const prevSyncState = syncState;
    const req: SendPromptWithBehaviorRequestDto = {
      host_id: targetHostId,
      agent_id: targetAgentId,
      prompt: target.wirePrompt,
      display_prompt: target.displayPrompt,
      badges_json: target.badgesJson,
      behavior: 'steer',
      message_id: stableMessageId
    };
    this.markQueueItemFlushInFlight(flightKey);
    if (this.hostSupportsServerQueueById(targetHostId)) {
      this.serverQueueSyncStateByKey.set(flightKey, 'pending_server_confirm');
    }
    // Await daemon Ack/RpcError BEFORE deleting local mirror, unlinking PNG previews, or showing
    // success toast; on rejection restore `failed_retryable` with 0 PNG unlinks (R6-04 / R7-05).
    try {
      if (!this.hasConfirmedAuthoritativePromptMessageId(targetHostId, targetAgentId, stableMessageId)) {
        await this.bridge.sendPromptWithBehaviorJson(JSON.stringify(req));
      }
    } catch (e) {
      if (this.hostSupportsServerQueueById(targetHostId) || prevSyncState === 'failed_retryable') {
        this.serverQueueSyncStateByKey.set(flightKey, 'failed_retryable');
      }
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.syncActiveQueuedPrompts();
      }
      this.showToast((e as Error).message || 'Steer failed', true);
      return;
    } finally {
      this.clearQueueItemFlushInFlight(flightKey);
    }
    this.serverQueueSyncStateByKey.delete(flightKey);
    const latestLocal = this.queuedPromptsByAgent.get(key);
    let removedFromMirror = false;
    if (latestLocal !== undefined) {
      const restLocal: QueuedPromptItem[] = [];
      for (let i = 0; i < latestLocal.length; i++) {
        if (latestLocal[i].id !== itemId) {
          restLocal.push(latestLocal[i]);
        } else {
          removedFromMirror = true;
        }
      }
      if (restLocal.length > 0) {
        this.queuedPromptsByAgent.set(key, restLocal);
      } else {
        this.queuedPromptsByAgent.delete(key);
      }
    }
    if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
      this.syncActiveQueuedPrompts();
      this.reloadStage();
    }
    if (removedFromMirror) {
      this.cleanupStagedAttachmentTempPreviews(target.stagedAttachments);
    }
    this.showToast('Steering queued prompt', false);
    this.triggerHapticPreset('action');
  }

  public async pasteAuthorizedClipboardImageForActiveScope(): Promise<boolean> {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      this.showToast('Select a host first to attach images', true);
      return false;
    }
    // Freeze session target at the EXACT moment the user taps PasteButton (P0-3).
    const targetHostId = this.selectedHostId;
    const targetDraftScopeKey = this.activeComposerDraftScopeKey();
    const targetGeneration = this.composerAttachmentGeneration;
    this.activeStagingCount += 1;
    this.isStagingAttachment = true;
    let previewPathToClean = '';
    try {
      const encoded = await readAuthorizedClipboardImagePngAsync(this.appCacheDir);
      if (encoded === null || encoded.bytes.length === 0) {
        if (
          targetGeneration === this.composerAttachmentGeneration &&
          targetDraftScopeKey === this.activeComposerDraftScopeKey()
        ) {
          this.showToast('No image in clipboard', false);
        }
        return false;
      }
      previewPathToClean = encoded.previewPath;
      if (
        targetGeneration !== this.composerAttachmentGeneration ||
        targetDraftScopeKey !== this.activeComposerDraftScopeKey() ||
        targetHostId !== this.selectedHostId
      ) {
        unlinkTempClipboardPreview(previewPathToClean, this.appCacheDir);
        return false;
      }
      const rawJson = await this.bridge.stageAttachmentJson(
        targetHostId,
        encoded.filename,
        'image/png',
        encoded.bytes
      );
      if (
        targetGeneration !== this.composerAttachmentGeneration ||
        targetDraftScopeKey !== this.activeComposerDraftScopeKey() ||
        targetHostId !== this.selectedHostId
      ) {
        unlinkTempClipboardPreview(previewPathToClean, this.appCacheDir);
        return false;
      }
      const staged = JSON.parse(rawJson) as StagedAttachmentDto;
      const item: ComposerAttachmentItem = {
        id: `att_clip_${Date.now()}_${this.stagedAttachments.length}`,
        path: staged.path,
        filename: staged.filename.length > 0 ? staged.filename : encoded.filename,
        sizeBytes: staged.size_bytes,
        isImage: true,
        localUri: encoded.localUri
      };
      this.stagedAttachments = this.stagedAttachments.concat([item]);
      previewPathToClean = '';
      this.showToast('Pasted image from clipboard', false);
      this.triggerHapticPreset('action');
      return true;
    } catch (e) {
      if (previewPathToClean.length > 0) {
        unlinkTempClipboardPreview(previewPathToClean, this.appCacheDir);
      }
      orbitLogWarn('OrbitStore', 'pasteAuthorizedClipboardImageForActiveScope failed', e as Object);
      if (
        targetGeneration === this.composerAttachmentGeneration &&
        targetHostId === this.selectedHostId
      ) {
        this.showToast((e as Error).message || 'Failed to paste image', true);
      }
      return false;
    } finally {
      if (targetGeneration === this.composerAttachmentGeneration) {
        this.activeStagingCount = Math.max(0, this.activeStagingCount - 1);
        this.isStagingAttachment = this.activeStagingCount > 0;
      }
    }
  }

  public async stageClipboardImageForScope(
    targetHostId: string,
    targetDraftScopeKey: string,
    targetGeneration: number,
    bytes: Uint8Array,
    filename: string,
    mimeType: string,
    localUri: string
  ): Promise<boolean> {
    if (bytes.length === 0) {
      unlinkTempClipboardPreview(localUri, this.appCacheDir);
      return false;
    }
    if (
      this.bridge === null ||
      targetHostId.length === 0 ||
      targetGeneration !== this.composerAttachmentGeneration ||
      targetDraftScopeKey !== this.activeComposerDraftScopeKey() ||
      targetHostId !== this.selectedHostId
    ) {
      unlinkTempClipboardPreview(localUri, this.appCacheDir);
      return false;
    }
    this.activeStagingCount += 1;
    this.isStagingAttachment = true;
    try {
      const rawJson = await this.bridge.stageAttachmentJson(
        targetHostId,
        filename,
        mimeType,
        bytes
      );
      if (
        targetGeneration !== this.composerAttachmentGeneration ||
        targetDraftScopeKey !== this.activeComposerDraftScopeKey() ||
        targetHostId !== this.selectedHostId
      ) {
        unlinkTempClipboardPreview(localUri, this.appCacheDir);
        return false;
      }
      const staged = JSON.parse(rawJson) as StagedAttachmentDto;
      const item: ComposerAttachmentItem = {
        id: `att_clip_${Date.now()}_${this.stagedAttachments.length}`,
        path: staged.path,
        filename: staged.filename.length > 0 ? staged.filename : filename,
        sizeBytes: staged.size_bytes,
        isImage: true,
        localUri: localUri
      };
      this.stagedAttachments = this.stagedAttachments.concat([item]);
      this.showToast('Pasted image from clipboard', false);
      this.triggerHapticPreset('action');
      return true;
    } catch (e) {
      unlinkTempClipboardPreview(localUri, this.appCacheDir);
      orbitLogWarn('OrbitStore', 'stageClipboardImageForScope failed', e as Object);
      if (targetGeneration === this.composerAttachmentGeneration && targetHostId === this.selectedHostId) {
        this.showToast((e as Error).message || 'Failed to paste image', true);
      }
      return false;
    } finally {
      if (targetGeneration === this.composerAttachmentGeneration) {
        this.activeStagingCount = Math.max(0, this.activeStagingCount - 1);
        this.isStagingAttachment = this.activeStagingCount > 0;
      }
    }
  }

  public async stageClipboardImage(
    bytes: Uint8Array,
    filename: string,
    mimeType: string,
    localUri: string
  ): Promise<void> {
    await this.stageClipboardImageForScope(
      this.selectedHostId,
      this.activeComposerDraftScopeKey(),
      this.composerAttachmentGeneration,
      bytes,
      filename,
      mimeType,
      localUri
    );
  }

  public clearContextOccupancy(): void {
    this.contextOccupancySeq += 1;
    this.contextOccupancy = null;
    this.contextOccupancyHostId = '';
    this.contextOccupancyAgentId = '';
    this.contextOccupancyBusy = false;
    this.contextOccupancyStale = false;
  }

  public async refreshContextOccupancy(): Promise<ContextOccupancyBreakdownDto | null> {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      this.isNewSessionDraft
    ) {
      this.clearContextOccupancy();
      return null;
    }
    const hostId = this.selectedHostId;
    const agentId = this.selectedAgentId;
    this.contextOccupancySeq += 1;
    const curSeq = this.contextOccupancySeq;
    this.contextOccupancyBusy = true;
    try {
      const raw = await this.bridge.getContextOccupancyJson(hostId, agentId);
      if (
        curSeq !== this.contextOccupancySeq ||
        this.selectedHostId !== hostId ||
        this.selectedAgentId !== agentId
      ) {
        return null;
      }
      const parsed = JSON.parse(raw) as ContextOccupancyBreakdownDto;
      this.contextOccupancy = parsed;
      this.contextOccupancyHostId = hostId;
      this.contextOccupancyAgentId = agentId;
      this.contextOccupancyStale = false;
      return parsed;
    } catch (_err) {
      if (curSeq === this.contextOccupancySeq) {
        if (
          this.contextOccupancy !== null &&
          this.contextOccupancyHostId === hostId &&
          this.contextOccupancyAgentId === agentId
        ) {
          this.contextOccupancyStale = true;
        } else {
          this.contextOccupancy = null;
          this.contextOccupancyHostId = '';
          this.contextOccupancyAgentId = '';
          this.contextOccupancyStale = false;
        }
      }
      return null;
    } finally {
      if (curSeq === this.contextOccupancySeq) {
        this.contextOccupancyBusy = false;
      }
    }
  }

  public async getControlOperationStatus(
    hostId: string,
    opId: string
  ): Promise<ControlOperationStatusDto | null> {
    const trimmedOpId = opId.trim();
    if (this.bridge === null || hostId.trim().length === 0 || trimmedOpId.length === 0) {
      return null;
    }
    try {
      const raw = await this.bridge.getControlOperationStatusJson(hostId, trimmedOpId);
      return JSON.parse(raw) as ControlOperationStatusDto;
    } catch (_err) {
      return null;
    }
  }

  public async compactActiveAgentContext(
    expectedHostId?: string,
    expectedAgentId?: string
  ): Promise<boolean> {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0 ||
      this.isNewSessionDraft ||
      this.compactContextBusy
    ) {
      return false;
    }
    const hostId = expectedHostId !== undefined && expectedHostId.length > 0
      ? expectedHostId
      : this.selectedHostId;
    const agentId = expectedAgentId !== undefined && expectedAgentId.length > 0
      ? expectedAgentId
      : this.selectedAgentId;
    if (hostId !== this.selectedHostId || agentId !== this.selectedAgentId) {
      return false;
    }
    if (this.isActiveAgentAwaitingPermission()) {
      this.showToastResource($r('app.string.context_compact_resolve_approval_toast'), false);
      return false;
    }
    this.compactContextBusy = true;
    try {
      await this.bridge.compactAgentContextJson(hostId, agentId);
      this.showToastResource($r('app.string.context_compacting_toast'), false);
      this.triggerHapticPreset('action');
      if (this.selectedHostId === hostId && this.selectedAgentId === agentId) {
        this.reloadStage();
        void this.refreshContextOccupancy();
      }
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'compactAgentContextJson failed', err as Object);
      const errMsg = err instanceof Error ? err.message.trim() : '';
      if (errMsg.length > 0) {
        this.showToast(errMsg, true);
      } else {
        this.showToastResource($r('app.string.context_compact_failed_toast'), true);
      }
      return false;
    } finally {
      this.compactContextBusy = false;
    }
  }

  public async previewRewindAgent(toSeq: number): Promise<RewindPreviewDto | null> {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0
    ) {
      return null;
    }
    try {
      const raw = await this.bridge.previewRewindAgentJson(
        this.selectedHostId,
        this.selectedAgentId,
        toSeq
      );
      return JSON.parse(raw) as RewindPreviewDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'previewRewindAgentJson failed', err as Object);
      return null;
    }
  }

  public updateAgentConfig(req: UpdateAgentRequestDto): void {
    if (this.bridge === null) {
      return;
    }
    try {
      this.bridge.updateAgentJson(JSON.stringify(req));
      this.reloadHostAsync(req.host_id);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updateAgentJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update agent', true);
    }
  }

  public activeSessionGoal(): GoalRunRecordDto | null {
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      return null;
    }
    return selectSessionGoalRun(this.goalRuns, this.selectedAgentId);
  }

  public dismissGoalInShelf(goalId: string): void {
    const next = addDismissedGoalId(this.dismissedGoalIds, goalId);
    this.dismissedGoalIds = next;
    this.prefsStore.saveDismissedGoalIds(next);
    const clean = goalId.trim();
    if (clean.length > 0) {
      const patch: Record<string, Object> = {};
      patch['dismissed_goal_ids_add'] = [clean];
      this.pushUiPreferencesPatch(patch);
    }
  }

  private goalVersionKey(hostId: string, goalId: string): string {
    return `${hostId}::${goalId}`;
  }

  private bumpGoalWriteVersion(hostId: string, goalId: string): number {
    const key = this.goalVersionKey(hostId, goalId);
    const next = (this.goalWriteVersionByKey.get(key) ?? 0) + 1;
    this.goalWriteVersionByKey.set(key, next);
    return next;
  }

  private isLatestGoalWriteVersion(hostId: string, goalId: string, expectedVersion: number): boolean {
    const key = this.goalVersionKey(hostId, goalId);
    return (this.goalWriteVersionByKey.get(key) ?? 0) === expectedVersion;
  }

  private bumpGoalCommittedVersion(hostId: string, goalId: string): number {
    const key = this.goalVersionKey(hostId, goalId);
    const next = (this.goalCommittedVersionByKey.get(key) ?? 0) + 1;
    this.goalCommittedVersionByKey.set(key, next);
    return next;
  }

  private snapshotGoalReadStartForHost(hostId: string): GoalReadStartSnapshot {
    const writeSnap: Map<string, number> = new Map<string, number>();
    const committedSnap: Map<string, number> = new Map<string, number>();
    const prefix = `${hostId}::`;
    this.goalWriteVersionByKey.forEach((ver: number, k: string): void => {
      if (k.startsWith(prefix)) {
        writeSnap.set(k, ver);
      }
    });
    this.goalCommittedVersionByKey.forEach((ver: number, k: string): void => {
      if (k.startsWith(prefix)) {
        committedSnap.set(k, ver);
      }
    });
    this.goalListReadSeq += 1;
    return {
      writeVersions: writeSnap,
      committedVersions: committedSnap,
      readSeq: this.goalListReadSeq
    };
  }

  public async updateGoalRun(req: UpdateGoalRunRequestDto): Promise<boolean> {
    if (this.bridge === null || req.host_id.length === 0 || req.goal_id.length === 0) {
      return false;
    }
    const writeVersion = this.bumpGoalWriteVersion(req.host_id, req.goal_id);
    const vKey = this.goalVersionKey(req.host_id, req.goal_id);
    this.inFlightGoalWritesByKey.set(vKey, (this.inFlightGoalWritesByKey.get(vKey) ?? 0) + 1);
    let writeCommitted = false;
    try {
      const json = await this.bridge.updateGoalRunJson(JSON.stringify(req));
      const updated = JSON.parse(json) as GoalRunRecordDto;
      // Reject both cross-host late responses AND stale same-goal out-of-order responses (P0-4 / R3-05).
      if (!this.isLatestGoalWriteVersion(req.host_id, req.goal_id, writeVersion)) {
        return false;
      }
      if (this.selectedHostId === req.host_id) {
        const next: GoalRunRecordDto[] = [];
        let replaced = false;
        for (let i = 0; i < this.goalRuns.length; i++) {
          if (this.goalRuns[i].goal_id === updated.goal_id) {
            next.push(updated);
            replaced = true;
          } else {
            next.push(this.goalRuns[i]);
          }
        }
        if (!replaced) {
          next.push(updated);
        }
        this.goalRuns = next;
        this.pendingServerGoalByKey.delete(vKey);
        this.bumpGoalCommittedVersion(req.host_id, req.goal_id);
        writeCommitted = true;
        this.showToast('Goal updated', false);
        this.triggerHapticPreset('action');
      }
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updateGoalRunJson failed', err as Object);
      if (
        this.selectedHostId === req.host_id &&
        this.isLatestGoalWriteVersion(req.host_id, req.goal_id, writeVersion)
      ) {
        this.showToast((err as Error).message || 'Failed to update goal', true);
      }
      return false;
    } finally {
      const rem = (this.inFlightGoalWritesByKey.get(vKey) ?? 1) - 1;
      if (rem > 0) {
        this.inFlightGoalWritesByKey.set(vKey, rem);
      } else {
        this.inFlightGoalWritesByKey.delete(vKey);
      }
      if (rem <= 0 && !writeCommitted && this.selectedHostId === req.host_id) {
        this.goalRuns = applyPendingServerGoalOnWriteFailure(
          req.host_id,
          req.goal_id,
          this.goalRuns,
          this.goalCommittedVersionByKey,
          this.inFlightGoalWritesByKey,
          this.pendingServerGoalByKey,
          this.lastAppliedGoalListReadSeqByHost
        );
      }
    }
  }

  // --- PR-6 Settings & Tier-2 Extensions Scoped Actions (delegated to OrbitSettingsExtensionsService) ---

  public exportHostPairingUriScoped(hostId: string): OrbitScopedActionOutcome<string> {
    return this.settingsExtService.exportHostPairingUriScoped(hostId);
  }

  public applyRelayToFleetScoped(rawRelayUrl: string): OrbitScopedActionOutcome<number> {
    return this.settingsExtService.applyRelayToFleetScoped(rawRelayUrl);
  }

  public async getUsageInsightsScoped(
    hostId: string,
    days: number
  ): Promise<OrbitScopedActionOutcome<UsageInsightsSnapshotDto>> {
    return await this.settingsExtService.getUsageInsightsScoped(hostId, days);
  }

  public async listExternalMcpServersScoped(
    hostId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<ExternalMcpServerRecordDto[]>> {
    return await this.settingsExtService.listExternalMcpServersScoped(hostId, cwd);
  }

  public async toggleExternalMcpServerScoped(
    hostId: string,
    serverId: string,
    enabled: boolean,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.settingsExtService.toggleExternalMcpServerScoped(hostId, serverId, enabled, cwd);
  }

  public async listManagedSkillsScoped(
    hostId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<ManagedSkillRecordDto[]>> {
    return await this.settingsExtService.listManagedSkillsScoped(hostId, cwd);
  }

  public async listProjectMemoriesScoped(
    hostId: string,
    cwd: string,
    limit: number = 100
  ): Promise<OrbitScopedActionOutcome<ProjectMemoryItemDto[]>> {
    return await this.settingsExtService.listProjectMemoriesScoped(hostId, cwd, limit);
  }

  public async confirmProjectMemoryScoped(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.settingsExtService.confirmProjectMemoryScoped(hostId, memoryId, cwd);
  }

  public async deleteProjectMemoryScoped(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.settingsExtService.deleteProjectMemoryScoped(hostId, memoryId, cwd);
  }

  public async listPluginsScoped(hostId: string): Promise<OrbitScopedActionOutcome<InstalledPluginDto[]>> {
    return await this.settingsExtService.listPluginsScoped(hostId);
  }

  public async setPluginEnabledScoped(
    hostId: string,
    pluginId: string,
    enabled: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    return await this.settingsExtService.setPluginEnabledScoped(hostId, pluginId, enabled);
  }

  public async getSandboxConfigScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<SandboxPolicyDto | null>> {
    return await this.settingsExtService.getSandboxConfigScoped(hostId);
  }

  public async listCliHarnessesScoped(
    hostId: string,
    includeAcp: boolean = true
  ): Promise<OrbitScopedActionOutcome<CliHarnessStatusDto[]>> {
    return await this.settingsExtService.listCliHarnessesScoped(hostId, includeAcp);
  }

  public async updateCliHarnessesScoped(
    hostId: string,
    harnessIds: string[],
    includeAcp: boolean,
    refreshModels: boolean
  ): Promise<OrbitScopedActionOutcome<CliHarnessUpdateReportDto>> {
    return await this.settingsExtService.updateCliHarnessesScoped(
      hostId,
      harnessIds,
      includeAcp,
      refreshModels
    );
  }
}
