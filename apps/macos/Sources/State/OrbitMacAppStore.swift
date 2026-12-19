import AppKit
import Foundation
import Observation

/// Scoped composer attachment (dropped workspace file or staged clipboard image).
public struct OrbitMacComposerAttachment: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    /// Canonical path (staged host attachment path or dropped local path) sent in prompt context.
    public let referencePath: String
    public let isImage: Bool

    public init(id: String = UUID().uuidString, displayName: String, referencePath: String, isImage: Bool) {
        self.id = id
        self.displayName = displayName
        self.referencePath = referencePath
        self.isImage = isImage
    }
}

/// Root `@MainActor @Observable` orchestrator for the native macOS client.
///
/// Composes the shared `OrbitAppleKit` domain stores (`OrbitFleetStore`, `OrbitStageStorePool`,
/// `OrbitComposerDomainStore`, `OrbitSidePanelScopeStore`) directly over `OrbitDesktopCoreSession`,
/// `OrbitCoreEventBridge`, and `OrbitCoreExecutor` — zero legacy monolithic god-store!
@MainActor
@Observable
public final class OrbitMacAppStore {
    public enum BootState: Equatable, Sendable {
        case idle
        case booting
        case ready
        case failed(String)
    }

    public enum WorkspacePanel: Equatable, Sendable {
        case conversation
        case automations
        case personalAgentOverview
    }

    public static let didRequestClearComposerThumbnailCacheNotification = Notification.Name(
        "OrbitMacDidRequestClearComposerThumbnailCache"
    )

    public let fleet = OrbitFleetStore()
    public let stagePool = OrbitStageStorePool(maxActiveStores: 16, defaultTurnLimit: 40)
    public let composer = OrbitComposerDomainStore()
    public let sidePanel = OrbitSidePanelScopeStore()
    public let updater = OrbitMacUpdaterController()
    public let ui = OrbitMacUIState()
    public let workbench = OrbitMacWorkbenchDomainStore()
    public let notifications = OrbitMacNotificationState()
    public let shortcuts = OrbitMacShortcutStore()
    public let sidebarPrefs = OrbitMacSidebarExtraPrefs()

    public private(set) var activeStageStore: OrbitStageStore?
    public private(set) var sidebarScrollToSelectedNonce: UInt64 = 0
    public private(set) var activeRepoIsGit: Bool = false
    public private(set) var isActiveSessionPersonalRouter: Bool = false
    public private(set) var activeAgentBusy: Bool = false
    public private(set) var cachedTotalArchivedCount: Int = 0
    public private(set) var cachedOrganizeStatusByProjectKey: [String: FfiWorkspaceOrganizeStatus] = [:]
    public private(set) var cachedHiddenOverviewIndicatorTone: OrbitOverviewIndicatorTone = .none
    public private(set) var bootState: BootState = .idle
    public internal(set) var localDaemonSyncResult: FfiLocalDaemonSyncResult?
    public private(set) var activeDbURL: URL?
    public private(set) var masterKeySource: OrbitKeychain.MasterKeySource?
    public private(set) var isUsingIsolatedDevDatabase: Bool = false
    public private(set) var isDraftNewSession: Bool = false
    public private(set) var workspacePanel: WorkspacePanel = .conversation
    public internal(set) var personalAgentBriefing: FfiPersonalAgentBriefing?
    public var collapsedProjectIds: Set<String> = []
    public var expandedMoreProjectIds: Set<String> = []
    public var collapsedWorkspaceIds: Set<String> = []
    public var isOverviewPopoverOpen: Bool = false
    public var stageCanDockOverview: Bool = true
    public var remoteFolderPickerHostId: String?
    public var requestedSettingsSection: OrbitMacSettingsSection?
    public var stageScrollToBottomNonce: UInt64 = 0
    public internal(set) var activeGitReview: FfiGitReview?
    public var activeGitStashes: [GitStashEntry] = []
    public var activeGitConflicts: [GitConflictFile] = []
    private var _fallbackActiveTerminalId: String?
    public var activeTerminalId: String? {
        get {
            if let hostId = activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId,
               !hostId.isEmpty {
                return ui.activeTerminalIdByHost[hostId]
            }
            return _fallbackActiveTerminalId
        }
        set {
            _fallbackActiveTerminalId = newValue
            if let hostId = activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId,
               !hostId.isEmpty {
                if let newValue, !newValue.isEmpty {
                    ui.activeTerminalIdByHost[hostId] = newValue
                } else {
                    ui.activeTerminalIdByHost.removeValue(forKey: hostId)
                }
            }
        }
    }
    public var activeWorkspaceBoard: FfiWorkspaceBoardSnapshot?
    public var activeWorkspaceScripts: [FfiWorkspaceScriptInfo] = []
    public var activeArtifacts: [FfiArtifactSummary] = []
    public var activeArtifactDetail: FfiArtifactDetail?
    public var sideQuestionMessages: [OrbitSideQuestionMessage] = []
    public var isSideQuestionStreaming: Bool = false
    public var activeSideQuestionRequestId: String?
    public var sshHosts: [FfiSshHostItem] = []
    public var cloudSyncStatus: FfiCloudSyncStatus?

    // Multi-host Settings stores with backwards-compatible active computed projections
    public var installedPluginsByHost: [String: [FfiInstalledPlugin]] = [:]
    public var sandboxPolicyByHost: [String: FfiSandboxPolicy] = [:]
    public var taskRoutingPolicyJsonByHost: [String: String] = [:]
    public var voiceConfigJsonByHost: [String: String] = [:]
    public var cliHarnessesJsonByHost: [String: String] = [:]
    private var _fallbackInstalledPlugins: [FfiInstalledPlugin] = []
    private var _fallbackSandboxPolicy: FfiSandboxPolicy?
    private var _fallbackTaskRoutingPolicyJson: String = ""
    private var _fallbackVoiceConfigJson: String = ""
    private var _fallbackCliHarnessesJson: String = ""

    public var installedPlugins: [FfiInstalledPlugin] {
        get {
            guard let hid = effectiveSettingsHostId else { return _fallbackInstalledPlugins }
            return installedPluginsByHost[hid] ?? []
        }
        set {
            _fallbackInstalledPlugins = newValue
            if let hid = effectiveSettingsHostId {
                installedPluginsByHost[hid] = newValue
            }
        }
    }

    public var activeSandboxPolicy: FfiSandboxPolicy? {
        get {
            guard let hid = effectiveSettingsHostId else { return _fallbackSandboxPolicy }
            return sandboxPolicyByHost[hid]
        }
        set {
            _fallbackSandboxPolicy = newValue
            if let hid = effectiveSettingsHostId {
                if let newValue {
                    sandboxPolicyByHost[hid] = newValue
                } else {
                    sandboxPolicyByHost.removeValue(forKey: hid)
                }
            }
        }
    }

    public var taskRoutingPolicyJson: String {
        get {
            guard let hid = effectiveSettingsHostId else { return _fallbackTaskRoutingPolicyJson }
            return taskRoutingPolicyJsonByHost[hid] ?? ""
        }
        set {
            _fallbackTaskRoutingPolicyJson = newValue
            if let hid = effectiveSettingsHostId {
                taskRoutingPolicyJsonByHost[hid] = newValue
            }
        }
    }

    public var voiceConfigJson: String {
        get {
            guard let hid = effectiveSettingsHostId else { return _fallbackVoiceConfigJson }
            return voiceConfigJsonByHost[hid] ?? ""
        }
        set {
            _fallbackVoiceConfigJson = newValue
            if let hid = effectiveSettingsHostId {
                voiceConfigJsonByHost[hid] = newValue
            }
        }
    }

    public var cliHarnessesJson: String {
        get {
            guard let hid = effectiveSettingsHostId else { return _fallbackCliHarnessesJson }
            return cliHarnessesJsonByHost[hid] ?? ""
        }
        set {
            _fallbackCliHarnessesJson = newValue
            if let hid = effectiveSettingsHostId {
                cliHarnessesJsonByHost[hid] = newValue
            }
        }
    }

    public internal(set) var activeWorkspaceFiles: [String] = []
    public internal(set) var workspaceFilesVersion: UInt64 = 0
    public private(set) var slashCommands: [FfiSlashCommand] = []
    public private(set) var slashCommandsVersion: UInt64 = 0
    public private(set) var activeFilePreview: FfiWorkspaceFile?
    public private(set) var activeFilePreviewPath: String?
    public private(set) var toastBanner: String?
    public internal(set) var lastActionError: String?
    public internal(set) var attachmentsByDraftKey: [String: [OrbitMacComposerAttachment]] = [:]
    public private(set) var inFlightSubmitKeys: Set<String> = []

    @ObservationIgnored
    public weak var windowPreferences: OrbitMacWindowPreferences?
    @ObservationIgnored
    public var onPresentMediaPreview: ((OrbitMacMediaPreviewItem) -> Void)?
    @ObservationIgnored
    public var onNewPendingApproval: ((String, String, String, String, String) -> Void)?
    @ObservationIgnored
    public var onNotificationEvent: ((OrbitMacNotificationPayload) -> Void)?
    @ObservationIgnored
    public var onOpenSettingsRequested: ((OrbitMacSettingsSection) -> Void)?
    @ObservationIgnored
    public var onClearThumbnailCaches: (() -> Void)?
    @ObservationIgnored
    var notifiedApprovalRequestIds: Set<String> = []
    @ObservationIgnored
    var notifiedApprovalOrder: [String] = []
    @ObservationIgnored
    var lastCheckedApprovalSeqByScope: [String: UInt64] = [:]
    @ObservationIgnored
    var approvalNotificationTask: Task<Void, Never>?
    @ObservationIgnored
    var approvalNotificationGeneration: UInt64 = 0
    @ObservationIgnored
    var pendingApprovalNotificationRescan: Bool = false
    @ObservationIgnored
    var sessionGeneration: UInt64 = 0
    @ObservationIgnored
    var uiPreferencesMutationGeneration: UInt64 = 0
    @ObservationIgnored
    var inFlightUiPreferenceWrites: Int = 0
    @ObservationIgnored
    var pendingSidebarRefreshAfterUiPrefsWrite: Bool = false
    @ObservationIgnored
    var pendingUiPreferencesHydrationAfterWrite: Bool = false
    @ObservationIgnored
    var lastHydratedUiDefaultSessionMode: String? = nil
    @ObservationIgnored
    var lastHydratedUiDefaultProvider: String? = nil
    @ObservationIgnored
    var lastHydratedUiModelByProvider: [String: String] = [:]
    @ObservationIgnored
    var lastHydratedUiEffortByProvider: [String: String] = [:]
    @ObservationIgnored
    var lastHydratedUiFastModeByProvider: [String: Bool] = [:]
    @ObservationIgnored
    var uiPreferencesWriteTailTask: Task<Void, Never>?
    @ObservationIgnored
    var settingsRefreshGeneration: UInt64 = 0
    @ObservationIgnored
    var composerDraftSyncTaskByWireKey: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var composerDraftSyncGenerationByWireKey: [String: UInt64] = [:]
    @ObservationIgnored
    var composerDraftSyncPendingImmediateByWireKey: [String: Bool] = [:]
    @ObservationIgnored
    var sideQuestionDeltaPendingById: [String: String] = [:]
    @ObservationIgnored
    var sideQuestionFlushTask: Task<Void, Never>?
    @ObservationIgnored
    var sideQuestionFlushToken: UInt64 = 0
    @ObservationIgnored
    var sideQuestionAskGeneration: UInt64 = 0
    @ObservationIgnored
    var workspaceFilesLoadedKey: String? = nil
    @ObservationIgnored
    var workspaceFilesLoadingKey: String? = nil
    @ObservationIgnored
    private var inFlightFilePreviewTasksByKey: [String: Task<FfiWorkspaceFile?, Never>] = [:]
    @ObservationIgnored
    private var hasCompletedInitialBootstrap: Bool = false
    @ObservationIgnored
    private var invalidationDrainToken: UInt64 = 0
    @ObservationIgnored
    private var timelineDrainToken: UInt64 = 0
    @ObservationIgnored
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    public var draftProvider: FfiProviderKind = .claudeCode
    public var draftAcpAgentId: String? = nil
    public var draftModel: String? = nil
    public var draftEffort: FfiReasoningEffort? = nil
    public var draftFastMode: Bool = false
    public var draftMode: FfiSessionMode = .acceptEdits
    public var draftCwd: String = "~"
    public var draftModelsByProvider: [FfiProviderKind: String] = [:]
    public var draftEffortsByProvider: [FfiProviderKind: FfiReasoningEffort] = [:]
    public var draftFastModeByProvider: [FfiProviderKind: Bool] = [:]

    @ObservationIgnored
    var isApplyingRemoteComposerDraft: Bool = false
    @ObservationIgnored
    var hasHydratedLiveDraftConfig: Bool = false
    @ObservationIgnored
    var remoteDraftSequence: UInt64 = 0
    @ObservationIgnored
    var remoteDraftSnapshotSeqByHost: [String: UInt64] = [:]
    @ObservationIgnored
    var remoteDraftScopeSeqByKey: [String: UInt64] = [:]
    @ObservationIgnored
    var remoteSyncedComposerScopesByHost: [String: Set<String>] = [:]
    @ObservationIgnored
    var locallyEditedComposerWireScopes: Set<String> = []
    @ObservationIgnored
    var locallyEditedComposerWireScopeOrder: [String] = []
    @ObservationIgnored
    var onlineDraftSyncHostIds: Set<String> = []

    @ObservationIgnored
    var session: OrbitDesktopCoreSession?
    @ObservationIgnored
    private var eventBridge: OrbitCoreEventBridge?
    @ObservationIgnored
    private var pendingInvalidationBatch = OrbitCoreInvalidationBatch()
    @ObservationIgnored
    private var invalidationDrainTask: Task<Void, Never>?
    @ObservationIgnored
    private var pendingTimelineInvalidations: [OrbitCoreInvalidationBatch.TimelineKey: UInt64] = [:]
    @ObservationIgnored
    private var timelineDrainTask: Task<Void, Never>?
    @ObservationIgnored
    private var lastObservedActiveStagePermissionCount: Int = 0
    @ObservationIgnored
    private var selectSessionTask: Task<Void, Never>?
    @ObservationIgnored
    private var sidebarSearchTask: Task<Void, Never>?
    @ObservationIgnored
    private var toastClearTask: Task<Void, Never>?
    private var toastRemainingDuration: TimeInterval = 3.5
    private var toastScheduledAt: Date?
    public private(set) var isToastHoverPaused: Bool = false
    @ObservationIgnored
    private var inspectorRefreshGeneration: UInt64 = 0
    @ObservationIgnored
    private var filePreviewGeneration: UInt64 = 0
    @ObservationIgnored
    private var briefingRefreshGeneration: UInt64 = 0
    @ObservationIgnored
    private var pendingDeepLinkURL: URL?

    public init() {}

    public var resolvedPersonalAgentRef: FfiBriefingAgentRef? {
        personalAgentBriefing?.personalAgent
    }

    public var personalAgentNeedsYouCount: Int {
        Int(personalAgentBriefing?.counts.needsYou ?? 0)
    }

    public var isPersonalAgentSelected: Bool {
        if workspacePanel == .personalAgentOverview {
            return true
        }
        guard workspacePanel == .conversation, !isDraftNewSession else {
            return false
        }
        if activeAgent?.isPersonalRouter == true {
            return true
        }
        if let ref = resolvedPersonalAgentRef {
            return fleet.selectedHostId == ref.hostId && fleet.selectedAgentId == ref.agentId
        }
        return false
    }

    public var activeScope: OrbitSessionScopeKey? {
        guard workspacePanel == .conversation, !isDraftNewSession else { return nil }
        return fleet.activeScope
    }

    /// Effective scope for the Right Inspector (`docs/design/side-panel.md` §2):
    /// returns the active conversation scope, OR `draft::hostId` while composing a new draft session
    /// so Launchpad, Files, Terminal, Review, and Browser work seamlessly before the first prompt.
    public var activeInspectorScope: OrbitSessionScopeKey? {
        if let scope = activeScope {
            return scope
        }
        guard workspacePanel == .conversation, isDraftNewSession else { return nil }
        guard let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId, !hostId.isEmpty else {
            return nil
        }
        return sidePanel.draftScopeKey(hostId: hostId)
    }

    /// Lightweight O(1) active-stage scalar sync used on the 32ms streaming timeline fast path
    /// (zero fleet-wide host/agent iterations, zero dictionary allocations).
    private func syncActiveStageScalarsOnly() {
        let nextBusy = isActiveAgentBusy
        if activeAgentBusy != nextBusy {
            activeAgentBusy = nextBusy
        }
        let nextAwaiting = isActiveAgentAwaitingDecision
        if composer.isAwaitingDecision != nextAwaiting {
            composer.isAwaitingDecision = nextAwaiting
        }
        let permCount = activeStageStore?.pendingPermissions.count ?? 0
        if permCount > lastObservedActiveStagePermissionCount {
            dispatchNewApprovalNotificationsIfNeeded()
        }
        lastObservedActiveStagePermissionCount = permCount
    }

