import Combine
import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - Orbit iOS Store

@MainActor
public final class OrbitIosStore: ObservableObject {
    // High-frequency isolated observable slices (prevent stage/PTY ticks from invalidating unrelated UI)
    public let stageState = OrbitStageStreamState()
    public let terminalState = OrbitTerminalState()

    // Fleet & Host State
    @Published public internal(set) var hosts: [FfiHostCard] = [] {
        didSet {
            refreshCachedActiveScheduleCount()
            OrbitPromptImageCache.shared.localHostIds = Set(
                hosts.lazy.filter(\.isLocal).map(\.hostId)
            )
        }
    }
    @Published public internal(set) var projects: [FfiClientProject] = []
    @Published public internal(set) var projectOrder: [String] = []
    @Published public internal(set) var totalPendingApprovals: UInt32 = 0
    @Published public var selectedHostId: String? {
        didSet {
            OrbitPromptImageCache.shared.activeHostId = selectedHostId ?? ""
            if oldValue != selectedHostId {
                hostSelectionEpoch &+= 1
                if currentHostDetail?.host.hostId != selectedHostId {
                    currentHostDetail = selectedHostId.flatMap { hostDetailsByHostId[$0] }
                }
                clearWorkspaceFilesSelection()
                stageState.cancelOlderTurnsLoading()
            }
        }
    }
    @Published var presentedNativeMedia: OrbitNativeMediaPresentation? = nil
    @Published var presentedDirectImageGallery: PromptImageGalleryPresentation? = nil
    public internal(set) var hostSelectionEpoch: UInt64 = 0
    @Published public internal(set) var currentHostDetail: FfiHostDetail?
    @Published public internal(set) var hostDetailsByHostId: [String: FfiHostDetail] = [:]
    @Published public internal(set) var cachedActiveScheduleCount = 0
    var activeScheduleCountsByHostId: [String: Int] = [:]
    public internal(set) var agentStageHostId: String? {
        get { stageState.agentStageHostId }
        set { stageState.setAgentStageHostId(newValue) }
    }
    var agentStageScopeKey: String? = nil

    // Active Session & Stage (`selectedAgentId == nil` means New Session draft)
    var stageSelectionGeneration: UInt64 = 0
    @Published public var selectedAgentId: String? {
        didSet {
            if oldValue != selectedAgentId {
                stageSelectionGeneration &+= 1
                stageState.cancelOlderTurnsLoading()
                refreshStageProjection()
            }
        }
    }
    public internal(set) var agentStage: FfiAgentStage? {
        get { stageState.agentStage }
        set {
            let card = newValue?.agent ?? activeAgent
            let running = card?.isForegroundRunning == true && !(newValue?.turns.isEmpty ?? true)
            let hasLiveBg = newValue?.insights.backgroundTasks.contains(where: { $0.status == .running }) ?? false
            stageState.applyAgentStageAndProjection(
                newValue,
                isLatestTurnActive: running,
                activeTurnKey: stageState.activeTurnKey,
                agentStatusLabel: running ? card?.statusLabel : nil,
                hasLiveBackgroundTasks: running && hasLiveBg,
                stepDisplayMode: stepDisplayMode,
                isPersonalAgentSession: selectedAgentId != nil && card?.isPersonalRouter == true
            )
        }
    }
    public let sidebarState = OrbitSidebarState()
    @Published public internal(set) var sidebarView: FfiFleetSidebar?
    @Published public internal(set) var slashCommands: [FfiSlashCommand] = []

    // Workspace, Files, Git, Terminal
    @Published public var activeCwd: String = "~" {
        didSet {
            if oldValue != activeCwd { gitWriteMetadataGeneration &+= 1 }
            if !OrbitPathLogic.areCanonicalPathsEqual(oldValue, activeCwd) {
                clearWorkspaceFilesSelection()
            }
        }
    }
    @Published public var activeExtraDirs: [String] = []
    @Published public var draftUseWorktree: Bool = false
    @Published public var draftWorkspaceId: String? = nil
    @Published public var draftWorktreeRepoPath: String? = nil
    @Published public internal(set) var workspaceFilesList: [String] = []
    @Published public internal(set) var workspaceFilesScopeKey: String? = nil
    @Published public var activeWorkspaceFilePath: String? = nil
    @Published public var activeWorkspaceFileLine: Int? = nil
    @Published public var activeWorkspaceFileEndLine: Int? = nil
    @Published public var workspaceFileOpenNonce: UInt64 = 0
    @Published public internal(set) var workspaceFileCache: [String: FfiWorkspaceFile] = [:]
    @Published public internal(set) var workspaceFileLoadingPath: String? = nil
    @Published public internal(set) var workspaceFileError: String? = nil
    @Published public internal(set) var gitReview: FfiGitReview?
    @Published public internal(set) var gitStagedDiffCache: [String: [FfiDiffFile]] = [:]
    @Published public internal(set) var gitUnstagedDiffCache: [String: [FfiDiffFile]] = [:]
    var memoryWarningObserver: NSObjectProtocol?
    var lastAppliedStageFingerprint: String?
    var pendingCoalescedStageForceFull = false
    var gitReposInspectionCache: [String: FfiGitReposInspection] = [:]
    var inflightGitReposInspectionKeys: Set<String> = []
    @Published public var gitStagedMode: Bool = false
    @Published public var gitReviewScope: OrbitGitReviewScope = .workingTree
    @Published public var jumpToDiffFilePath: String?
    public internal(set) var terminalScreen: FfiTerminalScreen? {
        get { terminalState.terminalScreen }
        set {
            let tid = selectedHostDetail?.activeTerminalId ?? selectedHostDetail?.terminals.first?.terminalId
            terminalState.setTerminalScreen(newValue, terminalId: tid, hostId: selectedHostId)
        }
    }
    @Published public internal(set) var localDaemonUri: String?
    @Published public internal(set) var pasteboardHasStrings: Bool = false

