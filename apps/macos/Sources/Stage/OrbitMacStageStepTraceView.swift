import AppKit
import SwiftUI

// MARK: - Shared Session-Scoped Disclosure Persistence (400-Entry LRU via OrbitDisclosureStateStore)

@MainActor
final class OrbitMacDisclosureCoordinator {
    static let shared = OrbitMacDisclosureCoordinator()

    private var store = OrbitDisclosureStateStore(maxEntries: OrbitDisclosureStateStore.defaultMaxEntries)

    private init() {}

    func peek(agentId: String, turnIndex: Int, workOrdinal: Int, anchorSeq: Int64) -> Bool? {
        store.peek(agentId: agentId, turnIndex: turnIndex, workOrdinal: workOrdinal, anchorSeq: anchorSeq)
    }

    func get(agentId: String, turnIndex: Int, workOrdinal: Int, anchorSeq: Int64) -> Bool? {
        store.get(agentId: agentId, turnIndex: turnIndex, workOrdinal: workOrdinal, anchorSeq: anchorSeq)
    }

    func set(agentId: String, turnIndex: Int, workOrdinal: Int, anchorSeq: Int64, expanded: Bool) {
        store.set(
            agentId: agentId,
            turnIndex: turnIndex,
            workOrdinal: workOrdinal,
            anchorSeq: anchorSeq,
            expanded: expanded
        )
    }

    func migrateAgent(from: String, to: String) {
        store.migrateAgent(from: from, to: to)
    }

    func clear() {
        store.clear()
    }

    static func defaultExpanded(
        mode: OrbitMacWindowPreferences.StepDisplayMode,
        isWorkActive: Bool,
        autoOpenForError: Bool
    ) -> Bool {
        switch mode {
        case .alwaysExpanded:
            return true
        case .alwaysCollapsed:
            return autoOpenForError
        case .expandActive:
            return isWorkActive || autoOpenForError
        }
    }
}

// MARK: - Bounded Step-Trace Presentation Cache (Eliminates Per-Render JSON & 15-Regex Reparsing)

@MainActor
private enum OrbitStepTracePresentationCache {
    private final class StringArrayBox: NSObject {
        let value: [String]
        init(_ value: [String]) { self.value = value }
    }

    private final class PeerArgsBox: NSObject {
        let recipient: String?
        let message: String?
        init(recipient: String?, message: String?) {
            self.recipient = recipient
            self.message = message
        }
    }

    private final class DirectAgentMsgBox: NSObject {
        let presentation: OrbitDirectAgentMessagePresentation
        let resolvedBody: String
        let preview: String
        init(presentation: OrbitDirectAgentMessagePresentation, resolvedBody: String, preview: String) {
            self.presentation = presentation
            self.resolvedBody = resolvedBody
            self.preview = preview
        }
    }

    private final class CleanReportBox: NSObject {
        let cleanBody: String
        let preview: String
        init(cleanBody: String, preview: String) {
            self.cleanBody = cleanBody
            self.preview = preview
        }
    }

    private static let stringArrayCache: NSCache<NSString, StringArrayBox> = {
        let c = NSCache<NSString, StringArrayBox>()
        c.countLimit = 256
        return c
    }()

    private static let peerArgsCache: NSCache<NSString, PeerArgsBox> = {
        let c = NSCache<NSString, PeerArgsBox>()
        c.countLimit = 256
        return c
    }()

    private static let directAgentMsgCache: NSCache<NSString, DirectAgentMsgBox> = {
        let c = NSCache<NSString, DirectAgentMsgBox>()
        c.countLimit = 256
        return c
    }()

    private static let cleanReportCache: NSCache<NSString, CleanReportBox> = {
        let c = NSCache<NSString, CleanReportBox>()
        c.countLimit = 256
        return c
    }()

    static func stringArray(key: String, fromJson raw: String) -> [String] {
        let cacheKey = "\(key):\(raw.hashValue):\(raw.utf8.count)" as NSString
        if let hit = stringArrayCache.object(forKey: cacheKey) {
            return hit.value
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed: [String]
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj[key] as? [Any] {
            parsed = list.compactMap { item -> String? in
                guard let s = item as? String else { return nil }
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : clean
            }
        } else {
            parsed = []
        }
        stringArrayCache.setObject(StringArrayBox(parsed), forKey: cacheKey)
        return parsed
    }

    static func peerMessageArgs(_ raw: String) -> (recipient: String?, message: String?) {
        let cacheKey = "\(raw.hashValue):\(raw.utf8.count)" as NSString
        if let hit = peerArgsCache.object(forKey: cacheKey) {
            return (hit.recipient, hit.message)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            peerArgsCache.setObject(PeerArgsBox(recipient: nil, message: nil), forKey: cacheKey)
            return (nil, nil)
        }
        func firstString(_ keys: [String]) -> String? {
            for k in keys {
                if let val = obj[k] as? String {
                    let clean = val.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { return clean }
                }
            }
            return nil
        }
        let recipient = firstString(["Recipient", "recipient", "agent_id", "target_agent_id", "to", "peer"])
        let message = firstString(["Message", "message", "prompt", "text", "content"])
        peerArgsCache.setObject(PeerArgsBox(recipient: recipient, message: message), forKey: cacheKey)
        return (recipient, message)
    }

    static func directAgentMessage(
        text: String,
        sourceAgentId: String?,
        sourceHostId: String?,
        sourceTitle: String?,
        event: String?
    ) -> (presentation: OrbitDirectAgentMessagePresentation, resolvedBody: String, preview: String) {
        let key = "\(text.hashValue):\(text.utf8.count):\(sourceAgentId ?? ""):\(sourceHostId ?? ""):\(sourceTitle ?? ""):\(event ?? "")" as NSString
        if let hit = directAgentMsgCache.object(forKey: key) {
            return (hit.presentation, hit.resolvedBody, hit.preview)
        }
        let cleaned = OrbitStageParityLogic.extractDirectAgentMessagePresentation(
            text,
            sourceAgentId: sourceAgentId,
            sourceHostId: sourceHostId,
            sourceTitle: sourceTitle,
            event: event
        )
        let resolvedBody = cleaned.cleanText.isEmpty
            ? OrbitStageParityLogic.extractCleanAgentMessageBody(text)
            : cleaned.cleanText
        let preview = OrbitStageParityLogic.formatCleanAgentMessagePreview(resolvedBody)
        directAgentMsgCache.setObject(
            DirectAgentMsgBox(presentation: cleaned, resolvedBody: resolvedBody, preview: preview),
            forKey: key
        )
        return (cleaned, resolvedBody, preview)
    }

    static func cleanFinishReport(text: String) -> (cleanBody: String, preview: String) {
        let key = "\(text.hashValue):\(text.utf8.count)" as NSString
        if let hit = cleanReportCache.object(forKey: key) {
            return (hit.cleanBody, hit.preview)
        }
        let cleanBody = OrbitStageParityLogic.extractCleanAgentMessageBody(text)
        let preview = OrbitStageParityLogic.formatCleanAgentMessagePreview(cleanBody)
        cleanReportCache.setObject(CleanReportBox(cleanBody: cleanBody, preview: preview), forKey: key)
        return (cleanBody, preview)
    }
}

// MARK: - Native macOS Step Disclosures, Vertical Trace Rail, Tool Rows, Inline Diffs & Milestones

/// Completed-turn summary disclosure (`Worked for 12s` / `6 steps`), honoring `stepDisplayMode`
/// and persisted manual toggles in `OrbitMacDisclosureCoordinator`.
struct OrbitMacTurnWorkedDisclosure: View {
    let fold: OrbitStageCompletedWorkFold
    let cwd: String
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let agentId: String
    let turnIndex: Int
    let anchorSeq: Int64
    let stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode
    let liveSubagents: [OrbitOverviewSubagentItem]
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let onAskSideQuestion: ((String) -> Void)?

    @State private var isExpanded: Bool
    @State private var hasManualOverride: Bool
    @State private var isHeaderHovered: Bool = false

    init(
        fold: OrbitStageCompletedWorkFold,
        cwd: String,
        density: OrbitPlatformDensity,
        highlightQuery: String,
        router: OrbitMacStageActionRouter,
        agentId: String = "",
        turnIndex: Int = 0,
        anchorSeq: Int64 = 0,
        stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode = .expandActive,
        liveSubagents: [OrbitOverviewSubagentItem] = [],
        subagentEntries: [FfiSessionSubagentEntry] = [],
        onAskSideQuestion: ((String) -> Void)? = nil
    ) {
        self.fold = fold
        self.cwd = cwd
        self.density = density
        self.highlightQuery = highlightQuery
        self.router = router
        self.agentId = agentId
        self.turnIndex = turnIndex
        self.anchorSeq = anchorSeq
        self.stepDisplayMode = stepDisplayMode
        self.liveSubagents = liveSubagents
        self.subagentEntries = subagentEntries
        self.onAskSideQuestion = onAskSideQuestion

        let saved = OrbitMacDisclosureCoordinator.shared.peek(
            agentId: agentId,
            turnIndex: turnIndex,
            workOrdinal: -1,
            anchorSeq: anchorSeq
        )
        if let saved {
            _isExpanded = State(initialValue: saved)
            _hasManualOverride = State(initialValue: true)
        } else {
            _isExpanded = State(
                initialValue: OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: stepDisplayMode,
                    isWorkActive: false,
                    autoOpenForError: fold.autoOpenForError
                )
            )
            _hasManualOverride = State(initialValue: false)
        }
    }

