import Combine
import Foundation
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
    case transcriptExport(hostId: String? = nil, agentId: String? = nil)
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
        case let .transcriptExport(hid, aid): return Self.scopedID("transcriptExport", hid, aid)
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

struct PersistedComposerContextDTO: Codable {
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

struct PersistedQuotedDiffDTO: Codable {
    let id: String
    let path: String
    let lineNumber: UInt32?
    let kindTag: String
    let content: String
}

struct PersistedComposerDraftDTO: Codable {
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

public struct OrbitHostDefaultComposerSelection: Codable, Equatable, Sendable {
    public var providerRaw: String
    public var modelId: String?
    public var effortRaw: String?

    public init(
        provider: FfiProviderKind,
        modelId: String?,
        effort: FfiReasoningEffort?
    ) {
        self.providerRaw = OrbitIosStore.wireProviderSlug(provider)
        self.modelId = modelId
        self.effortRaw = effort.map(OrbitIosStore.wireEffortSlug)
    }

    public var provider: FfiProviderKind {
        OrbitIosStore.providerKindFromWireSlug(providerRaw) ?? .claudeCode
    }

    public var effort: FfiReasoningEffort? {
        OrbitIosStore.reasoningEffortFromWireSlug(effortRaw)
    }
}

struct OrbitFailedAttachmentPayload {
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

final class WeakSideQuestionListenerBridge: SideQuestionListener, @unchecked Sendable {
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

final class WeakMobileListenerBridge: MobileCoreListener, @unchecked Sendable {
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

    func appendDelta(scope: String, entryId: String, requestId: String, text: String) {
        guard !text.isEmpty, var entries = entriesByScope[scope],
              let index = entries.firstIndex(where: {
                  $0.id == entryId && $0.isStreaming && !$0.isCancelled
                      && ($0.requestId.isEmpty || $0.requestId == requestId)
              }) else { return }
        entries[index].answer.append(text)
        entriesByScope[scope] = entries
    }
}

enum OrbitSideQuestionPayload: Sendable {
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
