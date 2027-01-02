import Foundation
import Observation

// MARK: - Domain Aliases, Request Payloads & Isolated Auxiliary Sub-Stores

public typealias FfiProviderCatalog = FfiProviderModelCatalog
public typealias FfiGitReviewSnapshot = FfiGitReview
public typealias FfiWorkspaceBoard = FfiWorkspaceBoardSnapshot
public typealias OrbitMacUiDomainStore = OrbitMacUIState
public typealias OrbitMacWorkbenchState = OrbitMacWorkbenchDomainStore
public typealias FfiGitStashEntry = GitStashEntry
public typealias FfiGitConflictFile = GitConflictFile
public typealias FfiGitRebaseStatus = GitRebaseStatus
public typealias FfiGitBranchInfo = OrbitGitBranchRecord
public typealias OrbitGitPrStatusSnapshot = GitPrStatus

public enum OrbitLoadPhase: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)
}

public struct OrbitMacToast: Equatable, Identifiable, Sendable {
    public enum Style: String, Equatable, Sendable {
        case info
        case success
        case warning
        case error
    }

    public let id: String
    public let message: String
    public let style: Style
    public let actionLabel: String?
    public let actionKind: ActionKind?

    public enum ActionKind: Equatable, Sendable {
        case undoArchive
        case openExternalURL(String)
        case openSettings(OrbitMacSettingsSection)
        case revealInFinder(String)
        case retryLastAction
    }

    public init(
        id: String = UUID().uuidString,
        message: String,
        style: Style = .info,
        actionLabel: String? = nil,
        actionKind: ActionKind? = nil
    ) {
        self.id = id
        self.message = message
        self.style = style
        self.actionLabel = actionLabel
        self.actionKind = actionKind
    }
}

public struct OrbitMacWorktreeHandoffRequest: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let agentId: String
    public let workspaceId: String?
    public let direction: FfiWorktreeHandoffDirection
    public let title: String

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        agentId: String,
        workspaceId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        title: String
    ) {
        self.id = id
        self.hostId = hostId
        self.agentId = agentId
        self.workspaceId = workspaceId
        self.direction = direction
        self.title = title
    }
}

public struct OrbitMacScopedSessionSheetRequest: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let agentId: String
    public let title: String
    public let cwd: String

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        agentId: String,
        title: String,
        cwd: String
    ) {
        self.id = id
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.cwd = cwd
    }
}

public struct OrbitMacAccountLoginRequest: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let provider: FfiProviderKind
    public let slotId: String?
    public let methodId: String?
    public let label: String?
    public let switchAgentId: String?

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        provider: FfiProviderKind,
        slotId: String? = nil,
        methodId: String? = nil,
        label: String? = nil,
        switchAgentId: String? = nil
    ) {
        self.id = id
        self.hostId = hostId
        self.provider = provider
        self.slotId = slotId
        self.methodId = methodId
        self.label = label
        self.switchAgentId = switchAgentId
    }
}

public struct OrbitMacEditGoalRequest: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let goal: FfiGoalRunRecord

    public init(hostId: String, goal: FfiGoalRunRecord) {
        self.id = "\(hostId)::\(goal.goalId)"
        self.hostId = hostId
        self.goal = goal
    }
}

public struct OrbitMacPendingArchiveUndoRecord: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let title: String
    public let draftKey: String
    public let savedDraftText: String
    public let savedAttachments: [OrbitMacComposerAttachment]
    public let savedRichAttachments: [OrbitMacRichAttachment]
    public let archivedAtMs: Int64
    public let savedDraftRecord: OrbitComposerDraftRecord?

    public init(
        hostId: String,
        agentId: String,
        title: String,
        draftKey: String,
        savedDraftText: String,
        savedAttachments: [OrbitMacComposerAttachment],
        savedRichAttachments: [OrbitMacRichAttachment] = [],
        archivedAtMs: Int64,
        savedDraftRecord: OrbitComposerDraftRecord? = nil
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.draftKey = draftKey
        self.savedDraftText = savedDraftText
        self.savedAttachments = savedAttachments
        self.savedRichAttachments = savedRichAttachments
        self.archivedAtMs = archivedAtMs
        self.savedDraftRecord = savedDraftRecord
    }
}