    private var headlineText: String {
        if let durationMs = fold.durationMs, durationMs >= 1_000 {
            return OrbitL10n.fmt("Worked for %@", OrbitMacStageLogic.formatCompactDuration(ms: durationMs))
        }
        return fold.fallbackLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                let next = !isExpanded
                hasManualOverride = true
                OrbitMacDisclosureCoordinator.shared.set(
                    agentId: agentId,
                    turnIndex: turnIndex,
                    workOrdinal: -1,
                    anchorSeq: anchorSeq,
                    expanded: next
                )
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded = next
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12)

                    Text(headlineText)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            isHeaderHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                        )
                        .lineLimit(1)

                    if fold.unrecoveredFailureCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10.5))
                            Text(
                                fold.unrecoveredFailureCount == 1
                                    ? OrbitL10n.tr("1 failed")
                                    : OrbitL10n.fmt("%d failed", fold.unrecoveredFailureCount)
                            )
                            .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(Color(nsColor: .systemRed))
                    }
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isHeaderHovered = hovering
            }

            if isExpanded {
                OrbitMacStepTimelineRail(
                    items: fold.items,
                    cwd: cwd,
                    density: density,
                    isLiveActive: false,
                    autoExpandErrors: fold.autoOpenForError,
                    foldHint: fold.foldHint,
                    highlightQuery: highlightQuery,
                    router: router,
                    liveSubagents: liveSubagents,
                    subagentEntries: subagentEntries,
                    onAskSideQuestion: onAskSideQuestion
                )
            }
        }
        .onChange(of: "\(agentId)::\(turnIndex)::\(anchorSeq)") { _, _ in
            if let saved = OrbitMacDisclosureCoordinator.shared.peek(
                agentId: agentId,
                turnIndex: turnIndex,
                workOrdinal: -1,
                anchorSeq: anchorSeq
            ) {
                hasManualOverride = true
                isExpanded = saved
            } else {
                hasManualOverride = false
                isExpanded = OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: stepDisplayMode,
                    isWorkActive: false,
                    autoOpenForError: fold.autoOpenForError
                )
            }
        }
        .onChange(of: stepDisplayMode) { _, nextMode in
            guard !hasManualOverride else { return }
            let target = OrbitMacDisclosureCoordinator.defaultExpanded(
                mode: nextMode,
                isWorkActive: false,
                autoOpenForError: fold.autoOpenForError
            )
            if isExpanded != target {
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded = target
                }
            }
        }
    }
}

/// Interleaved or live step-group disclosure inside a turn with `stepDisplayMode`,
/// 400-entry LRU manual toggle persistence, and a 300ms settle cooldown so manual toggles
/// never fight live streaming transitions.
struct OrbitMacStepGroupDisclosure: View, Equatable {
    private static let autoCollapseCooldownNs: UInt64 = 300_000_000

    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let isWorkActive: Bool
    let autoOpenForError: Bool
    let liveStartedAtMs: Int64?
    let foldHint: FfiTurnFoldHint?
    let cwd: String
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let agentId: String
    let turnIndex: Int
    let workOrdinal: Int
    let anchorSeq: Int64
    let stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]
    let onAskSideQuestion: ((String) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool
    @State private var hasManualOverride: Bool
    @State private var isHeaderHovered: Bool = false
    @State private var autoCollapseTask: Task<Void, Never>? = nil

    static func == (lhs: OrbitMacStepGroupDisclosure, rhs: OrbitMacStepGroupDisclosure) -> Bool {
        lhs.router === rhs.router
            && lhs.isWorkActive == rhs.isWorkActive
            && lhs.autoOpenForError == rhs.autoOpenForError
            && lhs.liveStartedAtMs == rhs.liveStartedAtMs
            && lhs.foldHint == rhs.foldHint
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.agentId == rhs.agentId
            && lhs.turnIndex == rhs.turnIndex
            && lhs.workOrdinal == rhs.workOrdinal
            && lhs.anchorSeq == rhs.anchorSeq
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.summary == rhs.summary
            && lhs.items == rhs.items
    }

    init(
        items: [FfiTimelineItem],
        summary: FfiWorkSummaryResult,
        isWorkActive: Bool,
        autoOpenForError: Bool,
        liveStartedAtMs: Int64?,
        foldHint: FfiTurnFoldHint?,
        cwd: String,
        density: OrbitPlatformDensity,
        highlightQuery: String,
        router: OrbitMacStageActionRouter,
        agentId: String = "",
        turnIndex: Int = 0,
        workOrdinal: Int = 0,
        anchorSeq: Int64 = 0,
        stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode = .expandActive,
        liveSubagents: [OrbitOverviewSubagentItem] = [],
        subagentEntries: [FfiSessionSubagentEntry] = [],
        onAskSideQuestion: ((String) -> Void)? = nil
    ) {
        self.items = items
        self.summary = summary
        self.isWorkActive = isWorkActive
        self.autoOpenForError = autoOpenForError
        self.liveStartedAtMs = liveStartedAtMs
        self.foldHint = foldHint
        self.cwd = cwd
        self.density = density
        self.highlightQuery = highlightQuery
        self.router = router
        self.agentId = agentId
        self.turnIndex = turnIndex
        self.workOrdinal = workOrdinal
        self.anchorSeq = anchorSeq
        self.stepDisplayMode = stepDisplayMode
        self.liveSubagents = liveSubagents
        self.subagentEntries = subagentEntries
        self.onAskSideQuestion = onAskSideQuestion

        let saved = OrbitMacDisclosureCoordinator.shared.peek(
            agentId: agentId,
            turnIndex: turnIndex,
            workOrdinal: workOrdinal,
            anchorSeq: anchorSeq
        )
        if let saved {
            _isExpanded = State(initialValue: saved)
            _hasManualOverride = State(initialValue: true)
        } else {
            _isExpanded = State(
                initialValue: OrbitMacDisclosureCoordinator.defaultExpanded(
                    mode: stepDisplayMode,
                    isWorkActive: isWorkActive,
                    autoOpenForError: autoOpenForError
                )
            )
            _hasManualOverride = State(initialValue: false)
        }
    }

    private var headerTitle: String {
        if isWorkActive {
            let live = summary.liveLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty { return live }
            return OrbitL10n.tr("Working…")
        }
        let settled = summary.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !settled.isEmpty { return settled }
        return items.count == 1 ? OrbitL10n.tr("1 step") : OrbitL10n.fmt("%d steps", items.count)
    }

    /// Semantic SF Symbol for the currently active running tool or thinking item.
    private var liveActivitySymbol: String? {
        for item in items.reversed() {
            switch item {
            case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, diffFiles, _):
                if status == .running {
                    if case let .generic(toolName, argumentsJson) = detail {
                        if OrbitStageParityLogic.isTimerToolName(toolName) {
                            return "timer"
                        }
                        if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                            return "person.2"
                        }
                        if OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                            return "paperplane"
                        }
                    }
                    let step = OrbitMacStageLogic.resolveToolStep(
                        status: status,
                        summaryTitle: summaryTitle,
                        detail: detail,
                        descriptor: descriptor,
                        diffFiles: diffFiles,
                        cwd: cwd
                    )
                    return OrbitMacStageLogic.sfSymbol(for: step.iconKind)
                }
            case .assistantThinking:
                return OrbitStageParityLogic.thinkingSymbol
            default:
                continue
            }
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if items.isEmpty {
                liveIndicatorHeader
            } else {
                Button {
                    autoCollapseTask?.cancel()
                    autoCollapseTask = nil
                    let next = !isExpanded
                    hasManualOverride = true
                    OrbitMacDisclosureCoordinator.shared.set(
                        agentId: agentId,
                        turnIndex: turnIndex,
                        workOrdinal: workOrdinal,
                        anchorSeq: anchorSeq,
                        expanded: next
                    )
                    withAnimation(.easeOut(duration: 0.16)) {
                        isExpanded = next
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isWorkActive {
                            if let symbol = liveActivitySymbol {
                                Image(systemName: symbol)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    .symbolEffect(
                                        .pulse.byLayer,
                                        options: .repeating.speed(0.85),
                                        isActive: !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                                    )
                                    .frame(width: 12, height: 12)
                            } else {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.78)
                                    .frame(width: 12, height: 12)
                            }
                        } else {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .frame(width: 12)
                        }

                        Text(headerTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(
                                isWorkActive || isHeaderHovered
                                    ? Color(nsColor: .labelColor)
                                    : Color(nsColor: .secondaryLabelColor)
                            )
                            .lineLimit(1)

                        if isWorkActive, let detail = summary.liveDetail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        if isWorkActive, let startedAtMs = liveStartedAtMs {
                            OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
                        } else if summary.counts.unrecoveredFailureCount > 0 && !summary.labelIncludesFailure {
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10.5))
                                Text(
                                    summary.counts.unrecoveredFailureCount == 1
                                        ? OrbitL10n.tr("1 failed")
                                        : OrbitL10n.fmt("%d failed", summary.counts.unrecoveredFailureCount)
                                )
                                .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(Color(nsColor: .systemRed))
                        }

                        if isWorkActive {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHeaderHovered = hovering
                }

                if isExpanded {
                    OrbitMacStepTimelineRail(
                        items: items,
                        cwd: cwd,
                        density: density,
                        isLiveActive: isWorkActive,
                        autoExpandErrors: autoOpenForError,
                        foldHint: foldHint,
                        highlightQuery: highlightQuery,
                        router: router,
                        liveSubagents: liveSubagents,
                        subagentEntries: subagentEntries,
                        onAskSideQuestion: onAskSideQuestion
                    )
                }
            }
        }
        .onAppear {
            if let saved = OrbitMacDisclosureCoordinator.shared.get(
                agentId: agentId,
                turnIndex: turnIndex,
                workOrdinal: workOrdinal,
                anchorSeq: anchorSeq
            ) {
                hasManualOverride = true
                if isExpanded != saved {
                    isExpanded = saved
                }
            }
        }
        .onChange(of: isWorkActive) { _, active in
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            guard !hasManualOverride else { return }

            switch stepDisplayMode {
            case .alwaysExpanded:
                if !isExpanded {
                    withAnimation(.easeOut(duration: 0.16)) { isExpanded = true }
                }
            case .alwaysCollapsed:
                if !active && !autoOpenForError && isExpanded {
                    scheduleAutoCollapseWithCooldown()
                }
            case .expandActive:
                if active {
                    if !isExpanded {
                        withAnimation(.easeOut(duration: 0.16)) { isExpanded = true }
                    }
                } else if !autoOpenForError && isExpanded {
                    scheduleAutoCollapseWithCooldown()
                }
            }
        }
        .onChange(of: stepDisplayMode) { _, nextMode in
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
            guard !hasManualOverride else { return }
            let target = OrbitMacDisclosureCoordinator.defaultExpanded(
                mode: nextMode,
                isWorkActive: isWorkActive,
                autoOpenForError: autoOpenForError
            )
            if isExpanded != target {
                withAnimation(.easeOut(duration: 0.16)) {
                    isExpanded = target
                }
            }
        }
        .onDisappear {
            autoCollapseTask?.cancel()
            autoCollapseTask = nil
        }
    }

    private func scheduleAutoCollapseWithCooldown() {
        autoCollapseTask?.cancel()
        autoCollapseTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: Self.autoCollapseCooldownNs)
            } catch {
                return
            }
            guard !Task.isCancelled, !isWorkActive, !hasManualOverride, !autoOpenForError else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                isExpanded = false
            }
        }
    }

    private var liveIndicatorHeader: some View {
        HStack(spacing: 7) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.78)
                .frame(width: 12, height: 12)
            Text(headerTitle)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .lineLimit(1)
            if let startedAtMs = liveStartedAtMs {
                OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
            }
        }
        .padding(.vertical, 3)
    }
}

