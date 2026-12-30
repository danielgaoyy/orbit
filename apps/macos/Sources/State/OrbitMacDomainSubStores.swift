import Foundation
import Observation

// MARK: - Modular @Observable Sub-Stores (Zero Monolithic Re-Render Blast Radius)

/// Transient shell, modal, sidebar filter, banner, and toast UI state isolated from Stage & Fleet.
@MainActor
@Observable
public final class OrbitMacUIState {
    public var activeToast: OrbitMacToast?
    public var lastArchivedUndo: OrbitMacPendingArchiveUndoRecord?
    public var isNetworkOffline: Bool = false
    public var dismissedVersionMismatchByHost: [String: String] = [:]
    public var dismissedAppUpdateVersion: String? = nil
    public var dismissedPausedUpdateSummary: String? = nil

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

    // Patrol reports keyed by `hostId::cwd` (bounded LRU preserving active & running workspaces)
    public static let maxCachedPatrolReports: Int = 16
    public var patrolReportByWorkspaceKey: [String: OrbitPatrolReport] = [:]
    @ObservationIgnored
    var patrolReportOrder: [String] = []

    public func setPatrolReport(
        _ report: OrbitPatrolReport,
        forWorkspaceKey key: String,
        pinnedKeys: Set<String> = []
    ) {
        patrolReportByWorkspaceKey[key] = report
        if let idx = patrolReportOrder.firstIndex(of: key) {
            patrolReportOrder.remove(at: idx)
        }
        patrolReportOrder.append(key)
        while patrolReportOrder.count > Self.maxCachedPatrolReports {
            guard let victimIdx = patrolReportOrder.firstIndex(where: { $0 != key && !pinnedKeys.contains($0) }) else {
                break
            }
            let evicted = patrolReportOrder.remove(at: victimIdx)
            patrolReportByWorkspaceKey.removeValue(forKey: evicted)
        }
    }

    public func trimPatrolReports(keepingKeys: Set<String>) {
        guard patrolReportByWorkspaceKey.keys.contains(where: { !keepingKeys.contains($0) }) else { return }
        patrolReportByWorkspaceKey = patrolReportByWorkspaceKey.filter { keepingKeys.contains($0.key) }
        patrolReportOrder.removeAll { !keepingKeys.contains($0) }
    }

    // File editor dirty/stale tracking & bounded per-file preview cache keyed by `hostId::cwd::path`.
    // Raw editor buffers live in `@ObservationIgnored rawDirtyFileDraftsByKey` while `dirtyFileKeys`
    // mutates strictly on clean <-> dirty transitions so keystrokes on an already-dirty file trigger
    // ZERO `@Observable` invalidations across Inspector tab pills and FilesExplorer!
    public static let maxCachedFilePreviews: Int = 8
    @ObservationIgnored
    var rawDirtyFileDraftsByKey: [String: String] = [:]
    @ObservationIgnored
    public var dirtyFileEtagByKey: [String: String] = [:]
    public private(set) var dirtyFileDraftsVersion: UInt64 = 0
    public internal(set) var dirtyFileKeys: Set<String> = [] {
        didSet {
            if oldValue != dirtyFileKeys {
                dirtyFileDraftsVersion &+= 1
            }
        }
    }

