import SwiftUI
import UIKit

private let liveStepAutoCollapseThreshold = 5
private let liveStepVisibleTailCount = 3

private func orbitDisclosureTransition(reduceMotion: Bool) -> AnyTransition {
    .orbitDisclosure(reduceMotion: reduceMotion)
}

private final class StageTurnRenderCacheEvictor {
    static let shared = StageTurnRenderCacheEvictor()

    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Self.evictAll()
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    static func install() {
        _ = shared
    }

    static func evictAll() {
        ThinkingRenderCache.attributedStrings.removeAllObjects()
        UserPromptRenderCache.presentations.removeAllObjects()
        UserPromptRenderCache.attributedStrings.removeAllObjects()
        AgentMessageMarkdownCache.blocks.removeAllObjects()
        TurnNoticeRenderCache.attributedStrings.removeAllObjects()
        PersonalAgentReportRenderCache.details.removeAllObjects()
    }
}

func evictStageTurnRenderCaches() {
    StageTurnRenderCacheEvictor.evictAll()
}

private enum ThinkingRenderCache {
    static let attributedStrings: NSCache<NSString, NSAttributedString> = {
        StageTurnRenderCacheEvictor.install()
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    static func cacheKey(
        for cleanBody: String,
        isDark: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) -> String {
        "th:\(isDark ? 1 : 0):\(dynamicTypeSize):\(cleanBody.utf8.count):\(cleanBody.hashValue):\(cleanBody.prefix(16)):\(cleanBody.suffix(12))"
    }

    static func attributedString(
        for cleanBody: String,
        isDark: Bool,
        dynamicTypeSize: DynamicTypeSize,
        foregroundColor: UIColor
    ) -> NSAttributedString {
        let key = cacheKey(for: cleanBody, isDark: isDark, dynamicTypeSize: dynamicTypeSize) as NSString
        if let cached = attributedStrings.object(forKey: key) {
            return cached
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.metaLineSpacing
        let built = NSAttributedString(
            string: cleanBody,
            attributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: foregroundColor,
                .paragraphStyle: paragraph
            ]
        )
        attributedStrings.setObject(built, forKey: key)
        return built
    }
}

private func orbitCollapseWhitespace(_ text: String) -> String {
    var result = String()
    result.reserveCapacity(min(text.utf8.count, 180))
    var inWhitespace = false
    for scalar in text.unicodeScalars {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) {
            if !inWhitespace {
                result.append(" ")
                inWhitespace = true
            }
        } else {
            result.unicodeScalars.append(scalar)
            inWhitespace = false
        }
    }
    return result.trimmingCharacters(in: .whitespaces)
}

/// Scans only the first `limit` lines into allocated `String`s while counting the total lines
/// in a single pass, avoiding large discarded arrays for verbose shell outputs and unified diffs.
private func orbitPrefixLines(_ text: String, limit: Int) -> (lines: [String], totalCount: Int) {
    guard !text.isEmpty else { return ([], 0) }
    var lines: [String] = []
    lines.reserveCapacity(min(max(limit, 0), 32))
    var totalCount = 0
    var lineStart = text.startIndex
    var idx = text.startIndex
    while idx < text.endIndex {
        let ch = text[idx]
        if ch == "\n" || ch == "\r\n" || ch == "\r" {
            if lines.count < limit {
                lines.append(String(text[lineStart..<idx]))
            }
            totalCount += 1
            idx = text.index(after: idx)
            lineStart = idx
        } else {
            idx = text.index(after: idx)
        }
    }
    if lines.count < limit {
        lines.append(String(text[lineStart..<text.endIndex]))
    }
    totalCount += 1
    return (lines, totalCount)
}

private func orbitExceedsLineLimit(_ text: String, maxLines: Int) -> Bool {
    guard maxLines >= 0 else { return true }
    var lines = 1
    for ch in text {
        if ch == "\n" || ch == "\r\n" || ch == "\r" {
            lines += 1
            if lines > maxLines {
                return true
            }
        }
    }
    return false
}

private struct OrbitWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private struct OrbitContentWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private enum OrbitOverflowFadeEdge {
    case leading
    case trailing
}

/// Horizontal `ScrollView` with subtle edge overflow fade when content exceeds the viewport
/// and optional full-viewport `minWidth` so short diff line backgrounds span edge-to-edge.
/// Uses a native `UIScrollView` so `DrawerEdgePanBridge.Coordinator` arbitrates drawer swipes systemically.
private struct OrbitHorizontalOverflowScrollView<Content: View>: View {
    var stretchesToViewport: Bool = false
    var fadeEdge: OrbitOverflowFadeEdge = .trailing
    @ViewBuilder let content: () -> Content

    @State private var viewportWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    private var hasHorizontalOverflow: Bool {
        viewportWidth > 0 && contentWidth > viewportWidth + 2
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content()
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: OrbitContentWidthPreferenceKey.self, value: geo.size.width)
                    }
                )
                .frame(minWidth: stretchesToViewport && viewportWidth > 0 ? viewportWidth : nil, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: OrbitWidthPreferenceKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(OrbitWidthPreferenceKey.self) { next in
            if abs(next - viewportWidth) > 0.5 {
                viewportWidth = next
            }
        }
        .onPreferenceChange(OrbitContentWidthPreferenceKey.self) { next in
            if abs(next - contentWidth) > 0.5 {
                contentWidth = next
            }
        }
        .transformPreference(OrbitWidthPreferenceKey.self) { $0 = 0 }
        .transformPreference(OrbitContentWidthPreferenceKey.self) { $0 = 0 }
        .mask {
            if hasHorizontalOverflow {
                HStack(spacing: 0) {
                    if fadeEdge == .leading {
                        LinearGradient(
                            colors: [Color.black.opacity(0.24), Color.black],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 16)
                        Color.black
                    } else {
                        Color.black
                        LinearGradient(
                            colors: [Color.black, Color.black.opacity(0.24)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 16)
                    }
                }
            } else {
                Color.black
            }
        }
    }
}

private var orbitPromptStripOverflowFadeEdge: OrbitOverflowFadeEdge {
    if #available(iOS 17.0, *) {
        return .leading
    }
    return .trailing
}

private extension View {
    @ViewBuilder
    func orbitDefaultTrailingScrollAnchor() -> some View {
        if #available(iOS 17.0, *) {
            self.defaultScrollAnchor(.trailing)
        } else {
            self
        }
    }
}

@MainActor
final class StageTurnActions: ObservableObject {
    private weak var store: OrbitIosStore?
    let scopedHostId: String?
    let scopedAgentId: String?
    let scopedCwd: String?
    let allowRewind: Bool
    let allowInterrupt: Bool
    let allowFork: Bool
    var onQuoteReply: ((String, String) -> Void)?
    var onOpenFile: ((String?, Int?, Int?) -> Void)?
    var onOpenDiff: ((String?) -> Void)?
    var onOpenDirectImage: ((String, String, String) -> Void)?
    var onNavigateAgent: ((String, String) -> Void)?
    var onManualDisclosureToggle: ((Bool) -> Void)?

    init(
        store: OrbitIosStore,
        scopedHostId: String? = nil,
        scopedAgentId: String? = nil,
        scopedCwd: String? = nil,
        allowRewind: Bool = true,
        allowInterrupt: Bool = true,
        allowFork: Bool = true,
        onQuoteReply: ((String, String) -> Void)? = nil,
        onOpenFile: ((String?, Int?, Int?) -> Void)? = nil,
        onOpenDiff: ((String?) -> Void)? = nil,
        onOpenDirectImage: ((String, String, String) -> Void)? = nil,
        onNavigateAgent: ((String, String) -> Void)? = nil,
        onManualDisclosureToggle: ((Bool) -> Void)? = nil
    ) {
        self.store = store
        self.scopedHostId = scopedHostId
        self.scopedAgentId = scopedAgentId
        self.scopedCwd = scopedCwd
        self.allowRewind = allowRewind
        self.allowInterrupt = allowInterrupt
        self.allowFork = allowFork
        self.onQuoteReply = onQuoteReply
        self.onOpenFile = onOpenFile
        self.onOpenDiff = onOpenDiff
        self.onOpenDirectImage = onOpenDirectImage
        self.onNavigateAgent = onNavigateAgent
        self.onManualDisclosureToggle = onManualDisclosureToggle
    }

    func notifyManualDisclosureToggle(expanding: Bool) {
        onManualDisclosureToggle?(expanding)
    }

    func rebindStoreIfNeeded(_ store: OrbitIosStore) {
        if self.store !== store {
            self.store = store
        }
    }

    var currentTargetScope: (hostId: String?, agentId: String?) {
        (scopedHostId ?? store?.selectedHostId, scopedAgentId ?? store?.selectedAgentId)
    }

    func matchesScope(hostId: String?, agentId: String?) -> Bool {
        let active = currentTargetScope
        return OrbitStageDisclosureScrollLogic.rewindScopeMatches(
            requestHostId: hostId,
            requestAgentId: agentId,
            activeHostId: active.hostId,
            activeAgentId: active.agentId
        )
    }

    func hapticLight() {
        if let store {
            store.hapticLight()
        } else {
            OrbitHaptics.trigger(.light)
        }
    }

    var canFork: Bool {
        guard allowFork, let store else { return false }
        let targetHost = scopedHostId ?? store.selectedHostId
        let targetAgent = scopedAgentId ?? store.selectedAgentId
        guard targetHost != nil, targetAgent != nil else { return false }
        return !store.isActiveAgentPersonalAgent
    }

    var isActiveCwdGitRepo: Bool {
        store?.isActiveFolderGitRepo(hostId: scopedHostId, cwd: activeCwd) ?? false
    }

    func forkConversation(upToSeq: UInt64?, worktree: Bool) {
        guard allowFork, let store else { return }
        let targetHost = scopedHostId ?? store.selectedHostId
        let targetAgent = scopedAgentId ?? store.selectedAgentId
        guard let hostId = targetHost, let agentId = targetAgent else { return }
        OrbitHaptics.trigger(.action)
        Task { @MainActor in
            let outcome = await store.runScopedCoreRpc(hostId: hostId) { core, hid in
                try core.forkAgentRequest(
                    req: FfiForkAgentRequest(
                        hostId: hid,
                        sourceAgentId: agentId,
                        upToSeq: upToSeq,
                        worktree: worktree,
                        branch: nil,
                        baseRef: nil,
                        title: nil,
                        initialPrompt: nil
                    )
                )
            }
            switch outcome {
            case let .success(result):
                OrbitHaptics.trigger(.success)
                store.reloadHostDetail(hostId)
                store.selectAgent(hostId: hostId, agentId: result.agent.agentId)
                store.markAgentReadOnCore(hostId: hostId, agentId: result.agent.agentId)
                store.showToast(
                    worktree
                        ? OrbitL10n.tr("Forked in worktree")
                        : OrbitL10n.tr("Forked conversation")
                )
            case .stale:
                break
            case let .failure(message):
                OrbitHaptics.trigger(.warning)
                store.showToast(message, isWarning: true)
            }
        }
    }
    func copyPromptText(_ text: String) { store?.copyPromptText(text) }
    func copyAssistantReply(_ text: String) { store?.copyAssistantReply(text) }
    func quoteAssistantReply(turnKey: String, text: String) {
        if let onQuoteReply {
            onQuoteReply(turnKey, text)
            return
        }
        store?.quoteAssistantReply(turnKey: turnKey, text: text)
    }
    func rewindAgent(toBeforeSeq seq: UInt64, restoreFiles: Bool) {
        guard allowRewind else { return }
        store?.rewindAgent(toBeforeSeq: seq, restoreFiles: restoreFiles)
    }
    func rewindAgent(
        toBeforeSeq seq: UInt64,
        restoreFiles: Bool,
        originalPromptText: String?,
        expectedHostId: String? = nil,
        expectedAgentId: String? = nil
    ) {
        guard allowRewind else { return }
        if expectedHostId != nil || expectedAgentId != nil {
            guard matchesScope(hostId: expectedHostId, agentId: expectedAgentId) else { return }
        }
        if let store, let raw = originalPromptText {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && store.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                store.composerText = clean
            }
        }
        store?.rewindAgent(toBeforeSeq: seq, restoreFiles: restoreFiles)
    }
    func previewRewindAgent(
        toSeq seq: UInt64,
        expectedHostId: String? = nil,
        expectedAgentId: String? = nil
    ) async -> OrbitScopedOutcome<FfiRewindPreview> {
        guard let store else { return .failure("Store unavailable") }
        if expectedHostId != nil || expectedAgentId != nil {
            guard matchesScope(hostId: expectedHostId, agentId: expectedAgentId) else { return .stale }
        }
        return await store.previewRewindAgentParity(toSeq: seq)
    }
    func readWorkspaceFile(hostId: String, cwd: String, path: String) async -> FfiWorkspaceFile? {
        guard let store else { return nil }
        let outcome = await store.readWorkspaceFileChunk(hostId: hostId, cwd: cwd, path: path)
        return outcome.value
    }
    func interruptAgentAndContinue() {
        guard allowInterrupt else { return }
        store?.interruptAgentAndContinue(hostId: scopedHostId, agentId: scopedAgentId)
    }
    func openGitDiff(focusFilePath: String? = nil) {
        if let rawPath = focusFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPath.isEmpty,
           OrbitPathLogic.isDirectImagePreviewPath(rawPath),
           let onOpenDirectImage,
           let host = currentHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
            onOpenDirectImage(host, activeCwd, resolved)
            return
        }
        if let onOpenDiff {
            onOpenDiff(focusFilePath)
            return
        }
        store?.openGitDiff(focusFilePath: focusFilePath)
    }
    var activeCwd: String {
        if let scopedCwd {
            let trimmed = scopedCwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return scopedCwd
            }
            if let scopedHostId,
               !scopedHostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               scopedHostId != store?.selectedHostId {
                return ""
            }
        }
        return store?.activeCwd ?? ""
    }

    func openWorkspaceFiles(
        initialPath: String? = nil,
        line: Int? = nil,
        endLine: Int? = nil,
        forceFileViewer: Bool = false
    ) {
        if !forceFileViewer,
           line == nil,
           let rawPath = initialPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawPath.isEmpty,
           OrbitPathLogic.isDirectImagePreviewPath(rawPath),
           let onOpenDirectImage,
           let host = currentHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
            onOpenDirectImage(host, activeCwd, resolved)
            return
        }
        if let onOpenFile {
            onOpenFile(initialPath, line, endLine)
            return
        }
        store?.openWorkspaceFiles(
            initialPath: initialPath,
            line: line,
            endLine: endLine,
            hostId: scopedHostId,
            rootCwd: scopedCwd,
            forceFileViewer: forceFileViewer
        )
    }
    func describeTool(_ item: FfiTimelineItem) -> FfiToolStepDescriptor? {
        store?.describeTool(item, cwd: activeCwd)
    }
    func refreshPasteboardAvailability() { store?.refreshPasteboardAvailability() }
    func showToast(_ message: String) { store?.showToast(message) }
    func selectAgent(_ agentId: String) {
        if let hid = scopedHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !hid.isEmpty {
            openSourceAgent(hid, agentId)
            return
        }
        store?.selectAgent(agentId)
    }
    func openSourceAgent(_ hostId: String, _ agentId: String) {
        if let onNavigateAgent {
            onNavigateAgent(hostId, agentId)
            return
        }
        store?.selectAgent(hostId: hostId, agentId: agentId)
    }
    var currentAgentId: String? {
        scopedAgentId ?? store?.selectedAgentId
    }
    var currentHostId: String? {
        scopedHostId ?? store?.selectedHostId
    }
    static func resolveDirectiveSourceTitle(
        store: OrbitIosStore?,
        hostId: String?,
        agentId: String?,
        explicitTitle: String?
    ) -> String? {
        let trimmedExplicit = explicitTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        if OrbitSubagentDisplayLogic.isPersonalAgentSourceTitle(trimmedExplicit) {
            return OrbitL10n.tr("Personal Agent")
        }
        if let store, let rawAid = agentId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAid.isEmpty {
            let preferredHost = hostId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let lookup: (FfiHostDetail?) -> FfiAgentCard? = { detail in
                guard let detail else { return nil }
                return detail.agents.first(where: { $0.agentId == rawAid })
                    ?? detail.archivedAgents.first(where: { $0.agentId == rawAid })
            }
            var card: FfiAgentCard? = nil
            if let ph = preferredHost, !ph.isEmpty {
                card = lookup(store.detail(forHostId: ph))
            }
            if card == nil {
                for host in store.hosts {
                    if let found = lookup(store.detail(forHostId: host.hostId)) {
                        card = found
                        break
                    }
                }
            }
            if let card {
                if card.isPersonalRouter {
                    return OrbitL10n.tr("Personal Agent")
                }
                if let trimmedExplicit, !trimmedExplicit.isEmpty {
                    return trimmedExplicit
                }
                let rawHandle = card.handle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let cleanHandle = rawHandle.drop { $0 == "@" }
                if !cleanHandle.isEmpty {
                    return "@\(cleanHandle)"
                }
                let liveTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !liveTitle.isEmpty {
                    return liveTitle
                }
            }
        }
        if let trimmedExplicit, !trimmedExplicit.isEmpty {
            return trimmedExplicit
        }
        return nil
    }
    func resolveDirectiveSourceTitle(
        hostId: String?,
        agentId: String?,
        explicitTitle: String?
    ) -> String? {
        Self.resolveDirectiveSourceTitle(
            store: store,
            hostId: hostId ?? currentHostId,
            agentId: agentId,
            explicitTitle: explicitTitle
        )
    }
    static func resolveNavigableSourceTarget(
        store: OrbitIosStore?,
        sourceHostId: String?,
        sourceAgentId: String?,
        selectedHostId: String?,
        currentAgentId: String?
    ) -> (hostId: String, agentId: String)? {
        guard let aid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !aid.isEmpty else {
            return nil
        }
        let cleanSelectedHost = (selectedHostId ?? store?.selectedHostId)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSourceHost = sourceHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost: String
        if let sh = cleanSourceHost, !sh.isEmpty {
            if let store {
                guard sh == cleanSelectedHost || store.hosts.contains(where: { $0.hostId == sh }) else {
                    return nil
                }
            } else if sh != cleanSelectedHost {
                return nil
            }
            resolvedHost = sh
        } else if let sel = cleanSelectedHost, !sel.isEmpty {
            resolvedHost = sel
        } else {
            return nil
        }
        let cleanCurrentAgent = (currentAgentId ?? store?.selectedAgentId)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if aid == cleanCurrentAgent && (cleanSelectedHost == nil || cleanSelectedHost == resolvedHost) {
            return nil
        }
        if let detail = store?.detail(forHostId: resolvedHost) {
            if let live = detail.agents.first(where: { $0.agentId == aid }) {
                if live.archivedAtRfc3339 != nil { return nil }
            } else if detail.archivedAgents.contains(where: { $0.agentId == aid }) {
                return nil
            }
        }
        return (resolvedHost, aid)
    }
    func resolveNavigableSourceTarget(
        sourceHostId: String?,
        sourceAgentId: String?,
        selectedHostId: String?
    ) -> (hostId: String, agentId: String)? {
        Self.resolveNavigableSourceTarget(
            store: store,
            sourceHostId: sourceHostId,
            sourceAgentId: sourceAgentId,
            selectedHostId: selectedHostId ?? currentHostId,
            currentAgentId: currentAgentId
        )
    }
    func resolveChildPermission(
        childHostId: String?,
        childAgentId: String,
        requestId: String,
        decision: String
    ) {
        let effectiveChildHost = (childHostId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? childHostId
            : scopedHostId
        store?.resolveChildPermission(
            childHostId: effectiveChildHost,
            childAgentId: childAgentId,
            requestId: requestId,
            decision: decision
        )
    }
}

struct StageDelegatedPromptContext: Equatable, Sendable {
    let isProviderSubagent: Bool
    let parentHostId: String?
    let parentAgentId: String?
    let parentTitle: String?

    static let none = StageDelegatedPromptContext(
        isProviderSubagent: false,
        parentHostId: nil,
        parentAgentId: nil,
        parentTitle: nil
    )
}

extension FfiAgentMessageDeliveryStatus {
    var logicKind: OrbitAgentMessageDeliveryStatusKind {
        switch self {
        case .queued: return .queued
        case .dispatched: return .dispatched
        case .settled: return .settled
        case .dropped: return .dropped
        }
    }
}

struct StageTurnView: View, Equatable {
    let turn: FfiStageTurn
    var isTurnActive: Bool = false
    var agentStatusLabel: String? = nil
    var hasLiveBackgroundTasks: Bool = false
    var isHostOnline: Bool = true
    var activeCwd: String = ""
    var selectedHostId: String? = nil
    var isActiveAgentTurnBusy: Bool = false
    var stepDisplayMode: OrbitStepDisplayMode = .defaultMode
    var expandAllWorkGroupsByDefault: Bool = false
    var expandFirstStepByDefault: Bool = false
    var expandFirstTurnByDefault: Bool = false
    var isFirstStepBearingTurn: Bool = false
    var isFirstTurn: Bool = false
    var isLastTurn: Bool = false
    var isPersonalAgentSession: Bool = false
    var delegatedPromptContext: StageDelegatedPromptContext = .none
    var livePendingPermissionIds: Set<String> = []
    var hostDisplayNames: [String: String] = [:]
    let actions: StageTurnActions

    private func reportHostName(sourceHostId: String?) -> String? {
        guard hostDisplayNames.count > 1 else { return nil }
        return (sourceHostId ?? selectedHostId).flatMap { hostDisplayNames[$0] }
    }