/// Live 1-second ticking elapsed duration label that automatically pauses when app/window is hidden or occluded.
struct OrbitMacLiveElapsedLabel: View {
    let startedAtMs: Int64

    var body: some View {
        if OrbitMacAppVisibilityState.shared.isVisible {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                elapsedText(nowMs: Int64(context.date.timeIntervalSince1970 * 1_000))
            }
        } else {
            elapsedText(nowMs: Int64(Date().timeIntervalSince1970 * 1_000))
        }
    }

    @ViewBuilder
    private func elapsedText(nowMs: Int64) -> some View {
        let elapsedMs = max(0, nowMs - startedAtMs)
        if elapsedMs >= 1_000 {
            Text(OrbitMacStageLogic.formatCompactDuration(ms: elapsedMs))
                .font(.system(size: 11.5, weight: .regular).monospacedDigit())
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
        }
    }
}

/// Vertical trace rail listing nested steps with automatic `Show N earlier steps` folding (> 12 items).
struct OrbitMacStepTimelineRail: View {
    let items: [FfiTimelineItem]
    let cwd: String
    let density: OrbitPlatformDensity
    let isLiveActive: Bool
    let autoExpandErrors: Bool
    let foldHint: FfiTurnFoldHint?
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    var onAskSideQuestion: ((String) -> Void)? = nil

    @State private var revealedEarlier: Bool = false

