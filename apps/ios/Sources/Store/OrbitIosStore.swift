import Combine
import Foundation
import Network
import SwiftUI
import UIKit

// MARK: - Navigation & Composer Models

public enum OrbitSheetDestination: Identifiable, Equatable {
    case gitDiff(hostId: String? = nil, rootCwd: String? = nil)
    case pty(hostId: String? = nil, rootCwd: String? = nil)
    case qrPair
    case directoryBrowser
    case settings
    case workspaceBoard(workspaceId: String, hostId: String? = nil)
    case workspaceSessionDirectory(hostId: String, workspaceId: String)
    case sessionOverview
    case sideQuestion
    case workspaceFiles(initialPath: String? = nil, hostId: String? = nil, rootCwd: String? = nil)
    case automations
    case archivedThreads
    case spawnPeer(workspaceId: String, hostId: String? = nil)
    case createWorkspace(hostId: String? = nil, projectRoot: String, projectName: String, isGitRepo: Bool, moveAgentId: String?)
    case worktreeHandoff(hostId: String? = nil, workspaceId: String)
    case globalSearch
    case personalRouter
    case personalAgentBriefing
    case transcriptExport
    case subagentsList

    public var id: String {
        switch self {
        case let .gitDiff(hostId, rootCwd): return Self.scopedID("gitDiff", hostId, rootCwd)
        case let .pty(hostId, rootCwd): return Self.scopedID("pty", hostId, rootCwd)
        case .qrPair: return "qrPair"
        case .directoryBrowser: return "directoryBrowser"
        case .settings: return "settings"
        case let .workspaceBoard(wsId, hid): return "workspaceBoard:\(hid ?? ""):\(wsId)"
        case let .workspaceSessionDirectory(hid, wsId): return "workspaceSessionDirectory:\(hid):\(wsId)"
        case .sessionOverview: return "sessionOverview"
        case .sideQuestion: return "sideQuestion"
        case let .workspaceFiles(path, hostId, rootCwd):
            return Self.scopedID("workspaceFiles", hostId, rootCwd, path)
        case .automations: return "automations"
        case .archivedThreads: return "archivedThreads"
        case let .spawnPeer(wsId, hid): return "spawnPeer:\(hid ?? ""):\(wsId)"
        case let .createWorkspace(hid, root, _, _, moveId): return "createWorkspace:\(hid ?? ""):\(root):\(moveId ?? "")"
        case let .worktreeHandoff(hid, wsId): return "worktreeHandoff:\(hid ?? ""):\(wsId)"
        case .globalSearch: return "globalSearch"
        case .personalRouter: return "personalRouter"
        case .personalAgentBriefing: return "personalAgentBriefing"
        case .transcriptExport: return "transcriptExport"
        case .subagentsList: return "subagentsList"
        }
    }

    private static func scopedID(_ kind: String, _ parts: String?...) -> String {
        kind + parts.map { part in
            guard let part else { return "|-" }
            return "|\(part.utf8.count):\(part)"
        }.joined()
    }

    public var isGitDiff: Bool {
        if case .gitDiff = self { return true }
        return false
    }

    public var isPty: Bool {
        if case .pty = self { return true }
        return false
    }

    public var isWorkspaceFiles: Bool {
        if case .workspaceFiles = self { return true }
        return false
    }

    public var defaultDetent: PresentationDetent {
        switch self {
        case .spawnPeer, .createWorkspace:
            return .large
        default:
            return .large
        }
    }
}

public enum OrbitPadInspectorTab: String, CaseIterable, Identifiable, Equatable {
    case overview
    case diff
    case board
    case files
    case sideQuestion
    case subagent

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .overview: return "Overview"
        case .diff: return "Diff"
        case .board: return "Board"
        case .files: return "Files"
        case .sideQuestion: return "Side Q&A"
        case .subagent: return "Subagent"
        }
    }

    public var systemImage: String {
        switch self {
        case .overview: return "sidebar.right"
        case .diff: return "arrow.left.arrow.right"
        case .board: return "doc.richtext"
        case .files: return "folder"
        case .sideQuestion: return "bubble.left.and.bubble.right"
        case .subagent: return "sparkles.rectangle.stack"
        }
    }

    public var sidePanelKind: OrbitSidePanelTabKind {
        switch self {
        case .overview: return .overview
        case .diff: return .review
        case .board: return .board
        case .files: return .files
        case .sideQuestion: return .sideQuestion
        case .subagent: return .subagent
        }
    }
}

public enum OrbitRenameTarget: Identifiable, Equatable {
    case agent(hostId: String, agentId: String, currentTitle: String, currentHandle: String?)
    case workspace(hostId: String, workspaceId: String, currentTitle: String)
    case project(hostId: String, projectId: String, currentName: String)

    public var id: String {
        switch self {
        case let .agent(hid, aid, _, _): return "agent:\(hid):\(aid)"
        case let .workspace(hid, wid, _): return "ws:\(hid):\(wid)"
        case let .project(hid, pid, _): return "proj:\(hid):\(pid)"
        }
    }
}

public struct SideQuestionStepItem: Identifiable, Equatable, Sendable {
    public let id: String
    public var label: String
    public var status: String

    public init(id: String, label: String, status: String = "running") {
        self.id = id
        self.label = label
        self.status = status
    }
}

public struct SideQuestionEntry: Identifiable, Equatable {
    public let id: String
    public var requestId: String
    public let question: String
    public var answer: String
    public var blocks: [FfiRichBlock]?
    public var error: String?
    public var isStreaming: Bool
    public var isCancelled: Bool
    public var steps: [SideQuestionStepItem]
    public var writeBlocks: [String]
    public var strategy: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        requestId: String = "",
        question: String,
        answer: String = "",
        error: String? = nil,
        isStreaming: Bool = true,
        isCancelled: Bool = false,
        steps: [SideQuestionStepItem] = [],
        writeBlocks: [String] = [],
        strategy: String? = nil,
        createdAt: Date = Date(),
        blocks: [FfiRichBlock]? = nil
    ) {
        self.id = id
        self.requestId = requestId
        self.question = question
        self.answer = answer
        self.blocks = blocks
        self.error = error
        self.isStreaming = isStreaming
        self.isCancelled = isCancelled
        self.steps = steps
        self.writeBlocks = writeBlocks
        self.strategy = strategy
        self.createdAt = createdAt
    }
}

public struct HostDaemonUpgradeState: Equatable {
    public var isUpgrading: Bool = false
    public var statusMessage: String? = nil
    public var error: String? = nil
}

public enum OrbitSlashDirective: String, CaseIterable, Identifiable, Equatable, Sendable {
    case plan
    case goal
    case review
    case compact
    case orbit
    case orbitHandoff = "orbit-handoff"
    case orbitCommittee = "orbit-committee"
    case orbitAdvisor = "orbit-advisor"

    public var id: String { rawValue }

    public var badgeLabel: String { "/\(rawValue)" }

    public var title: String {
        switch self {
        case .plan: return "Plan Architecture"
        case .goal: return "Autonomous Goal"
        case .review: return "Review Changes"
        case .compact: return "Compact Context"
        case .orbit: return "Orbit Multi-Agent"
        case .orbitHandoff: return "Task Handoff"
        case .orbitCommittee: return "Committee Planning"
        case .orbitAdvisor: return "Read-Only Advisor"
        }
    }

    public var subtitle: String {
        switch self {
        case .plan: return "Draft step-by-step plan first"
        case .goal: return "Work autonomously until the goal is achieved"
        case .review: return "Audit working tree changes"
        case .compact: return "Compress session context"
        case .orbit: return "Coordinate specialist agents across profiles"
        case .orbitHandoff: return "Hand off cleanly to a specialist worktree"
        case .orbitCommittee: return "Multi-model planning, implementation & review"
        case .orbitAdvisor: return "Independent read-only second opinion"
        }
    }

    public var icon: String {
        switch self {
        case .plan: return "checklist"
        case .goal: return "target"
        case .review: return "doc.text.magnifyingglass"
        case .compact: return "rectangle.compress.vertical"
        case .orbit: return "square.3.layers.3d"
        case .orbitHandoff: return "paperplane"
        case .orbitCommittee: return "person.3"
        case .orbitAdvisor: return "sparkles"
        }
    }

    public var ffiValue: FfiSlashDirective {
        switch self {
        case .plan: return .plan
        case .goal: return .goal
        case .review: return .review
        case .compact: return .compact
        case .orbit: return .orbit
        case .orbitHandoff: return .orbitHandoff
        case .orbitCommittee: return .orbitCommittee
        case .orbitAdvisor: return .orbitAdvisor
        }
    }

    public init?(ffiValue: FfiSlashDirective?) {
        guard let ffiValue else { return nil }
        switch ffiValue {
        case .plan: self = .plan
        case .goal: self = .goal
        case .review: self = .review
        case .compact: self = .compact
        case .orbit: self = .orbit
        case .orbitHandoff: self = .orbitHandoff
        case .orbitCommittee: self = .orbitCommittee
        case .orbitAdvisor: self = .orbitAdvisor
        }
    }
}

public extension OrbitSlashDirective {
    static func iconName(forSlashCommandId id: String) -> String {
        switch id {
        case "plan": return "checklist"
        case "goal": return "target"
        case "review": return "doc.text.magnifyingglass"
        case "diff": return "arrow.left.arrow.right"
        case "btw": return "bubble.left.and.bubble.right"
        case "files": return "folder"
        case "compact": return "rectangle.compress.vertical"
        case "orbit": return "square.3.layers.3d"
        case "orbit-handoff": return "paperplane"
        case "orbit-committee": return "person.3"
        case "orbit-advisor": return "sparkles"
        case "ask", "supervised": return "shield"
        case "edits", "auto": return "checkmark.shield"
        case "full": return "shield.slash"
        case "terminal": return "terminal"
        case "new": return "square.and.pencil"
        case "settings": return "gearshape"
        default: return "command"
        }
    }
}

public struct InlineMentionRegistration: Equatable, Hashable {
    public let token: String
    public let item: ComposerContextItem

    public init(token: String, item: ComposerContextItem) {
        self.token = token
        self.item = item
    }
}

public enum OrbitDrawerFilter: String, CaseIterable, Identifiable, Equatable {
    case all
    case active
    case approvals

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "All"
        case .active: return "Active"
        case .approvals: return "Approvals"
        }
    }
}

public enum OrbitSidebarProjectSort: String, CaseIterable, Identifiable, Equatable {
    case recent
    case alphabetical
    case manual

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .recent: return "Recent"
        case .alphabetical: return "Name"
        case .manual: return "Custom"
        }
    }

    public var ffiValue: FfiSidebarProjectSort {
        switch self {
        case .recent: return .recent
        case .alphabetical: return .alphabetical
        case .manual: return .manual
        }
    }

    public static func fromFfi(_ ffi: FfiSidebarProjectSort) -> OrbitSidebarProjectSort {
        switch ffi {
        case .recent: return .recent
        case .alphabetical: return .alphabetical
        case .manual: return .manual
        }
    }
}

extension OrbitStepDisplayMode {
    public var label: String {
        switch self {
        case .alwaysCollapsed:
            return OrbitL10n.tr("stepDisplay.alwaysCollapsed", defaultValue: "Collapsed")
        case .expandActive:
            return OrbitL10n.tr("Active only")
        case .alwaysExpanded:
            return OrbitL10n.tr("stepDisplay.alwaysExpanded", defaultValue: "Expanded")
        }
    }

    public var ffiValue: FfiStepDisplayMode {
        switch self {
        case .alwaysCollapsed: return .alwaysCollapsed
        case .expandActive: return .expandActive
        case .alwaysExpanded: return .alwaysExpanded
        }
    }

    public static func fromFfi(_ ffi: FfiStepDisplayMode) -> OrbitStepDisplayMode {
        switch ffi {
        case .alwaysCollapsed: return .alwaysCollapsed
        case .expandActive: return .expandActive
        case .alwaysExpanded: return .alwaysExpanded
        }
    }
}

public enum OrbitSidebarThreadFilter: String, CaseIterable, Identifiable, Equatable {
    case all
    case activeUnread

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return "All"
        case .activeUnread: return "Active & unread"
        }
    }

    public var ffiValue: FfiSidebarThreadFilter {
        switch self {
        case .all: return .all
        case .activeUnread: return .activeUnread
        }
    }

    public static func fromFfi(_ ffi: FfiSidebarThreadFilter) -> OrbitSidebarThreadFilter {
        switch ffi {
        case .all: return .all
        case .activeUnread: return .activeUnread
        }
    }
}

public enum ComposerContextItem: Identifiable, Equatable, Hashable, Sendable {
    case file(path: String)
    case gitDiff(staged: Bool, label: String)
    case terminalOutput(label: String, content: String)
    case assistantQuote(id: String, label: String, excerpt: String)
    case stagedImage(
        id: String,
        filename: String,
        remotePath: String?,
        previewData: Data,
        sizeBytes: Int,
        isUploading: Bool
    )
    case stagedFile(
        id: String,
        filename: String,
        remotePath: String?,
        sizeBytes: Int,
        isUploading: Bool
    )
    case inlineFile(
        id: String,
        filename: String,
        content: String,
        lineCount: Int,
        sizeBytes: Int
    )

    public var id: String {
        switch self {
        case let .file(path):
            return "file:\(path)"
        case let .gitDiff(staged, _):
            return "diff:\(staged ? "staged" : "unstaged")"
        case .terminalOutput:
            return "terminal:active"
        case let .assistantQuote(id, _, _):
            return "quote:\(id)"
        case let .stagedImage(id, _, _, _, _, _):
            return "img:\(id)"
        case let .stagedFile(id, _, _, _, _):
            return "sfile:\(id)"
        case let .inlineFile(id, _, _, _, _):
            return "ifile:\(id)"
        }
    }

    public var chipLabel: String {
        switch self {
        case let .file(path):
            return OrbitFormatters.shortPath(path)
        case let .gitDiff(_, label):
            return label
        case let .terminalOutput(label, _):
            return label
        case let .assistantQuote(_, label, _):
            return label
        case let .stagedImage(_, filename, _, _, _, _):
            return filename
        case let .stagedFile(_, filename, _, _, _):
            return filename
        case let .inlineFile(_, filename, _, _, _):
            return filename
        }
    }

    public var icon: String {
        switch self {
        case let .file(path):
            return OrbitFormatters.semanticFileIcon(for: OrbitFormatters.shortPath(path))
        case let .stagedFile(_, filename, _, _, _):
            return OrbitFormatters.semanticFileIcon(for: filename)
        case let .inlineFile(_, filename, _, _, _):
            return OrbitFormatters.semanticFileIcon(for: filename)
        case let .gitDiff(staged, _):
            return staged ? "arrow.left.arrow.right" : "doc.badge.plus"
        case .terminalOutput:
            return "terminal"
        case .assistantQuote:
            return "text.quote"
        case .stagedImage:
            return "photo"
        }
    }
}

public struct QuotedDiffSnippet: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let lineNumber: UInt32?
    public let kind: FfiDiffLineKind
    public let content: String

    public var chipLabel: String {
        let base = OrbitFormatters.shortPath(path)
        if let line = lineNumber {
            return "\(base):L\(line)"
        }
        return base
    }
}

public struct QueuedPromptItem: Identifiable, Equatable, Sendable {
    public let id: String
    public var text: String
    public var slashDirective: OrbitSlashDirective?
    public var attachedContexts: [ComposerContextItem]
    public var quotedDiffSnippets: [QuotedDiffSnippet]
    public var badges: [FfiPromptBadge]
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        text: String,
        slashDirective: OrbitSlashDirective?,
        attachedContexts: [ComposerContextItem],
        quotedDiffSnippets: [QuotedDiffSnippet],
        badges: [FfiPromptBadge] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.slashDirective = slashDirective
        self.attachedContexts = attachedContexts
        self.quotedDiffSnippets = quotedDiffSnippets
        self.badges = badges
        self.createdAt = createdAt
    }

    public var summaryPreview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        if let dir = slashDirective {
            return dir.badgeLabel
        }
        if let firstCtx = attachedContexts.first {
            return firstCtx.chipLabel
        }
        if let firstQuote = quotedDiffSnippets.first {
            return firstQuote.chipLabel
        }
        if let firstBadge = badges.first {
            return firstBadge.label
        }
        return "Queued follow-up"
    }

    public var attachmentCount: Int {
        let localCount = (slashDirective != nil ? 1 : 0) + attachedContexts.count + quotedDiffSnippets.count
        return max(localCount, badges.count)
    }
}

public enum OrbitBusySubmitMode: String, CaseIterable, Identifiable, Equatable {
    case queue
    case steer

    public var id: String { rawValue }
}

private struct PersistedComposerContextDTO: Codable {
    let kind: String
    let id: String?
    let label: String?
    let secondary: String?
    let content: String?
    let staged: Bool?
    let lineNumber: UInt32?
    let sizeBytes: Int?
    let lineCount: Int?
}

private struct PersistedQuotedDiffDTO: Codable {
    let id: String
    let path: String
    let lineNumber: UInt32?
    let kindTag: String
    let content: String
}

private struct PersistedComposerDraftDTO: Codable {
    let text: String
    let slashDirectiveRaw: String?
    let contexts: [PersistedComposerContextDTO]
    let quotes: [PersistedQuotedDiffDTO]
    let isFromRemote: Bool?

    init(
        text: String,
        slashDirectiveRaw: String?,
        contexts: [PersistedComposerContextDTO],
        quotes: [PersistedQuotedDiffDTO],
        isFromRemote: Bool? = nil
    ) {
        self.text = text
        self.slashDirectiveRaw = slashDirectiveRaw
        self.contexts = contexts
        self.quotes = quotes
        self.isFromRemote = isFromRemote
    }
}

public struct OrbitScopeComposerDraft: Equatable {
    public var text: String
    public var slashDirective: OrbitSlashDirective?
    public var attachedContexts: [ComposerContextItem]
    public var quotedDiffSnippets: [QuotedDiffSnippet]
    public var registeredInlineMentions: [InlineMentionRegistration]
    public var isFromRemote: Bool = false
}

private struct OrbitFailedAttachmentPayload {
    let hostId: String
    let contextId: String
    let filename: String
    let mimeType: String?
    let data: Data
    let completedItem: @MainActor (FfiStagedAttachment) -> ComposerContextItem
}

// MARK: - Side Question Stream Bridge

#if compiler(<6)
// UniFFI's Swift 5 event and block DTOs contain only value types.
extension FfiSideQuestionEvent: @unchecked Sendable {}
extension FfiRichBlock: @unchecked Sendable {}
#endif

private final class WeakSideQuestionListenerBridge: SideQuestionListener, @unchecked Sendable {
    weak var owner: OrbitIosStore?
    let scopeKey: String
    let entryId: String
    private let deliveryQueue = DispatchQueue(label: "dev.orbit.ios.side-question", qos: .userInitiated)
    private var pendingDelta: (requestId: String, text: String)?
    private var flushScheduled = false

    init(owner: OrbitIosStore, scopeKey: String, entryId: String) {
        self.owner = owner
        self.scopeKey = scopeKey
        self.entryId = entryId
    }

    func onSideQuestionEvent(event: FfiSideQuestionEvent) {
        deliveryQueue.async { [self] in
            if case let .delta(requestId, text) = event {
                if pendingDelta?.requestId != requestId {
                    flushDelta()
                    pendingDelta = (requestId, "")
                }
                pendingDelta?.text.append(text)
                guard !flushScheduled else { return }
                flushScheduled = true
                deliveryQueue.asyncAfter(deadline: .now() + .milliseconds(32)) { [weak self] in
                    guard let self else { return }
                    self.flushScheduled = false
                    self.flushDelta()
                }
            } else {
                flushDelta()
                deliver(OrbitSideQuestionPayload.decode(event))
            }
        }
    }

    private func flushDelta() {
        guard let delta = pendingDelta else { return }
        pendingDelta = nil
        if !delta.text.isEmpty { deliver(.delta(delta.requestId, delta.text)) }
    }

    private func deliver(_ event: OrbitSideQuestionPayload) {
        DispatchQueue.main.async { [weak owner, scopeKey, entryId] in
            owner?.handleSideQuestionEvent(scopeKey: scopeKey, entryId: entryId, event: event)
        }
    }
}

// MARK: - Throttled Core Event Listener Bridge

private final class WeakMobileListenerBridge: MobileCoreListener, @unchecked Sendable {
    weak var owner: OrbitIosStore?

    init(owner: OrbitIosStore) {
        self.owner = owner
    }

    func onCoreEvent(event: FfiCoreEvent) {
        Task { @MainActor [weak owner] in
            owner?.handleCoreEvent(event)
        }
    }
}

// MARK: - Orbit iOS Store

@MainActor
public final class OrbitIosStore: ObservableObject {
    // High-frequency isolated observable slices (prevent stage/PTY ticks from invalidating unrelated UI)
    public let stageState = OrbitStageStreamState()
    public let terminalState = OrbitTerminalState()

    // Fleet & Host State
    @Published public private(set) var hosts: [FfiHostCard] = [] {
        didSet { refreshCachedActiveScheduleCount() }
    }
    @Published public private(set) var projects: [FfiClientProject] = []
    @Published public private(set) var projectOrder: [String] = []
    @Published public private(set) var totalPendingApprovals: UInt32 = 0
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
    public private(set) var hostSelectionEpoch: UInt64 = 0
    @Published public private(set) var currentHostDetail: FfiHostDetail?
    @Published public private(set) var hostDetailsByHostId: [String: FfiHostDetail] = [:]
    @Published public private(set) var cachedActiveScheduleCount = 0
    private var activeScheduleCountsByHostId: [String: Int] = [:]
    public private(set) var agentStageHostId: String? {
        get { stageState.agentStageHostId }
        set { stageState.setAgentStageHostId(newValue) }
    }
    private var agentStageScopeKey: String? = nil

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
    public private(set) var agentStage: FfiAgentStage? {
        get { stageState.agentStage }
        set {
            stageState.setAgentStage(newValue)
            refreshStageProjection()
        }
    }
    public let sidebarState = OrbitSidebarState()
    @Published public private(set) var sidebarView: FfiFleetSidebar?
    @Published public private(set) var slashCommands: [FfiSlashCommand] = []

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
    @Published public private(set) var workspaceFilesList: [String] = []
    @Published public private(set) var workspaceFilesScopeKey: String? = nil
    @Published public var activeWorkspaceFilePath: String? = nil
    @Published public var activeWorkspaceFileLine: Int? = nil
    @Published public var activeWorkspaceFileEndLine: Int? = nil
    @Published public var workspaceFileOpenNonce: UInt64 = 0
    @Published public private(set) var workspaceFileCache: [String: FfiWorkspaceFile] = [:]
    @Published public private(set) var workspaceFileLoadingPath: String? = nil
    @Published public private(set) var workspaceFileError: String? = nil
    @Published public private(set) var gitReview: FfiGitReview?
    @Published public private(set) var gitStagedDiffCache: [String: [FfiDiffFile]] = [:]
    @Published public private(set) var gitUnstagedDiffCache: [String: [FfiDiffFile]] = [:]
    private var memoryWarningObserver: NSObjectProtocol?
    private var lastAppliedStageFingerprint: String?
    private var pendingCoalescedStageForceFull = false
    private var gitReposInspectionCache: [String: FfiGitReposInspection] = [:]
    private var inflightGitReposInspectionKeys: Set<String> = []
    @Published public var gitStagedMode: Bool = false
    @Published public var gitReviewScope: OrbitGitReviewScope = .workingTree
    @Published public var jumpToDiffFilePath: String?
    public private(set) var terminalScreen: FfiTerminalScreen? {
        get { terminalState.terminalScreen }
        set {
            let tid = currentHostDetail?.activeTerminalId ?? currentHostDetail?.terminals.first?.terminalId
            terminalState.setTerminalScreen(newValue, terminalId: tid, hostId: selectedHostId)
        }
    }
    @Published public private(set) var localDaemonUri: String?
    @Published public private(set) var pasteboardHasStrings: Bool = false