    // Mission Workspaces, Side Questions, Subagents, Schedules & Updates
    /// Desktop `#182` parity: curated workspaces default collapsed to single rows;
    /// `expandedWorkspaceIds` tracks workspaces explicitly expanded inline.
    @Published public var expandedWorkspaceIds: Set<String> = [] {
        didSet {
            guard oldValue != expandedWorkspaceIds else { return }
            sidebarState.expandedWorkspaceIds = expandedWorkspaceIds
            UserDefaults.standard.set(Array(expandedWorkspaceIds).sorted(), forKey: Self.expandedWorkspaceIdsDefaultsKey)
            guard !isApplyingCloudPrefs else { return }
            scheduleSidebarProjection()
        }
    }
    @Published public var collapsedWorkspaceIds: Set<String> = [] {
        didSet {
            guard oldValue != collapsedWorkspaceIds else { return }
            sidebarState.collapsedWorkspaceIds = collapsedWorkspaceIds
            UserDefaults.standard.set(Array(collapsedWorkspaceIds).sorted(), forKey: Self.collapsedWorkspaceIdsDefaultsKey)
            guard !isApplyingCloudPrefs else { return }
            scheduleSidebarProjection()
        }
    }
    public var lastSelectedAgentByWorkspace: [String: String] = [:]
    public internal(set) var threadManualOrder: [String: [String]] = [:]
    @Published public var collapsedInboxProjectIds: Set<String> = [] {
        didSet {
            guard oldValue != collapsedInboxProjectIds else { return }
            sidebarState.collapsedInboxProjectIds = collapsedInboxProjectIds
            guard !isApplyingCloudPrefs else { return }
            scheduleSidebarProjection()
        }
    }
    @Published public var archivedSubagentKeys: Set<String> = []
    @Published public var padInspectorTab: OrbitPadInspectorTab = .overview
    public let sideQuestionState = OrbitSideQuestionState()
    public var sideQuestionsByScope: [String: [SideQuestionEntry]] {
        get { sideQuestionState.entriesByScope }
        set { sideQuestionState.entriesByScope = newValue }
    }
    public var sideQuestionDraftsByScope: [String: String] {
        get { sideQuestionState.draftsByScope }
        set { sideQuestionState.draftsByScope = newValue }
    }
    @Published public var hostUpgradeStates: [String: HostDaemonUpgradeState] = [:]
    @Published public var dismissedVersionMismatchHosts: Set<String> = []
    @Published public internal(set) var isNetworkOffline: Bool = false
    @Published public var stepDisplayMode: OrbitStepDisplayMode = .defaultMode {
        didSet {
            guard oldValue != stepDisplayMode else { return }
            let nextCoalesce = stepDisplayMode.coalescesExploration
            if coalesceExploration != nextCoalesce {
                coalesceExploration = nextCoalesce
            } else if !isApplyingCloudPrefs {
                refreshStageProjection()
            }
        }
    }
    @Published public var coalesceExploration: Bool = true {
        didSet {
            guard oldValue != coalesceExploration else { return }
            if coalesceExploration != stepDisplayMode.coalescesExploration {
                stepDisplayMode = OrbitStepDisplayMode.fromLegacyCoalesceExploration(coalesceExploration)
            } else if !isApplyingCloudPrefs {
                refreshStageProjection()
            }
        }
    }
    @Published public var defaultPermissionModeRaw: String = "accept_edits"
    var defaultPermissionModeUpdatedAtMs: Int64 = 0
    public var defaultPermissionMode: FfiSessionMode {
        let mode = OrbitFormatters.normalizePermissionMode(Self.sessionModeFromRaw(defaultPermissionModeRaw))
        return mode == .plan ? .acceptEdits : mode
    }
    @Published public var preferredLanguageCode: String = "" {
        didSet {
            if oldValue != preferredLanguageCode && !isApplyingCloudPrefs {
                scheduleSidebarProjection()
            }
        }
    }
    public var preferredLocale: Locale {
        preferredLanguageCode.isEmpty ? .autoupdatingCurrent : Locale(identifier: preferredLanguageCode)
    }
    @Published public var toastIsWarning: Bool = false
    @Published public var renameTarget: OrbitRenameTarget? = nil
    struct ProviderTimelineKey: Hashable {
        let hostId: String
        let parentAgentId: String
        let subagentId: String
        var storageKey: String { "\(hostId)::\(parentAgentId)::\(subagentId)" }
    }

