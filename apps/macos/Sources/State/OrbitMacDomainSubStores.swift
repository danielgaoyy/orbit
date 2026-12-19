import Foundation
import Observation

// MARK: - Modular @Observable Sub-Stores (Zero Monolithic Re-Render Blast Radius)

public typealias FfiProviderCatalog = FfiProviderModelCatalog
public typealias FfiGitReviewSnapshot = FfiGitReview
public typealias FfiWorkspaceBoard = FfiWorkspaceBoardSnapshot
public typealias OrbitMacUiDomainStore = OrbitMacUIState
public typealias OrbitMacWorkbenchState = OrbitMacWorkbenchDomainStore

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

    public init(
        hostId: String,
        agentId: String,
        title: String,
        draftKey: String,
        savedDraftText: String,
        savedAttachments: [OrbitMacComposerAttachment],
        savedRichAttachments: [OrbitMacRichAttachment] = [],
        archivedAtMs: Int64
    ) {
        self.hostId = hostId
        self.agentId = agentId
        self.title = title
        self.draftKey = draftKey
        self.savedDraftText = savedDraftText
        self.savedAttachments = savedAttachments
        self.savedRichAttachments = savedRichAttachments
        self.archivedAtMs = archivedAtMs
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

/// Transient shell, modal, sidebar filter, banner, and toast UI state isolated from Stage & Fleet.
@MainActor
@Observable
public final class OrbitMacUIState {
    public var activeToast: OrbitMacToast?
    public var lastArchivedUndo: OrbitMacPendingArchiveUndoRecord?
    public var isNetworkOffline: Bool = false
    public var dismissedVersionMismatchByHost: [String: String] = [:]

    // Native modal / sheet requests
    public var isOnboardingPresented: Bool = false
    public var worktreeHandoffRequest: OrbitMacWorktreeHandoffRequest?
    public var exportTranscriptRequest: OrbitMacScopedSessionSheetRequest?
    public var copyCodeBlocksRequest: OrbitMacScopedSessionSheetRequest?
    public var pairingQrHostId: String?
    public var pairingUriPrefill: String?
    public var editGoalRequest: OrbitMacEditGoalRequest?
    public var accountLoginRequest: OrbitMacAccountLoginRequest?
    public var isWorkspaceDirectoryOpen: Bool = false
    public var workspaceDirectoryFocusNonce: UInt64 = 0

    // Inline sidebar filter & inline rename/create state
    public var isSidebarFilterOpen: Bool = false
    public var sidebarFilterQuery: String = ""
    public var sidebarFilterFocusNonce: UInt64 = 0
    public var sidebarKeyboardFocusedKey: String?
    public var inlineRenameTarget: OrbitMacInlineRenameTarget?
    public var inlineCreateGroupTarget: OrbitMacInlineCreateGroupTarget?
    public var isArchivedSheetPresented: Bool = false
    public var isBreadcrumbRenameRequested: Bool = false

    // Deep-link jump target (auto-paginates Stage to targetSeq)
    public var pendingJumpTarget: OrbitMacPendingJumpTarget?
    public var openOverviewSectionRequest: OrbitOverviewSectionID?

    // Per-workspace last visited agent memory (for Curated Workspace primary-session click)
    public var lastSelectedAgentByWorkspace: [String: String] = [:]

    // Drag & drop full-stage overlay state
    public var isStageFileDropTargeted: Bool = false

    // Session created PRs optimistic cache (`hostId::cwd` -> `[FfiSessionPullRequest]`)
    public var sessionCreatedPrsByScope: [String: [FfiSessionPullRequest]] = [:]

    // Rewound-to-zero tracking (`hostId::agentId`)
    public var rewoundToZeroScopes: Set<String> = []

    // Provider-native finished subagents archived locally (`hostId::parentAgentId::subagentId`)
    public var archivedProviderSubagentKeys: Set<String> = []

    // Multi-thread `/btw` state keyed by `hostId::agentId::threadKey` (plus per-entry trace steps)
    public var sideQuestionsByThreadKey: [String: [OrbitSideQuestionMessage]] = [:]
    public var sideQuestionStreamingByThreadKey: [String: Bool] = [:]
    public var sideQuestionRequestIdByThreadKey: [String: String] = [:]
    public var sideQuestionWriteBlockedByThreadKey: [String: String] = [:]
    public var sideQuestionStepsByThreadKey: [String: [OrbitSideQuestionTraceStep]] = [:]
    public var sideQuestionStepsByEntryId: [String: [OrbitSideQuestionTraceStep]] = [:]
    public var sideQuestionWriteBlockedByEntryId: [String: String] = [:]

    // Patrol reports keyed by `hostId::cwd`
    public var patrolReportByWorkspaceKey: [String: OrbitPatrolReport] = [:]

    // File editor dirty/stale tracking & bounded per-file preview cache keyed by `hostId::cwd::path`
    public static let maxCachedFilePreviews: Int = 24
    public var dirtyFileDraftsVersion: UInt64 = 0
    public var dirtyFileDraftsByKey: [String: String] = [:] {
        didSet {
            dirtyFileDraftsVersion &+= 1
        }
    }
    public var staleFileKeys: Set<String> = []
    public var filePreviewsByKey: [String: FfiWorkspaceFile] = [:]

    // Multi-slot terminal tabs & active terminal ID keyed by `hostId`
    public var terminalTabsByHost: [String: [OrbitMacTerminalTabItem]] = [:]
    public var activeTerminalIdByHost: [String: String] = [:]

    // Scoped host selection inside Settings (independent of main Stage host)
    public var settingsHostId: String?

    // Store-persisted Cloud Sync OAuth Device-Code flow (survives Settings tab switches & window close)
    public var activeCloudAuthFlow: FfiCloudAuthFlowStart?
    public var cloudAuthFlowExpiresAt: Date?
    public var cloudAuthRemainingSeconds: Int = 0
    public var cloudAuthServerUrlOverride: String?
    public var isStartingCloudAuthFlow: Bool = false
    public var cloudAuthLastError: String?

    @ObservationIgnored
    private var filePreviewOrder: [String] = []
    @ObservationIgnored
    var toastDismissTask: Task<Void, Never>?
    @ObservationIgnored
    var undoArchiveClearTask: Task<Void, Never>?
    @ObservationIgnored
    var cloudAuthPollTask: Task<Void, Never>?
    @ObservationIgnored
    var cloudAuthCountdownTask: Task<Void, Never>?
    @ObservationIgnored
    private var jumpNonce: UInt64 = 0

    public func setDirtyFileDraft(_ content: String, forKey key: String) {
        dirtyFileDraftsByKey[key] = content
    }

    @discardableResult
    public func removeDirtyFileDraft(forKey key: String) -> String? {
        guard dirtyFileDraftsByKey[key] != nil else { return nil }
        return dirtyFileDraftsByKey.removeValue(forKey: key)
    }

    public func removeDirtyFileDrafts(matchingPrefix prefix: String) {
        let cleanPrefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !cleanPrefix.isEmpty else { return }
        let matching = dirtyFileDraftsByKey.keys.filter {
            $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = dirtyFileDraftsByKey
        for key in matching {
            updated.removeValue(forKey: key)
        }
        dirtyFileDraftsByKey = updated
    }

    public func remapDirtyFileDrafts(fromPrefix oldPrefix: String, toPrefix newPrefix: String) {
        let cleanOld = oldPrefix.hasSuffix("/") ? String(oldPrefix.dropLast()) : oldPrefix
        let cleanNew = newPrefix.hasSuffix("/") ? String(newPrefix.dropLast()) : newPrefix
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }
        let matching = dirtyFileDraftsByKey.keys.filter {
            $0 == cleanOld || $0.hasPrefix(cleanOld + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = dirtyFileDraftsByKey
        for key in matching {
            guard let draft = updated.removeValue(forKey: key) else { continue }
            let suffix = String(key.dropFirst(cleanOld.count))
            updated[cleanNew + suffix] = draft
        }
        dirtyFileDraftsByKey = updated
    }

    public func remapStaleFileKeys(fromPrefix oldPrefix: String, toPrefix newPrefix: String) {
        let cleanOld = oldPrefix.hasSuffix("/") ? String(oldPrefix.dropLast()) : oldPrefix
        let cleanNew = newPrefix.hasSuffix("/") ? String(newPrefix.dropLast()) : newPrefix
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }
        let matching = staleFileKeys.filter {
            $0 == cleanOld || $0.hasPrefix(cleanOld + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = staleFileKeys
        for key in matching {
            updated.remove(key)
            let suffix = String(key.dropFirst(cleanOld.count))
            updated.insert(cleanNew + suffix)
        }
        staleFileKeys = updated
    }

    public func removeStaleFileKeys(matchingPrefix prefix: String) {
        let cleanPrefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !cleanPrefix.isEmpty else { return }
        let matching = staleFileKeys.filter {
            $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = staleFileKeys
        for key in matching {
            updated.remove(key)
        }
        staleFileKeys = updated
    }

    public func cacheFilePreview(_ file: FfiWorkspaceFile, forKey key: String) {
        filePreviewsByKey[key] = file
        if let idx = filePreviewOrder.firstIndex(of: key) {
            filePreviewOrder.remove(at: idx)
        }
        filePreviewOrder.append(key)
        while filePreviewOrder.count > Self.maxCachedFilePreviews {
            let oldest = filePreviewOrder.removeFirst()
            filePreviewsByKey.removeValue(forKey: oldest)
        }
    }

    public func removeFilePreview(forKey key: String) {
        filePreviewsByKey.removeValue(forKey: key)
        if let idx = filePreviewOrder.firstIndex(of: key) {
            filePreviewOrder.remove(at: idx)
        }
    }

    public func removeFilePreviews(matchingPrefix prefix: String) {
        let cleanPrefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !cleanPrefix.isEmpty else { return }
        let matching = filePreviewsByKey.keys.filter {
            $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = filePreviewsByKey
        for key in matching {
            updated.removeValue(forKey: key)
        }
        filePreviewsByKey = updated
        filePreviewOrder.removeAll { key in
            key == cleanPrefix || key.hasPrefix(cleanPrefix + "/")
        }
    }

    public func remapFilePreviews(
        fromPrefix oldPrefix: String,
        toPrefix newPrefix: String,
        oldRelPath: String,
        newRelPath: String
    ) {
        let cleanOld = oldPrefix.hasSuffix("/") ? String(oldPrefix.dropLast()) : oldPrefix
        let cleanNew = newPrefix.hasSuffix("/") ? String(newPrefix.dropLast()) : newPrefix
        let cleanOldRel = oldRelPath.hasSuffix("/") ? String(oldRelPath.dropLast()) : oldRelPath
        let cleanNewRel = newRelPath.hasSuffix("/") ? String(newRelPath.dropLast()) : newRelPath
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }
        let matching = filePreviewsByKey.keys.filter {
            $0 == cleanOld || $0.hasPrefix(cleanOld + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = filePreviewsByKey
        var keyRemap: [String: String] = [:]
        for key in matching {
            guard var file = updated.removeValue(forKey: key) else { continue }
            let suffix = String(key.dropFirst(cleanOld.count))
            let remappedKey = cleanNew + suffix
            if file.path == cleanOldRel || file.path.hasPrefix(cleanOldRel + "/") {
                let relSuffix = String(file.path.dropFirst(cleanOldRel.count))
                file.path = cleanNewRel + relSuffix
            }
            updated[remappedKey] = file
            keyRemap[key] = remappedKey
        }
        filePreviewsByKey = updated
        filePreviewOrder = filePreviewOrder.map { keyRemap[$0] ?? $0 }
    }

    public func clearFilePreviews() {
        filePreviewsByKey.removeAll()
        filePreviewOrder.removeAll()
    }

    public func requestJump(hostId: String, agentId: String, seq: UInt64, highlight: Bool = true) {
        jumpNonce &+= 1
        pendingJumpTarget = OrbitMacPendingJumpTarget(
            hostId: hostId,
            agentId: agentId,
            targetSeq: seq,
            nonce: jumpNonce,
            highlight: highlight
        )
    }

    public func clearPendingJump(matching nonce: UInt64) {
        if pendingJumpTarget?.nonce == nonce {
            pendingJumpTarget = nil
        }
    }

    public func cancelActiveCloudAuthFlow() {
        cloudAuthPollTask?.cancel()
        cloudAuthPollTask = nil
        cloudAuthCountdownTask?.cancel()
        cloudAuthCountdownTask = nil
        activeCloudAuthFlow = nil
        cloudAuthFlowExpiresAt = nil
        cloudAuthRemainingSeconds = 0
        cloudAuthServerUrlOverride = nil
        isStartingCloudAuthFlow = false
    }

    public func resetTransientState() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        undoArchiveClearTask?.cancel()
        undoArchiveClearTask = nil
        cancelActiveCloudAuthFlow()
        cloudAuthLastError = nil
        activeToast = nil
        lastArchivedUndo = nil
        clearFilePreviews()
        if !dirtyFileDraftsByKey.isEmpty { dirtyFileDraftsByKey.removeAll() }
        if !staleFileKeys.isEmpty { staleFileKeys.removeAll() }
        terminalTabsByHost.removeAll()
        activeTerminalIdByHost.removeAll()
        sideQuestionsByThreadKey.removeAll()
        sideQuestionStreamingByThreadKey.removeAll()
        sideQuestionRequestIdByThreadKey.removeAll()
        sideQuestionWriteBlockedByThreadKey.removeAll()
        sideQuestionStepsByThreadKey.removeAll()
        sideQuestionStepsByEntryId.removeAll()
        sideQuestionWriteBlockedByEntryId.removeAll()
        patrolReportByWorkspaceKey.removeAll()
        sessionCreatedPrsByScope.removeAll()
        rewoundToZeroScopes.removeAll()
        pendingJumpTarget = nil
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

public struct OrbitMacTerminalTabItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let hostId: String
    public var terminalId: String
    public let slot: UInt8
    public var title: String
    public var cwd: String
    public var isDetached: Bool

    public init(
        id: String = UUID().uuidString,
        hostId: String,
        terminalId: String,
        slot: UInt8,
        title: String,
        cwd: String,
        isDetached: Bool = false
    ) {
        self.id = id
        self.hostId = hostId
        self.terminalId = terminalId
        self.slot = slot
        self.title = title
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

/// Notification preferences and per-session transition trackers isolated from UI hot paths.
@MainActor
@Observable
public final class OrbitMacNotificationState {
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
    public var hiddenProjectKeys: Set<String> = []
    public var threadManualOrder: [String: [String]] = [:]
    /// Curated workspaces default to COLLAPSED unless explicitly expanded in this set.
    public var expandedWorkspaceIds: Set<String> = []
    public var dismissedGoalIds: Set<String> = []
    public var paLastVisitMs: UInt64 = 0
    public var paLastVisitMsByHost: [String: UInt64] = [:]
    public var primaryRouterHostId: String?
    public var activeWorkspaceDirectoryCount: Int = 0
}

// MARK: - Scoped Reactive Workbench Domain Store (Split-Safe & Multi-Host Keyed Caches)

public struct OrbitPatrolRunMetadata: Equatable, Hashable, Sendable {
    public let filesReviewed: Int
    public let candidatesFound: Int
    public let droppedFalsePositives: Int

    public init(filesReviewed: Int, candidatesFound: Int, droppedFalsePositives: Int) {
        self.filesReviewed = filesReviewed
        self.candidatesFound = candidatesFound
        self.droppedFalsePositives = droppedFalsePositives
    }
}

public struct OrbitSideQuestionThreadMeta: Equatable, Hashable, Sendable {
    public let strategy: String
    public let syncedParentSeq: UInt64
    public let parentLatestSeq: UInt64
    public let warm: Bool
    public let effectiveProvider: String?
    public let effectiveModel: String?

    public var behindEvents: UInt64 {
        parentLatestSeq > syncedParentSeq ? (parentLatestSeq - syncedParentSeq) : 0
    }

    public init(
        strategy: String = "context_snapshot",
        syncedParentSeq: UInt64 = 0,
        parentLatestSeq: UInt64 = 0,
        warm: Bool = false,
        effectiveProvider: String? = nil,
        effectiveModel: String? = nil
    ) {
        self.strategy = strategy
        self.syncedParentSeq = syncedParentSeq
        self.parentLatestSeq = parentLatestSeq
        self.warm = warm
        self.effectiveProvider = effectiveProvider
        self.effectiveModel = effectiveModel
    }
}

public struct OrbitReviewScopeViewState: Equatable, Sendable {
    public var reviewScopeRaw: String = "workingTree"
    public var showStaged: Bool = false
    public var wrapLines: Bool = false
    public var showAllFiles: Bool = false
    public var fileFilterQuery: String = ""
    public var selectedFilePath: String? = nil
    public var collapsedFilePaths: Set<String> = []
    public var commitDrawerExpanded: Bool = false
    public var commitMessageDraft: String = ""
    public var amendCommit: Bool = false

    public init() {}
}

public struct OrbitSideQuestionAttachmentDraft: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let path: String?
    public let mimeType: String?
    public let isWorkspaceFile: Bool
    public let inlineBytes: Data?

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        path: String? = nil,
        mimeType: String? = nil,
        isWorkspaceFile: Bool = false,
        inlineBytes: Data? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.mimeType = mimeType
        self.isWorkspaceFile = isWorkspaceFile
        self.inlineBytes = inlineBytes
    }
}

public struct OrbitSideQuestionModelOverride: Equatable, Hashable, Sendable {
    public var provider: String?
    public var model: String?

    public init(provider: String? = nil, model: String? = nil) {
        self.provider = provider
        self.model = model
    }

    public var isInherit: Bool {
        (provider?.isEmpty ?? true) && (model?.isEmpty ?? true)
    }
}

@MainActor
@Observable
public final class OrbitMacWorkbenchDomainStore {
    public static let maxCachedScopeEntries = 64

    // Scoped reactive keyed caches for Primary + Secondary split Inspector & pinned cross-workspace tabs
    public var workspaceFilesByKey: [String: [String]] = [:]
    public var workspaceFilesPhaseByKey: [String: OrbitLoadPhase] = [:]
    public var gitReviewByModeKey: [String: FfiGitReviewSnapshot] = [:]
    public var gitReviewPhaseByKey: [String: OrbitLoadPhase] = [:]
    public var activeGitReviewStagedByWorkspaceKey: [String: Bool] = [:]
    public var workspaceBoardByKey: [String: FfiWorkspaceBoard] = [:]
    public var workspaceBoardPhaseByKey: [String: OrbitLoadPhase] = [:]
    public var workspaceScriptsByKey: [String: [FfiWorkspaceScriptInfo]] = [:]
    public var artifactsByHost: [String: [FfiArtifactSummary]] = [:]
    public var filePreviewErrorByKey: [String: String] = [:]
    public var terminalRevisionByHost: [String: UInt64] = [:]
    public var focusedInspectorSlot: Int = 0
    public var isInspectorFocused: Bool = false

    public var activeGitRebaseStatus: GitRebaseStatus?
    public var activeGitPrStatus: GitPrStatus?
    public var isGitPrStatusLoading: Bool = false
    public var activeGitBranches: [OrbitGitBranchRecord] = []
    public var patrolMetadataByWorkspaceKey: [String: OrbitPatrolRunMetadata] = [:]
    public var isPatrolRunningByWorkspaceKey: [String: Bool] = [:]
    public var commitHistoryByWorkspaceKey: [String: [String]] = [:]
    public var reviewCommentsByScopeKey: [String: [OrbitReviewCommentDraft]] = [:]
    public var viewedDiffPathsByScopeKey: [String: Set<String>] = [:]
    public var reviewViewStateByScopeKey: [String: OrbitReviewScopeViewState] = [:]
    public var expandedDirsByWorkspaceKey: [String: Set<String>] = [:]
    public var artifactDetailByCacheKey: [String: FfiArtifactDetail] = [:]
    public var sideQuestionMetaByThreadKey: [String: OrbitSideQuestionThreadMeta] = [:]
    public var pendingSideQuestionContextByThreadKey: [String: String] = [:]
    public var sideQuestionPendingQuotesByThreadKey: [String: [String]] = [:]
    public var sideQuestionPendingAttachmentsByThreadKey: [String: [OrbitSideQuestionAttachmentDraft]] = [:]
    public var sideQuestionModelOverrideByThreadKey: [String: OrbitSideQuestionModelOverride] = [:]
    public var activePreviewTunnelsByKey: [String: String] = [:]
    public var gitUnstagedCountByWorkspaceKey: [String: Int] = [:]
    public var gitStagedCountByWorkspaceKey: [String: Int] = [:]
    public var untrackedFileDiffsByKey: [String: FfiDiffFile] = [:]
    public var isLaunchpadActiveByScopeKey: [String: Bool] = [:]
    public var lastFimLatencyMs: Int?
    public var lastFimSource: String?
    public var inspectorFindFocusNonce: UInt64 = 0
    public var inspectorCloseActiveTabNonce: UInt64 = 0
    public var browserReloadNonce: UInt64 = 0
    public var editorToggleEditNonce: UInt64 = 0
    public var editorSaveFileNonce: UInt64 = 0
    public var filesRevealDirectoryPath: String? = nil

    @ObservationIgnored
    var reviewViewStateOrder: [String] = []
    @ObservationIgnored
    var artifactDetailOrder: [String] = []
    @ObservationIgnored
    var pendingUntrackedDiffPathsByWorkspaceKey: [String: Set<String>] = [:]
    @ObservationIgnored
    var sideQuestionDeltaPendingByThreadKey: [String: [String: String]] = [:]
    @ObservationIgnored
    var sideQuestionFlushTaskByThreadKey: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var sideQuestionFlushTokenByThreadKey: [String: UInt64] = [:]
    @ObservationIgnored
    var sideQuestionGenerationByThreadKey: [String: UInt64] = [:]
    @ObservationIgnored
    var inFlightWorkspaceFilesKeys: Set<String> = []
    @ObservationIgnored
    var inFlightGitReviewModeKeys: Set<String> = []
    @ObservationIgnored
    var inFlightWorkspaceBoardKeys: Set<String> = []
    @ObservationIgnored
    var inFlightArtifactHosts: Set<String> = []
    @ObservationIgnored
    var pendingTerminalBeforeIdsByHostSlot: [String: Set<String>] = [:]
    @ObservationIgnored
    var pendingTerminalCwdByHostSlot: [String: String] = [:]

    public init() {}

    /// Normalizes a workspace path while preserving trailing spaces on valid non-blank POSIX paths.
    public static func normalizeCwd(_ raw: String?) -> String {
        guard let raw else { return "" }
        if raw.allSatisfy(\.isWhitespace) { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" { return "~" }
        var value = raw
        if value.hasPrefix("\n") || value.hasPrefix("\r") || value.hasSuffix("\n") || value.hasSuffix("\r") {
            value = value.trimmingCharacters(in: .newlines)
        }
        let isUnc = value.hasPrefix("\\\\") || value.hasPrefix("//")
        value = value.replacingOccurrences(of: "\\", with: "/")
        while value.contains("//") {
            value = value.replacingOccurrences(of: "//", with: "/")
        }
        if isUnc, value.hasPrefix("/") {
            value = "/" + value
        }
        while value.count > 1 && value.hasSuffix("/") {
            let chars = Array(value)
            let isDriveRoot = chars.count == 3 && chars[0].isLetter && chars[1] == ":" && chars[2] == "/"
            if isDriveRoot || value == "//" { break }
            value.removeLast()
        }
        return value
    }

    public static func workspaceCacheKey(hostId: String, cwd: String) -> String {
        "\(hostId)::\(normalizeCwd(cwd))"
    }

    public static func gitReviewModeCacheKey(hostId: String, cwd: String, staged: Bool) -> String {
        "\(hostId)::\(normalizeCwd(cwd))::\(staged ? "staged" : "unstaged")"
    }

    public static func boardCacheKey(hostId: String, workspaceId: String) -> String {
        "\(hostId)::\(workspaceId)"
    }

    public func recordPendingTerminalStart(
        hostId: String,
        slot: UInt8,
        beforeIds: Set<String>,
        cwd: String
    ) {
        let key = "\(hostId)::\(slot)"
        pendingTerminalBeforeIdsByHostSlot[key] = beforeIds
        pendingTerminalCwdByHostSlot[key] = cwd
    }

    public func clearPendingTerminalStart(hostId: String, slot: UInt8) {
        let key = "\(hostId)::\(slot)"
        pendingTerminalBeforeIdsByHostSlot.removeValue(forKey: key)
        pendingTerminalCwdByHostSlot.removeValue(forKey: key)
    }

    public func storeReviewViewState(_ state: OrbitReviewScopeViewState, forScopeKey scopeKey: String) {
        reviewViewStateByScopeKey[scopeKey] = state
        if let idx = reviewViewStateOrder.firstIndex(of: scopeKey) {
            reviewViewStateOrder.remove(at: idx)
        }
        reviewViewStateOrder.append(scopeKey)
        while reviewViewStateOrder.count > Self.maxCachedScopeEntries {
            let evicted = reviewViewStateOrder.removeFirst()
            reviewViewStateByScopeKey.removeValue(forKey: evicted)
        }
    }

    public func storeArtifactDetail(_ detail: FfiArtifactDetail, cacheKey: String) {
        artifactDetailByCacheKey[cacheKey] = detail
        if let idx = artifactDetailOrder.firstIndex(of: cacheKey) {
            artifactDetailOrder.remove(at: idx)
        }
        artifactDetailOrder.append(cacheKey)
        while artifactDetailOrder.count > Self.maxCachedScopeEntries {
            let evicted = artifactDetailOrder.removeFirst()
            artifactDetailByCacheKey.removeValue(forKey: evicted)
        }
    }

    public func removeArtifactDetail(cacheKey: String) {
        artifactDetailByCacheKey.removeValue(forKey: cacheKey)
        if let idx = artifactDetailOrder.firstIndex(of: cacheKey) {
            artifactDetailOrder.remove(at: idx)
        }
    }

    public func remapFilePreviewErrors(fromPrefix oldPrefix: String, toPrefix newPrefix: String) {
        let cleanOld = oldPrefix.hasSuffix("/") ? String(oldPrefix.dropLast()) : oldPrefix
        let cleanNew = newPrefix.hasSuffix("/") ? String(newPrefix.dropLast()) : newPrefix
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }
        let matching = filePreviewErrorByKey.keys.filter {
            $0 == cleanOld || $0.hasPrefix(cleanOld + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = filePreviewErrorByKey
        for key in matching {
            guard let err = updated.removeValue(forKey: key) else { continue }
            let suffix = String(key.dropFirst(cleanOld.count))
            updated[cleanNew + suffix] = err
        }
        filePreviewErrorByKey = updated
    }

    public func removeFilePreviewErrors(matchingPrefix prefix: String) {
        let cleanPrefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !cleanPrefix.isEmpty else { return }
        let matching = filePreviewErrorByKey.keys.filter {
            $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/")
        }
        guard !matching.isEmpty else { return }
        var updated = filePreviewErrorByKey
        for key in matching {
            updated.removeValue(forKey: key)
        }
        filePreviewErrorByKey = updated
    }

    public func cleanupScopeState(scopeKey: String) {
        isLaunchpadActiveByScopeKey.removeValue(forKey: scopeKey)
        reviewCommentsByScopeKey.removeValue(forKey: scopeKey)
        viewedDiffPathsByScopeKey.removeValue(forKey: scopeKey)
        reviewViewStateByScopeKey.removeValue(forKey: scopeKey)
        reviewViewStateOrder.removeAll(where: { $0 == scopeKey })
        let threadPrefix = "\(scopeKey)::"
        for key in Array(sideQuestionMetaByThreadKey.keys) where key.hasPrefix(threadPrefix) {
            sideQuestionMetaByThreadKey.removeValue(forKey: key)
            pendingSideQuestionContextByThreadKey.removeValue(forKey: key)
            sideQuestionPendingQuotesByThreadKey.removeValue(forKey: key)
            sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: key)
            sideQuestionModelOverrideByThreadKey.removeValue(forKey: key)
            sideQuestionFlushTaskByThreadKey.removeValue(forKey: key)?.cancel()
            sideQuestionDeltaPendingByThreadKey.removeValue(forKey: key)
        }
    }

    public func trimForMemoryPressure(
        keepingHostId activeHostId: String?,
        keepingCwd activeCwd: String?,
        keepingWorkspaceId activeWorkspaceId: String?
    ) {
        let keepWsKey: String? = {
            guard let hid = activeHostId, !hid.isEmpty, let cwd = activeCwd else { return nil }
            let norm = Self.normalizeCwd(cwd)
            guard !norm.isEmpty, norm != "~" else { return nil }
            return Self.workspaceCacheKey(hostId: hid, cwd: norm)
        }()
        if workspaceFilesByKey.count > 8 {
            workspaceFilesByKey = workspaceFilesByKey.filter { $0.key == keepWsKey }
            workspaceFilesPhaseByKey = workspaceFilesPhaseByKey.filter { $0.key == keepWsKey }
        }
        if gitReviewByModeKey.count > 8 {
            let keepPrefix = keepWsKey.map { "\($0)::" }
            gitReviewByModeKey = gitReviewByModeKey.filter { key, _ in
                guard let keepPrefix else { return false }
                return key.hasPrefix(keepPrefix)
            }
            gitReviewPhaseByKey = gitReviewPhaseByKey.filter { key, _ in
                guard let keepPrefix else { return false }
                return key.hasPrefix(keepPrefix)
            }
        }
        if workspaceBoardByKey.count > 8 {
            let keepBoardKey: String? = {
                guard let hid = activeHostId, let wsId = activeWorkspaceId, !hid.isEmpty, !wsId.isEmpty else {
                    return nil
                }
                return Self.boardCacheKey(hostId: hid, workspaceId: wsId)
            }()
            workspaceBoardByKey = workspaceBoardByKey.filter { $0.key == keepBoardKey }
            workspaceBoardPhaseByKey = workspaceBoardPhaseByKey.filter { $0.key == keepBoardKey }
        }
        if untrackedFileDiffsByKey.count > 16 {
            untrackedFileDiffsByKey.removeAll()
        }
        if artifactDetailByCacheKey.count > 8 {
            artifactDetailByCacheKey.removeAll()
            artifactDetailOrder.removeAll()
        }
        if filePreviewErrorByKey.count > 16 {
            filePreviewErrorByKey.removeAll()
        }
    }

    public func resetAll() {
        for (_, task) in sideQuestionFlushTaskByThreadKey {
            task.cancel()
        }
        sideQuestionFlushTaskByThreadKey.removeAll()
        sideQuestionDeltaPendingByThreadKey.removeAll()
        sideQuestionFlushTokenByThreadKey.removeAll()
        sideQuestionGenerationByThreadKey.removeAll()
        inFlightWorkspaceFilesKeys.removeAll()
        inFlightGitReviewModeKeys.removeAll()
        inFlightWorkspaceBoardKeys.removeAll()
        inFlightArtifactHosts.removeAll()
        pendingTerminalBeforeIdsByHostSlot.removeAll()
        pendingTerminalCwdByHostSlot.removeAll()
        pendingUntrackedDiffPathsByWorkspaceKey.removeAll()

        workspaceFilesByKey.removeAll()
        workspaceFilesPhaseByKey.removeAll()
        gitReviewByModeKey.removeAll()
        gitReviewPhaseByKey.removeAll()
        activeGitReviewStagedByWorkspaceKey.removeAll()
        workspaceBoardByKey.removeAll()
        workspaceBoardPhaseByKey.removeAll()
        workspaceScriptsByKey.removeAll()
        artifactsByHost.removeAll()
        filePreviewErrorByKey.removeAll()
        terminalRevisionByHost.removeAll()
        focusedInspectorSlot = 0
        isInspectorFocused = false

        activeGitRebaseStatus = nil
        activeGitPrStatus = nil
        isGitPrStatusLoading = false
        activeGitBranches.removeAll()
        patrolMetadataByWorkspaceKey.removeAll()
        isPatrolRunningByWorkspaceKey.removeAll()
        commitHistoryByWorkspaceKey.removeAll()
        reviewCommentsByScopeKey.removeAll()
        viewedDiffPathsByScopeKey.removeAll()
        reviewViewStateByScopeKey.removeAll()
        reviewViewStateOrder.removeAll()
        expandedDirsByWorkspaceKey.removeAll()
        artifactDetailByCacheKey.removeAll()
        artifactDetailOrder.removeAll()
        sideQuestionMetaByThreadKey.removeAll()
        pendingSideQuestionContextByThreadKey.removeAll()
        sideQuestionPendingQuotesByThreadKey.removeAll()
        sideQuestionPendingAttachmentsByThreadKey.removeAll()
        sideQuestionModelOverrideByThreadKey.removeAll()
        activePreviewTunnelsByKey.removeAll()
        gitUnstagedCountByWorkspaceKey.removeAll()
        gitStagedCountByWorkspaceKey.removeAll()
        untrackedFileDiffsByKey.removeAll()
        isLaunchpadActiveByScopeKey.removeAll()
        lastFimLatencyMs = nil
        lastFimSource = nil
        filesRevealDirectoryPath = nil
    }
}