    var body: some View {
        let visibility = OrbitMacStageLogic.resolveStepListVisibility(
            totalCount: items.count,
            revealedEarlier: revealedEarlier,
            foldHint: foldHint
        )
        let visibleItems = visibility.hiddenCount > 0
            ? Array(items.dropFirst(visibility.visibleStartIndex))
            : items
        let lastSeq = items.last.map(Self.itemSeq)

        HStack(alignment: .top, spacing: 10) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.7))
                .frame(width: 1)
                .padding(.leading, 5)
                .padding(.vertical, 3)

            VStack(alignment: .leading, spacing: 5) {
                if visibility.hiddenCount > 0 {
                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            revealedEarlier = true
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .medium))
                            Text(
                                visibility.hiddenCount == 1
                                    ? OrbitL10n.tr("Show 1 earlier step")
                                    : OrbitL10n.fmt("Show %d earlier steps", visibility.hiddenCount)
                            )
                            .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                let keyedVisibleItems: [(id: String, item: FfiTimelineItem)] = {
                    var counts: [String: Int] = Dictionary(minimumCapacity: visibleItems.count)
                    return visibleItems.enumerated().map { idx, item in
                        let baseKey = Self.stableKey(item: item, index: visibility.visibleStartIndex + idx)
                        let occ = counts[baseKey, default: 0]
                        counts[baseKey] = occ + 1
                        let uniqueKey = occ == 0 ? baseKey : "\(baseKey)#\(occ)"
                        return (id: uniqueKey, item: item)
                    }
                }()
                ForEach(keyedVisibleItems, id: \.id) { entry in
                    let isTrailingLive = isLiveActive && Self.itemSeq(entry.item) == lastSeq
                    OrbitMacStepItemRow(
                        item: entry.item,
                        cwd: cwd,
                        density: density,
                        isActivelyThinking: isTrailingLive,
                        autoExpandError: autoExpandErrors,
                        highlightQuery: highlightQuery,
                        router: router,
                        liveSubagents: liveSubagents,
                        subagentEntries: subagentEntries,
                        onAskSideQuestion: onAskSideQuestion
                    )
                    .equatable()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private static func itemSeq(_ item: FfiTimelineItem) -> UInt64 {
        switch item {
        case let .userPrompt(seq, _, _, _, _, _, _, _, _),
             let .assistantThinking(seq, _, _, _, _),
             let .assistantMessage(seq, _, _, _, _, _),
             let .toolCall(seq, _, _, _, _, _, _, _, _),
             let .permissionRequest(seq, _, _, _, _, _, _, _, _, _, _),
             let .questionRequest(seq, _, _, _, _),
             let .notice(seq, _, _, _, _),
             let .agentMessage(seq, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return seq
        }
    }

    private static func stableKey(item: FfiTimelineItem, index: Int) -> String {
        switch item {
        case let .toolCall(seq, callId, _, _, _, _, _, _, _):
            return callId.isEmpty ? "tool:\(seq):\(index)" : "tool:\(callId)"
        case let .assistantThinking(seq, itemId, _, _, _):
            return itemId.isEmpty ? "think:\(seq):\(index)" : "think:\(itemId)"
        case let .assistantMessage(seq, itemId, _, _, _, _):
            return itemId.isEmpty ? "msg:\(seq):\(index)" : "msg:\(itemId)"
        default:
            return "step:\(itemSeq(item)):\(index)"
        }
    }
}

/// Individual step row inside the vertical trace rail (Thinking, Tool Call, Timer, WaitAgents, Peer Message, Interim Commentary, Resolved Approval).
private struct OrbitMacStepItemRow: View, Equatable {
    private static let maxShellPreviewBytes = 24_576
    private static let maxShellPreviewLines = 400

    let item: FfiTimelineItem
    let cwd: String
    let density: OrbitPlatformDensity
    let isActivelyThinking: Bool
    let autoExpandError: Bool
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    let liveSubagents: [OrbitOverviewSubagentItem]
    let subagentEntries: [FfiSessionSubagentEntry]
    let onAskSideQuestion: ((String) -> Void)?

    @State private var isExpanded: Bool = false
    @State private var initializedExpansion: Bool = false
    @State private var showFullShellOutput: Bool = false

    private var effectiveAskSideQuestion: ((String) -> Void)? {
        onAskSideQuestion ?? router.onAskSideQuestion
    }

    static func == (lhs: OrbitMacStepItemRow, rhs: OrbitMacStepItemRow) -> Bool {
        lhs.router === rhs.router
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.isActivelyThinking == rhs.isActivelyThinking
            && lhs.autoExpandError == rhs.autoExpandError
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.item == rhs.item
    }

    var body: some View {
        Group {
            switch item {
            case let .assistantThinking(_, _, text, headline, _):
                thinkingRow(text: text, headline: headline)

            case let .assistantMessage(_, _, text, _, blocks, _):
                interimMessageRow(text: text, blocks: blocks)

            case let .toolCall(_, _, status, summaryTitle, previewBody, detail, stepDescriptor, diffFiles, _):
                toolCallRow(
                    status: status,
                    summaryTitle: summaryTitle,
                    previewBody: previewBody,
                    detail: detail,
                    stepDescriptor: stepDescriptor,
                    diffFiles: diffFiles
                )

            case let .permissionRequest(_, _, title, _, _, _, resolvedDecision, _, _, _, _):
                if let resolvedDecision {
                    resolvedPermissionRow(title: title, decision: resolvedDecision)
                }

            case let .questionRequest(_, _, questions, resolvedAnswers, _):
                if resolvedAnswers != nil {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 14)
                        Text(
                            questions.count == 1
                                ? OrbitL10n.tr("Answered 1 question")
                                : OrbitL10n.fmt("Answered %d questions", questions.count)
                        )
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                    .padding(.vertical, 2)
                }

            default:
                EmptyView()
            }
        }
        .onAppear {
            guard !initializedExpansion else { return }
            initializedExpansion = true
            if autoExpandError,
               case let .toolCall(_, _, status, _, _, _, _, _, _) = item,
               status == .failed || status == .denied {
                isExpanded = true
            }
        }
    }

    @ViewBuilder
    private func thinkingRow(text: String, headline: String) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let label: String = {
            if isActivelyThinking { return OrbitL10n.tr("Thinking…") }
            let cleanHeadline = headline.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleanHeadline.isEmpty ? OrbitL10n.tr("Thought") : cleanHeadline
        }()

        VStack(alignment: .leading, spacing: 5) {
            Button {
                guard !trimmed.isEmpty else { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "brain")
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .frame(width: 14)
                    Text(label)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                    if !trimmed.isEmpty {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded && !trimmed.isEmpty {
                ZStack(alignment: .topTrailing) {
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(
                            OrbitMacStageMarkdownView.highlightedPlainAttributedString(
                                trimmed,
                                fontSize: max(12, density.readingFontSize - 2),
                                highlightQuery: highlightQuery
                            )
                        )
                        .lineSpacing(3.5)
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, 24)
                        .textSelection(.enabled)
                    }
                    .frame(maxHeight: 210)
                    OrbitMacStageCopyButton(text: trimmed)
                }
                .padding(.leading, 20)
            }
        }
    }

    @ViewBuilder
    private func interimMessageRow(text: String, blocks: [FfiRichBlock]) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty || !blocks.isEmpty {
            let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
            let isShort = !trimmed.contains("\n") && singleLine.count <= 110
            VStack(alignment: .leading, spacing: 4) {
                if isShort {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .frame(width: 14)
                        OrbitMacStageMarkdownView(
                            blocks: blocks,
                            fallbackText: trimmed,
                            density: density,
                            compact: true,
                            highlightQuery: highlightQuery,
                            subagentEntries: subagentEntries,
                            router: router
                        )
                        .equatable()
                    }
                } else {
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "text.bubble")
                                .font(.system(size: 11, weight: .regular))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .frame(width: 14)
                            Text(singleLine)
                                .font(.system(size: 12.5))
                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        OrbitMacStageMarkdownView(
                            blocks: blocks,
                            fallbackText: trimmed,
                            density: density,
                            compact: true,
                            highlightQuery: highlightQuery,
                            subagentEntries: subagentEntries,
                            router: router
                        )
                        .equatable()
                        .padding(.leading, 20)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func toolCallRow(
        status: FfiToolStatus,
        summaryTitle: String,
        previewBody: String?,
        detail: FfiToolCallDetail,
        stepDescriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile]
    ) -> some View {
        // Dedicated specialized tool renderers for Timer, `wait_agents`, and Peer Message calls.
        if case let .generic(toolName, argumentsJson) = detail {
            if let timerCall = OrbitStageParityLogic.parseDetailedTimerToolCall(
                toolName: toolName,
                argumentsJson: argumentsJson
            ) {
                timerToolCallRow(timerCall: timerCall, status: status, previewBody: previewBody)
            } else if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(
                toolName: toolName,
                argumentsJson: argumentsJson
            ) {
                waitAgentsToolCallCard(
                    waitCount: waitCount,
                    argumentsJson: argumentsJson,
                    status: status,
                    previewBody: previewBody
                )
            } else if OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                peerMessageToolCallRow(
                    toolName: toolName,
                    argumentsJson: argumentsJson,
                    status: status,
                    previewBody: previewBody
                )
            } else {
                standardToolCallRow(
                    status: status,
                    summaryTitle: summaryTitle,
                    previewBody: previewBody,
                    detail: detail,
                    stepDescriptor: stepDescriptor,
                    diffFiles: diffFiles
                )
            }
        } else {
            standardToolCallRow(
                status: status,
                summaryTitle: summaryTitle,
                previewBody: previewBody,
                detail: detail,
                stepDescriptor: stepDescriptor,
                diffFiles: diffFiles
            )
        }
    }

    @ViewBuilder
    private func standardToolCallRow(
        status: FfiToolStatus,
        summaryTitle: String,
        previewBody: String?,
        detail: FfiToolCallDetail,
        stepDescriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile]
    ) -> some View {
        let step = OrbitMacStageLogic.resolveToolStep(
            status: status,
            summaryTitle: summaryTitle,
            detail: detail,
            descriptor: stepDescriptor,
            diffFiles: diffFiles,
            cwd: cwd
        )
        let isError = step.isFailed || step.isDenied
        let canOpenFileRead = step.kind == .fileRead && step.openPath != nil
        let canOpenFileDiff = (step.kind == .fileEdit || step.kind == .fileCreate) && step.openPath != nil
        let subagentTarget: (id: String, role: String)? = {
            if case let .subagent(childAgentId, role, _) = detail,
               let childAgentId, !childAgentId.isEmpty {
                return (childAgentId, role.isEmpty ? OrbitL10n.tr("Subagent") : role)
            }
            return nil
        }()

        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    if step.hasExpandableDetail {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isExpanded.toggle()
                        }
                    } else if let path = step.openPath {
                        if canOpenFileDiff {
                            router.onOpenDiff(path)
                        } else if canOpenFileRead {
                            router.onOpenFile(path)
                        }
                    } else if let subagentTarget {
                        router.onOpenSubagent(subagentTarget.id, subagentTarget.role)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if step.isRunning {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.72)
                            } else if isError {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(nsColor: .systemRed))
                            } else {
                                Image(systemName: OrbitMacStageLogic.sfSymbol(for: step.iconKind))
                                    .font(.system(size: 11.5, weight: .regular))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            }
                        }
                        .frame(width: 14, height: 14)

                        Text(step.verb)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))
                            .fixedSize()

                        if !step.target.isEmpty {
                            Text(step.target)
                                .font(.system(size: 12, design: step.kind == .subagent ? .default : .monospaced))
                                .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .labelColor))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        if let meta = step.secondaryMeta, !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                        }

                        if step.additions > 0 || step.deletions > 0 {
                            HStack(spacing: 4) {
                                if step.additions > 0 {
                                    Text("+\(step.additions)")
                                        .foregroundStyle(Color(nsColor: .systemGreen))
                                }
                                if step.deletions > 0 {
                                    Text("-\(step.deletions)")
                                        .foregroundStyle(Color(nsColor: .systemRed))
                                }
                            }
                            .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                        }

                        if step.kind == .shell, !step.isRunning, let exitCode = step.exitCode, exitCode != 0 {
                            Text(OrbitL10n.fmt("exit %d", exitCode))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .systemRed))
                        }

                        if step.hasExpandableDetail {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: step.verb,
                                target: step.target,
                                exitCode: step.exitCode,
                                detail: detail,
                                previewBody: previewBody
                            )
                        )
                    }
                }

                if let path = step.openPath, (canOpenFileRead || canOpenFileDiff) {
                    Button {
                        if canOpenFileDiff {
                            router.onOpenDiff(path)
                        } else {
                            router.onOpenFile(path)
                        }
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .buttonStyle(.plain)
                    .help(canOpenFileDiff ? OrbitL10n.tr("Open Diff Review") : OrbitL10n.tr("Open File"))
                } else if let subagentTarget {
                    Button {
                        router.onOpenSubagent(subagentTarget.id, subagentTarget.role)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Inspect Subagent"))
                }
            }

            if isExpanded && step.hasExpandableDetail {
                toolDetailBody(detail: detail, status: status, diffFiles: diffFiles, openPath: step.openPath)
                    .padding(.leading, 20)
            }
        }
    }

    // MARK: - Dedicated Timer Tool Call Renderer

    @ViewBuilder
    private func timerToolCallRow(
        timerCall: OrbitRichTimerToolCall,
        status: FfiToolStatus,
        previewBody: String?
    ) -> some View {
        let isRunning = status == .running
        let isError = status == .failed || status == .denied
        let actionVerb: String = {
            switch timerCall.action {
            case .create: return isRunning ? OrbitL10n.tr("Scheduling timer") : OrbitL10n.tr("Scheduled timer")
            case .cancel: return isRunning ? OrbitL10n.tr("Canceling timer") : OrbitL10n.tr("Canceled timer")
            case .list: return OrbitL10n.tr("Listed timers")
            }
        }()
        let scheduleSummary: String? = {
            if let cron = timerCall.cronExpression, !cron.isEmpty {
                return cron
            }
            if let secs = timerCall.durationSeconds, secs > 0 {
                return OrbitMacStageLogic.formatCompactDuration(ms: Int64(secs * 1_000))
            }
            return timerCall.timerId
        }()
        let hasBody = (timerCall.prompt?.isEmpty == false) || (timerCall.condition?.isEmpty == false)

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    if hasBody {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if isRunning {
                                ProgressView().controlSize(.mini).scaleEffect(0.72)
                            } else {
                                Image(systemName: "timer")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))
                            }
                        }
                        .frame(width: 14, height: 14)

                        Text(actionVerb)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))

                        if let scheduleSummary, !scheduleSummary.isEmpty {
                            Text(scheduleSummary)
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                        }

                        if let condition = timerCall.condition, !condition.isEmpty {
                            Text(condition)
                                .font(.system(size: 11))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        if hasBody {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: actionVerb,
                                target: scheduleSummary ?? "",
                                exitCode: nil,
                                detail: .generic(toolName: "schedule", argumentsJson: timerCall.prompt ?? ""),
                                previewBody: previewBody
                            )
                        )
                    }
                }
            }

            if isExpanded && hasBody {
                VStack(alignment: .leading, spacing: 4) {
                    if let condition = timerCall.condition, !condition.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "bolt.circle")
                                .font(.system(size: 10.5))
                            Text(OrbitL10n.fmt("Condition: %@", condition))
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                    if let prompt = timerCall.prompt, !prompt.isEmpty {
                        Text(prompt)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
                .padding(.leading, 20)
            }
        }
    }

    // MARK: - Dedicated `wait_agents` / Subagent Batch Wait Status Card

    @ViewBuilder
    private func waitAgentsToolCallCard(
        waitCount: Int,
        argumentsJson: String,
        status: FfiToolStatus,
        previewBody: String?
    ) -> some View {
        let isRunning = status == .running
        let isError = status == .failed || status == .denied
        let agentIds = Self.extractStringArray(key: "agent_ids", fromJson: argumentsJson)
        let effectiveCount = max(waitCount, agentIds.count)
        let headline: String = {
            if isRunning {
                return effectiveCount == 1
                    ? OrbitL10n.tr("Waiting for 1 subagent")
                    : OrbitL10n.fmt("Waiting for %d subagents", effectiveCount)
            }
            return effectiveCount == 1
                ? OrbitL10n.tr("Waited for 1 subagent")
                : OrbitL10n.fmt("Waited for %d subagents", effectiveCount)
        }()

        let resolvedChips: [(id: String, title: String, status: OrbitOverviewSubagentItem.Status?, avatarSlug: String?)] = {
            if !agentIds.isEmpty {
                return agentIds.map { cid in
                    if let match = liveSubagents.first(where: { $0.childAgentId == cid || $0.rawEntryId == cid || $0.id.hasSuffix("::\(cid)") }) {
                        return (cid, match.title, match.status, match.avatarSlug)
                    }
                    let short = cid.count > 14 ? String(cid.prefix(12)) + "…" : cid
                    return (cid, short, isRunning ? .running : .completed, nil)
                }
            }
            let active = liveSubagents.prefix(max(1, effectiveCount))
            return active.map { item in
                (item.childAgentId ?? item.id, item.title, item.status, item.avatarSlug)
            }
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Group {
                    if isRunning {
                        ProgressView().controlSize(.mini).scaleEffect(0.72)
                    } else if isError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .systemRed))
                    } else {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                }
                .frame(width: 14, height: 14)

                Text(headline)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .labelColor))

                Spacer(minLength: 4)

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: headline,
                                target: agentIds.joined(separator: ", "),
                                exitCode: nil,
                                detail: .generic(toolName: "wait_agents", argumentsJson: argumentsJson),
                                previewBody: previewBody
                            )
                        )
                    }
                }
            }

            if !resolvedChips.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(resolvedChips, id: \.id) { chip in
                            let dotColor: Color? = {
                                switch chip.status {
                                case .running: return Color(nsColor: .systemGreen)
                                case .awaitingPermission: return Color(nsColor: .systemOrange)
                                case .failed, .denied: return Color(nsColor: .systemRed)
                                case .completed, .idle, nil: return nil
                                }
                            }()
                            Button {
                                router.onOpenSubagent(chip.id, chip.title)
                            } label: {
                                HStack(spacing: 5) {
                                    OrbitSubagentAvatarView(
                                        seed: chip.id,
                                        size: 16,
                                        assetOverride: OrbitSubagentAvatarRoster.asset(forSlug: chip.avatarSlug),
                                        statusDotColor: dotColor
                                    )
                                    Text(chip.title)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(Color(nsColor: .labelColor))
                                        .lineLimit(1)
                                    Image(systemName: "arrow.up.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                }
                                .padding(.leading, 4)
                                .padding(.trailing, 7)
                                .padding(.vertical, 3)
                                .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.fmt("Inspect %@", chip.title))
                        }
                    }
                }
                .padding(.leading, 20)
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Dedicated Peer Message Tool Call Renderer

    @ViewBuilder
    private func peerMessageToolCallRow(
        toolName: String,
        argumentsJson: String,
        status: FfiToolStatus,
        previewBody: String?
    ) -> some View {
        let isRunning = status == .running
        let isError = status == .failed || status == .denied
        let parsed = Self.parsePeerMessageArgs(argumentsJson)
        let recipientLabel: String = {
            if let targetId = parsed.recipient,
               let match = liveSubagents.first(where: { $0.childAgentId == targetId || $0.rawEntryId == targetId }) {
                return match.title
            }
            return parsed.recipient ?? OrbitL10n.tr("peer")
        }()
        let hasMessage = !(parsed.message?.isEmpty ?? true)

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    if hasMessage {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if isRunning {
                                ProgressView().controlSize(.mini).scaleEffect(0.72)
                            } else {
                                Image(systemName: "paperplane")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))
                            }
                        }
                        .frame(width: 14, height: 14)

                        Text(isRunning ? OrbitL10n.tr("Messaging") : OrbitL10n.tr("Messaged"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))

                        Text(recipientLabel)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .lineLimit(1)

                        if !isExpanded, let msg = parsed.message, !msg.isEmpty {
                            Text(msg.replacingOccurrences(of: "\n", with: " "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .lineLimit(1)
                        }

                        if hasMessage {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let recipientId = parsed.recipient, !recipientId.isEmpty {
                    Button {
                        router.onOpenSubagent(recipientId, recipientLabel)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.fmt("Open %@", recipientLabel))
                }

                if isError, let askSide = effectiveAskSideQuestion {
                    OrbitMacAskBtwFailureButton {
                        askSide(
                            Self.buildFailureBtwPrompt(
                                verb: toolName,
                                target: recipientLabel,
                                exitCode: nil,
                                detail: .generic(toolName: toolName, argumentsJson: argumentsJson),
                                previewBody: previewBody
                            )
                        )
                    }
                }
            }

            if isExpanded, let msg = parsed.message, !msg.isEmpty {
                Text(msg)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                    )
                    .textSelection(.enabled)
                    .padding(.leading, 20)
            }
        }
    }

    private static func extractStringArray(key: String, fromJson raw: String) -> [String] {
        OrbitStepTracePresentationCache.stringArray(key: key, fromJson: raw)
    }

    private static func parsePeerMessageArgs(_ raw: String) -> (recipient: String?, message: String?) {
        OrbitStepTracePresentationCache.peerMessageArgs(raw)
    }

    private static func boundedShellPreview(_ output: String) -> (text: String, wasTruncated: Bool) {
        if output.utf8.count <= maxShellPreviewBytes
            && !OrbitMacStageLogic.lineCountExceeds(output, threshold: maxShellPreviewLines) {
            return (output, false)
        }
        var linesCount = 0
        var endIdx = output.startIndex
        var bytesCount = 0
        for idx in output.indices {
            let ch = output[idx]
            bytesCount += ch.utf8.count
            if ch == "\n" {
                linesCount += 1
            }
            if bytesCount >= maxShellPreviewBytes || linesCount >= maxShellPreviewLines {
                endIdx = idx
                break
            }
            endIdx = output.index(after: idx)
        }
        return (String(output[..<endIdx]), true)
    }

    private static func buildFailureBtwPrompt(
        verb: String,
        target: String,
        exitCode: Int32?,
        detail: FfiToolCallDetail,
        previewBody: String?
    ) -> String {
        var header = "\(verb) \(target)".trimmingCharacters(in: .whitespacesAndNewlines)
        if let exitCode, exitCode != 0 {
            header += " (exit \(exitCode))"
        }
        let rawBody: String = {
            switch detail {
            case let .shell(command, _, _, outputPreview):
                var pieces = ["$ \(command)"]
                if let output = outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
                    pieces.append(output)
                }
                return pieces.joined(separator: "\n")
            case let .fileEdit(path, unifiedDiff):
                return unifiedDiff?.isEmpty == false ? (unifiedDiff ?? path) : path
            case let .generic(toolName, argumentsJson):
                return previewBody?.isEmpty == false ? (previewBody ?? argumentsJson) : "\(toolName): \(argumentsJson)"
            default:
                return previewBody ?? target
            }
        }()
        let clipped = rawBody.count > 900 ? String(rawBody.prefix(900)) + "\n…" : rawBody
        if clipped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return OrbitL10n.fmt("Why did this step fail and how should I fix it?\n\n%@", header)
        }
        return OrbitL10n.fmt("Why did this step fail and how should I fix it?\n\n%@\n```\n%@\n```", header, clipped)
    }

    @ViewBuilder
    private func toolDetailBody(
        detail: FfiToolCallDetail,
        status: FfiToolStatus,
        diffFiles: [FfiDiffFile],
        openPath: String?
    ) -> some View {
        let isError = status == .failed || status == .denied
        switch detail {
        case let .shell(command, _, _, outputPreview):
            let copyPayload = (outputPreview?.isEmpty == false ? outputPreview : nil) ?? command
            ZStack(alignment: .topTrailing) {
                ScrollView([.vertical, .horizontal], showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top, spacing: 4) {
                            Text("$")
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            Text(command)
                                .foregroundStyle(Color(nsColor: .labelColor))
                        }
                        if let output = outputPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !output.isEmpty {
                            let bounded = showFullShellOutput
                                ? (text: output, wasTruncated: false)
                                : Self.boundedShellPreview(output)
                            Text(bounded.text)
                                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            if bounded.wasTruncated {
                                Button(OrbitL10n.fmt("Show full output (%d KB)", max(1, output.utf8.count / 1024))) {
                                    showFullShellOutput = true
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11, weight: .medium))
                            }
                        } else if status != .running {
                            Text(OrbitL10n.tr("No output"))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        }
                    }
                    .font(.system(size: max(11.5, density.codeFontSize - 0.5), design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .padding(.trailing, 24)
                    .textSelection(.enabled)
                }
                .frame(maxHeight: 220)

                OrbitMacStageCopyButton(text: copyPayload)
                    .padding(6)
            }
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isError
                            ? Color(nsColor: .systemRed).opacity(0.08)
                            : Color(nsColor: .controlBackgroundColor)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isError
                            ? Color(nsColor: .systemRed).opacity(0.35)
                            : Color(nsColor: .separatorColor).opacity(0.65),
                        lineWidth: 0.5
                    )
            )

        case let .fileEdit(_, unifiedDiff):
            let lines: [FfiDiffLine] = {
                if let first = diffFiles.first, !first.lines.isEmpty {
                    return first.lines
                }
                if let unifiedDiff, !unifiedDiff.isEmpty {
                    return OrbitMacStageLogic.parseUnifiedDiffFallback(unifiedDiff)
                }
                return []
            }()
            if !lines.isEmpty {
                OrbitMacInlineDiffPreview(
                    lines: lines,
                    codeFontSize: max(11.5, density.codeFontSize - 0.5),
                    onOpenDiffReview: openPath.map { path in { router.onOpenDiff(path) } }
                )
            }

        case let .subagent(_, _, promptPreview):
            if !promptPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ZStack(alignment: .topTrailing) {
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(promptPreview)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .padding(.trailing, 24)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 160)
                    OrbitMacStageCopyButton(text: promptPreview)
                        .padding(6)
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
                )
            }

        case let .generic(_, argumentsJson):
            let formatted = OrbitMacStageLogic.formatPrettyJSONPreview(argumentsJson)
            if !formatted.isEmpty {
                ZStack(alignment: .topTrailing) {
                    ScrollView([.vertical, .horizontal], showsIndicators: true) {
                        Text(formatted)
                            .font(.system(size: max(11.5, density.codeFontSize - 0.5), design: .monospaced))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .padding(.trailing, 24)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 180)
                    OrbitMacStageCopyButton(text: formatted)
                        .padding(6)
                }
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
                )
            }

        case .fileRead, .search:
            EmptyView()
        }
    }

    private func resolvedPermissionRow(title: String, decision: String) -> some View {
        let lower = decision.lowercased()
        let denied = lower.contains("deny") || lower.contains("decline") || lower.contains("reject") || lower.contains("cancel")
        let label: String = {
            if denied { return OrbitL10n.tr("Denied") }
            if lower.contains("always") { return OrbitL10n.tr("Always Allowed") }
            return OrbitL10n.tr("Allowed")
        }()
        return HStack(spacing: 6) {
            Image(systemName: denied ? "xmark.circle" : "checkmark.circle")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(denied ? Color(nsColor: .systemRed) : Color(nsColor: .systemGreen))
                .frame(width: 14)
            Text("\(title) · \(label)")
                .font(.system(size: 12.5))
                .foregroundStyle(denied ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Native Inline Diff Preview (Inside Expanded File Edit Steps)

struct OrbitMacInlineDiffPreview: View {
    let lines: [FfiDiffLine]
    let codeFontSize: CGFloat
    var onOpenDiffReview: (() -> Void)? = nil

    var body: some View {
        let (visibleLines, remaining): ([FfiDiffLine], Int) = {
            var collected: [FfiDiffLine] = []
            collected.reserveCapacity(min(80, lines.count))
            var extra = 0
            for line in lines where line.kind != .meta {
                if collected.count < 80 {
                    collected.append(line)
                } else {
                    extra += 1
                }
            }
            return (collected, extra)
        }()

        VStack(alignment: .leading, spacing: 0) {
            ScrollView([.vertical, .horizontal], showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleLines.indices, id: \.self) { idx in
                        let line = visibleLines[idx]
                        HStack(spacing: 6) {
                            Text(prefix(for: line.kind))
                                .foregroundStyle(foreground(for: line.kind).opacity(0.7))
                                .frame(width: 10, alignment: .leading)
                            Text(line.content)
                                .foregroundStyle(foreground(for: line.kind))
                        }
                        .font(.system(size: codeFontSize, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, line.kind == .hunkHeader ? 3 : 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line.kind))
                    }
                }
                .textSelection(.enabled)
            }
            .frame(maxHeight: 220)

            if remaining > 0 || onOpenDiffReview != nil {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.5))
                    .frame(height: 0.5)
                HStack(spacing: 8) {
                    if remaining > 0 {
                        Text(
                            remaining == 1
                                ? OrbitL10n.tr("1 more line")
                                : OrbitL10n.fmt("%d more lines", remaining)
                        )
                        .font(.system(size: 11))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    Spacer()
                    if let onOpenDiffReview {
                        Button(OrbitL10n.tr("Open in Diff Review")) {
                            onOpenDiffReview()
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func prefix(for kind: FfiDiffLineKind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "-"
        case .hunkHeader, .context, .meta: return " "
        }
    }

    private func foreground(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return Color(nsColor: .systemGreen)
        case .removed: return Color(nsColor: .systemRed)
        case .hunkHeader: return Color(nsColor: .tertiaryLabelColor)
        case .context, .meta: return Color(nsColor: .labelColor).opacity(0.85)
        }
    }

    private func background(for kind: FfiDiffLineKind) -> Color {
        switch kind {
        case .added: return Color(nsColor: .systemGreen).opacity(0.11)
        case .removed: return Color(nsColor: .systemRed).opacity(0.11)
        case .hunkHeader: return Color(nsColor: .quaternarySystemFill).opacity(0.45)
        case .context, .meta: return .clear
        }
    }
}

// MARK: - Quick Action Pill ("Ask /btw" on Failed Tool Calls)

private struct OrbitMacAskBtwFailureButton: View {
    let action: () -> Void
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: 9.5, weight: .medium))
                Text(OrbitL10n.tr("Ask /btw"))
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(
                isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
            )
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                isHovered
                    ? Color(nsColor: .quaternarySystemFill)
                    : Color(nsColor: .controlBackgroundColor),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(OrbitL10n.tr("Ask a side question about this failure"))
    }
}

// MARK: - Milestones, Wakeups, Notices, Account Switches, Peer Messages & Personal Agent Finish Reports

struct OrbitMacCompactionMilestoneRow: View {
    let label: String
    var isCompacting: Bool = false

    var body: some View {
        let parsed = OrbitStageParityLogic.parseCompactionLabel(label)
        let titleText: String = {
            if isCompacting {
                return OrbitL10n.tr("Compacting context…")
            }
            switch parsed.kind {
            case .default:
                return OrbitL10n.tr("Context compacted")
            case .auto:
                return OrbitL10n.tr("Context compacted automatically")
            case .handoff:
                return OrbitL10n.tr("Context compacted for summary handoff")
            case .custom:
                return parsed.customText ?? OrbitL10n.tr("Context compacted")
            }
        }()

        HStack(spacing: 10) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.65))
                .frame(height: 0.5)
            HStack(spacing: 6) {
                if isCompacting {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 10.5, weight: .medium))
                }
                Text(titleText)
                    .font(.system(size: 11.5, weight: .medium))
                if let meta = parsed.meta, !meta.isEmpty {
                    Text("(from \(meta))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
            }
            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            .fixedSize()
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.65))
                .frame(height: 0.5)
        }
        .padding(.vertical, 6)
    }
}