public enum OrbitMacInlineRenameTarget: Equatable, Sendable {
    case conversation(hostId: String, agentId: String, currentTitle: String)
    case project(projectId: String, hostId: String, cwd: String, currentName: String)
    case workspace(hostId: String, workspaceId: String, currentTitle: String)
}

public struct OrbitMacInlineCreateGroupTarget: Equatable, Sendable {
    public let projectId: String
    public let hostId: String
    public let projectRoot: String
    public let moveAgentId: String?

    public init(projectId: String, hostId: String, projectRoot: String, moveAgentId: String? = nil) {
        self.projectId = projectId
        self.hostId = hostId
        self.projectRoot = projectRoot
        self.moveAgentId = moveAgentId
    }
}

public struct OrbitMacPendingJumpTarget: Equatable, Sendable {
    public let hostId: String
    public let agentId: String
    public let targetSeq: UInt64
    public let nonce: UInt64
    public let highlight: Bool

    public init(
        hostId: String,
        agentId: String,
        targetSeq: UInt64,
        nonce: UInt64,
        highlight: Bool = true
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.targetSeq = targetSeq
        self.nonce = nonce
        self.highlight = highlight
    }
}

public struct OrbitSideQuestionTraceStep: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let label: String
    public let detail: String?
    public let isRunning: Bool
    public let isError: Bool

    public init(
        id: String = UUID().uuidString,
        kind: String,
        label: String,
        detail: String? = nil,
        isRunning: Bool = false,
        isError: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.detail = detail
        self.isRunning = isRunning
        self.isError = isError
    }
}

/// Lightweight Equatable active-subagent projection cached on `OrbitMacAppStore` so floating
/// overlays never observe `fleet.hostDetailsById` directly.
public struct OrbitActiveSubagentMiniSummary: Equatable, Identifiable, Sendable {
    public let id: String
    public let hostId: String
    public let targetAgentId: String
    public let title: String
    public let role: String
    public let isAwaitingPermission: Bool
    public let avatarSeed: String
    public let avatarAsset: OrbitSubagentAvatarAsset?
    public let avatarStatus: OrbitSubagentAvatarStatus

    public init(
        id: String,
        hostId: String,
        targetAgentId: String,
        title: String,
        role: String,
        isAwaitingPermission: Bool,
        avatarSeed: String,
        avatarAsset: OrbitSubagentAvatarAsset?,
        avatarStatus: OrbitSubagentAvatarStatus
    ) {
        self.id = id
        self.hostId = hostId
        self.targetAgentId = targetAgentId
        self.title = title
        self.role = role
        self.isAwaitingPermission = isAwaitingPermission
        self.avatarSeed = avatarSeed
        self.avatarAsset = avatarAsset
        self.avatarStatus = avatarStatus
    }
}

public struct OrbitMacTerminalTabItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostId: String
    public var terminalId: String
    public let slot: UInt8
    public var title: String
    public var isCustomTitle: Bool
    public var cwd: String
    public var isDetached: Bool

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        terminalId: String,
        slot: UInt8,
        title: String,
        isCustomTitle: Bool = false,
        cwd: String,
        isDetached: Bool = false
    ) {
        self.id = id
        self.hostId = hostId
        self.terminalId = terminalId
        self.slot = slot
        self.title = title
        self.isCustomTitle = isCustomTitle
        self.cwd = cwd
        self.isDetached = isDetached
    }
}

public struct OrbitMacNotificationPayload: Equatable, Sendable {
    public let trigger: OrbitNotificationTriggerKind
    public let hostId: String
    public let agentId: String?
    public let title: String
    public let body: String
    public let permissionRequestId: String?
    public let isPlanApproval: Bool
    public let humanOnly: Bool
    public let riskLevel: OrbitPermissionRiskLevel?
    public let allowDecision: String?
    public let denyDecision: String?
    public let tag: String?

    public init(
        trigger: OrbitNotificationTriggerKind,
        hostId: String,
        agentId: String? = nil,
        title: String,
        body: String,
        permissionRequestId: String? = nil,
        isPlanApproval: Bool = false,
        humanOnly: Bool = false,
        riskLevel: OrbitPermissionRiskLevel? = nil,
        allowDecision: String? = nil,
        denyDecision: String? = nil,
        tag: String? = nil
    ) {
        self.trigger = trigger
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.body = body
        self.permissionRequestId = permissionRequestId
        self.isPlanApproval = isPlanApproval
        self.humanOnly = humanOnly
        self.riskLevel = riskLevel
        self.allowDecision = allowDecision
        self.denyDecision = denyDecision
        self.tag = tag
    }