    static func == (lhs: StageTurnView, rhs: StageTurnView) -> Bool {
        lhs.actions === rhs.actions
            && lhs.turn.key == rhs.turn.key
            && lhs.turn.turnIndex == rhs.turn.turnIndex
            && lhs.turn.anchorSeq == rhs.turn.anchorSeq
            && lhs.turn.hasActiveItem == rhs.turn.hasActiveItem
            && lhs.turn.foldedSteps.count == rhs.turn.foldedSteps.count
            && lhs.turn.foldedSteps.last == rhs.turn.foldedSteps.last
            && lhs.turn.liveSegments.count == rhs.turn.liveSegments.count
            && lhs.turn.liveSegments.last == rhs.turn.liveSegments.last
            && lhs.turn.terminalReply == rhs.turn.terminalReply
            && lhs.turn.lastAssistantReply == rhs.turn.lastAssistantReply
            && lhs.turn.notices.count == rhs.turn.notices.count
            && lhs.turn.compactions.count == rhs.turn.compactions.count
            && lhs.turn.turnDiffs.count == rhs.turn.turnDiffs.count
            && lhs.turn.workSummaryLabel == rhs.turn.workSummaryLabel
            && lhs.turn.workSummaryLiveLabel == rhs.turn.workSummaryLiveLabel
            && lhs.turn.turnDurationMs == rhs.turn.turnDurationMs
            && lhs.turn.forkUpToSeq == rhs.turn.forkUpToSeq
            && lhs.turn.userPrompt == rhs.turn.userPrompt
            && lhs.isTurnActive == rhs.isTurnActive
            && lhs.agentStatusLabel == rhs.agentStatusLabel
            && lhs.hasLiveBackgroundTasks == rhs.hasLiveBackgroundTasks
            && lhs.isHostOnline == rhs.isHostOnline
            && lhs.activeCwd == rhs.activeCwd
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
            && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
            && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
            && lhs.isFirstStepBearingTurn == rhs.isFirstStepBearingTurn
            && lhs.isFirstTurn == rhs.isFirstTurn
            && lhs.isLastTurn == rhs.isLastTurn
            && lhs.isPersonalAgentSession == rhs.isPersonalAgentSession
            && lhs.delegatedPromptContext == rhs.delegatedPromptContext
            && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
            && lhs.hostDisplayNames == rhs.hostDisplayNames
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var foldedStepsUserExpanded: Bool? = nil
    @State private var rewindRequest: OrbitRewindRequest? = nil
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil

    private var visibleLiveSegments: [FfiTurnLiveSegment] {
        let source = isPersonalAgentSession ? turn.liveSegments : (turn.displaySegments ?? turn.liveSegments)
        return OrbitStageFoldLogic.filterVisibleSegments(source)
    }

    private var isWaitingOnlyOnBackgroundTasks: Bool {
        guard isTurnActive else { return false }
        if hasLiveBackgroundTasks || OrbitAgentLogic.isBackgroundWaitingStatusLabel(agentStatusLabel) {
            return true
        }
        if case let .wakeup(_, label)? = turn.liveSegments.last,
           OrbitAgentLogic.isWaitingWakeupLabel(label) {
            return true
        }
        return false
    }

    private var trailingActivityLabel: String? {
        OrbitStageLocalization.trailingActivityLabel(
            rawSegments: turn.liveSegments,
            isTurnActive: isTurnActive,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: isWaitingOnlyOnBackgroundTasks
        )
    }

    private var isFoldedStepsThoughtOnly: Bool {
        OrbitStageFoldLogic.isThoughtOnlyGroup(
            turn.foldedSteps,
            actionSteps: turn.workCounts.actionSteps
        )
    }

    private var settledSummaryLabel: String {
        OrbitStageFoldLogic.settledSummaryLabel(
            items: turn.foldedSteps,
            rawSummaryLabel: turn.workSummaryLabel,
            itemCount: turn.foldedSteps.count,
            isThoughtOnly: isFoldedStepsThoughtOnly,
            thoughtDurationMs: turn.thoughtDurationMs,
            effectiveWorkDurationMs: OrbitStageFoldLogic.resolveEffectiveWorkDurationMs(turn: turn),
            isWorkedOnlyFoldable: turn.foldHint?.isWorkedOnlyFoldable ?? false
        )
    }

    private var canFoldPreReplyWork: Bool {
        turn.liveSegments.isEmpty && turn.terminalReply != nil && !turn.foldedSteps.isEmpty
    }

    private var terminalReplyText: String? {
        guard let replyItem = turn.terminalReply ?? turn.lastAssistantReply,
              case let .assistantMessage(_, _, text, _, blocks, _) = replyItem else {
            return nil
        }
        let resolved = resolvedAssistantText(text: text, blocks: blocks)
        return resolved.isEmpty ? nil : resolved
    }

    private var isPersonalAgentReportTurn: Bool {
        guard isPersonalAgentSession,
              let agentMsg = turn.agentMessage,
              case let .agentMessage(_, _, kind, _, _, _, _, _, _, _, _, _, permissionContext, _, _, _, _, _, _, _, _, _, _) = agentMsg else {
            return false
        }
        return permissionContext == nil && kind != .heartbeat
    }

    private var hasAssistantBody: Bool {
        let hasSubstantiveSegment = visibleLiveSegments.contains { segment in
            switch segment {
            case .wakeup, .compaction:
                return false
            case .stepGroup, .assistantMessage, .agentMessage, .notice:
                return true
            }
        }
        return hasSubstantiveSegment
            || trailingActivityLabel != nil
            || turn.terminalReply != nil
            || !turn.notices.isEmpty
            || isPersonalAgentReportTurn
            || turn.hasVisibleBody
    }

    var body: some View {
        Group {
            if turn.isCompactionCommand && turn.liveSegments.isEmpty && turn.terminalReply == nil {
                if isTurnActive && turn.compactions.isEmpty {
                    InlineCompactingActivityView(
                        startedAtMs: turn.startedAtMs,
                        isHostOnline: isHostOnline
                    )
                } else {
                    compactionDivider(label: OrbitL10n.tr("Context compacted"))
                }
            } else {
                VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                    if let promptItem = turn.userPrompt,
                       case let .userPrompt(promptSeq, _, text, displayText, slashDirective, badges, inferredBadges, blocks, timestampMs) = promptItem {
                        let resolvedCopyText = OrbitAgentLogic.resolvedUserPromptText(
                            displayText: displayText,
                            slashDirective: slashDirective,
                            rawText: text
                        )
                        if OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
                            isProviderSubagent: delegatedPromptContext.isProviderSubagent,
                            turnIndex: Int(turn.turnIndex),
                            parentAgentId: delegatedPromptContext.parentAgentId,
                            badgeCount: badges.count
                        ) {
                            let cleanDisplay = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                            let hasSlash = !(slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                            let bubbleText = cleanDisplay.isEmpty ? (hasSlash ? "" : resolvedCopyText) : cleanDisplay
                            DelegatedDirectiveCardView(
                                selectedHostId: selectedHostId,
                                actions: actions,
                                sourceHostId: delegatedPromptContext.parentHostId,
                                sourceAgentId: delegatedPromptContext.parentAgentId,
                                sourceTitle: delegatedPromptContext.parentTitle,
                                text: bubbleText,
                                rawText: text,
                                copyText: resolvedCopyText,
                                slashDirective: slashDirective,
                                badges: badges,
                                inferredBadges: inferredBadges,
                                blocks: hasSlash ? [] : blocks,
                                timestampMs: timestampMs,
                                onOpenImageGallery: { presentation in
                                    imageGalleryPresentation = presentation
                                }
                            )
                        } else {
                            UserPromptBubbleView(
                                text: text,
                                badges: badges,
                                displayText: displayText,
                                slashDirective: slashDirective,
                                inferredBadges: inferredBadges,
                                blocks: blocks,
                                timestampMs: timestampMs,
                                hostId: selectedHostId,
                                cwd: activeCwd,
                                isBusy: isActiveAgentTurnBusy,
                                onCopy: {
                                    actions.copyPromptText(resolvedCopyText)
                                },
                                onRewind: (actions.allowRewind && !isActiveAgentTurnBusy) ? {
                                    let scope = actions.currentTargetScope
                                    rewindRequest = OrbitRewindRequest(
                                        hostId: scope.hostId,
                                        agentId: scope.agentId,
                                        seq: promptSeq,
                                        promptText: resolvedCopyText
                                    )
                                } : nil,
                                onOpenFileLink: { path, line, endLine in
                                    actions.openWorkspaceFiles(initialPath: path, line: line, endLine: endLine)
                                },
                                onOpenImageGallery: { presentation in
                                    imageGalleryPresentation = presentation
                                },
                                imageReader: { hostId, cwd, path in
                                    await actions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                                }
                            )
                        }
                    }

                    if let agentMsg = turn.agentMessage,
                       case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, event, displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent, text, permissionContext, deliveryStatus, _, _, queuedAtMs, dispatchedAtMs, settledAtMs, visibility, cleanText, blocks, timestampMs) = agentMsg,
                       visibility != .hidden || (isPersonalAgentSession && permissionContext == nil && kind != .heartbeat) {
                        let resolvedSourceAgentId = displaySourceAgentId ?? sourceAgentId
                        let resolvedSourceHostId = displaySourceHostId ?? sourceHostId
                        let resolvedSourceTitle = displaySourceTitle ?? sourceTitle
                        let resolvedEvent = displayEvent ?? event
                        let resolvedBody = cleanText ?? text
                        if isPersonalAgentSession && permissionContext == nil && kind != .heartbeat {
                            PersonalAgentReportHeaderView(
                                selectedHostId: selectedHostId,
                                sourceHostId: resolvedSourceHostId,
                                sourceAgentId: resolvedSourceAgentId,
                                sourceTitle: resolvedSourceTitle,
                                event: resolvedEvent,
                                text: resolvedBody,
                                hostName: reportHostName(sourceHostId: resolvedSourceHostId),
                                actions: actions
                            )
                        } else if visibility == .directPromptBubble && permissionContext == nil {
                            DelegatedDirectiveCardView(
                                selectedHostId: selectedHostId,
                                actions: actions,
                                sourceHostId: resolvedSourceHostId,
                                sourceAgentId: resolvedSourceAgentId,
                                sourceTitle: resolvedSourceTitle,
                                text: resolvedBody,
                                rawText: text,
                                blocks: blocks,
                                timestampMs: timestampMs,
                                deliveryStatus: deliveryStatus
                            )
                        } else {
                            AgentMessageCardView(
                                selectedHostId: selectedHostId,
                                actions: actions,
                                kind: kind,
                                sourceAgentId: resolvedSourceAgentId,
                                sourceHostId: resolvedSourceHostId,
                                sourceTitle: resolvedSourceTitle,
                                event: resolvedEvent,
                                text: resolvedBody,
                                permissionContext: permissionContext,
                                isPermissionStillLive: permissionContext.map { livePendingPermissionIds.contains($0.permissionRequestId) } ?? false,
                                deliveryStatus: deliveryStatus,
                                queuedAtMs: queuedAtMs,
                                dispatchedAtMs: dispatchedAtMs,
                                settledAtMs: settledAtMs,
                                blocks: blocks,
                                timestampMs: timestampMs
                            )
                        }
                    }

                    if hasAssistantBody {
                        VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                            if canFoldPreReplyWork {
                                settledStepsSection

                                ForEach(Array(turn.notices.enumerated()), id: \.offset) { _, noticeItem in
                                    if case let .notice(_, level, message, retry, _) = noticeItem {
                                        TurnNoticeRow(level: level, message: message, retry: retry)
                                    }
                                }

                                if let replyItem = turn.terminalReply,
                                   case let .assistantMessage(_, _, text, _, blocks, _) = replyItem {
                                    assistantMarkdownBlock(text: text, blocks: blocks)
                                }
                            } else if !visibleLiveSegments.isEmpty || trailingActivityLabel != nil {
                                if !visibleLiveSegments.isEmpty {
                                    liveSegmentsSection
                                }
                                if let trailingLabel = trailingActivityLabel {
                                    InlineTrailingActivityView(
                                        label: trailingLabel,
                                        startedAtMs: turn.trailingActivityStartedAtMs ?? turn.startedAtMs,
                                        isHostOnline: isHostOnline
                                    )
                                }
                            } else {
                                ForEach(Array(turn.notices.enumerated()), id: \.offset) { _, noticeItem in
                                    if case let .notice(_, level, message, retry, _) = noticeItem {
                                        TurnNoticeRow(level: level, message: message, retry: retry)
                                    }
                                }

                                if let replyItem = turn.terminalReply,
                                   case let .assistantMessage(_, _, text, _, blocks, _) = replyItem {
                                    assistantMarkdownBlock(text: text, blocks: blocks)
                                }
                            }

                            if isPersonalAgentSession,
                               let agentMsg = turn.agentMessage,
                               case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, _, displaySourceAgentId, displaySourceHostId, displaySourceTitle, _, text, permissionContext, _, _, _, _, _, _, _, cleanText, _, _) = agentMsg,
                               permissionContext == nil,
                               kind != .heartbeat {
                                PersonalAgentReportDetailDisclosure(
                                    selectedHostId: selectedHostId,
                                    sourceHostId: displaySourceHostId ?? sourceHostId,
                                    sourceAgentId: displaySourceAgentId ?? sourceAgentId,
                                    sourceTitle: displaySourceTitle ?? sourceTitle,
                                    text: cleanText ?? text,
                                    actions: actions
                                )
                            }

                            if !isTurnActive && !turn.turnDiffs.isEmpty {
                                TurnChangesBarView(
                                    diffs: turn.turnDiffs,
                                    cwd: activeCwd,
                                    onOpenDiff: { path in
                                        actions.hapticLight()
                                        actions.openGitDiff(focusFilePath: path)
                                    }
                                )
                                .padding(.top, 2)
                            }

                            let canShowFork = !isTurnActive && isHostOnline && actions.canFork && (isLastTurn || turn.forkUpToSeq != nil)
                            TurnFooterView(
                                isTurnActive: isTurnActive,
                                startedAtMs: turn.startedAtMs,
                                completedAtMs: turn.completedAtMs,
                                turnDurationMs: turn.turnDurationMs,
                                workDurationMs: turn.workDurationMs,
                                thoughtDurationMs: turn.thoughtDurationMs,
                                replyText: !isTurnActive ? terminalReplyText : nil,
                                isGitRepo: canShowFork ? actions.isActiveCwdGitRepo : false,
                                isForkFromEarlierTurn: !isLastTurn,
                                onCopy: { reply in
                                    actions.copyAssistantReply(reply)
                                },
                                onQuote: { reply in
                                    actions.quoteAssistantReply(turnKey: turn.key, text: reply)
                                },
                                onFork: canShowFork ? { worktree in
                                    actions.forkConversation(upToSeq: isLastTurn ? nil : turn.forkUpToSeq, worktree: worktree)
                                } : nil
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(OrbitRewindConfirmationModifier(
                    request: $rewindRequest,
                    actions: actions
                ))
                .fullScreenCover(item: $imageGalleryPresentation) { presentation in
                    PromptImageGalleryView(
                        presentation: presentation,
                        reader: { hostId, cwd, path in
                            await actions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                        },
                        onOpenFile: { path in
                            imageGalleryPresentation = nil
                            DispatchQueue.main.async {
                                actions.openWorkspaceFiles(initialPath: path, line: nil, forceFileViewer: true)
                            }
                        },
                        onDismiss: {
                            imageGalleryPresentation = nil
                        }
                    )
                    .environment(\.orbitPalette, palette)
                }
            }
        }
        .onAppear {
            if foldedStepsUserExpanded == nil {
                if expandAllWorkGroupsByDefault
                    || (expandFirstStepByDefault && isFirstStepBearingTurn)
                    || (expandFirstTurnByDefault && (turn.turnIndex == 0 || isFirstTurn || isFirstStepBearingTurn)) {
                    foldedStepsUserExpanded = true
                }
            }
        }
        .onChange(of: expandAllWorkGroupsByDefault) { expandAll in
            if expandAll && foldedStepsUserExpanded == nil {
                foldedStepsUserExpanded = true
            }
        }
        .onChange(of: expandFirstStepByDefault) { expandFirstStep in
            if expandFirstStep && isFirstStepBearingTurn && foldedStepsUserExpanded == nil {
                foldedStepsUserExpanded = true
            }
        }
    }

    // MARK: - Assistant Markdown (Native Range Selection + Quote)

    @State private var segmentUserExpanded: [String: Bool] = [:]

    @ViewBuilder
    private func assistantMarkdownBlock(text: String, blocks: [FfiRichBlock], streaming: Bool = false) -> some View {
        RichMarkdownView(
            blocks: blocks,
            fallbackText: text,
            isStreaming: streaming,
            workspaceCwd: activeCwd,
            onQuoteSelection: { selected in
                actions.quoteAssistantReply(turnKey: turn.key, text: selected)
            },
            onOpenFileLink: { target in
                actions.openWorkspaceFiles(
                    initialPath: target.path,
                    line: target.line,
                    endLine: target.endLine
                )
            }
        )
    }

    // MARK: - Settled Folded Steps Header + Vertical Hairline Rail

    private var settledStepsSection: some View {
        let singleThought = OrbitStageFoldLogic.singleThoughtItem(in: turn.foldedSteps)
        let unrecoveredCount = OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
            items: turn.foldedSteps,
            foldHint: turn.foldHint,
            summaryUnrecoveredCount: turn.workCounts.unrecoveredFailureCount
        )
        let keepOpenForTrailingFailure = turn.hasUnrecoveredError && unrecoveredCount > 0
        let forceExpanded = expandAllWorkGroupsByDefault
            || (expandFirstStepByDefault && isFirstStepBearingTurn)
            || (expandFirstTurnByDefault && (turn.turnIndex == 0 || isFirstTurn || isFirstStepBearingTurn))
        let isExpanded = OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: stepDisplayMode,
            userExpanded: foldedStepsUserExpanded,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isAutoExpandCandidate: false,
            holdingAutoCollapse: false,
            forceExpanded: forceExpanded
        )
        return VStack(alignment: .leading, spacing: 0) {
            StepSummaryDisclosureButton(
                label: settledSummaryLabel,
                unrecoveredFailureCount: unrecoveredCount,
                labelIncludesFailure: turn.workSummaryIncludesFailure,
                isExpanded: isExpanded,
                showInlineDiffStat: false,
                additions: turn.workCounts.additions,
                deletions: turn.workCounts.deletions,
                isLiveRunning: false,
                isThoughtOnly: isFoldedStepsThoughtOnly
            ) {
                actions.hapticLight()
                let nextExpanded = !isExpanded
                actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                if turn.foldedSteps.count > 12 {
                    foldedStepsUserExpanded = nextExpanded
                } else {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        foldedStepsUserExpanded = nextExpanded
                    }
                }
            }
            .equatable()
            .zIndex(1)