    /// Synchronizes narrow derived scalar observables (`activeStageStore`, `activeRepoIsGit`,
    /// `isActiveSessionPersonalRouter`, `activeAgentBusy`, `composer.isAwaitingDecision`,
    /// `cachedTotalArchivedCount`, `cachedOrganizeStatusByProjectKey`, `cachedHiddenOverviewIndicatorTone`)
    /// only when values actually change, preventing coarse cross-surface `@Observable` invalidations.
    public func syncDerivedActiveState() {
        let nextStore: OrbitStageStore? = {
            guard let scope = activeScope else { return nil }
            return stagePool.existingStore(for: scope)
        }()
        if activeStageStore !== nextStore {
            activeStageStore = nextStore
        }
        let nextRepoIsGit = activeGitReview?.isGitRepo ?? false
        if activeRepoIsGit != nextRepoIsGit {
            activeRepoIsGit = nextRepoIsGit
        }
        let nextPersonal = isActiveConversationPersonalAgent
        if isActiveSessionPersonalRouter != nextPersonal {
            isActiveSessionPersonalRouter = nextPersonal
        }
        let nextBusy = isActiveAgentBusy
        if activeAgentBusy != nextBusy {
            activeAgentBusy = nextBusy
        }
        let nextAwaiting = isActiveAgentAwaitingDecision
        if composer.isAwaitingDecision != nextAwaiting {
            composer.isAwaitingDecision = nextAwaiting
        }
        let nextArchivedCount = OrbitMacSidebarPresentation.totalArchivedConversationCount(
            hostDetailsById: fleet.hostDetailsById
        )
        if cachedTotalArchivedCount != nextArchivedCount {
            cachedTotalArchivedCount = nextArchivedCount
        }
        var nextOrganizeByKey: [String: FfiWorkspaceOrganizeStatus] = [:]
        for (hostId, detail) in fleet.hostDetailsById where !detail.workspaceOrganizeStatus.isEmpty {
            for (rawRoot, status) in detail.workspaceOrganizeStatus {
                let effectiveRoot = status.projectRoot.isEmpty ? rawRoot : status.projectRoot
                let normRoot = OrbitProjectMatcher.normalizeProjectPath(effectiveRoot)
                nextOrganizeByKey["\(hostId)::\(normRoot)"] = status
                let normRaw = OrbitProjectMatcher.normalizeProjectPath(rawRoot)
                if normRaw != normRoot {
                    nextOrganizeByKey["\(hostId)::\(normRaw)"] = status
                }
            }
        }
        if cachedOrganizeStatusByProjectKey != nextOrganizeByKey {
            cachedOrganizeStatusByProjectKey = nextOrganizeByKey
        }
        let nextIndicatorTone = computeHiddenOverviewIndicatorTone()
        if cachedHiddenOverviewIndicatorTone != nextIndicatorTone {
            cachedHiddenOverviewIndicatorTone = nextIndicatorTone
        }
    }

    private func computeHiddenOverviewIndicatorTone() -> OrbitOverviewIndicatorTone {
        guard workspacePanel == .conversation,
              !isDraftNewSession,
              let scope = activeScope else {
            return .none
        }
        let hostDetail = fleet.hostDetailsById[scope.hostId]
        let insights = activeStageStore?.insights

        var hasRunningSubagent = false
        for (_, detail) in fleet.hostDetailsById {
            for agent in detail.agents where agent.archivedAtRfc3339 == nil && agent.parentAgentId == scope.agentId {
                if let parentHost = agent.parentHostId, !parentHost.isEmpty, parentHost != scope.hostId {
                    continue
                }
                if agent.isAwaitingPermission {
                    return .approval
                }
                if agent.isForegroundRunning || agent.isRunning {
                    hasRunningSubagent = true
                }
            }
        }
        if hasRunningSubagent {
            return .running
        }
        if let insights {
            if insights.subagents.contains(where: { $0.status == .running })
                || insights.backgroundTasks.contains(where: { $0.status == .running }) {
                return .running
            }
        }
        if OrbitMacStageOverviewLogic.activeGoal(for: scope.agentId, in: hostDetail) != nil
            || !OrbitMacStageOverviewLogic.armedTimers(for: scope.agentId, in: hostDetail).isEmpty {
            return .goal
        }
        return .none
    }

    public var activeAttachments: [OrbitMacComposerAttachment] {
        attachmentsByDraftKey[composer.activeDraftKey] ?? []
    }

    public var activeAgent: FfiAgentCard? {
        guard workspacePanel == .conversation, !isDraftNewSession, let activeAgentId = fleet.selectedAgentId else { return nil }
        let stageCard: FfiAgentCard? = {
            guard let card = activeStageStore?.agentCard, card.agentId == activeAgentId else { return nil }
            return card
        }()
        let hostCard = fleet.activeHostDetail?.agents.first(where: { $0.agentId == activeAgentId })
        // Prefer `hostCard` whenever its `latestSeq` is caught up (`>=`) so peer-device config
        // mutations (`model`, `effort`, `fastMode`, `mode`, `queuedPrompts`) delivered via `HostChanged`
        // reflect immediately, while falling back to `stageCard` when `TimelineChanged` leads `HostChanged`.
        // (`OrbitFleetStore` already filters pure streaming `latestSeq`/`updatedAtRfc3339` bumps.)
        if let hostCard {
            if let stageCard, stageCard.latestSeq > hostCard.latestSeq {
                return stageCard
            }
            return hostCard
        }
        return stageCard
    }

    public var activeCwd: String {
        if let cwd = activeAgent?.cwd, !cwd.isEmpty {
            return cwd
        }
        if let cwd = fleet.activeCwd, !cwd.isEmpty {
            return cwd
        }
        return draftCwd
    }

    public var activeBranch: String? {
        guard workspacePanel == .conversation else { return nil }
        if let review = activeGitReview, let branch = review.branch, !branch.isEmpty {
            return branch
        }
        return activeAgent?.worktreeBranch
    }

    public var isActiveAgentBusy: Bool {
        guard let agent = activeAgent else { return false }
        return agent.isForegroundRunning
    }

    public var isActiveAgentAwaitingDecision: Bool {
        guard let stageStore = activeStageStore, stageStore.hasLoadedStage else {
            return activeAgent?.isAwaitingPermission ?? false
        }
        return !stageStore.pendingPermissions.isEmpty
            || !stageStore.pendingQuestions.isEmpty
            || stageStore.pendingPlanApproval != nil
    }

    // MARK: - Composer Model, Thinking Effort, Fast Mode & Permission Mode State

    public var activeComposerHostId: String? {
        fleet.selectedHostId ?? fleet.hosts.first?.hostId
    }

    /// Whether the specified host is the local Mac daemon. Fails closed (`false`)
    /// when unknown so remote host paths are never read off the local Mac filesystem.
    public func isHostLocal(_ hostId: String) -> Bool {
        guard !hostId.isEmpty else { return false }
        if let card = fleet.hostDetailsById[hostId]?.host {
            return card.isLocal
        }
        if let card = fleet.hosts.first(where: { $0.hostId == hostId }) {
            return card.isLocal
        }
        return false
    }

    /// Whether the currently active host is the local Mac daemon. Fails closed (`false`)
    /// when unknown so remote host paths are never read off the local Mac filesystem.
    public var isActiveHostLocal: Bool {
        guard let hostId = activeComposerHostId else { return false }
        return isHostLocal(hostId)
    }

    public func providerCatalogs(forHostId hostId: String?) -> [FfiProviderCatalog] {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty else {
            return []
        }
        return fleet.hostDetailsById[hid]?.providerCatalogs ?? []
    }

    public var activeProviderCatalogs: [FfiProviderModelCatalog] {
        providerCatalogs(forHostId: activeComposerHostId)
    }

    public var effectiveComposerProvider: FfiProviderKind {
        activeAgent?.provider ?? draftProvider
    }

    public var activeProviderCatalog: FfiProviderModelCatalog? {
        activeProviderCatalogs.first(where: { $0.provider == effectiveComposerProvider })
    }

    public var effectiveComposerModelSpec: FfiProviderModelSpec? {
        let rawModel = activeAgent?.model ?? draftModel
        return OrbitMacComposerLogic.resolveActiveModelSpec(modelId: rawModel, catalog: activeProviderCatalog)
    }

    public var effectiveComposerModelId: String? {
        effectiveComposerModelSpec?.id
            ?? activeAgent?.model
            ?? draftModel
            ?? activeProviderCatalog?.configuredDefaultModel
    }

    public var effectiveComposerModelLabel: String {
        OrbitMacComposerLogic.displayModelLabel(
            modelId: activeAgent?.model ?? draftModel,
            spec: effectiveComposerModelSpec,
            provider: effectiveComposerProvider,
            providerLabel: activeAgent?.providerLabel
        )
    }

    public var effectiveComposerThinkingOptions: [FfiThinkingOptionSpec] {
        OrbitMacComposerLogic.thinkingOptions(
            for: effectiveComposerModelSpec,
            provider: effectiveComposerProvider
        )
    }

    public var effectiveComposerEffort: FfiReasoningEffort? {
        OrbitMacComposerLogic.resolveEffectiveEffort(
            spec: effectiveComposerModelSpec,
            provider: effectiveComposerProvider,
            desired: activeAgent?.effort ?? draftEffort,
            catalogDefault: activeProviderCatalog?.configuredDefaultEffort
        )
    }

    public var effectiveComposerSupportsFastMode: Bool {
        OrbitMacComposerLogic.modelSupportsFastMode(
            provider: effectiveComposerProvider,
            spec: effectiveComposerModelSpec
        )
    }

    public var effectiveComposerFastMode: Bool {
        effectiveComposerSupportsFastMode && (activeAgent?.fastMode ?? draftFastMode)
    }

    public var effectiveComposerMode: FfiSessionMode {
        OrbitMacComposerLogic.normalizePermissionMode(activeAgent?.mode ?? draftMode)
    }

    public var isActiveConversationPersonalAgent: Bool {
        guard workspacePanel == .conversation, !isDraftNewSession else { return false }
        if activeAgent?.isPersonalRouter == true {
            return true
        }
        return isPersonalAgentSelected
    }

    public func selectComposerProvider(_ provider: FfiProviderKind) {
        guard activeAgent == nil else { return }
        draftProvider = provider
        draftAcpAgentId = nil
        draftModel = draftModelsByProvider[provider]
        draftEffort = draftEffortsByProvider[provider]
        draftFastMode = draftFastModeByProvider[provider] ?? false
        hasHydratedLiveDraftConfig = true
        syncDraftConfigToPeersAndPreferences(providerChanged: true)
    }

    public func selectComposerModel(_ modelId: String) {
        let catalog = activeProviderCatalog
        let targetSpec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: modelId, catalog: catalog)
        let resolvedEffort = OrbitMacComposerLogic.resolveSupportedEffort(
            spec: targetSpec,
            desired: activeAgent?.effort ?? draftEffort,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        selectComposerModelAndEffort(
            provider: nil,
            modelId: modelId,
            effort: resolvedEffort,
            fastMode: nil
        )
    }

    /// Atomically applies `(provider?, modelId, effort, fastMode?)` — mirrors Tauri's unified
    /// `ComposerModelPicker` so direct Level-1 clicks commit that model's default effort and
    /// Level-2 clicks commit `(model, chosenEffort)` in a single RPC call.
    public func selectComposerModelAndEffort(
        provider explicitProvider: FfiProviderKind? = nil,
        modelId: String,
        effort: FfiReasoningEffort?,
        fastMode explicitFastMode: Bool? = nil
    ) {
        let effectiveProvider: FfiProviderKind = {
            if activeAgent == nil, let explicitProvider {
                return explicitProvider
            }
            return effectiveComposerProvider
        }()
        let catalog = activeProviderCatalogs.first(where: { $0.provider == effectiveProvider })
        let normalizedModelId: String? = modelId == "default" ? nil : modelId
        let targetSpec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: normalizedModelId, catalog: catalog)
        let resolvedEffort = OrbitMacComposerLogic.resolveSupportedEffort(
            spec: targetSpec,
            desired: effort,
            catalogDefault: catalog?.configuredDefaultEffort
        )
        let supportsFast = OrbitMacComposerLogic.modelSupportsFastMode(
            provider: effectiveProvider,
            spec: targetSpec
        )
        let resolvedFast: Bool? = {
            if !supportsFast { return false }
            if let explicitFastMode { return explicitFastMode }
            return activeAgent?.fastMode ?? draftFastMode
        }()