    public var threadIdentifier: String {
        if let agentId, !agentId.isEmpty {
            return "orbit.session.\(hostId).\(agentId)"
        }
        return "orbit.host.\(hostId)"
    }
}

/// Notification preferences and bounded per-session transition trackers isolated from UI hot paths.
@MainActor
@Observable
public final class OrbitMacNotificationState {
    public static let maxTrackedScopes: Int = 256

    private enum Keys {
        static let deliveryPrefs = "orbit.macos.notificationDeliveryPrefs.v1"
    }

    public var preferences: OrbitNotificationDeliveryPreferences {
        didSet {
            if let data = try? JSONEncoder().encode(preferences) {
                UserDefaults.standard.set(data, forKey: Keys.deliveryPrefs)
            }
        }
    }

    @ObservationIgnored
    var lastForegroundRunningByScope: [String: Bool] = [:]
    @ObservationIgnored
    var lastErrorByScope: [String: Bool] = [:]
    @ObservationIgnored
    var lastGoalStatusById: [String: String] = [:]

    public init() {
        if let data = UserDefaults.standard.data(forKey: Keys.deliveryPrefs),
           let decoded = try? JSONDecoder().decode(OrbitNotificationDeliveryPreferences.self, from: data) {
            self.preferences = decoded
        } else {
            self.preferences = OrbitNotificationDeliveryPreferences()
        }
    }

    public func removeScope(_ scopeKey: String) {
        lastForegroundRunningByScope.removeValue(forKey: scopeKey)
        lastErrorByScope.removeValue(forKey: scopeKey)
    }

    public func remapScope(from oldScopeKey: String, to newScopeKey: String) {
        guard oldScopeKey != newScopeKey else { return }
        if let running = lastForegroundRunningByScope.removeValue(forKey: oldScopeKey),
           lastForegroundRunningByScope[newScopeKey] == nil {
            lastForegroundRunningByScope[newScopeKey] = running
        }
        if let err = lastErrorByScope.removeValue(forKey: oldScopeKey),
           lastErrorByScope[newScopeKey] == nil {
            lastErrorByScope[newScopeKey] = err
        }
    }

    public func pruneRemovedHosts(keeping liveHostIds: Set<String>) {
        if liveHostIds.isEmpty {
            resetTrackingState()
            return
        }
        let belongsToLiveHost: (String) -> Bool = { key in
            guard let sep = key.range(of: "::") else { return false }
            return liveHostIds.contains(String(key[..<sep.lowerBound]))
        }
        lastForegroundRunningByScope = lastForegroundRunningByScope.filter { belongsToLiveHost($0.key) }
        lastErrorByScope = lastErrorByScope.filter { belongsToLiveHost($0.key) }
        lastGoalStatusById = lastGoalStatusById.filter { belongsToLiveHost($0.key) }
    }

    public func pruneToLiveScopes(liveAgentScopes: Set<String>, liveGoalKeys: Set<String>) {
        if lastForegroundRunningByScope.count > Self.maxTrackedScopes {
            lastForegroundRunningByScope = lastForegroundRunningByScope.filter { liveAgentScopes.contains($0.key) }
        }
        if lastErrorByScope.count > Self.maxTrackedScopes {
            lastErrorByScope = lastErrorByScope.filter { liveAgentScopes.contains($0.key) }
        }
        if lastGoalStatusById.count > Self.maxTrackedScopes {
            lastGoalStatusById = lastGoalStatusById.filter { liveGoalKeys.contains($0.key) }
        }
    }

    public func resetTrackingState() {
        lastForegroundRunningByScope.removeAll()
        lastErrorByScope.removeAll()
        lastGoalStatusById.removeAll()
    }
}

/// Customizable 26-action keyboard shortcut registry synced with `ClientUiPreferences.custom_keybindings`.
@MainActor
@Observable
public final class OrbitMacShortcutStore {
    private enum Keys {
        static let customKeybindings = "orbit.macos.customKeybindings.v1"
    }

    public var customBindings: [String: String] {
        didSet {
            UserDefaults.standard.set(customBindings, forKey: Keys.customKeybindings)
            revision &+= 1
        }
    }