    struct WorkspaceEventsKey: Hashable {
        let hostId: String
        let workspaceId: String
    }

    var providerTimelineRecency: [ProviderTimelineKey] = []
    var providerTimelineReadAt: [ProviderTimelineKey: TimeInterval] = [:]
    var openProviderTimelineByHost: [String: ProviderTimelineKey] = [:]
    var dirtyProviderTimelines: Set<ProviderTimelineKey> = []
    var providerTimelineTasks: [ProviderTimelineKey: Task<Void, Never>] = [:]
    var workspaceEventReadAt: [WorkspaceEventsKey: TimeInterval] = [:]
    var workspaceEventReads: [WorkspaceEventsKey: UUID] = [:]
    var workspaceEventRecency: [WorkspaceEventsKey] = []
    @Published var workspaceEventsCache: [WorkspaceEventsKey: [FfiWorkspaceEvent]] = [:]
    @Published var workspaceBoardsCache: [WorkspaceEventsKey: FfiWorkspaceBoardSnapshot] = [:]
    var absentWorkspaceBoardKeys: Set<WorkspaceEventsKey> = []
    var inflightWorkspaceBoardKeys: Set<WorkspaceEventsKey> = []
    var inflightScheduleRunKeys: Set<String> = []
    var workspaceConflictCounts: [WorkspaceEventsKey: Int] = [:]
    var workspaceFileLoadEpoch: UInt64 = 0
    @Published public internal(set) var hostDefaultComposerSelections: [String: OrbitHostDefaultComposerSelection] = [:]
    var gitDiffRecency: [String] = []

    @Published public internal(set) var subagentTimelinesCache: [String: [FfiProviderSubagentEvent]] = [:]
    @Published public internal(set) var scheduleRunsCache: [String: [FfiScheduleRunRecord]] = [:]
    @Published public var resolvedChildDecisionsByRequestId: [String: String] = [:]
    @Published public var pendingArchiveUndo: OrbitPendingArchiveUndo? = nil
    @Published public var composerUploadStates: [String: OrbitComposerUploadState] = [:]
    @Published public var isGitRepoCache: [String: Bool] = [:]
    public var isStageHydrating: Bool {
        get { stageState.isStageHydrating }
        set { stageState.setIsStageHydrating(newValue) }
    }
    public var activeStageLoadError: String? {
        get { stageState.activeStageLoadError }
        set { stageState.setActiveStageLoadError(newValue) }
    }
    @Published public var subagentInspectorTarget: OrbitSubagentInspectorTarget? = nil
    @Published public var inlineSubagentInspectorTarget: OrbitSubagentInspectorTarget? = nil

    // Shared `@Observable` domain stores (`OrbitAppleKit` Strangler Fig Step 2).
    // Owned alongside legacy `@Published` properties so iOS migrates incrementally with zero regressions
    // while sharing identical persistence/scoping state machines with `apps/macos`.
    public let sidePanelScopeStore = OrbitSidePanelScopeStore()
    public let fleetStore = OrbitFleetStore()
    public let stageStorePool = OrbitStageStorePool()
    public let composerDomainStore = OrbitComposerDomainStore()
    public let timelineChangedSubject = PassthroughSubject<(hostId: String, agentId: String), Never>()
    public let hostChangedSubject = PassthroughSubject<String, Never>()
    @Published var pendingSheetDestinations: [OrbitSheetDestination] = []
    public var pendingSheetDestination: OrbitSheetDestination? { pendingSheetDestinations.first }
    @Published public var isDemoChatMode: Bool = false
    @Published public var stageFindQuery: String = ""
    @Published public var isStageFindBarVisible: Bool = false
    @Published public var jumpToTurnKey: String? = nil
    var activeSideQuestionRequestIds: Set<String> = []
    var workspaceFileCacheOrder: [String] = []
    var isApplyingCloudPrefs: Bool = false
    var composerDraftsByScope: [String: OrbitScopeComposerDraft] = [:]
    var activeComposerScopeKey: String = ""
    var failedUploadPayloadsByContextId: [String: OrbitFailedAttachmentPayload] = [:]

