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
  GithubDeviceFlowPollDto,
  GithubDeviceFlowStartDto,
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
  evictInactiveSideQuestions,
  evictMapByHost,
  evictSetByHost,
  trimMapRetainingKey
} from './stores/OrbitStoreCacheEviction';
import {
  LIGHT_PALETTE,
  OrbitThemePalette,
  OrbitTokens,
  resolveOrbitPalette
} from '../theme/OrbitTokens';
import { OrbitDiagramSvgCache } from '../components/stage/DiagramSvgCache';
import { trimDiagramMemCache } from '../components/stage/DiagramBlockView';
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

const EMPTY_STAGE_TURNS: OrbitStageTurnModel[] = [];
const EMPTY_STAGE_ROWS: OrbitStageRow[] = [];
const EMPTY_STAGE_ROWS_DATA_SOURCE: OrbitStageRowsDataSource = new OrbitStageRowsDataSource(EMPTY_STAGE_ROWS);

function agentCardsEquivalent(a: AgentCardDto | null, b: AgentCardDto | null): boolean {
  if (a === b) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.agent_id === b.agent_id &&
    a.workspace_id === b.workspace_id &&
    a.cwd === b.cwd &&
    a.title === b.title &&
    a.provider === b.provider &&
    a.model === b.model &&
    a.effort === b.effort &&
    a.fast_mode === b.fast_mode &&
    a.mode === b.mode &&
    a.status.state === b.status.state &&
    (a.status.source ?? '') === (b.status.source ?? '') &&
    (a.activity_state ?? '') === (b.activity_state ?? '') &&
    (a.foreground_phase ?? '') === (b.foreground_phase ?? '') &&
    a.status_label === b.status_label &&
    a.latest_seq === b.latest_seq &&
    a.is_running === b.is_running &&
    a.is_foreground_running === b.is_foreground_running &&
    a.is_background_waiting === b.is_background_waiting &&
    a.has_background_tasks === b.has_background_tasks &&
    a.has_armed_timers === b.has_armed_timers &&
    a.has_running_subagents === b.has_running_subagents &&
    a.has_pending_async_work === b.has_pending_async_work &&
    (a.waiting_on?.timers ?? 0) === (b.waiting_on?.timers ?? 0) &&
    (a.waiting_on?.subagents ?? 0) === (b.waiting_on?.subagents ?? 0) &&
    (a.waiting_on?.background_tasks ?? 0) === (b.waiting_on?.background_tasks ?? 0) &&
    (a.waiting_on?.goals ?? 0) === (b.waiting_on?.goals ?? 0) &&
    (a.foreground_started_at_ms ?? 0) === (b.foreground_started_at_ms ?? 0) &&
    a.attention === b.attention &&
    a.is_awaiting_permission === b.is_awaiting_permission &&
    a.archived_at_rfc3339 === b.archived_at_rfc3339 &&
    a.is_pinned === b.is_pinned &&
    a.is_unread === b.is_unread &&
    (a.queued_prompts?.length ?? 0) === (b.queued_prompts?.length ?? 0)
  );
}
const EMPTY_TIMELINE_MODELS: OrbitTimelineItemModel[] = [];
const EMPTY_DIFF_FILES: DiffFileDto[] = [];
const EMPTY_PLAN_STEPS: SessionPlanStepDto[] = [];
const EMPTY_SUBAGENTS: SessionSubagentEntryDto[] = [];
const EMPTY_BACKGROUND_TASKS: SessionBackgroundTaskDto[] = [];

interface ScopedSubtreeParentNode {
  hostId: string;
  agentId: string;
  depth: number;
}

interface DraftModelSelection {
  model: string;
  effort: string;
}

interface SideQuestionDeltaBody {
  request_id?: string;
  text_delta?: string;
}

interface SideQuestionDoneBody {
  request_id?: string;
  full_text?: string;
  error?: string | null;
  cancelled?: boolean;
}

interface SideQuestionEnvelopeDto {
  kind?: string;
  request_id?: string;
  Delta?: SideQuestionDeltaBody;
  Done?: SideQuestionDoneBody;
  text_delta?: string;
  full_text?: string;
  error?: string | null;
  cancelled?: boolean;
  strategy?: string;
  step?: SideQuestionStepDto;
  notice?: SideQuestionWriteBlockDto;
}

export interface OrbitSideQuestionEntryItem {
  id: string;
  question: string;
  answer: string;
  error: string;
  streaming: boolean;
  cancelled: boolean;
  strategy: string;
  steps: SideQuestionStepDto[];
  writeBlocks: string[];
}

export interface OrbitScopedBoardData {
  workspace: WorkspaceDto | null;
  workspaceId: string;
  workspaceVerified: boolean;
  snapshotLoaded: boolean;
  content: string;
  revision: number;
  updatedBy: string;
  boardPath: string;
  peers: AgentCardDto[];
  events: WorkspaceEventRecordDto[];
}

export interface OrbitScopedAutomationsData {
  schedules: ScheduleSpecDto[];
  timers: ConditionalTimerRecordDto[];
  goals: GoalRunRecordDto[];
  monitors: MonitorWatchRecordDto[];
  workflows: WorkflowRunRecordDto[];
}

export interface OrbitWorkspaceFileWriteOutcome {
  ok: boolean;
  conflict: boolean;
  etag: string;
  currentContent: string | null;
  errorMessage: string;
}

export interface OrbitScopedBoardSaveOutcome {
  ok: boolean;
  conflict: boolean;
  currentRevision: number;
  currentContent: string;
  errorMessage: string;
  errorCode: string;
}

export interface OrbitWorktreeHandoffContext {
  hostId: string;
  workspaceId: string;
  sourceAgentId: string | null;
  cwd: string;
  branch: string;
  isWorktree: boolean;
  title: string;
}

export interface OrbitScopedGitCollabData {
  prStatus: GitPrStatusDto | null;
  stashes: GitStashEntryDto[];
  conflicts: GitConflictEntryDto[];
  rebaseStatus: GitRebaseStatusDto | null;
}

export interface OrbitScopedSideQuestionState {
  scopeKey: string;
  hostId: string;
  agentId: string | null;
  cwd: string;
  provider: string;
  model: string | null;
  draft: string;
  prompt: string;
  answer: string;
  error: string;
  streaming: boolean;
  cancelled: boolean;
  strategy: string;
  entries: OrbitSideQuestionEntryItem[];
  requestId: string;
  requestToken: number;
  generation: number;
}

export interface OrbitSubagentBatchArchiveOutcome {
  archivedCount: number;
  queuedCount: number;
  dismissedCount: number;
  failedCount: number;
}

export interface OrbitHydratedRootResult {
  status: 'resolved' | 'failed';
  hostId: string;
  rootAgentId: string;
  unresolvedHostId: string | null;
}

export interface ArchivedSessionEntryDto {
  readonly hostId: string;
  readonly hostName: string;
  readonly agent: AgentCardDto;
}

export interface ArchivedSessionDeleteTarget {
  readonly hostId: string;
  readonly agentId: string;
}

export type OrbitGitDiffModeState = 'idle' | 'loading' | 'confirmed' | 'unverified';

const ORBIT_MAX_GIT_DIFF_TRACKERS: number = 16;

interface OrbitGitDiffModeTracker {
  hostId: string;
  normCwd: string;
  rawCwd: string;
  focusPath: string | null;
  staged: boolean;
  requestSeq: number;
  modeState: OrbitGitDiffModeState;
  baselineDiffRevision: number;
  confirmedDiffRevision: number;
  dirtyWhileHidden: boolean;
  lastStatus: GitStatusSnapshotDto | null;
  cachedSnapshot: GitReviewDto | null;
  settleTimerId: number;
  lastTouchedAt: number;
  nonErrorLoadingRecoveryBudget: number;
  lastObservedIdentityEpoch: number;
  lastObservedStatusRevision: number;
  lastHandledErrorRevision: number;
  pendingErrorRecovery: boolean;
  errorObservedStatusRevision: number;
}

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

interface OrbitTimelinePrewarmTarget {
  readonly hostId: string;
  readonly agentId: string;
  readonly fetchRemote: boolean;
}

class OrbitStoreStageDeltaAdapter implements OrbitStageDeltaAppliedCallback {
  private readonly owner: OrbitHarmonyStore;

  constructor(owner: OrbitHarmonyStore) {
    this.owner = owner;
  }