    public private(set) var revision: UInt64 = 0
    public var isRecordingShortcut: Bool = false

    public init() {
        let stored = UserDefaults.standard.dictionary(forKey: Keys.customKeybindings) as? [String: String] ?? [:]
        self.customBindings = OrbitShortcutRegistryLogic.sanitizeCustomKeybindings(stored)
    }

    public func effectiveChord(for actionId: OrbitShortcutActionId) -> OrbitKeyChord {
        OrbitShortcutRegistryLogic.effectiveChord(for: actionId, customKeybindings: customBindings)
    }

    public func setCustomChord(_ chord: OrbitKeyChord?, for actionId: OrbitShortcutActionId) {
        var next = customBindings
        if let chord {
            next[actionId.rawValue] = chord.canonicalString
        } else {
            next.removeValue(forKey: actionId.rawValue)
        }
        customBindings = OrbitShortcutRegistryLogic.sanitizeCustomKeybindings(next)
    }

    public func swapOrAssign(_ chord: OrbitKeyChord, for actionId: OrbitShortcutActionId) {
        let conflicts = OrbitShortcutRegistryLogic.findConflicts(
            for: actionId,
            candidateChord: chord.canonicalString,
            customKeybindings: customBindings
        )
        if let firstConflict = conflicts.first {
            customBindings = OrbitShortcutRegistryLogic.swapBinding(
                actionId: actionId,
                candidateChord: chord.canonicalString,
                conflictActionId: firstConflict.id,
                customKeybindings: customBindings
            )
        } else {
            setCustomChord(chord, for: actionId)
        }
    }

    public func resetAll() {
        customBindings = [:]
    }

    public func applySyncedBindings(_ bindings: [String: String]) {
        let sanitized = OrbitShortcutRegistryLogic.sanitizeCustomKeybindings(bindings)
        if customBindings != sanitized {
            customBindings = sanitized
        }
    }
}

/// Extended synced sidebar/workspace preferences (`hiddenProjectKeys`, `threadManualOrder`,
/// `expandedWorkspaceIds`, `dismissedGoalIds`, `paLastVisitMs`, `primaryRouterHostId`).
@MainActor
@Observable
public final class OrbitMacSidebarExtraPrefs {
    private enum Keys {
        static let legacyExpandedWorkspaceIds = "orbit.macos.expandedCuratedWorkspaceIds.v1"
        static let expandedWorkspaceIds = "orbit.macos.expandedCuratedWorkspaceIds.v2"
    }

    @ObservationIgnored
    private let defaults: UserDefaults

    public var hiddenProjectKeys: Set<String> = []
    public var threadManualOrder: [String: [String]] = [:]
    /// Per-project default account slots synced via `ClientUiPreferences.project_account_slots`
    /// (`"<hostId>::<normalizedCwd>::<providerSlug>" -> slotId`).
    public var projectAccountSlotsByKey: [String: String] = [:]
    /// Curated workspaces default to COLLAPSED unless explicitly expanded in this set,
    /// persisted locally in `UserDefaults` so explicit expansion survives app restarts.
    public var expandedWorkspaceIds: Set<String> {
        didSet {
            if oldValue != expandedWorkspaceIds {
                defaults.set(Array(expandedWorkspaceIds).sorted(), forKey: Keys.expandedWorkspaceIds)
            }
        }
    }
    public var dismissedGoalIds: Set<String> = []
    public var paLastVisitMs: UInt64 = 0
    public var paLastVisitMsByHost: [String: UInt64] = [:]
    public var primaryRouterHostId: String?
    public var activeWorkspaceDirectoryCount: Int = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Keys.legacyExpandedWorkspaceIds) != nil {
            defaults.removeObject(forKey: Keys.legacyExpandedWorkspaceIds)
        }
        if let stored = defaults.stringArray(forKey: Keys.expandedWorkspaceIds) {
            self.expandedWorkspaceIds = Set(stored.filter { !$0.isEmpty })
        } else {
            self.expandedWorkspaceIds = []
        }
    }
}

// MARK: - Complete Per-Host Cache Eviction Helpers (`P3-STATE-01`)

private func orbitScopedKeyBelongsToLiveHost(_ key: String, liveHostIds: Set<String>) -> Bool {
    guard !liveHostIds.isEmpty, let sep = key.range(of: "::") else { return false }
    return liveHostIds.contains(String(key[..<sep.lowerBound]))
}

