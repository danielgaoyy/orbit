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

    enum GenericToolClassification {
        case timer(OrbitRichTimerToolCall)
        case waitAgents(Int)
        case peerMessage
        case standard
    }

    private final class GenericToolClassBox: NSObject {
        let value: GenericToolClassification
        init(_ value: GenericToolClassification) { self.value = value }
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

    private static let genericToolClassCache: NSCache<NSString, GenericToolClassBox> = {
        let c = NSCache<NSString, GenericToolClassBox>()
        c.countLimit = 512
        return c
    }()

    static func classifyGenericTool(toolName: String, argumentsJson: String) -> GenericToolClassification {
        let key = "\(toolName):\(argumentsJson.hashValue):\(argumentsJson.utf8.count)" as NSString
        if let hit = genericToolClassCache.object(forKey: key) {
            return hit.value
        }
        let resolved: GenericToolClassification
        if let timerCall = OrbitStageParityLogic.parseDetailedTimerToolCall(
            toolName: toolName,
            argumentsJson: argumentsJson
        ) {
            resolved = .timer(timerCall)
        } else if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(
            toolName: toolName,
            argumentsJson: argumentsJson
        ) {
            resolved = .waitAgents(waitCount)
        } else if OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
            resolved = .peerMessage
        } else {
            resolved = .standard
        }
        genericToolClassCache.setObject(GenericToolClassBox(resolved), forKey: key)
        return resolved
    }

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

// MARK: - Trailing Disclosure Chevron & Bounded Scroll Box

/// Inline disclosure chevron rendered immediately to the right of trace/step header labels and
/// metadata, matching Tauri `TraceCollapsibleTrigger` (`trace.tsx`) across all Stage disclosures.
struct OrbitMacDisclosureChevron: View {
    let isExpanded: Bool
    var isError: Bool = false
    var isHovered: Bool = false
    var size: CGFloat = 9.5

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tintColor: Color {
        if isError {
            return Color(nsColor: .systemRed).opacity(isHovered ? 1.0 : 0.85)
        }
        return isHovered
            ? Color(nsColor: .secondaryLabelColor)
            : Color(nsColor: .tertiaryLabelColor)
    }

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(tintColor)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isExpanded)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityHidden(true)
    }
}

/// Synchronous height-capping layout guaranteeing that even under `proposal.height == nil`
/// (e.g., inside an outer `ScrollView` or `OrbitMacTopAnchoredDisclosureLayout`), reported height
/// never exceeds `maxHeight` and content always anchors strictly to `.topLeading`.
struct OrbitMacClampedHeightLayout: Layout {
    let maxHeight: CGFloat
    var useBoundedProposal: Bool = true

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let cappedProposalHeight = proposal.height.map { min($0, maxHeight) }
        let natural = child.sizeThatFits(
            ProposedViewSize(width: proposal.width, height: cappedProposalHeight)
        )
        return CGSize(width: natural.width, height: min(natural.height, maxHeight))
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let child = subviews.first else { return }
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(
                width: bounds.width,
                height: useBoundedProposal ? bounds.height : nil
            )
        )
    }
}

/// Bounded-height container for expanded step detail outputs (thinking, shell output, JSON args,
/// subagent prompts, and inline diffs). Measures natural content height so short outputs render
/// directly without a nested `NSScrollView` (zero scroll-wheel capture, zero overlap), while tall
/// outputs switch cleanly into a top-aligned, clipped `ScrollView` locked to `maxHeight`.
struct OrbitMacBoundedScrollBox<Content: View>: View {
    let allowsHorizontalScroll: Bool
    let maxHeight: CGFloat
    @ViewBuilder let content: () -> Content

    @State private var measuredHeight: CGFloat? = nil

    init(
        allowsHorizontalScroll: Bool = false,
        maxHeight: CGFloat,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.allowsHorizontalScroll = allowsHorizontalScroll
        self.maxHeight = maxHeight
        self.content = content
    }

    private var isVerticallyScrollable: Bool {
        guard let measuredHeight else { return false }
        return measuredHeight > maxHeight + 0.5
    }

    private func recordHeight(_ raw: CGFloat) {
        guard raw.isFinite else { return }
        let clamped = max(0, ceil(raw))
        if let current = measuredHeight, abs(current - clamped) <= 0.5 {
            return
        }
        if measuredHeight == nil {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                measuredHeight = clamped
            }
        } else {
            measuredHeight = clamped
        }
    }

    var body: some View {
        let activeAxes: Axis.Set = {
            var axes: Axis.Set = []
            if isVerticallyScrollable {
                axes.insert(.vertical)
            }
            if allowsHorizontalScroll {
                axes.insert(.horizontal)
            }
            return axes
        }()

        OrbitMacClampedHeightLayout(maxHeight: maxHeight, useBoundedProposal: isVerticallyScrollable) {
            Group {
                if activeAxes.isEmpty {
                    content()
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .background(heightProbe)
                } else {
                    ScrollView(activeAxes, showsIndicators: true) {
                        content()
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: allowsHorizontalScroll ? nil : .infinity, alignment: .topLeading)
                            .background(heightProbe)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(height: isVerticallyScrollable ? maxHeight : nil, alignment: .top)
                }
            }
        }
        .clipped()
    }

    private var heightProbe: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear { recordHeight(geo.size.height) }
                .onChange(of: geo.size.height) { _, next in
                    recordHeight(next)
                }
        }
    }
}

// MARK: - Native macOS Step Disclosures, Vertical Trace Rail, Tool Rows, Inline Diffs & Milestones