    // Composer State & Live Queueing
    public let composerState = OrbitComposerState()
    public var composerText: String {
        get { composerState.text }
        set { composerState.text = newValue }
    }
    @Published public var selectedProvider: FfiProviderKind = .claudeCode {
        didSet {
            if oldValue != selectedProvider {
                scheduleRefreshResolvedModelSelection()
            }
        }
    }
    @Published public var selectedModel: String? {
        didSet {
            if oldValue != selectedModel {
                scheduleRefreshResolvedModelSelection()
            }
        }
    }
    @Published public var selectedEffort: FfiReasoningEffort? {
        didSet {
            if oldValue != selectedEffort {
                scheduleRefreshResolvedModelSelection()
            }
        }
    }
    @Published public var fastModeEnabled: Bool = false
    @Published public var selectedMode: FfiSessionMode = .acceptEdits
    public var composerBusySubmitMode: OrbitBusySubmitMode {
        get { composerState.busySubmitMode }
        set { composerState.busySubmitMode = newValue }
    }
    public var slashDirective: OrbitSlashDirective? {
        get { composerState.slashDirective }
        set { composerState.slashDirective = newValue }
    }
    var hasUserCustomizedDraftModel: Bool = false
    var draftSelectionsByHostProvider: [String: (modelId: String?, effort: FfiReasoningEffort?)] = [:]
    var remoteSyncedComposerScopesByHost: [String: Set<String>] = [:]
    var remoteDraftGlobalSequence: UInt64 = 0
    var remoteDraftLatestSeqByScope: [String: UInt64] = [:]
    var remoteDraftLatestSnapshotSeqByHost: [String: UInt64] = [:]
    var locallyEditedComposerWireScopes: Set<String> = []
    var maxSeenUserPromptSeqByAgentKey: [String: UInt64] = [:]
    var seenServerQueueIdsByAgentKey: [String: Set<String>] = [:]
    var onlineDraftSyncHostIds: Set<String> = []
    var hasSyncedLiveCatalogDefault: Bool = false
    public var attachedContexts: [ComposerContextItem] {
        get { composerState.attachedContexts }
        set { composerState.attachedContexts = newValue }
    }
    public var registeredInlineMentions: [InlineMentionRegistration] {
        get { composerState.registeredInlineMentions }
        set { composerState.registeredInlineMentions = newValue }
    }
    public var composerFocusNonce: Int {
        get { composerState.focusNonce }
        set { composerState.focusNonce = newValue }
    }
    public var quotedDiffSnippets: [QuotedDiffSnippet] {
        get { composerState.quotedDiffSnippets }
        set { composerState.quotedDiffSnippets = newValue }
    }
    @Published public var queuedPromptsByAgent: [String: [QueuedPromptItem]] = [:]

    // Shell, Drawer Search & Sheet Navigation
    @Published public internal(set) var containerWidth: CGFloat = 0
    @Published public internal(set) var resolvedViewportLayout: OrbitResolvedViewportLayout = OrbitViewportLayoutClassifier.classify(
        OrbitViewportGeometry(width: 393, height: 852, horizontalSizeClass: .compact, verticalSizeClass: .regular)
    )
    @Published public var isDrawerOpen: Bool = false
    @Published public var isPadSidebarCollapsed: Bool = false
    public var expandedMoreProjectIds: Set<String> {
        get { sidebarState.expandedMoreProjectIds }
        set {
            guard sidebarState.expandedMoreProjectIds != newValue else { return }
            sidebarState.expandedMoreProjectIds = newValue
            scheduleSidebarProjection()
        }
    }