struct OrbitMacAccountSwitchMilestoneRow: View {
    let notice: OrbitParsedAccountSwitchNotice

    private var labelText: String {
        switch notice.kind {
        case .reloaded:
            if let provider = notice.provider, !provider.isEmpty {
                return OrbitL10n.fmt("Reloaded %@ credentials · %@", provider, notice.account)
            }
            return OrbitL10n.fmt("Reloaded credentials · %@", notice.account)
        case .switched:
            if let provider = notice.provider, !provider.isEmpty {
                return OrbitL10n.fmt("Switched to %@ · %@", provider, notice.account)
            }
            return OrbitL10n.fmt("Switched to %@", notice.account)
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.65))
                .frame(height: 0.5)
            HStack(spacing: 6) {
                Image(systemName: notice.kind == .reloaded ? "key.horizontal" : "person.2.badge.gearshape")
                    .font(.system(size: 10.5, weight: .medium))
                Text(labelText)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            .padding(.horizontal, 10)
            .padding(.vertical, 3.5)
            .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
            )
            .fixedSize()
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.65))
                .frame(height: 0.5)
        }
        .padding(.vertical, 4)
    }
}

/// Timer Wakeup / Conditional Timer / Goal Wakeup event pill.
struct OrbitMacWakeupRow: View {
    let label: String