/// Completed-turn summary disclosure (`Worked for 12s`), honoring `stepDisplayMode`
/// and persisted manual toggles in `OrbitMacDisclosureCoordinator` with Tauri `TurnWorkedDisclosure` parity.
struct OrbitMacTurnWorkedDisclosure: View, Equatable {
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

    static func == (lhs: OrbitMacTurnWorkedDisclosure, rhs: OrbitMacTurnWorkedDisclosure) -> Bool {
        lhs.router === rhs.router
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.agentId == rhs.agentId
            && lhs.turnIndex == rhs.turnIndex
            && lhs.anchorSeq == rhs.anchorSeq
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.fold == rhs.fold
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool
    @State private var hasManualOverride: Bool
    @State private var isHeaderHovered: Bool = false
    @State private var trackedStructuralKey: String
    @State private var confirmedAnchorSeq: Int64
    @State private var resetNonce: UInt64 = 0

    private var structuralScopeKey: String {
        "\(agentId)::t\(turnIndex)::w-1"
    }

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
        _trackedStructuralKey = State(initialValue: "\(agentId)::t\(turnIndex)::w-1")
        _confirmedAnchorSeq = State(initialValue: anchorSeq)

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
        let trimmed = fold.fallbackLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? OrbitL10n.tr("Worked") : trimmed
    }

    private var hasFailure: Bool {
        fold.unrecoveredFailureCount > 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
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
                isExpanded = next
            } label: {
                HStack(spacing: 5) {
                    if hasFailure {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .frame(width: 14, height: 14)
                    }

                    Text(headlineText)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(
                            hasFailure
                                ? Color(nsColor: .systemRed)
                                : (isHeaderHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                        )
                        .lineLimit(1)

                    if hasFailure {
                        Text(
                            "· " + (
                                fold.unrecoveredFailureCount == 1
                                    ? OrbitL10n.tr("1 failed")
                                    : OrbitL10n.fmt("%d failed", Int(fold.unrecoveredFailureCount))
                            )
                        )
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Color(nsColor: .systemRed))
                        .fixedSize()
                        .layoutPriority(1)
                    }

                    OrbitMacDisclosureChevron(
                        isExpanded: isExpanded,
                        isError: hasFailure,
                        isHovered: isHeaderHovered,
                        size: 9.5
                    )
                }
                .padding(.vertical, 3)
                .contentShape(Rectangle())
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHeaderHovered)
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()
            .onHover { hovering in
                isHeaderHovered = hovering
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(
                isExpanded: isExpanded,
                resetIdentity: "\(structuralScopeKey)#\(resetNonce)"
            ) {
                OrbitMacStepTimelineRail(
                    items: fold.items,
                    cwd: cwd,
                    density: density,
                    isLiveActive: false,
                    autoExpandErrors: fold.autoOpenForError,
                    foldHint: fold.foldHint,
                    highlightQuery: highlightQuery,
                    router: router,
                    scopeKey: structuralScopeKey,
                    anchorSeq: anchorSeq,
                    liveSubagents: liveSubagents,
                    subagentEntries: subagentEntries,
                    onAskSideQuestion: onAskSideQuestion
                )
                .padding(.top, 6)
                .padding(.bottom, 2)
            }
        }
        .onAppear {
            if let saved = OrbitMacDisclosureCoordinator.shared.get(
                agentId: agentId,
                turnIndex: turnIndex,
                workOrdinal: -1,
                anchorSeq: anchorSeq
            ) {
                hasManualOverride = true
                if isExpanded != saved {
                    isExpanded = saved
                }
            }
        }
        .onChange(of: "\(structuralScopeKey)::\(anchorSeq)") { _, _ in
            let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
                previousStructuralKey: trackedStructuralKey,
                previousConfirmedAnchorSeq: confirmedAnchorSeq,
                nextStructuralKey: structuralScopeKey,
                nextAnchorSeq: anchorSeq
            )
            trackedStructuralKey = structuralScopeKey
            confirmedAnchorSeq = transition.nextConfirmedAnchorSeq
            guard !transition.isSameScope else { return }

            resetNonce &+= 1
            if let saved = OrbitMacDisclosureCoordinator.shared.get(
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
                isExpanded = target
            }
        }
        .onChange(of: fold.autoOpenForError) { _, shouldOpen in
            guard shouldOpen, !hasManualOverride, !isExpanded else { return }
            isExpanded = true
        }
    }
}

/// Interleaved or live step-group disclosure inside a turn with `stepDisplayMode`,
/// 400-entry LRU manual toggle persistence, Tauri `TurnActivityDisclosure` header/chevron parity,
/// and a 300ms settle cooldown so manual toggles never fight live streaming transitions.
struct OrbitMacStepGroupDisclosure: View, Equatable {
    private static let autoCollapseCooldownNs: UInt64 = 300_000_000

    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let isWorkActive: Bool
    let isTrailingLatest: Bool
    let thoughtDurationMs: Int64?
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
    @State private var trackedStructuralKey: String
    @State private var confirmedAnchorSeq: Int64
    @State private var resetNonce: UInt64 = 0