extension OrbitMacUIState {
    /// Evicts all direct-host and `hostId::...`-scoped caches belonging to hosts not in `liveHostIds`.
    /// Mutates `@Observable` properties only when stale keys exist to avoid spurious re-renders.
    public func pruneRemovedHosts(keeping liveHostIds: Set<String>) {
        func filterHostDict<V>(_ dict: inout [String: V]) {
            if dict.keys.contains(where: { !liveHostIds.contains($0) }) {
                dict = dict.filter { liveHostIds.contains($0.key) }
            }
        }
        func filterScopedDict<V>(_ dict: inout [String: V]) {
            if dict.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
                dict = dict.filter { orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds) }
            }
        }
        func filterScopedSet(_ set: inout Set<String>) {
            if set.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
                set = set.filter { orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
            }
        }

        filterHostDict(&terminalTabsByHost)
        filterHostDict(&activeTerminalIdByHost)
        filterHostDict(&dismissedVersionMismatchByHost)

        if filePreviewsByKey.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
            filePreviewsByKey = filePreviewsByKey.filter { orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds) }
            filePreviewOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        }
        if rawDirtyFileDraftsByKey.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
            rawDirtyFileDraftsByKey = rawDirtyFileDraftsByKey.filter {
                orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds)
            }
            let nextKeys = Set(rawDirtyFileDraftsByKey.keys)
            if dirtyFileKeys != nextKeys {
                dirtyFileKeys = nextKeys
            }
        }
        if dirtyFileEtagByKey.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
            dirtyFileEtagByKey = dirtyFileEtagByKey.filter {
                orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds)
            }
        }
        filterScopedSet(&staleFileKeys)
        filterScopedDict(&patrolReportByWorkspaceKey)
        patrolReportOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&sessionCreatedPrsByScope)
        filterScopedSet(&rewoundToZeroScopes)
        filterScopedSet(&archivedProviderSubagentKeys)
        filterScopedDict(&lastSelectedAgentByWorkspace)

        let staleSideQuestionKeys = sideQuestionsByThreadKey.keys.filter {
            !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds)
        }
        if !staleSideQuestionKeys.isEmpty {
            var updated = sideQuestionsByThreadKey
            for key in staleSideQuestionKeys {
                if let messages = updated.removeValue(forKey: key) {
                    for msg in messages {
                        sideQuestionStepsByEntryId.removeValue(forKey: msg.id)
                        sideQuestionWriteBlockedByEntryId.removeValue(forKey: msg.id)
                        if let eid = msg.entryId {
                            sideQuestionStepsByEntryId.removeValue(forKey: eid)
                            sideQuestionWriteBlockedByEntryId.removeValue(forKey: eid)
                        }
                    }
                }
            }
            sideQuestionsByThreadKey = updated
        }
        filterScopedDict(&sideQuestionStreamingByThreadKey)
        filterScopedDict(&sideQuestionRequestIdByThreadKey)
        filterScopedDict(&sideQuestionWriteBlockedByThreadKey)
        filterScopedDict(&sideQuestionStepsByThreadKey)
        if liveHostIds.isEmpty {
            if !sideQuestionStepsByEntryId.isEmpty { sideQuestionStepsByEntryId.removeAll() }
            if !sideQuestionWriteBlockedByEntryId.isEmpty { sideQuestionWriteBlockedByEntryId.removeAll() }
        }

        if let jump = pendingJumpTarget, !liveHostIds.contains(jump.hostId) {
            pendingJumpTarget = nil
        }
        if let undo = lastArchivedUndo, !liveHostIds.contains(undo.hostId) {
            lastArchivedUndo = nil
            undoArchiveClearTask?.cancel()
            undoArchiveClearTask = nil
        }
    }
}