            if isExpanded {
                if let singleThought {
                    let cleanThought = singleThought.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleanThought.isEmpty {
                        SingleThoughtDirectBodyView(text: cleanThought)
                            .equatable()
                            .padding(.top, OrbitStepRailMetrics.railTopPadding)
                            .padding(.bottom, OrbitStepRailMetrics.railBottomPadding)
                            .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                } else {
                    StepRailListView(
                        selectedHostId: selectedHostId,
                        activeCwd: activeCwd,
                        actions: actions,
                        items: turn.foldedSteps,
                        expandFirstToolStep: expandFirstStepByDefault && isFirstStepBearingTurn,
                        isLiveActive: false,
                        autoExpandErrors: unrecoveredCount > 0,
                        foldHint: turn.foldHint
                    )
                    .padding(.top, OrbitStepRailMetrics.railTopPadding)
                    .padding(.bottom, OrbitStepRailMetrics.railBottomPadding)
                    .transition(turn.foldedSteps.count > 12 ? .identity : orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
        }
    }

    // MARK: - Live / Multi-Segment Stream

    private var liveSegmentsSection: some View {
        let segments = visibleLiveSegments
        return VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
            ForEach(Array(segments.enumerated()), id: \.element.segmentKey) { segIdx, segment in
                switch segment {
                case let .stepGroup(segKey, _, items, summary, thoughtDurationMs, workDurationMs, segStartedAtMs, segLatestActivityMs, hasFollowingContent, hasRunningStep, _, segFoldHint):
                    let isLastVisible = segIdx == segments.count - 1
                    let effectiveFoldHint = segFoldHint ?? (isLastVisible ? turn.foldHint : nil)
                    let unrecovered = OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
                        items: items,
                        foldHint: effectiveFoldHint,
                        summaryUnrecoveredCount: summary.counts.unrecoveredFailureCount
                    )
                    let isSegLiveActive = OrbitAgentLogic.isStepGroupLiveActive(
                        isTurnActive: isTurnActive,
                        hasFollowingContent: hasFollowingContent,
                        hasRunningStep: hasRunningStep,
                        isLastVisibleSegment: isLastVisible,
                        unrecoveredFailureCount: unrecovered
                    )
                    let keepOpenForTrailingFailure = !isSegLiveActive && !hasFollowingContent && unrecovered > 0
                    let isAutoExpandCandidate = OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
                        stepDisplayMode: stepDisplayMode,
                        isLiveActive: isSegLiveActive,
                        hasFollowingContent: hasFollowingContent,
                        isLastVisibleSegment: isLastVisible,
                        isLastTurn: isLastTurn,
                        itemCount: items.count
                    )
                    let isThoughtOnly = OrbitStageFoldLogic.isThoughtOnlyGroup(
                        items,
                        actionSteps: summary.counts.actionSteps
                    )
                    let groupDurationMs: Int64? = {
                        if isThoughtOnly { return nil }
                        let total = max(0, workDurationMs ?? 0) + max(0, thoughtDurationMs ?? 0)
                        return total > 0 ? total : nil
                    }()
                    let settled = OrbitStageFoldLogic.settledSummary(
                        items: items,
                        rawSummaryLabel: summary.label,
                        itemCount: items.count,
                        isThoughtOnly: isThoughtOnly,
                        thoughtDurationMs: thoughtDurationMs,
                        effectiveWorkDurationMs: groupDurationMs,
                        isWorkedOnlyFoldable: effectiveFoldHint?.isWorkedOnlyFoldable ?? false
                    )

                    LiveStepGroupView(
                        selectedHostId: selectedHostId,
                        activeCwd: activeCwd,
                        expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                        expandFirstStepByDefault: expandFirstStepByDefault,
                        actions: actions,
                        segmentKey: segKey,
                        items: items,
                        summary: summary,
                        settledLabel: settled.label,
                        settledDurationMs: nil,
                        labelIncludesDuration: settled.includesDuration,
                        unrecoveredFailureCountOverride: unrecovered,
                        fallbackLiveLabel: turn.workSummaryLiveLabel,
                        fallbackLiveDetail: turn.workSummaryLiveDetail,
                        startedAtMs: segStartedAtMs ?? turn.startedAtMs,
                        latestActivityMs: segLatestActivityMs,
                        isHostOnline: isHostOnline,
                        stepDisplayMode: stepDisplayMode,
                        keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                        isAutoExpandCandidate: isAutoExpandCandidate,
                        isLiveActive: isSegLiveActive,
                        showInlineDiffStat: isTurnActive,
                        foldHint: effectiveFoldHint,
                        userExpanded: Binding(
                            get: { segmentUserExpanded[segKey] },
                            set: { next in
                                segmentUserExpanded[segKey] = next
                            }
                        )
                    )
                    .equatable()
                    .id(segKey)

                case let .assistantMessage(_, item):
                    if case let .assistantMessage(_, _, text, isMsgStreaming, blocks, _) = item {
                        assistantMarkdownBlock(text: text, blocks: blocks, streaming: isMsgStreaming)
                    }

                case let .agentMessage(_, item):
                    if case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, event, displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent, text, permissionContext, deliveryStatus, _, _, queuedAtMs, dispatchedAtMs, settledAtMs, visibility, cleanText, blocks, timestampMs) = item,
                       visibility != .hidden || (isPersonalAgentSession && permissionContext == nil && kind != .heartbeat) {
                        let resolvedSourceAgentId = displaySourceAgentId ?? sourceAgentId
                        let resolvedSourceHostId = displaySourceHostId ?? sourceHostId
                        let resolvedSourceTitle = displaySourceTitle ?? sourceTitle
                        let resolvedEvent = displayEvent ?? event
                        let resolvedBody = cleanText ?? text
                        if isPersonalAgentSession && permissionContext == nil && kind != .heartbeat {
                            VStack(alignment: .leading, spacing: 4) {
                                PersonalAgentReportHeaderView(
                                    selectedHostId: selectedHostId,
                                    sourceHostId: resolvedSourceHostId,
                                    sourceAgentId: resolvedSourceAgentId,
                                    sourceTitle: resolvedSourceTitle,
                                    event: resolvedEvent,
                                    text: resolvedBody,
                                    hostName: reportHostName(sourceHostId: resolvedSourceHostId),
                                    actions: actions
                                )
                                PersonalAgentReportDetailDisclosure(
                                    selectedHostId: selectedHostId,
                                    sourceHostId: resolvedSourceHostId,
                                    sourceAgentId: resolvedSourceAgentId,
                                    sourceTitle: resolvedSourceTitle,
                                    text: resolvedBody,
                                    actions: actions
                                )
                            }
                        } else if visibility == .directPromptBubble && permissionContext == nil {
                            DelegatedDirectiveCardView(
                                selectedHostId: selectedHostId,
                                actions: actions,
                                sourceHostId: resolvedSourceHostId,
                                sourceAgentId: resolvedSourceAgentId,
                                sourceTitle: resolvedSourceTitle,
                                text: resolvedBody,
                                rawText: text,
                                blocks: blocks,
                                timestampMs: timestampMs,
                                deliveryStatus: deliveryStatus
                            )
                        } else {
                            AgentMessageCardView(
                                selectedHostId: selectedHostId,
                                actions: actions,
                                kind: kind,
                                sourceAgentId: resolvedSourceAgentId,
                                sourceHostId: resolvedSourceHostId,
                                sourceTitle: resolvedSourceTitle,
                                event: resolvedEvent,
                                text: resolvedBody,
                                permissionContext: permissionContext,
                                isPermissionStillLive: permissionContext.map { livePendingPermissionIds.contains($0.permissionRequestId) } ?? false,
                                deliveryStatus: deliveryStatus,
                                queuedAtMs: queuedAtMs,
                                dispatchedAtMs: dispatchedAtMs,
                                settledAtMs: settledAtMs,
                                blocks: blocks,
                                timestampMs: timestampMs
                            )
                        }
                    }

                case let .notice(_, item):
                    if case let .notice(_, level, message, retry, _) = item {
                        TurnNoticeRow(level: level, message: message, retry: retry)
                    }

                case let .compaction(segKey, label):
                    if OrbitStageParityLogic.isLiveCompactionSegment(key: segKey, label: label) {
                        if isTurnActive {
                            InlineCompactingActivityView(
                                startedAtMs: turn.trailingActivityStartedAtMs ?? turn.latestActivityMs ?? turn.startedAtMs,
                                isHostOnline: isHostOnline
                            )
                        }
                    } else {
                        compactionDivider(label: OrbitStageLocalization.localizeCompactionLabel(label))
                    }

                case let .wakeup(_, label):
                    compactionDivider(
                        label: OrbitStageLocalization.localizeWakeupLabel(label),
                        icon: OrbitStageParityLogic.wakeupSymbol
                    )
                }
            }
        }
    }

    // MARK: - Compaction Divider

    private func compactionDivider(label: String, icon: String = OrbitStageParityLogic.compactionSymbol) -> some View {
        CompactionDividerView(label: label, icon: icon)
    }

    // MARK: - Utilities

    private func resolvedAssistantText(text: String, blocks: [FfiRichBlock]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return trimmed
        }
        var parts: [String] = []
        for block in blocks {
            switch block {
            case let .heading(_, spans),
                 let .paragraph(spans),
                 let .listItem(_, _, _, _, spans),
                 let .blockQuote(spans):
                let joined = spans.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    parts.append(joined)
                }
            case let .codeBlock(_, rawCode, _, _, _):
                let cleanCode = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanCode.isEmpty {
                    parts.append(cleanCode)
                }
            case let .mathBlock(tex, _, _, _):
                let cleanTex = tex.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanTex.isEmpty {
                    parts.append("$$\n\(cleanTex)\n$$")
                }
            case let .media(url, alt, _, _):
                let cleanAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
                parts.append(cleanAlt.isEmpty ? url : "\(cleanAlt) (\(url))")
            case let .table(_, headers, rows):
                var tableLines: [String] = []
                let headerLine = headers
                    .map { $0.spans.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
                    .joined(separator: " | ")
                if !headerLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    tableLines.append(headerLine)
                }
                for row in rows {
                    let rowLine = row.cells
                        .map { $0.spans.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
                        .joined(separator: " | ")
                    if !rowLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        tableLines.append(rowLine)
                    }
                }
                if !tableLines.isEmpty {
                    parts.append(tableLines.joined(separator: "\n"))
                }
            case .horizontalRule:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }
}

private extension FfiTurnLiveSegment {
    var segmentKey: String {
        switch self {
        case let .stepGroup(key, _, _, _, _, _, _, _, _, _, _, _): return key
        case let .assistantMessage(key, _): return key
        case let .agentMessage(key, _): return key
        case let .notice(key, _): return key
        case let .compaction(key, _): return key
        case let .wakeup(key, _): return key
        }
    }
}

// MARK: - Rewind Preview Confirmation Dialog (H-15)

struct OrbitRewindRequest: Identifiable, Equatable {
    let hostId: String?
    let agentId: String?
    let seq: UInt64
    let promptText: String

    var id: String { "\(hostId ?? "")::\(agentId ?? "")::\(seq)::\(promptText.hashValue)" }
}

struct OrbitRewindConfirmationModifier: ViewModifier {
    @Binding var request: OrbitRewindRequest?
    let actions: StageTurnActions

    @State private var preview: FfiRewindPreview? = nil
    @State private var isLoadingPreview: Bool = false
    @State private var previewFailed: Bool = false

    private var isDialogPresented: Binding<Bool> {
        Binding(
            get: { request != nil },
            set: { presented in
                if !presented {
                    request = nil
                    preview = nil
                    isLoadingPreview = false
                    previewFailed = false
                }
            }
        )
    }

    private var affectedFileCount: Int {
        preview?.files.count ?? 0
    }

    private var canRestoreFiles: Bool {
        guard let preview else { return false }
        return !preview.files.isEmpty || preview.checkpointKind != .none
    }

    private var dialogMessage: String {
        if isLoadingPreview && preview == nil {
            return OrbitL10n.tr("Checking affected files… Messages after this turn will be removed and your prompt will return to the composer.")
        }
        if let preview {
            if !preview.files.isEmpty {
                let conflictNote: String = {
                    if preview.externalConflicts.isEmpty { return "" }
                    if preview.externalConflicts.count == 1 {
                        return " " + OrbitL10n.tr("(1 external file conflict detected.)")
                    }
                    return " " + OrbitL10n.fmt("(%d external file conflicts detected.)", preview.externalConflicts.count)
                }()
                if preview.files.count == 1 {
                    return OrbitL10n.tr("1 changed file can be restored. Messages after this turn will be removed and your prompt will return to the composer.") + conflictNote
                }
                return OrbitL10n.fmt("%d changed files can be restored. Messages after this turn will be removed and your prompt will return to the composer.", preview.files.count) + conflictNote
            }
            return OrbitL10n.tr("No workspace file changes to restore. Messages after this turn will be removed and your prompt will return to the composer.")
        }
        if previewFailed {
            return OrbitL10n.tr("Could not inspect file checkpoints. You can still undo messages only, and your prompt will return to the composer.")
        }
        return OrbitL10n.tr("Messages after this turn will be removed and your prompt will return to the composer.")
    }

    private var restoreFilesButtonTitle: String {
        if affectedFileCount == 1 {
            return OrbitL10n.tr("Undo & restore 1 file")
        } else if affectedFileCount > 1 {
            return OrbitL10n.fmt("Undo & restore %d files", affectedFileCount)
        }
        return OrbitL10n.tr("Undo & restore files")
    }

    func body(content: Content) -> some View {
        content
            .task(id: request?.id) {
                guard let current = request else {
                    preview = nil
                    isLoadingPreview = false
                    previewFailed = false
                    return
                }
                guard actions.matchesScope(hostId: current.hostId, agentId: current.agentId) else {
                    request = nil
                    preview = nil
                    isLoadingPreview = false
                    previewFailed = false
                    return
                }
                preview = nil
                previewFailed = false
                isLoadingPreview = true
                let outcome = await actions.previewRewindAgent(
                    toSeq: current.seq,
                    expectedHostId: current.hostId,
                    expectedAgentId: current.agentId
                )
                guard !Task.isCancelled, request?.id == current.id else { return }
                switch outcome {
                case let .success(loaded):
                    preview = loaded
                    previewFailed = false
                case .stale:
                    request = nil
                    preview = nil
                    previewFailed = false
                case .failure:
                    preview = nil
                    previewFailed = true
                }
                isLoadingPreview = false
            }
            .confirmationDialog(
                OrbitL10n.tr("Undo to this message?"),
                isPresented: isDialogPresented,
                titleVisibility: .visible
            ) {
                if let current = request {
                    Button(OrbitL10n.tr("Undo messages")) {
                        actions.rewindAgent(
                            toBeforeSeq: current.seq,
                            restoreFiles: false,
                            originalPromptText: current.promptText,
                            expectedHostId: current.hostId,
                            expectedAgentId: current.agentId
                        )
                        request = nil
                    }
                    if canRestoreFiles {
                        Button(restoreFilesButtonTitle, role: .destructive) {
                            actions.rewindAgent(
                                toBeforeSeq: current.seq,
                                restoreFiles: true,
                                originalPromptText: current.promptText,
                                expectedHostId: current.hostId,
                                expectedAgentId: current.agentId
                            )
                            request = nil
                        }
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    request = nil
                }
            } message: {
                Text(dialogMessage)
            }
    }
}

// MARK: - Compaction / Wakeup Divider

struct CompactionDividerView: View, Equatable {
    let label: String
    var icon: String = OrbitStageParityLogic.compactionSymbol

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: CompactionDividerView, rhs: CompactionDividerView) -> Bool {
        lhs.label == rhs.label && lhs.icon == rhs.icon
    }

    var body: some View {
        let resolvedLabel = label.isEmpty ? OrbitL10n.tr("Context compacted") : label
        HStack(spacing: 10) {
            OrbitHairline()
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .opacity(0.75)
                    .accessibilityHidden(true)
                Text(resolvedLabel)
                    .font(OrbitTypography.meta(.regular))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            .foregroundStyle(palette.fgMuted)
            .layoutPriority(1)
            OrbitHairline()
        }
        .padding(.vertical, OrbitSpacing.sm)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(resolvedLabel)
    }
}

// MARK: - Single-Thought Direct Body (1-Tap Expand Parity, H-17)