    static func == (lhs: OrbitMacStepGroupDisclosure, rhs: OrbitMacStepGroupDisclosure) -> Bool {
        lhs.router === rhs.router
            && lhs.isWorkActive == rhs.isWorkActive
            && lhs.isTrailingLatest == rhs.isTrailingLatest
            && lhs.thoughtDurationMs == rhs.thoughtDurationMs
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
        isTrailingLatest: Bool = true,
        thoughtDurationMs: Int64? = nil,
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
        self.isTrailingLatest = isTrailingLatest
        self.thoughtDurationMs = thoughtDurationMs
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
        _trackedStructuralKey = State(initialValue: "\(agentId)::t\(turnIndex)::w\(workOrdinal)")
        _confirmedAnchorSeq = State(initialValue: anchorSeq)

        let autoExpandActive = isWorkActive && isTrailingLatest && !items.isEmpty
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
                    isWorkActive: autoExpandActive,
                    autoOpenForError: autoOpenForError
                )
            )
            _hasManualOverride = State(initialValue: false)
        }
    }

    private var isThoughtOnly: Bool {
        OrbitMacStageLogic.isThoughtOnlyStepGroup(items: items, summary: summary)
    }

    private var showFailureBadge: Bool {
        !isWorkActive && summary.counts.unrecoveredFailureCount > 0 && !summary.labelIncludesFailure
    }

    private var hasFailure: Bool {
        !isWorkActive && (summary.labelIncludesFailure || showFailureBadge)
    }

    private var isAutoExpandCandidate: Bool {
        stepDisplayMode == .expandActive && isWorkActive && isTrailingLatest && !items.isEmpty
    }

    private var structuralScopeKey: String {
        "\(agentId)::t\(turnIndex)::w\(workOrdinal)"
    }

    private var disclosureScopeKey: String {
        "\(structuralScopeKey)::\(anchorSeq)"
    }

    private var headerTitle: String {
        if isWorkActive {
            let live = summary.liveLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty { return live }
            return OrbitL10n.tr("Working…")
        }
        if isThoughtOnly {
            let thoughtCount = max(
                1,
                Int(summary.counts.thoughtCount > 0 ? summary.counts.thoughtCount : UInt32(items.count))
            )
            return OrbitMacStageLogic.formatThoughtSummaryLabel(
                durationMs: thoughtDurationMs,
                thoughtCount: thoughtCount
            )
        }
        let settled = summary.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !settled.isEmpty { return settled }
        return items.count == 1 ? OrbitL10n.tr("1 step") : OrbitL10n.fmt("%d steps", items.count)
    }

    /// Semantic SF Symbol for the active live tool or thinking item, matching Tauri
    /// `TurnActivityDisclosure` priority: last running tool -> tail tool -> tail thinking -> spinner.
    /// Resolves the live Lucide glyph for the active tail step (1:1 with Tauri `stage-tool-renderers.tsx`).
    private var liveActivityGlyph: OrbitLucideGlyph? {
        func toolGlyph(
            status: FfiToolStatus,
            summaryTitle: String,
            detail: FfiToolCallDetail,
            descriptor: FfiToolStepDescriptor?,
            diffFiles: [FfiDiffFile]
        ) -> OrbitLucideGlyph {
            if case let .generic(toolName, argumentsJson) = detail {
                if OrbitStageParityLogic.isTimerToolName(toolName) {
                    return .timer
                }
                if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                    return .gitBranch
                }
                if OrbitStageParityLogic.classifyGenericSubagentTool(toolName) == .message {
                    return .messageSquareText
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
            return OrbitMacStageLogic.lucideGlyph(for: step.iconKind)
        }

        for item in items.reversed() {
            if case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, diffFiles, _) = item,
               status == .running {
                return toolGlyph(
                    status: status,
                    summaryTitle: summaryTitle,
                    detail: detail,
                    descriptor: descriptor,
                    diffFiles: diffFiles
                )
            }
        }
        if let tail = items.last {
            switch tail {
            case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, diffFiles, _):
                return toolGlyph(
                    status: status,
                    summaryTitle: summaryTitle,
                    detail: detail,
                    descriptor: descriptor,
                    diffFiles: diffFiles
                )
            case .assistantThinking:
                return .brain
            default:
                break
            }
        }
        if headerTitle == OrbitL10n.tr("Thinking…") {
            return .brain
        }
        return nil
    }

    var body: some View {
        if items.isEmpty && !isWorkActive {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 0) {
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
                        isExpanded = next
                    } label: {
                        HStack(spacing: 6) {
                            if isWorkActive {
                                if let glyph = liveActivityGlyph {
                                    OrbitMacPulsingLucideIcon(
                                        glyph: glyph,
                                        size: 13,
                                        isActive: !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                                    )
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    .frame(width: 14, height: 14)
                                } else {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.78)
                                        .frame(width: 14, height: 14)
                                }
                            } else if isThoughtOnly {
                                OrbitLucideIcon(.brain, size: 13)
                                    .foregroundStyle(
                                        isHeaderHovered
                                            ? Color(nsColor: .labelColor)
                                            : Color(nsColor: .secondaryLabelColor)
                                    )
                                    .frame(width: 14, height: 14)
                            } else if hasFailure {
                                OrbitLucideIcon(.triangleAlert, size: 13)
                                    .foregroundStyle(Color(nsColor: .systemRed))
                                    .frame(width: 14, height: 14)
                            }

                            Text(headerTitle)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(
                                    hasFailure
                                        ? Color(nsColor: .systemRed)
                                        : (isWorkActive || isHeaderHovered
                                            ? Color(nsColor: .labelColor)
                                            : Color(nsColor: .secondaryLabelColor))
                                )
                                .lineLimit(1)

                            if isWorkActive, let startedAtMs = liveStartedAtMs {
                                OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
                                    .fixedSize()
                                    .layoutPriority(1)
                            } else if showFailureBadge {
                                Text(
                                    "· " + (
                                        summary.counts.unrecoveredFailureCount == 1
                                            ? OrbitL10n.tr("1 failed")
                                            : OrbitL10n.fmt("%d failed", Int(summary.counts.unrecoveredFailureCount))
                                    )
                                )
                                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(Color(nsColor: .systemRed))
                                .fixedSize()
                                .layoutPriority(1)
                            }

                            OrbitMacDisclosureChevron(
                                isExpanded: isExpanded,
                                isError: hasFailure,
                                isHovered: isHeaderHovered,
                                size: 9.5
                            )
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHeaderHovered)
                    }
                    .buttonStyle(OrbitMacTactilePlainButtonStyle())
                    .orbitPointingHandCursor()
                    .onHover { hovering in
                        isHeaderHovered = hovering
                    }
                    .zIndex(1)

                    OrbitMacCollapsibleRegion(
                        isExpanded: isExpanded,
                        resetIdentity: "\(structuralScopeKey)#\(resetNonce)"
                    ) {
                        OrbitMacStepTimelineRail(
                            items: items,
                            cwd: cwd,
                            density: density,
                            isLiveActive: isWorkActive,
                            autoExpandErrors: !isWorkActive && summary.counts.unrecoveredFailureCount > 0,
                            foldHint: foldHint,
                            highlightQuery: highlightQuery,
                            router: router,
                            scopeKey: structuralScopeKey,
                            anchorSeq: anchorSeq,
                            liveSubagents: liveSubagents,
                            subagentEntries: subagentEntries,
                            onAskSideQuestion: onAskSideQuestion
                        )
                        .padding(.top, 6)
                        .padding(.bottom, 2)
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
            .onChange(of: disclosureScopeKey) { _, _ in
                let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
                    previousStructuralKey: trackedStructuralKey,
                    previousConfirmedAnchorSeq: confirmedAnchorSeq,
                    nextStructuralKey: structuralScopeKey,
                    nextAnchorSeq: anchorSeq
                )
                trackedStructuralKey = structuralScopeKey
                confirmedAnchorSeq = transition.nextConfirmedAnchorSeq
                guard !transition.isSameScope else {
                    // Optimistic `anchorSeq: 0 -> > 0` promotion: preserve live open/cooldown state
                    // and promote any saved manual override key silently without snapping animation.
                    _ = OrbitMacDisclosureCoordinator.shared.get(
                        agentId: agentId,
                        turnIndex: turnIndex,
                        workOrdinal: workOrdinal,
                        anchorSeq: anchorSeq
                    )
                    return
                }

                resetNonce &+= 1
                autoCollapseTask?.cancel()
                autoCollapseTask = nil
                if let saved = OrbitMacDisclosureCoordinator.shared.get(
                    agentId: agentId,
                    turnIndex: turnIndex,
                    workOrdinal: workOrdinal,
                    anchorSeq: anchorSeq
                ) {
                    hasManualOverride = true
                    isExpanded = saved
                } else {
                    hasManualOverride = false
                    isExpanded = OrbitMacDisclosureCoordinator.defaultExpanded(
                        mode: stepDisplayMode,
                        isWorkActive: isAutoExpandCandidate,
                        autoOpenForError: autoOpenForError
                    )
                }
            }
            .onChange(of: isAutoExpandCandidate) { _, candidate in
                autoCollapseTask?.cancel()
                autoCollapseTask = nil
                guard !hasManualOverride else { return }

                switch stepDisplayMode {
                case .alwaysExpanded:
                    if !isExpanded {
                        isExpanded = true
                    }
                case .alwaysCollapsed:
                    if !candidate && !autoOpenForError && isExpanded {
                        scheduleAutoCollapseWithCooldown()
                    }
                case .expandActive:
                    if candidate {
                        if !isExpanded {
                            isExpanded = true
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
                    isWorkActive: isWorkActive && isTrailingLatest && !items.isEmpty,
                    autoOpenForError: autoOpenForError
                )
                if isExpanded != target {
                    isExpanded = target
                }
            }
            .onChange(of: autoOpenForError) { _, shouldOpen in
                guard shouldOpen, !hasManualOverride else { return }
                autoCollapseTask?.cancel()
                autoCollapseTask = nil
                if !isExpanded {
                    isExpanded = true
                }
            }
            .onDisappear {
                autoCollapseTask?.cancel()
                autoCollapseTask = nil
            }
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
            guard !Task.isCancelled, !isAutoExpandCandidate, !hasManualOverride, !autoOpenForError else { return }
            isExpanded = false
        }
    }

    private var liveIndicatorHeader: some View {
        HStack(spacing: 6) {
            if let glyph = liveActivityGlyph {
                OrbitMacPulsingLucideIcon(
                    glyph: glyph,
                    size: 13,
                    isActive: !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                )
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                .frame(width: 14, height: 14)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.78)
                    .frame(width: 14, height: 14)
            }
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

/// Restrained monochrome pulsing Lucide glyph matching Tauri `ThinkingGlyph`
/// (`animate-pulse motion-reduce:animate-none [.orbit-window-hidden_&]:[animation-play-state:paused]`).
private struct OrbitMacPulsingLucideIcon: View {
    let glyph: OrbitLucideGlyph
    var size: CGFloat = 13
    let isActive: Bool

    @State private var dimmed: Bool = false

    var body: some View {
        OrbitLucideIcon(glyph, size: size)
            .opacity(isActive && dimmed ? 0.42 : 1.0)
            .onAppear {
                syncPulse()
            }
            .onChange(of: isActive) { _, _ in
                syncPulse()
            }
            .onDisappear {
                dimmed = false
            }
    }

    private func syncPulse() {
        if isActive {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                dimmed = true
            }
        } else {
            withAnimation(nil) {
                dimmed = false
            }
        }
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
/// Draws the left hairline via `.overlay(alignment: .leading)` (matching Tauri `border-l pl-4`) so
/// vertical height measurement is strictly driven by the step rows without greedy-`Rectangle` distortion.
struct OrbitMacStepTimelineRail: View {
    let items: [FfiTimelineItem]
    let cwd: String
    let density: OrbitPlatformDensity
    let isLiveActive: Bool
    let autoExpandErrors: Bool
    let foldHint: FfiTurnFoldHint?
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    var scopeKey: String = ""
    var anchorSeq: Int64 = 0
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    var onAskSideQuestion: ((String) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealedEarlierScope: (scopeKey: String, anchorSeq: Int64)? = nil

    private var isRevealedEarlierForCurrentScope: Bool {
        guard let state = revealedEarlierScope else { return false }
        let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
            previousStructuralKey: state.scopeKey,
            previousConfirmedAnchorSeq: state.anchorSeq,
            nextStructuralKey: scopeKey,
            nextAnchorSeq: anchorSeq
        )
        return transition.isSameScope
    }

    var body: some View {
        let visibility = OrbitMacStageLogic.resolveStepListVisibility(
            totalCount: items.count,
            revealedEarlier: isRevealedEarlierForCurrentScope,
            foldHint: foldHint
        )
        let visibleItems = visibility.hiddenCount > 0
            ? Array(items.dropFirst(visibility.visibleStartIndex))
            : items
        let lastSeq = items.last.map(Self.itemSeq)
        let trailingFailureStartIdx = autoExpandErrors
            ? OrbitMacStageLogic.findTrailingUnrecoveredFailureStartIndex(items: items, foldHint: foldHint)
            : items.count

        VStack(alignment: .leading, spacing: 5) {
            if visibility.hiddenCount > 0 {
                Button {
                    if visibility.hiddenCount > 12 {
                        revealedEarlierScope = (scopeKey, anchorSeq)
                    } else {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            revealedEarlierScope = (scopeKey, anchorSeq)
                        }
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
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
            }

            let keyedVisibleItems: [(id: String, absoluteIdx: Int, item: FfiTimelineItem)] = {
                var counts: [String: Int] = Dictionary(minimumCapacity: visibleItems.count)
                return visibleItems.enumerated().map { idx, item in
                    let absIdx = visibility.visibleStartIndex + idx
                    let baseKey = Self.stableKey(item: item, index: absIdx)
                    let occ = counts[baseKey, default: 0]
                    counts[baseKey] = occ + 1
                    let uniqueKey = occ == 0 ? baseKey : "\(baseKey)#\(occ)"
                    return (id: uniqueKey, absoluteIdx: absIdx, item: item)
                }
            }()
            ForEach(keyedVisibleItems, id: \.id) { entry in
                let isTrailingLive = isLiveActive && Self.itemSeq(entry.item) == lastSeq
                let shouldAutoExpandFailure = autoExpandErrors && entry.absoluteIdx >= trailingFailureStartIdx
                OrbitMacStepItemRow(
                    item: entry.item,
                    cwd: cwd,
                    density: density,
                    isActivelyThinking: isTrailingLive,
                    autoExpandError: shouldAutoExpandFailure,
                    highlightQuery: highlightQuery,
                    router: router,
                    liveSubagents: liveSubagents,
                    subagentEntries: subagentEntries,
                    onAskSideQuestion: onAskSideQuestion
                )
                .equatable()
            }
        }
        .onChange(of: "\(scopeKey)::\(anchorSeq)") { _, _ in
            guard let state = revealedEarlierScope else { return }
            let transition = OrbitMacStageLogic.resolveDisclosureScopeTransition(
                previousStructuralKey: state.scopeKey,
                previousConfirmedAnchorSeq: state.anchorSeq,
                nextStructuralKey: scopeKey,
                nextAnchorSeq: anchorSeq
            )
            if transition.isSameScope {
                if state.anchorSeq != transition.nextConfirmedAnchorSeq {
                    revealedEarlierScope = (scopeKey, transition.nextConfirmedAnchorSeq)
                }
            } else {
                revealedEarlierScope = nil
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 16)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.7))
                .frame(width: 1)
                .padding(.leading, 5)
                .padding(.vertical, 3)
                .allowsHitTesting(false)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var initializedExpansion: Bool = false
    @State private var showFullShellOutput: Bool = false
    @State private var isRowHovered: Bool = false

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
                        OrbitLucideIcon(.circleCheck, size: 13)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 14, height: 14)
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
            return cleanHeadline.isEmpty ? OrbitL10n.tr("Thought about it") : cleanHeadline
        }()

        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard !trimmed.isEmpty else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    OrbitMacPulsingLucideIcon(
                        glyph: .brain,
                        size: 13,
                        isActive: isActivelyThinking && !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
                    )
                    .foregroundStyle(
                        isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                    )
                    .frame(width: 14, height: 14)
                    Text(label)
                        .font(.system(size: 12.5, weight: .regular))
                        .foregroundStyle(
                            isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                        )
                        .lineLimit(1)
                    if !trimmed.isEmpty {
                        OrbitMacDisclosureChevron(
                            isExpanded: isExpanded,
                            isHovered: isRowHovered,
                            size: 9
                        )
                    }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isRowHovered = hovering
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: isExpanded && !trimmed.isEmpty) {
                ZStack(alignment: .topTrailing) {
                    OrbitMacBoundedScrollBox(maxHeight: 210) {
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
                        .padding(.trailing, 26)
                        .textSelection(.enabled)
                    }
                    OrbitMacStageCopyButton(text: trimmed)
                }
                .clipped()
                .padding(.leading, 20)
                .padding(.top, 5)
            }
        }
    }

    @ViewBuilder
    private func interimMessageRow(text: String, blocks: [FfiRichBlock]) -> some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty || !blocks.isEmpty {
            let singleLine = trimmed.replacingOccurrences(of: "\n", with: " ")
            let isShort = !trimmed.contains("\n") && singleLine.count <= 110
            VStack(alignment: .leading, spacing: 0) {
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
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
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
                                .foregroundStyle(
                                    isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                                )
                                .lineLimit(1)
                            OrbitMacDisclosureChevron(
                                isExpanded: isExpanded,
                                isHovered: isRowHovered,
                                size: 9
                            )
                        }
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        isRowHovered = hovering
                    }
                    .zIndex(1)

                    OrbitMacCollapsibleRegion(isExpanded: isExpanded) {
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
                        .padding(.top, 4)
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
        // Dedicated specialized tool renderers for Timer, `wait_agents`, and Peer Message calls
        // (memoized in `OrbitStepTracePresentationCache` so active turns never re-parse JSON on 30Hz ticks).
        if case let .generic(toolName, argumentsJson) = detail {
            switch OrbitStepTracePresentationCache.classifyGenericTool(
                toolName: toolName,
                argumentsJson: argumentsJson
            ) {
            case let .timer(timerCall):
                timerToolCallRow(timerCall: timerCall, status: status, previewBody: previewBody)
            case let .waitAgents(waitCount):
                waitAgentsToolCallCard(
                    waitCount: waitCount,
                    argumentsJson: argumentsJson,
                    status: status,
                    previewBody: previewBody
                )
            case .peerMessage:
                peerMessageToolCallRow(
                    toolName: toolName,
                    argumentsJson: argumentsJson,
                    status: status,
                    previewBody: previewBody
                )
            case .standard:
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
        let subagentAvatarInfo: (seed: String, asset: OrbitSubagentAvatarAsset?, status: OrbitSubagentAvatarStatus)? = {
            guard step.kind == .subagent || subagentTarget != nil else { return nil }
            let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(liveSubagents)
            if let cid = subagentTarget?.id {
                if let match = liveSubagents.first(where: {
                    $0.childAgentId == cid || $0.providerSubagentId == cid || $0.rawEntryId == cid || $0.id.hasSuffix("::\(cid)")
                }) {
                    return (match.avatarSeed, avatarsById[match.id], match.avatarStatus)
                }
                if let entry = subagentEntries.first(where: {
                    $0.childAgentId == cid || $0.providerSubagentId == cid || $0.id == cid
                }) {
                    let seed = entry.childAgentId ?? entry.providerSubagentId ?? entry.id
                    let entryStatus: OrbitSubagentAvatarStatus = {
                        switch entry.status {
                        case .running: return .running
                        case .completed: return .completed
                        case .failed: return .failed
                        case .denied: return .canceled
                        }
                    }()
                    let asset = OrbitSubagentAvatarRoster.resolve(slug: entry.avatarSlug, seed: seed)
                    return (seed, asset, entryStatus)
                }
                let fallbackStatus: OrbitSubagentAvatarStatus = step.isRunning
                    ? .running
                    : (step.isDenied ? .canceled : (step.isFailed ? .failed : .completed))
                return (cid, nil, fallbackStatus)
            }
            let fallbackSeed = step.target.isEmpty ? summaryTitle : step.target
            let fallbackStatus: OrbitSubagentAvatarStatus = step.isRunning
                ? .running
                : (step.isDenied ? .canceled : (step.isFailed ? .failed : .completed))
            return (fallbackSeed, nil, fallbackStatus)
        }()

        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    if step.hasExpandableDetail {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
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
                        if let avatarInfo = subagentAvatarInfo {
                            OrbitSubagentAvatarView(
                                seed: avatarInfo.seed,
                                size: 18,
                                assetOverride: avatarInfo.asset,
                                status: avatarInfo.status,
                                showStatusBadge: !avatarInfo.status.isActive
                            )
                        } else {
                            Group {
                                if step.isRunning {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.72)
                                } else if isError {
                                    OrbitLucideIcon(.triangleAlert, size: 13)
                                        .foregroundStyle(Color(nsColor: .systemRed))
                                } else {
                                    OrbitLucideIcon(OrbitMacStageLogic.lucideGlyph(for: step.iconKind), size: 13)
                                        .foregroundStyle(
                                            isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                                        )
                                }
                            }
                            .frame(width: 14, height: 14)
                        }

                        Text(step.verb)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(
                                isError
                                    ? Color(nsColor: .systemRed)
                                    : (isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                            )
                            .fixedSize()
                            .layoutPriority(1)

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
                            .fixedSize()
                            .layoutPriority(1)
                        }

                        if step.kind == .shell, !step.isRunning, let exitCode = step.exitCode, exitCode != 0 {
                            Text(OrbitL10n.fmt("exit %d", exitCode))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color(nsColor: .systemRed))
                                .fixedSize()
                                .layoutPriority(1)
                        }

                        if step.hasExpandableDetail {
                            OrbitMacDisclosureChevron(
                                isExpanded: isExpanded,
                                isError: isError,
                                isHovered: isRowHovered,
                                size: 9
                            )
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isRowHovered = hovering
                }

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
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: isExpanded && step.hasExpandableDetail) {
                toolDetailBody(detail: detail, status: status, diffFiles: diffFiles, openPath: step.openPath)
                    .padding(.leading, 20)
                    .padding(.top, 5)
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

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if hasBody {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if isRunning {
                                ProgressView().controlSize(.mini).scaleEffect(0.72)
                            } else {
                                OrbitLucideIcon(.timer, size: 13)
                                    .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))
                            }
                        }
                        .frame(width: 14, height: 14)

                        Text(actionVerb)
                            .font(.system(size: 12.5, weight: .regular))
                            .foregroundStyle(
                                isError
                                    ? Color(nsColor: .systemRed)
                                    : (isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                            )
                            .fixedSize()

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
                            OrbitMacDisclosureChevron(
                                isExpanded: isExpanded,
                                isError: isError,
                                isHovered: isRowHovered,
                                size: 9
                            )
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isRowHovered = hovering
                }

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
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: isExpanded && hasBody) {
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
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.leading, 20)
                .padding(.top, 5)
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

        let avatarsById = OrbitMacStageOverviewLogic.assignSubagentAvatars(liveSubagents)
        let fallbackChipAvatars = OrbitSubagentAvatarRoster.assign(seeds: agentIds)
        let resolvedChips: [(id: String, seed: String, title: String, status: OrbitSubagentAvatarStatus, asset: OrbitSubagentAvatarAsset?)] = {
            if !agentIds.isEmpty {
                return agentIds.map { cid in
                    if let match = liveSubagents.first(where: { $0.childAgentId == cid || $0.rawEntryId == cid || $0.id.hasSuffix("::\(cid)") }) {
                        return (cid, match.avatarSeed, match.title, match.avatarStatus, avatarsById[match.id])
                    }
                    let short = cid.count > 14 ? String(cid.prefix(12)) + "…" : cid
                    return (cid, cid, short, isRunning ? .running : .completed, fallbackChipAvatars[cid])
                }
            }
            let active = liveSubagents.prefix(max(1, effectiveCount))
            return active.map { item in
                (item.childAgentId ?? item.id, item.avatarSeed, item.title, item.avatarStatus, avatarsById[item.id])
            }
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Group {
                    if isRunning {
                        ProgressView().controlSize(.mini).scaleEffect(0.72)
                    } else if isError {
                        OrbitLucideIcon(.triangleAlert, size: 13)
                            .foregroundStyle(Color(nsColor: .systemRed))
                    } else {
                        OrbitLucideIcon(.circleCheck, size: 13)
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
                            Button {
                                router.onOpenSubagent(chip.id, chip.title)
                            } label: {
                                HStack(spacing: 5) {
                                    OrbitSubagentAvatarView(
                                        seed: chip.seed,
                                        size: 18,
                                        assetOverride: chip.asset,
                                        status: chip.status,
                                        showStatusBadge: !chip.status.isActive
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

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if hasMessage {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if isRunning {
                                ProgressView().controlSize(.mini).scaleEffect(0.72)
                            } else {
                                OrbitLucideIcon(.messageSquareText, size: 13)
                                    .foregroundStyle(isError ? Color(nsColor: .systemRed) : Color(nsColor: .secondaryLabelColor))
                            }
                        }
                        .frame(width: 14, height: 14)

                        Text(isRunning ? OrbitL10n.tr("Messaging") : OrbitL10n.tr("Messaged"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(
                                isError
                                    ? Color(nsColor: .systemRed)
                                    : (isRowHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                            )
                            .fixedSize()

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
                            OrbitMacDisclosureChevron(
                                isExpanded: isExpanded,
                                isError: isError,
                                isHovered: isRowHovered,
                                size: 9
                            )
                        }
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isRowHovered = hovering
                }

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
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: isExpanded && (parsed.message?.isEmpty == false)) {
                if let msg = parsed.message, !msg.isEmpty {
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
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .textSelection(.enabled)
                        .padding(.leading, 20)
                        .padding(.top, 5)
                }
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
                OrbitMacBoundedScrollBox(maxHeight: 220) {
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
                    .padding(.trailing, 26)
                    .textSelection(.enabled)
                }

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
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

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
                    OrbitMacBoundedScrollBox(maxHeight: 160) {
                        Text(promptPreview)
                            .font(.system(size: 12))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .padding(.trailing, 26)
                            .textSelection(.enabled)
                    }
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
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

        case let .generic(_, argumentsJson):
            let formatted = OrbitMacStageLogic.formatPrettyJSONPreview(argumentsJson)
            if !formatted.isEmpty {
                ZStack(alignment: .topTrailing) {
                    OrbitMacBoundedScrollBox(maxHeight: 180) {
                        Text(formatted)
                            .font(.system(size: max(11.5, density.codeFontSize - 0.5), design: .monospaced))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .padding(.trailing, 26)
                            .textSelection(.enabled)
                    }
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
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
            OrbitLucideIcon(denied ? .circleX : .circleCheck, size: 13)
                .foregroundStyle(denied ? Color(nsColor: .systemRed) : Color(nsColor: .systemGreen))
                .frame(width: 14, height: 14)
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

    @State private var viewportWidth: CGFloat = 0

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
            OrbitMacBoundedScrollBox(allowsHorizontalScroll: true, maxHeight: 220) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleLines.indices, id: \.self) { idx in
                        let line = visibleLines[idx]
                        HStack(spacing: 6) {
                            Text(prefix(for: line.kind))
                                .foregroundStyle(foreground(for: line.kind).opacity(0.7))
                                .frame(width: 10, alignment: .leading)
                            Text(line.content)
                                .foregroundStyle(foreground(for: line.kind))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.system(size: codeFontSize, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, line.kind == .hunkHeader ? 3 : 1.5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line.kind))
                    }
                }
                .frame(minWidth: viewportWidth > 0 ? viewportWidth : nil, alignment: .leading)
                .textSelection(.enabled)
            }
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            if abs(viewportWidth - geo.size.width) > 0.5 {
                                viewportWidth = geo.size.width
                            }
                        }
                        .onChange(of: geo.size.width) { _, next in
                            if abs(viewportWidth - next) > 0.5 {
                                viewportWidth = next
                            }
                        }
                }
            )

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
                OrbitLucideIcon(.messageCircleQuestion, size: 11)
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetail else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    showRetryDetail.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    OrbitLucideIcon(.rotateCw, size: 11.5)
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    Text(headline)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    if hasDetail {
                        OrbitMacDisclosureChevron(
                            isExpanded: showRetryDetail,
                            size: 9
                        )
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
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: showRetryDetail && hasDetail) {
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
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .padding(.top, 5)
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

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                if isLiveRetrying {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 13, height: 13)
                        .padding(.top, 1.5)
                } else {
                    OrbitLucideIcon(.triangleAlert, size: 13)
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
                            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                showRetryDetail.toggle()
                            }
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11.5))
                    }
                }
            }
            .zIndex(1)

            OrbitMacCollapsibleRegion(
                isExpanded: showRetryDetail && !retry.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ) {
                Text(retry.detail)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .textSelection(.enabled)
                    .padding(.top, 6)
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
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isHeaderHovered: Bool = false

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
            let canExpand = !resolvedBody.isEmpty || !blocks.isEmpty
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Button {
                        guard canExpand else { return }
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            isExpanded.toggle()
                        }
                    } label: {
                        let avatarSeed = resolvedAgentId ?? resolvedTitle
                        let matchedSlug = resolvedAgentId.flatMap { aid in
                            subagentEntries.first(where: {
                                $0.childAgentId == aid || $0.providerSubagentId == aid || $0.id == aid
                            })?.avatarSlug
                        }
                        let messageAvatarStatus: OrbitSubagentAvatarStatus = permissionContext != nil
                            ? .awaitingPermission
                            : .completed
                        HStack(spacing: 6) {
                            OrbitSubagentAvatarView(
                                seed: avatarSeed,
                                size: 18,
                                assetOverride: OrbitSubagentAvatarRoster.asset(forSlug: matchedSlug),
                                status: messageAvatarStatus
                            )

                            Text(resolvedTitle)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(nsColor: .labelColor))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                                .fixedSize()

                            if let delivery = deliveryStatus, delivery == .queued || delivery == .dropped {
                                Text(delivery == .dropped ? OrbitL10n.tr("Dropped") : OrbitL10n.tr("Queued"))
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(
                                        delivery == .dropped ? Color(nsColor: .systemRed) : Color(nsColor: .systemOrange)
                                    )
                                    .fixedSize()
                            }

                            if !isExpanded && !preview.isEmpty {
                                Text(preview)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if canExpand {
                                OrbitMacDisclosureChevron(
                                    isExpanded: isExpanded,
                                    isHovered: isHeaderHovered,
                                    size: 9.5
                                )
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        isHeaderHovered = hovering
                    }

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
                .zIndex(1)

                OrbitMacCollapsibleRegion(isExpanded: isExpanded && canExpand) {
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 16)
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color(nsColor: .separatorColor).opacity(0.65))
                            .frame(width: 1)
                            .padding(.leading, 5)
                            .padding(.vertical, 2)
                            .allowsHitTesting(false)
                    }
                    .padding(.top, 6)
                }

                if let checkpoint = permissionContext {
                    OrbitMacInlinePermissionCheckpointBar(
                        checkpoint: checkpoint,
                        fallbackHostId: resolvedHostId,
                        onOpenSubagent: { router.onOpenSubagent(checkpoint.childAgentId, resolvedTitle) },
                        onDecision: onResolvePermissionCheckpoint ?? router.onResolvePermissionCheckpoint
                    )
                    .padding(.top, 6)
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
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var isHeaderHovered: Bool = false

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
        let avatarSeed = sourceAgentId ?? workerTitle
        let matchedSlug = sourceAgentId.flatMap { aid in
            subagentEntries.first(where: {
                $0.childAgentId == aid || $0.providerSubagentId == aid || $0.id == aid
            })?.avatarSlug
        }
        let reportAvatarStatus: OrbitSubagentAvatarStatus = {
            let lower = (event ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("fail") || lower.contains("error") { return .failed }
            if lower.contains("permission") || lower.contains("attention") { return .awaitingPermission }
            if lower.contains("cancel") || lower.contains("stop") { return .canceled }
            return .completed
        }()

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        OrbitSubagentAvatarView(
                            seed: avatarSeed,
                            size: 20,
                            assetOverride: OrbitSubagentAvatarRoster.asset(forSlug: matchedSlug),
                            status: reportAvatarStatus,
                            showStatusBadge: !reportAvatarStatus.isActive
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

                        OrbitMacDisclosureChevron(
                            isExpanded: isExpanded,
                            isHovered: isHeaderHovered,
                            size: 9.5
                        )
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHeaderHovered = hovering
                }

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
            .zIndex(1)

            OrbitMacCollapsibleRegion(isExpanded: isExpanded && !cleanBody.isEmpty) {
                VStack(alignment: .leading, spacing: 7) {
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
                .padding(.top, 7)
            }

            if let checkpoint = permissionContext {
                OrbitMacInlinePermissionCheckpointBar(
                    checkpoint: checkpoint,
                    fallbackHostId: sourceHostId,
                    onOpenSubagent: { router.onOpenSubagent(checkpoint.childAgentId, workerTitle) },
                    onDecision: onResolvePermissionCheckpoint ?? router.onResolvePermissionCheckpoint
                )
                .padding(.top, 7)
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
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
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
            OrbitLucideIcon(.shieldCheck, size: 13)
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