    // Mission Workspaces, Side Questions, Subagents, Schedules & Updates
    /// Desktop `#182` parity: curated workspaces default collapsed to single rows;
    /// `expandedWorkspaceIds` tracks workspaces explicitly expanded inline.
    @Published public var expandedWorkspaceIds: Set<String> = [] {
        didSet {
            guard oldValue != expandedWorkspaceIds else { return }
            sidebarState.expandedWorkspaceIds = expandedWorkspaceIds
            scheduleSidebarProjection()
        }
    }
    @Published public var collapsedWorkspaceIds: Set<String> = [] {
        didSet {
            guard oldValue != collapsedWorkspaceIds else { return }
            sidebarState.collapsedWorkspaceIds = collapsedWorkspaceIds
            scheduleSidebarProjection()
        }
    }
    public var lastSelectedAgentByWorkspace: [String: String] = [:]
    public private(set) var threadManualOrder: [String: [String]] = [:]
    @Published public var collapsedInboxProjectIds: Set<String> = [] {
        didSet {
            guard oldValue != collapsedInboxProjectIds else { return }
            sidebarState.collapsedInboxProjectIds = collapsedInboxProjectIds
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
    @Published public private(set) var isNetworkOffline: Bool = false
    @Published public var stepDisplayMode: OrbitStepDisplayMode = .defaultMode {
        didSet {
            guard oldValue != stepDisplayMode else { return }
            let nextCoalesce = stepDisplayMode.coalescesExploration
            if coalesceExploration != nextCoalesce {
                coalesceExploration = nextCoalesce
            } else {
                refreshStageProjection()
            }
        }
    }
    @Published public var coalesceExploration: Bool = true {
        didSet {
            guard oldValue != coalesceExploration else { return }
            if coalesceExploration != stepDisplayMode.coalescesExploration {
                stepDisplayMode = OrbitStepDisplayMode.fromLegacyCoalesceExploration(coalesceExploration)
            } else {
                refreshStageProjection()
            }
        }
    }
    @Published public var defaultPermissionModeRaw: String = "accept_edits"
    private var defaultPermissionModeUpdatedAtMs: Int64 = 0
    public var defaultPermissionMode: FfiSessionMode {
        let mode = OrbitFormatters.normalizePermissionMode(Self.sessionModeFromRaw(defaultPermissionModeRaw))
        return mode == .plan ? .acceptEdits : mode
    }
    @Published public var preferredLanguageCode: String = "" {
        didSet { if oldValue != preferredLanguageCode { scheduleSidebarProjection() } }
    }
    public var preferredLocale: Locale {
        preferredLanguageCode.isEmpty ? .autoupdatingCurrent : Locale(identifier: preferredLanguageCode)
    }
    @Published public var toastIsWarning: Bool = false
    @Published public var renameTarget: OrbitRenameTarget? = nil
    private struct ProviderTimelineKey: Hashable {
        let hostId: String
        let parentAgentId: String
        let subagentId: String
        var storageKey: String { "\(hostId)::\(parentAgentId)::\(subagentId)" }
    }

    private struct WorkspaceEventsKey: Hashable {
        let hostId: String
        let workspaceId: String
    }

    private var providerTimelineRecency: [ProviderTimelineKey] = []
    private var providerTimelineReadAt: [ProviderTimelineKey: TimeInterval] = [:]
    private var openProviderTimelineByHost: [String: ProviderTimelineKey] = [:]
    private var dirtyProviderTimelines: Set<ProviderTimelineKey> = []
    private var providerTimelineTasks: [ProviderTimelineKey: Task<Void, Never>] = [:]
    private var workspaceEventReadAt: [WorkspaceEventsKey: TimeInterval] = [:]
    private var workspaceEventReads: [WorkspaceEventsKey: UUID] = [:]
    private var workspaceEventRecency: [WorkspaceEventsKey] = []
    @Published private var workspaceEventsCache: [WorkspaceEventsKey: [FfiWorkspaceEvent]] = [:]
    private var workspaceConflictCounts: [WorkspaceEventsKey: Int] = [:]
    private var gitDiffRecency: [String] = []

    @Published public private(set) var subagentTimelinesCache: [String: [FfiProviderSubagentEvent]] = [:]
    @Published public private(set) var scheduleRunsCache: [String: [FfiScheduleRunRecord]] = [:]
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
    @Published private(set) var pendingSheetDestinations: [OrbitSheetDestination] = []
    public var pendingSheetDestination: OrbitSheetDestination? { pendingSheetDestinations.first }
    @Published public var isDemoChatMode: Bool = false
    @Published public var stageFindQuery: String = ""
    @Published public var isStageFindBarVisible: Bool = false
    @Published public var jumpToTurnKey: String? = nil
    private var activeSideQuestionRequestIds: Set<String> = []
    private var workspaceFileCacheOrder: [String] = []
    private var isApplyingCloudPrefs: Bool = false
    private var composerDraftsByScope: [String: OrbitScopeComposerDraft] = [:]
    private var activeComposerScopeKey: String = ""
    private var failedUploadPayloadsByContextId: [String: OrbitFailedAttachmentPayload] = [:]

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
    private var hasUserCustomizedDraftModel: Bool = false
    private var draftSelectionsByHostProvider: [String: (modelId: String?, effort: FfiReasoningEffort?)] = [:]
    private var remoteSyncedComposerScopesByHost: [String: Set<String>] = [:]
    private var remoteDraftGlobalSequence: UInt64 = 0
    private var remoteDraftLatestSeqByScope: [String: UInt64] = [:]
    private var remoteDraftLatestSnapshotSeqByHost: [String: UInt64] = [:]
    private var locallyEditedComposerWireScopes: Set<String> = []
    private var maxSeenUserPromptSeqByAgentKey: [String: UInt64] = [:]
    private var seenServerQueueIdsByAgentKey: [String: Set<String>] = [:]
    private var onlineDraftSyncHostIds: Set<String> = []
    private var hasSyncedLiveCatalogDefault: Bool = false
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
    @Published public private(set) var containerWidth: CGFloat = 0
    @Published public private(set) var resolvedViewportLayout: OrbitResolvedViewportLayout = OrbitViewportLayoutClassifier.classify(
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
            UserDefaults.standard.set(drawerFilter.rawValue, forKey: Self.drawerFilterDefaultsKey)
            pushCloudSyncPreferencesPatch(["drawerFilter": drawerFilter.rawValue])
            refreshSidebar()
        }
    }
    @Published public var sidebarProjectSort: OrbitSidebarProjectSort = .recent {
        didSet {
            UserDefaults.standard.set(sidebarProjectSort.rawValue, forKey: Self.sidebarProjectSortDefaultsKey)
            updateUiPreferencesPatch(FfiClientUiPreferencesPatch(sidebarSortMode: sidebarProjectSort.ffiValue))
            refreshSidebar()
        }
    }
    @Published public var sidebarThreadFilter: OrbitSidebarThreadFilter = .all {
        didSet {
            UserDefaults.standard.set(sidebarThreadFilter.rawValue, forKey: Self.sidebarThreadFilterDefaultsKey)
            updateUiPreferencesPatch(FfiClientUiPreferencesPatch(sidebarFilterMode: sidebarThreadFilter.ffiValue))
            refreshSidebar()
        }
    }
    @Published public var collapsedProjectIds: Set<String> = [] {
        didSet {
            guard oldValue != collapsedProjectIds else { return }
            sidebarState.collapsedProjectIds = collapsedProjectIds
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
    @Published public private(set) var demoPendingPermissions: [FfiTimelineItem] = []
    @Published public private(set) var demoPendingQuestions: [FfiTimelineItem] = []
    @Published public private(set) var demoPrioritizeQuestion: Bool = false
    @Published public private(set) var hasDemoComposerLaunch: Bool = false
    @Published public var lastError: String?
    @Published public var toastMessage: String?

    // Zero-Server E2EE Cloud Sync (GitHub Device Flow + Secret Gist)
    @Published public private(set) var cloudSyncStatus: FfiCloudSyncStatus?
    @Published public private(set) var cloudSyncBusy: Bool = false
    @Published public var cloudSyncError: String?
    @Published public private(set) var cloudSyncAuthFlow: FfiCloudAuthFlowStart?
    private var cloudDeviceFlowTask: Task<Void, Never>?

    // 5.0 Parity State — Global Overview, Keychain, Push/LiveActivity, 6-Tab Automations, Git Write, Search, Router & Mesh
    @Published public var isShowingGlobalOverview: Bool = false
    @Published public var isShowingPersonalAgentSetup: Bool = false
    @Published public internal(set) var personalAgentBriefing: FfiPersonalAgentBriefing? = nil
    @Published public var dismissedAwayBannerKey: String? = nil
    @Published public var dismissedPlanVersionBySession: [String: String] = [:]
    @Published public var observedLivePlanSessions: Set<String> = []
    @Published public private(set) var masterKeySource: OrbitKeychain.MasterKeySource? = nil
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
    public private(set) var stageHasOlderTurns: Bool {
        get { stageState.stageHasOlderTurns }
        set { stageState.setStageHasOlderTurns(newValue) }
    }
    public var isLoadingOlderTurns: Bool { stageState.isLoadingOlderTurns }
    private let sidebarReadQueue = DispatchQueue(label: "dev.orbit.ios.sidebar-read", qos: .userInitiated)
    private let coreReadQueue = DispatchQueue(label: "dev.orbit.ios.core-read", qos: .userInitiated)
    private let stageReadQueue = DispatchQueue(label: "dev.orbit.ios.stage-read", qos: .userInitiated)
    let coreWriteQueue = DispatchQueue(label: "dev.orbit.ios.core-write", qos: .userInitiated)
    let coreRpcQueue = DispatchQueue(label: "dev.orbit.ios.core-rpc", qos: .userInitiated, attributes: .concurrent)
    let localComposerDraftIOQueue = DispatchQueue(label: "dev.orbit.ios.sqlite-draft", qos: .utility)
    private let draftPersistQueue = DispatchQueue(label: "dev.orbit.ios.draft-persist", qos: .utility)
    private var stageFetchEpoch: UInt64 = 0
    private var stageHydrateTimeoutTask: Task<Void, Never>?
    private var stageTurnLimit: UInt32 = 24
    private var pendingTimelineRefreshWorkItem: DispatchWorkItem?
    private var isTimelineRefreshCoalescing = false
    private var isStageFetchInFlight = false
    private var hasPendingStageFetch = false
    private var pendingFullStageFetch = false
    private var isAppInBackground = false
    private var foregroundGeneration: UInt64 = 0
    private var isBatchingModelSelection = false
    private var needsModelSelectionRefreshAfterBatch = false
    private var postSwitchWorkTask: Task<Void, Never>?
    private var lastCompactDrawerSwitchUptime: TimeInterval = 0

    @Published public internal(set) var cachedGlobalPendingDecisions: [OrbitGlobalPendingDecision] = []
    @Published public private(set) var cachedResolvedModelSelection: FfiResolvedModelSelection? = nil
    private var resolvedModelSelectionKey: String = ""
    private var resolvedModelSelectionEpoch: UInt64 = 0
    private var mentionRankGen: UInt64 = 0
    var searchGeneration: UInt64 = 0
    var searchHostId: String?
    var gitWriteMetadataGeneration: UInt64 = 0
    var pushDeviceIdTask: Task<String, Never>?
    var backgroundDecisionRefreshInFlight = false
    var backgroundDecisionRefreshPending = false
    var backgroundDecisionCache: [OrbitDecisionSessionKey: OrbitBackgroundDecisionEntry] = [:]
    var activePendingDecisionItems: [OrbitGlobalPendingDecision] = []

    private var fleetFetchEpoch: UInt64 = 0
    private var projectReorderGeneration: UInt64 = 0
    private var projectReorderRollback: (order: [String], sort: OrbitSidebarProjectSort)?
    private var sidebarSearchTask: Task<Void, Never>?
    private var sidebarProjectionTask: Task<Void, Never>?
    private var sidebarProjectionGeneration: UInt64 = 0
    private var sidebarProjectionInFlight = false
    private var sidebarRefreshInFlight = false
    private var sidebarRefreshDirty = false
    private var sidebarUpstreamReads = 0
    private var sidebarAppliedQuery = ""
    private var hostDetailFetchEpochs: [String: UInt64] = [:]
    private var gitFetchEpoch: UInt64 = 0
    private var terminalFetchEpoch: UInt64 = 0
    private var pendingFleetHostCoalesceWorkItem: DispatchWorkItem?
    private var pendingFleetReloadNeeded = false
    private var pendingHostDetailRefreshIds: Set<String> = []
    private var pendingCloudSyncRefreshNeeded = false
    private var pendingGitRefreshWorkItem: DispatchWorkItem?
    private var pendingTerminalRefreshWorkItem: DispatchWorkItem?
    private var terminalDeltaInFlight = false
    private var pendingTerminalDeltaHostId: String?
    private var isGitReviewStale = false
    private var isWorkspaceFilesStale = false
    private var composerDraftFileURL: URL? = nil
    private var pendingDraftPersistWorkItem: DispatchWorkItem?
    private var isRestoringDraft = false
    private var isApplyingRemoteComposerDraft = false
    private var pendingArchiveUndoDismissTask: Task<Void, Never>?
    private var pendingRestoreAgentId: String? = nil
    private var didConsumeInitialSelection = false

    var core: OrbitMobileCore?
    @Published public private(set) var isCoreReady: Bool = false
    @Published public private(set) var hasCompletedInitialFleetLoad: Bool = false
    private var pendingLaunchPairUri: String? = nil
    private var pendingDeepLinkURLs: [URL] = []
    private var isResettingLocalVault = false
    private var pendingForegroundAfterCoreReady: Bool = false
    private var listenerBridge: WeakMobileListenerBridge?
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "dev.orbit.ios.nwpath", qos: .utility)
    private var lastNetworkSignature: String?
    private var lastTerminalDimensions: (cols: UInt16, rows: UInt16) = (80, 24)
    private var toastDismissTask: Task<Void, Never>?
    private var lastKnownRunningByAgentKey: [String: Bool] = [:]
    private var autoSelectLatestAgentOnLoad: Bool = false
    #if DEBUG
    private var debugSelectAgentId: String? = nil
    #endif
    private var pendingLaunchPadDiff: Bool = false
    private var explicitDiffSheetRequested: Bool = false
    private var pendingLaunchPtyCommand: String?
    private var ptyLaunchCmdDispatched: Bool = false
    private var cachedFallbackCatalogs: [FfiProviderModelCatalog] = []
    private var lastMarkedSeenSeqByAgent: [String: UInt64] = [:]
    private var activeSideQuestionListeners: [String: WeakSideQuestionListenerBridge] = [:]
    private var cancelledSideQuestionEntryIds: Set<String> = []
    private var sideQuestionHydrationTokens: [String: UUID] = [:]
    private var isPromotingSideQuestion: Bool = false

    private static let legacyPinnedThreadKeysDefaultsKey = "orbit.ios.pinnedThreadKeys"
    private static let migratedThreadPrefsDefaultsKey = "orbit.ios.migratedThreadPrefsV1"
    private static let draftUseWorktreeDefaultsKey = "orbit.ios.draftUseWorktree"
    private static let archivedSubagentsDefaultsKey = "orbit.ios.archivedSubagentKeys"
    private static let stepDisplayModeDefaultsKey = "orbit.ios.stepDisplayMode"
    private static let coalesceExplorationDefaultsKey = "orbit.ios.coalesceExploration"
    private static let defaultPermissionModeDefaultsKey = "orbit.ios.defaultPermissionMode"
    private static let defaultPermissionModeUpdatedAtMsDefaultsKey = "orbit.ios.defaultPermissionModeUpdatedAtMs"
    private static let drawerFilterDefaultsKey = "orbit.ios.drawerFilter"
    private static let sidebarProjectSortDefaultsKey = "orbit.ios.sidebarProjectSort"
    private static let sidebarThreadFilterDefaultsKey = "orbit.ios.sidebarThreadFilter"
    private static let lastSelectedHostIdDefaultsKey = "orbit.ios.lastSelectedHostId"
    private static let lastSelectedAgentIdDefaultsKey = "orbit.ios.lastSelectedAgentId"
    private static let preferredLanguageDefaultsKey = "orbit.ios.preferredLanguage"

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
        if UserDefaults.standard.object(forKey: "orbit.ios.liveActivitiesEnabled") != nil {
            self.liveActivitiesEnabled = UserDefaults.standard.bool(forKey: "orbit.ios.liveActivitiesEnabled")
        }

        let savedHostId = UserDefaults.standard.string(forKey: Self.lastSelectedHostIdDefaultsKey)
        let savedAgentId = UserDefaults.standard.string(forKey: Self.lastSelectedAgentIdDefaultsKey)
        if let savedHostId, !savedHostId.isEmpty {
            self.selectedHostId = savedHostId
            self.pendingRestoreAgentId = (savedAgentId?.isEmpty == false) ? savedAgentId : nil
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

    private struct CoreBootstrapPayload {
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

    nonisolated private static func prepareCoreBootstrap(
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

    private func finishCoreBootstrapOnMainActor(_ payload: CoreBootstrapPayload, elapsedMs: Double) {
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

    private func handleMemoryWarning() {
        stageState.clearSessionCache()
        if !gitStagedDiffCache.isEmpty { gitStagedDiffCache = [:] }
        if !gitUnstagedDiffCache.isEmpty { gitUnstagedDiffCache = [:] }
        if !workspaceFileCache.isEmpty { workspaceFileCache = [:] }
        if !workspaceEventsCache.isEmpty { workspaceEventsCache = [:] }
        if !subagentTimelinesCache.isEmpty { subagentTimelinesCache = [:] }
        if !scheduleRunsCache.isEmpty { scheduleRunsCache = [:] }
        if isGitRepoCache.count > 32 { isGitRepoCache = [:] }
        if !gitReposInspectionCache.isEmpty { gitReposInspectionCache = [:] }
        if !failedUploadPayloadsByContextId.isEmpty { failedUploadPayloadsByContextId = [:] }
        if !composerUploadStates.isEmpty { composerUploadStates = [:] }
    }

    // MARK: - Computed Helpers

    public var activeHost: FfiHostCard? {
        if let hid = selectedHostId {
            return hosts.first(where: { $0.hostId == hid }) ?? currentHostDetail?.host
        }
        return hosts.first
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
           (!stage.pendingPermissions.isEmpty || !stage.pendingQuestions.isEmpty || stageState.pendingPlanApproval != nil) {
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

    private var activePlanSessionKey: String? {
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

    private static func canonicalizeSymlinkPath(_ path: String) -> String {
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

    public var activeGitBranch: String? {
        if let review = gitReview, review.hostId == selectedHostId,
           OrbitPathLogic.areCanonicalPathsEqual(review.cwd, activeCwd),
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
        if let review = gitReview, !review.diffFiles.isEmpty {
            let add = review.diffFiles.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.additions) }
            let del = review.diffFiles.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.deletions) }
            return (add, del, review.diffFiles.count)
        }
        if let turnDiffs = agentStage?.sessionTurnDiffs, !turnDiffs.isEmpty {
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

    private func scheduleSidebarProjection() {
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

    private func finishSidebarUpstreamRead() {
        sidebarUpstreamReads -= 1
        scheduleSidebarProjection()
    }

    private func currentUnsentDraftAgentKeys() -> Set<String> {
        var keys = Set<String>()
        for (scopeKey, draft) in composerDraftsByScope {
            guard scopeKey.hasPrefix("agent::"),
                  !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            keys.insert(String(scopeKey.dropFirst("agent::".count)))
        }
        return keys
    }

    private func projectSidebarRows() {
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

    private func pullSidebar() {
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
        coreWriteQueue.async { [weak self] in
            _ = core.togglePinAgent(hostId: hostId, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.refreshSidebar()
            }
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

    private func currentResolvedModelSelectionKey() -> String {
        let effortPart = selectedEffort.map { String(describing: $0) } ?? ""
        return "\(selectedHostId ?? "")::\(selectedProvider)::\(selectedModel ?? "")::\(effortPart)"
    }

    private func batchModelSelectionUpdates(_ updates: () -> Void) {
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

    private func attachmentReadiness(_ contexts: [ComposerContextItem]) -> OrbitAttachmentReadinessLogic.Readiness {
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

    private func startNetworkMonitor() {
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
        refreshPasteboardAvailability()
        guard let core else {
            pendingForegroundAfterCoreReady = true
            return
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
                    if let host = self.selectedHostId {
                        self.reloadHostDetail(host)
                        if self.isHostOnlineWithDraftSync(host) {
                            self.reconcileRemoteSyncedComposerDrafts(forHostId: host)
                        }
                    }
                    self.reloadFleet()
                }
            }
            let localUri = core.discoverLocalDaemonUri()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.foregroundGeneration == generation, !self.isAppInBackground else { return }
                if self.localDaemonUri != localUri { self.localDaemonUri = localUri }
            }
        }
    }

    private var backgroundFlushTaskId: UIBackgroundTaskIdentifier = .invalid

    private func endBackgroundFlushTaskIfNeeded() {
        guard backgroundFlushTaskId != .invalid else { return }
        let token = backgroundFlushTaskId
        backgroundFlushTaskId = .invalid
        UIApplication.shared.endBackgroundTask(token)
    }

    public func onBackground() {
        isAppInBackground = true
        foregroundGeneration &+= 1
        pendingForegroundAfterCoreReady = false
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

    private func currentLiveComposerDraftConfig() -> FfiComposerDraftConfig {
        FfiComposerDraftConfig(
            provider: selectedProvider,
            acpAgentId: nil,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: fastModeEnabled,
            mode: selectedMode
        )
    }

    private func publishLiveComposerDraft(immediate: Bool) {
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

    private func defaultDraftCwd(forHostId hostId: String) -> String {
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

    private func currentLiveComposerWireKey() -> String? {
        guard let hid = selectedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty else {
            return nil
        }
        let isDraft = isDraftNewSession || (selectedAgentId?.isEmpty ?? true)
        let wireScope = isDraft ? "__draft__" : (selectedAgentId ?? "__draft__")
        return "\(hid)::\(wireScope)"
    }

    private func isHostOnlineWithDraftSync(_ hostId: String) -> Bool {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty else { return false }
        let card = hostDetailsByHostId[cleanHost]?.host ?? hosts.first(where: { $0.hostId == cleanHost })
        guard let card, card.composerDraftSyncSupported else { return false }
        return card.connectionState == .onlineDirect || card.connectionState == .onlineRelay
    }

    private func trackHostDraftSyncConnectivity(hostId: String, card: FfiHostCard) {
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

    private func localDraftIsFromRemote(hostId: String, wireScope: String) -> Bool {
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

    private func applyRemoteComposerDraftSnapshot(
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

    private func reconcileRemoteSyncedComposerDrafts(forHostId hostId: String) {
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

    private func handleRemoteComposerDraftChanged(hostId: String, scopeKey: String) {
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

    private func applyRemoteClearedComposerDraft(hostId: String, scopeKey: String) {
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
        if isDraft {
            let draftPrefix = "draft::\(cleanHost)::"
            let wsPrefix = "workspace::\(cleanHost)::"
            for key in Array(composerDraftsByScope.keys) where key.hasPrefix(draftPrefix) || key.hasPrefix(wsPrefix) {
                clearEntryText(key)
            }
        } else {
            clearEntryText("agent::\(cleanHost)::\(wireScope)")
        }

        // Always delete the backing SQLite draft envelope — even for non-active scopes or
        // before `OmniComposerView.onAppear` binds `activeSqliteScopeKey` — so switching back
        // to the session can NEVER resurrect cleared text.
        composerState.clearSqliteDraftNow(
            store: self,
            hostId: cleanHost,
            agentId: isDraft ? nil : wireScope
        )

        if didMutate {
            flushPersistedComposerDraftsNow()
        }
    }

    private func applyRemoteSyncedComposerDraft(hostId: String, draft: FfiComposerDraftState) {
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
                if isDraft {
                    let draftPrefix = "draft::\(cleanHost)::"
                    let wsPrefix = "workspace::\(cleanHost)::"
                    for key in Array(composerDraftsByScope.keys) where key.hasPrefix(draftPrefix) || key.hasPrefix(wsPrefix) {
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
                composerState.clearSqliteDraftNow(store: self, hostId: cleanHost, agentId: isDraft ? nil : wireScope)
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

    private func hydrateRemoteSyncedComposerDraft(hostId: String?, agentId: String?) {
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

    private func reconcileDraftAgainstObservedStagePrompts(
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

    private func reconcileQueuedPromptsAgainstDrafts(hostId: String, agents: [FfiAgentCard]) {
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

    private func applyAuthoritativeAgentConfig(_ card: FfiAgentCard) {
        batchModelSelectionUpdates {
            if selectedProvider != card.provider { selectedProvider = card.provider }
            if selectedModel != card.model { selectedModel = card.model }
            if selectedEffort != card.effort { selectedEffort = card.effort }
            if fastModeEnabled != card.fastMode { fastModeEnabled = card.fastMode }
            if selectedMode != card.mode { selectedMode = card.mode }
        }
    }

    private func scheduleCoalescedFleetHostReload(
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

    private func scheduleCoalescedGitAndFilesRefresh(hostId: String) {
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

    private func scheduleCoalescedTerminalRefresh(hostId: String) {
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

    private func seedDemoChatShowcase() {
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

    private func currentComposerScopeKey() -> String {
        OrbitComposerLogic.scopedDraftKey(
            hostId: selectedHostId,
            agentId: selectedAgentId,
            draftWorkspaceId: draftWorkspaceId,
            draftCwd: activeCwd
        )
    }

    private func scheduleSaveAndPersistComposerDraft() {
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

    private func saveCurrentComposerDraft() {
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

    private func restoreComposerDraftForCurrentScope() {
        let nextKey = currentComposerScopeKey()
        if activeComposerScopeKey != nextKey && composerState.isAutocompleteActive {
            composerState.isAutocompleteActive = false
        }
        activeComposerScopeKey = nextKey
        isRestoringDraft = true
        defer { isRestoringDraft = false }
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
    }

    private func flushPersistedComposerDraftsNow() {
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

    nonisolated private static func parsePersistedComposerDrafts(from url: URL) -> [String: OrbitScopeComposerDraft] {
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

    private func loadPersistedComposerDrafts(from url: URL) {
        self.composerDraftsByScope = Self.parsePersistedComposerDrafts(from: url)
    }

    private func draftModelKey(hostId: String? = nil, for provider: FfiProviderKind) -> String {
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
            if let saved = draftSelectionsByHostProvider[draftModelKey(hostId: hostId, for: selectedProvider)] {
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

    private func connectionState(forHostId hostId: String) -> FfiConnectionState? {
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

    private func applyReloadedHostDetail(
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

    private func syncDefaultModelAndEffort(for provider: FfiProviderKind) {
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

    private func runSecondaryPostSwitchWork(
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

    private func scheduleCoalescedStageReload(hostId: String, agentId: String, forceFull: Bool = false) {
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

    private func reloadAgentStage(hostId: String, agentId: String, forceFull: Bool) {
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

    private func applyStageDeltaOnMain(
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
                latestSeq: max(delta.latestSeq, mergedTurns.last?.anchorSeq ?? delta.latestSeq)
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
                latestSeq: delta.latestSeq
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
        // Prime projection options BEFORE `setAgentStage` so `didSet` flattens exactly once (eliminates double flatten).
        // Pass `replaceFromTurnIndex` hint on incremental tail updates so `OrbitStageStreamState` only re-flattens changed tail turns.
        if stageState.activeTurnKey != delta.activeTurnKey {
            stageState.activeTurnKey = delta.activeTurnKey
        }
        stageState.setIncrementalReplaceHint(
            fromTurnIndex: canIncremental ? Int(delta.replaceFromTurnIndex) : nil
        )
        stageState.prepareProjectionOptions(
            isLatestTurnActive: projectionRunning,
            activeTurnKey: delta.activeTurnKey,
            agentStatusLabel: projectionRunning ? projectionAgent?.statusLabel : nil,
            hasLiveBackgroundTasks: projectionRunning && hasLiveBg,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: selectedAgentId != nil && projectionAgent?.isPersonalRouter == true
        )
        stageState.setAgentStage(stage, force: !reuseAux && changedMetadata)
        refreshStageProjection(using: projectionAgent)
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

    private func switchSelectedHostAtomicallyForNavigation(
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
        if let saved = draftSelectionsByHostProvider[draftModelKey(hostId: clean, for: selectedProvider)] {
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
            if let saved = draftSelectionsByHostProvider[draftModelKey(for: provider)] {
                applyModelSelection(provider: provider, modelId: saved.modelId, effort: saved.effort)
            } else {
                hasSyncedLiveCatalogDefault = currentHostDetail?.providerCatalogs.contains {
                    $0.provider == provider && !$0.models.isEmpty
                } ?? false
                syncDefaultModelAndEffort(for: provider)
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
    private func updateActiveWorkspaceCwd(_ cwd: String, deferNetworkRefresh: Bool = false) -> Bool {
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

    private func dispatchWorkspaceCwdRefresh(hostId hid: String, cwd: String) {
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
            coreWriteQueue.async {
                core.archiveAgent(hostId: hid, agentId: agentId)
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
            coreWriteQueue.async { [weak self] in
                core.unarchiveAgent(hostId: undo.hostId, agentId: undo.agentId)
                Task { @MainActor [weak self] in
                    self?.reloadHostDetail(undo.hostId)
                    self?.refreshSidebar()
                }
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

    private func mutateProject(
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
        core?.listDirectory(hostId: hid, path: target)
        reloadHostDetail(hid)
        presentSheetSafely(.directoryBrowser)
    }

    public func listRemoteDirectory(_ path: String?, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : (directoryBrowserHostId ?? selectedHostId)
        guard let hid = resolvedHost else { return }
        core?.listDirectory(hostId: hid, path: path)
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

    private func removeProject(_ projectId: String, hostId: String?, message: String?) {
        guard projects.contains(where: {
            $0.projectId == projectId && (hostId == nil || $0.hostId == hostId)
        }) else { return }
        mutateProject(successMessage: message) { core in
            try core.removeProject(projectId: projectId)
        }
    }

    private func clearWorkspaceFilesSelection() {
        if workspaceFilesScopeKey != nil { workspaceFilesScopeKey = nil }
        if !workspaceFilesList.isEmpty { workspaceFilesList = [] }
        if activeWorkspaceFilePath != nil { activeWorkspaceFilePath = nil }
        if activeWorkspaceFileLine != nil { activeWorkspaceFileLine = nil }
        if activeWorkspaceFileEndLine != nil { activeWorkspaceFileEndLine = nil }
    }

    private func applyWorkspaceFiles(_ paths: [String], hostId: String, cwd: String) {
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
        guard let core else {
            lastError = OrbitL10n.tr("Orbit core is not ready.")
            hapticWarning()
            return false
        }
        do {
            let card = try core.pairHost(pairingUri: trimmed)
            lastError = nil
            hapticSuccess()
            reloadFleet()
            selectHost(card.hostId)
            showToast(OrbitL10n.fmt("Connected to %@", card.displayName))
            return true
        } catch {
            lastError = OrbitErrorFormatter.humanize(error)
            hapticWarning()
            return false
        }
    }

    public func pairHostAsync(uri: String, onComplete: ((Bool) -> Void)? = nil) {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onComplete?(false)
            return
        }
        guard let core else {
            pendingLaunchPairUri = trimmed
            onComplete?(true)
            return
        }
        coreWriteQueue.async { [weak self] in
            do {
                let card = try core.pairHost(pairingUri: trimmed)
                Task { @MainActor [weak self] in
                    guard let self else {
                        onComplete?(false)
                        return
                    }
                    self.lastError = nil
                    self.hapticSuccess()
                    self.reloadFleet()
                    self.selectHost(card.hostId)
                    self.showToast(OrbitL10n.fmt("Connected to %@", card.displayName))
                    onComplete?(true)
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else {
                        onComplete?(false)
                        return
                    }
                    self.lastError = OrbitErrorFormatter.humanize(error)
                    self.hapticWarning()
                    onComplete?(false)
                }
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
        do {
            guard let core else { return }
            try core.removeHost(hostId: hostId)
            purgeHostCaches(hostId)
            reloadFleet()
            hapticMedium()
            showToast(OrbitL10n.tr("Removed host"))
        } catch {
            lastError = OrbitErrorFormatter.humanize(error)
        }
    }

    private func refreshCachedActiveScheduleCount() {
        let count = hosts.reduce(0) { $0 + (activeScheduleCountsByHostId[$1.hostId] ?? 0) }
        if cachedActiveScheduleCount != count { cachedActiveScheduleCount = count }
    }

    private func purgeHostCaches(_ hostId: String) {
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
        let events = workspaceEventsCache.filter { $0.key.hostId != hostId }
        if workspaceEventsCache != events { workspaceEventsCache = events }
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

    // MARK: - Model, Provider & Mode Configuration

    public func switchDraftProvider(_ provider: FfiProviderKind) {
        guard OrbitAgentLogic.canSwitchProvider(
            selectedAgentId: selectedAgentId,
            activeAgentExists: activeAgent != nil,
            supportsProviderSwitch: true
        ) else {
            showToast(OrbitL10n.tr("Wait for thread to finish loading before switching provider"))
            return
        }
        if isDraftNewSession, let saved = draftSelectionsByHostProvider[draftModelKey(for: provider)] {
            applyModelSelection(
                provider: provider,
                modelId: saved.modelId,
                effort: saved.effort
            )
            return
        }
        let nextCat = catalog(for: provider)
        let defaultModelId = nextCat.configuredDefaultModel
            ?? nextCat.models.first(where: { $0.isDefault })?.id
            ?? nextCat.models.first?.id
        applyModelSelection(
            provider: provider,
            modelId: defaultModelId,
            effort: nil
        )
    }

    /// Update host-scoped Default Composer preferences from Settings without ever mutating
    /// or restarting an open live conversation (and respecting the Settings target `hostId`).
    public func setHostDefaultComposerSelection(
        hostId: String,
        provider: FfiProviderKind,
        modelId: String?,
        effort: FfiReasoningEffort?
    ) {
        let hostCatalog = detail(forHostId: hostId)?.providerCatalogs
            .first(where: { $0.provider == provider })
            ?? catalog(for: provider)
        let spec = modelId.flatMap { id in
            hostCatalog.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? hostCatalog.models.first(where: { $0.isDefault })
            ?? hostCatalog.models.first
        let resolvedModel = spec?.id ?? modelId
        let resolvedEffort = resolveSupportedEffortForModel(
            spec: spec,
            desired: effort,
            catalogDefault: hostCatalog.configuredDefaultEffort
        )
        draftSelectionsByHostProvider[draftModelKey(hostId: hostId, for: provider)] = (resolvedModel, resolvedEffort)
        if hostId == selectedHostId && isDraftNewSession {
            hasUserCustomizedDraftModel = true
            selectedProvider = provider
            selectedModel = resolvedModel
            selectedEffort = resolvedEffort
            scheduleRefreshResolvedModelSelection()
            publishLiveComposerDraft(immediate: true)
        }
        hapticLight()
    }

    public func applyModelSelection(
        provider: FfiProviderKind,
        modelId: String?,
        effort: FfiReasoningEffort?
    ) {
        let providerChanged = selectedProvider != provider
        if providerChanged && !OrbitAgentLogic.canSwitchProvider(
            selectedAgentId: selectedAgentId,
            activeAgentExists: activeAgent != nil,
            supportsProviderSwitch: true
        ) {
            showToast(OrbitL10n.tr("Wait for thread to finish loading before switching provider"))
            return
        }
        selectedProvider = provider
        let cat = catalog(for: provider)
        let spec = modelId.flatMap { id in
            cat.models.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame })
        }
            ?? cat.models.first(where: { $0.isDefault })
            ?? cat.models.first
        selectedModel = spec?.id ?? modelId
        selectedEffort = resolveSupportedEffortForModel(
            spec: spec,
            desired: effort,
            catalogDefault: cat.configuredDefaultEffort
        )
        scheduleRefreshResolvedModelSelection()

        if isDraftNewSession {
            hasUserCustomizedDraftModel = true
            draftSelectionsByHostProvider[draftModelKey(for: provider)] = (selectedModel, selectedEffort)
            publishLiveComposerDraft(immediate: true)
        }

        if let hid = selectedHostId, let aid = selectedAgentId, let core {
            let nextModel = selectedModel
            let nextEffort = selectedEffort
            coreWriteQueue.async { [weak self] in
                if providerChanged {
                    core.switchAgentProvider(
                        hostId: hid,
                        agentId: aid,
                        provider: provider,
                        model: nextModel,
                        effort: nextEffort,
                        acpAgentId: nil
                    )
                } else {
                    core.setAgentConfig(
                        hostId: hid,
                        agentId: aid,
                        model: nextModel,
                        effort: nextEffort
                    )
                }
                Task { @MainActor [weak self] in
                    self?.reloadAgentStage(hostId: hid, agentId: aid)
                    self?.refreshContextOccupancy(force: true)
                }
            }
        }
        hapticLight()
    }

    public func applySessionMode(_ mode: FfiSessionMode) {
        selectedMode = mode
        if isDraftNewSession || selectedAgentId == nil {
            if mode != .plan {
                setDefaultPermissionMode(mode)
            }
            publishLiveComposerDraft(immediate: true)
            return
        }
        if let hid = selectedHostId, let aid = selectedAgentId, let core {
            coreWriteQueue.async { [weak self] in
                core.setSessionMode(hostId: hid, agentId: aid, mode: mode)
                Task { @MainActor [weak self] in
                    self?.reloadAgentStage(hostId: hid, agentId: aid)
                    self?.refreshContextOccupancy(force: true)
                }
            }
        }
        hapticLight()
    }

    // MARK: - Composer Context & Prompt Submission

    public func toggleContextItem(_ item: ComposerContextItem) {
        if let idx = attachedContexts.firstIndex(of: item) {
            attachedContexts.remove(at: idx)
        } else {
            attachedContexts.append(item)
        }
        hapticLight()
    }

    public func removeContextItem(_ item: ComposerContextItem) {
        attachedContexts.removeAll(where: { $0.id == item.id })
        composerUploadStates.removeValue(forKey: item.id)
        failedUploadPayloadsByContextId.removeValue(forKey: item.id)
        hapticLight()
    }

    public func removeQuotedSnippet(_ snippet: QuotedDiffSnippet) {
        quotedDiffSnippets.removeAll(where: { $0.id == snippet.id })
        hapticLight()
    }

    private static let maxAttachmentBytes = OrbitComposerLogic.maxAttachmentBytes
    private static let maxInlineTextFileBytes = 64 * 1024

    public func attachImage(
        filename: String, uploadData: Data, previewData: Data,
        expectedHostId: String? = nil, expectedDraftScopeKey: String? = nil
    ) {
        guard matchesAttachmentScope(hostId: expectedHostId, draftScopeKey: expectedDraftScopeKey) else {
            showToast(OrbitL10n.tr("Conversation changed before the image could be attached."), isWarning: true)
            return
        }
        guard !uploadData.isEmpty else {
            showToast(OrbitL10n.tr("Selected image is empty"))
            return
        }
        guard !OrbitComposerLogic.attachmentExceedsLimit(uploadData.count, maxBytes: Self.maxAttachmentBytes) else {
            showToast(OrbitL10n.tr("Image exceeds 25 MB limit"))
            return
        }

        let itemId = UUID().uuidString
        guard let hid = selectedHostId else {
            if hasDemoStageOverlay {
                attachedContexts.append(
                    .stagedImage(
                        id: itemId,
                        filename: filename,
                        remotePath: "/demo/\(filename)",
                        previewData: previewData,
                        sizeBytes: uploadData.count,
                        isUploading: false
                    )
                )
                hapticLight()
            } else {
                presentSheetSafely(.qrPair)
            }
            return
        }

        attachedContexts.append(
            .stagedImage(
                id: itemId,
                filename: filename,
                remotePath: nil,
                previewData: previewData,
                sizeBytes: uploadData.count,
                isUploading: true
            )
        )
        hapticLight()

        let mime = filename.lowercased().hasSuffix(".png") ? "image/png" : "image/jpeg"
        performRemoteStage(
            hostId: hid,
            contextId: "img:\(itemId)",
            filename: filename,
            mimeType: mime,
            data: uploadData
        ) { staged in
            .stagedImage(
                id: itemId,
                filename: staged.filename,
                remotePath: staged.path,
                previewData: previewData,
                sizeBytes: Int(staged.sizeBytes),
                isUploading: false
            )
        }
    }

    private func matchesAttachmentScope(hostId: String?, draftScopeKey: String?) -> Bool {
        (hostId == nil || selectedHostId == hostId) &&
            (draftScopeKey == nil || composerDraftScopeKey == draftScopeKey)
    }

    public func attachFile(filename: String, mimeType: String?, data: Data, isImageHint: Bool) {
        guard !data.isEmpty else {
            showToast(OrbitL10n.fmt("%@ is empty", filename))
            return
        }
        guard !OrbitComposerLogic.attachmentExceedsLimit(data.count, maxBytes: Self.maxAttachmentBytes) else {
            showToast(OrbitL10n.fmt("%@ exceeds 25 MB limit", filename))
            return
        }

        if isImageHint {
            let hostId = selectedHostId
            let scopeKey = composerDraftScopeKey
            Task { @MainActor [weak self] in
                let normalized = await Task.detached(priority: .userInitiated) {
                    OrbitAttachmentNormalizer.normalizeImageData(data)
                }.value
                guard let self else { return }
                guard self.matchesAttachmentScope(hostId: hostId, draftScopeKey: scopeKey) else {
                    self.showToast(OrbitL10n.tr("Conversation changed before the image could be attached."), isWarning: true)
                    return
                }
                if let normalized {
                    let base = (filename as NSString).deletingPathExtension
                    let jpgName = base.isEmpty ? "image.jpg" : "\(base).jpg"
                    self.attachImage(
                        filename: jpgName,
                        uploadData: normalized.uploadData,
                        previewData: normalized.previewData,
                        expectedHostId: hostId, expectedDraftScopeKey: scopeKey
                    )
                } else {
                    self.stageOpaqueFile(filename: filename, mimeType: mimeType, data: data)
                }
            }
            return
        }

        if data.count <= Self.maxInlineTextFileBytes,
           !data.contains(0),
           let text = String(data: data, encoding: .utf8) {
            let lineCount = text.split(separator: "\n", omittingEmptySubsequences: false).count
            attachedContexts.append(
                .inlineFile(
                    id: UUID().uuidString,
                    filename: filename,
                    content: text,
                    lineCount: lineCount,
                    sizeBytes: data.count
                )
            )
            hapticLight()
            return
        }

        stageOpaqueFile(filename: filename, mimeType: mimeType, data: data)
    }

    private func stageOpaqueFile(filename: String, mimeType: String?, data: Data) {
        let itemId = UUID().uuidString
        guard let hid = selectedHostId else {
            if hasDemoStageOverlay {
                attachedContexts.append(
                    .stagedFile(
                        id: itemId,
                        filename: filename,
                        remotePath: "/demo/\(filename)",
                        sizeBytes: data.count,
                        isUploading: false
                    )
                )
                hapticLight()
            } else {
                presentSheetSafely(.qrPair)
            }
            return
        }

        attachedContexts.append(
            .stagedFile(
                id: itemId,
                filename: filename,
                remotePath: nil,
                sizeBytes: data.count,
                isUploading: true
            )
        )
        hapticLight()

        performRemoteStage(
            hostId: hid,
            contextId: "sfile:\(itemId)",
            filename: filename,
            mimeType: mimeType,
            data: data
        ) { staged in
            .stagedFile(
                id: itemId,
                filename: staged.filename,
                remotePath: staged.path,
                sizeBytes: Int(staged.sizeBytes),
                isUploading: false
            )
        }
    }

    private func performRemoteStage(
        hostId: String,
        contextId: String,
        filename: String,
        mimeType: String?,
        data: Data,
        buildCompletedItem: @escaping @MainActor (FfiStagedAttachment) -> ComposerContextItem
    ) {
        composerUploadStates[contextId] = .uploading
        failedUploadPayloadsByContextId.removeValue(forKey: contextId)
        let coreRef = self.core
        Task { @MainActor [weak self] in
            do {
                let staged: FfiStagedAttachment = try await Task.detached(priority: .userInitiated) {
                    guard let coreRef else {
                        throw NSError(
                            domain: "Orbit",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Core unavailable"]
                        )
                    }
                    return try coreRef.stageAttachment(
                        hostId: hostId,
                        filename: filename,
                        mimeType: mimeType,
                        bytes: data
                    )
                }.value
                guard let self else { return }
                self.composerUploadStates[contextId] = .uploaded
                self.failedUploadPayloadsByContextId.removeValue(forKey: contextId)
                let completedItem = buildCompletedItem(staged)
                if let idx = self.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                    self.attachedContexts[idx] = completedItem
                } else {
                    // User switched threads mid-upload: patch the saved draft so returning to it
                    // does not leave Send permanently blocked on a spinning upload chip.
                    for (scopeKey, var draft) in self.composerDraftsByScope {
                        if let idx = draft.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                            draft.attachedContexts[idx] = completedItem
                            self.composerDraftsByScope[scopeKey] = draft
                            break
                        }
                    }
                }
            } catch {
                let errorDetail: String
                if case let FfiOrbitError.Core(detail) = error {
                    errorDetail = detail
                } else {
                    errorDetail = OrbitErrorFormatter.humanize(error)
                }
                guard let self else { return }
                self.composerUploadStates[contextId] = .failed(errorDetail)
                self.failedUploadPayloadsByContextId[contextId] = OrbitFailedAttachmentPayload(
                    hostId: hostId,
                    contextId: contextId,
                    filename: filename,
                    mimeType: mimeType,
                    data: data,
                    completedItem: buildCompletedItem
                )
                let clearUploading: (ComposerContextItem) -> ComposerContextItem = { item in
                    switch item {
                    case let .stagedImage(id, fname, remotePath, previewData, sizeBytes, _):
                        return .stagedImage(
                            id: id,
                            filename: fname,
                            remotePath: remotePath,
                            previewData: previewData,
                            sizeBytes: sizeBytes,
                            isUploading: false
                        )
                    case let .stagedFile(id, fname, remotePath, sizeBytes, _):
                        return .stagedFile(
                            id: id,
                            filename: fname,
                            remotePath: remotePath,
                            sizeBytes: sizeBytes,
                            isUploading: false
                        )
                    default:
                        return item
                    }
                }
                var updatedActive = false
                if let idx = self.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                    self.attachedContexts[idx] = clearUploading(self.attachedContexts[idx])
                    updatedActive = true
                } else {
                    for (scopeKey, var draft) in self.composerDraftsByScope {
                        if let idx = draft.attachedContexts.firstIndex(where: { $0.id == contextId }) {
                            draft.attachedContexts[idx] = clearUploading(draft.attachedContexts[idx])
                            self.composerDraftsByScope[scopeKey] = draft
                            break
                        }
                    }
                }
                if updatedActive {
                    self.hapticWarning()
                    self.showToast(OrbitL10n.fmt("Upload failed (tap chip to retry): %@", errorDetail))
                }
            }
        }
    }

    public func retryAttachmentUpload(contextId: String) {
        guard let payload = failedUploadPayloadsByContextId[contextId] else { return }
        if let idx = attachedContexts.firstIndex(where: { $0.id == contextId }) {
            switch attachedContexts[idx] {
            case let .stagedImage(id, fname, remotePath, previewData, sizeBytes, _):
                attachedContexts[idx] = .stagedImage(
                    id: id,
                    filename: fname,
                    remotePath: remotePath,
                    previewData: previewData,
                    sizeBytes: sizeBytes,
                    isUploading: true
                )
            case let .stagedFile(id, fname, remotePath, sizeBytes, _):
                attachedContexts[idx] = .stagedFile(
                    id: id,
                    filename: fname,
                    remotePath: remotePath,
                    sizeBytes: sizeBytes,
                    isUploading: true
                )
            default:
                break
            }
        }
        performRemoteStage(
            hostId: payload.hostId,
            contextId: payload.contextId,
            filename: payload.filename,
            mimeType: payload.mimeType,
            data: payload.data,
            buildCompletedItem: payload.completedItem
        )
    }

    public func registerInlineMention(token: String, item: ComposerContextItem) {
        if let idx = registeredInlineMentions.firstIndex(where: { $0.token == token }) {
            registeredInlineMentions[idx] = InlineMentionRegistration(token: token, item: item)
        } else {
            registeredInlineMentions.append(InlineMentionRegistration(token: token, item: item))
        }
        hapticLight()
    }

    public func requestComposerFocus() {
        composerFocusNonce &+= 1
    }

    public func requestComposerBlur() {
        composerState.requestBlur()
    }

    private func mergedContextsResolvingInlineMentions(
        for text: String,
        baseContexts: [ComposerContextItem]
    ) -> [ComposerContextItem] {
        var merged = baseContexts
        for reg in registeredInlineMentions {
            guard OrbitComposerLogic.containsWholeToken(text, token: reg.token) else { continue }
            if !merged.contains(where: { $0.id == reg.item.id }) {
                merged.append(reg.item)
            }
        }
        return merged
    }

    public func applyQuickWorkflow(_ directive: OrbitSlashDirective?, promptText: String = "") {
        slashDirective = directive
        if !promptText.isEmpty {
            composerText = promptText
        }
        requestComposerFocus()
        hapticLight()
    }

    public func filterSlashCommands(query: String) -> [FfiSlashCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return slashCommands }
        let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        var prefixMatches: [FfiSlashCommand] = []
        var substringMatches: [FfiSlashCommand] = []
        for cmd in slashCommands {
            let cmdName = cmd.command.lowercased()
            let cmdBare = cmdName.hasPrefix("/") ? String(cmdName.dropFirst()) : cmdName
            let idLower = cmd.id.lowercased()
            if cmdBare.hasPrefix(normalized) || idLower.hasPrefix(normalized) {
                prefixMatches.append(cmd)
            } else if cmdBare.contains(normalized)
                || idLower.contains(normalized)
                || cmd.description.lowercased().contains(normalized) {
                substringMatches.append(cmd)
            }
        }
        return prefixMatches + substringMatches
    }

    public func rankMentionCandidates(query: String, limit: UInt32 = 11) -> [FfiMentionCandidate] {
        guard let core, let hid = selectedHostId else { return [] }
        return core.rankMentionCandidatesWithWorkspace(
            hostId: hid,
            cwd: activeCwd,
            query: query,
            limit: limit,
            workspaceId: composerWorkspaceId,
            activeAgentId: selectedAgentId
        )
    }

    public func rankMentionCandidatesAsync(
        query: String,
        limit: UInt32 = 11,
        completion: @escaping @MainActor ([FfiMentionCandidate]) -> Void
    ) {
        guard let core, let hid = selectedHostId else {
            completion([])
            return
        }
        mentionRankGen &+= 1
        let gen = mentionRankGen
        let cwd = activeCwd
        let wsId = composerWorkspaceId
        let aid = selectedAgentId
        coreReadQueue.async { [weak self] in
            let ranked = core.rankMentionCandidatesWithWorkspace(
                hostId: hid,
                cwd: cwd,
                query: query,
                limit: limit,
                workspaceId: wsId,
                activeAgentId: aid
            )
            Task { @MainActor [weak self] in
                guard let self, self.mentionRankGen == gen, self.selectedHostId == hid,
                      self.selectedAgentId == aid, self.activeCwd == cwd, self.composerWorkspaceId == wsId else { return }
                completion(ranked)
            }
        }
    }

    public func submitComposer(skipGoalReplaceConfirm: Bool = false) {
        guard checkComposerAttachments(attachedContexts) else { return }
        guard let hid = selectedHostId else {
            presentSheetSafely(.qrPair)
            return
        }

        let draftText = composerText
        let draftDirective = slashDirective
        if handleLocalGoalSlashCommandIfNeeded(
            rawText: draftText,
            explicitDirective: draftDirective,
            hostId: hid,
            agentId: selectedAgentId,
            skipReplaceConfirmation: skipGoalReplaceConfirm,
            onConfirmReplace: { [weak self] in
                self?.submitComposer(skipGoalReplaceConfirm: true)
            }
        ) {
            return
        }
        let draftQuotes = quotedDiffSnippets
        let draftContexts = mergedContextsResolvingInlineMentions(
            for: draftText,
            baseContexts: attachedContexts
        )
        guard checkComposerAttachments(draftContexts) else { return }
        let hasAnyText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAnyAttachments = !draftContexts.isEmpty || !draftQuotes.isEmpty || draftDirective != nil
        guard hasAnyText || hasAnyAttachments else { return }

        let isCompactCommand = draftDirective == .compact
            || OrbitComposerLogic.matchesLeadingSlashCommand(draftText, command: "/compact")
        if isActiveAgentTurnBusy,
           selectedAgentId != nil,
           !isActiveAgentPersonalAgent,
           (isActiveAgentAwaitingDecision || composerState.busySubmitMode != .steer || isCompactCommand) {
            enqueueComposerPrompt(skipGoalReplaceConfirm: skipGoalReplaceConfirm)
            return
        }

        // Reset draft immediately for snappy 60/120fps responsiveness
        composerText = ""
        slashDirective = nil
        attachedContexts.removeAll()
        registeredInlineMentions.removeAll()
        quotedDiffSnippets.removeAll()
        stageState.userPromptSubmittedVersion &+= 1
        hapticLight()

        dispatchPromptInputs(
            hostId: hid,
            agentId: selectedAgentId,
            rawInput: draftText,
            explicitDirective: draftDirective,
            contexts: draftContexts,
            quotes: draftQuotes,
            replaceExistingGoal: skipGoalReplaceConfirm
        )
    }

    public func enqueueComposerPrompt(skipGoalReplaceConfirm: Bool = false) {
        guard checkComposerAttachments(attachedContexts) else { return }
        guard let hid = selectedHostId, let aid = selectedAgentId else {
            submitComposer(skipGoalReplaceConfirm: skipGoalReplaceConfirm)
            return
        }
        let draftText = composerText
        let draftDirective = slashDirective
        if handleLocalGoalSlashCommandIfNeeded(
            rawText: draftText,
            explicitDirective: draftDirective,
            hostId: hid,
            agentId: aid,
            skipReplaceConfirmation: skipGoalReplaceConfirm,
            onConfirmReplace: { [weak self] in
                self?.enqueueComposerPrompt(skipGoalReplaceConfirm: true)
            }
        ) {
            return
        }
        let draftQuotes = quotedDiffSnippets
        let mergedContexts = mergedContextsResolvingInlineMentions(
            for: draftText,
            baseContexts: attachedContexts
        )
        guard checkComposerAttachments(mergedContexts) else { return }
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !mergedContexts.isEmpty || !draftQuotes.isEmpty || draftDirective != nil
        guard hasText || hasAttachments else { return }

        if OrbitComposerLogic.matchesLeadingSlashCommand(draftText, command: "/btw") {
            showToast(OrbitL10n.tr("Side question (/btw) cannot be queued"))
            return
        }

        let item = QueuedPromptItem(
            text: draftText.trimmingCharacters(in: .whitespacesAndNewlines),
            slashDirective: draftDirective,
            attachedContexts: mergedContexts,
            quotedDiffSnippets: draftQuotes
        )
        let key = "\(hid)::\(aid)"
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
        var queue = queuedPromptsByAgent[key] ?? []
        queue.append(item)
        queuedPromptsByAgent[key] = queue
        if !useServerQueue {
            lastKnownRunningByAgentKey[key] = true
        }

        composerText = ""
        slashDirective = nil
        attachedContexts.removeAll()
        registeredInlineMentions.removeAll()
        quotedDiffSnippets.removeAll()
        hapticLight()

        guard let core else {
            showToast(OrbitL10n.tr("Queued next prompt"))
            return
        }
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let inputs = buildFfiComposerInputs(contexts: mergedContexts, quotes: draftQuotes)
        coreWriteQueue.async { [weak self] in
            let preview = core.composePrompt(
                req: FfiComposePromptRequest(
                    provider: providerSnap,
                    rawText: draftText,
                    explicitDirective: draftDirective?.ffiValue,
                    hostId: hid,
                    cwd: cwdSnap,
                    contexts: inputs.contexts,
                    quotes: inputs.quotes,
                    pastes: inputs.pastes
                )
            )
            guard !preview.isEmpty, !preview.isBtw else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.removeQueuedPrompt(item, inKey: key)
                    if preview.isBtw {
                        self.showToast(OrbitL10n.tr("Side question (/btw) cannot be queued"))
                    }
                }
                return
            }
            var startedGoal: FfiGoalRunRecord? = nil
            if preview.effectiveDirective == .goal {
                let obj = preview.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                if !obj.isEmpty {
                    startedGoal = try? core.startGoal(
                        req: StartGoalRunRequest(
                            hostId: hid,
                            agentId: aid,
                            objective: obj,
                            criteria: [],
                            verifyCommand: nil,
                            maxIterations: nil,
                            maxDurationSecs: nil,
                            replaceExisting: skipGoalReplaceConfirm,
                            dispatchInitialPrompt: false
                        )
                    )
                }
            }
            if useServerQueue {
                _ = core.enqueuePrompt(
                    hostId: hid,
                    agentId: aid,
                    prompt: preview.wirePrompt,
                    displayPrompt: preview.displayPrompt,
                    badges: preview.badges,
                    queueId: item.id
                )
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let record = startedGoal {
                    self.upsertGoalRecord(record)
                    self.reloadHostDetail(hid)
                }
                self.showToast(OrbitL10n.tr("Queued next prompt"))
            }
        }
    }

    public func editQueuedPrompt(_ item: QueuedPromptItem) {
        guard let hid = selectedHostId, let aid = selectedAgentId, let key = activeAgentQueueKey else { return }
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
        removeQueuedPrompt(item, inKey: key)
        if useServerQueue {
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { $0.queueId == item.id }
            }
            if let core = core {
                coreWriteQueue.async {
                    core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: item.id)
                }
            }
        }
        composerText = item.text
        slashDirective = item.slashDirective
        attachedContexts = item.attachedContexts
        quotedDiffSnippets = item.quotedDiffSnippets
        hapticLight()
    }

    public func removeQueuedPrompt(_ item: QueuedPromptItem) {
        guard let hid = selectedHostId, let aid = selectedAgentId, let key = activeAgentQueueKey else { return }
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
        removeQueuedPrompt(item, inKey: key)
        if useServerQueue {
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { $0.queueId == item.id }
            }
            if let core = core {
                coreWriteQueue.async {
                    core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: item.id)
                }
            }
        }
        hapticLight()
    }

    public func mergeQueuedPromptWithNext(_ item: QueuedPromptItem) {
        let list = activeQueuedPrompts
        guard let idx = list.firstIndex(where: { $0.id == item.id }),
              idx + 1 < list.count,
              let hid = selectedHostId,
              let aid = selectedAgentId,
              let key = activeAgentQueueKey else { return }
        let nextItem = list[idx + 1]
        let mergedText = OrbitComposerLogic.mergeQueuedPrompts(item.text, nextItem.text)
        let mergedContexts = item.attachedContexts + nextItem.attachedContexts.filter { cand in
            !item.attachedContexts.contains(where: { $0.id == cand.id })
        }
        let mergedQuotes = item.quotedDiffSnippets + nextItem.quotedDiffSnippets.filter { cand in
            !item.quotedDiffSnippets.contains(where: { $0.id == cand.id })
        }
        let combined = QueuedPromptItem(
            id: item.id,
            text: mergedText,
            slashDirective: item.slashDirective ?? nextItem.slashDirective,
            attachedContexts: mergedContexts,
            quotedDiffSnippets: mergedQuotes,
            badges: item.badges + nextItem.badges
        )
        var updated = list
        updated[idx] = combined
        updated.remove(at: idx + 1)
        queuedPromptsByAgent[key] = updated

        if currentHostDetail?.host.supportsServerQueue == true, let core = core {
            let composed = composePromptDraft(
                hostId: hid,
                rawInput: combined.text,
                explicitDirective: combined.slashDirective,
                contexts: combined.attachedContexts,
                quotes: combined.quotedDiffSnippets
            )
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { serverList in
                serverList.removeAll { $0.queueId == nextItem.id }
                if let composed, let firstIdx = serverList.firstIndex(where: { $0.queueId == item.id }) {
                    serverList[firstIdx] = FfiQueuedPrompt(
                        queueId: combined.id,
                        displayText: composed.displayPrompt,
                        badges: composed.badges,
                        createdAtRfc3339: serverList[firstIdx].createdAtRfc3339
                    )
                }
            }
            coreWriteQueue.async {
                core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: nextItem.id)
                if let composed {
                    core.removeQueuedPrompt(hostId: hid, agentId: aid, queueId: item.id)
                    _ = core.enqueuePrompt(
                        hostId: hid,
                        agentId: aid,
                        prompt: composed.wirePrompt,
                        displayPrompt: composed.displayPrompt,
                        badges: composed.badges,
                        queueId: combined.id
                    )
                }
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Merged queued prompts"))
    }

    public func moveQueuedPrompt(fromIndex: Int, toIndex: Int, playHaptic: Bool = true) {
        let current = activeQueuedPrompts
        let currentIds = current.map(\.id)
        let reorderedIds = OrbitComposerLogic.moveQueueIds(currentIds, fromIndex: fromIndex, toIndex: toIndex)
        applyQueuedPromptReorder(current: current, currentIds: currentIds, reorderedIds: reorderedIds, playHaptic: playHaptic)
    }

    public func reorderQueuedPrompts(fromIndex: Int, toOffset: Int) {
        let current = activeQueuedPrompts
        let currentIds = current.map(\.id)
        let reorderedIds = OrbitComposerLogic.reorderQueueIds(currentIds, fromIndex: fromIndex, toOffset: toOffset)
        applyQueuedPromptReorder(current: current, currentIds: currentIds, reorderedIds: reorderedIds, playHaptic: true)
    }

    private func applyQueuedPromptReorder(
        current: [QueuedPromptItem],
        currentIds: [String],
        reorderedIds: [String],
        playHaptic: Bool
    ) {
        guard reorderedIds != currentIds,
              let hid = selectedHostId,
              let aid = selectedAgentId,
              let key = activeAgentQueueKey else { return }
        var byId: [String: QueuedPromptItem] = [:]
        for item in current { byId[item.id] = item }
        queuedPromptsByAgent[key] = reorderedIds.compactMap { byId[$0] }
        if currentHostDetail?.host.supportsServerQueue == true {
            // Update local snapshot synchronously so the dropped row never snaps back
            // before `HostChanged` arrives from the daemon round-trip.
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { serverList in
                var serverById: [String: FfiQueuedPrompt] = [:]
                for entry in serverList { serverById[entry.queueId] = entry }
                var next: [FfiQueuedPrompt] = []
                next.reserveCapacity(serverList.count)
                for qid in reorderedIds {
                    if let matched = serverById.removeValue(forKey: qid) {
                        next.append(matched)
                    }
                }
                if !serverById.isEmpty {
                    let remaining = serverList.filter { serverById[$0.queueId] != nil }
                    next.append(contentsOf: remaining)
                }
                serverList = next
            }
            if let core = core {
                coreWriteQueue.async {
                    core.reorderQueuedPrompts(hostId: hid, agentId: aid, queueIds: reorderedIds)
                }
            }
        }
        if playHaptic {
            hapticLight()
        }
    }

    private func mutateOptimisticServerQueue(
        hostId: String,
        agentId: String,
        _ transform: (inout [FfiQueuedPrompt]) -> Void
    ) {
        if var detail = hostDetailsByHostId[hostId],
           let idx = detail.agents.firstIndex(where: { $0.agentId == agentId }) {
            transform(&detail.agents[idx].queuedPrompts)
            hostDetailsByHostId[hostId] = detail
            if selectedHostId == hostId {
                currentHostDetail = detail
            }
        } else if selectedHostId == hostId,
                  var detail = currentHostDetail,
                  let idx = detail.agents.firstIndex(where: { $0.agentId == agentId }) {
            transform(&detail.agents[idx].queuedPrompts)
            currentHostDetail = detail
        }
    }

    public func sendQueuedPromptNow(_ item: QueuedPromptItem) {
        guard checkComposerAttachments(item.attachedContexts) else { return }
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        let key = "\(hid)::\(aid)"
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
        removeQueuedPrompt(item, inKey: key)
        hapticLight()
        if useServerQueue {
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { $0.queueId == item.id }
            }
            if let core = core {
                coreWriteQueue.async {
                    core.flushQueuedPromptNow(hostId: hid, agentId: aid, queueId: item.id)
                }
            }
            return
        }
        lastKnownRunningByAgentKey[key] = true
        dispatchPromptInputs(
            hostId: hid,
            agentId: aid,
            rawInput: item.text,
            explicitDirective: item.slashDirective,
            contexts: item.attachedContexts,
            quotes: item.quotedDiffSnippets
        )
    }

    public func flushAllQueuedPrompts() {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        let items = activeQueuedPrompts
        guard !items.isEmpty, checkComposerAttachments(items.flatMap(\.attachedContexts)) else { return }
        let key = "\(hid)::\(aid)"
        let useServerQueue = currentHostDetail?.host.supportsServerQueue == true
        queuedPromptsByAgent.removeValue(forKey: key)
        if useServerQueue {
            let flushedIds = Set(items.map(\.id))
            mutateOptimisticServerQueue(hostId: hid, agentId: aid) { list in
                list.removeAll { flushedIds.contains($0.queueId) }
            }
            if let core = core {
                coreWriteQueue.async {
                    for item in items {
                        core.flushQueuedPromptNow(hostId: hid, agentId: aid, queueId: item.id)
                    }
                }
            }
        } else {
            let combinedText = items.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
            let firstDir = items.compactMap(\.slashDirective).first
            var allContexts: [ComposerContextItem] = []
            for item in items {
                for ctx in item.attachedContexts where !allContexts.contains(where: { $0.id == ctx.id }) {
                    allContexts.append(ctx)
                }
            }
            var allQuotes: [QuotedDiffSnippet] = []
            for item in items {
                for q in item.quotedDiffSnippets where !allQuotes.contains(where: { $0.id == q.id }) {
                    allQuotes.append(q)
                }
            }
            lastKnownRunningByAgentKey[key] = true
            dispatchPromptInputs(
                hostId: hid,
                agentId: aid,
                rawInput: combinedText,
                explicitDirective: firstDir,
                contexts: allContexts,
                quotes: allQuotes
            )
        }
        hapticMedium()
        showToast(OrbitL10n.tr("Flushed all queued prompts"))
    }

    public func setFastMode(_ enabled: Bool) {
        fastModeEnabled = enabled
        if let hid = selectedHostId, let aid = selectedAgentId, let core {
            coreWriteQueue.async {
                core.setAgentFastMode(hostId: hid, agentId: aid, fastMode: enabled)
            }
        } else {
            publishLiveComposerDraft(immediate: true)
        }
        hapticLight()
        showToast(enabled ? OrbitL10n.tr("Fast Mode enabled") : OrbitL10n.tr("Fast Mode disabled"))
    }

    nonisolated private static func wireLocaleFromIosCode(_ code: String) -> String? {
        switch code {
        case "": return "system"
        case "zh-Hans": return "zh-CN"
        case "en", "ja", "zh-CN", "system": return code
        default: return nil
        }
    }

    private static func iosLanguageCodeFromWireLocale(_ wire: String) -> String? {
        switch wire {
        case "system", "": return ""
        case "zh-CN", "zh-Hans": return "zh-Hans"
        case "en": return "en"
        case "ja": return "ja"
        default: return nil
        }
    }

    public func setPreferredLanguage(_ code: String) {
        preferredLanguageCode = code
        UserDefaults.standard.set(code, forKey: Self.preferredLanguageDefaultsKey)
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }
        OrbitL10n.invalidateCache()
        stageState.refreshFlattenedRowsForLocaleChange()
        if let wireLocale = Self.wireLocaleFromIosCode(code) {
            updateUiPreferencesPatch(FfiClientUiPreferencesPatch(locale: wireLocale))
        }
        hapticLight()
    }

    public func setDefaultSendBehavior(_ behavior: OrbitComposerDeliveryBehavior) {
        composerState.deliveryBehavior = behavior
        UserDefaults.standard.set(
            behavior.rawValue,
            forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey
        )
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(activeTurnSendBehavior: behavior.ffiSendBehavior)
        )
    }

    public func setAppearanceMode(_ raw: String) {
        let normalized = OrbitAppearanceMode.fromStorage(raw).rawValue
        UserDefaults.standard.set(normalized, forKey: "orbit.appearance")
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(themeMode: normalized))
    }

    public func addExtraDirectory(_ dir: String) {
        let trimmed = OrbitPathLogic.normalizePath(dir)
        guard !trimmed.isEmpty, !activeExtraDirs.contains(trimmed) else { return }
        activeExtraDirs.append(trimmed)
        requestGitReposInspection(for: activeCwd)
        hapticLight()
    }

    public func removeExtraDirectory(_ dir: String) {
        activeExtraDirs.removeAll { $0 == dir }
        hapticLight()
    }

    private func removeQueuedPrompt(_ item: QueuedPromptItem, inKey key: String) {
        guard var list = queuedPromptsByAgent[key] else { return }
        list.removeAll(where: { $0.id == item.id })
        if list.isEmpty {
            queuedPromptsByAgent.removeValue(forKey: key)
        } else {
            queuedPromptsByAgent[key] = list
        }
    }

    private func evaluateAgentQueueDrain(hostId: String, agentId: String, isBusy: Bool) {
        if hosts.first(where: { $0.hostId == hostId })?.supportsServerQueue == true {
            return
        }
        let key = "\(hostId)::\(agentId)"
        let wasRunning = lastKnownRunningByAgentKey[key] ?? false
        lastKnownRunningByAgentKey[key] = isBusy

        if wasRunning && !isBusy {
            guard var queue = queuedPromptsByAgent[key], !queue.isEmpty else { return }
            guard checkComposerAttachments(queue[0].attachedContexts) else {
                lastKnownRunningByAgentKey[key] = true
                return
            }
            let nextItem = queue.removeFirst()
            if queue.isEmpty {
                queuedPromptsByAgent.removeValue(forKey: key)
            } else {
                queuedPromptsByAgent[key] = queue
            }
            lastKnownRunningByAgentKey[key] = true
            dispatchPromptInputs(
                hostId: hostId,
                agentId: agentId,
                rawInput: nextItem.text,
                explicitDirective: nextItem.slashDirective,
                contexts: nextItem.attachedContexts,
                quotes: nextItem.quotedDiffSnippets
            )
            showToast(OrbitL10n.tr("Sent queued prompt"))
        }
    }

    private func buildFfiComposerInputs(
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet]
    ) -> (contexts: [FfiComposerContextInput], quotes: [FfiComposerQuoteInput], pastes: [FfiComposerPasteInput]) {
        var ffiContexts: [FfiComposerContextInput] = []
        var ffiPastes: [FfiComposerPasteInput] = []

        for ctx in contexts {
            switch ctx {
            case let .file(path):
                ffiContexts.append(.workspaceFile(path: path))
            case let .gitDiff(staged, label):
                let diffText: String? = (staged == gitStagedMode) ? gitReview?.rawDiff : nil
                ffiContexts.append(.gitDiff(staged: staged, label: label, diffText: diffText))
            case let .terminalOutput(label, content):
                ffiContexts.append(.terminalOutput(label: label, content: content))
            case let .assistantQuote(_, label, excerpt):
                ffiContexts.append(.assistantQuote(label: label, content: excerpt))
            case let .stagedImage(_, filename, remotePath, _, _, _):
                if let path = remotePath, !path.isEmpty {
                    ffiContexts.append(.image(path: path, filename: filename))
                }
            case let .stagedFile(_, filename, remotePath, _, _):
                if let path = remotePath, !path.isEmpty {
                    ffiContexts.append(.stagedFile(path: path, filename: filename))
                }
            case let .inlineFile(_, filename, content, _, _):
                ffiPastes.append(
                    FfiComposerPasteInput(
                        label: filename,
                        filename: filename,
                        content: content
                    )
                )
            }
        }

        let ffiQuotes = quotes.map { q in
            FfiComposerQuoteInput(
                path: q.path,
                lineNumber: q.lineNumber,
                code: q.content
            )
        }

        return (ffiContexts, ffiQuotes, ffiPastes)
    }

    private func composePromptDraft(
        hostId hid: String,
        rawInput: String,
        explicitDirective: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet]
    ) -> FfiComposedPrompt? {
        guard let core else { return nil }
        let inputs = buildFfiComposerInputs(contexts: contexts, quotes: quotes)
        return core.composePrompt(
            req: FfiComposePromptRequest(
                provider: selectedProvider,
                rawText: rawInput,
                explicitDirective: explicitDirective?.ffiValue,
                hostId: hid,
                cwd: activeCwd,
                contexts: inputs.contexts,
                quotes: inputs.quotes,
                pastes: inputs.pastes
            )
        )
    }

    func dispatchPromptInputs(
        hostId hid: String,
        agentId: String?,
        rawInput: String,
        explicitDirective: OrbitSlashDirective?,
        contexts: [ComposerContextItem],
        quotes: [QuotedDiffSnippet],
        replaceExistingGoal: Bool = false
    ) {
        guard let core else { return }
        let providerSnap = selectedProvider
        let cwdSnap = activeCwd
        let stagedModeSnap = gitStagedMode
        let shouldRefreshGitDiff = gitReview == nil || !OrbitPathLogic.areCanonicalPathsEqual(gitReview?.cwd ?? "", cwdSnap)
        let inputs = buildFfiComposerInputs(contexts: contexts, quotes: quotes)
        let needsGitDiff = explicitDirective == .review
            || OrbitComposerLogic.matchesLeadingSlashCommand(rawInput, command: "/review")
            || contexts.contains {
                if case .gitDiff = $0 { return true }
                return false
            }

        let extraDirsSnap = activeExtraDirs
        let modelSnap = selectedModel
        let effortSnap = selectedEffort
        let fastModeSnap = fastModeEnabled
        let modeSnap = selectedMode
        let useWorktreeSnap = draftUseWorktree
        let isGitRepoSnap = isActiveCwdGitRepo
        let worktreeRepoPathSnap = draftWorktreeRepoPath
        let targetWsId = draftWorkspaceId

        coreWriteQueue.async { [weak self] in
            var refreshedGitReview: FfiGitReview? = nil
            if needsGitDiff && shouldRefreshGitDiff {
                core.fetchGitStatus(hostId: hid, cwd: cwdSnap)
                core.fetchGitDiff(hostId: hid, cwd: cwdSnap, path: nil, staged: stagedModeSnap)
                refreshedGitReview = core.gitReview(hostId: hid, cwd: cwdSnap, path: nil)
            }

            let composed = core.composePrompt(
                req: FfiComposePromptRequest(
                    provider: providerSnap,
                    rawText: rawInput,
                    explicitDirective: explicitDirective?.ffiValue,
                    hostId: hid,
                    cwd: cwdSnap,
                    contexts: inputs.contexts,
                    quotes: inputs.quotes,
                    pastes: inputs.pastes
                )
            )

            Task { @MainActor [weak self] in
                guard let self else { return }
                if let refreshedGitReview {
                    self.gitReview = refreshedGitReview
                }
                guard !composed.isEmpty else { return }

                if composed.isBtw {
                    let q = (composed.btwQuestion ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    self.openSideQuestion(prefillAndSubmit: q.isEmpty ? nil : q)
                    return
                }

                if composed.effectiveDirective == .plan, self.selectedMode != .plan {
                    self.applySessionMode(.plan)
                }

                if composed.isCompact {
                    guard let aid = agentId else {
                        self.hapticWarning()
                        self.showToast(OrbitL10n.tr("Start a session first to compact context"))
                        return
                    }
                    self.coreWriteQueue.async { [weak self] in
                        core.sendPromptWithMeta(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges
                        )
                        Task { @MainActor [weak self] in
                            if aid == self?.selectedAgentId {
                                self?.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    }
                    return
                }

                if let aid = agentId {
                    self.lastKnownRunningByAgentKey["\(hid)::\(aid)"] = true
                    self.appendOptimisticUserPromptIfNeeded(
                        hostId: hid,
                        agentId: aid,
                        text: composed.displayPrompt,
                        badges: composed.badges
                    )
                    let goalObjectiveToStart: String? = (composed.effectiveDirective == .goal)
                        ? composed.displayPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                        : nil
                    self.coreWriteQueue.async { [weak self] in
                        var startedGoal: FfiGoalRunRecord? = nil
                        if let obj = goalObjectiveToStart, !obj.isEmpty {
                            startedGoal = try? core.startGoal(
                                req: StartGoalRunRequest(
                                    hostId: hid,
                                    agentId: aid,
                                    objective: obj,
                                    criteria: [],
                                    verifyCommand: nil,
                                    maxIterations: nil,
                                    maxDurationSecs: nil,
                                    replaceExisting: replaceExistingGoal,
                                    dispatchInitialPrompt: false
                                )
                            )
                        }
                        core.sendPromptWithMeta(
                            hostId: hid,
                            agentId: aid,
                            prompt: composed.wirePrompt,
                            displayPrompt: composed.displayPrompt,
                            badges: composed.badges
                        )
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if let record = startedGoal {
                                self.upsertGoalRecord(record)
                                self.reloadHostDetail(hid)
                            }
                            if aid == self.selectedAgentId {
                                self.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                    }
                } else {
                    let canWorktree = OrbitComposerLogic.canCreateWorktreeSession(
                        isWorktreeMode: useWorktreeSnap,
                        isGitRepo: isGitRepoSnap
                    )
                    if useWorktreeSnap && !canWorktree {
                        self.showToast(OrbitL10n.tr("Git repository required for Worktree mode — using local folder"))
                        self.draftUseWorktree = false
                    }
                    let effectiveCwd = (canWorktree && useWorktreeSnap && (worktreeRepoPathSnap?.isEmpty == false))
                        ? (worktreeRepoPathSnap ?? cwdSnap)
                        : cwdSnap
                    let req = FfiCreateSessionRequest(
                        hostId: hid,
                        cwd: effectiveCwd,
                        extraDirs: extraDirsSnap,
                        provider: providerSnap,
                        acpAgentId: nil,
                        model: modelSnap,
                        effort: effortSnap,
                        fastMode: fastModeSnap ? true : nil,
                        mode: modeSnap,
                        initialPrompt: composed.wirePrompt,
                        initialDisplayPrompt: composed.displayPrompt,
                        initialBadges: composed.badges,
                        worktreeBranch: (canWorktree && useWorktreeSnap) ? "auto" : nil
                    )
                    self.isStageHydrating = true
                    self.coreWriteQueue.async { [weak self] in
                        let createdId = core.createSessionInWorkspace(
                            req: req,
                            workspaceId: targetWsId,
                            handle: nil,
                            autoCluster: false
                        )
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let newId = createdId
                            if !newId.isEmpty {
                                let prevScope = self.activeComposerScopeKey
                                self.draftWorkspaceId = nil
                                self.draftWorktreeRepoPath = nil
                                self.lastKnownRunningByAgentKey["\(hid)::\(newId)"] = true
                                self.selectedAgentId = newId
                                let nextScope = self.currentComposerScopeKey()
                                if !prevScope.isEmpty && prevScope != nextScope,
                                   let pendingDraft = self.composerDraftsByScope.removeValue(forKey: prevScope) {
                                    if self.composerDraftsByScope[nextScope] == nil {
                                        self.composerDraftsByScope[nextScope] = pendingDraft
                                    }
                                }
                                self.activeComposerScopeKey = nextScope
                                self.saveCurrentComposerDraft()
                                self.flushPersistedComposerDraftsNow()
                                UserDefaults.standard.set(newId, forKey: Self.lastSelectedAgentIdDefaultsKey)
                                self.appendOptimisticUserPromptIfNeeded(
                                    hostId: hid,
                                    agentId: newId,
                                    text: composed.displayPrompt,
                                    badges: composed.badges
                                )
                                self.coreWriteQueue.async {
                                    core.openAgentTimeline(hostId: hid, agentId: newId)
                                }
                                self.reloadHostDetail(hid)
                                self.reloadAgentStage(hostId: hid, agentId: newId)
                            } else {
                                self.isStageHydrating = false
                                // Restore cleared draft when session creation fails so the prompt is never lost.
                                if self.selectedHostId == hid && self.selectedAgentId == nil && self.composerText.isEmpty {
                                    self.composerText = rawInput
                                    self.slashDirective = explicitDirective
                                    self.attachedContexts = contexts
                                    self.quotedDiffSnippets = quotes
                                }
                                self.hapticWarning()
                                self.showToast(OrbitL10n.tr("Could not start session — check host connection"), isWarning: true)
                            }
                        }
                    }
                }
            }
        }
    }

    private func appendOptimisticUserPromptIfNeeded(
        hostId: String,
        agentId: String,
        text: String,
        badges: [FfiPromptBadge]
    ) {
        guard hostId == selectedHostId, agentId == selectedAgentId else { return }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let optSeq = (agentStage?.latestSeq ?? 0) + 1
        let turnIdx = UInt32(agentStage?.turns.count ?? 0)
        let promptItem = FfiTimelineItem.userPrompt(
            seq: optSeq,
            messageId: "opt-\(UUID().uuidString)",
            text: text,
            displayText: text,
            slashDirective: nil,
            badges: badges,
            inferredBadges: [],
            blocks: [],
            timestampMs: nowMs
        )
        let optTurn = FfiStageTurn(
            key: "opt-turn-\(optSeq)",
            turnIndex: turnIdx,
            anchorSeq: optSeq,
            userPrompt: promptItem,
            agentMessage: nil,
            isCompactionCommand: false,
            foldedSteps: [],
            workCounts: FfiTurnWorkCounts(
                editedFileCount: 0, createdFileCount: 0, commandCount: 0, readFileCount: 0,
                searchCount: 0, subagentCount: 0, mcpServerCount: 0, otherToolCount: 0,
                thoughtCount: 0, narrationCount: 0, actionSteps: 0, totalSteps: 0,
                failedCount: 0, deniedCount: 0, unrecoveredFailureCount: 0, additions: 0, deletions: 0
            ),
            workSummaryLabel: "",
            workSummaryLiveLabel: "Thinking",
            workSummaryLiveDetail: nil,
            workSummaryIncludesFailure: false,
            thoughtDurationMs: nil,
            workDurationMs: nil,
            turnDurationMs: nil,
            terminalReply: nil,
            lastAssistantReply: nil,
            notices: [],
            compactions: [],
            liveSegments: [],
            turnDiffs: [],
            hasError: false,
            hasUnrecoveredError: false,
            hasActiveItem: true,
            startedAtMs: nowMs,
            completedAtMs: nil,
            latestActivityMs: nowMs,
            latestVisibleProgressMs: nowMs
        )
        if var cur = agentStage, cur.hostId == hostId, cur.agent?.agentId == agentId {
            cur.turns.append(optTurn)
            cur.latestSeq = optSeq
            agentStage = cur
        } else {
            agentStage = FfiAgentStage(
                revision: 0,
                hostId: hostId,
                agent: activeAgent,
                turns: [optTurn],
                pendingPermissions: [],
                pendingQuestions: [],
                sessionTurnDiffs: [],
                insights: FfiSessionInsights(touchedFiles: [], backgroundTasks: [], subagents: [], detectedLocalUrls: []),
                latestSeq: optSeq
            )
        }
        agentStageHostId = hostId
        agentStageScopeKey = OrbitAgentLogic.stageScopeKey(hostId: hostId, agentId: agentId)
        isStageHydrating = false
    }

    public func interruptActiveAgent() {
        interruptAgent()
    }

    public func interruptAgent() {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return }
        interruptAgent(agentId: aid, hostId: hid)
    }

    public func interruptAgent(agentId: String, hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId, let core else { return }
        coreWriteQueue.async {
            core.interruptAgent(hostId: hid, agentId: agentId)
        }
        hapticRigid()
    }

    public func previewWorktreeHandoff(
        workspaceId: String,
        sourceAgentId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        includeCommitted: Bool
    ) async throws -> FfiWorktreeHandoffPreview {
        guard let core, let hid = selectedHostId else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let req = FfiPreviewWorktreeHandoffRequest(
            hostId: hid,
            workspaceId: workspaceId,
            sourceAgentId: sourceAgentId,
            direction: direction,
            targetWorkspaceId: nil,
            includeCommitted: includeCommitted
        )
        return try await Task.detached(priority: .userInitiated) {
            try core.previewWorktreeHandoff(req: req)
        }.value
    }

    public func executeWorktreeHandoff(
        workspaceId: String,
        sourceAgentId: String? = nil,
        direction: FfiWorktreeHandoffDirection,
        mode: FfiWorktreeHandoffMode,
        includeCommitted: Bool,
        branch: String? = nil,
        allowThreeWayConflicts: Bool = false
    ) async throws -> FfiWorktreeHandoffOutcome {
        guard let core, let hid = selectedHostId else {
            throw OrbitStorageError.applicationSupportUnavailable
        }
        let cleanBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = FfiExecuteWorktreeHandoffRequest(
            hostId: hid,
            workspaceId: workspaceId,
            sourceAgentId: sourceAgentId,
            direction: direction,
            mode: mode,
            targetWorkspaceId: nil,
            includeCommitted: includeCommitted,
            branch: (cleanBranch?.isEmpty == false) ? cleanBranch : nil,
            allowThreeWayConflicts: allowThreeWayConflicts
        )
        let outcome = try await Task.detached(priority: .userInitiated) {
            try core.executeWorktreeHandoff(req: req)
        }.value
        hapticSuccess()
        showToast(outcome.summary.isEmpty ? OrbitL10n.tr("Handoff completed") : outcome.summary)
        refreshGitReview()
        return outcome
    }

    public func interruptAgentAndContinue(hostId: String? = nil, agentId: String? = nil) {
        let resolvedHost = (hostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? hostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        let resolvedAgent = (agentId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? agentId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedAgentId
        guard let hid = resolvedHost, let aid = resolvedAgent, let core else { return }
        coreWriteQueue.async {
            core.interruptAgentAndContinue(hostId: hid, agentId: aid)
        }
        hapticRigid()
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

    private var activeSessionScopeKey: OrbitSessionScopeKey? {
        guard !isDraftNewSession, let hid = selectedHostId, let aid = selectedAgentId else { return nil }
        let key = OrbitSessionScopeKey(hostId: hid, agentId: aid)
        return key.isValid ? key : nil
    }

    private func isInspectorSheetDestination(_ destination: OrbitSheetDestination?) -> Bool {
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

    private func handleInspectorPresentationTransition(to mode: OrbitInspectorPresentationMode) {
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

    private func promoteActiveSheetToInlineInspector() {
        guard let sheet = activeSheet, isInspectorSheetDestination(sheet) else { return }
        activeSheet = nil
        promoteDestinationToInlineInspector(sheet)
    }

    private func promoteDestinationToInlineInspector(_ sheet: OrbitSheetDestination) {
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

    private func maybeOpenPendingLaunchPadDiff() {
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

    private func gitDiffCacheKey(hostId: String, cwd: String) -> String {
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
        guard let review = gitReview else {
            if scope != .staged, let sessionDiffs = agentStage?.sessionTurnDiffs, !sessionDiffs.isEmpty {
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
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    public func hapticSelection() {
        UISelectionFeedbackGenerator().selectionChanged()
    }

    public func hapticMedium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    public func hapticRigid() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
    }

    public func hapticSuccess() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    public func hapticWarning() {
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    // MARK: - Native Diagram Rendering & Bounded Cache

    private var diagramRenderCache: [String: FfiRenderDiagramView] = [:]
    private var diagramRenderCacheOrder: [String] = []
    private let diagramRenderCacheLimit = 96

    public func renderDiagram(
        kind: FfiDiagramKind,
        source: String,
        isDark: Bool
    ) async -> FfiRenderDiagramView? {
        let key = "\(kind)::\(isDark ? "dark" : "light")::\(source)"
        if let hit = diagramRenderCache[key] {
            if let pos = diagramRenderCacheOrder.firstIndex(of: key) {
                diagramRenderCacheOrder.remove(at: pos)
                diagramRenderCacheOrder.append(key)
            }
            return hit
        }
        guard let coreRef = core else { return nil }
        let theme: FfiDiagramTheme = isDark ? .dark : .light
        let result = await Task.detached(priority: .userInitiated) {
            coreRef.renderDiagram(
                req: FfiRenderDiagramRequest(kind: kind, source: source, theme: theme)
            )
        }.value
        if diagramRenderCache[key] == nil,
           diagramRenderCacheOrder.count >= diagramRenderCacheLimit,
           let oldest = diagramRenderCacheOrder.first {
            diagramRenderCacheOrder.removeFirst()
            diagramRenderCache.removeValue(forKey: oldest)
        }
        if let pos = diagramRenderCacheOrder.firstIndex(of: key) {
            diagramRenderCacheOrder.remove(at: pos)
        }
        diagramRenderCacheOrder.append(key)
        diagramRenderCache[key] = result
        return result
    }

    // MARK: - General Preferences (Aligned with Desktop Settings)

    public static func sessionModeFromRaw(_ raw: String) -> FfiSessionMode {
        switch raw.lowercased() {
        case "default", "ask": return .default
        case "plan": return .plan
        case "auto", "guardian": return .auto
        case "full_access", "full": return .fullAccess
        default: return .acceptEdits
        }
    }

    public static func rawFromSessionMode(_ mode: FfiSessionMode) -> String {
        switch OrbitFormatters.normalizePermissionMode(mode) {
        case .default, .custom: return "default"
        case .plan: return "plan"
        case .acceptEdits: return "accept_edits"
        case .auto: return "auto"
        case .fullAccess: return "full_access"
        }
    }

    public func setStepDisplayMode(_ mode: FfiStepDisplayMode) {
        let resolved = OrbitStepDisplayMode.fromFfi(mode)
        stepDisplayMode = resolved
        if coalesceExploration != resolved.coalescesExploration {
            coalesceExploration = resolved.coalescesExploration
        }
        UserDefaults.standard.set(resolved.rawValue, forKey: Self.stepDisplayModeDefaultsKey)
        UserDefaults.standard.set(resolved.coalescesExploration, forKey: Self.coalesceExplorationDefaultsKey)
        refreshStageProjection()
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(stepDisplayMode: mode))
        hapticLight()
    }

    public func setStepDisplayMode(_ mode: OrbitStepDisplayMode) {
        setStepDisplayMode(mode.ffiValue)
    }

    public func setCoalesceExploration(_ enabled: Bool) {
        setStepDisplayMode(OrbitStepDisplayMode.fromLegacyCoalesceExploration(enabled).ffiValue)
    }

    public func setDefaultPermissionMode(_ mode: FfiSessionMode) {
        let normalized = OrbitFormatters.normalizePermissionMode(mode)
        guard normalized != .plan else { return }
        let raw = Self.rawFromSessionMode(normalized)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        defaultPermissionModeRaw = raw
        defaultPermissionModeUpdatedAtMs = nowMs
        UserDefaults.standard.set(raw, forKey: Self.defaultPermissionModeDefaultsKey)
        UserDefaults.standard.set(nowMs, forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey)
        if isDraftNewSession {
            selectedMode = normalized
        }
        core?.setAccountDefaultMode(mode: normalized, updatedAtMs: nowMs)
        updateUiPreferencesPatch(FfiClientUiPreferencesPatch(defaultSessionMode: raw))
        hapticLight()
    }

    // MARK: - Mission Workspaces, Peers, Board, Events & Auto-Organize

    var composerWorkspaceId: String? {
        if let workspaceId = activeAgent?.workspaceId, !workspaceId.isEmpty { return workspaceId }
        return draftWorkspaceId
    }

    public var activeWorkspace: FfiWorkspaceSummary? {
        guard let detail = detail(forHostId: selectedHostId) else { return nil }
        if let agent = activeAgent, !agent.workspaceId.isEmpty {
            return detail.workspaces.first(where: { $0.workspaceId == agent.workspaceId })
        }
        if let draftWs = draftWorkspaceId {
            return detail.workspaces.first(where: { $0.workspaceId == draftWs })
        }
        return nil
    }

    /// Canonically ordered, non-subagent, non-archived workspace members matching Desktop
    /// `resolveWorkspaceDirectoryModel` (`#182`, `#186`, C7).
    public func workspaceMembers(hostId: String, workspaceId: String) -> [FfiAgentCard] {
        guard !hostId.isEmpty, !workspaceId.isEmpty,
              let detail = detail(forHostId: hostId) else { return [] }
        let filtered = detail.agents.filter { ag in
            ag.workspaceId == workspaceId
                && ag.archivedAtRfc3339 == nil
                && !ag.isPersonalRouter
                && !OrbitWorkspaceNavigationLogic.isSubagentCard(
                    parentAgentId: ag.parentAgentId,
                    sessionTierLabel: ag.labels["orbit.session_tier"]
                )
        }
        let sorted = filtered.sorted { lhs, rhs in
            let lt = lhs.lastHumanPromptAtRfc3339 ?? lhs.updatedAtRfc3339
            let rt = rhs.lastHumanPromptAtRfc3339 ?? rhs.updatedAtRfc3339
            if lt != rt { return lt > rt }
            return lhs.updatedAtRfc3339 > rhs.updatedAtRfc3339
        }
        if sidebarProjectSort == .manual,
           let manualIds = threadManualOrder["ws:\(hostId)::\(workspaceId)"],
           !manualIds.isEmpty,
           sorted.count > 1 {
            var rank: [String: Int] = [:]
            rank.reserveCapacity(manualIds.count)
            for (idx, id) in manualIds.enumerated() where rank[id] == nil {
                rank[id] = idx
            }
            return sorted.enumerated().sorted { lhs, rhs in
                let lr = rank[lhs.element.agentId] ?? Int.max
                let rr = rank[rhs.element.agentId] ?? Int.max
                if lr != rr { return lr < rr }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }
        return sorted
    }

    public var activeWorkspacePeers: [FfiAgentCard] {
        guard let ws = activeWorkspace,
              let hid = selectedHostId else { return [] }
        return workspaceMembers(hostId: hid, workspaceId: ws.workspaceId)
    }

    /// Opens the primary / last-visited session inside a curated workspace, or starts a new
    /// blank draft in that workspace when empty (Desktop `#182` parity, fixes C4 & C6).
    public func openWorkspacePrimarySession(hostId: String, workspaceId: String) {
        let members = workspaceMembers(hostId: hostId, workspaceId: workspaceId)
        let ws = detail(forHostId: hostId)?.workspaces.first(where: { $0.workspaceId == workspaceId })
        let activeId = (selectedHostId == hostId && !isDraftNewSession) ? selectedAgentId : nil
        let lastVisited = lastSelectedAgentByWorkspace["\(hostId)::\(workspaceId)"]
        var signals: [String: OrbitWorkspaceNavigationLogic.SessionSignalKind] = [:]
        for ag in members {
            let unread = isThreadUnread(hostId: hostId, agent: ag)
            signals[ag.agentId] = OrbitWorkspaceNavigationLogic.resolveSessionSignal(
                isAwaitingPermission: ag.isAwaitingPermission,
                statusLabel: ag.statusLabel,
                attentionLabel: ag.attentionLabel,
                isForegroundRunning: ag.isForegroundRunning,
                isAsyncWorkRunning: ag.isAsyncWorkRunning,
                isTimerWaiting: ag.isTimerWaiting,
                isUnread: unread,
                isWorktree: ag.worktreeBranch != nil || ws?.isWorktree == true
            )
        }
        if let entryId = OrbitWorkspaceNavigationLogic.resolveWorkspaceEntryAgentId(
            memberIds: members.map(\.agentId),
            lastVisitedId: lastVisited,
            activeAgentId: activeId,
            signalsByAgentId: signals
        ) {
            selectAgent(hostId: hostId, agentId: entryId)
        } else {
            startNewSessionDraft(
                cwd: ws?.cwd ?? activeCwd,
                workspaceId: workspaceId,
                hostId: hostId
            )
        }
    }

    /// Chrome-style close/archive on TopBar session tabs & Directory rows with adjacent-tab focus (`#186`).
    public func archiveWorkspaceMemberWithAdjacentFocus(
        hostId: String,
        workspaceId: String,
        agentId: String
    ) {
        let members = workspaceMembers(hostId: hostId, workspaceId: workspaceId)
        let nextAgentId = OrbitWorkspaceNavigationLogic.resolveNextWorkspaceMemberAfterArchive(
            orderedMemberIds: members.map(\.agentId),
            archivedAgentId: agentId,
            selectedAgentId: selectedHostId == hostId ? selectedAgentId : nil
        )
        archiveSession(agentId, hostId: hostId)
        if let nextAgentId {
            selectAgent(hostId: hostId, agentId: nextAgentId)
        }
    }

    public func resetAgentToAutoTitle(hostId: String, agentId: String) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.updateAgentFull(
                hostId: hostId,
                agentId: agentId,
                labels: ["orbit.title_locked": "0"]
            )
            switch outcome {
            case .success:
                self.hapticLight()
                self.reloadHostDetail(hostId)
                self.refreshSidebar()
                self.showToast(OrbitL10n.tr("Reset to auto-title"))
            case .stale:
                break
            case let .failure(message):
                self.hapticWarning()
                self.showToast(message, isWarning: true)
            }
        }
    }

    public var activePendingSubagentApprovals: [FfiAgentCard] {
        activeManagedSubagents.filter { $0.isAwaitingPermission }
    }

    public var activeProjectGroup: FfiSidebarProjectGroup? {
        guard let hid = selectedHostId else { return nil }
        let groups = (sidebarView?.projects ?? []).filter { $0.hostId == hid }
        if let agent = activeAgent {
            if let matched = groups.first(where: { g in
                g.conversations.contains(where: { $0.agent.agentId == agent.agentId })
                    || g.workspaces.contains(where: { $0.workspaceId == agent.workspaceId })
            }) {
                return matched
            }
        }
        return groups.first(where: { g in
            OrbitPathLogic.areCanonicalPathsEqual(g.primaryCwd, activeCwd)
                || g.directories.contains(where: { OrbitPathLogic.areCanonicalPathsEqual($0, activeCwd) })
        })
    }

    public var activeProjectRoot: String {
        activeWorkspace?.projectRoot ?? activeProjectGroup?.primaryCwd ?? activeCwd
    }

    /// C13: Matches nested-directory curated workspaces and sorts by most recent human prompt.
    public func curatedWorkspaces(forHostId hostId: String, rootCwd: String) -> [FfiWorkspaceSummary] {
        guard let detail = detail(forHostId: hostId) else { return [] }
        let normRoot = OrbitPathLogic.normalizePath(rootCwd)
        guard !normRoot.isEmpty else { return [] }
        let matched = detail.workspaces.filter { ws in
            guard ws.isCurated else { return false }
            let wRoot = OrbitPathLogic.normalizePath(ws.projectRoot ?? ws.sourceCwd ?? ws.cwd)
            let wCwd = OrbitPathLogic.normalizePath(ws.cwd)
            return wRoot == normRoot
                || wCwd == normRoot
                || wRoot.hasPrefix("\(normRoot)/")
                || normRoot.hasPrefix("\(wRoot)/")
        }
        var latestPromptByWs: [String: String] = [:]
        for ag in detail.agents where ag.archivedAtRfc3339 == nil && !ag.workspaceId.isEmpty {
            let ts = ag.lastHumanPromptAtRfc3339 ?? ag.updatedAtRfc3339
            if ts > (latestPromptByWs[ag.workspaceId] ?? "") {
                latestPromptByWs[ag.workspaceId] = ts
            }
        }
        return matched.sorted { lhs, rhs in
            let lt = latestPromptByWs[lhs.workspaceId] ?? ""
            let rt = latestPromptByWs[rhs.workspaceId] ?? ""
            if lt != rt { return lt > rt }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    public var activeProjectCuratedWorkspaces: [FfiWorkspaceSummary] {
        guard let hid = selectedHostId else { return [] }
        return curatedWorkspaces(forHostId: hid, rootCwd: activeProjectRoot)
    }

    public func workspaceBoard(for workspaceId: String, hostId: String? = nil) -> FfiWorkspaceBoardSnapshot? {
        let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hid = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
        if let hid, let snap = detail(forHostId: hid)?.workspaceBoards[workspaceId] {
            return snap
        }
        guard let hid else { return nil }
        return core?.workspaceBoard(hostId: hid, workspaceId: workspaceId)
    }

    public func workspaceEvents(for workspaceId: String, hostId: String? = nil) -> [FfiWorkspaceEvent] {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty else { return [] }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        if workspaceEventsCache[key] != nil { touchWorkspaceEvents(key) }
        scheduleWorkspaceEventsRefresh(for: workspaceId, hostId: hid)
        return detail(forHostId: hid)?.workspaceEvents[workspaceId] ?? workspaceEventsCache[key] ?? []
    }

    public func cachedWorkspaceConflictCount(for workspaceId: String, hostId: String? = nil) -> Int {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty else { return 0 }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        scheduleWorkspaceEventsRefresh(for: workspaceId, hostId: hid)
        return workspaceConflictCounts[key] ?? 0
    }

    private func touchWorkspaceEvents(_ key: WorkspaceEventsKey) {
        workspaceEventRecency.removeAll { $0 == key }
        workspaceEventRecency.append(key)
    }

    public func scheduleWorkspaceEventsRefresh(for workspaceId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId, !hid.isEmpty else { return }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        let now = ProcessInfo.processInfo.systemUptime
        guard workspaceEventReads[key] == nil, now - (workspaceEventReadAt[key] ?? -.infinity) >= 1 else { return }
        let token = UUID()
        workspaceEventReads[key] = token
        coreReadQueue.async { [weak self] in
            let events = core.workspaceEvents(hostId: hid, workspaceId: workspaceId)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.workspaceEventReads[key] == token else { return }
                self.workspaceEventReads.removeValue(forKey: key)
                guard self.core === core else { return }
                self.workspaceEventReadAt[key] = ProcessInfo.processInfo.systemUptime
                self.touchWorkspaceEvents(key)
                let visibleEvents = self.detail(forHostId: hid)?.workspaceEvents[workspaceId] ?? events
                let allPeersIdle = Self.areWorkspacePeersIdle(
                    agents: self.detail(forHostId: hid)?.agents ?? [],
                    workspaceId: workspaceId
                )
                self.workspaceConflictCounts[key] = Self.activeWorkspaceConflicts(
                    from: visibleEvents,
                    allPeersIdle: allPeersIdle
                ).count
                var nextCache = self.workspaceEventsCache
                nextCache[key] = events
                if self.workspaceEventRecency.count > 64 {
                    let old = self.workspaceEventRecency.removeFirst()
                    self.workspaceEventReadAt.removeValue(forKey: old)
                    if self.detail(forHostId: old.hostId)?.workspaceEvents[old.workspaceId] == nil {
                        self.workspaceConflictCounts.removeValue(forKey: old)
                    }
                    nextCache.removeValue(forKey: old)
                }
                if self.workspaceEventsCache != nextCache { self.workspaceEventsCache = nextCache }
            }
        }
    }

    public static func areWorkspacePeersIdle(agents: [FfiAgentCard], workspaceId: String) -> Bool {
        let activePeers = agents.filter {
            $0.workspaceId == workspaceId && $0.archivedAtRfc3339 == nil
        }
        return activePeers.allSatisfy { ag in
            !ag.isRunning && !ag.isAwaitingPermission && !ag.hasPendingAsyncWork
        }
    }

    public static func activeWorkspaceConflicts(
        from events: [FfiWorkspaceEvent],
        boardResetSeq: UInt64 = 0,
        allPeersIdle: Bool = false,
        nowMs: Int64? = nil
    ) -> [FfiWorkspaceEvent] {
        guard !events.isEmpty else { return [] }
        let inputs: [OrbitWorkspaceConflictLogic.EventInput] = events.enumerated().map { idx, ev in
            let kind: OrbitWorkspaceConflictLogic.EventKind
            switch ev.kind {
            case .conflictWarning: kind = .conflictWarning
            case .conflictResolved: kind = .conflictResolved
            case .boardUpdated: kind = .boardUpdated
            default: kind = .other
            }
            return OrbitWorkspaceConflictLogic.EventInput(
                index: idx,
                seq: ev.seq,
                kind: kind,
                summary: ev.summary,
                filePath: ev.filePath,
                createdAtRfc3339: ev.createdAtRfc3339
            )
        }
        let effectiveNowMs = nowMs ?? OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        let indices = OrbitWorkspaceConflictLogic.activeConflictIndices(
            from: inputs,
            boardResetSeq: boardResetSeq,
            nowMs: effectiveNowMs,
            allPeersIdle: allPeersIdle
        )
        return indices.map { events[$0] }
    }

    public func activeWorkspaceConflicts(for workspaceId: String, hostId: String? = nil) -> [FfiWorkspaceEvent] {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hid = (explicit?.isEmpty == false) ? explicit : selectedHostId, !hid.isEmpty else {
            return []
        }
        let key = WorkspaceEventsKey(hostId: hid, workspaceId: workspaceId)
        let detailSnap = detail(forHostId: hid)
        let events = detailSnap?.workspaceEvents[workspaceId] ?? workspaceEventsCache[key] ?? []
        let allPeersIdle = Self.areWorkspacePeersIdle(agents: detailSnap?.agents ?? [], workspaceId: workspaceId)
        return Self.activeWorkspaceConflicts(
            from: events,
            allPeersIdle: allPeersIdle
        )
    }

    public var activeWorkspaceConflictEvents: [FfiWorkspaceEvent] {
        guard let ws = activeWorkspace else { return [] }
        return activeWorkspaceConflicts(for: ws.workspaceId, hostId: selectedHostId)
    }

    public func resolveWorkspaceConflict(
        workspaceId: String,
        filePath: String? = nil,
        resolution: String? = nil,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost, !hid.isEmpty else { return }
        let cleanFile = filePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanResolution = resolution?.trimmingCharacters(in: .whitespacesAndNewlines)
        coreWriteQueue.async {
            core.resolveWorkspaceConflict(
                hostId: hid,
                workspaceId: workspaceId,
                filePath: (cleanFile?.isEmpty == false) ? cleanFile : nil,
                resolution: (cleanResolution?.isEmpty == false) ? cleanResolution : nil
            )
            core.fetchWorkspaceEvents(hostId: hid, workspaceId: workspaceId, limit: 60)
        }
        hapticLight()
        showToast(OrbitL10n.tr("Conflict alert cleared"))
    }

    public func organizeStatus(forProjectRoot root: String, hostId: String? = nil) -> FfiWorkspaceOrganizeStatus? {
        let resolvedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hid = (resolvedHost?.isEmpty == false) ? resolvedHost : selectedHostId
        guard let hid, let map = detail(forHostId: hid)?.workspaceOrganizeStatus else { return nil }
        if let direct = map[root] { return direct }
        return map.first(where: { OrbitPathLogic.areCanonicalPathsEqual($0.key, root) })?.value
    }

    public func toggleWorkspaceCollapsed(_ workspaceId: String) {
        let nextCollapsed: Bool
        if expandedWorkspaceIds.contains(workspaceId) {
            expandedWorkspaceIds.remove(workspaceId)
            collapsedWorkspaceIds.insert(workspaceId)
            nextCollapsed = true
        } else {
            expandedWorkspaceIds.insert(workspaceId)
            collapsedWorkspaceIds.remove(workspaceId)
            nextCollapsed = false
        }
        updateUiPreferencesPatch(
            FfiClientUiPreferencesPatch(collapsedWorkspaceIds: [workspaceId: nextCollapsed])
        )
        hapticLight()
    }

    public func toggleInboxCollapsed(projectId: String, currentlyCollapsed: Bool) {
        if currentlyCollapsed {
            collapsedInboxProjectIds.remove(projectId)
            collapsedInboxProjectIds.insert("expanded::\(projectId)")
        } else {
            collapsedInboxProjectIds.remove("expanded::\(projectId)")
            collapsedInboxProjectIds.insert(projectId)
        }
        hapticLight()
    }

    public func isInboxCollapsed(for project: FfiSidebarProjectGroup) -> Bool {
        if collapsedInboxProjectIds.contains("expanded::\(project.id)") {
            return false
        }
        if collapsedInboxProjectIds.contains(project.id) {
            return true
        }
        // Auto-expand if there are no curated workspaces or active agent is inside inbox
        let hasActiveInInbox = project.unclassifiedConversations.contains {
            !isDraftNewSession && $0.hostId == selectedHostId && $0.agent.agentId == selectedAgentId
        }
        if hasActiveInInbox || project.workspaces.isEmpty {
            return false
        }
        return true
    }

    public func fetchWorkspaceBoardAndEvents(_ workspaceId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.fetchWorkspaceBoard(hostId: hid, workspaceId: workspaceId)
            core.fetchWorkspaceEvents(hostId: hid, workspaceId: workspaceId, limit: 60)
        }
    }

    public func updateWorkspaceBoard(
        workspaceId: String,
        content: String,
        section: String? = nil,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.updateWorkspaceBoard(
                hostId: hid,
                workspaceId: workspaceId,
                content: content,
                section: section,
                updatedBy: "user"
            )
        }
        hapticLight()
        showToast(OrbitL10n.tr("Board updated"))
    }

    public func createMissionWorkspace(
        sourceCwd: String,
        title: String,
        missionGoal: String?,
        useWorktree: Bool,
        moveAgentId: String? = nil,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return }
        let cleanGoal = missionGoal?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedGoal = (cleanGoal?.isEmpty == false) ? cleanGoal : nil
        if let moveId = moveAgentId {
            let previousWorkspaceId = detail(forHostId: hid)?.agents.first(where: { $0.agentId == moveId })?.workspaceId
            coreWriteQueue.async {
                core.moveAgentToWorkspaceV2(
                    hostId: hid,
                    agentId: moveId,
                    targetWorkspaceId: nil,
                    newWorkspaceTitle: cleanTitle,
                    makeUnclassified: false
                )
            }
            if let goalToApply = normalizedGoal {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for attempt in 0..<4 {
                        self.reloadHostDetail(hid)
                        let targetDetail = self.detail(forHostId: hid)
                        if let createdWsId = targetDetail?.agents.first(where: {
                            $0.agentId == moveId && $0.workspaceId != previousWorkspaceId
                        })?.workspaceId ?? targetDetail?.workspaces.first(where: {
                            $0.title == cleanTitle
                        })?.workspaceId {
                            if let activeCore = self.core {
                                self.coreWriteQueue.async {
                                    activeCore.updateWorkspaceGoal(hostId: hid, workspaceId: createdWsId, goal: goalToApply)
                                }
                            }
                            break
                        }
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: 180_000_000)
                            guard !Task.isCancelled else { return }
                        }
                    }
                }
            }
            hapticSuccess()
            showToast(OrbitL10n.fmt("Created \"%@\"", cleanTitle))
            return
        }
        coreWriteQueue.async {
            core.createMissionWorkspace(
                hostId: hid,
                sourceCwd: sourceCwd,
                title: cleanTitle,
                missionGoal: normalizedGoal,
                useWorktree: useWorktree,
                worktreeBranch: nil,
                baseRef: nil
            )
        }
        hapticSuccess()
        showToast(OrbitL10n.fmt("Created workspace \"%@\"", cleanTitle))
    }

    public func renameWorkspace(hostId: String, workspaceId: String, title: String) {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let core, !clean.isEmpty else { return }
        coreWriteQueue.async {
            core.renameWorkspace(hostId: hostId, workspaceId: workspaceId, title: clean)
        }
        hapticLight()
        showToast(OrbitL10n.tr("Renamed workspace"))
    }

    public func updateWorkspaceGoal(workspaceId: String, goal: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        let trimmedGoal = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        coreWriteQueue.async {
            core.updateWorkspaceGoal(
                hostId: hid,
                workspaceId: workspaceId,
                goal: trimmedGoal
            )
        }
        hapticLight()
        showToast(OrbitL10n.tr("Updated mission goal"))
    }

    public func clearStageIfActiveWorkspaceArchived(hostId: String, workspaceId: String) {
        guard selectedHostId == hostId, activeWorkspace?.workspaceId == workspaceId else { return }
        let archivedWs = detail(forHostId: hostId)?.workspaces.first(where: { $0.workspaceId == workspaceId })
        selectedAgentId = nil
        agentStage = nil
        agentStageHostId = nil
        agentStageScopeKey = nil
        if let wsCwd = archivedWs?.cwd, !wsCwd.isEmpty {
            let fallback = projects.first(where: {
                $0.hostId == hostId && $0.directories.contains(where: { wsCwd.hasPrefix($0) })
            })?.directories.first ?? "~"
            if activeCwd.contains("/worktrees/") || OrbitPathLogic.areCanonicalPathsEqual(activeCwd, wsCwd) {
                activeCwd = fallback
            }
        }
    }

    public func archiveWorkspace(_ workspaceId: String, keepAgentsUnclassified: Bool) {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async { [weak self] in
            core.archiveWorkspace(
                hostId: hid,
                workspaceId: workspaceId,
                keepAgentsUnclassified: keepAgentsUnclassified
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        if !keepAgentsUnclassified {
            clearStageIfActiveWorkspaceArchived(hostId: hid, workspaceId: workspaceId)
        }
        hapticMedium()
        showToast(keepAgentsUnclassified ? OrbitL10n.tr("Dissolved workspace") : OrbitL10n.tr("Archived workspace"))
    }

    public func mergeWorkspaces(
        sourceWorkspaceId: String,
        targetWorkspaceId: String,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost, sourceWorkspaceId != targetWorkspaceId else { return }
        coreWriteQueue.async { [weak self] in
            core.mergeWorkspaces(
                hostId: hid,
                sourceWorkspaceId: sourceWorkspaceId,
                targetWorkspaceId: targetWorkspaceId
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticSuccess()
        showToast(OrbitL10n.tr("Merged workspaces"))
    }

    public func moveAgentToWorkspace(
        agentId: String,
        targetWorkspaceId: String?,
        newWorkspaceTitle: String? = nil,
        makeUnclassified: Bool = false,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async { [weak self] in
            core.moveAgentToWorkspaceV2(
                hostId: hid,
                agentId: agentId,
                targetWorkspaceId: targetWorkspaceId,
                newWorkspaceTitle: newWorkspaceTitle,
                makeUnclassified: makeUnclassified
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticLight()
        if makeUnclassified {
            showToast(OrbitL10n.tr("Moved to Unassigned"))
        } else if let title = newWorkspaceTitle, !title.isEmpty {
            showToast(OrbitL10n.fmt("Moved to \"%@\"", title))
        } else {
            showToast(OrbitL10n.tr("Moved conversation"))
        }
    }

    public func organizeProjectWorkspaces(
        projectRoot: String,
        agentIds: [String] = [],
        autoApply: Bool = true,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.organizeProjectWorkspaces(
                hostId: hid,
                projectRoot: projectRoot,
                agentIds: agentIds,
                autoApply: autoApply
            )
        }
        hapticLight()
        showToast(agentIds.count == 1 ? OrbitL10n.tr("AI classifying conversation…") : OrbitL10n.tr("AI organizing workspaces…"))
    }

    public func summarizeAgent(_ agentId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        coreWriteQueue.async {
            core.summarizeAgent(hostId: hid, agentId: agentId)
        }
        hapticLight()
        showToast(OrbitL10n.tr("Generating AI summary…"))
    }

    public func dismissClusterSuggestion(_ agentId: String) {
        guard let core, let hid = selectedHostId else { return }
        coreWriteQueue.async {
            core.dismissClusterSuggestion(hostId: hid, agentId: agentId)
        }
        hapticLight()
    }

    public func updateAgentIdentity(
        hostId: String,
        agentId: String,
        handle: String? = nil,
        title: String? = nil,
        taskSummary: String? = nil,
        lockHandle: Bool = false,
        lockTitle: Bool = false
    ) {
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            core.updateAgentIdentity(
                hostId: hostId,
                agentId: agentId,
                handle: handle,
                title: title,
                taskSummary: taskSummary,
                lockHandle: lockHandle,
                lockTitle: lockTitle
            )
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hostId)
                self?.refreshSidebar()
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Updated session"))
    }

    public func spawnWorkspacePeer(
        workspaceId: String,
        provider: FfiProviderKind,
        model: String?,
        effort: FfiReasoningEffort?,
        mode: FfiSessionMode,
        handle: String?,
        initialPrompt: String,
        useWorktree: Bool,
        hostId: String? = nil
    ) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        guard let core, let hid = resolvedHost else { return }
        let ws = detail(forHostId: hid)?.workspaces.first(where: { $0.workspaceId == workspaceId })
        let cwd = ws?.cwd ?? (hid == selectedHostId ? activeCwd : "~")
        let cleanHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = FfiSpawnWorkspacePeerRequest(
            hostId: hid,
            workspaceId: workspaceId,
            cwd: cwd,
            extraDirs: hid == selectedHostId ? activeExtraDirs : [],
            provider: provider,
            acpAgentId: nil,
            model: model,
            effort: effort,
            fastMode: nil,
            mode: mode,
            initialPrompt: initialPrompt,
            worktreeBranch: useWorktree ? "auto" : nil,
            handle: (cleanHandle?.isEmpty == false) ? cleanHandle : nil,
            profileId: nil
        )
        coreWriteQueue.async { [weak self] in
            let newId = core.spawnWorkspacePeer(req: req)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !newId.isEmpty {
                    self.selectAgent(hostId: hid, agentId: newId)
                    self.reloadHostDetail(hid)
                }
                self.hapticSuccess()
                self.showToast(OrbitL10n.tr("Spawned workspace peer"))
            }
        }
    }

    public func unarchiveAgent(_ agentId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId else { return }
        if pendingArchiveUndo?.agentId == agentId && pendingArchiveUndo?.hostId == hid {
            pendingArchiveUndo = nil
        }
        coreWriteQueue.async { [weak self] in
            core.unarchiveAgent(hostId: hid, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticSuccess()
        showToast(OrbitL10n.tr("Conversation restored"))
    }

    public func deleteAgentPermanently(_ agentId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId else { return }
        if let scope = OrbitAgentLogic.stageScopeKey(hostId: hid, agentId: agentId) {
            stageState.evictCachedSession(scopeKey: scope)
        }
        if selectedAgentId == agentId && selectedHostId == hid {
            selectedAgentId = nil
            agentStage = nil
            agentStageHostId = nil
            agentStageScopeKey = nil
        }
        coreWriteQueue.async { [weak self] in
            core.deleteAgent(hostId: hid, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticMedium()
        showToast(OrbitL10n.tr("Conversation deleted"))
    }

    public func detachAgent(_ agentId: String, hostId: String? = nil) {
        guard let core, let hid = hostId ?? selectedHostId else { return }
        coreWriteQueue.async { [weak self] in
            core.detachAgent(hostId: hid, agentId: agentId)
            Task { @MainActor [weak self] in
                self?.reloadHostDetail(hid)
                self?.refreshSidebar()
            }
        }
        hapticLight()
        showToast(OrbitL10n.tr("Detached as standalone session"))
    }

    public func resolveChildPermission(
        childHostId: String?,
        childAgentId: String,
        requestId: String,
        decision: String
    ) {
        let resolvedHost = (childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? childHostId!.trimmingCharacters(in: .whitespacesAndNewlines)
            : selectedHostId
        guard let hid = resolvedHost, let core else { return }
        resolvedChildDecisionsByRequestId[requestId] = decision
        hapticMedium()
        showToast(OrbitL10n.fmt("Sent decision: %@", OrbitFormatters.decisionLabel(decision)))
        coreWriteQueue.async { [weak self] in
            core.resolvePermission(
                hostId: hid,
                agentId: childAgentId,
                permissionRequestId: requestId,
                decision: decision
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reloadHostDetail(hid)
                self.timelineChangedSubject.send((hostId: hid, agentId: childAgentId))
                self.refreshGlobalPendingDecisions()
            }
        }
    }

    // MARK: - Git Repos Inspection (Non-Git Guard & Nested Repo Picker)

    public func gitReposInspection(for path: String) -> FfiGitReposInspection? {
        if let map = currentHostDetail?.gitReposByCwd {
            if let direct = map[path] { return direct }
            if let matched = map.first(where: { OrbitPathLogic.areCanonicalPathsEqual($0.key, path) }) {
                return matched.value
            }
        }
        guard let hid = selectedHostId, !path.isEmpty else { return nil }
        let cacheKey = "\(hid)::\(path)"
        if let cached = gitReposInspectionCache[cacheKey] {
            return cached
        }
        // Cache-only getter: avoid blocking @MainActor in synchronous UniFFI during view `body`.
        if let core, !inflightGitReposInspectionKeys.contains(cacheKey) {
            inflightGitReposInspectionKeys.insert(cacheKey)
            stageReadQueue.async { [weak self] in
                let result = core.gitReposInspection(hostId: hid, path: path)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.inflightGitReposInspectionKeys.remove(cacheKey)
                    if let result {
                        if self.gitReposInspectionCache.count >= 48 {
                            self.gitReposInspectionCache.removeAll(keepingCapacity: true)
                        }
                        if self.gitReposInspectionCache[cacheKey] != result {
                            self.gitReposInspectionCache[cacheKey] = result
                            self.objectWillChange.send()
                        }
                    }
                }
            }
        }
        return nil
    }

    public func requestGitReposInspection(for path: String) {
        guard let core, let hid = selectedHostId, !path.isEmpty, path != "~" else { return }
        let dirs = activeExtraDirs
        coreWriteQueue.async {
            core.requestGitReposInspection(hostId: hid, path: path, extraDirs: dirs)
        }
    }

    // MARK: - Subagents (Managed & Provider Native)

    public var activeManagedSubagentsWithHost: [(hostId: String, agent: FfiAgentCard)] {
        guard let hid = selectedHostId, let aid = selectedAgentId else { return [] }
        var sources: [(String, FfiHostDetail)] = []
        if let cur = currentHostDetail {
            sources.append((cur.host.hostId, cur))
        }
        for (childHostId, detail) in hostDetailsByHostId where childHostId != currentHostDetail?.host.hostId {
            sources.append((childHostId, detail))
        }
        var seen = Set<String>()
        var children: [(hostId: String, agent: FfiAgentCard)] = []
        for (childHostId, detail) in sources {
            for ag in detail.agents {
                guard (ag.parentHostId ?? childHostId) == hid,
                      ag.parentAgentId == aid,
                      ag.archivedAtRfc3339 == nil else { continue }
                let key = "\(childHostId)::\(ag.agentId)"
                if seen.insert(key).inserted {
                    children.append((hostId: childHostId, agent: ag))
                }
            }
        }
        return children
    }

    public var activeManagedSubagents: [FfiAgentCard] {
        activeManagedSubagentsWithHost.map(\.agent)
    }

    public var archivedManagedSubagentIds: Set<String> {
        var sources: [(String, FfiHostDetail)] = []
        if let cur = currentHostDetail {
            sources.append((cur.host.hostId, cur))
        }
        for (childHostId, detail) in hostDetailsByHostId where childHostId != currentHostDetail?.host.hostId {
            sources.append((childHostId, detail))
        }
        let selectedHid = selectedHostId
        var ids = Set<String>()
        for (sourceHostId, detail) in sources {
            for ag in detail.archivedAgents {
                ids.insert(ag.agentId)
            }
            for ag in detail.agents where ag.archivedAtRfc3339 != nil
                || isSubagentArchived(kind: "managed", id: ag.agentId, hostId: selectedHid)
                || (sourceHostId != selectedHid && isSubagentArchived(kind: "managed", id: ag.agentId, hostId: sourceHostId)) {
                ids.insert(ag.agentId)
            }
        }
        return ids
    }

    public func hostIdForManagedChild(_ childAgentId: String) -> String? {
        activeManagedSubagentsWithHost.first(where: { $0.agent.agentId == childAgentId })?.hostId ?? selectedHostId
    }

    public var activeProviderSubagents: [FfiProviderSubagentDescriptor] {
        guard let aid = selectedAgentId, let detail = currentHostDetail else { return [] }
        return detail.providerSubagents[aid] ?? []
    }

    public func subagentArchiveKey(kind: String, id: String, hostId: String? = nil) -> String {
        let hid = hostId ?? selectedHostId ?? "local"
        return "\(hid)::\(kind)::\(id)"
    }

    public func isSubagentArchived(kind: String, id: String, hostId: String? = nil) -> Bool {
        archivedSubagentKeys.contains(subagentArchiveKey(kind: kind, id: id, hostId: hostId))
    }

    public func archiveManagedSubagent(_ childAgentId: String) {
        let childHostId = hostIdForManagedChild(childAgentId)
        archiveSession(childAgentId, hostId: childHostId)
        let key = subagentArchiveKey(kind: "managed", id: childAgentId)
        archivedSubagentKeys.insert(key)
        UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
    }

    public func archiveNativeSubagent(_ subagentId: String) {
        let key = subagentArchiveKey(kind: "native", id: subagentId)
        archivedSubagentKeys.insert(key)
        UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
        hapticLight()
        showToast(OrbitL10n.tr("Archived subagent"))
    }

    public func archiveFinishedSubagents() {
        var count = 0
        let parentInFlight = isActiveAgentTurnBusy || activeAgent?.isSessionInFlight == true
        for child in activeManagedSubagents where !child.isSessionInFlight && !child.isAwaitingPermission {
            archiveManagedSubagent(child.agentId)
            count += 1
        }
        for native in activeProviderSubagents where !(parentInFlight && native.status == .running) {
            let key = subagentArchiveKey(kind: "native", id: native.subagentId)
            if !archivedSubagentKeys.contains(key) {
                archivedSubagentKeys.insert(key)
                count += 1
            }
        }
        UserDefaults.standard.set(Array(archivedSubagentKeys), forKey: Self.archivedSubagentsDefaultsKey)
        if count > 0 {
            hapticLight()
            showToast(OrbitL10n.fmt(
                count == 1 ? "Archived %d finished subagent" : "Archived %d finished subagents", count
            ))
        }
    }

    public var visibleManagedSubagents: [FfiAgentCard] {
        activeManagedSubagents.filter { !isSubagentArchived(kind: "managed", id: $0.agentId) }
    }

    public var visibleProviderSubagents: [FfiProviderSubagentDescriptor] {
        activeProviderSubagents.filter { !isSubagentArchived(kind: "native", id: $0.subagentId) }
    }

    public var activeVisibleSubagentCount: Int {
        visibleManagedSubagents.count + visibleProviderSubagents.count
    }

    public var activeRunningBackgroundTaskCount: Int {
        (agentStage?.insights.backgroundTasks ?? []).filter { $0.status == .running }.count
    }

    /// Multi-host armed Orbit conditional timer count for `(hostId, agentId)`, preferring live
    /// `hostDetail.conditionalTimers` (Desktop `selectArmedTimerCountForAgent` parity) while honoring
    /// optimistic local cancellations on the selected host.
    public func armedConditionalTimerCount(forHostId hostId: String?, agentId: String?) -> Int {
        guard let aid = agentId, !aid.isEmpty else { return 0 }
        let resolvedDetail = detail(forHostId: hostId)
        let hostTimers = (resolvedDetail?.conditionalTimers ?? []).map {
            OrbitStageTimerRecord(id: $0.timerId, agentId: $0.agentId, isArmed: $0.state == .armed)
        }
        let isSameHost = (hostId ?? selectedHostId) == selectedHostId
        let localTimers: [OrbitStageTimerRecord] = isSameHost
            ? conditionalTimers.map {
                OrbitStageTimerRecord(id: $0.timerId, agentId: $0.agentId, isArmed: $0.state == .armed)
            }
            : []
        return OrbitStageActivityWaveLogic.reconcileArmedConditionalTimerCount(
            hostDetailTimers: hostTimers,
            localStoreTimers: localTimers,
            hasHostDetail: resolvedDetail != nil,
            agentId: aid
        )
    }

    /// Multi-host active unpaused goal predicate (`.running` or `.verifying`), mirroring Desktop
    /// `selectActiveGoalForAgent` without leaking `selectedHostId`'s `goalRuns` onto remote hosts.
    public func hasActiveUnpausedGoal(forHostId hostId: String?, agentId: String?) -> Bool {
        guard let aid = agentId, !aid.isEmpty else { return false }
        let detailGoals = detail(forHostId: hostId)?.goalRuns ?? []
        let isSameHost = (hostId ?? selectedHostId) == selectedHostId
        guard let goal = OrbitGoalShelfModel.selectSessionGoalRun(
            hostDetailGoals: detailGoals,
            storeGoals: isSameHost ? goalRuns : [],
            agentId: aid
        ) else {
            return false
        }
        return goal.status == .running || goal.status == .verifying
    }

    /// Collects recursive managed descendants (up to depth 8 across all loaded hosts), dispatched
    /// workspace peers referenced by `insightsSubagents`, provider-native subagents, and unconsumed
    /// insight entries, returning active running/awaiting counts aligned with Desktop `resolveSessionSubagents`.
    public func summarizeActiveSubagents(
        forHostId hostId: String?,
        agentId: String?,
        parentAgent: FfiAgentCard?,
        insightsSubagents: [FfiSessionSubagentEntry]
    ) -> OrbitStageActiveSubagentSummary {
        guard let hid = hostId, !hid.isEmpty, let aid = agentId, !aid.isEmpty else {
            return OrbitStageActiveSubagentSummary(runningCount: 0, awaitingCount: 0, firstActive: nil)
        }

        var sources: [(String, FfiHostDetail)] = []
        if let cur = currentHostDetail {
            sources.append((cur.host.hostId, cur))
        }
        for (childHostId, hostDetail) in hostDetailsByHostId where childHostId != currentHostDetail?.host.hostId {
            sources.append((childHostId, hostDetail))
        }

        var allByComposite: [String: (hostId: String, agent: FfiAgentCard)] = [:]
        var allById: [String: (hostId: String, agent: FfiAgentCard)] = [:]
        var childrenByParent: [String: [(hostId: String, agent: FfiAgentCard)]] = [:]

        for (sourceHostId, hostDetail) in sources {
            for ag in hostDetail.agents {
                let entry = (hostId: sourceHostId, agent: ag)
                allByComposite["\(sourceHostId)::\(ag.agentId)"] = entry
                if allById[ag.agentId] == nil {
                    allById[ag.agentId] = entry
                }
                if let pId = ag.parentAgentId, !pId.isEmpty {
                    let pHost = (ag.parentHostId?.isEmpty == false ? ag.parentHostId : nil) ?? sourceHostId
                    childrenByParent["\(pHost)::\(pId)", default: []].append(entry)
                }
            }
        }

        let maxDepth = OrbitStageActivityWaveLogic.maxSubagentLineageDepth
        var visited: Set<String> = ["\(hid)::\(aid)"]
        var queue: [(hostId: String, agent: FfiAgentCard, depth: Int)] = []
        var managedRecords: [OrbitStageManagedSubagentRecord] = []
        var archivedManagedIds = Set<String>()
        // Seed archived child IDs across loaded hosts so historical `insights.subagents` rows for
        // archived threads are never resurrected as `running` while a sibling child is active.
        for (sourceHostId, hostDetail) in sources {
            for ag in hostDetail.archivedAgents {
                archivedManagedIds.insert(ag.agentId)
            }
            for ag in hostDetail.agents where ag.archivedAtRfc3339 != nil
                || isSubagentArchived(kind: "managed", id: ag.agentId, hostId: hid)
                || (sourceHostId != hid && isSubagentArchived(kind: "managed", id: ag.agentId, hostId: sourceHostId)) {
                archivedManagedIds.insert(ag.agentId)
            }
        }
        for sa in insightsSubagents {
            if let childId = sa.childAgentId, !childId.isEmpty {
                let saHost = (sa.hostId?.isEmpty == false ? sa.hostId : nil) ?? hid
                if isSubagentArchived(kind: "managed", id: childId, hostId: hid)
                    || (saHost != hid && isSubagentArchived(kind: "managed", id: childId, hostId: saHost)) {
                    archivedManagedIds.insert(childId)
                }
            }
        }

        func isManagedTerminalFailedOrCanceled(_ agent: FfiAgentCard) -> Bool {
            guard !agent.isForegroundRunning, !agent.isAwaitingPermission else { return false }
            let lower = agent.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower.hasPrefix("error")
                || lower.hasPrefix("launch failed")
                || lower.hasPrefix("failed")
                || lower.hasPrefix("closed")
                || lower.hasPrefix("stopped")
                || lower.hasPrefix("interrupted")
                || lower.hasPrefix("canceled")
                || lower.hasPrefix("cancelled")
        }

        func enqueue(node: (hostId: String, agent: FfiAgentCard), depth: Int) {
            guard depth <= maxDepth else { return }
            let composite = "\(node.hostId)::\(node.agent.agentId)"
            guard visited.insert(composite).inserted else { return }

            let archived = node.agent.archivedAtRfc3339 != nil
                || isSubagentArchived(kind: "managed", id: node.agent.agentId, hostId: hid)
                || (node.hostId != hid && isSubagentArchived(kind: "managed", id: node.agent.agentId, hostId: node.hostId))
            if archived {
                archivedManagedIds.insert(node.agent.agentId)
            } else {
                let isAwaiting = node.agent.isAwaitingPermission
                let isRunning = !isAwaiting && !isManagedTerminalFailedOrCanceled(node.agent) && node.agent.isSessionInFlight
                let title = node.agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
                managedRecords.append(
                    OrbitStageManagedSubagentRecord(
                        hostId: node.hostId,
                        agentId: node.agent.agentId,
                        title: title.isEmpty ? node.agent.providerLabel : title,
                        depth: depth,
                        isArchived: false,
                        isAwaitingPermission: isAwaiting,
                        isRunning: isRunning,
                        fallbackPrompt: node.agent.taskSummary
                    )
                )
            }
            queue.append((hostId: node.hostId, agent: node.agent, depth: depth))
        }

        for child in childrenByParent["\(hid)::\(aid)"] ?? [] {
            enqueue(node: child, depth: 1)
        }

        // Workspace peers lack `parentAgentId`; Rust insight entries identify them.
        for sa in insightsSubagents {
            guard let childId = sa.childAgentId, childId.hasPrefix("ag_") else { continue }
            let node: (hostId: String, agent: FfiAgentCard)? = {
                if let saHost = sa.hostId, !saHost.isEmpty,
                   let exact = allByComposite["\(saHost)::\(childId)"] {
                    return exact
                }
                return allById[childId]
            }()
            guard let node else { continue }
            let insightDepth = sa.depth > 0 ? min(Int(sa.depth), maxDepth) : 1
            enqueue(node: node, depth: insightDepth)
        }

        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            guard current.depth < maxDepth else { continue }
            for child in childrenByParent["\(current.hostId)::\(current.agent.agentId)"] ?? [] {
                enqueue(node: child, depth: current.depth + 1)
            }
        }

        let providerList = detail(forHostId: hid)?.providerSubagents[aid] ?? []
        let providerRecords = providerList.map { ps in
            OrbitStageProviderSubagentRecord(
                subagentId: ps.subagentId,
                title: ps.title,
                subtitle: ps.subtitle,
                isArchived: isSubagentArchived(kind: "native", id: ps.subagentId, hostId: hid),
                isRunning: ps.status == .running
            )
        }

        let insightRecords = insightsSubagents.map { sa in
            OrbitStageInsightSubagentRecord(
                id: sa.id,
                role: sa.role,
                childAgentId: sa.childAgentId,
                providerSubagentId: sa.providerSubagentId,
                isRunning: sa.status == .running,
                isCompleted: sa.status == .completed,
                isFailed: sa.status == .failed || sa.status == .denied
            )
        }

        let resolvedParent = parentAgent ?? allByComposite["\(hid)::\(aid)"]?.agent
        let parentSettled: Bool = {
            guard let p = resolvedParent else { return false }
            return !p.isForegroundRunning && !p.hasRunningSubagents && !p.isAwaitingPermission
        }()

        return OrbitStageActivityWaveLogic.summarizeActiveSubagents(
            managed: managedRecords,
            archivedManagedIds: archivedManagedIds,
            provider: providerRecords,
            insights: insightRecords,
            parentSettled: parentSettled
        )
    }

    /// Computes the Desktop-parity bottom-of-stream activity wave summary for either the main Stage
    /// or a scoped child conversation (`SubagentInspectorSheet`).
    public func stageActivityWaveState(
        forHostId hostId: String?,
        agentId: String?,
        parentAgent: FfiAgentCard?,
        insights: FfiSessionInsights?,
        isForegroundRunning: Bool
    ) -> (summary: OrbitStageActivitySummary, firstActiveSubagent: OrbitStageActiveSubagentTarget?)? {
        guard let hid = hostId, !hid.isEmpty, let aid = agentId, !aid.isEmpty else {
            return nil
        }
        // Allocation-free hot-path during active foreground streaming: non-blocking background items
        // are suppressed while streaming, and only non-archived managed descendants can await permission.
        if isForegroundRunning {
            let anyAwaiting = (currentHostDetail?.agents.contains { $0.isAwaitingPermission && $0.archivedAtRfc3339 == nil } == true)
                || hostDetailsByHostId.values.contains { detail in
                    detail.agents.contains { $0.isAwaitingPermission && $0.archivedAtRfc3339 == nil }
                }
            if !anyAwaiting {
                return nil
            }
        }
        let subagents = summarizeActiveSubagents(
            forHostId: hid,
            agentId: aid,
            parentAgent: parentAgent,
            insightsSubagents: insights?.subagents ?? []
        )
        if isForegroundRunning {
            let input = OrbitStageActivityInput(
                runningSubagentsCount: 0,
                awaitingSubagentsCount: subagents.awaitingCount,
                runningBackgroundTasks: [],
                armedTimersCount: 0,
                hasActiveGoal: false,
                isForegroundRunning: true
            )
            guard let summary = OrbitStageActivityWaveLogic.summarize(input) else {
                return nil
            }
            return (summary: summary, firstActiveSubagent: subagents.firstActive)
        }
        let runningTasks: [OrbitStageActivityBackgroundTask] = (insights?.backgroundTasks ?? []).compactMap { task in
            guard task.status == .running else { return nil }
            let mappedKind: OrbitStageActivityBackgroundTaskKind = {
                switch task.kind {
                case .shell: return .shell
                case .queued: return .queued
                case .wakeup: return OrbitStageActivityWaveLogic.mapFfiWakeupTaskKind(id: task.id)
                }
            }()
            return OrbitStageActivityBackgroundTask(
                id: task.id,
                kind: mappedKind,
                title: task.title,
                command: task.command
            )
        }
        let input = OrbitStageActivityInput(
            runningSubagentsCount: subagents.runningCount,
            awaitingSubagentsCount: subagents.awaitingCount,
            runningBackgroundTasks: runningTasks,
            armedTimersCount: armedConditionalTimerCount(forHostId: hid, agentId: aid),
            hasActiveGoal: hasActiveUnpausedGoal(forHostId: hid, agentId: aid),
            isForegroundRunning: isForegroundRunning
        )
        guard let summary = OrbitStageActivityWaveLogic.summarize(input) else {
            return nil
        }
        return (summary: summary, firstActiveSubagent: subagents.firstActive)
    }

    public func openProviderSubagentTimeline(parentAgentId: String, subagentId: String, hostId: String? = nil) {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty, let core else { return }
        openProviderTimelineByHost[hid] = ProviderTimelineKey(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
        coreWriteQueue.async { [weak self] in
            core.openProviderSubagentTimeline(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core, self.openProviderTimelineByHost[hid]?.subagentId == subagentId,
                      self.openProviderTimelineByHost[hid]?.parentAgentId == parentAgentId else { return }
                self.scheduleProviderSubagentEventsRefresh(parentAgentId: parentAgentId, subagentId: subagentId, hostId: hid)
            }
        }
    }

    public func providerSubagentEvents(
        parentAgentId: String, subagentId: String, hostId: String? = nil
    ) -> [FfiProviderSubagentEvent] {
        guard let hid = hostId ?? selectedHostId, !hid.isEmpty else { return [] }
        let key = ProviderTimelineKey(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
        return subagentTimelinesCache[key.storageKey] ?? []
    }

    private func touchProviderTimeline(_ key: ProviderTimelineKey) {
        providerTimelineRecency.removeAll { $0 == key }
        providerTimelineRecency.append(key)
    }

    public func scheduleProviderSubagentEventsRefresh(
        parentAgentId: String, subagentId: String, hostId: String? = nil
    ) {
        guard let core, let hid = hostId ?? selectedHostId, !hid.isEmpty else { return }
        let key = ProviderTimelineKey(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
        guard providerTimelineTasks[key] == nil else { return }
        let elapsed = ProcessInfo.processInfo.systemUptime - (providerTimelineReadAt[key] ?? -.infinity)
        let delay = max(0, 0.20 - elapsed)
        providerTimelineTasks[key] = Task { [weak self] in
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: OrbitNumericSafety.clampedNanoseconds(fromSeconds: delay)) } catch { return }
            }
            guard let self else { return }
            let events = await self.runOnCoreRpcQueue {
                core.providerSubagentTimeline(hostId: hid, parentAgentId: parentAgentId, subagentId: subagentId)
            }
            guard !Task.isCancelled else { return }
            self.providerTimelineTasks.removeValue(forKey: key)
            guard self.core === core else { return }
            self.providerTimelineReadAt[key] = ProcessInfo.processInfo.systemUptime
            self.touchProviderTimeline(key)
            var cache = self.subagentTimelinesCache
            if events.isEmpty { cache.removeValue(forKey: key.storageKey) }
            else { cache[key.storageKey] = events }
            if self.providerTimelineRecency.count > 24 {
                let old = self.providerTimelineRecency.removeFirst()
                self.providerTimelineReadAt.removeValue(forKey: old)
                cache.removeValue(forKey: old.storageKey)
            }
            if self.subagentTimelinesCache != cache { self.subagentTimelinesCache = cache }
            if self.dirtyProviderTimelines.remove(key) != nil {
                self.scheduleProviderSubagentEventsRefresh(
                    parentAgentId: parentAgentId, subagentId: subagentId, hostId: hid
                )
            }
        }
    }

    public func loadScopedAgentStage(
        hostId: String,
        agentId: String,
        subscribe: Bool
    ) async -> FfiAgentStage? {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAgent = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanAgent.isEmpty, let core else { return nil }
        return await Task.detached(priority: .userInitiated) {
            if subscribe {
                core.openAgentTimeline(hostId: cleanHost, agentId: cleanAgent)
            }
            return core.agentStage(hostId: cleanHost, agentId: cleanAgent)
        }.value
    }

    public func loadScopedProviderSubagentTurns(
        hostId: String,
        parentAgentId: String,
        subagentId: String,
        fallbackPrompt: String? = nil,
        subscribe: Bool
    ) async -> [FfiStageTurn] {
        let cleanHost = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanParent = parentAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSub = subagentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanHost.isEmpty, !cleanParent.isEmpty, !cleanSub.isEmpty, let core else { return [] }
        let normalizedPrompt = fallbackPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let promptArg = (normalizedPrompt?.isEmpty == false) ? normalizedPrompt : nil
        return await Task.detached(priority: .userInitiated) {
            if subscribe {
                core.openProviderSubagentTimeline(
                    hostId: cleanHost,
                    parentAgentId: cleanParent,
                    subagentId: cleanSub
                )
            }
            return core.providerSubagentTurns(
                hostId: cleanHost,
                parentAgentId: cleanParent,
                subagentId: cleanSub,
                fallbackPrompt: promptArg
            )
        }.value
    }

    // MARK: - Inspector & Sheet Openers (iPad 3rd Column + iPhone Sheets)

    public func openWorkspaceBoard(workspaceId: String, hostId: String? = nil) {
        let explicit = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicit?.isEmpty == false) ? explicit : selectedHostId
        fetchWorkspaceBoardAndEvents(workspaceId, hostId: resolvedHost)
        hapticLight()
        if canShowInlineDiffInspector && resolvedHost == selectedHostId && activeWorkspace?.workspaceId == workspaceId {
            padInspectorTab = .board
            syncSidePanelScopeOpenTab(.board, targetId: workspaceId)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.workspaceBoard(workspaceId: workspaceId, hostId: resolvedHost))
        }
    }

    public func openSessionOverview(focusSection: OrbitStageActivityPrimarySection? = nil) {
        hapticLight()
        overviewFocusSection = focusSection
        if let aid = selectedAgentId, let hid = selectedHostId, let core {
            coreReadQueue.async {
                core.listProviderSubagents(hostId: hid, parentAgentId: aid)
            }
        }
        if canShowInlineDiffInspector {
            padInspectorTab = .overview
            syncSidePanelScopeOpenTab(.overview)
            withAnimation(.easeOut(duration: 0.2)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.sessionOverview)
        }
    }

    public func openWorkspaceFiles(
        initialPath: String? = nil,
        line: Int? = nil,
        endLine: Int? = nil,
        hostId: String? = nil,
        rootCwd: String? = nil,
        forceFileViewer: Bool = false
    ) {
        let trimmedHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRoot = rootCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !forceFileViewer,
           line == nil,
           let p = initialPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !p.isEmpty,
           let mediaKind = OrbitNativeMediaKind.infer(fromPath: p) {
            let effectiveHost = (trimmedHost?.isEmpty == false ? trimmedHost : nil) ?? selectedHostId ?? ""
            let effectiveRoot = (trimmedRoot?.isEmpty == false ? trimmedRoot : nil) ?? activeCwd
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(p, rootCwd: effectiveRoot)
            if mediaKind == .image {
                hapticLight()
                let item = OrbitPromptImageGalleryItem(
                    index: 0,
                    path: resolved,
                    label: OrbitPathLogic.basename(resolved),
                    hostId: effectiveHost,
                    cwd: effectiveRoot
                )
                presentedDirectImageGallery = PromptImageGalleryPresentation(items: [item], initialIndex: 0)
                return
            } else if let rawStreamUrl = OrbitPromptImageCache.shared.resolvedMediaUrl(
                hostId: effectiveHost,
                cwd: effectiveRoot,
                path: resolved
            ) {
                let streamUrl = mediaKind == .video
                    ? OrbitPromptImageCache.loopbackMediaVariantUrl(
                        rawStreamUrl,
                        queryItems: [URLQueryItem(name: "stream", value: "preview")]
                    )
                    : rawStreamUrl
                hapticLight()
                presentedNativeMedia = OrbitNativeMediaPresentation(
                    kind: mediaKind,
                    hostId: effectiveHost,
                    cwd: effectiveRoot,
                    path: resolved,
                    title: OrbitPathLogic.basename(resolved),
                    streamUrl: streamUrl
                )
                return
            }
        }
        let previousHost = selectedHostId
        let previousCwd = OrbitPathLogic.normalizePath(activeCwd)
        if let targetHost = trimmedHost, !targetHost.isEmpty, targetHost != selectedHostId {
            switchSelectedHostAtomicallyForNavigation(
                targetHost,
                targetCwd: (trimmedRoot?.isEmpty == false) ? trimmedRoot : nil
            )
        }
        if let root = trimmedRoot, !root.isEmpty {
            updateActiveWorkspaceCwd(root)
        }
        let scopeChanged = selectedHostId != previousHost || OrbitPathLogic.normalizePath(activeCwd) != previousCwd
        let openExplorer = initialPath == nil && (scopeChanged || rootCwd != nil)
        if openExplorer {
            activeWorkspaceFilePath = nil
            activeWorkspaceFileLine = nil
            activeWorkspaceFileEndLine = nil
        } else {
            activeWorkspaceFileLine = line
            activeWorkspaceFileEndLine = endLine ?? line
        }
        refreshWorkspaceFiles()
        workspaceFileOpenNonce &+= 1
        if let p = initialPath, !p.isEmpty {
            let effectiveRoot = trimmedRoot.flatMap { $0.isEmpty ? nil : $0 } ?? activeCwd
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(p, rootCwd: effectiveRoot)
            activeWorkspaceFilePath = resolved
            loadWorkspaceFile(path: resolved, forceRefresh: true)
        }
        hapticLight()
        if canShowInlineDiffInspector {
            padInspectorTab = .files
            syncSidePanelScopeOpenTab(.files, targetId: activeWorkspaceFilePath)
            withAnimation(.easeOut(duration: 0.2)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.workspaceFiles(
                initialPath: openExplorer ? nil : activeWorkspaceFilePath,
                hostId: selectedHostId, rootCwd: activeCwd
            ))
        }
    }

    public func setGitReviewScope(_ scope: OrbitGitReviewScope) {
        gitReviewScope = scope
        let nextStaged = (scope == .staged)
        if gitStagedMode != nextStaged {
            gitStagedMode = nextStaged
        }
        refreshGitReview()
        hapticLight()
    }

    func reassertSheetScope(hostId: String?, rootCwd: String?) {
        if let hostId, !hostId.isEmpty, selectedHostId != hostId {
            switchSelectedHostAtomicallyForNavigation(hostId, targetCwd: rootCwd)
        }
        if let rootCwd, !rootCwd.isEmpty, !OrbitPathLogic.areCanonicalPathsEqual(activeCwd, rootCwd) {
            updateActiveWorkspaceCwd(rootCwd)
        }
    }

    public func presentSheetSafely(_ destination: OrbitSheetDestination) {
        let next = OrbitModalQueueLogic.enqueue(
            destination, into: pendingSheetDestinations, currentlyPresented: nil, isDismissing: false
        )
        if next.count != pendingSheetDestinations.count { pendingSheetDestinations = next }
    }

    func takePendingSheetDestinations() -> [OrbitSheetDestination] {
        let destinations = pendingSheetDestinations
        if !destinations.isEmpty { pendingSheetDestinations = [] }
        return destinations
    }

    public func openSideQuestion(prefillAndSubmit question: String? = nil) {
        hapticLight()
        if canShowInlineDiffInspector {
            padInspectorTab = .sideQuestion
            syncSidePanelScopeOpenTab(.sideQuestion)
            withAnimation(.easeOut(duration: 0.2)) {
                isPadDiffInspectorVisible = true
            }
        } else {
            presentSheetSafely(.sideQuestion)
        }
        if let q = question?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            submitSideQuestion(q)
        }
    }

    // MARK: - Workspace File Viewer & Quote

    public func loadWorkspaceFile(path: String, forceRefresh: Bool = false) {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let cwd = activeCwd
        let cacheKey = "\(hid)::\(cwd)::\(path)"
        activeWorkspaceFilePath = path
        if !forceRefresh, workspaceFileCache[cacheKey] != nil {
            workspaceFileError = nil
            return
        }
        workspaceFileLoadingPath = path
        workspaceFileError = nil
        Task { @MainActor [weak self] in
            do {
                let file: FfiWorkspaceFile = try await Task.detached(priority: .userInitiated) {
                    try coreRef.readWorkspaceFile(hostId: hid, cwd: cwd, path: path)
                }.value
                guard let self else { return }
                if self.workspaceFileCache.count >= 30,
                   !self.workspaceFileCacheOrder.isEmpty {
                    let evicted = self.workspaceFileCacheOrder.removeFirst()
                    if evicted != cacheKey {
                        self.workspaceFileCache.removeValue(forKey: evicted)
                    }
                }
                self.workspaceFileCacheOrder.removeAll(where: { $0 == cacheKey })
                self.workspaceFileCacheOrder.append(cacheKey)
                self.workspaceFileCache[cacheKey] = file
                if self.workspaceFileLoadingPath == path {
                    self.workspaceFileLoadingPath = nil
                }
            } catch {
                guard let self else { return }
                if self.workspaceFileLoadingPath == path {
                    self.workspaceFileLoadingPath = nil
                }
                if case let FfiOrbitError.Core(detail) = error {
                    self.workspaceFileError = detail
                } else {
                    self.workspaceFileError = OrbitErrorFormatter.humanize(error)
                }
            }
        }
    }

    public func cachedWorkspaceFile(path: String) -> FfiWorkspaceFile? {
        guard let hid = selectedHostId else { return nil }
        return workspaceFileCache["\(hid)::\(activeCwd)::\(path)"]
    }

    public func quoteFileLine(path: String, lineNumber: UInt32, content: String) {
        let snippetId = "\(path):\(lineNumber):\(content.hashValue)"
        guard !quotedDiffSnippets.contains(where: { $0.id == snippetId }) else {
            showToast(OrbitL10n.tr("Line already quoted"))
            return
        }
        let snippet = QuotedDiffSnippet(
            id: snippetId,
            path: path,
            lineNumber: lineNumber,
            kind: .context,
            content: content
        )
        quotedDiffSnippets.append(snippet)
        hapticLight()
        showToast(OrbitL10n.fmt("Quoted %@", snippet.chipLabel))
    }

    public func attachWorkspaceFileToComposer(_ path: String) {
        let item = ComposerContextItem.file(path: path)
        if !attachedContexts.contains(item) {
            attachedContexts.append(item)
        }
        hapticLight()
        showToast(OrbitL10n.fmt("Attached @%@", OrbitFormatters.shortPath(path)))
    }

    // MARK: - Checkpoint Rewind

    public func rewindAgent(toBeforeSeq seq: UInt64, restoreFiles: Bool) {
        guard let hid = selectedHostId, let aid = selectedAgentId, let coreRef = core else { return }
        hapticMedium()
        showToast(restoreFiles ? OrbitL10n.tr("Rewinding conversation & files…") : OrbitL10n.tr("Rewinding conversation…"))
        Task { @MainActor [weak self] in
            do {
                let result: FfiRewindAgentResult = try await Task.detached(priority: .userInitiated) {
                    try coreRef.rewindAgent(
                        hostId: hid,
                        agentId: aid,
                        toBeforeSeq: seq,
                        restoreFiles: restoreFiles
                    )
                }.value
                guard let self else { return }
                if let prompt = result.restoredPrompt, !prompt.isEmpty, self.composerText.isEmpty {
                    self.composerText = prompt
                }
                self.reloadHostDetail(hid)
                self.reloadAgentStage(hostId: hid, agentId: aid)
                self.refreshGitReview()
                self.hapticSuccess()
                let msg = result.restoredFiles > 0
                    ? "Rewound (\(result.restoredFiles) files restored)"
                    : (result.notice ?? "Rewound conversation")
                self.showToast(msg)
            } catch {
                guard let self else { return }
                if case let FfiOrbitError.Core(detail) = error {
                    self.lastError = detail
                } else {
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
                self.hapticWarning()
            }
        }
    }

    // MARK: - Side Question (/btw) Streaming

    public var activeSideQuestionScopeKey: String {
        let hid = selectedHostId ?? "none"
        let scope = selectedAgentId ?? "draft::\(activeCwd)"
        return "\(hid)::\(scope)"
    }

    public var activeSideQuestions: [SideQuestionEntry] {
        sideQuestionsByScope[activeSideQuestionScopeKey] ?? []
    }

    public func sideQuestionDraft(for scopeKey: String) -> String {
        sideQuestionDraftsByScope[scopeKey] ?? ""
    }

    public func setSideQuestionDraft(_ text: String, for scopeKey: String) {
        sideQuestionDraftsByScope[scopeKey] = text
    }

    public func submitSideQuestion(_ rawQuestion: String) {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        let entry = SideQuestionEntry(question: question, isStreaming: true)
        var list = sideQuestionsByScope[scopeKey] ?? []
        list.append(entry)
        sideQuestionsByScope[scopeKey] = list
        sideQuestionDraftsByScope[scopeKey] = ""

        let listener = WeakSideQuestionListenerBridge(owner: self, scopeKey: scopeKey, entryId: entry.id)
        activeSideQuestionListeners[entry.id] = listener

        let req = FfiAskSideQuestionRequest(
            hostId: hid,
            agentId: selectedAgentId,
            cwd: activeCwd,
            provider: selectedProvider,
            acpAgentId: activeAgent?.acpAgentId,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: activeAgent?.fastMode ?? fastModeEnabled,
            question: question,
            contextSummary: "",
            forceFreshFork: false,
            entryId: entry.id
        )
        hapticLight()

        Task { @MainActor [weak self] in
            do {
                let reqId: String = try await Task.detached(priority: .userInitiated) {
                    try coreRef.askSideQuestion(req: req, listener: listener)
                }.value
                guard let self else { return }
                if self.cancelledSideQuestionEntryIds.remove(entry.id) != nil {
                    if !reqId.isEmpty {
                        Task.detached(priority: .userInitiated) {
                            _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                        }
                    }
                    return
                }
                if var items = self.sideQuestionsByScope[scopeKey],
                   let idx = items.firstIndex(where: { $0.id == entry.id }) {
                    items[idx].requestId = reqId
                    if items[idx].isStreaming { self.activeSideQuestionRequestIds.insert(reqId) }
                    self.sideQuestionsByScope[scopeKey] = items
                }
            } catch {
                guard let self else { return }
                let detail: String
                if case let FfiOrbitError.Core(msg) = error {
                    detail = msg
                } else {
                    detail = OrbitErrorFormatter.humanize(error)
                }
                if var items = self.sideQuestionsByScope[scopeKey],
                   let idx = items.firstIndex(where: { $0.id == entry.id }) {
                    items[idx].isStreaming = false
                    items[idx].error = detail
                    self.sideQuestionsByScope[scopeKey] = items
                }
                self.activeSideQuestionListeners.removeValue(forKey: entry.id)
            }
        }
    }

    static func wireProviderSlug(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity: return "antigravity"
        case .codex: return "codex"
        case .claudeCode: return "claude_code"
        case .openCode: return "opencode"
        case .geminiCli: return "gemini_cli"
        case .cursorAgent: return "cursor_agent"
        case .copilot: return "copilot"
        case .goose: return "goose"
        case .pi: return "pi"
        case .kimi: return "kimi"
        case .cline: return "cline"
        case .mistralVibe: return "mistral_vibe"
        case .augment: return "augment"
        case .acp: return "acp"
        }
    }

    private static func wireEffortSlug(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off: return "off"
        case .low: return "low"
        case .medium: return "medium"
        case .high: return "high"
        case .xhigh: return "xhigh"
        case .max: return "max"
        case .ultra: return "ultra"
        }
    }

    public func hydrateAndWarmSideQuestion() {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        let hydrationToken = UUID()
        sideQuestionHydrationTokens[scopeKey] = hydrationToken
        let aid = selectedAgentId
        let cwd = activeCwd
        let providerSlug = Self.wireProviderSlug(selectedProvider)
        let acpAgentId = activeAgent?.acpAgentId
        let model = selectedModel
        let effortSlug = selectedEffort.map(Self.wireEffortSlug)
        let fastMode = activeAgent?.fastMode ?? fastModeEnabled

        Task { @MainActor [weak self] in
            let entries: [SideQuestionEntry]? = await Task.detached(priority: .utility) {
                guard let raw = try? coreRef.getSideQuestionThreadJson(hostId: hid, agentId: aid, cwd: cwd),
                      let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rawEntries = obj["entries"] as? [[String: Any]] else { return nil }
                var parsed: [SideQuestionEntry] = []
                for item in rawEntries {
                    guard let entryId = item["entry_id"] as? String,
                          let question = item["question"] as? String else { continue }
                    let answer = item["answer"] as? String ?? ""
                    let status = item["status"] as? String ?? "done"
                    let err = item["error"] as? String
                    let strat = item["strategy"] as? String
                    let createdMs = (item["created_at_ms"] as? NSNumber)?.doubleValue ?? 0
                    let createdAt = createdMs > 0 ? Date(timeIntervalSince1970: createdMs / 1000.0) : Date()
                    var steps: [SideQuestionStepItem] = []
                    if let rawSteps = item["steps"] as? [[String: Any]] {
                        for st in rawSteps {
                            if let sid = st["step_id"] as? String, let lbl = st["label"] as? String {
                                steps.append(SideQuestionStepItem(
                                    id: sid,
                                    label: lbl,
                                    status: st["status"] as? String ?? "completed"
                                ))
                            }
                        }
                    }
                    var blocks: [String] = []
                    if let rawBlocks = item["write_blocks"] as? [[String: Any]] {
                        for wb in rawBlocks {
                            if let tn = wb["tool_name"] as? String, let r = wb["reason"] as? String {
                                blocks.append("\(tn): \(r)")
                            }
                        }
                    }
                    parsed.append(SideQuestionEntry(
                        id: entryId,
                        requestId: "",
                        question: question,
                        answer: answer,
                        error: err,
                        isStreaming: status == "streaming",
                        isCancelled: status == "cancelled",
                        steps: steps,
                        writeBlocks: blocks,
                        strategy: strat,
                        createdAt: createdAt,
                        blocks: (item["blocks"] as? [[String: Any]])?.compactMap(OrbitSideQuestionPayload.decodeBlock)
                    ))
                }
                return parsed
            }.value
            guard let self, self.core === coreRef,
                  self.sideQuestionHydrationTokens[scopeKey] == hydrationToken else { return }
            self.sideQuestionHydrationTokens.removeValue(forKey: scopeKey)
            if let parsed = entries {
                let local = self.sideQuestionsByScope[scopeKey] ?? []
                let localById = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                let parsedIds = Set(parsed.map(\.id))
                let merged = parsed.map { entry in
                    if let current = localById[entry.id], current.isStreaming || current.createdAt > entry.createdAt {
                        return current
                    }
                    return entry
                } + local.filter { !parsedIds.contains($0.id) }
                if local != merged { self.sideQuestionsByScope[scopeKey] = merged }
            }

            var warmBody: [String: Any] = [
                "host_id": hid,
                "cwd": cwd,
                "provider": providerSlug,
                "fast_mode": fastMode,
            ]
            if let aid { warmBody["agent_id"] = aid }
            if let acpAgentId { warmBody["acp_agent_id"] = acpAgentId }
            if let model { warmBody["model"] = model }
            if let effortSlug { warmBody["effort"] = effortSlug }
            if let payload = try? JSONSerialization.data(withJSONObject: warmBody),
               let json = String(data: payload, encoding: .utf8) {
                _ = try? await Task.detached(priority: .utility) {
                    try coreRef.warmSideSessionJson(reqJson: json)
                }.value
            }
        }
    }

    public func cancelSideQuestion() {
        guard let hid = selectedHostId, let coreRef = core else { return }
        let scopeKey = activeSideQuestionScopeKey
        guard var items = sideQuestionsByScope[scopeKey] else { return }
        var toCancel: [String] = []
        for idx in items.indices where items[idx].isStreaming {
            items[idx].isStreaming = false
            items[idx].isCancelled = true
            let reqId = items[idx].requestId
            if !reqId.isEmpty {
                toCancel.append(reqId)
                activeSideQuestionRequestIds.remove(reqId)
            } else {
                cancelledSideQuestionEntryIds.insert(items[idx].id)
            }
            activeSideQuestionListeners.removeValue(forKey: items[idx].id)
        }
        sideQuestionsByScope[scopeKey] = items
        hapticLight()
        for reqId in toCancel {
            Task.detached(priority: .userInitiated) {
                _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
            }
        }
    }

    public func promoteSideQuestionToSession(worktree: Bool = false) {
        guard !isPromotingSideQuestion, let hid = selectedHostId, let coreRef = core else { return }
        isPromotingSideQuestion = true
        let aid = selectedAgentId
        let cwd = activeCwd
        var payload: [String: Any] = [
            "host_id": hid,
            "cwd": cwd,
            "target": worktree ? ["kind": "new_worktree"] : ["kind": "same_directory"],
        ]
        if let aid { payload["agent_id"] = aid }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            isPromotingSideQuestion = false
            return
        }
        hapticMedium()
        Task { @MainActor [weak self] in
            defer { self?.isPromotingSideQuestion = false }
            do {
                let resultJson: String = try await Task.detached(priority: .userInitiated) {
                    try coreRef.promoteSideQuestionToSessionJson(reqJson: json)
                }.value
                guard let self else { return }
                if let rData = resultJson.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: rData) as? [String: Any],
                   let agentObj = obj["agent"] as? [String: Any],
                   let newAgentId = agentObj["agent_id"] as? String {
                    self.activeSheet = nil
                    self.reloadHostDetail(hid)
                    self.selectAgent(hostId: hid, agentId: newAgentId)
                    self.showToast(worktree ? OrbitL10n.tr("Promoted in new Git worktree") : OrbitL10n.tr("Promoted to session"))
                }
            } catch {
                guard let self else { return }
                self.showToast(OrbitErrorFormatter.humanize(error), isWarning: true)
            }
        }
    }

    public func sideQuestions(hostId: String, agentId: String) -> [SideQuestionEntry] {
        sideQuestionState.sideQuestions(hostId: hostId, agentId: agentId)
    }

    fileprivate func handleSideQuestionEvent(scopeKey: String, entryId: String, event: OrbitSideQuestionPayload) {
        if case let .delta(requestId, text) = event {
            sideQuestionState.appendDelta(scope: scopeKey, entryId: entryId, requestId: requestId, text: text)
            return
        }
        guard var items = sideQuestionsByScope[scopeKey],
              let idx = items.firstIndex(where: { $0.id == entryId }) else { return }
        let previous = items[idx]
        switch event {
        case .delta:
            return
        case let .rich(requestId, content):
            guard previous.isStreaming, !previous.isCancelled,
                  previous.requestId.isEmpty || previous.requestId == requestId else { return }
            switch content {
            case let .strategy(strategy): items[idx].strategy = strategy
            case let .step(step):
                if let existing = items[idx].steps.firstIndex(where: { $0.id == step.id }) {
                    items[idx].steps[existing] = step
                } else {
                    items[idx].steps.append(step)
                }
            case let .writeBlocked(text):
                if !items[idx].writeBlocks.contains(text) { items[idx].writeBlocks.append(text) }
            case let .blocks(blocks): items[idx].blocks = blocks
            case .ignored: return
            }
        case let .done(requestId, fullText, error, cancelled, blocks):
            guard previous.requestId.isEmpty || previous.requestId == requestId else { return }
            if !fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                items[idx].answer = fullText
                items[idx].blocks = blocks
            }
            items[idx].isCancelled = cancelled || previous.isCancelled
            items[idx].error = items[idx].isCancelled ? nil : error
            items[idx].isStreaming = false
            cancelledSideQuestionEntryIds.remove(entryId)
            activeSideQuestionListeners.removeValue(forKey: entryId)
            activeSideQuestionRequestIds.remove(requestId)
        }
        if items[idx] != previous { sideQuestionsByScope[scopeKey] = items }
    }

    public func clearSideQuestions() {
        let key = activeSideQuestionScopeKey
        let hid = selectedHostId
        let aid = selectedAgentId
        let cwd = activeCwd
        let coreRef = core
        sideQuestionHydrationTokens.removeValue(forKey: key)
        if let existing = sideQuestionsByScope.removeValue(forKey: key) {
            for entry in existing {
                activeSideQuestionListeners.removeValue(forKey: entry.id)
                if !entry.requestId.isEmpty {
                    activeSideQuestionRequestIds.remove(entry.requestId)
                    if let hid, let coreRef, entry.isStreaming {
                        let reqId = entry.requestId
                        Task.detached(priority: .utility) {
                            _ = try? coreRef.cancelSideQuestion(hostId: hid, requestId: reqId)
                        }
                    }
                }
            }
        }
        if let hid, let coreRef {
            Task.detached(priority: .utility) {
                _ = try? coreRef.resetSideQuestionThread(hostId: hid, agentId: aid, cwd: cwd, clearHistory: true)
            }
        }
        hapticLight()
    }

    public func promoteSideQuestionToComposer(_ entry: SideQuestionEntry) {
        let excerpt = entry.answer.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = entry.question.trimmingCharacters(in: .whitespacesAndNewlines)
        if !excerpt.isEmpty {
            quoteAssistantReply(turnKey: "btw-\(entry.id)", text: "Q: \(prefix)\n\n\(excerpt)")
        } else if !prefix.isEmpty {
            composerText = composerText.isEmpty ? prefix : "\(composerText)\n\(prefix)"
        }
        activeSheet = nil
        requestComposerFocus()
    }

    // MARK: - Fleet Daemon Version & One-Click Over-the-Wire Update

    public var appShortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.15.47"
    }

    public func isHostProtocolBehind(_ host: FfiHostCard) -> Bool {
        guard OrbitFormatters.isHostOnline(host.connectionState),
              let daemonProto = host.daemonProtocolVersion else {
            return false
        }
        return daemonProto < host.clientProtocolVersion
    }

    public func isHostDaemonOutdated(_ host: FfiHostCard) -> Bool {
        guard OrbitFormatters.isHostOnline(host.connectionState),
              let daemonSemver = OrbitFormatters.normalizeSemver(host.daemonVersion),
              let appSemver = OrbitFormatters.normalizeSemver(appShortVersion) else {
            return false
        }
        return OrbitFormatters.compareSemver(daemonSemver, appSemver) < 0
    }

    public func isVersionMismatchDismissed(for host: FfiHostCard) -> Bool {
        let key = OrbitAgentLogic.dismissedVersionKey(hostId: host.hostId, daemonVersion: host.daemonVersion)
        return dismissedVersionMismatchHosts.contains(key)
    }

    public var outdatedOnlineHosts: [FfiHostCard] {
        hosts.filter { isHostDaemonOutdated($0) || isHostProtocolBehind($0) }
    }

    public var bannerOutdatedOnlineHosts: [FfiHostCard] {
        outdatedOnlineHosts.filter { !isVersionMismatchDismissed(for: $0) }
    }

    public func dismissVersionMismatch(for hostId: String) {
        let daemonVersion = hosts.first(where: { $0.hostId == hostId })?.daemonVersion
        let key = OrbitAgentLogic.dismissedVersionKey(hostId: hostId, daemonVersion: daemonVersion)
        dismissedVersionMismatchHosts.insert(key)
        hapticLight()
    }

    public func upgradeHostDaemon(_ hostId: String, targetVersion: String? = nil) {
        guard let coreRef = core else { return }
        if hostUpgradeStates[hostId]?.isUpgrading == true { return }
        hostUpgradeStates[hostId] = HostDaemonUpgradeState(
            isUpgrading: true,
            statusMessage: "Upgrading daemon…",
            error: nil
        )
        hapticMedium()
        Task { @MainActor [weak self] in
            do {
                let message: String = try await Task.detached(priority: .userInitiated) {
                    try coreRef.upgradeHostDaemonOverWire(hostId: hostId, targetVersion: targetVersion)
                }.value
                guard let self else { return }
                self.hostUpgradeStates[hostId] = HostDaemonUpgradeState(
                    isUpgrading: false,
                    statusMessage: message.isEmpty ? "Upgrade triggered" : message,
                    error: nil
                )
                self.hapticSuccess()
                self.showToast(OrbitL10n.tr("Daemon upgrade sent"))
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                self.reconnectHost(hostId)
            } catch {
                guard let self else { return }
                let detail: String
                if case let FfiOrbitError.Core(msg) = error {
                    detail = msg
                } else {
                    detail = OrbitErrorFormatter.humanize(error)
                }
                self.hostUpgradeStates[hostId] = HostDaemonUpgradeState(
                    isUpgrading: false,
                    statusMessage: nil,
                    error: detail
                )
                self.hapticWarning()
            }
        }
    }

    public func upgradeAllOutdatedHosts() {
        for host in outdatedOnlineHosts {
            upgradeHostDaemon(host.hostId)
        }
    }

    // MARK: - Project Reordering

    public func moveProject(
        sortOrderKey: String, offset: Int, within projects: [FfiSidebarProjectGroup], hostId: String? = nil
    ) {
        guard let owner = projects.first(where: { $0.sortOrderKey == sortOrderKey })?.hostId,
              hostId == nil || hostId == owner else { return }
        let keys = projects.filter { $0.hostId == owner }.map(\.sortOrderKey)
        guard let index = keys.firstIndex(of: sortOrderKey) else { return }
        moveProject(offset: offset, hostProjectSortOrderKeys: keys, hostProjectIndex: index)
    }

    func moveProject(offset: Int, hostProjectSortOrderKeys keys: [String], hostProjectIndex index: Int) {
        guard keys.indices.contains(index) else { return }
        let movedKey = keys[index]
        let effectiveKeys: [String]
        if projectReorderRollback != nil {
            let hostKeys = Set(keys)
            let ordered = projectOrder.filter(hostKeys.contains)
            let orderedKeys = Set(ordered)
            effectiveKeys = ordered + keys.filter { !orderedKeys.contains($0) }
        } else {
            effectiveKeys = keys
        }
        guard let index = effectiveKeys.firstIndex(of: movedKey) else { return }
        let (targetIndex, overflow) = index.addingReportingOverflow(offset)
        guard !overflow, effectiveKeys.indices.contains(targetIndex), offset != 0 else { return }
        let updatedOrder = OrbitAgentLogic.reorderProjectKeys(
            existingOrder: projectOrder,
            targetHostProjectKeys: effectiveKeys,
            movedFromIndex: index,
            movedToOffset: offset > 0 ? targetIndex + 1 : targetIndex
        )

        if projectReorderRollback == nil {
            projectReorderRollback = (projectOrder, sidebarProjectSort)
        }
        projectReorderGeneration &+= 1
        let generation = projectReorderGeneration
        projectOrder = updatedOrder
        if sidebarProjectSort != .manual { sidebarProjectSort = .manual }
        hapticLight()
        guard let core else {
            projectReorderRollback = nil
            refreshSidebar()
            return
        }

        coreWriteQueue.async { [weak self] in
            let result = Result { try core.reorderProjects(orderedKeys: updatedOrder) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                // Serial writes can commit while a newer optimistic reorder is visible.
                if case .success(let committed) = result {
                    self.projectReorderRollback = (committed, .manual)
                }
                guard self.projectReorderGeneration == generation else { return }
                let rollback = self.projectReorderRollback
                self.projectReorderRollback = nil
                switch result {
                case .success(let committed):
                    if self.projectOrder != committed { self.projectOrder = committed }
                case .failure(let error):
                    if let rollback {
                        self.projectOrder = rollback.order
                        if self.sidebarProjectSort == .manual, rollback.sort != .manual {
                            self.sidebarProjectSort = rollback.sort
                        }
                    }
                    self.lastError = OrbitErrorFormatter.humanize(error)
                }
                self.refreshSidebar()
            }
        }
    }

    // MARK: - Automations (Cron Schedules & Heartbeats)

    public func createSchedule(
        name: String,
        cronExpr: String,
        prompt: String,
        cwd: String,
        provider: FfiProviderKind,
        mode: FfiSessionMode,
        worktree: Bool,
        archiveOnFinish: Bool
    ) {
        guard let hid = selectedHostId else { return }
        let req = FfiCreateScheduleRequest(
            hostId: hid,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            cronExpr: cronExpr.trimmingCharacters(in: .whitespacesAndNewlines),
            timezone: TimeZone.current.identifier,
            prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            cwd: cwd,
            workspaceId: activeWorkspace?.workspaceId,
            provider: provider,
            acpAgentId: nil,
            model: selectedModel,
            effort: selectedEffort,
            fastMode: false,
            mode: mode,
            worktree: worktree,
            archiveOnFinish: archiveOnFinish,
            maxRuns: nil
        )
        core?.createSchedule(req: req)
        hapticSuccess()
        showToast(OrbitL10n.tr("Created automation"))
    }

    public func pauseSchedule(_ scheduleId: String) {
        guard let hid = selectedHostId else { return }
        core?.pauseSchedule(hostId: hid, scheduleId: scheduleId)
        hapticLight()
    }

    public func resumeSchedule(_ scheduleId: String) {
        guard let hid = selectedHostId else { return }
        core?.resumeSchedule(hostId: hid, scheduleId: scheduleId)
        hapticLight()
    }

    public func runScheduleOnce(_ scheduleId: String) {
        guard let hid = selectedHostId else { return }
        core?.runScheduleOnce(hostId: hid, scheduleId: scheduleId)
        hapticLight()
        showToast(OrbitL10n.tr("Triggered automation run"))
    }

    public func deleteSchedule(_ scheduleId: String) {
        guard let hid = selectedHostId else { return }
        core?.deleteSchedule(hostId: hid, scheduleId: scheduleId)
        hapticMedium()
        showToast(OrbitL10n.tr("Deleted automation"))
    }

    public func fetchScheduleRunsConfirmed(
        hostId: String? = nil, scheduleId: String, limit: UInt32? = 20
    ) async -> OrbitScopedRpcOutcome<[FfiScheduleRunRecord]> {
        await runScopedCoreRpc(hostId: hostId) { core, hid in
            try core.fetchScheduleRunsConfirmed(hostId: hid, scheduleId: scheduleId, limit: limit)
        }
    }

    public func fetchScheduleRuns(_ scheduleId: String) {
        guard let hid = selectedHostId else { return }
        core?.fetchScheduleRuns(hostId: hid, scheduleId: scheduleId, limit: 20)
        if let runs = core?.scheduleRuns(hostId: hid, scheduleId: scheduleId) {
            scheduleRunsCache[scheduleId] = runs
        }
    }

    public func scheduleRuns(for scheduleId: String) -> [FfiScheduleRunRecord] {
        if let hid = selectedHostId, let live = core?.scheduleRuns(hostId: hid, scheduleId: scheduleId), !live.isEmpty {
            return live
        }
        return scheduleRunsCache[scheduleId] ?? []
    }

    // MARK: - Stop Background Task (Desktop Parity)

    public func stopBackgroundTask(_ task: FfiSessionBackgroundTask) {
        guard let core, let hid = selectedHostId, let aid = selectedAgentId else { return }
        coreWriteQueue.async {
            core.interruptAgent(hostId: hid, agentId: aid)
        }
        hapticMedium()
        showToast(OrbitL10n.fmt("Interrupting %@…", task.title))
    }

    // MARK: - End-to-End Encrypted Cloud Sync (Orbit Cloud Sync Worker + D1)

    public func refreshCloudSyncStatus() {
        guard let core else { return }
        coreReadQueue.async { [weak self] in
            let status = core.cloudSyncStatus()
            Task { @MainActor [weak self] in
                self?.cloudSyncStatus = status
            }
        }
    }

    public func generateCloudSyncPassphrase() -> String {
        core?.cloudSyncGeneratePassphrase() ?? ""
    }

    public func setCloudServerUrl(_ serverUrl: String?) {
        let trimmed = serverUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false) ? trimmed : nil
        mutateCloudStatus { try $0.cloudSyncSetServerUrl(serverUrl: effective) }
    }

    public func startCloudLogin(provider: FfiCloudAuthProvider, serverUrlOverride: String? = nil) {
        guard let core = self.core else { return }
        cloudDeviceFlowTask?.cancel()
        cloudSyncBusy = true
        cloudSyncError = nil
        let cleanUrl = serverUrlOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUrl = (cleanUrl?.isEmpty == false) ? cleanUrl : nil
        let providerLabel = provider == .google ? "Google" : "GitHub"

        cloudDeviceFlowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let started: FfiCloudAuthFlowStart = try await Task.detached(priority: .userInitiated) {
                    try core.cloudSyncStartAuthFlow(provider: provider, serverUrlOverride: effectiveUrl)
                }.value
                guard !Task.isCancelled else { return }
                self.cloudSyncBusy = false
                self.cloudSyncAuthFlow = started
                self.cloudSyncError = nil

                if let url = URL(string: started.authorizeUrl) {
                    // OAuth sign-in intentionally opens in the system browser.
                    _ = await UIApplication.shared.open(url)
                }

                var intervalSecs = max(UInt64(2), started.intervalSecs)
                let deadline = Date().addingTimeInterval(TimeInterval(started.expiresInSecs))

                while !Task.isCancelled && Date() < deadline {
                    try? await Task.sleep(nanoseconds: intervalSecs * 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    let polled: FfiCloudSyncDevicePoll = try await Task.detached(priority: .userInitiated) {
                        try core.cloudSyncPollAuthFlow(
                            flowId: started.flowId,
                            pollSecret: started.pollSecret,
                            serverUrlOverride: effectiveUrl
                        )
                    }.value
                    guard !Task.isCancelled else { return }
                    switch polled.status {
                    case .pending:
                        continue
                    case .slowDown:
                        intervalSecs = max(intervalSecs + 2, polled.intervalSecs ?? 5)
                    case .authorized:
                        let nextStatus = polled.syncStatus ?? core.cloudSyncStatus()
                        self.cloudSyncAuthFlow = nil
                        self.cloudSyncStatus = nextStatus
                        self.cloudSyncError = nil
                        self.hapticSuccess()
                        if let login = nextStatus.accountLogin {
                            self.showToast(OrbitL10n.fmt("Signed in with %@ as %@", providerLabel, login))
                        } else {
                            self.showToast(OrbitL10n.fmt("Signed in with %@", providerLabel))
                        }
                        if nextStatus.state == .ready {
                            self.syncCloudNow()
                        }
                        return
                    case .expired, .denied:
                        self.cloudSyncAuthFlow = nil
                        self.cloudSyncError = polled.error ?? OrbitL10n.tr("Cloud sign-in did not complete.")
                        return
                    }
                }
                if !Task.isCancelled {
                    self.cloudSyncAuthFlow = nil
                    self.cloudSyncError = OrbitL10n.tr("Sign-in timed out — please try again.")
                }
            } catch {
                if !Task.isCancelled {
                    self.cloudSyncBusy = false
                    self.cloudSyncAuthFlow = nil
                    self.cloudSyncError = Self.describeCloudSyncError(error)
                }
            }
        }
    }

    public func cancelCloudLogin() {
        cloudDeviceFlowTask?.cancel()
        cloudDeviceFlowTask = nil
        cloudSyncBusy = false
        cloudSyncAuthFlow = nil
        cloudSyncError = nil
    }

    public func unlockCloudSyncWithPassphrase(_ passphrase: String) {
        guard let core = self.core else { return }
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cloudSyncError = OrbitL10n.tr("Sync Passphrase cannot be empty.")
            return
        }
        cloudSyncBusy = true
        cloudSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: FfiCloudSyncResult = try await Task.detached(priority: .userInitiated) {
                    try core.cloudSyncUnlockWithPassphrase(passphrase: trimmed)
                }.value
                self.cloudSyncBusy = false
                self.cloudSyncStatus = core.cloudSyncStatus()
                self.cloudSyncError = nil
                self.hydrateCloudSyncPreferences()
                self.reloadFleet()
                self.refreshSidebar()
                self.hapticSuccess()
                self.showToast(Self.formatCloudSyncResult(result))
            } catch {
                self.cloudSyncBusy = false
                self.cloudSyncStatus = core.cloudSyncStatus()
                self.cloudSyncError = Self.describeCloudSyncError(error)
            }
        }
    }

    public func syncCloudNow() {
        guard let core = self.core else { return }
        cloudSyncBusy = true
        cloudSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result: FfiCloudSyncResult = try await Task.detached(priority: .userInitiated) {
                    try core.cloudSyncNow()
                }.value
                self.cloudSyncBusy = false
                self.cloudSyncStatus = core.cloudSyncStatus()
                self.cloudSyncError = nil
                self.hydrateCloudSyncPreferences()
                self.reloadFleet()
                self.refreshSidebar()
                self.hapticSuccess()
                self.showToast(Self.formatCloudSyncResult(result))
            } catch {
                self.cloudSyncBusy = false
                self.cloudSyncStatus = core.cloudSyncStatus()
                self.cloudSyncError = Self.describeCloudSyncError(error)
            }
        }
    }

    public func hydrateUiPreferencesFromCore() {
        guard let core else { return }
        coreReadQueue.async { [weak self] in
            let prefs = core.uiPreferences()
            let routerSelection = core.getPrimaryRouterSelection()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncedPrimaryRouterSelection = routerSelection
                self.applyUiPreferences(prefs)
            }
        }
    }

    public func hydrateCloudSyncPreferences() {
        hydrateUiPreferencesFromCore()
    }

    private func applyUiPreferences(_ prefs: FfiClientUiPreferences) {
        guard prefs.updatedAtMs > 0 else { return }
        isApplyingCloudPrefs = true
        defer { isApplyingCloudPrefs = false }

        var sidebarChanged = false

        let nextSort = OrbitSidebarProjectSort.fromFfi(prefs.sidebarSortMode)
        if sidebarProjectSort != nextSort {
            sidebarProjectSort = nextSort
            UserDefaults.standard.set(nextSort.rawValue, forKey: Self.sidebarProjectSortDefaultsKey)
            sidebarChanged = true
        }
        let nextFilter = OrbitSidebarThreadFilter.fromFfi(prefs.sidebarFilterMode)
        if sidebarThreadFilter != nextFilter {
            sidebarThreadFilter = nextFilter
            UserDefaults.standard.set(nextFilter.rawValue, forKey: Self.sidebarThreadFilterDefaultsKey)
            sidebarChanged = true
        }
        let nextCollapsedProjects = Set(prefs.collapsedProjectIds)
        if collapsedProjectIds != nextCollapsedProjects {
            collapsedProjectIds = nextCollapsedProjects
            sidebarChanged = true
        }
        let nextCollapsedWorkspaces = Set(prefs.collapsedWorkspaceIds)
        if collapsedWorkspaceIds != nextCollapsedWorkspaces {
            collapsedWorkspaceIds = nextCollapsedWorkspaces
            let prunedExpanded = expandedWorkspaceIds.subtracting(nextCollapsedWorkspaces)
            if expandedWorkspaceIds != prunedExpanded {
                expandedWorkspaceIds = prunedExpanded
            }
            sidebarChanged = true
        }
        if threadManualOrder != prefs.threadManualOrder {
            threadManualOrder = prefs.threadManualOrder
            sidebarChanged = true
        }

        let nextStepDisplayMode = OrbitStepDisplayMode.fromFfi(prefs.stepDisplayMode)
        if stepDisplayMode != nextStepDisplayMode {
            stepDisplayMode = nextStepDisplayMode
        }
        if coalesceExploration != nextStepDisplayMode.coalescesExploration {
            coalesceExploration = nextStepDisplayMode.coalescesExploration
        }
        if UserDefaults.standard.string(forKey: Self.stepDisplayModeDefaultsKey) != nextStepDisplayMode.rawValue {
            UserDefaults.standard.set(nextStepDisplayMode.rawValue, forKey: Self.stepDisplayModeDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.coalesceExplorationDefaultsKey) == nil
            || UserDefaults.standard.bool(forKey: Self.coalesceExplorationDefaultsKey) != nextStepDisplayMode.coalescesExploration {
            UserDefaults.standard.set(nextStepDisplayMode.coalescesExploration, forKey: Self.coalesceExplorationDefaultsKey)
        }
        if draftUseWorktree != prefs.defaultUseWorktree {
            draftUseWorktree = prefs.defaultUseWorktree
            UserDefaults.standard.set(prefs.defaultUseWorktree, forKey: Self.draftUseWorktreeDefaultsKey)
        }
        if !prefs.defaultSessionMode.isEmpty, prefs.defaultSessionMode != "plan" {
            let syncedUpdatedAtMs = prefs.updatedAtMs
            let shouldAdopt = syncedUpdatedAtMs > 0
                ? syncedUpdatedAtMs >= defaultPermissionModeUpdatedAtMs
                : defaultPermissionModeUpdatedAtMs == 0
            if shouldAdopt {
                let mode = Self.sessionModeFromRaw(prefs.defaultSessionMode)
                let normalizedMode = OrbitFormatters.normalizePermissionMode(mode)
                let norm = Self.rawFromSessionMode(normalizedMode)
                if defaultPermissionModeRaw != norm {
                    defaultPermissionModeRaw = norm
                    UserDefaults.standard.set(norm, forKey: Self.defaultPermissionModeDefaultsKey)
                }
                if syncedUpdatedAtMs > 0 {
                    defaultPermissionModeUpdatedAtMs = syncedUpdatedAtMs
                    UserDefaults.standard.set(syncedUpdatedAtMs, forKey: Self.defaultPermissionModeUpdatedAtMsDefaultsKey)
                }
                if isDraftNewSession {
                    selectedMode = normalizedMode
                }
                if let core {
                    coreWriteQueue.async {
                        core.setAccountDefaultMode(mode: normalizedMode, updatedAtMs: syncedUpdatedAtMs)
                    }
                }
            }
        }
        let nextSendBehavior = OrbitComposerDeliveryBehavior.fromFfi(prefs.activeTurnSendBehavior)
        if composerState.deliveryBehavior != nextSendBehavior {
            composerState.deliveryBehavior = nextSendBehavior
        }
        if UserDefaults.standard.string(forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey) != nextSendBehavior.rawValue {
            UserDefaults.standard.set(
                nextSendBehavior.rawValue,
                forKey: OrbitComposerState.defaultSendBehaviorDefaultsKey
            )
        }
        if prefs.themeMode == "system" || prefs.themeMode == "light" || prefs.themeMode == "dark" {
            if UserDefaults.standard.string(forKey: "orbit.appearance") != prefs.themeMode {
                UserDefaults.standard.set(prefs.themeMode, forKey: "orbit.appearance")
            }
        }
        if let iosLang = Self.iosLanguageCodeFromWireLocale(prefs.locale),
           preferredLanguageCode != iosLang {
            preferredLanguageCode = iosLang
            UserDefaults.standard.set(iosLang, forKey: Self.preferredLanguageDefaultsKey)
            if iosLang.isEmpty {
                UserDefaults.standard.removeObject(forKey: "AppleLanguages")
            } else {
                UserDefaults.standard.set([iosLang], forKey: "AppleLanguages")
            }
        }
        if !prefs.dismissedGoalIds.isEmpty {
            var merged = composerState.dismissedGoalIds
            var changed = false
            for gid in prefs.dismissedGoalIds where !gid.isEmpty && !merged.contains(gid) {
                merged.append(gid)
                changed = true
            }
            if changed {
                if merged.count > 64 {
                    merged = Array(merged.suffix(64))
                }
                composerState.dismissedGoalIds = merged
            }
        }

        if sidebarChanged {
            refreshSidebar()
        }
    }

    public func updateUiPreferencesPatch(_ patch: FfiClientUiPreferencesPatch) {
        guard !isApplyingCloudPrefs, let core else { return }
        coreWriteQueue.async {
            _ = try? core.updateUiPreferences(patch: patch)
        }
    }

    public func pushCloudSyncPreferencesPatch(_ patch: [String: Any]) {
        guard !isApplyingCloudPrefs,
              let core,
              let data = try? JSONSerialization.data(withJSONObject: patch, options: []),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        coreWriteQueue.async {
            try? core.cloudSyncUpdatePreferencesJson(patchJson: json)
        }
    }

    public func setCloudAutoSync(_ enabled: Bool) {
        mutateCloudStatus { try $0.cloudSyncSetAutoSync(enabled: enabled) }
    }

    public func logoutCloudSync(clearLocalHosts: Bool = false) {
        cloudDeviceFlowTask?.cancel()
        cloudDeviceFlowTask = nil
        mutateCloudStatus({ try $0.cloudSyncLogout(clearLocalHosts: clearLocalHosts) }) { store in
            store.cloudSyncAuthFlow = nil
            if clearLocalHosts { store.reloadFleet() }
            store.hapticLight()
            store.showToast(OrbitL10n.tr("Signed out of Cloud Sync"))
        }
    }

    private func mutateCloudStatus(
        _ operation: @escaping @Sendable (OrbitMobileCore) throws -> FfiCloudSyncStatus,
        onSuccess: ((OrbitIosStore) -> Void)? = nil
    ) {
        guard let core else { return }
        coreWriteQueue.async { [weak self] in
            let result = Result { try operation(core) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.core === core else { return }
                switch result {
                case let .success(status):
                    self.cloudSyncStatus = status
                    self.cloudSyncError = nil
                    onSuccess?(self)
                case let .failure(error):
                    self.cloudSyncError = Self.describeCloudSyncError(error)
                }
            }
        }
    }

    @discardableResult
    public func handleScannedOrPastedUri(_ rawUri: String) -> Bool {
        let trimmed = rawUri.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("orbit://sync-login") {
            return importCloudSyncDeviceLink(uri: trimmed)
        }
        return pairHost(uri: trimmed)
    }

    @discardableResult
    public func importCloudSyncDeviceLink(uri: String) -> Bool {
        guard core != nil, !cloudSyncBusy else { return false }
        guard uri.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("orbit://sync-login") else {
            cloudSyncError = OrbitL10n.tr("Invalid Orbit device link URI.")
            return false
        }
        Task { [weak self] in
            _ = await self?.importCloudSyncDeviceLinkAsync(uri: uri)
        }
        return true
    }

    public func importCloudSyncDeviceLinkAsync(uri: String) async -> (ok: Bool, error: String?) {
        guard let core else { return (false, OrbitL10n.tr("Orbit core is not ready.")) }
        guard !cloudSyncBusy else { return (false, OrbitL10n.tr("Cloud Sync is busy.")) }
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("orbit://sync-login") else {
            let message = OrbitL10n.tr("Invalid Orbit device link URI.")
            cloudSyncError = message
            return (false, message)
        }
        cloudSyncBusy = true
        cloudSyncError = nil
        defer { cloudSyncBusy = false }
        let (result, status): (Result<FfiCloudSyncResult, Error>, FfiCloudSyncStatus) = await withCheckedContinuation { reply in
            coreWriteQueue.async {
                let result = Result { try core.cloudSyncImportDeviceLinkUri(uri: trimmed) }
                reply.resume(returning: (result, core.cloudSyncStatus()))
            }
        }
        guard self.core === core else { return (false, OrbitL10n.tr("The local store changed during import.")) }
        cloudSyncStatus = status
        switch result {
        case let .success(value):
            cloudSyncAuthFlow = nil
            hydrateCloudSyncPreferences()
            reloadFleet()
            hapticSuccess()
            showToast(Self.formatCloudSyncResult(value))
            return (true, nil)
        case let .failure(error):
            let message = Self.describeCloudSyncError(error)
            cloudSyncError = message
            return (false, message)
        }
    }

    public func exportCloudSyncDeviceLinkUri() -> String? {
        guard let core = self.core else { return nil }
        return try? core.cloudSyncExportDeviceLinkUri()
    }

    public func setCloudSyncManualPassphraseMode(_ requireManual: Bool) {
        guard let core = self.core else { return }
        cloudSyncBusy = true
        cloudSyncError = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let status: FfiCloudSyncStatus = try await Task.detached(priority: .userInitiated) {
                    try core.cloudSyncSetManualPassphraseMode(requireManual: requireManual)
                }.value
                self.cloudSyncBusy = false
                self.cloudSyncStatus = status
                self.cloudSyncError = nil
                self.hapticLight()
                self.showToast(
                    status.instantUnlockEnabled
                        ? "Instant zero-passphrase auto-unlock enabled"
                        : "Manual passphrase required on new devices"
                )
            } catch {
                self.cloudSyncBusy = false
                self.cloudSyncError = Self.describeCloudSyncError(error)
            }
        }
    }

    private static func describeCloudSyncError(_ error: Error) -> String {
        if case let FfiOrbitError.Core(detail) = error {
            return detail
        }
        return OrbitErrorFormatter.humanize(error)
    }

    private static func formatCloudSyncResult(_ res: FfiCloudSyncResult) -> String {
        var parts: [String] = []
        if res.hostsAdded > 0 {
            parts.append(OrbitL10n.fmt(res.hostsAdded == 1 ? "+%u host" : "+%u hosts", res.hostsAdded))
        }
        if res.hostsUpdated > 0 { parts.append(OrbitL10n.fmt("%u updated", res.hostsUpdated)) }
        if res.hostsRemoved > 0 { parts.append(OrbitL10n.fmt("-%u removed", res.hostsRemoved)) }
        if res.projectsAdded > 0 {
            parts.append(OrbitL10n.fmt(res.projectsAdded == 1 ? "+%u project" : "+%u projects", res.projectsAdded))
        }
        if parts.isEmpty {
            return res.pushedRemote
                ? OrbitL10n.fmt("Cloud Sync uploaded (rev #%llu)", res.vaultRevision)
                : OrbitL10n.tr("Cloud Sync up to date")
        }
        return OrbitL10n.fmt("Cloud Synced: %@", parts.joined(separator: ", "))
    }

    #if DEBUG
    private static func resetLocalAppDataForDebugTests() {
        let fm = FileManager.default
        if let appSupportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let orbitDir = appSupportDir.appendingPathComponent("Orbit", isDirectory: true)
            let files = [
                "orbit_ios_v3.sqlite",
                "orbit_ios_v3.sqlite-wal",
                "orbit_ios_v3.sqlite-shm",
                "composer_drafts.json"
            ]
            for name in files {
                try? fm.removeItem(at: orbitDir.appendingPathComponent(name))
            }
        }
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("orbit.ios.") {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }
    #endif

    public func getPrimaryRouterSelection() -> FfiPrimaryRouterSelection? {
        syncedPrimaryRouterSelection ?? core?.getPrimaryRouterSelection()
    }

    public func setPrimaryRouterSelection(hostId: String?, agentId: String? = nil) {
        guard let core else { return }
        let selection: FfiPrimaryRouterSelection? = hostId.flatMap { raw in
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return FfiPrimaryRouterSelection(
                hostId: clean,
                agentId: agentId,
                updatedAtMs: OrbitNumericSafety.clampedUInt64Milliseconds(fromTimeInterval: Date().timeIntervalSince1970)
            )
        }
        syncedPrimaryRouterSelection = selection
        coreWriteQueue.async {
            _ = try? core.setPrimaryRouterSelection(selection: selection)
        }
    }

    // MARK: - Dedicated GCD RPC Execution (Protects Swift Concurrency Cooperative Pool)

    func runOnCoreRpcQueue<Value>(
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let queue = coreRpcQueue
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    func runOnCoreRpcQueue<Value>(
        _ operation: @escaping @Sendable () -> Value
    ) async -> Value {
        let queue = coreRpcQueue
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: operation())
            }
        }
    }

    public func providerSubagentTurns(
        hostId: String,
        parentAgentId: String,
        subagentId: String,
        fallbackPrompt: String? = nil
    ) -> [FfiStageTurn] {
        core?.providerSubagentTurns(
            hostId: hostId,
            parentAgentId: parentAgentId,
            subagentId: subagentId,
            fallbackPrompt: fallbackPrompt
        ) ?? []
    }
}

// MARK: - FfiAgentCard Foreground-Running Semantics (Desktop Parity)

public extension FfiAgentCard {
    /// True when the agent has an armed timer/schedule while not running in the foreground.
    var isTimerWaiting: Bool {
        !isForegroundRunning && hasArmedTimers
    }

    /// True when the agent has active non-timer asynchronous work (running subagents, blocking
    /// background command tasks, cross-host finish subscriptions, active goals, or handoff grace).
    var isAsyncWorkRunning: Bool {
        if let w = waitingOn {
            if w.subagents > 0 || w.backgroundTasks > 0 || w.goals > 0 { return true }
            if w.timers > 0 { return false }
        }
        if hasRunningSubagents || hasBackgroundTasks { return true }
        return hasPendingAsyncWork && !hasArmedTimers
    }

    /// True while the session has not yet settled (foreground or any async work / timer).
    var isSessionInFlight: Bool {
        isForegroundRunning
            || hasRunningSubagents
            || hasBackgroundTasks
            || hasArmedTimers
            || hasPendingAsyncWork
    }
}

@MainActor
public final class OrbitSideQuestionState: ObservableObject {
    @Published public internal(set) var entriesByScope: [String: [SideQuestionEntry]] = [:]
    @Published public internal(set) var draftsByScope: [String: String] = [:]

    public init() {}

    public func sideQuestions(hostId: String, agentId: String) -> [SideQuestionEntry] {
        entries(for: "\(hostId)::\(agentId)")
    }

    public func entries(for scopeKey: String) -> [SideQuestionEntry] {
        entriesByScope[scopeKey] ?? []
    }

    fileprivate func appendDelta(scope: String, entryId: String, requestId: String, text: String) {
        guard !text.isEmpty, var entries = entriesByScope[scope],
              let index = entries.firstIndex(where: {
                  $0.id == entryId && $0.isStreaming && !$0.isCancelled
                      && ($0.requestId.isEmpty || $0.requestId == requestId)
              }) else { return }
        entries[index].answer.append(text)
        entriesByScope[scope] = entries
    }
}

private enum OrbitSideQuestionPayload: Sendable {
    enum Content: Sendable {
        case strategy(String)
        case step(SideQuestionStepItem)
        case writeBlocked(String)
        case blocks([FfiRichBlock])
        case ignored
    }

    case delta(String, String)
    case done(String, String, String?, Bool, [FfiRichBlock]?)
    case rich(String, Content)

    static func decode(_ event: FfiSideQuestionEvent) -> Self {
        switch event {
        case let .delta(requestId, text):
            return .delta(requestId, text)
        case let .done(requestId, text, error, cancelled):
            // UniFFI Done omits Rust's final blocks. Parse once on the bridge queue.
            let blocks = text.isEmpty ? nil : parseMarkdownPreview(markdown: text, streaming: false)
            return .done(requestId, text, error, cancelled, blocks)
        case let .rich(requestId, json):
            guard let data = json.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .rich(requestId, .ignored)
            }
            switch object["kind"] as? String {
            case "blocks":
                if let blocks = object["blocks"] as? [[String: Any]] {
                    return .rich(requestId, .blocks(blocks.compactMap(decodeBlock)))
                }
            case "session_meta":
                if let strategy = object["strategy"] as? String { return .rich(requestId, .strategy(strategy)) }
            case "step_started", "step_updated":
                if let step = object["step"] as? [String: Any],
                   let id = step["step_id"] as? String, let label = step["label"] as? String {
                    return .rich(requestId, .step(.init(id: id, label: label, status: step["status"] as? String ?? "running")))
                }
            case "write_blocked":
                if let notice = object["notice"] as? [String: Any],
                   let tool = notice["tool_name"] as? String, let reason = notice["reason"] as? String {
                    return .rich(requestId, .writeBlocked("\(tool): \(reason)"))
                }
            default:
                break
            }
            return .rich(requestId, .ignored)
        }
    }

    static func decodeBlock(_ block: [String: Any]) -> FfiRichBlock? {
        func spans(_ raw: Any?) -> [FfiInlineSpan] {
            (raw as? [[String: Any]] ?? []).map {
                FfiInlineSpan(
                    text: $0["text"] as? String ?? "", bold: $0["bold"] as? Bool ?? false,
                    italic: $0["italic"] as? Bool ?? false, strikethrough: $0["strikethrough"] as? Bool ?? false,
                    inlineCode: $0["inline_code"] as? Bool ?? false, linkUrl: $0["link_url"] as? String,
                    mathMl: $0["math_ml"] as? String, mathUnicode: $0["math_unicode"] as? String,
                    mathComplex: $0["math_complex"] as? Bool ?? false
                )
            }
        }
        func cells(_ raw: Any?) -> [FfiTableCell] {
            (raw as? [[String: Any]] ?? []).map { FfiTableCell(spans: spans($0["spans"])) }
        }
        let hash = block["content_hash"] as? String ?? ""
        switch block["kind"] as? String {
        case "heading":
            return .heading(level: block["level"] as? UInt8 ?? 1, spans: spans(block["spans"]))
        case "paragraph": return .paragraph(spans: spans(block["spans"]))
        case "block_quote": return .blockQuote(spans: spans(block["spans"]))
        case "horizontal_rule": return .horizontalRule
        case "list_item":
            return .listItem(
                ordered: block["ordered"] as? Bool ?? false, index: block["index"] as? UInt32 ?? 0,
                checked: block["checked"] as? Bool, depth: block["depth"] as? UInt8 ?? 0,
                spans: spans(block["spans"])
            )
        case "math_block":
            return .mathBlock(
                tex: block["tex"] as? String ?? "", mathMl: block["math_ml"] as? String ?? "",
                unicodeFallback: block["unicode_fallback"] as? String, contentHash: hash
            )
        case "media":
            return .media(
                url: block["url"] as? String ?? "",
                alt: block["alt"] as? String ?? "",
                mediaKind: block["media_kind"] as? String ?? "image",
                contentHash: hash
            )
        case "table":
            let alignments: [FfiTableAlignment] = (block["alignments"] as? [String] ?? []).map {
                switch $0 {
                case "left": return .left
                case "center": return .center
                case "right": return .right
                default: return .none
                }
            }
            let rows = (block["rows"] as? [[String: Any]] ?? []).map { FfiTableRow(cells: cells($0["cells"])) }
            return .table(alignments: alignments, headers: cells(block["headers"]), rows: rows)
        case "code_block":
            let lines = (block["lines"] as? [[String: Any]] ?? []).map { line in
                let tokens = (line["tokens"] as? [[String: Any]] ?? []).map {
                    FfiHighlightedToken(
                        text: $0["text"] as? String ?? "", fgHex: $0["fg_hex"] as? String ?? "#E2E8F0",
                        bold: $0["bold"] as? Bool ?? false, italic: $0["italic"] as? Bool ?? false,
                        lightFgHex: $0["light_fg_hex"] as? String
                    )
                }
                return FfiHighlightedLine(lineNumber: line["line_number"] as? UInt32 ?? 0, tokens: tokens)
            }
            return .codeBlock(
                language: block["language"] as? String ?? "", rawCode: block["raw_code"] as? String ?? "",
                lines: lines, diagramKind: block["diagram_kind"] as? String, contentHash: hash
            )
        default:
            return nil
        }
    }
}