    private var iconName: String {
        let lower = label.lowercased()
        if lower.contains("heartbeat") {
            return "waveform.path.ecg"
        }
        if lower.contains("goal") || lower.contains("verify") {
            return "target"
        }
        if lower.contains("timer") || lower.contains("cron") || lower.contains("schedule") || lower.contains("wakeup") {
            return "alarm"
        }
        return "bell"
    }

    var body: some View {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            HStack(spacing: 10) {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.5))
                    .frame(height: 0.5)
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    Text(trimmed)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                )
                .fixedSize(horizontal: false, vertical: true)
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.5))
                    .frame(height: 0.5)
            }
            .padding(.vertical, 4)
        }
    }
}

struct OrbitMacNoticeRow: View {
    let level: String
    let message: String
    let retry: FfiRetryNotice?
    var timestampMs: Int64? = nil
    var isTurnActive: Bool = false

    @State private var showRetryDetail: Bool = false

    private var tintColor: Color {
        switch level.lowercased() {
        case "error", "danger": return Color(nsColor: .systemRed)
        case "warn", "warning": return Color(nsColor: .systemOrange)
        default: return Color(nsColor: .secondaryLabelColor)
        }
    }

    private var iconName: String {
        switch level.lowercased() {
        case "error", "danger": return "exclamationmark.triangle.fill"
        case "warn", "warning": return "exclamationmark.circle.fill"
        default: return "info.circle"
        }
    }

