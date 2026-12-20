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
            let tid = currentHostDetail?.activeTerminalId ?? currentHostDetail?.terminals.first?.terminalId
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

    @Published public internal(set) var cachedGlobalPendingDecisions: [OrbitGlobalPendingDecision] = []
    @Published public internal(set) var cachedResolvedModelSelection: FfiResolvedModelSelection? = nil
    var resolvedModelSelectionKey: String = ""
    var resolvedModelSelectionEpoch: UInt64 = 0
    var mentionRankGen: UInt64 = 0
    var searchGeneration: UInt64 = 0
    var searchHostId: String?
    var gitWriteMetadataGeneration: UInt64 = 0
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
        #if DEBUG
        let launchArgs = CommandLine.arguments
        if launchArgs.contains("-orbitResetData") {
            Self.resetLocalAppDataForDebugTests()
        }
        if let probeIdx = launchArgs.firstIndex(of: "-orbitPerfProbe"),
           probeIdx + 1 < launchArgs.count {
            OrbitPerfProbe.shared.configure(outputPath: launchArgs[probeIdx + 1])
        }
        #endif
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
        self.composerState.onDraftMutated = { [weak self] in
            guard let self, !self.isRestoringDraft else { return }
            if !self.isApplyingRemoteComposerDraft {
                self.composerState.isActiveDraftFromRemote = false
                if let wireKey = self.currentLiveComposerWireKey() {
                    if self.composerText.isEmpty {
                        self.locallyEditedComposerWireScopes.remove(wireKey)
                    } else {
                        self.locallyEditedComposerWireScopes.insert(wireKey)
                    }
                }
            }
            self.scheduleSaveAndPersistComposerDraft()
            if !self.isApplyingRemoteComposerDraft {
                self.publishLiveComposerDraft(immediate: self.composerText.isEmpty)
            }
        }
        self.composerState.onSqliteDraftHydrated = { [weak self] hostId, agentId, isFromRemote in
            guard let self else { return }
            self.composerState.isActiveDraftFromRemote = isFromRemote && !self.composerText.isEmpty
            self.saveCurrentComposerDraft()
            if let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hid.isEmpty,
               self.isHostOnlineWithDraftSync(hid) {
                self.hydrateRemoteSyncedComposerDraft(hostId: hid, agentId: agentId)
                if let aid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !aid.isEmpty,
                   let stage = self.stageState.agentStage,
                   stage.hostId == hid,
                   stage.agent?.agentId == aid {
                    self.reconcileDraftAgainstObservedStagePrompts(
                        hostId: hid,
                        agentId: aid,
                        stage: stage,
                        agentCard: self.activeAgent ?? stage.agent,
                        allowInitialMatchCheck: true
                    )
                }
            }
        }
        self.draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
        if let savedArchived = UserDefaults.standard.stringArray(forKey: Self.archivedSubagentsDefaultsKey) {
            self.archivedSubagentKeys = Set(savedArchived)
        }
        let savedStepDisplayRaw = UserDefaults.standard.string(forKey: Self.stepDisplayModeDefaultsKey)
        let savedLegacyCoalesce: Bool? = UserDefaults.standard.object(forKey: Self.coalesceExplorationDefaultsKey) != nil
            ? UserDefaults.standard.bool(forKey: Self.coalesceExplorationDefaultsKey)
            : nil
        let initialStepDisplayMode = OrbitStepDisplayMode.fromStorage(
            rawMode: savedStepDisplayRaw,
            legacyCoalesceExploration: savedLegacyCoalesce
        )
        self.stepDisplayMode = initialStepDisplayMode
        self.coalesceExploration = initialStepDisplayMode.coalescesExploration
        var savedPermUpdatedAtMs = (UserDefaults.standard.object(forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey) as? NSNumber)?.int64Value ?? 0
        if let savedPerm = UserDefaults.standard.string(forKey: Self.defaultPermissionModeDefaultsKey), !savedPerm.isEmpty {
            self.defaultPermissionModeRaw = savedPerm
            self.selectedMode = Self.sessionModeFromRaw(savedPerm)
            if savedPermUpdatedAtMs == 0 && savedPerm != "accept_edits" && savedPerm != "plan" {
                savedPermUpdatedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
                UserDefaults.standard.set(savedPermUpdatedAtMs, forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey)
            }
        }
        self.defaultPermissionModeUpdatedAtMs = savedPermUpdatedAtMs
        if let savedDrawerFilter = UserDefaults.standard.string(forKey: Self.drawerFilterDefaultsKey),
           let df = OrbitDrawerFilter(rawValue: savedDrawerFilter) {
            self.drawerFilter = df
        }
        if let savedSort = UserDefaults.standard.string(forKey: Self.sidebarProjectSortDefaultsKey),
           let s = OrbitSidebarProjectSort(rawValue: savedSort) {
            self.sidebarProjectSort = s
        }
        if let savedThreadFilter = UserDefaults.standard.string(forKey: Self.sidebarThreadFilterDefaultsKey),
           let tf = OrbitSidebarThreadFilter(rawValue: savedThreadFilter) {
            self.sidebarThreadFilter = tf
        }
        if let savedLang = UserDefaults.standard.string(forKey: Self.preferredLanguageDefaultsKey) {
            self.preferredLanguageCode = savedLang
        }
        if let savedExpandedWs = UserDefaults.standard.stringArray(forKey: Self.expandedWorkspaceIdsDefaultsKey) {
            let expandedSet = Set(savedExpandedWs.filter { !$0.isEmpty })
            self.expandedWorkspaceIds = expandedSet
            self.sidebarState.expandedWorkspaceIds = expandedSet
        }
        if let savedCollapsedWs = UserDefaults.standard.stringArray(forKey: Self.collapsedWorkspaceIdsDefaultsKey) {
            let collapsedSet = Set(savedCollapsedWs.filter { !$0.isEmpty })
            self.collapsedWorkspaceIds = collapsedSet
            self.sidebarState.collapsedWorkspaceIds = collapsedSet
        }
        if let rawHostDefaults = UserDefaults.standard.data(forKey: Self.hostDefaultComposerSelectionsDefaultsKey),
           let decodedDefaults = try? JSONDecoder().decode([String: OrbitHostDefaultComposerSelection].self, from: rawHostDefaults) {
            self.hostDefaultComposerSelections = decodedDefaults
            for (hid, sel) in decodedDefaults {
                self.draftSelectionsByHostProvider[self.draftModelKey(hostId: hid, for: sel.provider)] = (sel.modelId, sel.effort)
            }
        }
        if UserDefaults.standard.object(forKey: "orbit.ios.liveActivitiesEnabled") != nil {
            self.liveActivitiesEnabled = UserDefaults.standard.bool(forKey: "orbit.ios.liveActivitiesEnabled")
        }

        let savedHostId = UserDefaults.standard.string(forKey: Self.lastSelectedHostIdDefaultsKey)
        let savedAgentId = UserDefaults.standard.string(forKey: Self.lastSelectedAgentIdDefaultsKey)
        if let savedHostId, !savedHostId.isEmpty {
            self.selectedHostId = savedHostId
            self.pendingRestoreAgentId = (savedAgentId?.isEmpty == false) ? savedAgentId : nil
            if self.pendingRestoreAgentId == nil, let hostDefault = self.hostDefaultComposerSelections[savedHostId] {
                self.selectedProvider = hostDefault.provider
                self.selectedModel = hostDefault.modelId
                self.selectedEffort = hostDefault.effort
            }
        }

        let legacyPinned: [String]
        let needsMigratePrefs = !UserDefaults.standard.bool(forKey: Self.migratedThreadPrefsDefaultsKey)
        if needsMigratePrefs {
            legacyPinned = UserDefaults.standard.stringArray(forKey: Self.legacyPinnedThreadKeysDefaultsKey) ?? []
        } else {
            legacyPinned = []
        }
        let initialPermMode = Self.sessionModeFromRaw(self.defaultPermissionModeRaw)
        let initialPermModeUpdatedAtMs = self.defaultPermissionModeUpdatedAtMs
        let defaults = UserDefaults.standard
        let seedSort: FfiSidebarProjectSort? = defaults.string(forKey: Self.sidebarProjectSortDefaultsKey)
            .flatMap(OrbitSidebarProjectSort.init(rawValue:))?.ffiValue
        let seedFilter: FfiSidebarThreadFilter? = defaults.string(forKey: Self.sidebarThreadFilterDefaultsKey)
            .flatMap(OrbitSidebarThreadFilter.init(rawValue:))?.ffiValue
        let stepDisplaySeed = OrbitStepDisplayMode.initialSeedPreference(
            rawMode: savedStepDisplayRaw,
            legacyCoalesceExploration: savedLegacyCoalesce
        )
        let seedStepDisplayMode: FfiStepDisplayMode? = stepDisplaySeed.stepDisplayMode?.ffiValue
        let seedCoalesce: Bool? = stepDisplaySeed.legacyCoalesceExploration
        let seedWorktree: Bool? = defaults.object(forKey: Self.draftUseWorktreeDefaultsKey) != nil
            ? defaults.bool(forKey: Self.draftUseWorktreeDefaultsKey)
            : nil
        let seedPermRaw: String? = defaults.string(forKey: Self.defaultPermissionModeDefaultsKey)
            .flatMap { $0.isEmpty || $0 == "plan" ? nil : $0 }
        let seedSendBehavior: FfiActiveTurnSendBehavior? = defaults.string(
            forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey
        ).map { OrbitComposerDeliveryBehavior.fromStorage($0).ffiSendBehavior }
        let seedTheme: String? = defaults.string(forKey: "orbit.appearance")
            .map { OrbitAppearanceMode.fromStorage($0).rawValue }
        let seedLocale: String? = defaults.object(forKey: Self.preferredLanguageDefaultsKey) != nil
            ? Self.wireLocaleFromIosCode(defaults.string(forKey: Self.preferredLanguageDefaultsKey) ?? "")
            : nil
        let legacyUiPrefsSeed: FfiClientUiPreferencesPatch? = (
            seedSort != nil || seedFilter != nil || seedStepDisplayMode != nil || seedCoalesce != nil
                || seedWorktree != nil || seedPermRaw != nil || seedSendBehavior != nil
                || seedTheme != nil || seedLocale != nil
        )
            ? FfiClientUiPreferencesPatch(
                sidebarSortMode: seedSort,
                sidebarFilterMode: seedFilter,
                activeTurnSendBehavior: seedSendBehavior,
                stepDisplayMode: seedStepDisplayMode,
                coalesceExploration: seedCoalesce,
                defaultSessionMode: seedPermRaw,
                defaultUseWorktree: seedWorktree,
                themeMode: seedTheme,
                locale: seedLocale
            )
            : nil

        // Run cold-start SQLite/Rust bootstrap on a dedicated GCD queue rather than Swift
        // Concurrency's fixed-width cooperative thread pool.
        DispatchQueue(label: "dev.orbit.ios.bootstrap", qos: .userInitiated).async { [weak self] in
            let t0 = DispatchTime.now().uptimeNanoseconds
            do {
                let payload = try Self.prepareCoreBootstrap(
                    legacyPinned: legacyPinned,
                    needsMigratePrefs: needsMigratePrefs,
                    initialPermissionMode: initialPermMode,
                    initialPermissionModeUpdatedAtMs: initialPermModeUpdatedAtMs,
                    legacyUiPrefsSeed: legacyUiPrefsSeed
                )
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0
                Task { @MainActor [weak self] in
                    self?.finishCoreBootstrapOnMainActor(payload, elapsedMs: elapsedMs)
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastError = OrbitErrorFormatter.humanize(error)
                    self.isCoreReady = true
                    self.hasCompletedInitialFleetLoad = true
                }
            }
        }
    }

    struct CoreBootstrapPayload {
        let draftFileURL: URL?
        let restoredDrafts: [String: OrbitScopeComposerDraft]
        let masterKeySource: OrbitKeychain.MasterKeySource
        let instance: OrbitMobileCore
        let migratedLegacyPrefs: Bool
        let cachedFallbackCatalogs: [FfiProviderModelCatalog]
        let slashCommands: [FfiSlashCommand]
        let localDaemonUri: String?
        let cloudSyncStatus: FfiCloudSyncStatus
        let uiPreferences: FfiClientUiPreferences
    }

    nonisolated static func prepareCoreBootstrap(
        legacyPinned: [String],
        needsMigratePrefs: Bool,
        initialPermissionMode: FfiSessionMode,
        initialPermissionModeUpdatedAtMs: Int64,
        legacyUiPrefsSeed: FfiClientUiPreferencesPatch?
    ) throws -> CoreBootstrapPayload {
        guard let appSupportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let dbURL = try OrbitStorageProtection.prepareProtectedDatabaseURL(in: appSupportDir)
        let draftURL = try? OrbitStorageProtection.prepareProtectedDatabaseURL(
            in: appSupportDir,
            fileName: "composer_drafts.json"
        )
        let restoredDrafts = draftURL.map { Self.parsePersistedComposerDrafts(from: $0) } ?? [:]

        let instance: OrbitMobileCore
        var keySource: OrbitKeychain.MasterKeySource = .protectedFileFallback
        let storageDir = dbURL.deletingLastPathComponent()
        do {
            let keyResult = try OrbitKeychain.shared.loadOrCreateMasterKey(
                fallbackDirectory: storageDir
            )
            do {
                instance = try OrbitMobileCore.newWithMasterKey(
                    dbPath: dbURL.path,
                    masterKeyBytes: keyResult.key
                )
                keySource = keyResult.source
            } catch {
                if let fallbackKey = OrbitKeychain.shared.readExistingProtectedFallbackKey(in: storageDir),
                   fallbackKey != keyResult.key {
                    instance = try OrbitMobileCore.newWithMasterKey(
                        dbPath: dbURL.path,
                        masterKeyBytes: fallbackKey
                    )
                    keySource = .protectedFileFallback
                } else {
                    throw error
                }
            }
        } catch let masterErr {
            // Only fall back to unkeyed open for legacy unencrypted sandboxes without a fallback key file;
            // otherwise preserve the exact vault error so callers know why decryption failed.
            if OrbitKeychain.shared.readExistingProtectedFallbackKey(in: storageDir) == nil,
               let legacyCore = try? OrbitMobileCore.openWithOptions(dbPath: dbURL.path, autoDiscoverLocal: false) {
                instance = legacyCore
            } else {
                throw masterErr
            }
        }

        var didMigrate = false
        if needsMigratePrefs {
            if !legacyPinned.isEmpty {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let seeds: [FfiThreadPrefSeed] = legacyPinned.enumerated().compactMap { idx, compositeKey in
                    guard let sepRange = compositeKey.range(of: "::") else { return nil }
                    let hostId = String(compositeKey[..<sepRange.lowerBound])
                    let agentId = String(compositeKey[sepRange.upperBound...])
                    guard !hostId.isEmpty, !agentId.isEmpty else { return nil }
                    return FfiThreadPrefSeed(
                        hostId: hostId,
                        agentId: agentId,
                        seenSeq: 0,
                        isPinned: true,
                        pinnedOrder: Int64(idx),
                        updatedAtMs: nowMs
                    )
                }
                if !seeds.isEmpty {
                    instance.seedThreadPrefs(seeds: seeds)
                }
            }
            didMigrate = true
        }

        let catalogs = instance.fallbackProviderCatalogs()
        let cmds = instance.slashCommands(platform: .ios, query: nil)
        let localUri = instance.discoverLocalDaemonUri()
        let syncStatus = instance.cloudSyncStatus()
        if let legacyUiPrefsSeed {
            _ = try? instance.seedUiPreferences(patch: legacyUiPrefsSeed)
        }
        let uiPrefs = instance.uiPreferences()
        instance.setAccountDefaultMode(
            mode: initialPermissionMode,
            updatedAtMs: initialPermissionModeUpdatedAtMs
        )

        return CoreBootstrapPayload(
            draftFileURL: draftURL,
            restoredDrafts: restoredDrafts,
            masterKeySource: keySource,
            instance: instance,
            migratedLegacyPrefs: didMigrate,
            cachedFallbackCatalogs: catalogs,
            slashCommands: cmds,
            localDaemonUri: localUri,
            cloudSyncStatus: syncStatus,
            uiPreferences: uiPrefs
        )
    }

    func finishCoreBootstrapOnMainActor(_ payload: CoreBootstrapPayload, elapsedMs: Double) {
        self.composerDraftFileURL = payload.draftFileURL
        if self.composerDraftsByScope.isEmpty {
            self.composerDraftsByScope = payload.restoredDrafts
        } else {
            self.composerDraftsByScope.merge(payload.restoredDrafts) { existing, _ in existing }
        }
        self.masterKeySource = payload.masterKeySource
        self.core = payload.instance
        OrbitPromptImageCache.shared.activeHostId = self.selectedHostId ?? ""
        OrbitPromptImageCache.shared.configureMediaUrlResolver { [weak core = payload.instance] hostId, cwd, path in
            guard let core else { return nil }
            guard let resolved = try? core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: path),
                  let url = URL(string: resolved.url) else {
                return nil
            }
            return url
        }
        OrbitPromptImageCache.shared.configureFallbackFileReader { [weak self] hostId, cwd, path in
            guard let store = self else { return nil }
            let outcome = await store.readWorkspaceFileChunk(hostId: hostId, cwd: cwd, path: path)
            return outcome.value
        }
        self.isCoreReady = true

        if payload.migratedLegacyPrefs {
            UserDefaults.standard.set(true, forKey: Self.migratedThreadPrefsDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.legacyPinnedThreadKeysDefaultsKey)
        }

        let bridge = WeakMobileListenerBridge(owner: self)
        self.listenerBridge = bridge
        payload.instance.subscribeThrottled(listener: bridge, intervalMs: 40)

        if self.cachedFallbackCatalogs.isEmpty {
            self.cachedFallbackCatalogs = payload.cachedFallbackCatalogs
        }
        if self.slashCommands.isEmpty {
            self.slashCommands = payload.slashCommands
        }
        if self.localDaemonUri != payload.localDaemonUri {
            self.localDaemonUri = payload.localDaemonUri
        }
        if self.cloudSyncStatus != payload.cloudSyncStatus {
            self.cloudSyncStatus = payload.cloudSyncStatus
        }

        self.startNetworkMonitor()
        self.refreshPasteboardAvailability()
        self.applyUiPreferences(payload.uiPreferences)

        #if DEBUG
        OrbitPerfProbe.shared.record(event: "core_bootstrap_done", detail: [
            "duration_ms": (elapsedMs * 100.0).rounded() / 100.0
        ])
        #endif

        coreWriteQueue.async { [instance = payload.instance] in
            instance.connectAllHosts()
        }

        if let queuedPair = self.pendingLaunchPairUri {
            self.pendingLaunchPairUri = nil
            self.pairHostAsync(uri: queuedPair)
        }
        if !self.pendingDeepLinkURLs.isEmpty {
            let urls = self.pendingDeepLinkURLs
            self.pendingDeepLinkURLs.removeAll()
            for url in urls {
                self.handleDeepLink(url)
            }
        }
        self.reloadFleet()
        self.refreshSidebar()
        if self.pendingForegroundAfterCoreReady {
            self.pendingForegroundAfterCoreReady = false
            self.onForeground()
        }
    }

    deinit {
        pathMonitor.cancel()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func handleMemoryWarning() {
        stageState.clearSessionCache()
        evictStageTurnRenderCaches()
        if !gitStagedDiffCache.isEmpty { gitStagedDiffCache = [:] }
        if !gitUnstagedDiffCache.isEmpty { gitUnstagedDiffCache = [:] }
        if !workspaceFileCache.isEmpty { workspaceFileCache = [:] }
        if !workspaceEventsCache.isEmpty { workspaceEventsCache = [:] }
        if !workspaceBoardsCache.isEmpty { workspaceBoardsCache = [:] }
        absentWorkspaceBoardKeys.removeAll()
        if !subagentTimelinesCache.isEmpty { subagentTimelinesCache = [:] }
        if !scheduleRunsCache.isEmpty { scheduleRunsCache = [:] }
        inflightScheduleRunKeys.removeAll()
        if isGitRepoCache.count > 32 { isGitRepoCache = [:] }
        if !gitReposInspectionCache.isEmpty { gitReposInspectionCache = [:] }
        if !failedUploadPayloadsByContextId.isEmpty { failedUploadPayloadsByContextId = [:] }
        if !composerUploadStates.isEmpty { composerUploadStates = [:] }
        OrbitBoardDraftStore.shared.pruneOnMemoryWarning()
        OrbitPtyDraftStore.shared.pruneOnMemoryWarning()
    }

    // MARK: - Computed Helpers

    public var activeHost: FfiHostCard? {
        guard let hid = selectedHostId, !hid.isEmpty else {
            return nil
        }
        if let found = hosts.first(where: { $0.hostId == hid }) {
            return found
        }
        if let detailHost = currentHostDetail?.host, detailHost.hostId == hid {
            return detailHost
        }
        return nil
    }

    public var activeAgent: FfiAgentCard? {
        guard let aid = selectedAgentId else { return nil }
        let stageCard: FfiAgentCard? = {
            guard let sa = agentStage?.agent,
                  sa.agentId == aid,
                  (agentStageHostId == nil || agentStageHostId == selectedHostId) else { return nil }
            return sa
        }()
        let detailCard: FfiAgentCard? = {
            if let selectedHostId,
               let matched = hostDetailsByHostId[selectedHostId]?.agents.first(where: { $0.agentId == aid }) {
                return matched
            }
            if currentHostDetail?.host.hostId == selectedHostId,
               let matched = currentHostDetail?.agents.first(where: { $0.agentId == aid }) {
                return matched
            }
            return nil
        }()
        // Prefer whichever card carries a strictly newer `latestSeq`; on ties prefer `detailCard`
        // so `HostChanged` transitions (`Running -> Idle / waiting`) reflect immediately.
        if let stageCard, let detailCard {
            return OrbitStageDisclosureScrollLogic.shouldPreferStageCard(
                stageLatestSeq: stageCard.latestSeq,
                detailLatestSeq: detailCard.latestSeq
            ) ? stageCard : detailCard
        }
        return detailCard ?? stageCard
    }

    public var isDraftNewSession: Bool {
        selectedAgentId == nil
    }

    /// Single source of truth for foreground execution (matching Desktop `isAgentForegroundRunning`).
    /// Background-only waiting states and pending approval waits never mark a finished turn spinning or show red Stop.
    public var isActiveAgentRunning: Bool {
        activeAgent?.isForegroundRunning == true
    }

    /// True while a pending tool permission or clarifying question is blocking completion.
    public var isActiveAgentAwaitingDecision: Bool {
        if !demoPendingPermissions.isEmpty || !demoPendingQuestions.isEmpty {
            return true
        }
        if activeAgent?.isAwaitingPermission == true {
            return true
        }
        if let stage = agentStage,
           stage.hostId == selectedHostId,
           (stage.agent == nil || stage.agent?.agentId == selectedAgentId),
           (!stage.pendingPermissions.isEmpty
            || !stage.pendingQuestions.isEmpty
            || stage.pendingPlanApproval != nil
            || stageState.pendingPlanApproval != nil) {
            return true
        }
        return false
    }

    /// True while an active foreground turn or autonomous wakeup is executing, OR while a pending
    /// tool permission / clarifying question is blocking completion (so follow-ups enqueue safely).
    public var isActiveAgentTurnBusy: Bool {
        isActiveAgentRunning || isActiveAgentAwaitingDecision
    }

    /// True when the currently active session is the host's canonical Personal Agent.
    public var isActiveAgentPersonalAgent: Bool {
        guard !isDraftNewSession, let agent = activeAgent else { return false }
        return agent.isPersonalRouter
    }

    /// True when no foreground turn is active, yet the agent still has running background tasks.
    public var isActiveAgentBackgroundWaiting: Bool {
        guard let agent = activeAgent else { return false }
        if let state = agent.activityState {
            return state == .waitingForBackgroundTask || state == .waitingForTimer
        }
        if agent.isBackgroundWaiting { return true }
        let hasBgTasks = agent.hasBackgroundTasks || !(agentStage?.insights.backgroundTasks.isEmpty ?? true)
        return hasBgTasks && !agent.isForegroundRunning
    }

    var activePlanSessionKey: String? {
        guard let hostId = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hostId.isEmpty,
              let agentId = selectedAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !agentId.isEmpty else {
            return nil
        }
        return "\(hostId)::\(agentId)"
    }

    public func activePlanShelfEvaluation() -> OrbitPlanShelfEvaluation {
        let steps = stageState.agentStage?.insights.planSteps ?? []
        let inputs: [OrbitPlanShelfStepInput] = steps.map { step in
            let mappedStatus: OrbitPlanShelfStepStatus
            switch step.status {
            case .completed:
                mappedStatus = .completed
            case .inProgress:
                mappedStatus = .inProgress
            case .skipped:
                mappedStatus = .skipped
            case .failed:
                mappedStatus = .failed
            case .pending:
                mappedStatus = .pending
            }
            return OrbitPlanShelfStepInput(id: step.id, status: mappedStatus, updatedSeq: step.updatedSeq)
        }
        let latestAnchorSeq = stageState.agentStage?.turns.last?.anchorSeq
        let sessionKey = activePlanSessionKey
        let dismissedKey = sessionKey.flatMap { dismissedPlanVersionBySession[$0] }
        let observedLive = sessionKey.map { observedLivePlanSessions.contains($0) } ?? false
        return OrbitPlanShelfLogic.evaluate(
            steps: inputs,
            latestTurnAnchorSeq: latestAnchorSeq,
            isTurnBusy: isActiveAgentTurnBusy,
            dismissedVersionKey: dismissedKey,
            observedLiveInSession: observedLive
        )
    }

    public func markActivePlanObservedLiveIfNeeded() {
        guard let sessionKey = activePlanSessionKey else { return }
        let eval = activePlanShelfEvaluation()
        guard eval.total > 0 else { return }
        if isActiveAgentTurnBusy && !eval.isFromPreviousTurn {
            observedLivePlanSessions.insert(sessionKey)
        }
    }

    public func dismissActivePlanShelf() {
        guard let sessionKey = activePlanSessionKey else { return }
        let eval = activePlanShelfEvaluation()
        guard !eval.versionKey.isEmpty else { return }
        dismissedPlanVersionBySession[sessionKey] = eval.versionKey
    }

    public func detail(forHostId hostId: String?) -> FfiHostDetail? {
        guard let hostId, !hostId.isEmpty else { return currentHostDetail }
        if let cached = hostDetailsByHostId[hostId] {
            return cached
        }
        if currentHostDetail?.host.hostId == hostId {
            return currentHostDetail
        }
        return nil
    }

    static func canonicalizeSymlinkPath(_ path: String) -> String {
        let norm = OrbitPathLogic.normalizePath(path)
        if norm.hasPrefix("/private/var/") {
            return "/var/" + norm.dropFirst("/private/var/".count)
        }
        if norm == "/private/var" { return "/var" }
        if norm.hasPrefix("/private/tmp/") {
            return "/tmp/" + norm.dropFirst("/private/tmp/".count)
        }
        if norm == "/private/tmp" { return "/tmp" }
        return norm
    }

    public func isActiveFolderGitRepo(hostId: String? = nil, cwd: String? = nil) -> Bool {
        let hid = hostId ?? selectedHostId ?? ""
        let rawTarget = OrbitPathLogic.normalizePath(cwd ?? activeCwd)
        let canonTarget = Self.canonicalizeSymlinkPath(rawTarget)
        if let cached = isGitRepoCache["\(hid)::\(rawTarget)"] ?? isGitRepoCache["\(hid)::\(canonTarget)"] {
            return cached
        }
        if let detail = detail(forHostId: hid),
           let inspected = detail.gitReposByCwd.first(where: {
               OrbitPathLogic.areCanonicalPathsEqual($0.key, rawTarget)
                   || Self.canonicalizeSymlinkPath($0.key) == canonTarget
           })?.value {
            return inspected.isGitRepo || !inspected.nestedGitRepos.isEmpty
        }
        if let review = gitReview, review.hostId == hid,
           (OrbitPathLogic.areCanonicalPathsEqual(review.cwd, rawTarget)
            || Self.canonicalizeSymlinkPath(review.cwd) == canonTarget) {
            return review.isGitRepo
        }
        if let repo = detail(forHostId: hid)?.discoveredProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, rawTarget)
                || Self.canonicalizeSymlinkPath($0.path) == canonTarget
        }) {
            return (repo.gitBranch?.isEmpty == false)
        }
        return false
    }

    public var isActiveCwdGitRepo: Bool {
        isActiveFolderGitRepo(hostId: selectedHostId, cwd: activeCwd)
    }

    public func overviewBadgeTone(forAgent agent: FfiAgentCard, hostId: String) -> OrbitBadgeTone {
        let subagentApproval = pendingSubagentApprovalCount(forParentHostId: hostId, parentAgentId: agent.agentId) > 0
        let isError = agent.statusLabel.lowercased().contains("error") || agent.statusLabel.lowercased().contains("fail")
        return OrbitAgentLogic.overviewBadgeTone(
            hasPendingApproval: agent.isAwaitingPermission,
            hasSubagentApproval: subagentApproval,
            isError: isError,
            hasUnread: isThreadUnread(hostId: hostId, agent: agent),
            hasBackgroundTasks: agent.hasBackgroundTasks,
            isRunning: agent.isForegroundRunning
        )
    }

    public func topBarOverviewBadgeTone(
        forAgent agent: FfiAgentCard,
        hostId: String,
        isOverviewVisible: Bool
    ) -> OrbitBadgeTone {
        if agent.isPersonalRouter {
            let needsYou = Int(personalAgentBriefing?.counts.needsYou ?? totalPendingApprovals)
            let running = Int(personalAgentBriefing?.counts.running ?? 0)
            return OrbitAgentLogic.topBarOverviewBadgeTone(
                isOverviewVisible: isOverviewVisible,
                isPersonalAgent: true,
                briefingNeedsYouCount: needsYou,
                briefingRunningCount: running,
                hasPendingApproval: agent.isAwaitingPermission
            )
        }
        let detail = detail(forHostId: hostId)
        let subagentApproval = pendingSubagentApprovalCount(forParentHostId: hostId, parentAgentId: agent.agentId) > 0
        let isError = agent.statusLabel == "Error" || agent.attentionLabel == "error"
        let hasRunningManagedSubagents = detail?.agents.contains(where: { child in
            let sameHost = (child.parentHostId ?? hostId) == hostId
            return sameHost && child.parentAgentId == agent.agentId && child.archivedAtRfc3339 == nil
                && (child.isForegroundRunning || child.isAsyncWorkRunning)
        }) ?? false
        let hasRunningProviderSubagents = (detail?.providerSubagents[agent.agentId] ?? [])
            .contains(where: { $0.status == .running })
        let hasRunningSubagents = agent.hasRunningSubagents || hasRunningManagedSubagents || hasRunningProviderSubagents
        let hasActiveGoal = (detail?.goalRuns ?? []).contains(where: {
            $0.agentId == agent.agentId && OrbitGoalShelfModel.isActiveOrPaused($0.status)
        })
        let hasArmedTimers = agent.hasArmedTimers || (detail?.conditionalTimers ?? []).contains(where: {
            $0.agentId == agent.agentId && $0.state == .armed
        })
        return OrbitAgentLogic.topBarOverviewBadgeTone(
            isOverviewVisible: isOverviewVisible,
            isPersonalAgent: false,
            hasPendingApproval: agent.isAwaitingPermission,
            hasSubagentApproval: subagentApproval,
            isError: isError,
            hasRunningSubagents: hasRunningSubagents,
            hasBackgroundTasks: agent.hasBackgroundTasks,
            hasActiveGoal: hasActiveGoal,
            hasArmedTimers: hasArmedTimers
        )
    }

    public func pendingSubagentApprovalCount(forParentHostId hostId: String, parentAgentId: String) -> Int {
        guard let detail = detail(forHostId: hostId) else { return 0 }
        return detail.agents.filter { child in
            let sameHost = (child.parentHostId ?? hostId) == hostId
            return sameHost && child.parentAgentId == parentAgentId && child.isAwaitingPermission && child.archivedAtRfc3339 == nil
        }.count
    }

    public var canShowInlineDiffInspector: Bool {
        guard resolvedViewportLayout.supportsInlineInspector else {
            return false
        }
        if resolvedViewportLayout.layoutClass == .duoBook {
            return true
        }
        if containerWidth >= 1024 {
            return true
        }
        let sidebarOccupied: CGFloat = isPadSidebarCollapsed ? 0 : CGFloat(resolvedViewportLayout.preferredSidebarWidth)
        return (containerWidth - sidebarOccupied) >= 620
    }

    public var hasDemoStageOverlay: Bool {
        !demoPendingPermissions.isEmpty || !demoPendingQuestions.isEmpty || hasDemoComposerLaunch
    }

    public var activeAgentQueueKey: String? {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return nil }
        return "\(hid)::\(aid)"
    }

    public var activeQueuedPrompts: [QueuedPromptItem] {
        guard let key = activeAgentQueueKey, let aid = selectedAgentId else { return [] }
        let localList = queuedPromptsByAgent[key] ?? []
        if currentHostDetail?.host.supportsServerQueue == true {
            // Prefer the freshly refreshed `currentHostDetail` card over `agentStage?.agent`
            // because queue mutations emit `HostChanged` without necessarily emitting `TimelineChanged`.
            let freshCard = currentHostDetail?.agents.first(where: { $0.agentId == aid }) ?? activeAgent
            let serverList = freshCard?.queuedPrompts ?? []
            return serverList.map { q in
                if let cached = localList.first(where: { $0.id == q.queueId }) {
                    return cached
                }
                return QueuedPromptItem(
                    id: q.queueId,
                    text: q.displayText,
                    slashDirective: nil,
                    attachedContexts: [],
                    quotedDiffSnippets: [],
                    badges: q.badges
                )
            }
        }
        return localList
    }

    public var activeScopedGitReview: FfiGitReview? {
        guard let hid = selectedHostId,
              let review = gitReview,
              review.hostId == hid,
              OrbitPathLogic.areCanonicalPathsEqual(review.cwd, activeCwd) else {
            return nil
        }
        return review
    }

    public var activeGitBranch: String? {
        if let review = activeScopedGitReview,
           let branch = review.branch, !branch.isEmpty {
            return branch
        }
        if let repo = currentHostDetail?.discoveredProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, activeCwd)
        }), let branch = repo.gitBranch, !branch.isEmpty {
            return branch
        }
        if let ws = currentHostDetail?.workspaces.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.cwd, activeCwd)
        }), let branch = ws.gitBranch, !branch.isEmpty {
            return branch
        }
        return nil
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

    public var hostPinnedProjects: [FfiClientProject] {
        guard let hid = selectedHostId else { return [] }
        return projects.filter { $0.hostId == hid }
    }

    public var launchpadProjects: [FfiLaunchpadProject] {
        guard let hid = selectedHostId else { return [] }
        return (sidebarView?.launchpadProjects ?? []).filter { $0.hostId == hid }
    }

    public func refreshSidebar() {
        sidebarRefreshDirty = true
        scheduleSidebarProjection()
    }

    func scheduleSidebarProjection() {
        sidebarProjectionGeneration &+= 1
        guard sidebarProjectionTask == nil, sidebarSearchTask == nil, !sidebarProjectionInFlight,
              !sidebarRefreshInFlight, sidebarUpstreamReads == 0 else { return }
        sidebarProjectionTask = Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            self.sidebarProjectionTask = nil
            guard self.sidebarUpstreamReads == 0, self.sidebarSearchTask == nil else { return }
            if self.sidebarRefreshDirty {
                self.pullSidebar()
            } else {
                self.projectSidebarRows()
            }
        }
    }

    func finishSidebarUpstreamRead() {
        sidebarUpstreamReads -= 1
        scheduleSidebarProjection()
    }

    func currentUnsentDraftAgentKeys() -> Set<String> {
        var keys = Set<String>()
        for (scopeKey, draft) in composerDraftsByScope {
            guard scopeKey.hasPrefix("agent::"),
                  !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            keys.insert(String(scopeKey.dropFirst("agent::".count)))
        }
        return keys
    }

    func projectSidebarRows() {
        sidebarProjectionInFlight = true
        let generation = sidebarProjectionGeneration
        let builder = OrbitSidebarProjectionBuilder(
            expandedMoreProjectIds: expandedMoreProjectIds,
            collapsedProjectIds: collapsedProjectIds,
            expandedWorkspaceIds: expandedWorkspaceIds,
            collapsedWorkspaceIds: collapsedWorkspaceIds,
            collapsedInboxProjectIds: collapsedInboxProjectIds,
            draftAgentKeys: currentUnsentDraftAgentKeys(),
            threadManualOrder: threadManualOrder,
            useManualOrder: sidebarProjectSort == .manual
        )
        let sidebar = sidebarView
        let hosts = hosts
        let details = hostDetailsByHostId
        let hostId = selectedHostId
        let agentId = selectedAgentId
        let query = sidebarAppliedQuery
        let isFiltered = sidebarThreadFilter != .all
        let previous = sidebarState.snapshot
        sidebarReadQueue.async { [weak self] in
            let next = builder.build(
                sidebar: sidebar, hosts: hosts, details: details,
                selectedHostId: hostId, selectedAgentId: agentId, query: query, isFiltered: isFiltered
            )
            let changed = next != previous
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sidebarProjectionInFlight = false
                guard self.sidebarProjectionGeneration == generation else {
                    self.scheduleSidebarProjection()
                    return
                }
                if changed { self.sidebarState.applySnapshot(next) }
            }
        }
    }

    func pullSidebar() {
        guard let core else {
            sidebarRefreshDirty = false
            projectSidebarRows()
            return
        }
        sidebarRefreshInFlight = true
        sidebarRefreshDirty = false
        let req = FfiFleetSidebarRequest(
            sort: sidebarProjectSort.ffiValue,
            filter: sidebarThreadFilter.ffiValue,
            query: drawerSearchQuery,
            activeHostId: selectedHostId,
            activeAgentId: selectedAgentId,
            activeCwd: activeCwd
        )
        let previousSidebar = sidebarView
        sidebarReadQueue.async { [weak self] in
            let nextSidebar = core.fleetSidebarRequest(req: req)
            var previous = previousSidebar
            previous?.revision = nextSidebar.revision
            let changed = previous != nextSidebar
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sidebarRefreshInFlight = false
                if self.core === core, self.drawerSearchQuery == req.query,
                   self.selectedHostId == req.activeHostId, self.selectedAgentId == req.activeAgentId,
                   self.activeCwd == req.activeCwd,
                   self.sidebarProjectSort.ffiValue == req.sort, self.sidebarThreadFilter.ffiValue == req.filter {
                    self.sidebarAppliedQuery = req.query
                    if changed { self.sidebarView = nextSidebar }
                } else {
                    self.sidebarRefreshDirty = true
                }
                if self.sidebarRefreshDirty {
                    self.scheduleSidebarProjection()
                } else if self.sidebarUpstreamReads == 0 {
                    self.projectSidebarRows()
                }
            }
        }
    }

    public var otherHostsPendingApprovals: UInt32 {
        hosts.reduce(UInt32(0)) { total, host in
            host.hostId == selectedHostId ? total : OrbitNumericSafety.saturatingAdd(total, host.pendingApprovalCount)
        }
    }

    public func threadKey(hostId: String, agentId: String) -> String {
        "\(hostId)::\(agentId)"
    }

    public func isThreadPinned(hostId: String, agentId: String) -> Bool {
        (sidebarView?.pinnedConversations ?? []).contains {
            $0.hostId == hostId && $0.agent.agentId == agentId
        }
    }

    public func togglePinThread(hostId: String, agentId: String) {
        hapticLight()
        guard let core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .localStore) {
                _ = core.togglePinAgent(hostId: hostId, agentId: agentId)
            }
            guard let self, self.core === core else { return }
            self.refreshSidebar()
        }
    }

    public func toggleProjectCollapsed(_ projectId: String) {
        let nextCollapsed: Bool
        if collapsedProjectIds.contains(projectId) {
            collapsedProjectIds.remove(projectId)
            nextCollapsed = false
        } else {
            collapsedProjectIds.insert(projectId)
            nextCollapsed = true
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(collapsedProjectIds: [projectId: nextCollapsed])
        )
        hapticLight()
    }

    public var areAllProjectsCollapsed: Bool {
        let projectIds = Array(sidebarState.projectsById.keys)
        guard !projectIds.isEmpty else { return false }
        return projectIds.allSatisfy { collapsedProjectIds.contains($0) }
    }

    public func collapseOrExpandAllProjects() {
        let projectIds = Array(sidebarState.projectsById.keys)
        guard !projectIds.isEmpty else { return }
        let shouldCollapseAll = !areAllProjectsCollapsed
        var patch: [String: Bool] = [:]
        if shouldCollapseAll {
            for pid in projectIds {
                collapsedProjectIds.insert(pid)
                patch[pid] = true
            }
        } else {
            for pid in projectIds {
                collapsedProjectIds.remove(pid)
                patch[pid] = false
            }
        }
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(collapsedProjectIds: patch))
        hapticLight()
    }

    public func hideProject(hostId: String, primaryCwd: String) {
        let key = "\(hostId)::\(OrbitPathLogic.normalizePath(primaryCwd))"
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(hiddenProjectKeys: [key: true]))
        hapticLight()
        showToast(OrbitL10n.tr("Project hidden"))
        refreshSidebar()
    }

    public func renameSidebarProject(_ project: FfiSidebarProjectGroup, newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        if let pinnedId = project.pinnedProjectId {
            renameProject(projectId: pinnedId, newName: clean, hostId: project.hostId)
        } else {
            let dirs = project.directories.isEmpty ? [project.primaryCwd] : project.directories
            mutateProject(successMessage: OrbitL10n.fmt("Renamed project to %@", clean)) { core in
                _ = try core.upsertProject(projectId: nil, hostId: project.hostId, name: clean, directories: dirs)
            }
        }
    }

    public func markAgentSeen(
        hostId: String,
        agentId: String,
        seq: UInt64,
        force: Bool = false,
        refreshSidebarAfter: Bool = true
    ) {
        let key = "\(hostId)::\(agentId)"
        guard OrbitAgentLogic.shouldDispatchMarkAgentSeen(
            lastMarkedSeq: lastMarkedSeenSeqByAgent[key],
            nextSeq: seq,
            force: force
        ) else {
            return
        }
        lastMarkedSeenSeqByAgent[key] = max(lastMarkedSeenSeqByAgent[key] ?? 0, seq)
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            core.markAgentSeen(hostId: hostId, agentId: agentId, seq: seq)
            if refreshSidebarAfter {
                Task { @MainActor [weak self] in
                    self?.refreshSidebar()
                }
            }
        }
    }

    public func markAgentUnread(hostId: String, agentId: String) {
        lastMarkedSeenSeqByAgent.removeValue(forKey: "\(hostId)::\(agentId)")
        hapticLight()
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            core.markAgentUnread(hostId: hostId, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.refreshSidebar()
            }
        }
    }

    public func markAgentRead(hostId: String, agentId: String, latestSeq: UInt64 = UInt64.max / 2) {
        let resolvedSeq = detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId })?.latestSeq ?? latestSeq
        lastMarkedSeenSeqByAgent.removeValue(forKey: "\(hostId)::\(agentId)")
        markAgentSeen(hostId: hostId, agentId: agentId, seq: max(1, resolvedSeq), refreshSidebarAfter: true)
        hapticLight()
    }

    public func isThreadUnread(hostId: String, agent: FfiAgentCard) -> Bool {
        let isSelected = selectedHostId == hostId && selectedAgentId == agent.agentId && !isDraftNewSession
        if isSelected || agent.isForegroundRunning || agent.isAwaitingPermission {
            return false
        }
        if agent.attentionLabel == "manual_unread" || agent.attentionLabel == "error" {
            return true
        }
        if agent.isSessionInFlight {
            return false
        }
        if let conv = sidebarView?.pinnedConversations.first(where: {
            $0.hostId == hostId && $0.agent.agentId == agent.agentId
        }) {
            return conv.isUnread
        }
        for group in sidebarView?.projects ?? [] where group.hostId == hostId {
            if let conv = group.conversations.first(where: { $0.agent.agentId == agent.agentId }) {
                return conv.isUnread
            }
        }
        return false
    }

    public func catalog(for provider: FfiProviderKind) -> FfiProviderModelCatalog {
        if let found = currentHostDetail?.providerCatalogs.first(where: { $0.provider == provider }),
           !found.models.isEmpty {
            return found
        }
        if let cached = cachedFallbackCatalogs.first(where: { $0.provider == provider }),
           !cached.models.isEmpty {
            return cached
        }
        return fallbackProviderCatalog(provider: provider)
    }

    public func resolvedModelSelection(
        provider: FfiProviderKind,
        desiredModel: String?,
        desiredEffort: FfiReasoningEffort?
    ) -> FfiResolvedModelSelection? {
        #if DEBUG
        return OrbitPerfProbe.shared.measureFFI("resolveModelSelection") {
            core?.resolveModelSelection(
                req: FfiModelSelectionRequest(
                    hostId: selectedHostId,
                    provider: provider,
                    desiredModel: desiredModel,
                    desiredEffort: desiredEffort
                )
            )
        }
        #else
        core?.resolveModelSelection(
            req: FfiModelSelectionRequest(
                hostId: selectedHostId,
                provider: provider,
                desiredModel: desiredModel,
                desiredEffort: desiredEffort
            )
        )
        #endif
    }

    public var activeModelSpec: FfiProviderModelSpec? {
        let cat = catalog(for: selectedProvider)
        if let modelId = selectedModel {
            return cat.models.first(where: { $0.id == modelId })
        }
        if let defId = cat.configuredDefaultModel {
            return cat.models.first(where: { $0.id == defId })
        }
        return cat.models.first(where: { $0.isDefault }) ?? cat.models.first
    }

    func currentResolvedModelSelectionKey() -> String {
        let effortPart = selectedEffort.map { String(describing: $0) } ?? ""
        return "\(selectedHostId ?? "")::\(selectedProvider)::\(selectedModel ?? "")::\(effortPart)"
    }

    func batchModelSelectionUpdates(_ updates: () -> Void) {
        let wasBatching = isBatchingModelSelection
        isBatchingModelSelection = true
        if !wasBatching {
            needsModelSelectionRefreshAfterBatch = false
        }
        updates()
        if !wasBatching {
            isBatchingModelSelection = false
            if needsModelSelectionRefreshAfterBatch {
                needsModelSelectionRefreshAfterBatch = false
                scheduleRefreshResolvedModelSelection()
            }
        }
    }

    public func scheduleRefreshResolvedModelSelection() {
        if isBatchingModelSelection {
            needsModelSelectionRefreshAfterBatch = true
            return
        }
        let hid = selectedHostId
        let provider = selectedProvider
        let model = selectedModel
        let effort = selectedEffort
        let key = currentResolvedModelSelectionKey()
        guard let core else {
            cachedResolvedModelSelection = nil
            resolvedModelSelectionKey = ""
            return
        }
        resolvedModelSelectionEpoch &+= 1
        let epoch = resolvedModelSelectionEpoch
        coreReadQueue.async { [weak self] in
            let resolved = core.resolveModelSelection(
                req: FfiModelSelectionRequest(
                    hostId: hid,
                    provider: provider,
                    desiredModel: model,
                    desiredEffort: effort
                )
            )
            Task { @MainActor [weak self] in
                guard let self,
                      self.resolvedModelSelectionEpoch == epoch,
                      self.currentResolvedModelSelectionKey() == key else {
                    return
                }
                self.resolvedModelSelectionKey = key
                self.cachedResolvedModelSelection = resolved
            }
        }
    }

    public var composerModelDisplayName: String {
        if resolvedModelSelectionKey == currentResolvedModelSelectionKey(),
           let resolved = cachedResolvedModelSelection {
            return resolved.selectedModelLabel
        }
        let cat = catalog(for: selectedProvider)
        return formatCatalogModelLabel(catalog: cat, rawModelId: selectedModel)
    }

    public var effectiveResolvedModelId: String? {
        if resolvedModelSelectionKey == currentResolvedModelSelectionKey(),
           let resolvedId = cachedResolvedModelSelection?.selectedModelId,
           !resolvedId.isEmpty {
            return resolvedId
        }
        return selectedModel
    }

    public var composerEffortDisplayLabel: String? {
        if resolvedModelSelectionKey == currentResolvedModelSelectionKey(),
           let resolved = cachedResolvedModelSelection {
            return resolved.selectedEffortLabel
        }
        let cat = catalog(for: selectedProvider)
        guard let spec = activeModelSpec else {
            guard let effort = selectedEffort else { return nil }
            return formatEffortLabel(effort: effort)
        }
        guard !spec.thinkingOptions.isEmpty else { return nil }
        guard let effort = resolveSupportedEffortForModel(
            spec: spec,
            desired: selectedEffort,
            catalogDefault: cat.configuredDefaultEffort
        ) else {
            return nil
        }
        return formatEffortLabel(effort: effort)
    }

    public var composerModelSummaryLabel: String {
        if let effortLabel = composerEffortDisplayLabel {
            return "\(composerModelDisplayName) \(effortLabel)"
        }
        return composerModelDisplayName
    }

    public var hasUploadingAttachments: Bool { attachmentReadiness(attachedContexts).hasUploading }
    public var hasFailedAttachments: Bool { attachmentReadiness(attachedContexts).hasFailed }
    public var canSubmitComposerWithAttachments: Bool { attachmentReadiness(attachedContexts).canSubmit }
    public var composerAttachmentWarning: String? { attachmentWarning(for: attachedContexts) }
    public var composerDraftScopeKey: String { currentComposerScopeKey() }

    func attachmentReadiness(_ contexts: [ComposerContextItem]) -> OrbitAttachmentReadinessLogic.Readiness {
        OrbitAttachmentReadinessLogic.evaluateReadiness(attachments: contexts.map { item in
            let path: String?
            let uploading: Bool
            switch item {
            case let .stagedImage(_, _, remotePath, _, _, pending),
                 let .stagedFile(_, _, remotePath, _, pending):
                path = remotePath
                uploading = pending
            default:
                return .ready
            }
            if uploading { return .uploading }
            return path?.isEmpty == false ? .ready : .failed
        })
    }

    func attachmentWarning(for contexts: [ComposerContextItem]) -> String? {
        let readiness = attachmentReadiness(contexts)
        if readiness.hasFailed { return OrbitL10n.tr("Retry or remove failed attachments before sending.") }
        if readiness.hasUploading { return OrbitL10n.tr("Waiting for attachment upload…") }
        return nil
    }

    func checkComposerAttachments(_ contexts: [ComposerContextItem]) -> Bool {
        guard let warning = attachmentWarning(for: contexts) else { return true }
        showToast(warning, isWarning: true)
        return false
    }

    public var hasComposerPayload: Bool {
        let hasText = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !attachedContexts.isEmpty || !quotedDiffSnippets.isEmpty || slashDirective != nil
        return hasText || hasAttachments
    }

    public var canSubmitComposer: Bool {
        guard selectedHostId != nil, canSubmitComposerWithAttachments else { return false }
        let hasText = !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !attachedContexts.isEmpty || !quotedDiffSnippets.isEmpty
        if slashDirective == .review || slashDirective == .compact || slashDirective == .goal {
            return true
        }
        return hasText || hasAttachments
    }

    // MARK: - App Lifecycle, Network & Launch Arguments

    func startNetworkMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isOffline = path.status != .satisfied
            let sig = "\(path.status)-\(path.usesInterfaceType(.wifi))-\(path.usesInterfaceType(.cellular))-\(path.usesInterfaceType(.wiredEthernet))"
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.isNetworkOffline != isOffline {
                    self.isNetworkOffline = isOffline
                }
                if let previous = self.lastNetworkSignature, previous != sig {
                    if let core = self.core {
                        self.coreWriteQueue.async {
                            core.onNetworkChanged()
                        }
                    }
                }
                self.lastNetworkSignature = sig
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    public func onForeground() {
        isAppInBackground = false
        foregroundGeneration &+= 1
        let generation = foregroundGeneration
        let hadBackgroundResync = needsForegroundResync
        let dirtyPrefs = needsForegroundUiPrefsResync
        let dirtyHosts = backgroundChangedHostIds
        needsForegroundResync = false
        needsForegroundUiPrefsResync = false
        backgroundChangedHostIds.removeAll()
        refreshPasteboardAvailability()
        guard let core else {
            pendingForegroundAfterCoreReady = true
            return
        }
        if dirtyPrefs {
            hydrateUiPreferencesFromCore()
        }
        if let host = activeHost, host.connectionState != .disconnected, let agentId = selectedAgentId {
            reloadAgentStage(hostId: host.hostId, agentId: agentId)
        }
        coreWriteQueue.async { [weak self] in
            core.onAppForeground()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                if let host = self.selectedHostId, let agent = self.selectedAgentId {
                    self.reloadAgentStage(hostId: host, agentId: agent)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                    guard let self, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                    var hostsToReload = dirtyHosts
                    if let host = self.selectedHostId {
                        hostsToReload.insert(host)
                        if self.isHostOnlineWithDraftSync(host) {
                            self.reconcileRemoteSyncedComposerDrafts(forHostId: host)
                        }
                    }
                    for hid in hostsToReload {
                        self.reloadHostDetail(hid)
                    }
                    self.reloadFleet()
                    if hadBackgroundResync {
                        self.refreshSidebar()
                        if let host = self.selectedHostId {
                            if self.isGitReviewStale || self.isWorkspaceFilesStale {
                                self.scheduleCoalescedGitAndFilesRefresh(hostId: host)
                            }
                            if self.activeSheet?.isPty == true {
                                self.scheduleCoalescedTerminalRefresh(hostId: host)
                            }
                        }
                    }
                }
            }
            let localUri = core.discoverLocalDaemonUri()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                if self.localDaemonUri != localUri { self.localDaemonUri = localUri }
            }
        }
    }

    var backgroundFlushTaskId: UIBackgroundTaskIdentifier = .invalid

    func endBackgroundFlushTaskIfNeeded() {
        guard backgroundFlushTaskId != .invalid else { return }
        let token = backgroundFlushTaskId
        backgroundFlushTaskId = .invalid
        UIApplication.shared.endBackgroundTask(token)
    }

    private func cancelPendingBackgroundUiReloadWorkItems() {
        if pendingTimelineRefreshWorkItem != nil || isTimelineRefreshCoalescing {
            pendingTimelineRefreshWorkItem?.cancel()
            pendingTimelineRefreshWorkItem = nil
            isTimelineRefreshCoalescing = false
            needsForegroundResync = true
        }
        if pendingFleetHostCoalesceWorkItem != nil || pendingFleetReloadNeeded || !pendingHostDetailRefreshIds.isEmpty {
            pendingFleetHostCoalesceWorkItem?.cancel()
            pendingFleetHostCoalesceWorkItem = nil
            backgroundChangedHostIds.formUnion(pendingHostDetailRefreshIds)
            pendingHostDetailRefreshIds.removeAll()
            pendingFleetReloadNeeded = false
            pendingCloudSyncRefreshNeeded = false
            needsForegroundResync = true
        }
        if pendingGitRefreshWorkItem != nil {
            pendingGitRefreshWorkItem?.cancel()
            pendingGitRefreshWorkItem = nil
            isGitReviewStale = true
            isWorkspaceFilesStale = true
            needsForegroundResync = true
        }
        if pendingTerminalRefreshWorkItem != nil || pendingTerminalDeltaHostId != nil {
            pendingTerminalRefreshWorkItem?.cancel()
            pendingTerminalRefreshWorkItem = nil
            pendingTerminalDeltaHostId = nil
            needsForegroundResync = true
        }
    }

    public func onBackground() {
        isAppInBackground = true
        foregroundGeneration &+= 1
        pendingForegroundAfterCoreReady = false
        cancelPendingBackgroundUiReloadWorkItems()
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        guard let core else { return }

        endBackgroundFlushTaskIfNeeded()
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "OrbitBackgroundFlush") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endBackgroundFlushTaskIfNeeded()
            }
        }
        backgroundFlushTaskId = taskId
        coreWriteQueue.async { [weak self] in
            core.onAppBackground()
            Task { @MainActor [weak self] in
                self?.endBackgroundFlushTaskIfNeeded()
            }
        }
    }

    public func refreshPasteboardAvailability() {
        let hasStrings = UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs
        if self.pasteboardHasStrings != hasStrings {
            self.pasteboardHasStrings = hasStrings
        }
    }

    public func readPairingUriFromClipboard() -> String? {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let range = raw.range(of: "orbit://(pair|sync-login)[^\\s\"']+", options: .regularExpression) {
            return String(raw[range])
        }
        return raw
    }

    public func detectValidPairUriInClipboard() -> String? {
        guard UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs else {
            return nil
        }
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let range = raw.range(of: "orbit://(pair|sync-login)[^\\s\"']+", options: [.regularExpression, .caseInsensitive]) {
            return String(raw[range])
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("orbit://pair/") || lower.hasPrefix("orbit://sync-login") {
            return raw
        }
        return nil
    }

    public func handleDeepLink(_ url: URL) {
        let raw = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.lowercased().hasPrefix("orbit://") else { return }
        guard core != nil else {
            pendingDeepLinkURLs.append(url)
            return
        }
        if let parsed = OrbitPushDeepLinkLogic.parseDeepLink(raw) {
            switch parsed {
            case let .openSession(hostId, agentId):
                navigateToSessionFromDeepLink(hostId: hostId, agentId: agentId)
                return
            case let .pairHost(pairUri):
                if pairHost(uri: pairUri) {
                    if activeSheet == .qrPair {
                        activeSheet = nil
                    }
                } else {
                    showToast(lastError ?? OrbitL10n.tr("Invalid pairing link."))
                }
                return
            case .syncLogin:
                handleScannedOrPastedUri(raw)
                if activeSheet == .qrPair {
                    activeSheet = nil
                }
                return
            }
        }
        hapticWarning()
        let msg = OrbitL10n.tr("Unrecognized Orbit link.")
        lastError = msg
        showToast(msg)
    }

    public func applyLaunchArguments(_ args: [String], setAppearance: (OrbitAppearanceMode) -> Void) {
        #if DEBUG
        if let themeIdx = args.firstIndex(of: "-orbitTheme"), themeIdx + 1 < args.count {
            let raw = args[themeIdx + 1].lowercased()
            setAppearance(OrbitAppearanceMode.fromStorage(raw))
        }

        if args.contains("-orbitExpandFirstTurn") {
            expandFirstTurnByDefault = true
        }

        if args.contains("-orbitExpandFirstStep") {
            expandFirstStepByDefault = true
            expandFirstTurnByDefault = true
        }

        if args.contains("-orbitExpandWork") {
            expandAllWorkGroupsByDefault = true
        }

        if args.contains("-orbitScrollTop") {
            keepStageScrolledToTop = true
        }

        if args.contains("-orbitSelectLatestAgent") {
            autoSelectLatestAgentOnLoad = true
        }

        if let selectIdx = args.firstIndex(of: "-orbitSelectAgent"), selectIdx + 1 < args.count {
            let targetAid = args[selectIdx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !targetAid.isEmpty {
                autoSelectLatestAgentOnLoad = false
                debugSelectAgentId = targetAid
            }
        }

        if args.contains("-orbitNewSession") {
            autoSelectLatestAgentOnLoad = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.startNewSessionDraft()
            }
        }

        if args.contains("-orbitCollapseSidebar") {
            isPadSidebarCollapsed = true
        }

        if args.contains("-orbitOpenPadDiff") {
            pendingLaunchPadDiff = true
            if containerWidth > 0 {
                updateContainerWidth(containerWidth)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, !self.pendingLaunchPadDiff else { return }
                self.refreshGitReview()
            }
        }

        if let drawerSearchIdx = args.firstIndex(of: "-orbitDrawerSearch"), drawerSearchIdx + 1 < args.count {
            drawerSearchQuery = args[drawerSearchIdx + 1]
            isDrawerOpen = true
        }

        if let diffFilterIdx = args.firstIndex(of: "-orbitDiffFilter"), diffFilterIdx + 1 < args.count {
            diffFileFilterQuery = args[diffFilterIdx + 1]
        }

        if args.contains("-orbitDemoApproval") || args.contains("-orbitDemoQuestion") {
            let prioritizeQuestion = args.contains("-orbitDemoQuestion")
            demoPrioritizeQuestion = prioritizeQuestion
            demoPendingPermissions = [
                .permissionRequest(
                    seq: prioritizeQuestion ? 900_002 : 900_001,
                    requestId: "demo-perm-cargo-test",
                    title: "Run Workspace Release Tests",
                    commandOrPath: "cargo test --workspace --release",
                    detail: .shell(
                        command: "cargo test --workspace --release",
                        cwd: activeCwd == "~" ? "~/Code/orbit" : activeCwd,
                        exitCode: nil,
                        outputPreview: nil
                    ),
                    allowedDecisions: ["deny", "allow_always", "allow"],
                    resolvedDecision: nil,
                    guardianAssessment: nil,
                    planApproval: nil,
                    diffFiles: [],
                    timestampMs: nil
                )
            ]
            demoPendingQuestions = [
                .questionRequest(
                    seq: prioritizeQuestion ? 900_001 : 900_002,
                    requestId: "demo-question-test-scope",
                    questions: [
                        FfiQuestionItem(
                            id: "q-test-scope",
                            header: "Verification Strategy",
                            question: "Which test suite should run before packaging?",
                            options: [
                                "(Recommended) Full workspace + FFI smoke suite",
                                "Changed crates only"
                            ],
                            isMultiSelect: false
                        )
                    ],
                    resolvedAnswers: nil,
                    timestampMs: nil
                )
            ]
        }

        if args.contains("-orbitDemoChat") {
            seedDemoChatShowcase()
        }

        if let demoCompIdx = args.firstIndex(of: "-orbitDemoComposer"), demoCompIdx + 1 < args.count {
            hasDemoComposerLaunch = true
            composerText = args[demoCompIdx + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.refreshWorkspaceFiles()
            }
        }

        if let execPtyIdx = args.firstIndex(of: "-orbitExecPty"), execPtyIdx + 1 < args.count {
            let cmd = args[execPtyIdx + 1]
            if !cmd.isEmpty {
                pendingLaunchPtyCommand = cmd
                ptyLaunchCmdDispatched = false
            }
        } else if let ptyCmdIdx = args.firstIndex(of: "-orbitPtyCmd"), ptyCmdIdx + 1 < args.count {
            let cmd = args[ptyCmdIdx + 1]
            if !cmd.isEmpty {
                pendingLaunchPtyCommand = cmd
                ptyLaunchCmdDispatched = false
            }
        }

        if let pairIdx = args.firstIndex(of: "-orbitPairUri"), pairIdx + 1 < args.count {
            let uri = args[pairIdx + 1]
            if !uri.isEmpty {
                pairHostAsync(uri: uri)
            }
        }

        if let targetAid = debugSelectAgentId {
            if let matchingHost = hosts.first(where: {
                detail(forHostId: $0.hostId)?.agents.contains(where: { $0.agentId == targetAid && $0.archivedAtRfc3339 == nil }) == true
            }) {
                debugSelectAgentId = nil
                selectAgent(hostId: matchingHost.hostId, agentId: targetAid)
            } else if let firstAgent = currentHostDetail?.agents.first(where: { $0.agentId == targetAid && $0.archivedAtRfc3339 == nil }) {
                debugSelectAgentId = nil
                selectAgent(firstAgent.agentId)
            }
        }

        if autoSelectLatestAgentOnLoad, selectedAgentId == nil,
           let firstAgent = currentHostDetail?.agents.first(where: { !$0.isPersonalRouter }) {
            autoSelectLatestAgentOnLoad = false
            selectAgent(firstAgent.agentId)
        }

        if let sheetIdx = args.firstIndex(of: "-orbitOpenSheet"), sheetIdx + 1 < args.count {
            let target = args[sheetIdx + 1].lowercased()
            if target == "diff" || target == "gitdiff" {
                explicitDiffSheetRequested = true
                openGitDiff(preferSheet: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                switch target {
                case "drawer":
                    self.isDrawerOpen = true
                case "diff", "gitdiff":
                    self.openGitDiff(preferSheet: true)
                case "pty", "terminal":
                    self.openTerminal()
                case "model", "models", "modelpicker":
                    self.isModelPickerPresented = true
                case "pair", "qr":
                    self.presentSheetSafely(.qrPair)
                case "directory":
                    self.openDirectoryBrowser()
                case "files":
                    self.openWorkspaceFiles()
                case "overview":
                    self.openSessionOverview()
                case "board":
                    if let wsId = self.activeWorkspace?.workspaceId {
                        self.openWorkspaceBoard(workspaceId: wsId)
                    }
                case "sidequestion", "btw":
                    self.openSideQuestion()
                case "automations", "schedules":
                    self.presentSheetSafely(.automations)
                case "archived":
                    self.presentSheetSafely(.archivedThreads)
                case "settings", "quotas":
                    self.presentSheetSafely(.settings)
                default:
                    break
                }
            }
        }

        if let slashIdx = args.firstIndex(of: "-orbitSlash"), slashIdx + 1 < args.count {
            let raw = args[slashIdx + 1].lowercased()
            if let dir = OrbitSlashDirective(rawValue: raw) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    self?.slashDirective = dir
                }
            }
        }

        if let textIdx = args.firstIndex(of: "-orbitComposerText"), textIdx + 1 < args.count {
            let txt = args[textIdx + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.composerText = txt
                if txt.contains("@") {
                    self.refreshWorkspaceFiles()
                    self.refreshGitReview()
                }
            }
        }
        #endif
    }

    // MARK: - Core Event Handling

    func handleCoreEvent(_ event: FfiCoreEvent) {
        if isAppInBackground {
            needsForegroundResync = true
            switch event {
            case .fleetChanged:
                break
            case let .hostChanged(_, hostId):
                backgroundChangedHostIds.insert(hostId)
                if let key = openProviderTimelineByHost[hostId] {
                    dirtyProviderTimelines.insert(key)
                }
            case let .timelineChanged(_, hostId, agentId):
                stageState.signalOlderHistory(hostId: hostId, agentId: agentId)
                backgroundChangedHostIds.insert(hostId)
            case let .gitChanged(_, hostId, _):
                if hostId == selectedHostId {
                    isGitReviewStale = true
                    isWorkspaceFilesStale = true
                }
            case .terminalChanged:
                break
            case let .composerDraftChanged(_, hostId, _):
                backgroundChangedHostIds.insert(hostId)
            case .uiPreferencesChanged:
                needsForegroundUiPrefsResync = true
            }
            return
        }

        switch event {
        case .fleetChanged:
            scheduleCoalescedFleetHostReload(
                fleet: true,
                hostId: selectedHostId,
                cloudSync: true
            )

        case let .hostChanged(_, hostId):
            if let key = openProviderTimelineByHost[hostId] {
                if providerTimelineTasks[key] != nil {
                    dirtyProviderTimelines.insert(key)
                } else {
                    scheduleProviderSubagentEventsRefresh(
                        parentAgentId: key.parentAgentId, subagentId: key.subagentId, hostId: hostId
                    )
                }
            }
            scheduleCoalescedFleetHostReload(
                fleet: true,
                hostId: hostId,
                cloudSync: false
            )
            hostChangedSubject.send(hostId)

        case let .timelineChanged(_, hostId, agentId):
            stageState.signalOlderHistory(hostId: hostId, agentId: agentId)
            if hostId == selectedHostId, agentId == selectedAgentId, !stageState.isLoadingOlderTurns {
                scheduleCoalescedStageReload(hostId: hostId, agentId: agentId)
            }
            timelineChangedSubject.send((hostId: hostId, agentId: agentId))

        case let .gitChanged(_, hostId, _):
            if hostId == selectedHostId {
                scheduleCoalescedGitAndFilesRefresh(hostId: hostId)
            }

        case let .terminalChanged(_, hostId, slot):
            if hostId == selectedHostId, activeSheet?.isPty == true,
               slot == currentHostDetail?.activeTerminalSlot || currentHostDetail == nil {
                scheduleCoalescedTerminalRefresh(hostId: hostId)
            }

        case let .composerDraftChanged(_, hostId, scopeKey):
            handleRemoteComposerDraftChanged(hostId: hostId, scopeKey: scopeKey)

        case .uiPreferencesChanged:
            hydrateUiPreferencesFromCore()
        }
    }

    func currentLiveComposerDraftConfig() -> FfiComposerDraftConfig {
        FfiComposerDraftConfig(
            provider: selectedProvider,
            acpAgentId: nil,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: fastModeEnabled,
            mode: selectedMode
        )
    }

    func publishLiveComposerDraft(immediate: Bool) {
        guard !isApplyingRemoteComposerDraft, let hid = selectedHostId, let core else { return }
        let isDraft = isDraftNewSession || (selectedAgentId?.isEmpty ?? true)
        let wireScope = isDraft ? "__draft__" : (selectedAgentId ?? "__draft__")
        let textSnapshot = composerText
        let cfg: FfiComposerDraftConfig? = isDraft ? currentLiveComposerDraftConfig() : nil
        coreWriteQueue.async {
            core.syncComposerDraft(
                hostId: hid,
                scopeKey: wireScope,
                text: textSnapshot,
                config: cfg,
                immediate: immediate
            )
        }
    }

    func defaultDraftCwd(forHostId hostId: String) -> String {
        if selectedHostId == hostId, !activeCwd.isEmpty, activeCwd != "~" {
            return OrbitPathLogic.normalizePath(activeCwd)
        }
        if let firstPinned = projects.first(where: { $0.hostId == hostId })?.directories.first,
           !firstPinned.isEmpty {
            return OrbitPathLogic.normalizePath(firstPinned)
        }
        if let firstWs = detail(forHostId: hostId)?.workspaces.first?.cwd,
           !firstWs.isEmpty {
            return OrbitPathLogic.normalizePath(firstWs)
        }
        if let firstRepo = detail(forHostId: hostId)?.discoveredProjects.first?.path,
           !firstRepo.isEmpty {
            return OrbitPathLogic.normalizePath(firstRepo)
        }
        if selectedHostId == hostId, !activeCwd.isEmpty {
            return OrbitPathLogic.normalizePath(activeCwd)
        }
        return "~"
    }

    /// Persists the active composer draft strictly to local disk (`composer_drafts.json`)
    /// without publishing a live sync frame to the daemon.
    public func persistComposerDraftLocallyNow() {
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
    }

    func currentLiveComposerWireKey() -> String? {
        guard let hid = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty else {
            return nil
        }
        let isDraft = isDraftNewSession || (selectedAgentId?.isEmpty ?? true)
        let wireScope = isDraft ? "__draft__" : (selectedAgentId ?? "__draft__")
        return "\(hid)::\(wireScope)"
    }

    func isHostOnlineWithDraftSync(_ hostId: String) -> Bool {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return false }
        let card = hostDetailsByHostId[cleanHost]?.host ?? hosts.first(where: { $0.hostId == cleanHost })
        guard let card, card.composerDraftSyncSupported else { return false }
        return card.connectionState == .onlineDirect || card.connectionState == .onlineRelay
    }

    func trackHostDraftSyncConnectivity(hostId: String, card: FfiHostCard) {
        let isOnlineWithSync = card.composerDraftSyncSupported
            && (card.connectionState == .onlineDirect || card.connectionState == .onlineRelay)
        if isOnlineWithSync {
            let inserted = onlineDraftSyncHostIds.insert(hostId).inserted
            if inserted {
                reconcileRemoteSyncedComposerDrafts(forHostId: hostId)
            }
        } else {
            onlineDraftSyncHostIds.remove(hostId)
        }
    }

    func localDraftIsFromRemote(hostId: String, wireScope: String) -> Bool {
        let isDraft = wireScope == "__draft__"
        let activeMatches = selectedHostId == hostId && (
            (isDraft && isDraftNewSession) || (!isDraft && selectedAgentId == wireScope)
        )
        if activeMatches && composerState.isActiveDraftFromRemote {
            return true
        }
        if isDraft {
            let draftPrefix = "draft::\(hostId)::"
            let wsPrefix = "workspace::\(hostId)::"
            for (k, v) in composerDraftsByScope where k.hasPrefix(draftPrefix) || k.hasPrefix(wsPrefix) {
                if v.isFromRemote { return true }
            }
            return false
        }
        return composerDraftsByScope["agent::\(hostId)::\(wireScope)"]?.isFromRemote == true
    }

    func applyRemoteComposerDraftSnapshot(
        hostId cleanHost: String,
        drafts: [FfiComposerDraftState],
        clearUntaggedPersistedDrafts: Bool
    ) {
        var liveScopes = Set<String>()
        for draft in drafts {
            let s = draft.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { liveScopes.insert(s) }
            applyRemoteSyncedComposerDraft(hostId: cleanHost, draft: draft)
        }
        let prevScopes = remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
        let hostOnlineWithSync = isHostOnlineWithDraftSync(cleanHost)

        func maybeClearScope(_ wireScope: String) {
            guard !wireScope.isEmpty, !wireScope.hasPrefix("opt_"), !liveScopes.contains(wireScope) else {
                return
            }
            let wireKey = "\(cleanHost)::\(wireScope)"
            let wasInSnapshot = prevScopes.contains(wireScope)
            let isFromRemote = localDraftIsFromRemote(hostId: cleanHost, wireScope: wireScope)
            let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
            let shouldClear = clearUntaggedPersistedDrafts
                ? (!wasEditedLocally || isFromRemote || wasInSnapshot)
                : OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                    isHostOnlineWithDraftSync: hostOnlineWithSync,
                    isDraftFromRemote: isFromRemote,
                    wasPreviouslyInRemoteSnapshot: wasInSnapshot,
                    wasLocallyEditedInSession: wasEditedLocally
                )
            if shouldClear {
                applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: wireScope)
            }
        }

        for vanished in prevScopes where !liveScopes.contains(vanished) {
            applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: vanished)
        }
        let agentPrefix = "agent::\(cleanHost)::"
        let draftPrefix = "draft::\(cleanHost)::"
        let wsPrefix = "workspace::\(cleanHost)::"
        var checkedDraftScope = false
        for localKey in Array(composerDraftsByScope.keys) {
            if localKey.hasPrefix(agentPrefix) {
                let aid = String(localKey.dropFirst(agentPrefix.count))
                maybeClearScope(aid)
            } else if (localKey.hasPrefix(draftPrefix) || localKey.hasPrefix(wsPrefix)) && !checkedDraftScope {
                checkedDraftScope = true
                maybeClearScope("__draft__")
            }
        }
        if selectedHostId == cleanHost, !composerText.isEmpty {
            if isDraftNewSession {
                maybeClearScope("__draft__")
            } else if let aid = selectedAgentId, !aid.isEmpty {
                maybeClearScope(aid)
            }
        }
        remoteSyncedComposerScopesByHost[cleanHost] = liveScopes
        flushPersistedComposerDraftsNow()
    }

    func reconcileRemoteSyncedComposerDrafts(forHostId hostId: String) {
        guard let core else { return }
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return }
        remoteDraftGlobalSequence &+= 1
        let seq = remoteDraftGlobalSequence
        remoteDraftLatestSnapshotSeqByHost[cleanHost] = seq
        coreReadQueue.async { [weak self] in
            let drafts = core.listSyncedComposerDrafts(hostId: cleanHost)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.core === core,
                      self.remoteDraftLatestSnapshotSeqByHost[cleanHost] == seq,
                      self.isHostOnlineWithDraftSync(cleanHost) else {
                    return
                }
                self.applyRemoteComposerDraftSnapshot(
                    hostId: cleanHost,
                    drafts: drafts,
                    clearUntaggedPersistedDrafts: false
                )
            }
        }
    }

    func handleRemoteComposerDraftChanged(hostId: String, scopeKey: String) {
        guard let core else { return }
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanScope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanScope.isEmpty else { return }
        remoteDraftGlobalSequence &+= 1
        let seq = remoteDraftGlobalSequence
        if cleanScope == "*" {
            remoteDraftLatestSnapshotSeqByHost[cleanHost] = seq
            coreReadQueue.async { [weak self] in
                let drafts = core.listSyncedComposerDrafts(hostId: cleanHost)
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.core === core,
                          self.remoteDraftLatestSnapshotSeqByHost[cleanHost] == seq else {
                        return
                    }
                    self.applyRemoteComposerDraftSnapshot(
                        hostId: cleanHost,
                        drafts: drafts,
                        clearUntaggedPersistedDrafts: true
                    )
                }
            }
            return
        }
        let wireKey = "\(cleanHost)::\(cleanScope)"
        remoteDraftLatestSeqByScope[wireKey] = seq
        coreReadQueue.async { [weak self] in
            let single = core.syncedComposerDraft(hostId: cleanHost, scopeKey: cleanScope)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.core === core,
                      (self.remoteDraftLatestSeqByScope[wireKey] ?? 0) <= seq,
                      (self.remoteDraftLatestSnapshotSeqByHost[cleanHost] ?? 0) <= seq else {
                    return
                }
                if let draft = single {
                    var known = self.remoteSyncedComposerScopesByHost[cleanHost] ?? Set<String>()
                    known.insert(cleanScope)
                    self.remoteSyncedComposerScopesByHost[cleanHost] = known
                    self.applyRemoteSyncedComposerDraft(hostId: cleanHost, draft: draft)
                    self.flushPersistedComposerDraftsNow()
                } else {
                    self.remoteSyncedComposerScopesByHost[cleanHost]?.remove(cleanScope)
                    self.applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: cleanScope)
                }
            }
        }
    }

    func applyRemoteClearedComposerDraft(hostId: String, scopeKey: String) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireScope = scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !wireScope.isEmpty else { return }
        let isDraft = wireScope == "__draft__"
        let wireKey = "\(cleanHost)::\(wireScope)"
        locallyEditedComposerWireScopes.remove(wireKey)
        let activeMatches = selectedHostId == cleanHost && (
            (isDraft && isDraftNewSession) || (!isDraft && selectedAgentId == wireScope)
        )

        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        var didMutate = false
        // Use a plain nested function instead of a local `{ [weak self] ... }` closure:
        // Xcode 26.6's `-O` SIL stack-promotion pass miscompiles stack-promoted weak captures
        // in local non-escaping closures (emitting `swift_weakInit` immediately followed by
        // `swift_weakDestroy` and reusing the stack slot before calling the closure).
        func clearEntryText(_ key: String) {
            guard var existing = composerDraftsByScope[key] else { return }
            if !existing.text.isEmpty || existing.isFromRemote {
                existing.text = ""
                existing.isFromRemote = false
                didMutate = true
            }
            let stillHasAttachments = existing.slashDirective != nil
                || !existing.attachedContexts.isEmpty
                || !existing.quotedDiffSnippets.isEmpty
                || !existing.registeredInlineMentions.isEmpty
            if stillHasAttachments {
                composerDraftsByScope[key] = existing
            } else {
                composerDraftsByScope.removeValue(forKey: key)
                didMutate = true
            }
        }

        if activeMatches {
            composerState.isActiveDraftFromRemote = false
            if !composerText.isEmpty {
                composerText = ""
                didMutate = true
            }
            let activeKey = activeComposerScopeKey.isEmpty ? currentComposerScopeKey() : activeComposerScopeKey
            clearEntryText(activeKey)
        }
        var extraSqliteKeys: [String] = []
        if isDraft {
            let draftPrefix = "draft::\(cleanHost)::"
            let wsPrefix = "workspace::\(cleanHost)::"
            for key in Array(composerDraftsByScope.keys) where key.hasPrefix(draftPrefix) || key.hasPrefix(wsPrefix) {
                extraSqliteKeys.append(key)
                clearEntryText(key)
            }
            let defCwdKey = "draft::\(cleanHost)::\(OrbitPathLogic.normalizePath(defaultDraftCwd(forHostId: cleanHost)))"
            extraSqliteKeys.append(defCwdKey)
        } else {
            clearEntryText("agent::\(cleanHost)::\(wireScope)")
        }

        // Always delete the backing SQLite draft envelope — even for non-active scopes or
        // before `OmniComposerView.onAppear` binds `activeSqliteScopeKey` — so switching back
        // to the session can NEVER resurrect cleared text.
        composerState.clearSqliteDraftNow(
            store: self,
            hostId: cleanHost,
            agentId: isDraft ? nil : wireScope,
            explicitScopeKeys: extraSqliteKeys
        )

        if didMutate {
            flushPersistedComposerDraftsNow()
        }
    }

    func applyRemoteSyncedComposerDraft(hostId: String, draft: FfiComposerDraftState) {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let wireScope = draft.scopeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !wireScope.isEmpty else { return }
        let isDraft = wireScope == "__draft__"
        let wireKey = "\(cleanHost)::\(wireScope)"
        locallyEditedComposerWireScopes.remove(wireKey)
        let activeMatches = selectedHostId == cleanHost && (
            (isDraft && isDraftNewSession) || (!isDraft && selectedAgentId == wireScope)
        )
        let targetLocalKey: String? = isDraft
            ? (activeMatches ? currentComposerScopeKey() : "draft::\(cleanHost)::\(defaultDraftCwd(forHostId: cleanHost))")
            : "agent::\(cleanHost)::\(wireScope)"

        let prevApplying = isApplyingRemoteComposerDraft
        isApplyingRemoteComposerDraft = true
        defer { isApplyingRemoteComposerDraft = prevApplying }

        if activeMatches {
            composerState.isActiveDraftFromRemote = !draft.text.isEmpty
            if composerText != draft.text {
                composerText = draft.text
            }
            if isDraft, let cfg = draft.config {
                if let prov = cfg.provider, selectedProvider != prov {
                    selectedProvider = prov
                }
                if selectedModel != cfg.model {
                    selectedModel = cfg.model
                }
                if selectedEffort != cfg.effort {
                    selectedEffort = cfg.effort
                }
                if let fm = cfg.fastMode, fastModeEnabled != fm {
                    fastModeEnabled = fm
                }
                if let m = cfg.mode, selectedMode != m {
                    selectedMode = m
                }
                hasUserCustomizedDraftModel = true
                draftSelectionsByHostProvider[draftModelKey(for: selectedProvider)] = (selectedModel, selectedEffort)
                scheduleRefreshResolvedModelSelection()
            }
            saveCurrentComposerDraft()
            if draft.text.isEmpty {
                // Also clear any sibling draft/workspace keys and SQLite envelope (e.g. `__draft__`
                // text cleared on new-session submit while daemon preserves `config`).
                var extraSqliteKeys: [String] = []
                if isDraft {
                    let draftPrefix = "draft::\(cleanHost)::"
                    let wsPrefix = "workspace::\(cleanHost)::"
                    for key in Array(composerDraftsByScope.keys) where key.hasPrefix(draftPrefix) || key.hasPrefix(wsPrefix) {
                        extraSqliteKeys.append(key)
                        if var existing = composerDraftsByScope[key] {
                            existing.text = ""
                            existing.isFromRemote = false
                            let hasExtras = existing.slashDirective != nil
                                || !existing.attachedContexts.isEmpty
                                || !existing.quotedDiffSnippets.isEmpty
                                || !existing.registeredInlineMentions.isEmpty
                            if hasExtras {
                                composerDraftsByScope[key] = existing
                            } else {
                                composerDraftsByScope.removeValue(forKey: key)
                            }
                        }
                    }
                }
                composerState.clearSqliteDraftNow(
                    store: self,
                    hostId: cleanHost,
                    agentId: isDraft ? nil : wireScope,
                    explicitScopeKeys: extraSqliteKeys
                )
                flushPersistedComposerDraftsNow()
            } else {
                scheduleSaveAndPersistComposerDraft()
            }
        } else if draft.text.isEmpty {
            applyRemoteClearedComposerDraft(hostId: cleanHost, scopeKey: wireScope)
        } else if let key = targetLocalKey {
            if var existing = composerDraftsByScope[key] {
                if existing.text != draft.text || !existing.isFromRemote {
                    existing.text = draft.text
                    existing.isFromRemote = true
                    composerDraftsByScope[key] = existing
                    scheduleSaveAndPersistComposerDraft()
                }
            } else {
                composerDraftsByScope[key] = OrbitScopeComposerDraft(
                    text: draft.text,
                    slashDirective: nil,
                    attachedContexts: [],
                    quotedDiffSnippets: [],
                    registeredInlineMentions: [],
                    isFromRemote: true
                )
                scheduleSaveAndPersistComposerDraft()
            }
        }
    }

    func hydrateRemoteSyncedComposerDraft(hostId: String?, agentId: String?) {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty, let core else {
            return
        }
        let cleanAgent = agentId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let wireScope = cleanAgent.isEmpty ? "__draft__" : cleanAgent
        let wireKey = "\(hid)::\(wireScope)"
        remoteDraftGlobalSequence &+= 1
        let seq = remoteDraftGlobalSequence
        remoteDraftLatestSeqByScope[wireKey] = seq
        coreReadQueue.async { [weak self] in
            let draft = core.syncedComposerDraft(hostId: hid, scopeKey: wireScope)
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.core === core,
                      (self.remoteDraftLatestSeqByScope[wireKey] ?? 0) <= seq,
                      (self.remoteDraftLatestSnapshotSeqByHost[hid] ?? 0) <= seq else {
                    return
                }
                if let draft, draft.updatedAtMs > 0 {
                    var known = self.remoteSyncedComposerScopesByHost[hid] ?? Set<String>()
                    known.insert(wireScope)
                    self.remoteSyncedComposerScopesByHost[hid] = known
                    self.applyRemoteSyncedComposerDraft(hostId: hid, draft: draft)
                } else {
                    let wasInSnapshot = self.remoteSyncedComposerScopesByHost[hid]?.contains(wireScope) == true
                    self.remoteSyncedComposerScopesByHost[hid]?.remove(wireScope)
                    if OrbitComposerDraftSyncLogic.shouldClearMissingRemoteDraft(
                        isHostOnlineWithDraftSync: self.isHostOnlineWithDraftSync(hid),
                        isDraftFromRemote: self.localDraftIsFromRemote(hostId: hid, wireScope: wireScope),
                        wasPreviouslyInRemoteSnapshot: wasInSnapshot,
                        wasLocallyEditedInSession: self.locallyEditedComposerWireScopes.contains(wireKey)
                    ) {
                        self.applyRemoteClearedComposerDraft(hostId: hid, scopeKey: wireScope)
                    }
                }
            }
        }
    }

    func reconcileDraftAgainstObservedStagePrompts(
        hostId: String,
        agentId: String,
        stage: FfiAgentStage,
        agentCard: FfiAgentCard?,
        allowInitialMatchCheck: Bool = false
    ) {
        let wireKey = "\(hostId)::\(agentId)"
        var latestSeq: UInt64 = 0
        var promptCandidates: [String] = []
        for turn in stage.turns.reversed() {
            if case let .userPrompt(seq, _, text, displayText, _, _, _, _, _) = turn.userPrompt, seq > 0 {
                latestSeq = seq
                if !displayText.isEmpty { promptCandidates.append(displayText) }
                if !text.isEmpty && text != displayText { promptCandidates.append(text) }
                break
            }
        }
        let prevMaxSeq = maxSeenUserPromptSeqByAgentKey[wireKey]
        let isNewPrompt = latestSeq > 0 && (prevMaxSeq.map { latestSeq > $0 } ?? false)
        if latestSeq > (prevMaxSeq ?? 0) {
            maxSeenUserPromptSeqByAgentKey[wireKey] = latestSeq
        }

        let serverQueue = agentCard?.queuedPrompts ?? []
        let prevQueueIds = seenServerQueueIdsByAgentKey[wireKey]
        let currentQueueIds = Set(serverQueue.map(\.queueId))
        let newlyQueued = prevQueueIds.map { prev in
            serverQueue.filter { !prev.contains($0.queueId) }
        } ?? []
        seenServerQueueIdsByAgentKey[wireKey] = currentQueueIds

        var allCandidates = promptCandidates
        var newCandidates: [String] = isNewPrompt ? promptCandidates : []
        for q in serverQueue where !q.displayText.isEmpty {
            allCandidates.append(q.displayText)
        }
        for q in newlyQueued where !q.displayText.isEmpty {
            newCandidates.append(q.displayText)
        }
        guard !allCandidates.isEmpty else { return }

        let isActive = selectedHostId == hostId && !isDraftNewSession && selectedAgentId == agentId
        let localScopeKey = "agent::\(hostId)::\(agentId)"
        let draftText = isActive ? composerText : (composerDraftsByScope[localScopeKey]?.text ?? "")
        guard !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let isFromRemote = localDraftIsFromRemote(hostId: hostId, wireScope: agentId)
        let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
        let isInitialLoad = prevMaxSeq == nil || allowInitialMatchCheck

        if !newCandidates.isEmpty,
           OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
            draftText: draftText,
            submittedCandidates: newCandidates,
            isNewlyObservedPrompt: true,
            isFromRemote: isFromRemote,
            wasLocallyEditedInSession: wasEditedLocally,
            isRemoteDraftAbsentOnOnlineHost: false
           ) {
            remoteSyncedComposerScopesByHost[hostId]?.remove(agentId)
            applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: agentId)
            return
        }

        let candidateList = !newCandidates.isEmpty ? newCandidates : allCandidates
        let shouldVerifyAgainstDaemon = (!newCandidates.isEmpty || isInitialLoad)
            && isHostOnlineWithDraftSync(hostId)
            && OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: draftText,
                submittedCandidates: candidateList,
                isNewlyObservedPrompt: !newCandidates.isEmpty,
                isFromRemote: isFromRemote,
                wasLocallyEditedInSession: wasEditedLocally,
                isRemoteDraftAbsentOnOnlineHost: true
            )
        guard shouldVerifyAgainstDaemon, let core else { return }
        let capturedDraftText = draftText
        coreReadQueue.async { [weak self] in
            let remoteDraft = core.syncedComposerDraft(hostId: hostId, scopeKey: agentId)
            let remoteAbsent = remoteDraft == nil || remoteDraft?.text.isEmpty == true
            guard remoteAbsent else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                let stillActive = self.selectedHostId == hostId && !self.isDraftNewSession && self.selectedAgentId == agentId
                let currentText = stillActive ? self.composerText : (self.composerDraftsByScope[localScopeKey]?.text ?? "")
                guard currentText == capturedDraftText else { return }
                self.remoteSyncedComposerScopesByHost[hostId]?.remove(agentId)
                self.applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: agentId)
            }
        }
    }

    func reconcileQueuedPromptsAgainstDrafts(hostId: String, agents: [FfiAgentCard]) {
        for card in agents {
            let aid = card.agentId
            let wireKey = "\(hostId)::\(aid)"
            let currentIds = Set(card.queuedPrompts.map(\.queueId))
            let prevIds = seenServerQueueIdsByAgentKey[wireKey]
            seenServerQueueIdsByAgentKey[wireKey] = currentIds
            guard let prevIds else { continue }
            let addedTexts = card.queuedPrompts
                .filter { !prevIds.contains($0.queueId) && !$0.displayText.isEmpty }
                .map(\.displayText)
            guard !addedTexts.isEmpty else { continue }

            let isActive = selectedHostId == hostId && !isDraftNewSession && selectedAgentId == aid
            let localScopeKey = "agent::\(hostId)::\(aid)"
            let draftText = isActive ? composerText : (composerDraftsByScope[localScopeKey]?.text ?? "")
            guard !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }

            let isFromRemote = localDraftIsFromRemote(hostId: hostId, wireScope: aid)
            let wasEditedLocally = locallyEditedComposerWireScopes.contains(wireKey)
            if OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                draftText: draftText,
                submittedCandidates: addedTexts,
                isNewlyObservedPrompt: true,
                isFromRemote: isFromRemote,
                wasLocallyEditedInSession: wasEditedLocally,
                isRemoteDraftAbsentOnOnlineHost: false
            ) {
                remoteSyncedComposerScopesByHost[hostId]?.remove(aid)
                applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: aid)
            } else if isHostOnlineWithDraftSync(hostId),
                      let core,
                      OrbitComposerDraftSyncLogic.shouldClearDraftMatchingSubmittedPrompt(
                        draftText: draftText,
                        submittedCandidates: addedTexts,
                        isNewlyObservedPrompt: true,
                        isFromRemote: isFromRemote,
                        wasLocallyEditedInSession: wasEditedLocally,
                        isRemoteDraftAbsentOnOnlineHost: true
                      ) {
                let capturedText = draftText
                coreReadQueue.async { [weak self] in
                    let remoteDraft = core.syncedComposerDraft(hostId: hostId, scopeKey: aid)
                    guard remoteDraft == nil || remoteDraft?.text.isEmpty == true else { return }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.core === core else { return }
                        let stillActive = self.selectedHostId == hostId && !self.isDraftNewSession && self.selectedAgentId == aid
                        let currentText = stillActive ? self.composerText : (self.composerDraftsByScope[localScopeKey]?.text ?? "")
                        guard currentText == capturedText else { return }
                        self.remoteSyncedComposerScopesByHost[hostId]?.remove(aid)
                        self.applyRemoteClearedComposerDraft(hostId: hostId, scopeKey: aid)
                    }
                }
            }
        }
    }

    func applyAuthoritativeAgentConfig(_ card: FfiAgentCard) {
        batchModelSelectionUpdates {
            if selectedProvider != card.provider { selectedProvider = card.provider }
            if selectedModel != card.model { selectedModel = card.model }
            if selectedEffort != card.effort { selectedEffort = card.effort }
            if fastModeEnabled != card.fastMode { fastModeEnabled = card.fastMode }
            if selectedMode != card.mode { selectedMode = card.mode }
        }
    }

    func scheduleCoalescedFleetHostReload(
        fleet: Bool,
        hostId: String?,
        cloudSync: Bool
    ) {
        if fleet { pendingFleetReloadNeeded = true }
        if let hid = hostId { pendingHostDetailRefreshIds.insert(hid) }
        if cloudSync { pendingCloudSyncRefreshNeeded = true }
        guard pendingFleetHostCoalesceWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingFleetHostCoalesceWorkItem = nil
                let needFleet = self.pendingFleetReloadNeeded
                let hostIds = self.pendingHostDetailRefreshIds
                let needCloud = self.pendingCloudSyncRefreshNeeded
                self.pendingFleetReloadNeeded = false
                self.pendingHostDetailRefreshIds.removeAll()
                self.pendingCloudSyncRefreshNeeded = false
                if needFleet {
                    self.reloadFleet()
                }
                for hid in hostIds {
                    self.reloadHostDetail(hid)
                }
                if needCloud, let core = self.core {
                    self.coreReadQueue.async { [weak self] in
                        let nextSync = core.cloudSyncStatus()
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if self.cloudSyncStatus != nextSync {
                                self.cloudSyncStatus = nextSync
                            }
                        }
                    }
                }
            }
        }
        pendingFleetHostCoalesceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(65), execute: work)
    }

    func scheduleCoalescedGitAndFilesRefresh(hostId: String) {
        let gitVisible = isPadDiffInspectorVisible || activeSheet?.isGitDiff == true
        let filesVisible = (isPadDiffInspectorVisible && padInspectorTab == .files)
            || activeSheet?.isWorkspaceFiles == true
        if !gitVisible { isGitReviewStale = true }
        if !filesVisible { isWorkspaceFilesStale = true }
        guard gitVisible || filesVisible else { return }
        guard pendingGitRefreshWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingGitRefreshWorkItem = nil
                guard self.selectedHostId == hostId, let core = self.core else { return }
                let cwd = self.activeCwd
                let needGit = self.isPadDiffInspectorVisible || self.activeSheet?.isGitDiff == true
                let needFiles = (self.isPadDiffInspectorVisible && self.padInspectorTab == .files)
                    || self.activeSheet?.isWorkspaceFiles == true
                self.gitFetchEpoch &+= 1
                let epoch = self.gitFetchEpoch
                self.coreReadQueue.async { [weak self] in
                    let nextReview = needGit ? core.gitReview(hostId: hostId, cwd: cwd, path: nil) : nil
                    let nextFiles = needFiles ? core.workspaceFiles(hostId: hostId, cwd: cwd) : nil
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.gitFetchEpoch == epoch,
                              self.selectedHostId == hostId,
                              OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                        if let nextReview {
                            self.applyGitReviewSnapshot(nextReview)
                        }
                        if let nextFiles {
                            self.applyWorkspaceFiles(nextFiles, hostId: hostId, cwd: cwd)
                        }
                    }
                }
            }
        }
        pendingGitRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    func scheduleCoalescedTerminalRefresh(hostId: String) {
        pendingTerminalDeltaHostId = hostId
        guard pendingTerminalRefreshWorkItem == nil, !terminalDeltaInFlight else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingTerminalRefreshWorkItem = nil
                guard let hostId = self.pendingTerminalDeltaHostId else { return }
                self.pendingTerminalDeltaHostId = nil
                guard self.selectedHostId == hostId,
                      self.activeSheet?.isPty == true,
                      let core = self.core else { return }
                guard let detail = self.currentHostDetail, let terminalId = detail.activeTerminalId else { return }
                let slot = detail.activeTerminalSlot
                let hostEpoch = self.hostSelectionEpoch
                let screenGeneration = self.terminalState.screenGeneration
                let revision = self.terminalState.deltaRevision(hostId: hostId, slot: slot, terminalId: terminalId)
                self.terminalDeltaInFlight = true
                self.terminalFetchEpoch &+= 1
                let epoch = self.terminalFetchEpoch
                self.coreReadQueue.async { [weak self] in
                    let delta = core.terminalScreenDeltaSlot(hostId: hostId, slot: slot, sinceRevision: revision)
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.terminalDeltaInFlight = false
                        defer {
                            if let pending = self.pendingTerminalDeltaHostId {
                                self.scheduleCoalescedTerminalRefresh(hostId: pending)
                            }
                        }
                        guard self.core === core,
                              self.terminalFetchEpoch == epoch, self.hostSelectionEpoch == hostEpoch,
                              self.selectedHostId == hostId, self.activeSheet?.isPty == true,
                              self.terminalState.screenGeneration == screenGeneration,
                              self.currentHostDetail?.activeTerminalSlot == slot,
                              self.currentHostDetail?.activeTerminalId == terminalId,
                              let delta else { return }
                        self.terminalState.applyDelta(delta, hostId: hostId, terminalId: terminalId)
                    }
                }
            }
        }
        pendingTerminalRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }

    // MARK: - Fleet, Host & Session Selection

    func seedDemoChatShowcase() {
        isDemoChatMode = true
        let demoHostId = "demo-host"
        let demoAgentId = "demo-agent-ios-parity"
        let demoCwd = "~/Code/orbit"
        let demoHost = FfiHostCard(
            hostId: demoHostId,
            displayName: "Devbox Studio",
            hostname: "devbox.local",
            customName: nil,
            sshAlias: nil,
            routeMode: .auto,
            remoteDaemonPort: 7474,
            customDirectEndpoint: nil,
            viaSshTunnel: false,
            lastPingMs: 14,
            daemonVersion: appShortVersion,
            daemonProtocolVersion: 1,
            clientProtocolVersion: 1,
            osArch: "aarch64-apple-darwin",
            daemonPubkeyB64: "demoPubKeyOrbit082",
            directEndpoints: ["ws://127.0.0.1:7474"],
            relayUrl: nil,
            connectionState: .onlineDirect,
            lastError: nil,
            availableProviders: [.claudeCode, .codex],
            workspaceCount: 1,
            agentCount: 1,
            pendingApprovalCount: 0,
            supportsServerQueue: true,
            isLocal: false,
            meshParticipate: true
        )
        let demoCard = FfiAgentCard(
            agentId: demoAgentId,
            workspaceId: "demo-ws-1",
            cwd: demoCwd,
            title: "Align iOS Chat & Sidebar with Desktop v0.8.2",
            provider: .claudeCode,
            providerLabel: "Claude Code",
            model: "claude-sonnet-4-6",
            effort: .high,
            fastMode: false,
            mode: .acceptEdits,
            statusLabel: "Working",
            isRunning: true,
            hasBackgroundTasks: false,
            hasArmedTimers: false,
            hasRunningSubagents: false,
            hasPendingAsyncWork: false,
            isAwaitingPermission: false,
            parentAgentId: nil,
            parentHostId: nil,
            archivedAtRfc3339: nil,
            handle: "ios-parity",
            clusterSuggestion: nil,
            worktreeBranch: "feat/ios-parity",
            taskSummary: "Verifying markdown rendering & queue reorder",
            forkedFromAgentId: nil,
            forkedAtSeq: nil,
            acpAgentId: nil,
            attentionLabel: nil,
            latestSeq: 22,
            createdAtRfc3339: nil,
            lastHumanPromptAtRfc3339: nil,
            updatedAtRfc3339: "2026-11-22T06:00:00Z",
            isPinned: true,
            seenSeq: 22,
            isUnread: false,
            queuedPrompts: [
                FfiQueuedPrompt(queueId: "demo-q1", displayText: "Run XCTest suite & capture iOS screenshots", badges: [], createdAtRfc3339: "2026-11-22T06:01:00Z")
            ],
            labels: [:],
            isPersonalRouter: false,
            isForegroundRunning: true,
            isBackgroundWaiting: false,
            supportsFastMode: false
        )
        let demoDetail = FfiHostDetail(
            revision: 1,
            host: demoHost,
            discoveredProjects: [],
            directoryListing: nil,
            providerCatalogs: cachedFallbackCatalogs,
            workspaces: [
                FfiWorkspaceSummary(
                    workspaceId: "demo-ws-1",
                    title: "Orbit iOS Parity",
                    cwd: demoCwd,
                    gitBranch: "feat/ios-parity",
                    isWorktree: true,
                    missionGoal: "Ship v0.8.2 parity across stage, composer, sidebar, and sheets.",
                    projectRoot: demoCwd,
                    sourceCwd: demoCwd,
                    boardRevision: 2,
                    isCurated: true,
                    updatedAtRfc3339: "2026-11-22T06:00:00Z"
                )
            ],
            agents: [demoCard],
            archivedAgents: [],
            lastCreatedAgentId: nil,
            replacedOptimisticAgents: [:],
            quotas: [],
            terminals: [],
            activeTerminalId: nil,
            activeTerminalSlot: 1,
            schedules: [],
            providerSubagents: [:],
            gitReposByCwd: [:],
            workspaceBoards: [:],
            workspaceEvents: [:],
            workspaceOrganizeStatus: [:],
            acpAgents: [],
            artifacts: [],
            conditionalTimers: [],
            goalRuns: [],
            monitorWatches: [],
            workflowRuns: []
        )
        hosts = [demoHost]
        hostDetailsByHostId[demoHostId] = demoDetail
        currentHostDetail = demoDetail
        selectedHostId = demoHostId
        selectedAgentId = demoAgentId
        activeCwd = demoCwd
        let counts1 = FfiTurnWorkCounts(
            editedFileCount: 2, createdFileCount: 1, commandCount: 1, readFileCount: 3, searchCount: 1,
            subagentCount: 1, mcpServerCount: 0, otherToolCount: 0, thoughtCount: 1, narrationCount: 1,
            actionSteps: 4, totalSteps: 5, failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0,
            additions: 48, deletions: 12
        )
        let summary1 = FfiWorkSummaryResult(counts: counts1, label: "5 steps · 2 edited", liveLabel: "Running", liveDetail: nil, labelIncludesFailure: false)
        let replyMd = """
        All **iOS v0.8.2** fixes are wired in [OrbitIosLogic.swift](Sources/Store/OrbitIosLogic.swift#L42):

        | Layer | Status | Verification |
        | --- | --- | --- |
        | Stage & Markdown | Aligned | Unit tested |
        | Sidebar & Modals | Aligned | Zero duplicate IDs |
        """
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let startMs = nowMs - 18_000
        let replyItem1 = FfiTimelineItem.assistantMessage(
            seq: 10, itemId: "demo-msg-1", text: replyMd, streaming: false,
            blocks: parseMarkdownPreview(markdown: replyMd, streaming: false), timestampMs: nowMs
        )
        let turn1 = FfiStageTurn(
            key: "demo-turn-1", turnIndex: 0, anchorSeq: 1,
            userPrompt: .userPrompt(seq: 1, messageId: "demo-u1", text: "Align iOS chat, markdown tables, and sidebar with Desktop v0.8.2", displayText: "Align iOS chat, markdown tables, and sidebar with Desktop v0.8.2", slashDirective: nil, badges: [], inferredBadges: [], blocks: [], timestampMs: startMs),
            agentMessage: nil, isCompactionCommand: false, foldedSteps: [],
            workCounts: counts1, workSummaryLabel: summary1.label, workSummaryLiveLabel: summary1.liveLabel,
            workSummaryLiveDetail: nil, workSummaryIncludesFailure: false,
            thoughtDurationMs: 2_400, workDurationMs: 6_800, turnDurationMs: 9_200,
            terminalReply: replyItem1, lastAssistantReply: replyItem1, notices: [], compactions: [],
            liveSegments: [
                .stepGroup(key: "demo-sg-1", firstSeq: 2, items: [
                    .assistantThinking(seq: 2, itemId: "demo-t1", text: "Auditing FFI bindings and iOS view lifecycles.", headline: "Auditing iOS vs Desktop parity", timestampMs: startMs + 2_000)
                ], summary: summary1, thoughtDurationMs: 2_400, workDurationMs: 6_800, startedAtMs: startMs, latestActivityMs: nowMs, hasFollowingContent: true, hasRunningStep: false, workOrdinal: 0, foldHint: nil),
                .assistantMessage(key: "demo-am-1", item: replyItem1)
            ],
            turnDiffs: [], hasError: false, hasUnrecoveredError: false, hasActiveItem: false,
            startedAtMs: startMs, completedAtMs: nowMs,
            latestActivityMs: nowMs, latestVisibleProgressMs: nowMs
        )
        agentStage = FfiAgentStage(
            revision: 1, hostId: demoHostId, agent: demoCard, turns: [turn1],
            pendingPermissions: [], pendingQuestions: [], sessionTurnDiffs: [],
            insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
            latestSeq: 22
        )
        agentStageHostId = demoHostId
        agentStageScopeKey = OrbitAgentLogic.stageScopeKey(hostId: demoHostId, agentId: demoAgentId)
    }

    public func reloadFleet() {
        guard let core, !isDemoChatMode else { return }
        sidebarUpstreamReads += 1
        fleetFetchEpoch &+= 1
        let epoch = fleetFetchEpoch
        let reorderGeneration = projectReorderGeneration
        coreReadQueue.async { [weak self] in
            let snap = core.fleetOverview()
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishSidebarUpstreamRead() }
                guard self.fleetFetchEpoch == epoch, !self.isDemoChatMode, self.core === core else { return }
                if !self.hasCompletedInitialFleetLoad {
                    self.hasCompletedInitialFleetLoad = true
                }
                let removedHosts = Set(self.hosts.map(\.hostId))
                    .union(self.hostDetailsByHostId.keys).subtracting(snap.hosts.map(\.hostId))
                if self.hosts != snap.hosts { self.hosts = snap.hosts }
                for host in snap.hosts {
                    self.trackHostDraftSyncConnectivity(hostId: host.hostId, card: host)
                }
                for hostId in removedHosts { self.purgeHostCaches(hostId) }
                if self.projects != snap.projects { self.projects = snap.projects }
                if self.projectReorderRollback == nil, self.projectReorderGeneration == reorderGeneration,
                   self.projectOrder != snap.projectOrder {
                    self.projectOrder = snap.projectOrder
                }
                if self.totalPendingApprovals != snap.totalPendingApprovals {
                    self.totalPendingApprovals = snap.totalPendingApprovals
                }


                var hydratedHostIds = Set<String>()
                if self.selectedHostId == nil, let firstHost = snap.hosts.first {
                    self.selectHost(firstHost.hostId)
                    hydratedHostIds.insert(firstHost.hostId)
                } else if let hid = self.selectedHostId, !snap.hosts.contains(where: { $0.hostId == hid }) {
                    if let nextId = snap.hosts.first?.hostId {
                        self.selectHost(nextId)
                        hydratedHostIds.insert(nextId)
                    } else {
                        self.selectedHostId = nil
                        self.currentHostDetail = nil
                        self.selectedAgentId = nil
                        self.agentStage = nil
                        self.agentStageHostId = nil
                        self.agentStageScopeKey = nil
                        self.activeCwd = "~"
                        self.draftWorkspaceId = nil
                    }
                } else if !self.didConsumeInitialSelection, let hid = self.selectedHostId {
                    self.didConsumeInitialSelection = true
                    self.selectHost(hid)
                    hydratedHostIds.insert(hid)
                }
                for host in snap.hosts where self.hostDetailsByHostId[host.hostId] == nil && !hydratedHostIds.contains(host.hostId) {
                    self.reloadHostDetail(host.hostId)
                }
                self.refreshSidebar()
                self.refreshGlobalPendingDecisions()
                self.syncLiveActivityFromFleetState()
                self.scheduleRefreshResolvedModelSelection()
            }
        }
    }

    func currentComposerScopeKey() -> String {
        OrbitComposerLogic.scopedDraftKey(
            hostId: selectedHostId,
            agentId: selectedAgentId,
            draftWorkspaceId: draftWorkspaceId,
            draftCwd: activeCwd
        )
    }

    func scheduleSaveAndPersistComposerDraft() {
        saveCurrentComposerDraft()
        pendingDraftPersistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushPersistedComposerDraftsNow()
            }
        }
        pendingDraftPersistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }

    func saveCurrentComposerDraft() {
        let key = activeComposerScopeKey.isEmpty ? currentComposerScopeKey() : activeComposerScopeKey
        let hasContent = !composerText.isEmpty
            || slashDirective != nil
            || !attachedContexts.isEmpty
            || !quotedDiffSnippets.isEmpty
            || !registeredInlineMentions.isEmpty
        if hasContent {
            composerDraftsByScope[key] = OrbitScopeComposerDraft(
                text: composerText,
                slashDirective: slashDirective,
                attachedContexts: attachedContexts,
                quotedDiffSnippets: quotedDiffSnippets,
                registeredInlineMentions: registeredInlineMentions,
                isFromRemote: composerState.isActiveDraftFromRemote && !composerText.isEmpty
            )
        } else {
            composerDraftsByScope.removeValue(forKey: key)
        }
    }

    func restoreComposerDraftForCurrentScope() {
        let nextKey = currentComposerScopeKey()
        if activeComposerScopeKey != nextKey && composerState.isAutocompleteActive {
            composerState.isAutocompleteActive = false
        }
        activeComposerScopeKey = nextKey
        isRestoringDraft = true
        if let saved = composerDraftsByScope[nextKey] {
            composerState.isActiveDraftFromRemote = saved.isFromRemote && !saved.text.isEmpty
            composerText = saved.text
            slashDirective = saved.slashDirective
            attachedContexts = saved.attachedContexts
            quotedDiffSnippets = saved.quotedDiffSnippets
            registeredInlineMentions = saved.registeredInlineMentions
        } else {
            composerState.isActiveDraftFromRemote = false
            composerText = ""
            slashDirective = nil
            attachedContexts = []
            quotedDiffSnippets = []
            registeredInlineMentions = []
        }
        isRestoringDraft = false
        composerState.activateSqliteDraftScope(
            hostId: selectedHostId,
            agentId: selectedAgentId,
            draftWorkspaceId: draftWorkspaceId,
            draftCwd: activeCwd,
            store: self
        )
    }

    func flushPersistedComposerDraftsNow() {
        guard let draftURL = composerDraftFileURL else { return }
        pendingDraftPersistWorkItem?.cancel()
        pendingDraftPersistWorkItem = nil
        var encodedMap: [String: PersistedComposerDraftDTO] = [:]
        for (scopeKey, draft) in composerDraftsByScope {
            let ctxs: [PersistedComposerContextDTO] = draft.attachedContexts.compactMap { item in
                switch item {
                case let .file(path):
                    return PersistedComposerContextDTO(kind: "file", id: nil, label: path, secondary: nil, content: nil, staged: nil, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .gitDiff(staged, label):
                    return PersistedComposerContextDTO(kind: "gitDiff", id: nil, label: label, secondary: nil, content: nil, staged: staged, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .terminalOutput(label, content):
                    return PersistedComposerContextDTO(kind: "terminalOutput", id: nil, label: label, secondary: nil, content: content, staged: nil, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .assistantQuote(id, label, excerpt):
                    return PersistedComposerContextDTO(kind: "assistantQuote", id: id, label: label, secondary: nil, content: excerpt, staged: nil, lineNumber: nil, sizeBytes: nil, lineCount: nil)
                case let .stagedImage(id, filename, remotePath, _, sizeBytes, isUploading) where !isUploading && remotePath != nil:
                    return PersistedComposerContextDTO(kind: "stagedImage", id: id, label: filename, secondary: remotePath, content: nil, staged: nil, lineNumber: nil, sizeBytes: sizeBytes, lineCount: nil)
                case let .stagedFile(id, filename, remotePath, sizeBytes, isUploading) where !isUploading && remotePath != nil:
                    return PersistedComposerContextDTO(kind: "stagedFile", id: id, label: filename, secondary: remotePath, content: nil, staged: nil, lineNumber: nil, sizeBytes: sizeBytes, lineCount: nil)
                case let .inlineFile(id, filename, content, lineCount, sizeBytes):
                    return PersistedComposerContextDTO(kind: "inlineFile", id: id, label: filename, secondary: nil, content: content, staged: nil, lineNumber: nil, sizeBytes: sizeBytes, lineCount: lineCount)
                default:
                    return nil
                }
            }
            let quotes: [PersistedQuotedDiffDTO] = draft.quotedDiffSnippets.map { q in
                let kindTag: String = switch q.kind {
                case .added: "added"
                case .removed: "removed"
                case .context: "context"
                case .hunkHeader: "hunkHeader"
                case .meta: "meta"
                }
                return PersistedQuotedDiffDTO(id: q.id, path: q.path, lineNumber: q.lineNumber, kindTag: kindTag, content: q.content)
            }
            encodedMap[scopeKey] = PersistedComposerDraftDTO(
                text: draft.text,
                slashDirectiveRaw: draft.slashDirective?.rawValue,
                contexts: ctxs,
                quotes: quotes,
                isFromRemote: draft.isFromRemote ? true : nil
            )
        }
        draftPersistQueue.async {
            guard let data = try? JSONEncoder().encode(encodedMap) else { return }
            try? data.write(to: draftURL, options: [.atomic])
        }
    }

    nonisolated static func parsePersistedComposerDrafts(from url: URL) -> [String: OrbitScopeComposerDraft] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: PersistedComposerDraftDTO].self, from: data) else {
            return [:]
        }
        var restored: [String: OrbitScopeComposerDraft] = [:]
        for (scopeKey, dto) in decoded {
            let contexts: [ComposerContextItem] = dto.contexts.compactMap { c in
                switch c.kind {
                case "file":
                    guard let path = c.label else { return nil }
                    return .file(path: path)
                case "gitDiff":
                    guard let label = c.label else { return nil }
                    return .gitDiff(staged: c.staged ?? false, label: label)
                case "terminalOutput":
                    return .terminalOutput(label: c.label ?? "@terminal", content: c.content ?? "")
                case "assistantQuote":
                    return .assistantQuote(id: c.id ?? UUID().uuidString, label: c.label ?? "Quote", excerpt: c.content ?? "")
                case "stagedImage":
                    return .stagedImage(id: c.id ?? UUID().uuidString, filename: c.label ?? "image.png", remotePath: c.secondary, previewData: Data(), sizeBytes: c.sizeBytes ?? 0, isUploading: false)
                case "stagedFile":
                    return .stagedFile(id: c.id ?? UUID().uuidString, filename: c.label ?? "file", remotePath: c.secondary, sizeBytes: c.sizeBytes ?? 0, isUploading: false)
                case "inlineFile":
                    return .inlineFile(id: c.id ?? UUID().uuidString, filename: c.label ?? "file", content: c.content ?? "", lineCount: c.lineCount ?? 0, sizeBytes: c.sizeBytes ?? 0)
                default:
                    return nil
                }
            }
            let quotes: [QuotedDiffSnippet] = dto.quotes.map { q in
                let kind: FfiDiffLineKind = switch q.kindTag {
                case "added", "add": .added
                case "removed", "remove": .removed
                case "hunkHeader": .hunkHeader
                case "meta": .meta
                default: .context
                }
                return QuotedDiffSnippet(id: q.id, path: q.path, lineNumber: q.lineNumber, kind: kind, content: q.content)
            }
            restored[scopeKey] = OrbitScopeComposerDraft(
                text: dto.text,
                slashDirective: dto.slashDirectiveRaw.flatMap { OrbitSlashDirective(rawValue: $0) },
                attachedContexts: contexts,
                quotedDiffSnippets: quotes,
                registeredInlineMentions: [],
                isFromRemote: dto.isFromRemote ?? false
            )
        }
        return restored
    }

    func loadPersistedComposerDrafts(from url: URL) {
        self.composerDraftsByScope = Self.parsePersistedComposerDrafts(from: url)
    }

    func draftModelKey(hostId: String? = nil, for provider: FfiProviderKind) -> String {
        "\(hostId ?? selectedHostId ?? "")::\(provider)"
    }

    public func selectHost(_ hostId: String) {
        #if DEBUG
        OrbitPerfProbe.shared.record(event: "select_host", detail: ["host_id": hostId])
        #endif
        didConsumeInitialSelection = true
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        isDrawerOpen = false
        let changed = selectedHostId != hostId
        if changed {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
            selectedAgentId = nil
            UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
            agentStage = nil
            agentStageHostId = nil
            agentStageScopeKey = nil
            activeStageLoadError = nil
            isStageHydrating = false
            activeWorkspaceFilePath = nil
            workspaceFilesList = []
            isPadDiffInspectorVisible = false
            inlineSubagentInspectorTarget = nil
            sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
            resetActiveSessionOccupancyState(clearInsights: true)
            activeCwd = "~"
            activeExtraDirs = []
            draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
            draftWorkspaceId = nil
            draftWorktreeRepoPath = nil
            gitReview = nil
            terminalScreen = nil
            resetSelectedHostTransientProjections()
            if let hostDefault = hostDefaultComposerSelections[hostId] {
                selectedProvider = hostDefault.provider
                selectedModel = hostDefault.modelId
                selectedEffort = hostDefault.effort
                hasSyncedLiveCatalogDefault = hostDefault.modelId != nil
            } else if let saved = draftSelectionsByHostProvider[draftModelKey(hostId: hostId, for: selectedProvider)] {
                selectedModel = saved.modelId
                selectedEffort = saved.effort
                hasSyncedLiveCatalogDefault = true
            } else {
                hasSyncedLiveCatalogDefault = false
                selectedModel = nil
                selectedEffort = nil
            }
        }
        selectedHostId = hostId
        UserDefaults.standard.set(hostId, forKey: Self.lastSelectedHostIdDefaultsKey)
        if changed {
            currentHostDetail = hostDetailsByHostId[hostId]
            let resolvedInitialCwd = defaultDraftCwd(forHostId: hostId)
            if !resolvedInitialCwd.isEmpty && resolvedInitialCwd != "~" {
                updateActiveWorkspaceCwd(resolvedInitialCwd)
            }
            restoreComposerDraftForCurrentScope()
            hydrateRemoteSyncedComposerDraft(hostId: hostId, agentId: nil)
        }
        let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(connectionState(forHostId: hostId))
        if let core {
            coreWriteQueue.async {
                if shouldConnect {
                    core.connectHost(hostId: hostId)
                }
                core.refreshHost(hostId: hostId)
                core.refreshProviderModels(hostId: hostId, forceRefresh: false)
                core.refreshQuotas(hostId: hostId)
            }
        }
        reloadHostDetail(hostId)
        refreshUsageInsights()
        refreshSidebar()
        refreshGlobalPendingDecisions()
        refreshPersonalAgentBriefingState()
        maybeOpenPendingLaunchPadDiff()
        scheduleRefreshResolvedModelSelection()
    }

    func connectionState(forHostId hostId: String) -> FfiConnectionState? {
        if let host = hosts.first(where: { $0.hostId == hostId }) {
            return host.connectionState
        }
        return hostDetailsByHostId[hostId]?.host.connectionState
    }

    public func reloadHostDetail(_ hostId: String) {
        if isDemoChatMode && hostId == "demo-host" {
            return
        }
        guard let core else { return }
        sidebarUpstreamReads += 1
        let nextEpoch = (hostDetailFetchEpochs[hostId] ?? 0) &+ 1
        hostDetailFetchEpochs[hostId] = nextEpoch
        let previousDetail = hostDetailsByHostId[hostId]
        let prevCurrent = selectedHostId == hostId ? currentHostDetail : nil
        let selectionEpoch = hostSelectionEpoch
        coreReadQueue.async { [weak self] in
            let detail = core.hostDetail(hostId: hostId)
            var previous = previousDetail
            var previousCurrent = prevCurrent
            previous?.revision = detail?.revision ?? 0
            previousCurrent?.revision = detail?.revision ?? 0
            let didChange = previous != detail
            let currentDidChange = previousCurrent != detail
            let activeScheduleCount = detail?.schedules.reduce(0) { count, schedule in
                count + (schedule.status == .active ? 1 : 0)
            } ?? 0
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.finishSidebarUpstreamRead() }
                guard let detail, self.core === core, self.hostDetailFetchEpochs[hostId] == nextEpoch else { return }
                // A host switch seeds currentHostDetail from the host cache.
                let didChangeForSelection = self.hostSelectionEpoch == selectionEpoch ? currentDidChange : didChange
                self.applyReloadedHostDetail(
                    hostId: hostId,
                    detail: detail,
                    didChange: didChange,
                    currentDidChange: didChangeForSelection,
                    activeScheduleCount: activeScheduleCount
                )
            }
        }
    }

    func applyReloadedHostDetail(
        hostId: String, detail: FfiHostDetail, didChange: Bool, currentDidChange: Bool, activeScheduleCount: Int
    ) {
        #if DEBUG
        OrbitPerfProbe.shared.record(event: "apply_host_detail", detail: [
            "host_id": hostId,
            "agents": detail.agents.count
        ])
        #endif
        if didChange {
            let oldEvents = hostDetailsByHostId[hostId]?.workspaceEvents ?? [:]
            for workspaceId in Set(oldEvents.keys).union(detail.workspaceEvents.keys)
                where oldEvents[workspaceId] != detail.workspaceEvents[workspaceId] {
                let key = WorkspaceEventsKey(hostId: hostId, workspaceId: workspaceId)
                let events = detail.workspaceEvents[workspaceId] ?? workspaceEventsCache[key] ?? []
                let allPeersIdle = Self.areWorkspacePeersIdle(agents: detail.agents, workspaceId: workspaceId)
                workspaceConflictCounts[key] = Self.activeWorkspaceConflicts(
                    from: events,
                    allPeersIdle: allPeersIdle
                ).count
            }
            hostDetailsByHostId[hostId] = detail
        }
        trackHostDraftSyncConnectivity(hostId: hostId, card: detail.host)
        reconcileQueuedPromptsAgainstDrafts(hostId: hostId, agents: detail.agents)
        if activeScheduleCountsByHostId[hostId] != activeScheduleCount {
            activeScheduleCountsByHostId[hostId] = activeScheduleCount
            refreshCachedActiveScheduleCount()
        }
        defer {
            if didChange {
                refreshSidebar()
                refreshGlobalPendingDecisions()
                syncLiveActivityFromFleetState()
            }
        }

        // Migrate queued prompts, running state, and composer drafts across optimistic -> permanent agent IDs
        var didMigrateComposerDrafts = false
        for (oldAid, newAid) in detail.replacedOptimisticAgents {
            let oldKey = "\(hostId)::\(oldAid)"
            let newKey = "\(hostId)::\(newAid)"
            if let queued = queuedPromptsByAgent.removeValue(forKey: oldKey), !queued.isEmpty {
                var existing = queuedPromptsByAgent[newKey] ?? []
                existing.append(contentsOf: queued)
                queuedPromptsByAgent[newKey] = existing
            }
            if let wasRun = lastKnownRunningByAgentKey.removeValue(forKey: oldKey) {
                lastKnownRunningByAgentKey[newKey] = wasRun
            }
            let oldDraftScope = "agent::\(hostId)::\(oldAid)"
            let newDraftScope = "agent::\(hostId)::\(newAid)"
            if let migratedDraft = composerDraftsByScope.removeValue(forKey: oldDraftScope) {
                if composerDraftsByScope[newDraftScope] == nil {
                    composerDraftsByScope[newDraftScope] = migratedDraft
                }
                didMigrateComposerDrafts = true
            }
        }

        // Invalidate cached seen-seq whenever the host reports an agent as unread
        for agent in detail.agents where agent.isUnread {
            lastMarkedSeenSeqByAgent.removeValue(forKey: "\(hostId)::\(agent.agentId)")
        }

        // Evaluate running -> settled transitions for background sessions with queued prompts
        for agent in detail.agents where !(hostId == selectedHostId && agent.agentId == selectedAgentId) {
            let busy = agent.isForegroundRunning || agent.isAwaitingPermission
            evaluateAgentQueueDrain(hostId: hostId, agentId: agent.agentId, isBusy: busy)
        }

        if selectedHostId == hostId {
            let previousCurrent = currentHostDetail
            if currentDidChange { currentHostDetail = detail }
            if (previousCurrent?.activeTerminalId != detail.activeTerminalId
                || previousCurrent?.activeTerminalSlot != detail.activeTerminalSlot), activeSheet?.isPty == true {
                terminalState.setTerminalScreen(nil)
                scheduleCoalescedTerminalRefresh(hostId: hostId)
            }
            refreshStageProjection()
        }

        #if DEBUG
        if let debugAid = debugSelectAgentId,
           detail.agents.contains(where: { $0.agentId == debugAid && $0.archivedAtRfc3339 == nil }) {
            debugSelectAgentId = nil
            pendingRestoreAgentId = nil
            if selectedHostId != hostId || selectedAgentId != debugAid {
                selectAgent(hostId: hostId, agentId: debugAid)
                return
            }
        }
        #endif

        guard selectedHostId == hostId else { return }

        // Restore the previous session if no explicit launch selection matched.
        if let pendingAid = pendingRestoreAgentId {
            pendingRestoreAgentId = nil
            if selectedAgentId == nil,
               detail.agents.contains(where: { $0.agentId == pendingAid && $0.archivedAtRfc3339 == nil }) {
                selectAgent(hostId: hostId, agentId: pendingAid)
                return
            }
        }

        // Advance active thread's seen cursor if currently viewing it
        if let currentAid = selectedAgentId, !isDraftNewSession,
           let ag = detail.agents.first(where: { $0.agentId == currentAid }) {
            applyAuthoritativeAgentConfig(ag)
            if pendingLaunchPadDiff { updateActiveWorkspaceCwd(ag.cwd) }
            markAgentSeen(
                hostId: hostId,
                agentId: currentAid,
                seq: ag.latestSeq,
                force: ag.isUnread,
                refreshSidebarAfter: false
            )
        }

        // Seamlessly migrate optimistic agent ID when daemon assigns permanent ID
        if let currentAid = selectedAgentId,
           let replacementAid = detail.replacedOptimisticAgents[currentAid] {
            let prevScope = activeComposerScopeKey
            selectedAgentId = replacementAid
            let nextScope = currentComposerScopeKey()
            if !prevScope.isEmpty && prevScope != nextScope,
               let pendingDraft = composerDraftsByScope.removeValue(forKey: prevScope) {
                if composerDraftsByScope[nextScope] == nil {
                    composerDraftsByScope[nextScope] = pendingDraft
                }
            }
            activeComposerScopeKey = nextScope
            saveCurrentComposerDraft()
            didMigrateComposerDrafts = true
            UserDefaults.standard.set(replacementAid, forKey: Self.lastSelectedAgentIdDefaultsKey)
            if let core {
                coreWriteQueue.async {
                    core.openAgentTimeline(hostId: hostId, agentId: replacementAid)
                }
            }
            reloadAgentStage(hostId: hostId, agentId: replacementAid)
            refreshContextOccupancy(force: true)
        }
        if didMigrateComposerDrafts {
            flushPersistedComposerDraftsNow()
        }

        // Sync default workspace CWD if unset or "~"
        if activeCwd == "~" || activeCwd.isEmpty {
            let prevCwd = activeCwd
            let prevDraftKey = "draft::\(hostId)::\(OrbitPathLogic.normalizePath(prevCwd))"
            if let firstPinned = projects.first(where: { $0.hostId == hostId })?.directories.first {
                updateActiveWorkspaceCwd(firstPinned)
            } else if let firstWs = detail.workspaces.first?.cwd {
                updateActiveWorkspaceCwd(firstWs)
            } else if let firstRepo = detail.discoveredProjects.first?.path {
                updateActiveWorkspaceCwd(firstRepo)
            }
            if isDraftNewSession && activeCwd != prevCwd {
                let nextKey = currentComposerScopeKey()
                if hasComposerPayload {
                    composerDraftsByScope.removeValue(forKey: prevDraftKey)
                    activeComposerScopeKey = nextKey
                    saveCurrentComposerDraft()
                    flushPersistedComposerDraftsNow()
                } else {
                    if let migratedTildeDraft = composerDraftsByScope.removeValue(forKey: prevDraftKey),
                       composerDraftsByScope[nextKey] == nil {
                        composerDraftsByScope[nextKey] = migratedTildeDraft
                        flushPersistedComposerDraftsNow()
                    }
                    restoreComposerDraftForCurrentScope()
                }
                hydrateRemoteSyncedComposerDraft(hostId: hostId, agentId: nil)
            }
        }

        observeActiveAgentOccupancySignals()

        // Ensure selectedProvider defaults to an available provider on host when in draft mode
        if isDraftNewSession, !detail.host.availableProviders.isEmpty,
           !detail.host.availableProviders.contains(selectedProvider),
           let firstAvailable = detail.host.availableProviders.first {
            selectedProvider = firstAvailable
            hasSyncedLiveCatalogDefault = detail.providerCatalogs.contains {
                $0.provider == firstAvailable && !$0.models.isEmpty
            }
            syncDefaultModelAndEffort(for: firstAvailable)
        } else {
            let hasLiveCatalogForSelected = detail.providerCatalogs.contains {
                $0.provider == selectedProvider && !$0.models.isEmpty
            }
            if (selectedModel == nil && selectedEffort == nil)
                || (isDraftNewSession && !hasUserCustomizedDraftModel && hasLiveCatalogForSelected && !hasSyncedLiveCatalogDefault) {
                if isDraftNewSession && hasLiveCatalogForSelected {
                    hasSyncedLiveCatalogDefault = true
                }
                syncDefaultModelAndEffort(for: selectedProvider)
            }
        }

        if terminalScreen == nil, !detail.terminals.isEmpty, activeSheet?.isPty == true {
            scheduleCoalescedTerminalRefresh(hostId: hostId)
        }

        if autoSelectLatestAgentOnLoad, selectedAgentId == nil,
           let firstAgent = detail.agents.first(where: { !$0.isPersonalRouter }) {
            autoSelectLatestAgentOnLoad = false
            selectAgent(hostId: hostId, agentId: firstAgent.agentId)
        }

        if (isPadDiffInspectorVisible || activeSheet?.isGitDiff == true),
           (detail.host.connectionState == .onlineDirect || detail.host.connectionState == .onlineRelay),
           (gitReview == nil || !OrbitPathLogic.areCanonicalPathsEqual(gitReview?.cwd ?? "", activeCwd)) {
            refreshGitReview()
        }

        refreshSidebar()
        refreshGlobalPendingDecisions()
        refreshPersonalAgentBriefingState()
        maybeOpenPendingLaunchPadDiff()
        scheduleRefreshResolvedModelSelection()
    }

    func syncDefaultModelAndEffort(for provider: FfiProviderKind) {
        let cat = catalog(for: provider)
        let defaultSpec = cat.configuredDefaultModel.flatMap { id in
            cat.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? cat.models.first(where: { $0.isDefault })
            ?? cat.models.first
        selectedModel = defaultSpec?.id ?? cat.configuredDefaultModel
        selectedEffort = resolveSupportedEffortForModel(
            spec: defaultSpec,
            desired: nil,
            catalogDefault: cat.configuredDefaultEffort
        )
        scheduleRefreshResolvedModelSelection()
    }

    public func selectAgent(_ agentId: String) {
        guard let hid = selectedHostId else { return }
        selectAgent(hostId: hid, agentId: agentId)
    }

    public func selectAgent(hostId: String, agentId: String) {
        #if DEBUG
        OrbitPerfProbe.shared.record(event: "select_agent_start", detail: [
            "host_id": hostId,
            "agent_id": agentId
        ])
        #endif
        if isShowingGlobalOverview { isShowingGlobalOverview = false }
        if isShowingPersonalAgentSetup { isShowingPersonalAgentSetup = false }
        didConsumeInitialSelection = true
        pendingRestoreAgentId = nil
        let wasDrawerOpen = isDrawerOpen
        let hostChanged = selectedHostId != hostId
        let agentChanged = selectedAgentId != agentId || hostChanged
        if agentChanged {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
            if let prevScope = agentStageScopeKey, !prevScope.isEmpty {
                stageState.cacheCurrentSession(scopeKey: prevScope, stageTurnLimit: stageTurnLimit)
            }
            if inlineSubagentInspectorTarget != nil {
                inlineSubagentInspectorTarget = nil
                if padInspectorTab == .subagent {
                    padInspectorTab = .overview
                }
            }
        }
        sidePanelScopeStore.setActiveScope(hostId: hostId, agentId: agentId)
        if hostChanged {
            selectedHostId = hostId
            UserDefaults.standard.set(hostId, forKey: Self.lastSelectedHostIdDefaultsKey)
            currentHostDetail = hostDetailsByHostId[hostId]
            if gitReview != nil { gitReview = nil }
            if terminalScreen != nil { terminalScreen = nil }
            let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(connectionState(forHostId: hostId))
            if let core {
                coreWriteQueue.async {
                    if shouldConnect {
                        core.connectHost(hostId: hostId)
                    }
                    core.refreshHost(hostId: hostId)
                    core.refreshProviderModels(hostId: hostId, forceRefresh: false)
                    core.refreshQuotas(hostId: hostId)
                }
            }
            reloadHostDetail(hostId)
        }
        if agentChanged {
            postSwitchWorkTask?.cancel()
            postSwitchWorkTask = nil
            pendingTimelineRefreshWorkItem?.cancel()
            pendingTimelineRefreshWorkItem = nil
            pendingCoalescedStageForceFull = false
            stageHydrateTimeoutTask?.cancel()
            stageHydrateTimeoutTask = nil
            isStageFetchInFlight = false
            hasPendingStageFetch = false
            pendingFullStageFetch = false
            stageFetchEpoch &+= 1

            let targetScope = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: agentId)
            if let targetScope, let cachedLimit = stageState.restoreCachedSession(scopeKey: targetScope) {
                stageTurnLimit = cachedLimit
                agentStageScopeKey = targetScope
                if activeStageLoadError != nil { activeStageLoadError = nil }
                if isStageHydrating { isStageHydrating = false }
            } else {
                stageTurnLimit = 24
                stageHasOlderTurns = false
                agentStage = nil
                agentStageHostId = nil
                agentStageScopeKey = nil
                if activeStageLoadError != nil { activeStageLoadError = nil }
                if !isStageHydrating { isStageHydrating = true }
            }

            resetActiveSessionOccupancyState(clearInsights: hostChanged)
            if draftWorkspaceId != nil { draftWorkspaceId = nil }
            if draftWorktreeRepoPath != nil { draftWorktreeRepoPath = nil }
            if activeWorkspaceFilePath != nil { activeWorkspaceFilePath = nil }
            if activeWorkspaceFileLine != nil { activeWorkspaceFileLine = nil }
            if activeWorkspaceFileEndLine != nil { activeWorkspaceFileEndLine = nil }
        }
        if selectedAgentId != agentId {
            selectedAgentId = agentId
        }
        UserDefaults.standard.set(agentId, forKey: Self.lastSelectedAgentIdDefaultsKey)
        if wasDrawerOpen {
            lastCompactDrawerSwitchUptime = ProcessInfo.processInfo.systemUptime
            isDrawerOpen = false
        }

        let cardSnapshot = detail(forHostId: hostId)?.agents.first(where: { $0.agentId == agentId }) ?? activeAgent
        let isPersonalAgent = cardSnapshot?.isPersonalRouter == true
        if !isPersonalAgent, let wsId = cardSnapshot?.workspaceId, !wsId.isEmpty {
            lastSelectedAgentByWorkspace["\(hostId)::\(wsId)"] = agentId
        }
        let fetchWorkspaceId = isPersonalAgent ? nil : cardSnapshot?.workspaceId
        let shouldFetchBoard: Bool = fetchWorkspaceId.flatMap { wsId in
            detail(forHostId: hostId)?.workspaces.first(where: { $0.workspaceId == wsId })
                .map { $0.isCurated || $0.boardRevision > 0 }
        } ?? false

        // Prioritize timeline catchup & stage delta read immediately so target rows render ASAP.
        if let core {
            coreWriteQueue.async {
                core.openAgentTimeline(hostId: hostId, agentId: agentId)
            }
        }
        reloadAgentStage(hostId: hostId, agentId: agentId)

        var deferredCwdRefresh: String? = nil
        if let card = cardSnapshot {
            batchModelSelectionUpdates {
                if selectedProvider != card.provider { selectedProvider = card.provider }
                if selectedModel != card.model { selectedModel = card.model }
                if selectedEffort != card.effort { selectedEffort = card.effort }
                if fastModeEnabled != card.fastMode { fastModeEnabled = card.fastMode }
                if selectedMode != card.mode { selectedMode = card.mode }
            }
            if !isPersonalAgent {
                if updateActiveWorkspaceCwd(card.cwd, deferNetworkRefresh: wasDrawerOpen) {
                    deferredCwdRefresh = card.cwd
                }
            }
        }
        if agentChanged {
            restoreComposerDraftForCurrentScope()
        }

        let selectionGen = stageSelectionGeneration
        let deferredCwd = deferredCwdRefresh
        let seenSeqSnapshot = cardSnapshot?.latestSeq ?? 0
        if wasDrawerOpen {
            // Defer non-critical RPC/SQLite/LiveActivity work until the ~280ms drawer close spring finishes.
            postSwitchWorkTask?.cancel()
            postSwitchWorkTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.postSwitchWorkTask = nil
                self.runSecondaryPostSwitchWork(
                    selectionGen: selectionGen,
                    hostId: hostId,
                    agentId: agentId,
                    fetchWorkspaceId: fetchWorkspaceId,
                    shouldFetchBoard: shouldFetchBoard,
                    deferredCwd: deferredCwd,
                    cardLatestSeq: seenSeqSnapshot,
                    agentChanged: agentChanged,
                    hostChanged: hostChanged,
                    isPersonalAgent: isPersonalAgent,
                    wasDrawerOpen: wasDrawerOpen
                )
            }
        } else {
            runSecondaryPostSwitchWork(
                selectionGen: selectionGen,
                hostId: hostId,
                agentId: agentId,
                fetchWorkspaceId: fetchWorkspaceId,
                shouldFetchBoard: shouldFetchBoard,
                deferredCwd: deferredCwd,
                cardLatestSeq: seenSeqSnapshot,
                agentChanged: agentChanged,
                hostChanged: hostChanged,
                isPersonalAgent: isPersonalAgent,
                wasDrawerOpen: wasDrawerOpen
            )
        }
        maybeOpenPendingLaunchPadDiff()
        hapticLight()
    }

    func runSecondaryPostSwitchWork(
        selectionGen: UInt64,
        hostId: String,
        agentId: String,
        fetchWorkspaceId: String?,
        shouldFetchBoard: Bool,
        deferredCwd: String?,
        cardLatestSeq: UInt64,
        agentChanged: Bool,
        hostChanged: Bool,
        isPersonalAgent: Bool,
        wasDrawerOpen: Bool
    ) {
        guard stageSelectionGeneration == selectionGen,
              selectedHostId == hostId,
              selectedAgentId == agentId else {
            return
        }
        if let core {
            coreWriteQueue.async {
                core.listProviderSubagents(hostId: hostId, parentAgentId: agentId)
                if let wsId = fetchWorkspaceId, !wsId.isEmpty {
                    core.fetchWorkspaceEvents(hostId: hostId, workspaceId: wsId, limit: 40)
                    if shouldFetchBoard {
                        core.fetchWorkspaceBoard(hostId: hostId, workspaceId: wsId)
                    }
                }
            }
        }
        if let cwd = deferredCwd {
            dispatchWorkspaceCwdRefresh(hostId: hostId, cwd: cwd)
        }
        let seenSeq = max(cardLatestSeq, agentStage?.latestSeq ?? 0)
        markAgentSeen(
            hostId: hostId,
            agentId: agentId,
            seq: seenSeq,
            force: true,
            refreshSidebarAfter: false
        )
        markAgentReadOnCore(hostId: hostId, agentId: agentId)
        if agentChanged {
            hydrateRemoteSyncedComposerDraft(hostId: hostId, agentId: agentId)
            if hostChanged {
                refreshUsageInsights()
            }
        }
        if !isPersonalAgent {
            refreshContextOccupancy(force: true)
            syncContextOccupancyPolling()
        } else {
            resetActiveSessionOccupancyState(clearInsights: false)
        }
        refreshSidebar()
        refreshGlobalPendingDecisions()
        refreshPersonalAgentBriefingState()
        if wasDrawerOpen {
            syncLiveActivityFromFleetState(stageAgent: stageState.agentStage?.agent)
        }
    }

    func refreshStageProjection(using agent: FfiAgentCard? = nil) {
        let card = agent ?? activeAgent
        let running = card?.isForegroundRunning == true && !(agentStage?.turns.isEmpty ?? true)
        let hasLiveBg = agentStage?.insights.backgroundTasks.contains(where: { $0.status == .running }) ?? false
        stageState.updateCachedFlattenedRows(
            isLatestTurnActive: running,
            activeTurnKey: stageState.activeTurnKey,
            agentStatusLabel: running ? card?.statusLabel : nil,
            hasLiveBackgroundTasks: running && hasLiveBg,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: selectedAgentId != nil && card?.isPersonalRouter == true
        )
    }

    func scheduleStageReloadAfterPrepend(hostId: String, agentId: String) {
        scheduleCoalescedStageReload(hostId: hostId, agentId: agentId)
    }

    func scheduleCoalescedStageReload(hostId: String, agentId: String, forceFull: Bool = false) {
        if isStageFetchInFlight {
            hasPendingStageFetch = true
            pendingFullStageFetch = pendingFullStageFetch || forceFull
            return
        }
        pendingCoalescedStageForceFull = pendingCoalescedStageForceFull || forceFull
        guard pendingTimelineRefreshWorkItem == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingTimelineRefreshWorkItem = nil
                let shouldForceFull = self.pendingCoalescedStageForceFull
                self.pendingCoalescedStageForceFull = false
                self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: shouldForceFull)
            }
        }
        pendingTimelineRefreshWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }

    public func loadOlderStageTurns() {
        Task { [weak self] in
            _ = await self?.loadOlderStagePrependParity(localPageSize: 20, remoteEventStep: 200)
        }
    }

    /// Recovery when core cannot describe the head splice. Keep the existing window size
    /// as the minimum for the next full read, with room for the requested older page.
    func reloadExpandedStageWindow(hostId: String, agentId: String, additionalTurns: UInt32) {
        let loaded = UInt32(clamping: agentStage?.turns.count ?? 0)
        stageTurnLimit = max(stageTurnLimit, loaded + min(additionalTurns, UInt32.max - loaded))
        reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: true)
    }

    public func reloadAgentStage(hostId: String, agentId: String) {
        reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: false)
    }

    func reloadAgentStage(hostId: String, agentId: String, forceFull: Bool) {
        guard hostId == selectedHostId, agentId == selectedAgentId,
              !(isDemoChatMode && hostId == "demo-host") else {
            stageState.completeFallbackOlderTurnsLoading()
            return
        }
        guard let core else {
            isStageHydrating = false
            stageState.completeFallbackOlderTurnsLoading()
            return
        }
        if isStageFetchInFlight {
            hasPendingStageFetch = true
            pendingFullStageFetch = pendingFullStageFetch || forceFull
            return
        }

        let targetScope = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: agentId)
        let sameStage = agentStageScopeKey == targetScope && agentStageHostId == hostId
        let requestedSinceRev = sameStage ? agentStage?.revision : nil
        let requestedWindowStart = sameStage ? stageState.windowStartTurnIndex : nil
        let requestedAuxRev = sameStage ? stageState.auxRevision : nil
        let requestedPrependVersion = stageState.prependCommitVersion
        // An empty hydration response has no loaded window to preserve, even with a revision.
        let isInitialTail = !sameStage || (isStageHydrating && agentStage?.turns.isEmpty == true)
        let needsReset = forceFull || isInitialTail
        let limit = max(stageTurnLimit, sameStage ? UInt32(clamping: agentStage?.turns.count ?? 0) : 0)
        let epoch = stageFetchEpoch
        let hostEpoch = hostSelectionEpoch
        let agentEpoch = stageSelectionGeneration
        let request = FfiAgentStageDeltaRequest(
            hostId: hostId, agentId: agentId,
            sinceRevision: needsReset ? 0 : requestedSinceRev ?? 0,
            sinceAuxRevision: needsReset ? nil : requestedAuxRev,
            turnLimit: !isInitialTail && (requestedSinceRev ?? 0) > 0 && requestedWindowStart == 0 ? nil : limit,
            sinceWindowStartTurnIndex: needsReset ? nil : requestedWindowStart
        )
        isStageFetchInFlight = true

        stageReadQueue.async { [weak self] in
            let delta = core.agentStageDeltaRequest(req: request)
            Task { @MainActor [weak self] in
                guard let self, self.stageFetchEpoch == epoch else { return }
                self.isStageFetchInFlight = false
                let followUp = self.hasPendingStageFetch
                let followUpFull = self.pendingFullStageFetch
                self.hasPendingStageFetch = false
                self.pendingFullStageFetch = false
                guard self.core === core, self.hostSelectionEpoch == hostEpoch,
                      self.stageSelectionGeneration == agentEpoch,
                      self.selectedHostId == hostId, self.selectedAgentId == agentId else {
                    if let host = self.selectedHostId, let agent = self.selectedAgentId {
                        self.reloadAgentStage(hostId: host, agentId: agent)
                    }
                    return
                }
                let currentSameStage = self.agentStageScopeKey == targetScope && self.agentStageHostId == hostId
                guard (currentSameStage ? self.agentStage?.revision : nil) == requestedSinceRev,
                      (currentSameStage ? self.stageState.windowStartTurnIndex : nil) == requestedWindowStart,
                      (currentSameStage ? self.stageState.auxRevision : nil) == requestedAuxRev,
                      self.stageState.prependCommitVersion == requestedPrependVersion else {
                    self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: forceFull || followUpFull)
                    return
                }
                guard delta.hostId == hostId, delta.agent.map({ $0.agentId == agentId }) ?? true else { return }
                if request.sinceRevision > 0 && !delta.reset &&
                    (Int(delta.replaceFromTurnIndex) > (self.agentStage?.turns.count ?? 0)
                     || delta.windowStartTurnIndex != requestedWindowStart) {
                    self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: true)
                    return
                }
                if !isInitialTail, let requestedWindowStart, delta.windowStartTurnIndex > requestedWindowStart,
                   requestedWindowStart < delta.totalTurnCount {
                    let minimumLimit = delta.totalTurnCount - requestedWindowStart
                    self.stageTurnLimit = max(self.stageTurnLimit, minimumLimit)
                    self.reloadAgentStage(hostId: hostId, agentId: agentId, forceFull: true)
                    return
                }
                // A remote page may invalidate the regular tail cursor. Let the pagination
                // owner apply that head splice so it can also preserve the scroll anchor.
                if self.stageState.isLoadingOlderTurns, !forceFull, requestedSinceRev != nil,
                   delta.replaceFromTurnIndex == 0, let first = delta.changedTurns.first,
                   let currentFirst = self.agentStage?.turns.first, first.key != currentFirst.key {
                    self.stageState.signalOlderHistory(hostId: hostId, agentId: agentId)
                    return
                }
                self.applyStageDeltaOnMain(
                    hostId: hostId, agentId: agentId, targetScope: targetScope,
                    delta: delta, epoch: epoch, fullRead: request.sinceRevision == 0
                )
                if request.sinceRevision == 0 || delta.reset {
                    self.stageState.completeFallbackOlderTurnsLoading()
                }
                if followUp {
                    self.scheduleCoalescedStageReload(hostId: hostId, agentId: agentId, forceFull: followUpFull)
                }
            }
        }
    }

    func applyStageDeltaOnMain(
        hostId: String,
        agentId: String,
        targetScope: String?,
        delta: FfiAgentStageDelta,
        epoch: UInt64,
        fullRead: Bool
    ) {
        let currentSameStage = targetScope != nil
            && self.agentStageScopeKey == targetScope
            && self.agentStage?.hostId == hostId
            && self.agentStageHostId == hostId
            && self.agentStage?.agent?.agentId == agentId
        let existingTurnsCount = self.agentStage?.turns.count ?? 0

        let stage: FfiAgentStage
        let canIncremental = !fullRead && !delta.reset
            && currentSameStage
            && self.agentStage != nil
            && Int(delta.replaceFromTurnIndex) <= existingTurnsCount
        if canIncremental, let current = self.agentStage {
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
            stage = FfiAgentStage(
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
        } else {
            stage = FfiAgentStage(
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

        let reuseAux = canIncremental && delta.auxUnchanged && delta.auxRevision == stageState.auxRevision
        let projectionAgent: FfiAgentCard? = {
            if let sa = stage.agent, let aa = activeAgent {
                return OrbitStageDisclosureScrollLogic.shouldPreferStageCard(
                    stageLatestSeq: sa.latestSeq,
                    detailLatestSeq: aa.latestSeq
                ) ? sa : aa
            }
            return stage.agent ?? activeAgent
        }()
        let changedMetadata = stageState.auxRevision != delta.auxRevision
        let projectionRunning = projectionAgent?.isForegroundRunning == true && !stage.turns.isEmpty
        let hasLiveBg = stage.insights.backgroundTasks.contains(where: { $0.status == .running })
        // Coalesce `setAgentStage` + projection options atomically so flattened rows rebuild strictly once per 32ms delta.
        stageState.applyAgentStageAndProjection(
            stage,
            force: !reuseAux && changedMetadata,
            replaceFromTurnIndex: canIncremental ? Int(delta.replaceFromTurnIndex) : nil,
            isLatestTurnActive: projectionRunning,
            activeTurnKey: delta.activeTurnKey,
            agentStatusLabel: projectionRunning ? projectionAgent?.statusLabel : nil,
            hasLiveBackgroundTasks: projectionRunning && hasLiveBg,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: selectedAgentId != nil && projectionAgent?.isPersonalRouter == true
        )
        if stageState.auxRevision != delta.auxRevision {
            stageState.auxRevision = delta.auxRevision
        }
        if stageState.windowStartTurnIndex != delta.windowStartTurnIndex {
            stageState.windowStartTurnIndex = delta.windowStartTurnIndex
        }
        let nextOldestSeq: UInt64 = delta.windowStartTurnIndex > 0
            ? stage.turns.first.map(OrbitStageStreamState.earliestSeq) ?? 0
            : delta.oldestLoadedSeq
        if stageState.oldestLoadedSeq != nextOldestSeq {
            stageState.oldestLoadedSeq = nextOldestSeq
        }
        if stageState.totalTurnCount != delta.totalTurnCount {
            stageState.totalTurnCount = delta.totalTurnCount
        }
        if stageState.activeTurnKey != delta.activeTurnKey {
            stageState.activeTurnKey = delta.activeTurnKey
        }
        if !reuseAux && stageState.pendingPlanApproval != delta.pendingPlanApproval {
            stageState.pendingPlanApproval = delta.pendingPlanApproval
        }
        stageState.setStageHasOlderTurns(delta.hasOlderTurns || delta.hasOlderHistory)
        stageState.setHasOlderHistory(delta.hasOlderHistory)
        self.agentStageHostId = hostId
        self.agentStageScopeKey = targetScope
        self.reconcileDraftAgainstObservedStagePrompts(
            hostId: hostId,
            agentId: agentId,
            stage: stage,
            agentCard: projectionAgent
        )

        let expectedNonEmpty = (stage.agent?.latestSeq ?? 0) > 0 || stage.latestSeq > 0
        let stillCatchingUp = stage.turns.isEmpty && expectedNonEmpty && (stage.revision == 0 || !self.isNetworkOffline)
        if stillCatchingUp {
            self.isStageHydrating = true
            if self.stageHydrateTimeoutTask == nil {
                self.stageHydrateTimeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard let self,
                          self.stageFetchEpoch == epoch,
                          self.selectedHostId == hostId,
                          self.selectedAgentId == agentId else {
                        return
                    }
                    self.stageHydrateTimeoutTask = nil
                    self.isStageHydrating = false
                }
            }
        } else {
            self.stageHydrateTimeoutTask?.cancel()
            self.stageHydrateTimeoutTask = nil
            self.isStageHydrating = false
        }
        self.activeStageLoadError = nil
        let appliedFingerprint = "\(hostId)::\(agentId)::\(stage.revision)::\(delta.auxRevision)::\(stage.latestSeq)::\(stage.turns.count)::\(stage.turns.first?.key ?? "")::\(stage.turns.last?.key ?? "")::\(self.isStageHydrating)"
        let isDuplicateAppliedStage = (self.lastAppliedStageFingerprint == appliedFingerprint)
        self.lastAppliedStageFingerprint = appliedFingerprint
        #if DEBUG
        if !isDuplicateAppliedStage {
            OrbitPerfProbe.shared.record(event: "stage_turns_applied", detail: [
                "host_id": hostId,
                "agent_id": agentId,
                "turns_count": stage.turns.count,
                "latest_seq": Int(stage.latestSeq),
                "hydrating": self.isStageHydrating
            ])
        }
        #endif
        if isDuplicateAppliedStage && currentSameStage && !changedMetadata {
            return
        }
        if let card = stage.agent {
            applyAuthoritativeAgentConfig(card)
            if !card.cwd.isEmpty && card.cwd != self.activeCwd {
                self.updateActiveWorkspaceCwd(card.cwd)
            }
            if hostId == self.selectedHostId && agentId == self.selectedAgentId && !self.isDraftNewSession {
                self.markAgentSeen(
                    hostId: hostId,
                    agentId: agentId,
                    seq: max(card.latestSeq, stage.latestSeq),
                    force: card.isUnread,
                    refreshSidebarAfter: !card.isForegroundRunning
                )
            }
        } else if hostId == self.selectedHostId && agentId == self.selectedAgentId && !self.isDraftNewSession {
            self.markAgentSeen(hostId: hostId, agentId: agentId, seq: stage.latestSeq, refreshSidebarAfter: false)
        }

        if hostId == self.selectedHostId && agentId == self.selectedAgentId {
            let awaitingDecision = !stage.pendingPermissions.isEmpty
                || !stage.pendingQuestions.isEmpty
                || (stage.agent?.isAwaitingPermission ?? false)
            let isBusy = self.isActiveAgentTurnBusy || awaitingDecision
            self.evaluateAgentQueueDrain(hostId: hostId, agentId: agentId, isBusy: isBusy)
            self.observeActiveAgentOccupancySignals()
        }
        updateActivePendingDecisions()
        let isWithinDrawerSettleWindow = (ProcessInfo.processInfo.systemUptime - lastCompactDrawerSwitchUptime) < 0.28
        if !isWithinDrawerSettleWindow {
            syncLiveActivityFromFleetState(stageAgent: stage.agent)
        }
    }

    func switchSelectedHostAtomicallyForNavigation(
        _ hostId: String,
        targetCwd: String? = nil,
        restoreDraft: Bool = true
    ) {
        let clean = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != selectedHostId else { return }
        didConsumeInitialSelection = true
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        isDrawerOpen = false
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        postSwitchWorkTask?.cancel()
        postSwitchWorkTask = nil
        if let prevScope = agentStageScopeKey, !prevScope.isEmpty {
            stageState.cacheCurrentSession(scopeKey: prevScope, stageTurnLimit: stageTurnLimit)
        }
        selectedAgentId = nil
        pendingRestoreAgentId = nil
        UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        activeStageLoadError = nil
        isStageHydrating = false
        activeWorkspaceFilePath = nil
        workspaceFilesList = []
        isPadDiffInspectorVisible = false
        inlineSubagentInspectorTarget = nil
        sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
        resetActiveSessionOccupancyState(clearInsights: true)
        activeExtraDirs = []
        draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
        draftWorkspaceId = nil
        draftWorktreeRepoPath = nil
        activeComposerScopeKey = ""
        selectedHostId = clean
        UserDefaults.standard.set(clean, forKey: Self.lastSelectedHostIdDefaultsKey)
        currentHostDetail = hostDetailsByHostId[clean]
        gitReview = nil
        terminalScreen = nil
        resetSelectedHostTransientProjections()
        if let hostDefault = hostDefaultComposerSelections[clean] {
            selectedProvider = hostDefault.provider
            selectedModel = hostDefault.modelId
            selectedEffort = hostDefault.effort
            hasSyncedLiveCatalogDefault = hostDefault.modelId != nil
        } else if let saved = draftSelectionsByHostProvider[draftModelKey(hostId: clean, for: selectedProvider)] {
            selectedModel = saved.modelId
            selectedEffort = saved.effort
            hasSyncedLiveCatalogDefault = true
        } else {
            hasSyncedLiveCatalogDefault = false
            selectedModel = nil
            selectedEffort = nil
        }
        if let targetCwd, !targetCwd.isEmpty {
            activeCwd = targetCwd
        } else {
            let fallbackCwd = defaultDraftCwd(forHostId: clean)
            activeCwd = fallbackCwd.isEmpty ? "~" : fallbackCwd
        }
        if restoreDraft {
            restoreComposerDraftForCurrentScope()
            hydrateRemoteSyncedComposerDraft(hostId: clean, agentId: nil)
        }
        let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(connectionState(forHostId: clean))
        if let core {
            coreWriteQueue.async {
                if shouldConnect {
                    core.connectHost(hostId: clean)
                }
                core.refreshHost(hostId: clean)
                core.refreshProviderModels(hostId: clean, forceRefresh: false)
                core.refreshQuotas(hostId: clean)
            }
        }
        reloadHostDetail(clean)
        refreshUsageInsights()
        if restoreDraft {
            refreshSidebar()
            refreshGlobalPendingDecisions()
        }
        scheduleRefreshResolvedModelSelection()
    }

    public func openSettings(initialSection: String? = nil) {
        pendingSettingsInitialSection = initialSection
        presentSheetSafely(.settings)
    }

    public func startNewSessionDraft(
        cwd: String? = nil,
        extraDirs: [String] = [],
        provider: FfiProviderKind? = nil,
        workspaceId: String? = nil,
        hostId: String? = nil
    ) {
        isShowingGlobalOverview = false
        isShowingPersonalAgentSetup = false
        let wasViewingAgent = selectedAgentId != nil
        saveCurrentComposerDraft()
        flushPersistedComposerDraftsNow()
        postSwitchWorkTask?.cancel()
        postSwitchWorkTask = nil
        if let prevScope = agentStageScopeKey, !prevScope.isEmpty {
            stageState.cacheCurrentSession(scopeKey: prevScope, stageTurnLimit: stageTurnLimit)
        }
        let trimmedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let targetHost = trimmedHost, !targetHost.isEmpty, targetHost != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(targetHost, targetCwd: cwd, restoreDraft: false)
        }
        selectedAgentId = nil
        pendingRestoreAgentId = nil
        UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        isStageHydrating = false
        activeStageLoadError = nil
        resetActiveSessionOccupancyState(clearInsights: false)
        activeWorkspaceFilePath = nil
        activeWorkspaceFileLine = nil
        activeWorkspaceFileEndLine = nil
        isDrawerOpen = false
        if isPadDiffInspectorVisible {
            isPadDiffInspectorVisible = false
        }
        if inlineSubagentInspectorTarget != nil {
            inlineSubagentInspectorTarget = nil
        }
        sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
        activeExtraDirs = extraDirs
        draftWorkspaceId = workspaceId
        draftWorktreeRepoPath = nil
        draftUseWorktree = UserDefaults.standard.bool(forKey: Self.draftUseWorktreeDefaultsKey)
        selectedMode = Self.sessionModeFromRaw(defaultPermissionModeRaw)
        if let provider = provider {
            selectedProvider = provider
            if let hostId = selectedHostId,
               let hostDefault = hostDefaultComposerSelections[hostId],
               hostDefault.provider == provider {
                applyModelSelection(provider: provider, modelId: hostDefault.modelId, effort: hostDefault.effort)
            } else if let saved = draftSelectionsByHostProvider[draftModelKey(for: provider)] {
                applyModelSelection(provider: provider, modelId: saved.modelId, effort: saved.effort)
            } else {
                hasSyncedLiveCatalogDefault = currentHostDetail?.providerCatalogs.contains {
                    $0.provider == provider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: provider)
            }
        } else if let hostId = selectedHostId, let hostDefault = hostDefaultComposerSelections[hostId] {
            selectedProvider = hostDefault.provider
            if let savedModel = hostDefault.modelId {
                applyModelSelection(provider: hostDefault.provider, modelId: savedModel, effort: hostDefault.effort)
            } else {
                hasSyncedLiveCatalogDefault = currentHostDetail?.providerCatalogs.contains {
                    $0.provider == hostDefault.provider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: hostDefault.provider)
                if let eff = hostDefault.effort {
                    selectedEffort = eff
                }
            }
        } else if wasViewingAgent {
            if let saved = draftSelectionsByHostProvider[draftModelKey(for: selectedProvider)] {
                applyModelSelection(provider: selectedProvider, modelId: saved.modelId, effort: saved.effort)
            } else {
                hasUserCustomizedDraftModel = false
                hasSyncedLiveCatalogDefault = currentHostDetail?.providerCatalogs.contains {
                    $0.provider == selectedProvider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: selectedProvider)
            }
        }
        activeComposerScopeKey = ""
        if let cwd = cwd, !cwd.isEmpty {
            updateActiveWorkspaceCwd(cwd)
        } else if let hid = selectedHostId, !activeCwd.isEmpty, activeCwd != "~", let core {
            let cwdSnapshot = activeCwd
            let dirsSnapshot = activeExtraDirs
            coreWriteQueue.async {
                core.requestGitReposInspection(hostId: hid, path: cwdSnapshot, extraDirs: dirsSnapshot)
            }
        }
        restoreComposerDraftForCurrentScope()
        hydrateRemoteSyncedComposerDraft(hostId: selectedHostId, agentId: nil)
        refreshSidebar()
        hapticLight()
    }

    public func openTerminal(inCwd cwd: String? = nil, hostId: String? = nil) {
        let targetHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (targetHost?.isEmpty == false) ? targetHost : selectedHostId
        guard let hid = resolvedHost else {
            presentSheetSafely(.qrPair)
            return
        }
        let switchedHost = hid != selectedHostId
        if switchedHost {
            switchSelectedHostAtomicallyForNavigation(hid, targetCwd: cwd)
        }
        isDrawerOpen = false
        if let cwd = cwd, !cwd.isEmpty {
            let changedCwd = switchedHost || !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd)
            updateActiveWorkspaceCwd(cwd)
            if changedCwd {
                terminalState.setTerminalScreen(nil)
            }
        }
        hapticLight()
        presentSheetSafely(.pty(hostId: hid, rootCwd: activeCwd == "~" ? nil : activeCwd))
    }

    public func inspectGitDiff(inCwd cwd: String, hostId: String? = nil) {
        let targetHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hid = targetHost, !hid.isEmpty, hid != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(hid, targetCwd: cwd)
        }
        isDrawerOpen = false
        if !cwd.isEmpty {
            updateActiveWorkspaceCwd(cwd)
        }
        hapticLight()
        openGitDiff()
    }

    public func copyPathToClipboard(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied path"))
    }

    public func setDraftUseWorktree(_ useWorktree: Bool) {
        draftUseWorktree = useWorktree
        UserDefaults.standard.set(useWorktree, forKey: Self.draftUseWorktreeDefaultsKey)
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(defaultUseWorktree: useWorktree))
        hapticLight()
    }

    public func selectWorkspaceDirectory(_ cwd: String, hostId: String? = nil) {
        let clean = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let targetHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hid = targetHost, !hid.isEmpty, hid != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(hid, targetCwd: clean)
        }
        if isDraftNewSession {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
        }
        updateActiveWorkspaceCwd(clean)
        if isDraftNewSession {
            restoreComposerDraftForCurrentScope()
            hydrateRemoteSyncedComposerDraft(hostId: selectedHostId, agentId: nil)
        }
        hapticLight()
    }

    @discardableResult
    func updateActiveWorkspaceCwd(_ cwd: String, deferNetworkRefresh: Bool = false) -> Bool {
        guard !cwd.isEmpty else { return false }
        let changed = !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd)
        if activeCwd != cwd {
            activeCwd = cwd
        }
        if changed && draftWorktreeRepoPath != nil {
            draftWorktreeRepoPath = nil
        }
        guard changed, let hid = selectedHostId, core != nil else { return false }
        let loadGitNow = isPadDiffInspectorVisible || activeSheet?.isGitDiff == true
        let loadFilesNow = (isPadDiffInspectorVisible && padInspectorTab == .files)
            || activeSheet?.isWorkspaceFiles == true
        if !loadGitNow { isGitReviewStale = true }
        if !loadFilesNow { isWorkspaceFilesStale = true }
        if deferNetworkRefresh {
            return true
        }
        dispatchWorkspaceCwdRefresh(hostId: hid, cwd: cwd)
        return false
    }

    func dispatchWorkspaceCwdRefresh(hostId hid: String, cwd: String) {
        guard let core else { return }
        let staged = gitStagedMode
        let dirs = activeExtraDirs
        let loadGitNow = isPadDiffInspectorVisible || activeSheet?.isGitDiff == true
        let loadFilesNow = (isPadDiffInspectorVisible && padInspectorTab == .files)
            || activeSheet?.isWorkspaceFiles == true
        coreReadQueue.async { [weak self] in
            core.fetchGitStatus(hostId: hid, cwd: cwd)
            core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: staged)
            core.fetchWorkspaceFiles(hostId: hid, cwd: cwd)
            core.requestGitReposInspection(hostId: hid, path: cwd, extraDirs: dirs)
            let nextReview = loadGitNow ? core.gitReview(hostId: hid, cwd: cwd, path: nil) : nil
            let nextFiles = loadFilesNow ? core.workspaceFiles(hostId: hid, cwd: cwd) : nil
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                if let nextReview {
                    self.applyGitReviewSnapshot(nextReview)
                }
                if let nextFiles {
                    self.applyWorkspaceFiles(nextFiles, hostId: hid, cwd: cwd)
                }
                self.refreshSidebar()
            }
        }
    }

    public func archiveSession(_ agentId: String, hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId else { return }
        if let scope = OrbitAgentLogic.stageScopeKey(hostId: hid, agentId: agentId) {
            stageState.evictCachedSession(scopeKey: scope)
        }
        let title = detail(forHostId: hid)?.agents.first(where: { $0.agentId == agentId })?.title
            ?? activeAgent?.title
            ?? "Conversation"
        if let core {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.archiveAgent(hostId: hid, agentId: agentId)
                }
            }
        }
        if selectedAgentId == agentId && hid == selectedHostId {
            saveCurrentComposerDraft()
            flushPersistedComposerDraftsNow()
            selectedAgentId = nil
            UserDefaults.standard.removeObject(forKey: Self.lastSelectedAgentIdDefaultsKey)
            agentStage = nil
            agentStageHostId = nil
            agentStageScopeKey = nil
            activeStageLoadError = nil
            isStageHydrating = false
            activeWorkspaceFilePath = nil
            isPadDiffInspectorVisible = false
            inlineSubagentInspectorTarget = nil
            sidePanelScopeStore.setActiveScope(hostId: nil, agentId: nil)
            resetActiveSessionOccupancyState(clearInsights: true)
            restoreComposerDraftForCurrentScope()
        }
        pendingArchiveUndoDismissTask?.cancel()
        pendingArchiveUndo = OrbitPendingArchiveUndo(hostId: hid, agentId: agentId, title: title)
        pendingArchiveUndoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard !Task.isCancelled else { return }
            self?.pendingArchiveUndo = nil
        }
        reloadHostDetail(hid)
        refreshSidebar()
        hapticLight()
        showToast(OrbitL10n.tr("Session archived"))
    }

    public func undoPendingArchive() {
        guard let undo = pendingArchiveUndo else { return }
        pendingArchiveUndoDismissTask?.cancel()
        pendingArchiveUndoDismissTask = nil
        pendingArchiveUndo = nil
        let managedSuffix = "::managed::\(undo.agentId)"
        let beforeCount = archivedSubagentKeys.count
        archivedSubagentKeys = archivedSubagentKeys.filter { !$0.hasSuffix(managedSuffix) }
        if archivedSubagentKeys.count != beforeCount {
            UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
        }
        if let core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.unarchiveAgent(hostId: undo.hostId, agentId: undo.agentId)
                }
                guard let self, self.core === core else { return }
                self.reloadHostDetail(undo.hostId)
                self.refreshSidebar()
            }
        }
        hapticSuccess()
        showToast(OrbitL10n.fmt("Restored %@", undo.title))
    }

    public func dismissArchiveUndo() {
        pendingArchiveUndoDismissTask?.cancel()
        pendingArchiveUndoDismissTask = nil
        pendingArchiveUndo = nil
    }

    public func addProjectDirectory(hostId: String? = nil, name: String? = nil, path: String) {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty, !cleanPath.isEmpty else { return }
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = OrbitPathLogic.basename(cleanPath)
        let cleanName = trimmed.isEmpty ? (base.isEmpty ? cleanPath : base) : trimmed
        mutateProject(successMessage: OrbitL10n.fmt("Added project %@", cleanName)) { core in
            _ = try core.upsertProject(projectId: nil, hostId: hid, name: cleanName, directories: [cleanPath])
        }
    }

    public func renameProject(projectId: String, newName: String, hostId: String? = nil) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let project = projects.first(where: {
            $0.projectId == projectId && (hostId == nil || $0.hostId == hostId)
        }) else { return }
        mutateProject(successMessage: OrbitL10n.fmt("Renamed project to %@", clean)) { core in
            _ = try core.upsertProject(
                projectId: project.projectId, hostId: project.hostId, name: clean, directories: project.directories
            )
        }
    }

    public func deleteProject(_ projectId: String, hostId: String? = nil) {
        removeProject(projectId, hostId: hostId, message: OrbitL10n.tr("Removed project"))
    }

    func mutateProject(
        successMessage: String?, operation: @escaping @Sendable (OrbitMobileCore) throws -> Void
    ) {
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            let result = Result { try operation(core) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                switch result {
                case .success:
                    self.reloadFleet()
                    self.hapticSuccess()
                    if let successMessage { self.showToast(successMessage) }
                case let .failure(error):
                    self.lastError = OrbitErrorFormatter.humanize(error)
                    self.hapticWarning()
                }
            }
        }
    }

    public func copyPromptText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied prompt"))
    }

    public func copyThreadTranscript(hostId: String? = nil, agentId: String? = nil) {
        guard let hid = hostId ?? selectedHostId,
              let aid = agentId ?? selectedAgentId else { return }
        let capturedStage = hid == agentStageHostId && aid == agentStage?.agent?.agentId
            && !stageState.effectiveHasOlderHistory ? agentStage : nil
        let core = self.core
        Task { [weak self] in
            let body: String = await Task.detached(priority: .utility) {
                guard let stage = capturedStage ?? core?.agentStage(hostId: hid, agentId: aid) else { return "" }
                var sections: [String] = []
                for turn in stage.turns {
                    if case let .userPrompt(_, _, text, displayText, slashDirective, _, _, _, _)? = turn.userPrompt {
                        let t = OrbitAgentLogic.resolvedUserPromptText(
                            displayText: displayText,
                            slashDirective: slashDirective,
                            rawText: text
                        )
                        if !t.isEmpty {
                            sections.append("## User\n\(t)")
                        }
                    }
                    if case let .assistantMessage(_, _, text, _, _, _)? = (turn.terminalReply ?? turn.lastAssistantReply) {
                        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty {
                            sections.append("## Assistant\n\(t)")
                        }
                    }
                }
                return sections.joined(separator: "\n\n---\n\n")
            }.value
            guard let self, self.core === core else { return }
            guard !body.isEmpty else {
                self.showToast(OrbitL10n.tr("No transcript content yet"))
                return
            }
            UIPasteboard.general.string = body
            self.refreshPasteboardAvailability()
            self.hapticLight()
            self.showToast(OrbitL10n.tr("Copied thread transcript"))
        }
    }

    public var allArchivedAgentsAcrossHosts: [(host: FfiHostCard, agent: FfiAgentCard)] {
        var collected: [(host: FfiHostCard, agent: FfiAgentCard)] = []
        for host in hosts {
            let detail = detail(forHostId: host.hostId)
            for agent in detail?.archivedAgents ?? [] {
                collected.append((host: host, agent: agent))
            }
        }
        return collected.sorted { lhs, rhs in
            let lTime = lhs.agent.archivedAtRfc3339 ?? lhs.agent.updatedAtRfc3339
            let rTime = rhs.agent.archivedAtRfc3339 ?? rhs.agent.updatedAtRfc3339
            return lTime > rTime
        }
    }

    public var archivedAgentsCount: Int {
        hosts.reduce(0) { $0 + (detail(forHostId: $1.hostId)?.archivedAgents.count ?? 0) }
    }

    public func emptyArchive(hostId: String? = nil) {
        let targets: [(hostId: String, agentId: String)] = allArchivedAgentsAcrossHosts.compactMap { item in
            if let hostId, item.host.hostId != hostId { return nil }
            return (item.host.hostId, item.agent.agentId)
        }
        deleteArchivedAgentsBatch(targets)
    }

    public func deleteArchivedAgentsBatch(_ targets: [(hostId: String, agentId: String)]) {
        guard let core, !targets.isEmpty else { return }
        var seen: Set<String> = []
        var uniqueTargets: [(hostId: String, agentId: String)] = []
        uniqueTargets.reserveCapacity(targets.count)
        for target in targets {
            let key = "\(target.hostId)::\(target.agentId)"
            if seen.insert(key).inserted {
                uniqueTargets.append(target)
            }
        }
        guard !uniqueTargets.isEmpty else { return }

        for target in uniqueTargets {
            if let scope = OrbitAgentLogic.stageScopeKey(hostId: target.hostId, agentId: target.agentId) {
                stageState.evictCachedSession(scopeKey: scope)
            }
            if selectedAgentId == target.agentId && selectedHostId == target.hostId {
                selectedAgentId = nil
                agentStage = nil
                agentStageHostId = nil
                agentStageScopeKey = nil
            }
        }

        let affectedHostIds = Array(Set(uniqueTargets.map(\.hostId)))
        let count = uniqueTargets.count
        coreWriteQueue.async { [weak self] in
            for target in uniqueTargets {
                core.deleteAgent(hostId: target.hostId, agentId: target.agentId)
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                for hid in affectedHostIds {
                    self.reloadHostDetail(hid)
                }
                self.refreshSidebar()
            }
        }
        hapticMedium()
        showToast(OrbitL10n.fmt(
            count == 1 ? "Emptied %d archived conversation" : "Emptied %d archived conversations",
            count
        ))
    }

    public func refreshAllHostsForArchived() {
        reloadFleet()
        for host in hosts {
            reloadHostDetail(host.hostId)
        }
        refreshSidebar()
    }

    // MARK: - Projects & Remote Directory Browser

    public func openDirectoryBrowser(initialPath: String? = nil, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : (selectedHostId ?? hosts.first?.hostId)
        guard let hid = resolvedHost else {
            presentSheetSafely(.qrPair)
            return
        }
        directoryBrowserHostId = hid
        let target: String?
        if let initialPath, !initialPath.isEmpty {
            target = initialPath == "~" ? nil : initialPath
        } else if hid == selectedHostId {
            target = activeCwd == "~" ? nil : activeCwd
        } else {
            target = nil
        }
        if let core {
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.listDirectory(hostId: hid, path: target)
                }
            }
        }
        reloadHostDetail(hid)
        presentSheetSafely(.directoryBrowser)
    }

    public func listRemoteDirectory(_ path: String?, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : (directoryBrowserHostId ?? selectedHostId)
        guard let hid = resolvedHost, let core else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.listDirectory(hostId: hid, path: path)
            }
        }
    }

    public func listRemoteDirectoryConfirmed(
        _ path: String?, hostId: String? = nil
    ) async -> OrbitScopedRpcOutcome<FfiDirectoryListing> {
        let scope = captureHostScope(hostId: hostId)
        let outcome = await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.listDirectoryConfirmed(hostId: hid, path: path)
        }
        if case .success = outcome, let scope, isScopeCurrent(scope) {
            reloadHostDetail(scope.hostId)
        }
        return outcome
    }

    public func pinProject(name: String, directories: [String], hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty, !directories.isEmpty else { return }
        mutateProject(successMessage: OrbitL10n.fmt("Pinned %@", name)) { core in
            _ = try core.upsertProject(projectId: nil, hostId: hid, name: name, directories: directories)
        }
    }

    public func unpinProject(_ projectId: String, hostId: String? = nil) {
        removeProject(projectId, hostId: hostId, message: nil)
    }

    func removeProject(_ projectId: String, hostId: String?, message: String?) {
        guard projects.contains(where: {
            $0.projectId == projectId && (hostId == nil || $0.hostId == hostId)
        }) else { return }
        mutateProject(successMessage: message) { core in
            try core.removeProject(projectId: projectId)
        }
    }

    func clearWorkspaceFilesSelection() {
        workspaceFileLoadEpoch &+= 1
        if workspaceFilesScopeKey != nil { workspaceFilesScopeKey = nil }
        if !workspaceFilesList.isEmpty { workspaceFilesList = [] }
        if activeWorkspaceFilePath != nil { activeWorkspaceFilePath = nil }
        if activeWorkspaceFileLine != nil { activeWorkspaceFileLine = nil }
        if activeWorkspaceFileEndLine != nil { activeWorkspaceFileEndLine = nil }
        if workspaceFileLoadingPath != nil { workspaceFileLoadingPath = nil }
        if workspaceFileError != nil { workspaceFileError = nil }
    }

    func applyWorkspaceFiles(_ paths: [String], hostId: String, cwd: String) {
        let scopeKey = OrbitPathLogic.workspaceScopeKey(hostId: hostId, cwd: cwd)
        if workspaceFilesList != paths { workspaceFilesList = paths }
        if workspaceFilesScopeKey != scopeKey { workspaceFilesScopeKey = scopeKey }
    }

    public func refreshWorkspaceFiles() {
        guard let hid = selectedHostId, let core else { return }
        let cwd = activeCwd
        isWorkspaceFilesStale = false
        coreReadQueue.async { [weak self] in
            core.fetchWorkspaceFiles(hostId: hid, cwd: cwd)
            let nextFiles = core.workspaceFiles(hostId: hid, cwd: cwd)
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid,
                      OrbitPathLogic.areCanonicalPathsEqual(self.activeCwd, cwd) else { return }
                self.applyWorkspaceFiles(nextFiles, hostId: hid, cwd: cwd)
            }
        }
    }

    // MARK: - Pairing & Host Config

    @discardableResult
    public func pairHost(uri: String) -> Bool {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard core != nil else {
            pendingLaunchPairUri = trimmed
            return true
        }
        pairHostAsync(uri: trimmed, onResult: { [weak self] ok, err in
            guard let self else { return }
            if ok {
                if self.activeSheet == .qrPair {
                    self.activeSheet = nil
                }
            } else if let err {
                self.lastError = err
                self.showToast(err, isWarning: true)
            }
        })
        return true
    }

    public func pairHostAsync(
        uri: String,
        onComplete: ((Bool) -> Void)? = nil,
        onResult: ((Bool, String?) -> Void)? = nil
    ) {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onComplete?(false)
            onResult?(false, nil)
            return
        }
        guard let core else {
            pendingLaunchPairUri = trimmed
            onComplete?(true)
            onResult?(true, nil)
            return
        }
        Task { @MainActor [weak self] in
            do {
                let card: FfiHostCard = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.pairHost(pairingUri: trimmed)
                }
                guard let self, self.core === core else {
                    onComplete?(false)
                    onResult?(false, nil)
                    return
                }
                self.lastError = nil
                self.hapticSuccess()
                self.reloadFleet()
                self.selectHost(card.hostId)
                self.showToast(OrbitL10n.fmt("Connected to %@", card.displayName))
                onComplete?(true)
                onResult?(true, nil)
            } catch {
                let msg = OrbitErrorFormatter.humanize(error)
                if let self {
                    if onResult == nil {
                        self.lastError = msg
                    }
                    self.hapticWarning()
                }
                onComplete?(false)
                onResult?(false, msg)
            }
        }
    }

    public func connectLocalSimulatorHost() -> Bool {
        guard let uri = localDaemonUri ?? core?.discoverLocalDaemonUri() else {
            lastError = OrbitL10n.tr("No local Orbit daemon detected on this host.")
            return false
        }
        return pairHost(uri: uri)
    }

    public func saveHostConfig(
        hostId: String,
        customName: String?,
        routeMode: FfiHostRouteMode,
        customDirectEndpoint: String?,
        relayUrl: String?
    ) {
        let targetHost = hosts.first(where: { $0.hostId == hostId })
        let nextCustomName = customName.map { OrbitAgentLogic.hostConfigFieldValue(edited: $0, original: targetHost?.customName) } ?? nil
        let nextDirectEndpoint = customDirectEndpoint.map { OrbitAgentLogic.hostConfigFieldValue(edited: $0, original: targetHost?.customDirectEndpoint) } ?? nil
        let nextRelayUrl = relayUrl.map { OrbitAgentLogic.hostConfigFieldValue(edited: $0, original: targetHost?.relayUrl) } ?? nil
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            do {
                _ = try core.updateHostConfig(
                    hostId: hostId,
                    customName: nextCustomName,
                    routeMode: routeMode,
                    sshAlias: targetHost?.sshAlias,
                    remoteDaemonPort: targetHost?.remoteDaemonPort,
                    customDirectEndpoint: nextDirectEndpoint,
                    relayUrl: nextRelayUrl,
                    reconnect: true
                )
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastError = nil
                    self.reloadFleet()
                    if hostId == self.selectedHostId {
                        self.reloadHostDetail(hostId)
                    }
                    self.hapticSuccess()
                    self.showToast(OrbitL10n.tr("Updated host route settings"))
                }
            } catch {
                let msg = OrbitErrorFormatter.humanize(error)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastError = msg
                    self.hapticWarning()
                }
            }
        }
    }

    public func applyRelayToFleet(_ rawRelayUrl: String) {
        guard let core = self.core else { return }
        let trimmed = rawRelayUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    try core.applyRelayToFleet(rawRelayUrl: trimmed)
                }.value
                self.lastError = nil
                self.reloadFleet()
                self.hapticSuccess()
                self.showToast(OrbitL10n.fmt(count == 1 ? "Shared relay across %d host" : "Shared relay across %d hosts", count))
            } catch {
                self.lastError = OrbitErrorFormatter.humanize(error)
                self.hapticWarning()
            }
        }
    }

    public func removeHost(_ hostId: String) {
        guard let core else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.removeHost(hostId: hostId)
                }
                guard let self, self.core === core else { return }
                self.purgeHostCaches(hostId)
                self.reloadFleet()
                self.hapticMedium()
                self.showToast(OrbitL10n.tr("Removed host"))
            } catch {
                guard let self, self.core === core else { return }
                self.lastError = OrbitErrorFormatter.humanize(error)
                self.hapticWarning()
            }
        }
    }

    func refreshCachedActiveScheduleCount() {
        let count = hosts.reduce(0) { $0 + (activeScheduleCountsByHostId[$1.hostId] ?? 0) }
        if cachedActiveScheduleCount != count { cachedActiveScheduleCount = count }
    }

    func resetSelectedHostTransientProjections() {
        if !goalRuns.isEmpty { goalRuns = [] }
        if !monitorWatches.isEmpty { monitorWatches = [] }
        if !conditionalTimers.isEmpty { conditionalTimers = [] }
        if !workflowRuns.isEmpty { workflowRuns = [] }
        if !permissionRules.isEmpty { permissionRules = [] }
        if guardianConfigSnapshot != nil { guardianConfigSnapshot = nil }
        if automationsLoading { automationsLoading = false }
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
    }

    func purgeHostCaches(_ hostId: String) {
        if selectedHostId == hostId {
            resetSelectedHostTransientProjections()
        }
        let schedulePrefix = "\(hostId)\u{1F}"
        let filteredSchedules = scheduleRunsCache.filter {
            !$0.key.hasPrefix(schedulePrefix)
        }
        if scheduleRunsCache != filteredSchedules {
            scheduleRunsCache = filteredSchedules
        }
        stageState.evictCachedSessions(hostId: hostId)
        onlineDraftSyncHostIds.remove(hostId)
        remoteSyncedComposerScopesByHost.removeValue(forKey: hostId)
        remoteDraftLatestSnapshotSeqByHost.removeValue(forKey: hostId)
        let hostPrefix = "\(hostId)::"
        remoteDraftLatestSeqByScope = remoteDraftLatestSeqByScope.filter { !$0.key.hasPrefix(hostPrefix) }
        locallyEditedComposerWireScopes = locallyEditedComposerWireScopes.filter { !$0.hasPrefix(hostPrefix) }
        maxSeenUserPromptSeqByAgentKey = maxSeenUserPromptSeqByAgentKey.filter { !$0.key.hasPrefix(hostPrefix) }
        seenServerQueueIdsByAgentKey = seenServerQueueIdsByAgentKey.filter { !$0.key.hasPrefix(hostPrefix) }
        hostDetailFetchEpochs[hostId, default: 0] &+= 1
        hostDetailsByHostId.removeValue(forKey: hostId)
        if activeScheduleCountsByHostId.removeValue(forKey: hostId) != nil {
            refreshCachedActiveScheduleCount()
        }
        pendingHostDetailRefreshIds.remove(hostId)
        openProviderTimelineByHost.removeValue(forKey: hostId)
        dirtyProviderTimelines = dirtyProviderTimelines.filter { $0.hostId != hostId }
        for key in Array(providerTimelineTasks.keys) where key.hostId == hostId {
            providerTimelineTasks.removeValue(forKey: key)?.cancel()
        }
        let providerKeys = providerTimelineRecency.filter { $0.hostId == hostId }
        providerTimelineRecency.removeAll { $0.hostId == hostId }
        var timelines = subagentTimelinesCache
        for key in providerKeys {
            timelines.removeValue(forKey: key.storageKey)
            providerTimelineReadAt.removeValue(forKey: key)
        }
        if subagentTimelinesCache != timelines { subagentTimelinesCache = timelines }
        workspaceEventReads = workspaceEventReads.filter { $0.key.hostId != hostId }
        workspaceEventReadAt = workspaceEventReadAt.filter { $0.key.hostId != hostId }
        workspaceEventRecency.removeAll { $0.hostId == hostId }
        workspaceConflictCounts = workspaceConflictCounts.filter { $0.key.hostId != hostId }
        inflightWorkspaceBoardKeys = inflightWorkspaceBoardKeys.filter { $0.hostId != hostId }
        absentWorkspaceBoardKeys = absentWorkspaceBoardKeys.filter { $0.hostId != hostId }
        inflightScheduleRunKeys = inflightScheduleRunKeys.filter { !$0.hasPrefix("\(hostId)\u{1F}") }
        let boards = workspaceBoardsCache.filter { $0.key.hostId != hostId }
        if workspaceBoardsCache != boards { workspaceBoardsCache = boards }
        let events = workspaceEventsCache.filter { $0.key.hostId != hostId }
        if workspaceEventsCache != events { workspaceEventsCache = events }
        if hostDefaultComposerSelections.removeValue(forKey: hostId) != nil {
            persistHostDefaultComposerSelections()
        }
        let prefix = "\(hostId)::"
        gitDiffRecency.removeAll { $0.hasPrefix(prefix) }
        let staged = gitStagedDiffCache.filter { !$0.key.hasPrefix(prefix) }
        let unstaged = gitUnstagedDiffCache.filter { !$0.key.hasPrefix(prefix) }
        if gitStagedDiffCache != staged { gitStagedDiffCache = staged }
        if gitUnstagedDiffCache != unstaged { gitUnstagedDiffCache = unstaged }
        if gitReview?.hostId == hostId {
            gitFetchEpoch &+= 1
            gitReview = nil
        }
        if pendingTerminalDeltaHostId == hostId { pendingTerminalDeltaHostId = nil }
        terminalState.purge(hostId: hostId)
        OrbitBoardDraftStore.shared.purgeHost(hostId)
        OrbitPtyDraftStore.shared.purgeHost(hostId)
        backgroundDecisionCache = backgroundDecisionCache.filter { $0.key.hostId != hostId }
        sideQuestionHydrationTokens = sideQuestionHydrationTokens.filter { !$0.key.hasPrefix(prefix) }
        for key in Array(sideQuestionsByScope.keys) where key.hasPrefix(prefix) {
            for entry in sideQuestionsByScope.removeValue(forKey: key) ?? [] {
                activeSideQuestionListeners.removeValue(forKey: entry.id)
                activeSideQuestionRequestIds.remove(entry.requestId)
            }
        }
        for key in Array(sideQuestionDraftsByScope.keys) where key.hasPrefix(prefix) {
            sideQuestionDraftsByScope.removeValue(forKey: key)
        }
    }

    public func refreshProviderModels(force: Bool = true) {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async {
            core.refreshProviderModels(hostId: hid, forceRefresh: force)
        }
    }

    public func refreshQuotas() {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async {
            core.refreshQuotas(hostId: hid)
        }
        refreshUsageInsights()
    }


    // MARK: - Tool Step Descriptor & Approvals / Questions

    public func describeTool(_ item: FfiTimelineItem, cwd: String? = nil) -> FfiToolStepDescriptor? {
        let effectiveCwd = (cwd?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? cwd! : activeCwd
        return core?.describeToolItem(item: item, cwd: effectiveCwd)
    }

    public func resolvePermission(
        hostId: String? = nil,
        agentId: String? = nil,
        requestId: String,
        decision: String,
        onComplete: ((Bool, String?) -> Void)? = nil
    ) {
        if requestId.hasPrefix("demo-perm-") {
            demoPendingPermissions.removeAll { item in
                if case let .permissionRequest(_, rid, _, _, _, _, _, _, _, _, _) = item {
                    return rid == requestId
                }
                return false
            }
            hapticMedium()
            showToast(OrbitL10n.fmt("Decision: %@", OrbitFormatters.decisionLabel(decision)))
            onComplete?(true, nil)
            return
        }
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        guard let hid = resolvedHost, let aid = resolvedAgent, let core else {
            onComplete?(false, "Host or conversation is no longer active.")
            return
        }
        hapticMedium()
        coreWriteQueue.async { [weak self] in
            core.resolvePermission(
                hostId: hid,
                agentId: aid,
                permissionRequestId: requestId,
                decision: decision
            )
            Task { @MainActor [weak self] in
                guard let self else {
                    onComplete?(false, nil)
                    return
                }
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.refreshGlobalPendingDecisions()
                // If core returned an immediate error via lastError or rule rejection, still unlock UI
                onComplete?(true, nil)
            }
        }
    }

    public func answerQuestion(
        hostId: String? = nil,
        agentId: String? = nil,
        requestId: String,
        answers: [[String]],
        onComplete: ((Bool, String?) -> Void)? = nil
    ) {
        if requestId.hasPrefix("demo-question-") {
            demoPendingQuestions.removeAll { item in
                if case let .questionRequest(_, rid, _, _, _) = item {
                    return rid == requestId
                }
                return false
            }
            hapticMedium()
            showToast(OrbitL10n.tr("Submitted response"))
            onComplete?(true, nil)
            return
        }
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        guard let hid = resolvedHost, let aid = resolvedAgent, let core else {
            onComplete?(false, "Host or conversation is no longer active.")
            return
        }
        hapticMedium()
        coreWriteQueue.async { [weak self] in
            core.answerQuestion(
                hostId: hid,
                agentId: aid,
                questionRequestId: requestId,
                answers: answers
            )
            Task { @MainActor [weak self] in
                guard let self else {
                    onComplete?(false, nil)
                    return
                }
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.timelineChangedSubject.send((hostId: hid, agentId: aid))
                self.refreshGlobalPendingDecisions()
                onComplete?(true, nil)
            }
        }
    }

    // MARK: - Responsive Geometry, Git Diff & Tap-to-Quote

    public func togglePadSidebarCollapsed() {
        isPadSidebarCollapsed.toggle()
        if canShowInlineDiffInspector && isInspectorSheetDestination(activeSheet) {
            promoteActiveSheetToInlineInspector()
        }
    }

    public func updateContainerWidth(_ width: CGFloat) {
        guard width > 0 else { return }
        let estimatedHeight: Double = resolvedViewportLayout.layoutClass == .compactLandscape
            ? 420
            : max(Double(width), 852)
        updateViewportGeometry(
            OrbitViewportGeometry(
                width: Double(width),
                height: estimatedHeight,
                horizontalSizeClass: width >= 580 ? .regular : .compact,
                verticalSizeClass: estimatedHeight >= 540 ? .regular : .compact
            )
        )
    }

    public func updateViewportGeometry(_ geometry: OrbitViewportGeometry) {
        guard geometry.width > 0 else { return }
        let width = CGFloat(geometry.width)
        if abs(containerWidth - width) > 0.5 {
            containerWidth = width
        }

        let previousLayout = resolvedViewportLayout
        let nextLayout = OrbitViewportLayoutClassifier.classify(geometry)
        let layoutChanged = nextLayout != previousLayout
        if layoutChanged {
            resolvedViewportLayout = nextLayout
        }

        if let hid = selectedHostId, let aid = selectedAgentId, !isDraftNewSession {
            sidePanelScopeStore.setActiveScope(hostId: hid, agentId: aid)
        }

        maybeOpenPendingLaunchPadDiff()

        let hasOpenSheetInspector = isInspectorSheetDestination(activeSheet)
            || pendingSheetDestinations.contains(where: { isInspectorSheetDestination($0) })
            || subagentInspectorTarget != nil
        let hasOpenInlineInspector = isPadDiffInspectorVisible || inlineSubagentInspectorTarget != nil
        if let transition = OrbitViewportLayoutClassifier.resolveInspectorTransition(
            from: previousLayout,
            to: nextLayout,
            hasOpenInspector: hasOpenSheetInspector || hasOpenInlineInspector
        ), transition.didChangePresentation {
            handleInspectorPresentationTransition(to: transition.presentation)
        } else if canShowInlineDiffInspector && activeSheet?.isGitDiff == true && !explicitDiffSheetRequested {
            promoteActiveSheetToInlineInspector()
        }
    }

    public func openSubagentInspector(_ target: OrbitSubagentInspectorTarget) {
        if canShowInlineDiffInspector {
            promoteSubagentToInlineInspector(target)
        } else {
            inlineSubagentInspectorTarget = nil
            subagentInspectorTarget = target
        }
    }

    public func promoteSubagentToInlineInspector(_ target: OrbitSubagentInspectorTarget) {
        inlineSubagentInspectorTarget = target
        padInspectorTab = .subagent
        syncSidePanelScopeOpenTab(.subagent, title: target.title, targetId: target.id)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            isPadDiffInspectorVisible = true
        }
    }

    public func closeInlineInspector() {
        isPadDiffInspectorVisible = false
        inlineSubagentInspectorTarget = nil
        if let scope = activeSessionScopeKey {
            sidePanelScopeStore.setOpen(false, in: scope)
        }
    }

    public func syncSidePanelScopeOpenTab(_ tab: OrbitPadInspectorTab, title: String? = nil, targetId: String? = nil) {
        guard let scope = activeSessionScopeKey else { return }
        sidePanelScopeStore.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        let tabId = targetId.map { "\(tab.rawValue):\($0)" } ?? tab.rawValue
        sidePanelScopeStore.openTab(
            OrbitSidePanelTab(
                id: tabId,
                kind: tab.sidePanelKind,
                title: title ?? tab.label,
                targetId: targetId
            ),
            in: scope
        )
    }

    var activeSessionScopeKey: OrbitSessionScopeKey? {
        guard !isDraftNewSession, let hid = selectedHostId, let aid = selectedAgentId else { return nil }
        let key = OrbitSessionScopeKey(hostId: hid, agentId: aid)
        return key.isValid ? key : nil
    }

    func isInspectorSheetDestination(_ destination: OrbitSheetDestination?) -> Bool {
        guard let destination else { return false }
        switch destination {
        case .gitDiff:
            return !explicitDiffSheetRequested
        case .sessionOverview, .workspaceFiles, .sideQuestion:
            return true
        case let .workspaceBoard(workspaceId, hostId):
            let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveHost = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
            return effectiveHost == selectedHostId && activeWorkspace?.workspaceId == workspaceId
        default:
            return false
        }
    }

    func handleInspectorPresentationTransition(to mode: OrbitInspectorPresentationMode) {
        switch mode {
        case .inlineBookPane, .inlineSplitInspector:
            guard canShowInlineDiffInspector else { return }
            if let subagent = subagentInspectorTarget {
                subagentInspectorTarget = nil
                promoteSubagentToInlineInspector(subagent)
            } else if isInspectorSheetDestination(activeSheet) {
                promoteActiveSheetToInlineInspector()
            } else if let idx = pendingSheetDestinations.firstIndex(where: { isInspectorSheetDestination($0) }) {
                let queued = pendingSheetDestinations.remove(at: idx)
                promoteDestinationToInlineInspector(queued)
            }
        case .sheet:
            guard isPadDiffInspectorVisible || inlineSubagentInspectorTarget != nil else { return }
            let activeTab = padInspectorTab
            let inlineSubagent = inlineSubagentInspectorTarget
            isPadDiffInspectorVisible = false
            inlineSubagentInspectorTarget = nil
            switch activeTab {
            case .subagent:
                if let inlineSubagent {
                    subagentInspectorTarget = inlineSubagent
                }
            case .diff:
                presentSheetSafely(.gitDiff(hostId: selectedHostId, rootCwd: activeCwd))
            case .overview:
                presentSheetSafely(.sessionOverview)
            case .files:
                presentSheetSafely(.workspaceFiles(initialPath: activeWorkspaceFilePath, hostId: selectedHostId, rootCwd: activeCwd))
            case .board:
                if let wsId = activeWorkspace?.workspaceId {
                    presentSheetSafely(.workspaceBoard(workspaceId: wsId, hostId: selectedHostId))
                } else {
                    presentSheetSafely(.sessionOverview)
                }
            case .sideQuestion:
                presentSheetSafely(.sideQuestion)
            }
        }
    }

    func promoteActiveSheetToInlineInspector() {
        guard let sheet = activeSheet, isInspectorSheetDestination(sheet) else { return }
        activeSheet = nil
        promoteDestinationToInlineInspector(sheet)
    }

    func promoteDestinationToInlineInspector(_ sheet: OrbitSheetDestination) {
        switch sheet {
        case .gitDiff:
            padInspectorTab = .diff
            syncSidePanelScopeOpenTab(.diff)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case .sessionOverview:
            padInspectorTab = .overview
            syncSidePanelScopeOpenTab(.overview)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case .workspaceFiles:
            padInspectorTab = .files
            syncSidePanelScopeOpenTab(.files, targetId: activeWorkspaceFilePath)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case let .workspaceBoard(workspaceId, hostId):
            let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveHost = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
            guard effectiveHost == selectedHostId && activeWorkspace?.workspaceId == workspaceId else { return }
            padInspectorTab = .board
            syncSidePanelScopeOpenTab(.board, targetId: workspaceId)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        case .sideQuestion:
            padInspectorTab = .sideQuestion
            syncSidePanelScopeOpenTab(.sideQuestion)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        default:
            break
        }
    }

    func maybeOpenPendingLaunchPadDiff() {
        guard pendingLaunchPadDiff, canShowInlineDiffInspector || containerWidth > 0,
              !hosts.isEmpty, selectedHostId != nil,
              selectedAgentId != nil || !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, "~"),
              !OrbitPathLogic.normalizePath(activeCwd).isEmpty else { return }
        if selectedAgentId != nil, activeAgent == nil { return }
        if selectedAgentId == nil, pendingRestoreAgentId != nil { return }
        #if DEBUG
        if debugSelectAgentId != nil || (autoSelectLatestAgentOnLoad && selectedAgentId == nil
            && currentHostDetail == nil) { return }
        #endif
        pendingLaunchPadDiff = false
        openGitDiff()
    }

    public func openGitDiff(focusFilePath: String? = nil, preferSheet: Bool = false) {
        jumpToDiffFilePath = focusFilePath
        if !preferSheet {
            explicitDiffSheetRequested = false
        }
        refreshGitReview()
        if !preferSheet && canShowInlineDiffInspector {
            if activeSheet?.isGitDiff == true {
                activeSheet = nil
            }
            padInspectorTab = .diff
            syncSidePanelScopeOpenTab(.diff, targetId: focusFilePath)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            isPadDiffInspectorVisible = false
            presentSheetSafely(.gitDiff(hostId: selectedHostId, rootCwd: activeCwd))
        }
    }

    public func reconnectHost(_ hostId: String) {
        let name = hosts.first(where: { $0.hostId == hostId })?.displayName ?? "host"
        if let core {
            coreWriteQueue.async {
                core.connectHost(hostId: hostId)
                core.refreshHost(hostId: hostId)
                core.refreshQuotas(hostId: hostId)
            }
        }
        reloadFleet()
        if selectedHostId == hostId {
            reloadHostDetail(hostId)
        }
        hapticLight()
        showToast(OrbitL10n.fmt("Reconnecting to %@…", name))
    }

    public func reconnectActiveHost() {
        guard let hid = selectedHostId else { return }
        reconnectHost(hid)
    }

    public func copyAssistantReply(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied response"))
    }

    public func quoteAssistantReply(turnKey: String, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let previewSource = trimmed.prefix(512)
        var firstLine = ""
        for rawLine in previewSource.split(separator: "\n", omittingEmptySubsequences: false) {
            var s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            while s.hasPrefix("#") {
                s.removeFirst()
            }
            s = s.trimmingCharacters(in: .whitespaces)
            let stripped = String(s.unicodeScalars.filter { scalar in
                scalar != "*" && scalar != "`" && scalar != "_"
            }).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                firstLine = stripped
                break
            }
        }
        if firstLine.isEmpty {
            firstLine = "Assistant reply"
        }
        let shortPreview = firstLine.count > 28 ? String(firstLine.prefix(28)) + "…" : firstLine
        let chipLabel = "\"\(shortPreview)\""
        let excerpt = trimmed.count > 800 ? String(trimmed.prefix(800)) + "…" : trimmed
        let uniqueId = OrbitComposerLogic.nextUniqueQuoteId(
            existingIds: attachedContexts.map(\.id),
            baseTurnKey: turnKey
        )
        let item = ComposerContextItem.assistantQuote(id: uniqueId, label: chipLabel, excerpt: excerpt)
        attachedContexts.append(item)
        requestComposerFocus()
        hapticLight()
        showToast(OrbitL10n.tr("Quoted into composer"))
    }

    public func pullToRefreshStage() async {
        hapticLight()
        reloadFleet()
        if let hid = selectedHostId {
            let aid = selectedAgentId
            let hostState = connectionState(forHostId: hid)
            let shouldConnect = OrbitFormatters.shouldConnectHostOnRefresh(hostState)
            let isOnline = hostState.map(OrbitFormatters.isHostOnline) ?? false
            if let core {
                coreWriteQueue.async {
                    if shouldConnect {
                        core.connectHost(hostId: hid)
                    } else if isOnline {
                        core.refreshHost(hostId: hid)
                        if let aid {
                            core.openAgentTimeline(hostId: hid, agentId: aid)
                        }
                    }
                }
            }
            if isOnline {
                refreshGitReview()
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
            reloadHostDetail(hid)
            if let aid {
                reloadAgentStage(hostId: hid, agentId: aid)
            }
        }
    }

    func gitDiffCacheKey(hostId: String, cwd: String) -> String {
        "\(hostId)::\(OrbitPathLogic.normalizePath(cwd))"
    }

    func applyGitReviewSnapshot(_ snapshot: FfiGitReview, stagedHint: Bool? = nil) {
        var previous = gitReview
        previous?.revision = snapshot.revision
        previous?.diffRevision = snapshot.diffRevision
        previous?.statusRevision = snapshot.statusRevision
        if previous != snapshot {
            gitReview = snapshot
        }
        let cacheKey = gitDiffCacheKey(hostId: snapshot.hostId, cwd: snapshot.cwd)
        let isStaged = stagedHint ?? gitStagedMode
        var filesToCache: [FfiDiffFile]?
        if !snapshot.diffFiles.isEmpty {
            filesToCache = snapshot.diffFiles
        } else if snapshot.rawDiff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if isStaged && !snapshot.changedFiles.contains(where: { $0.staged })
                || !isStaged && !snapshot.changedFiles.contains(where: { !$0.staged && !$0.untracked }) {
                filesToCache = []
            }
        }
        guard let filesToCache else { return }
        var staged = gitStagedDiffCache
        var unstaged = gitUnstagedDiffCache
        if isStaged { staged[cacheKey] = filesToCache }
        else { unstaged[cacheKey] = filesToCache }
        gitDiffRecency.removeAll { $0 == cacheKey }
        gitDiffRecency.append(cacheKey)
        if gitDiffRecency.count > 16 {
            let oldest = gitDiffRecency.removeFirst()
            staged.removeValue(forKey: oldest)
            unstaged.removeValue(forKey: oldest)
        }
        if gitStagedDiffCache != staged { gitStagedDiffCache = staged }
        if gitUnstagedDiffCache != unstaged { gitUnstagedDiffCache = unstaged }
    }

    /// Merges staged, unstaged, and untracked changes accurately per `OrbitGitReviewScope`.
    public func effectiveGitDiffFiles(for scope: OrbitGitReviewScope) -> [FfiDiffFile] {
        guard let review = activeScopedGitReview else {
            if scope != .staged,
               selectedAgentId != nil,
               agentStageHostId == selectedHostId,
               let sessionDiffs = agentStage?.sessionTurnDiffs,
               !sessionDiffs.isEmpty {
                return sessionDiffs
            }
            return []
        }
        let key = gitDiffCacheKey(hostId: review.hostId, cwd: review.cwd)
        let stagedFiles = gitStagedDiffCache[key] ?? (gitStagedMode ? review.diffFiles : [])
        let unstagedFiles = gitUnstagedDiffCache[key] ?? (!gitStagedMode ? review.diffFiles : [])

        func syntheticEntry(for entry: FfiGitFileEntry) -> FfiDiffFile {
            let label = entry.untracked ? "Untracked file — stage or open in Files to preview" : "Changed file (\(entry.status))"
            return FfiDiffFile(
                path: entry.path,
                additions: entry.untracked ? 1 : 0,
                deletions: 0,
                lines: [
                    FfiDiffLine(
                        kind: .hunkHeader,
                        oldLine: nil,
                        newLine: nil,
                        content: label
                    )
                ]
            )
        }

        switch scope {
        case .staged:
            var seen = Set(stagedFiles.map(\.path))
            var merged = stagedFiles
            for entry in review.changedFiles where entry.staged && !seen.contains(entry.path) {
                seen.insert(entry.path)
                merged.append(syntheticEntry(for: entry))
            }
            return merged
        case .workingTree:
            var seen = Set(unstagedFiles.map(\.path))
            var merged = unstagedFiles
            for entry in review.changedFiles where (!entry.staged || entry.untracked) && !seen.contains(entry.path) {
                seen.insert(entry.path)
                merged.append(syntheticEntry(for: entry))
            }
            return merged
        case .all:
            var mergedByPath: [String: FfiDiffFile] = [:]
            var orderedPaths: [String] = []
            for file in unstagedFiles {
                mergedByPath[file.path] = file
                orderedPaths.append(file.path)
            }
            for file in stagedFiles {
                if let existing = mergedByPath[file.path] {
                    mergedByPath[file.path] = FfiDiffFile(
                        path: file.path,
                        additions: existing.additions + file.additions,
                        deletions: existing.deletions + file.deletions,
                        lines: existing.lines + file.lines
                    )
                } else {
                    mergedByPath[file.path] = file
                    orderedPaths.append(file.path)
                }
            }
            for entry in review.changedFiles where mergedByPath[entry.path] == nil {
                mergedByPath[entry.path] = syntheticEntry(for: entry)
                orderedPaths.append(entry.path)
            }
            let out = orderedPaths.compactMap { mergedByPath[$0] }
            if out.isEmpty, let sessionDiffs = agentStage?.sessionTurnDiffs, !sessionDiffs.isEmpty {
                return sessionDiffs
            }
            return out
        }
    }

    public func pullToRefreshGitDiff() async {
        hapticLight()
        if let hid = selectedHostId {
            let hostState = connectionState(forHostId: hid)
            if OrbitFormatters.shouldConnectHostOnRefresh(hostState) {
                if let core {
                    coreWriteQueue.async {
                        core.connectHost(hostId: hid)
                    }
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
                reloadHostDetail(hid)
                return
            }
            if let hostState, !OrbitFormatters.isHostOnline(hostState) {
                return
            }
        }
        refreshGitReview()
        try? await Task.sleep(nanoseconds: 250_000_000)
        if let hid = selectedHostId, let core {
            let cwd = activeCwd
            let isStaged = gitStagedMode
            coreReadQueue.async { [weak self] in
                let nextReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                Task { @MainActor [weak self] in
                    self?.applyGitReviewSnapshot(nextReview, stagedHint: isStaged)
                }
            }
        }
    }

    public func setGitStagedFilter(_ staged: Bool) {
        gitStagedMode = staged
        refreshGitReview()
        hapticLight()
    }

    public func refreshGitReview() {
        guard let hid = selectedHostId, let core else { return }
        isGitReviewStale = false
        let cwd = activeCwd
        let scope = gitReviewScope
        let stagedFlag = gitStagedMode
        coreReadQueue.async { [weak self] in
            core.fetchGitStatus(hostId: hid, cwd: cwd)
            if scope == .all {
                // Fetch staged diff first to populate staged cache, then unstaged so workingTree stays warm
                core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: true)
                let stagedReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: false)
                let unstagedReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                Task { @MainActor [weak self] in
                    guard let self, self.selectedHostId == hid, self.activeCwd == cwd else { return }
                    self.applyGitReviewSnapshot(stagedReview, stagedHint: true)
                    self.applyGitReviewSnapshot(unstagedReview, stagedHint: false)
                }
            } else {
                core.fetchGitDiff(hostId: hid, cwd: cwd, path: nil, staged: stagedFlag)
                let nextReview = core.gitReview(hostId: hid, cwd: cwd, path: nil)
                Task { @MainActor [weak self] in
                    guard let self, self.selectedHostId == hid, self.activeCwd == cwd else { return }
                    self.applyGitReviewSnapshot(nextReview, stagedHint: stagedFlag)
                }
            }
        }
    }

    public func quoteDiffLine(path: String, line: FfiDiffLine) {
        let lineNo = line.newLine ?? line.oldLine
        let snippetId = "\(path):\(lineNo ?? 0):\(line.content.hashValue)"
        guard !quotedDiffSnippets.contains(where: { $0.id == snippetId }) else {
            showToast(OrbitL10n.tr("Line already quoted"))
            return
        }
        let snippet = QuotedDiffSnippet(
            id: snippetId,
            path: path,
            lineNumber: lineNo,
            kind: line.kind,
            content: line.content
        )
        quotedDiffSnippets.append(snippet)
        hapticLight()
        showToast(OrbitL10n.fmt("Quoted %@ into composer", snippet.chipLabel))
    }

    // MARK: - Native PTY Terminal

    public func ensureTerminalReady(cols: UInt16, rows: UInt16) {
        guard let hid = selectedHostId, let core else { return }
        lastTerminalDimensions = (cols, rows)
        let targetCwd = activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = currentHostDetail
        coreWriteQueue.async { [weak self] in
            if let detail = detail, !detail.terminals.isEmpty {
                let matchedTid: String? = {
                    if !targetCwd.isEmpty && targetCwd != "~" {
                        if let activeTid = detail.activeTerminalId,
                           let activeTerm = detail.terminals.first(where: { $0.terminalId == activeTid }),
                           OrbitPathLogic.areCanonicalPathsEqual(activeTerm.cwd, targetCwd) {
                            return activeTid
                        }
                        return detail.terminals.first(where: {
                            OrbitPathLogic.areCanonicalPathsEqual($0.cwd, targetCwd)
                        })?.terminalId
                    } else {
                        return detail.activeTerminalId ?? detail.terminals.first?.terminalId
                    }
                }()
                if let tid = matchedTid {
                    core.attachTerminal(hostId: hid, terminalId: tid, slot: 1)
                    core.resizeTerminal(hostId: hid, cols: cols, rows: rows)
                } else {
                    core.startTerminal(hostId: hid, cwd: targetCwd.isEmpty ? "~" : targetCwd, cols: cols, rows: rows)
                }
            } else {
                core.startTerminal(hostId: hid, cwd: targetCwd.isEmpty ? "~" : targetCwd, cols: cols, rows: rows)
            }
            guard let tid = core.hostDetail(hostId: hid)?.activeTerminalId else { return }
            let screen = core.terminalScreen(hostId: hid)
            let scrollback = core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid else { return }
                self.terminalState.setTerminalScreen(screen, terminalId: tid, hostId: hid, coreScrollback: scrollback)
            }
        }

        dispatchPendingLaunchPtyCommand()
    }

    func dispatchPendingLaunchPtyCommand(in slot: UInt8? = nil) {
        #if DEBUG
        if let cmd = pendingLaunchPtyCommand, !ptyLaunchCmdDispatched, let core {
            ptyLaunchCmdDispatched = true
            if let slot {
                sendTerminalBytes(Data((cmd + "\n").utf8), slot: slot)
                pendingLaunchPtyCommand = nil
                return
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard let self else { return }
                if let hid = self.selectedHostId {
                    self.reloadHostDetail(hid)
                    if let detail = self.currentHostDetail,
                       let targetTid = detail.activeTerminalId ?? detail.terminals.first?.terminalId {
                        self.coreWriteQueue.async {
                            core.attachTerminal(hostId: hid, terminalId: targetTid, slot: 1)
                        }
                    }
                }
                if (self.currentHostDetail?.terminals.isEmpty ?? true) && self.terminalScreen == nil {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if let hid = self.selectedHostId {
                        self.reloadHostDetail(hid)
                        if let detail = self.currentHostDetail,
                           let targetTid = detail.activeTerminalId ?? detail.terminals.first?.terminalId {
                            self.coreWriteQueue.async {
                                core.attachTerminal(hostId: hid, terminalId: targetTid, slot: 1)
                            }
                        }
                    }
                }
                self.sendTerminalKeys(cmd + "\n")
                self.pendingLaunchPtyCommand = nil
            }
        }
        #endif
    }

    public func startNewTerminal() {
        guard let hid = selectedHostId, let core else { return }
        let dims = lastTerminalDimensions
        let cwd = activeCwd
        coreWriteQueue.async { [weak self] in
            core.startTerminal(hostId: hid, cwd: cwd, cols: dims.cols, rows: dims.rows)
            let tid = core.hostDetail(hostId: hid)?.activeTerminalId
            let nextScreen = tid == nil ? nil : core.terminalScreen(hostId: hid)
            let scrollback = tid == nil ? [] : core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid else { return }
                self.reloadHostDetail(hid)
                self.terminalState.setTerminalScreen(nextScreen, terminalId: tid, hostId: hid, coreScrollback: scrollback)
            }
        }
        hapticLight()
    }

    public func attachTerminal(_ terminalId: String) {
        guard let hid = selectedHostId, let core else { return }
        let dims = lastTerminalDimensions
        coreWriteQueue.async { [weak self] in
            core.attachTerminal(hostId: hid, terminalId: terminalId, slot: 1)
            core.resizeTerminal(hostId: hid, cols: dims.cols, rows: dims.rows)
            let nextScreen = core.terminalScreen(hostId: hid)
            let scrollback = core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid else { return }
                self.reloadHostDetail(hid)
                self.terminalState.setTerminalScreen(nextScreen, terminalId: terminalId, hostId: hid, coreScrollback: scrollback)
            }
        }
        hapticLight()
    }

    public func killTerminal(_ terminalId: String) {
        guard let hid = selectedHostId, let core else { return }
        let activeTid = currentHostDetail?.activeTerminalId ?? currentHostDetail?.terminals.first?.terminalId
        terminalState.clearScrollback(for: terminalId, hostId: hid)
        if activeTid == terminalId {
            terminalState.setTerminalScreen(nil, terminalId: nil)
        }
        let nextLiveId = currentHostDetail?.terminals.first(where: { $0.terminalId != terminalId })?.terminalId
        let dims = lastTerminalDimensions
        coreWriteQueue.async { [weak self] in
            core.killTerminal(hostId: hid, terminalId: terminalId)
            if let nextLiveId {
                core.attachTerminal(hostId: hid, terminalId: nextLiveId, slot: 1)
                core.resizeTerminal(hostId: hid, cols: dims.cols, rows: dims.rows)
            }
            let nextScreen = nextLiveId != nil ? core.terminalScreen(hostId: hid) : nil
            let scrollback = nextLiveId != nil ? core.terminalScrollback(hostId: hid) : []
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid else { return }
                self.reloadHostDetail(hid)
                self.terminalState.setTerminalScreen(nextScreen, terminalId: nextLiveId, hostId: hid, coreScrollback: scrollback)
            }
        }
        hapticMedium()
    }

    public func resizeTerminalIfNeeded(cols: UInt16, rows: UInt16) {
        let clampedCols = max(24, min(220, cols))
        let clampedRows = max(6, min(100, rows))
        guard clampedCols != lastTerminalDimensions.cols || clampedRows != lastTerminalDimensions.rows else {
            return
        }
        lastTerminalDimensions = (clampedCols, clampedRows)
        guard let hid = selectedHostId, let core else { return }
        coreWriteQueue.async { [weak self] in
            core.resizeTerminal(hostId: hid, cols: clampedCols, rows: clampedRows)
            guard let tid = core.hostDetail(hostId: hid)?.activeTerminalId else { return }
            let nextScreen = core.terminalScreen(hostId: hid)
            let scrollback = core.terminalScrollback(hostId: hid)
            Task { @MainActor [weak self] in
                guard let self, self.selectedHostId == hid else { return }
                self.terminalState.setTerminalScreen(nextScreen, terminalId: tid, hostId: hid, coreScrollback: scrollback)
            }
        }
    }

    public func sendTerminalKeys(_ keys: String) {
        guard let hid = selectedHostId, !keys.isEmpty, let core else { return }
        coreWriteQueue.async {
            core.sendTerminalKeys(hostId: hid, keys: keys)
        }
    }

    public func sendTerminalBytes(_ bytes: Data, slot: UInt8 = 1) {
        guard let hid = selectedHostId, !bytes.isEmpty, let core else { return }
        coreWriteQueue.async {
            core.sendTerminalBytes(hostId: hid, slot: slot, bytes: bytes)
        }
    }

    public func captureTerminalSnapshotText() -> String? {
        if let activeTid = currentHostDetail?.activeTerminalId ?? currentHostDetail?.terminals.first?.terminalId {
            let fullScrollback = terminalState.scrollbackLines(for: activeTid, hostId: selectedHostId)
            if !fullScrollback.isEmpty {
                let text = fullScrollback.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { return text }
            }
        }
        guard let screen = terminalScreen, !screen.rowsData.isEmpty else { return nil }
        let lines = screen.rowsData.map { row in
            row.spans.map(\.text).joined().replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        }
        let nonEmpty = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return nonEmpty.isEmpty ? nil : nonEmpty
    }

    @discardableResult
    public func copyTerminalOutput() -> Bool {
        guard let snapshot = captureTerminalSnapshotText(), !snapshot.isEmpty else {
            hapticWarning()
            showToast(OrbitL10n.tr("Terminal output is empty"))
            return false
        }
        UIPasteboard.general.string = snapshot
        refreshPasteboardAvailability()
        hapticLight()
        showToast(OrbitL10n.tr("Copied terminal output"))
        return true
    }

    public func quoteTerminalOutputToComposer() {
        let rawSnapshot = captureTerminalSnapshotText() ?? ""
        let nonEmptyLines = rawSnapshot
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let tailLines = Array(nonEmptyLines.suffix(35))
        let content = tailLines.isEmpty
            ? "Inspect active terminal output."
            : tailLines.joined(separator: "\n")

        attachedContexts.removeAll { item in
            if case .terminalOutput = item { return true }
            return false
        }
        attachedContexts.append(.terminalOutput(label: "@terminal", content: content))
        hapticLight()
        showToast(OrbitL10n.tr("Attached @terminal to composer"))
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

    public func resetLocalVaultAndReinitialize() {
        guard isCoreReady, !isResettingLocalVault else { return }
        isResettingLocalVault = true
        isCoreReady = false
        if composerState.isAutocompleteActive { composerState.isAutocompleteActive = false }
        listenerBridge = nil
        core = nil
        for host in hosts { purgeHostCaches(host.hostId) }
        hosts = []
        selectedHostId = nil
        selectedAgentId = nil
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        sidebarView = nil
        projectReorderRollback = nil
        projectReorderGeneration &+= 1
        currentHostDetail = nil
        hostDetailsByHostId = [:]
        activeScheduleCountsByHostId = [:]
        sidebarAppliedQuery = ""
        scheduleSidebarProjection()
        let readQueue = coreReadQueue
        let stageQueue = stageReadQueue
        let sidebarQueue = sidebarReadQueue
        let draftQueue = draftPersistQueue
        let sqliteDraftQueue = localComposerDraftIOQueue
        coreWriteQueue.async { [weak self] in
            readQueue.sync {}
            stageQueue.sync {}
            sidebarQueue.sync {}
            draftQueue.sync {}
            sqliteDraftQueue.sync {}
            let result = Result { try Self.reinitializeLocalVault() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isResettingLocalVault = false
                self.isCoreReady = true
                switch result {
                case let .success((instance, source)):
                    self.masterKeySource = source
                    self.core = instance
                    OrbitPromptImageCache.shared.activeHostId = self.selectedHostId ?? ""
                    OrbitPromptImageCache.shared.configureMediaUrlResolver { [weak core = instance] hostId, cwd, path in
                        guard let core else { return nil }
                        guard let resolved = try? core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: path),
                              let url = URL(string: resolved.url) else {
                            return nil
                        }
                        return url
                    }
                    OrbitPromptImageCache.shared.configureFallbackFileReader { [weak self] hostId, cwd, path in
                        guard let store = self else { return nil }
                        let outcome = await store.readWorkspaceFileChunk(hostId: hostId, cwd: cwd, path: path)
                        return outcome.value
                    }
                    let bridge = WeakMobileListenerBridge(owner: self)
                    self.listenerBridge = bridge
                    self.coreWriteQueue.async { instance.subscribeThrottled(listener: bridge, intervalMs: 40) }
                    self.lastError = nil
                    self.reloadFleet()
                    self.refreshSidebar()
                    self.showToast(OrbitL10n.tr("Reset Local Store"))
                case let .failure(error):
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
            }
        }
    }

    private nonisolated static func reinitializeLocalVault() throws -> (OrbitMobileCore, OrbitKeychain.MasterKeySource) {
        let files = FileManager.default
        guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        let orbitDirectory = support.appendingPathComponent("Orbit", isDirectory: true)
        if files.fileExists(atPath: orbitDirectory.path) {
            for url in try files.contentsOfDirectory(at: orbitDirectory, includingPropertiesForKeys: nil)
                where url.lastPathComponent.hasPrefix("orbit_ios_") || url.lastPathComponent == ".orbit_master_key.bin" {
                try files.removeItem(at: url)
            }
        }
        let dbURL = try OrbitStorageProtection.prepareProtectedDatabaseURL(in: support)
        let key = try OrbitKeychain.shared.loadOrCreateMasterKey(fallbackDirectory: dbURL.deletingLastPathComponent())
        let instance = try OrbitMobileCore.newWithMasterKey(dbPath: dbURL.path, masterKeyBytes: key.key)
        return (instance, key.source)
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
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.16.3"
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