    @Published public var drawerSearchQuery: String = "" {
        didSet {
            guard oldValue != drawerSearchQuery else { return }
            sidebarState.drawerSearchQuery = drawerSearchQuery
            sidebarProjectionGeneration &+= 1
            sidebarSearchTask?.cancel()
            sidebarSearchTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                guard let self else { return }
                self.sidebarSearchTask = nil
                self.refreshSidebar()
            }
        }
    }
    @Published public var drawerFilter: OrbitDrawerFilter = .all {
        didSet {
            guard oldValue != drawerFilter else { return }
            UserDefaults.standard.set(drawerFilter.rawValue, forKey: Self.drawerFilterDefaultsKey)
            guard !isApplyingCloudPrefs else { return }
            pushCloudSyncPreferencesPatch(["drawerFilter": drawerFilter.rawValue])
            refreshSidebar()
        }
    }
    @Published public var sidebarProjectSort: OrbitSidebarProjectSort = .recent {
        didSet {
            guard oldValue != sidebarProjectSort else { return }
            UserDefaults.standard.set(sidebarProjectSort.rawValue, forKey: Self.sidebarProjectSortDefaultsKey)
            guard !isApplyingCloudPrefs else { return }
            updateUiPreferencesPatch(FfiClientUiPreferencesPatch(sidebarSortMode: sidebarProjectSort.ffiValue))
            refreshSidebar()
        }
    }
    @Published public var sidebarThreadFilter: OrbitSidebarThreadFilter = .all {
        didSet {
            guard oldValue != sidebarThreadFilter else { return }
            UserDefaults.standard.set(sidebarThreadFilter.rawValue, forKey: Self.sidebarThreadFilterDefaultsKey)
            guard !isApplyingCloudPrefs else { return }
            updateUiPreferencesPatch(FfiClientUiPreferencesPatch(sidebarFilterMode: sidebarThreadFilter.ffiValue))
            refreshSidebar()
        }
    }
    @Published public var collapsedProjectIds: Set<String> = [] {
        didSet {
            guard oldValue != collapsedProjectIds else { return }
            sidebarState.collapsedProjectIds = collapsedProjectIds
            guard !isApplyingCloudPrefs else { return }
            scheduleSidebarProjection()
        }
    }
    @Published public var diffFileFilterQuery: String = ""
    @Published public var isPadDiffInspectorVisible: Bool = false
    @Published public var activeSheet: OrbitSheetDestination?
    @Published public var overviewFocusSection: OrbitStageActivityPrimarySection? = nil
    @Published public var directoryBrowserHostId: String?
    @Published public var directoryBrowserInitialPath: String? = nil
    @Published public var pendingSettingsInitialSection: String?
    @Published public var isModelPickerPresented: Bool = false
    @Published public var isShellModalPresented: Bool = false
    @Published public var isComposerModalPresented: Bool = false
    @Published public var goalEditorRequestNonce: UInt64 = 0
    @Published public var pendingGoalReplaceConfirmation: OrbitGoalReplaceConfirmation? = nil
    @Published public var expandFirstTurnByDefault: Bool = false
    @Published public var expandFirstStepByDefault: Bool = false
    @Published public var expandAllWorkGroupsByDefault: Bool = false
    @Published public var keepStageScrolledToTop: Bool = false
    @Published public internal(set) var demoPendingPermissions: [FfiTimelineItem] = []
    @Published public internal(set) var demoPendingQuestions: [FfiTimelineItem] = []
    @Published public internal(set) var demoPrioritizeQuestion: Bool = false
    @Published public internal(set) var hasDemoComposerLaunch: Bool = false
    @Published public var lastError: String?
    @Published public var toastMessage: String?

    // Zero-Server E2EE Cloud Sync (GitHub Device Flow + Secret Gist)
    @Published public internal(set) var cloudSyncStatus: FfiCloudSyncStatus?
    @Published public internal(set) var cloudSyncBusy: Bool = false
    @Published public var cloudSyncError: String?
    @Published public internal(set) var cloudSyncAuthFlow: FfiCloudAuthFlowStart?
    var cloudDeviceFlowTask: Task<Void, Never>?

    // 5.0 Parity State — Global Overview, Keychain, Push/LiveActivity, 6-Tab Automations, Git Write, Search, Router & Mesh
    @Published public var isShowingGlobalOverview: Bool = false
    @Published public var isShowingPersonalAgentSetup: Bool = false
    @Published public internal(set) var personalAgentBriefing: FfiPersonalAgentBriefing? = nil
    @Published public var dismissedAwayBannerKey: String? = nil
    @Published public var dismissedPlanVersionBySession: [String: String] = [:]
    @Published public var observedLivePlanSessions: Set<String> = []
    @Published public internal(set) var masterKeySource: OrbitKeychain.MasterKeySource? = nil
    @Published public var liveActivitiesEnabled: Bool = true
    @Published public internal(set) var apnsDeviceTokenHex: String? = nil
    @Published public internal(set) var liveActivityTokenHex: String? = nil
    @Published public internal(set) var pushDevicesSnapshot: FfiPushDevicesSnapshot? = nil
    @Published public internal(set) var pushBusy: Bool = false
    @Published public internal(set) var goalRuns: [FfiGoalRunRecord] = []
    @Published public internal(set) var monitorWatches: [FfiMonitorWatchRecord] = []
    @Published public internal(set) var conditionalTimers: [FfiConditionalTimerRecord] = []
    @Published public internal(set) var workflowRuns: [FfiWorkflowRunRecord] = []
    @Published public internal(set) var permissionRules: [PermissionRuleRecord] = []
    @Published public internal(set) var guardianConfigSnapshot: GuardianConfigSnapshotView? = nil
    @Published public internal(set) var automationsLoading: Bool = false
    @Published public internal(set) var gitPrStatus: GitPrStatus? = nil
    @Published public internal(set) var gitStashes: [GitStashEntry] = []
    @Published public internal(set) var gitConflicts: [GitConflictFile] = []
    @Published public internal(set) var gitRebaseStatus: GitRebaseStatus? = nil
    @Published public internal(set) var gitWriteBusy: Bool = false
    @Published public var gitWriteError: String? = nil
    @Published public var globalSearchQuery: String = "" {
        didSet { if oldValue != globalSearchQuery { searchGeneration &+= 1 } }
    }
    @Published public internal(set) var globalSearchHits: [ConversationSearchHit] = []
    @Published public internal(set) var globalSearchRemoteQueried: UInt32 = 0
    @Published public internal(set) var globalSearchRemoteFailed: UInt32 = 0
    @Published public internal(set) var isSearchingGlobal: Bool = false
    @Published public internal(set) var routerHostCandidates: [RouterHostCapabilities] = []
    @Published public internal(set) var syncedPrimaryRouterSelection: FfiPrimaryRouterSelection? = nil
    @Published public internal(set) var routerStatusByHost: [String: RouterStatusSnapshot] = [:]
    @Published public internal(set) var fleetMeshSnapshot: [String: [ConnectedHostSummary]] = [:]
    @Published public internal(set) var routerBusy: Bool = false
    @Published public internal(set) var activeSessionUsage: SessionUsage? = nil
    @Published public internal(set) var activeContextOccupancy: FfiContextOccupancyBreakdown? = nil
    @Published public internal(set) var usageInsights: FfiUsageInsightsSnapshot? = nil
    @Published public var usageInsightsDays: UInt32 = 30
    @Published public internal(set) var personalAgentDraftPrompt: String = ""
    var contextOccupancyFetchEpoch: UInt64 = 0
    var usageInsightsFetchEpoch: UInt64 = 0
    var contextOccupancyPollTask: Task<Void, Never>? = nil
    var lastOccupancyLatestSeq: UInt64 = 0
    var lastOccupancyRunningState: Bool = false
    var lastOccupancyFetchAtMs: Int64 = 0

    // Windowed tail-first pagination & off-main-thread core read/write pipeline
    public internal(set) var stageHasOlderTurns: Bool {
        get { stageState.stageHasOlderTurns }
        set { stageState.setStageHasOlderTurns(newValue) }
    }
    public var isLoadingOlderTurns: Bool { stageState.isLoadingOlderTurns }
    let sidebarReadQueue = DispatchQueue(label: "dev.orbit.ios.sidebar-read", qos: .userInitiated)
    let coreReadQueue = DispatchQueue(label: "dev.orbit.ios.core-read", qos: .userInitiated)
    let stageReadQueue = DispatchQueue(label: "dev.orbit.ios.stage-read", qos: .userInitiated)
    let coreWriteQueue = DispatchQueue(label: "dev.orbit.ios.core-write", qos: .userInitiated)
    let coreRpcQueue = DispatchQueue(label: "dev.orbit.ios.core-rpc", qos: .userInitiated, attributes: .concurrent)
    let localComposerDraftIOQueue = DispatchQueue(label: "dev.orbit.ios.sqlite-draft", qos: .utility)
    let draftPersistQueue = DispatchQueue(label: "dev.orbit.ios.draft-persist", qos: .utility)
    var stageFetchEpoch: UInt64 = 0
    var stageHydrateTimeoutTask: Task<Void, Never>?
    var stageTurnLimit: UInt32 = 24
    var pendingTimelineRefreshWorkItem: DispatchWorkItem?
    var isTimelineRefreshCoalescing = false
    var isStageFetchInFlight = false
    var hasPendingStageFetch = false
    var pendingFullStageFetch = false
    var isAppInBackground = false
    var needsForegroundResync = false
    var needsForegroundUiPrefsResync = false
    var backgroundChangedHostIds: Set<String> = []
    var foregroundGeneration: UInt64 = 0
    var isBatchingModelSelection = false
    var needsModelSelectionRefreshAfterBatch = false
    var postSwitchWorkTask: Task<Void, Never>?
    var lastCompactDrawerSwitchUptime: TimeInterval = 0
    var backgroundFlushTaskId: UIBackgroundTaskIdentifier = .invalid

    @Published public internal(set) var cachedGlobalPendingDecisions: [OrbitGlobalPendingDecision] = []
    @Published public internal(set) var cachedResolvedModelSelection: FfiResolvedModelSelection? = nil
    var resolvedModelSelectionKey: String = ""
    var resolvedModelSelectionEpoch: UInt64 = 0
    var mentionRankGen: UInt64 = 0
    var searchGeneration: UInt64 = 0
    var searchHostId: String?
    var gitWriteMetadataGeneration: UInt64 = 0
    var automationsRefreshGeneration: UInt64 = 0
    var routerRefreshGeneration: UInt64 = 0
    var pushDeviceIdTask: Task<String, Never>?
    var backgroundDecisionRefreshInFlight = false
    var backgroundDecisionRefreshPending = false
    var backgroundDecisionCache: [OrbitDecisionSessionKey: OrbitBackgroundDecisionEntry] = [:]
    var activePendingDecisionItems: [OrbitGlobalPendingDecision] = []

    var fleetFetchEpoch: UInt64 = 0
    var projectReorderGeneration: UInt64 = 0
    var projectReorderRollback: (order: [String], sort: OrbitSidebarProjectSort)?
    var sidebarSearchTask: Task<Void, Never>?
    var sidebarProjectionTask: Task<Void, Never>?
    var sidebarProjectionGeneration: UInt64 = 0
    var sidebarProjectionInFlight = false
    var sidebarRefreshInFlight = false
    var sidebarRefreshDirty = false
    var sidebarUpstreamReads = 0
    var sidebarAppliedQuery = ""
    var hostDetailFetchEpochs: [String: UInt64] = [:]
    var gitFetchEpoch: UInt64 = 0
    var terminalFetchEpoch: UInt64 = 0
    var pendingFleetHostCoalesceWorkItem: DispatchWorkItem?
    var pendingFleetReloadNeeded = false
    var pendingHostDetailRefreshIds: Set<String> = []
    var pendingCloudSyncRefreshNeeded = false
    var pendingGitRefreshWorkItem: DispatchWorkItem?
    var pendingTerminalRefreshWorkItem: DispatchWorkItem?
    var terminalDeltaInFlight = false
    var pendingTerminalDeltaHostId: String?
    var isGitReviewStale = false
    var isWorkspaceFilesStale = false
    var composerDraftFileURL: URL? = nil
    var pendingDraftPersistWorkItem: DispatchWorkItem?
    var isRestoringDraft = false
    var isApplyingRemoteComposerDraft = false
    var pendingArchiveUndoDismissTask: Task<Void, Never>?
    var pendingRestoreAgentId: String? = nil
    var didConsumeInitialSelection = false

    var core: OrbitMobileCore?
    @Published public internal(set) var isCoreReady: Bool = false
    @Published public internal(set) var hasCompletedInitialFleetLoad: Bool = false
    var pendingLaunchPairUri: String? = nil
    var pendingDeepLinkURLs: [URL] = []
    var isResettingLocalVault = false
    var pendingForegroundAfterCoreReady: Bool = false
    var listenerBridge: WeakMobileListenerBridge?
    let pathMonitor = NWPathMonitor()
    let pathMonitorQueue = DispatchQueue(label: "dev.orbit.ios.nwpath", qos: .utility)
    var lastNetworkSignature: String?
    var lastTerminalDimensions: (cols: UInt16, rows: UInt16) = (80, 24)
    var toastDismissTask: Task<Void, Never>?
    var lastKnownRunningByAgentKey: [String: Bool] = [:]
    var autoSelectLatestAgentOnLoad: Bool = false
    #if DEBUG
    var debugSelectAgentId: String? = nil
    #endif
    var pendingLaunchPadDiff: Bool = false
    var explicitDiffSheetRequested: Bool = false
    var pendingLaunchPtyCommand: String?
    var ptyLaunchCmdDispatched: Bool = false
    var cachedFallbackCatalogs: [FfiProviderModelCatalog] = []
    var lastMarkedSeenSeqByAgent: [String: UInt64] = [:]
    var activeSideQuestionListeners: [String: WeakSideQuestionListenerBridge] = [:]
    var cancelledSideQuestionEntryIds: Set<String> = []
    var sideQuestionHydrationTokens: [String: UUID] = [:]
    var isPromotingSideQuestion: Bool = false

    static let legacyPinnedThreadKeysDefaultsKey = "orbit.ios.pinnedThreadKeys"
    static let migratedThreadPrefsDefaultsKey = "orbit.ios.migratedThreadPrefsV1"
    static let draftUseWorktreeDefaultsKey = "orbit.ios.draftUseWorktree"
    static let archivedSubagentsDefaultsKey = "orbit.ios.archivedSubagentKeys"
    static let stepDisplayModeDefaultsKey = "orbit.ios.stepDisplayMode"
    static let coalesceExplorationDefaultsKey = "orbit.ios.coalesceExploration"
    static let defaultPermissionModeDefaultsKey = "orbit.ios.defaultPermissionMode"
    static let defaultPermissionModeUpdatedAtMsDefaultsKey = "orbit.ios.defaultPermissionModeUpdatedAtMs"
    static let drawerFilterDefaultsKey = "orbit.ios.drawerFilter"
    static let sidebarProjectSortDefaultsKey = "orbit.ios.sidebarProjectSort"
    static let sidebarThreadFilterDefaultsKey = "orbit.ios.sidebarThreadFilter"
    static let lastSelectedHostIdDefaultsKey = "orbit.ios.lastSelectedHostId"
    static let lastSelectedAgentIdDefaultsKey = "orbit.ios.lastSelectedAgentId"
    static let preferredLanguageDefaultsKey = "orbit.ios.preferredLanguage"
    static let expandedWorkspaceIdsDefaultsKey = "orbit.ios.expandedWorkspaceIds"
    static let collapsedWorkspaceIdsDefaultsKey = "orbit.ios.collapsedWorkspaceIds"
    static let hostDefaultComposerSelectionsDefaultsKey = "orbit.ios.hostDefaultComposerSelections"

    public init() {
        bootstrapOnInit()
    }

    deinit {
        pathMonitor.cancel()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    // MARK: - Scoped Git Review, Diff Totals & Host Transient Reset Invariants

    public var activeScopedGitReview: FfiGitReview? {
        guard let hid = selectedHostId,
              let review = gitReview,
              review.hostId == hid,
              OrbitPathLogic.areCanonicalPathsEqual(review.cwd, activeCwd) else {
            return nil
        }
        return review
    }

    public var diffTotals: (additions: UInt32, deletions: UInt32, fileCount: Int) {
        if let review = activeScopedGitReview, !review.diffFiles.isEmpty {
            let add = review.diffFiles.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.additions) }
            let del = review.diffFiles.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.deletions) }
            return (add, del, review.diffFiles.count)
        }
        if selectedAgentId != nil,
           agentStageHostId == selectedHostId,
           let turnDiffs = agentStage?.sessionTurnDiffs,
           !turnDiffs.isEmpty {
            let add = turnDiffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.additions) }
            let del = turnDiffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.deletions) }
            return (add, del, turnDiffs.count)
        }
        return (0, 0, 0)
    }

    func resetSelectedHostTransientProjections() {
        if !goalRuns.isEmpty { goalRuns = [] }
        if !monitorWatches.isEmpty { monitorWatches = [] }
        if !conditionalTimers.isEmpty { conditionalTimers = [] }
        if !workflowRuns.isEmpty { workflowRuns = [] }
        if !permissionRules.isEmpty { permissionRules = [] }
        if guardianConfigSnapshot != nil { guardianConfigSnapshot = nil }
        if automationsLoading { automationsLoading = false }
        automationsRefreshGeneration &+= 1
        if gitPrStatus != nil { gitPrStatus = nil }
        if !gitStashes.isEmpty { gitStashes = [] }
        if !gitConflicts.isEmpty { gitConflicts = [] }
        if gitRebaseStatus != nil { gitRebaseStatus = nil }
        if gitWriteBusy { gitWriteBusy = false }
        if gitWriteError != nil { gitWriteError = nil }
        gitWriteMetadataGeneration &+= 1
        if pushDevicesSnapshot != nil { pushDevicesSnapshot = nil }
        if pushBusy { pushBusy = false }
        if !scheduleRunsCache.isEmpty { scheduleRunsCache = [:] }
        inflightScheduleRunKeys.removeAll()
        if personalAgentBriefing != nil { personalAgentBriefing = nil }
        if !workspaceFilesList.isEmpty { workspaceFilesList = [] }
        if !activeExtraDirs.isEmpty { activeExtraDirs = [] }
    }

    /// Reconstructs `FfiAgentStage` from an incremental or full `FfiAgentStageDelta` while strictly
    /// preserving `pendingPlanApproval` across `auxUnchanged` deltas and full replaces.
    func buildStageFromDelta(
        _ delta: FfiAgentStageDelta,
        current: FfiAgentStage?,
        canIncremental: Bool
    ) -> FfiAgentStage {
        if canIncremental, let current {
            var mergedTurns = Array(current.turns.prefix(Int(delta.replaceFromTurnIndex)))
            mergedTurns.append(contentsOf: delta.changedTurns)
            // Keep an optimistic just-submitted turn if an in-flight pre-send delta arrived before
            // the server echoed the new user prompt.
            if let trailingOpt = current.turns.last,
               trailingOpt.key.hasPrefix("opt-turn-"),
               delta.latestSeq < trailingOpt.anchorSeq,
               !mergedTurns.contains(where: { $0.key == trailingOpt.key }) {
                mergedTurns.append(trailingOpt)
            }
            let reuseAux = delta.auxUnchanged && delta.auxRevision == stageState.auxRevision
            return FfiAgentStage(
                revision: delta.revision,
                hostId: delta.hostId,
                agent: delta.agent ?? current.agent,
                turns: mergedTurns,
                pendingPermissions: reuseAux ? current.pendingPermissions : delta.pendingPermissions,
                pendingQuestions: reuseAux ? current.pendingQuestions : delta.pendingQuestions,
                sessionTurnDiffs: reuseAux ? current.sessionTurnDiffs : delta.sessionTurnDiffs,
                insights: reuseAux ? current.insights : delta.insights,
                latestSeq: max(delta.latestSeq, mergedTurns.last?.anchorSeq ?? delta.latestSeq),
                pendingPlanApproval: reuseAux ? current.pendingPlanApproval : delta.pendingPlanApproval
            )
        }
        return FfiAgentStage(
            revision: delta.revision,
            hostId: delta.hostId,
            agent: delta.agent,
            turns: delta.changedTurns,
            pendingPermissions: delta.pendingPermissions,
            pendingQuestions: delta.pendingQuestions,
            sessionTurnDiffs: delta.sessionTurnDiffs,
            insights: delta.insights,
            latestSeq: delta.latestSeq,
            pendingPlanApproval: delta.pendingPlanApproval
        )
    }

    // MARK: - Toast & Subtle Haptics

    public func showToast(_ message: String, isWarning: Bool = false) {
        toastDismissTask?.cancel()
        toastIsWarning = isWarning
        withAnimation(.easeOut(duration: 0.18)) {
            toastMessage = message
        }
        toastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                self?.toastMessage = nil
                self?.toastIsWarning = false
            }
        }
    }

    public func clearError() {
        lastError = nil
    }

    public func hapticLight() {
        OrbitHaptics.trigger(.light)
    }

    public func hapticSelection() {
        OrbitHaptics.trigger(.selection)
    }

    public func hapticMedium() {
        OrbitHaptics.trigger(.action)
    }

    public func hapticRigid() {
        OrbitHaptics.trigger(.action)
    }

    public func hapticSuccess() {
        OrbitHaptics.trigger(.success)
    }

    public func hapticWarning() {
        OrbitHaptics.trigger(.warning)
    }

    // MARK: - App Short Version (Release Version Sync Anchor)

    public var appShortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.16.13"
    }

    // MARK: - Native Diagram Rendering Unified onto OrbitDiagramDiskCache

    public func renderDiagram(
        kind: FfiDiagramKind,
        source: String,
        isDark: Bool
    ) async -> FfiRenderDiagramView? {
        let hashKey = OrbitDiagramDiskCache.hashKey(kind: kind, isDark: isDark, rawCode: source)
        if let hit = OrbitDiagramDiskCache.shared.cachedRenderInMemory(hashKey: hashKey) {
            return hit
        }
        guard let coreRef = core else { return nil }
        let theme: FfiDiagramTheme = isDark ? .dark : .light
        let result = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            coreRef.renderDiagram(
                req: FfiRenderDiagramRequest(kind: kind, source: source, theme: theme)
            )
        }
        OrbitDiagramDiskCache.shared.storeRender(result, hashKey: hashKey)
        return result
    }
}