    var body: some View {
        // 1. Mid-conversation account switch / credential reload renders as a clean hairline pill.
        if retry == nil, let accountSwitch = OrbitStageParityLogic.parseAccountSwitchNotice(message) {
            OrbitMacAccountSwitchMilestoneRow(notice: accountSwitch)
        } else if let retry, retry.recovered {
            // 2. Recovered API retry folds into a calm collapsible pill (`Retried N times`).
            recoveredRetryPill(retry: retry)
        } else if let retry {
            // 3. Active / failed API retry renders attempt badge + live backoff elapsed counter.
            activeRetryBanner(retry: retry)
        } else {
            standardNoticeBanner
        }
    }

    private func recoveredRetryPill(retry: FfiRetryNotice) -> some View {
        let retryCount = max(Int(retry.mergedCount), max(1, Int(retry.attempt)))
        let headline = retryCount == 1
            ? OrbitL10n.tr("Retried 1 time")
            : OrbitL10n.fmt("Retried %d times", retryCount)
        let hasDetail = !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !retry.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasDetail else { return }
                withAnimation(.easeOut(duration: 0.14)) {
                    showRetryDetail.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    Text(headline)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    if hasDetail {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .rotationEffect(.degrees(showRetryDetail ? 90 : 0))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)

            if showRetryDetail && hasDetail {
                VStack(alignment: .leading, spacing: 4) {
                    if !retry.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(retry.summary)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .textSelection(.enabled)
                    }
                    if !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(retry.detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                )
            }
        }
    }

    private func activeRetryBanner(retry: FfiRetryNotice) -> some View {
        let isErrorLevel = level.lowercased() == "error" || level.lowercased() == "danger"
        let isLiveRetrying = isTurnActive && !isErrorLevel && !retry.recovered
        let attemptLabel: String = {
            if let maxAttempts = retry.maxAttempts, maxAttempts > 0 {
                return OrbitL10n.fmt("Attempt %d/%d", Int(retry.attempt), Int(maxAttempts))
            }
            return OrbitL10n.fmt("Attempt %d", max(1, Int(retry.attempt)))
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                if isLiveRetrying {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 13, height: 13)
                        .padding(.top, 1.5)
                } else {
                    Image(systemName: isErrorLevel ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tintColor)
                        .padding(.top, 1.5)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(retry.summary.isEmpty ? message : retry.summary)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)

                        Spacer(minLength: 4)

                        Text(attemptLabel)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(tintColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(tintColor.opacity(0.14), in: Capsule())

                        if isLiveRetrying, let ts = timestampMs, ts > 0 {
                            OrbitMacLiveElapsedLabel(startedAtMs: ts)
                        }
                    }

                    if !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(showRetryDetail ? OrbitL10n.tr("Hide details") : OrbitL10n.tr("Show details")) {
                            withAnimation(.easeOut(duration: 0.14)) {
                                showRetryDetail.toggle()
                            }
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                    }
                }
            }

            if showRetryDetail && !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(retry.detail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(tintColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tintColor.opacity(0.24), lineWidth: 0.5)
        )
    }

    private var standardNoticeBanner: some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tintColor)
                .padding(.top, 1.5)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(Color(nsColor: .labelColor))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(tintColor.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(tintColor.opacity(0.24), lineWidth: 0.5)
        )
    }
}

/// Dedicated Peer Message / Inter-Agent Collaborator Card with sender badge, avatar,
/// defensive `<orbit-system>` envelope cleaning, click-to-jump-to-peer, and live inline permission checkpoints.
struct OrbitMacInlineAgentMessageCard: View {
    let sourceTitle: String?
    let sourceAgentId: String?
    let sourceHostId: String?
    let text: String
    let blocks: [FfiRichBlock]
    let density: OrbitPlatformDensity
    let highlightQuery: String
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter
    var kind: FfiAgentMessageKind = .directMessage
    var event: String? = nil
    var permissionContext: FfiPermissionCheckpointRef? = nil
    var deliveryStatus: FfiAgentMessageDeliveryStatus? = nil
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil

    @State private var isExpanded: Bool = false