        if let scope = activeScope, let core = session?.core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setAgentConfigWithFastMode(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        model: normalizedModelId,
                        effort: resolvedEffort,
                        fastMode: resolvedFast
                    )
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
        } else {
            let providerChanged = explicitProvider != nil && explicitProvider != draftProvider
            if let explicitProvider {
                draftProvider = explicitProvider
            }
            let effectiveDraftProvider = draftProvider
            draftModel = normalizedModelId
            if let normalizedModelId {
                draftModelsByProvider[effectiveDraftProvider] = normalizedModelId
            } else {
                draftModelsByProvider.removeValue(forKey: effectiveDraftProvider)
            }
            draftEffort = resolvedEffort
            if let resolvedEffort {
                draftEffortsByProvider[effectiveDraftProvider] = resolvedEffort
            } else {
                draftEffortsByProvider.removeValue(forKey: effectiveDraftProvider)
            }
            let nextFast = supportsFast && (resolvedFast ?? false)
            draftFastMode = nextFast
            draftFastModeByProvider[effectiveDraftProvider] = nextFast
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(
                providerChanged: providerChanged,
                modelChanged: true,
                effortChanged: resolvedEffort != nil,
                fastModeChanged: explicitFastMode != nil || !supportsFast
            )
        }
    }

    public func selectComposerEffort(_ effort: FfiReasoningEffort) {
        if let scope = activeScope, let core = session?.core {
            let modelId = effectiveComposerModelId
            let fastMode: Bool? = effectiveComposerSupportsFastMode ? effectiveComposerFastMode : nil
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setAgentConfigWithFastMode(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        model: modelId,
                        effort: effort,
                        fastMode: fastMode
                    )
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
        } else {
            draftEffort = effort
            draftEffortsByProvider[draftProvider] = effort
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(effortChanged: true)
        }
    }

    public func setComposerFastMode(_ enabled: Bool) {
        guard effectiveComposerSupportsFastMode else { return }
        if let scope = activeScope, let core = session?.core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setAgentFastMode(hostId: scope.hostId, agentId: scope.agentId, fastMode: enabled)
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
        } else {
            draftFastMode = enabled
            draftFastModeByProvider[draftProvider] = enabled
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(fastModeChanged: true)
        }
    }

    public func selectComposerMode(_ mode: FfiSessionMode) {
        let normalized = OrbitMacComposerLogic.normalizePermissionMode(mode)
        if let scope = activeScope, let core = session?.core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setSessionMode(hostId: scope.hostId, agentId: scope.agentId, mode: normalized)
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
        } else {
            draftMode = normalized
            hasHydratedLiveDraftConfig = true
            syncDraftConfigToPeersAndPreferences(modeChanged: true)
        }
    }

    public func refreshComposerModels(forceRefresh: Bool = true) {
        guard let hostId = activeComposerHostId, let core = session?.core else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.refreshProviderModels(hostId: hostId, forceRefresh: forceRefresh)
            }
            guard let self, self.session != nil else { return }
            await self.fleet.refreshHostDetail(hostId: hostId, core: core)
        }
    }

    // MARK: - Bootstrap & Local Daemon Sync

    public func bootstrap() async {
        guard bootState == .idle || {
            if case .failed = bootState { return true }
            return false
        }() else { return }

        bootState = .booting
        lastActionError = nil

        let orbitHome = Self.resolveOrbitHomeDirectory()
        let productionDbURL = orbitHome.appendingPathComponent("macos-client.sqlite")
        let legacySeedURL = orbitHome.appendingPathComponent("desktop-client.sqlite")

        do {
            let opened = try await openCoreWithPolicy(
                productionDbURL: productionDbURL,
                legacySeedURL: legacySeedURL,
                orbitHome: orbitHome
            )
            self.session = opened.session
            self.activeDbURL = opened.session.dbURL
            self.masterKeySource = opened.session.masterKeySource
            self.isUsingIsolatedDevDatabase = opened.isIsolatedDev

            let bridge = OrbitCoreEventBridge { [weak self] batch in
                self?.enqueueInvalidationBatch(batch)
            }
            self.eventBridge = bridge

            let core = opened.session.core
            // Seed any unset local macOS preferences at timestamp `1` (strictly `only_if_unset`,
            // never overwriting newer synced values from daemon/Cloud Vault), then hydrate the
            // merged cross-device preferences BEFORE subscribing live events or connecting hosts.
            await seedLocalUiPreferencesIfUnset(core: core)
            _ = await hydrateSidebarUiPreferences(core: core)

            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.subscribeThrottled(listener: bridge, intervalMs: 32)
            }

            bootState = .ready
            installMemoryPressureMonitorIfNeeded()
            let bootGeneration = sessionGeneration

            let slashCommandsTask = Task { @MainActor () -> [FfiSlashCommand] in
                await OrbitCoreExecutor.shared.run(lane: .utility) {
                    core.slashCommands(platform: .desktop, query: nil)
                }
            }

            #if !DEBUG
            // Zero-config local daemon sync off main thread (never downgrades newer/dev daemons;
            // skipped in Debug builds so local developer daemons stay untouched). Awaited before
            // the single `connectAllHosts()` pass so Release builds never launch duplicate
            // concurrent `connectAllHosts` / `refreshFleetAndActiveStage` / `autoSelect` tasks.
            let desktop = opened.session.desktop
            let syncResult: FfiLocalDaemonSyncResult? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                let res = try? desktop.syncLocalDaemon(force: false)
                if let res, res.status != "skipped_dev" {
                    let hasLocalHost = core.fleetOverview().hosts.contains(where: \.isLocal)
                    if !hasLocalHost {
                        _ = try? desktop.pairLocalHost()
                    }
                }
                return res
            }
            guard self.session != nil, self.sessionGeneration == bootGeneration else {
                slashCommandsTask.cancel()
                return
            }
            self.localDaemonSyncResult = syncResult
            #endif

            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.connectAllHosts()
            }
            guard self.session != nil, self.sessionGeneration == bootGeneration else {
                slashCommandsTask.cancel()
                return
            }
            let loadedSlashCommands = await slashCommandsTask.value
            guard self.session != nil, self.sessionGeneration == bootGeneration else { return }
            if self.slashCommands != loadedSlashCommands {
                self.slashCommands = loadedSlashCommands
                self.slashCommandsVersion &+= 1
            }
            await refreshFleetAndActiveStage()
            guard self.session != nil, self.sessionGeneration == bootGeneration else { return }

            if let queuedLink = pendingDeepLinkURL {
                pendingDeepLinkURL = nil
                handleDeepLink(queuedLink)
            } else {
                autoSelectInitialSessionIfNeeded()
            }
            hasCompletedInitialBootstrap = true
        } catch {
            bootState = .failed(error.localizedDescription)
        }
    }

    private func openCoreWithPolicy(
        productionDbURL: URL,
        legacySeedURL: URL,
        orbitHome: URL
    ) async throws -> (session: OrbitDesktopCoreSession, isIsolatedDev: Bool) {
        let seedURL = FileManager.default.fileExists(atPath: legacySeedURL.path) ? legacySeedURL : nil
        do {
            let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                dbURL: productionDbURL,
                legacySeedURL: seedURL,
                keychain: OrbitKeychain(service: "dev.orbit.desktop.security", policy: .macOSDefault)
            )
            return (opened, false)
        } catch let OrbitDesktopBootstrapError.keychainFailure(detail) {
            if detail.contains("-34018") {
                #if DEBUG
                // Unsigned local debug builds lack a Developer ID provisioning profile (`-34018`).
                // Isolate to a segregated debug DB & macOS Login Keychain service so production
                // `macos-client.sqlite` and `desktop-client.sqlite` are NEVER mutated.
                let devDbURL = orbitHome.appendingPathComponent("macos-client-dev.sqlite")
                let devKeychain = OrbitKeychain(
                    service: "dev.orbit.desktop.beta.debug",
                    policy: OrbitKeychainPolicy(
                        useDataProtectionKeychain: false,
                        allowProtectedFileFallback: false
                    )
                )
                let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                    dbURL: devDbURL,
                    legacySeedURL: seedURL,
                    keychain: devKeychain
                )
                return (opened, true)
                #else
                // Dual-track Beta/Native releases (`dev.orbit.desktop.beta`) shipped without a
                // Developer ID provisioning profile fall back strictly to macOS Login Keychain
                // (never plaintext files on disk). GA (`dev.orbit.desktop`) stays fail-closed.
                if Bundle.main.bundleIdentifier == "dev.orbit.desktop.beta" {
                    let betaLoginKeychain = OrbitKeychain(
                        service: "dev.orbit.desktop.beta.security",
                        policy: OrbitKeychainPolicy(
                            useDataProtectionKeychain: false,
                            allowProtectedFileFallback: false
                        )
                    )
                    let opened = try await OrbitDesktopBootstrap.openDesktopCore(
                        dbURL: productionDbURL,
                        legacySeedURL: seedURL,
                        keychain: betaLoginKeychain
                    )
                    return (opened, false)
                }
                #endif
            }
            throw OrbitDesktopBootstrapError.keychainFailure(detail)
        }
    }

    private func installMemoryPressureMonitorIfNeeded() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    public func handleMemoryPressure() {
        stagePool.trimForMemoryPressure()
        OrbitStageMarkdownCache.clearAll()
        OrbitMacStageLogic.clearCaches()
        onClearThumbnailCaches?()
        NotificationCenter.default.post(
            name: Self.didRequestClearComposerThumbnailCacheNotification,
            object: self
        )
        let activeDraft = composer.activeDraftKey
        composerParity.trimForMemoryPressure(keepingDraftKey: activeDraft)
        workbench.trimForMemoryPressure(
            keepingHostId: activeComposerHostId,
            keepingCwd: activeCwd,
            keepingWorkspaceId: activeWorkspaceId
        )
        if attachmentsByDraftKey.count > 16 {
            attachmentsByDraftKey = attachmentsByDraftKey.filter { $0.key == activeDraft }
        }
        if remoteDraftScopeSeqByKey.count > 64 {
            remoteDraftScopeSeqByKey.removeAll()
        }
        if lastCheckedApprovalSeqByScope.count > 64 {
            lastCheckedApprovalSeqByScope.removeAll()
        }
        if composerDraftSyncGenerationByWireKey.count > 64 {
            let liveKeys = Set(composerDraftSyncTaskByWireKey.keys)
            composerDraftSyncGenerationByWireKey = composerDraftSyncGenerationByWireKey.filter { liveKeys.contains($0.key) }
            composerDraftSyncPendingImmediateByWireKey = composerDraftSyncPendingImmediateByWireKey.filter { liveKeys.contains($0.key) }
        }
    }

    public func shutdown() {
        sessionGeneration &+= 1
        hasCompletedInitialBootstrap = false
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        invalidationDrainToken &+= 1
        invalidationDrainTask?.cancel()
        invalidationDrainTask = nil
        pendingInvalidationBatch = OrbitCoreInvalidationBatch()
        timelineDrainToken &+= 1
        timelineDrainTask?.cancel()
        timelineDrainTask = nil
        pendingTimelineInvalidations.removeAll()
        lastObservedActiveStagePermissionCount = 0
        selectSessionTask?.cancel()
        selectSessionTask = nil
        sidebarSearchTask?.cancel()
        sidebarSearchTask = nil
        approvalNotificationGeneration &+= 1
        approvalNotificationTask?.cancel()
        approvalNotificationTask = nil
        pendingApprovalNotificationRescan = false
        uiPreferencesWriteTailTask?.cancel()
        uiPreferencesWriteTailTask = nil
        inFlightUiPreferenceWrites = 0
        pendingSidebarRefreshAfterUiPrefsWrite = false
        pendingUiPreferencesHydrationAfterWrite = false
        lastHydratedUiDefaultSessionMode = nil
        lastHydratedUiDefaultProvider = nil
        lastHydratedUiModelByProvider.removeAll()
        lastHydratedUiEffortByProvider.removeAll()
        lastHydratedUiFastModeByProvider.removeAll()
        sideQuestionFlushTask?.cancel()
        sideQuestionFlushTask = nil
        sideQuestionFlushToken &+= 1
        sideQuestionDeltaPendingById.removeAll()
        for (_, task) in composerDraftSyncTaskByWireKey {
            task.cancel()
        }
        composerDraftSyncTaskByWireKey.removeAll()
        composerDraftSyncGenerationByWireKey.removeAll()
        composerDraftSyncPendingImmediateByWireKey.removeAll()
        toastClearTask?.cancel()
        toastClearTask = nil
        eventBridge?.stop()
        eventBridge = nil
        OrbitTerminalSurfaceRegistry.shared.closeAll()
        OrbitMacBrowserSurfaceRegistry.shared.closeAll()
        workbench.resetAll()
        composerParity.resetAll()
        notifications.resetTrackingState()
        ui.resetTransientState()
        onClearThumbnailCaches?()
        NotificationCenter.default.post(
            name: Self.didRequestClearComposerThumbnailCacheNotification,
            object: self
        )
        sidePanel.persist()
        stagePool.resetAll()
        fleet.reset()
        composer.resetAll()
        OrbitStageMarkdownCache.clearAll()
        activeStageStore = nil
        _fallbackActiveTerminalId = nil
        activeGitReview = nil
        activeGitStashes.removeAll()
        activeGitConflicts.removeAll()
        activeWorkspaceBoard = nil
        activeWorkspaceScripts.removeAll()
        activeArtifacts.removeAll()
        activeArtifactDetail = nil
        installedPluginsByHost.removeAll()
        sandboxPolicyByHost.removeAll()
        taskRoutingPolicyJsonByHost.removeAll()
        voiceConfigJsonByHost.removeAll()
        cliHarnessesJsonByHost.removeAll()
        _fallbackInstalledPlugins.removeAll()
        _fallbackSandboxPolicy = nil
        _fallbackTaskRoutingPolicyJson = ""
        _fallbackVoiceConfigJson = ""
        _fallbackCliHarnessesJson = ""
        attachmentsByDraftKey.removeAll()
        remoteDraftSnapshotSeqByHost.removeAll()
        remoteDraftScopeSeqByKey.removeAll()
        remoteSyncedComposerScopesByHost.removeAll()
        locallyEditedComposerWireScopes.removeAll()
        locallyEditedComposerWireScopeOrder.removeAll()
        onlineDraftSyncHostIds.removeAll()
        lastCheckedApprovalSeqByScope.removeAll()
        notifiedApprovalRequestIds.removeAll()
        notifiedApprovalOrder.removeAll()
        workspaceFilesLoadedKey = nil
        workspaceFilesLoadingKey = nil
        for (_, task) in inFlightFilePreviewTasksByKey {
            task.cancel()
        }
        inFlightFilePreviewTasksByKey.removeAll()
        activeFilePreview = nil
        activeFilePreviewPath = nil
        if !activeWorkspaceFiles.isEmpty {
            activeWorkspaceFiles = []
            workspaceFilesVersion &+= 1
        }
        if !slashCommands.isEmpty {
            slashCommands = []
            slashCommandsVersion &+= 1
        }
        session = nil
        syncDerivedActiveState()
    }

    // MARK: - Fleet & Session Navigation

    public func refreshFleetAndActiveStage() async {
        guard let core = session?.core else { return }
        let selectedHostId = fleet.selectedHostId
        let capturedScope = activeScope
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await self.fleet.refreshOverview(core: core)
            }
            group.addTask { @MainActor in
                await self.fleet.refreshSidebar(core: core)
            }
            if let hid = selectedHostId {
                group.addTask { @MainActor in
                    await self.fleet.refreshHostDetail(hostId: hid, core: core)
                }
            }
            if let scope = capturedScope {
                group.addTask { @MainActor in
                    await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                        core.openAgentTimeline(hostId: scope.hostId, agentId: scope.agentId)
                    }
                    // Guard against session switch while awaiting `openAgentTimeline` so we never
                    // re-pin an already-backgrounded stage store.
                    guard self.activeScope == scope else { return }
                    let stageStore = self.stagePool.store(for: scope)
                    self.stagePool.pin(scope)
                    if self.activeStageStore !== stageStore {
                        self.activeStageStore = stageStore
                    }
                    await stageStore.refreshDelta(core: core)
                }
            }
        }
        if capturedScope == nil,
           isDraftNewSession,
           composer.activeDraftKey.isEmpty,
           let resolvedHost = fleet.selectedHostId ?? fleet.hosts.first?.hostId {
            let draftKey = OrbitComposerDomainStore.draftKey(hostId: resolvedHost, agentId: nil)
            await composer.switchScope(to: draftKey, core: core)
            hydrateComposerScopeStateAfterSwitch(forDraftKey: draftKey)
        }
        let remainingOnlineHostIds: [String] = {
            var seen = Set<String>()
            var ids: [String] = []
            for host in fleet.hosts {
                let isOnline = host.connectionState == .onlineDirect || host.connectionState == .onlineRelay
                guard isOnline,
                      !host.hostId.isEmpty,
                      host.hostId != selectedHostId,
                      seen.insert(host.hostId).inserted else {
                    continue
                }
                ids.append(host.hostId)
            }
            return ids
        }()
        await withTaskGroup(of: Void.self) { group in
            for hostId in remainingOnlineHostIds {
                group.addTask { @MainActor in
                    await self.fleet.refreshHostDetail(hostId: hostId, core: core, lane: .utility)
                }
            }
            group.addTask { @MainActor in
                await self.reconcileOnlineDraftSyncHosts(core: core)
            }
            group.addTask { @MainActor in
                await self.refreshPersonalAgentBriefing(openIfDiscovered: false)
            }
        }
        var touchedRefreshHostIds = Set(remainingOnlineHostIds)
        if let hid = selectedHostId, !hid.isEmpty {
            touchedRefreshHostIds.insert(hid)
        }
        for hid in touchedRefreshHostIds {
            await syncHostWorkbenchProjections(forHostId: hid, core: core)
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncDerivedActiveState()
    }

    /// Debounced (150ms) sidebar-only filter refresh so typing in the sidebar filter never
    /// triggers 4 FFI calls per keystroke.
    public func scheduleSidebarSearchRefresh() {
        sidebarSearchTask?.cancel()
        guard let core = session?.core else { return }
        sidebarSearchTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 150_000_000)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.session != nil else { return }
            await self.fleet.refreshSidebar(core: core)
        }
    }

    /// Ensures the containing project and curated workspace in `fleet.sidebar` are expanded so
    /// the selected conversation is visible in the sidebar, and bumps `sidebarScrollToSelectedNonce`
    /// so the sidebar `ScrollViewReader` scrolls the row into view.
    public func revealSessionInSidebar(
        hostId: String,
        agentId: String,
        persistExpansion: Bool = true
    ) {
        guard let sidebar = fleet.sidebar else { return }

        // If the conversation is already promoted into `Needs Attention` or `Pinned`, it is
        // visible at the top of the sidebar (and deduplicated out of project groups). Never
        // expand a collapsed project/workspace unnecessarily for promoted items.
        let isPromoted = sidebar.needsAttention.contains(where: {
            $0.hostId == hostId && $0.agent.agentId == agentId && $0.agent.archivedAtRfc3339 == nil
        }) || sidebar.pinnedConversations.contains(where: {
            $0.hostId == hostId && $0.agent.agentId == agentId && $0.agent.archivedAtRfc3339 == nil
        })
        if isPromoted {
            sidebarScrollToSelectedNonce &+= 1
            return
        }

        var projectIdsToExpand: [String: Bool] = [:]
        var workspaceIdsToExpand: [String: Bool] = [:]

        for project in sidebar.projects where project.hostId == hostId {
            var foundInProject = project.conversations.contains(where: { $0.agent.agentId == agentId })
                || project.unclassifiedConversations.contains(where: { $0.agent.agentId == agentId })
            for workspace in project.workspaces {
                if workspace.conversations.contains(where: { $0.agent.agentId == agentId }) {
                    foundInProject = true
                    if collapsedWorkspaceIds.contains(workspace.workspaceId) {
                        collapsedWorkspaceIds.remove(workspace.workspaceId)
                        workspaceIdsToExpand[workspace.workspaceId] = false
                    }
                }
            }
            if foundInProject {
                if collapsedProjectIds.contains(project.id) {
                    collapsedProjectIds.remove(project.id)
                    projectIdsToExpand[project.id] = false
                }
                break
            }
        }

        sidebarScrollToSelectedNonce &+= 1

        if persistExpansion,
           (!projectIdsToExpand.isEmpty || !workspaceIdsToExpand.isEmpty) {
            let patch = FfiClientUiPreferencesPatch(
                collapsedProjectIds: projectIdsToExpand.isEmpty ? nil : projectIdsToExpand,
                collapsedWorkspaceIds: workspaceIdsToExpand.isEmpty ? nil : workspaceIdsToExpand
            )
            enqueueUiPreferencesWrite(patch: patch, refreshSidebarAfter: false)
        }
    }

    func resolvedConversationCwd(hostId: String, agentId: String) -> String? {
        if let agent = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId }),
           !agent.cwd.isEmpty {
            return agent.cwd
        }
        if let sidebar = fleet.sidebar {
            if let item = sidebar.needsAttention.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.cwd.isEmpty {
                return item.agent.cwd
            }
            if let item = sidebar.pinnedConversations.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.cwd.isEmpty {
                return item.agent.cwd
            }
            for project in sidebar.projects where project.hostId == hostId {
                if let item = project.conversations.first(where: { $0.agent.agentId == agentId }),
                   !item.agent.cwd.isEmpty {
                    return item.agent.cwd
                }
                for ws in project.workspaces {
                    if let item = ws.conversations.first(where: { $0.agent.agentId == agentId }),
                       !item.agent.cwd.isEmpty {
                        return item.agent.cwd
                    }
                }
            }
        }
        return nil
    }

    func resolvedConversationWorkspaceId(hostId: String, agentId: String) -> String? {
        if let wsId = fleet.hostDetailsById[hostId]?.agents.first(where: { $0.agentId == agentId })?.workspaceId,
           !wsId.isEmpty {
            return wsId
        }
        if let sidebar = fleet.sidebar {
            if let item = sidebar.needsAttention.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.workspaceId.isEmpty {
                return item.agent.workspaceId
            }
            if let item = sidebar.pinnedConversations.first(where: { $0.hostId == hostId && $0.agent.agentId == agentId }),
               !item.agent.workspaceId.isEmpty {
                return item.agent.workspaceId
            }
            for project in sidebar.projects where project.hostId == hostId {
                for ws in project.workspaces {
                    if ws.conversations.contains(where: { $0.agent.agentId == agentId }), !ws.workspaceId.isEmpty {
                        return ws.workspaceId
                    }
                }
                if let item = project.conversations.first(where: { $0.agent.agentId == agentId }),
                   !item.agent.workspaceId.isEmpty {
                    return item.agent.workspaceId
                }
                if let item = project.unclassifiedConversations.first(where: { $0.agent.agentId == agentId }),
                   !item.agent.workspaceId.isEmpty {
                    return item.agent.workspaceId
                }
            }
        }
        return nil
    }

    public func selectSession(hostId: String, agentId: String) {
        let nextScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
        guard nextScope.isValid else { return }

        if let workspaceId = resolvedConversationWorkspaceId(hostId: hostId, agentId: agentId),
           !workspaceId.isEmpty {
            let wsKey = "\(hostId)::\(workspaceId)"
            if ui.lastSelectedAgentByWorkspace[wsKey] != agentId {
                ui.lastSelectedAgentByWorkspace[wsKey] = agentId
            }
        }

        // Idempotency guard (Bug 2): re-clicking the already-selected conversation must NOT wipe
        // git/files state, cancel hydration, re-subscribe timelines, or force a full stage reload.
        if workspacePanel == .conversation, !isDraftNewSession, activeScope == nextScope {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            revealSessionInSidebar(hostId: hostId, agentId: agentId, persistExpansion: false)
            if activeStageStore == nil {
                let reattached = stagePool.store(for: nextScope)
                stagePool.pin(nextScope)
                activeStageStore = reattached
            }
            if let existing = activeStageStore,
               !existing.isHydrating,
               (existing.stage == nil || existing.needsRefresh),
               let core = session?.core {
                Task { @MainActor [weak self] in
                    await existing.refreshDelta(core: core)
                    self?.syncDerivedActiveState()
                }
            }
            return
        }

        let prevScope = activeScope
        let prevHostId = fleet.selectedHostId
        let prevCwd = activeCwd
        let nextKnownCwd = resolvedConversationCwd(hostId: hostId, agentId: agentId)

        if workspacePanel != .conversation { workspacePanel = .conversation }
        if isDraftNewSession { isDraftNewSession = false }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        fleet.selectSession(hostId: hostId, agentId: agentId, cwd: nextKnownCwd)
        if let prevScope, prevScope != nextScope {
            stagePool.unpin(prevScope)
            if !stagePool.isPinned(prevScope) {
                stagePool.existingStoreUntracked(for: prevScope)?.invalidateScopeGeneration()
            }
        }
        let stageStore = stagePool.store(for: nextScope)
        stagePool.pin(nextScope)
        if activeStageStore !== stageStore {
            activeStageStore = stageStore
        }
        lastObservedActiveStagePermissionCount = stageStore.pendingPermissions.count
        sidePanel.setActiveScope(hostId: hostId, agentId: agentId)
        revealSessionInSidebar(hostId: hostId, agentId: agentId)

        let sameRepo = (prevHostId == hostId)
            && (nextKnownCwd != nil)
            && OrbitPathLogic.areCanonicalPathsEqual(prevCwd, nextKnownCwd ?? "")
        if !sameRepo {
            if activeGitReview != nil { activeGitReview = nil }
            if !activeWorkspaceFiles.isEmpty {
                activeWorkspaceFiles = []
                workspaceFilesVersion &+= 1
            }
            workspaceFilesLoadedKey = nil
            workspaceFilesLoadingKey = nil
        }
        if activeFilePreview != nil || activeFilePreviewPath != nil {
            clearFilePreview()
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncLegacySideQuestionMirrorForActiveScope()
        syncDerivedActiveState()

        selectSessionTask?.cancel()
        let targetDraftKey = OrbitComposerDomainStore.draftKey(hostId: hostId, agentId: agentId)
        guard let core = session?.core else {
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.composer.switchScope(to: targetDraftKey, core: nil)
                self.hydrateComposerScopeStateAfterSwitch(forDraftKey: targetDraftKey)
            }
            return
        }
        let shouldConnectHost = fleet.hosts.first(where: { $0.hostId == hostId })?.connectionState == .disconnected
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Run composer scope switch and `.userInteractive` timeline hydration concurrently so
            // slow `.utility` RPCs never head-of-line block Stage conversation switching.
            var timelineReady = false
            await withTaskGroup(of: Bool.self) { group in
                group.addTask { @MainActor in
                    await self.composer.switchScope(to: targetDraftKey, core: core)
                    guard !Task.isCancelled, self.activeScope == nextScope else { return false }
                    self.hydrateComposerScopeStateAfterSwitch(forDraftKey: targetDraftKey)
                    return false
                }
                group.addTask { @MainActor in
                    guard await OrbitCoreExecutor.shared.runCancellable(lane: .userInteractive, {
                        if shouldConnectHost {
                            core.connectHost(hostId: hostId)
                        }
                        core.openAgentTimeline(hostId: hostId, agentId: agentId)
                        return true
                    }) != nil else { return false }
                    guard !Task.isCancelled, self.activeScope == nextScope else { return false }
                    let targetStageStore = self.stagePool.store(for: nextScope)
                    await targetStageStore.refreshDelta(core: core)
                    return !Task.isCancelled && self.activeScope == nextScope
                }
                for await result in group {
                    if result { timelineReady = true }
                }
            }
            guard timelineReady, !Task.isCancelled, self.activeScope == nextScope else { return }
            self.syncDerivedActiveState()

            // Run secondary metadata pulls concurrently off `.userInteractive`.
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    await self.pullAndApplySingleSyncedComposerDraft(hostId: hostId, scopeKey: agentId, core: core)
                }
                group.addTask { @MainActor in
                    await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                }
                group.addTask { @MainActor in
                    _ = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
                        core.markAgentRead(hostId: hostId, agentId: agentId)
                        return true
                    }
                }
            }
            guard !Task.isCancelled, self.activeScope == nextScope else { return }
            await self.syncHostWorkbenchProjections(forHostId: hostId, core: core)
            self.syncActiveWorkbenchSingletonsFromCaches()
            if let workspaceId = self.resolvedConversationWorkspaceId(hostId: hostId, agentId: agentId),
               !workspaceId.isEmpty {
                let wsKey = "\(hostId)::\(workspaceId)"
                if self.ui.lastSelectedAgentByWorkspace[wsKey] != agentId {
                    self.ui.lastSelectedAgentByWorkspace[wsKey] = agentId
                }
            }
            self.syncDerivedActiveState()

            if self.sidePanel.isOpen && self.activeScope == nextScope {
                await self.refreshActiveInspectorContent()
            } else if self.activeScope == nextScope,
                      let normCwd = Self.validNonHomeCwd(self.activeCwd) {
                let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hostId, cwd: normCwd)
                let preferStaged = self.workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
                if let review: FfiGitReview = await OrbitCoreExecutor.shared.runCancellable(lane: .utility, {
                    let cached = core.gitReviewForMode(hostId: hostId, cwd: normCwd, path: nil, staged: preferStaged)
                    if cached.statusRevision == 0 {
                        core.fetchGitStatus(hostId: hostId, cwd: normCwd)
                    }
                    return cached
                }), !Task.isCancelled, self.activeScope == nextScope {
                    let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                        hostId: hostId,
                        cwd: normCwd,
                        staged: preferStaged
                    )
                    if self.workbench.gitReviewByModeKey[modeKey] != review {
                        self.workbench.gitReviewByModeKey[modeKey] = review
                    }
                    if self.workbench.gitReviewPhaseByKey[modeKey] != .loaded {
                        self.workbench.gitReviewPhaseByKey[modeKey] = .loaded
                    }
                    if self.activeGitReview != review {
                        self.activeGitReview = review
                    }
                    self.syncDerivedActiveState()
                }
            }
        }
    }

    /// Lazily loads workspace files for the active `(hostId, cwd)` when Files Explorer or
    /// `@` mention autocomplete actually needs them, avoiding 2,500-file fetches on every session click.
    public func ensureWorkspaceFilesLoaded(force: Bool = false) {
        let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        requestWorkspaceFiles(hostId: hostId, cwd: activeCwd, force: force)
    }

    public func selectHost(_ hostId: String) {
        if let prevScope = activeScope {
            stagePool.unpin(prevScope)
        }
        selectSessionTask?.cancel()
        fleet.selectSession(hostId: hostId, agentId: nil)
        activeStageStore = nil
        syncLegacySideQuestionMirrorForActiveScope()
        syncDerivedActiveState()
        guard let core = session?.core else { return }
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self, self.session != nil else { return }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                }
                group.addTask { @MainActor in
                    await self.fleet.refreshSidebar(core: core)
                }
            }
            self.syncDerivedActiveState()
        }
    }

    public func startNewSessionDraft(hostId: String? = nil, cwd: String? = nil) {
        let resolvedHost = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let resolvedCwd = (cwd?.isEmpty == false) ? cwd! : draftCwd
        if workspacePanel == .conversation,
           isDraftNewSession,
           fleet.selectedHostId == resolvedHost,
           draftCwd == resolvedCwd {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            return
        }

        selectSessionTask?.cancel()
        if let prevScope = activeScope {
            stagePool.unpin(prevScope)
        }
        if workspacePanel != .conversation { workspacePanel = .conversation }
        if !isDraftNewSession { isDraftNewSession = true }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        if let cwd, !cwd.isEmpty, draftCwd != cwd {
            draftCwd = cwd
        }
        fleet.selectSession(hostId: resolvedHost, agentId: nil, cwd: draftCwd)
        activeStageStore = nil
        if let resolvedHost, !resolvedHost.isEmpty {
            let draftScope = sidePanel.draftScopeKey(hostId: resolvedHost)
            sidePanel.setActiveScope(hostId: draftScope.hostId, agentId: draftScope.agentId)
        } else {
            sidePanel.setActiveScope(hostId: nil, agentId: nil)
        }
        syncActiveWorkbenchSingletonsFromCaches()
        syncLegacySideQuestionMirrorForActiveScope()
        syncDerivedActiveState()

        let draftKey = OrbitComposerDomainStore.draftKey(hostId: resolvedHost, agentId: nil)
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let core = self.session?.core
            await self.composer.switchScope(to: draftKey, core: core)
            guard !Task.isCancelled else { return }
            self.hydrateComposerScopeStateAfterSwitch(forDraftKey: draftKey)
            if let core, let resolvedHost, !resolvedHost.isEmpty {
                await self.pullAndApplySingleSyncedComposerDraft(
                    hostId: resolvedHost,
                    scopeKey: OrbitComposerDomainStore.newSessionWireScope,
                    core: core
                )
            }
        }
    }

    public func openAutomations() {
        if workspacePanel == .automations {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            return
        }
        if let prevScope = activeScope {
            stagePool.unpin(prevScope)
        }
        selectSessionTask?.cancel()
        workspacePanel = .automations
        if isDraftNewSession { isDraftNewSession = false }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        activeStageStore = nil
        syncDerivedActiveState()
        guard let core = session?.core else { return }
        let hostIds = fleet.hosts.map(\.hostId)
        selectSessionTask = Task { @MainActor [weak self] in
            guard let self, self.session != nil else { return }
            await withTaskGroup(of: Void.self) { group in
                for hostId in hostIds {
                    group.addTask { @MainActor in
                        await self.fleet.refreshHostDetail(hostId: hostId, core: core)
                    }
                }
            }
            self.syncDerivedActiveState()
        }
    }

    public func openPersonalAgent() {
        if let ref = resolvedPersonalAgentRef {
            selectSession(hostId: ref.hostId, agentId: ref.agentId)
            Task { @MainActor [weak self] in
                await self?.refreshPersonalAgentBriefing(openIfDiscovered: false)
            }
            return
        }
        if workspacePanel == .personalAgentOverview {
            if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
            return
        }
        if let prevScope = activeScope {
            stagePool.unpin(prevScope)
        }
        selectSessionTask?.cancel()
        workspacePanel = .personalAgentOverview
        if isDraftNewSession { isDraftNewSession = false }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        activeStageStore = nil
        syncDerivedActiveState()
        selectSessionTask = Task { @MainActor [weak self] in
            await self?.refreshPersonalAgentBriefing(openIfDiscovered: true)
        }
    }

    public func refreshPersonalAgentBriefing(openIfDiscovered: Bool = false) async {
        guard let core = session?.core else { return }
        briefingRefreshGeneration &+= 1
        let gen = briefingRefreshGeneration
        let primaryRouterHostId = sidebarPrefs.primaryRouterHostId
        let fetched: FfiPersonalAgentBriefing = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.personalAgentBriefing(primaryRouterHostId: primaryRouterHostId)
        }
        guard !Task.isCancelled, session != nil, briefingRefreshGeneration == gen else { return }
        if personalAgentBriefing != fetched {
            personalAgentBriefing = fetched
        }
        syncDerivedActiveState()
        if openIfDiscovered,
           workspacePanel == .personalAgentOverview,
           let ref = fetched.personalAgent {
            selectSession(hostId: ref.hostId, agentId: ref.agentId)
        }
    }

    // MARK: - Composer Draft Persistence, Attachments, Submit, Stop & Approvals

    public func scheduleComposerDraftPersist() {
        guard let core = session?.core else { return }
        composer.schedulePersist(core: core)
        publishLiveComposerDraft(immediate: composer.text.isEmpty)
    }

    public func addDroppedFileAttachments(_ urls: [URL]) {
        let key = composer.activeDraftKey
        guard !key.isEmpty else { return }
        var list = attachmentsByDraftKey[key] ?? []
        for url in urls {
            let path = url.path
            guard !list.contains(where: { $0.referencePath == path }) else { continue }
            list.append(
                OrbitMacComposerAttachment(
                    displayName: OrbitPathLogic.basename(path),
                    referencePath: path,
                    isImage: false
                )
            )
        }
        attachmentsByDraftKey[key] = list
        pruneAttachmentsCacheIfNeeded(keeping: key)
    }

    private func pruneAttachmentsCacheIfNeeded(keeping activeKey: String) {
        guard attachmentsByDraftKey.count > 32 else { return }
        attachmentsByDraftKey = attachmentsByDraftKey.filter { $0.key == activeKey || !$0.value.isEmpty }
        if attachmentsByDraftKey.count > 32 {
            let overflow = attachmentsByDraftKey.count - 32
            for key in attachmentsByDraftKey.keys where key != activeKey {
                attachmentsByDraftKey.removeValue(forKey: key)
                if attachmentsByDraftKey.count <= 32 { break }
            }
            _ = overflow
        }
    }

    public func removeAttachment(id: String) {
        let key = composer.activeDraftKey
        guard !key.isEmpty else { return }
        attachmentsByDraftKey[key]?.removeAll { $0.id == id }
    }

    /// Reads a local image file off the main thread and stages it onto the target host.
    public func attachLatestScreenshotAsync() {
        let targetDraftKey = composer.activeDraftKey
        Task { @MainActor [weak self] in
            let found: (url: URL, data: Data)? = await Task.detached(priority: .userInitiated) {
                guard let url = OrbitMacContextCaptureService.latestScreenshotURL(),
                      let data = try? Data(contentsOf: url) else {
                    return nil
                }
                return (url, data)
            }.value
            guard let self else { return }
            guard let found else {
                self.showToast(OrbitL10n.tr("No recent screenshot found"))
                return
            }
            self.stageClipboardImageAttachment(
                pngData: found.data,
                filename: found.url.lastPathComponent,
                expectedDraftKey: targetDraftKey
            )
        }
    }

    /// Converts clipboard TIFF bytes to PNG off the main thread and stages them into the captured
    /// Composer draft scope even if the user navigates to another conversation mid-encode.
    public func stageClipboardTiffImageAttachment(
        tiffData: Data,
        filename: String,
        showFailureToast: Bool = false,
        onSettled: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        let targetDraftKey = composer.activeDraftKey
        Task { @MainActor [weak self] in
            let png: Data? = await Task.detached(priority: .userInitiated) {
                if let direct = NSBitmapImageRep(data: tiffData)?.representation(using: .png, properties: [:]) {
                    return direct
                }
                if let nsImage = NSImage(data: tiffData),
                   let tiff = nsImage.tiffRepresentation,
                   let rep = NSBitmapImageRep(data: tiff) {
                    return rep.representation(using: .png, properties: [:])
                }
                return nil
            }.value
            guard let self else {
                onSettled?(false)
                return
            }
            if let png {
                self.stageClipboardImageAttachment(
                    pngData: png,
                    filename: filename,
                    expectedDraftKey: targetDraftKey,
                    onSettled: onSettled
                )
            } else {
                if showFailureToast {
                    self.showToast(OrbitL10n.tr("No image found on clipboard"))
                }
                onSettled?(false)
            }
        }
    }

    /// Stages real image bytes onto the target host via Rust `stageHostAttachmentBytes` (never drops
    /// image bytes or invents nonexistent `@clipboard-image-*` paths!) and always persists the staged
    /// attachment into `resolvedDraftKey` even if the user switched conversations while uploading.
    public func stageClipboardImageAttachment(
        pngData: Data,
        filename: String,
        expectedDraftKey: String? = nil,
        onSettled: (@MainActor (_ succeeded: Bool) -> Void)? = nil
    ) {
        let fallbackHostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let resolvedDraftKey: String = {
            if let expectedDraftKey, !expectedDraftKey.isEmpty { return expectedDraftKey }
            if !composer.activeDraftKey.isEmpty { return composer.activeDraftKey }
            return OrbitComposerDomainStore.draftKey(hostId: fallbackHostId, agentId: activeScope?.agentId)
        }()
        let targetHostId: String? = {
            if let wire = OrbitComposerDomainStore.wireTarget(forLocalDraftKey: resolvedDraftKey) {
                return wire.hostId
            }
            if resolvedDraftKey.hasPrefix("draft::") {
                let hid = String(resolvedDraftKey.dropFirst("draft::".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !hid.isEmpty { return hid }
            }
            if let sep = resolvedDraftKey.range(of: "::") {
                let hid = String(resolvedDraftKey[..<sep.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !hid.isEmpty { return hid }
            }
            return fallbackHostId
        }()
        guard let desktop = session?.desktop,
              let hostId = targetHostId,
              !hostId.isEmpty else {
            showToast(OrbitL10n.tr("Connect a host before pasting images"))
            onSettled?(false)
            return
        }
        guard !resolvedDraftKey.isEmpty else {
            onSettled?(false)
            return
        }
        let expectedEpoch = composerParity.draftEpochByKey[resolvedDraftKey] ?? 0
        Task { @MainActor [weak self] in
            do {
                async let thumbTask: (image: NSImage?, jpegData: Data?) = Task.detached(priority: .utility) {
                    let img = OrbitMacComposerThumbnailCache.downsampleThumbnail(from: pngData)
                    let data = img?.tiffRepresentation
                        .flatMap { NSBitmapImageRep(data: $0) }?
                        .representation(using: .jpeg, properties: [.compressionFactor: 0.82])
                    return (img, data)
                }.value

                let staged: FfiStagedAttachmentInfo = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.stageHostAttachmentBytes(hostId: hostId, filename: filename, bytes: pngData)
                }
                let thumbResult = await thumbTask
                if let thumbImg = thumbResult.image {
                    OrbitMacComposerThumbnailCache.shared.store(thumbImg, forKey: "\(hostId)::\(staged.path)")
                }
                guard let self, self.session != nil else {
                    onSettled?(false)
                    return
                }
                guard (self.composerParity.draftEpochByKey[resolvedDraftKey] ?? 0) == expectedEpoch else {
                    onSettled?(false)
                    return
                }
                let rich = OrbitMacRichAttachment(
                    kind: .image(thumbnailData: thumbResult.jpegData),
                    displayName: filename,
                    referencePath: staged.path,
                    sizeBytes: staged.sizeBytes,
                    wasStagedToHost: true,
                    isUploading: false
                )
                self.addRichAttachment(rich, forDraftKey: resolvedDraftKey)
                if self.composer.activeDraftKey == resolvedDraftKey {
                    self.showToast(OrbitL10n.fmt("Attached %@", filename))
                }
                onSettled?(true)
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
                onSettled?(false)
            }
        }
    }

    public func submitComposerPrompt() async {
        let rawText = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftKey = composer.activeDraftKey
        let attachments = attachmentsByDraftKey[draftKey] ?? []
        guard (!rawText.isEmpty || !attachments.isEmpty),
              let core = session?.core,
              !inFlightSubmitKeys.contains(draftKey) else { return }

        inFlightSubmitKeys.insert(draftKey)
        defer { inFlightSubmitKeys.remove(draftKey) }

        let composedPrompt: String = {
            guard !attachments.isEmpty else { return rawText }
            let refs = attachments.map { item -> String in
                let escaped = item.referencePath.contains(" ") ? "\"\(item.referencePath)\"" : item.referencePath
                return "@\(escaped)"
            }.joined(separator: " ")
            return rawText.isEmpty ? refs : "\(refs)\n\(rawText)"
        }()

        if isDraftNewSession || activeScope == nil {
            guard let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
                showToast(OrbitL10n.tr("Connect or pair a host first"))
                return
            }
            let cwd = draftCwd.isEmpty ? "~" : draftCwd
            let provider = draftProvider
            let acpAgentId = draftAcpAgentId
            let model = draftModel
            let effort = effectiveComposerEffort
            let fastMode: Bool? = effectiveComposerSupportsFastMode ? effectiveComposerFastMode : nil
            let mode = OrbitMacComposerLogic.normalizePermissionMode(draftMode)
            let createdAgentId: String = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.createSession(
                    req: FfiCreateSessionRequest(
                        hostId: hostId,
                        cwd: cwd,
                        extraDirs: [],
                        provider: provider,
                        acpAgentId: acpAgentId,
                        model: model,
                        effort: effort,
                        fastMode: fastMode,
                        mode: mode,
                        initialPrompt: composedPrompt,
                        initialDisplayPrompt: rawText.isEmpty ? nil : rawText,
                        initialBadges: [],
                        worktreeBranch: nil
                    )
                )
            }
            guard !createdAgentId.isEmpty else {
                showToast(OrbitL10n.tr("Failed to start new session"))
                return
            }
            if composer.activeDraftKey == draftKey {
                composerParity.activeSlashDirective = nil
            }
            composer.clearDraft(forKey: draftKey, core: core)
            publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
            clearRichAttachments(forDraftKey: draftKey)
            promoteDraftSidePanelScope(hostId: hostId, toAgentId: createdAgentId)
            if composer.activeDraftKey == draftKey {
                selectSession(hostId: hostId, agentId: createdAgentId)
            }
            await fleet.refreshSidebar(core: core)
            if activeScope == OrbitSessionScopeKey(hostId: hostId, agentId: createdAgentId) {
                revealSessionInSidebar(hostId: hostId, agentId: createdAgentId)
            }
            return
        }

        guard let scope = activeScope else { return }

        do {
            let dispatchMode = try await dispatchPromptRespectingActiveTurnBehavior(
                to: scope,
                prompt: composedPrompt,
                displayPrompt: rawText.isEmpty ? nil : rawText,
                badges: [],
                steerOverride: nil,
                core: core
            )
            // Clear only the submitted draftKey post-await so switching sessions mid-send
            // never wipes the newly focused session's draft.
            if composer.activeDraftKey == draftKey {
                composerParity.activeSlashDirective = nil
            }
            composer.clearDraft(forKey: draftKey, core: core)
            publishLiveComposerDraft(forDraftKey: draftKey, text: "", immediate: true)
            clearRichAttachments(forDraftKey: draftKey)
            if activeScope == scope && dispatchMode != .enqueueServer {
                stageScrollToBottomNonce &+= 1
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription)
        }
    }

    public func stopActiveAgent() {
        guard let core = session?.core, let scope = activeScope else { return }
        Task {
            await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                core.interruptAgent(hostId: scope.hostId, agentId: scope.agentId)
            }
        }
    }

    public func resolvePermission(requestId: String, decision: String) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.resolvePermission(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    permissionRequestId: requestId,
                    decision: decision
                )
            }
            guard let self, self.session != nil else { return }
            if let store = self.stagePool.existingStore(for: scope) {
                await store.refreshDelta(core: core)
                if self.activeScope == scope {
                    self.syncDerivedActiveState()
                }
            }
        }
    }

    public func answerPendingQuestion(requestId: String, answers: [[String]]) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                core.answerQuestion(
                    hostId: scope.hostId,
                    agentId: scope.agentId,
                    questionRequestId: requestId,
                    answers: answers
                )
            }
            guard let self, self.session != nil else { return }
            if let store = self.stagePool.existingStore(for: scope) {
                await store.refreshDelta(core: core)
                if self.activeScope == scope {
                    self.syncDerivedActiveState()
                }
            }
        }
    }

    public func resolvePendingPlanApproval(
        requestId: String,
        action: PlanApprovalAction,
        feedback: String?
    ) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.resolvePlanApproval(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        permissionRequestId: requestId,
                        action: action,
                        editedPlanMarkdown: nil,
                        feedback: feedback,
                        targetMode: action == .approveAndBuild ? .acceptEdits : nil
                    )
                }
                guard let self, self.session != nil else { return }
                if let store = self.stagePool.existingStore(for: scope) {
                    await store.refreshDelta(core: core)
                    if self.activeScope == scope {
                        self.syncDerivedActiveState()
                    }
                }
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func forkActiveSession(upToSeq: UInt64?, worktree: Bool) {
        guard let core = session?.core, let scope = activeScope else { return }
        Task { @MainActor [weak self] in
            do {
                let result: FfiForkAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.forkAgentRequest(
                        req: FfiForkAgentRequest(
                            hostId: scope.hostId,
                            sourceAgentId: scope.agentId,
                            upToSeq: upToSeq,
                            worktree: worktree,
                            branch: nil,
                            baseRef: nil,
                            title: nil,
                            initialPrompt: nil
                        )
                    )
                }
                guard let self, self.session != nil else { return }
                await self.fleet.refreshHostDetail(hostId: scope.hostId, core: core)
                await self.fleet.refreshSidebar(core: core)
                self.selectSession(hostId: scope.hostId, agentId: result.agent.agentId)
                self.showToast(OrbitL10n.tr("Forked conversation"))
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func previewRewindActiveSession(toSeq: UInt64) async -> FfiRewindPreview? {
        guard let core = session?.core, let scope = activeScope else { return nil }
        return await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            try? core.previewRewindAgent(hostId: scope.hostId, agentId: scope.agentId, toSeq: toSeq)
        }
    }

    public func rewindActiveSession(toBeforeSeq: UInt64, restoreFiles: Bool) async -> Bool {
        guard let core = session?.core, let scope = activeScope else { return false }
        do {
            let result: FfiRewindAgentResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.rewindAgentRequest(
                    req: FfiRewindAgentRequest(
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        toBeforeSeq: toBeforeSeq,
                        restoreFiles: restoreFiles,
                        restorePaths: nil
                    )
                )
            }
            if let restoredPrompt = result.restoredPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !restoredPrompt.isEmpty,
               composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composer.text = restoredPrompt
                composer.schedulePersist(core: core)
                publishLiveComposerDraft(immediate: true)
            }
            if let stageStore = stagePool.existingStore(for: scope) {
                await stageStore.refreshDelta(core: core, forceFull: true)
            }
            await fleet.refreshHostDetail(hostId: scope.hostId, core: core)
            await fleet.refreshSidebar(core: core)
            syncDerivedActiveState()
            if result.restoredFiles > 0 {
                showToast(OrbitL10n.fmt("Rewound turn and restored %d file(s)", result.restoredFiles))
            } else {
                showToast(OrbitL10n.tr("Rewound conversation"))
            }
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription)
            return false
        }
    }

    public func resolveMediaURLAsync(pathOrUrl: String) async -> URL? {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Self.isFileSchemeURL(trimmed) else { return nil }
        if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            return direct
        }
        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            return nil
        }
        let cwd = activeCwd
        let resolved: FfiMediaUrl? = await OrbitCoreExecutor.shared.run(lane: .utility) {
            try? core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: trimmed)
        }
        guard let rawUrl = resolved?.url else { return nil }
        return URL(string: rawUrl)
    }

    public static func parseStageFileLinkLocation(
        _ rawHref: String,
        cwd: String?
    ) -> (path: String, focusLine: Int?, focusEndLine: Int?, focusColumn: Int?)? {
        var working = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        if working.lowercased().hasPrefix("file://") {
            var hashSuffix: String?
            if let hashIdx = working.lastIndex(of: "#") {
                hashSuffix = String(working[working.index(after: hashIdx)...])
                working = String(working[..<hashIdx])
            }
            if let fileURL = URL(string: working), fileURL.isFileURL {
                working = fileURL.path
            } else {
                let rawBody = String(working.dropFirst("file://".count))
                working = rawBody.removingPercentEncoding ?? rawBody
            }
            if let hashSuffix, !hashSuffix.isEmpty {
                working += "#" + hashSuffix
            }
        }

        var focusLine: Int?
        var focusEndLine: Int?
        var focusColumn: Int?

        // 1. Parse `#L123`, `#L123-L145`, `#L123C4`, `#123` BEFORE stripping `#...`.
        if let hashIdx = working.lastIndex(of: "#") {
            let fragment = String(working[working.index(after: hashIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            working = String(working[..<hashIdx])
            let parsedFrag = parseFragmentLineSpec(fragment)
            focusLine = parsedFrag.line
            focusEndLine = parsedFrag.endLine
            focusColumn = parsedFrag.column
        }

        // 2. Parse trailing `:123:4`, `:123-145`, or `:123` without breaking Windows `C:/...` drives.
        if focusLine == nil {
            let parts = working.split(separator: ":", omittingEmptySubsequences: false)
            if parts.count >= 2 {
                let lastPart = String(parts[parts.count - 1])
                if parts.count >= 3,
                   let col = Int(lastPart), col > 0,
                   let lineRange = parseColonLineToken(String(parts[parts.count - 2])) {
                    let prefix = parts.dropLast(2).joined(separator: ":")
                    if !prefix.isEmpty {
                        working = prefix
                        focusLine = lineRange.line
                        focusEndLine = lineRange.endLine
                        focusColumn = col
                    }
                } else if let lineRange = parseColonLineToken(lastPart) {
                    let prefix = parts.dropLast(1).joined(separator: ":")
                    if !prefix.isEmpty {
                        working = prefix
                        focusLine = lineRange.line
                        focusEndLine = lineRange.endLine
                    }
                }
            }
        }

        let normalized = normalizeWorkspaceFilePath(working, cwd: cwd)
        guard !normalized.isEmpty else { return nil }
        return (normalized, focusLine, focusEndLine, focusColumn)
    }

    private static func parseFragmentLineSpec(
        _ rawFragment: String
    ) -> (line: Int?, endLine: Int?, column: Int?) {
        guard !rawFragment.isEmpty else { return (nil, nil, nil) }
        var upper = rawFragment.uppercased()
        if upper.hasPrefix("LINE=") {
            upper = String(upper.dropFirst(5))
        } else if upper.hasPrefix("L") {
            upper = String(upper.dropFirst())
        }
        if let dashIdx = upper.firstIndex(of: "-") {
            let left = String(upper[..<dashIdx]).replacingOccurrences(of: "L", with: "")
            var right = String(upper[upper.index(after: dashIdx)...]).replacingOccurrences(of: "L", with: "")
            var col: Int?
            if let cIdx = right.firstIndex(of: "C") {
                col = Int(right[right.index(after: cIdx)...])
                right = String(right[..<cIdx])
            }
            if let start = Int(left), start > 0 {
                let end = Int(right)
                return (start, (end ?? 0) > 0 ? end : nil, (col ?? 0) > 0 ? col : nil)
            }
            return (nil, nil, nil)
        }
        var col: Int?
        if let cIdx = upper.firstIndex(of: "C") {
            col = Int(upper[upper.index(after: cIdx)...])
            upper = String(upper[..<cIdx])
        } else if let colonIdx = upper.firstIndex(of: ":") {
            col = Int(upper[upper.index(after: colonIdx)...])
            upper = String(upper[..<colonIdx])
        }
        if let start = Int(upper), start > 0 {
            return (start, nil, (col ?? 0) > 0 ? col : nil)
        }
        return (nil, nil, nil)
    }

    private static func parseColonLineToken(_ token: String) -> (line: Int, endLine: Int?)? {
        let clean = token.uppercased().hasPrefix("L") ? String(token.dropFirst()) : token
        if let dashIdx = clean.firstIndex(of: "-") {
            let startRaw = String(clean[..<dashIdx])
            let endRaw = String(clean[clean.index(after: dashIdx)...]).replacingOccurrences(of: "L", with: "")
            if let start = Int(startRaw), start > 0 {
                let end = Int(endRaw)
                return (start, (end ?? 0) > 0 ? end : nil)
            }
            return nil
        }
        if let start = Int(clean), start > 0 {
            return (start, nil)
        }
        return nil
    }

    public static func normalizeWorkspaceFilePath(_ rawPath: String, cwd: String?) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let cleanCwd: String? = {
            guard let cwd else { return nil }
            let norm = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd)
            return (norm.isEmpty || norm == "~") ? nil : norm
        }()
        return OrbitPathLogic.resolveWorkspaceFilePath(trimmed, rootCwd: cleanCwd)
    }

    public func openStageLink(_ rawTarget: String) {
        openStageLink(rawTarget, in: nil, cwd: nil)
    }

    public func openStageLink(
        _ rawHref: String,
        in explicitScope: OrbitSessionScopeKey?,
        cwd explicitCwd: String?
    ) {
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetHostId: String? = {
            if let explicitScope, !explicitScope.hostId.isEmpty {
                return explicitScope.hostId
            }
            return activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        }()
        let targetCwd: String = {
            if let explicitCwd, !explicitCwd.isEmpty {
                return explicitCwd
            }
            if let explicitScope,
               !explicitScope.isDraftScope,
               let resolved = resolvedConversationCwd(hostId: explicitScope.hostId, agentId: explicitScope.agentId),
               !resolved.isEmpty {
                return resolved
            }
            return activeCwd
        }()
        // Route into the currently visible Inspector scope when active (binding `tab.hostId` and
        // `tab.cwd` to `explicitScope`/`explicitCwd`), falling back to `explicitScope` when no
        // main session Inspector scope is active (e.g., standalone pane or unit test).
        let panelScope = activeInspectorScope ?? explicitScope

        if let url = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            let host = url.host?.lowercased() ?? ""
            if host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local") {
                openInspectorTab(
                    .browser,
                    title: host,
                    targetId: trimmed,
                    explicitHostId: targetHostId,
                    explicitCwd: targetCwd,
                    in: panelScope
                )
            } else {
                NSWorkspace.shared.open(url)
            }
            return
        }
        if trimmed.lowercased().hasPrefix("mailto:"), let url = URL(string: trimmed) {
            NSWorkspace.shared.open(url)
            return
        }

        guard let parsed = Self.parseStageFileLinkLocation(trimmed, cwd: targetCwd) else { return }
        let fileTitle = OrbitPathLogic.basename(parsed.path)
        openInspectorTab(
            .fileViewer,
            title: fileTitle.isEmpty ? parsed.path : fileTitle,
            targetId: parsed.path,
            focusLine: parsed.focusLine,
            focusEndLine: parsed.focusEndLine,
            focusColumn: parsed.focusColumn,
            explicitHostId: targetHostId,
            explicitCwd: targetCwd,
            in: panelScope
        )
    }

    public func openSubagentFromStage(childAgentId: String, title: String) {
        guard !childAgentId.isEmpty else { return }
        openInspectorTab(.subagent, title: title.isEmpty ? OrbitL10n.tr("Subagent") : title, targetId: childAgentId)
    }

    public func loadOlderTurnsForActiveStage() {
        guard let core = session?.core, let scope = activeScope else { return }
        let stageStore = stagePool.store(for: scope)
        // Synchronous guard prevents concurrent task storms across rapid 120Hz top-edge scroll frames.
        guard stageStore.effectiveHasOlderHistory, !stageStore.isLoadingOlderTurns else { return }
        Task { @MainActor in
            await stageStore.loadOlderTurns(core: core)
        }
    }

    // MARK: - Inspector & Stage Overview Helpers

    public func toggleOverviewPanel(
        preferences: OrbitMacWindowPreferences,
        openOverride: Bool? = nil
    ) {
        if !stageCanDockOverview {
            let nextPopover = openOverride ?? !isOverviewPopoverOpen
            isOverviewPopoverOpen = nextPopover
        } else {
            isOverviewPopoverOpen = false
            preferences.isOverviewPanelOpen = openOverride ?? !preferences.isOverviewPanelOpen
        }
    }

    public func toggleOrOpenInspectorTab(
        _ kind: OrbitSidePanelTabKind,
        title: String? = nil,
        targetId: String? = nil
    ) {
        guard let scope = activeInspectorScope else { return }
        let isLaunchpadVisible = workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false
        if sidePanel.isOpen,
           !isLaunchpadVisible,
           let active = sidePanel.activeTab,
           active.kind == kind,
           targetId == nil || active.targetId == targetId {
            sidePanel.setOpen(false, in: scope)
            return
        }
        openInspectorTab(kind, title: title, targetId: targetId)
    }

    public func openNewSideTabLaunchpad() {
        guard let scope = activeInspectorScope else { return }
        if isOverviewPopoverOpen { isOverviewPopoverOpen = false }
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = true
        sidePanel.setOpen(true, in: scope)
    }

    public func isSidePanelTabTargetAlive(_ tab: OrbitSidePanelTab) -> Bool {
        let hostId = tab.hostId ?? activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        switch tab.kind {
        case .subagent, .peerSplit:
            if let rawTarget = tab.targetId, !rawTarget.isEmpty {
                let parts = rawTarget.split(separator: "::", maxSplits: 1).map(String.init)
                let targetHost = parts.count == 2 ? parts[0] : hostId
                let targetAgent = parts.count == 2 ? parts[1] : rawTarget
                if let agents = fleet.hostDetailsById[targetHost]?.agents {
                    if let agent = agents.first(where: { $0.agentId == targetAgent }) {
                        return agent.archivedAtRfc3339 == nil
                    }
                    // Allow provider-native subagents if providerSubagentId is present
                    if tab.providerSubagentId != nil {
                        return true
                    }
                    return false
                }
            }
            return true
        case .artifacts:
            if let artifactId = tab.targetId, !artifactId.isEmpty,
               let hostDetail = fleet.hostDetailsById[hostId],
               !hostDetail.artifacts.isEmpty {
                return hostDetail.artifacts.contains(where: { $0.artifactId == artifactId })
            }
            return true
        default:
            return true
        }
    }

    @discardableResult
    public func reopenLastClosedSideTab() -> OrbitSidePanelTab? {
        guard let scope = activeInspectorScope else { return nil }
        guard let restored = sidePanel.reopenLastClosedTab(
            in: scope,
            isTargetAlive: { [weak self] tab in
                self?.isSidePanelTabTargetAlive(tab) ?? true
            }
        ) else {
            return nil
        }
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        Task { @MainActor [weak self] in
            await self?.refreshActiveInspectorContent(targetKind: restored.kind)
        }
        return restored
    }

    public func promoteDraftSidePanelScope(hostId: String, toAgentId: String) {
        let draftScope = sidePanel.draftScopeKey(hostId: hostId)
        let targetScope = OrbitSessionScopeKey(hostId: hostId, agentId: toAgentId)
        if let wasLaunchpad = workbench.isLaunchpadActiveByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.isLaunchpadActiveByScopeKey[targetScope.storageKey] = wasLaunchpad
        }
        if let comments = workbench.reviewCommentsByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.reviewCommentsByScopeKey[targetScope.storageKey] = comments
        }
        if let viewed = workbench.viewedDiffPathsByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.viewedDiffPathsByScopeKey[targetScope.storageKey] = viewed
        }
        if let reviewState = workbench.reviewViewStateByScopeKey.removeValue(forKey: draftScope.storageKey) {
            workbench.storeReviewViewState(reviewState, forScopeKey: targetScope.storageKey)
        }
        sidePanel.promoteDraftScope(hostId: hostId, toAgentId: toAgentId)
    }

    public func cleanupInspectorResources(for scope: OrbitSessionScopeKey) {
        sidePanel.dropScope(scope)
        workbench.cleanupScopeState(scopeKey: scope.storageKey)
        OrbitMacBrowserSurfaceRegistry.shared.evictScope(prefix: "\(scope.storageKey)::browser::")
    }

    public func openOverviewLink(_ item: OrbitOverviewLinkItem) {
        switch item.kind {
        case .local:
            openInspectorTab(.browser, title: item.label, targetId: item.url)
        case .external:
            guard let url = Self.isAllowedDirectRemoteMediaURL(item.url) else { return }
            NSWorkspace.shared.open(url)
        }
    }

    public func fireConditionalTimerNow(hostId: String, timerId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.fireConditionalTimerNow(hostId: hostId, timerId: timerId)
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            showToast(OrbitL10n.tr("Triggered timer wakeup"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func cancelConditionalTimer(hostId: String, timerId: String) async {
        guard let core = session?.core else { return }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.cancelConditionalTimer(hostId: hostId, timerId: timerId)
            }
            await fleet.refreshHostDetail(hostId: hostId, core: core)
            showToast(OrbitL10n.tr("Canceled timer"))
        } catch {
            showToast(error.localizedDescription)
        }
    }

    public func archiveAgents(hostId: String, agentIds: [String]) async {
        guard let core = session?.core, !agentIds.isEmpty else { return }
        await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
            for agentId in agentIds {
                core.archiveAgent(hostId: hostId, agentId: agentId)
            }
        }
        for agentId in agentIds {
            let childScope = OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
            stagePool.evict(childScope)
            cleanupInspectorResources(for: childScope)
        }
        await fleet.refreshHostDetail(hostId: hostId, core: core)
        await fleet.refreshSidebar(core: core)
        syncDerivedActiveState()
        if agentIds.count == 1 {
            showToast(OrbitL10n.tr("Archived 1 finished subagent"))
        } else {
            showToast(OrbitL10n.fmt("Archived %d finished subagents", agentIds.count))
        }
    }

    public func openInspectorTab(
        _ kind: OrbitSidePanelTabKind,
        title: String? = nil,
        targetId: String? = nil,
        source: OrbitSidePanelOpenSource = .user,
        focusLine: Int? = nil,
        focusEndLine: Int? = nil,
        focusColumn: Int? = nil,
        providerSubagentId: String? = nil,
        parentAgentId: String? = nil,
        threadKey: String? = nil,
        explicitHostId: String? = nil,
        explicitCwd: String? = nil,
        in explicitScope: OrbitSessionScopeKey? = nil
    ) {
        guard let scope = explicitScope ?? activeInspectorScope, scope.isValid else { return }
        if sidePanel.activeScope == nil {
            sidePanel.setActiveScope(hostId: scope.hostId, agentId: scope.agentId)
        }
        if source == .user && isOverviewPopoverOpen {
            isOverviewPopoverOpen = false
        }
        workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false

        let resolvedHostId: String = {
            if let explicitHostId, !explicitHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return explicitHostId.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return scope.hostId
        }()
        let resolvedCwd: String = {
            if let explicitCwd, !explicitCwd.isEmpty {
                return explicitCwd
            }
            if !scope.isDraftScope,
               let scopeCwd = resolvedConversationCwd(hostId: scope.hostId, agentId: scope.agentId),
               !scopeCwd.isEmpty {
                return scopeCwd
            }
            return activeCwd
        }()

        var resolvedTargetId = targetId
        var resolvedFocusLine = focusLine
        var resolvedFocusEndLine = focusEndLine
        var resolvedFocusColumn = focusColumn
        var customTitle = title

        if kind == .fileViewer, let rawTarget = targetId, !rawTarget.isEmpty {
            if let parsed = Self.parseStageFileLinkLocation(rawTarget, cwd: resolvedCwd) {
                resolvedTargetId = parsed.path
                if resolvedFocusLine == nil { resolvedFocusLine = parsed.focusLine }
                if resolvedFocusEndLine == nil { resolvedFocusEndLine = parsed.focusEndLine }
                if resolvedFocusColumn == nil { resolvedFocusColumn = parsed.focusColumn }
                if customTitle == nil || customTitle?.contains("#") == true || customTitle?.contains(":") == true {
                    let base = OrbitPathLogic.basename(parsed.path)
                    customTitle = base.isEmpty ? parsed.path : base
                }
            }
        } else if kind == .review, let rawTarget = targetId, !rawTarget.isEmpty {
            let norm = Self.normalizeWorkspaceFilePath(rawTarget, cwd: resolvedCwd)
            if !norm.isEmpty {
                resolvedTargetId = norm
            }
        }

        let resolvedTitle = customTitle ?? Self.defaultTitle(for: kind)
        let tabId: String = {
            if kind == .sideQuestion, let threadKey, !threadKey.isEmpty, threadKey != "default" {
                return "\(kind.rawValue):\(threadKey)"
            }
            return resolvedTargetId.map { "\(kind.rawValue):\($0)" } ?? kind.rawValue
        }()
        let existingNonce = sidePanel.state(for: scope).tabs.first(where: { $0.id == tabId })?.focusNonce ?? 0
        let nextNonce: UInt64 = (resolvedFocusLine != nil || resolvedFocusEndLine != nil || resolvedFocusColumn != nil)
            ? (existingNonce &+ 1)
            : existingNonce
        sidePanel.openTab(
            OrbitSidePanelTab(
                id: tabId,
                kind: kind,
                title: resolvedTitle,
                targetId: resolvedTargetId,
                focusLine: resolvedFocusLine,
                focusEndLine: resolvedFocusEndLine,
                focusColumn: resolvedFocusColumn,
                focusNonce: nextNonce,
                providerSubagentId: providerSubagentId,
                parentAgentId: parentAgentId,
                threadKey: threadKey,
                hostId: resolvedHostId,
                cwd: resolvedCwd
            ),
            in: scope,
            source: source
        )
        Task { @MainActor [weak self] in
            await self?.refreshActiveInspectorContent(targetKind: kind)
        }
    }

    private func resolvedInspectorTabContext(
        for tab: OrbitSidePanelTab
    ) -> (hostId: String, cwd: String, agentId: String?, workspaceId: String?)? {
        let fallbackHost = tab.hostId
            ?? activeInspectorScope?.hostId
            ?? fleet.selectedHostId
            ?? fleet.hosts.first?.hostId
            ?? ""
        var resolvedHost = fallbackHost
        var resolvedAgent: String? = tab.parentAgentId ?? activeScope?.agentId

        if tab.kind == .subagent || tab.kind == .peerSplit,
           let rawTarget = tab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTarget.isEmpty {
            if let sep = rawTarget.range(of: "::") {
                let parsedHost = String(rawTarget[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedAgent = String(rawTarget[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !parsedHost.isEmpty { resolvedHost = parsedHost }
                if !parsedAgent.isEmpty { resolvedAgent = parsedAgent }
            } else {
                resolvedAgent = rawTarget
            }
        }
        guard !resolvedHost.isEmpty else { return nil }

        let resolvedCwd: String = {
            if let tabCwd = tab.cwd, !tabCwd.isEmpty {
                return tabCwd
            }
            if let aid = resolvedAgent,
               let convCwd = resolvedConversationCwd(hostId: resolvedHost, agentId: aid),
               !convCwd.isEmpty {
                return convCwd
            }
            return activeCwd
        }()
        let wsId = resolveWorkspaceId(hostId: resolvedHost, agentId: resolvedAgent, cwd: resolvedCwd)
        return (resolvedHost, resolvedCwd, resolvedAgent, wsId)
    }

    public func refreshActiveInspectorContent(targetKind: OrbitSidePanelTabKind? = nil) async {
        guard let core = session?.core else { return }
        inspectorRefreshGeneration &+= 1
        let gen = inspectorRefreshGeneration

        var tabsToRefresh: [(tab: OrbitSidePanelTab, isPrimary: Bool)] = []
        if let primary = sidePanel.activeTab,
           targetKind == nil || primary.kind == targetKind {
            tabsToRefresh.append((primary, true))
        }
        if let secondary = sidePanel.splitSecondaryTab,
           secondary.id != sidePanel.activeTab?.id,
           targetKind == nil || secondary.kind == targetKind {
            tabsToRefresh.append((secondary, false))
        }

        if tabsToRefresh.isEmpty {
            let fallbackKind = targetKind ?? .overview
            guard let hostId = activeInspectorScope?.hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId,
                  !hostId.isEmpty else {
                return
            }
            let synthetic = OrbitSidePanelTab(
                id: fallbackKind.rawValue,
                kind: fallbackKind,
                title: Self.defaultTitle(for: fallbackKind),
                hostId: hostId,
                cwd: activeCwd
            )
            tabsToRefresh.append((synthetic, true))
        }

        var refreshedFilesKeys = Set<String>()
        var refreshedReviewKeys = Set<String>()
        var refreshedBoardKeys = Set<String>()
        var refreshedArtifactHosts = Set<String>()
        var refreshedScriptKeys = Set<String>()
        var refreshedTerminalHosts = Set<String>()

        for (tab, isPrimary) in tabsToRefresh {
            guard !Task.isCancelled, session != nil, inspectorRefreshGeneration == gen else { return }
            guard let ctx = resolvedInspectorTabContext(for: tab) else { continue }

            switch tab.kind {
            case .files:
                guard let normCwd = Self.validNonHomeCwd(ctx.cwd) else { continue }
                let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: ctx.hostId, cwd: normCwd)
                guard refreshedFilesKeys.insert(key).inserted else { continue }
                await refreshWorkspaceFilesScoped(hostId: ctx.hostId, cwd: normCwd, force: false)

            case .review, .overview:
                guard let normCwd = Self.validNonHomeCwd(ctx.cwd) else { continue }
                let wsKey = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: ctx.hostId, cwd: normCwd)
                let staged = workbench.activeGitReviewStagedByWorkspaceKey[wsKey] ?? false
                let modeKey = OrbitMacWorkbenchDomainStore.gitReviewModeCacheKey(
                    hostId: ctx.hostId,
                    cwd: normCwd,
                    staged: staged
                )
                guard refreshedReviewKeys.insert(modeKey).inserted else { continue }
                await refreshGitReviewScoped(hostId: ctx.hostId, cwd: normCwd, staged: staged)

            case .fileViewer:
                guard let path = tab.targetId, !path.isEmpty else { continue }
                let previewKey = Self.filePreviewCacheKey(hostId: ctx.hostId, cwd: ctx.cwd, path: path)
                if ui.filePreviewsByKey[previewKey] == nil
                    || workbench.filePreviewErrorByKey[previewKey] != nil
                    || (isPrimary && (activeFilePreviewPath != path || activeFilePreview == nil)) {
                    _ = await loadFilePreviewReturning(
                        path: path,
                        hostId: ctx.hostId,
                        cwd: ctx.cwd,
                        updateActiveSingleton: isPrimary
                    )
                }

            case .board:
                guard let wsId = ctx.workspaceId, !wsId.isEmpty else { continue }
                let key = OrbitMacWorkbenchDomainStore.boardCacheKey(hostId: ctx.hostId, workspaceId: wsId)
                guard refreshedBoardKeys.insert(key).inserted else { continue }
                await refreshWorkspaceBoardScoped(hostId: ctx.hostId, workspaceId: wsId)

            case .artifacts:
                if refreshedArtifactHosts.insert(ctx.hostId).inserted {
                    await refreshArtifactsScoped(hostId: ctx.hostId, workspaceId: ctx.workspaceId)
                }
                if let artId = tab.targetId, !artId.isEmpty {
                    _ = await loadArtifactDetailForTab(artifactId: artId, version: nil, hostId: ctx.hostId)
                }

            case .scripts:
                guard let wsId = ctx.workspaceId, !wsId.isEmpty else { continue }
                let key = "\(ctx.hostId)::\(wsId)"
                guard refreshedScriptKeys.insert(key).inserted else { continue }
                await refreshWorkspaceScriptsScoped(hostId: ctx.hostId, workspaceId: wsId)

            case .terminal:
                guard refreshedTerminalHosts.insert(ctx.hostId).inserted else { continue }
                await fleet.refreshHostDetail(hostId: ctx.hostId, core: core)
                await reconcileTerminalPlaceholders(forHostId: ctx.hostId)

            case .subagent, .peerSplit:
                if tab.providerSubagentId == nil,
                   let targetAgent = ctx.agentId,
                   !targetAgent.isEmpty,
                   targetAgent != OrbitSessionScopeKey.draftAgentId {
                    let childScope = OrbitSessionScopeKey(hostId: ctx.hostId, agentId: targetAgent)
                    await hydrateAuxStageStore(scope: childScope, pinOwner: "inspector:\(tab.id)")
                } else {
                    await fleet.refreshHostDetail(hostId: ctx.hostId, core: core)
                }

            case .sideQuestion:
                let tKey = (tab.threadKey?.isEmpty == false) ? tab.threadKey! : "default"
                let ownerAgent = tab.parentAgentId ?? activeScope?.agentId ?? ""
                await loadSideQuestionThread(hostId: ctx.hostId, agentId: ownerAgent, threadKey: tKey)

            case .browser:
                break
            }
        }
    }

    public static func filePreviewCacheKey(hostId: String, cwd: String, path: String) -> String {
        let normCwd = OrbitMacWorkbenchDomainStore.normalizeCwd(cwd)
        let normPath = normalizeWorkspaceFilePath(path, cwd: normCwd)
        return "\(hostId)::\(normCwd)::\(normPath)"
    }

    public func filePreviewError(hostId: String? = nil, cwd: String? = nil, path: String) -> String? {
        let hid = hostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId ?? ""
        let resolvedCwd = cwd ?? activeCwd
        let key = Self.filePreviewCacheKey(hostId: hid, cwd: resolvedCwd, path: path)
        if let err = workbench.filePreviewErrorByKey[key] {
            return err
        }
        return workbench.filePreviewErrorByKey["\(hid)::\(resolvedCwd)::\(path)"]
    }

    @discardableResult
    public func loadFilePreviewReturning(
        path: String,
        hostId explicitHostId: String? = nil,
        cwd explicitCwd: String? = nil,
        updateActiveSingleton: Bool = true
    ) async -> FfiWorkspaceFile? {
        let resolvedHost = explicitHostId ?? fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let cwd = explicitCwd ?? activeCwd
        let normalizedPath = Self.normalizeWorkspaceFilePath(path, cwd: cwd)
        guard !normalizedPath.isEmpty else { return nil }

        guard let core = session?.core,
              let hostId = resolvedHost,
              !hostId.isEmpty else {
            let errKey = Self.filePreviewCacheKey(hostId: resolvedHost ?? "", cwd: cwd, path: normalizedPath)
            workbench.filePreviewErrorByKey[errKey] = OrbitL10n.tr("Connect a host first")
            return nil
        }

        let requestKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: normalizedPath)
        let rawKey = "\(hostId)::\(cwd)::\(path)"
        let startSessionGen = sessionGeneration
        let gen: UInt64
        if updateActiveSingleton {
            filePreviewGeneration &+= 1
            gen = filePreviewGeneration
            activeFilePreviewPath = normalizedPath
        } else {
            gen = filePreviewGeneration
        }

        // Coalesce identical concurrent file-preview loads per-`requestKey` so split-pane
        // `.fileViewer` tabs loading different files concurrently never cancel or clobber each other.
        if let existing = inFlightFilePreviewTasksByKey[requestKey] {
            let loaded = await existing.value
            if updateActiveSingleton,
               self.sessionGeneration == startSessionGen,
               self.filePreviewGeneration == gen,
               (self.fleet.selectedHostId ?? self.fleet.hosts.first?.hostId) == hostId,
               self.activeFilePreviewPath == normalizedPath {
                self.activeFilePreview = loaded
            }
            return loaded
        }

        workbench.filePreviewErrorByKey.removeValue(forKey: requestKey)
        if rawKey != requestKey {
            workbench.filePreviewErrorByKey.removeValue(forKey: rawKey)
        }

        let task = Task<FfiWorkspaceFile?, Never> { @MainActor [weak self] in
            let outcome: Result<FfiWorkspaceFile, Error> = await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                do {
                    return .success(try core.readWorkspaceFile(hostId: hostId, cwd: cwd, path: normalizedPath))
                } catch {
                    return .failure(error)
                }
            }
            guard let self else {
                return try? outcome.get()
            }
            self.inFlightFilePreviewTasksByKey.removeValue(forKey: requestKey)
            guard self.sessionGeneration == startSessionGen else {
                return try? outcome.get()
            }
            switch outcome {
            case let .success(loaded):
                self.workbench.filePreviewErrorByKey.removeValue(forKey: requestKey)
                if rawKey != requestKey {
                    self.workbench.filePreviewErrorByKey.removeValue(forKey: rawKey)
                }
                self.ui.cacheFilePreview(loaded, forKey: requestKey)
                let returnedKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: loaded.path)
                if returnedKey != requestKey {
                    self.ui.cacheFilePreview(loaded, forKey: returnedKey)
                }
                if rawKey != requestKey && rawKey != returnedKey {
                    self.ui.cacheFilePreview(loaded, forKey: rawKey)
                }
                if updateActiveSingleton,
                   self.filePreviewGeneration == gen,
                   (self.fleet.selectedHostId ?? self.fleet.hosts.first?.hostId) == hostId,
                   self.activeFilePreviewPath == normalizedPath {
                    self.activeFilePreview = loaded
                }
                return loaded
            case let .failure(error):
                let errMsg = error.localizedDescription
                self.lastActionError = errMsg
                self.workbench.filePreviewErrorByKey[requestKey] = errMsg
                if rawKey != requestKey {
                    self.workbench.filePreviewErrorByKey[rawKey] = errMsg
                }
                if updateActiveSingleton,
                   self.filePreviewGeneration == gen,
                   (self.fleet.selectedHostId ?? self.fleet.hosts.first?.hostId) == hostId,
                   self.activeFilePreviewPath == normalizedPath {
                    self.activeFilePreview = nil
                }
                return nil
            }
        }
        inFlightFilePreviewTasksByKey[requestKey] = task
        return await task.value
    }

    public func loadFilePreview(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async {
        _ = await loadFilePreviewReturning(path: path, hostId: hostId, cwd: cwd)
    }

    func applyFilePreviewAfterSave(_ file: FfiWorkspaceFile, hostId: String, cwd: String, path: String) {
        let key = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: path)
        ui.cacheFilePreview(file, forKey: key)
        if activeFilePreviewPath == path,
           (fleet.selectedHostId ?? fleet.hosts.first?.hostId) == hostId,
           OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd) {
            activeFilePreview = file
        }
    }

    func remapActiveFilePreviewAfterRename(hostId: String, cwd: String, oldPath: String, newPath: String) {
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        guard !cleanOld.isEmpty, cleanOld != cleanNew,
              (fleet.selectedHostId ?? fleet.hosts.first?.hostId) == hostId,
              OrbitPathLogic.areCanonicalPathsEqual(activeCwd, cwd),
              let curPath = activeFilePreviewPath,
              curPath == cleanOld || curPath.hasPrefix(cleanOld + "/") else {
            return
        }
        let suffix = String(curPath.dropFirst(cleanOld.count))
        let remappedPath = cleanNew + suffix
        activeFilePreviewPath = remappedPath
        let remappedKey = Self.filePreviewCacheKey(hostId: hostId, cwd: cwd, path: remappedPath)
        if let cached = ui.filePreviewsByKey[remappedKey] {
            activeFilePreview = cached
        } else if var preview = activeFilePreview {
            preview.path = remappedPath
            activeFilePreview = preview
        }
    }

    public var autocompleteAgentHandles: [(handle: String, title: String, hostName: String)] {
        guard let sidebar = fleet.sidebar else { return [] }
        let hostNamesById = Dictionary(uniqueKeysWithValues: fleet.hosts.map { ($0.hostId, $0.displayName) })
        var seen: Set<String> = []
        var result: [(handle: String, title: String, hostName: String)] = []
        func collect(_ items: [FfiSidebarConversation]) {
            for item in items {
                let candidate = (item.agent.handle?.isEmpty == false ? item.agent.handle : nil) ?? item.agent.agentId
                guard seen.insert("\(item.hostId):\(candidate)").inserted else { continue }
                let hostName = hostNamesById[item.hostId] ?? item.hostId
                result.append((candidate, item.agent.title, hostName))
            }
        }
        collect(sidebar.needsAttention)
        collect(sidebar.pinnedConversations)
        for project in sidebar.projects {
            collect(project.conversations)
            for workspace in project.workspaces {
                collect(workspace.conversations)
            }
            collect(project.unclassifiedConversations)
        }
        return result
    }

    /// Rejects any `file:` URL scheme (including single-slash `file:/etc/passwd`, `file://...`,
    /// or mixed-case `FILE:...`) so untrusted markdown/tool payloads never bypass workspace confinement.
    public static func isFileSchemeURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().hasPrefix("file:") {
            return true
        }
        return URL(string: trimmed)?.scheme?.lowercased() == "file"
    }

    /// Strict external-scheme allowlist for direct media previewing & external links: only `http`/`https`
    /// with a non-empty host and no embedded credentials may open directly (never `file:` or custom OS schemes).
    public static func isAllowedDirectRemoteMediaURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty,
              url.user == nil,
              url.password == nil else {
            return nil
        }
        return url
    }

    public func openMediaPreview(pathOrUrl: String, alt: String, mediaKind: String) {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Reject raw `file:` URLs emitted in model markdown (must resolve via workspace-confined
        // `core.resolveMediaUrl`, never bypassing host path sandboxing).
        if Self.isFileSchemeURL(trimmed) {
            showToast(OrbitL10n.tr("Blocked direct file:// media URL; use workspace-relative path"))
            return
        }

        // Direct remote HTTP(S) URLs can preview directly; all workspace/host paths resolve
        // through Orbit's workspace-confined loopback HTTP `206` Range media server off the main thread.
        if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
            let modality = OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: trimmed)
            let title = alt.isEmpty ? (direct.lastPathComponent.isEmpty ? trimmed : direct.lastPathComponent) : alt
            onPresentMediaPreview?(
                OrbitMacMediaPreviewItem(
                    sourcePathOrUrl: trimmed,
                    resolvedURL: direct,
                    displayTitle: title,
                    modality: modality,
                    mimeType: "",
                    hostId: fleet.selectedHostId,
                    cwd: activeCwd
                )
            )
            return
        }

        guard let core = session?.core,
              let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId else {
            showToast(OrbitL10n.tr("Connect a host to preview remote media"))
            return
        }
        let cwd = activeCwd
        Task { @MainActor [weak self] in
            do {
                let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: trimmed)
                }
                guard let self, let url = URL(string: resolved.url) else { return }
                let modality = OrbitMacMediaModality.classify(
                    mediaKind: resolved.modality.isEmpty ? mediaKind : resolved.modality,
                    mimeType: resolved.mimeType,
                    pathOrUrl: resolved.filename.isEmpty ? trimmed : resolved.filename
                )
                let title = !alt.isEmpty ? alt : (!resolved.filename.isEmpty ? resolved.filename : (trimmed as NSString).lastPathComponent)
                self.onPresentMediaPreview?(
                    OrbitMacMediaPreviewItem(
                        sourcePathOrUrl: trimmed,
                        resolvedURL: url,
                        displayTitle: title,
                        modality: modality,
                        mimeType: resolved.mimeType,
                        hostId: hostId,
                        cwd: cwd
                    )
                )
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    /// Resolves a multi-image attachment group off-main and presents all items together in the
    /// in-window Lightbox gallery so `←` / `→` arrows and the filmstrip glide seamlessly across them.
    public func openMediaGallery(
        entries: [(pathOrUrl: String, alt: String, mediaKind: String)],
        initialIndex: Int
    ) {
        guard !entries.isEmpty else { return }
        let clampedIndex = min(max(0, initialIndex), entries.count - 1)
        if entries.count == 1 {
            let single = entries[0]
            openMediaPreview(pathOrUrl: single.pathOrUrl, alt: single.alt, mediaKind: single.mediaKind)
            return
        }

        let core = session?.core
        let hostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId
        let cwd = activeCwd

        Task { @MainActor [weak self] in
            var resolvedItems: [OrbitMacMediaPreviewItem] = []
            var mappedInitialIndex = 0
            for (idx, entry) in entries.enumerated() {
                let trimmed = entry.pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !Self.isFileSchemeURL(trimmed) else { continue }
                if let direct = Self.isAllowedDirectRemoteMediaURL(trimmed) {
                    let modality = OrbitMacMediaModality.classify(mediaKind: entry.mediaKind, mimeType: "", pathOrUrl: trimmed)
                    let title = entry.alt.isEmpty ? (direct.lastPathComponent.isEmpty ? trimmed : direct.lastPathComponent) : entry.alt
                    if idx == clampedIndex { mappedInitialIndex = resolvedItems.count }
                    resolvedItems.append(
                        OrbitMacMediaPreviewItem(
                            sourcePathOrUrl: trimmed,
                            resolvedURL: direct,
                            displayTitle: title,
                            modality: modality,
                            mimeType: "",
                            hostId: hostId,
                            cwd: cwd
                        )
                    )
                    continue
                }
                guard let core, let hostId else { continue }
                if let resolved: FfiMediaUrl = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated, {
                    try core.resolveMediaUrl(hostId: hostId, cwd: cwd, path: trimmed)
                }), let url = URL(string: resolved.url) {
                    let modality = OrbitMacMediaModality.classify(
                        mediaKind: resolved.modality.isEmpty ? entry.mediaKind : resolved.modality,
                        mimeType: resolved.mimeType,
                        pathOrUrl: resolved.filename.isEmpty ? trimmed : resolved.filename
                    )
                    let title = !entry.alt.isEmpty
                        ? entry.alt
                        : (!resolved.filename.isEmpty ? resolved.filename : (trimmed as NSString).lastPathComponent)
                    if idx == clampedIndex { mappedInitialIndex = resolvedItems.count }
                    resolvedItems.append(
                        OrbitMacMediaPreviewItem(
                            sourcePathOrUrl: trimmed,
                            resolvedURL: url,
                            displayTitle: title,
                            modality: modality,
                            mimeType: resolved.mimeType,
                            hostId: hostId,
                            cwd: cwd
                        )
                    )
                }
            }
            guard let self, !resolvedItems.isEmpty else { return }
            let primary = resolvedItems[min(mappedInitialIndex, resolvedItems.count - 1)]
            let combined = OrbitMacMediaPreviewItem(
                id: primary.id,
                sourcePathOrUrl: primary.sourcePathOrUrl,
                resolvedURL: primary.resolvedURL,
                displayTitle: primary.displayTitle,
                modality: primary.modality,
                mimeType: primary.mimeType,
                hostId: primary.hostId,
                cwd: primary.cwd,
                previewURL: primary.previewURL,
                galleryItems: resolvedItems,
                initialIndex: mappedInitialIndex
            )
            self.onPresentMediaPreview?(combined)
        }
    }

    public func saveMediaItem(_ item: OrbitMacMediaPreviewItem, to destinationURL: URL) {
        let desktop = session?.desktop
        let inMemoryData = item.inMemoryImageData
        Task { @MainActor [weak self] in
            do {
                if let inMemory = inMemoryData, !inMemory.isEmpty {
                    try await Task.detached(priority: .utility) {
                        try inMemory.write(to: destinationURL, options: .atomic)
                    }.value
                } else if let desktop, let hostId = item.hostId, let cwd = item.cwd,
                          !item.sourcePathOrUrl.isEmpty,
                          !item.sourcePathOrUrl.hasPrefix("http://"),
                          !item.sourcePathOrUrl.hasPrefix("https://"),
                          !item.sourcePathOrUrl.hasPrefix("data:"),
                          !item.sourcePathOrUrl.hasPrefix("about:") {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                        try desktop.saveMediaFile(
                            hostId: hostId,
                            cwd: cwd,
                            path: item.sourcePathOrUrl,
                            destinationPath: destinationURL.path
                        )
                    }
                } else if item.resolvedURL.isFileURL {
                    try await Task.detached(priority: .utility) {
                        let data = try Data(contentsOf: item.resolvedURL)
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                } else {
                    let maxBytes = 100 * 1024 * 1024
                    let (data, response) = try await URLSession.shared.data(from: item.resolvedURL)
                    if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw NSError(
                            domain: "OrbitMediaSave",
                            code: http.statusCode,
                            userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                        )
                    }
                    guard data.count <= maxBytes else {
                        throw NSError(
                            domain: "OrbitMediaSave",
                            code: 413,
                            userInfo: [NSLocalizedDescriptionKey: "Media file exceeds 100 MB safety limit"]
                        )
                    }
                    try await Task.detached(priority: .utility) {
                        try data.write(to: destinationURL, options: .atomic)
                    }.value
                }
                self?.showToast("\(OrbitL10n.tr("Saved")) \(destinationURL.lastPathComponent)")
            } catch {
                self?.lastActionError = error.localizedDescription
                self?.showToast(error.localizedDescription)
            }
        }
    }

    public func runRemoteFirstFleetUpgradePreflight(targetVersion: String? = nil) async {
        guard let core = session?.core else {
            showToast(OrbitL10n.tr("Orbit Core is not ready yet"))
            return
        }
        let errors = await updater.runRemoteFirstFleetUpgradePreflight(
            core: core,
            hosts: fleet.hosts,
            targetVersion: targetVersion
        )
        if errors.isEmpty {
            showToast(OrbitL10n.tr("Remote fleet daemons are ready for desktop update"))
        } else {
            showToast(errors.joined(separator: " · "))
        }
    }

    public func clearFilePreview() {
        filePreviewGeneration &+= 1
        activeFilePreview = nil
        activeFilePreviewPath = nil
    }

    public func showToast(
        _ message: String,
        style: OrbitMacToast.Style = .info,
        actionLabel: String? = nil,
        actionKind: OrbitMacToast.ActionKind? = nil,
        durationSeconds: TimeInterval = 3.5
    ) {
        let toast = OrbitMacToast(
            message: message,
            style: style,
            actionLabel: actionLabel,
            actionKind: actionKind
        )
        toastBanner = message
        ui.activeToast = toast
        toastRemainingDuration = max(1.5, durationSeconds)
        toastScheduledAt = nil
        toastClearTask?.cancel()
        toastClearTask = nil
        if !isToastHoverPaused {
            scheduleToastAutoDismiss(toastId: toast.id, message: message, delaySeconds: toastRemainingDuration)
        }
    }

    /// Linear-style attention respect: hovering over a toast freezes its auto-dismiss timer so the
    /// user never loses an Undo button or error detail mid-read; moving away resumes cleanly.
    public func setToastHoverPaused(_ paused: Bool) {
        guard isToastHoverPaused != paused else { return }
        isToastHoverPaused = paused
        guard let active = ui.activeToast else {
            toastClearTask?.cancel()
            toastClearTask = nil
            toastScheduledAt = nil
            return
        }
        if paused {
            if let started = toastScheduledAt {
                let elapsed = Date().timeIntervalSince(started)
                toastRemainingDuration = max(1.2, toastRemainingDuration - elapsed)
            }
            toastClearTask?.cancel()
            toastClearTask = nil
            toastScheduledAt = nil
        } else {
            scheduleToastAutoDismiss(
                toastId: active.id,
                message: active.message,
                delaySeconds: max(1.2, toastRemainingDuration)
            )
        }
    }

    private func scheduleToastAutoDismiss(toastId: String, message: String, delaySeconds: TimeInterval) {
        toastClearTask?.cancel()
        toastScheduledAt = Date()
        let nanos = UInt64(max(0.5, delaySeconds) * 1_000_000_000)
        toastClearTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanos)
            } catch {
                return
            }
            guard let self, !self.isToastHoverPaused else { return }
            if self.ui.activeToast?.id == toastId {
                self.ui.activeToast = nil
            }
            if self.toastBanner == message {
                self.toastBanner = nil
            }
            self.toastScheduledAt = nil
        }
    }

    public func dismissToast() {
        toastClearTask?.cancel()
        toastClearTask = nil
        toastScheduledAt = nil
        isToastHoverPaused = false
        ui.activeToast = nil
        toastBanner = nil
    }

    public func handleDeepLink(_ url: URL) {
        guard bootState == .ready else {
            pendingDeepLinkURL = url
            return
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        if components.host == "session" {
            let queryItems = components.queryItems ?? []
            if let hostId = queryItems.first(where: { $0.name == "host_id" })?.value,
               let agentId = queryItems.first(where: { $0.name == "agent_id" })?.value,
               !hostId.isEmpty, !agentId.isEmpty {
                let seqParam = queryItems.first(where: { $0.name == "seq" })?.value.flatMap(UInt64.init)
                selectSession(hostId: hostId, agentId: agentId, jumpToSeq: seqParam)
            }
        } else if components.host == "pair" || url.absoluteString.lowercased().hasPrefix("orbit://pair") {
            let rawUri = url.absoluteString
            ui.pairingUriPrefill = rawUri
            requestedSettingsSection = .hosts
            onOpenSettingsRequested?(.hosts)
            showToast(OrbitL10n.tr("Pairing link ready in Hosts settings"), style: .info)
        }
    }

    // MARK: - Decoupled Coalescing Event Drains (Dedicated `.userInteractive` Streaming Lane + Metadata Lane)

    private func enqueueInvalidationBatch(_ batch: OrbitCoreInvalidationBatch) {
        guard session != nil else { return }

        // 1. Route timeline deltas to an isolated fast-path drain loop so slow `.utility` RPCs
        //    (git status, draft sync, account slots, remote file reads) can NEVER head-of-line
        //    block 30Hz Stage streaming.
        if !batch.timelines.isEmpty {
            for (k, v) in batch.timelines {
                pendingTimelineInvalidations[k] = max(pendingTimelineInvalidations[k] ?? 0, v)
            }
            if timelineDrainTask == nil {
                timelineDrainToken &+= 1
                let token = timelineDrainToken
                timelineDrainTask = Task { @MainActor [weak self] in
                    await self?.drainPendingTimelineInvalidationsLoop(token: token)
                }
            }
        }

        // 2. Route Fleet / Host / UI Prefs / Git / Terminal / Draft invalidations to metadata drain.
        var hasMetadataWork = false
        if let fleetRev = batch.fleetRevision {
            pendingInvalidationBatch.fleetRevision = max(pendingInvalidationBatch.fleetRevision ?? 0, fleetRev)
            hasMetadataWork = true
        }
        if let prefsRev = batch.uiPreferencesRevision {
            pendingInvalidationBatch.uiPreferencesRevision = max(pendingInvalidationBatch.uiPreferencesRevision ?? 0, prefsRev)
            hasMetadataWork = true
        }
        for (k, v) in batch.hosts {
            pendingInvalidationBatch.hosts[k] = max(pendingInvalidationBatch.hosts[k] ?? 0, v)
            hasMetadataWork = true
        }
        for (k, v) in batch.gitWorkspaces {
            pendingInvalidationBatch.gitWorkspaces[k] = max(pendingInvalidationBatch.gitWorkspaces[k] ?? 0, v)
            hasMetadataWork = true
        }
        for (k, v) in batch.terminals {
            pendingInvalidationBatch.terminals[k] = max(pendingInvalidationBatch.terminals[k] ?? 0, v)
            hasMetadataWork = true
        }
        for (k, v) in batch.composerDrafts {
            pendingInvalidationBatch.composerDrafts[k] = max(pendingInvalidationBatch.composerDrafts[k] ?? 0, v)
            hasMetadataWork = true
        }

        guard hasMetadataWork, invalidationDrainTask == nil else { return }
        invalidationDrainToken &+= 1
        let token = invalidationDrainToken
        invalidationDrainTask = Task { @MainActor [weak self] in
            await self?.drainPendingInvalidationsLoop(token: token)
        }
    }

    private func drainPendingTimelineInvalidationsLoop(token: UInt64) async {
        defer {
            if timelineDrainToken == token {
                timelineDrainTask = nil
            }
        }
        while !Task.isCancelled, let core = session?.core, !pendingTimelineInvalidations.isEmpty {
            let timelines = pendingTimelineInvalidations
            pendingTimelineInvalidations.removeAll(keepingCapacity: true)

            var timelineBatch = OrbitCoreInvalidationBatch()
            timelineBatch.timelines = timelines
            await stagePool.applyInvalidation(timelineBatch, core: core, primaryScope: activeScope)
            guard !Task.isCancelled, session != nil else { return }
            syncActiveStageScalarsOnly()
        }
    }

    private func drainPendingInvalidationsLoop(token: UInt64) async {
        defer {
            if invalidationDrainToken == token {
                invalidationDrainTask = nil
            }
        }
        while !Task.isCancelled, let core = session?.core, !pendingInvalidationBatch.isEmpty {
            let batch = pendingInvalidationBatch
            pendingInvalidationBatch = OrbitCoreInvalidationBatch()

            let fleetTouched = batch.fleetRevision != nil || !batch.hosts.isEmpty

            // 1. Hydrate UI preferences BEFORE `fleet.applyInvalidation` so `fleet.refreshSidebar`
            //    always snapshots the newly synced `sort` / `filter` instead of stale values.
            var sidebarQueryParamsChanged = false
            if batch.uiPreferencesRevision != nil {
                sidebarQueryParamsChanged = await hydrateSidebarUiPreferences(core: core)
                guard !Task.isCancelled, session != nil else { return }
            }

            // 2. Run fleet overview/sidebar/hostDetail refreshes concurrently with draft sync.
            await withTaskGroup(of: Void.self) { group in
                if fleetTouched {
                    group.addTask { @MainActor in
                        await self.fleet.applyInvalidation(batch, core: core)
                    }
                } else if sidebarQueryParamsChanged {
                    group.addTask { @MainActor in
                        await self.fleet.refreshSidebar(core: core)
                    }
                }
                if !batch.composerDrafts.isEmpty {
                    group.addTask { @MainActor in
                        await self.handleComposerDraftInvalidations(batch.composerDrafts, core: core)
                    }
                }
            }
            guard !Task.isCancelled, session != nil else { return }

            if !batch.terminals.isEmpty {
                var touchedTerminalHosts = Set<String>()
                for key in batch.terminals.keys where !key.hostId.isEmpty {
                    touchedTerminalHosts.insert(key.hostId)
                }
                for hostId in touchedTerminalHosts {
                    workbench.terminalRevisionByHost[hostId, default: 0] &+= 1
                }
            }

            if fleetTouched {
                // Prune removed hosts from unbounded host-keyed caches.
                let liveHostIds = Set(fleet.hosts.map(\.hostId))
                if !liveHostIds.isEmpty {
                    remoteDraftSnapshotSeqByHost = remoteDraftSnapshotSeqByHost.filter { liveHostIds.contains($0.key) }
                    remoteSyncedComposerScopesByHost = remoteSyncedComposerScopesByHost.filter { liveHostIds.contains($0.key) }
                    if let sHost = ui.settingsHostId, !liveHostIds.contains(sHost) {
                        ui.settingsHostId = fleet.selectedHostId ?? fleet.hosts.first?.hostId
                    }
                }

                // Reconcile cold-launch / live-snapshot selection against live fleet (Bug 1).
                reconcileActiveScopeWithLiveFleet()

                var touchedHostIds = Set(batch.hosts.keys.filter { !$0.isEmpty })
                if batch.fleetRevision != nil {
                    for hid in fleet.hostDetailsById.keys {
                        touchedHostIds.insert(hid)
                    }
                }
                for hostId in touchedHostIds {
                    await syncHostWorkbenchProjections(forHostId: hostId, core: core)
                    guard !Task.isCancelled, session != nil else { return }
                }
                syncActiveWorkbenchSingletonsFromCaches()

                await withTaskGroup(of: Void.self) { group in
                    group.addTask { @MainActor in
                        await self.reconcileOnlineDraftSyncHosts(core: core)
                    }
                    group.addTask { @MainActor in
                        await self.refreshPersonalAgentBriefing(openIfDiscovered: false)
                    }
                }
                guard !Task.isCancelled, session != nil else { return }
            }

            // If late-arriving synced UI preferences re-collapsed the active session's parent
            // project/workspace, keep the active session revealed in the sidebar.
            if batch.uiPreferencesRevision != nil, let scope = activeScope {
                revealSessionInSidebar(hostId: scope.hostId, agentId: scope.agentId, persistExpansion: false)
            }

            // When `HostChanged` arrives for the active host, only refresh the active stage store
            // if structural agent fields actually changed (ignore pure per-token `latestSeq` echoes).
            if let scope = activeScope,
               batch.hosts[scope.hostId] != nil,
               pendingTimelineInvalidations[OrbitCoreInvalidationBatch.TimelineKey(hostId: scope.hostId, agentId: scope.agentId)] == nil,
               let activeStage = stagePool.existingStoreUntracked(for: scope) {
                let latestHostAgent = fleet.hostDetailsById[scope.hostId]?.agents.first(where: { $0.agentId == scope.agentId })
                if let latestHostAgent, !OrbitStageStore.agentCardEqualsStructurally(latestHostAgent, activeStage.agentCard) {
                    await activeStage.refreshDelta(core: core)
                    guard !Task.isCancelled, session != nil else { return }
                }
            }

            if !batch.gitWorkspaces.isEmpty {
                await drainGitWorkspaceInvalidations(batch.gitWorkspaces, core: core)
                guard !Task.isCancelled, session != nil else { return }
            }

            syncDerivedActiveState()

            // Gate approval & non-approval notification scans strictly to fleet/host metadata batches.
            if fleetTouched && (fleet.totalPendingApprovals > 0 || activeStageStore?.pendingPermissions.isEmpty == false) {
                dispatchNewApprovalNotificationsIfNeeded()
            }
            if fleetTouched {
                scanNonApprovalNotificationTransitions()
            }
        }
    }

    private func reconcileActiveScopeWithLiveFleet() {
        guard hasCompletedInitialBootstrap, workspacePanel == .conversation, !isDraftNewSession else { return }
        if activeScope == nil {
            if fleet.sidebar != nil {
                autoSelectInitialSessionIfNeeded()
            }
            return
        }
        guard let scope = activeScope,
              let hostDetail = fleet.hostDetailsById[scope.hostId],
              let hostCard = fleet.hosts.first(where: { $0.hostId == scope.hostId }),
              (hostCard.connectionState == .onlineDirect || hostCard.connectionState == .onlineRelay) else {
            return
        }
        // If a cold-launch SQLite-cached conversation was archived or removed on another device
        // while this app was closed, fall back to a live visible conversation so Stage & Sidebar stay in sync.
        let stillActive = hostDetail.agents.contains {
            $0.agentId == scope.agentId && $0.archivedAtRfc3339 == nil
        }
        if !stillActive && !scope.agentId.hasPrefix("opt_") {
            selectSessionTask?.cancel()
            selectSessionTask = nil
            stagePool.unpin(scope)
            stagePool.evict(scope)
            fleet.selectSession(hostId: scope.hostId, agentId: nil)
            sidePanel.setActiveScope(hostId: nil, agentId: nil)
            activeStageStore = nil
            autoSelectInitialSessionIfNeeded()
        }
    }

    private static func isConversationActiveUnderUnreadFilter(_ conv: FfiSidebarConversation) -> Bool {
        let a = conv.agent
        return a.isRunning
            || a.hasBackgroundTasks
            || a.hasArmedTimers
            || a.hasRunningSubagents
            || a.hasPendingAsyncWork
            || a.isAwaitingPermission
    }

    public func autoSelectInitialSessionIfNeeded() {
        guard workspacePanel == .conversation, activeScope == nil, !isDraftNewSession else { return }
        let sidebar = fleet.sidebar
        let isActiveUnreadOnly = fleet.filter == .activeUnread

        func isSelectable(_ item: FfiSidebarConversation) -> Bool {
            guard OrbitMacSidebarPresentation.isVisibleSidebarCard(item.agent) else { return false }
            // Under `.activeUnread`, auto-selecting an idle unread conversation triggers `markAgentRead`
            // which immediately evicts it from the filtered sidebar! Prefer actively-running threads.
            if isActiveUnreadOnly {
                return Self.isConversationActiveUnderUnreadFilter(item)
            }
            return true
        }

        if let firstAttention = sidebar?.needsAttention.first(where: isSelectable) {
            selectSession(hostId: firstAttention.hostId, agentId: firstAttention.agent.agentId)
            return
        }
        if let firstPinned = sidebar?.pinnedConversations.first(where: isSelectable) {
            selectSession(hostId: firstPinned.hostId, agentId: firstPinned.agent.agentId)
            return
        }

        let projects = sidebar?.projects ?? []
        // First pass: prefer an already-expanded project & uncollapsed workspace so cold launch
        // lands directly on a visible row without mutating user collapse state unnecessarily.
        for project in projects where !isProjectCollapsed(project) {
            if let conv = project.unclassifiedConversations.first(where: isSelectable) {
                selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                return
            }
            for ws in project.workspaces where !collapsedWorkspaceIds.contains(ws.workspaceId) {
                if let conv = ws.conversations.first(where: isSelectable) {
                    selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                    return
                }
            }
            if project.unclassifiedConversations.isEmpty && project.workspaces.isEmpty,
               let conv = project.conversations.first(where: isSelectable) {
                selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                return
            }
        }

        // Second pass: if all non-empty projects/workspaces are collapsed, select the first
        // conversation across all projects; `selectSession` -> `revealSessionInSidebar` expands its parent.
        for project in projects {
            if let conv = project.unclassifiedConversations.first(where: isSelectable)
                ?? project.conversations.first(where: isSelectable)
                ?? project.workspaces.lazy.compactMap({ $0.conversations.first(where: isSelectable) }).first {
                selectSession(hostId: conv.hostId, agentId: conv.agent.agentId)
                return
            }
        }

        if let firstHost = fleet.hosts.first {
            startNewSessionDraft(hostId: firstHost.hostId, cwd: "~")
        }
    }

    private static func defaultTitle(for kind: OrbitSidePanelTabKind) -> String {
        switch kind {
        case .review: return OrbitL10n.tr("Review")
        case .files: return OrbitL10n.tr("Files")
        case .fileViewer: return OrbitL10n.tr("File")
        case .terminal: return OrbitL10n.tr("Terminal")
        case .subagent: return OrbitL10n.tr("Subagent")
        case .peerSplit: return OrbitL10n.tr("Peer")
        case .sideQuestion: return OrbitL10n.tr("Side Question")
        case .board: return OrbitL10n.tr("Board")
        case .scripts: return OrbitL10n.tr("Scripts")
        case .artifacts: return OrbitL10n.tr("Artifacts")
        case .browser: return OrbitL10n.tr("Browser")
        case .overview: return OrbitL10n.tr("Overview")
        }
    }

    public static func resolveOrbitHomeDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["ORBIT_HOME"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".orbit", isDirectory: true)
    }
}
