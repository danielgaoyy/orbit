import { common } from '@kit.AbilityKit';
import { UIContext } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import {
  AgentCardDto,
  AgentStageDeltaDto,
  AskSideQuestionRequestDto,
  BriefingDecisionDto,
  CancelWorkflowRunRequestDto,
  ClientProjectDto,
  CloudSyncResultDto,
  CloudSyncStatusDto,
  ComposePromptRequestDto,
  ComposedPromptDto,
  ComposerAttachmentItem,
  ComposerContextInputDto,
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
  DagStepSpecDto,
  DeleteWorkspaceEntryRequestDto,
  DiffFileDto,
  DiffLineDto,
  ExportOptionsDto,
  ExportedTranscriptDto,
  FleetOverviewDto,
  FleetSidebarDto,
  ForkAgentRequestDto,
  ForkAgentResultDto,
  GitCommitResultDto,
  GitConflictEntryDto,
  GitCreatePrResultDto,
  GitGeneratedCommitMessageDto,
  GitPrStatusDto,
  GitRebaseStatusDto,
  GitReviewDto,
  GitStashEntryDto,
  GitStatusSnapshotDto,
  GithubDeviceFlowPollDto,
  GithubDeviceFlowStartDto,
  GoalRunRecordDto,
  HostCardDto,
  HostDetailDto,
  InlineMentionRegistration,
  LaunchpadProjectDto,
  MentionCandidateDto,
  MentionRankRequestDto,
  ModelOptionDto,
  ModelSelectionRequestDto,
  MonitorWatchRecordDto,
  OrbitMeshPeerRow,
  PendingPlanApprovalDto,
  PendingPermissionSummaryDto,
  PermissionBatchItemDto,
  PersonalAgentActivityEntryDto,
  PersonalAgentBriefingDto,
  PersonalRouterConfigDto,
  PromptBadgeDto,
  ProviderModelCatalogDto,
  ProviderModelSpecDto,
  ProviderSubagentTimelineDto,
  PushPreferencesDto,
  QueuedPromptDto,
  QueuedPromptItem,
  QuotedDiffSnippet,
  RegisterPushDeviceRequestDto,
  RenameWorkspaceEntryRequestDto,
  RenderDiagramRequestDto,
  RenderDiagramViewDto,
  ResolvedModelSelectionDto,
  RewindAgentResultDto,
  RewindPreviewDto,
  RouterHostCapabilitiesDto,
  RouterRecommendationDto,
  RouterStatusSnapshotDto,
  ScheduleRunRecordDto,
  ScheduleSpecDto,
  SearchMessagesRequestDto,
  SearchMessagesResponseDto,
  SendPromptWithBehaviorRequestDto,
  SessionPlanStepDto,
  SessionSubagentEntryDto,
  SessionUsageDto,
  SlashCommandDto,
  SpawnWorkspacePeerRequestDto,
  StagedAttachmentDto,
  StartDagWorkflowRequestDto,
  StartGoalRunRequestDto,
  StartMonitorWatchRequestDto,
  StopMonitorWatchRequestDto,
  TerminalRowDto,
  TerminalScreenDto,
  ThreadPrefSeedDto,
  TimelineItemDto,
  TimerConditionDto,
  ToolStepDescriptorDto,
  UpdateAgentRequestDto,
  UpdateGoalRunRequestDto,
  WorkflowRunRecordDto,
  WorkspaceBoardSnapshotDto,
  WorkspaceDto,
  WorkspaceEventRecordDto,
  WorkspaceFileViewDto,
  WriteWorkspaceFileRequestDto,
  basenameOfPath,
  cwdPathsEquivalent,
  formatEffortLabel,
  formatModeLabel,
  normalizeModeSlug
} from './OrbitTypes';
import {
  LIGHT_PALETTE,
  OrbitThemePalette,
  OrbitTokens,
  resolveOrbitPalette
} from '../theme/OrbitTokens';
import { OrbitDiagramSvgCache } from '../components/stage/DiagramSvgCache';
import {
  buildDiagramLightboxHtml,
  buildMathLightboxHtml
} from '../components/stage/OrbitWebviewHost';
import {
  ActiveTurnSendBehavior,
  ServerQueueItemSyncState,
  buildCrossDeviceUniqueQueueId,
  generateRandomHexNonce,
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
import { OrbitCoreBridge } from './OrbitCoreBridge';
import { OrbitVoiceInputController } from './OrbitVoiceInput';
import { orbitLogInfo, orbitLogWarn } from './OrbitLogger';
import { OrbitPreferencesStore } from './OrbitPreferences';
import { OrbitPerfProbe } from './OrbitPerfProbe';
import {
  OrbitEventFlushHandler,
  OrbitEventFrameScheduler
} from './OrbitEventFrameScheduler';
import {
  orbitApplySystemBarTheme,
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
  OrbitTimelineItemModel
} from './viewmodels/OrbitStageModels';
import { OrbitFleetStore } from './stores/OrbitFleetStore';
import { OrbitPersonalAgentStore } from './stores/OrbitPersonalAgentStore';
import {
  OrbitComposerStore,
  OrbitComposerToastSink,
  composerDraftScopeKey
} from './stores/OrbitComposerStore';
import {
  checkHarmonyNotificationEnabled,
  publishOrbitDeepLinkNotification,
  readAuthorizedClipboardImagePngAsync,
  readAuthorizedClipboardText,
  readUriBytesAsync,
  registerHarmonyPushToken,
  requestHarmonyNotificationPermission,
  scanPairingQrCode,
  triggerNativeHaptic,
  unlinkTempClipboardPreview,
  writeClipboardText
} from './OrbitDeviceBridge';

const EMPTY_STAGE_TURNS: OrbitStageTurnModel[] = [];
const EMPTY_TIMELINE_MODELS: OrbitTimelineItemModel[] = [];
const EMPTY_DIFF_FILES: DiffFileDto[] = [];
const EMPTY_PLAN_STEPS: SessionPlanStepDto[] = [];
const EMPTY_SUBAGENTS: SessionSubagentEntryDto[] = [];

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
}

