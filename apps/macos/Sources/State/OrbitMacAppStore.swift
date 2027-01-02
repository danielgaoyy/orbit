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
    /// Posted synchronously on the main actor after `workspacePanel`, `isDraftNewSession`,
    /// `activeScope`, or `activeStageStore` transitions so AppKit Stage containers snap their
    /// Overview column and Launchpad geometry in the exact same RunLoop tick (before SwiftUI
    /// paints a single frame at the wrong width).
    public static let stageContextDidChangeNotification = Notification.Name(
        "OrbitMacStageContextDidChange"
    )

    public let fleet = OrbitFleetStore()
    public let stagePool = OrbitStageStorePool(maxActiveStores: 12, defaultTurnLimit: 24)
    public let composer = OrbitComposerDomainStore()
    public let composerParity = OrbitMacComposerParityState()
    public let sidePanel = OrbitSidePanelScopeStore()
    public let updater = OrbitMacUpdaterController()
    public let ui = OrbitMacUIState()
    public let workbench = OrbitMacWorkbenchDomainStore()
    public let notifications = OrbitMacNotificationState()
    public let shortcuts = OrbitMacShortcutStore()
    public let sidebarPrefs = OrbitMacSidebarExtraPrefs()

    public internal(set) var activeStageStore: OrbitStageStore?
    public internal(set) var sidebarScrollToSelectedNonce: UInt64 = 0
    public internal(set) var activeRepoIsGit: Bool = false
    public internal(set) var isActiveSessionPersonalRouter: Bool = false
    public internal(set) var activeAgentBusy: Bool = false
    public internal(set) var cachedActiveSessionHasDockGoal: Bool = false
    public internal(set) var activeCwdScalar: String = "~"
    public internal(set) var cachedActiveSubagentSummaries: [OrbitActiveSubagentMiniSummary] = []
    public internal(set) var cachedTotalArchivedCount: Int = 0
    public internal(set) var cachedOrganizeStatusByProjectKey: [String: FfiWorkspaceOrganizeStatus] = [:]
    public internal(set) var latestCompactionSeqByScopeKey: [String: UInt64] = [:]
    public internal(set) var sessionTelemetryByScopeKey: [String: FfiSessionTelemetrySnapshot] = [:]
    public internal(set) var cachedHiddenOverviewIndicatorTone: OrbitOverviewIndicatorTone = .none
    public internal(set) var bootState: BootState = .idle
    public internal(set) var localDaemonSyncResult: FfiLocalDaemonSyncResult?
    public internal(set) var activeDbURL: URL?
    public internal(set) var masterKeySource: OrbitKeychain.MasterKeySource?
    public internal(set) var isUsingIsolatedDevDatabase: Bool = false
    public internal(set) var isDraftNewSession: Bool = false
    public internal(set) var workspacePanel: WorkspacePanel = .conversation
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

    var resolvedActiveWorkspaceCacheKey: String {
        let hid = resolvedWorkbenchHostId() ?? ""
        let norm = OrbitMacWorkbenchDomainStore.normalizeCwd(activeCwd)
        guard !hid.isEmpty || !norm.isEmpty else { return "__fallback__" }
        return OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: norm)
    }

    public var activeGitStashes: [GitStashEntry] {
        get { workbench.gitStashesByWorkspaceKey[resolvedActiveWorkspaceCacheKey] ?? [] }
        set { workbench.gitStashesByWorkspaceKey[resolvedActiveWorkspaceCacheKey] = newValue }
    }

    public var activeGitConflicts: [GitConflictFile] {
        get { workbench.gitConflictsByWorkspaceKey[resolvedActiveWorkspaceCacheKey] ?? [] }
        set { workbench.gitConflictsByWorkspaceKey[resolvedActiveWorkspaceCacheKey] = newValue }
    }

    var _fallbackActiveTerminalId: String?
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
    var _fallbackInstalledPlugins: [FfiInstalledPlugin] = []
    var _fallbackSandboxPolicy: FfiSandboxPolicy?
    var _fallbackTaskRoutingPolicyJson: String = ""
    var _fallbackVoiceConfigJson: String = ""
    var _fallbackCliHarnessesJson: String = ""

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
    public internal(set) var slashCommands: [FfiSlashCommand] = []
    public internal(set) var slashCommandsVersion: UInt64 = 0
    public internal(set) var activeFilePreview: FfiWorkspaceFile?
    public internal(set) var activeFilePreviewPath: String?
    public internal(set) var toastBanner: String?
    public internal(set) var lastActionError: String?
    public internal(set) var attachmentsByDraftKey: [String: [OrbitMacComposerAttachment]] = [:]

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
    /// Tracks highest seq marked read/seen per session so active visible sessions auto-clear
    /// finished blue dots without spamming duplicate FFI RPCs.
    @ObservationIgnored
    var lastMarkedSeenSeqByScope: [OrbitSessionScopeKey: UInt64] = [:]
    @ObservationIgnored
    var lastAutoMarkReadAtByScope: [OrbitSessionScopeKey: Date] = [:]
    /// Stores `latestSeq` when a user explicitly clicks "Mark as Unread", suppressing automatic
    /// read-clearing when leaving the thread until the user re-selects it or a newer seq arrives.
    @ObservationIgnored
    var manualUnreadSuppressedAutoReadScopes: [OrbitSessionScopeKey: UInt64] = [:]
    @ObservationIgnored
    var sessionTelemetryOrder: [String] = []
    @ObservationIgnored
    var sessionTelemetryRefreshTaskByScopeKey: [String: Task<Void, Never>] = [:]

    func storeSessionTelemetry(_ snapshot: FfiSessionTelemetrySnapshot, forScopeKey scopeKey: String) {
        if sessionTelemetryByScopeKey[scopeKey] == snapshot {
            return
        }
        sessionTelemetryByScopeKey[scopeKey] = snapshot
        sessionTelemetryOrder.removeAll(where: { $0 == scopeKey })
        sessionTelemetryOrder.append(scopeKey)
        if sessionTelemetryOrder.count > 48 {
            let overflow = sessionTelemetryOrder.count - 48
            let evicted = Array(sessionTelemetryOrder.prefix(overflow))
            sessionTelemetryOrder.removeFirst(overflow)
            for oldKey in evicted where oldKey != scopeKey {
                sessionTelemetryByScopeKey.removeValue(forKey: oldKey)
            }
        }
    }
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
    var settingsRefreshGenerationByResource: [String: UInt64] = [:]
    @ObservationIgnored
    var composerDraftSyncTaskByWireKey: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var composerDraftSyncGenerationByWireKey: [String: UInt64] = [:]
    @ObservationIgnored
    var composerDraftSyncPendingImmediateByWireKey: [String: Bool] = [:]
    @ObservationIgnored
    var workspaceFilesLoadedKey: String? = nil
    @ObservationIgnored
    var workspaceFilesLoadingKey: String? = nil
    @ObservationIgnored
    var inFlightFilePreviewTasksByKey: [String: Task<FfiWorkspaceFile?, Never>] = [:]
    @ObservationIgnored
    var hasCompletedInitialBootstrap: Bool = false
    @ObservationIgnored
    var invalidationDrainToken: UInt64 = 0
    @ObservationIgnored
    var timelineDrainToken: UInt64 = 0
    @ObservationIgnored
    var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored
    var backgroundSoftTrimTask: Task<Void, Never>?
    @ObservationIgnored
    var idleMaintenanceTask: Task<Void, Never>?
    @ObservationIgnored
    var reconciledOptimisticPairsByHost: [String: Set<String>] = [:]
    @ObservationIgnored
    var replacedOptimisticAgentMapByHost: [String: [String: String]] = [:]

    public var draftProvider: FfiProviderKind = .claudeCode
    public var draftAcpAgentId: String? = nil
    public var draftModel: String? = nil
    public var draftEffort: FfiReasoningEffort? = nil
    public var draftFastMode: Bool = false
    public var draftMode: FfiSessionMode = .acceptEdits
    public var draftCwd: String = "~" {
        didSet {
            guard oldValue != draftCwd else { return }
            let nextCwd = activeCwd
            if activeCwdScalar != nextCwd {
                activeCwdScalar = nextCwd
            }
        }
    }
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
    var eventBridge: OrbitCoreEventBridge?
    @ObservationIgnored
    var appLifecycleSequence: UInt64 = 0
    @ObservationIgnored
    var isAppCoreInBackground: Bool = false
    @ObservationIgnored
    var appLifecycleTask: Task<Void, Never>?
    @ObservationIgnored
    var pendingInvalidationBatch = OrbitCoreInvalidationBatch()
    @ObservationIgnored
    var invalidationDrainTask: Task<Void, Never>?
    @ObservationIgnored
    var pendingTimelineInvalidations: [OrbitCoreInvalidationBatch.TimelineKey: UInt64] = [:]
    @ObservationIgnored
    var timelineDrainTask: Task<Void, Never>?
    @ObservationIgnored
    var lastObservedActiveStagePermissionCount: Int = 0
    @ObservationIgnored
    var lastObservedActiveAuxRevision: UInt64 = .max
    @ObservationIgnored
    var lastObservedActiveStageScopeKey: String = ""
    @ObservationIgnored
    var lastObservedActiveInsightsSubagents: [FfiSessionSubagentEntry] = []
    @ObservationIgnored
    var selectSessionTask: Task<Void, Never>?
    @ObservationIgnored
    var hoverPrewarmTask: Task<Void, Never>?
    @ObservationIgnored
    var hoverPrewarmScope: OrbitSessionScopeKey?
    @ObservationIgnored
    var bootPrewarmTask: Task<Void, Never>?
    @ObservationIgnored
    var inFlightPrewarmScopes: Set<OrbitSessionScopeKey> = []
    @ObservationIgnored
    var inFlightPrewarmLanes: [OrbitSessionScopeKey: OrbitCoreLane] = [:]
    @ObservationIgnored
    var sidebarSearchTask: Task<Void, Never>?
    @ObservationIgnored
    var toastClearTask: Task<Void, Never>?
    @ObservationIgnored
    var toastRemainingDuration: TimeInterval = 3.5
    @ObservationIgnored
    var toastScheduledAt: Date?
    public internal(set) var isToastHoverPaused: Bool = false
    @ObservationIgnored
    var inspectorRefreshGenerationByTabKey: [String: UInt64] = [:]
    @ObservationIgnored
    var filePreviewGeneration: UInt64 = 0
    @ObservationIgnored
    var briefingRefreshGeneration: UInt64 = 0
    @ObservationIgnored
    var pendingDeepLinkURL: URL?

    public init() {
        workbench.ownerStore = self
        sidePanel.onScopesEvicted = { [weak self] evictedScopes in
            guard let self else { return }
            for scope in evictedScopes {
                let scopeKey = scope.storageKey
                self.workbench.cleanupScopeState(scopeKey: scopeKey)
                OrbitMacBrowserSurfaceRegistry.shared.evictScope(prefix: "\(scopeKey)::browser::")
            }
        }
    }

    static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Validates a non-blank POSIX path while preserving intentional trailing spaces (`apps/AGENTS.md` §3).
    static func nonEmptyPath(_ raw: String?) -> String? {
        guard let raw, !raw.allSatisfy(\.isWhitespace) else { return nil }
        var cleaned = raw
        if cleaned.hasPrefix("\n") || cleaned.hasPrefix("\r") || cleaned.hasSuffix("\n") || cleaned.hasSuffix("\r") {
            cleaned = cleaned.trimmingCharacters(in: .newlines)
        }
        return cleaned.isEmpty ? nil : cleaned
    }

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
    func syncActiveStageScalarsOnly() {
        let nextBusy = isActiveAgentBusy
        if activeAgentBusy != nextBusy {
            activeAgentBusy = nextBusy
        }
        let nextAwaiting = isActiveAgentAwaitingDecision
        if composer.isAwaitingDecision != nextAwaiting {
            composer.isAwaitingDecision = nextAwaiting
        }
        let nextHasDockGoal: Bool = {
            guard !isDraftNewSession, let scope = activeScope else { return false }
            return dockGoalForSession(hostId: scope.hostId, agentId: scope.agentId) != nil
        }()
        if cachedActiveSessionHasDockGoal != nextHasDockGoal {
            cachedActiveSessionHasDockGoal = nextHasDockGoal
        }
        let permCount = activeStageStore?.pendingPermissions.count ?? 0
        if permCount > lastObservedActiveStagePermissionCount {
            dispatchNewApprovalNotificationsIfNeeded()
        }
        lastObservedActiveStagePermissionCount = permCount
        if let activeScope = activeStageStore?.scope {
            recordLatestCompactionSeq(for: activeScope)
        }
        let activeAuxRev = activeStageStore?.auxRevision ?? 0
        let activeScopeKey = activeStageStore?.scope.storageKey ?? ""
        if activeScopeKey != lastObservedActiveStageScopeKey
            || activeAuxRev != lastObservedActiveAuxRevision {
            lastObservedActiveStageScopeKey = activeScopeKey
            lastObservedActiveAuxRevision = activeAuxRev
            let insightsSubagents = activeStageStore?.insights?.subagents ?? []
            if insightsSubagents != lastObservedActiveInsightsSubagents {
                lastObservedActiveInsightsSubagents = insightsSubagents
                let nextSummaries = computeActiveSubagentMiniSummaries()
                if cachedActiveSubagentSummaries != nextSummaries {
                    cachedActiveSubagentSummaries = nextSummaries
                }
            }
        }
    }

    /// Synchronizes narrow derived scalar observables only when values actually change,
    /// preventing coarse cross-surface `@Observable` invalidations.
    /// Pass `includeFleetWideAggregates: false` on hot session switches so switching between
    /// conversations avoids scanning every agent across all hosts for archived/organize aggregates.
    public func syncDerivedActiveState(includeFleetWideAggregates: Bool = true) {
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
        let nextHasDockGoal: Bool = {
            guard !isDraftNewSession, let scope = activeScope else { return false }
            return dockGoalForSession(hostId: scope.hostId, agentId: scope.agentId) != nil
        }()
        if cachedActiveSessionHasDockGoal != nextHasDockGoal {
            cachedActiveSessionHasDockGoal = nextHasDockGoal
        }
        if includeFleetWideAggregates {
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
        }
        let nextActiveCwd = activeCwd
        if activeCwdScalar != nextActiveCwd {
            activeCwdScalar = nextActiveCwd
        }
        let nextIndicatorTone = computeHiddenOverviewIndicatorTone()
        if cachedHiddenOverviewIndicatorTone != nextIndicatorTone {
            cachedHiddenOverviewIndicatorTone = nextIndicatorTone
        }
        lastObservedActiveStageScopeKey = activeStageStore?.scope.storageKey ?? ""
        lastObservedActiveAuxRevision = activeStageStore?.auxRevision ?? 0
        lastObservedActiveInsightsSubagents = activeStageStore?.insights?.subagents ?? []
        let nextSubagentSummaries = computeActiveSubagentMiniSummaries()
        if cachedActiveSubagentSummaries != nextSubagentSummaries {
            cachedActiveSubagentSummaries = nextSubagentSummaries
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
        let stageCard = activeStageStore?.agentCard

        // Skip O(All Hosts × All Agents) fleet scan when Rust's `agentCard.hasRunningSubagents`
        // already confirms zero live subagents and no host has pending approvals.
        let needsFleetSubagentScan = (stageCard?.hasRunningSubagents ?? true)
            || fleet.totalPendingApprovals > 0
        var hasRunningSubagent = false
        if needsFleetSubagentScan {
            for (detailHostId, detail) in fleet.hostDetailsById {
                for agent in detail.agents where agent.archivedAtRfc3339 == nil && agent.parentAgentId == scope.agentId {
                    let effectiveParentHost = (agent.parentHostId?.isEmpty == false) ? agent.parentHostId! : detailHostId
                    guard effectiveParentHost == scope.hostId else {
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

    public func availableProviders(forHostId hostId: String?) -> [FfiProviderKind] {
        guard let hid = hostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty else {
            return []
        }
        if let detailProviders = fleet.hostDetailsById[hid]?.host.availableProviders, !detailProviders.isEmpty {
            return detailProviders
        }
        return fleet.hosts.first(where: { $0.hostId == hid })?.availableProviders ?? []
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
        let provider = effectiveComposerProvider
        let catalog = activeProviderCatalog
        let normalizedModelId: String? = modelId == "default" ? nil : modelId
        let targetSpec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: normalizedModelId, catalog: catalog)
        let resolvedEffort = OrbitMacComposerLogic.resolveEffectiveEffort(
            spec: targetSpec,
            provider: provider,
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
    /// Pass `targetScope` to mutate a Subagent or Mission Peer session without affecting Main Stage.
    public func selectComposerModelAndEffort(
        provider explicitProvider: FfiProviderKind? = nil,
        modelId: String,
        effort: FfiReasoningEffort?,
        fastMode explicitFastMode: Bool? = nil,
        targetScope: OrbitSessionScopeKey? = nil
    ) {
        let resolvedScope = targetScope ?? activeScope
        let scopedAgent: FfiAgentCard? = {
            if let targetScope {
                return stagePool.existingStore(for: targetScope)?.agentCard
                    ?? fleet.hostDetailsById[targetScope.hostId]?.agents.first(where: { $0.agentId == targetScope.agentId })
            }
            return activeAgent
        }()
        let effectiveProvider: FfiProviderKind = {
            if let scopedAgent {
                return scopedAgent.provider
            }
            if let explicitProvider {
                return explicitProvider
            }
            return effectiveComposerProvider
        }()
        let catalogs = resolvedScope.map { providerCatalogs(forHostId: $0.hostId) } ?? activeProviderCatalogs
        let catalog = catalogs.first(where: { $0.provider == effectiveProvider })
        let normalizedModelId: String? = modelId == "default" ? nil : modelId
        let targetSpec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: normalizedModelId, catalog: catalog)
        let resolvedEffort = OrbitMacComposerLogic.resolveEffectiveEffort(
            spec: targetSpec,
            provider: effectiveProvider,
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
            return scopedAgent?.fastMode ?? draftFastMode
        }()

        if let scope = resolvedScope, let core = session?.core {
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
                await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
        } else if targetScope == nil {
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
                await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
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

    public func setComposerFastMode(
        _ enabled: Bool,
        targetScope: OrbitSessionScopeKey? = nil
    ) {
        if let targetScope {
            guard let core = session?.core else { return }
            let scopedAgent = stagePool.existingStore(for: targetScope)?.agentCard
                ?? fleet.hostDetailsById[targetScope.hostId]?.agents.first(where: { $0.agentId == targetScope.agentId })
            if let scopedAgent {
                let catalog = providerCatalogs(forHostId: targetScope.hostId)
                    .first(where: { $0.provider == scopedAgent.provider })
                let spec = OrbitMacComposerLogic.resolveActiveModelSpec(modelId: scopedAgent.model, catalog: catalog)
                guard OrbitMacComposerLogic.modelSupportsFastMode(provider: scopedAgent.provider, spec: spec) else {
                    return
                }
            }
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setAgentFastMode(hostId: targetScope.hostId, agentId: targetScope.agentId, fastMode: enabled)
                }
                guard let self, self.session != nil else { return }
                await self.refreshAndReconcileHostDetail(hostId: targetScope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: targetScope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
            return
        }
        guard effectiveComposerSupportsFastMode else { return }
        if let scope = activeScope, let core = session?.core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setAgentFastMode(hostId: scope.hostId, agentId: scope.agentId, fastMode: enabled)
                }
                guard let self, self.session != nil else { return }
                await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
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

    public func selectComposerMode(
        _ mode: FfiSessionMode,
        targetScope: OrbitSessionScopeKey? = nil
    ) {
        let normalized = OrbitMacComposerLogic.normalizePermissionMode(mode)
        if let scope = targetScope ?? activeScope, let core = session?.core {
            Task { @MainActor [weak self] in
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.setSessionMode(hostId: scope.hostId, agentId: scope.agentId, mode: normalized)
                }
                guard let self, self.session != nil else { return }
                await self.refreshAndReconcileHostDetail(hostId: scope.hostId, core: core)
                if let stage = self.stagePool.existingStore(for: scope) {
                    await stage.refreshDelta(core: core)
                }
                self.syncDerivedActiveState()
            }
        } else if targetScope == nil {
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
            await self.refreshAndReconcileHostDetail(hostId: hostId, core: core)
        }
    }
}