    public var dirtyFileDraftsByKey: [String: String] {
        get {
            _ = dirtyFileKeys
            return rawDirtyFileDraftsByKey
        }
        set {
            rawDirtyFileDraftsByKey = newValue
            let nextKeys = Set(newValue.keys)
            dirtyFileEtagByKey = dirtyFileEtagByKey.filter { nextKeys.contains($0.key) }
            if dirtyFileKeys != nextKeys {
                dirtyFileKeys = nextKeys
            }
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
    var filePreviewOrder: [String] = []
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

    public init() {}

    public func dirtyFileDraft(forKey key: String) -> String? {
        _ = dirtyFileKeys
        return rawDirtyFileDraftsByKey[key]
    }

    public func hasDirtyFileDraft(forKey key: String) -> Bool {
        dirtyFileKeys.contains(key)
    }

    public func setDirtyFileDraft(_ content: String, etag: String? = nil, forKey key: String) {
        let wasDirty = rawDirtyFileDraftsByKey[key] != nil
        rawDirtyFileDraftsByKey[key] = content
        if let etag {
            if etag.isEmpty {
                dirtyFileEtagByKey.removeValue(forKey: key)
            } else {
                dirtyFileEtagByKey[key] = etag
            }
        } else if !wasDirty {
            dirtyFileEtagByKey.removeValue(forKey: key)
        }
        if !wasDirty {
            dirtyFileKeys.insert(key)
        }
    }

    public func etagForDirtyFile(forKey key: String) -> String? {
        dirtyFileEtagByKey[key]
    }

    @discardableResult
    public func removeDirtyFileDraft(forKey key: String) -> String? {
        dirtyFileEtagByKey.removeValue(forKey: key)
        guard let removed = rawDirtyFileDraftsByKey.removeValue(forKey: key) else { return nil }
        dirtyFileKeys.remove(key)
        return removed
    }

    public func removeDirtyFileDrafts(matchingPrefix prefix: String) {
        let cleanPrefix = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        guard !cleanPrefix.isEmpty else { return }
        let matching = rawDirtyFileDraftsByKey.keys.filter {
            $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/")
        }
        let matchingEtags = dirtyFileEtagByKey.keys.filter {
            $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/")
        }
        for key in matchingEtags {
            dirtyFileEtagByKey.removeValue(forKey: key)
        }
        guard !matching.isEmpty else { return }
        for key in matching {
            rawDirtyFileDraftsByKey.removeValue(forKey: key)
        }
        let nextKeys = Set(rawDirtyFileDraftsByKey.keys)
        if dirtyFileKeys != nextKeys {
            dirtyFileKeys = nextKeys
        }
    }

    public func remapDirtyFileDrafts(fromPrefix oldPrefix: String, toPrefix newPrefix: String) {
        let cleanOld = oldPrefix.hasSuffix("/") ? String(oldPrefix.dropLast()) : oldPrefix
        let cleanNew = newPrefix.hasSuffix("/") ? String(newPrefix.dropLast()) : newPrefix
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }
        let matchingEtags = dirtyFileEtagByKey.keys.filter {
            $0 == cleanOld || $0.hasPrefix(cleanOld + "/")
        }
        for key in matchingEtags {
            guard let etag = dirtyFileEtagByKey.removeValue(forKey: key) else { continue }
            let suffix = String(key.dropFirst(cleanOld.count))
            dirtyFileEtagByKey[cleanNew + suffix] = etag
        }
        let matching = rawDirtyFileDraftsByKey.keys.filter {
            $0 == cleanOld || $0.hasPrefix(cleanOld + "/")
        }
        guard !matching.isEmpty else { return }
        for key in matching {
            guard let draft = rawDirtyFileDraftsByKey.removeValue(forKey: key) else { continue }
            let suffix = String(key.dropFirst(cleanOld.count))
            rawDirtyFileDraftsByKey[cleanNew + suffix] = draft
        }
        let nextKeys = Set(rawDirtyFileDraftsByKey.keys)
        if dirtyFileKeys != nextKeys {
            dirtyFileKeys = nextKeys
        }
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

    public func trimFilePreviews(maxKeep: Int) {
        let keep = max(0, maxKeep)
        while filePreviewOrder.count > keep {
            let oldest = filePreviewOrder.removeFirst()
            filePreviewsByKey.removeValue(forKey: oldest)
        }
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
        rawDirtyFileDraftsByKey.removeAll()
        dirtyFileEtagByKey.removeAll()
        if !dirtyFileKeys.isEmpty { dirtyFileKeys.removeAll() }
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
        patrolReportOrder.removeAll()
        sessionCreatedPrsByScope.removeAll()
        rewoundToZeroScopes.removeAll()
        pendingJumpTarget = nil
    }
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
    public static let maxCachedWorkspaceFilesEntries = 6
    public static let maxCachedGitReviewEntries = 6
    public static let maxCachedWorkspaceBoardEntries = 6
    public static let maxCachedUntrackedDiffEntries = 16
    public static let maxCachedWorkspaceAuxEntries = 24

    @ObservationIgnored
    weak var ownerStore: OrbitMacAppStore?
    @ObservationIgnored
    var fallbackActiveWorkspaceKey: String = "__fallback__"

    // Scoped reactive keyed caches for Primary + Secondary split Inspector & pinned cross-workspace tabs
    public var workspaceFilesByKey: [String: [String]] = [:]
    public var workspaceFilesRevisionByKey: [String: UInt64] = [:]
    public var workspaceFilesPhaseByKey: [String: OrbitLoadPhase] = [:]
    public var gitReviewByModeKey: [String: FfiGitReviewSnapshot] = [:]
    public var gitReviewPhaseByKey: [String: OrbitLoadPhase] = [:]
    public var activeGitReviewStagedByWorkspaceKey: [String: Bool] = [:]
    public var gitStashesByWorkspaceKey: [String: [FfiGitStashEntry]] = [:]
    public var gitConflictsByWorkspaceKey: [String: [FfiGitConflictFile]] = [:]
    public var gitRebaseStatusByWorkspaceKey: [String: FfiGitRebaseStatus] = [:]
    public var gitBranchesByWorkspaceKey: [String: [FfiGitBranchInfo]] = [:]
    public var gitPrStatusByWorkspaceKey: [String: OrbitGitPrStatusSnapshot] = [:]
    public var isGitPrStatusLoadingByWorkspaceKey: [String: Bool] = [:]
    public var workspaceBoardByKey: [String: FfiWorkspaceBoard] = [:]
    public var workspaceBoardPhaseByKey: [String: OrbitLoadPhase] = [:]
    public var workspaceScriptsByKey: [String: [FfiWorkspaceScriptInfo]] = [:]
    public var artifactsByHost: [String: [FfiArtifactSummary]] = [:]
    public var filePreviewErrorByKey: [String: String] = [:]
    public var terminalRevisionByHost: [String: UInt64] = [:]
    public var focusedInspectorSlot: Int = 0
    public var isInspectorFocused: Bool = false

    private var effectiveActiveWorkspaceKey: String {
        if let ownerStore {
            return ownerStore.resolvedActiveWorkspaceCacheKey
        }
        return fallbackActiveWorkspaceKey
    }

    public var activeGitStashes: [FfiGitStashEntry] {
        get { gitStashesByWorkspaceKey[effectiveActiveWorkspaceKey] ?? [] }
        set { gitStashesByWorkspaceKey[effectiveActiveWorkspaceKey] = newValue }
    }

    public var activeGitConflicts: [FfiGitConflictFile] {
        get { gitConflictsByWorkspaceKey[effectiveActiveWorkspaceKey] ?? [] }
        set { gitConflictsByWorkspaceKey[effectiveActiveWorkspaceKey] = newValue }
    }

    public var activeGitRebaseStatus: FfiGitRebaseStatus? {
        get { gitRebaseStatusByWorkspaceKey[effectiveActiveWorkspaceKey] }
        set {
            let key = effectiveActiveWorkspaceKey
            if let newValue {
                gitRebaseStatusByWorkspaceKey[key] = newValue
            } else {
                gitRebaseStatusByWorkspaceKey.removeValue(forKey: key)
            }
        }
    }

    public var activeGitPrStatus: OrbitGitPrStatusSnapshot? {
        get { gitPrStatusByWorkspaceKey[effectiveActiveWorkspaceKey] }
        set {
            let key = effectiveActiveWorkspaceKey
            if let newValue {
                gitPrStatusByWorkspaceKey[key] = newValue
            } else {
                gitPrStatusByWorkspaceKey.removeValue(forKey: key)
            }
        }
    }

    public var isGitPrStatusLoading: Bool {
        get { isGitPrStatusLoadingByWorkspaceKey[effectiveActiveWorkspaceKey] ?? false }
        set {
            let key = effectiveActiveWorkspaceKey
            if newValue {
                isGitPrStatusLoadingByWorkspaceKey[key] = true
            } else {
                isGitPrStatusLoadingByWorkspaceKey.removeValue(forKey: key)
            }
        }
    }

    public var activeGitBranches: [FfiGitBranchInfo] {
        get { gitBranchesByWorkspaceKey[effectiveActiveWorkspaceKey] ?? [] }
        set { gitBranchesByWorkspaceKey[effectiveActiveWorkspaceKey] = newValue }
    }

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
    var workspaceFilesOrder: [String] = []
    @ObservationIgnored
    var gitReviewOrder: [String] = []
    @ObservationIgnored
    var workspaceBoardOrder: [String] = []
    @ObservationIgnored
    var untrackedDiffOrder: [String] = []
    @ObservationIgnored
    var commitHistoryOrder: [String] = []
    @ObservationIgnored
    var gitStashesOrder: [String] = []
    @ObservationIgnored
    var gitBranchesOrder: [String] = []
    @ObservationIgnored
    var gitPrStatusOrder: [String] = []
    @ObservationIgnored
    var pendingUntrackedDiffPathsByWorkspaceKey: [String: Set<String>] = [:]
    @ObservationIgnored
    public var sideQuestionDraftByThreadKey: [String: String] = [:]
    @ObservationIgnored
    var sideQuestionDeltaPendingByThreadKey: [String: [String: String]] = [:]
    @ObservationIgnored
    var sideQuestionThinkingPendingByThreadKey: [String: [String: String]] = [:]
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

    public func setWorkspaceFiles(_ files: [String], forKey key: String) {
        if workspaceFilesByKey[key] != files {
            workspaceFilesByKey[key] = files
            workspaceFilesRevisionByKey[key, default: 0] &+= 1
        }
        touchOrder(key, in: &workspaceFilesOrder)
        let activeWsKey = effectiveActiveWorkspaceKey
        while workspaceFilesOrder.count > Self.maxCachedWorkspaceFilesEntries {
            guard let victimIdx = workspaceFilesOrder.firstIndex(where: { $0 != key && $0 != activeWsKey }) else {
                break
            }
            let evicted = workspaceFilesOrder.remove(at: victimIdx)
            workspaceFilesByKey.removeValue(forKey: evicted)
            workspaceFilesRevisionByKey.removeValue(forKey: evicted)
            workspaceFilesPhaseByKey.removeValue(forKey: evicted)
        }
    }

    public func setGitReview(_ review: FfiGitReviewSnapshot, forModeKey key: String) {
        if gitReviewByModeKey[key] != review {
            gitReviewByModeKey[key] = review
        }
        touchOrder(key, in: &gitReviewOrder)
        let activePrefix = "\(effectiveActiveWorkspaceKey)::"
        while gitReviewOrder.count > Self.maxCachedGitReviewEntries {
            guard let victimIdx = gitReviewOrder.firstIndex(where: { $0 != key && !$0.hasPrefix(activePrefix) }) else {
                break
            }
            let evicted = gitReviewOrder.remove(at: victimIdx)
            gitReviewByModeKey.removeValue(forKey: evicted)
            gitReviewPhaseByKey.removeValue(forKey: evicted)
        }
    }

    public func setWorkspaceBoard(_ board: FfiWorkspaceBoard, forKey key: String) {
        if workspaceBoardByKey[key] != board {
            workspaceBoardByKey[key] = board
        }
        touchOrder(key, in: &workspaceBoardOrder)
        let activeBoardKey: String? = {
            guard let owner = ownerStore,
                  let hid = owner.resolvedWorkbenchHostId(),
                  let wsId = owner.activeWorkspaceId,
                  !hid.isEmpty, !wsId.isEmpty else {
                return nil
            }
            return Self.boardCacheKey(hostId: hid, workspaceId: wsId)
        }()
        while workspaceBoardOrder.count > Self.maxCachedWorkspaceBoardEntries {
            guard let victimIdx = workspaceBoardOrder.firstIndex(where: { $0 != key && $0 != activeBoardKey }) else {
                break
            }
            let evicted = workspaceBoardOrder.remove(at: victimIdx)
            workspaceBoardByKey.removeValue(forKey: evicted)
            workspaceBoardPhaseByKey.removeValue(forKey: evicted)
        }
    }

    public func setUntrackedFileDiff(_ diff: FfiDiffFile, forKey key: String) {
        if untrackedFileDiffsByKey[key] != diff {
            untrackedFileDiffsByKey[key] = diff
        }
        touchOrder(key, in: &untrackedDiffOrder)
        while untrackedDiffOrder.count > Self.maxCachedUntrackedDiffEntries {
            let evicted = untrackedDiffOrder.removeFirst()
            if evicted != key {
                untrackedFileDiffsByKey.removeValue(forKey: evicted)
            }
        }
    }

    public func setCommitHistory(_ history: [String], forWorkspaceKey key: String) {
        if commitHistoryByWorkspaceKey[key] != history {
            commitHistoryByWorkspaceKey[key] = history
        }
        touchOrder(key, in: &commitHistoryOrder)
        let activeWsKey = effectiveActiveWorkspaceKey
        while commitHistoryOrder.count > Self.maxCachedWorkspaceAuxEntries {
            guard let victimIdx = commitHistoryOrder.firstIndex(where: { $0 != key && $0 != activeWsKey }) else {
                break
            }
            let evicted = commitHistoryOrder.remove(at: victimIdx)
            commitHistoryByWorkspaceKey.removeValue(forKey: evicted)
        }
    }

    public func setGitStashes(_ stashes: [FfiGitStashEntry], forWorkspaceKey key: String) {
        if gitStashesByWorkspaceKey[key] != stashes {
            gitStashesByWorkspaceKey[key] = stashes
        }
        touchOrder(key, in: &gitStashesOrder)
        let activeWsKey = effectiveActiveWorkspaceKey
        while gitStashesOrder.count > Self.maxCachedWorkspaceAuxEntries {
            guard let victimIdx = gitStashesOrder.firstIndex(where: { $0 != key && $0 != activeWsKey }) else {
                break
            }
            let evicted = gitStashesOrder.remove(at: victimIdx)
            gitStashesByWorkspaceKey.removeValue(forKey: evicted)
        }
    }

    public func setGitBranches(_ branches: [FfiGitBranchInfo], forWorkspaceKey key: String) {
        if gitBranchesByWorkspaceKey[key] != branches {
            gitBranchesByWorkspaceKey[key] = branches
        }
        touchOrder(key, in: &gitBranchesOrder)
        let activeWsKey = effectiveActiveWorkspaceKey
        while gitBranchesOrder.count > Self.maxCachedWorkspaceAuxEntries {
            guard let victimIdx = gitBranchesOrder.firstIndex(where: { $0 != key && $0 != activeWsKey }) else {
                break
            }
            let evicted = gitBranchesOrder.remove(at: victimIdx)
            gitBranchesByWorkspaceKey.removeValue(forKey: evicted)
        }
    }

    public func setGitPrStatus(_ status: OrbitGitPrStatusSnapshot, forWorkspaceKey key: String) {
        if gitPrStatusByWorkspaceKey[key] != status {
            gitPrStatusByWorkspaceKey[key] = status
        }
        touchOrder(key, in: &gitPrStatusOrder)
        let activeWsKey = effectiveActiveWorkspaceKey
        while gitPrStatusOrder.count > Self.maxCachedWorkspaceAuxEntries {
            guard let victimIdx = gitPrStatusOrder.firstIndex(where: {
                $0 != key
                    && $0 != activeWsKey
                    && isGitPrStatusLoadingByWorkspaceKey[$0] != true
            }) else {
                break
            }
            let evicted = gitPrStatusOrder.remove(at: victimIdx)
            gitPrStatusByWorkspaceKey.removeValue(forKey: evicted)
        }
    }

    public func removeUntrackedFileDiff(forKey key: String) {
        untrackedFileDiffsByKey.removeValue(forKey: key)
        untrackedDiffOrder.removeAll { $0 == key }
    }

    private func touchOrder(_ key: String, in order: inout [String]) {
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
        }
        order.append(key)
    }

    /// Gentle idle/background trim capping multi-workspace caches while keeping the active workspace intact.
    public func trimToBudget(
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
        if workspaceFilesByKey.count > 3 {
            workspaceFilesByKey = workspaceFilesByKey.filter { $0.key == keepWsKey }
            workspaceFilesRevisionByKey = workspaceFilesRevisionByKey.filter { $0.key == keepWsKey }
            workspaceFilesPhaseByKey = workspaceFilesPhaseByKey.filter { $0.key == keepWsKey }
            workspaceFilesOrder.removeAll { $0 != keepWsKey }
        }
        if gitReviewByModeKey.count > 3 {
            let keepPrefix = keepWsKey.map { "\($0)::" }
            gitReviewByModeKey = gitReviewByModeKey.filter { key, _ in
                guard let keepPrefix else { return false }
                return key.hasPrefix(keepPrefix)
            }
            gitReviewPhaseByKey = gitReviewPhaseByKey.filter { key, _ in
                guard let keepPrefix else { return false }
                return key.hasPrefix(keepPrefix)
            }
            gitReviewOrder.removeAll { key in
                guard let keepPrefix else { return true }
                return !key.hasPrefix(keepPrefix)
            }
        }
        if workspaceBoardByKey.count > 3 {
            let keepBoardKey: String? = {
                guard let hid = activeHostId, let wsId = activeWorkspaceId, !hid.isEmpty, !wsId.isEmpty else {
                    return nil
                }
                return Self.boardCacheKey(hostId: hid, workspaceId: wsId)
            }()
            workspaceBoardByKey = workspaceBoardByKey.filter { $0.key == keepBoardKey }
            workspaceBoardPhaseByKey = workspaceBoardPhaseByKey.filter { $0.key == keepBoardKey }
            workspaceBoardOrder.removeAll { $0 != keepBoardKey }
        }
        if untrackedFileDiffsByKey.count > 8 {
            untrackedFileDiffsByKey.removeAll()
            untrackedDiffOrder.removeAll()
        }
        if artifactDetailByCacheKey.count > 6 {
            while artifactDetailOrder.count > 6 {
                let evicted = artifactDetailOrder.removeFirst()
                artifactDetailByCacheKey.removeValue(forKey: evicted)
            }
        }
    }

    public func cleanupScopeState(scopeKey: String) {
        isLaunchpadActiveByScopeKey.removeValue(forKey: scopeKey)
        reviewCommentsByScopeKey.removeValue(forKey: scopeKey)
        viewedDiffPathsByScopeKey.removeValue(forKey: scopeKey)
        reviewViewStateByScopeKey.removeValue(forKey: scopeKey)
        reviewViewStateOrder.removeAll(where: { $0 == scopeKey })
        let threadPrefix = "\(scopeKey)::"
        var threadKeys = Set<String>()
        for k in sideQuestionMetaByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in pendingSideQuestionContextByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionPendingQuotesByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionPendingAttachmentsByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionModelOverrideByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionDraftByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionDeltaPendingByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionThinkingPendingByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionFlushTaskByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionFlushTokenByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }
        for k in sideQuestionGenerationByThreadKey.keys where k.hasPrefix(threadPrefix) { threadKeys.insert(k) }

        for key in threadKeys {
            sideQuestionFlushTaskByThreadKey.removeValue(forKey: key)?.cancel()
            sideQuestionMetaByThreadKey.removeValue(forKey: key)
            pendingSideQuestionContextByThreadKey.removeValue(forKey: key)
            sideQuestionPendingQuotesByThreadKey.removeValue(forKey: key)
            sideQuestionPendingAttachmentsByThreadKey.removeValue(forKey: key)
            sideQuestionModelOverrideByThreadKey.removeValue(forKey: key)
            sideQuestionDraftByThreadKey.removeValue(forKey: key)
            sideQuestionDeltaPendingByThreadKey.removeValue(forKey: key)
            sideQuestionThinkingPendingByThreadKey.removeValue(forKey: key)
            sideQuestionFlushTokenByThreadKey.removeValue(forKey: key)
            sideQuestionGenerationByThreadKey.removeValue(forKey: key)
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
        if workspaceFilesByKey.keys.contains(where: { $0 != keepWsKey }) {
            workspaceFilesByKey = workspaceFilesByKey.filter { $0.key == keepWsKey }
            workspaceFilesRevisionByKey = workspaceFilesRevisionByKey.filter { $0.key == keepWsKey }
            workspaceFilesPhaseByKey = workspaceFilesPhaseByKey.filter { $0.key == keepWsKey }
            workspaceFilesOrder.removeAll { $0 != keepWsKey }
        }
        let keepGitPrefix = keepWsKey.map { "\($0)::" }
        if gitReviewByModeKey.keys.contains(where: { key in
            guard let keepGitPrefix else { return true }
            return !key.hasPrefix(keepGitPrefix)
        }) {
            gitReviewByModeKey = gitReviewByModeKey.filter { key, _ in
                guard let keepGitPrefix else { return false }
                return key.hasPrefix(keepGitPrefix)
            }
            gitReviewPhaseByKey = gitReviewPhaseByKey.filter { key, _ in
                guard let keepGitPrefix else { return false }
                return key.hasPrefix(keepGitPrefix)
            }
            gitReviewOrder.removeAll { key in
                guard let keepGitPrefix else { return true }
                return !key.hasPrefix(keepGitPrefix)
            }
        }
        if gitStashesByWorkspaceKey.count > 4 {
            gitStashesByWorkspaceKey = gitStashesByWorkspaceKey.filter { $0.key == keepWsKey }
            gitStashesOrder.removeAll { $0 != keepWsKey }
        }
        if gitConflictsByWorkspaceKey.count > 4 {
            gitConflictsByWorkspaceKey = gitConflictsByWorkspaceKey.filter { $0.key == keepWsKey }
        }
        if gitRebaseStatusByWorkspaceKey.count > 4 {
            gitRebaseStatusByWorkspaceKey = gitRebaseStatusByWorkspaceKey.filter { $0.key == keepWsKey }
        }
        if gitBranchesByWorkspaceKey.count > 4 {
            gitBranchesByWorkspaceKey = gitBranchesByWorkspaceKey.filter { $0.key == keepWsKey }
            gitBranchesOrder.removeAll { $0 != keepWsKey }
        }
        if gitPrStatusByWorkspaceKey.count > 4 {
            gitPrStatusByWorkspaceKey = gitPrStatusByWorkspaceKey.filter {
                $0.key == keepWsKey || isGitPrStatusLoadingByWorkspaceKey[$0.key] == true
            }
            gitPrStatusOrder.removeAll {
                $0 != keepWsKey && isGitPrStatusLoadingByWorkspaceKey[$0] != true
            }
            isGitPrStatusLoadingByWorkspaceKey = isGitPrStatusLoadingByWorkspaceKey.filter {
                $0.key == keepWsKey || $0.value
            }
        }
        if commitHistoryByWorkspaceKey.count > 4 {
            commitHistoryByWorkspaceKey = commitHistoryByWorkspaceKey.filter { $0.key == keepWsKey }
            commitHistoryOrder.removeAll { $0 != keepWsKey }
        }
        let keepBoardKey: String? = {
            guard let hid = activeHostId, let wsId = activeWorkspaceId, !hid.isEmpty, !wsId.isEmpty else {
                return nil
            }
            return Self.boardCacheKey(hostId: hid, workspaceId: wsId)
        }()
        if workspaceBoardByKey.keys.contains(where: { $0 != keepBoardKey }) {
            workspaceBoardByKey = workspaceBoardByKey.filter { $0.key == keepBoardKey }
            workspaceBoardPhaseByKey = workspaceBoardPhaseByKey.filter { $0.key == keepBoardKey }
            workspaceBoardOrder.removeAll { $0 != keepBoardKey }
        }
        if !untrackedFileDiffsByKey.isEmpty {
            untrackedFileDiffsByKey.removeAll()
            untrackedDiffOrder.removeAll()
        }
        if !artifactDetailByCacheKey.isEmpty {
            artifactDetailByCacheKey.removeAll()
            artifactDetailOrder.removeAll()
        }
        if !filePreviewErrorByKey.isEmpty {
            filePreviewErrorByKey.removeAll()
        }
    }

    public func resetAll() {
        for (_, task) in sideQuestionFlushTaskByThreadKey {
            task.cancel()
        }
        sideQuestionFlushTaskByThreadKey.removeAll()
        sideQuestionDeltaPendingByThreadKey.removeAll()
        sideQuestionThinkingPendingByThreadKey.removeAll()
        sideQuestionFlushTokenByThreadKey.removeAll()
        sideQuestionGenerationByThreadKey.removeAll()
        sideQuestionDraftByThreadKey.removeAll()
        inFlightWorkspaceFilesKeys.removeAll()
        inFlightGitReviewModeKeys.removeAll()
        inFlightWorkspaceBoardKeys.removeAll()
        inFlightArtifactHosts.removeAll()
        pendingTerminalBeforeIdsByHostSlot.removeAll()
        pendingTerminalCwdByHostSlot.removeAll()
        pendingUntrackedDiffPathsByWorkspaceKey.removeAll()

        workspaceFilesByKey.removeAll()
        workspaceFilesRevisionByKey.removeAll()
        workspaceFilesPhaseByKey.removeAll()
        gitReviewByModeKey.removeAll()
        gitReviewPhaseByKey.removeAll()
        activeGitReviewStagedByWorkspaceKey.removeAll()
        gitStashesByWorkspaceKey.removeAll()
        gitConflictsByWorkspaceKey.removeAll()
        gitRebaseStatusByWorkspaceKey.removeAll()
        gitBranchesByWorkspaceKey.removeAll()
        gitPrStatusByWorkspaceKey.removeAll()
        isGitPrStatusLoadingByWorkspaceKey.removeAll()
        workspaceBoardByKey.removeAll()
        workspaceBoardPhaseByKey.removeAll()
        workspaceScriptsByKey.removeAll()
        artifactsByHost.removeAll()
        filePreviewErrorByKey.removeAll()
        terminalRevisionByHost.removeAll()
        focusedInspectorSlot = 0
        isInspectorFocused = false

        patrolMetadataByWorkspaceKey.removeAll()
        isPatrolRunningByWorkspaceKey.removeAll()
        commitHistoryByWorkspaceKey.removeAll()
        commitHistoryOrder.removeAll()
        gitStashesOrder.removeAll()
        gitBranchesOrder.removeAll()
        gitPrStatusOrder.removeAll()
        reviewCommentsByScopeKey.removeAll()
        viewedDiffPathsByScopeKey.removeAll()
        reviewViewStateByScopeKey.removeAll()
        reviewViewStateOrder.removeAll()
        expandedDirsByWorkspaceKey.removeAll()
        artifactDetailByCacheKey.removeAll()
        artifactDetailOrder.removeAll()
        workspaceFilesOrder.removeAll()
        gitReviewOrder.removeAll()
        workspaceBoardOrder.removeAll()
        untrackedDiffOrder.removeAll()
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