interface SideQuestionEnvelopeDto {
  kind?: string;
  request_id?: string;
  Delta?: SideQuestionDeltaBody;
  Done?: SideQuestionDoneBody;
  text_delta?: string;
  full_text?: string;
  error?: string | null;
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
    return !this.owner.isNewSessionDraft &&
      this.owner.fleetStore.selectedHostId === hostId &&
      this.owner.selectedAgentId === agentId &&
      hostId.length > 0 &&
      agentId.length > 0;
  }

  isGitScopeVisible(hostId: string, cwd: string): boolean {
    if (!this.owner.showGitDiffSheet && !this.owner.showInlineDiffInspector) {
      return false;
    }
    if (this.owner.fleetStore.selectedHostId !== hostId || hostId.length === 0) {
      return false;
    }
    return cwd.length === 0 || cwdPathsEquivalent(cwd, this.owner.activeCwd);
  }

  isTerminalScopeVisible(hostId: string, slot: number): boolean {
    if (!this.owner.showPtySheet || this.owner.fleetStore.selectedHostId !== hostId || hostId.length === 0) {
      return false;
    }
    const detail = this.owner.fleetStore.currentHostDetail;
    const activeSlot = detail !== null && detail.active_terminal_slot > 0
      ? detail.active_terminal_slot
      : 1;
    return slot === activeSlot;
  }

  onFleetDirty(): void {
    this.owner.handleSchedulerFleetDirty();
  }

  onBriefingDirty(): void {
    this.owner.personalAgentStore.refreshBriefing(false);
  }

  onSelectedHostDirty(hostId: string): void {
    this.owner.handleSchedulerSelectedHostDirty(hostId);
  }

  onBackgroundHostDirty(_hostId: string): void {
    this.owner.handleSchedulerBackgroundHostDirty();
  }

  onVisibleTimelineDirty(hostId: string, agentId: string): void {
    this.owner.handleSchedulerVisibleTimelineDirty(hostId, agentId);
  }

  onBackgroundTimelineDirty(hostId: string, agentId: string): void {
    this.owner.fleetStore.markConversationDirty(hostId, agentId);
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

  onResync(): void {
    this.owner.handleSchedulerResync();
  }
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

@ObservedV2
export class OrbitHarmonyStore {
  private static instance: OrbitHarmonyStore | null = null;
  private bridge: OrbitCoreBridge | null = null;
  private prefsStore: OrbitPreferencesStore = new OrbitPreferencesStore();
  private voiceController: OrbitVoiceInputController = new OrbitVoiceInputController();
  private voiceTimerId: number = -1;
  private pendingDeepLink: string = '';
  private pendingDeepLinkEventKind: string = '';
  private pendingOpenHostId: string = '';
  private pendingOpenAgentId: string = '';
  private pendingOpenEventKind: string = '';
  private pendingReplayHostId: string = '';
  private pendingReplayAgentId: string = '';
  private pendingReplayFramesJson: string = '';
  private replayFinishTimerId: number = -1;
  private gitDirty: boolean = false;
  private automationsRefreshSeq: number = 0;
  private sideQuestionGen: number = 0;

  // Domain Stores (PR-1 composition root)
  public readonly stageStore: OrbitStageStore = new OrbitStageStore();
  public readonly fleetStore: OrbitFleetStore = new OrbitFleetStore();
  public readonly personalAgentStore: OrbitPersonalAgentStore = new OrbitPersonalAgentStore();
  public readonly composerStore: OrbitComposerStore = new OrbitComposerStore();
  public readonly eventScheduler: OrbitEventFrameScheduler;

  @Trace public isNewSessionDraft: boolean = false;
  @Trace public keyProtectionMode: string = 'huks_hardware';
  @Trace public isFoldableDevice: boolean = false;
  @Trace public foldPosture: string = 'unknown';
  @Trace public showGlobalOverview: boolean = true;
  private draftSelectionByProvider: Map<string, DraftModelSelection> = new Map<string, DraftModelSelection>();
  private hasUserCustomizedDraftModel: boolean = false;

  // Theme & Window Safe Area State
  @Trace public themeMode: string = 'system';
  @Trace public systemIsDark: boolean = false;
  @Trace public palette: OrbitThemePalette = LIGHT_PALETTE;
  @Trace public safeTopVp: number = 0;
  @Trace public safeBottomVp: number = 0;
  @Trace public safeLeftVp: number = 0;
  @Trace public safeRightVp: number = 0;
  @Trace public keyboardHeightVp: number = 0;
  @Trace public windowWidthVp: number = 390;
  @Trace public windowHeightVp: number = 844;

  // Shell & Contextual Sheet Visibility
  @Trace public sidebarOpen: boolean = false;
  @Trace public isSidebarCollapsed: boolean = false;
  @Trace public showInlineDiffInspector: boolean = false;
  @Trace public showGitDiffSheet: boolean = false;
  @Trace public showPtySheet: boolean = false;
  @Trace public showModelPickerSheet: boolean = false;
  @Trace public showContextPickerSheet: boolean = false;
  @Trace public showHostSettingsSheet: boolean = false;
  @Trace public showDirBrowser: boolean = false;
  @Trace public showAutomationsSheet: boolean = false;
  @Trace public showWorkspaceBoardSheet: boolean = false;
  @Trace public showSideQuestionSheet: boolean = false;
  @Trace public showArchivedSessionsSheet: boolean = false;
  @Trace public showFileExplorerSheet: boolean = false;
  @Trace public showGlobalSearchSheet: boolean = false;
  @Trace public showRouterMeshSheet: boolean = false;
  @Trace public showExportTranscriptSheet: boolean = false;
  @Trace public showSubagentSheet: boolean = false;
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
  @Trace public slashCommands: SlashCommandDto[] = [];
  private slashCommandsByScope: Map<string, SlashCommandDto[]> = new Map<string, SlashCommandDto[]>();
  private cachedFallbackCatalogs: ProviderModelCatalogDto[] = [];
  private diagramRenderCache: Map<string, RenderDiagramViewDto> = new Map<string, RenderDiagramViewDto>();
  private diagramRenderOrder: string[] = [];
  private pinnedThreadsFilePath: string = '';
  private draftPrefsFilePath: string = '';
  private appCacheDir: string = '';

  // PR-3 Stage & Composer State (Clock, Reduced Motion, Lightbox, Occupancy, Send Behavior, Goal Shelf)
  @Trace public liveClockSec: number = Math.floor(Date.now() / 1000);
  @Trace public reducedMotion: boolean = false;
  @Trace public activeTurnSendBehavior: ActiveTurnSendBehavior = 'queue';
  @Trace public dismissedGoalIds: string[] = [];
  @Trace public webviewLightboxVisible: boolean = false;
  @Trace public webviewLightboxTitle: string = '';
  @Trace public webviewLightboxKind: 'diagram' | 'math' = 'diagram';
  @Trace public webviewLightboxHtml: string = '';
  @Trace public webviewLightboxSource: string = '';
  @Trace public contextOccupancy: ContextOccupancyBreakdownDto | null = null;
  @Trace public contextOccupancyHostId: string = '';
  @Trace public contextOccupancyAgentId: string = '';
  @Trace public contextOccupancyBusy: boolean = false;
  @Trace public compactContextBusy: boolean = false;
  @Trace public composerHasVoiceOrigin: boolean = false;
  private liveClockTimerId: number = -1;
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

  // OmniComposer & Context State (draft text & slash directive delegated to OrbitComposerStore)
  @Trace public composerProvider: string = 'antigravity';
  @Trace public composerModel: string = '';
  @Trace public composerEffort: string = '';
  @Trace public composerMode: string = 'accept_edits';
  @Trace public composerBadges: PromptBadgeDto[] = [];
  @Trace public stagedAttachments: ComposerAttachmentItem[] = [];
  @Trace public inlineMentions: InlineMentionRegistration[] = [];
  @Trace public isStagingAttachment: boolean = false;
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

  // Git Working Tree Inspector State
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
  @Trace public toastIsError: boolean = false;
  @Trace public toastRevision: number = 0;
  private toastTimerId: number = -1;

  constructor() {
    this.eventScheduler = new OrbitEventFrameScheduler(new OrbitStoreEventFlushAdapter(this));
    this.stageStore.setDeltaAppliedCallback(new OrbitStoreStageDeltaAdapter(this));
    this.composerStore.setToastSink(new OrbitStoreComposerToastAdapter(this));
  }

  public handleSchedulerFleetDirty(): void {
    this.reloadFleetAsync();
  }

  public handleSchedulerSelectedHostDirty(hostId: string): void {
    this.reloadHostAsync(hostId);
    this.reloadWorkspaceFiles();
  }

  public handleSchedulerBackgroundHostDirty(): void {
    this.refreshSidebarAsync();
  }

  public handleSchedulerVisibleTimelineDirty(hostId: string, agentId: string): void {
    const session = this.stageStore.getOrCreateSession(hostId, agentId);
    this.stageStore.fetchIncremental(session, this.stageTailLimit()).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'Incremental stage fetch failed', err);
    });
  }

  public handleSchedulerVisibleGitDirty(_hostId: string, _cwd: string): void {
    this.gitDirty = false;
    this.reloadGitDiff(this.activeCwd);
    this.reloadWorkspaceFiles();
  }

  public handleSchedulerBackgroundGitDirty(_hostId: string, _cwd: string): void {
    this.gitDirty = true;
  }

  public handleSchedulerVisibleTerminalDirty(_hostId: string, _slot: number): void {
    this.reloadTerminal();
  }

  public handleSchedulerResync(): void {
    this.handleFullResync();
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

  public get stageHasOlderHistory(): boolean {
    const sess = this.stageStore.activeSession;
    return sess !== null ? (sess.hasOlderTurns || sess.hasOlderHistory) : false;
  }

  public get stageLoadingOlder(): boolean {
    return this.stageStore.activeSession !== null ? this.stageStore.activeSession.loadingOlder : false;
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
    this.composerStore.setText(val);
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
    this.eventScheduler.bindUIContext(ctx);
  }

  public static getInstance(): OrbitHarmonyStore {
    if (OrbitHarmonyStore.instance === null) {
      OrbitHarmonyStore.instance = new OrbitHarmonyStore();
    }
    return OrbitHarmonyStore.instance;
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
        this.pendingDeepLink = '';
        this.pendingDeepLinkEventKind = '';
        this.handleDeepLinkUri(uri, evKind);
      }
      return;
    }
    try {
      this.bridge = OrbitCoreBridge.openWithMasterKeyOrFallback(dbPath, masterKeyB64);
      this.nativeAvailable = true;
      this.stageStore.bindBridge(this.bridge);
      this.stageStore.setTailLimit(this.stageTailLimit());
      this.fleetStore.bindBridge(this.bridge);
      this.personalAgentStore.bindBridge(this.bridge);
      this.composerStore.bindBridge(this.bridge);
      this.composerStore.hydrate();

      if (!this.prefsStore.hasMigratedThreadPrefsV1()) {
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
      this.preloadSlashCommandsForCurrentScope();

      this.bridge.subscribeEvents((err: Error | null, payloadJson: string) => {
        if (err !== null || payloadJson.length === 0) {
          return;
        }
        this.eventScheduler.enqueue(payloadJson);
      });
      this.reloadFleet();
      this.refreshSidebar();
      this.personalAgentStore.refreshBriefing(true);
      this.refreshCloudSyncStatus();
      this.bridge.connectAllHosts();
      if (this.pushToken.length > 0) {
        this.syncPushTokenToAllHosts(false);
      }
      if (this.pendingDeepLink.length > 0) {
        const uri = this.pendingDeepLink;
        const evKind = this.pendingDeepLinkEventKind;
        this.pendingDeepLink = '';
        this.pendingDeepLinkEventKind = '';
        this.handleDeepLinkUri(uri, evKind);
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
    } catch (e) {
      this.nativeAvailable = false;
      const msg = (e as Error).message;
      this.statusNote = msg !== undefined && msg.length > 0
        ? `Preview mode (${msg})`
        : 'Preview mode (liborbit_ohos.so not loaded)';
    }
  }

  // Theme & Layout Management

  public bindContext(ctx: common.Context): void {
    this.prefsStore.init(ctx);
    this.appCacheDir = ctx.cacheDir;
    OrbitDiagramSvgCache.getInstance().init(ctx.cacheDir);
    this.activeTurnSendBehavior = this.prefsStore.getActiveTurnSendBehavior();
    this.dismissedGoalIds = this.prefsStore.loadDismissedGoalIds();
  }

  public bindApplicationContext(ctx: common.ApplicationContext): void {
    orbitBindThemeApplicationContext(ctx);
  }

  public applyPersistedThemeMode(): void {
    const saved = orbitNormalizeThemeMode(this.prefsStore.getThemeMode());
    this.themeMode = saved;
    this.palette = resolveOrbitPalette(this.themeMode, this.systemIsDark);
    orbitSetThemeModePreference(saved);
    orbitApplySystemBarTheme(this.palette.isDark);
  }

  public setThemeMode(mode: string): void {
    const normalized = orbitNormalizeThemeMode(mode);
    this.themeMode = normalized;
    this.palette = resolveOrbitPalette(this.themeMode, this.systemIsDark);
    this.prefsStore.setThemeMode(normalized);
    orbitSetThemeModePreference(normalized);
    orbitApplySystemBarTheme(this.palette.isDark);
    this.triggerHaptic(8);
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
      this.toastTimerId = -1;
    }, 2600);
  }

  public onMemoryPressure(): void {
    this.stageStore.trimBackgroundCaches();
    OrbitDiagramSvgCache.getInstance().trimOnMemoryPressure();
    this.diagramRenderCache.clear();
    this.diagramRenderOrder = [];
    if (!this.showGitDiffSheet && !this.showInlineDiffInspector) {
      this.gitDiffFiles = [];
    }
    if (!this.showPtySheet) {
      this.terminalRows = [];
    }
  }

  public dispose(): void {
    this.stopLiveClock();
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
    this.voiceController.cancel();
    this.composerStore.dispose();
    this.personalAgentStore.dispose();
    this.eventScheduler.dispose();
  }

  public updateFoldPosture(isFoldable: boolean, posture: string): void {
    this.isFoldableDevice = isFoldable;
    this.foldPosture = posture;
    if (posture === 'expanded' && !this.isSidebarCollapsed) {
      this.sidebarOpen = true;
    } else if (posture === 'folded') {
      this.sidebarOpen = false;
    }
  }

  public effectiveSidebarWidth(): number {
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN || this.isSidebarCollapsed) {
      return 0;
    }
    return OrbitTokens.SIDEBAR_FOLD_WIDTH;
  }

  public canShowInlineDiffInspector(): boolean {
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      return false;
    }
    if (this.windowWidthVp >= OrbitTokens.BP_EXPANDED_MIN) {
      return true;
    }
    return (this.windowWidthVp - this.effectiveSidebarWidth()) >= 780;
  }

  public toggleSidebar(): void {
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = !this.sidebarOpen;
      this.triggerHaptic(8);
      return;
    }
    this.isSidebarCollapsed = !this.isSidebarCollapsed;
    this.sidebarOpen = !this.isSidebarCollapsed;
    if (this.canShowInlineDiffInspector() && this.showGitDiffSheet) {
      this.showGitDiffSheet = false;
      this.showInlineDiffInspector = true;
    } else if (!this.canShowInlineDiffInspector() && this.showInlineDiffInspector) {
      this.showInlineDiffInspector = false;
    }
    this.triggerHaptic(8);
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
    this.sidebarSearchQuery = query;
    this.refreshSidebar();
  }

  public setSidebarProjectSort(sort: string): void {
    this.sidebarProjectSort = sort;
    this.saveDraftPrefsToDisk();
    this.refreshSidebar();
    this.triggerHaptic(6);
  }

  public setSidebarThreadFilter(filter: string): void {
    this.sidebarThreadFilter = filter;
    this.saveDraftPrefsToDisk();
    this.refreshSidebar();
    this.triggerHaptic(6);
  }

  private loadDraftPrefsFromDisk(): void {
    const loaded = this.prefsStore.loadDraftPrefs(this.draftPrefsFilePath);
    if (loaded === null) {
      return;
    }
    if (loaded.sidebarProjectSort === 'recent' || loaded.sidebarProjectSort === 'alphabetical') {
      this.sidebarProjectSort = loaded.sidebarProjectSort;
    }
    if (loaded.sidebarThreadFilter === 'all' || loaded.sidebarThreadFilter === 'active_unread') {
      this.sidebarThreadFilter = loaded.sidebarThreadFilter;
    }
    if (loaded.permissionMode === 'worktree') {
      this.draftUseWorktree = true;
    }
  }

  private saveDraftPrefsToDisk(): void {
    this.prefsStore.saveDraftPrefs({
      provider: this.composerProvider,
      model: this.composerModel,
      effort: this.composerEffort,
      permissionMode: this.draftUseWorktree ? 'worktree' : 'local',
      sidebarProjectSort: this.sidebarProjectSort,
      sidebarThreadFilter: this.sidebarThreadFilter
    });
  }

  public setDraftUseWorktree(useWorktree: boolean): void {
    this.draftUseWorktree = useWorktree;
    this.saveDraftPrefsToDisk();
    this.triggerHaptic(6);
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
    return this.collapsedProjectIds.indexOf(projectId) >= 0;
  }

  public toggleProjectCollapsed(projectId: string): void {
    if (this.collapsedProjectIds.indexOf(projectId) >= 0) {
      this.collapsedProjectIds = this.collapsedProjectIds.filter((id: string) => id !== projectId);
    } else {
      this.collapsedProjectIds = this.collapsedProjectIds.concat([projectId]);
    }
    this.triggerHaptic(6);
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
    this.triggerHaptic(8);
  }

  public markAgentUnread(hostId: string, agentId: string): void {
    if (this.bridge === null || hostId.length === 0 || agentId.length === 0) {
      return;
    }
    this.bridge.markAgentUnread(hostId, agentId);
    this.refreshSidebar();
    this.triggerHaptic(8);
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
    if (heightVp > 0) {
      this.windowHeightVp = heightVp;
    }
    if (widthVp > 0) {
      this.updateWindowWidth(widthVp);
    }
  }

  public updateWindowWidth(widthVp: number): void {
    const prevWasPhone = this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN;
    const nextIsPhone = widthVp < OrbitTokens.BP_FOLDABLE_MIN;
    const prevWasExpanded = this.windowWidthVp >= OrbitTokens.BP_EXPANDED_MIN;
    const nextIsExpanded = widthVp >= OrbitTokens.BP_EXPANDED_MIN;
    this.windowWidthVp = widthVp;
    this.stageStore.setTailLimit(resolveStageTailLimit(widthVp));
    if (prevWasPhone && !nextIsPhone) {
      this.sidebarOpen = !this.isSidebarCollapsed;
    } else if (!prevWasPhone && nextIsPhone) {
      this.sidebarOpen = false;
    }
    if (!prevWasExpanded && nextIsExpanded) {
      this.showGitDiffSheet = false;
      this.showInlineDiffInspector = true;
      if (this.selectedHostId.length > 0) {
        this.refreshGitReview(
          this.gitStagedMode,
          this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
        );
      }
    } else if (!this.canShowInlineDiffInspector() && this.showInlineDiffInspector) {
      this.showInlineDiffInspector = false;
    }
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
    this.keyboardHeightVp = Math.max(0, Math.round(keyboardVp));
    this.safeLeftVp = Math.max(0, Math.round(leftVp));
    this.safeRightVp = Math.max(0, Math.round(rightVp));
  }

  // Lifecycle & Network Hooks

  public onAppForeground(): void {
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
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onAppForeground failed', err as Object);
      }
    }
  }

  public onAppBackground(): void {
    this.stopLiveClock();
    this.composerStore.flushNow();
    if (this.bridge !== null) {
      try {
        this.bridge.onAppBackground();
      } catch (err) {
        orbitLogWarn('OrbitStore', 'onAppBackground failed', err as Object);
      }
    }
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

  public handleDeepLinkUri(uri: string, eventKind: string = ''): void {
    const trimmed = uri.trim();
    const hashIdx = trimmed.indexOf('#');
    const clean = hashIdx >= 0 ? trimmed.substring(0, hashIdx).trim() : trimmed;
    const lower = clean.toLowerCase();
    if (!lower.startsWith('orbit://')) {
      return;
    }
    if (this.bridge === null) {
      this.pendingDeepLink = clean;
      this.pendingDeepLinkEventKind = eventKind;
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
      const qIdx = clean.indexOf('?');
      let hostId = '';
      let agentId = '';
      let parsedEventKind = eventKind;
      if (qIdx >= 0 && qIdx + 1 < clean.length) {
        const queryStr = clean.substring(qIdx + 1);
        const parts = queryStr.split('&');
        for (let i = 0; i < parts.length; i++) {
          const seg = parts[i];
          const eq = seg.indexOf('=');
          if (eq <= 0) {
            continue;
          }
          const k = seg.substring(0, eq).trim().toLowerCase();
          const rawVal = seg.substring(eq + 1).trim();
          let val = rawVal;
          try {
            val = decodeURIComponent(rawVal);
          } catch (_e) {
            val = rawVal;
          }
          if (k === 'host' || k === 'host_id') {
            hostId = val;
          } else if (k === 'agent' || k === 'agent_id') {
            agentId = val;
          } else if (k === 'event_kind' || k === 'event') {
            parsedEventKind = val;
          }
        }
      }
      if (hostId.length > 0) {
        this.openSessionFromDeepLink(hostId, agentId, parsedEventKind);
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

  private selectValidatedDeepLinkAgent(hostId: string, agentId: string): void {
    const cleanAgent = agentId.trim();
    if (cleanAgent.length === 0) {
      return;
    }
    const detail = this.currentHostDetail;
    const isOnline = detail !== null &&
      detail.host.host_id === hostId &&
      (detail.host.connection_state === 'online_direct' ||
        detail.host.connection_state === 'online_relay');
    if (isOnline && detail !== null) {
      const found = detail.agents.some((ag: AgentCardDto): boolean => ag.agent_id === cleanAgent);
      if (!found) {
        this.showToast('Session not found', true);
        return;
      }
    }
    this.selectAgent(cleanAgent);
  }

  public openSessionFromDeepLink(hostId: string, agentId: string, eventKind: string = ''): void {
    const cleanHost = hostId.trim();
    const cleanAgent = agentId.trim();
    const cleanEvent = eventKind.trim().toLowerCase();
    if (cleanHost.length === 0) {
      return;
    }
    if (this.bridge === null) {
      this.pendingOpenHostId = cleanHost;
      this.pendingOpenAgentId = cleanAgent;
      this.pendingOpenEventKind = cleanEvent;
      return;
    }
    const hostExists = this.hosts.some((h: HostCardDto): boolean => h.host_id === cleanHost);
    if (!hostExists) {
      this.pendingOpenHostId = cleanHost;
      this.pendingOpenAgentId = cleanAgent;
      this.pendingOpenEventKind = cleanEvent;
      this.reloadFleet();
      return;
    }
    this.pendingOpenHostId = '';
    this.pendingOpenAgentId = '';
    this.pendingOpenEventKind = '';
    this.showGlobalOverview = false;
    if (this.selectedHostId !== cleanHost) {
      this.selectHost(cleanHost);
    }
    if (cleanAgent.length > 0) {
      this.selectValidatedDeepLinkAgent(cleanHost, cleanAgent);
    }
    if (cleanEvent === 'permission_required') {
      this.reloadStage();
      this.showToast('Approval waiting for your decision', false);
    } else if (cleanEvent === 'goal_finished' || cleanEvent === 'timer_fired') {
      this.openAutomationsSheet();
    } else if (cleanEvent === 'agent_error') {
      this.reloadStage();
      this.showToast('Agent stopped with an error', true);
    }
  }

  // Haptics, Clipboard & Native ScanKit QR Pairing

  public triggerHaptic(durationMs: number = 12): void {
    triggerNativeHaptic(durationMs);
  }

  public copyToClipboard(content: string, label: string = 'Copied to clipboard'): void {
    if (content.length === 0) {
      return;
    }
    if (writeClipboardText(content)) {
      this.showToast(label, false);
      this.triggerHaptic(10);
    } else {
      this.showToast('Failed to copy to clipboard', true);
    }
  }

  public pasteAuthorizedPairingUri(onFilled?: (uri: string) => void): void {
    readAuthorizedClipboardText().then((raw: string) => {
      if (raw.length === 0) {
        this.showToast('Clipboard is empty', true);
        return;
      }
      const match = /orbit:\/\/pair[^\s"'<>]*/.exec(raw);
      if (match !== null && match[0].length > 'orbit://pair'.length) {
        const candidate = match[0].trim();
        if (onFilled !== undefined) {
          onFilled(candidate);
        }
        this.pairHost(candidate);
      } else if (onFilled !== undefined) {
        onFilled(raw);
      } else {
        this.showToast('No orbit://pair URI found in clipboard', true);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'pasteAuthorizedPairingUri failed', err);
      this.showToast('Unable to read clipboard', true);
    });
  }

  public openHostSettings(): void {
    this.showHostSettingsSheet = true;
    this.triggerHaptic(8);
  }

  public scanQrAndPair(context: common.Context | undefined): void {
    scanPairingQrCode(context).then((outcome) => {
      if (outcome.cancelled) {
        return;
      }
      if (outcome.uri.length > 0) {
        this.triggerHaptic(18);
        this.pairHost(outcome.uri);
      } else if (outcome.errorMessage.length > 0) {
        this.showToast(outcome.errorMessage, true);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'scanQrAndPair failed', err);
      this.showToast('QR Scanner unavailable', true);
    });
  }

  // Core Event Loop & Performance Replay Hooks

  private handleFullResync(): void {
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
    if (this.showGitDiffSheet || this.showInlineDiffInspector) {
      this.reloadGitDiff(this.activeCwd);
    }
    if (this.showPtySheet) {
      this.reloadTerminal();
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

  public reloadFleet(): void {
    if (this.bridge === null) {
      return;
    }
    const snap = this.fleetStore.reloadFleetSync();
    if (snap !== null) {
      this.onFleetOverviewLoaded(snap);
    }
  }

  public reloadFleetAsync(): void {
    if (this.bridge === null) {
      return;
    }
    this.fleetStore.reloadFleetAsync().then((snap: FleetOverviewDto | null): void => {
      if (snap !== null) {
        this.onFleetOverviewLoaded(snap);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'reloadFleetAsync failed', err);
    });
  }

  private onFleetOverviewLoaded(snap: FleetOverviewDto): void {
    if (this.pendingOpenHostId.length > 0) {
      const targetHost = this.pendingOpenHostId;
      const targetAgent = this.pendingOpenAgentId;
      const targetEvent = this.pendingOpenEventKind;
      this.pendingOpenHostId = '';
      this.pendingOpenAgentId = '';
      this.pendingOpenEventKind = '';
      if (snap.hosts.some((h: HostCardDto): boolean => h.host_id === targetHost)) {
        this.openSessionFromDeepLink(targetHost, targetAgent, targetEvent);
      } else {
        this.showToast('Host not found', true);
        if (this.selectedHostId.length === 0 && snap.hosts.length > 0) {
          this.selectHost(snap.hosts[0].host_id);
        } else {
          this.refreshSidebarAsync();
        }
      }
    } else if (this.selectedHostId.length === 0 && snap.hosts.length > 0) {
      this.selectHost(snap.hosts[0].host_id);
    } else {
      this.refreshSidebarAsync();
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
    if (hostId.length === 0) {
      return;
    }
    // Capture source draft scope BEFORE mutating `selectedHostId` so host A's badges/quotes/
    // attachments are saved into host A's scope and NEVER leak into host B (P0 · R5-01).
    const prevScopeKey = this.currentComposerDraftExtrasScopeKey();
    const changed = this.fleetStore.setSelectedHostId(hostId);
    if (changed) {
      this.saveActiveDraftExtrasToScopeKey(prevScopeKey);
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
    }
    this.reloadHostAsync(hostId);
    this.refreshSidebarAsync();
    if (this.bridge !== null) {
      this.bridge.connectHost(hostId);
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
      this.onHostDetailLoaded(hostId, detail, goalReadStart);
    }
  }

  public reloadHostAsync(hostId: string): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    const goalReadStart = this.snapshotGoalReadStartForHost(hostId);
    this.fleetStore.reloadHostAsync(hostId).then((detail: HostDetailDto | null): void => {
      if (detail !== null && hostId === this.selectedHostId) {
        this.onHostDetailLoaded(hostId, detail, goalReadStart);
      }
    }).catch((err: Object) => {
      orbitLogWarn('OrbitStore', 'reloadHostAsync failed', err);
    });
  }

  private onHostDetailLoaded(
    hostId: string,
    detail: HostDetailDto,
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

      // Seamlessly upgrade optimistic session ID when daemon confirms AgentCreated
      const replacedId = this.selectedAgentId.startsWith('opt_')
        ? (detail.replaced_optimistic_agents?.[this.selectedAgentId] ?? detail.last_created_agent_id)
        : null;
      if (this.selectedAgentId.startsWith('opt_') && replacedId !== null && replacedId.length > 0) {
        const stillHasOpt = detail.agents.some((a: AgentCardDto) => a.agent_id === this.selectedAgentId);
        if (!stillHasOpt) {
          const oldOptId = this.selectedAgentId;
          const oldKey = this.agentQueueKey(hostId, oldOptId);
          const newAgentId = replacedId;
          const newKey = this.agentQueueKey(hostId, newAgentId);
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
          this.stageStore.dropSession(hostId, oldOptId);
          this.selectedAgentId = newAgentId;
          this.isNewSessionDraft = false;
          this.stageStore.activateSession(hostId, newAgentId);
          this.syncActiveQueuedPrompts();
          this.bridge.openAgentTimeline(hostId, this.selectedAgentId);
          this.reloadStage();
        }
      }

      if (this.activeCwd === '~' || this.activeCwd.length === 0) {
        if (detail.workspaces.length > 0) {
          this.setActiveCwd(detail.workspaces[0].cwd);
        } else if (detail.discovered_projects.length > 0) {
          this.setActiveCwd(detail.discovered_projects[0].path);
        } else if (detail.agents.length > 0) {
          this.setActiveCwd(detail.agents[0].cwd);
        }
      }

      if (this.selectedAgentId.length > 0) {
        let matchedAgent: AgentCardDto | null = null;
        for (let i = 0; i < detail.agents.length; i++) {
          if (detail.agents[i].agent_id === this.selectedAgentId) {
            matchedAgent = detail.agents[i];
            break;
          }
        }
        this.currentAgent = matchedAgent;
        this.syncActiveQueuedPrompts();
      } else if (
        !this.isNewSessionDraft &&
        detail.agents.length > 0 &&
        this.stageTurns.length === 0 &&
        !this.hasComposerDraftContent()
      ) {
        this.selectAgent(detail.agents[0].agent_id);
      }

      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        const available = detail.host.available_providers;
        const targetProvider =
          available.length > 0 && !available.includes(this.composerProvider)
            ? available[0]
            : this.composerProvider;
        this.syncDefaultModelAndEffort(targetProvider);
      }

      if (!this.isNewSessionDraft && this.selectedAgentId.length > 0) {
        for (let i = 0; i < detail.agents.length; i++) {
          if (detail.agents[i].agent_id === this.selectedAgentId) {
            this.bridge.markAgentSeen(hostId, this.selectedAgentId, detail.agents[i].latest_seq);
            break;
          }
        }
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

      for (let i = 0; i < detail.agents.length; i++) {
        this.drainQueuedPromptsForAgentIfIdle(hostId, detail.agents[i]);
      }
    } catch (e) {
      orbitLogWarn('OrbitStore', 'onHostDetailLoaded failed', e as Object);
    }
  }

  public setActiveCwd(cwd: string): void {
    if (cwd.length === 0) {
      return;
    }
    const changed = this.activeCwd !== cwd;
    this.activeCwd = cwd;
    if (changed) {
      this.refreshSidebar();
      if (this.currentHostDetail !== null) {
        this.syncActiveWorkspaceBoardFromDetail(this.currentHostDetail);
      } else {
        this.resetWorkspaceBoardState();
      }
    }
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      try {
        this.bridge.fetchGitStatus(this.selectedHostId, cwd);
        this.bridge.fetchGitDiff(this.selectedHostId, cwd, null, this.gitStagedMode);
        this.bridge.fetchWorkspaceFiles(this.selectedHostId, cwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'setActiveCwd fetch failed', err as Object);
      }
      this.reloadGitDiff(cwd);
      this.reloadWorkspaceFiles();
    }
  }

  public startNewSessionDraft(cwd?: string): void {
    this.showGlobalOverview = false;
    const prevScopeKey = this.currentComposerDraftExtrasScopeKey();
    this.saveActiveDraftExtrasToScopeKey(prevScopeKey);
    this.invalidateComposerTransientState(false);
    this.clearContextOccupancy();
    this.isNewSessionDraft = true;
    this.selectedAgentId = '';
    this.currentAgent = null;
    this.stageStore.clearActiveSession();
    this.composerStore.setActiveScope(this.selectedHostId, '');
    this.loadDraftExtrasForScope(this.selectedHostId, '');
    this.activeSessionUsage = null;
    this.syncDefaultModelAndEffort(this.composerProvider);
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
    this.triggerHaptic(10);
  }

  public selectAgent(agentId: string): void {
    if (agentId.length === 0) {
      return;
    }
    const agentChanged = this.selectedAgentId !== agentId || this.isNewSessionDraft;
    this.showGlobalOverview = false;
    const prevScopeKey = this.currentComposerDraftExtrasScopeKey();
    if (agentChanged) {
      this.saveActiveDraftExtrasToScopeKey(prevScopeKey);
      this.invalidateComposerTransientState(false);
      this.clearContextOccupancy();
    }
    this.isNewSessionDraft = false;
    this.selectedAgentId = agentId;
    this.activeSessionUsage = null;
    if (this.selectedHostId.length > 0) {
      this.fleetStore.clearConversationDirty(this.selectedHostId, agentId);
      this.composerStore.setActiveScope(this.selectedHostId, agentId);
      if (agentChanged) {
        this.loadDraftExtrasForScope(this.selectedHostId, agentId);
      }
      this.stageStore.activateSession(this.selectedHostId, agentId);
    }
    this.preloadSlashCommandsForCurrentScope();
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      const agents = this.currentHostDetail?.agents ?? [];
      let matchedSeq = 0;
      for (let i = 0; i < agents.length; i++) {
        if (agents[i].agent_id === agentId) {
          matchedSeq = agents[i].latest_seq;
          break;
        }
      }
      this.bridge.markAgentSeen(this.selectedHostId, agentId, matchedSeq);
    }
    this.syncActiveQueuedPrompts();
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      this.bridge.openAgentTimeline(this.selectedHostId, agentId);
      this.bridge.listProviderSubagents(this.selectedHostId, agentId);
      this.reloadStage();
      this.refreshSessionUsage();
      void this.refreshContextOccupancy();
      if (this.currentHostDetail !== null) {
        this.syncActiveWorkspaceBoardFromDetail(this.currentHostDetail);
      } else {
        this.resetWorkspaceBoardState();
      }
      this.refreshSidebarAsync();
    }
    this.syncLiveClockState();
    this.triggerHaptic(8);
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
    if (session.hostId !== this.selectedHostId || session.agentId !== this.selectedAgentId) {
      return;
    }
    if (delta.agent !== null) {
      const prevAgent = this.currentAgent;
      const modelChanged =
        prevAgent === null ||
        prevAgent.agent_id !== delta.agent.agent_id ||
        prevAgent.provider !== delta.agent.provider ||
        prevAgent.model !== delta.agent.model ||
        prevAgent.effort !== delta.agent.effort;
      this.currentAgent = delta.agent;
      if (this.activeCwd !== delta.agent.cwd) {
        this.activeCwd = delta.agent.cwd;
      }
      if (modelChanged) {
        this.composerProvider = delta.agent.provider;
        const resolved = this.resolveDefaultModelAndEffort(
          delta.agent.provider,
          delta.agent.model ?? '',
          delta.agent.effort ?? ''
        );
        this.composerModel = (
          delta.agent.model !== null &&
          delta.agent.model !== undefined &&
          delta.agent.model.trim().length > 0 &&
          resolved.model.length === 0
        )
          ? delta.agent.model
          : resolved.model;
        this.composerEffort = (
          delta.agent.effort !== null &&
          delta.agent.effort !== undefined &&
          delta.agent.effort.trim().length > 0 &&
          resolved.effort.length === 0
        )
          ? delta.agent.effort
          : resolved.effort;
      }
      const nextMode = normalizeModeSlug(delta.agent.mode);
      if (this.composerMode !== nextMode) {
        this.composerMode = nextMode;
      }
      const nextFast = delta.agent.fast_mode === true;
      if (this.composerFastMode !== nextFast) {
        this.composerFastMode = nextFast;
      }
      if (!this.isNewSessionDraft && this.selectedAgentId === delta.agent.agent_id) {
        this.bridge.markAgentSeen(
          this.selectedHostId,
          delta.agent.agent_id,
          Math.max(delta.agent.latest_seq, delta.latest_seq)
        );
        if (!delta.agent.is_running) {
          this.refreshSidebarAsync();
          void this.refreshContextOccupancy();
        }
      }
      this.drainQueuedPromptsForAgentIfIdle(this.selectedHostId, delta.agent);
    } else if (!this.isNewSessionDraft && this.selectedAgentId.length > 0) {
      this.bridge.markAgentSeen(this.selectedHostId, this.selectedAgentId, delta.latest_seq);
    }
    this.syncLiveClockState();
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

  public pairHost(uri: string): void {
    const clean = uri.trim();
    if (clean.length === 0) {
      return;
    }
    if (this.bridge === null) {
      this.showToast('Native core unavailable in previewer', true);
      return;
    }
    try {
      const card = JSON.parse(this.bridge.pairHostJson(clean)) as HostCardDto;
      this.lastError = '';
      this.showToast(`Paired ${card.display_name}`, false);
      this.reloadFleet();
      this.selectHost(card.host_id);
      this.showHostSettingsSheet = false;
      this.triggerHaptic(18);
    } catch (e) {
      this.showToast((e as Error).message, true);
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
    relayUrl: string
  ): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      this.bridge.updateHostConfigJson(
        hostId,
        customName.trim().length > 0 ? customName.trim() : null,
        routeMode,
        sshAlias.trim().length > 0 ? sshAlias.trim() : null,
        remotePort > 0 ? remotePort : 6868,
        customDirectEndpoint.trim().length > 0 ? customDirectEndpoint.trim() : null,
        relayUrl.trim().length > 0 ? relayUrl.trim() : null,
        true
      );
      this.lastError = '';
      this.showToast('Host route configuration saved', false);
      this.reloadFleet();
      if (hostId === this.selectedHostId) {
        this.reloadHost(hostId);
      }
      this.triggerHaptic(12);
    } catch (e) {
      this.showToast((e as Error).message, true);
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
      this.triggerHaptic(10);
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  public refreshActiveQuotas(): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    this.bridge.refreshQuotas(this.selectedHostId);
    this.reloadHost(this.selectedHostId);
    this.showToast('Refreshing account quotas…', false);
    this.triggerHaptic(8);
  }

  public refreshModelsAndQuotas(forceModels: boolean = true): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    this.bridge.refreshQuotas(this.selectedHostId);
    this.bridge.refreshProviderModels(this.selectedHostId, forceModels);
    this.reloadHost(this.selectedHostId);
    this.showToast('Refreshing models…', false);
    this.triggerHaptic(8);
  }

  public removeHost(hostId: string): void {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      this.bridge.removeHost(hostId);
      this.fleetStore.removeCachedHost(hostId);
      this.disposeAllDraftExtrasForHost(hostId);
      if (this.selectedHostId === hostId) {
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
      this.reloadFleet();
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  public pinDirectoryAsProject(dirPath: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || dirPath.trim().length === 0) {
      return;
    }
    try {
      const clean = dirPath.trim();
      const name = basenameOfPath(clean);
      this.bridge.upsertProjectJson(null, this.selectedHostId, name, JSON.stringify([clean]));
      this.reloadFleet();
      this.setActiveCwd(clean);
      this.showToast(`Pinned ${name}`, false);
      this.triggerHaptic(10);
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  public findPinnedProjectIdForCwd(cwd: string): string {
    if (cwd.trim().length === 0) {
      return '';
    }
    for (let i = 0; i < this.projects.length; i++) {
      const proj = this.projects[i];
      if (proj.host_id !== this.selectedHostId) {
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

  public unpinWorkspaceByCwd(cwd: string): void {
    const projId = this.findPinnedProjectIdForCwd(cwd);
    if (projId.length === 0) {
      return;
    }
    this.removePinnedProject(projId);
    this.showToast(`Unpinned ${basenameOfPath(cwd)}`, false);
    this.triggerHaptic(8);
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

  public browseDirectory(path: string | null): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    this.showDirBrowser = true;
    try {
      this.bridge.listDirectory(this.selectedHostId, path);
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
    this.triggerHaptic(8);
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
  }

  public attachFileBadge(relPath: string): void {
    this.addUniqueComposerBadge('file', `@${relPath}`);
    this.triggerHaptic(8);
  }

  public attachWorkingTreeDiffBadge(): void {
    this.addUniqueComposerBadge('diff', '@diff');
    this.triggerHaptic(8);
  }

  public attachStagedDiffBadge(): void {
    this.addUniqueComposerBadge('staged', '@staged');
    this.triggerHaptic(8);
  }

  public attachTerminalOutputBadge(): void {
    if (this.terminalRows.length === 0 && this.bridge !== null && this.selectedHostId.length > 0) {
      this.reloadTerminal();
    }
    this.addUniqueComposerBadge('terminal', '@terminal');
    this.triggerHaptic(8);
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
    if (clean.length === 0) {
      return source;
    }
    const filtered: SlashCommandDto[] = [];
    for (let i = 0; i < source.length; i++) {
      const cmd = source[i];
      const cmdLower = cmd.command.toLowerCase();
      const idLower = cmd.id.toLowerCase();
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
    if (kind === 'terminal' && this.terminalRows.length === 0 && this.bridge !== null && this.selectedHostId.length > 0) {
      this.reloadTerminal();
    }
    this.triggerHaptic(8);
  }

  public setSlashDirective(slash: string): void {
    this.activeSlashDirective = slash.trim();
    this.triggerHaptic(8);
  }

  public clearSlashDirective(): void {
    if (this.activeSlashDirective.length > 0) {
      this.activeSlashDirective = '';
      this.triggerHaptic(6);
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

  public executeSlashCommand(
    cmd: SlashCommandDto,
    onOpenTerminal?: () => void,
    onOpenSettings?: () => void
  ): void {
    if (cmd.id === 'plan') {
      this.setSlashDirective('/plan');
      return;
    }
    if (cmd.id === 'review') {
      this.setSlashDirective('/review');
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
    }
  }

  public async attachPhotoUri(uri: string): Promise<void> {
    await this.stageUriAttachment(uri, 'photo.jpg', 'image/jpeg', true);
  }

  public async attachDocumentUri(uri: string): Promise<void> {
    await this.stageUriAttachment(uri, 'attachment.txt', 'application/octet-stream', false);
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
    this.triggerHaptic(6);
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

  private loadDraftExtrasForScope(hostId: string, agentId: string): void {
    const scopeKey = composerDraftScopeKey(hostId, agentId);
    const saved = scopeKey.length > 0 ? this.draftExtrasByScope.get(scopeKey) : undefined;
    if (saved === undefined) {
      this.composerBadges = [];
      this.quotedSnippets = [];
      this.stagedAttachments = [];
      this.inlineMentions = [];
      this.worktreeBranch = '';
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
    }
  }

  private invalidateComposerTransientState(clearStaged: boolean): void {
    this.composerAttachmentGeneration += 1;
    this.activeStagingCount = 0;
    this.isStagingAttachment = false;
    this.composerHasVoiceOrigin = false;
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
    forceImage: boolean
  ): Promise<void> {
    if (uri.trim().length === 0) {
      return;
    }
    if (this.bridge === null || this.selectedHostId.length === 0) {
      this.showToast('Select a host first to attach files', true);
      return;
    }
    const targetHostId = this.selectedHostId;
    const targetScopeKey = this.activeComposerDraftScopeKey();
    const targetGen = this.composerAttachmentGeneration;
    this.activeStagingCount += 1;
    this.isStagingAttachment = true;
    try {
      const loaded = await readUriBytesAsync(uri, fallbackName, fallbackMime);
      if (
        targetGen !== this.composerAttachmentGeneration ||
        targetScopeKey !== this.activeComposerDraftScopeKey() ||
        targetHostId !== this.selectedHostId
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
        targetHostId !== this.selectedHostId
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
      this.triggerHaptic(10);
    } catch (e) {
      orbitLogWarn('OrbitStore', 'stageUriAttachment failed', e as Object);
      if (targetGen === this.composerAttachmentGeneration && targetHostId === this.selectedHostId) {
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
    this.showToast(`Quoted ${lineLabel} into composer`, false);
    if (!this.canShowInlineDiffInspector()) {
      this.showGitDiffSheet = false;
    }
    this.triggerHaptic(12);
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
    this.showToast('Quoted reply into composer', false);
    this.triggerHaptic(12);
  }

  public removeQuotedSnippet(id: string): void {
    const next: QuotedDiffSnippet[] = [];
    for (let i = 0; i < this.quotedSnippets.length; i++) {
      if (this.quotedSnippets[i].id !== id) {
        next.push(this.quotedSnippets[i]);
      }
    }
    this.quotedSnippets = next;
  }

  public setSessionMode(mode: string): void {
    const normalized = mode === 'plan' || mode.length === 0 ? 'default' : mode;
    this.composerMode = normalized;
    if (this.bridge !== null && this.selectedHostId.length > 0 && this.selectedAgentId.length > 0 && !this.isNewSessionDraft) {
      this.bridge.setSessionMode(this.selectedHostId, this.selectedAgentId, normalized);
    }
    this.triggerHaptic(8);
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
    if (this.bridge !== null && effort.trim().length > 0) {
      try {
        return this.bridge.defaultEffortDescription(effort);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'defaultEffortDescription failed', err as Object);
      }
    }
    return effort.length > 0 ? formatEffortLabel(effort) : '';
  }

  public resolveDefaultModelAndEffort(
    provider: string,
    desiredModel: string,
    desiredEffort: string
  ): DraftModelSelection {
    const fromCore = this.resolveModelSelectionFromCore(provider, desiredModel, desiredEffort);
    if (fromCore !== null) {
      return {
        model: fromCore.selected_model_id ?? '',
        effort: fromCore.selected_effort ?? ''
      };
    }

    const models = this.modelsForProvider(provider);
    const catalog = this.catalogForProvider(provider);

    let resolvedModel = '';
    if (desiredModel.trim().length > 0) {
      const cleanDesired = desiredModel.trim();
      const existsInCatalog = models.length === 0 || models.some((m: ProviderModelSpecDto) => m.id === cleanDesired);
      if (existsInCatalog) {
        resolvedModel = cleanDesired;
      }
    }
    if (resolvedModel.length === 0 && catalog !== null && catalog.configured_default_model !== null && catalog.configured_default_model.trim().length > 0) {
      resolvedModel = catalog.configured_default_model.trim();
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

    const options = spec !== null ? spec.thinking_options : [];
    if (options.length === 0) {
      const fallbackEff = (spec !== null && spec.default_effort !== undefined && spec.default_effort !== null)
        ? spec.default_effort
        : '';
      return { model: resolvedModel, effort: fallbackEff };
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

  public selectEffort(effort: string): void {
    this.applyProviderModelEffort(this.composerProvider, this.composerModel, effort);
  }

  public applyModelSelection(modelId: string, effort: string): void {
    this.applyProviderModelEffort(this.composerProvider, modelId, effort);
  }

  public applyProviderModelEffort(provider: string, model: string, effort: string): void {
    const prevProvider = this.composerProvider;
    const resolved = this.resolveDefaultModelAndEffort(provider, model, effort);
    this.composerProvider = provider;
    this.composerModel = resolved.model;
    this.composerEffort = resolved.effort;
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      this.hasUserCustomizedDraftModel = true;
      this.draftSelectionByProvider.set(provider, resolved);
    }
    if (this.bridge !== null && this.selectedHostId.length > 0 && this.selectedAgentId.length > 0 && !this.isNewSessionDraft) {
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
    }
    this.triggerHaptic(10);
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

  public isActiveAgentRunning(): boolean {
    if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
      return false;
    }
    if (this.stageStore.activeTurnKey.length > 0) {
      return true;
    }
    const turns = this.stageTurns;
    for (let i = 0; i < turns.length; i++) {
      if (turns[i].hasActiveItem) {
        return true;
      }
    }
    if (this.currentAgent === null) {
      return false;
    }
    return (
      this.currentAgent.is_running ||
      this.currentAgent.status.state === 'running' ||
      this.currentAgent.status.state === 'initializing'
    );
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
      clean === 'review' ||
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
  ): ComposedPromptDto | null {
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
      return JSON.parse(this.bridge.composePromptJson(JSON.stringify(req))) as ComposedPromptDto;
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
        this.triggerHaptic(12);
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
      this.composerStore.clearActiveDraft(true);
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
    this.triggerHaptic(12);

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
    this.triggerHaptic(8);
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
      this.triggerHaptic(8);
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
      this.triggerHaptic(10);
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
    this.triggerHaptic(14);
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
      if (this.isNewSessionDraft || this.selectedAgentId.length === 0) {
        const toClean = this.stagedAttachments.slice();
        this.composerStore.clearActiveDraft(true);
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
      this.composerStore.clearActiveDraft(true);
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
        this.triggerHaptic(12);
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
          this.composerStore.clearActiveDraft(true);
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
        this.triggerHaptic(14);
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
        fast_mode: this.composerFastMode,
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
      if (overridePrompt === undefined) {
        const draftKey = this.currentComposerDraftExtrasScopeKey();
        const toClean = this.stagedAttachments.slice();
        this.composerStore.clearActiveDraft(true);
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
      this.triggerHaptic(14);
    } catch (e) {
      this.showToast((e as Error).message, true);
    }
  }

  // Native Pull-to-Refresh Actions

  public pullRefreshStage(): void {
    this.triggerHaptic(10);
    if (this.bridge === null) {
      return;
    }
    this.reloadFleet();
    if (this.selectedHostId.length > 0) {
      try {
        this.bridge.connectHost(this.selectedHostId);
        this.bridge.refreshHost(this.selectedHostId);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'pullRefreshStage host refresh failed', err as Object);
      }
      this.reloadHost(this.selectedHostId);
      if (this.selectedAgentId.length > 0) {
        try {
          this.bridge.openAgentTimeline(this.selectedHostId, this.selectedAgentId);
        } catch (err) {
          orbitLogWarn('OrbitStore', 'pullRefreshStage timeline open failed', err as Object);
        }
        this.reloadStage();
      }
      this.refreshGitReview(
        this.gitStagedMode,
        this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
      );
      try {
        this.bridge.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
      } catch (err) {
        orbitLogWarn('OrbitStore', 'pullRefreshStage workspace files failed', err as Object);
      }
      this.reloadWorkspaceFiles();
    }
  }

  public pullRefreshGitReview(): void {
    this.triggerHaptic(10);
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      this.bridge.refreshHost(this.selectedHostId);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshGitReview host refresh failed', err as Object);
    }
    this.refreshGitReview(
      this.gitStagedMode,
      this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
    );
    try {
      this.bridge.fetchWorkspaceFiles(this.selectedHostId, this.activeCwd);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'pullRefreshGitReview workspace files failed', err as Object);
    }
    this.reloadWorkspaceFiles();
  }

  public interruptCurrentAgent(): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    try {
      this.bridge.interruptAgent(this.selectedHostId, this.selectedAgentId);
      this.triggerHaptic(16);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'interruptCurrentAgent failed', err as Object);
      this.showToast('Failed to stop agent', true);
    }
  }

  public archiveSession(agentId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || agentId.length === 0) {
      return;
    }
    try {
      this.bridge.archiveAgent(this.selectedHostId, agentId);
      this.disposeDraftExtrasForScope(this.selectedHostId, agentId);
      if (this.selectedAgentId === agentId) {
        this.startNewSessionDraft();
      }
      this.reloadHost(this.selectedHostId);
      this.triggerHaptic(12);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'archiveSession failed', err as Object);
      this.showToast('Failed to archive session', true);
    }
  }

  // Sticky Decision Dock Actions

  public resolvePermission(requestId: string, decision: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    try {
      this.bridge.resolvePermission(this.selectedHostId, this.selectedAgentId, requestId, decision);
      this.triggerHaptic(14);
      this.reloadStage();
    } catch (err) {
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
      this.triggerHaptic(14);
      if (this.selectedHostId === targetHostId && this.selectedAgentId === targetAgentId) {
        this.reloadStage();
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

  public toggleTopBarGitDiff(): void {
    if (this.canShowInlineDiffInspector()) {
      this.showInlineDiffInspector = !this.showInlineDiffInspector;
      if (this.showInlineDiffInspector) {
        this.showGitDiffSheet = false;
        this.refreshGitReview(
          this.gitStagedMode,
          this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
        );
      }
      this.triggerHaptic(8);
      return;
    }
    this.openGitInspector();
  }

  public openGitInspector(focusPath?: string): void {
    if (focusPath !== undefined) {
      this.gitSelectedPath = focusPath;
    }
    this.refreshGitReview(this.gitStagedMode, this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null);
    if (this.canShowInlineDiffInspector()) {
      this.showInlineDiffInspector = true;
      this.showGitDiffSheet = false;
    } else {
      this.showGitDiffSheet = true;
    }
    this.triggerHaptic(8);
  }

  public setGitStagedMode(staged: boolean): void {
    this.gitStagedMode = staged;
    this.refreshGitReview(staged, this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null);
    this.triggerHaptic(8);
  }

  public selectGitFileFilter(path: string): void {
    this.gitSelectedPath = path;
    this.refreshGitReview(this.gitStagedMode, path.length > 0 ? path : null);
    this.triggerHaptic(6);
  }

  public refreshGitReview(staged: boolean, path: string | null): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      this.bridge.fetchGitStatus(this.selectedHostId, this.activeCwd);
      this.bridge.fetchGitDiff(this.selectedHostId, this.activeCwd, path, staged);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'refreshGitReview failed', err as Object);
    }
    this.reloadGitDiff(this.activeCwd);
  }

  public reloadGitDiff(cwd: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      const pathOpt = this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null;
      const gr = JSON.parse(this.bridge.gitReviewJson(this.selectedHostId, cwd, pathOpt)) as GitReviewDto;
      this.gitStatus = gr.status;
      this.gitDiffFiles = gr.diff_files;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'reloadGitDiff failed', err as Object);
    }
  }

  public totalDiffFileCount(): number {
    const source = this.gitDiffFiles.length > 0 ? this.gitDiffFiles : this.sessionDiffs;
    return source.length;
  }

  public activeTerminalCount(): number {
    return this.currentHostDetail !== null ? this.currentHostDetail.terminals.length : 0;
  }

  public openFullGitDiffSheet(): void {
    this.refreshGitReview(
      this.gitStagedMode,
      this.gitSelectedPath.length > 0 ? this.gitSelectedPath : null
    );
    this.showGitDiffSheet = true;
    this.triggerHaptic(8);
  }

  // Detached PTY Multi-Terminal Operations

  public inspectGitDiffForCwd(cwd: string): void {
    if (cwd.trim().length > 0) {
      this.setActiveCwd(cwd.trim());
    }
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.openGitInspector('');
  }

  public openPtyTerminalInCwd(cwd: string): void {
    const clean = cwd.trim();
    if (clean.length > 0) {
      this.setActiveCwd(clean);
    }
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.showPtySheet = true;
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      const detail = this.currentHostDetail;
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
        this.attachTerminal(matchedTermId, 1);
      } else {
        this.startNewTerminal();
      }
    }
    this.triggerHaptic(10);
  }

  public openPtyTerminal(): void {
    this.showPtySheet = true;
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
    this.triggerHaptic(10);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(8);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(8);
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
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return null;
    }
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
      this.showToast((err as Error).message, true);
      return null;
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

  public askSideQuestion(question: string, contextSummary?: string): string {
    const cleanQ = question.trim();
    if (this.bridge === null || this.selectedHostId.length === 0 || cleanQ.length === 0) {
      return '';
    }
    this.sideQuestionGen += 1;
    const gen = this.sideQuestionGen;
    this.showSideQuestionSheet = true;
    this.sideQuestionActive = true;
    this.sideQuestionStreaming = true;
    this.sideQuestionPrompt = cleanQ;
    this.sideQuestionAnswer = '';
    this.sideQuestionError = '';

    const resolvedContext = contextSummary !== undefined
      ? contextSummary
      : (this.selectedAgentId.length > 0 ? this.buildSideQuestionContext(4000) : '');
    const req: AskSideQuestionRequestDto = {
      host_id: this.selectedHostId,
      agent_id: this.selectedAgentId.length > 0 ? this.selectedAgentId : null,
      cwd: this.activeCwd,
      provider: this.composerProvider,
      model: this.composerModel.trim().length > 0 ? this.composerModel.trim() : null,
      question: cleanQ,
      context_summary: resolvedContext.length > 0 ? resolvedContext : null
    };
    try {
      return this.bridge.askSideQuestion(JSON.stringify(req), (err: Error | null, eventJson: string) => {
        if (gen !== this.sideQuestionGen) {
          return;
        }
        if (err !== null && err !== undefined) {
          this.sideQuestionError = err.message;
          this.sideQuestionStreaming = false;
          return;
        }
        if (eventJson === undefined || eventJson === null || eventJson.length === 0) {
          return;
        }
        try {
          const ev = JSON.parse(eventJson) as SideQuestionEnvelopeDto;
          if (ev.Delta !== undefined) {
            this.sideQuestionAnswer += ev.Delta.text_delta ?? '';
          } else if (ev.Done !== undefined) {
            const full = ev.Done.full_text ?? '';
            if (full.length > 0) {
              this.sideQuestionAnswer = full;
            }
            const errMsg = ev.Done.error ?? '';
            if (errMsg.length > 0) {
              this.sideQuestionError = errMsg;
            }
            this.sideQuestionStreaming = false;
          } else {
            if (ev.text_delta !== undefined && ev.text_delta.length > 0) {
              this.sideQuestionAnswer += ev.text_delta;
            }
            if (ev.full_text !== undefined && ev.full_text.length > 0) {
              this.sideQuestionAnswer = ev.full_text;
              this.sideQuestionStreaming = false;
            }
            if (ev.error !== undefined && ev.error !== null && ev.error.length > 0) {
              this.sideQuestionError = ev.error;
              this.sideQuestionStreaming = false;
            }
            if (ev.kind === 'done') {
              this.sideQuestionStreaming = false;
            }
          }
        } catch (parseErr) {
          orbitLogWarn('OrbitStore', 'askSideQuestion event parse failed', parseErr as Object);
        }
      });
    } catch (err) {
      orbitLogWarn('OrbitStore', 'askSideQuestion failed', err as Object);
      if (gen === this.sideQuestionGen) {
        this.sideQuestionError = (err as Error).message;
        this.sideQuestionStreaming = false;
      }
      return '';
    }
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
    isDark: boolean
  ): Promise<RenderDiagramViewDto | null> {
    if (this.bridge === null || kind.length === 0) {
      return null;
    }
    const themeStr = isDark ? 'dark' : 'light';
    const cacheKey = `${kind}::${themeStr}::${source}`;
    const hit = this.diagramRenderCache.get(cacheKey);
    if (hit !== undefined) {
      return hit;
    }
    const req: RenderDiagramRequestDto = {
      kind: kind,
      source: source,
      theme: themeStr
    };
    try {
      const json = await this.bridge.renderDiagramJson(JSON.stringify(req));
      const view = JSON.parse(json) as RenderDiagramViewDto;
      if (this.diagramRenderOrder.length >= 96) {
        const oldest = this.diagramRenderOrder.shift();
        if (oldest !== undefined) {
          this.diagramRenderCache.delete(oldest);
        }
      }
      this.diagramRenderCache.set(cacheKey, view);
      this.diagramRenderOrder.push(cacheKey);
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
    }
    this.showToast(next ? 'Fast Mode enabled' : 'Fast Mode disabled', false);
    this.triggerHaptic(8);
  }

  public async forkCurrentSession(useWorktree: boolean): Promise<void> {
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
    const req: ForkAgentRequestDto = {
      host_id: hostId,
      source_agent_id: this.selectedAgentId,
      up_to_seq: null,
      target: useWorktree
        ? { kind: 'new_worktree', branch: null, base_ref: null }
        : { kind: 'same_directory' },
      title: null,
      initial_prompt: null
    };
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
      this.triggerHaptic(14);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'forkAgentJson failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Fork failed', true);
      }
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
        `Copied Markdown (${exported.turn_count} turns)`
      );
    } catch (err) {
      orbitLogWarn('OrbitStore', 'exportAgentTranscriptJson failed', err as Object);
      this.showToast((err as Error).message || 'Export failed', true);
    }
  }

  // 2. Side Question (`/btw`) Sheet

  public openSideQuestionSheet(): void {
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.showSideQuestionSheet = true;
    this.triggerHaptic(8);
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
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    if (this.bridge !== null && this.selectedHostId.length > 0) {
      this.reloadHost(this.selectedHostId);
    }
    this.showArchivedSessionsSheet = true;
    this.triggerHaptic(8);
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

  public unarchiveSession(agentId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || agentId.length === 0) {
      return;
    }
    try {
      this.bridge.unarchiveAgent(this.selectedHostId, agentId);
      this.reloadHost(this.selectedHostId);
      this.showToast('Session restored', false);
      this.triggerHaptic(10);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'unarchiveSession failed', err as Object);
      this.showToast('Failed to restore session', true);
    }
  }

  public deleteSessionPermanently(agentId: string): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || agentId.length === 0) {
      return;
    }
    try {
      this.bridge.deleteAgent(this.selectedHostId, agentId);
      this.disposeDraftExtrasForScope(this.selectedHostId, agentId);
      if (this.selectedAgentId === agentId) {
        this.startNewSessionDraft();
      }
      this.reloadHost(this.selectedHostId);
      this.showToast('Session deleted', false);
      this.triggerHaptic(12);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'deleteSessionPermanently failed', err as Object);
      this.showToast('Failed to delete session', true);
    }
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
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.showWorkspaceBoardSheet = true;
    this.triggerHaptic(8);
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
      this.triggerHaptic(10);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'saveWorkspaceBoard failed', err as Object);
      this.showToast('Failed to save BOARD.md', true);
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
      mode: normalizeModeSlug(this.composerMode),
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
      this.triggerHaptic(12);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'spawnWorkspacePeer failed', err as Object);
      this.showToast((err as Error).message || 'Failed to spawn peer', true);
      return false;
    }
  }

  // 5. Automations: Schedules, Conditional Timers, Goals, Monitors & Workflows

  public openAutomationsSheet(): void {
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.showAutomationsSheet = true;
    this.triggerHaptic(8);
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
      mode: normalizeModeSlug(this.composerMode),
      worktree: useWorktree,
      archive_on_finish: true,
      max_runs: null
    };
    try {
      this.bridge.createScheduleJson(JSON.stringify(payload));
      this.showToast(`Created schedule "${cleanName}"`, false);
      this.bridge.refreshHost(this.selectedHostId);
      this.triggerHaptic(12);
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
      this.triggerHaptic(8);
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
      this.triggerHaptic(8);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(10);
      await this.refreshAutomations();
    } catch (err) {
      orbitLogWarn('OrbitStore', 'fireConditionalTimerNow failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to fire timer', true);
      }
    }
  }

  public async controlGoalRun(goalId: string, action: string): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || goalId.length === 0) {
      return;
    }
    const hostId = this.selectedHostId;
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
      this.pendingServerGoalByKey.delete(vKey);
      this.bumpGoalCommittedVersion(hostId, goalId);
      writeCommitted = true;
      const label = action === 'pause'
        ? 'Goal paused'
        : (action === 'resume' ? 'Goal resumed' : (action === 'cancel' ? 'Goal stopped' : 'Goal verifying'));
      this.showToast(label, false);
      this.triggerHaptic(10);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'controlGoalRun failed', err as Object);
      if (this.selectedHostId === hostId) {
        this.showToast((err as Error).message || 'Failed to update goal', true);
      }
    } finally {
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(12);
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
      this.triggerHaptic(12);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(6);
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
      this.triggerHaptic(10);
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
    this.pushPrefs = nextPrefs;
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    try {
      await this.bridge.updatePushPreferencesJson(this.selectedHostId, JSON.stringify(nextPrefs));
      this.showToast('Push preferences updated', false);
      this.triggerHaptic(6);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'updatePushPreferencesJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to update push preferences', true);
    }
  }

  public async sendTestPushNotification(): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      this.showToast('Connect a host first', true);
      return;
    }
    try {
      const deviceId = this.prefsStore.getOrCreateDeviceId();
      await this.bridge.testPushNotificationJson(this.selectedHostId, deviceId);
      this.showToast('Test push sent from host', false);
      this.triggerHaptic(10);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'testPushNotificationJson failed', err as Object);
      this.showToast((err as Error).message || 'Test push failed', true);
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
    this.triggerHaptic(10);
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
    this.showGlobalOverview = true;
    this.personalAgentStore.refreshBriefing(true);
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.triggerHaptic(6);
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
      this.triggerHaptic(10);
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

  public async approveSafeBatchPermissions(): Promise<void> {
    if (this.bridge === null) {
      return;
    }
    const decisions = this.personalAgentStore.needsYou;
    const byHost: Map<string, PermissionBatchItemDto[]> = new Map<string, PermissionBatchItemDto[]>();
    for (let i = 0; i < decisions.length; i++) {
      const item = decisions[i];
      if (!item.batch_eligible || item.human_only || item.request_id === null || item.request_id.length === 0) {
        continue;
      }
      const existing = byHost.get(item.host_id) ?? [];
      existing.push({
        agent_id: item.agent_id,
        permission_request_id: item.request_id
      });
      byHost.set(item.host_id, existing);
    }
    if (byHost.size === 0) {
      this.showToast('No batch-eligible approvals available', false);
      return;
    }
    let resolvedTotal = 0;
    const hostIds = Array.from(byHost.keys());
    for (let i = 0; i < hostIds.length; i++) {
      const hid = hostIds[i];
      const batch = byHost.get(hid) ?? [];
      if (batch.length === 0) {
        continue;
      }
      try {
        await this.bridge.resolvePermissionsBatchJson(hid, JSON.stringify(batch), 'allow');
        resolvedTotal += batch.length;
      } catch (err) {
        orbitLogWarn('OrbitStore', `resolvePermissionsBatchJson failed on ${hid}`, err as Object);
      }
    }
    this.reloadFleetAsync();
    this.personalAgentStore.refreshBriefing(true);
    if (this.selectedAgentId.length > 0) {
      this.reloadStage();
    }
    if (resolvedTotal > 0) {
      this.showToast(`Approved ${resolvedTotal} safe request${resolvedTotal === 1 ? '' : 's'}`, false);
      this.triggerHaptic(14);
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
        this.selectHost(targetRouter.host_id);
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
    if (this.isVoiceRecording) {
      this.finishVoiceDictation();
      return;
    }
    this.voiceInterimTranscript = '';
    this.voiceElapsedSeconds = 0;
    this.triggerHaptic(10);
    this.voiceController.start(context, {
      onPartialResult: (partial: string): void => {
        this.voiceInterimTranscript = partial;
      },
      onFinalResult: (finalText: string): void => {
        this.stopVoiceTimer();
        this.isVoiceRecording = false;
        this.voiceInterimTranscript = '';
        const clean = finalText.trim();
        if (clean.length > 0) {
          const prefix = this.composerText.trim().length > 0 ? `${this.composerText.trimEnd()} ` : '';
          this.composerText = `${prefix}${clean}`;
          this.composerHasVoiceOrigin = true;
          this.triggerHaptic(8);
        }
      },
      onStateChanged: (recording: boolean): void => {
        this.isVoiceRecording = recording;
        if (recording) {
          this.startVoiceTimer();
        } else {
          this.stopVoiceTimer();
        }
      },
      onError: (msg: string): void => {
        this.stopVoiceTimer();
        this.isVoiceRecording = false;
        this.voiceInterimTranscript = '';
        this.showToast(msg, true);
      }
    }).catch((err: Object) => {
      this.stopVoiceTimer();
      this.isVoiceRecording = false;
      orbitLogWarn('OrbitStore', 'startVoiceDictation error', err);
    });
  }

  public finishVoiceDictation(): void {
    const pending = this.voiceController.finish().trim();
    const candidate = pending.length > 0 ? pending : this.voiceInterimTranscript.trim();
    this.stopVoiceTimer();
    this.isVoiceRecording = false;
    this.voiceInterimTranscript = '';
    if (candidate.length > 0) {
      const prefix = this.composerText.trim().length > 0 ? `${this.composerText.trimEnd()} ` : '';
      this.composerText = `${prefix}${candidate}`;
      this.composerHasVoiceOrigin = true;
      this.triggerHaptic(10);
    }
  }

  public cancelVoiceDictation(): void {
    this.voiceController.cancel();
    this.stopVoiceTimer();
    this.isVoiceRecording = false;
    this.voiceInterimTranscript = '';
    this.triggerHaptic(6);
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
    if (active === null || active.loadingOlder) {
      return 0;
    }
    const inserted = this.stageStore.loadOlder(active);
    if (inserted > 0) {
      this.triggerHaptic(6);
    }
    return inserted;
  }

  public async resolvePlanApproval(
    requestId: string,
    action: string,
    editedPlanMarkdown: string | null,
    feedback: string | null,
    targetMode: string
  ): Promise<boolean> {
    if (
      this.bridge === null ||
      this.selectedHostId.length === 0 ||
      this.selectedAgentId.length === 0
    ) {
      return false;
    }
    try {
      await this.bridge.resolvePlanApprovalJson(
        this.selectedHostId,
        this.selectedAgentId,
        requestId,
        JSON.stringify(action),
        editedPlanMarkdown,
        feedback,
        JSON.stringify(targetMode)
      );
      if (this.stageStore.activeSession !== null) {
        this.stageStore.activeSession.pendingPlanApproval = null;
      }
      this.stageStore.activePendingPlanApproval = null;
      this.reloadStage();
      this.showToast(
        action === 'approve_and_build'
          ? 'Plan approved · Building'
          : (action === 'request_changes' ? 'Requested plan revisions' : 'Plan dismissed'),
        false
      );
      this.triggerHaptic(12);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'resolvePlanApprovalJson failed', err as Object);
      this.showToast((err as Error).message || 'Plan resolution failed', true);
      return false;
    }
  }

  public interruptAndContinueCurrentAgent(): void {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    try {
      this.bridge.interruptAgentAndContinue(this.selectedHostId, this.selectedAgentId);
      this.showToast('Interrupted & continuing turn', false);
      this.triggerHaptic(12);
    } catch (err) {
      orbitLogWarn('OrbitStore', 'interruptAgentAndContinue failed', err as Object);
      this.showToast((err as Error).message || 'Interrupt failed', true);
    }
  }

  public async refreshSessionUsage(): Promise<void> {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      this.activeSessionUsage = null;
      return;
    }
    try {
      const json = await this.bridge.getSessionUsageJson(this.selectedHostId, this.selectedAgentId);
      this.activeSessionUsage = JSON.parse(json) as SessionUsageDto;
    } catch (_err) {
      this.activeSessionUsage = null;
    }
  }

  public inspectSubagent(sub: SessionSubagentEntryDto): void {
    if (sub.child_agent_id !== null && sub.child_agent_id.length > 0) {
      this.selectAgent(sub.child_agent_id);
      return;
    }
    const subId = (sub.provider_subagent_id !== undefined && sub.provider_subagent_id !== null && sub.provider_subagent_id.length > 0)
      ? sub.provider_subagent_id
      : sub.id;
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
      return;
    }
    this.inspectedSubagentId = subId;
    this.inspectedSubagentTitle = sub.role.length > 0 ? sub.role : 'Subagent';
    this.inspectedSubagentItems = [];
    this.showSubagentSheet = true;
    try {
      this.bridge.openProviderSubagentTimeline(this.selectedHostId, this.selectedAgentId, subId);
      const raw = this.bridge.providerSubagentTimelineJson(this.selectedHostId, this.selectedAgentId, subId);
      const parsed = JSON.parse(raw) as ProviderSubagentTimelineDto;
      this.inspectedSubagentItems = parsed.items ?? [];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'providerSubagentTimelineJson failed', err as Object);
    }
    this.triggerHaptic(8);
  }

  // 11. File Explorer & Code Viewer (Read / Edit / Create / Rename / Delete)

  public openFileExplorer(initialPath?: string): void {
    this.ensureWorkspaceFilesLoaded();
    this.showFileExplorerSheet = true;
    if (initialPath !== undefined && initialPath.trim().length > 0) {
      this.openWorkspaceFileInViewer(initialPath.trim());
    }
    this.triggerHaptic(8);
  }

  public async openWorkspaceFileInViewer(path: string): Promise<void> {
    this.inspectedFilePath = path;
    this.fileExplorerBusy = true;
    try {
      const view = await this.readWorkspaceFile(path);
      this.inspectedFileView = view;
    } finally {
      this.fileExplorerBusy = false;
    }
  }

  public async saveWorkspaceFile(path: string, content: string): Promise<boolean> {
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.fileExplorerBusy = true;
    try {
      const req: WriteWorkspaceFileRequestDto = {
        host_id: this.selectedHostId,
        cwd: this.activeCwd,
        path: path,
        content: content,
        expected_etag: null,
        force: true
      };
      await this.bridge.writeWorkspaceFileJson(JSON.stringify(req));
      await this.openWorkspaceFileInViewer(path);
      this.showToast(`Saved ${basenameOfPath(path)}`, false);
      this.triggerHaptic(10);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'writeWorkspaceFileJson failed', err as Object);
      this.showToast((err as Error).message || 'Save failed', true);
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
      this.triggerHaptic(8);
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitStagePathsJson(this.selectedHostId, this.activeCwd, paths, all);
      this.pullRefreshGitReview();
      this.showToast(all ? 'Staged all changes' : 'Staged file', false);
      this.triggerHaptic(8);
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitUnstagePathsJson(this.selectedHostId, this.activeCwd, paths, all);
      this.pullRefreshGitReview();
      this.showToast(all ? 'Unstaged all changes' : 'Unstaged file', false);
      this.triggerHaptic(8);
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return '';
    }
    this.gitWriteBusy = true;
    try {
      const json = await this.bridge.gitGenerateCommitMessageJson(this.selectedHostId, this.activeCwd);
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
    if (this.bridge === null || this.selectedHostId.length === 0 || clean.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      const json = await this.bridge.gitCommitJson(this.selectedHostId, this.activeCwd, clean, amend);
      const res = JSON.parse(json) as GitCommitResultDto;
      this.pullRefreshGitReview();
      this.refreshGitCollabStatus();
      this.showToast(`Committed ${res.short_sha}`, false);
      this.triggerHaptic(12);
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return;
    }
    const hid = this.selectedHostId;
    const cwd = this.activeCwd;
    try {
      const prJson = await this.bridge.gitPrStatusJson(hid, cwd);
      this.gitPrStatus = JSON.parse(prJson) as GitPrStatusDto;
    } catch (_e) {
      this.gitPrStatus = null;
    }
    try {
      const stashJson = await this.bridge.gitStashListJson(hid, cwd);
      this.gitStashes = JSON.parse(stashJson) as GitStashEntryDto[];
    } catch (_e) {
      this.gitStashes = [];
    }
    try {
      const confJson = await this.bridge.gitConflictsJson(hid, cwd);
      this.gitConflicts = JSON.parse(confJson) as GitConflictEntryDto[];
    } catch (_e) {
      this.gitConflicts = [];
    }
    try {
      const rebJson = await this.bridge.gitRebaseStatusJson(hid, cwd);
      this.gitRebaseStatus = JSON.parse(rebJson) as GitRebaseStatusDto;
    } catch (_e) {
      this.gitRebaseStatus = null;
    }
  }

  public async gitCreatePr(
    title: string,
    body: string,
    base: string | null,
    draft: boolean
  ): Promise<GitCreatePrResultDto | null> {
    if (this.bridge === null || this.selectedHostId.length === 0 || title.trim().length === 0) {
      return null;
    }
    this.gitWriteBusy = true;
    try {
      const json = await this.bridge.gitCreatePrJson(
        this.selectedHostId,
        this.activeCwd,
        title.trim(),
        body.trim(),
        base !== null && base.trim().length > 0 ? base.trim() : null,
        draft
      );
      const res = JSON.parse(json) as GitCreatePrResultDto;
      this.refreshGitCollabStatus();
      this.showToast(`Created PR: ${res.title}`, false);
      this.triggerHaptic(12);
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitStashSaveJson(this.selectedHostId, this.activeCwd, message, includeUntracked);
      this.pullRefreshGitReview();
      this.refreshGitCollabStatus();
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitStashPopJson(this.selectedHostId, this.activeCwd, stashRef, expectedOid);
      this.pullRefreshGitReview();
      this.refreshGitCollabStatus();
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitRebaseContinueJson(this.selectedHostId, this.activeCwd);
      this.pullRefreshGitReview();
      this.refreshGitCollabStatus();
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
    if (this.bridge === null || this.selectedHostId.length === 0) {
      return false;
    }
    this.gitWriteBusy = true;
    try {
      await this.bridge.gitRebaseAbortJson(this.selectedHostId, this.activeCwd);
      this.pullRefreshGitReview();
      this.refreshGitCollabStatus();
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

  public openGlobalSearch(): void {
    this.showGlobalSearchSheet = true;
    if (this.windowWidthVp < OrbitTokens.BP_FOLDABLE_MIN) {
      this.sidebarOpen = false;
    }
    this.triggerHaptic(8);
  }

  public runLocalGlobalSearch(query: string): void {
    this.globalSearchQuery = query;
    const clean = query.trim();
    if (this.bridge === null || clean.length === 0) {
      this.globalSearchHits = [];
      this.globalSearchRemoteQueried = 0;
      this.globalSearchRemoteFailed = 0;
      return;
    }
    try {
      const json = this.bridge.searchMessagesJson(clean, 40);
      this.globalSearchHits = JSON.parse(json) as ConversationSearchHitDto[];
    } catch (err) {
      orbitLogWarn('OrbitStore', 'searchMessagesJson failed', err as Object);
    }
  }

  public async runRemoteGlobalSearch(query: string): Promise<void> {
    const clean = query.trim();
    this.globalSearchQuery = query;
    if (this.bridge === null || clean.length === 0) {
      return;
    }
    this.globalSearchBusy = true;
    try {
      const req: SearchMessagesRequestDto = {
        query: clean,
        host_id: null,
        agent_id: null,
        limit: 50
      };
      const json = await this.bridge.searchMessagesRemoteJson(JSON.stringify(req));
      const res = JSON.parse(json) as SearchMessagesResponseDto;
      this.globalSearchHits = res.hits ?? [];
      this.globalSearchRemoteQueried = res.remote_hosts_queried ?? 0;
      this.globalSearchRemoteFailed = res.remote_hosts_failed ?? 0;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'searchMessagesRemoteJson failed', err as Object);
      this.showToast((err as Error).message || 'Remote search failed', true);
    } finally {
      this.globalSearchBusy = false;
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
    this.showRouterMeshSheet = true;
    this.refreshRouterAndMesh();
    this.triggerHaptic(8);
  }

  public async refreshRouterAndMesh(): Promise<void> {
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

  public async loadRouterStatusForHost(hostId: string): Promise<void> {
    if (this.bridge === null || hostId.length === 0) {
      return;
    }
    try {
      const json = await this.bridge.getRouterConfigJson(hostId);
      this.activeRouterStatus = JSON.parse(json) as RouterStatusSnapshotDto;
      this.primaryRouterHostId = hostId;
      this.prefsStore.setPrimaryRouterHostId(hostId);
    } catch (err) {
      orbitLogWarn('OrbitStore', `getRouterConfigJson failed for ${hostId}`, err as Object);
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
    this.routerMeshBusy = true;
    try {
      const json = await this.bridge.updateRouterConfigJson(
        hostId,
        JSON.stringify(config),
        null,
        activate
      );
      this.activeRouterStatus = JSON.parse(json) as RouterStatusSnapshotDto;
      this.primaryRouterHostId = hostId;
      this.prefsStore.setPrimaryRouterHostId(hostId);
      this.showToast('Personal Router policy saved', false);
      this.triggerHaptic(10);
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
      this.triggerHaptic(6);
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
      this.triggerHaptic(14);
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
      this.triggerHaptic(8);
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
        this.triggerHaptic(14);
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
      this.triggerHaptic(12);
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
    try {
      const condObj: TimerConditionDto = { kind: conditionKind };
      const condJson = JSON.stringify(condObj);
      await this.bridge.createTimerJson(
        this.selectedHostId,
        this.selectedAgentId,
        Math.max(10, Math.round(durationSeconds)),
        cleanPrompt,
        condJson
      );
      await this.refreshAutomations();
      this.showToast('Conditional timer armed', false);
      this.triggerHaptic(10);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createTimerJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to arm timer', true);
      return false;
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
    try {
      const req: StartGoalRunRequestDto = {
        host_id: this.selectedHostId,
        agent_id: this.selectedAgentId,
        objective: cleanObj,
        criteria: criteriaLines,
        verify_command: verifyCmd !== null && verifyCmd.trim().length > 0 ? verifyCmd.trim() : null,
        max_iterations: Math.max(1, maxIterations),
        max_duration_secs: 7200
      };
      await this.bridge.startGoalJson(JSON.stringify(req));
      await this.refreshAutomations();
      this.showToast('Goal loop started', false);
      this.triggerHaptic(10);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startGoalJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to start goal', true);
      return false;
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
    try {
      const req: StartMonitorWatchRequestDto = {
        host_id: this.selectedHostId,
        agent_id: this.selectedAgentId,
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
      this.triggerHaptic(10);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'createMonitorJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to start monitor', true);
      return false;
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
    try {
      const step: DagStepSpecDto = {
        step_id: 'step_1',
        name: cleanName,
        prompt: cleanPrompt,
        depends_on: []
      };
      const req: StartDagWorkflowRequestDto = {
        host_id: this.selectedHostId,
        name: cleanName,
        cwd: this.activeCwd,
        steps: [step],
        default_provider: this.composerProvider,
        default_mode: this.composerMode,
        max_concurrency: 2
      };
      await this.bridge.startWorkflowJson(JSON.stringify(req));
      await this.refreshAutomations();
      this.showToast('Workflow started', false);
      this.triggerHaptic(10);
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'startWorkflowJson failed', err as Object);
      this.showToast((err as Error).message || 'Failed to start workflow', true);
      return false;
    }
  }

  // 17. Transcript Export (Markdown / JSON / HTML)

  public openExportTranscriptSheet(): void {
    this.showExportTranscriptSheet = true;
    this.triggerHaptic(8);
  }

  public exportCurrentSessionTranscript(
    format: string,
    includeThinking: boolean,
    includeTools: boolean,
    includeTimestamps: boolean
  ): ExportedTranscriptDto | null {
    if (this.bridge === null || this.selectedHostId.length === 0 || this.selectedAgentId.length === 0) {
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
        this.selectedHostId,
        this.selectedAgentId,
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

  public syncLiveClockState(): void {
    const shouldTick = this.isActiveAgentRunning();
    if (shouldTick) {
      this.liveClockSec = Math.floor(Date.now() / 1000);
      if (this.liveClockTimerId === -1) {
        this.liveClockTimerId = setInterval(() => {
          this.liveClockSec = Math.floor(Date.now() / 1000);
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

  public setActiveTurnSendBehavior(behavior: ActiveTurnSendBehavior): void {
    this.activeTurnSendBehavior = behavior;
    this.prefsStore.setActiveTurnSendBehavior(behavior);
    this.triggerHaptic(6);
  }

  public selectAgentOnHost(hostId: string, agentId: string): void {
    const cleanAgent = agentId.trim();
    if (cleanAgent.length === 0) {
      return;
    }
    const cleanHost = hostId.trim();
    if (cleanHost.length > 0 && cleanHost !== this.selectedHostId) {
      this.selectHost(cleanHost);
    }
    this.selectAgent(cleanAgent);
  }

  public findRouterRecommendation(
    requestId: string,
    agentId?: string
  ): RouterRecommendationDto | null {
    const cleanId = requestId.trim();
    if (cleanId.length === 0 || this.currentHostDetail === null) {
      return null;
    }
    const cleanAgent = (agentId ?? this.selectedAgentId).trim();
    const summaries: PendingPermissionSummaryDto[] = this.currentHostDetail.pending_permissions ?? [];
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
  ): void {
    if (svg.trim().length === 0) {
      return;
    }
    this.webviewLightboxKind = 'diagram';
    this.webviewLightboxTitle = title;
    this.webviewLightboxSource = source;
    this.webviewLightboxHtml = buildDiagramLightboxHtml(svg, isDark);
    this.webviewLightboxVisible = true;
    this.triggerHaptic(6);
  }

  public openMathLightbox(tex: string, mathMl: string, isDark: boolean): void {
    this.webviewLightboxKind = 'math';
    this.webviewLightboxTitle = 'Formula';
    this.webviewLightboxSource = tex;
    this.webviewLightboxHtml = buildMathLightboxHtml(tex, mathMl, isDark);
    this.webviewLightboxVisible = true;
    this.triggerHaptic(6);
  }

  public closeWebviewLightbox(): void {
    if (this.webviewLightboxVisible) {
      this.webviewLightboxVisible = false;
    }
    this.webviewLightboxHtml = '';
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
      wantsInterrupt: behavior === 'interrupt',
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
      this.composerStore.clearActiveDraft(true);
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
      behavior: mode === 'interrupt' ? 'interrupt' : 'steer',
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
      }
      this.showToast(mode === 'interrupt' ? 'Interrupted & sent prompt' : 'Steering active turn', false);
      this.triggerHaptic(14);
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
    this.triggerHaptic(6);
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
    const nextIdx = idx + delta;
    if (nextIdx < 0 || nextIdx >= items.length) {
      return;
    }
    const ids: string[] = [];
    for (let i = 0; i < items.length; i++) {
      ids.push(items[i].id);
    }
    const moved = ids[idx];
    ids[idx] = ids[nextIdx];
    ids[nextIdx] = moved;
    void this.reorderQueuedPrompts(ids);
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
      this.triggerHaptic(12);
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
    this.triggerHaptic(12);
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
      this.triggerHaptic(10);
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
      this.triggerHaptic(10);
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
      return parsed;
    } catch (_err) {
      if (curSeq === this.contextOccupancySeq) {
        this.contextOccupancy = null;
        this.contextOccupancyHostId = '';
        this.contextOccupancyAgentId = '';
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
      this.showToast('Resolve pending approval before compacting context', false);
      return false;
    }
    this.compactContextBusy = true;
    try {
      await this.bridge.compactAgentContextJson(hostId, agentId);
      this.showToast('Compacting context…', false);
      this.triggerHaptic(12);
      if (this.selectedHostId === hostId && this.selectedAgentId === agentId) {
        this.reloadStage();
        void this.refreshContextOccupancy();
      }
      return true;
    } catch (err) {
      orbitLogWarn('OrbitStore', 'compactAgentContextJson failed', err as Object);
      this.showToast((err as Error).message || 'Context compaction failed', true);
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
      this.triggerHaptic(8);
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
        this.triggerHaptic(10);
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
}