    var body: some View {
        let cached = OrbitStepTracePresentationCache.directAgentMessage(
            text: text,
            sourceAgentId: sourceAgentId,
            sourceHostId: sourceHostId,
            sourceTitle: sourceTitle,
            event: event
        )
        let cleaned = cached.presentation
        let resolvedBody = cached.resolvedBody
        let resolvedTitle = cleaned.sourceTitle ?? sourceTitle ?? OrbitL10n.tr("Peer agent")
        let resolvedAgentId = cleaned.sourceAgentId ?? sourceAgentId
        let resolvedHostId = cleaned.sourceHostId ?? sourceHostId

        if kind == .heartbeat {
            OrbitMacWakeupRow(label: resolvedBody.isEmpty ? OrbitL10n.tr("Heartbeat") : resolvedBody)
        } else if !resolvedBody.isEmpty || !blocks.isEmpty || permissionContext != nil {
            let preview = cached.preview
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Button {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .frame(width: 11)

                            OrbitSubagentAvatarView(
                                seed: resolvedAgentId ?? resolvedTitle,
                                size: 18
                            )

                            Text(resolvedTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())

                            if let delivery = deliveryStatus, delivery == .queued || delivery == .dropped {
                                Text(delivery == .dropped ? OrbitL10n.tr("Dropped") : OrbitL10n.tr("Queued"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(
                                        delivery == .dropped ? Color(nsColor: .systemRed) : Color(nsColor: .systemOrange)
                                    )
                            }

                            if !isExpanded && !preview.isEmpty {
                                Text(preview)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    .lineLimit(1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    if let onSelectSource = router.onSelectSourceSession,
                       let hostId = resolvedHostId,
                       let agentId = resolvedAgentId {
                        Button {
                            onSelectSource(hostId, agentId)
                        } label: {
                            HStack(spacing: 3) {
                                Text(OrbitL10n.tr("Jump"))
                                    .font(.system(size: 10.5, weight: .medium))
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(nsColor: .quaternarySystemFill).opacity(0.75), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.fmt("Jump to %@", resolvedTitle))
                    }
                }

                if isExpanded && (!resolvedBody.isEmpty || !blocks.isEmpty) {
                    HStack(alignment: .top, spacing: 10) {
                        Rectangle()
                            .fill(Color(nsColor: .separatorColor).opacity(0.65))
                            .frame(width: 1)
                            .padding(.leading, 5)
                        OrbitMacStageMarkdownView(
                            blocks: cleaned.strippedEnvelope ? [] : blocks,
                            fallbackText: resolvedBody,
                            density: density,
                            compact: true,
                            highlightQuery: highlightQuery,
                            subagentEntries: subagentEntries,
                            router: router
                        )
                        .equatable()
                    }
                }

                if let checkpoint = permissionContext {
                    OrbitMacInlinePermissionCheckpointBar(
                        checkpoint: checkpoint,
                        fallbackHostId: resolvedHostId,
                        onOpenSubagent: { router.onOpenSubagent(checkpoint.childAgentId, resolvedTitle) },
                        onDecision: onResolvePermissionCheckpoint ?? router.onResolvePermissionCheckpoint
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
            )
        }
    }
}

/// Structured Personal Agent Worker Finish Report summary card.
struct OrbitMacPersonalAgentFinishReportCard: View {
    let sourceTitle: String?
    let sourceAgentId: String?
    let sourceHostId: String?
    let event: String?
    let text: String
    let blocks: [FfiRichBlock]
    let timestampMs: Int64?
    let permissionContext: FfiPermissionCheckpointRef?
    let density: OrbitPlatformDensity
    let highlightQuery: String
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil

    @State private var isExpanded: Bool = false

    private var statusBadge: (label: String, icon: String, color: Color) {
        let lower = (event ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("fail") || lower.contains("error") {
            return (OrbitL10n.tr("Failed"), "xmark.circle.fill", Color(nsColor: .systemRed))
        }
        if lower.contains("permission") || lower.contains("attention") {
            return (OrbitL10n.tr("Needs Approval"), "exclamationmark.circle.fill", Color(nsColor: .systemOrange))
        }
        if lower.contains("cancel") || lower.contains("stop") {
            return (OrbitL10n.tr("Stopped"), "stop.circle.fill", Color(nsColor: .secondaryLabelColor))
        }
        return (OrbitL10n.tr("Completed"), "checkmark.circle.fill", Color(nsColor: .systemGreen))
    }

    var body: some View {
        let cached = OrbitStepTracePresentationCache.cleanFinishReport(text: text)
        let cleanBody = cached.cleanBody
        let preview = cached.preview
        let workerTitle = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (sourceTitle ?? OrbitL10n.tr("Worker"))
            : OrbitL10n.tr("Worker")
        let badge = statusBadge

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        OrbitSubagentAvatarView(
                            seed: sourceAgentId ?? workerTitle,
                            size: 20,
                            statusDotColor: badge.color
                        )

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 6) {
                                Text(workerTitle)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color(nsColor: .labelColor))
                                    .lineLimit(1)

                                HStack(spacing: 3) {
                                    Image(systemName: badge.icon)
                                        .font(.system(size: 9.5))
                                    Text(badge.label)
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(badge.color)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(badge.color.opacity(0.12), in: Capsule())
                            }

                            if !isExpanded && !preview.isEmpty {
                                Text(preview)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                        }

                        Spacer(minLength: 4)

                        if let ts = timestampMs, ts > 0 {
                            OrbitMacRelativeTimestampLabel(timestampMs: ts)
                        }

                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let onSelectSource = router.onSelectSourceSession,
                   let hostId = sourceHostId,
                   let agentId = sourceAgentId {
                    Button {
                        onSelectSource(hostId, agentId)
                    } label: {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.fmt("Open %@", workerTitle))
                }
            }

            if isExpanded && !cleanBody.isEmpty {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.5))
                    .frame(height: 0.5)

                OrbitMacStageMarkdownView(
                    blocks: blocks.isEmpty ? [] : blocks,
                    fallbackText: cleanBody,
                    density: density,
                    compact: true,
                    highlightQuery: highlightQuery,
                    subagentEntries: subagentEntries,
                    router: router
                )
                .equatable()
            }

            if let checkpoint = permissionContext {
                OrbitMacInlinePermissionCheckpointBar(
                    checkpoint: checkpoint,
                    fallbackHostId: sourceHostId,
                    onOpenSubagent: { router.onOpenSubagent(checkpoint.childAgentId, workerTitle) },
                    onDecision: onResolvePermissionCheckpoint ?? router.onResolvePermissionCheckpoint
                )
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
        )
    }
}

private struct OrbitMacInlinePermissionCheckpointBar: View {
    let checkpoint: FfiPermissionCheckpointRef
    let fallbackHostId: String?
    let onOpenSubagent: () -> Void
    let onDecision: ((String, String, String, String) async -> Bool)?

    @State private var resolvedLocally: String? = nil
    @State private var isSubmitting: Bool = false
    @State private var failedLocally: Bool = false
    @State private var submitTask: Task<Void, Never>? = nil

    var body: some View {
        let hostId = (checkpoint.childHostId?.isEmpty == false ? checkpoint.childHostId : nil) ?? fallbackHostId ?? ""
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text(checkpoint.title.isEmpty ? OrbitL10n.tr("Subagent permission requested") : checkpoint.title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
            Spacer(minLength: 4)
            if let resolvedLocally {
                Text(resolvedLocally)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            } else if let onDecision, !hostId.isEmpty {
                let denyToken = checkpoint.allowedDecisions.first(where: {
                    let l = $0.lowercased()
                    return l == "deny" || l == "decline" || l == "reject"
                }) ?? "decline"
                let allowToken = checkpoint.allowedDecisions.first(where: {
                    let l = $0.lowercased()
                    return l == "allow" || l == "allow_once" || l == "approve"
                }) ?? "allow"

                if failedLocally && !isSubmitting {
                    HStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                        Text(OrbitL10n.tr("Failed"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(Color(nsColor: .systemRed))
                }

                if isSubmitting {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 14, height: 14)
                }

                Button(OrbitL10n.tr("Deny")) {
                    submitDecision(
                        hostId: hostId,
                        token: denyToken,
                        resolvedLabel: OrbitL10n.tr("Denied"),
                        onDecision: onDecision
                    )
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isSubmitting)

                Button(OrbitL10n.tr("Allow")) {
                    submitDecision(
                        hostId: hostId,
                        token: allowToken,
                        resolvedLabel: OrbitL10n.tr("Allowed"),
                        onDecision: onDecision
                    )
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .disabled(isSubmitting)
            } else {
                Button(OrbitL10n.tr("Inspect")) {
                    onOpenSubagent()
                }
                .buttonStyle(.link)
                .font(.system(size: 11, weight: .medium))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: .systemOrange).opacity(0.08), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color(nsColor: .systemOrange).opacity(0.28), lineWidth: 0.5)
        )
        .onChange(of: checkpoint.permissionRequestId) { _, _ in
            submitTask?.cancel()
            submitTask = nil
            resolvedLocally = nil
            isSubmitting = false
            failedLocally = false
        }
        .onDisappear {
            submitTask?.cancel()
            submitTask = nil
        }
    }

    private func submitDecision(
        hostId: String,
        token: String,
        resolvedLabel: String,
        onDecision: @escaping (String, String, String, String) async -> Bool
    ) {
        guard !isSubmitting else { return }
        let expectedRequestId = checkpoint.permissionRequestId
        let childAgentId = checkpoint.childAgentId
        isSubmitting = true
        failedLocally = false
        submitTask?.cancel()
        submitTask = Task { @MainActor in
            let ok = await onDecision(
                hostId,
                childAgentId,
                expectedRequestId,
                token
            )
            guard !Task.isCancelled, checkpoint.permissionRequestId == expectedRequestId else { return }
            isSubmitting = false
            submitTask = nil
            if ok {
                resolvedLocally = resolvedLabel
                failedLocally = false
            } else {
                failedLocally = true
            }
        }
    }
}

/// Clickable inline artifact chips extracted via `OrbitInlineArtifactDirectives.extract(from:)`.
struct OrbitMacInlineArtifactChipsRow: View {
    let directives: [OrbitParsedInlineArtifactDirective]
    let onOpenArtifact: (OrbitParsedInlineArtifactDirective) -> Void

    var body: some View {
        if !directives.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(directives.indices, id: \.self) { idx in
                        let dir = directives[idx]
                        Button {
                            onOpenArtifact(dir)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "sparkles.rectangle.stack")
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(Color.accentColor)
                                Text(dir.title ?? dir.id ?? OrbitL10n.tr("Artifact"))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color(nsColor: .labelColor))
                                    .lineLimit(1)
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}
