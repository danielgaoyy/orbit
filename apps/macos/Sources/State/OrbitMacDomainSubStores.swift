import Foundation
import Observation

// MARK: - Modular @Observable Sub-Stores (Zero Monolithic Re-Render Blast Radius)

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
    public let archivedAtMs: Int64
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

    // Multi-thread `/btw` state keyed by `hostId::agentId::threadKey`
    public var sideQuestionsByThreadKey: [String: [OrbitSideQuestionMessage]] = [:]
    public var sideQuestionStreamingByThreadKey: [String: Bool] = [:]
    public var sideQuestionRequestIdByThreadKey: [String: String] = [:]
    public var sideQuestionWriteBlockedByThreadKey: [String: String] = [:]
    public var sideQuestionStepsByThreadKey: [String: [OrbitSideQuestionTraceStep]] = [:]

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

    // Multi-slot terminal tabs keyed by `hostId`
    public var terminalTabsByHost: [String: [OrbitMacTerminalTabItem]] = [:]

    // Scoped host selection inside Settings (independent of main Stage host)
    public var settingsHostId: String?

    @ObservationIgnored
    private var filePreviewOrder: [String] = []
    @ObservationIgnored
    var toastDismissTask: Task<Void, Never>?
    @ObservationIgnored
    var undoArchiveClearTask: Task<Void, Never>?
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
    public let terminalId: String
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