struct SingleThoughtDirectBodyView: View, Equatable {
    let text: String

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: SingleThoughtDirectBodyView, rhs: SingleThoughtDirectBodyView) -> Bool {
        lhs.text == rhs.text
    }

    var body: some View {
        let cleanBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanBody.isEmpty {
            let bodyKey = ThinkingRenderCache.cacheKey(
                for: cleanBody,
                isDark: palette.isDark,
                dynamicTypeSize: dynamicTypeSize
            )
            let bodyAttr = ThinkingRenderCache.attributedString(
                for: cleanBody,
                isDark: palette.isDark,
                dynamicTypeSize: dynamicTypeSize,
                foregroundColor: UIColor(palette.fgSecondary)
            )
            OrbitSelectableTextView(
                attributedText: bodyAttr,
                stretchesToProposedWidth: true,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                cacheKey: bodyKey
            )
            .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                OrbitHairline(axis: .vertical)
                    .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                    .padding(.vertical, 4)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Quiet Turn Footer (Settled Icon Actions + Timestamp — Hidden While Active to Match Desktop)

struct TurnFooterView: View {
    let isTurnActive: Bool
    let startedAtMs: Int64?
    let completedAtMs: Int64?
    var turnDurationMs: Int64? = nil
    var workDurationMs: Int64? = nil
    var thoughtDurationMs: Int64? = nil
    let replyText: String?
    var isGitRepo: Bool = false
    var isForkFromEarlierTurn: Bool = false
    let onCopy: (String) -> Void
    var onQuote: ((String) -> Void)? = nil
    var onFork: ((_ worktree: Bool) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var hasSettledContent: Bool {
        replyText != nil || completedAtMs != nil
    }

    private var hasLeadingActionButtons: Bool {
        replyText != nil || onFork != nil
    }

    private var compactDurationBadge: String? {
        if let total = turnDurationMs, total > 0 {
            return total >= 1_000
                ? OrbitFormatters.formatStageDuration(total)
                : OrbitFormatters.formatDurationCompact(UInt64(total))
        }
        let work = max(0, workDurationMs ?? 0)
        let thought = max(0, thoughtDurationMs ?? 0)
        let sum = work + thought
        if sum > 0 {
            return sum >= 1_000
                ? OrbitFormatters.formatStageDuration(sum)
                : OrbitFormatters.formatDurationCompact(UInt64(sum))
        }
        return nil
    }

    private func triggerCopy(_ reply: String) {
        onCopy(reply)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
        }
    }

    var body: some View {
        // Desktop parity (`TurnFooter` in `stream-stage.tsx`):
        // Never render a bottom `• MM:SS` pending footer while a turn is active;
        // live elapsed duration is shown inline inside the active step disclosure instead.
        if !isTurnActive && hasSettledContent {
            HStack(spacing: 0) {
                if let reply = replyText {
                    Button {
                        triggerCopy(reply)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgSecondary.opacity(0.78))
                            .orbitSymbolReplaceTransition()
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Reply") : OrbitL10n.tr("Copy Assistant Reply"))

                    if let onQuote {
                        Button {
                            onQuote(reply)
                        } label: {
                            Image(systemName: "text.quote")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Quote Reply into Composer"))
                    }
                }

                if let onFork {
                    let forkTitle = isForkFromEarlierTurn
                        ? OrbitL10n.tr("Fork from Here")
                        : OrbitL10n.tr("Fork")
                    if isGitRepo {
                        Menu {
                            Section(forkTitle) {
                                Button {
                                    onFork(false)
                                } label: {
                                    Label(OrbitL10n.tr("Fork"), systemImage: "arrow.triangle.branch")
                                }
                                Button {
                                    onFork(true)
                                } label: {
                                    Label(OrbitL10n.tr("Fork in Worktree"), systemImage: "folder.badge.plus")
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(forkTitle)
                    } else {
                        Button {
                            onFork(false)
                        } label: {
                            Image(systemName: "arrow.triangle.branch")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(forkTitle)
                    }
                }

                if let completedMs = completedAtMs {
                    RelativeTimestampText(timestampMs: completedMs)
                        .padding(.leading, hasLeadingActionButtons ? 2 : 0)
                }

                if let dur = compactDurationBadge {
                    Text(completedAtMs != nil ? "· \(dur)" : dur)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.leading, completedAtMs != nil ? 4 : (hasLeadingActionButtons ? 2 : 0))
                }

                Spacer(minLength: 0)
            }
            .padding(.leading, hasLeadingActionButtons ? -14 : 0)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .onDisappear {
                copyResetTask?.cancel()
                copyResetTask = nil
            }
        }
    }
}

struct InlineLiveElapsedText: View {
    let startedAtMs: Int64?
    var latestActivityMs: Int64? = nil
    var isHostOnline: Bool = true
    var showIdleHint: Bool = false

    @Environment(\.orbitPalette) private var palette
    @State private var fallbackStartDate = Date()

    var body: some View {
        let startDate = startedAtMs.map { Date(timeIntervalSince1970: Double($0) / 1000.0) } ?? fallbackStartDate

        TimelineView(.periodic(from: .now, by: 1)) { context in
            let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince1970)
            let elapsedMs = max(0, OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince(startDate)))
            let compact = elapsedMs >= 1000
                ? OrbitFormatters.formatStageDuration(elapsedMs)
                : nil
            let idleMs = latestActivityMs.map { max(0, nowMs - $0) } ?? 0

            HStack(spacing: 6) {
                if let compact {
                    Text(compact)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if !isHostOnline {
                    Text("· \(OrbitL10n.tr("Offline"))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.warning)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if showIdleHint && idleMs >= 25_000 {
                    Text("· \(OrbitL10n.tr("waiting for response"))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted.opacity(0.85))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }
}

struct InlineCompactingActivityView: View {
    let startedAtMs: Int64?
    var isHostOnline: Bool = true

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.compactionSymbol,
                isActive: true,
                color: palette.fgSecondary
            )
            .frame(width: 16, alignment: .center)
            Text(OrbitL10n.tr("Compacting context…"))
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            InlineLiveElapsedText(
                startedAtMs: startedAtMs,
                latestActivityMs: nil,
                isHostOnline: isHostOnline
            )
            .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct InlineTrailingActivityView: View {
    let label: String
    let startedAtMs: Int64?
    var isHostOnline: Bool = true

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.thinkingSymbol,
                isActive: true,
                color: palette.fgSecondary
            )
            .frame(width: 16, alignment: .center)
            Text(label)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
            InlineLiveElapsedText(
                startedAtMs: startedAtMs,
                latestActivityMs: nil,
                isHostOnline: isHostOnline
            )
            .layoutPriority(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct RelativeTimestampText: View {
    let timestampMs: Int64

    @Environment(\.orbitPalette) private var palette
    @State private var expiredPastOneHour = false

    /// Shared epoch origin so every visible timestamp ticks in a single coalesced 30s frame.
    private static let alignedEpoch = Date(timeIntervalSince1970: 0)

    private var needsLiveRefresh: Bool {
        guard !expiredPastOneHour else { return false }
        let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: Date().timeIntervalSince1970)
        return (nowMs - timestampMs) < 3_600_000
    }

    var body: some View {
        if needsLiveRefresh {
            TimelineView(.periodic(from: Self.alignedEpoch, by: 30)) { context in
                let nowMs = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: context.date.timeIntervalSince1970)
                Text(OrbitFormatters.relativeTimeLabel(timestampMs: timestampMs, nowMs: nowMs))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary.opacity(0.78))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .onChange(of: nowMs - timestampMs >= 3_600_000) { passed in
                        if passed && !expiredPastOneHour {
                            expiredPastOneHour = true
                        }
                    }
            }
        } else {
            Text(OrbitFormatters.relativeTimeLabel(timestampMs: timestampMs))
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary.opacity(0.78))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

// MARK: - Turn-End Aggregated Diff Pill (`Edited foo.rs +12 -4 Review ›` / `N files changed`)

struct TurnChangesBarView: View, Equatable {
    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let onOpenDiff: (String?) -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: TurnChangesBarView, rhs: TurnChangesBarView) -> Bool {
        lhs.cwd == rhs.cwd && lhs.diffs == rhs.diffs
    }

    var body: some View {
        let primaryPath = diffs.first?.path
        let totalAdd = diffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.additions) }
        let totalDel = diffs.reduce(UInt32(0)) { OrbitNumericSafety.saturatingAdd($0, $1.deletions) }

        let iconName: String = {
            if diffs.count == 1, let p = primaryPath {
                return OrbitFormatters.semanticFileIcon(for: OrbitFormatters.shortPath(p))
            }
            return "chevron.left.forwardslash.chevron.right"
        }()

        let titleLabel: String = {
            if diffs.count == 1, let p = primaryPath {
                return OrbitL10n.fmt("Edited %@", OrbitFormatters.stripWorkspacePrefix(p, cwd: cwd))
            }
            return OrbitL10n.fmt("%d files changed", diffs.count)
        }()

        let a11ySummary: String = {
            var parts = [titleLabel]
            if totalAdd > 0 { parts.append("+\(totalAdd)") }
            if totalDel > 0 { parts.append("-\(totalDel)") }
            parts.append(OrbitL10n.tr("overview.review", defaultValue: "Review"))
            return parts.joined(separator: ", ")
        }()

        Button {
            onOpenDiff(primaryPath)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)

                Text(titleLabel)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()

                if totalAdd > 0 || totalDel > 0 {
                    HStack(spacing: 4) {
                        if totalAdd > 0 {
                            Text("+\(totalAdd)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.added)
                                .monospacedDigit()
                        }
                        if totalDel > 0 {
                            Text("-\(totalDel)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.removed)
                                .monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("overview.review", defaultValue: "Review"))
                        .font(OrbitTypography.meta(.regular))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(palette.isDark ? palette.elevated : palette.canvas)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
            .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(a11ySummary)
    }
}

// MARK: - User Prompt Bubble (Soft Surface, Inline Slash Prefix, Wrapping Chips, Fade Collapse)

private struct PromptPresentation {
    let cleanText: String
    let badges: [FfiPromptBadge]
    let sanitizedLegacy: Bool
}

private let legacyPlanPrefix =
    "Analyze the relevant codebase and propose a concise step-by-step plan before making edits:"
private let legacyReviewPrompt =
    "Review the uncommitted working tree changes for bugs, edge cases, and architectural consistency."

private enum PromptRegexCache {
    static let attachedImage = try? NSRegularExpression(
        pattern: #"^Attached image file:\s*`([^`]+)`\s*$"#,
        options: [.anchorsMatchLines]
    )
    static let referencedFiles = try? NSRegularExpression(
        pattern: #"^Referenced workspace files:\s*(.+)$"#,
        options: [.anchorsMatchLines]
    )
    static let backtickItem = try? NSRegularExpression(pattern: #"`@?([^`]+)`"#)
    static let gitDiffBlock = try? NSRegularExpression(
        pattern: #"^>\s*(Working Tree Diff|Staged Diff):\r?\n```diff\r?\n[\s\S]*?\r?\n```\s*$"#,
        options: [.anchorsMatchLines]
    )
    static let gitDiffContext = try? NSRegularExpression(
        pattern: #"^>\s*Context:\s*Inspect (staged|working tree) git changes\.\s*$"#,
        options: [.anchorsMatchLines, .caseInsensitive]
    )
    static let terminalBlock = try? NSRegularExpression(
        pattern: #"^>\s*([^:\r\n]*lines):\r?\n```text\r?\n[\s\S]*?\r?\n```\s*$"#,
        options: [.anchorsMatchLines]
    )
    static let referenceQuote = try? NSRegularExpression(
        pattern: #"^>\s*Reference\s*`([^`]+)`:\r?\n```[\s\S]*?\r?\n```\s*$"#,
        options: [.anchorsMatchLines]
    )
}

private final class PromptPresentationBox: NSObject {
    let value: PromptPresentation
    init(_ value: PromptPresentation) { self.value = value }
}

private enum UserPromptRenderCache {
    static let presentations: NSCache<NSString, PromptPresentationBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, PromptPresentationBox>()
        c.countLimit = 512
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()
    static let attributedStrings: NSCache<NSString, NSAttributedString> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 512
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()
}

private final class ParsedMarkdownBlocksBox: NSObject {
    let blocks: [FfiRichBlock]
    init(_ blocks: [FfiRichBlock]) { self.blocks = blocks }
}

private enum AgentMessageMarkdownCache {
    static let blocks: NSCache<NSString, ParsedMarkdownBlocksBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, ParsedMarkdownBlocksBox>()
        c.countLimit = 128
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    static func cacheKey(for text: String) -> String {
        "agmd:\(text.utf8.count):\(text.hashValue):\(text.prefix(16)):\(text.suffix(12))"
    }
}

private enum TurnNoticeRenderCache {
    static let attributedStrings: NSCache<NSString, NSAttributedString> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 256
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()
}

private final class ReportMarkdownBox: NSObject {
    let cleanBody: String
    let attributed: AttributedString?
    init(cleanBody: String, attributed: AttributedString?) {
        self.cleanBody = cleanBody
        self.attributed = attributed
    }
}

private enum PersonalAgentReportRenderCache {
    static let details: NSCache<NSString, ReportMarkdownBox> = {
        StageTurnRenderCacheEvictor.install()
        let c = NSCache<NSString, ReportMarkdownBox>()
        c.countLimit = 128
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()
}

private func extractUserPromptPresentation(
    text: String,
    badges: [FfiPromptBadge]
) -> PromptPresentation {
    if !badges.isEmpty {
        return PromptPresentation(
            cleanText: text.trimmingCharacters(in: .whitespacesAndNewlines),
            badges: badges,
            sanitizedLegacy: false
        )
    }

    let cacheKey = "\(text.hashValue):\(text.utf8.count):\(text.prefix(24)):\(text.suffix(16))" as NSString
    if let hit = UserPromptRenderCache.presentations.object(forKey: cacheKey) {
        return hit.value
    }

    var working = text
    var inferred: [FfiPromptBadge] = []
    var sanitized = false

    func stripRegex(_ regex: NSRegularExpression?, handler: ([String]) -> Void) {
        guard let regex else { return }
        let full = NSRange(working.startIndex..<working.endIndex, in: working)
        let matches = regex.matches(in: working, options: [], range: full)
        guard !matches.isEmpty else { return }
        sanitized = true
        for match in matches {
            var groups: [String] = []
            for idx in 1..<match.numberOfRanges {
                if let r = Range(match.range(at: idx), in: working) {
                    groups.append(String(working[r]))
                }
            }
            handler(groups)
        }
        for match in matches.reversed() {
            if let r = Range(match.range, in: working) {
                working.removeSubrange(r)
            }
        }
    }

    stripRegex(PromptRegexCache.attachedImage) { groups in
        if let raw = groups.first {
            let name = raw.split(separator: "/").last.map(String.init) ?? raw
            inferred.append(FfiPromptBadge(kind: "image", label: name, path: raw))
        }
    }

    stripRegex(PromptRegexCache.referencedFiles) { groups in
        if let listStr = groups.first,
           let itemRegex = PromptRegexCache.backtickItem {
            let range = NSRange(listStr.startIndex..<listStr.endIndex, in: listStr)
            for match in itemRegex.matches(in: listStr, range: range) {
                if let r = Range(match.range(at: 1), in: listStr) {
                    let raw = String(listStr[r])
                    let name = raw.split(separator: "/").last.map(String.init) ?? raw
                    inferred.append(FfiPromptBadge(kind: "file", label: name, path: raw))
                }
            }
        }
    }

    stripRegex(PromptRegexCache.gitDiffBlock) { groups in
        if let label = groups.first {
            inferred.append(FfiPromptBadge(kind: "git_diff", label: label, path: nil))
        }
    }

    stripRegex(PromptRegexCache.gitDiffContext) { groups in
        let isStaged = groups.first?.lowercased() == "staged"
        inferred.append(FfiPromptBadge(kind: "git_diff", label: isStaged ? "Staged Diff" : "Working Tree Diff", path: nil))
    }

    stripRegex(PromptRegexCache.terminalBlock) { groups in
        if let label = groups.first {
            inferred.append(FfiPromptBadge(kind: "terminal", label: label.trimmingCharacters(in: .whitespaces), path: nil))
        }
    }

    stripRegex(PromptRegexCache.referenceQuote) { groups in
        if let loc = groups.first {
            let shortLoc = loc.split(separator: "/").last.map(String.init) ?? loc
            inferred.append(FfiPromptBadge(kind: "quote", label: shortLoc, path: loc))
        }
    }

    working = working.trimmingCharacters(in: .whitespacesAndNewlines)

    if working.hasPrefix(legacyPlanPrefix) {
        sanitized = true
        inferred.insert(FfiPromptBadge(kind: "slash", label: "/plan", path: nil), at: 0)
        working = String(working.dropFirst(legacyPlanPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    } else if working == legacyReviewPrompt {
        sanitized = true
        inferred.insert(FfiPromptBadge(kind: "slash", label: "/review", path: nil), at: 0)
        working = ""
    }

    let result = PromptPresentation(cleanText: working, badges: inferred, sanitizedLegacy: sanitized)
    UserPromptRenderCache.presentations.setObject(PromptPresentationBox(result), forKey: cacheKey)
    return result
}

private struct WrappingHStackLayout: Layout {
    var spacing: CGFloat = 6

    struct Cache {
        var lastMaxWidth: CGFloat?
        var sizes: [CGSize] = []
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.lastMaxWidth = nil
        cache.sizes.removeAll(keepingCapacity: true)
    }

    private func measure(maxWidth: CGFloat, subviews: Subviews, cache: inout Cache) -> [CGSize] {
        let widthKey = maxWidth.isFinite ? (maxWidth * 2).rounded() / 2 : CGFloat.infinity
        if cache.lastMaxWidth == widthKey && cache.sizes.count == subviews.count {
            return cache.sizes
        }
        let proposal = ProposedViewSize(width: maxWidth.isFinite ? maxWidth : nil, height: nil)
        var measured: [CGSize] = []
        measured.reserveCapacity(subviews.count)
        for subview in subviews {
            var size = subview.sizeThatFits(proposal)
            if maxWidth.isFinite, size.width > maxWidth {
                size.width = maxWidth
            }
            measured.append(size)
        }
        cache.lastMaxWidth = widthKey
        cache.sizes = measured
        return measured
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let sizes = measure(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for size in sizes {
            if x > 0 && x + size.width > maxWidth {
                usedWidth = max(usedWidth, max(0, x - spacing))
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        usedWidth = max(usedWidth, max(0, x - spacing))
        return CGSize(width: min(usedWidth, maxWidth), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let maxWidth = max(1, bounds.width)
        let sizes = measure(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        var rows: [[(subview: LayoutSubview, size: CGSize)]] = []
        var currentRow: [(subview: LayoutSubview, size: CGSize)] = []
        var currentWidth: CGFloat = 0

        for (idx, subview) in subviews.enumerated() {
            let size = sizes[idx]
            let needed = currentRow.isEmpty ? size.width : currentWidth + spacing + size.width
            if !currentRow.isEmpty && needed > maxWidth {
                rows.append(currentRow)
                currentRow = [(subview, size)]
                currentWidth = size.width
            } else {
                currentRow.append((subview, size))
                currentWidth = needed
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }

        var y = bounds.minY
        for row in rows {
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for item in row {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += rowHeight + spacing
        }
    }
}

struct UserPromptBubbleView: View {
    let text: String
    let badges: [FfiPromptBadge]
    var displayText: String? = nil
    var slashDirective: String? = nil
    var inferredBadges: [FfiPromptBadge] = []
    var blocks: [FfiRichBlock] = []
    var timestampMs: Int64? = nil
    var hostId: String? = nil
    var cwd: String = ""
    var isBusy: Bool = false
    var onCopy: (() -> Void)? = nil
    var onRewind: (() -> Void)? = nil
    var onOpenFileLink: ((String, Int?, Int?) -> Void)? = nil
    var onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil
    var imageReader: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?)? = nil
    var onOpenProvenanceSource: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var isExpanded = false
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var presentation: PromptPresentation {
        if let rustDisplay = displayText {
            var resolvedBadges = badges.isEmpty ? inferredBadges : badges
            if let dir = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty,
               !resolvedBadges.contains(where: { $0.kind == "slash" && $0.label.caseInsensitiveCompare(dir) == .orderedSame }) {
                resolvedBadges.insert(FfiPromptBadge(kind: "slash", label: dir, path: nil), at: 0)
            }
            let sanitized = rustDisplay != text.trimmingCharacters(in: .whitespacesAndNewlines)
                || (badges.isEmpty && !resolvedBadges.isEmpty)
            return PromptPresentation(cleanText: rustDisplay, badges: resolvedBadges, sanitizedLegacy: sanitized)
        }
        return extractUserPromptPresentation(text: text, badges: badges)
    }

    private var slashBadge: FfiPromptBadge? {
        presentation.badges.first(where: { $0.kind == "slash" })
    }

    private var provenanceBadge: FfiPromptBadge? {
        presentation.badges.first(where: {
            $0.kind == "source" || $0.kind == "provenance" || $0.kind == "channel"
        })
    }

    private var imageBadges: [FfiPromptBadge] {
        presentation.badges.filter { $0.kind == "image" && ($0.path?.isEmpty == false) }
    }

    private var attachmentBadges: [FfiPromptBadge] {
        presentation.badges.filter { badge in
            if badge.kind == "slash" || badge.kind == "source" || badge.kind == "provenance" || badge.kind == "channel" {
                return false
            }
            if badge.kind == "image" && (badge.path?.isEmpty == false) && imageReader != nil {
                return false
            }
            return true
        }
    }

    private var galleryItems: [OrbitPromptImageGalleryItem] {
        let resolvedHostId = hostId ?? ""
        return imageBadges.enumerated().compactMap { idx, badge in
            guard let path = badge.path, !path.isEmpty else { return nil }
            let label = badge.label.isEmpty ? OrbitFormatters.shortPath(path) : badge.label
            return OrbitPromptImageGalleryItem(
                index: idx,
                path: path,
                label: label,
                hostId: resolvedHostId,
                cwd: cwd
            )
        }
    }

    private var shouldCollapse: Bool {
        let clean = presentation.cleanText
        return clean.count > 420 || orbitExceedsLineLimit(clean, maxLines: 8)
    }

    private var bubbleFill: Color {
        palette.elevated
    }

    private var hasRichMarkdownBlocks: Bool {
        guard !presentation.sanitizedLegacy && !blocks.isEmpty else { return false }
        if blocks.count > 1 { return true }
        guard let first = blocks.first else { return false }
        switch first {
        case let .paragraph(spans):
            return spans.contains { $0.bold || $0.italic || $0.strikethrough || $0.inlineCode || $0.linkUrl != nil }
        case .heading, .listItem, .blockQuote, .codeBlock, .table, .horizontalRule, .mathBlock, .media:
            return true
        }
    }

    private var hasBubbleContent: Bool {
        !attachmentBadges.isEmpty || slashBadge != nil || !presentation.cleanText.isEmpty
    }

    private var hasActionBar: Bool {
        timestampMs != nil || onCopy != nil || (!isBusy && onRewind != nil)
    }

    var body: some View {
        HStack {
            Spacer(minLength: 52)

            VStack(alignment: .trailing, spacing: 6) {
                // Optional subtle provenance badge (`From <source>`, H-15)
                if let source = provenanceBadge, !source.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let caption = Text(OrbitL10n.fmt("From %@", source.label))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .padding(.trailing, 4)
                    if let onOpenProvenanceSource {
                        Button(action: onOpenProvenanceSource) {
                            caption
                                .padding(.vertical, 6)
                                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .trailing)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        caption
                    }
                }

                // Right-aligned 56x56pt image thumbnails above the bubble (H-16).
                // Short strips stay flush-trailing matching the user bubble; long strips scroll with trailing anchor on iOS 17+.
                if !galleryItems.isEmpty, let reader = imageReader {
                    let thumbnailRow = HStack(spacing: 8) {
                        ForEach(Array(galleryItems.enumerated()), id: \.element.id) { idx, item in
                            OrbitPromptImageThumbnailView(
                                hostId: item.hostId,
                                cwd: item.cwd,
                                path: item.path,
                                label: item.label,
                                reader: reader
                            ) {
                                onOpenImageGallery?(
                                    PromptImageGalleryPresentation(items: galleryItems, initialIndex: idx)
                                )
                            }
                        }
                    }
                    ViewThatFits(in: .horizontal) {
                        thumbnailRow
                        OrbitHorizontalOverflowScrollView(fadeEdge: orbitPromptStripOverflowFadeEdge) {
                            thumbnailRow
                        }
                        .orbitDefaultTrailingScrollAnchor()
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }

                if hasBubbleContent {
                    VStack(alignment: .leading, spacing: OrbitSpacing.xs + 2) {
                        if !attachmentBadges.isEmpty {
                            WrappingHStackLayout(spacing: 6) {
                                ForEach(Array(attachmentBadges.enumerated()), id: \.offset) { _, badge in
                                    attachmentChip(badge)
                                }
                            }
                        }

                        promptBodyView
                            .overlay(alignment: .bottom) {
                                if shouldCollapse && !isExpanded {
                                    LinearGradient(
                                        colors: [bubbleFill.opacity(0), bubbleFill],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(height: 36)
                                    .allowsHitTesting(false)
                                }
                            }

                        if shouldCollapse {
                            Button {
                                OrbitHaptics.trigger(.light)
                                let nextExpanded = !isExpanded
                                manualDisclosureHandler.notify(expanding: nextExpanded)
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    isExpanded = nextExpanded
                                }
                            } label: {
                                Text(isExpanded ? OrbitL10n.tr("Show less") : OrbitL10n.tr("Show more"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background {
                        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
                        shape
                            .fill(bubbleFill)
                            .overlay {
                                if palette.isDark {
                                    shape.strokeBorder(
                                        LinearGradient(
                                            colors: [Color.white.opacity(0.055), .clear, .clear],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
                                        lineWidth: 0.5
                                    )
                                }
                            }
                            .overlay(
                                shape.strokeBorder(
                                    palette.isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.075),
                                    lineWidth: 0.5
                                )
                            )
                            .shadow(
                                color: Color.black.opacity(palette.isDark ? 0.10 : 0.028),
                                radius: 3,
                                x: 0,
                                y: 1
                            )
                    }
                    .contextMenu {
                        if let onCopy {
                            Button {
                                triggerCopy(onCopy)
                            } label: {
                                Label(OrbitL10n.tr("Copy Prompt"), systemImage: "square.on.square")
                            }
                        }
                        if !isBusy, let onRewind {
                            Button {
                                onRewind()
                            } label: {
                                Label(OrbitL10n.tr("Undo to Here"), systemImage: "arrow.uturn.backward")
                            }
                        }
                    }
                }

                // Quiet right-aligned action bar below bubble: Timestamp + Copy + Undo/Rewind (H-15)
                if hasActionBar {
                    let hasTrailingButtons = onCopy != nil || (!isBusy && onRewind != nil)
                    HStack(spacing: 0) {
                        if let ts = timestampMs {
                            RelativeTimestampText(timestampMs: ts)
                                .padding(.trailing, hasTrailingButtons ? 2 : 0)
                        }

                        if let onCopy {
                            Button {
                                triggerCopy(onCopy)
                            } label: {
                                Image(systemName: copied ? "checkmark" : "square.on.square")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(copied ? palette.direct : palette.fgMuted.opacity(0.85))
                                    .orbitSymbolReplaceTransition()
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(copied ? OrbitL10n.tr("Copied Prompt") : OrbitL10n.tr("Copy Prompt"))
                        }

                        if !isBusy, let onRewind {
                            Button {
                                OrbitHaptics.trigger(.light)
                                onRewind()
                            } label: {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(palette.fgMuted.opacity(0.85))
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(OrbitL10n.tr("Undo to this message"))
                        }
                    }
                    .padding(.trailing, hasTrailingButtons ? -14 : 0)
                }
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func triggerCopy(_ action: () -> Void) {
        action()
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
        }
    }

    @ViewBuilder
    private var promptBodyView: some View {
        let resolved = presentation
        let clean = resolved.cleanText
        let resolvedSlash = resolved.badges.first(where: { $0.kind == "slash" })
        let built = buildUserPromptAttributedString(clean: clean, slashBadge: resolvedSlash)
        if resolvedSlash != nil {
            OrbitSelectableTextView(
                attributedText: built.text,
                stretchesToProposedWidth: false,
                maxLines: shouldCollapse && !isExpanded ? 8 : 0,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                cacheKey: built.cacheKey
            )
        } else if !clean.isEmpty {
            if hasRichMarkdownBlocks && (!shouldCollapse || isExpanded) {
                RichMarkdownView(
                    blocks: blocks,
                    fallbackText: clean,
                    workspaceCwd: cwd,
                    onOpenFileLink: { target in
                        onOpenFileLink?(target.path, target.line, target.endLine)
                    }
                )
            } else {
                OrbitSelectableTextView(
                    attributedText: built.text,
                    stretchesToProposedWidth: false,
                    maxLines: shouldCollapse && !isExpanded ? 8 : 0,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    cacheKey: built.cacheKey
                )
            }
        }
    }

    private func buildUserPromptAttributedString(
        clean: String,
        slashBadge: FfiPromptBadge?
    ) -> (text: NSAttributedString, cacheKey: String) {
        let slashKey = slashBadge.map { "\($0.kind):\($0.label)" } ?? ""
        let dtToken = OrbitDynamicType.cacheToken(for: dynamicTypeSize)
        let keyStr = "up:\(palette.isDark ? 1 : 0):\(dtToken):\(slashKey):\(clean.hashValue):\(clean.utf8.count)"
        let cacheKey = keyStr as NSString
        if let hit = UserPromptRenderCache.attributedStrings.object(forKey: cacheKey) {
            return (hit, keyStr)
        }
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiSecondary = UIColor(palette.fgSecondary)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.bodyLineSpacing
        let bodyFont = OrbitDynamicType.scaledFont(
            size: 15,
            weight: .regular,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize,
            maximumPointSize: 28
        )
        let mediumBodyFont = OrbitDynamicType.scaledFont(
            size: 15,
            weight: .medium,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize,
            maximumPointSize: 28
        )

        let result = NSMutableAttributedString()
        if let slash = slashBadge {
            let slashIcon = badgeIcon(for: slash)
            let slashLabel = slash.label.hasPrefix("/") ? String(slash.label.dropFirst()) : slash.label
            let symSize = OrbitDynamicType.scaledValue(13, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 22)
            let config = UIImage.SymbolConfiguration(pointSize: symSize, weight: .medium)
            if let sym = UIImage(systemName: slashIcon, withConfiguration: config)?
                .withTintColor(uiSecondary, renderingMode: .alwaysOriginal) {
                let attachment = NSTextAttachment()
                attachment.image = sym
                let yOffset = (bodyFont.capHeight - sym.size.height) / 2.0
                attachment.bounds = CGRect(x: 0, y: yOffset, width: sym.size.width, height: sym.size.height)
                result.append(NSAttributedString(attachment: attachment))
            }
            result.append(NSAttributedString(
                string: " \(slashLabel)",
                attributes: [
                    .font: mediumBodyFont,
                    .foregroundColor: uiPrimary,
                    .paragraphStyle: paragraph
                ]
            ))
            if !clean.isEmpty {
                result.append(NSAttributedString(
                    string: " \(clean)",
                    attributes: [
                        .font: bodyFont,
                        .foregroundColor: uiPrimary,
                        .paragraphStyle: paragraph
                    ]
                ))
            }
        } else {
            result.append(NSAttributedString(
                string: clean,
                attributes: [
                    .font: bodyFont,
                    .foregroundColor: uiPrimary,
                    .paragraphStyle: paragraph
                ]
            ))
        }
        UserPromptRenderCache.attributedStrings.setObject(
            result,
            forKey: cacheKey,
            cost: max(64, clean.utf8.count * 2)
        )
        return (result, keyStr)
    }

    @ViewBuilder
    private func attachmentChip(_ badge: FfiPromptBadge) -> some View {
        let isMono = badge.kind == "file" || badge.kind == "quote"
        let chipContent = HStack(spacing: 6) {
            Image(systemName: badgeIcon(for: badge))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
            Text(badge.label)
                .font(isMono ? OrbitTypography.code(.medium) : OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )

        if let rawPath = badge.path, !rawPath.isEmpty,
           (badge.kind == "file" || badge.kind == "quote" || badge.kind == "video" || badge.kind == "audio" || badge.kind == "pdf"),
           let onOpenFileLink {
            Button {
                OrbitHaptics.trigger(.light)
                if let target = OrbitStageLinkLogic.parseFilePathAndLocation(rawPath, workspaceCwd: cwd) {
                    onOpenFileLink(target.path, target.line, target.endLine)
                } else {
                    onOpenFileLink(rawPath, nil, nil)
                }
            } label: {
                chipContent
                    .frame(minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(badge.label)
        } else {
            chipContent
        }
    }

    private func badgeIcon(for badge: FfiPromptBadge) -> String {
        switch badge.kind {
        case "slash":
            switch badge.label {
            case "/plan": return "checklist"
            case "/review": return "doc.text.magnifyingglass"
            case "/compact": return "rectangle.compress.vertical"
            default: return "sparkles"
            }
        case "file":
            return OrbitFormatters.semanticFileIcon(for: badge.label)
        case "git_diff":
            return badge.label.localizedCaseInsensitiveContains("staged") ? "arrow.left.arrow.right" : "doc.badge.plus"
        case "terminal":
            return "terminal"
        case "quote":
            return "text.quote"
        case "image":
            return "photo"
        case "paste":
            let prefix = badge.label.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? ""
            return prefix.contains(".") ? OrbitFormatters.semanticFileIcon(for: prefix) : "doc.text"
        default:
            return "doc.text"
        }
    }
}

// MARK: - Step Group Disclosure & Live Segments

/// Shared geometry tokens for collapsed/expanded step disclosures and vertical trace rails,
/// keeping uniform row pitch across interactive and non-interactive steps (aligned with Desktop & HarmonyOS).
private enum OrbitStepRailMetrics {
    static let iconSlotWidth: CGFloat = 16
    static let iconTextSpacing: CGFloat = 8
    static let headerRowMinHeight: CGFloat = 32
    static let headerRowVerticalPadding: CGFloat = 4
    static let childRowMinHeight: CGFloat = 30
    static let childRowVerticalPadding: CGFloat = 3
    static let childRowSpacing: CGFloat = 2
    /// Hairline sits centered inside the 16pt slot (x = 8pt); child icons start at x = 20pt (12pt gap).
    static let railLeadingInset: CGFloat = 20
    static let railTopPadding: CGFloat = 2
    static let railBottomPadding: CGFloat = 2
    static let railHairlineVerticalInset: CGFloat = 6
    static let detailTopPadding: CGFloat = 3
    static let detailBottomPadding: CGFloat = 6
    static let embeddedCardVerticalPadding: CGFloat = 4
}

struct StepSummaryDisclosureButton: View, Equatable {
    let label: String
    var durationBadge: String? = nil
    let unrecoveredFailureCount: UInt32
    let labelIncludesFailure: Bool
    let isExpanded: Bool
    let showInlineDiffStat: Bool
    let additions: UInt32
    let deletions: UInt32
    let isLiveRunning: Bool
    var isThoughtOnly: Bool = false
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: StepSummaryDisclosureButton, rhs: StepSummaryDisclosureButton) -> Bool {
        lhs.label == rhs.label
            && lhs.durationBadge == rhs.durationBadge
            && lhs.unrecoveredFailureCount == rhs.unrecoveredFailureCount
            && lhs.labelIncludesFailure == rhs.labelIncludesFailure
            && lhs.isExpanded == rhs.isExpanded
            && lhs.showInlineDiffStat == rhs.showInlineDiffStat
            && lhs.additions == rhs.additions
            && lhs.deletions == rhs.deletions
            && lhs.isLiveRunning == rhs.isLiveRunning
            && lhs.isThoughtOnly == rhs.isThoughtOnly
    }

    private var showsLeadingSlot: Bool {
        isLiveRunning || unrecoveredFailureCount > 0 || isThoughtOnly
    }

    private var accessibilitySummary: String {
        var parts = [label]
        if unrecoveredFailureCount > 0 && !labelIncludesFailure {
            parts.append(OrbitL10n.fmt("%d failed", Int(unrecoveredFailureCount)))
        }
        if let dur = durationBadge, !dur.isEmpty {
            parts.append(dur)
        }
        if showInlineDiffStat && (additions > 0 || deletions > 0) {
            if additions > 0 { parts.append("+\(additions)") }
            if deletions > 0 { parts.append("-\(deletions)") }
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: showsLeadingSlot ? 8 : 6) {
                if showsLeadingSlot {
                    Group {
                        if isLiveRunning {
                            OrbitPulsingSymbolView(
                                systemName: OrbitStageParityLogic.thinkingSymbol,
                                isActive: true,
                                color: palette.fgSecondary
                            )
                        } else if unrecoveredFailureCount > 0 {
                            Image(systemName: OrbitStageParityLogic.failureSymbol)
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.danger)
                        } else {
                            Image(systemName: OrbitStageParityLogic.thinkingSymbol)
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                    .frame(width: 16, alignment: .center)
                    .accessibilityHidden(true)
                }

                Text(label)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(labelIncludesFailure ? palette.danger : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .monospacedDigit()

                if unrecoveredFailureCount > 0 && !labelIncludesFailure {
                    Text("· \(OrbitL10n.fmt("%d failed", Int(unrecoveredFailureCount)))")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.danger)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }

                if let dur = durationBadge, !dur.isEmpty {
                    Text("· \(dur)")
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                }

                if showInlineDiffStat && (additions > 0 || deletions > 0) {
                    HStack(spacing: 4) {
                        if additions > 0 {
                            Text("+\(additions)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.added)
                                .monospacedDigit()
                        }
                        if deletions > 0 {
                            Text("-\(deletions)")
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.removed)
                                .monospacedDigit()
                        }
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
                }

                StepDisclosureChevron(isExpanded: isExpanded, opacity: 0.75)

                Spacer(minLength: 0)
            }
            .padding(.vertical, OrbitStepRailMetrics.headerRowVerticalPadding)
            .frame(minHeight: OrbitStepRailMetrics.headerRowMinHeight, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
    }
}

/// Shared inline disclosure chevron rendered immediately after trace/step label & metadata
/// (Desktop `TraceCollapsibleTrigger` parity; pair with trailing `Spacer(minLength: 0)` to keep full-row hit targets).
private struct StepDisclosureChevron: View {
    let isExpanded: Bool
    let opacity: Double

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(palette.fgMuted.opacity(opacity))
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isExpanded)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityHidden(true)
    }
}

struct LiveStepGroupView: View, Equatable {
    let selectedHostId: String?
    let activeCwd: String
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let actions: StageTurnActions
    let segmentKey: String
    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let settledLabel: String?
    let settledDurationMs: Int64?
    let labelIncludesDuration: Bool
    let unrecoveredFailureCountOverride: UInt32?
    let fallbackLiveLabel: String
    let fallbackLiveDetail: String?
    let startedAtMs: Int64?
    let latestActivityMs: Int64?
    let isHostOnline: Bool
    let stepDisplayMode: OrbitStepDisplayMode
    let keepOpenForTrailingFailure: Bool
    let isAutoExpandCandidate: Bool
    let isLiveActive: Bool
    let showInlineDiffStat: Bool
    let foldHint: FfiTurnFoldHint?
    @Binding var userExpanded: Bool?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var holdState: OrbitStepAutoCollapseHoldState
    @State private var autoCollapseTask: Task<Void, Never>? = nil

    private struct AutoCollapseSyncToken: Equatable {
        let segmentKey: String
        let stepDisplayMode: OrbitStepDisplayMode
        let isAutoExpandCandidate: Bool
        let userExpanded: Bool?
        let keepOpenForTrailingFailure: Bool
        let isLargeGroup: Bool
    }

    init(
        selectedHostId: String?,
        activeCwd: String = "",
        expandAllWorkGroupsByDefault: Bool,
        expandFirstStepByDefault: Bool,
        actions: StageTurnActions,
        segmentKey: String,
        items: [FfiTimelineItem],
        summary: FfiWorkSummaryResult,
        settledLabel: String? = nil,
        settledDurationMs: Int64? = nil,
        labelIncludesDuration: Bool = false,
        unrecoveredFailureCountOverride: UInt32? = nil,
        fallbackLiveLabel: String,
        fallbackLiveDetail: String? = nil,
        startedAtMs: Int64? = nil,
        latestActivityMs: Int64? = nil,
        isHostOnline: Bool = true,
        stepDisplayMode: OrbitStepDisplayMode = .defaultMode,
        keepOpenForTrailingFailure: Bool = false,
        isAutoExpandCandidate: Bool = false,
        isLiveActive: Bool,
        showInlineDiffStat: Bool,
        foldHint: FfiTurnFoldHint? = nil,
        userExpanded: Binding<Bool?>
    ) {
        self.selectedHostId = selectedHostId
        self.activeCwd = activeCwd
        self.expandAllWorkGroupsByDefault = expandAllWorkGroupsByDefault
        self.expandFirstStepByDefault = expandFirstStepByDefault
        self.actions = actions
        self.segmentKey = segmentKey
        self.items = items
        self.summary = summary
        self.settledLabel = settledLabel
        self.settledDurationMs = settledDurationMs
        self.labelIncludesDuration = labelIncludesDuration
        self.unrecoveredFailureCountOverride = unrecoveredFailureCountOverride
        self.fallbackLiveLabel = fallbackLiveLabel
        self.fallbackLiveDetail = fallbackLiveDetail
        self.startedAtMs = startedAtMs
        self.latestActivityMs = latestActivityMs
        self.isHostOnline = isHostOnline
        self.stepDisplayMode = stepDisplayMode
        self.keepOpenForTrailingFailure = keepOpenForTrailingFailure
        self.isAutoExpandCandidate = isAutoExpandCandidate
        self.isLiveActive = isLiveActive
        self.showInlineDiffStat = showInlineDiffStat
        self.foldHint = foldHint
        self._userExpanded = userExpanded
        self._holdState = State(initialValue: OrbitStepAutoCollapseHoldState(
            scopeKey: segmentKey,
            mode: stepDisplayMode,
            wasCandidate: isAutoExpandCandidate,
            holding: false
        ))
    }

    static func == (lhs: LiveStepGroupView, rhs: LiveStepGroupView) -> Bool {
        lhs.actions === rhs.actions
            && lhs.segmentKey == rhs.segmentKey
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
            && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
            && lhs.isLiveActive == rhs.isLiveActive
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.keepOpenForTrailingFailure == rhs.keepOpenForTrailingFailure
            && lhs.isAutoExpandCandidate == rhs.isAutoExpandCandidate
            && lhs.userExpanded == rhs.userExpanded
            && lhs.settledLabel == rhs.settledLabel
            && lhs.settledDurationMs == rhs.settledDurationMs
            && lhs.labelIncludesDuration == rhs.labelIncludesDuration
            && lhs.unrecoveredFailureCountOverride == rhs.unrecoveredFailureCountOverride
            && lhs.fallbackLiveLabel == rhs.fallbackLiveLabel
            && lhs.fallbackLiveDetail == rhs.fallbackLiveDetail
            && lhs.startedAtMs == rhs.startedAtMs
            && lhs.latestActivityMs == rhs.latestActivityMs
            && lhs.isHostOnline == rhs.isHostOnline
            && lhs.showInlineDiffStat == rhs.showInlineDiffStat
            && lhs.foldHint == rhs.foldHint
            && lhs.items.count == rhs.items.count
            && lhs.summary == rhs.summary
            && lhs.items.last == rhs.items.last
            && lhs.items == rhs.items
    }

    private var syncToken: AutoCollapseSyncToken {
        AutoCollapseSyncToken(
            segmentKey: segmentKey,
            stepDisplayMode: stepDisplayMode,
            isAutoExpandCandidate: isAutoExpandCandidate,
            userExpanded: userExpanded,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isLargeGroup: items.count > 12
        )
    }

    private func advanceHoldState(for token: AutoCollapseSyncToken) -> OrbitStepAutoCollapseHoldState {
        OrbitStepGroupExpansionLogic.advanceHoldState(
            holdState,
            scopeKey: token.segmentKey,
            mode: token.stepDisplayMode,
            isAutoExpandCandidate: token.isAutoExpandCandidate,
            userExpanded: token.userExpanded,
            keepOpenForTrailingFailure: token.keepOpenForTrailingFailure
        )
    }

    private var effectiveHoldState: OrbitStepAutoCollapseHoldState {
        advanceHoldState(for: syncToken)
    }

    private var forceExpanded: Bool {
        expandAllWorkGroupsByDefault || expandFirstStepByDefault
    }

    private var isExpanded: Bool {
        OrbitStepGroupExpansionLogic.resolveTargetExpanded(
            stepDisplayMode: stepDisplayMode,
            userExpanded: userExpanded,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isAutoExpandCandidate: isAutoExpandCandidate,
            holdingAutoCollapse: effectiveHoldState.holding,
            forceExpanded: forceExpanded
        )
    }

    private func cancelAutoCollapseTask() {
        autoCollapseTask?.cancel()
        autoCollapseTask = nil
    }

    /// Always consumes the explicit `token` parameter instead of `self.*` because SwiftUI's
    /// iOS 16-compatible 1-arg `onChange(of:perform:)` can invoke a closure capturing the prior
    /// render's `self` value while passing only the fresh `newValue` argument.
    private func syncAutoCollapseState(for token: AutoCollapseSyncToken) {
        let next = advanceHoldState(for: token)
        let scopeOrModeChanged = holdState.scopeKey != next.scopeKey || holdState.mode != next.mode
        if scopeOrModeChanged || !next.holding {
            cancelAutoCollapseTask()
        }
        if holdState != next {
            holdState = next
        }
        if next.holding, autoCollapseTask == nil {
            let expectedScope = next.scopeKey
            let isLargeGroup = token.isLargeGroup
            autoCollapseTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: OrbitStepGroupExpansionLogic.autoCollapseDelayNanoseconds)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                autoCollapseTask = nil
                guard holdState.scopeKey == expectedScope, holdState.holding else { return }
                let clearHold = {
                    holdState = OrbitStepAutoCollapseHoldState(
                        scopeKey: holdState.scopeKey,
                        mode: holdState.mode,
                        wasCandidate: holdState.wasCandidate,
                        holding: false
                    )
                }
                if isLargeGroup {
                    clearHold()
                } else {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        clearHold()
                    }
                }
            }
        }
    }

    private func toggleManualExpansion() {
        let nextExpanded = !isExpanded
        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
        cancelAutoCollapseTask()
        let resetHold = OrbitStepAutoCollapseHoldState(
            scopeKey: segmentKey,
            mode: stepDisplayMode,
            wasCandidate: isAutoExpandCandidate,
            holding: false
        )
        let applyToggle = {
            if holdState != resetHold {
                holdState = resetHold
            }
            userExpanded = nextExpanded
        }
        if items.count > 12 {
            applyToggle()
        } else {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                applyToggle()
            }
        }
    }

    private var isThoughtOnly: Bool {
        OrbitStageFoldLogic.isThoughtOnlyGroup(items, actionSteps: summary.counts.actionSteps)
    }

    private var effectiveUnrecoveredFailureCount: UInt32 {
        unrecoveredFailureCountOverride ?? OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
            items: items,
            foldHint: foldHint,
            summaryUnrecoveredCount: summary.counts.unrecoveredFailureCount
        )
    }

    private var liveTitleText: String {
        OrbitStageLocalization.localizedLiveStepLabel(
            items: items,
            rawLiveLabel: summary.liveLabel,
            fallbackLiveLabel: fallbackLiveLabel
        )
    }

    private var activeLiveIconSymbol: String {
        OrbitStageLocalization.activeLiveToolIconSymbol(in: items)
            ?? OrbitStageParityLogic.thinkingSymbol
    }

    private var resolvedSettledSummary: (label: String, includesDuration: Bool) {
        if let settled = settledLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !settled.isEmpty {
            return (settled, labelIncludesDuration)
        }
        return OrbitStageFoldLogic.settledSummary(
            items: items,
            rawSummaryLabel: summary.label,
            itemCount: items.count,
            isThoughtOnly: isThoughtOnly,
            thoughtDurationMs: nil,
            effectiveWorkDurationMs: settledDurationMs,
            isWorkedOnlyFoldable: foldHint?.isWorkedOnlyFoldable ?? false
        )
    }

    private var settledDurationBadge: String? {
        let resolved = resolvedSettledSummary
        guard !resolved.includesDuration, let ms = settledDurationMs, ms >= 1000 else { return nil }
        let localized = OrbitFormatters.formatStageDuration(ms)
        let compact = OrbitFormatters.formatDurationCompact(UInt64(ms))
        // Locale-independent safeguard against duplicating embedded duration across en / zh-Hans / ja.
        if resolved.label.contains(localized) || resolved.label.contains(compact) {
            return nil
        }
        if let formatted = OrbitFormatters.formatDurationMs(ms), resolved.label.contains(formatted) {
            return nil
        }
        return localized
    }

    private var liveAccessibilityLabel: String {
        var parts = [liveTitleText]
        if items.count >= 2 {
            parts.append(OrbitL10n.fmt("%d steps", items.count))
        }
        if !isHostOnline {
            parts.append(OrbitL10n.tr("Offline"))
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let expanded = isExpanded
        // Single outer container preserves inner `StepRailListView` fold state and timers
        // seamlessly when an active trailing group transitions to settled during the 300ms hold.
        let currentSyncToken = syncToken
        VStack(alignment: .leading, spacing: 0) {
            if isLiveActive {
                // Desktop parity (`TurnActivityDisclosure`): calm `[icon] [active label] [elapsed] [chevron]`
                // directly above the active step rail with full 44pt tap target.
                Button {
                    actions.hapticLight()
                    toggleManualExpansion()
                } label: {
                    HStack(spacing: 8) {
                        OrbitPulsingSymbolView(
                            systemName: activeLiveIconSymbol,
                            isActive: true,
                            color: palette.fgSecondary
                        )
                        .frame(width: 16, alignment: .center)

                        Text(liveTitleText)
                            .font(OrbitTypography.subhead(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        InlineLiveElapsedText(
                            startedAtMs: startedAtMs,
                            latestActivityMs: latestActivityMs,
                            isHostOnline: isHostOnline,
                            showIdleHint: false
                        )
                        .layoutPriority(1)

                        StepDisclosureChevron(isExpanded: expanded, opacity: 0.75)

                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, OrbitStepRailMetrics.headerRowVerticalPadding)
                    .frame(minHeight: OrbitStepRailMetrics.headerRowMinHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(liveAccessibilityLabel)
                .accessibilityValue(expanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                .zIndex(1)
            } else {
                let resolved = resolvedSettledSummary
                StepSummaryDisclosureButton(
                    label: resolved.label,
                    durationBadge: settledDurationBadge,
                    unrecoveredFailureCount: effectiveUnrecoveredFailureCount,
                    labelIncludesFailure: summary.labelIncludesFailure && effectiveUnrecoveredFailureCount > 0,
                    isExpanded: expanded,
                    showInlineDiffStat: showInlineDiffStat,
                    additions: summary.counts.additions,
                    deletions: summary.counts.deletions,
                    isLiveRunning: false,
                    isThoughtOnly: isThoughtOnly
                ) {
                    actions.hapticLight()
                    toggleManualExpansion()
                }
                .equatable()
                .zIndex(1)
            }

            if expanded && !items.isEmpty {
                if let singleThought = OrbitStageFoldLogic.singleThoughtItem(in: items) {
                    let cleanThought = singleThought.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Avoid double-disclosure and phantom vertical gaps on single-thought groups (H-17)
                    if !cleanThought.isEmpty {
                        SingleThoughtDirectBodyView(text: cleanThought)
                            .equatable()
                            .padding(.top, OrbitStepRailMetrics.railTopPadding)
                            .padding(.bottom, OrbitStepRailMetrics.railBottomPadding)
                            .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                } else {
                    StepRailListView(
                        selectedHostId: selectedHostId,
                        activeCwd: activeCwd,
                        actions: actions,
                        items: items,
                        expandFirstToolStep: expandFirstStepByDefault,
                        isLiveActive: isLiveActive,
                        preserveLiveRollUp: effectiveHoldState.holding,
                        autoExpandErrors: !isLiveActive && effectiveUnrecoveredFailureCount > 0,
                        foldHint: foldHint
                    )
                    .padding(.top, OrbitStepRailMetrics.railTopPadding)
                    .padding(.bottom, OrbitStepRailMetrics.railBottomPadding)
                    .transition(items.count > 12 ? .identity : orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
        }
        .onAppear {
            syncAutoCollapseState(for: currentSyncToken)
        }
        .onChange(of: currentSyncToken) { nextToken in
            syncAutoCollapseState(for: nextToken)
        }
        .onDisappear {
            cancelAutoCollapseTask()
            if holdState.holding || holdState.wasCandidate {
                holdState = OrbitStepAutoCollapseHoldState(
                    scopeKey: holdState.scopeKey,
                    mode: holdState.mode,
                    wasCandidate: false,
                    holding: false
                )
            }
        }
    }
}

// MARK: - Vertical Hairline Rail & Step Rows

private struct IndexedStepRow: Identifiable {
    let id: String
    let item: FfiTimelineItem
}

struct StepRailListView: View {
    let selectedHostId: String?
    var activeCwd: String = ""
    let actions: StageTurnActions
    let items: [FfiTimelineItem]
    var expandFirstToolStep: Bool = false
    var isLiveActive: Bool = false
    var preserveLiveRollUp: Bool = false
    var autoExpandErrors: Bool = false
    var foldHint: FfiTurnFoldHint? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAllLiveSteps = false
    @State private var revealedSettledCount = 12

    private let settledStepRevealPageSize = 24

    private var effectiveCollapseThreshold: Int {
        if let t = foldHint?.threshold, t > 0 {
            return Int(t)
        }
        return liveStepAutoCollapseThreshold
    }

    private var effectiveVisibleTailCount: Int {
        if let v = foldHint?.recentVisible, v > 0 {
            return Int(v)
        }
        return liveStepVisibleTailCount
    }

    private var canRollUpEarlier: Bool {
        (isLiveActive || preserveLiveRollUp) && items.count >= effectiveCollapseThreshold
    }

    private var hiddenCount: Int {
        canRollUpEarlier ? max(0, items.count - effectiveVisibleTailCount) : 0
    }

    private var hiddenSettledCount: Int {
        (!canRollUpEarlier && !isLiveActive && !preserveLiveRollUp && items.count > revealedSettledCount)
            ? (items.count - revealedSettledCount)
            : 0
    }

    private var firstToolCallSeq: UInt64? {
        items.first(where: {
            if case .toolCall = $0 { return true }
            return false
        }).map(stepSeq) ?? items.first.map(stepSeq)
    }

    private var lastSeq: UInt64? {
        items.last.map(stepSeq)
    }

    var body: some View {
        let resolvedFirstToolSeq = firstToolCallSeq
        let resolvedLastSeq = lastSeq

        let isLiveRollUp = canRollUpEarlier && hiddenCount > 0
        let earlierLiveCount = isLiveRollUp ? (items.count - effectiveVisibleTailCount) : 0
        let earlierLiveRows = isLiveRollUp
            ? indexedRows(for: Array(items.prefix(earlierLiveCount)), indexOffset: 0)
            : []
        let primaryRows: [IndexedStepRow] = {
            if isLiveRollUp {
                return indexedRows(for: Array(items.suffix(effectiveVisibleTailCount)), indexOffset: earlierLiveCount)
            }
            if hiddenSettledCount > 0 {
                return indexedRows(for: Array(items.suffix(revealedSettledCount)), indexOffset: hiddenSettledCount)
            }
            return indexedRows(for: items, indexOffset: 0)
        }()

        // Single unified plain `VStack` avoids nested vertical `LazyVStack` measurement bugs
        // and preserves child `@State` (`isDetailExpanded`) across 4↔5 / 12↔13 / reveal transitions.
        VStack(alignment: .leading, spacing: OrbitStepRailMetrics.childRowSpacing) {
            if isLiveRollUp {
                let earlierA11yLabel = showAllLiveSteps
                    ? OrbitL10n.tr("Hide steps")
                    : (hiddenCount == 1
                        ? OrbitL10n.tr("Show 1 earlier step")
                        : OrbitL10n.fmt("Show %d earlier steps", hiddenCount))

                VStack(alignment: .leading, spacing: OrbitStepRailMetrics.childRowSpacing) {
                    Button {
                        actions.hapticLight()
                        let nextExpanded = !showAllLiveSteps
                        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                        if earlierLiveRows.count > 12 {
                            showAllLiveSteps = nextExpanded
                        } else {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                showAllLiveSteps = nextExpanded
                            }
                        }
                    } label: {
                        HStack(spacing: OrbitStepRailMetrics.iconTextSpacing) {
                            Image(systemName: OrbitStageParityLogic.earlierStepsSymbol)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.fgMuted.opacity(0.85))
                                .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                                .accessibilityHidden(true)

                            Text(earlierA11yLabel)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()

                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
                        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(earlierA11yLabel)
                    .accessibilityValue(showAllLiveSteps ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                    .zIndex(1)

                    if showAllLiveSteps {
                        VStack(alignment: .leading, spacing: OrbitStepRailMetrics.childRowSpacing) {
                            ForEach(earlierLiveRows) { row in
                                stepRowView(
                                    for: row.item,
                                    firstToolCallSeq: resolvedFirstToolSeq,
                                    lastSeq: resolvedLastSeq
                                )
                            }
                        }
                        .transition(earlierLiveRows.count > 12 ? .identity : orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                }
            } else if hiddenSettledCount > 0 {
                let revealTitle = hiddenSettledCount == 1
                    ? OrbitL10n.tr("Show 1 earlier step")
                    : OrbitL10n.fmt("Show %d earlier steps", hiddenSettledCount)
                Button {
                    actions.hapticLight()
                    actions.notifyManualDisclosureToggle(expanding: true)
                    revealedSettledCount += settledStepRevealPageSize
                } label: {
                    HStack(spacing: OrbitStepRailMetrics.iconTextSpacing) {
                        Image(systemName: OrbitStageParityLogic.earlierStepsSymbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted.opacity(0.85))
                            .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                            .accessibilityHidden(true)

                        Text(revealTitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()

                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
                    .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(revealTitle)
                .accessibilityValue(OrbitL10n.tr("Collapsed"))
            }

            ForEach(primaryRows) { row in
                stepRowView(
                    for: row.item,
                    firstToolCallSeq: resolvedFirstToolSeq,
                    lastSeq: resolvedLastSeq
                )
            }
        }
        .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            OrbitHairline(axis: .vertical)
                .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                .padding(.vertical, OrbitStepRailMetrics.railHairlineVerticalInset)
                .allowsHitTesting(false)
        }
    }

    private func stepRowView(
        for item: FfiTimelineItem,
        firstToolCallSeq: UInt64?,
        lastSeq: UInt64?
    ) -> some View {
        let seq = stepSeq(item)
        let isLastInLiveGroup = isLiveActive && seq == lastSeq
        let isActivelyThinking: Bool = {
            if case .assistantThinking = item { return isLastInLiveGroup }
            return false
        }()

        return StepRowView(
            selectedHostId: selectedHostId,
            activeCwd: activeCwd,
            actions: actions,
            item: item,
            autoExpandOnAppear: expandFirstToolStep && (seq == firstToolCallSeq),
            autoExpandError: autoExpandErrors,
            isActivelyThinking: isActivelyThinking,
            isLiveActive: isLiveActive
        )
        .equatable()
    }

    private func indexedRows(for slice: [FfiTimelineItem], indexOffset: Int) -> [IndexedStepRow] {
        slice.enumerated().map { idx, item in
            IndexedStepRow(
                id: stepRowKey(item, fallbackIndex: indexOffset + idx),
                item: item
            )
        }
    }

    private func stepRowKey(_ item: FfiTimelineItem, fallbackIndex: Int) -> String {
        switch item {
        case let .userPrompt(seq, id, _, _, _, _, _, _, _):
            return id.isEmpty ? "prompt-seq-\(seq)" : "prompt-\(id)"
        case let .assistantThinking(seq, id, _, _, _):
            return id.isEmpty ? "think-seq-\(seq)" : "think-\(id)"
        case let .assistantMessage(seq, id, _, _, _, _):
            return id.isEmpty ? "msg-seq-\(seq)" : "msg-\(id)"
        case let .toolCall(seq, callId, _, _, _, _, _, _, _):
            return callId.isEmpty ? "tool-seq-\(seq)" : "tool-\(callId)"
        case let .permissionRequest(seq, id, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "perm-seq-\(seq)" : "perm-\(id)"
        case let .questionRequest(seq, id, _, _, _):
            return id.isEmpty ? "q-seq-\(seq)" : "q-\(id)"
        case let .notice(seq, _, _, _, _):
            return "notice-\(seq)-\(fallbackIndex)"
        case let .agentMessage(seq, id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "agmsg-seq-\(seq)" : "agmsg-\(id)"
        }
    }

    private func stepSeq(_ item: FfiTimelineItem) -> UInt64 {
        switch item {
        case let .userPrompt(seq, _, _, _, _, _, _, _, _): return seq
        case let .assistantThinking(seq, _, _, _, _): return seq
        case let .assistantMessage(seq, _, _, _, _, _): return seq
        case let .toolCall(seq, _, _, _, _, _, _, _, _): return seq
        case let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _): return seq
        case let .questionRequest(seq, _, _, _, _): return seq
        case let .notice(seq, _, _, _, _): return seq
        case let .agentMessage(seq, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _): return seq
        }
    }
}

struct StepRowView: View, Equatable {
    let selectedHostId: String?
    var activeCwd: String = ""
    let actions: StageTurnActions
    let item: FfiTimelineItem
    var autoExpandOnAppear: Bool = false
    var autoExpandError: Bool = false
    var isActivelyThinking: Bool = false
    var isLiveActive: Bool = false

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var isDetailExpanded = false
    @State private var copiedStepDetail = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    static func == (lhs: StepRowView, rhs: StepRowView) -> Bool {
        lhs.actions === rhs.actions
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.autoExpandOnAppear == rhs.autoExpandOnAppear
            && lhs.autoExpandError == rhs.autoExpandError
            && lhs.isActivelyThinking == rhs.isActivelyThinking
            && lhs.isLiveActive == rhs.isLiveActive
            && lhs.item == rhs.item
    }

    private var resolvedCwd: String {
        activeCwd.isEmpty ? actions.activeCwd : activeCwd
    }

    private var shouldAutoExpandFailedTool: Bool {
        guard autoExpandError, case let .toolCall(_, _, status, _, _, _, descriptor, _, _) = item else {
            return false
        }
        let isFailed = descriptor?.isFailed ?? (status == .failed)
        let isDenied = descriptor?.isDenied ?? (status == .denied)
        return isFailed || isDenied
    }

    var body: some View {
        Group {
            switch item {
            case let .assistantThinking(_, _, text, headline, _):
                thinkingStepRow(text: text, headline: headline)

            case let .assistantMessage(_, _, text, _, blocks, _):
                intermediateMessageRow(text: text, blocks: blocks)

            case let .permissionRequest(_, _, title, _, _, _, resolvedDecision, _, _, _, _):
                resolvedPermissionRow(title: title, resolvedDecision: resolvedDecision)

            case let .questionRequest(_, _, questions, _, _):
                resolvedQuestionRow(count: questions.count)

            case let .toolCall(_, _, status, summaryTitle, previewBody, detail, stepDescriptor, diffFiles, _):
                let descriptor = stepDescriptor
                toolStepRow(
                    status: status,
                    summaryTitle: summaryTitle,
                    previewBody: previewBody,
                    detail: detail,
                    descriptor: descriptor,
                    diffFiles: diffFiles
                )

            case let .notice(_, level, message, retry, _):
                TurnNoticeRow(level: level, message: message, retry: retry)
                    .padding(.vertical, OrbitStepRailMetrics.embeddedCardVerticalPadding)

            case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, event, displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent, text, permissionContext, deliveryStatus, _, _, queuedAtMs, dispatchedAtMs, settledAtMs, visibility, cleanText, blocks, timestampMs):
                let resolvedSourceAgentId = displaySourceAgentId ?? sourceAgentId
                let resolvedSourceHostId = displaySourceHostId ?? sourceHostId
                let resolvedSourceTitle = displaySourceTitle ?? sourceTitle
                let resolvedBody = cleanText ?? text
                if visibility == .hidden {
                    EmptyView()
                } else if visibility == .directPromptBubble && permissionContext == nil {
                    DelegatedDirectiveCardView(
                        selectedHostId: selectedHostId,
                        actions: actions,
                        sourceHostId: resolvedSourceHostId,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceTitle: resolvedSourceTitle,
                        text: resolvedBody,
                        rawText: text,
                        blocks: blocks,
                        timestampMs: timestampMs,
                        deliveryStatus: deliveryStatus
                    )
                    .padding(.vertical, OrbitStepRailMetrics.embeddedCardVerticalPadding)
                } else {
                    AgentMessageCardView(
                        selectedHostId: selectedHostId,
                        actions: actions,
                        kind: kind,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceHostId: resolvedSourceHostId,
                        sourceTitle: resolvedSourceTitle,
                        event: displayEvent ?? event,
                        text: resolvedBody,
                        permissionContext: permissionContext,
                        deliveryStatus: deliveryStatus,
                        queuedAtMs: queuedAtMs,
                        dispatchedAtMs: dispatchedAtMs,
                        settledAtMs: settledAtMs,
                        blocks: blocks,
                        timestampMs: timestampMs
                    )
                    .padding(.vertical, OrbitStepRailMetrics.embeddedCardVerticalPadding)
                }

            case .userPrompt:
                EmptyView()
            }
        }
        .onAppear {
            if autoExpandOnAppear || shouldAutoExpandFailedTool {
                isDetailExpanded = true
            }
        }
        .onChange(of: autoExpandOnAppear) { shouldExpand in
            if shouldExpand {
                isDetailExpanded = true
            }
        }
        .onChange(of: shouldAutoExpandFailedTool) { shouldExpand in
            if shouldExpand {
                isDetailExpanded = true
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    // MARK: - Thinking Step Row

    private func thinkingStepRow(text: String, headline: String) -> some View {
        let cleanBody = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let canExpand = !cleanBody.isEmpty
        let titleText = isActivelyThinking
            ? OrbitL10n.tr("Thinking…")
            : OrbitFormatters.formatThoughtSummaryLabel(durationMs: nil, thoughtCount: 1).label
        let rowHeader = HStack(spacing: 8) {
            OrbitPulsingSymbolView(
                systemName: OrbitStageParityLogic.thinkingSymbol,
                isActive: isActivelyThinking,
                color: isActivelyThinking ? palette.fgSecondary : palette.fgMuted
            )
            .frame(width: 16, alignment: .center)

            Text(titleText)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(isActivelyThinking ? palette.fgSecondary : palette.fgPrimary.opacity(0.78))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)

            if canExpand {
                StepDisclosureChevron(isExpanded: isDetailExpanded, opacity: 0.65)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())

        let a11yLabel = titleText

        return VStack(alignment: .leading, spacing: 0) {
            if canExpand {
                Button {
                    actions.hapticLight()
                    let nextExpanded = !isDetailExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isDetailExpanded = nextExpanded
                    }
                } label: {
                    rowHeader
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(a11yLabel)
                .accessibilityValue(isDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                .zIndex(1)
            } else {
                rowHeader
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(a11yLabel)
            }

            if isDetailExpanded && canExpand {
                let bodyKey = ThinkingRenderCache.cacheKey(
                    for: cleanBody,
                    isDark: palette.isDark,
                    dynamicTypeSize: dynamicTypeSize
                )
                let bodyAttr = ThinkingRenderCache.attributedString(
                    for: cleanBody,
                    isDark: palette.isDark,
                    dynamicTypeSize: dynamicTypeSize,
                    foregroundColor: UIColor(palette.fgSecondary)
                )
                OrbitSelectableTextView(
                    attributedText: bodyAttr,
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    cacheKey: bodyKey
                )
                .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    OrbitHairline(axis: .vertical)
                        .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                        .padding(.vertical, 3)
                        .allowsHitTesting(false)
                }
                .padding(.top, 1)
                .padding(.bottom, OrbitStepRailMetrics.detailBottomPadding)
                .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
            }
        }
    }

    // MARK: - Intermediate Assistant Message Row

    @ViewBuilder
    private func intermediateMessageRow(text: String, blocks: [FfiRichBlock]) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let singleLinePreview = orbitCollapseWhitespace(trimmed)
            let isCompactSingleLine = !trimmed.contains("\n") && singleLinePreview.count <= 120

            if isCompactSingleLine {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "text.bubble")
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 16, alignment: .center)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    Text(trimmed)
                        .orbitSubheadStyle()
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 4)
                .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        actions.hapticLight()
                        let nextExpanded = !isDetailExpanded
                        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isDetailExpanded = nextExpanded
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "text.bubble")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 16, alignment: .center)
                                .accessibilityHidden(true)

                            Text(singleLinePreview)
                                .font(OrbitTypography.subhead(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)

                            StepDisclosureChevron(isExpanded: isDetailExpanded, opacity: 0.65)

                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
                        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(singleLinePreview)
                    .accessibilityValue(isDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                    .zIndex(1)

                    if isDetailExpanded {
                        RichMarkdownView(
                            blocks: blocks,
                            fallbackText: trimmed,
                            workspaceCwd: resolvedCwd,
                            onOpenFileLink: { target in
                                actions.openWorkspaceFiles(
                                    initialPath: target.path,
                                    line: target.line,
                                    endLine: target.endLine
                                )
                            }
                        )
                        .padding(.leading, OrbitStepRailMetrics.railLeadingInset)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) {
                            OrbitHairline(axis: .vertical)
                                .frame(width: OrbitStepRailMetrics.iconSlotWidth, alignment: .center)
                                .padding(.vertical, 3)
                                .allowsHitTesting(false)
                        }
                        .padding(.top, 1)
                        .padding(.bottom, OrbitStepRailMetrics.detailBottomPadding)
                        .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                }
            }
        }
    }

    // MARK: - Resolved Permission & Question Rows

    private func resolvedPermissionRow(title: String, resolvedDecision: String?) -> some View {
        let rawDecision = resolvedDecision ?? "resolved"
        let lowerDecision = rawDecision.lowercased()
        let denied = lowerDecision.contains("deny")
            || lowerDecision.contains("reject")
            || lowerDecision.contains("decline")
        let formattedDecision = OrbitFormatters.decisionLabel(rawDecision)

        return HStack(spacing: 8) {
            Image(systemName: denied ? "exclamationmark.triangle" : "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(denied ? palette.danger : palette.direct)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)

            Text("\(title) · \(formattedDecision)")
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func resolvedQuestionRow(count: Int) -> some View {
        let label = count == 1
            ? OrbitL10n.tr("Answered 1 clarifying question")
            : OrbitL10n.fmt("Answered %d clarifying questions", count)
        return HStack(spacing: 8) {
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.primary)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)

            Text(label)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgSecondary)
                .monospacedDigit()
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Tool Call Step Row

    private func toolStepRow(
        status: FfiToolStatus,
        summaryTitle: String,
        previewBody: String?,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile]
    ) -> some View {
        let isFailed = descriptor?.isFailed ?? (status == .failed)
        let isDenied = descriptor?.isDenied ?? (status == .denied)
        let isRunning = isLiveActive && (descriptor?.isRunning ?? (status == .running))
        let localizedStep = OrbitStageLocalization.localizedToolStep(
            status: status,
            isRunning: isRunning,
            isFailed: isFailed,
            isDenied: isDenied,
            summaryTitle: summaryTitle,
            detail: detail,
            descriptor: descriptor,
            cwd: activeCwd
        )
        let verb = localizedStep.verb
        let target = localizedStep.target
        let secondaryMeta = localizedStep.secondaryMeta
        let isError = isFailed || isDenied
        let additions = descriptor?.additions ?? 0
        let deletions = descriptor?.deletions ?? 0
        let openPath = descriptor?.openPath
        let canOpenFileInDiff = openPath != nil && (descriptor?.kind == .fileEdit || descriptor?.kind == .fileCreate)
        let canOpenDirectImageRead = openPath.map {
            (descriptor?.kind == .fileRead) && OrbitPathLogic.isDirectImagePreviewPath($0)
        } ?? false
        let exitCodeForBadge: Int32? = {
            if descriptor?.kind == .shell, !isRunning, let code = descriptor?.exitCode, code != 0 {
                return code
            }
            return nil
        }()

        let hasInlineDiff: Bool = {
            if let first = diffFiles.first, !first.lines.isEmpty { return true }
            if case let .fileEdit(_, unified) = detail,
               let raw = unified?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                return true
            }
            return false
        }()
        let descriptorExpandable = descriptor?.hasExpandableDetail ?? hasRichToolDetail(detail)
        let canExpand = descriptorExpandable && {
            if case .fileEdit = detail {
                return hasInlineDiff
            }
            return true
        }()
        let isInteractive = canExpand || canOpenFileInDiff || canOpenDirectImageRead
        let iconName = toolStepIcon(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)

        let a11yLabel: String = {
            var parts: [String] = []
            parts.append(target.isEmpty ? verb : "\(verb) \(target)")
            if isRunning {
                parts.append(OrbitL10n.tr("Running"))
            } else if isFailed {
                parts.append(OrbitL10n.tr("Failed"))
            } else if isDenied {
                parts.append(OrbitL10n.tr("Denied"))
            }
            if let code = exitCodeForBadge {
                parts.append(OrbitL10n.fmt("exit %d", Int(code)))
            }
            if additions > 0 { parts.append("+\(additions)") }
            if deletions > 0 { parts.append("-\(deletions)") }
            if let secondary = secondaryMeta, !secondary.isEmpty {
                parts.append(secondary)
            }
            return parts.joined(separator: ", ")
        }()

        let rowLabel = HStack(spacing: 8) {
            Group {
                if isRunning {
                    OrbitPulsingSymbolView(
                        systemName: iconName,
                        isActive: true,
                        color: palette.fgSecondary
                    )
                } else if isError {
                    Image(systemName: OrbitStageParityLogic.failureSymbol)
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.danger)
                } else {
                    Image(systemName: iconName)
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .frame(width: 16, alignment: .center)
            .accessibilityHidden(true)

            Text(verb)
                .font(OrbitTypography.subhead(.regular))
                .foregroundStyle(
                    isFailed ? palette.danger :
                    isDenied ? palette.warning :
                    palette.fgPrimary.opacity(0.78)
                )
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)

            if !target.isEmpty {
                Text(target)
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(isRunning ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if let secondaryMeta, !secondaryMeta.isEmpty {
                Text(secondaryMeta)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgSecondary.opacity(0.78))
                    .monospacedDigit()
                    .lineLimit(1)
            }

            if additions > 0 || deletions > 0 {
                HStack(spacing: 4) {
                    if additions > 0 {
                        Text("+\(additions)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.added)
                            .monospacedDigit()
                    }
                    if deletions > 0 {
                        Text("-\(deletions)")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.removed)
                            .monospacedDigit()
                    }
                }
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }

            if let code = exitCodeForBadge {
                Text(OrbitL10n.fmt("exit %d", Int(code)))
                    .font(OrbitTypography.code(.regular))
                    .foregroundStyle(palette.danger)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }

            if canExpand && !(!isError && canOpenDirectImageRead) {
                StepDisclosureChevron(isExpanded: isDetailExpanded, opacity: 0.65)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, OrbitStepRailMetrics.childRowVerticalPadding)
        .frame(minHeight: OrbitStepRailMetrics.childRowMinHeight, alignment: .leading)
        .contentShape(Rectangle())

        return VStack(alignment: .leading, spacing: 0) {
            if isInteractive {
                Button {
                    if !isError, canOpenDirectImageRead, let path = openPath {
                        actions.hapticLight()
                        actions.openWorkspaceFiles(initialPath: path, line: nil, endLine: nil)
                    } else if canExpand {
                        actions.hapticLight()
                        let nextExpanded = !isDetailExpanded
                        actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isDetailExpanded = nextExpanded
                        }
                    } else if canOpenFileInDiff, let path = openPath {
                        actions.hapticLight()
                        actions.openGitDiff(focusFilePath: path)
                    }
                } label: {
                    rowLabel
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(a11yLabel)
                .accessibilityValue(canExpand ? (isDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed")) : "")
                .accessibilityHint(!canExpand && canOpenFileInDiff ? OrbitL10n.tr("Open Diff") : "")
                .zIndex(1)
            } else {
                rowLabel
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(a11yLabel)
            }

            if isDetailExpanded && canExpand {
                expandedToolDetailView(
                    summaryTitle: summaryTitle,
                    detail: detail,
                    previewBody: previewBody,
                    diffFiles: diffFiles,
                    isError: isError
                )
                .padding(.top, OrbitStepRailMetrics.detailTopPadding)
                .padding(.bottom, OrbitStepRailMetrics.detailBottomPadding)
                .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
            }
        }
    }

    private func toolStepIcon(
        descriptor: FfiToolStepDescriptor?,
        detail: FfiToolCallDetail,
        summaryTitle: String
    ) -> String {
        OrbitStageLocalization.toolIconSymbol(
            descriptor: descriptor,
            detail: detail,
            summaryTitle: summaryTitle
        )
    }

    @ViewBuilder
    private func expandedToolDetailView(
        summaryTitle: String,
        detail: FfiToolCallDetail,
        previewBody: String?,
        diffFiles: [FfiDiffFile],
        isError: Bool
    ) -> some View {
        switch detail {
        case let .fileEdit(path, unifiedDiff):
            VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                if !diffFiles.isEmpty {
                    ForEach(diffFiles, id: \.path) { df in
                        inlineDiffCard(df)
                    }
                } else if let raw = unifiedDiff, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = orbitPrefixLines(raw, limit: 16)
                    OrbitHorizontalOverflowScrollView(stretchesToViewport: true) {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                                Text(line.isEmpty ? " " : line)
                                    .font(OrbitTypography.code(.regular))
                                    .foregroundStyle(rawDiffLineColor(line))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if preview.totalCount > 16 {
                                Text(OrbitL10n.fmt("… +%d more lines", preview.totalCount - 16))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .monospacedDigit()
                                    .padding(.top, OrbitSpacing.xs)
                            }
                        }
                        .padding(OrbitSpacing.sm)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.subtleFill)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }

                Button {
                    actions.hapticLight()
                    actions.openGitDiff(focusFilePath: path)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 12, weight: .medium))
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Open in Diff Review"))
                            .font(OrbitTypography.meta(.medium))
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.vertical, 4)
                    .frame(minHeight: OrbitStepRailMetrics.headerRowMinHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.fmt("Inspect Full Diff for %@", OrbitFormatters.shortPath(path)))
            }

        case let .shell(command, cwd, exitCode, outputPreview):
            let out = (outputPreview ?? previewBody)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let meta: String? = {
                var parts: [String] = []
                if let cwd = cwd, !cwd.isEmpty {
                    parts.append("cwd: \(OrbitFormatters.compactPath(cwd))")
                }
                if let code = exitCode {
                    parts.append(OrbitL10n.fmt("exit %d", Int(code)))
                }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }()
            let copyText = [
                "$ \(command)",
                out
            ].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: "\n")

            monospacedStepSnippetCard(
                headerLine: "$ \(command)",
                metaLine: meta,
                bodyText: out,
                copyPayload: copyText,
                isError: isError
            )

        case let .fileRead(path, startLine, endLine):
            let rangeText: String = {
                if let s = startLine, let e = endLine {
                    return OrbitL10n.fmt("L%d–L%d", Int(clamping: s), Int(clamping: e))
                }
                if let s = startLine {
                    return OrbitL10n.fmt("from L%d", Int(clamping: s))
                }
                return OrbitL10n.tr("full file")
            }()
            let cleanPreview = previewBody?.trimmingCharacters(in: .whitespacesAndNewlines)
            let copyText: String = {
                if let cleanPreview, !cleanPreview.isEmpty {
                    return "\(path) (\(rangeText))\n\(cleanPreview)"
                }
                return path
            }()

            monospacedStepSnippetCard(
                headerLine: path,
                metaLine: rangeText,
                bodyText: cleanPreview,
                copyPayload: copyText,
                isError: isError
            )

        case let .search(query, scope):
            let header = scope.map { OrbitL10n.fmt("%@ in %@", query, $0) } ?? query
            let cleanPreview = previewBody?.trimmingCharacters(in: .whitespacesAndNewlines)
            let copyText: String = {
                if let cleanPreview, !cleanPreview.isEmpty {
                    return "\(header)\n\(cleanPreview)"
                }
                return header
            }()

            monospacedStepSnippetCard(
                headerLine: header,
                metaLine: OrbitL10n.tr("Search query"),
                bodyText: cleanPreview,
                copyPayload: copyText,
                isError: isError
            )

        case let .subagent(_, role, promptPreview):
            let cleanPrompt = promptPreview.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedRole = role.isEmpty ? OrbitL10n.tr("Subagent") : role
            monospacedStepSnippetCard(
                headerLine: resolvedRole,
                metaLine: nil,
                bodyText: cleanPrompt.isEmpty ? previewBody : cleanPrompt,
                copyPayload: cleanPrompt.isEmpty ? resolvedRole : "\(resolvedRole)\n\(cleanPrompt)",
                isError: isError
            )

        case let .generic(toolName, argumentsJson):
            let bodyText = (previewBody?.isEmpty == false ? previewBody : argumentsJson)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let header = toolName.isEmpty ? summaryTitle : toolName
            let copyText: String = {
                if let bodyText, !bodyText.isEmpty {
                    return "\(header)\n\(bodyText)"
                }
                return header
            }()
            monospacedStepSnippetCard(
                headerLine: header,
                metaLine: nil,
                bodyText: bodyText,
                copyPayload: copyText,
                isError: isError
            )
        }
    }

    private func monospacedStepSnippetCard(
        headerLine: String,
        metaLine: String?,
        bodyText: String?,
        copyPayload: String,
        isError: Bool = false
    ) -> some View {
        let preview: (lines: [String], totalCount: Int) = {
            guard let raw = bodyText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return ([], 0)
            }
            return orbitPrefixLines(raw, limit: 14)
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerLine)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    if let meta = metaLine, !meta.isEmpty {
                        Text(meta)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                    }
                }
                .padding(.vertical, 7)

                Spacer(minLength: OrbitSpacing.xs)

                Button {
                    copyStepSnippet(copyPayload)
                } label: {
                    Image(systemName: copiedStepDetail ? "checkmark" : "square.on.square")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(copiedStepDetail ? palette.direct : palette.fgMuted)
                        .orbitSymbolReplaceTransition()
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(OrbitL10n.tr("Copy Step Output"))
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)

            if !preview.lines.isEmpty {
                OrbitHairline()

                OrbitHorizontalOverflowScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(preview.lines.enumerated()), id: \.offset) { _, line in
                            Text(line.isEmpty ? " " : line)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if preview.totalCount > 14 {
                            Text(OrbitL10n.fmt("… +%d more lines", preview.totalCount - 14))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                                .padding(.top, 2)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isError ? palette.danger.opacity(palette.isDark ? 0.10 : 0.05) : palette.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isError ? palette.danger.opacity(0.32) : palette.hairline, lineWidth: 0.5)
        )
    }

    private func copyStepSnippet(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        UIPasteboard.general.string = trimmed
        actions.refreshPasteboardAvailability()
        actions.hapticLight()
        actions.showToast(OrbitL10n.tr("Copied step details"))
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copiedStepDetail = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copiedStepDetail = false
            }
        }
    }

    private func inlineDiffCard(_ diffFile: FfiDiffFile) -> some View {
        let capped = Array(diffFile.lines.prefix(16))
        return OrbitHorizontalOverflowScrollView(stretchesToViewport: true) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(capped.enumerated()), id: \.offset) { _, line in
                    HStack(spacing: OrbitSpacing.xs + 2) {
                        Text(line.newLine.map(String.init) ?? line.oldLine.map(String.init) ?? "")
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .monospacedDigit()
                            .frame(width: 28, alignment: .trailing)
                            .accessibilityHidden(true)

                        Text(inlineDiffPrefix(line.kind))
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(diffLineTextColor(line.kind))
                            .frame(width: 10, alignment: .center)

                        Text(line.content.isEmpty ? " " : line.content)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(diffLineTextColor(line.kind))
                            .fixedSize(horizontal: true, vertical: false)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, OrbitSpacing.sm)
                    .padding(.vertical, 1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(diffLineBgColor(line.kind))
                }

                if diffFile.lines.count > 16 {
                    Text(OrbitL10n.fmt("… +%d more lines", diffFile.lines.count - 16))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .monospacedDigit()
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.top, OrbitSpacing.xs)
                }
            }
            .padding(.vertical, OrbitSpacing.xs)
        }
        .background(palette.subtleFill)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    private func inlineDiffPrefix(_ kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .meta: return ""
        case .context: return " "
        }
    }

    private func diffLineTextColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added
        case .removed: return palette.removed
        case .hunkHeader: return palette.primary
        case .meta: return palette.fgMuted
        case .context: return palette.fgPrimary
        }
    }

    private func diffLineBgColor(_ kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return palette.added.opacity(palette.isDark ? 0.14 : 0.10)
        case .removed: return palette.removed.opacity(palette.isDark ? 0.14 : 0.10)
        case .hunkHeader: return palette.primary.opacity(palette.isDark ? 0.10 : 0.08)
        case .meta, .context: return Color.clear
        }
    }

    private func rawDiffLineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return palette.added
        } else if line.hasPrefix("-") && !line.hasPrefix("---") {
            return palette.removed
        } else if line.hasPrefix("@@") {
            return palette.primary
        }
        return palette.fgSecondary
    }

    private func fallbackVerb(for detail: FfiToolCallDetail) -> String {
        switch detail {
        case .shell: return OrbitL10n.tr("Ran")
        case .fileRead: return OrbitL10n.tr("Read")
        case .fileEdit: return OrbitL10n.tr("Edited")
        case .search: return OrbitL10n.tr("Searched")
        case .subagent: return OrbitL10n.tr("Delegated")
        case let .generic(toolName, _): return toolName
        }
    }

    private func hasRichToolDetail(_ detail: FfiToolCallDetail) -> Bool {
        switch detail {
        case .shell, .fileEdit, .subagent:
            return true
        case .fileRead, .search:
            return true
        case let .generic(_, args):
            return !args.isEmpty
        }
    }
}

// MARK: - Inline Notice Row

struct TurnNoticeRow: View, Equatable {
    let level: String
    let message: String
    var retry: FfiRetryNotice? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var retryDetailExpanded = false

    static func == (lhs: TurnNoticeRow, rhs: TurnNoticeRow) -> Bool {
        lhs.level == rhs.level && lhs.message == rhs.message && lhs.retry == rhs.retry
    }

    private var trimmedMessage: String {
        message.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var lowerLevel: String {
        level.lowercased()
    }

    private var isErrorLevel: Bool {
        lowerLevel.contains("err") || lowerLevel.contains("fail")
    }

    private var isWarningLevel: Bool {
        lowerLevel.contains("warn")
    }

    private var accentColor: Color {
        if isErrorLevel {
            return palette.danger
        } else if isWarningLevel {
            return palette.warning
        }
        return palette.fgSecondary
    }

    private var iconName: String {
        if isErrorLevel {
            return "exclamationmark.circle"
        } else if isWarningLevel {
            return "exclamationmark.triangle"
        }
        return "info.circle"
    }

    private var noticeAttributedEntry: (text: NSAttributedString, cacheKey: String) {
        let keyStr = "tn:\(palette.isDark ? 1 : 0):\(lowerLevel):\(trimmedMessage.utf8.count):\(trimmedMessage.hashValue)"
        let nsKey = keyStr as NSString
        if let cached = TurnNoticeRenderCache.attributedStrings.object(forKey: nsKey) {
            return (cached, keyStr)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.subheadLineSpacing
        let built = NSAttributedString(
            string: trimmedMessage,
            attributes: [
                .font: UIFont.systemFont(ofSize: 13, weight: .regular),
                .foregroundColor: UIColor(accentColor),
                .paragraphStyle: paragraph
            ]
        )
        TurnNoticeRenderCache.attributedStrings.setObject(
            built,
            forKey: nsKey,
            cost: max(64, trimmedMessage.utf8.count * 2)
        )
        return (built, keyStr)
    }

    var body: some View {
        if let retry, retry.recovered {
            let label = retry.attempt <= 1
                ? OrbitL10n.tr("Recovered after 1 API retry")
                : OrbitL10n.fmt("Recovered after %d API retries", Int(retry.attempt))
            let detail = retry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            let headerRow = HStack(alignment: .center, spacing: OrbitSpacing.sm) {
                Image(systemName: "arrow.clockwise")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.warning)
                    .accessibilityHidden(true)
                Text(label)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgSecondary)
                    .monospacedDigit()
                if !retry.summary.isEmpty {
                    Text(retry.summary)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if !detail.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                        .rotationEffect(.degrees(retryDetailExpanded ? 90 : 0))
                        .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: retryDetailExpanded)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .frame(minHeight: detail.isEmpty ? 36 : OrbitSpacing.hitTarget, alignment: .leading)
            .contentShape(Rectangle())

            VStack(alignment: .leading, spacing: 0) {
                if !detail.isEmpty {
                    Button {
                        OrbitHaptics.trigger(.light)
                        let nextExpanded = !retryDetailExpanded
                        manualDisclosureHandler.notify(expanding: nextExpanded)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            retryDetailExpanded = nextExpanded
                        }
                    } label: {
                        headerRow
                    }
                    .buttonStyle(.plain)
                    .zIndex(1)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(retryDetailExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))
                } else {
                    headerRow
                        .accessibilityElement(children: .combine)
                }

                if retryDetailExpanded && !detail.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        OrbitHairline()
                        Text(detail)
                            .font(OrbitTypography.code(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                            .padding(.horizontal, OrbitSpacing.md)
                            .padding(.vertical, OrbitSpacing.sm)
                    }
                    .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
            .background(palette.subtleFill)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        } else if let retry {
            let badgeText = retry.maxAttempts.map { "\(retry.attempt)/\($0)" } ?? "#\(retry.attempt)"
            let detailText = retry.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                Image(systemName: iconName)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(accentColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(retry.summary.isEmpty ? OrbitL10n.tr("API error") : retry.summary)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(accentColor)
                        Text(badgeText)
                            .font(OrbitTypography.code(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.canvas, in: Capsule())
                    }
                    if !detailText.isEmpty {
                        Text(detailText)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .background(accentColor.opacity(palette.isDark ? 0.11 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.24), lineWidth: 0.5)
            )
        } else if !trimmedMessage.isEmpty {
            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                Image(systemName: iconName)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(accentColor)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                let builtNotice = noticeAttributedEntry
                OrbitSelectableTextView(
                    attributedText: builtNotice.text,
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    cacheKey: builtNotice.cacheKey
                )
            }
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, OrbitSpacing.sm)
            .background(accentColor.opacity(palette.isDark ? 0.11 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.24), lineWidth: 0.5)
            )
        }
    }
}

// MARK: - Personal Agent Report Source Tag & Collapsible Detail Disclosure

private func cleanPersonalAgentReportBody(_ raw: String) -> String {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("<orbit-system") {
        if let endTag = s.range(of: ">\n"), let closeTag = s.range(of: "</orbit-system>"),
           endTag.upperBound <= closeTag.lowerBound {
            s = String(s[endTag.upperBound..<closeTag.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&quot;", with: "\"")
        }
    }
    var preservedErrors: [String] = []
    if let openRange = s.range(of: "<agent-response>") {
        let prefix = String(s[..<openRange.lowerBound])
        for line in prefix.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("error:") {
                preservedErrors.append(trimmed)
            }
        }
        if let closeRange = s.range(of: "</agent-response>"), openRange.upperBound <= closeRange.lowerBound {
            s = String(s[openRange.upperBound..<closeRange.lowerBound])
        } else {
            s = String(s[openRange.upperBound...])
        }
    }
    // Strip machine boilerplate lines (`Agent ... finished/failed/errored/was closed.`, `Host: ...`, `[truncated ...`)
    let lines = s.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let filtered = lines.filter { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return true }
        if trimmed.hasPrefix("Agent ") && (trimmed.hasSuffix("finished.") || trimmed.hasSuffix("failed.") || trimmed.hasSuffix("errored.") || trimmed.hasSuffix("was closed.")) {
            return false
        }
        if trimmed.hasPrefix("Host: ") {
            return false
        }
        if trimmed.hasPrefix("[truncated ") && trimmed.contains("get_agent_activity") {
            return false
        }
        return true
    }
    let body = filtered.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    if preservedErrors.isEmpty {
        return body
    }
    if body.isEmpty {
        return preservedErrors.joined(separator: "\n")
    }
    return preservedErrors.joined(separator: "\n") + "\n\n" + body
}

struct PersonalAgentReportHeaderView: View {
    let selectedHostId: String?
    let sourceHostId: String?
    let sourceAgentId: String?
    let sourceTitle: String?
    let event: String?
    let text: String
    let hostName: String?
    let actions: StageTurnActions

    @Environment(\.orbitPalette) private var palette

    private var label: String {
        let name = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = name.flatMap { $0.isEmpty ? nil : $0 } ?? sourceAgentId ?? OrbitL10n.tr("Worker")
        let base = OrbitL10n.fmt("From \"%@\"", resolved)
        if let hostName, !hostName.isEmpty {
            return "\(base) · \(hostName)"
        }
        return base
    }

    private var isError: Bool {
        let ev = (event ?? "").lowercased()
        return ev == "errored" || ev == "failed"
    }

    var body: some View {
        let targetHost = sourceHostId ?? selectedHostId
        if let aid = sourceAgentId, !aid.isEmpty, let hid = targetHost {
            Button {
                actions.hapticLight()
                actions.openSourceAgent(hid, aid)
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isError ? palette.danger : palette.fgMuted.opacity(0.6))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                    Text(label)
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.fgMuted.opacity(0.75))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 8)
                .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        } else {
            HStack(spacing: 6) {
                Circle()
                    .fill(isError ? palette.danger : palette.fgMuted.opacity(0.6))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(label)
                    .font(OrbitTypography.meta(.medium))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
        }
    }
}

struct PersonalAgentReportDetailDisclosure: View {
    let selectedHostId: String?
    let sourceHostId: String?
    let sourceAgentId: String?
    let sourceTitle: String?
    let text: String
    let actions: StageTurnActions

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    private var hasReportText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func cachedExpandedReport() -> ReportMarkdownBox {
        let key = "par:\(text.utf8.count):\(text.hashValue)" as NSString
        if let hit = PersonalAgentReportRenderCache.details.object(forKey: key) {
            return hit
        }
        let cleaned = cleanPersonalAgentReportBody(text)
        let attributed: AttributedString? = cleaned.isEmpty
            ? nil
            : (try? AttributedString(
                markdown: cleaned,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ))
        let box = ReportMarkdownBox(cleanBody: cleaned, attributed: attributed)
        PersonalAgentReportRenderCache.details.setObject(box, forKey: key, cost: max(64, cleaned.utf8.count * 4))
        return box
    }

    var body: some View {
        if hasReportText {
            let toggleLabel = isExpanded ? OrbitL10n.tr("Hide details") : OrbitL10n.tr("Details")
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    actions.hapticLight()
                    let nextExpanded = !isExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isExpanded = nextExpanded
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: isExpanded)
                            .accessibilityHidden(true)
                        Text(toggleLabel)
                            .font(OrbitTypography.meta(.medium))
                    }
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.subtleFill.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .zIndex(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(toggleLabel)
                .accessibilityValue(isExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed"))

                if isExpanded {
                    let parsed = cachedExpandedReport()
                    if !parsed.cleanBody.isEmpty {
                        Group {
                            if let attributed = parsed.attributed {
                                Text(attributed)
                            } else {
                                Text(parsed.cleanBody)
                            }
                        }
                        .font(OrbitTypography.subhead())
                        .foregroundStyle(palette.fgSecondary)
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                    }
                }
            }
        }
    }
}

// MARK: - Unified Delegated Directive Bubble (Scheme B Parity with Desktop)

/// Renders delegated inter-agent directives, provider-native subagent prompts, and legacy
/// managed child opening prompts using the exact same right-aligned elevated `UserPromptBubbleView`
/// surface as human prompts (never showing Undo/Rewind), paired with a quiet outside top-right
/// provenance eyebrow (`From {source}` / fallback `"Delegated directive"`).
struct DelegatedDirectiveCardView: View {
    let sourceTitle: String?
    let text: String
    var rawText: String? = nil
    var copyText: String? = nil
    var slashDirective: String? = nil
    var badges: [FfiPromptBadge] = []
    var inferredBadges: [FfiPromptBadge] = []
    var blocks: [FfiRichBlock] = []
    var timestampMs: Int64? = nil
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var hostId: String? = nil
    var workspaceCwd: String? = nil
    var onOpenSource: (() -> Void)? = nil
    var onCopy: (() -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil
    private var imageReaderActions: StageTurnActions? = nil

    @Environment(\.orbitPalette) private var palette

    init(
        sourceTitle: String?,
        text: String,
        rawText: String? = nil,
        copyText: String? = nil,
        slashDirective: String? = nil,
        badges: [FfiPromptBadge] = [],
        inferredBadges: [FfiPromptBadge] = [],
        blocks: [FfiRichBlock] = [],
        timestampMs: Int64? = nil,
        deliveryStatus: FfiAgentMessageDeliveryStatus? = nil,
        hostId: String? = nil,
        workspaceCwd: String? = nil,
        onOpenSource: (() -> Void)? = nil,
        onCopy: (() -> Void)? = nil,
        onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil,
        onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil,
        imageReaderActions: StageTurnActions? = nil
    ) {
        self.sourceTitle = sourceTitle
        self.text = text
        self.rawText = rawText
        self.copyText = copyText
        self.slashDirective = slashDirective
        self.badges = badges
        self.inferredBadges = inferredBadges
        self.blocks = blocks
        self.timestampMs = timestampMs
        self.deliveryStatus = deliveryStatus
        self.hostId = hostId
        self.workspaceCwd = workspaceCwd
        self.onOpenSource = onOpenSource
        self.onCopy = onCopy
        self.onOpenFileLink = onOpenFileLink
        self.onOpenImageGallery = onOpenImageGallery
        self.imageReaderActions = imageReaderActions
    }

    @MainActor
    init(
        selectedHostId: String?,
        actions: StageTurnActions,
        sourceHostId: String?,
        sourceAgentId: String?,
        sourceTitle: String?,
        text: String,
        rawText: String? = nil,
        copyText: String? = nil,
        slashDirective: String? = nil,
        badges: [FfiPromptBadge] = [],
        inferredBadges: [FfiPromptBadge] = [],
        blocks: [FfiRichBlock] = [],
        timestampMs: Int64? = nil,
        deliveryStatus: FfiAgentMessageDeliveryStatus? = nil,
        onOpenImageGallery: ((PromptImageGalleryPresentation) -> Void)? = nil
    ) {
        let resolvedTitle = actions.resolveDirectiveSourceTitle(
            hostId: sourceHostId,
            agentId: sourceAgentId,
            explicitTitle: sourceTitle
        )
        let navigableTarget = actions.resolveNavigableSourceTarget(
            sourceHostId: sourceHostId,
            sourceAgentId: sourceAgentId,
            selectedHostId: selectedHostId
        )
        let sanitizedBody = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(text)
        let effectiveCopy: String = {
            if let explicitCopy = copyText {
                let cleaned = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(explicitCopy)
                if !cleaned.isEmpty { return cleaned }
            }
            let cleanSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !cleanSlash.isEmpty {
                return sanitizedBody.isEmpty ? cleanSlash : "\(cleanSlash) \(sanitizedBody)"
            }
            return sanitizedBody
        }()
        self.init(
            sourceTitle: resolvedTitle,
            text: text,
            rawText: rawText,
            copyText: effectiveCopy,
            slashDirective: slashDirective,
            badges: badges,
            inferredBadges: inferredBadges,
            blocks: blocks,
            timestampMs: timestampMs,
            deliveryStatus: deliveryStatus,
            hostId: selectedHostId,
            workspaceCwd: actions.activeCwd,
            onOpenSource: navigableTarget.map { target in
                {
                    actions.hapticLight()
                    actions.openSourceAgent(target.hostId, target.agentId)
                }
            },
            onCopy: effectiveCopy.isEmpty ? nil : {
                actions.copyPromptText(effectiveCopy)
            },
            onOpenFileLink: { target in
                actions.openWorkspaceFiles(
                    initialPath: target.path,
                    line: target.line,
                    endLine: target.endLine
                )
            },
            onOpenImageGallery: onOpenImageGallery,
            imageReaderActions: actions
        )
    }

    private static func isProvenanceBadge(_ badge: FfiPromptBadge) -> Bool {
        badge.kind == "source" || badge.kind == "provenance" || badge.kind == "channel"
    }

    private var cleanText: String {
        OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(text)
    }

    private var filteredBadges: [FfiPromptBadge] {
        badges.filter { !Self.isProvenanceBadge($0) }
    }

    private var filteredInferredBadges: [FfiPromptBadge] {
        inferredBadges.filter { !Self.isProvenanceBadge($0) }
    }

    private var hasSlashDirective: Bool {
        !(slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var visibleDelivery: OrbitVisibleDeliveryStatus? {
        OrbitSubagentDisplayLogic.visibleDeliveryStatus(deliveryStatus?.logicKind)
    }

    private var isDeliveryFailure: Bool {
        visibleDelivery?.isFailure == true
    }

    private var sourceLabel: String {
        let trimmed = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty {
            return OrbitL10n.fmt("From %@", trimmed)
        }
        return OrbitL10n.tr("Delegated directive")
    }

    private func canRenderPrecomputedBlocks(for content: String) -> Bool {
        guard !blocks.isEmpty else { return false }
        if let rawText, content != rawText.trimmingCharacters(in: .whitespacesAndNewlines) {
            return false
        }
        if case let .paragraph(spans)? = blocks.first,
           let firstSpan = spans.first?.text,
           OrbitSubagentDisplayLogic.isInternalDirectiveWrapperPrefix(firstSpan) {
            return false
        }
        return true
    }

    private func resolvedCopyPayload(for content: String) -> String {
        if let copyText {
            let cleaned = OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(copyText)
            if !cleaned.isEmpty { return cleaned }
        }
        let cleanSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanSlash.isEmpty {
            return content.isEmpty ? cleanSlash : "\(cleanSlash) \(content)"
        }
        return content
    }

    var body: some View {
        let content = cleanText
        let promptBadges = filteredBadges
        let promptInferred = filteredInferredBadges
        let hasContent = !content.isEmpty || !promptBadges.isEmpty || !promptInferred.isEmpty || hasSlashDirective
        if hasContent {
            let copyPayload = resolvedCopyPayload(for: content)
            let usePrecomputedBlocks = canRenderPrecomputedBlocks(for: content)
            let scopedImageReader: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?)? = {
                guard let scopedActions = imageReaderActions else { return nil }
                return { @Sendable hostId, cwd, path in
                    await scopedActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                }
            }()
            VStack(alignment: .trailing, spacing: 3) {
                provenanceRow

                UserPromptBubbleView(
                    text: rawText ?? content,
                    badges: promptBadges,
                    displayText: content,
                    slashDirective: slashDirective,
                    inferredBadges: promptInferred,
                    blocks: usePrecomputedBlocks ? blocks : [],
                    timestampMs: timestampMs,
                    hostId: hostId,
                    cwd: workspaceCwd ?? "",
                    isBusy: false,
                    onCopy: copyPayload.isEmpty ? nil : {
                        if let onCopy {
                            onCopy()
                        } else {
                            UIPasteboard.general.string = copyPayload
                            OrbitHaptics.trigger(.light)
                        }
                    },
                    onRewind: nil,
                    onOpenFileLink: onOpenFileLink.map { handler in
                        { path, line, endLine in
                            handler(OrbitPathLogic.FileTarget(path: path, line: line, endLine: endLine))
                        }
                    },
                    onOpenImageGallery: onOpenImageGallery,
                    imageReader: scopedImageReader
                )
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var provenanceRow: some View {
        HStack(spacing: 6) {
            sourceLabelView

            if let delivery = visibleDelivery {
                Text(OrbitL10n.tr(delivery.localizationKey))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(delivery.isFailure ? palette.danger : palette.warning)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
        }
        .padding(.leading, 52)
        .padding(.trailing, 6)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private var sourceLabelView: some View {
        let labelContent = HStack(spacing: 4) {
            Image(systemName: isDeliveryFailure ? "exclamationmark.triangle" : "text.bubble")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isDeliveryFailure ? palette.danger : palette.fgMuted)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)

            Text(sourceLabel)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)
                .truncationMode(.tail)

            if onOpenSource != nil {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(palette.fgMuted.opacity(0.75))
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 2)

        if let onOpenSource {
            Button(action: onOpenSource) {
                labelContent
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sourceLabel)
            .accessibilityHint(OrbitL10n.tr("Open"))
        } else {
            labelContent
                .accessibilityElement(children: .combine)
        }
    }
}

// MARK: - Inter-Agent Peer Message / Finish Notification / Heartbeat / Child Permission Card

struct AgentMessageCardView: View {
    let selectedHostId: String?
    let actions: StageTurnActions
    let kind: FfiAgentMessageKind
    let sourceAgentId: String?
    let sourceHostId: String?
    let sourceTitle: String?
    let event: String?
    let text: String
    let permissionContext: FfiPermissionCheckpointRef?
    var isPermissionStillLive: Bool = true
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var queuedAtMs: Int64? = nil
    var dispatchedAtMs: Int64? = nil
    var settledAtMs: Int64? = nil
    let blocks: [FfiRichBlock]
    let timestampMs: Int64?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHeartbeatExpanded = false
    @State private var resolvedChildDecision: String? = nil
    @State private var asyncParsedBlocks: [FfiRichBlock]? = nil
    @State private var asyncParsedKey: String = ""

    private var effectiveMarkdownBlocks: [FfiRichBlock] {
        if !blocks.isEmpty { return blocks }
        let key = AgentMessageMarkdownCache.cacheKey(for: text)
        if asyncParsedKey == key, let parsed = asyncParsedBlocks {
            return parsed
        }
        return AgentMessageMarkdownCache.blocks.object(forKey: key as NSString)?.blocks ?? []
    }

    private func loadAsyncMarkdownIfNeeded() async {
        guard blocks.isEmpty else { return }
        let raw = text
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let key = AgentMessageMarkdownCache.cacheKey(for: raw)
        if let hit = AgentMessageMarkdownCache.blocks.object(forKey: key as NSString) {
            if asyncParsedKey != key {
                asyncParsedKey = key
                asyncParsedBlocks = hit.blocks
            }
            return
        }
        // Dwell briefly on cache miss so cards skipped during fast scrollbar scrubbing skip detached parsing.
        do {
            try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        let parsed = await Task.detached(priority: .utility) {
            parseMarkdownPreview(markdown: raw, streaming: false)
        }.value
        guard !Task.isCancelled else { return }
        AgentMessageMarkdownCache.blocks.setObject(
            ParsedMarkdownBlocksBox(parsed),
            forKey: key as NSString,
            cost: max(64, raw.utf8.count * 4)
        )
        asyncParsedKey = key
        asyncParsedBlocks = parsed
    }

    private var deliveryBadgeSpec: (label: String, color: Color)? {
        guard let visible = OrbitSubagentDisplayLogic.visibleDeliveryStatus(deliveryStatus?.logicKind) else {
            return nil
        }
        return (OrbitL10n.tr(visible.localizationKey), visible.isFailure ? palette.danger : palette.warning)
    }

    private var headerTitle: String {
        let trimmed = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sender = (trimmed?.isEmpty == false) ? trimmed : nil
        switch kind {
        case .heartbeat:
            return sender.map { OrbitL10n.fmt("Heartbeat · %@", $0) } ?? OrbitL10n.tr("Heartbeat Wake-up")
        case .finishNotification:
            return sender.map { OrbitL10n.fmt("%@ finished", $0) } ?? OrbitL10n.tr("Child agent finished")
        case .directMessage:
            if permissionContext != nil {
                return sender.map { OrbitL10n.fmt("Approval Needed · %@", $0) } ?? OrbitL10n.tr("Child Approval Needed")
            }
            return sender.map { OrbitL10n.fmt("Message from %@", $0) } ?? OrbitL10n.tr("Peer Message")
        }
    }

    private var accentColor: Color {
        if permissionContext != nil { return palette.warning }
        switch kind {
        case .heartbeat: return palette.fgMuted
        case .finishNotification: return palette.direct
        case .directMessage: return palette.accentViolet
        }
    }

    private var iconName: String {
        if permissionContext != nil { return "exclamationmark.shield.fill" }
        switch kind {
        case .heartbeat: return "heart.text.square"
        case .finishNotification: return "checkmark.circle.fill"
        case .directMessage: return "bubble.left.and.bubble.right.fill"
        }
    }

    private var canJumpToSource: Bool {
        guard let aid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !aid.isEmpty else {
            return false
        }
        return true
    }

    var body: some View {
        if kind == .heartbeat && permissionContext == nil {
            let hasHeartbeatBody = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    guard hasHeartbeatBody else { return }
                    actions.hapticLight()
                    let nextExpanded = !isHeartbeatExpanded
                    actions.notifyManualDisclosureToggle(expanding: nextExpanded)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isHeartbeatExpanded = nextExpanded
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(headerTitle)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if hasHeartbeatBody {
                            StepDisclosureChevron(isExpanded: isHeartbeatExpanded, opacity: 1.0)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    .frame(minHeight: OrbitSpacing.hitTarget, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasHeartbeatBody)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(headerTitle)
                .accessibilityValue(hasHeartbeatBody ? (isHeartbeatExpanded ? OrbitL10n.tr("Expanded") : OrbitL10n.tr("Collapsed")) : "")

                if isHeartbeatExpanded && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RichMarkdownView(
                        blocks: effectiveMarkdownBlocks,
                        fallbackText: text,
                        workspaceCwd: actions.activeCwd,
                        onOpenFileLink: { target in
                            actions.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine
                            )
                        }
                    )
                    .task(id: "\(blocks.isEmpty):\(text.utf8.count):\(text.hashValue)") {
                        await loadAsyncMarkdownIfNeeded()
                    }
                    .padding(.bottom, OrbitSpacing.sm)
                    .transition(orbitDisclosureTransition(reduceMotion: reduceMotion))
                }
            }
            .padding(.horizontal, OrbitSpacing.md)
            .background(palette.subtleFill.opacity(0.65))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        } else {
            VStack(alignment: .leading, spacing: OrbitSpacing.sm) {
                HStack(spacing: 8) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accentColor)
                        .accessibilityHidden(true)

                    Text(headerTitle)
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    if let badge = deliveryBadgeSpec {
                        Text(badge.label)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(badge.color)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(badge.color.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if canJumpToSource,
                       let rawAid = sourceAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawAid.isEmpty {
                        let resolvedSourceHostId: String = {
                            if let shid = sourceHostId?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !shid.isEmpty {
                                return shid
                            }
                            return (actions.currentHostId ?? selectedHostId ?? "")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                        }()
                        Button {
                            actions.hapticLight()
                            if !resolvedSourceHostId.isEmpty {
                                actions.openSourceAgent(resolvedSourceHostId, rawAid)
                            } else {
                                actions.selectAgent(rawAid)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Open"))
                                .font(OrbitTypography.meta(.semibold))
                                .foregroundStyle(accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(accentColor.opacity(palette.isDark ? 0.18 : 0.14), in: Capsule())
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Open"))
                    }
                }

                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    RichMarkdownView(
                        blocks: effectiveMarkdownBlocks,
                        fallbackText: text,
                        workspaceCwd: actions.activeCwd,
                        onOpenFileLink: { target in
                            actions.openWorkspaceFiles(
                                initialPath: target.path,
                                line: target.line,
                                endLine: target.endLine
                            )
                        }
                    )
                    .task(id: "\(blocks.isEmpty):\(text.utf8.count):\(text.hashValue)") {
                        await loadAsyncMarkdownIfNeeded()
                    }
                }

                if let perm = permissionContext {
                    OrbitHairline()
                    if let decided = resolvedChildDecision {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.direct)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.fmt("Responded: %@", OrbitFormatters.decisionLabel(decided)))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .accessibilityElement(children: .combine)
                    } else if !isPermissionStillLive {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle")
                                .font(.system(size: 12))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Resolved"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        let baseDecisions = perm.allowedDecisions.isEmpty
                            ? ["deny", "allow_always", "allow"]
                            : perm.allowedDecisions
                        let canAlways = OrbitPermissionSafetyLogic.shouldAllowAlwaysPermission(
                            title: headerTitle,
                            commandOrPath: text,
                            toolName: nil,
                            argumentsJson: nil,
                            allowedDecisions: baseDecisions
                        )
                        let decisions = baseDecisions
                            .filter { canAlways || OrbitDecisionLogic.classify($0) != .allowAlways }
                            .sorted { lhs, rhs in
                                let rank: (String) -> Int = { raw in
                                    switch OrbitDecisionLogic.classify(raw) {
                                    case .decline, .cancel: return 0
                                    case .allowAlways, .allowSession: return 1
                                    case .allowOnce, .custom: return 2
                                    }
                                }
                                return rank(lhs) < rank(rhs)
                            }
                        let decisionButton: (String, Bool) -> AnyView = { dec, singleLine in
                            let kind = OrbitDecisionLogic.classify(dec)
                            let isDeny = (kind == .decline || kind == .cancel)
                            let isPrimary = (kind == .allowOnce)
                            return AnyView(
                                Button {
                                    OrbitHaptics.trigger(.action)
                                    resolvedChildDecision = dec
                                    actions.resolveChildPermission(
                                        childHostId: perm.childHostId,
                                        childAgentId: perm.childAgentId,
                                        requestId: perm.permissionRequestId,
                                        decision: dec
                                    )
                                } label: {
                                    Text(OrbitFormatters.decisionLabel(dec))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(singleLine ? 1 : 2)
                                        .minimumScaleFactor(singleLine ? 0.9 : 1.0)
                                        .fixedSize(horizontal: singleLine, vertical: false)
                                        .foregroundStyle(
                                            isDeny ? palette.danger :
                                            isPrimary ? palette.onPrimary :
                                            palette.fgPrimary
                                        )
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                                        .background(
                                            isDeny ? palette.danger.opacity(palette.isDark ? 0.16 : 0.12) :
                                            isPrimary ? palette.primary :
                                            palette.subtleFill,
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        )
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            )
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: OrbitSpacing.sm) {
                                ForEach(decisions, id: \.self) { dec in
                                    decisionButton(dec, true)
                                }
                            }
                            VStack(spacing: OrbitSpacing.xs) {
                                ForEach(decisions.reversed(), id: \.self) { dec in
                                    decisionButton(dec, false)
                                }
                            }
                        }
                    }
                }
            }
            .padding(OrbitSpacing.md)
            .background(accentColor.opacity(palette.isDark ? 0.10 : 0.06))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.28), lineWidth: 0.5)
            )
        }
    }
}