extension OrbitMacWorkbenchDomainStore {
    /// Evicts all direct-host and `hostId::...`-scoped workbench caches belonging to removed hosts.
    /// Mutates `@Observable` properties only when stale keys exist to avoid spurious re-renders.
    public func pruneRemovedHosts(keeping liveHostIds: Set<String>) {
        func filterHostDict<V>(_ dict: inout [String: V]) {
            if dict.keys.contains(where: { !liveHostIds.contains($0) }) {
                dict = dict.filter { liveHostIds.contains($0.key) }
            }
        }
        func filterScopedDict<V>(_ dict: inout [String: V]) {
            if dict.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
                dict = dict.filter { orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds) }
            }
        }
        func filterScopedSet(_ set: inout Set<String>) {
            if set.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
                set = set.filter { orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
            }
        }

        filterHostDict(&artifactsByHost)
        filterHostDict(&terminalRevisionByHost)
        inFlightArtifactHosts.formIntersection(liveHostIds)

        filterScopedDict(&workspaceFilesByKey)
        workspaceFilesOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&workspaceFilesRevisionByKey)
        filterScopedDict(&workspaceFilesPhaseByKey)
        filterScopedDict(&gitReviewByModeKey)
        gitReviewOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&gitReviewPhaseByKey)
        filterScopedDict(&activeGitReviewStagedByWorkspaceKey)
        filterScopedDict(&gitStashesByWorkspaceKey)
        gitStashesOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&gitConflictsByWorkspaceKey)
        filterScopedDict(&gitRebaseStatusByWorkspaceKey)
        filterScopedDict(&gitBranchesByWorkspaceKey)
        gitBranchesOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&gitPrStatusByWorkspaceKey)
        gitPrStatusOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&isGitPrStatusLoadingByWorkspaceKey)
        filterScopedDict(&gitUnstagedCountByWorkspaceKey)
        filterScopedDict(&gitStagedCountByWorkspaceKey)
        filterScopedDict(&patrolMetadataByWorkspaceKey)
        filterScopedDict(&isPatrolRunningByWorkspaceKey)
        filterScopedDict(&commitHistoryByWorkspaceKey)
        commitHistoryOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&workspaceBoardByKey)
        workspaceBoardOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&workspaceBoardPhaseByKey)
        filterScopedDict(&workspaceScriptsByKey)
        filterScopedDict(&filePreviewErrorByKey)
        filterScopedDict(&reviewCommentsByScopeKey)
        filterScopedDict(&viewedDiffPathsByScopeKey)
        if reviewViewStateByScopeKey.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
            reviewViewStateByScopeKey = reviewViewStateByScopeKey.filter {
                orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds)
            }
            reviewViewStateOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        }
        filterScopedDict(&expandedDirsByWorkspaceKey)
        if artifactDetailByCacheKey.keys.contains(where: { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }) {
            artifactDetailByCacheKey = artifactDetailByCacheKey.filter {
                orbitScopedKeyBelongsToLiveHost($0.key, liveHostIds: liveHostIds)
            }
            artifactDetailOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        }

        for (key, task) in Array(sideQuestionFlushTaskByThreadKey)
        where !orbitScopedKeyBelongsToLiveHost(key, liveHostIds: liveHostIds) {
            task.cancel()
            sideQuestionFlushTaskByThreadKey.removeValue(forKey: key)
        }
        filterScopedDict(&sideQuestionMetaByThreadKey)
        filterScopedDict(&pendingSideQuestionContextByThreadKey)
        filterScopedDict(&sideQuestionPendingQuotesByThreadKey)
        filterScopedDict(&sideQuestionPendingAttachmentsByThreadKey)
        filterScopedDict(&sideQuestionModelOverrideByThreadKey)
        filterScopedDict(&sideQuestionDraftByThreadKey)
        filterScopedDict(&sideQuestionDeltaPendingByThreadKey)
        filterScopedDict(&sideQuestionFlushTokenByThreadKey)
        filterScopedDict(&sideQuestionGenerationByThreadKey)

        filterScopedDict(&activePreviewTunnelsByKey)
        filterScopedDict(&untrackedFileDiffsByKey)
        untrackedDiffOrder.removeAll { !orbitScopedKeyBelongsToLiveHost($0, liveHostIds: liveHostIds) }
        filterScopedDict(&pendingUntrackedDiffPathsByWorkspaceKey)
        filterScopedDict(&isLaunchpadActiveByScopeKey)
        filterScopedDict(&pendingTerminalBeforeIdsByHostSlot)
        filterScopedDict(&pendingTerminalCwdByHostSlot)
        filterScopedSet(&inFlightWorkspaceFilesKeys)
        filterScopedSet(&inFlightGitReviewModeKeys)
        filterScopedSet(&inFlightWorkspaceBoardKeys)
    }
}