  onDeltaApplied(session: OrbitStageSession, delta: AgentStageDeltaDto): void {
    this.owner.handleStageDeltaAppliedFromStore(session, delta);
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

export interface FrozenAttachmentScope {
  hostId: string;
  agentId: string;
  cwd: string;
  attachmentGen: number;
}

interface ComposedPromptWithActionsDto extends ComposedPromptDto {
  is_fork?: boolean;
  fork_worktree?: boolean;
  fork_branch?: string | null;
  fork_prompt?: string | null;
  fast_mode_action?: string | null;
}

interface ComposerDraftExtras {
  badges: PromptBadgeDto[];
  quotedSnippets: QuotedDiffSnippet[];
  stagedAttachments: ComposerAttachmentItem[];
  inlineMentions: InlineMentionRegistration[];
  worktreeBranch: string;
}

interface PendingIdleDraftSnapshot {
  hostId: string;
  agentId: string;
  rawText: string;
  slashDirective: string;
  badges: PromptBadgeDto[];
  quotedSnippets: QuotedDiffSnippet[];
  stagedAttachments: ComposerAttachmentItem[];
  inlineMentions: InlineMentionRegistration[];
  worktreeBranch: string;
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

interface ScopedSubagentCacheEntry {
  sig: string;
  entries: SessionSubagentEntryDto[];
}

@ObservedV2
export class OrbitHarmonyStore {
  private static instance: OrbitHarmonyStore | null = null;
  private bridge: OrbitCoreBridge | null = null;
  private abilityContext: common.Context | undefined = undefined;
  private isAppInBackground: boolean = false;
  private notificationSeq: number = 1000;
  private readonly notificationEngine: OrbitNotificationEngine = new OrbitNotificationEngine();
  private readonly pushPrefsByHost: Map<string, PushPreferencesDto> = new Map<string, PushPreferencesDto>();
  private routerDiscoveryInFlight: Promise<void> | null = null;
  private prefsStore: OrbitPreferencesStore = new OrbitPreferencesStore();
  private voiceController: OrbitVoiceInputController = new OrbitVoiceInputController();
  private voiceTimerId: number = -1;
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
  @Trace public sideQuestionRevision: number = 0;
  @Trace public automationSubmitRevision: number = 0;
  @Trace public archivedSubagentKeys: string[] = [];
  private readonly archivedSubagentIndex: Set<string> = new Set<string>();
  private readonly archivedManagedMarkRevByKey: Map<string, number> = new Map<string, number>();
  private readonly sideQuestionByScope: Map<string, OrbitScopedSideQuestionState> =
    new Map<string, OrbitScopedSideQuestionState>();
  private readonly activeSideQuestionScopeByToken: Map<number, string> = new Map<number, string>();
  private sideQuestionTokenSeq: number = 0;
  private promotingSideQuestion: boolean = false;
  private navigationSeq: number = 0;
  private inFlightAgentHydrationNavSeq: number = 0;
  private readonly createdOptimisticAgentKeys: Set<string> = new Set<string>();
  private readonly automationSubmitTokenByKey: Map<string, number> = new Map<string, number>();
  private automationSubmitSeq: number = 0;
  private readonly gitDiffModeTrackers: Map<string, OrbitGitDiffModeTracker> =
    new Map<string, OrbitGitDiffModeTracker>();
  private gitDiffTrackerClock: number = 0;
  private readonly scopedTerminalGridByKey: Map<string, string> = new Map<string, string>();
  private draftSelectionByProvider: Map<string, DraftModelSelection> = new Map<string, DraftModelSelection>();
  private hasUserCustomizedDraftModel: boolean = false;
  private cachedLocalNotificationCopy: LocalNotificationCopyStrings | null = null;
  private readonly effortDescriptionCache: Map<string, string> = new Map<string, string>();
  private readonly scopedSubagentsCache: Map<string, ScopedSubagentCacheEntry> =
    new Map<string, ScopedSubagentCacheEntry>();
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
  @Trace public isVoiceRecording: boolean = false;
  @Trace public voiceInterimTranscript: string = '';
  @Trace public voiceElapsedSeconds: number = 0;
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
  @Trace public deviceLinkUri: string = '';
  @Trace public githubDeviceFlow: GithubDeviceFlowStartDto | null = null;
  @Trace public pushSyncedHostIds: string[] = [];
  @Trace public pushPrefs: PushPreferencesDto = {
    enabled: true,
    notify_permission_required: true,
    notify_turn_completed: true,
    notify_agent_error: true,
    notify_goal_finished: true,
    notify_timer_fired: true,
    include_message_preview: false
  };
  @Trace public scheduleRunsById: Record<string, ScheduleRunRecordDto[]> = {};
  @Trace public collapsedProjectIds: string[] = [];
  @Trace public collapsedWorkspaceIds: string[] = [];
  private applyingUiPreferences: boolean = false;
  @Trace public slashCommands: SlashCommandDto[] = [];
  private slashCommandsByScope: Map<string, SlashCommandDto[]> = new Map<string, SlashCommandDto[]>();
  private cachedFallbackCatalogs: ProviderModelCatalogDto[] = [];
  private diagramRenderCache: Map<string, RenderDiagramViewDto> = new Map<string, RenderDiagramViewDto>();
  private diagramRenderOrder: string[] = [];
  // R2-P1-1: Persist unfinished BOARD.md drafts (content + original baseRevision) in Store
  // keyed by verified `(hostId, workspaceId)` so drafts survive component unmount/remount.
  private workspaceBoardDrafts: Map<string, OrbitWorkspaceBoardDraft> = new Map<string, OrbitWorkspaceBoardDraft>();
  private pinnedThreadsFilePath: string = '';
  private draftPrefsFilePath: string = '';
  private appCacheDir: string = '';

  // PR-3 Stage & Composer State (Clock, Occupancy, Goal Shelf)
  private static readonly PERMISSION_RESOLVE_TIMEOUT_MS: number = 15_000;
  private static readonly SUBAGENT_TAP_DEDUPE_MS: number = 600;
  private static readonly CREW_PREWARM_SETTLED_TTL_MS: number = 30_000;
  private static readonly CREW_PREWARM_MAX_PROVIDER_COUNT: number = 4;
  private static readonly CREW_PREWARM_MAX_MANAGED_COUNT: number = 4;
  private static readonly SIDEBAR_PREWARM_DELAY_MS: number = 140;
  private static readonly SIDEBAR_PREWARM_MAX_LOCAL_COUNT: number = 4;
  private static readonly SIDEBAR_PREWARM_MAX_REMOTE_IDLE_COUNT: number = 3;
  private static readonly SIDEBAR_PREWARM_REMOTE_TTL_MS: number = 60_000;
  private static readonly SIDEBAR_REFRESH_AFTER_SWITCH_MS: number = 160;
  private static readonly STAGE_SUBAGENT_PREWARM_DELAY_MS: number = 450;
  private static readonly STAGE_SUBAGENT_PREWARM_MAX_PROVIDER_COUNT: number = 3;
  private static readonly STAGE_SUBAGENT_PREWARM_MAX_MANAGED_COUNT: number = 3;
  private static readonly STAGE_SUBAGENT_PREWARM_SETTLED_TTL_MS: number = 120_000;
  private readonly recentScopedSubscribeAtMs: Map<string, number> = new Map<string, number>();
  private sidebarPrewarmTimerId: number = -1;
  private sidebarPrewarmGen: number = 0;
  private crewManagedPrewarmGen: number = 0;
  private activeSubagentPrewarmTimerId: number = -1;
  private activeSubagentPrewarmGen: number = 0;
  private lastActiveSubagentPrewarmSig: string = '';
  private deferredSidebarRefreshTimerId: number = -1;
  @Trace public appBackgroundSeq: number = 0;
  @Trace public liveClockSec: number = Math.floor(Date.now() / 1000);
  @Trace public liveClockMin: number = Math.floor(Date.now() / 60000);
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
  private liveClockTimerId: number = -1;
  private liveClockMinTimerId: number = -1;
  private readonly activeScopedRunningKeys: Set<string> = new Set<string>();
  private resolvingPermissions: Map<string, string> = new Map<string, string>();
  private resolvingPermissionTimers: Map<string, number> = new Map<string, number>();
  private voiceOriginHostId: string = '';
  private voiceOriginAgentId: string = '';
  private voiceOriginScopeKey: string = '';
  private voiceSessionSeq: number = 0;
  private voiceFinalDeliveredSeq: number = -1;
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
  @Trace public cloudSyncBusy: boolean = false;
  @Trace public pushToken: string = '';
  @Trace public pushStatusMessage: string = '';
  @Trace public notificationsEnabled: boolean = false;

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
  private inFlightAutomationOps: Set<string> = new Set<string>();

  constructor() {
    this.eventScheduler = new OrbitEventFrameScheduler(new OrbitStoreEventFlushAdapter(this));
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
    const persisted = this.prefsStore.getPushPreferencesMap();
    this.pushPrefsByHost.clear();
    const keys = Object.keys(persisted);
    for (let i = 0; i < keys.length; i += 1) {
      const k = keys[i];
      this.pushPrefsByHost.set(k, clonePushPreferences(persisted[k]));
    }
    this.pushPrefs = clonePushPreferences(this.getPushPreferencesForHost(this.selectedHostId));
  }

  public getPushPreferencesForHost(hostId: string): PushPreferencesDto {
    const cleanHost = hostId.trim();
    if (cleanHost.length > 0) {
      const hostScoped = this.pushPrefsByHost.get(cleanHost);
      if (hostScoped !== undefined) {
        return hostScoped;
      }
    }
    const fallback = this.pushPrefsByHost.get('__default__');
    if (fallback !== undefined) {
      return fallback;
    }
    return defaultPushPreferences();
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

  public registerFileViewerBackHandler(handler: (() => boolean) | null): void {
    this.fileViewerBackHandler = handler;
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
    this.reloadWorkspaceFiles();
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

  private applyAuthoritativeAgentConfigToComposer(
    agent: AgentCardDto,
    forceModelSync: boolean
  ): boolean {
    const prevAgent = this.currentAgent;
    const incomingModel = (agent.model ?? '').trim();
    const incomingEffort = (agent.effort ?? '').trim();
    const modelChanged =
      forceModelSync ||
      prevAgent === null ||
      prevAgent.agent_id !== agent.agent_id ||
      prevAgent.provider !== agent.provider ||
      prevAgent.model !== agent.model ||
      prevAgent.effort !== agent.effort ||
      this.composerProvider !== agent.provider ||
      (incomingModel.length > 0 && this.composerModel !== incomingModel) ||
      (incomingEffort.length > 0 && this.composerEffort !== incomingEffort);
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
    const nextFast =
      agent.fast_mode === true &&
      this.providerModelSupportsFastMode(this.composerProvider, this.composerModel);
    if (this.composerFastMode !== nextFast) {
      this.composerFastMode = nextFast;
    }
    return agentCardChanged;
  }

  public handleStageDeltaAppliedFromStore(session: OrbitStageSession, delta: AgentStageDeltaDto): void {
    this.onStageDeltaApplied(session, delta);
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
      this.loadDraftPrefsFromDisk();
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
    this.composerStore.hydrate();
    if (this.composerStore.consumeLastSanitizeTruncated()) {
      this.showToastResource($r('app.string.composer_draft_truncated_toast'), false);
    }
    this.loadDraftPrefsFromDisk();
    this.seedLegacyUiPreferencesToCore();
    this.hydrateUiPreferencesFromCore(false);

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
      this.slashCommands = JSON.parse(
        this.bridge.slashCommandsJson('harmony', null)
      ) as SlashCommandDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'Failed to parse slash commands', err as Object);
    }
    this.preloadSlashCommandsForCurrentScope();

    this.bridge.subscribeEvents((err: Error | null, payloadJson: string) => {
      if (err !== null || payloadJson.length === 0) {
        return;
      }
      this.eventScheduler.enqueue(payloadJson);
    });
    this.reloadFleet();
    this.refreshSidebar();
    this.hydratePrimaryRouterSelection(true);
    this.personalAgentStore.refreshBriefing(true);
    this.refreshCloudSyncStatus();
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
    this.loadDraftPrefsFromDisk();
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

  public onAppPageHide(): void {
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

  private resolveInheritedNonPlanMode(): string {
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
    this.cancelSidebarSessionPrewarm();
    this.cancelActiveSessionSubagentPrewarm();
    this.stageStore.trimBackgroundCaches(isCritical ? 0 : keepRecentSessions);
    if (this.stageStore.activeSession !== null) {
      this.stageStore.rewindowExpandedSessions(this.stageStore.activeSession.key);
    } else {
      this.stageStore.rewindowExpandedSessions();
    }
    OrbitDiagramSvgCache.getInstance().trimOnMemoryPressure();
    trimDiagramMemCache(8);
    if (isCritical) {
      trimPromptImageCache(0);
    } else {
      trimPromptImageCache();
    }
    clearStyledTextCaches();
    this.scopedSubagentsCache.clear();
    this.markdownPreviewCache.clear();
    this.diagramRenderCache.clear();
    this.diagramRenderOrder = [];
    trimMapRetainingKey(this.slashCommandsByScope, this.sidePanelStore.activeScopeKey);
    evictInactiveSideQuestions(this.sideQuestionByScope, this.sidePanelStore.activeScopeKey);
    this.evictInactiveGitDiffTrackersOnMemoryPressure();
    if (isCritical) {
      this.fleetStore.trimBackgroundHosts(this.selectedHostId);
    }
    if (!this.showGitDiffSheet && !this.showInlineDiffInspector) {
      this.gitDiffFiles = [];
    }
    if (!this.showPtySheet) {
      this.terminalRows = [];
    }
  }

  private evictInactiveGitDiffTrackersOnMemoryPressure(): void {
    const toDelete: string[] = [];
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker, key: string): void => {
      if (!this.isTrackerCurrentlyVisibleReviewTab(tracker)) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.cachedSnapshot = null;
        tracker.lastStatus = null;
        toDelete.push(key);
      }
    });
    for (let i = 0; i < toDelete.length; i++) {
      this.gitDiffModeTrackers.delete(toDelete[i]);
    }
  }

  public dispose(): void {
    this.stopLiveClock();
    this.stopLiveClockMinuteTimer();
    this.cancelSidebarSessionPrewarm();
    this.cancelActiveSessionSubagentPrewarm();
    this.cancelDeferredSidebarRefresh();
    this.crewManagedPrewarmGen += 1;
    this.clearAllResolvingPermissions();
    this.activeScopedRunningKeys.clear();
    if (this.toastTimerId !== -1) {
      clearTimeout(this.toastTimerId);
      this.toastTimerId = -1;
    }
    if (this.voiceTimerId !== -1) {
      clearInterval(this.voiceTimerId);
      this.voiceTimerId = -1;
    }
    if (this.replayFinishTimerId !== -1) {
      clearTimeout(this.replayFinishTimerId);
      this.replayFinishTimerId = -1;
    }
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      if (tracker.settleTimerId !== -1) {
        clearTimeout(tracker.settleTimerId);
        tracker.settleTimerId = -1;
      }
    });
    this.voiceController.cancel();
    OrbitDiagramSvgCache.getInstance().dispose();
    this.scopedSubagentsCache.clear();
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
    this.recentScopedSubscribeAtMs.clear();
    this.lastActiveSubagentPrewarmSig = '';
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

  public onAppBackground(): void {
    this.stopLiveClock();
    this.stopLiveClockMinuteTimer();
    this.cancelSidebarSessionPrewarm();
    this.cancelActiveSessionSubagentPrewarm();
    this.cancelDeferredSidebarRefresh();
    this.crewManagedPrewarmGen += 1;
    this.isAppInBackground = true;
    notifyOrbitAppBackground();
    this.appBackgroundSeq += 1;
    this.eventScheduler.setBackgroundMode(true);
    this.stageStore.rewindowExpandedSessions();
    if (this.isCurrentSessionPersonalAgent()) {
      this.markPersonalAgentVisitedNow(this.selectedHostId, this.selectedAgentId);
    }
    this.composerStore.flushNow();
    this.sidePanelStore.flushNow();
    if (this.bridge !== null) {
      try {
        this.bridge.onAppBackground();
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onAppBackground failed', err as Object);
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
    this.recentScopedSubscribeAtMs.clear();
    this.lastActiveSubagentPrewarmSig = '';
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
          this.requestScopedGitReviewFetch(tab.hostId, tabCwd, staged, tab.path);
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
        await this.bridge.sendPromptWithMeta(
          hostId,
          agentId,
          nextItem.wirePrompt,
          nextItem.displayPrompt,
          nextItem.badgesJson,
          stableMessageId
        );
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
      (cwdPathsEquivalent(cwd, this.activeCwd) || cwdPathsEquivalent(cwd, st.cwd))
    ) {
      return st.branch.trim();
    }
    const detail = this.currentHostDetail;
    if (detail !== null) {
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
      this.bridge.refreshQuotas(hostId);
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
      this.onHostDetailLoaded(hostId, detail, true, goalReadStart);
    }
  }

  public reloadHostAsync(hostId: string, autoSelectFirstAgent: boolean = true): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    this.fleetStore.reloadHostAsync(hostId).then((detail: HostDetailDto | null): void => {
      if (detail === null) {
        return;
      }
      this.applyReplacedOptimisticMappings(hostId, detail);
      if (hostId === this.selectedHostId) {
        this.onHostDetailLoaded(hostId, detail, autoSelectFirstAgent, goalReadStart);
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
    goalReadStart: GoalReadStartSnapshot | null = null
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
          // Let `applyAuthoritativeAgentConfigToComposer` diff against the prior `this.currentAgent`
          // BEFORE updating `this.currentAgent`, so remote provider/model/effort changes apply live (P0-4).
          this.applyAuthoritativeAgentConfigToComposer(matchedAgent, false);
          this.bridge.markAgentSeen(hostId, this.selectedAgentId, matchedAgent.latest_seq);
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
    const prevHostId = hostId;
    const prevAgentId = this.selectedAgentId;
    const sameSession = !this.isNewSessionDraft && prevAgentId === agentId;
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
      this.bridge.markAgentSeen(hostId, agentId, matchedSeq);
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

  private onStageDeltaApplied(session: OrbitStageSession, delta: AgentStageDeltaDto): void {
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
        this.liveClockTimerId !== -1 ||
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
      const agentCardChanged = this.applyAuthoritativeAgentConfigToComposer(delta.agent, false);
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
        if (nextSeenSeq > prevSeenSeq) {
          this.lastMarkedSeenSeqByScope.set(seenScope, nextSeenSeq);
          this.bridge.markAgentSeen(
            this.selectedHostId,
            delta.agent.agent_id,
            nextSeenSeq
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
      const seenScope = `${this.selectedHostId}::${this.selectedAgentId}`;
      const prevSeenSeq = this.lastMarkedSeenSeqByScope.get(seenScope) ?? -1;
      if (delta.latest_seq > prevSeenSeq) {
        this.lastMarkedSeenSeqByScope.set(seenScope, delta.latest_seq);
        this.bridge.markAgentSeen(this.selectedHostId, this.selectedAgentId, delta.latest_seq);
      }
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
      this.bridge.refreshQuotas(hostId);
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

  public refreshQuotasForHostSilent(hostId: string): void {
    const clean = hostId.trim();
    if (this.bridge === null || clean.length === 0) {
      return;
    }
    try {
      this.bridge.refreshQuotas(clean);
      this.reloadHost(clean);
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
    this.hostActiveCwdMap.delete(clean);
    this.hostDefaultPrefsByHost.delete(clean);
    this.remoteSyncedComposerScopesByHost.delete(clean);
    this.lastAppliedGoalListReadSeqByHost.delete(clean);
    evictMapByHost(this.slashCommandsByScope, clean);
    evictMapByHost(this.scopedSubagentsCache, clean);
    evictMapByHost(this.workspaceBoardDrafts, clean);
    evictMapByHost(this.fileEditDrafts, clean);
    evictMapByHost(this.gitCommitMessageDrafts, clean);
    evictMapByHost(this.terminalLineInputDrafts, clean);
    evictMapByHost(this.filesSearchQueryByScope, clean);
    evictMapByHost(this.filesCurrentDirByScope, clean);
    evictMapByHost(this.pendingServerGoalByKey, clean);
    evictSetByHost(this.inFlightAutomationOps, clean);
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
          nextCwd.length > 0 ? nextCwd : undefined,
          nextHostId.length > 0 ? nextHostId : undefined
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
    const scopeKey = `${this.selectedHostId}::${this.selectedAgentId}`;
    const cached = this.slashCommandsByScope.get(scopeKey);
    if (cached !== undefined) {
      this.slashCommands = cached;
      return;
    }
    if (this.bridge !== null) {
      try {
        const fetched = JSON.parse(
          this.bridge.slashCommandsJson('harmony', null)
        ) as SlashCommandDto[];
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
      if (
        cmdLower.indexOf(clean) >= 0 ||
        idLower.indexOf(clean) >= 0 ||
        descLower.indexOf(clean) >= 0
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

  private applyFastModeSlashAction(action: string): void {
    const clean = action.trim().toLowerCase();
    let next: boolean = !this.composerFastMode;
    if (clean === 'enable' || clean === 'on') {
      next = true;
    } else if (clean === 'disable' || clean === 'off') {
      next = false;
    }
    if (next && !this.currentModelSupportsFastMode()) {
      this.showToastResource($r('app.string.slash_unsupported_toast', '/fast'), false);
      return;
    }
    this.composerFastMode = next;
    if (
      this.bridge !== null &&
      this.selectedHostId.length > 0 &&
      this.selectedAgentId.length > 0 &&
      !this.isNewSessionDraft
    ) {
      try {
        this.bridge.setAgentFastMode(this.selectedHostId, this.selectedAgentId, next);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'setAgentFastMode failed', err as Object);
      }
    } else if (this.bridge !== null && this.selectedHostId.length > 0) {
      this.publishLiveComposerDraft(this.composerText, true);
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
    if (cmd.id === 'new') {
      this.startNewSessionDraft();
      return;
    }
    if (cmd.id === 'settings') {
      if (onOpenSettings !== undefined) {
        onOpenSettings();
      } else {
        this.showHostSettingsSheet = true;
      }
      return;
    }
    const rawCmd = cmd.command.trim();
    const displayCmd = rawCmd.startsWith('/') ? rawCmd : `/${cmd.id}`;
    this.showToastResource($r('app.string.slash_unsupported_toast', displayCmd), false);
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
    if (
      this.isVoiceRecording ||
      this.voiceController.isActive() ||
      this.voiceOriginScopeKey.length > 0
    ) {
      this.voiceSessionSeq += 1;
      this.voiceOriginHostId = '';
      this.voiceOriginAgentId = '';
      this.voiceOriginScopeKey = '';
      this.voiceController.cancel();
      this.stopVoiceTimer();
      this.isVoiceRecording = false;
      this.voiceInterimTranscript = '';
      this.voiceElapsedSeconds = 0;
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

  public catalogForProvider(provider: string): ProviderModelCatalogDto | null {
    const detail = this.currentHostDetail;
    if (detail !== null) {
      for (let i = 0; i < detail.provider_catalogs.length; i++) {
        if (detail.provider_catalogs[i].provider === provider && detail.provider_catalogs[i].models.length > 0) {
          return detail.provider_catalogs[i];
        }
      }
    }
    return this.fallbackCatalogForProvider(provider);
  }

  private fallbackCatalogForProvider(provider: string): ProviderModelCatalogDto | null {
    for (let i = 0; i < this.cachedFallbackCatalogs.length; i++) {
      if (this.cachedFallbackCatalogs[i].provider === provider) {
        return this.cachedFallbackCatalogs[i];
      }
    }
    if (this.bridge !== null) {
      try {
        return JSON.parse(
          this.bridge.fallbackProviderCatalogJson(provider)
        ) as ProviderModelCatalogDto;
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
  public catalogForHostProvider(hostId: string, provider: string): ProviderModelCatalogDto | null {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return this.catalogForProvider(provider);
    }
    const detail = this.hostDetailFor(cleanHost);
    if (detail !== null) {
      for (let i = 0; i < detail.provider_catalogs.length; i++) {
        if (detail.provider_catalogs[i].provider === provider) {
          return detail.provider_catalogs[i];
        }
      }
      return null;
    }
    if (cleanHost === this.selectedHostId.trim()) {
      return this.catalogForProvider(provider);
    }
    return this.fallbackCatalogForProvider(provider);
  }

  public resolveModelSelectionFromCore(
    provider: string,
    desiredModel: string,
    desiredEffort: string
  ): ResolvedModelSelectionDto | null {
    if (this.bridge === null) {
      return null;
    }
    try {
      const cleanModel = desiredModel.trim();
      const cleanEffort = desiredEffort.trim();
      const req: ModelSelectionRequestDto = {
        host_id: this.selectedHostId.length > 0 ? this.selectedHostId : null,
        provider: provider,
        desired_model: cleanModel.length > 0 ? cleanModel : null,
        desired_effort: cleanEffort.length > 0 ? cleanEffort : null
      };
      return JSON.parse(
        this.bridge.resolveModelSelectionJson(JSON.stringify(req))
      ) as ResolvedModelSelectionDto;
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
    if (!useHostOverride) {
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

    let resolvedModel = '';
    if (desiredModel.trim().length > 0) {
      const cleanDesired = desiredModel.trim();
      const existsInCatalog = models.length === 0 || models.some((m: ProviderModelSpecDto) => m.id === cleanDesired);
      if (existsInCatalog) {
        resolvedModel = cleanDesired;
      }
    }
    if (
      resolvedModel.length === 0 &&
      catalog !== null &&
      catalog.configured_default_model !== null &&
      catalog.configured_default_model.trim().length > 0
    ) {
      const configuredDefault = catalog.configured_default_model.trim();
      const validOnTarget = models.length === 0 || models.some((m: ProviderModelSpecDto) => m.id === configuredDefault);
      if (validOnTarget) {
        resolvedModel = configuredDefault;
      }
    }
    if (resolvedModel.length === 0) {
      for (let i = 0; i < models.length; i++) {
        if (models[i].is_default) {
          resolvedModel = models[i].id;
          break;
        }
      }
    }
    if (resolvedModel.length === 0 && models.length > 0) {
      resolvedModel = models[0].id;
    }

    let spec: ProviderModelSpecDto | null = null;
    for (let i = 0; i < models.length; i++) {
      if (models[i].id === resolvedModel) {
        spec = models[i];
        break;
      }
    }
    if (spec === null && models.length > 0) {
      spec = models[0];
    }

    const cleanDesiredEffort = desiredEffort.trim();
    const options = spec !== null ? spec.thinking_options : [];
    if (options.length === 0) {
      if (cleanDesiredEffort.length > 0) {
        return { model: resolvedModel, effort: cleanDesiredEffort };
      }
      const fallbackEff = (spec !== null && spec.default_effort !== undefined && spec.default_effort !== null)
        ? spec.default_effort
        : '';
      return { model: resolvedModel, effort: fallbackEff };
    }
    if (cleanDesiredEffort.length > 0) {
      for (let o = 0; o < options.length; o++) {
        if (options[o].effort === cleanDesiredEffort) {
          return { model: resolvedModel, effort: cleanDesiredEffort };
        }
      }
    }
    for (let o = 0; o < options.length; o++) {
      if (options[o].is_default) {
        return { model: resolvedModel, effort: options[o].effort };
      }
    }
    return { model: resolvedModel, effort: options[0].effort };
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

  public modelsForHostProvider(hostId: string, provider: string): ProviderModelSpecDto[] {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return this.modelsForProvider(provider);
    }
    const detail = this.hostDetailFor(cleanHost);
    if (detail !== null) {
      for (let i = 0; i < detail.provider_catalogs.length; i++) {
        if (detail.provider_catalogs[i].provider === provider) {
          return detail.provider_catalogs[i].models;
        }
      }
      return [];
    }
    if (cleanHost === this.selectedHostId.trim()) {
      return this.modelsForProvider(provider);
    }
    const fallback = this.fallbackCatalogForProvider(provider);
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
      const modelOpt = resolved.model.trim().length > 0 ? resolved.model.trim() : null;
      const effortOpt = resolved.effort.trim().length > 0 ? resolved.effort.trim() : null;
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
        this.bridge.setAgentConfig(this.selectedHostId, this.selectedAgentId, modelOpt, effortOpt);
      }
      if (fastModeCleared) {
        this.bridge.setAgentFastMode(this.selectedHostId, this.selectedAgentId, false);
      }
    }
    this.triggerHapticPreset('action');
  }

  public currentModelDisplayLabel(): string {
    const resolved = this.resolveModelSelectionFromCore(
      this.composerProvider,
      this.composerModel,
      this.composerEffort
    );
    let modelLabel = resolved !== null
      ? resolved.selected_model_label
      : this.composerModel.trim();
    if (modelLabel.length === 0) {
      const specs = this.modelsForProvider(this.composerProvider);
      modelLabel = specs.length > 0 ? specs[0].label : 'Default';
    }
    if (this.composerProvider === 'claude_code' && modelLabel.startsWith('Claude ')) {
      modelLabel = modelLabel.substring('Claude '.length).trim();
    }
    return modelLabel;
  }

  public currentEffortDisplayLabel(): string {
    const resolved = this.resolveModelSelectionFromCore(
      this.composerProvider,
      this.composerModel,
      this.composerEffort
    );
    if (resolved !== null) {
      return resolved.selected_effort_label ?? '';
    }
    return '';
  }

  public currentModelPillLabel(): string {
    const modelLabel = this.currentModelDisplayLabel();
    const effortTag = this.currentEffortDisplayLabel();
    return effortTag.length > 0 ? `${modelLabel} ${effortTag}` : modelLabel;
  }

  public currentModePillLabel(): string {
    return formatModeLabel(this.composerMode);
  }

  public modelsForProvider(provider: string): ProviderModelSpecDto[] {
    if (provider === 'acp') {
      const detail = this.currentHostDetail;
      const acpAgents = detail?.acp_agents ?? [];
      const activeAcpId = (
        (!this.isNewSessionDraft && this.currentAgent !== null ? this.currentAgent.acp_agent_id : null) ??
        ''
      ).trim();
      if (activeAcpId.length > 0) {
        for (let i = 0; i < acpAgents.length; i++) {
          if (acpAgents[i].spec.id === activeAcpId && (acpAgents[i].available_models?.length ?? 0) > 0) {
            return acpAgents[i].available_models ?? [];
          }
        }
      }
      for (let i = 0; i < acpAgents.length; i++) {
        if (acpAgents[i].installed && (acpAgents[i].available_models?.length ?? 0) > 0) {
          return acpAgents[i].available_models ?? [];
        }
      }
      return [];
    }
    const cat = this.catalogForProvider(provider);
    if (cat !== null && cat.models.length > 0) {
      return cat.models;
    }
    const detail = this.currentHostDetail;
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

  public isActiveAgentPersonalAgent(): boolean {
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0 || this.currentAgent === null) {
      return false;
    }
    return this.currentAgent.labels !== undefined && this.currentAgent.labels['orbit.role'] === 'personal_router';
  }

  /**
   * Pure in-memory Desktop-parity Fast Mode support check (ZERO FFI calls in `build()`).
   * Mirrors `apps/desktop/src/lib/model-catalog.ts:63-71`.
   */
  public providerModelSupportsFastMode(provider: string, modelId: string): boolean {
    const cleanProvider = provider.trim();
    const models = this.modelsForProvider(cleanProvider);
    const catalog = this.catalogForProvider(cleanProvider);
    const cleanModel = modelId.trim();
    let activeSpec: ProviderModelSpecDto | null = null;
    if (cleanModel.length > 0) {
      for (let i = 0; i < models.length; i++) {
        if (models[i].id === cleanModel) {
          activeSpec = models[i];
          break;
        }
      }
    } else {
      const configuredId = catalog !== null && catalog.configured_default_model !== null
        ? catalog.configured_default_model.trim()
        : '';
      if (configuredId.length > 0) {
        for (let i = 0; i < models.length; i++) {
          if (models[i].id === configuredId) {
            activeSpec = models[i];
            break;
          }
        }
      }
      if (activeSpec === null) {
        for (let i = 0; i < models.length; i++) {
          if (models[i].is_default) {
            activeSpec = models[i];
            break;
          }
        }
      }
      if (activeSpec === null && models.length > 0) {
        activeSpec = models[0];
      }
    }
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
    let effectiveExplicit = this.parseSlashDirectiveEnum(explicitDirectiveRaw);

    for (let i = 0; i < sourceAttachments.length; i++) {
      const att = sourceAttachments[i];
      if (att.isImage) {
        contexts.push({ kind: 'image', path: att.path, filename: att.filename });
      } else {
        contexts.push({ kind: 'staged_file', path: att.path, filename: att.filename });
      }
    }

    const termSnap = this.extractRecentTerminalText();
    for (let i = 0; i < sourceBadges.length; i++) {
      const b = sourceBadges[i];
      if (b.kind === 'file') {
        const cleanPath = b.label.startsWith('@') ? b.label.substring(1) : b.label;
        if (cleanPath.length > 0) {
          contexts.push({ kind: 'workspace_file', path: cleanPath });
        }
      } else if (b.kind === 'diff') {
        contexts.push({
          kind: 'git_diff',
          staged: false,
          label: 'Working Tree Diff',
          diff_text: null
        });
      } else if (b.kind === 'staged') {
        contexts.push({
          kind: 'git_diff',
          staged: true,
          label: 'Staged Diff',
          diff_text: null
        });
      } else if (b.kind === 'terminal') {
        contexts.push({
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
        contexts.push({ kind: 'workspace_file', path: m.path });
      } else if (m.kind === 'git_diff') {
        contexts.push({
          kind: 'git_diff',
          staged: m.staged,
          label: m.staged ? 'Staged Diff' : 'Working Tree Diff',
          diff_text: null
        });
      } else if (m.kind === 'terminal') {
        contexts.push({
          kind: 'terminal_output',
          label: 'Terminal',
          content: termSnap
        });
      }
    }

    for (let i = 0; i < sourceQuotes.length; i++) {
      const snip = sourceQuotes[i];
      if (snip.kind === 'reply') {
        contexts.push({
          kind: 'assistant_quote',
          label: snip.lineLabel,
          content: snip.content
        });
      } else if (snip.kind === 'file_quote') {
        // Explicit cross-project/cross-host file excerpt carrying its own source path & read body (P1-6).
        quotes.push({
          path: snip.path.length > 0 ? snip.path : snip.lineLabel,
          line_number: null,
          code: snip.content
        });
      } else {
        const prefix = snip.kind === 'added' ? '+' : snip.kind === 'removed' ? '-' : ' ';
        quotes.push({
          path: snip.path.length > 0 ? snip.path : snip.lineLabel,
          line_number: this.parseQuoteLineNumber(snip.lineLabel),
          code: `${prefix}${snip.content}`
        });
      }
    }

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
    discardDraftAttachments: boolean = false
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
          item.id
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

  public enqueueCurrentDraft(): void {
    const rawInput = this.composerText.trim();
    if (!this.hasComposerDraftContent()) {
      return;
    }
    const composed = this.composePromptViaCore(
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
      this.enqueueComposedPromptItem(queuePayload, rawInput, true, true);
      return;
    }
    this.enqueueComposedPromptItem(composed, rawInput, true, false);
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
        await this.bridge.sendPromptWithMeta(
          targetHostId,
          targetAgentId,
          target.wirePrompt,
          target.displayPrompt,
          target.badgesJson,
          stableMessageId
        );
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
    const composed = this.composePromptViaCore(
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
        mode: normalizeModeSlug(this.composerMode),
        initial_prompt: composed.wire_prompt,
        initial_display_prompt: composed.display_prompt,
        initial_badges: composed.badges,
        worktree_branch: wtOpt,
        workspace_id: null,
        handle: null,
        auto_cluster: null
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

  private async reloadHostAndApplyAsync(
    hostId: string,
    autoSelectFirstAgent: boolean = true
  ): Promise<void> {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    try {
      const detail = await this.fleetStore.reloadHostAsync(hostId);
      if (detail === null) {
        return;
      }
      this.applyReplacedOptimisticMappings(hostId, detail);
      if (hostId === this.selectedHostId) {
        this.onHostDetailLoaded(hostId, detail, autoSelectFirstAgent, goalReadStart);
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
      setTimeout((): void => {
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
    this.rewindInFlight = true;
    try {
      const json = await this.bridge.rewindAgentJson(
        this.selectedHostId,
        this.selectedAgentId,
        toBeforeSeq,
        restoreFiles
      );
      const result = JSON.parse(json) as RewindAgentResultDto;
      this.reloadHost(this.selectedHostId);
      this.reloadStage();
      if (result.restored_prompt !== null && result.restored_prompt.length > 0) {
        this.composerText = result.restored_prompt;
      }
      if (result.notice !== null && result.notice.length > 0) {
        this.showToast(result.notice, false);
      }
      return result;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'rewindAgentJson failed', err as Object);
      const errMsg = ((err as Error).message ?? '').trim();
      if (errMsg.length > 0) {
        this.showToast(errMsg, true);
      } else {
        this.showToastResource($r('app.string.stage_rewind_failed'), true);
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
    if (next && !this.currentModelSupportsFastMode()) {
      return;
    }
    this.composerFastMode = next;
    if (
      this.bridge !== null &&
      this.selectedHostId.length > 0 &&
      this.selectedAgentId.length > 0 &&
      !this.isNewSessionDraft
    ) {
      try {
        this.bridge.setAgentFastMode(this.selectedHostId, this.selectedAgentId, next);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'setAgentFastMode failed', err as Object);
      }
    } else if (this.bridge !== null && this.selectedHostId.length > 0) {
      this.publishLiveComposerDraft(this.composerText, true);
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
      if (this.hosts.length > 0) {
        for (let i = 0; i < this.hosts.length; i += 1) {
          this.reloadHost(this.hosts[i].host_id);
        }
      } else if (this.selectedHostId.length > 0) {
        this.reloadHost(this.selectedHostId);
      }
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

  // 6. Cloud Sync (GitHub Gist E2EE)

  public refreshCloudSyncStatus(): void {
    if (this.bridge === null) {
      return;
    }
    try {
      this.cloudSyncStatus = JSON.parse(this.bridge.cloudSyncStatusJson()) as CloudSyncStatusDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncStatusJson failed', err as Object);
    }
  }

  public generateCloudSyncPassphrase(): string {
    if (this.bridge === null) {
      return '';
    }
    try {
      return this.bridge.cloudSyncGeneratePassphrase();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncGeneratePassphrase failed', err as Object);
      return '';
    }
  }

  public async cloudSyncLoginWithToken(token: string): Promise<boolean> {
    const clean = token.trim();
    if (this.bridge === null || clean.length === 0) {
      return false;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await this.bridge.cloudSyncLoginWithTokenJson(clean);
      this.cloudSyncStatus = JSON.parse(json) as CloudSyncStatusDto;
      this.showToast('Connected GitHub account', false);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncLoginWithTokenJson failed', err as Object);
      this.showToast((err as Error).message || 'GitHub sign-in failed', true);
      return false;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async cloudSyncUnlockWithPassphrase(passphrase: string): Promise<boolean> {
    const clean = passphrase.trim();
    if (this.bridge === null || clean.length === 0) {
      return false;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await this.bridge.cloudSyncUnlockWithPassphraseJson(clean);
      const res = JSON.parse(json) as CloudSyncResultDto;
      this.refreshCloudSyncStatus();
      this.reloadFleet();
      this.showToast(
        `Vault unlocked (rev ${res.vault_revision})`,
        false
      );
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncUnlockWithPassphraseJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to unlock vault', true);
      return false;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async cloudSyncNow(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await this.bridge.cloudSyncNowJson();
      const res = JSON.parse(json) as CloudSyncResultDto;
      this.refreshCloudSyncStatus();
      this.reloadFleet();
      this.showToast(`Synced vault rev ${res.vault_revision}`, false);
      this.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncNowJson failed', err as Object);
      this.showToast((err as Error).message || 'Cloud sync failed', true);
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public cloudSyncSetAutoSync(enabled: boolean): void {
    if (this.bridge === null) {
      return;
    }
    try {
      this.cloudSyncStatus = JSON.parse(
        this.bridge.cloudSyncSetAutoSyncJson(enabled)
      ) as CloudSyncStatusDto;
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncSetAutoSyncJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update auto-sync', true);
    }
  }

  public cloudSyncDisconnect(clearLocalHosts: boolean): void {
    if (this.bridge === null) {
      return;
    }
    this.cloudSyncBusy = true;
    try {
      this.cloudSyncStatus = JSON.parse(
        this.bridge.cloudSyncLogoutJson(clearLocalHosts)
      ) as CloudSyncStatusDto;
      this.reloadFleet();
      this.showToast('Disconnected Cloud Sync', false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncLogoutJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to disconnect', true);
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  // 7. HarmonyOS Push Kit Host Registration & Deep-Link Notifications

  public registerPushTokenSilently(): void {
    registerHarmonyPushToken().then((outcome) => {
      if (outcome.token.length > 0) {
        this.pushToken = outcome.token;
        this.pushStatusMessage = 'Push Kit token ready';
        this.registerPushTokenInCore(outcome.token);
        this.syncPushTokenToAllHosts(false);
      } else {
        this.pushStatusMessage = outcome.errorMessage;
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'registerPushTokenSilently failed', err);
    });
  }

  private registerPushTokenInCore(token: string): void {
    if (this.bridge === null || token.trim().length === 0) {
      return;
    }
    try {
      this.bridge.registerPushTokenJson('harmony_push_kit', token.trim());
    } catch (err) {
      orbitLogWarn('OrbitStore', 'registerPushTokenJson failed', err as Object);
    }
  }

  public async syncPushTokenToAllHosts(force: boolean = false): Promise<void> {
    if (this.bridge === null || this.pushToken.trim().length === 0) {
      return;
    }
    const deviceId = this.prefsStore.getOrCreateDeviceId();
    const req: RegisterPushDeviceRequestDto = {
      device_id: deviceId,
      platform: 'harmony_push_kit',
      device_name: this.isFoldableDevice ? 'HarmonyOS Foldable' : 'HarmonyOS Device',
      device_token: this.pushToken.trim(),
      live_activity_token: null,
      sandbox: false
    };
    const reqJson = JSON.stringify(req);
    let syncedCount = 0;
    const nextSynced: string[] = force ? [] : this.pushSyncedHostIds.slice();
    for (let i = 0; i < this.hosts.length; i++) {
      const host = this.hosts[i];
      const online = host.connection_state === 'online_direct' || host.connection_state === 'online_relay';
      if (!online) {
        continue;
      }
      if (!force && nextSynced.indexOf(host.host_id) >= 0) {
        continue;
      }
      try {
        await this.bridge.registerPushDeviceJson(host.host_id, reqJson);
        if (nextSynced.indexOf(host.host_id) < 0) {
          nextSynced.push(host.host_id);
        }
        syncedCount += 1;
      } catch (err) {
        orbitLogWarn('OrbitStore', `registerPushDeviceJson failed for ${host.host_id}`, err as Object);
      }
    }
    this.pushSyncedHostIds = nextSynced;
    if (syncedCount > 0) {
      this.pushStatusMessage = `Synced to ${nextSynced.length} host${nextSynced.length === 1 ? '' : 's'}`;
      orbitLogInfo('OrbitStore', `Registered HarmonyOS Push Kit token on ${syncedCount} host(s)`);
    }
  }

  public async updatePushPreferences(nextPrefs: PushPreferencesDto): Promise<void> {
    const copy = clonePushPreferences(nextPrefs);
    this.pushPrefs = copy;
    const scopeKey = this.selectedHostId.trim().length > 0 ? this.selectedHostId.trim() : '__default__';
    this.pushPrefsByHost.set(scopeKey, copy);
    this.prefsStore.savePushPreferencesForHost(scopeKey, copy);
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      await this.bridge.updatePushPreferencesJson(this.selectedHostId, JSON.stringify(copy));
      this.showToast('Push preferences updated', false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updatePushPreferencesJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update push preferences', true);
    }
  }

  public async sendTestPushNotificationScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Connect a host first' };
    }
    try {
      const deviceId = this.prefsStore.getOrCreateDeviceId();
      await this.bridge.testPushNotificationJson(cleanHost, deviceId);
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'testPushNotificationJson failed', err as Object);
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Test push failed'
      };
    }
  }

  public async sendTestPushNotification(): Promise<void> {
    const targetHost = this.selectedHostId.trim();
    const originEpoch = this.hostSelectionEpoch;
    if (this.bridge === null || targetHost.length === 0) {
      this.showToastResource($r('app.string.toast_connect_host_first'), true);
      return;
    }
    const res = await this.sendTestPushNotificationScoped(targetHost);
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
    this.notificationsEnabled = await checkHarmonyNotificationEnabled();
  }

  public async configurePushAndNotifications(context: common.Context | undefined): Promise<void> {
    const notifOk = await requestHarmonyNotificationPermission(context);
    this.notificationsEnabled = notifOk;
    const outcome = await registerHarmonyPushToken();
    if (outcome.token.length > 0) {
      this.pushToken = outcome.token;
      this.registerPushTokenInCore(outcome.token);
      await this.syncPushTokenToAllHosts(true);
      this.pushStatusMessage = this.pushSyncedHostIds.length > 0
        ? `Registered on ${this.pushSyncedHostIds.length} host(s)`
        : 'Push Kit token registered';
    } else {
      this.pushStatusMessage = outcome.errorMessage;
    }
    if (notifOk && outcome.token.length > 0) {
      this.showToast('Push Kit synced & notifications ready', false);
    } else if (notifOk) {
      this.showToast(
        outcome.errorMessage.length > 0
          ? `Notifications enabled · ${outcome.errorMessage}`
          : 'Notifications enabled',
        false
      );
    } else if (outcome.token.length > 0) {
      this.showToast('Push Kit synced · enable notifications in Settings', false);
    } else {
      this.showToast(outcome.errorMessage || 'Notifications unavailable', true);
    }
    this.triggerHapticPreset('success');
  }

  public async notifyDeepLinkForActiveSession(
    context: common.Context | undefined,
    title: string,
    body: string
  ): Promise<void> {
    if (this.selectedHostId.length === 0) {
      return;
    }
    const ok = await publishOrbitDeepLinkNotification(
      context,
      Math.floor(Date.now() % 1000000),
      title,
      body,
      this.selectedHostId,
      this.selectedAgentId
    );
    if (ok) {
      this.showToast('Notification dispatched', false);
    }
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

  private voiceErrorKeyToResource(key: OrbitVoiceErrorKey): Resource {
    if (key === 'voice_permission_denied') {
      return $r('app.string.voice_permission_denied');
    }
    if (key === 'voice_interrupted') {
      return $r('app.string.voice_interrupted');
    }
    return $r('app.string.voice_unavailable');
  }

  public startVoiceDictation(context: common.Context | undefined): void {
    if (this.isVoiceRecording) {
      this.finishVoiceDictation();
      return;
    }
    const originHostId = this.selectedHostId;
    const originAgentId = this.selectedAgentId;
    const originScopeKey = this.activeComposerDraftScopeKey();
    this.voiceSessionSeq += 1;
    const myVoiceSeq = this.voiceSessionSeq;
    this.voiceOriginHostId = originHostId;
    this.voiceOriginAgentId = originAgentId;
    this.voiceOriginScopeKey = originScopeKey;
    let handledErrorKey = false;
    const isOriginScopeCurrent = (): boolean => {
      return (
        myVoiceSeq === this.voiceSessionSeq &&
        this.selectedHostId === originHostId &&
        this.selectedAgentId === originAgentId &&
        this.activeComposerDraftScopeKey() === originScopeKey
      );
    };
    this.voiceInterimTranscript = '';
    this.voiceElapsedSeconds = 0;
    this.triggerHapticPreset('action');
    this.voiceController.start(context, {
      onPartialResult: (partial: string): void => {
        if (!isOriginScopeCurrent()) {
          return;
        }
        this.voiceInterimTranscript = partial;
      },
      onFinalResult: (finalText: string): void => {
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        this.voiceFinalDeliveredSeq = myVoiceSeq;
        this.stopVoiceTimer();
        this.isVoiceRecording = false;
        this.voiceInterimTranscript = '';
        const scopeMatches = isOriginScopeCurrent();
        this.voiceOriginHostId = '';
        this.voiceOriginAgentId = '';
        this.voiceOriginScopeKey = '';
        if (!scopeMatches) {
          return;
        }
        const clean = finalText.trim();
        if (clean.length > 0) {
          const prefix = this.composerText.trim().length > 0 ? `${this.composerText.trimEnd()} ` : '';
          this.composerText = `${prefix}${clean}`;
          this.composerHasVoiceOrigin = true;
          this.triggerHapticPreset('selection');
        }
      },
      onStateChanged: (recording: boolean): void => {
        if (recording && !isOriginScopeCurrent()) {
          this.voiceSessionSeq += 1;
          this.voiceOriginHostId = '';
          this.voiceOriginAgentId = '';
          this.voiceOriginScopeKey = '';
          this.voiceController.cancel();
          this.stopVoiceTimer();
          this.isVoiceRecording = false;
          this.voiceInterimTranscript = '';
          return;
        }
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        this.isVoiceRecording = recording;
        if (recording) {
          this.startVoiceTimer();
        } else {
          this.stopVoiceTimer();
        }
      },
      onErrorKey: (key: OrbitVoiceErrorKey, message: string): void => {
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        handledErrorKey = true;
        this.stopVoiceTimer();
        this.isVoiceRecording = false;
        this.voiceInterimTranscript = '';
        this.voiceOriginHostId = '';
        this.voiceOriginAgentId = '';
        this.voiceOriginScopeKey = '';
        this.showToastResource(this.voiceErrorKeyToResource(key), true, message);
      },
      onError: (msg: string): void => {
        const alreadyHandled = handledErrorKey;
        handledErrorKey = false;
        if (myVoiceSeq !== this.voiceSessionSeq) {
          return;
        }
        this.stopVoiceTimer();
        this.isVoiceRecording = false;
        this.voiceInterimTranscript = '';
        this.voiceOriginHostId = '';
        this.voiceOriginAgentId = '';
        this.voiceOriginScopeKey = '';
        if (!alreadyHandled) {
          this.showToastResource($r('app.string.voice_unavailable'), true, msg);
        }
      }
    }).catch((err: Object) => {
      if (myVoiceSeq === this.voiceSessionSeq) {
        this.stopVoiceTimer();
        this.isVoiceRecording = false;
        this.voiceInterimTranscript = '';
        this.voiceOriginHostId = '';
        this.voiceOriginAgentId = '';
        this.voiceOriginScopeKey = '';
      }
      orbitLogWarn('OrbitStore', 'startVoiceDictation error', err);
    });
  }

  public finishVoiceDictation(): void {
    this.stopVoiceTimer();
    this.isVoiceRecording = false;
    // Allow CoreSpeechKit to flush its trailing acoustic/LM buffer via `onResult(isLast)` /
    // `onComplete` before finalizing, preventing silent truncation of the final spoken words.
    if (this.voiceController.requestFinishGraceful(1200)) {
      this.triggerHapticPreset('selection');
      return;
    }
    const scopeMatches =
      this.voiceOriginScopeKey.length === 0 ||
      (this.selectedHostId === this.voiceOriginHostId &&
        this.selectedAgentId === this.voiceOriginAgentId &&
        this.activeComposerDraftScopeKey() === this.voiceOriginScopeKey);
    const alreadyDelivered = this.voiceFinalDeliveredSeq === this.voiceSessionSeq;
    const pending = this.voiceController.finish().trim();
    const fallbackInterim = alreadyDelivered ? '' : this.voiceInterimTranscript.trim();
    const candidate = pending.length > 0 ? pending : fallbackInterim;
    this.voiceFinalDeliveredSeq = this.voiceSessionSeq;
    this.voiceOriginHostId = '';
    this.voiceOriginAgentId = '';
    this.voiceOriginScopeKey = '';
    this.voiceInterimTranscript = '';
    if (scopeMatches && candidate.length > 0) {
      const prefix = this.composerText.trim().length > 0 ? `${this.composerText.trimEnd()} ` : '';
      this.composerText = `${prefix}${candidate}`;
      this.composerHasVoiceOrigin = true;
      this.triggerHapticPreset('action');
    }
  }

  public cancelVoiceDictation(): void {
    this.voiceSessionSeq += 1;
    this.voiceOriginHostId = '';
    this.voiceOriginAgentId = '';
    this.voiceOriginScopeKey = '';
    this.voiceController.cancel();
    this.stopVoiceTimer();
    this.isVoiceRecording = false;
    this.voiceInterimTranscript = '';
    this.voiceElapsedSeconds = 0;
    this.triggerHapticPreset('selection');
  }

  private startVoiceTimer(): void {
    this.stopVoiceTimer();
    this.voiceElapsedSeconds = 0;
    this.voiceTimerId = setInterval(() => {
      this.voiceElapsedSeconds += 1;
    }, 1000);
  }

  private stopVoiceTimer(): void {
    if (this.voiceTimerId !== -1) {
      clearInterval(this.voiceTimerId);
      this.voiceTimerId = -1;
    }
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
      if (reqSeq !== this.routerStatusReqSeq) {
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
    if (this.bridge === null) {
      return '';
    }
    try {
      const uri = this.bridge.cloudSyncExportDeviceLinkUri();
      this.deviceLinkUri = uri;
      return uri;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncExportDeviceLinkUri failed', err as Object);
      this.showToast((err as Error).message || 'Device Link QR unavailable', true);
      return '';
    }
  }

  public async importCloudSyncDeviceLinkUri(uri: string): Promise<boolean> {
    const clean = uri.trim();
    if (this.bridge === null || clean.length === 0) {
      return false;
    }
    this.cloudSyncBusy = true;
    try {
      await this.bridge.cloudSyncImportDeviceLinkUriJson(clean);
      this.refreshCloudSyncStatus();
      this.reloadFleet();
      this.showToast('Device linked & vault synced', false);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncImportDeviceLinkUriJson failed', err as Object);
      this.showToast((err as Error).message || 'Device Link failed', true);
      return false;
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public scanDeviceLinkQr(context: common.Context | undefined): void {
    scanPairingQrCode(context).then((outcome) => {
      if (outcome.cancelled) {
        return;
      }
      if (outcome.uri.length > 0) {
        this.importCloudSyncDeviceLinkUri(outcome.uri);
      } else if (outcome.errorMessage.length > 0) {
        this.showToast(outcome.errorMessage, true);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'scanDeviceLinkQr failed', err);
    });
  }

  public async setCloudSyncManualPassphraseMode(requireManual: boolean): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await this.bridge.cloudSyncSetManualPassphraseModeJson(requireManual);
      this.cloudSyncStatus = JSON.parse(json) as CloudSyncStatusDto;
      this.showToast(
        requireManual ? 'Manual passphrase required' : 'Zero-passphrase instant unlock enabled',
        false
      );
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncSetManualPassphraseModeJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update unlock mode', true);
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async startGithubDeviceFlow(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    this.cloudSyncBusy = true;
    try {
      const json = await this.bridge.cloudSyncStartGithubDeviceFlowJson(null);
      this.githubDeviceFlow = JSON.parse(json) as GithubDeviceFlowStartDto;
      this.copyToClipboard(this.githubDeviceFlow.user_code, `Copied code ${this.githubDeviceFlow.user_code}`);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncStartGithubDeviceFlowJson failed', err as Object);
      this.showToast((err as Error).message || 'GitHub sign-in unavailable', true);
    } finally {
      this.cloudSyncBusy = false;
    }
  }

  public async pollGithubDeviceFlow(): Promise<string> {
    if (this.bridge === null || this.githubDeviceFlow === null) {
      return 'idle';
    }
    try {
      const json = await this.bridge.cloudSyncPollGithubDeviceFlowJson(
        this.githubDeviceFlow.device_code,
        null
      );
      const polled = JSON.parse(json) as GithubDeviceFlowPollDto;
      if (polled.status === 'authorized') {
        this.githubDeviceFlow = null;
        this.refreshCloudSyncStatus();
        this.reloadFleet();
        this.showToast('Signed in with GitHub', false);
        this.triggerHapticPreset('success');
      } else if (polled.status === 'expired' || polled.status === 'denied') {
        this.githubDeviceFlow = null;
        this.showToast(`GitHub sign-in ${polled.status}`, true);
      }
      return polled.status;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'cloudSyncPollGithubDeviceFlowJson failed', err as Object);
      return 'error';
    }
  }

  public async upgradeHostDaemon(hostId: string): Promise<void> {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      this.showToast('Upgrading host daemon…', false);
      const summary = await this.bridge.upgradeHostDaemonOverWire(hostId, null);
      this.showToast(summary.length > 0 ? summary : 'Host daemon upgraded', false);
      this.reloadFleet();
      this.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'upgradeHostDaemonOverWire failed', err as Object);
      this.showToast((err as Error).message || 'Daemon upgrade failed', true);
    }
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
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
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
      this.inFlightAutomationOps.delete(opKey);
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
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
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
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async createMonitorWatch(
    name: string,
    kind: string,
    target: string,
    pattern: string | null
  ): Promise<boolean> {
    const cleanName = name.trim();
    const cleanTarget = target.trim();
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
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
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
      this.inFlightAutomationOps.delete(opKey);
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
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const step: DagStepSpecDto = {
        step_id: 'step_1',
        name: cleanName,
        prompt: cleanPrompt,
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
      this.inFlightAutomationOps.delete(opKey);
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
          this.openMediaViewerModal(resolved.url, basenameOfPath(cleanPath), modality);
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

  // --- Scoped Git Review, Collab & Write Helpers ---

  /**
   * Normalizes a cwd-relative Git path by stripping redundant `./` and empty segments while
   * preserving every literal character including leading/trailing spaces (e.g. `report.txt `).
   */
  private normalizeGitRelPath(raw: string): string {
    if (raw.length === 0) {
      return '';
    }
    if (raw.startsWith('/')) {
      return raw;
    }
    const segs = raw.split('/');
    const out: string[] = [];
    for (let i = 0; i < segs.length; i++) {
      const s = segs[i];
      if (s.length === 0 || s === '.') {
        continue;
      }
      out.push(s);
    }
    return out.join('/');
  }

  private normalizeGitFocusPath(focusPath: string | null): string | null {
    if (focusPath === null) {
      return null;
    }
    const norm = this.normalizeGitRelPath(focusPath);
    return norm.length > 0 ? norm : null;
  }

  private safeReadGitReviewSnapshot(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged: boolean
  ): GitReviewDto | null {
    if (this.bridge === null) {
      return null;
    }
    try {
      const normPath = this.normalizeGitFocusPath(focusPath);
      const raw = this.bridge.gitReviewJson(hostId, cwd, normPath, staged);
      if (raw === undefined || raw === null || raw.trim().length === 0) {
        return null;
      }
      return JSON.parse(raw) as GitReviewDto | null;
    } catch (_err) {
      return null;
    }
  }

  private clearGitDiffSettleTimer(tracker: OrbitGitDiffModeTracker): void {
    if (tracker.settleTimerId !== -1) {
      clearTimeout(tracker.settleTimerId);
      tracker.settleTimerId = -1;
    }
  }

  private gitDiffTrackerKey(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged: boolean
  ): string {
    const normPath = this.normalizeGitFocusPath(focusPath);
    return encodeSidePanelKeyTuple([
      'git_diff_mode',
      hostId.trim(),
      normalizeAbsoluteCwd(cwd),
      normPath === null ? 'all:' : `file:${normPath}`,
      staged ? 'S' : 'U'
    ]);
  }

  private isTrackerCurrentlyVisibleReviewTab(tracker: OrbitGitDiffModeTracker): boolean {
    if (!this.isSidePanelActuallyVisible()) {
      return false;
    }
    const activeTab = this.sidePanelStore.activeTab;
    if (activeTab === null || activeTab.kind !== 'review') {
      return false;
    }
    if (activeTab.hostId.trim() !== tracker.hostId) {
      return false;
    }
    const tabCwd = nonBlankPath(activeTab.cwd);
    if (tabCwd.length === 0 || normalizeAbsoluteCwd(tabCwd) !== tracker.normCwd) {
      return false;
    }
    if ((activeTab.gitStaged === true) !== tracker.staged) {
      return false;
    }
    return this.normalizeGitFocusPath(activeTab.path) === tracker.focusPath;
  }

  private evictInactiveGitDiffTrackersIfNeeded(keepKey: string): void {
    if (this.gitDiffModeTrackers.size <= ORBIT_MAX_GIT_DIFF_TRACKERS) {
      return;
    }
    while (this.gitDiffModeTrackers.size > ORBIT_MAX_GIT_DIFF_TRACKERS) {
      let oldestIdleKey = '';
      let oldestIdleClock = Number.MAX_SAFE_INTEGER;
      let oldestAnyInactiveKey = '';
      let oldestAnyInactiveClock = Number.MAX_SAFE_INTEGER;
      this.gitDiffModeTrackers.forEach((tr: OrbitGitDiffModeTracker, key: string): void => {
        if (key === keepKey || this.isTrackerCurrentlyVisibleReviewTab(tr)) {
          return;
        }
        if (tr.modeState !== 'loading' && tr.lastTouchedAt < oldestIdleClock) {
          oldestIdleClock = tr.lastTouchedAt;
          oldestIdleKey = key;
        }
        if (tr.lastTouchedAt < oldestAnyInactiveClock) {
          oldestAnyInactiveClock = tr.lastTouchedAt;
          oldestAnyInactiveKey = key;
        }
      });
      const victimKey = oldestIdleKey.length > 0 ? oldestIdleKey : oldestAnyInactiveKey;
      if (victimKey.length === 0) {
        break;
      }
      const victim = this.gitDiffModeTrackers.get(victimKey);
      if (victim !== undefined) {
        this.clearGitDiffSettleTimer(victim);
        victim.cachedSnapshot = null;
        victim.lastStatus = null;
      }
      this.gitDiffModeTrackers.delete(victimKey);
    }
  }

  public releaseGitDiffTrackerIfUnused(
    hostId: string,
    cwd: string | null,
    focusPath: string | null
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return;
    }
    const modes: boolean[] = [false, true];
    for (let i = 0; i < modes.length; i++) {
      const key = this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, modes[i]);
      const tracker = this.gitDiffModeTrackers.get(key);
      if (tracker === undefined || this.isTrackerCurrentlyVisibleReviewTab(tracker)) {
        continue;
      }
      // R5-P1-1: Immediately drop large diff body cache & remove inactive tracker on close,
      // unmount, or same-kind Review tab takeover.
      this.clearGitDiffSettleTimer(tracker);
      tracker.cachedSnapshot = null;
      tracker.lastStatus = null;
      this.gitDiffModeTrackers.delete(key);
    }
  }

  private releaseGitDiffTrackersForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const toDelete: string[] = [];
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker, key: string): void => {
      if (tracker.hostId === cleanHost) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.cachedSnapshot = null;
        tracker.lastStatus = null;
        toDelete.push(key);
      }
    });
    for (let i = 0; i < toDelete.length; i++) {
      this.gitDiffModeTrackers.delete(toDelete[i]);
    }
  }

  public get gitDiffTrackerCount(): number {
    return this.gitDiffModeTrackers.size;
  }

  public hasCachedGitDiffPayload(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged?: boolean
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    if (staged !== undefined) {
      const tracker = this.gitDiffModeTrackers.get(
        this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, staged)
      );
      return tracker !== undefined && tracker.cachedSnapshot !== null;
    }
    const uTracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, false)
    );
    const sTracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, true)
    );
    return (
      (uTracker !== undefined && uTracker.cachedSnapshot !== null) ||
      (sTracker !== undefined && sTracker.cachedSnapshot !== null)
    );
  }

  private markHiddenGitTrackersDirty(hostId: string, cwd: string): void {
    const cleanHost = hostId.trim();
    const normCwd = normalizeAbsoluteCwd(cwd);
    if (cleanHost.length === 0 || normCwd.length === 0) {
      return;
    }
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      if (tracker.hostId !== cleanHost || tracker.normCwd !== normCwd) {
        return;
      }
      tracker.dirtyWhileHidden = true;
      tracker.cachedSnapshot = null;
    });
  }

  private getOrCreateGitDiffTracker(
    hostId: string,
    cwd: string,
    focusPath: string | null,
    staged: boolean
  ): OrbitGitDiffModeTracker {
    const key = this.gitDiffTrackerKey(hostId, cwd, focusPath, staged);
    this.gitDiffTrackerClock += 1;
    const existing = this.gitDiffModeTrackers.get(key);
    if (existing !== undefined) {
      existing.rawCwd = nonBlankPath(cwd);
      existing.lastTouchedAt = this.gitDiffTrackerClock;
      return existing;
    }
    const created: OrbitGitDiffModeTracker = {
      hostId: hostId.trim(),
      normCwd: normalizeAbsoluteCwd(cwd),
      rawCwd: nonBlankPath(cwd),
      focusPath: this.normalizeGitFocusPath(focusPath),
      staged: staged,
      requestSeq: 0,
      modeState: 'idle',
      baselineDiffRevision: 0,
      confirmedDiffRevision: 0,
      dirtyWhileHidden: false,
      lastStatus: null,
      cachedSnapshot: null,
      settleTimerId: -1,
      lastTouchedAt: this.gitDiffTrackerClock,
      nonErrorLoadingRecoveryBudget: 1,
      lastObservedIdentityEpoch: 0,
      lastObservedStatusRevision: 0,
      lastHandledErrorRevision: 0,
      pendingErrorRecovery: false,
      errorObservedStatusRevision: 0
    };
    this.gitDiffModeTrackers.set(key, created);
    this.evictInactiveGitDiffTrackersIfNeeded(key);
    return created;
  }

  private readSnapStatusRevision(snap: GitReviewDto | null): number {
    return snap !== null && typeof snap.status_revision === 'number' && snap.status_revision > 0
      ? snap.status_revision
      : 0;
  }

  private readSnapIdentityEpoch(snap: GitReviewDto | null): number {
    return snap !== null && typeof snap.cwd_identity_epoch === 'number' && snap.cwd_identity_epoch > 0
      ? snap.cwd_identity_epoch
      : 0;
  }

  private readSnapStatusIdentityEpoch(snap: GitReviewDto | null): number {
    if (snap === null || snap.status === null || snap.status === undefined) {
      return -1;
    }
    if (typeof snap.status_identity_epoch === 'number') {
      return snap.status_identity_epoch;
    }
    return this.readSnapIdentityEpoch(snap);
  }

  private readSnapDiffErrorRevision(snap: GitReviewDto | null): number {
    return snap !== null &&
      typeof snap.last_diff_error_revision === 'number' &&
      snap.last_diff_error_revision > 0
      ? snap.last_diff_error_revision
      : 0;
  }

  private readSnapDiffErrorStatusRevision(snap: GitReviewDto | null, fallbackStatusRev: number): number {
    if (snap !== null && typeof snap.last_diff_error_status_revision === 'number') {
      return snap.last_diff_error_status_revision;
    }
    return fallbackStatusRev;
  }

  private requestScopedGitReviewFetch(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    includeStatus: boolean = true,
    preloadedSnap: GitReviewDto | null = null,
    resetRetryBudget: boolean = true
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return;
    }
    const tracker = this.getOrCreateGitDiffTracker(cleanHost, cleanCwd, focusPath, staged);
    this.clearGitDiffSettleTimer(tracker);

    const preSnap =
      preloadedSnap !== null
        ? preloadedSnap
        : this.safeReadGitReviewSnapshot(cleanHost, cleanCwd, tracker.focusPath, staged);
    const preDiffRev =
      preSnap !== null && typeof preSnap.diff_revision === 'number' && preSnap.diff_revision > 0
        ? preSnap.diff_revision
        : 0;
    if (preSnap !== null) {
      if (preSnap.status !== undefined) {
        tracker.lastStatus = preSnap.status;
      }
      const preEpoch = this.readSnapIdentityEpoch(preSnap);
      const preStatusEpoch = this.readSnapStatusIdentityEpoch(preSnap);
      if (preEpoch > tracker.lastObservedIdentityEpoch && preStatusEpoch === preEpoch) {
        tracker.lastObservedIdentityEpoch = preEpoch;
      }
      const preStatusRev = this.readSnapStatusRevision(preSnap);
      if (preStatusEpoch === preEpoch && preStatusRev > tracker.lastObservedStatusRevision) {
        tracker.lastObservedStatusRevision = preStatusRev;
      }
      const preErrRev = this.readSnapDiffErrorRevision(preSnap);
      if (preErrRev > tracker.lastHandledErrorRevision) {
        tracker.lastHandledErrorRevision = preErrRev;
      }
    }

    tracker.dirtyWhileHidden = false;
    tracker.cachedSnapshot = null;
    tracker.pendingErrorRecovery = false;
    if (resetRetryBudget) {
      tracker.nonErrorLoadingRecoveryBudget = 1;
    }
    tracker.requestSeq += 1;
    const reqSeq = tracker.requestSeq;
    tracker.modeState = 'loading';
    tracker.baselineDiffRevision = preDiffRev;

    tracker.settleTimerId = setTimeout((): void => {
      if (tracker.requestSeq === reqSeq && tracker.modeState === 'loading') {
        tracker.settleTimerId = -1;
        tracker.modeState = 'unverified';
        tracker.cachedSnapshot = null;
        this.gitPanelRevision += 1;
        this.panelDataRevision += 1;
      }
    }, 1500);

    try {
      if (includeStatus) {
        this.bridge.fetchGitStatus(cleanHost, cleanCwd);
      }
      this.bridge.fetchGitDiff(cleanHost, cleanCwd, tracker.focusPath, staged);
    } catch (err) {
      this.clearGitDiffSettleTimer(tracker);
      tracker.modeState = 'unverified';
      tracker.cachedSnapshot = null;
      orbitLogWarn('OrbitStore', 'fetchScopedGitReview failed', err as Object);
    }
  }

  private adoptInFlightGitReviewFetch(
    tracker: OrbitGitDiffModeTracker,
    snap: GitReviewDto
  ): void {
    this.clearGitDiffSettleTimer(tracker);
    if (snap.status !== undefined) {
      tracker.lastStatus = snap.status;
    }
    const snapEpoch = this.readSnapIdentityEpoch(snap);
    const snapStatusEpoch = this.readSnapStatusIdentityEpoch(snap);
    if (snapEpoch > tracker.lastObservedIdentityEpoch && snapStatusEpoch === snapEpoch) {
      tracker.lastObservedIdentityEpoch = snapEpoch;
    }
    const snapStatusRev = this.readSnapStatusRevision(snap);
    if (snapStatusEpoch === snapEpoch && snapStatusRev > tracker.lastObservedStatusRevision) {
      tracker.lastObservedStatusRevision = snapStatusRev;
    }
    const snapErrRev = this.readSnapDiffErrorRevision(snap);
    if (snapErrRev > tracker.lastHandledErrorRevision) {
      tracker.lastHandledErrorRevision = snapErrRev;
    }
    tracker.dirtyWhileHidden = false;
    tracker.cachedSnapshot = null;
    tracker.confirmedDiffRevision = 0;
    tracker.baselineDiffRevision = 0;
    tracker.pendingErrorRecovery = false;
    tracker.requestSeq += 1;
    const reqSeq = tracker.requestSeq;
    tracker.modeState = 'loading';
    tracker.settleTimerId = setTimeout((): void => {
      if (tracker.requestSeq === reqSeq && tracker.modeState === 'loading') {
        tracker.settleTimerId = -1;
        tracker.modeState = 'unverified';
        tracker.cachedSnapshot = null;
        this.gitPanelRevision += 1;
        this.panelDataRevision += 1;
      }
    }, 1500);
  }

  /**
   * Reconciles a post-mutation scoped Git Review refresh (`R19-N2`, `R24-P1-1`):
   * - Prioritizes returning an already-confirmed positive-revision snapshot (`diff_revision > 0`)
   *   whose `(identity, path, staged)` matches the slot — even when a concurrent same-slot
   *   `diff_in_flight === true` coexists with `status_reverify_pending === true` — so confirmed
   *   diff lines and revision stay stably rendered without clearing cache or arming a wipe timer
   *   while reusing the in-flight request.
   * - Otherwise reuses the single live native in-flight request when `preSnap.diff_in_flight === true`
   *   (zero duplicate UUIDs across core routine refresh, Store callback, and component callback).
   * - Stays silent during `status_reverify_pending === true` when no positive diff is cached yet.
   * - Settles to `unverified` with 0 fetches if status already proves the slot clean.
   * - Otherwise dispatches a single targeted fetch.
   */
  private syncPostMutationGitReview(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null,
    includeStatusIfFetching: boolean = false
  ): GitReviewDto | null {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return null;
    }
    const tracker = this.getOrCreateGitDiffTracker(cleanHost, cleanCwd, focusPath, staged);
    const preSnap = this.safeReadGitReviewSnapshot(cleanHost, cleanCwd, tracker.focusPath, staged);
    if (preSnap !== null) {
      if (preSnap.status !== undefined) {
        tracker.lastStatus = preSnap.status;
      }
      const preEpoch = this.readSnapIdentityEpoch(preSnap);
      const preStatusEpoch = this.readSnapStatusIdentityEpoch(preSnap);
      if (preEpoch > tracker.lastObservedIdentityEpoch && preStatusEpoch === preEpoch) {
        tracker.lastObservedIdentityEpoch = preEpoch;
      }
      const preStatusRev = this.readSnapStatusRevision(preSnap);
      if (preStatusEpoch === preEpoch && preStatusRev > tracker.lastObservedStatusRevision) {
        tracker.lastObservedStatusRevision = preStatusRev;
      }
      const preErrRev = this.readSnapDiffErrorRevision(preSnap);
      if (preErrRev > tracker.lastHandledErrorRevision) {
        tracker.lastHandledErrorRevision = preErrRev;
      }
      const preDiffRev =
        typeof preSnap.diff_revision === 'number' && preSnap.diff_revision > 0
          ? preSnap.diff_revision
          : 0;
      const preFocusPath = this.normalizeGitFocusPath(preSnap.selected_path ?? null);
      const slotMatched =
        preSnap.staged === staged &&
        preFocusPath === tracker.focusPath &&
        preEpoch >= tracker.lastObservedIdentityEpoch;
      if (slotMatched && preDiffRev > 0) {
        if (preEpoch > tracker.lastObservedIdentityEpoch) {
          tracker.lastObservedIdentityEpoch = preEpoch;
        }
        this.clearGitDiffSettleTimer(tracker);
        tracker.dirtyWhileHidden = false;
        tracker.modeState = 'confirmed';
        tracker.baselineDiffRevision = preDiffRev;
        tracker.confirmedDiffRevision = preDiffRev;
        tracker.cachedSnapshot = preSnap;
        tracker.nonErrorLoadingRecoveryBudget = 1;
        tracker.pendingErrorRecovery = false;
        return preSnap;
      }
      if (preSnap.diff_in_flight === true) {
        if (tracker.modeState !== 'loading' || tracker.baselineDiffRevision !== 0) {
          this.adoptInFlightGitReviewFetch(tracker, preSnap);
        }
        return null;
      }
      if (preSnap.status_reverify_pending === true) {
        return null;
      }
      if (
        preSnap.status !== null &&
        preSnap.status !== undefined &&
        !gitStatusMayHaveDiffForSlot(preSnap.status, tracker.focusPath, staged)
      ) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.dirtyWhileHidden = false;
        tracker.modeState = 'unverified';
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        tracker.pendingErrorRecovery = false;
        return null;
      }
    }
    this.requestScopedGitReviewFetch(
      cleanHost,
      cleanCwd,
      staged,
      focusPath,
      includeStatusIfFetching,
      preSnap
    );
    return null;
  }

  private onScopedGitDirtyArrived(hostId: string, cwd: string): void {
    const cleanHost = hostId.trim();
    const normCwd = normalizeAbsoluteCwd(cwd);
    if (cleanHost.length === 0 || normCwd.length === 0) {
      return;
    }
    // Visibility-scoped evaluation (R5-P1-1): ONLY read `gitReviewJson` for the currently active,
    // visible Review tab's exact `(hostId, normCwd, focusPath, staged)` slot; mark all other
    // trackers dirty with zero synchronous FFI calls.
    this.gitDiffModeTrackers.forEach((tracker: OrbitGitDiffModeTracker): void => {
      if (tracker.hostId !== cleanHost || tracker.normCwd !== normCwd) {
        return;
      }
      if (!this.isTrackerCurrentlyVisibleReviewTab(tracker)) {
        tracker.dirtyWhileHidden = true;
        tracker.cachedSnapshot = null;
        return;
      }
      tracker.dirtyWhileHidden = false;
      const snap = this.safeReadGitReviewSnapshot(
        cleanHost,
        tracker.rawCwd,
        tracker.focusPath,
        tracker.staged
      );
      if (snap === null) {
        return;
      }
      if (snap.status !== undefined) {
        tracker.lastStatus = snap.status;
        if (cleanHost === this.selectedHostId && cwdPathsEquivalent(tracker.rawCwd, this.activeCwd)) {
          this.gitStatus = snap.status;
        }
      }
      const snapDiffRev =
        typeof snap.diff_revision === 'number' && snap.diff_revision > 0 ? snap.diff_revision : 0;
      const snapStatusRev = this.readSnapStatusRevision(snap);
      const snapIdentityEpoch = this.readSnapIdentityEpoch(snap);
      const snapStatusIdentityEpoch = this.readSnapStatusIdentityEpoch(snap);
      const snapErrorRev = this.readSnapDiffErrorRevision(snap);
      const prevObservedStatusRev = tracker.lastObservedStatusRevision;
      if (
        snapStatusIdentityEpoch === snapIdentityEpoch &&
        snapStatusRev > tracker.lastObservedStatusRevision
      ) {
        tracker.lastObservedStatusRevision = snapStatusRev;
      }

      // Rule A (R20-P1-1 / R20-P1-2 / R21-P1-1): Directory identity `(repo_root, repo_prefix)`
      // switched! Immediately drop stale cached payload. Only advance `lastObservedIdentityEpoch`
      // and judge clean-vs-dirty once a matching `GitStatusSnapshot` for `snapIdentityEpoch` has
      // arrived (`snapStatusIdentityEpoch === snapIdentityEpoch`)—so if a whole-repo diff revealed
      // the switch before the new directory's status arrived, this visible slot stays pending
      // until the real new-identity status lands (and still confirms immediately if THIS slot
      // already received a valid post-switch diff).
      if (snapIdentityEpoch > tracker.lastObservedIdentityEpoch) {
        if (snapErrorRev > tracker.lastHandledErrorRevision) {
          tracker.lastHandledErrorRevision = snapErrorRev;
        }
        this.clearGitDiffSettleTimer(tracker);
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        tracker.pendingErrorRecovery = false;
        tracker.nonErrorLoadingRecoveryBudget = 1;
        if (snap.staged === tracker.staged && snapDiffRev > 0) {
          tracker.lastObservedIdentityEpoch = snapIdentityEpoch;
          tracker.modeState = 'confirmed';
          tracker.baselineDiffRevision = snapDiffRev;
          tracker.confirmedDiffRevision = snapDiffRev;
          tracker.cachedSnapshot = snap;
          return;
        }
        if (snap.diff_in_flight === true) {
          if (snapStatusIdentityEpoch === snapIdentityEpoch) {
            tracker.lastObservedIdentityEpoch = snapIdentityEpoch;
          }
          this.adoptInFlightGitReviewFetch(tracker, snap);
          return;
        }
        if (snapStatusIdentityEpoch !== snapIdentityEpoch) {
          tracker.modeState = 'unverified';
          return;
        }
        tracker.lastObservedIdentityEpoch = snapIdentityEpoch;
        if (gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)) {
          this.requestScopedGitReviewFetch(
            cleanHost,
            tracker.rawCwd,
            tracker.staged,
            tracker.focusPath,
            false,
            snap
          );
        } else {
          tracker.modeState = 'unverified';
        }
        return;
      }

      // Rule B (R20-P1-5 / R21-P1-3): Native recorded a new terminal `RpcError` for this exact
      // slot. Register pending recovery unconditionally—decoupled from 1.5s UI timeout AND
      // non-zero prior `diff_revision`—anchoring `errorObservedStatusRevision` to native
      // `last_diff_error_status_revision` (recorded at the exact moment `RpcError` settled in
      // Rust). Fall through directly into Rule C in the SAME coalesced frame so an error +
      // post-error status flushed together immediately trigger the single recovery fetch, while a
      // pre-error status + error flushed together (`status_revision === errorObservedStatusRevision`)
      // stay unverified and wait for the next status!
      let errorJustRegistered = false;
      if (snapErrorRev > tracker.lastHandledErrorRevision) {
        tracker.lastHandledErrorRevision = snapErrorRev;
        tracker.errorObservedStatusRevision = this.readSnapDiffErrorStatusRevision(
          snap,
          snapStatusRev
        );
        tracker.pendingErrorRecovery = true;
        errorJustRegistered = true;
        if (tracker.modeState === 'loading' && snap.diff_in_flight !== true) {
          this.clearGitDiffSettleTimer(tracker);
          tracker.modeState = 'unverified';
          tracker.cachedSnapshot = null;
        }
      }

      // Fresh diff confirmation strictly newer than baseline.
      if (snap.staged === tracker.staged && snapDiffRev > tracker.baselineDiffRevision) {
        this.clearGitDiffSettleTimer(tracker);
        tracker.modeState = 'confirmed';
        tracker.baselineDiffRevision = snapDiffRev;
        tracker.confirmedDiffRevision = snapDiffRev;
        tracker.cachedSnapshot = snap;
        tracker.nonErrorLoadingRecoveryBudget = 1;
        tracker.pendingErrorRecovery = false;
        return;
      }

      // Rule C (R20-P1-5 / R20-P1-6 / R21-P1-3): Consume the single post-error recovery opportunity
      // IF AND ONLY IF a strictly newer valid `GitStatusSnapshot` arrived AFTER the error settled
      // (`snap.status_revision > tracker.errorObservedStatusRevision`). Works identically across
      // separate frames, same-frame coalesced flushes, post-1.5s timeout, and non-zero prior diff.
      if (tracker.pendingErrorRecovery && snapStatusRev > tracker.errorObservedStatusRevision) {
        tracker.pendingErrorRecovery = false;
        if (gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)) {
          if (snap.diff_in_flight === true) {
            this.adoptInFlightGitReviewFetch(tracker, snap);
          } else {
            this.requestScopedGitReviewFetch(
              cleanHost,
              tracker.rawCwd,
              tracker.staged,
              tracker.focusPath,
              false,
              snap,
              false
            );
          }
        } else {
          this.clearGitDiffSettleTimer(tracker);
          tracker.modeState = 'unverified';
          tracker.cachedSnapshot = null;
        }
        return;
      }

      if (errorJustRegistered) {
        return;
      }

      if (
        tracker.modeState === 'confirmed' &&
        snap.staged === tracker.staged &&
        snapDiffRev > 0 &&
        snapDiffRev >= tracker.confirmedDiffRevision
      ) {
        tracker.cachedSnapshot = snap;
        return;
      }

      if (tracker.modeState === 'confirmed' && snapDiffRev === 0) {
        // R17-P1-3 / R17-P1-4 / R17-P1-5 / R18-N1 / R19-P1-1: Native core invalidated this
        // visible slot's cached diff. Drop stale body immediately; reuse native re-dispatch when
        // `diff_in_flight === true`, or dispatch once if status may have a diff; else `unverified`.
        this.clearGitDiffSettleTimer(tracker);
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        tracker.pendingErrorRecovery = false;
        if (gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)) {
          if (snap.diff_in_flight === true) {
            this.adoptInFlightGitReviewFetch(tracker, snap);
          } else {
            this.requestScopedGitReviewFetch(
              cleanHost,
              tracker.rawCwd,
              tracker.staged,
              tracker.focusPath,
              false,
              snap
            );
          }
        } else {
          tracker.modeState = 'unverified';
        }
        return;
      }

      if (tracker.modeState === 'loading' && snapDiffRev === 0 && snap.diff_in_flight === false) {
        // R18-P1-3: Non-error invalidation of a visible `loading` slot with no live native
        // re-dispatch: allow at most 1 bounded recovery fetch when status still has changes.
        this.clearGitDiffSettleTimer(tracker);
        tracker.confirmedDiffRevision = 0;
        tracker.baselineDiffRevision = 0;
        tracker.cachedSnapshot = null;
        if (
          gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged) &&
          tracker.nonErrorLoadingRecoveryBudget > 0
        ) {
          tracker.nonErrorLoadingRecoveryBudget -= 1;
          this.requestScopedGitReviewFetch(
            cleanHost,
            tracker.rawCwd,
            tracker.staged,
            tracker.focusPath,
            false,
            snap,
            false
          );
        } else {
          tracker.modeState = 'unverified';
        }
        return;
      }

      // Rule D (R22-P1-2): A previously cleared/unverified visible slot (`diff_revision === 0`,
      // no pending error recovery) receives a strictly newer matching-identity `GitStatusSnapshot`
      // (`snapStatusRev > prevObservedStatusRev`, e.g. post-completion `GetGitStatus` recheck
      // after a delayed Stage ack temporarily overwrote `[true, false]` with `[true]`): adopt any
      // live in-flight request or dispatch strictly ONE targeted fetch if this slot now has a diff
      // (while clean statuses stay `unverified` with 0 fetches and non-advancing `status_revision`
      // events stay silent).
      if (
        (tracker.modeState === 'unverified' || tracker.modeState === 'idle') &&
        !tracker.pendingErrorRecovery &&
        snapDiffRev === 0 &&
        snapStatusIdentityEpoch === snapIdentityEpoch &&
        snapStatusRev > prevObservedStatusRev &&
        gitStatusMayHaveDiffForSlot(snap.status, tracker.focusPath, tracker.staged)
      ) {
        if (snap.diff_in_flight === true) {
          this.adoptInFlightGitReviewFetch(tracker, snap);
        } else {
          this.requestScopedGitReviewFetch(
            cleanHost,
            tracker.rawCwd,
            tracker.staged,
            tracker.focusPath,
            false,
            snap,
            false
          );
        }
      }
    });
  }

  public getScopedGitDiffModeState(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null
  ): OrbitGitDiffModeState {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return 'idle';
    }
    const tracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, staged)
    );
    return tracker !== undefined ? tracker.modeState : 'idle';
  }

  public isScopedGitDiffConfirmed(
    hostId: string,
    cwd: string,
    staged: boolean,
    focusPath: string | null
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    const tracker = this.gitDiffModeTrackers.get(
      this.gitDiffTrackerKey(cleanHost, cleanCwd, focusPath, staged)
    );
    return tracker !== undefined && !tracker.dirtyWhileHidden && tracker.modeState === 'confirmed';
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
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return null;
    }
    const tracker = this.getOrCreateGitDiffTracker(cleanHost, cleanCwd, focusPath, staged);
    const emptySnapshot: GitReviewDto = {
      revision: 0,
      host_id: cleanHost,
      cwd: cleanCwd,
      status: tracker.lastStatus,
      selected_path: tracker.focusPath,
      staged: staged,
      diff_revision: 0,
      raw_diff: '',
      diff_files: []
    };
    if (triggerRemoteFetch || tracker.dirtyWhileHidden) {
      if (reuseInFlight && !tracker.dirtyWhileHidden) {
        const adoptedOrConfirmed = this.syncPostMutationGitReview(
          cleanHost,
          cleanCwd,
          staged,
          focusPath,
          includeStatus
        );
        return adoptedOrConfirmed !== null ? adoptedOrConfirmed : emptySnapshot;
      }
      this.requestScopedGitReviewFetch(
        cleanHost,
        cleanCwd,
        staged,
        focusPath,
        includeStatus || tracker.dirtyWhileHidden
      );
      return emptySnapshot;
    }
    if (tracker.modeState !== 'confirmed') {
      return emptySnapshot;
    }
    if (tracker.cachedSnapshot !== null) {
      return tracker.cachedSnapshot;
    }
    const parsed = this.safeReadGitReviewSnapshot(cleanHost, cleanCwd, tracker.focusPath, staged);
    if (parsed !== null) {
      tracker.lastStatus = parsed.status;
      if (parsed.staged === staged && parsed.diff_revision > 0) {
        tracker.cachedSnapshot = parsed;
        return parsed;
      }
    }
    return emptySnapshot;
  }

  public async loadScopedGitCollabStatus(
    hostId: string,
    cwd: string
  ): Promise<OrbitScopedGitCollabData> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const empty: OrbitScopedGitCollabData = {
      prStatus: null,
      stashes: [],
      conflicts: [],
      rebaseStatus: null
    };
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return empty;
    }
    let prStatus: GitPrStatusDto | null = null;
    let stashes: GitStashEntryDto[] = [];
    let conflicts: GitConflictEntryDto[] = [];
    let rebaseStatus: GitRebaseStatusDto | null = null;
    try {
      prStatus = JSON.parse(await this.bridge.gitPrStatusJson(cleanHost, cleanCwd)) as GitPrStatusDto;
    } catch (_e) {
      prStatus = null;
    }
    try {
      stashes = JSON.parse(await this.bridge.gitStashListJson(cleanHost, cleanCwd)) as GitStashEntryDto[];
    } catch (_e) {
      stashes = [];
    }
    try {
      conflicts = JSON.parse(await this.bridge.gitConflictsJson(cleanHost, cleanCwd)) as GitConflictEntryDto[];
    } catch (_e) {
      conflicts = [];
    }
    try {
      rebaseStatus = JSON.parse(await this.bridge.gitRebaseStatusJson(cleanHost, cleanCwd)) as GitRebaseStatusDto;
    } catch (_e) {
      rebaseStatus = null;
    }
    return {
      prStatus: prStatus,
      stashes: stashes,
      conflicts: conflicts,
      rebaseStatus: rebaseStatus
    };
  }

  private resolveActiveReviewStagedMode(hostId: string, cwd: string, fallback: boolean): boolean {
    const activeTab = this.sidePanelStore.activeTab;
    if (
      activeTab !== null &&
      activeTab.kind === 'review' &&
      activeTab.hostId === hostId &&
      activeTab.cwd !== null &&
      cwdPathsEquivalent(activeTab.cwd, cwd)
    ) {
      return activeTab.gitStaged === true;
    }
    return fallback;
  }

  private resolveActiveReviewFocusPath(hostId: string, cwd: string): string | null {
    const activeTab = this.sidePanelStore.activeTab;
    if (
      activeTab !== null &&
      activeTab.kind === 'review' &&
      activeTab.hostId === hostId &&
      activeTab.cwd !== null &&
      cwdPathsEquivalent(activeTab.cwd, cwd)
    ) {
      return activeTab.path;
    }
    return null;
  }

  public async gitStageScopedPaths(
    hostId: string,
    cwd: string,
    paths: string[],
    all: boolean
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await this.bridge.gitStagePathsJson(cleanHost, cleanCwd, paths, all);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToast(all ? 'Staged all changes' : 'Staged file', false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitStageScopedPaths failed', err as Object);
      this.showToast((err as Error).message || 'Stage failed', true);
      return false;
    }
  }

  public async gitUnstageScopedPaths(
    hostId: string,
    cwd: string,
    paths: string[],
    all: boolean
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await this.bridge.gitUnstagePathsJson(cleanHost, cleanCwd, paths, all);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, true),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToast(all ? 'Unstaged all changes' : 'Unstaged file', false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitUnstageScopedPaths failed', err as Object);
      this.showToast((err as Error).message || 'Unstage failed', true);
      return false;
    }
  }

  public async gitGenerateScopedCommitMessage(hostId: string, cwd: string): Promise<string> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return '';
    }
    try {
      const json = await this.bridge.gitGenerateCommitMessageJson(cleanHost, cleanCwd);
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
      orbitLogWarn('OrbitStore', 'gitGenerateScopedCommitMessage failed', err as Object);
      this.showToast((err as Error).message || 'Unable to generate commit message', true);
      return '';
    }
  }

  public async gitCommitScoped(
    hostId: string,
    cwd: string,
    message: string,
    amend: boolean
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanMsg = message.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanMsg.length === 0) {
      return false;
    }
    try {
      const json = await this.bridge.gitCommitJson(cleanHost, cleanCwd, cleanMsg, amend);
      const res = JSON.parse(json) as GitCommitResultDto;
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToast(`Committed ${res.short_sha}`, false);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitCommitScoped failed', err as Object);
      this.showToast((err as Error).message || 'Commit failed', true);
      return false;
    }
  }

  public async gitCreateScopedPr(
    hostId: string,
    cwd: string,
    title: string,
    body: string,
    base: string | null,
    draft: boolean
  ): Promise<GitCreatePrResultDto | null> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanTitle = title.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanTitle.length === 0) {
      return null;
    }
    try {
      const json = await this.bridge.gitCreatePrJson(
        cleanHost,
        cleanCwd,
        cleanTitle,
        body.trim(),
        base !== null && base.trim().length > 0 ? base.trim() : null,
        draft
      );
      const res = JSON.parse(json) as GitCreatePrResultDto;
      this.gitPanelRevision += 1;
      this.showToast(`Created PR: ${res.title}`, false);
      this.triggerHapticPreset('success');
      return res;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitCreateScopedPr failed', err as Object);
      this.showToast((err as Error).message || 'Create PR failed', true);
      return null;
    }
  }

  public async gitSaveScopedStash(
    hostId: string,
    cwd: string,
    message: string | null,
    includeUntracked: boolean
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await this.bridge.gitStashSaveJson(cleanHost, cleanCwd, message, includeUntracked);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToastResource($r('app.string.git_stash_saved_toast'), false);
      return true;
    } catch (err) {
      const rawMsg = ((err as Error).message ?? '').toLowerCase();
      if (rawMsg.indexOf('no local changes') >= 0) {
        this.showToastResource($r('app.string.git_stash_no_changes_toast'), true);
      } else {
        this.showToastResource($r('app.string.git_stash_failed_toast'), true);
      }
      return false;
    }
  }

  public async gitPopScopedStash(
    hostId: string,
    cwd: string,
    stashRef: string,
    expectedOid: string | null
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || stashRef.trim().length === 0) {
      return false;
    }
    try {
      await this.bridge.gitStashPopJson(cleanHost, cleanCwd, stashRef, expectedOid);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToast(`Popped ${stashRef}`, false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Pop stash failed', true);
      return false;
    }
  }

  public async gitRebaseContinueScoped(hostId: string, cwd: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await this.bridge.gitRebaseContinueJson(cleanHost, cleanCwd);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToastResource($r('app.string.toast_rebase_continued'), false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Rebase continue failed', true);
      return false;
    }
  }

  public async gitRebaseAbortScoped(hostId: string, cwd: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      await this.bridge.gitRebaseAbortJson(cleanHost, cleanCwd);
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        false
      );
      this.gitPanelRevision += 1;
      this.showToastResource($r('app.string.toast_rebase_aborted'), false);
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Rebase abort failed', true);
      return false;
    }
  }

  public async gitPushScoped(
    hostId: string,
    cwd: string,
    remote: string | null,
    branch: string | null,
    setUpstream: boolean
  ): Promise<OrbitScopedActionOutcome<GitPushResultDto>> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const cleanRemote = remote !== null && remote.trim().length > 0 ? remote.trim() : null;
      const cleanBranch = branch !== null && branch.trim().length > 0 ? branch.trim() : null;
      const req: GitPushRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        remote: cleanRemote,
        branch: cleanBranch,
        set_upstream: setUpstream
      };
      const raw = await this.bridge.gitPushJson(JSON.stringify(req));
      const res = JSON.parse(raw) as GitPushResultDto;
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        true
      );
      this.gitPanelRevision += 1;
      return { ok: true, data: res, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitPushScoped failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async gitDiscardScopedFiles(
    hostId: string,
    cwd: string,
    paths: string[],
    includeUntracked: boolean
  ): Promise<OrbitScopedActionOutcome<number>> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || paths.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    const validPaths: string[] = [];
    for (let i = 0; i < paths.length; i++) {
      // Preserve literal trailing spaces on paths (never call .trim() on non-empty file paths).
      if (paths[i].length > 0 && paths[i].trim().length > 0) {
        validPaths.push(paths[i]);
      }
    }
    if (validPaths.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const req: GitDiscardFilesRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        paths: validPaths,
        include_untracked: includeUntracked
      };
      await this.bridge.gitDiscardFilesJson(JSON.stringify(req));
      this.syncPostMutationGitReview(
        cleanHost,
        cleanCwd,
        this.resolveActiveReviewStagedMode(cleanHost, cleanCwd, false),
        this.resolveActiveReviewFocusPath(cleanHost, cleanCwd),
        true
      );
      this.gitPanelRevision += 1;
      return { ok: true, data: validPaths.length, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'gitDiscardScopedFiles failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public highlightScopedWorkspaceCode(
    language: string,
    code: string,
    maxLines: number = 250
  ): HighlightedCodeDto | null {
    if (this.bridge === null) {
      return null;
    }
    try {
      const capped = Math.max(1, Math.min(250, Math.floor(maxLines)));
      // R2-P1-3: Pre-clip oversized inputs on safe UTF-16 surrogate boundaries BEFORE
      // JSON.stringify so 16 MiB single-line bundles complete in < 5 ms without copying 16 MiB JSON.
      const clipped = clipCodeForSyncHighlightPreview(code, capped);
      const req: HighlightWorkspaceCodeRequestDto = {
        language: language,
        code: clipped.clippedCode,
        max_lines: capped,
        plain_line_numbers: clipped.plainLineNumbers.length > 0 ? clipped.plainLineNumbers : undefined
      };
      const raw = this.bridge.highlightWorkspaceCodeJson(JSON.stringify(req));
      const parsed = JSON.parse(raw) as HighlightedCodeDto;
      if (clipped.preTruncated) {
        return {
          language: parsed.language,
          lines: parsed.lines,
          total_lines: clipped.totalLines > 0
            ? Math.max(parsed.total_lines, clipped.totalLines)
            : parsed.total_lines,
          total_lines_exact: clipped.totalLinesExact && parsed.total_lines_exact !== false,
          truncated: true
        };
      }
      return {
        language: parsed.language,
        lines: parsed.lines,
        total_lines: parsed.total_lines,
        total_lines_exact: parsed.total_lines_exact !== false,
        truncated: parsed.truncated
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'highlightScopedWorkspaceCode failed', err as Object);
      return null;
    }
  }

  public async highlightScopedWorkspaceCodeAsync(
    language: string,
    code: string,
    maxLines: number = 250
  ): Promise<HighlightedCodeDto | null> {
    if (this.bridge === null) {
      return null;
    }
    try {
      const capped = Math.max(1, Math.min(250, Math.floor(maxLines)));
      const clipped = clipCodeForSyncHighlightPreview(code, capped);
      const req: HighlightWorkspaceCodeRequestDto = {
        language: language,
        code: clipped.clippedCode,
        max_lines: capped,
        plain_line_numbers: clipped.plainLineNumbers.length > 0 ? clipped.plainLineNumbers : undefined
      };
      const raw = await this.bridge.highlightWorkspaceCodeJsonAsync(JSON.stringify(req));
      const parsed = JSON.parse(raw) as HighlightedCodeDto;
      if (clipped.preTruncated) {
        return {
          language: parsed.language,
          lines: parsed.lines,
          total_lines: clipped.totalLines > 0
            ? Math.max(parsed.total_lines, clipped.totalLines)
            : parsed.total_lines,
          total_lines_exact: clipped.totalLinesExact && parsed.total_lines_exact !== false,
          truncated: true
        };
      }
      return {
        language: parsed.language,
        lines: parsed.lines,
        total_lines: parsed.total_lines,
        total_lines_exact: parsed.total_lines_exact !== false,
        truncated: parsed.truncated
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'highlightScopedWorkspaceCodeAsync failed', err as Object);
      return null;
    }
  }

  // --- Scoped Workspace Files & Protected File Save Helpers ---

  public loadScopedWorkspaceFiles(
    hostId: string,
    cwd: string,
    triggerRemoteFetch: boolean = false
  ): string[] {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return [];
    }
    if (triggerRemoteFetch) {
      try {
        this.bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'fetchScopedWorkspaceFiles failed', err as Object);
      }
    }
    try {
      return JSON.parse(this.bridge.workspaceFilesJson(cleanHost, cleanCwd)) as string[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedWorkspaceFiles failed', err as Object);
      return [];
    }
  }

  private isNotFoundWorkspaceFileError(err: Object): boolean {
    const msg = ((err as Error).message ?? '').toLowerCase();
    return (
      msg.indexOf('not found') >= 0 ||
      msg.indexOf('no such file') >= 0 ||
      msg.indexOf('enoent') >= 0 ||
      msg.indexOf('does not exist') >= 0 ||
      msg.indexOf('is a directory') >= 0
    );
  }

  public async readScopedWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    rethrowTransient: boolean = false
  ): Promise<WorkspaceFileViewDto | null> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return null;
    }
    try {
      const json = await this.bridge.readWorkspaceFileJson(cleanHost, cleanCwd, cleanPath);
      return JSON.parse(json) as WorkspaceFileViewDto;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readScopedWorkspaceFile failed', err as Object);
      if (rethrowTransient && !this.isNotFoundWorkspaceFileError(err as Object)) {
        throw err as Error;
      }
      return null;
    }
  }

  public async readScopedWorkspaceFileOutcome(
    hostId: string,
    cwd: string,
    path: string
  ): Promise<OrbitScopedActionOutcome<WorkspaceFileViewDto>> {
    const cleanHost = hostId.trim();
    const rawCwd = nonBlankPath(cwd);
    const cleanCwd = rawCwd.length > 0 ? rawCwd : '~';
    const cleanPath = nonBlankPath(path);
    if (this.bridge === null || cleanHost.length === 0 || cleanPath.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const json = await this.bridge.readWorkspaceFileJson(cleanHost, cleanCwd, cleanPath);
      return {
        ok: true,
        data: JSON.parse(json) as WorkspaceFileViewDto,
        errorDetail: ''
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readScopedWorkspaceFileOutcome failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public resolveUniqueCrossHostFileTargetForPath(
    rawPath: string,
    excludeHostId?: string
  ): OrbitCrossHostFileTarget | null {
    const rootsByHost: Map<string, Set<string>> = new Map<string, Set<string>>();
    const pushRoot = (hid: string | null | undefined, candidate: string | null | undefined): void => {
      if (hid === null || hid === undefined || candidate === null || candidate === undefined) {
        return;
      }
      const h = hid.trim();
      const c = nonBlankPath(candidate);
      if (h.length === 0 || c.length === 0 || c === '~' || c.startsWith('~/')) {
        return;
      }
      let set = rootsByHost.get(h);
      if (set === undefined) {
        set = new Set<string>();
        rootsByHost.set(h, set);
      }
      set.add(c);
    };

    const projects = this.fleetStore.projects;
    for (let i = 0; i < projects.length; i++) {
      const project = projects[i];
      for (let j = 0; j < project.directories.length; j++) {
        pushRoot(project.host_id, project.directories[j]);
      }
    }

    const hosts = this.fleetStore.hosts;
    for (let i = 0; i < hosts.length; i++) {
      const hid = hosts[i].host_id;
      const detail = this.fleetStore.getCachedHostDetail(hid);
      if (detail === null) {
        continue;
      }
      for (let j = 0; j < detail.discovered_projects.length; j++) {
        pushRoot(hid, detail.discovered_projects[j].path);
      }
      for (let j = 0; j < detail.workspaces.length; j++) {
        const ws = detail.workspaces[j];
        pushRoot(hid, ws.cwd);
        pushRoot(hid, ws.source_cwd);
        pushRoot(hid, ws.project_root);
      }
      for (let j = 0; j < detail.agents.length; j++) {
        pushRoot(hid, detail.agents[j].cwd);
      }
    }

    const entries: OrbitHostRootEntry[] = [];
    rootsByHost.forEach((set: Set<string>, hid: string): void => {
      const roots: string[] = [];
      set.forEach((r: string): void => {
        roots.push(r);
      });
      entries.push({ hostId: hid, roots: roots });
    });
    return resolveUniqueCrossHostFileTarget(rawPath, entries, excludeHostId);
  }

  public async readScopedWorkspaceFileChunk(
    req: ReadWorkspaceFileRequestDto
  ): Promise<OrbitScopedActionOutcome<WorkspaceFileViewDto>> {
    const cleanHost = req.host_id.trim();
    const cleanCwd = nonBlankPath(req.cwd);
    const cleanPath = nonBlankPath(req.path);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const payload: ReadWorkspaceFileRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath,
        offset_bytes: req.offset_bytes !== undefined && req.offset_bytes !== null && req.offset_bytes >= 0
          ? Math.floor(req.offset_bytes)
          : null,
        max_bytes: req.max_bytes !== undefined && req.max_bytes !== null && req.max_bytes > 0
          ? Math.floor(req.max_bytes)
          : null,
        expected_etag: req.expected_etag !== undefined && req.expected_etag !== null && req.expected_etag.trim().length > 0
          ? req.expected_etag.trim()
          : null
      };
      const json = await this.bridge.readWorkspaceFileRequestJson(JSON.stringify(payload));
      const view = JSON.parse(json) as WorkspaceFileViewDto;
      return { ok: true, data: view, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'readScopedWorkspaceFileChunk failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  /**
   * Concurrency-safe workspace file write (P0-2):
   * Sends `expected_etag` with `force: false` by default and inspects `WorkspaceFileWriteResultDto.conflict`.
   * Only passes `force: true` when the user explicitly confirms overwriting a detected conflict.
   */
  public async saveScopedWorkspaceFile(
    hostId: string,
    cwd: string,
    path: string,
    content: string,
    expectedEtag: string | null = null,
    force: boolean = false
  ): Promise<OrbitWorkspaceFileWriteOutcome> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return {
        ok: false,
        conflict: false,
        etag: '',
        currentContent: null,
        errorMessage: 'Target file is unavailable'
      };
    }
    try {
      const req: WriteWorkspaceFileRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath,
        content: content,
        expected_etag: expectedEtag,
        force: force
      };
      const rawResult = await this.bridge.writeWorkspaceFileJson(JSON.stringify(req));
      if (rawResult === undefined || rawResult === null || rawResult.trim().length === 0) {
        this.showToast('Save failed: empty write receipt from host', true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: 'Empty write receipt from host.'
        };
      }
      let parsed: WorkspaceFileWriteResultDto | null = null;
      try {
        const candidate: Object | null = JSON.parse(rawResult) as Object | null;
        if (candidate !== null && typeof candidate === 'object' && !Array.isArray(candidate)) {
          parsed = candidate as WorkspaceFileWriteResultDto;
        }
      } catch (_parseErr) {
        parsed = null;
      }
      if (parsed === null) {
        this.showToast('Save failed: invalid write receipt from host', true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: 'Invalid write receipt from host.'
        };
      }
      // Validate common receipt target `(host_id, cwd, path)` AND u64-safe `size_bytes` FIRST
      // BEFORE branching on `conflict` vs success so wrong-target or malformed conflict receipts
      // NEVER surface a conflict banner or unlock force-overwrite (R3-P1-1).
      const receiptHost = typeof parsed.host_id === 'string' ? parsed.host_id.trim() : '';
      const receiptCwd = typeof parsed.cwd === 'string' ? nonBlankPath(parsed.cwd) : '';
      const receiptPath = typeof parsed.path === 'string' ? nonBlankPath(parsed.path) : '';
      const receiptSizeValid = typeof parsed.size_bytes === 'number' &&
        Number.isSafeInteger(parsed.size_bytes) &&
        parsed.size_bytes >= 0;
      const targetMatches =
        receiptHost.length > 0 &&
        receiptCwd.length > 0 &&
        receiptPath.length > 0 &&
        receiptHost === cleanHost &&
        cwdPathsEquivalent(receiptCwd, cleanCwd) &&
        normalizeWorkspaceRelPath(receiptPath, cleanCwd) === normalizeWorkspaceRelPath(cleanPath, cleanCwd);
      if (!targetMatches || !receiptSizeValid) {
        const reason = !targetMatches && receiptHost.length > 0
          ? 'Write receipt target mismatch.'
          : 'Invalid write receipt from host.';
        this.showToast(`Save failed: ${reason}`, true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: reason
        };
      }
      if (parsed.conflict !== undefined && parsed.conflict !== null) {
        const conflictObj: Object = parsed.conflict as Object;
        const conflictIsObj = typeof conflictObj === 'object' && !Array.isArray(conflictObj);
        const conflictEtag = conflictIsObj && typeof parsed.conflict.current_etag === 'string'
          ? parsed.conflict.current_etag.trim()
          : '';
        const conflictSizeValid = conflictIsObj &&
          typeof parsed.conflict.current_size_bytes === 'number' &&
          Number.isSafeInteger(parsed.conflict.current_size_bytes) &&
          parsed.conflict.current_size_bytes >= 0;
        if (!conflictIsObj || conflictEtag.length === 0 || !conflictSizeValid) {
          this.showToast('Save failed: malformed conflict receipt from host', true);
          return {
            ok: false,
            conflict: false,
            etag: '',
            currentContent: null,
            errorMessage: 'Malformed conflict receipt from host.'
          };
        }
        this.showToast('Save conflict: file modified on host', true);
        return {
          ok: false,
          conflict: true,
          etag: conflictEtag,
          currentContent: parsed.conflict.current_content ?? null,
          errorMessage: 'File changed on host since it was opened.'
        };
      }
      const receiptEtag = typeof parsed.etag === 'string' ? parsed.etag.trim() : '';
      if (receiptEtag.length === 0) {
        const reason = 'Incomplete write receipt from host.';
        this.showToast(`Save failed: ${reason}`, true);
        return {
          ok: false,
          conflict: false,
          etag: '',
          currentContent: null,
          errorMessage: reason
        };
      }
      this.showToast(`Saved ${basenameOfPath(cleanPath)}`, false);
      this.triggerHapticPreset('success');
      return {
        ok: true,
        conflict: false,
        etag: receiptEtag,
        currentContent: null,
        errorMessage: ''
      };
    } catch (err) {
      const msg = (err as Error).message || 'Save failed';
      orbitLogWarn('OrbitStore', 'saveScopedWorkspaceFile failed', err as Object);
      this.showToast(msg, true);
      return {
        ok: false,
        conflict: false,
        etag: '',
        currentContent: null,
        errorMessage: msg
      };
    }
  }

  public async createScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    path: string,
    isDir: boolean,
    initialContent: string | null
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return false;
    }
    try {
      const req: CreateWorkspaceEntryRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath,
        is_dir: isDir,
        initial_content: initialContent
      };
      await this.bridge.createWorkspaceEntryJson(JSON.stringify(req));
      this.bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      this.gitPanelRevision += 1;
      this.showToast(`Created ${basenameOfPath(cleanPath)}`, false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createScopedWorkspaceEntry failed', err as Object);
      this.showToast((err as Error).message || 'Create failed', true);
      return false;
    }
  }

  public async renameScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    oldPath: string,
    newPath: string
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanOld = nonBlankPath(oldPath);
    const cleanNew = nonBlankPath(newPath);
    if (
      this.bridge === null ||
      cleanHost.length === 0 ||
      cleanCwd.length === 0 ||
      cleanOld.length === 0 ||
      cleanNew.length === 0
    ) {
      return false;
    }
    try {
      const req: RenameWorkspaceEntryRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        old_path: cleanOld,
        new_path: cleanNew
      };
      await this.bridge.renameWorkspaceEntryJson(JSON.stringify(req));
      this.bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      this.gitPanelRevision += 1;
      this.showToast(`Renamed to ${basenameOfPath(cleanNew)}`, false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renameScopedWorkspaceEntry failed', err as Object);
      this.showToast((err as Error).message || 'Rename failed', true);
      return false;
    }
  }

  public async deleteScopedWorkspaceEntry(
    hostId: string,
    cwd: string,
    path: string
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(path);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0 || cleanPath.length === 0) {
      return false;
    }
    try {
      const req: DeleteWorkspaceEntryRequestDto = {
        host_id: cleanHost,
        cwd: cleanCwd,
        path: cleanPath
      };
      await this.bridge.deleteWorkspaceEntryJson(JSON.stringify(req));
      this.bridge.fetchWorkspaceFiles(cleanHost, cleanCwd);
      this.gitPanelRevision += 1;
      this.showToast(`Deleted ${basenameOfPath(cleanPath)}`, false);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteScopedWorkspaceEntry failed', err as Object);
      this.showToast((err as Error).message || 'Delete failed', true);
      return false;
    }
  }

  /**
   * Quotes a file viewed inside a scoped side-panel tab into the composer (P1-6):
   * - When the file belongs to the active session's exact `(selectedHostId, activeCwd)`, attaches it as a
   *   regular workspace file badge.
   * - When the file comes from a different host or project directory, inserts an explicit `file_quote`
   *   carrying the already-loaded file content and `(hostId, cwd, path)` origin so `composePromptViaCore`
   *   never resolves a same-named file from the current project!
   */
  public quoteScopedFileIntoComposer(
    hostId: string,
    cwd: string,
    filePath: string,
    loadedContent: string
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const cleanPath = nonBlankPath(filePath);
    if (cleanHost.length === 0 || cleanPath.length === 0) {
      return;
    }
    const relPath = cleanCwd.length > 0 && cleanPath.startsWith(`${cleanCwd}/`)
      ? cleanPath.slice(cleanCwd.length + 1)
      : cleanPath;
    if (
      cleanHost === this.selectedHostId &&
      cleanCwd.length > 0 &&
      this.activeCwd.trim().length > 0 &&
      cwdPathsEquivalent(cleanCwd, this.activeCwd)
    ) {
      this.attachFileBadge(relPath);
      return;
    }
    const originPath = cleanCwd.length > 0
      ? `${cleanHost}:${cleanCwd.replace(/\/+$/, '')}/${relPath.replace(/^\/+/, '')}`
      : `${cleanHost}:${relPath}`;
    const trimmedContent = loadedContent.length > 6000
      ? `${loadedContent.slice(0, 6000)}\n/* … truncated … */`
      : loadedContent;
    const next: QuotedDiffSnippet = {
      id: `file_quote_${Date.now()}_${Math.floor(Math.random() * 1000)}`,
      path: originPath,
      lineLabel: basenameOfPath(relPath),
      content: trimmedContent.length > 0 ? trimmedContent : `(empty file: ${originPath})`,
      kind: 'file_quote'
    };
    this.quotedSnippets = this.quotedSnippets.concat([next]);
    this.syncActiveDraftExtrasToComposerStore();
    this.showToast(`Quoted ${basenameOfPath(relPath)} into composer`, false);
    this.triggerHapticPreset('selection');
  }

  // --- Scoped PTY Terminal Helpers ---

  public loadScopedTerminalScreen(hostId: string, slot: number): TerminalScreenDto | null {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return null;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      const raw = this.bridge.terminalScreenSlotJson(cleanHost, normalizedSlot);
      return JSON.parse(raw) as TerminalScreenDto | null;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedTerminalScreen failed', err as Object);
      return null;
    }
  }

  public loadScopedTerminalDelta(
    hostId: string,
    slot: number,
    sinceRevision: number
  ): TerminalScreenDeltaDto | null {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return null;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      const safeSince = sinceRevision > 0 ? Math.floor(sinceRevision) : 0;
      const raw = this.bridge.terminalScreenDeltaSlotJson(cleanHost, normalizedSlot, safeSince);
      return JSON.parse(raw) as TerminalScreenDeltaDto | null;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedTerminalDelta failed', err as Object);
      return null;
    }
  }

  public sendScopedTerminalBytes(hostId: string, slot: number, bytes: Uint8Array): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || bytes.length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      this.bridge.sendTerminalBytes(cleanHost, normalizedSlot, bytes);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'sendScopedTerminalBytes failed', err as Object);
    }
  }

  public sendScopedTerminalUtf8(hostId: string, slot: number, raw: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || raw.length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      const encoder = new util.TextEncoder();
      const bytes = encoder.encodeInto(raw);
      this.bridge.sendTerminalBytes(cleanHost, normalizedSlot, bytes);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'sendScopedTerminalUtf8 failed', err as Object);
    }
  }

  private clearScopedTerminalGridCache(hostId: string, slot?: number): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    if (slot !== undefined) {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      this.scopedTerminalGridByKey.delete(encodeSidePanelKeyTuple(['pty_grid', cleanHost, `${normalizedSlot}`]));
      return;
    }
    const prefix = encodeSidePanelKeyTuple(['pty_grid', cleanHost, '']).slice(0, -3);
    const toDelete: string[] = [];
    this.scopedTerminalGridByKey.forEach((_v: string, k: string): void => {
      if (k.startsWith(prefix)) {
        toDelete.push(k);
      }
    });
    for (let i = 0; i < toDelete.length; i++) {
      this.scopedTerminalGridByKey.delete(toDelete[i]);
    }
  }

  public resizeScopedTerminalIfChanged(
    hostId: string,
    slot: number,
    cols: number,
    rows: number
  ): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
    const clampedCols = Math.max(24, Math.min(240, Math.floor(cols)));
    const clampedRows = Math.max(8, Math.min(120, Math.floor(rows)));
    const key = encodeSidePanelKeyTuple(['pty_grid', cleanHost, `${normalizedSlot}`]);
    const sig = `${clampedCols}x${clampedRows}`;
    if (this.scopedTerminalGridByKey.get(key) === sig) {
      return;
    }
    try {
      this.bridge.resizeTerminalSlot(cleanHost, normalizedSlot, clampedCols, clampedRows);
      // Cache dimensions ONLY after native resize succeeds so a failed attempt can be retried (P1-8).
      this.scopedTerminalGridByKey.set(key, sig);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resizeScopedTerminalIfChanged failed', err as Object);
    }
  }

  public startScopedTerminal(
    hostId: string,
    cwd: string,
    cols?: number,
    rows?: number,
    slot: number = 1
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      this.bridge.startTerminalSlot(
        cleanHost,
        cleanCwd.length > 0 ? cleanCwd : '~',
        cols !== undefined && cols >= 24 ? Math.floor(cols) : this.terminalCols,
        rows !== undefined && rows >= 8 ? Math.floor(rows) : this.terminalGridRows,
        normalizedSlot
      );
      this.clearScopedTerminalGridCache(cleanHost, normalizedSlot);
      this.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startScopedTerminal failed', err as Object);
      this.showToastResource($r('app.string.terminal_start_failed'), true);
    }
  }

  public attachScopedTerminal(hostId: string, terminalId: string, slot: number): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || terminalId.trim().length === 0) {
      return;
    }
    try {
      const normalizedSlot = Math.max(1, Math.min(3, Math.floor(slot)));
      this.bridge.attachTerminal(cleanHost, terminalId, normalizedSlot);
      this.clearScopedTerminalGridCache(cleanHost, normalizedSlot);
      this.terminalPanelRevision += 1;
      this.triggerHapticPreset('selection');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'attachScopedTerminal failed', err as Object);
    }
  }

  public killScopedTerminal(hostId: string, terminalId: string): void {
    const cleanHost = hostId.trim();
    const cleanTermId = terminalId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanTermId.length === 0) {
      return;
    }
    try {
      this.bridge.killTerminal(cleanHost, cleanTermId);
      this.clearScopedTerminalGridCache(cleanHost);
      this.reloadHostAsync(cleanHost);
      this.terminalPanelRevision += 1;
      this.showToastResource($r('app.string.terminal_closed_toast'), false);
      this.triggerHapticPreset('action');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'killScopedTerminal failed', err as Object);
      this.showToastResource($r('app.string.terminal_close_failed'), true);
    }
  }

  public extractTerminalScreenPlainText(screen: TerminalScreenDto | null): string {
    if (screen === null || screen.rows_data.length === 0) {
      return '';
    }
    const lines: string[] = [];
    for (let i = 0; i < screen.rows_data.length; i++) {
      let line = '';
      const spans = screen.rows_data[i].spans;
      for (let j = 0; j < spans.length; j++) {
        line += spans[j].text;
      }
      lines.push(line.replace(/\s+$/, ''));
    }
    while (lines.length > 0 && lines[lines.length - 1].length === 0) {
      lines.pop();
    }
    return lines.join('\n');
  }

  public quoteScopedTerminalIntoComposer(screen: TerminalScreenDto | null, cwd: string): void {
    const snapshot = this.extractTerminalScreenPlainText(screen);
    if (snapshot.length === 0) {
      this.showToast('Terminal buffer is empty', true);
      return;
    }
    const cleanCwd = nonBlankPath(cwd);
    const label = cleanCwd.length > 0 ? `terminal:${basenameOfPath(cleanCwd)}` : 'terminal';
    const next: QuotedDiffSnippet = {
      id: `term_${Date.now()}`,
      path: label,
      lineLabel: label,
      content: snapshot,
      kind: 'terminal'
    };
    this.quotedSnippets = this.quotedSnippets.concat([next]);
    this.syncActiveDraftExtrasToComposerStore();
    this.showToast('Quoted terminal output into composer', false);
    this.triggerHapticPreset('selection');
  }

  // --- Scoped Mission Workspace Board & Peers Helpers (P0-3 + R2-P0-2 + P1-8) ---

  private verifyScopedWorkspace(
    detail: HostDetailDto,
    cwd: string,
    explicitWorkspaceId: string,
    agentId: string | null
  ): WorkspaceDto | null {
    const cleanCwd = nonBlankPath(cwd);
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const explicitWs = explicitWorkspaceId.trim();

    let agentFound = false;
    let agentWorkspaceId = '';
    let agentWorkspace: WorkspaceDto | null = null;
    if (cleanAgent.length > 0) {
      for (let i = 0; i < detail.agents.length; i++) {
        const ag = detail.agents[i];
        if (ag.agent_id === cleanAgent) {
          agentFound = true;
          if (ag.workspace_id !== null && ag.workspace_id.trim().length > 0) {
            agentWorkspaceId = ag.workspace_id.trim();
          }
          break;
        }
      }
      // If a tab declares an agentId, that agent card MUST be present in authoritative host detail
      // so ownership can be verified — NEVER let a persisted explicitWorkspaceId bypass missing agent cards (R3-P0-1).
      if (!agentFound) {
        return null;
      }
      if (agentWorkspaceId.length > 0) {
        for (let i = 0; i < detail.workspaces.length; i++) {
          if (detail.workspaces[i].workspace_id === agentWorkspaceId) {
            agentWorkspace = detail.workspaces[i];
            break;
          }
        }
        // Fail closed if agent references a workspace ID missing from authoritative host detail.
        if (agentWorkspace === null) {
          return null;
        }
      }
    }

    // Collect ALL exact full-normalized-cwd candidates (NEVER stripping /home/<user> prefixes, R3-P0-1).
    const cwdMatches: WorkspaceDto[] = [];
    if (cleanCwd.length > 0) {
      for (let i = 0; i < detail.workspaces.length; i++) {
        if (cwdPathsEquivalent(detail.workspaces[i].cwd, cleanCwd, null)) {
          cwdMatches.push(detail.workspaces[i]);
        }
      }
    }

    // Independent agent ownership proof: verify cwd & explicitWorkspaceId agree without conflict.
    if (agentWorkspace !== null) {
      if (explicitWs.length > 0 && explicitWs !== agentWorkspace.workspace_id) {
        return null;
      }
      if (cleanCwd.length > 0 && !cwdPathsEquivalent(agentWorkspace.cwd, cleanCwd, null)) {
        return null;
      }
      return agentWorkspace;
    }

    // Without independent agent ownership proof (draft tab or standalone non-workspace agent):
    // persisted `explicitWorkspaceId` MUST NOT break ties among multiple same-cwd workspaces (R3-P0-1).
    if (cleanCwd.length > 0) {
      if (cwdMatches.length !== 1) {
        return null;
      }
      const uniqueMatch = cwdMatches[0];
      if (explicitWs.length > 0 && uniqueMatch.workspace_id !== explicitWs) {
        return null;
      }
      return uniqueMatch;
    }

    // No agent ownership AND no cwd: allow explicitWs ONLY when the host has a single unambiguous workspace
    // sharing that workspace's cwd.
    if (explicitWs.length > 0) {
      let explicitMatch: WorkspaceDto | null = null;
      for (let i = 0; i < detail.workspaces.length; i++) {
        if (detail.workspaces[i].workspace_id === explicitWs) {
          explicitMatch = detail.workspaces[i];
          break;
        }
      }
      if (explicitMatch === null) {
        return null;
      }
      let sameCwdCount = 0;
      for (let i = 0; i < detail.workspaces.length; i++) {
        if (cwdPathsEquivalent(detail.workspaces[i].cwd, explicitMatch.cwd, null)) {
          sameCwdCount += 1;
        }
      }
      return sameCwdCount === 1 ? explicitMatch : null;
    }

    return null;
  }

  public loadScopedWorkspaceBoard(
    hostId: string,
    cwd: string,
    workspaceId: string,
    agentId: string | null,
    triggerRemoteFetch: boolean = false
  ): OrbitScopedBoardData {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(cwd);
    const detail = this.getScopedHostDetail(cleanHost);

    // R2-P0-2: Never trust a persisted/stale explicit workspaceId while host detail is missing (cold cache).
    if (detail === null) {
      if (triggerRemoteFetch && cleanHost.length > 0) {
        this.ensureScopedHostDetailAsync(cleanHost);
      }
      return {
        workspace: null,
        workspaceId: '',
        workspaceVerified: false,
        snapshotLoaded: false,
        content: '',
        revision: 0,
        updatedBy: '',
        boardPath: '',
        peers: [],
        events: []
      };
    }

    const workspace = this.verifyScopedWorkspace(detail, cleanCwd, workspaceId, agentId);
    const resolvedWsId = workspace !== null ? workspace.workspace_id : '';
    const workspaceVerified = workspace !== null && resolvedWsId.length > 0;

    const peers: AgentCardDto[] = [];
    if (workspaceVerified) {
      for (let i = 0; i < detail.agents.length; i++) {
        const ag = detail.agents[i];
        const archived = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.length > 0;
        if (ag.workspace_id === resolvedWsId && !archived && ag.status.state !== 'closed') {
          peers.push(ag);
        }
      }
    }

    let snapshotLoaded = false;
    let content = '';
    let revision = 0;
    let updatedBy = '';
    let boardPath = '';
    let events: WorkspaceEventRecordDto[] = [];

    if (this.bridge !== null && cleanHost.length > 0 && workspaceVerified) {
      if (triggerRemoteFetch) {
        try {
          this.bridge.fetchWorkspaceBoard(cleanHost, resolvedWsId);
          this.bridge.fetchWorkspaceEvents(cleanHost, resolvedWsId, 30);
        } catch (err) {
          orbitLogWarn('OrbitStore', 'fetchScopedWorkspaceBoard failed', err as Object);
        }
      }
      try {
        const snapJson = this.bridge.workspaceBoardJson(cleanHost, resolvedWsId);
        if (snapJson !== undefined && snapJson !== null && snapJson.trim().length > 0) {
          const parsedSnap: Object | null = JSON.parse(snapJson) as Object | null;
          if (parsedSnap !== null && typeof parsedSnap === 'object') {
            const snap = parsedSnap as WorkspaceBoardSnapshotDto;
            if (typeof snap.content === 'string') {
              snapshotLoaded = true;
              content = snap.content;
              revision = typeof snap.revision === 'number' ? snap.revision : 0;
              updatedBy = snap.updated_by ?? '';
              boardPath = snap.board_path ?? '';
            }
          }
        }
      } catch (err) {
        snapshotLoaded = false;
        orbitLogWarn('OrbitStore', 'loadScopedWorkspaceBoard snapshot failed', err as Object);
      }
      try {
        const eventsJson = this.bridge.workspaceEventsJson(cleanHost, resolvedWsId);
        if (eventsJson !== undefined && eventsJson !== null && eventsJson.trim().length > 0) {
          const parsedEvents: Object | null = JSON.parse(eventsJson) as Object | null;
          if (Array.isArray(parsedEvents)) {
            events = parsedEvents as WorkspaceEventRecordDto[];
          }
        }
      } catch (err) {
        orbitLogWarn('OrbitStore', 'loadScopedWorkspaceBoard events failed', err as Object);
      }
    }

    return {
      workspace: workspace,
      workspaceId: resolvedWsId,
      workspaceVerified: workspaceVerified,
      snapshotLoaded: snapshotLoaded,
      content: content,
      revision: revision,
      updatedBy: updatedBy,
      boardPath: boardPath,
      peers: peers,
      events: events
    };
  }

  public getWorkspaceBoardDraft(targetKey: string): OrbitWorkspaceBoardDraft | null {
    const clean = targetKey.trim();
    if (clean.length === 0) {
      return null;
    }
    const found = this.workspaceBoardDrafts.get(clean);
    if (found === undefined) {
      return null;
    }
    return {
      content: found.content,
      baseRevision: found.baseRevision
    };
  }

  public setWorkspaceBoardDraft(targetKey: string, content: string, baseRevision: number): void {
    const clean = targetKey.trim();
    if (clean.length === 0) {
      return;
    }
    this.workspaceBoardDrafts.set(clean, {
      content: content,
      baseRevision: Math.max(0, Math.floor(baseRevision))
    });
  }

  public clearWorkspaceBoardDraft(targetKey: string): void {
    const clean = targetKey.trim();
    if (clean.length === 0) {
      return;
    }
    this.workspaceBoardDrafts.delete(clean);
  }

  public isHostBoardCasSupported(hostId: string): boolean {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return false;
    }
    const detail = this.getScopedHostDetail(cleanHost);
    if (detail !== null && detail.host !== undefined && detail.host !== null) {
      return detail.host.board_cas_supported === true;
    }
    for (let i = 0; i < this.hosts.length; i++) {
      if (this.hosts[i].host_id === cleanHost) {
        return this.hosts[i].board_cas_supported === true;
      }
    }
    return false;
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
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'unbound'
      };
    }
    const detail = this.getScopedHostDetail(cleanHost);
    if (detail === null) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'loading'
      };
    }
    const verified = this.verifyScopedWorkspace(detail, expectedCwd, cleanWs, expectedAgentId);
    if (verified === null || verified.workspace_id !== cleanWs) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'changed'
      };
    }
    let hasLoadedSnapshot = false;
    let liveRevision = 0;
    let liveContent = '';
    try {
      const snapJson = this.bridge.workspaceBoardJson(cleanHost, cleanWs);
      if (snapJson !== undefined && snapJson !== null && snapJson.trim().length > 0) {
        const parsedSnap: Object | null = JSON.parse(snapJson) as Object | null;
        if (parsedSnap !== null && typeof parsedSnap === 'object') {
          const snap = parsedSnap as WorkspaceBoardSnapshotDto;
          if (typeof snap.content === 'string') {
            hasLoadedSnapshot = true;
            liveContent = snap.content;
            liveRevision = typeof snap.revision === 'number' ? snap.revision : 0;
          }
        }
      }
    } catch (_err) {
      hasLoadedSnapshot = false;
    }
    if (!hasLoadedSnapshot) {
      return {
        ok: false,
        conflict: false,
        currentRevision: 0,
        currentContent: '',
        errorMessage: '',
        errorCode: 'snapshot_not_loaded'
      };
    }
    const detailBoard = detail.workspace_boards !== undefined && detail.workspace_boards !== null
      ? detail.workspace_boards[cleanWs]
      : undefined;
    if (detailBoard !== undefined && typeof detailBoard.revision === 'number' && detailBoard.revision > liveRevision) {
      liveRevision = detailBoard.revision;
      if (typeof detailBoard.content === 'string') {
        liveContent = detailBoard.content;
      }
    }
    // R2-P0-A: Refuse guarded CAS writes locally BEFORE calling native RPC when the connected
    // daemon did not advertise `board_cas_supported === true`, preserving both daemon & draft.
    if (!force && detail.host.board_cas_supported !== true) {
      return {
        ok: false,
        conflict: false,
        currentRevision: liveRevision,
        currentContent: liveContent,
        errorMessage: '',
        errorCode: 'cas_unsupported'
      };
    }
    if (!force && hasBoardCasConflict(expectedRevision, liveRevision)) {
      return {
        ok: false,
        conflict: true,
        currentRevision: liveRevision,
        currentContent: liveContent,
        errorMessage: '',
        errorCode: 'cas_conflict'
      };
    }
    try {
      const req: UpdateWorkspaceBoardCasRequestDto = {
        host_id: cleanHost,
        workspace_id: cleanWs,
        content: content,
        section: null,
        updated_by: 'harmony-user',
        expected_revision: force ? null : Math.max(0, Math.floor(expectedRevision))
      };
      const raw = await this.bridge.updateWorkspaceBoardCasJson(JSON.stringify(req));
      const parsed = JSON.parse(raw) as WorkspaceBoardCasResultDto;
      const returnedBoard = parsed.board;
      const returnedRev = returnedBoard !== undefined && returnedBoard !== null && typeof returnedBoard.revision === 'number'
        ? returnedBoard.revision
        : liveRevision;
      const returnedContent = returnedBoard !== undefined && returnedBoard !== null && typeof returnedBoard.content === 'string'
        ? returnedBoard.content
        : liveContent;
      this.panelDataRevision += 1;
      if (parsed.conflict) {
        return {
          ok: false,
          conflict: true,
          currentRevision: returnedRev,
          currentContent: returnedContent,
          errorMessage: '',
          errorCode: 'cas_conflict'
        };
      }
      if (parsed.ok) {
        return {
          ok: true,
          conflict: false,
          currentRevision: returnedRev,
          currentContent: returnedContent,
          errorMessage: '',
          errorCode: ''
        };
      }
      return {
        ok: false,
        conflict: false,
        currentRevision: returnedRev,
        currentContent: returnedContent,
        errorMessage: '',
        errorCode: 'rpc_error'
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'saveScopedWorkspaceBoardWithCas failed', err as Object);
      const detailMsg = err instanceof Error ? err.message.trim() : String(err).trim();
      const isCasUnsupported = detailMsg.toLowerCase().indexOf('board_cas_unsupported') >= 0;
      return {
        ok: false,
        conflict: false,
        currentRevision: liveRevision,
        currentContent: liveContent,
        errorMessage: detailMsg,
        errorCode: isCasUnsupported ? 'cas_unsupported' : 'rpc_error'
      };
    }
  }

  public async saveScopedWorkspaceBoard(
    hostId: string,
    workspaceId: string,
    content: string,
    expectedCwd: string = '',
    expectedAgentId: string | null = null
  ): Promise<boolean> {
    const res = await this.saveScopedWorkspaceBoardWithCas(
      hostId,
      workspaceId,
      content,
      0,
      true,
      expectedCwd,
      expectedAgentId
    );
    return res.ok;
  }

  // --- Worktree Handoff, Workspace v2 & Dev Scripts Helpers (PR-5) ---

  public async previewScopedWorktreeHandoff(
    req: PreviewWorktreeHandoffRequestDto
  ): Promise<OrbitScopedActionOutcome<WorktreeHandoffPreviewDto>> {
    const cleanHost = req.host_id.trim();
    const cleanWs = req.workspace_id.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const payload: PreviewWorktreeHandoffRequestDto = {
        host_id: cleanHost,
        workspace_id: cleanWs,
        source_agent_id: req.source_agent_id !== undefined && req.source_agent_id !== null && req.source_agent_id.trim().length > 0
          ? req.source_agent_id.trim()
          : null,
        direction: req.direction,
        target_workspace_id: req.target_workspace_id !== undefined && req.target_workspace_id !== null && req.target_workspace_id.trim().length > 0
          ? req.target_workspace_id.trim()
          : null,
        include_committed: req.include_committed
      };
      const raw = await this.bridge.previewWorktreeHandoffJson(JSON.stringify(payload));
      const preview = JSON.parse(raw) as WorktreeHandoffPreviewDto;
      return { ok: true, data: preview, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'previewScopedWorktreeHandoff failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async executeScopedWorktreeHandoff(
    req: ExecuteWorktreeHandoffRequestDto
  ): Promise<OrbitScopedActionOutcome<WorktreeHandoffOutcomeDto>> {
    const cleanHost = req.host_id.trim();
    const cleanWs = req.workspace_id.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      const payload: ExecuteWorktreeHandoffRequestDto = {
        host_id: cleanHost,
        workspace_id: cleanWs,
        source_agent_id: req.source_agent_id !== undefined && req.source_agent_id !== null && req.source_agent_id.trim().length > 0
          ? req.source_agent_id.trim()
          : null,
        direction: req.direction,
        mode: req.mode,
        target_workspace_id: req.target_workspace_id !== undefined && req.target_workspace_id !== null && req.target_workspace_id.trim().length > 0
          ? req.target_workspace_id.trim()
          : null,
        include_committed: req.include_committed,
        branch: req.branch !== undefined && req.branch !== null && req.branch.trim().length > 0
          ? req.branch.trim()
          : null,
        allow_three_way_conflicts: req.allow_three_way_conflicts
      };
      const raw = await this.bridge.executeWorktreeHandoffJson(JSON.stringify(payload));
      const outcome = JSON.parse(raw) as WorktreeHandoffOutcomeDto;
      this.reloadHostAsync(cleanHost);
      this.gitPanelRevision += 1;
      this.panelDataRevision += 1;
      return { ok: true, data: outcome, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'executeScopedWorktreeHandoff failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public createWorkspaceV2(req: CreateWorkspaceV2RequestDto): boolean {
    const cleanHost = req.host_id.trim();
    const cleanCwd = nonBlankPath(req.source_cwd);
    if (this.bridge === null || cleanHost.length === 0 || cleanCwd.length === 0) {
      return false;
    }
    try {
      const payload: CreateWorkspaceV2RequestDto = {
        host_id: cleanHost,
        source_cwd: cleanCwd,
        title: req.title !== undefined && req.title !== null && req.title.trim().length > 0 ? req.title.trim() : null,
        isolation: req.isolation ?? 'local',
        worktree_mode: req.worktree_mode ?? 'branch_off',
        worktree_branch: req.worktree_branch !== undefined && req.worktree_branch !== null && req.worktree_branch.trim().length > 0
          ? req.worktree_branch.trim()
          : null,
        base_ref: req.base_ref !== undefined && req.base_ref !== null && req.base_ref.trim().length > 0
          ? req.base_ref.trim()
          : null,
        pr_number: req.pr_number !== undefined && req.pr_number !== null && req.pr_number > 0
          ? Math.floor(req.pr_number)
          : null
      };
      this.bridge.createWorkspaceV2Json(JSON.stringify(payload));
      this.reloadHostAsync(cleanHost);
      this.panelDataRevision += 1;
      this.showToastResource($r('app.string.workspace_create_dispatched'), false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createWorkspaceV2 failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      this.showToastResource(
        detail.length > 0
          ? $r('app.string.workspace_create_failed_detail', detail)
          : $r('app.string.workspace_create_failed'),
        true,
        detail
      );
      return false;
    }
  }

  public async archiveWorkspaceV2(
    hostId: string,
    workspaceId: string,
    keepAgentsUnclassified: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      await this.bridge.archiveWorkspaceV2Json(cleanHost, cleanWs, keepAgentsUnclassified);
      this.reloadHostAsync(cleanHost);
      this.panelDataRevision += 1;
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'archiveWorkspaceV2 failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async unarchiveWorkspace(
    hostId: string,
    workspaceId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      await this.bridge.unarchiveWorkspaceJson(cleanHost, cleanWs);
      this.reloadHostAsync(cleanHost);
      this.panelDataRevision += 1;
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'unarchiveWorkspace failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public async renameWorkspace(
    hostId: string,
    workspaceId: string,
    title: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanTitle = title.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanTitle.length === 0) {
      return { ok: false, data: null, errorDetail: '' };
    }
    try {
      await this.bridge.renameWorkspaceConfirmedJson(cleanHost, cleanWs, cleanTitle);
      this.reloadHostAsync(cleanHost);
      this.panelDataRevision += 1;
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'renameWorkspace failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      return { ok: false, data: null, errorDetail: detail };
    }
  }

  public requestWorkspaceScripts(hostId: string, workspaceId: string): boolean {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0) {
      return false;
    }
    try {
      this.bridge.requestWorkspaceScripts(cleanHost, cleanWs);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'requestWorkspaceScripts failed', err as Object);
      return false;
    }
  }

  public getWorkspaceScripts(hostId: string, workspaceId: string): WorkspaceScriptInfoDto[] {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return [];
    }
    const detail = this.getScopedHostDetail(cleanHost);
    if (detail === null || detail.workspace_scripts === undefined || detail.workspace_scripts === null) {
      return [];
    }
    const list = detail.workspace_scripts[cleanWs];
    return Array.isArray(list) ? list : [];
  }

  public startWorkspaceScript(hostId: string, workspaceId: string, scriptName: string): boolean {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanName = scriptName.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanName.length === 0) {
      return false;
    }
    try {
      this.bridge.startWorkspaceScriptJson(cleanHost, cleanWs, cleanName);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startWorkspaceScript failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      this.showToastResource(
        detail.length > 0
          ? $r('app.string.scripts_start_failed_detail', detail)
          : $r('app.string.scripts_start_failed'),
        true,
        detail
      );
      return false;
    }
  }

  public stopWorkspaceScript(hostId: string, workspaceId: string, scriptName: string): boolean {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanName = scriptName.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanName.length === 0) {
      return false;
    }
    try {
      this.bridge.stopWorkspaceScriptJson(cleanHost, cleanWs, cleanName);
      this.triggerHapticPreset('selection');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'stopWorkspaceScript failed', err as Object);
      const detail = err instanceof Error ? err.message.trim() : String(err).trim();
      this.showToastResource(
        detail.length > 0
          ? $r('app.string.scripts_stop_failed_detail', detail)
          : $r('app.string.scripts_stop_failed'),
        true,
        detail
      );
      return false;
    }
  }

  public resolveProjectWorkspaces(
    hostId: string,
    projectCwd: string,
    projectDirectories?: string[],
    targetGroupId?: string
  ): WorkspaceDto[] {
    const cleanHost = hostId.trim();
    const detail = this.getScopedHostDetail(cleanHost);
    if (detail === null) {
      return [];
    }
    const primary = nonBlankPath(projectCwd);
    const fallbackDirs: string[] = [];
    if (primary.length > 0) {
      fallbackDirs.push(primary);
    }
    if (projectDirectories !== undefined && projectDirectories !== null) {
      for (let i = 0; i < projectDirectories.length; i++) {
        const d = nonBlankPath(projectDirectories[i]);
        if (d.length > 0 && fallbackDirs.indexOf(d) < 0) {
          fallbackDirs.push(d);
        }
      }
    }
    const hostGroups: OrbitProjectDirectoryGroupInput[] = [];
    let resolvedTargetId = (targetGroupId ?? '').trim();
    const groups = this.sidebarView !== null && Array.isArray(this.sidebarView.projects)
      ? this.sidebarView.projects
      : [];
    let matchedSidebarGroupWorkspaceIds: string[] | null = null;
    for (let i = 0; i < groups.length; i++) {
      const g = groups[i];
      if (g.host_id !== cleanHost) {
        continue;
      }
      hostGroups.push({
        id: g.id,
        primaryCwd: g.primary_cwd,
        directories: g.directories
      });
      const isTargetMatch = resolvedTargetId.length > 0
        ? g.id === resolvedTargetId
        : (primary.length > 0 && cwdPathsEquivalent(g.primary_cwd, primary, null));
      if (isTargetMatch) {
        if (resolvedTargetId.length === 0) {
          resolvedTargetId = g.id;
        }
        if (Array.isArray(g.workspace_ids)) {
          matchedSidebarGroupWorkspaceIds = g.workspace_ids;
        }
      }
    }
    // R3-P1-2: Prefer authoritative Core `SidebarProjectGroupView.workspace_ids` projection
    // directly when available so HarmonyOS project menus NEVER drift from Rust `sidebar.rs`.
    if (matchedSidebarGroupWorkspaceIds !== null) {
      const idSet = new Set<string>(matchedSidebarGroupWorkspaceIds);
      const projected: WorkspaceDto[] = [];
      for (let i = 0; i < detail.workspaces.length; i++) {
        const ws = detail.workspaces[i];
        if (idSet.has(ws.workspace_id)) {
          projected.push(ws);
        }
      }
      return projected;
    }
    if (resolvedTargetId.length === 0) {
      if (fallbackDirs.length === 0) {
        return [];
      }
      resolvedTargetId = `__fallback__::${cleanHost}::${fallbackDirs[0]}`;
      hostGroups.push({
        id: resolvedTargetId,
        primaryCwd: fallbackDirs[0],
        directories: fallbackDirs
      });
    } else {
      let targetExists = false;
      for (let i = 0; i < hostGroups.length; i++) {
        if (hostGroups[i].id === resolvedTargetId) {
          targetExists = true;
          break;
        }
      }
      if (!targetExists && fallbackDirs.length > 0) {
        hostGroups.push({
          id: resolvedTargetId,
          primaryCwd: fallbackDirs[0],
          directories: fallbackDirs
        });
      }
    }
    return resolveAuthoritativeProjectWorkspaces(detail.workspaces, hostGroups, resolvedTargetId);
  }

  public resolveActiveWorktreeWorkspace(): OrbitWorktreeHandoffContext | null {
    const hostId = this.selectedHostId.trim();
    if (hostId.length === 0) {
      return null;
    }
    const detail = this.getScopedHostDetail(hostId);
    if (detail === null) {
      return null;
    }
    const agent = this.currentAgent;
    const explicitWs = agent !== null && agent.workspace_id !== null ? agent.workspace_id.trim() : '';
    const cwd = agent !== null && nonBlankPath(agent.cwd).length > 0 ? agent.cwd : this.activeCwd;
    const ws = this.verifyScopedWorkspace(detail, cwd, explicitWs, agent !== null ? agent.agent_id : null);
    if (ws === null) {
      return null;
    }
    return {
      hostId: hostId,
      workspaceId: ws.workspace_id,
      sourceAgentId: agent !== null ? agent.agent_id : null,
      cwd: ws.cwd,
      branch: ws.git_branch ?? '',
      isWorktree: ws.is_worktree,
      title: ws.title
    };
  }

  public openWorktreeHandoffSheet(
    hostId: string,
    workspaceId: string,
    sourceAgentId: string | null,
    cwd: string,
    title: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    this.shellStore.openModal({
      kind: 'worktree_handoff',
      hostId: cleanHost,
      workspaceId: cleanWs,
      agentId: sourceAgentId !== null ? sourceAgentId : undefined,
      cwd: cwd,
      title: title
    });
  }

  public openWorkspaceScriptsSheet(
    hostId: string,
    workspaceId: string,
    title: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    // WorkspaceScriptsSheet owns automatic ListWorkspaceScripts dispatch on appear / target change (P1-6).
    this.shellStore.openModal({
      kind: 'workspace_scripts',
      hostId: cleanHost,
      workspaceId: cleanWs,
      title: title
    });
  }

  public openCreateWorkspaceV2Sheet(
    hostId: string,
    sourceCwd: string,
    title: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanCwd = nonBlankPath(sourceCwd);
    if (cleanHost.length === 0 || cleanCwd.length === 0) {
      return;
    }
    this.shellStore.openModal({
      kind: 'create_workspace_v2',
      hostId: cleanHost,
      cwd: cleanCwd,
      title: title
    });
  }

  public openRenameWorkspaceSheet(
    hostId: string,
    workspaceId: string,
    currentTitle: string = ''
  ): void {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    if (cleanHost.length === 0 || cleanWs.length === 0) {
      return;
    }
    this.shellStore.openModal({
      kind: 'rename_workspace',
      hostId: cleanHost,
      workspaceId: cleanWs,
      title: currentTitle
    });
  }

  public spawnScopedWorkspacePeer(
    hostId: string,
    workspaceId: string,
    cwd: string,
    handle: string,
    prompt: string,
    provider: string = ''
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanWs = workspaceId.trim();
    const cleanPrompt = prompt.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanWs.length === 0 || cleanPrompt.length === 0) {
      this.showToast(cleanWs.length === 0 ? 'No workspace bound to this tab' : 'Enter instructions for the peer', true);
      return false;
    }
    const cleanHandle = handle.trim();
    const detail = this.getScopedHostDetail(cleanHost);
    let resolvedProvider = provider.trim();
    if (resolvedProvider.length === 0 && detail !== null && detail.host.available_providers.length > 0) {
      resolvedProvider = detail.host.available_providers[0];
    }
    if (resolvedProvider.length === 0) {
      resolvedProvider = this.composerProvider;
    }
    const req: SpawnWorkspacePeerRequestDto = {
      host_id: cleanHost,
      workspace_id: cleanWs,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: resolvedProvider,
      model: null,
      effort: null,
      mode: this.resolveInheritedNonPlanMode(),
      initial_prompt: cleanPrompt,
      handle: cleanHandle.length > 0 ? cleanHandle : null
    };
    try {
      const optId = this.bridge.spawnWorkspacePeerJson(JSON.stringify(req));
      this.reloadHostAsync(cleanHost);
      if (optId.length > 0) {
        this.showToast(
          cleanHandle.length > 0 ? `Spawned @${cleanHandle}` : 'Spawned workspace peer',
          false
        );
      }
      this.panelDataRevision += 1;
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'spawnScopedWorkspacePeer failed', err as Object);
      this.showToast((err as Error).message || 'Failed to spawn peer', true);
      return false;
    }
  }

  // --- Unified Scoped Side Question (/btw) State Machine (P1-2) ---

  private allocateSideQuestionToken(): number {
    this.sideQuestionTokenSeq += 1;
    return this.sideQuestionTokenSeq;
  }

  private buildSideQuestionTab(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): OrbitSidePanelTab {
    return {
      tabId: canonicalSideQuestionTabId(scopeKey),
      kind: 'side_question',
      hostId: hostId,
      agentId: agentId,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : null,
      path: null,
      parentHostId: hostId,
      title: 'Side Q&A',
      closable: true,
      parentAgentId: agentId
    };
  }

  private resolveModelSnapshotForScope(hostId: string, agentId: string | null): [string, string | null] {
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

  public getScopedSideQuestionState(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): OrbitScopedSideQuestionState {
    const _rev = this.sideQuestionRevision;
    if (_rev < 0) {
      // keep reactive subscription
    }
    const existing = this.sideQuestionByScope.get(scopeKey);
    if (existing !== undefined) {
      return existing;
    }
    const modelSnap = this.resolveModelSnapshotForScope(hostId, agentId);
    return {
      scopeKey: scopeKey,
      hostId: hostId,
      agentId: agentId,
      cwd: cwd,
      provider: modelSnap[0],
      model: modelSnap[1],
      draft: '',
      prompt: '',
      answer: '',
      error: '',
      streaming: false,
      cancelled: false,
      strategy: '',
      entries: [],
      requestId: '',
      requestToken: 0,
      generation: 0
    };
  }

  public hydrateAndWarmScopedSideQuestion(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string
  ): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return;
    }
    const cleanAgent = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
    const effectiveScopeKey = scopeKey.trim().length > 0
      ? scopeKey.trim()
      : this.sidePanelStore.scopeKeyFor(cleanHost, cleanAgent);
    const effectiveCwd = nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~';
    const bridgeRef = this.bridge;
    const modelSnap = this.resolveModelSnapshotForScope(cleanHost, cleanAgent);
    const removalEpoch = this.hostRemovalEpochByHost.get(cleanHost) ?? 0;
    const initialSnap = this.sideQuestionByScope.get(effectiveScopeKey);
    const expectedGen = initialSnap !== undefined ? initialSnap.generation : 0;

    bridgeRef.getSideQuestionThreadJson(cleanHost, cleanAgent, effectiveCwd)
      .then((raw: string | null): void => {
        if (
          raw === null ||
          raw.length === 0 ||
          this.bridge !== bridgeRef ||
          (this.hostRemovalEpochByHost.get(cleanHost) ?? 0) !== removalEpoch
        ) {
          return;
        }
        const latestSnap = this.sideQuestionByScope.get(effectiveScopeKey);
        if (latestSnap !== undefined && latestSnap.generation !== expectedGen) {
          return;
        }
        try {
          const parsed = JSON.parse(raw) as SideQuestionThreadDto;
          const items: OrbitSideQuestionEntryItem[] = [];
          for (let i = 0; i < parsed.entries.length; i++) {
            const e: SideQuestionEntryDto = parsed.entries[i];
            const blocks: string[] = [];
            if (e.write_blocks !== undefined) {
              for (let j = 0; j < e.write_blocks.length; j++) {
                blocks.push(`${e.write_blocks[j].tool_name}: ${e.write_blocks[j].reason}`);
              }
            }
            items.push({
              id: e.entry_id,
              question: e.question,
              answer: e.answer,
              error: e.error ?? '',
              streaming: e.status === 'streaming',
              cancelled: e.status === 'cancelled',
              strategy: e.strategy ?? (parsed.strategy ?? ''),
              steps: e.steps !== undefined ? e.steps.slice() : [],
              writeBlocks: blocks
            });
          }
          const cur = this.getScopedSideQuestionState(effectiveScopeKey, cleanHost, cleanAgent, effectiveCwd);
          const merged: OrbitSideQuestionEntryItem[] = items.slice();
          for (let i = 0; i < cur.entries.length; i++) {
            const local = cur.entries[i];
            if (local.streaming && !merged.some((x: OrbitSideQuestionEntryItem): boolean => x.id === local.id)) {
              merged.push(local);
            }
          }
          const lastItem = merged.length > 0 ? merged[merged.length - 1] : null;
          const next: OrbitScopedSideQuestionState = {
            scopeKey: effectiveScopeKey,
            hostId: cleanHost,
            agentId: cleanAgent,
            cwd: effectiveCwd,
            provider: cur.provider,
            model: cur.model,
            draft: cur.draft,
            prompt: lastItem !== null ? lastItem.question : cur.prompt,
            answer: lastItem !== null ? lastItem.answer : cur.answer,
            error: lastItem !== null ? lastItem.error : cur.error,
            streaming: cur.streaming,
            cancelled: lastItem !== null ? lastItem.cancelled : cur.cancelled,
            strategy: parsed.strategy ?? cur.strategy,
            entries: merged,
            requestId: cur.requestId,
            requestToken: cur.requestToken,
            generation: cur.generation
          };
          this.sideQuestionByScope.set(effectiveScopeKey, next);
          this.sideQuestionRevision += 1;
        } catch (parseErr) {
          orbitLogWarn('OrbitStore', 'getSideQuestionThreadJson parse failed', parseErr as Object);
        }
      })
      .catch((_err: Object): void => {
        // Best-effort hydration for upgraded daemons
      });

    const warmReq: WarmSideSessionRequestDto = {
      host_id: cleanHost,
      agent_id: cleanAgent,
      cwd: effectiveCwd,
      provider: modelSnap[0],
      model: modelSnap[1]
    };
    bridgeRef.warmSideSessionJson(JSON.stringify(warmReq)).catch((_err: Object): void => {
      // Best-effort 0-token pre-warm
    });
  }

  public cancelScopedSideQuestion(scopeKey: string): void {
    const cur = this.sideQuestionByScope.get(scopeKey);
    if (cur === undefined || !cur.streaming) {
      return;
    }
    if (cur.requestToken > 0) {
      this.activeSideQuestionScopeByToken.delete(cur.requestToken);
    }
    const reqId = cur.requestId;
    const hostId = cur.hostId;
    const nextEntries: OrbitSideQuestionEntryItem[] = [];
    for (let i = 0; i < cur.entries.length; i++) {
      const e = cur.entries[i];
      if (e.streaming) {
        nextEntries.push({
          id: e.id,
          question: e.question,
          answer: e.answer,
          error: '',
          streaming: false,
          cancelled: true,
          strategy: e.strategy,
          steps: e.steps,
          writeBlocks: e.writeBlocks
        });
      } else {
        nextEntries.push(e);
      }
    }
    const updated: OrbitScopedSideQuestionState = {
      scopeKey: cur.scopeKey,
      hostId: cur.hostId,
      agentId: cur.agentId,
      cwd: cur.cwd,
      provider: cur.provider,
      model: cur.model,
      draft: cur.draft,
      prompt: cur.prompt,
      answer: cur.answer,
      error: '',
      streaming: false,
      cancelled: true,
      strategy: cur.strategy,
      entries: nextEntries,
      requestId: '',
      requestToken: 0,
      generation: cur.generation + 1
    };
    this.sideQuestionByScope.set(scopeKey, updated);
    this.sideQuestionRevision += 1;
    if (scopeKey === this.sidePanelStore.activeScopeKey) {
      this.sideQuestionStreaming = false;
    }
    if (this.bridge !== null && reqId.length > 0 && hostId.length > 0) {
      this.bridge.cancelSideQuestion(hostId, reqId).catch((_err: Object): void => {});
    }
  }

  public hostSupportsRichSideSessions(hostId: string): boolean {
    const clean = hostId.trim();
    if (clean.length === 0) {
      return false;
    }
    const card = this.hosts.find((h: HostCardDto): boolean => h.host_id === clean);
    return card !== undefined && card.supports_rich_side_sessions === true;
  }

  public async promoteScopedSideQuestionToSession(
    scopeKey: string,
    useWorktree: boolean
  ): Promise<void> {
    if (this.promotingSideQuestion) {
      return;
    }
    if (this.bridge === null) {
      this.showToast('Native core unavailable', true);
      return;
    }
    const cur = this.sideQuestionByScope.get(scopeKey);
    const hostId = cur !== undefined && cur.hostId.length > 0 ? cur.hostId : this.selectedHostId;
    const agentId = cur !== undefined
      ? cur.agentId
      : (this.isNewSessionDraft || this.selectedAgentId.length === 0 ? null : this.selectedAgentId);
    const cwd = cur !== undefined && cur.cwd.length > 0 ? cur.cwd : this.activeCwd;
    if (hostId.length === 0) {
      this.showToast('Connect an Orbit host first', true);
      return;
    }
    const req: PromoteSideQuestionRequestDto = {
      host_id: hostId,
      agent_id: agentId,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      target: useWorktree
        ? { kind: 'new_worktree', branch: null, base_ref: null }
        : { kind: 'same_directory' },
      title: null,
      initial_prompt: null
    };
    this.promotingSideQuestion = true;
    try {
      const raw = await this.bridge.promoteSideQuestionToSessionJson(JSON.stringify(req));
      const res = JSON.parse(raw) as ForkAgentResultDto;
      if (this.selectedHostId !== hostId) {
        return;
      }
      this.reloadHost(hostId);
      if (res.agent !== undefined && res.agent.agent_id.length > 0) {
        this.selectAgent(res.agent.agent_id);
      }
      this.showToast(
        useWorktree ? 'Promoted in new Git worktree' : 'Promoted to session',
        false
      );
      this.triggerHapticPreset('success');
    } catch (err) {
      orbitLogWarn('OrbitStore', 'promoteSideQuestionToSessionJson failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Promote failed', true);
      }
    } finally {
      this.promotingSideQuestion = false;
    }
  }

  public setScopedSideQuestionDraft(
    scopeKey: string,
    hostId: string,
    agentId: string | null,
    cwd: string,
    draft: string
  ): void {
    const cur = this.getScopedSideQuestionState(scopeKey, hostId, agentId, cwd);
    if (cur.draft === draft && this.sideQuestionByScope.has(scopeKey)) {
      return;
    }
    const next: OrbitScopedSideQuestionState = {
      scopeKey: scopeKey,
      hostId: hostId,
      agentId: agentId,
      cwd: cwd,
      provider: cur.provider,
      model: cur.model,
      draft: draft,
      prompt: cur.prompt,
      answer: cur.answer,
      error: cur.error,
      streaming: cur.streaming,
      cancelled: cur.cancelled,
      strategy: cur.strategy,
      entries: cur.entries,
      requestId: cur.requestId,
      requestToken: cur.requestToken,
      generation: cur.generation
    };
    this.sideQuestionByScope.set(scopeKey, next);
    this.sideQuestionRevision += 1;
  }

  public clearScopedSideQuestion(scopeKey: string): void {
    const cur = this.sideQuestionByScope.get(scopeKey);
    if (cur === undefined) {
      return;
    }
    if (cur.requestToken > 0) {
      this.activeSideQuestionScopeByToken.delete(cur.requestToken);
    }
    if (this.bridge !== null && cur.streaming && cur.requestId.length > 0 && cur.hostId.length > 0) {
      this.bridge.cancelSideQuestion(cur.hostId, cur.requestId).catch((_err: Object): void => {});
    }
    if (this.bridge !== null && cur.hostId.length > 0) {
      const effectiveCwd = nonBlankPath(cur.cwd).length > 0 ? nonBlankPath(cur.cwd) : '~';
      this.bridge.resetSideQuestionThread(cur.hostId, cur.agentId, effectiveCwd, true)
        .catch((_err: Object): void => {});
    }
    const cleared: OrbitScopedSideQuestionState = {
      scopeKey: cur.scopeKey,
      hostId: cur.hostId,
      agentId: cur.agentId,
      cwd: cur.cwd,
      provider: cur.provider,
      model: cur.model,
      draft: '',
      prompt: '',
      answer: '',
      error: '',
      streaming: false,
      cancelled: false,
      strategy: '',
      entries: [],
      requestId: '',
      requestToken: 0,
      generation: cur.generation + 1
    };
    this.sideQuestionByScope.set(scopeKey, cleared);
    this.sideQuestionRevision += 1;
  }

  public revokeScopedSideQuestion(scopeKey: string): void {
    const cleanScope = scopeKey.trim();
    if (cleanScope.length === 0) {
      return;
    }
    const cur = this.sideQuestionByScope.get(cleanScope);
    if (cur !== undefined && cur.requestToken > 0) {
      this.activeSideQuestionScopeByToken.delete(cur.requestToken);
    }
    const staleTokens: number[] = [];
    this.activeSideQuestionScopeByToken.forEach((ownerKey: string, tok: number): void => {
      if (ownerKey === cleanScope) {
        staleTokens.push(tok);
      }
    });
    for (let i = 0; i < staleTokens.length; i++) {
      this.activeSideQuestionScopeByToken.delete(staleTokens[i]);
    }
    if (this.sideQuestionByScope.delete(cleanScope)) {
      this.sideQuestionRevision += 1;
    }
  }

  public dropScopeAndRevokeSideQuestion(scopeKey: string): void {
    this.revokeScopedSideQuestion(scopeKey);
    this.sidePanelStore.dropScope(scopeKey);
  }

  private revokeSideQuestionsForHost(hostId: string): void {
    const cleanHost = hostId.trim();
    if (cleanHost.length === 0) {
      return;
    }
    const targetScopes: string[] = [];
    this.sideQuestionByScope.forEach((state: OrbitScopedSideQuestionState, sk: string): void => {
      if (state.hostId === cleanHost || sk === `draft::${cleanHost}` || sk.startsWith(`${cleanHost}::`)) {
        targetScopes.push(sk);
      }
    });
    for (let i = 0; i < targetScopes.length; i++) {
      this.revokeScopedSideQuestion(targetScopes[i]);
    }
  }

  private remapScopedSideQuestion(
    oldScopeKey: string,
    newScopeKey: string,
    newAgentId: string,
    newCwd?: string
  ): void {
    if (oldScopeKey === newScopeKey) {
      return;
    }
    const cur = this.sideQuestionByScope.get(oldScopeKey);
    if (cur === undefined) {
      return;
    }
    this.sideQuestionByScope.delete(oldScopeKey);
    if (!this.sideQuestionByScope.has(newScopeKey)) {
      const moved: OrbitScopedSideQuestionState = {
        scopeKey: newScopeKey,
        hostId: cur.hostId,
        agentId: newAgentId,
        cwd: newCwd !== undefined && newCwd.length > 0 ? newCwd : cur.cwd,
        provider: cur.provider,
        model: cur.model,
        draft: cur.draft,
        prompt: cur.prompt,
        answer: cur.answer,
        error: cur.error,
        streaming: cur.streaming,
        cancelled: cur.cancelled,
        strategy: cur.strategy,
        entries: cur.entries,
        requestId: cur.requestId,
        requestToken: cur.requestToken,
        generation: cur.generation
      };
      this.sideQuestionByScope.set(newScopeKey, moved);
      // Migrate active request token ownership to the promoted/remapped scope (P1-2).
      if (cur.requestToken > 0 && this.activeSideQuestionScopeByToken.get(cur.requestToken) === oldScopeKey) {
        this.activeSideQuestionScopeByToken.set(cur.requestToken, newScopeKey);
      }
      this.sideQuestionRevision += 1;
    } else if (cur.requestToken > 0) {
      // Target scope already owns its own Q&A state; revoke the superseded request token so it cannot leak back.
      this.activeSideQuestionScopeByToken.delete(cur.requestToken);
    }
  }

  /**
   * Entry point for Composer `/btw <question>` submission (P1-2):
   * - Opens `side_question` tab in the originating scope with `source: 'auto'` (desktop parity:
   *   on `sm` adds tab + unread dot without hijacking screen; on `md`/`lg` opens when not dismissed).
   * - Routes request & streaming updates into the unified per-scope side-question state.
   */
  public submitBtwFromComposer(question: string): string {
    const tuple = this.resolveCurrentScopeTuple();
    const hostId = tuple[0];
    const rootAgentId = tuple[1];
    const cwd = tuple[2];
    if (hostId.length === 0) {
      return '';
    }
    const scopeKey = this.sidePanelStore.scopeKeyFor(hostId, rootAgentId);
    const sideTab = this.buildSideQuestionTab(scopeKey, hostId, rootAgentId, cwd);
    this.sidePanelStore.openTabInScope(scopeKey, sideTab, { source: 'auto', activate: true });
    const cleanQ = question.trim();
    if (cleanQ.length === 0) {
      return '';
    }
    const modelSnap: [string, string | null] = [
      this.composerProvider,
      this.composerModel.trim().length > 0 ? this.composerModel.trim() : null
    ];
    return this.submitScopedSideQuestion(scopeKey, hostId, rootAgentId, cwd, cleanQ, 'auto', modelSnap);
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
    const cleanHost = hostId.trim();
    const cleanQ = question.trim();
    if (cleanHost.length === 0 || cleanQ.length === 0) {
      return '';
    }
    const cleanAgent = agentId !== null && agentId.trim().length > 0 ? agentId.trim() : null;
    const effectiveScopeKey = scopeKey.trim().length > 0
      ? scopeKey.trim()
      : this.sidePanelStore.scopeKeyFor(cleanHost, cleanAgent);
    const prev = this.getScopedSideQuestionState(effectiveScopeKey, cleanHost, cleanAgent, cwd);
    if (prev.requestToken > 0) {
      this.activeSideQuestionScopeByToken.delete(prev.requestToken);
    }
    const nextGen = prev.generation + 1;
    const requestToken = this.allocateSideQuestionToken();
    const snapModel = modelSnapshot !== undefined
      ? modelSnapshot
      : this.resolveModelSnapshotForScope(cleanHost, cleanAgent);

    const sideTab = this.buildSideQuestionTab(effectiveScopeKey, cleanHost, cleanAgent, cwd);

    if (this.bridge === null) {
      const errEntry: OrbitSideQuestionEntryItem = {
        id: `sq_${Date.now()}_${nextGen}`,
        question: cleanQ,
        answer: '',
        error: 'Native core unavailable',
        streaming: false,
        cancelled: false,
        strategy: '',
        steps: [],
        writeBlocks: []
      };
      this.sideQuestionByScope.set(effectiveScopeKey, {
        scopeKey: effectiveScopeKey,
        hostId: cleanHost,
        agentId: cleanAgent,
        cwd: cwd,
        provider: snapModel[0],
        model: snapModel[1],
        draft: '',
        prompt: cleanQ,
        answer: '',
        error: 'Native core unavailable',
        streaming: false,
        cancelled: false,
        strategy: prev.strategy,
        entries: prev.entries.concat([errEntry]),
        requestId: '',
        requestToken: 0,
        generation: nextGen
      });
      this.sideQuestionRevision += 1;
      return '';
    }

    const entryId = `sq_${Date.now()}_${requestToken}`;
    const pendingEntry: OrbitSideQuestionEntryItem = {
      id: entryId,
      question: cleanQ,
      answer: '',
      error: '',
      streaming: true,
      cancelled: false,
      strategy: prev.strategy,
      steps: [],
      writeBlocks: []
    };

    const activeState: OrbitScopedSideQuestionState = {
      scopeKey: effectiveScopeKey,
      hostId: cleanHost,
      agentId: cleanAgent,
      cwd: cwd,
      provider: snapModel[0],
      model: snapModel[1],
      draft: '',
      prompt: cleanQ,
      answer: '',
      error: '',
      streaming: true,
      cancelled: false,
      strategy: prev.strategy,
      entries: prev.entries.concat([pendingEntry]),
      requestId: '',
      requestToken: requestToken,
      generation: nextGen
    };
    this.sideQuestionByScope.set(effectiveScopeKey, activeState);
    this.activeSideQuestionScopeByToken.set(requestToken, effectiveScopeKey);
    this.sideQuestionRevision += 1;

    // Keep legacy mirrors synced for any callers still observing them on the active scope.
    if (effectiveScopeKey === this.sidePanelStore.activeScopeKey) {
      this.sideQuestionActive = true;
      this.sideQuestionStreaming = true;
      this.sideQuestionPrompt = cleanQ;
      this.sideQuestionAnswer = '';
      this.sideQuestionError = '';
    }

    const hostCard = this.hosts.find((h: HostCardDto): boolean => h.host_id === cleanHost);
    const supportsRich = hostCard !== undefined && hostCard.supports_rich_side_sessions === true;
    let ctxSummary = '';
    if (!supportsRich && cleanAgent !== null) {
      try {
        ctxSummary = this.bridge.buildSideQuestionContext(cleanHost, cleanAgent, 4000);
      } catch (_err) {
        ctxSummary = '';
      }
    }
    const req: AskSideQuestionRequestDto = {
      host_id: cleanHost,
      agent_id: cleanAgent,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: snapModel[0],
      model: snapModel[1],
      question: cleanQ,
      context_summary: ctxSummary.length > 0 ? ctxSummary : null,
      entry_id: entryId
    };

    const mutateEntry = (
      mutator: (entry: OrbitSideQuestionEntryItem) => OrbitSideQuestionEntryItem,
      finished: boolean,
      strategyOverride?: string
    ): void => {
      const ownerScopeKey = this.activeSideQuestionScopeByToken.get(requestToken);
      if (ownerScopeKey === undefined) {
        return;
      }
      const current = this.sideQuestionByScope.get(ownerScopeKey);
      if (current === undefined || current.requestToken !== requestToken) {
        this.activeSideQuestionScopeByToken.delete(requestToken);
        return;
      }
      if (finished) {
        this.activeSideQuestionScopeByToken.delete(requestToken);
      }
      const nextEntries: OrbitSideQuestionEntryItem[] = [];
      let latestTarget: OrbitSideQuestionEntryItem | null = null;
      for (let i = 0; i < current.entries.length; i++) {
        const item = current.entries[i];
        if (item.id === entryId) {
          const updatedItem = mutator(item);
          latestTarget = updatedItem;
          nextEntries.push(updatedItem);
        } else {
          nextEntries.push(item);
        }
      }
      const nextAnswer = latestTarget !== null ? latestTarget.answer : current.answer;
      const nextErr = latestTarget !== null ? latestTarget.error : current.error;
      const nextCancelled = latestTarget !== null ? latestTarget.cancelled : current.cancelled;
      const nextStrategy = strategyOverride !== undefined && strategyOverride.length > 0
        ? strategyOverride
        : current.strategy;
      const updated: OrbitScopedSideQuestionState = {
        scopeKey: current.scopeKey,
        hostId: current.hostId,
        agentId: current.agentId,
        cwd: current.cwd,
        provider: current.provider,
        model: current.model,
        draft: current.draft,
        prompt: current.prompt,
        answer: nextAnswer,
        error: nextErr,
        streaming: finished ? false : current.streaming,
        cancelled: nextCancelled,
        strategy: nextStrategy,
        entries: nextEntries,
        requestId: current.requestId,
        requestToken: finished ? 0 : current.requestToken,
        generation: current.generation
      };
      this.sideQuestionByScope.set(ownerScopeKey, updated);
      this.sideQuestionRevision += 1;

      if (ownerScopeKey === this.sidePanelStore.activeScopeKey) {
        this.sideQuestionAnswer = nextAnswer;
        this.sideQuestionError = nextErr;
        if (finished) {
          this.sideQuestionStreaming = false;
        }
      }
      if (finished) {
        const ownerTab = this.buildSideQuestionTab(
          ownerScopeKey,
          current.hostId,
          current.agentId,
          current.cwd
        );
        this.sidePanelStore.openTabInScope(ownerScopeKey, ownerTab, { source: 'auto', activate: false });
      }
    };

    const applyUpdate = (
      deltaText: string,
      fullText: string | null,
      errMsg: string | null,
      finished: boolean,
      cancelled: boolean = false
    ): void => {
      mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => {
        const nextAnswer = fullText !== null && fullText.length > 0
          ? fullText
          : (deltaText.length > 0 ? `${item.answer}${deltaText}` : item.answer);
        const nextErr = cancelled ? '' : (errMsg !== null && errMsg.length > 0 ? errMsg : item.error);
        return {
          id: item.id,
          question: item.question,
          answer: nextAnswer,
          error: nextErr,
          streaming: finished ? false : item.streaming,
          cancelled: cancelled ? true : item.cancelled,
          strategy: item.strategy,
          steps: item.steps,
          writeBlocks: item.writeBlocks
        };
      }, finished);
    };

    try {
      const reqId = this.bridge.askSideQuestion(JSON.stringify(req), (err: Error | null, eventJson: string) => {
        if (err !== null && err !== undefined) {
          applyUpdate('', null, err.message || 'Side question failed', true);
          return;
        }
        if (eventJson === undefined || eventJson === null || eventJson.length === 0) {
          return;
        }
        try {
          const ev = JSON.parse(eventJson) as SideQuestionEnvelopeDto;
          if (ev.kind === 'session_meta') {
            const strat = ev.strategy ?? '';
            mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => ({
              id: item.id,
              question: item.question,
              answer: item.answer,
              error: item.error,
              streaming: item.streaming,
              cancelled: item.cancelled,
              strategy: strat.length > 0 ? strat : item.strategy,
              steps: item.steps,
              writeBlocks: item.writeBlocks
            }), false, strat);
          } else if ((ev.kind === 'step_started' || ev.kind === 'step_updated') && ev.step !== undefined) {
            const stepItem: SideQuestionStepDto = ev.step;
            mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => {
              const nextSteps: SideQuestionStepDto[] = [];
              let replaced = false;
              for (let i = 0; i < item.steps.length; i++) {
                if (item.steps[i].step_id === stepItem.step_id) {
                  nextSteps.push(stepItem);
                  replaced = true;
                } else {
                  nextSteps.push(item.steps[i]);
                }
              }
              if (!replaced) {
                nextSteps.push(stepItem);
              }
              return {
                id: item.id,
                question: item.question,
                answer: item.answer,
                error: item.error,
                streaming: item.streaming,
                cancelled: item.cancelled,
                strategy: item.strategy,
                steps: nextSteps,
                writeBlocks: item.writeBlocks
              };
            }, false);
          } else if (ev.kind === 'write_blocked' && ev.notice !== undefined) {
            const msg = `${ev.notice.tool_name}: ${ev.notice.reason}`;
            mutateEntry((item: OrbitSideQuestionEntryItem): OrbitSideQuestionEntryItem => {
              const nextBlocks = item.writeBlocks.includes(msg)
                ? item.writeBlocks
                : item.writeBlocks.concat([msg]);
              return {
                id: item.id,
                question: item.question,
                answer: item.answer,
                error: item.error,
                streaming: item.streaming,
                cancelled: item.cancelled,
                strategy: item.strategy,
                steps: item.steps,
                writeBlocks: nextBlocks
              };
            }, false);
          } else if (ev.kind === 'thinking_delta' || ev.kind === 'blocks') {
            // Streamed prose/steps cover display cleanly on HarmonyOS.
          } else if (ev.Delta !== undefined) {
            applyUpdate(ev.Delta.text_delta ?? '', null, null, false);
          } else if (ev.Done !== undefined) {
            applyUpdate('', ev.Done.full_text ?? '', ev.Done.error ?? '', true, ev.Done.cancelled === true);
          } else {
            const delta = ev.text_delta ?? '';
            const hasFull = ev.full_text !== undefined && ev.full_text !== null;
            const hasErr = ev.error !== undefined && ev.error !== null && ev.error.length > 0;
            const isDone = hasFull || hasErr || ev.kind === 'done';
            applyUpdate(
              delta,
              hasFull ? (ev.full_text ?? '') : null,
              hasErr ? (ev.error ?? '') : null,
              isDone,
              ev.cancelled === true
            );
          }
        } catch (parseErr) {
          orbitLogWarn('OrbitStore', 'submitScopedSideQuestion event parse failed', parseErr as Object);
        }
      });

      if (reqId === undefined || reqId === null || reqId.trim().length === 0) {
        applyUpdate('', null, 'Unable to start side question on this host', true);
        return '';
      }
      const ownerScopeKey = this.activeSideQuestionScopeByToken.get(requestToken);
      if (ownerScopeKey !== undefined) {
        const latest = this.sideQuestionByScope.get(ownerScopeKey);
        if (latest !== undefined && latest.requestToken === requestToken) {
          latest.requestId = reqId;
          this.sideQuestionRevision += 1;
        }
      }
      if (source === 'user') {
        const currentOwner = this.activeSideQuestionScopeByToken.get(requestToken) ?? effectiveScopeKey;
        const currentState = this.sideQuestionByScope.get(currentOwner);
        const tabToOpen = currentState !== undefined
          ? this.buildSideQuestionTab(currentOwner, currentState.hostId, currentState.agentId, currentState.cwd)
          : sideTab;
        this.sidePanelStore.openTabInScope(currentOwner, tabToOpen, { source: 'user', activate: true });
      }
      return reqId;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'submitScopedSideQuestion failed', err as Object);
      applyUpdate('', null, (err as Error).message || 'Side question failed', true);
      return '';
    }
  }

  // --- Cross-Host Subagent Crew, Timelines, Steer & Fail-Closed Archive (P0-4, P1-4, P1-13) ---

  public clearArchivedSubagentLocalMark(hostId: string, agentId: string): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return;
    }
    const managedKey = encodeSidePanelKeyTuple(['managed_archive', cleanHost, cleanAgent]);
    let changed = this.archivedSubagentIndex.delete(managedKey);
    if (this.archivedSubagentIndex.delete(`managed::${cleanHost}::${cleanAgent}`)) {
      changed = true;
    }
    this.archivedManagedMarkRevByKey.delete(managedKey);
    const toRemove: string[] = [];
    const legacySuffix = `::${cleanHost}::${cleanAgent}`;
    this.archivedSubagentIndex.forEach((k: string): void => {
      if (k.endsWith(legacySuffix) && k.indexOf('::provider::') < 0) {
        toRemove.push(k);
      }
    });
    for (let i = 0; i < toRemove.length; i++) {
      this.archivedSubagentIndex.delete(toRemove[i]);
      changed = true;
    }
    if (changed) {
      this.syncArchivedSubagentKeys();
      this.panelDataRevision += 1;
    }
  }

  public isSubagentArchivedLocally(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto
  ): boolean {
    const actualHost = resolveSubagentActualHostId(sub, rootHostId);
    const directParentHost = resolveSubagentDirectParentHostId(sub, rootHostId);
    const directParentAgent = resolveSubagentDirectParentAgentId(sub, rootAgentId);

    if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
      const cid = sub.child_agent_id.trim();
      const managedKey = encodeSidePanelKeyTuple(['managed_archive', actualHost, cid]);
      const card = this.findAgentCardOnHost(actualHost, cid);
      if (card !== null) {
        const archived = card.archived_at_rfc3339 !== undefined &&
          card.archived_at_rfc3339 !== null &&
          card.archived_at_rfc3339.length > 0;
        if (archived || card.status.state === 'closed') {
          return true;
        }
        // Authoritative fresher HostDetail for THIS child's actual host shows the session is open & unarchived (R3-P1-9).
        const markedRev = this.archivedManagedMarkRevByKey.get(managedKey);
        if (markedRev !== undefined && this.fleetStore.getHostDetailRevision(actualHost) > markedRev) {
          return false;
        }
      }
      if (
        this.archivedSubagentIndex.has(managedKey) ||
        this.archivedSubagentIndex.has(`managed::${actualHost}::${cid}`) ||
        this.archivedSubagentIndex.has(`${rootHostId}::${rootAgentId}::${actualHost}::${cid}`)
      ) {
        return true;
      }
      return false;
    }

    const provKey = (
      sub.provider_subagent_id !== undefined &&
      sub.provider_subagent_id !== null &&
      sub.provider_subagent_id.trim().length > 0
    )
      ? sub.provider_subagent_id.trim()
      : sub.id.trim();
    if (provKey.length > 0) {
      const providerKey = encodeSidePanelKeyTuple([
        'provider_archive',
        rootHostId,
        rootAgentId,
        directParentHost,
        directParentAgent,
        provKey
      ]);
      if (
        this.archivedSubagentIndex.has(providerKey) ||
        this.archivedSubagentIndex.has(
          `${rootHostId}::${rootAgentId}::provider::${directParentHost}::${directParentAgent}::${provKey}`
        )
      ) {
        return true;
      }
    }
    return false;
  }

  private deriveManagedSubagentLiveStatus(card: AgentCardDto, subStatus: string = ''): string {
    const lowerSub = subStatus.trim().toLowerCase();
    if (lowerSub === 'denied') {
      return 'denied';
    }
    const cardState = (card.status?.state ?? '').trim().toLowerCase();
    if (card.is_awaiting_permission || cardState === 'awaiting_permission') {
      return 'awaiting_permission';
    }
    if (cardState === 'error' || cardState === 'crashed' || cardState === 'failed') {
      return 'failed';
    }
    if (cardState === 'closed') {
      return 'canceled';
    }
    const wakeupWaiting =
      cardState === 'waiting' ||
      (cardState === 'autonomous_wakeup' &&
        typeof card.status?.source === 'string' &&
        card.status.source.trim().startsWith('waiting:'));
    const fgRunning =
      !wakeupWaiting &&
      (typeof card.is_foreground_running === 'boolean'
        ? card.is_foreground_running
        : isAgentForegroundRunning(card.is_running, card.has_background_tasks, card.status_label) ||
          cardState === 'initializing');
    const inFlightAsync =
      wakeupWaiting ||
      card.is_background_waiting === true ||
      card.has_running_subagents === true ||
      card.has_armed_timers === true ||
      card.has_pending_async_work === true ||
      isAgentBackgroundWaiting(card.has_background_tasks, card.status_label);
    if (fgRunning || inFlightAsync) {
      return 'running';
    }
    const lowerLabel = (card.status_label ?? '').trim().toLowerCase();
    if (
      lowerSub === 'failed' ||
      lowerSub === 'error' ||
      lowerLabel.includes('error') ||
      lowerLabel.includes('fail')
    ) {
      return 'failed';
    }
    if (
      lowerSub === 'canceled' ||
      lowerSub === 'cancelled' ||
      lowerLabel.includes('cancel') ||
      lowerLabel.includes('interrupt') ||
      lowerLabel.includes('stopped') ||
      lowerLabel.includes('closed')
    ) {
      return 'canceled';
    }
    if (
      card.latest_seq > 0 ||
      lowerSub === 'running' ||
      lowerSub === 'working' ||
      lowerSub === 'streaming' ||
      lowerSub === 'initializing' ||
      lowerSub === 'awaiting_permission' ||
      lowerSub === 'completed' ||
      lowerSub === 'done' ||
      lowerSub === 'succeeded'
    ) {
      return 'completed';
    }
    return 'idle';
  }

  private findProviderSubagentDescriptorForParent(
    parentHostId: string,
    parentAgentId: string,
    providerSubagentId: string
  ): ProviderSubagentDescriptorDto | null {
    const cleanHost = parentHostId.trim();
    const cleanParent = parentAgentId.trim();
    const cleanSubId = providerSubagentId.trim();
    if (cleanHost.length === 0 || cleanParent.length === 0 || cleanSubId.length === 0) {
      return null;
    }
    const detail = this.fleetStore.getCachedHostDetail(cleanHost);
    const map = detail !== null ? detail.provider_subagents : undefined;
    const list = map !== undefined && map !== null ? map[cleanParent] : undefined;
    if (list === undefined || list === null) {
      return null;
    }
    for (let i = 0; i < list.length; i += 1) {
      if (list[i].subagent_id.trim() === cleanSubId) {
        return list[i];
      }
    }
    return null;
  }

  /**
   * Walks up `(parent_host_id, parent_agent_id)` from a candidate managed agent up to depth 8
   * (cycle-safe) to determine whether it descends from `(targetHostId, targetAgentId)`.
   * Returns its relative nesting depth (`1..8`), or `0` when not a descendant.
   */
  private resolveDescendantDepthFromScope(
    candidateHostId: string,
    candidateCard: AgentCardDto,
    targetHostId: string,
    targetAgentId: string
  ): number {
    let curHost = candidateHostId.trim();
    let curCard: AgentCardDto | null = candidateCard;
    const visited: Set<string> = new Set<string>();
    visited.add(`${curHost}::${candidateCard.agent_id}`);
    for (let depth = 1; depth <= 8 && curCard !== null; depth += 1) {
      const parentAgent =
        curCard.parent_agent_id !== null ? curCard.parent_agent_id.trim() : '';
      if (parentAgent.length === 0) {
        return 0;
      }
      const parentHost = (
        curCard.parent_host_id !== undefined &&
        curCard.parent_host_id !== null &&
        curCard.parent_host_id.trim().length > 0
      )
        ? curCard.parent_host_id.trim()
        : curHost;
      if (parentHost === targetHostId && parentAgent === targetAgentId) {
        return depth;
      }
      const visitKey = `${parentHost}::${parentAgent}`;
      if (visited.has(visitKey)) {
        return 0;
      }
      visited.add(visitKey);
      curHost = parentHost;
      curCard = this.findAgentCardOnHost(parentHost, parentAgent);
    }
    return 0;
  }

  /**
   * Pure projection of Subagent Crew for `(rootHostId, rootAgentId)` across ALL cached hosts (P0-4, P1-12, P1-13):
   * - Preserves actual `host_id`, `parent_host_id`, `parent_agent_id` for cross-host & nested descendants.
   * - Propagates live `awaiting_permission` from managed AgentCards and live status from `detail.provider_subagents`.
   * - Merges `detail.provider_subagents` descriptors for both the target scope and nested managed descendants.
   * - Applies local archive filtering uniformly across insights entries, managed cards, and provider descriptors.
   */
  public isSessionFocusedOnMainStage(hostId: string, agentId: string): boolean {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return false;
    }
    return this.selectedHostId === cleanHost && this.selectedAgentId === cleanAgent;
  }

  public getScopedSubagentsForSession(hostId: string, agentId: string): SessionSubagentEntryDto[] {
    const cleanRootHost = hostId.trim();
    const cleanRootAgent = agentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return EMPTY_SUBAGENTS;
    }
    const hostRev = this.fleetStore.hostDetailRevision;
    const provRev = this.providerSubagentRevision;
    const archLen = this.archivedSubagentKeys.length;
    const sess = this.stageStore.getSession(cleanRootHost, cleanRootAgent);
    const sessRev = sess !== null ? sess.revision : -1;
    const sessTurnKey = sess !== null ? sess.activeTurnKey : '';
    const cacheKey = `${cleanRootHost}::${cleanRootAgent}`;
    const cacheSig = `${hostRev}|${provRev}|${archLen}|${sessRev}|${sessTurnKey}`;
    const cached = this.scopedSubagentsCache.get(cacheKey);
    if (cached !== undefined && cached.sig === cacheSig) {
      return cached.entries;
    }
    const rawList: SessionSubagentEntryDto[] = (
      sess !== null &&
      sess.insights !== null &&
      sess.insights.subagents !== undefined
    )
      ? sess.insights.subagents
      : EMPTY_SUBAGENTS;

    const rootCard = this.findAgentCardOnHost(cleanRootHost, cleanRootAgent) ?? sess?.agent ?? null;
    const rootHasActiveTurn = sess !== null && sess.activeTurnKey.length > 0;
    const rootIsActive =
      rootHasActiveTurn ||
      (rootCard !== null &&
        (isAgentCardForegroundRunning(rootCard) ||
          rootCard.is_awaiting_permission ||
          rootCard.status.state === 'awaiting_permission' ||
          rootCard.is_background_waiting === true ||
          rootCard.has_running_subagents === true ||
          rootCard.has_armed_timers === true ||
          rootCard.has_pending_async_work === true ||
          isAgentBackgroundWaiting(rootCard.has_background_tasks, rootCard.status_label)));
    const rootParentSettled = !rootIsActive && (rootCard !== null || sess !== null);

    const result: SessionSubagentEntryDto[] = [];
    const seenChildKeys: Set<string> = new Set<string>();
    const seenProviderKeys: Set<string> = new Set<string>();
    const subtreeParentKeys: Set<string> = new Set<string>();
    const subtreeParents: ScopedSubtreeParentNode[] = [
      { hostId: cleanRootHost, agentId: cleanRootAgent, depth: 0 }
    ];
    subtreeParentKeys.add(`${cleanRootHost}::${cleanRootAgent}`);

    const registerSubtreeParent = (pHost: string, pAgent: string, pDepth: number): void => {
      const key = `${pHost}::${pAgent}`;
      if (!subtreeParentKeys.has(key)) {
        subtreeParentKeys.add(key);
        subtreeParents.push({ hostId: pHost, agentId: pAgent, depth: pDepth });
      }
    };

    for (let i = 0; i < rawList.length; i++) {
      const sub = rawList[i];
      if (this.isSubagentArchivedLocally(cleanRootHost, cleanRootAgent, sub)) {
        continue;
      }
      const directParentHost = resolveSubagentDirectParentHostId(sub, cleanRootHost);
      const directParentAgent = resolveSubagentDirectParentAgentId(sub, cleanRootAgent);
      const rawProvId =
        sub.provider_subagent_id !== undefined && sub.provider_subagent_id !== null
          ? sub.provider_subagent_id.trim()
          : '';
      if (rawProvId.length > 0) {
        seenProviderKeys.add(`${directParentHost}::${directParentAgent}::${rawProvId}`);
      }

      if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
        const actualHost = resolveSubagentActualHostId(sub, cleanRootHost);
        const childId = sub.child_agent_id.trim();
        const childKey = `${actualHost}::${childId}`;
        seenChildKeys.add(childKey);
        const card = this.findAgentCardOnHost(actualHost, childId);
        if (card !== null) {
          const isCardArchived =
            card.archived_at_rfc3339 !== undefined &&
            card.archived_at_rfc3339 !== null &&
            card.archived_at_rfc3339.trim().length > 0;
          if (isCardArchived || card.status.state === 'closed') {
            continue;
          }
          const subDepth = sub.depth !== undefined && sub.depth > 0 ? sub.depth : 1;
          registerSubtreeParent(actualHost, childId, subDepth);
          const derivedStatus = this.deriveManagedSubagentLiveStatus(card, sub.status);
          const enriched: SessionSubagentEntryDto = {
            id: sub.id,
            role: sub.role,
            prompt_preview: sub.prompt_preview,
            status: derivedStatus,
            child_agent_id: childId,
            provider_subagent_id: sub.provider_subagent_id ?? null,
            last_seq: Math.max(sub.last_seq, card.latest_seq),
            host_id: actualHost,
            host_name: sub.host_name ?? null,
            parent_agent_id: directParentAgent,
            parent_host_id: directParentHost,
            depth: sub.depth,
            lineage: sub.lineage,
            avatar_slug: sub.avatar_slug ?? null,
            provider: card.provider,
            model: card.model ?? sub.model ?? null,
            updated_at_ms: sub.updated_at_ms ?? null
          };
          result.push(enriched);
          continue;
        }
        if (
          childId.startsWith('ag_') &&
          rootParentSettled &&
          !isSubagentSettledStatus(sub.status)
        ) {
          const settledMissing: SessionSubagentEntryDto = {
            id: sub.id,
            role: sub.role,
            prompt_preview: sub.prompt_preview,
            status: 'completed',
            child_agent_id: childId,
            provider_subagent_id: sub.provider_subagent_id ?? null,
            last_seq: sub.last_seq,
            host_id: actualHost,
            host_name: sub.host_name ?? null,
            parent_agent_id: directParentAgent,
            parent_host_id: directParentHost,
            depth: sub.depth,
            lineage: sub.lineage,
            avatar_slug: sub.avatar_slug ?? null,
            provider: sub.provider ?? null,
            model: sub.model ?? null,
            updated_at_ms: sub.updated_at_ms ?? null
          };
          result.push(settledMissing);
          continue;
        }
      } else if (rawProvId.length > 0) {
        const desc = this.findProviderSubagentDescriptorForParent(
          directParentHost,
          directParentAgent,
          rawProvId
        );
        if (desc !== null) {
          const liveStatus = mapProviderSubagentStatus(desc.status);
          const descUpdatedMs = parseRfc3339Ms(desc.updated_at);
          const enrichedProv: SessionSubagentEntryDto = {
            id: sub.id,
            role: sub.role.trim().length > 0 ? sub.role : desc.title,
            prompt_preview: sub.prompt_preview.trim().length > 0
              ? sub.prompt_preview
              : (desc.subtitle ?? ''),
            status: liveStatus !== 'idle' ? liveStatus : sub.status,
            child_agent_id: null,
            provider_subagent_id: rawProvId,
            last_seq: sub.last_seq,
            host_id: resolveSubagentActualHostId(sub, directParentHost),
            host_name: sub.host_name ?? null,
            parent_agent_id: directParentAgent,
            parent_host_id: directParentHost,
            depth: sub.depth,
            lineage: sub.lineage,
            avatar_slug: sub.avatar_slug ?? null,
            provider: sub.provider ?? null,
            model: desc.model ?? sub.model ?? null,
            updated_at_ms: descUpdatedMs > 0 ? descUpdatedMs : (sub.updated_at_ms ?? null)
          };
          result.push(enrichedProv);
          continue;
        }
      }
      result.push(sub);
    }

    // Scan ALL cached host details so cross-host and nested managed descendants are discovered
    // without touching synchronous N-API, working uniformly for both depth-0 roots and focused
    // child subagent scopes.
    const hostIds = this.fleetStore.getAllCachedHostIds();
    for (let hIdx = 0; hIdx < hostIds.length; hIdx++) {
      const candidateHostId = hostIds[hIdx];
      const detail = this.fleetStore.getCachedHostDetail(candidateHostId);
      if (detail === null) {
        continue;
      }
      for (let i = 0; i < detail.agents.length; i++) {
        const ag = detail.agents[i];
        if (ag.parent_agent_id === null || ag.parent_agent_id.trim().length === 0) {
          continue;
        }
        const archived = ag.archived_at_rfc3339 !== undefined &&
          ag.archived_at_rfc3339 !== null &&
          ag.archived_at_rfc3339.trim().length > 0;
        if (archived || ag.status.state === 'closed') {
          continue;
        }
        const childKey = `${candidateHostId}::${ag.agent_id}`;
        if (seenChildKeys.has(childKey)) {
          continue;
        }
        const relDepth = this.resolveDescendantDepthFromScope(
          candidateHostId,
          ag,
          cleanRootHost,
          cleanRootAgent
        );
        if (relDepth <= 0) {
          continue;
        }
        const directParentHost = (
          ag.parent_host_id !== undefined &&
          ag.parent_host_id !== null &&
          ag.parent_host_id.trim().length > 0
        )
          ? ag.parent_host_id.trim()
          : candidateHostId;
        const statusSlug = this.deriveManagedSubagentLiveStatus(ag, '');
        const entry: SessionSubagentEntryDto = {
          id: ag.agent_id,
          role: ag.title.trim().length > 0 ? ag.title.trim() : ag.provider_label,
          prompt_preview: ag.status_label,
          status: statusSlug,
          child_agent_id: ag.agent_id,
          provider_subagent_id: null,
          last_seq: ag.latest_seq,
          host_id: candidateHostId,
          host_name: detail.host.display_name,
          parent_agent_id: ag.parent_agent_id,
          parent_host_id: directParentHost,
          depth: relDepth,
          avatar_slug: null,
          provider: ag.provider,
          model: ag.model ?? null,
          updated_at_ms: null
        };
        if (this.isSubagentArchivedLocally(cleanRootHost, cleanRootAgent, entry)) {
          continue;
        }
        seenChildKeys.add(childKey);
        registerSubtreeParent(candidateHostId, ag.agent_id, relDepth);
        result.push(entry);
      }
    }

    // Merge live provider-native subagents (`detail.provider_subagents[parentAgentId]`) for the
    // scope root and every active managed descendant in its subtree so native subagents running
    // outside or ahead of the loaded stage tail always surface in StageActivityWave & Crew.
    for (let pIdx = 0; pIdx < subtreeParents.length; pIdx += 1) {
      const pNode = subtreeParents[pIdx];
      const detail = this.fleetStore.getCachedHostDetail(pNode.hostId);
      const map = detail !== null ? detail.provider_subagents : undefined;
      const list = map !== undefined && map !== null ? map[pNode.agentId] : undefined;
      if (detail === null || list === undefined || list === null || list.length === 0) {
        continue;
      }
      const parentCard = this.findAgentCardOnHost(pNode.hostId, pNode.agentId);
      for (let i = 0; i < list.length; i += 1) {
        const desc = list[i];
        const subId = desc.subagent_id.trim();
        if (subId.length === 0) {
          continue;
        }
        const provKey = `${pNode.hostId}::${pNode.agentId}::${subId}`;
        if (seenProviderKeys.has(provKey) || seenChildKeys.has(`${pNode.hostId}::${subId}`)) {
          continue;
        }
        const descStatus = mapProviderSubagentStatus(desc.status);
        const updatedMs = parseRfc3339Ms(desc.updated_at);
        const entry: SessionSubagentEntryDto = {
          id: subId,
          role: desc.title.trim().length > 0 ? desc.title.trim() : subId,
          prompt_preview: (desc.subtitle ?? '').trim(),
          status: descStatus,
          child_agent_id: null,
          provider_subagent_id: subId,
          last_seq: 0,
          host_id: pNode.hostId,
          host_name: detail.host.display_name,
          parent_agent_id: pNode.agentId,
          parent_host_id: pNode.hostId,
          depth: pNode.depth + 1,
          avatar_slug: null,
          provider: parentCard !== null ? parentCard.provider : null,
          model: desc.model ?? null,
          updated_at_ms: updatedMs > 0 ? updatedMs : null
        };
        if (this.isSubagentArchivedLocally(cleanRootHost, cleanRootAgent, entry)) {
          continue;
        }
        seenProviderKeys.add(provKey);
        result.push(entry);
      }
    }

    if (this.scopedSubagentsCache.size >= 32) {
      this.scopedSubagentsCache.clear();
    }
    this.scopedSubagentsCache.set(cacheKey, {
      sig: cacheSig,
      entries: result
    });
    return result;
  }

  public isHostOnlineForHydration(hostId: string): boolean {
    const cleanHost = hostId.trim();
    if (this.isNetworkOffline || cleanHost.length === 0) {
      return false;
    }
    const detail = this.getScopedHostDetail(cleanHost);
    if (detail !== null) {
      return isHostConnectionOnline(detail.host.connection_state);
    }
    const list = this.hosts;
    for (let i = 0; i < list.length; i += 1) {
      if (list[i].host_id === cleanHost) {
        return isHostConnectionOnline(list[i].connection_state);
      }
    }
    return false;
  }

  private tryClaimScopedSubscribe(key: string, minIntervalMs: number, force: boolean): boolean {
    const now = Date.now();
    if (!force) {
      const prev = this.recentScopedSubscribeAtMs.get(key);
      if (prev !== undefined && now - prev < minIntervalMs) {
        return false;
      }
    }
    if (this.recentScopedSubscribeAtMs.size >= 128) {
      this.recentScopedSubscribeAtMs.clear();
    }
    this.recentScopedSubscribeAtMs.set(key, now);
    return true;
  }

  private prewarmSubagentTimelineOnTap(
    actualChildHost: string,
    managedChildId: string | null,
    directParentHost: string,
    directParentAgent: string,
    providerSubId: string | null
  ): void {
    if (this.bridge === null) {
      return;
    }
    if (managedChildId !== null && managedChildId.trim().length > 0 && actualChildHost.trim().length > 0) {
      if (this.isHostOnlineForHydration(actualChildHost)) {
        this.bindScopedManagedSession(actualChildHost, managedChildId, false);
      }
      return;
    }
    const cleanHost = directParentHost.trim();
    const cleanParent = directParentAgent.trim();
    const cleanSub = providerSubId !== null ? providerSubId.trim() : '';
    if (
      cleanHost.length === 0 ||
      cleanParent.length === 0 ||
      cleanSub.length === 0 ||
      !this.isHostOnlineForHydration(cleanHost)
    ) {
      return;
    }
    const key = `prov::${cleanHost}::${cleanParent}::${cleanSub}`;
    if (!this.tryClaimScopedSubscribe(key, OrbitHarmonyStore.SUBAGENT_TAP_DEDUPE_MS, false)) {
      return;
    }
    try {
      this.bridge.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'prewarmSubagentTimelineOnTap failed', err as Object);
    }
  }

  private cancelDeferredSidebarRefresh(): void {
    if (this.deferredSidebarRefreshTimerId !== -1) {
      clearTimeout(this.deferredSidebarRefreshTimerId);
      this.deferredSidebarRefreshTimerId = -1;
    }
  }

  private scheduleDeferredSidebarRefresh(): void {
    this.cancelDeferredSidebarRefresh();
    this.deferredSidebarRefreshTimerId = setTimeout((): void => {
      this.deferredSidebarRefreshTimerId = -1;
      if (!this.isAppInBackground) {
        this.refreshSidebarAsync();
      }
    }, OrbitHarmonyStore.SIDEBAR_REFRESH_AFTER_SWITCH_MS);
  }

  public cancelSidebarSessionPrewarm(): void {
    this.sidebarPrewarmGen += 1;
    if (this.sidebarPrewarmTimerId !== -1) {
      clearTimeout(this.sidebarPrewarmTimerId);
      this.sidebarPrewarmTimerId = -1;
    }
  }

  /**
   * Passively warms the top visible sidebar sessions in Rust Core after the drawer opens:
   * - Runs strictly off the ArkUI main thread (one job at a time) after a 140ms spring lead-in.
   * - Warms local SQLite replica + `stage_cache` for up to 4 visible non-active sessions.
   * - Sends bounded remote catchup ONLY for up to 3 online, idle (`!is_running`) sessions with a
   *   60s cooldown so zero ongoing streaming traffic or active-pin churn is introduced (§3.3).
   */
  public scheduleSidebarSessionPrewarm(): void {
    this.cancelSidebarSessionPrewarm();
    if (this.bridge === null || this.isAppInBackground) {
      return;
    }
    const gen = this.sidebarPrewarmGen;
    this.sidebarPrewarmTimerId = setTimeout((): void => {
      this.sidebarPrewarmTimerId = -1;
      if (gen !== this.sidebarPrewarmGen || this.isAppInBackground || this.bridge === null) {
        return;
      }
      if (this.shellStore.breakpoint === 'sm' && !this.shellStore.sidebarOpen) {
        return;
      }
      const rows = this.fleetStore.sidebarRows;
      if (rows.length === 0) {
        return;
      }
      const targets: OrbitTimelinePrewarmTarget[] = [];
      const seenKeys: Set<string> = new Set<string>();
      let remoteBudget = OrbitHarmonyStore.SIDEBAR_PREWARM_MAX_REMOTE_IDLE_COUNT;
      for (
        let i = 0;
        i < rows.length && targets.length < OrbitHarmonyStore.SIDEBAR_PREWARM_MAX_LOCAL_COUNT;
        i += 1
      ) {
        const row = rows[i];
        if (row.kind !== 'conv' || row.conv === null) {
          continue;
        }
        const hostId = row.conv.host_id.trim();
        const agent = row.conv.agent;
        const agentId = agent.agent_id.trim();
        if (hostId.length === 0 || agentId.length === 0 || agentId.startsWith('opt_')) {
          continue;
        }
        if (!this.isNewSessionDraft && hostId === this.selectedHostId && agentId === this.selectedAgentId) {
          continue;
        }
        const compKey = `${hostId}::${agentId}`;
        if (seenKeys.has(compKey)) {
          continue;
        }
        seenKeys.add(compKey);
        const cached = this.stageStore.getSession(hostId, agentId);
        if (
          cached !== null &&
          cached.stageRows.length > 0 &&
          (agent.latest_seq === 0 || cached.latestSeq >= agent.latest_seq)
        ) {
          continue;
        }
        let fetchRemote = false;
        if (
          remoteBudget > 0 &&
          !agent.is_running &&
          agent.latest_seq > 0 &&
          this.isHostOnlineForHydration(hostId)
        ) {
          const ttlKey = `sidebar::${compKey}`;
          if (this.tryClaimScopedSubscribe(ttlKey, OrbitHarmonyStore.SIDEBAR_PREWARM_REMOTE_TTL_MS, false)) {
            fetchRemote = true;
            remoteBudget -= 1;
          }
        }
        targets.push({
          hostId: hostId,
          agentId: agentId,
          fetchRemote: fetchRemote
        });
      }
      if (targets.length === 0) {
        return;
      }
      void this.runSequentialAgentPrewarm(targets, (): boolean => {
        if (gen !== this.sidebarPrewarmGen || this.isAppInBackground || this.bridge === null) {
          return false;
        }
        return this.shellStore.breakpoint !== 'sm' || this.shellStore.sidebarOpen;
      });
    }, OrbitHarmonyStore.SIDEBAR_PREWARM_DELAY_MS);
  }

  private cancelActiveSessionSubagentPrewarm(): void {
    this.activeSubagentPrewarmGen += 1;
    if (this.activeSubagentPrewarmTimerId !== -1) {
      clearTimeout(this.activeSubagentPrewarmTimerId);
      this.activeSubagentPrewarmTimerId = -1;
    }
  }

  /**
   * When the active root session settles (idle), quietly pre-warms up to 3 most recent *settled*
   * provider-native subagents (`only_if_empty = true`, 0 ongoing live `HostChanged` frames) and
   * up to 3 *settled* managed child subagents so direct taps from `StageToolRow` open instantly.
   */
  private scheduleActiveSessionSubagentPrewarm(hostId: string, agentId: string): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (
      this.bridge === null ||
      this.isAppInBackground ||
      this.isNetworkOffline ||
      cleanHost.length === 0 ||
      cleanAgent.length === 0
    ) {
      return;
    }
    const list = this.getScopedSubagentsForSession(cleanHost, cleanAgent);
    if (list.length === 0) {
      return;
    }
    let settledCount = 0;
    for (let i = 0; i < list.length; i += 1) {
      if (isSubagentSettledStatus(list[i].status)) {
        settledCount += 1;
      }
    }
    if (settledCount === 0) {
      return;
    }
    const sig = `${cleanHost}|${cleanAgent}|${list.length}|${settledCount}|${list[list.length - 1].id}|${list[list.length - 1].status}`;
    if (sig === this.lastActiveSubagentPrewarmSig) {
      return;
    }
    this.cancelActiveSessionSubagentPrewarm();
    const gen = this.activeSubagentPrewarmGen;
    this.activeSubagentPrewarmTimerId = setTimeout((): void => {
      this.activeSubagentPrewarmTimerId = -1;
      if (
        gen !== this.activeSubagentPrewarmGen ||
        this.bridge === null ||
        this.isAppInBackground ||
        this.isNetworkOffline ||
        this.isNewSessionDraft ||
        this.selectedHostId !== cleanHost ||
        this.selectedAgentId !== cleanAgent
      ) {
        return;
      }
      if (this.currentAgent !== null && this.currentAgent.agent_id === cleanAgent && this.currentAgent.is_running) {
        return;
      }
      const latestList = this.getScopedSubagentsForSession(cleanHost, cleanAgent);
      if (latestList.length === 0) {
        return;
      }
      this.lastActiveSubagentPrewarmSig = sig;
      let warmedProvider = 0;
      const managedTargets: OrbitTimelinePrewarmTarget[] = [];
      for (let i = latestList.length - 1; i >= 0; i -= 1) {
        const sub = latestList[i];
        if (!isSubagentSettledStatus(sub.status)) {
          continue;
        }
        const childId = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
        if (childId.length > 0) {
          if (managedTargets.length >= OrbitHarmonyStore.STAGE_SUBAGENT_PREWARM_MAX_MANAGED_COUNT) {
            continue;
          }
          const actualHost = resolveSubagentActualHostId(sub, cleanHost).trim();
          if (actualHost.length === 0 || !this.isHostOnlineForHydration(actualHost)) {
            continue;
          }
          const cached = this.stageStore.getSession(actualHost, childId);
          if (
            cached !== null &&
            cached.stageRows.length > 0 &&
            sub.last_seq > 0 &&
            cached.latestSeq >= sub.last_seq
          ) {
            continue;
          }
          const ttlKey = `stage_sub_m::${actualHost}::${childId}`;
          if (
            this.tryClaimScopedSubscribe(
              ttlKey,
              OrbitHarmonyStore.STAGE_SUBAGENT_PREWARM_SETTLED_TTL_MS,
              false
            )
          ) {
            managedTargets.push({ hostId: actualHost, agentId: childId, fetchRemote: true });
          }
          continue;
        }
        if (warmedProvider >= OrbitHarmonyStore.STAGE_SUBAGENT_PREWARM_MAX_PROVIDER_COUNT) {
          continue;
        }
        const provId = (
          sub.provider_subagent_id !== undefined &&
          sub.provider_subagent_id !== null &&
          sub.provider_subagent_id.trim().length > 0
        )
          ? sub.provider_subagent_id.trim()
          : sub.id.trim();
        const parentHost = resolveSubagentDirectParentHostId(sub, cleanHost).trim();
        const parentAgent = resolveSubagentDirectParentAgentId(sub, cleanAgent).trim();
        if (
          provId.length === 0 ||
          parentHost.length === 0 ||
          parentAgent.length === 0 ||
          !this.isHostOnlineForHydration(parentHost)
        ) {
          continue;
        }
        const ttlKey = `prov::${parentHost}::${parentAgent}::${provId}`;
        if (
          !this.tryClaimScopedSubscribe(
            ttlKey,
            OrbitHarmonyStore.STAGE_SUBAGENT_PREWARM_SETTLED_TTL_MS,
            false
          )
        ) {
          warmedProvider += 1;
          continue;
        }
        try {
          this.bridge.prewarmProviderSubagentTimeline(parentHost, parentAgent, provId, true);
          warmedProvider += 1;
        } catch (err) {
          orbitLogWarn('OrbitStore', 'scheduleActiveSessionSubagentPrewarm failed', err as Object);
        }
      }
      if (managedTargets.length > 0) {
        void this.runSequentialAgentPrewarm(managedTargets, (): boolean => {
          return (
            gen === this.activeSubagentPrewarmGen &&
            !this.isAppInBackground &&
            this.bridge !== null &&
            this.selectedHostId === cleanHost &&
            this.selectedAgentId === cleanAgent
          );
        });
      }
    }, OrbitHarmonyStore.STAGE_SUBAGENT_PREWARM_DELAY_MS);
  }

  private async runSequentialAgentPrewarm(
    targets: readonly OrbitTimelinePrewarmTarget[],
    shouldContinue: () => boolean
  ): Promise<void> {
    for (let i = 0; i < targets.length; i += 1) {
      if (!shouldContinue() || this.bridge === null) {
        return;
      }
      const target = targets[i];
      try {
        await this.bridge.prewarmAgentTimelineAsync(
          target.hostId,
          target.agentId,
          target.fetchRemote,
          true
        );
      } catch (_err) {
        // Best-effort passive prewarm never surfaces errors to the user.
      }
    }
  }

  private prewarmCrewSubagentsForScope(rootHostId: string, rootAgentId: string): void {
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return;
    }
    const list = this.getScopedSubagentsForSession(cleanRootHost, cleanRootAgent);
    if (list.length > 0) {
      this.prewarmCrewProviderSubagents(cleanRootHost, cleanRootAgent, list);
    }
  }

  /**
   * Silently pre-warms up to 4 provider-native subagents (using passive `only_if_empty` for
   * settled entries so already-cached transcripts send zero wire traffic and never overwrite
   * `active_provider_subagent`) AND up to 4 managed child subagents via off-thread
   * `prewarmAgentTimelineAsync` (never touching `active_timeline_agent_id`).
   */
  public prewarmCrewProviderSubagents(
    rootHostId: string,
    rootAgentId: string,
    subagents: SessionSubagentEntryDto[]
  ): void {
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (
      this.bridge === null ||
      this.isNetworkOffline ||
      cleanRootHost.length === 0 ||
      cleanRootAgent.length === 0 ||
      subagents.length === 0
    ) {
      return;
    }
    const prioritizedProvider: SessionSubagentEntryDto[] = [];
    const prioritizedManaged: SessionSubagentEntryDto[] = [];
    for (let i = 0; i < subagents.length; i += 1) {
      const sub = subagents[i];
      if (!isSubagentSettledStatus(sub.status)) {
        if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
          prioritizedManaged.push(sub);
        } else {
          prioritizedProvider.push(sub);
        }
      }
    }
    for (let i = 0; i < subagents.length; i += 1) {
      const sub = subagents[i];
      if (isSubagentSettledStatus(sub.status)) {
        if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
          prioritizedManaged.push(sub);
        } else {
          prioritizedProvider.push(sub);
        }
      }
    }
    let warmedProvider = 0;
    for (
      let i = 0;
      i < prioritizedProvider.length && warmedProvider < OrbitHarmonyStore.CREW_PREWARM_MAX_PROVIDER_COUNT;
      i += 1
    ) {
      const sub = prioritizedProvider[i];
      const provId = (
        sub.provider_subagent_id !== undefined &&
        sub.provider_subagent_id !== null &&
        sub.provider_subagent_id.trim().length > 0
      )
        ? sub.provider_subagent_id.trim()
        : sub.id.trim();
      const parentHost = resolveSubagentDirectParentHostId(sub, cleanRootHost).trim();
      const parentAgent = resolveSubagentDirectParentAgentId(sub, cleanRootAgent).trim();
      if (
        provId.length === 0 ||
        parentHost.length === 0 ||
        parentAgent.length === 0 ||
        !this.isHostOnlineForHydration(parentHost)
      ) {
        continue;
      }
      const isSettled = isSubagentSettledStatus(sub.status);
      const key = `prov::${parentHost}::${parentAgent}::${provId}`;
      const minInterval = isSettled
        ? OrbitHarmonyStore.CREW_PREWARM_SETTLED_TTL_MS
        : OrbitHarmonyStore.SUBAGENT_TAP_DEDUPE_MS;
      if (!this.tryClaimScopedSubscribe(key, minInterval, false)) {
        warmedProvider += 1;
        continue;
      }
      try {
        this.bridge.prewarmProviderSubagentTimeline(parentHost, parentAgent, provId, isSettled);
        warmedProvider += 1;
      } catch (err) {
        orbitLogWarn('OrbitStore', 'prewarmCrewProviderSubagents failed', err as Object);
      }
    }

    const managedTargets: OrbitTimelinePrewarmTarget[] = [];
    for (
      let i = 0;
      i < prioritizedManaged.length && managedTargets.length < OrbitHarmonyStore.CREW_PREWARM_MAX_MANAGED_COUNT;
      i += 1
    ) {
      const sub = prioritizedManaged[i];
      const childId = sub.child_agent_id !== null ? sub.child_agent_id.trim() : '';
      const actualHost = resolveSubagentActualHostId(sub, cleanRootHost).trim();
      if (childId.length === 0 || actualHost.length === 0 || !this.isHostOnlineForHydration(actualHost)) {
        continue;
      }
      const cached = this.stageStore.getSession(actualHost, childId);
      if (
        cached !== null &&
        cached.stageRows.length > 0 &&
        sub.last_seq > 0 &&
        cached.latestSeq >= sub.last_seq
      ) {
        continue;
      }
      const isSettled = isSubagentSettledStatus(sub.status);
      const key = `crew_m::${actualHost}::${childId}`;
      const minInterval = isSettled
        ? OrbitHarmonyStore.CREW_PREWARM_SETTLED_TTL_MS
        : OrbitHarmonyStore.SUBAGENT_TAP_DEDUPE_MS;
      if (!this.tryClaimScopedSubscribe(key, minInterval, false)) {
        continue;
      }
      managedTargets.push({ hostId: actualHost, agentId: childId, fetchRemote: true });
    }
    if (managedTargets.length > 0) {
      this.crewManagedPrewarmGen += 1;
      const crewGen = this.crewManagedPrewarmGen;
      void this.runSequentialAgentPrewarm(managedTargets, (): boolean => {
        return crewGen === this.crewManagedPrewarmGen && !this.isAppInBackground && this.bridge !== null;
      });
    }
  }

  /**
   * Subscribes once to a managed subagent or peer session and triggers an incremental stage fetch.
   * Returns the `@ObservedV2 OrbitStageSession` so views observe `session.commitRevision` directly
   * instead of re-opening timelines or copying all turns on every global revision (P1-4).
   */
  public bindScopedManagedSession(
    hostId: string,
    agentId: string,
    forceSubscribe: boolean = false
  ): OrbitStageSession | null {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (cleanHost.length === 0 || cleanAgent.length === 0) {
      return null;
    }
    const sess = this.stageStore.getOrCreateSession(cleanHost, cleanAgent);
    if (this.bridge !== null) {
      const subKey = `managed::${cleanHost}::${cleanAgent}`;
      const shouldSubscribe = this.tryClaimScopedSubscribe(
        subKey,
        OrbitHarmonyStore.SUBAGENT_TAP_DEDUPE_MS,
        forceSubscribe
      );
      if (shouldSubscribe) {
        const expectedGen = sess.generation;
        this.bridge.openAgentTimelineAsync(cleanHost, cleanAgent).then((): void => {
          if (this.bridge !== null && sess.generation === expectedGen) {
            this.stageStore.fetchIncremental(sess, this.stageTailLimit()).catch((err: Object) => {
              orbitLogWarn('OrbitStore', 'fetchIncremental failed for scoped session', err);
            });
          }
        }).catch((err: Object): void => {
          orbitLogWarn('OrbitStore', 'openAgentTimelineAsync failed for scoped session', err);
          if (this.bridge !== null && sess.generation === expectedGen) {
            this.stageStore.fetchIncremental(sess, this.stageTailLimit()).catch((fetchErr: Object) => {
              orbitLogWarn('OrbitStore', 'fetchIncremental failed for scoped session', fetchErr);
            });
          }
        });
      } else if (sess.revision === 0) {
        this.stageStore.fetchIncremental(sess, this.stageTailLimit()).catch((err: Object) => {
          orbitLogWarn('OrbitStore', 'fetchIncremental failed for scoped session', err);
        });
      }
    }
    return sess;
  }

  /**
   * Fetches provider-native subagent turns projected by Rust Core through the exact same
   * markdown / thinking / tool-coalescing pipeline as primary conversations (`provider_subagent_turns_json`).
   */
  public loadScopedProviderSubagentTurnsJson(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    fallbackPrompt: string | null = null,
    subscribe: boolean = false,
    forceSubscribe: boolean = false
  ): string {
    const cleanHost = directParentHostId.trim();
    const cleanParent = directParentAgentId.trim();
    const cleanSub = providerSubagentId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanParent.length === 0 || cleanSub.length === 0) {
      return '[]';
    }
    try {
      if (subscribe) {
        const subKey = `prov::${cleanHost}::${cleanParent}::${cleanSub}`;
        if (this.tryClaimScopedSubscribe(subKey, OrbitHarmonyStore.SUBAGENT_TAP_DEDUPE_MS, forceSubscribe)) {
          this.bridge.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub);
        }
      }
      const cleanFallback = fallbackPrompt !== null && fallbackPrompt.trim().length > 0
        ? fallbackPrompt.trim()
        : null;
      return this.bridge.providerSubagentTurnsJson(cleanHost, cleanParent, cleanSub, cleanFallback);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedProviderSubagentTurnsJson failed', err as Object);
      return '[]';
    }
  }

  public loadScopedProviderSubagentTurns(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    fallbackPrompt: string | null = null,
    subscribe: boolean = false
  ): StageTurnDto[] {
    try {
      const raw = this.loadScopedProviderSubagentTurnsJson(
        directParentHostId,
        directParentAgentId,
        providerSubagentId,
        fallbackPrompt,
        subscribe
      );
      const parsed = JSON.parse(raw) as StageTurnDto[];
      return Array.isArray(parsed) ? parsed : [];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedProviderSubagentTurns failed', err as Object);
      return [];
    }
  }

  /**
   * Fetches provider-native subagent events using the direct parent `(directParentHostId, directParentAgentId)`
   * and parses the real `Vec<ProviderSubagentEvent>` JSON array serialized by Rust N-API (P1-4).
   */
  public loadScopedProviderSubagentTimeline(
    directParentHostId: string,
    directParentAgentId: string,
    providerSubagentId: string,
    subscribe: boolean = false
  ): TimelineItemDto[] {
    const cleanHost = directParentHostId.trim();
    const cleanParent = directParentAgentId.trim();
    const cleanSub = providerSubagentId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanParent.length === 0 || cleanSub.length === 0) {
      return [];
    }
    try {
      if (subscribe) {
        this.bridge.openProviderSubagentTimeline(cleanHost, cleanParent, cleanSub);
      }
      const raw = this.bridge.providerSubagentTimelineJson(cleanHost, cleanParent, cleanSub);
      return parseProviderSubagentTimelineJson(raw);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedProviderSubagentTimeline failed', err as Object);
      return [];
    }
  }

  public steerScopedAgent(hostId: string, agentId: string, prompt: string): boolean {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    const cleanPrompt = prompt.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanPrompt.length === 0) {
      return false;
    }
    try {
      this.bridge.sendPromptWithMeta(cleanHost, cleanAgent, cleanPrompt, cleanPrompt, null);
      this.showToast('Sent steer message', false);
      const sess = this.stageStore.getSession(cleanHost, cleanAgent);
      if (sess !== null) {
        this.stageStore.fetchIncremental(sess, 24).catch((_e: Object) => {
          // Best-effort refresh
        });
      }
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'steerScopedAgent failed', err as Object);
      this.showToast((err as Error).message || 'Steer failed', true);
      return false;
    }
  }

  /**
   * Archives a single subagent on its ACTUAL host (`sub.host_id ?? rootHostId`).
   * Fail-closed (P0-4 + P1-7 + P1-13):
   * - For managed children, queues `archiveAgent` on the child's actual host and records the current
   *   `hostDetailRevision` so subsequent authoritative unarchive updates clear the optimistic local hide mark.
   * - For provider-native subagents, scopes tab removal strictly by `(directParentHost, directParentAgent, provId)`
   *   across both open and closed tab stacks so sibling parents sharing a provider ID never collide.
   */
  public archiveScopedSubagent(
    rootHostId: string,
    rootAgentId: string,
    sub: SessionSubagentEntryDto
  ): boolean {
    const cleanRootHost = rootHostId.trim();
    const cleanRootAgent = rootAgentId.trim();
    if (cleanRootHost.length === 0 || cleanRootAgent.length === 0) {
      return false;
    }
    const rootScopeKey = this.sidePanelStore.scopeKeyFor(cleanRootHost, cleanRootAgent);
    const actualChildHost = resolveSubagentActualHostId(sub, cleanRootHost);
    const directParentHost = resolveSubagentDirectParentHostId(sub, cleanRootHost);
    const directParentAgent = resolveSubagentDirectParentAgentId(sub, cleanRootAgent);

    if (sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0) {
      const childId = sub.child_agent_id.trim();
      if (this.bridge === null) {
        this.showToast('Native core unavailable; archive request failed', true);
        return false;
      }
      try {
        this.bridge.archiveAgent(actualChildHost, childId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'archiveScopedSubagent bridge call failed', err as Object);
        this.showToast((err as Error).message || 'Failed to queue subagent archive', true);
        return false;
      }
      // Only mutate local state & tabs AFTER native RPC accepts/queues the request.
      this.sidePanelStore.removeSubagentTabs(actualChildHost, childId, undefined, false);
      const managedKey = encodeSidePanelKeyTuple(['managed_archive', actualChildHost, childId]);
      this.archivedSubagentIndex.add(managedKey);
      this.archivedManagedMarkRevByKey.set(managedKey, this.fleetStore.getHostDetailRevision(actualChildHost));
      this.syncArchivedSubagentKeys();
      this.panelDataRevision += 1;
      this.reloadHostAsync(actualChildHost);
      this.triggerHapticPreset('success');
      return true;
    }

    // Provider-native subagent (local dismissal scoped strictly to its direct parent).
    const provId = (
      sub.provider_subagent_id !== undefined &&
      sub.provider_subagent_id !== null &&
      sub.provider_subagent_id.trim().length > 0
    )
      ? sub.provider_subagent_id.trim()
      : sub.id.trim();
    if (provId.length === 0) {
      return false;
    }
    this.sidePanelStore.removeSubagentTabs(
      directParentHost,
      provId,
      rootScopeKey,
      true,
      directParentHost,
      directParentAgent
    );
    this.archivedSubagentIndex.add(
      encodeSidePanelKeyTuple([
        'provider_archive',
        cleanRootHost,
        cleanRootAgent,
        directParentHost,
        directParentAgent,
        provId
      ])
    );
    this.syncArchivedSubagentKeys();
    this.panelDataRevision += 1;
    this.triggerHapticPreset('success');
    return true;
  }

  private syncArchivedSubagentKeys(): void {
    const nextKeys: string[] = [];
    this.archivedSubagentIndex.forEach((k: string): void => {
      nextKeys.push(k);
    });
    this.archivedSubagentKeys = nextKeys;
  }

  public archiveSettledSubagentsForSession(
    rootHostId: string,
    rootAgentId: string,
    subagents: SessionSubagentEntryDto[]
  ): OrbitSubagentBatchArchiveOutcome {
    let queuedCount = 0;
    let dismissedCount = 0;
    let failedCount = 0;
    for (let i = 0; i < subagents.length; i++) {
      const sub = subagents[i];
      if (!isSubagentSettledStatus(sub.status)) {
        continue;
      }
      const isManaged = sub.child_agent_id !== null && sub.child_agent_id.trim().length > 0;
      if (this.archiveScopedSubagent(rootHostId, rootAgentId, sub)) {
        if (isManaged) {
          queuedCount += 1;
        } else {
          dismissedCount += 1;
        }
      } else {
        failedCount += 1;
      }
    }
    const acceptedTotal = queuedCount + dismissedCount;
    if (failedCount > 0 && acceptedTotal > 0) {
      this.showToast(`Accepted ${acceptedTotal}, ${failedCount} failed — tap to retry`, true);
    } else if (failedCount > 0) {
      this.showToast(`Failed to archive ${failedCount} subagent${failedCount === 1 ? '' : 's'}`, true);
    } else if (queuedCount > 0 && dismissedCount > 0) {
      this.showToast(`Archive requested (${queuedCount}) · dismissed (${dismissedCount})`, false);
    } else if (queuedCount > 0) {
      this.showToast(`Archive requested for ${queuedCount} subagent${queuedCount === 1 ? '' : 's'}`, false);
    } else if (dismissedCount > 0) {
      this.showToast(`Dismissed ${dismissedCount} finished subagent${dismissedCount === 1 ? '' : 's'}`, false);
    }
    return {
      archivedCount: acceptedTotal,
      queuedCount: queuedCount,
      dismissedCount: dismissedCount,
      failedCount: failedCount
    };
  }

  // --- Scoped Automations Helpers (Full Parity for All 5 Automation Kinds — P1-8) ---

  public async loadScopedAutomations(
    hostId: string,
    refreshHostDetail: boolean = false
  ): Promise<OrbitScopedAutomationsData> {
    const cleanHost = hostId.trim();
    const empty: OrbitScopedAutomationsData = {
      schedules: [],
      timers: [],
      goals: [],
      monitors: [],
      workflows: []
    };
    if (this.bridge === null || cleanHost.length === 0) {
      return empty;
    }
    try {
      const bridgeRef = this.bridge;
      const existingDetail = this.getScopedHostDetail(cleanHost);
      if (refreshHostDetail) {
        try {
          bridgeRef.refreshHost(cleanHost);
        } catch (err) {
          orbitLogWarn('OrbitStore', 'loadScopedAutomations refreshHost failed', err as Object);
        }
        this.reloadHostAsync(cleanHost, false);
      } else if (existingDetail === null) {
        this.ensureScopedHostDetailAsync(cleanHost);
      }
      const settled: (string | null)[] = await Promise.all<string | null>([
        this.settleAutomationJson(
          bridgeRef.listConditionalTimersJson(cleanHost, null, true),
          'scoped.listConditionalTimersJson'
        ),
        this.settleAutomationJson(
          bridgeRef.listGoalRunsJson(cleanHost, null),
          'scoped.listGoalRunsJson'
        ),
        this.settleAutomationJson(
          bridgeRef.listMonitorWatchesJson(cleanHost, null),
          'scoped.listMonitorWatchesJson'
        ),
        this.settleAutomationJson(
          bridgeRef.listWorkflowRunsJson(cleanHost, true),
          'scoped.listWorkflowRunsJson'
        )
      ]);
      const detail = this.getScopedHostDetail(cleanHost) ?? existingDetail;
      return {
        schedules: detail !== null && detail.schedules !== undefined ? detail.schedules : [],
        timers: settled[0] !== null
          ? (JSON.parse(settled[0]) as ConditionalTimerRecordDto[])
          : (detail !== null && detail.conditional_timers !== undefined ? detail.conditional_timers : []),
        goals: settled[1] !== null
          ? (JSON.parse(settled[1]) as GoalRunRecordDto[])
          : (detail !== null && detail.goal_runs !== undefined ? detail.goal_runs : []),
        monitors: settled[2] !== null
          ? (JSON.parse(settled[2]) as MonitorWatchRecordDto[])
          : (detail !== null && detail.monitor_watches !== undefined ? detail.monitor_watches : []),
        workflows: settled[3] !== null
          ? (JSON.parse(settled[3]) as WorkflowRunRecordDto[])
          : (detail !== null && detail.workflow_runs !== undefined ? detail.workflow_runs : [])
      };
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedAutomations failed', err as Object);
      return empty;
    }
  }

  public createScopedSchedule(
    hostId: string,
    cwd: string,
    name: string,
    cronExpr: string,
    prompt: string,
    useWorktree: boolean
  ): boolean {
    const cleanHost = hostId.trim();
    const cleanName = name.trim();
    const cleanCron = cronExpr.trim();
    const cleanPrompt = prompt.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanName.length === 0 || cleanCron.length === 0 || cleanPrompt.length === 0) {
      this.showToastResource($r('app.string.automations_toast_schedule_required'), true);
      return false;
    }
    const modelSnap = this.resolveModelSnapshotForScope(cleanHost, null);
    const payload: CreateSchedulePayloadDto = {
      host_id: cleanHost,
      name: cleanName,
      cron_expr: cleanCron,
      prompt: cleanPrompt,
      cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
      provider: modelSnap[0],
      model: modelSnap[1],
      effort: null,
      mode: this.resolveInheritedNonPlanMode(),
      worktree: useWorktree,
      archive_on_finish: true,
      max_runs: null
    };
    try {
      this.bridge.createScheduleJson(JSON.stringify(payload));
      this.bridge.refreshHost(cleanHost);
      this.reloadHostAsync(cleanHost);
      this.showToastResource($r('app.string.automations_toast_schedule_created', cleanName), false);
      this.triggerHapticPreset('success');
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createScopedSchedule failed', err as Object);
      this.showToast((err as Error).message || 'Failed to create schedule', true);
      return false;
    }
  }

  public pauseScopedSchedule(hostId: string, scheduleId: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.pauseSchedule(cleanHost, scheduleId);
      this.reloadHostAsync(cleanHost);
      this.showToastResource($r('app.string.automations_toast_schedule_paused'), false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to pause schedule', true);
    }
  }

  public resumeScopedSchedule(hostId: string, scheduleId: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.resumeSchedule(cleanHost, scheduleId);
      this.reloadHostAsync(cleanHost);
      this.showToastResource($r('app.string.automations_toast_schedule_resumed'), false);
      this.triggerHapticPreset('selection');
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to resume schedule', true);
    }
  }

  public runScopedScheduleOnce(hostId: string, scheduleId: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.runScheduleOnce(cleanHost, scheduleId);
      this.showToastResource($r('app.string.automations_toast_schedule_triggered'), false);
      this.triggerHapticPreset('action');
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to trigger schedule', true);
    }
  }

  public deleteScopedSchedule(hostId: string, scheduleId: string): void {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return;
    }
    try {
      this.bridge.deleteSchedule(cleanHost, scheduleId);
      this.reloadHostAsync(cleanHost);
      this.showToastResource($r('app.string.automations_toast_schedule_deleted'), false);
      this.triggerHapticPreset('warning');
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to delete schedule', true);
    }
  }

  public loadScopedScheduleRuns(
    hostId: string,
    scheduleId: string,
    fetchRemote: boolean = true
  ): ScheduleRunRecordDto[] {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || scheduleId.length === 0) {
      return [];
    }
    try {
      if (fetchRemote) {
        this.bridge.fetchScheduleRuns(cleanHost, scheduleId, 10);
      }
      const raw = this.bridge.scheduleRunsJson(cleanHost, scheduleId);
      return JSON.parse(raw) as ScheduleRunRecordDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'loadScopedScheduleRuns failed', err as Object);
      return [];
    }
  }

  public async createScopedConditionalTimer(
    hostId: string,
    agentId: string | null,
    durationSeconds: number,
    prompt: string,
    conditionKind: string
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const cleanPrompt = prompt.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanPrompt.length === 0) {
      this.showToastResource($r('app.string.automations_toast_timer_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_timer::${cleanAgent}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const condObj: TimerConditionDto = { kind: conditionKind };
      await this.bridge.createTimerJson(
        cleanHost,
        cleanAgent,
        Math.max(10, Math.round(durationSeconds)),
        cleanPrompt,
        JSON.stringify(condObj)
      );
      this.showToastResource($r('app.string.automations_toast_timer_armed'), false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to arm timer', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async cancelScopedConditionalTimer(hostId: string, timerId: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || timerId.length === 0) {
      return false;
    }
    try {
      await this.bridge.cancelConditionalTimerJson(cleanHost, timerId);
      this.showToastResource($r('app.string.automations_toast_timer_canceled'), false);
      this.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to cancel timer', true);
      return false;
    }
  }

  public async fireScopedConditionalTimerNow(hostId: string, timerId: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || timerId.length === 0) {
      return false;
    }
    try {
      await this.bridge.fireConditionalTimerNowJson(cleanHost, timerId);
      this.showToastResource($r('app.string.automations_toast_timer_fired'), false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to fire timer', true);
      return false;
    }
  }

  public async startScopedGoalRun(
    hostId: string,
    agentId: string | null,
    objective: string,
    verifyCmd: string | null,
    maxIterations: number
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const cleanObj = objective.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0 || cleanObj.length === 0) {
      this.showToastResource($r('app.string.automations_toast_goal_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_goal::${cleanAgent}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const req: StartGoalRunRequestDto = {
        host_id: cleanHost,
        agent_id: cleanAgent,
        objective: cleanObj,
        criteria: [],
        verify_command: verifyCmd !== null && verifyCmd.trim().length > 0 ? verifyCmd.trim() : null,
        max_iterations: Math.max(1, maxIterations),
        max_duration_secs: 7200
      };
      await this.bridge.startGoalJson(JSON.stringify(req));
      this.showToastResource($r('app.string.automations_toast_goal_started'), false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to start goal', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async controlScopedGoalRun(hostId: string, goalId: string, action: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || goalId.length === 0) {
      return false;
    }
    const opKey = `${cleanHost}::scoped_goal_ctrl::${goalId}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const req: ControlGoalRunRequestDto = {
        host_id: cleanHost,
        goal_id: goalId,
        action: action
      };
      await this.bridge.controlGoalRunJson(JSON.stringify(req));
      const labelRes: Resource = action === 'pause'
        ? $r('app.string.automations_toast_goal_paused')
        : (action === 'resume'
          ? $r('app.string.automations_toast_goal_resumed')
          : (action === 'cancel'
            ? $r('app.string.automations_toast_goal_stopped')
            : $r('app.string.automations_toast_goal_verifying')));
      this.showToastResource(labelRes, false);
      this.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to update goal', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async createScopedMonitorWatch(
    hostId: string,
    agentId: string | null,
    name: string,
    kind: string,
    target: string,
    pattern: string | null
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId !== null ? agentId.trim() : '';
    const cleanName = name.trim();
    const cleanTarget = target.trim();
    if (
      this.bridge === null ||
      cleanHost.length === 0 ||
      cleanAgent.length === 0 ||
      cleanName.length === 0 ||
      cleanTarget.length === 0
    ) {
      this.showToastResource($r('app.string.automations_toast_monitor_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_monitor::${cleanAgent}::${cleanName}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const req: StartMonitorWatchRequestDto = {
        host_id: cleanHost,
        agent_id: cleanAgent,
        name: cleanName,
        kind: kind === 'http_health'
          ? { kind: 'http_health', url: cleanTarget }
          : (kind === 'log_file_tail'
            ? { kind: 'log_file_tail', path: cleanTarget, pattern: pattern }
            : { kind: 'command_stream', command: cleanTarget, pattern: pattern }),
        expires_in_secs: 3600
      };
      await this.bridge.createMonitorJson(JSON.stringify(req));
      this.showToastResource($r('app.string.automations_toast_monitor_started'), false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to start monitor', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async stopScopedMonitorWatch(hostId: string, monitorId: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || monitorId.length === 0) {
      return false;
    }
    try {
      const req: StopMonitorWatchRequestDto = {
        host_id: cleanHost,
        monitor_id: monitorId
      };
      await this.bridge.stopMonitorWatchJson(JSON.stringify(req));
      this.showToastResource($r('app.string.automations_toast_monitor_stopped'), false);
      this.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to stop monitor', true);
      return false;
    }
  }

  public async startScopedDagWorkflow(
    hostId: string,
    cwd: string,
    name: string,
    stepPrompt: string
  ): Promise<boolean> {
    const cleanHost = hostId.trim();
    const cleanName = name.trim();
    const cleanPrompt = stepPrompt.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanName.length === 0 || cleanPrompt.length === 0) {
      this.showToastResource($r('app.string.automations_toast_workflow_required'), true);
      return false;
    }
    const opKey = `${cleanHost}::scoped_workflow::${cleanName}`;
    if (this.inFlightAutomationOps.has(opKey)) {
      return false;
    }
    this.inFlightAutomationOps.add(opKey);
    try {
      const modelSnap = this.resolveModelSnapshotForScope(cleanHost, null);
      const step: DagStepSpecDto = {
        step_id: 'step_1',
        name: cleanName,
        prompt: cleanPrompt,
        depends_on: []
      };
      const req: StartDagWorkflowRequestDto = {
        host_id: cleanHost,
        name: cleanName,
        cwd: nonBlankPath(cwd).length > 0 ? nonBlankPath(cwd) : '~',
        steps: [step],
        default_provider: modelSnap[0],
        default_mode: this.resolveInheritedNonPlanMode(),
        max_concurrency: 2
      };
      await this.bridge.startWorkflowJson(JSON.stringify(req));
      this.showToastResource($r('app.string.automations_toast_workflow_started'), false);
      this.triggerHapticPreset('action');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to start workflow', true);
      return false;
    } finally {
      this.inFlightAutomationOps.delete(opKey);
    }
  }

  public async cancelScopedWorkflowRun(hostId: string, runId: string): Promise<boolean> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || runId.length === 0) {
      return false;
    }
    try {
      const req: CancelWorkflowRunRequestDto = {
        host_id: cleanHost,
        run_id: runId
      };
      await this.bridge.cancelWorkflowRunJson(JSON.stringify(req));
      this.showToastResource($r('app.string.automations_toast_workflow_canceled'), false);
      this.triggerHapticPreset('warning');
      return true;
    } catch (err) {
      this.showToast((err as Error).message || 'Failed to cancel workflow', true);
      return false;
    }
  }

  // --- Store-backed Automations In-Flight Submission Locks (R3-P1-10) ---

  public automationSubmitLockKey(
    scopeKey: string,
    tabId: string,
    hostId: string,
    agentId: string | null,
    cwd: string | null,
    formKind: string
  ): string {
    return encodeSidePanelKeyTuple([
      'auto_submit',
      scopeKey.trim(),
      tabId.trim(),
      hostId.trim(),
      agentId !== null ? agentId.trim() : '',
      nonBlankPath(cwd),
      formKind.trim()
    ]);
  }

  public isAutomationFormSubmitting(lockKey: string): boolean {
    return lockKey.length > 0 && this.automationSubmitTokenByKey.has(lockKey);
  }

  public acquireAutomationSubmitToken(lockKey: string): number {
    if (lockKey.length === 0 || this.automationSubmitTokenByKey.has(lockKey)) {
      return 0;
    }
    this.automationSubmitSeq += 1;
    const token = this.automationSubmitSeq;
    this.automationSubmitTokenByKey.set(lockKey, token);
    this.automationSubmitRevision += 1;
    return token;
  }

  public releaseAutomationSubmitToken(lockKey: string, token: number): boolean {
    if (lockKey.length === 0 || token <= 0) {
      return false;
    }
    if (this.automationSubmitTokenByKey.get(lockKey) !== token) {
      return false;
    }
    this.automationSubmitTokenByKey.delete(lockKey);
    this.automationSubmitRevision += 1;
    return true;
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
    const clean = key.trim();
    if (clean.length === 0) {
      return;
    }
    if (running) {
      if (!this.activeScopedRunningKeys.has(clean)) {
        this.activeScopedRunningKeys.add(clean);
        this.syncLiveClockState();
      }
    } else if (this.activeScopedRunningKeys.delete(clean)) {
      this.syncLiveClockState();
    }
  }

  private hasVisibleScopedRunningSession(): boolean {
    if (this.activeScopedRunningKeys.size > 0) {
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

  private ensureLiveClockMinuteTimer(nowMs: number): void {
    if (this.isAppInBackground || this.liveClockMinTimerId !== -1) {
      return;
    }
    const delayMs = Math.max(1000, 60000 - (nowMs % 60000) + 50);
    this.liveClockMinTimerId = setTimeout((): void => {
      this.liveClockMinTimerId = -1;
      const tickMs = Date.now();
      const tickMin = Math.floor(tickMs / 60000);
      if (this.liveClockMin !== tickMin) {
        this.liveClockMin = tickMin;
      }
      if (!this.isAppInBackground) {
        this.ensureLiveClockMinuteTimer(tickMs);
      }
    }, delayMs);
  }

  private stopLiveClockMinuteTimer(): void {
    if (this.liveClockMinTimerId !== -1) {
      clearTimeout(this.liveClockMinTimerId);
      this.liveClockMinTimerId = -1;
    }
  }

  public syncLiveClockState(): void {
    const nowMs = Date.now();
    const nowSec = Math.floor(nowMs / 1000);
    const nowMin = Math.floor(nowSec / 60);
    if (this.liveClockMin !== nowMin) {
      this.liveClockMin = nowMin;
    }
    if (this.isAppInBackground) {
      this.stopLiveClock();
      this.stopLiveClockMinuteTimer();
      return;
    }
    this.ensureLiveClockMinuteTimer(nowMs);
    const shouldTick =
      this.isActiveAgentRunning() ||
      this.isActiveAgentAwaitingPermission() ||
      this.hasVisibleScopedRunningSession() ||
      this.hasActiveRunningGoal();
    if (shouldTick) {
      this.liveClockSec = nowSec;
      if (this.liveClockTimerId === -1) {
        this.liveClockTimerId = setInterval(() => {
          const tickSec = Math.floor(Date.now() / 1000);
          this.liveClockSec = tickSec;
          const tickMin = Math.floor(tickSec / 60);
          if (this.liveClockMin !== tickMin) {
            this.liveClockMin = tickMin;
          }
        }, 1000);
      }
    } else {
      this.stopLiveClock();
    }
  }

  private stopLiveClock(): void {
    if (this.liveClockTimerId !== -1) {
      clearInterval(this.liveClockTimerId);
      this.liveClockTimerId = -1;
    }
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
    const composed = this.composePromptViaCore(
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
      message_id: stableMsgId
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

  // --- PR-6 Settings & Tier-2 Extensions Scoped Actions (Zero Global Toast Side-Effects) ---

  public exportHostPairingUriScoped(hostId: string): OrbitScopedActionOutcome<string> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const uri = this.bridge.exportHostPairingUri(cleanHost).trim();
      if (uri.length === 0) {
        return { ok: false, data: null, errorDetail: 'Pairing URI is empty' };
      }
      return { ok: true, data: uri, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to export pairing URI'
      };
    }
  }

  public applyRelayToFleetScoped(rawRelayUrl: string): OrbitScopedActionOutcome<number> {
    if (this.bridge === null) {
      return { ok: false, data: null, errorDetail: 'Native core unavailable' };
    }
    try {
      const count = this.bridge.applyRelayToFleet(rawRelayUrl.trim());
      this.reloadFleet();
      return { ok: true, data: count, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to apply relay across fleet'
      };
    }
  }

  public async getUsageInsightsScoped(
    hostId: string,
    days: number
  ): Promise<OrbitScopedActionOutcome<UsageInsightsSnapshotDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.getUsageInsightsJson(cleanHost, days);
      const parsed = JSON.parse(raw) as UsageInsightsSnapshotDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load usage insights'
      };
    }
  }

  public async listExternalMcpServersScoped(
    hostId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<ExternalMcpServerRecordDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const exactCwd = cwd !== undefined && cwd !== null && cwd.trim().length > 0 ? cwd : null;
      const raw = await this.bridge.listExternalMcpServersJson(cleanHost, exactCwd);
      const parsed = JSON.parse(raw) as ExternalMcpServerRecordDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load MCP servers'
      };
    }
  }

  public async toggleExternalMcpServerScoped(
    hostId: string,
    serverId: string,
    enabled: boolean,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanServer = serverId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanServer.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid MCP server parameters' };
    }
    try {
      const exactCwd = cwd !== undefined && cwd !== null && cwd.trim().length > 0 ? cwd : null;
      await this.bridge.toggleExternalMcpServerJson(cleanHost, cleanServer, enabled, exactCwd);
      return { ok: true, data: enabled, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to toggle MCP server'
      };
    }
  }

  public async listManagedSkillsScoped(
    hostId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<ManagedSkillRecordDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const exactCwd = cwd !== undefined && cwd !== null && cwd.trim().length > 0 ? cwd : null;
      const raw = await this.bridge.listManagedSkillsJson(cleanHost, exactCwd);
      const parsed = JSON.parse(raw) as ManagedSkillRecordDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load skills'
      };
    }
  }

  public async listProjectMemoriesScoped(
    hostId: string,
    cwd: string,
    limit: number = 100
  ): Promise<OrbitScopedActionOutcome<ProjectMemoryItemDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cwd.trim().length === 0) {
      return { ok: false, data: null, errorDetail: 'Host or project directory unavailable' };
    }
    try {
      const raw = await this.bridge.listProjectMemoriesJson(cleanHost, cwd, limit);
      const parsed = JSON.parse(raw) as ProjectMemoryItemDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load project memories'
      };
    }
  }

  public async confirmProjectMemoryScoped(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanId = memoryId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanId.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid memory parameters' };
    }
    try {
      const exactCwd = cwd !== undefined && cwd !== null && cwd.trim().length > 0 ? cwd : null;
      await this.bridge.confirmProjectMemoryJson(cleanHost, cleanId, exactCwd);
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to confirm project memory'
      };
    }
  }

  public async deleteProjectMemoryScoped(
    hostId: string,
    memoryId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanId = memoryId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanId.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid memory parameters' };
    }
    try {
      const exactCwd = cwd !== undefined && cwd !== null && cwd.trim().length > 0 ? cwd : null;
      await this.bridge.deleteProjectMemoryJson(cleanHost, cleanId, exactCwd);
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to delete project memory'
      };
    }
  }

  public async listPluginsScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<InstalledPluginDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.listPluginsJson(cleanHost);
      const parsed = JSON.parse(raw) as InstalledPluginDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load plugins'
      };
    }
  }

  public async setPluginEnabledScoped(
    hostId: string,
    pluginId: string,
    enabled: boolean
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanPlugin = pluginId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanPlugin.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid plugin parameters' };
    }
    try {
      await this.bridge.setPluginEnabledJson(cleanHost, cleanPlugin, enabled);
      return { ok: true, data: enabled, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to update plugin state'
      };
    }
  }

  public async getSandboxConfigScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<SandboxPolicyDto | null>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.getSandboxConfigJson(cleanHost);
      const parsed = raw.trim() === 'null' ? null : (JSON.parse(raw) as SandboxPolicyDto | null);
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load sandbox config'
      };
    }
  }

  public async getGuardianConfigScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<GuardianPolicyConfigDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.getGuardianConfigJson(cleanHost);
      const parsed = JSON.parse(raw) as GuardianPolicyConfigDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load Guardian policy'
      };
    }
  }

  public async updateGuardianConfigScoped(
    hostId: string,
    config: GuardianPolicyConfigDto
  ): Promise<OrbitScopedActionOutcome<GuardianPolicyConfigDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.updateGuardianConfigJson(cleanHost, JSON.stringify(config));
      const parsed = JSON.parse(raw) as GuardianPolicyConfigDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to save Guardian policy'
      };
    }
  }

  public async listPermissionRulesScoped(
    hostId: string,
    projectCwd?: string | null
  ): Promise<OrbitScopedActionOutcome<PermissionRuleRecordDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const cleanCwd =
        projectCwd !== undefined && projectCwd !== null && projectCwd.trim().length > 0
          ? projectCwd.trim()
          : null;
      const raw = await this.bridge.listPermissionRulesJson(cleanHost, cleanCwd);
      const parsed = JSON.parse(raw) as PermissionRuleRecordDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load permission rules'
      };
    }
  }

  public async upsertPermissionRuleScoped(
    hostId: string,
    input: UpsertPermissionRuleInputDto
  ): Promise<OrbitScopedActionOutcome<PermissionRuleRecordDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.upsertPermissionRuleJson(cleanHost, JSON.stringify(input));
      const parsed = JSON.parse(raw) as PermissionRuleRecordDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to save permission rule'
      };
    }
  }

  public async deletePermissionRuleScoped(
    hostId: string,
    ruleId: string
  ): Promise<OrbitScopedActionOutcome<boolean>> {
    const cleanHost = hostId.trim();
    const cleanRule = ruleId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanRule.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid permission rule parameters' };
    }
    try {
      await this.bridge.deletePermissionRuleJson(cleanHost, cleanRule);
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to delete permission rule'
      };
    }
  }

  public listAcpAgentsScoped(hostId: string): OrbitScopedActionOutcome<AcpAgentAvailabilityDto[]> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = this.bridge.listAcpAgentsJson(cleanHost);
      const parsed = JSON.parse(raw) as AcpAgentAvailabilityDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to list ACP agents'
      };
    }
  }

  public refreshAcpAgentsScoped(hostId: string): OrbitScopedActionOutcome<boolean> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      this.bridge.refreshAcpAgents(cleanHost);
      return { ok: true, data: true, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to refresh ACP agents'
      };
    }
  }

  public async refreshAcpRegistryScoped(
    hostId: string,
    registryUrl?: string | null
  ): Promise<OrbitScopedActionOutcome<AcpAgentAvailabilityDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.refreshAcpRegistryJson(cleanHost, registryUrl ?? null);
      const parsed = JSON.parse(raw) as AcpAgentAvailabilityDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to refresh ACP registry'
      };
    }
  }

  public async testAcpAgentScoped(
    hostId: string,
    agentId: string,
    cwd?: string | null
  ): Promise<OrbitScopedActionOutcome<AcpAgentTestResultDto>> {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid ACP agent parameters' };
    }
    try {
      const raw = await this.bridge.testAcpAgentJson(cleanHost, cleanAgent, cwd ?? null);
      const parsed = JSON.parse(raw) as AcpAgentTestResultDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'ACP agent test failed'
      };
    }
  }

  public async upsertCustomAcpAgentScoped(
    hostId: string,
    spec: AcpAgentSpecDto
  ): Promise<OrbitScopedActionOutcome<AcpAgentAvailabilityDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.upsertCustomAcpAgentJson(cleanHost, JSON.stringify(spec));
      const parsed = JSON.parse(raw) as AcpAgentAvailabilityDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to save custom ACP agent'
      };
    }
  }

  public async deleteCustomAcpAgentScoped(
    hostId: string,
    agentId: string
  ): Promise<OrbitScopedActionOutcome<AcpAgentAvailabilityDto[]>> {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    if (this.bridge === null || cleanHost.length === 0 || cleanAgent.length === 0) {
      return { ok: false, data: null, errorDetail: 'Invalid ACP agent parameters' };
    }
    try {
      const raw = await this.bridge.deleteCustomAcpAgentJson(cleanHost, cleanAgent);
      const parsed = JSON.parse(raw) as AcpAgentAvailabilityDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to delete custom ACP agent'
      };
    }
  }

  public async listCliHarnessesScoped(
    hostId: string,
    includeAcp: boolean = true
  ): Promise<OrbitScopedActionOutcome<CliHarnessStatusDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.listCliHarnessesJson(cleanHost, includeAcp);
      const parsed = JSON.parse(raw) as CliHarnessStatusDto[];
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to inspect CLI harnesses'
      };
    }
  }

  public async updateCliHarnessesScoped(
    hostId: string,
    harnessIds: string[],
    includeAcp: boolean,
    refreshModels: boolean
  ): Promise<OrbitScopedActionOutcome<CliHarnessUpdateReportDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.updateCliHarnessesJson(
        cleanHost,
        JSON.stringify(harnessIds),
        includeAcp,
        refreshModels
      );
      const parsed = JSON.parse(raw) as CliHarnessUpdateReportDto;
      await this.fleetStore.reloadHostAsync(cleanHost).catch((_e: Object): void => {});
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to update CLI harnesses'
      };
    }
  }

  public async refreshProviderModelsNowScoped(
    hostId: string,
    forceRefresh: boolean = true
  ): Promise<OrbitScopedActionOutcome<ProviderModelCatalogDto[]>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.refreshProviderModelsNowJson(cleanHost, forceRefresh);
      const parsed = JSON.parse(raw) as ProviderModelCatalogDto[];
      await this.fleetStore.reloadHostAsync(cleanHost).catch((_e: Object): void => {});
      return { ok: true, data: Array.isArray(parsed) ? parsed : [], errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to refresh provider models'
      };
    }
  }

  public async getTaskRoutingSnapshotScoped(
    hostId: string
  ): Promise<OrbitScopedActionOutcome<TaskRoutingPolicySnapshotDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.getTaskRoutingPolicyJson(cleanHost);
      const parsed = JSON.parse(raw) as TaskRoutingPolicySnapshotDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to load task routing policy'
      };
    }
  }

  public async refreshRecommendedTaskRoutingScoped(
    hostId: string,
    sourceUrl?: string | null,
    resetCustomOverrides: boolean = false
  ): Promise<OrbitScopedActionOutcome<TaskRoutingPolicySnapshotDto>> {
    const cleanHost = hostId.trim();
    if (this.bridge === null || cleanHost.length === 0) {
      return { ok: false, data: null, errorDetail: 'Host unavailable' };
    }
    try {
      const raw = await this.bridge.refreshRecommendedTaskRoutingJson(
        cleanHost,
        sourceUrl ?? null,
        resetCustomOverrides
      );
      const parsed = JSON.parse(raw) as TaskRoutingPolicySnapshotDto;
      return { ok: true, data: parsed, errorDetail: '' };
    } catch (err) {
      return {
        ok: false,
        data: null,
        errorDetail: (err as Error).message || 'Failed to pull recommended task routing'
      };
    }
  }
}
