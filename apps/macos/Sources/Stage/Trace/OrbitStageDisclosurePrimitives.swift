import AppKit
import OrbitAppleDesign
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

// MARK: - Bounded Step-Trace Presentation Cache & Search Match Helpers

@MainActor
enum OrbitStepTracePresentationCache {
    private final class StringArrayBox: NSObject {
        let key: String
        let raw: String
        let value: [String]
        init(key: String, raw: String, value: [String]) {
            self.key = key
            self.raw = raw
            self.value = value
        }
    }

    private final class PeerArgsBox: NSObject {
        let raw: String
        let recipient: String?
        let message: String?
        init(raw: String, recipient: String?, message: String?) {
            self.raw = raw
            self.recipient = recipient
            self.message = message
        }
    }

    private final class DirectAgentMsgBox: NSObject {
        let text: String
        let sourceAgentId: String?
        let sourceHostId: String?
        let sourceTitle: String?
        let event: String?
        let presentation: OrbitDirectAgentMessagePresentation
        let resolvedBody: String
        let preview: String
        init(
            text: String,
            sourceAgentId: String?,
            sourceHostId: String?,
            sourceTitle: String?,
            event: String?,
            presentation: OrbitDirectAgentMessagePresentation,
            resolvedBody: String,
            preview: String
        ) {
            self.text = text
            self.sourceAgentId = sourceAgentId
            self.sourceHostId = sourceHostId
            self.sourceTitle = sourceTitle
            self.event = event
            self.presentation = presentation
            self.resolvedBody = resolvedBody
            self.preview = preview
        }
    }

    private final class CleanReportBox: NSObject {
        let text: String
        let cleanBody: String
        let preview: String
        init(text: String, cleanBody: String, preview: String) {
            self.text = text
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
        let toolName: String
        let argumentsJson: String
        let value: GenericToolClassification
        init(toolName: String, argumentsJson: String, value: GenericToolClassification) {
            self.toolName = toolName
            self.argumentsJson = argumentsJson
            self.value = value
        }
    }

    private static let purgeHookRegistration: Void = {
        OrbitDesignCacheManager.registerPurgeHook("OrbitStepTracePresentationCache") {
            Task { @MainActor in
                OrbitStepTracePresentationCache.clearAll()
            }
        }
    }()

    private static func ensurePurgeHookRegistered() {
        _ = purgeHookRegistration
    }

    static func clearAll() {
        stringArrayCache.removeAllObjects()
        peerArgsCache.removeAllObjects()
        directAgentMsgCache.removeAllObjects()
        cleanReportCache.removeAllObjects()
        genericToolClassCache.removeAllObjects()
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
        ensurePurgeHookRegistered()
        let key = "\(toolName):\(argumentsJson.hashValue):\(argumentsJson.utf8.count)" as NSString
        if let hit = genericToolClassCache.object(forKey: key),
           hit.toolName == toolName,
           hit.argumentsJson == argumentsJson {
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
        genericToolClassCache.setObject(
            GenericToolClassBox(toolName: toolName, argumentsJson: argumentsJson, value: resolved),
            forKey: key
        )
        return resolved
    }

    static func stringArray(key: String, fromJson raw: String) -> [String] {
        ensurePurgeHookRegistered()
        let cacheKey = "\(key):\(raw.hashValue):\(raw.utf8.count)" as NSString
        if let hit = stringArrayCache.object(forKey: cacheKey),
           hit.key == key,
           hit.raw == raw {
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
        stringArrayCache.setObject(StringArrayBox(key: key, raw: raw, value: parsed), forKey: cacheKey)
        return parsed
    }

    static func peerMessageArgs(_ raw: String) -> (recipient: String?, message: String?) {
        ensurePurgeHookRegistered()
        let cacheKey = "\(raw.hashValue):\(raw.utf8.count)" as NSString
        if let hit = peerArgsCache.object(forKey: cacheKey), hit.raw == raw {
            return (hit.recipient, hit.message)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            peerArgsCache.setObject(PeerArgsBox(raw: raw, recipient: nil, message: nil), forKey: cacheKey)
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
        peerArgsCache.setObject(PeerArgsBox(raw: raw, recipient: recipient, message: message), forKey: cacheKey)
        return (recipient, message)
    }

    static func directAgentMessage(
        text: String,
        sourceAgentId: String?,
        sourceHostId: String?,
        sourceTitle: String?,
        event: String?
    ) -> (presentation: OrbitDirectAgentMessagePresentation, resolvedBody: String, preview: String) {
        ensurePurgeHookRegistered()
        let key = "\(text.hashValue):\(text.utf8.count):\(sourceAgentId ?? ""):\(sourceHostId ?? ""):\(sourceTitle ?? ""):\(event ?? "")" as NSString
        if let hit = directAgentMsgCache.object(forKey: key),
           hit.text == text,
           hit.sourceAgentId == sourceAgentId,
           hit.sourceHostId == sourceHostId,
           hit.sourceTitle == sourceTitle,
           hit.event == event {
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
            DirectAgentMsgBox(
                text: text,
                sourceAgentId: sourceAgentId,
                sourceHostId: sourceHostId,
                sourceTitle: sourceTitle,
                event: event,
                presentation: cleaned,
                resolvedBody: resolvedBody,
                preview: preview
            ),
            forKey: key
        )
        return (cleaned, resolvedBody, preview)
    }

    static func cleanFinishReport(text: String) -> (cleanBody: String, preview: String) {
        ensurePurgeHookRegistered()
        let key = "\(text.hashValue):\(text.utf8.count)" as NSString
        if let hit = cleanReportCache.object(forKey: key), hit.text == text {
            return (hit.cleanBody, hit.preview)
        }
        let cleanBody = OrbitStageParityLogic.extractCleanAgentMessageBody(text)
        let preview = OrbitStageParityLogic.formatCleanAgentMessagePreview(cleanBody)
        cleanReportCache.setObject(CleanReportBox(text: text, cleanBody: cleanBody, preview: preview), forKey: key)
        return (cleanBody, preview)
    }
}

enum OrbitStageTraceSearchHelper {
    static func containsQuery(_ haystack: String, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !haystack.isEmpty else { return false }
        return haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    static func itemMatchesQuery(_ item: FfiTimelineItem, query: String, cwd: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return false }
        switch item {
        case let .assistantThinking(_, _, text, headline, _):
            return containsQuery(headline, query: needle) || containsQuery(text, query: needle)
        case let .assistantMessage(_, _, text, _, _, _):
            return containsQuery(text, query: needle)
        case let .toolCall(_, _, _, summaryTitle, previewBody, detail, descriptor, diffFiles, _):
            if containsQuery(summaryTitle, query: needle) { return true }
            if let previewBody, containsQuery(previewBody, query: needle) { return true }
            if let descriptor {
                if containsQuery(descriptor.target, query: needle)
                    || containsQuery(OrbitMacStageLogic.stripWorkspacePrefix(descriptor.target, cwd: cwd), query: needle) {
                    return true
                }
                if let meta = descriptor.secondaryMeta, containsQuery(meta, query: needle) {
                    return true
                }
            }
            return toolDetailMatchesQuery(detail: detail, diffFiles: diffFiles, query: needle)
        case let .notice(_, _, message, retry, _):
            if containsQuery(message, query: needle) { return true }
            if let retry {
                return containsQuery(retry.summary, query: needle) || containsQuery(retry.detail, query: needle)
            }
            return false
        case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _):
            return containsQuery(cleanText ?? text, query: needle)
        case let .permissionRequest(_, _, title, cmdOrPath, _, _, _, _, _, _, _):
            return containsQuery(title, query: needle) || containsQuery(cmdOrPath, query: needle)
        case .userPrompt, .questionRequest:
            return false
        }
    }

    static func itemDetailMatchesQuery(_ item: FfiTimelineItem, query: String) -> Bool {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return false }
        switch item {
        case let .assistantThinking(_, _, text, _, _):
            return containsQuery(text, query: needle)
        case let .assistantMessage(_, _, text, _, _, _):
            return containsQuery(text, query: needle)
        case let .toolCall(_, _, _, _, _, detail, _, diffFiles, _):
            return toolDetailMatchesQuery(detail: detail, diffFiles: diffFiles, query: needle)
        default:
            return false
        }
    }

    private static func toolDetailMatchesQuery(
        detail: FfiToolCallDetail,
        diffFiles: [FfiDiffFile],
        query: String
    ) -> Bool {
        switch detail {
        case let .shell(command, _, _, outputPreview):
            if containsQuery(command, query: query) { return true }
            if let outputPreview, containsQuery(outputPreview, query: query) { return true }
            return false
        case let .fileEdit(path, unifiedDiff):
            if containsQuery(path, query: query) { return true }
            for file in diffFiles {
                for line in file.lines where containsQuery(line.content, query: query) {
                    return true
                }
            }
            if let unifiedDiff, containsQuery(unifiedDiff, query: query) { return true }
            return false
        case let .fileRead(path, _, _):
            return containsQuery(path, query: query)
        case let .search(q, scope):
            if containsQuery(q, query: query) { return true }
            if let scope, containsQuery(scope, query: query) { return true }
            return false
        case let .subagent(_, role, promptPreview):
            return containsQuery(role, query: query) || containsQuery(promptPreview, query: query)
        case let .generic(toolName, argumentsJson):
            return containsQuery(toolName, query: query) || containsQuery(argumentsJson, query: query)
        }
    }

    static func highlightedAttributedString(
        _ text: String,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        color: Color,
        highlightQuery: String
    ) -> AttributedString {
        var attr = AttributedString(text)
        attr.font = .system(size: round(fontSize), weight: weight, design: design)
        attr.foregroundColor = color
        OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &attr)
        return attr
    }
}

// MARK: - Native macOS 4-Tier Stage Reading & Step-Trace Color Hierarchy

/// Shared contrast ladder ensuring Stage process folds and step traces gracefully recede behind
/// primary user prompts and final assistant replies (`fgPrimary` hero -> `fgSecondary` targets &
/// active work -> `fgMuted` settled fold headers, step verbs, icons & trace output -> `fgFaint`
/// chevrons, line ranges & quiet chrome).
enum OrbitStageTraceHierarchy {
    static func foldHeaderForeground(
        isActive: Bool,
        isHovered: Bool,
        hasFailure: Bool,
        in palette: OrbitPalette
    ) -> Color {
        if hasFailure { return palette.danger }
        if isHovered { return palette.fgPrimary }
        return isActive ? palette.fgSecondary : palette.fgMuted
    }

    static func stepIconForeground(
        isHovered: Bool,
        isError: Bool,
        in palette: OrbitPalette
    ) -> Color {
        if isError { return palette.danger }
        return isHovered ? palette.fgSecondary : palette.fgMuted
    }

    static func stepVerbForeground(
        isHovered: Bool,
        isError: Bool,
        in palette: OrbitPalette
    ) -> Color {
        if isError { return palette.danger }
        return isHovered ? palette.fgPrimary : palette.fgMuted
    }

    static func stepTargetForeground(
        isHovered: Bool,
        isError: Bool,
        in palette: OrbitPalette
    ) -> Color {
        if isError { return palette.danger }
        return isHovered ? palette.fgPrimary : palette.fgSecondary
    }

    static func stepMetaForeground(in palette: OrbitPalette) -> Color {
        palette.fgFaint
    }

    static func stepDetailCommandForeground(in palette: OrbitPalette) -> Color {
        palette.fgSecondary
    }

    static func stepDetailBodyForeground(in palette: OrbitPalette) -> Color {
        palette.fgMuted
    }

    static func chevronForeground(
        isHovered: Bool,
        isError: Bool,
        in palette: OrbitPalette
    ) -> Color {
        if isError {
            return palette.danger.opacity(isHovered ? 1.0 : 0.85)
        }
        return isHovered ? palette.fgSecondary : palette.fgFaint
    }
}

// MARK: - Trailing Disclosure Chevron, Bounded Scroll Box & Live Elapsed Primitives

struct OrbitMacDisclosureChevron: View {
    let isExpanded: Bool
    var isError: Bool = false
    var isHovered: Bool = false
    var size: CGFloat = 10

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tintColor: Color {
        OrbitStageTraceHierarchy.chevronForeground(
            isHovered: isHovered,
            isError: isError,
            in: palette
        )
    }

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: round(size), weight: .semibold))
            .foregroundStyle(tintColor)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .animation(OrbitMotion.resolve(OrbitMacDisclosureMotion.curve, reduceMotion: reduceMotion), value: isExpanded)
            .fixedSize()
            .layoutPriority(1)
            .accessibilityHidden(true)
    }
}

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

struct OrbitMacBoundedScrollBox<Content: View>: View {
    let allowsHorizontalScroll: Bool
    let maxHeight: CGFloat
    let contentVersion: AnyHashable?
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette
    @State private var measuredHeight: CGFloat? = nil

    init(
        allowsHorizontalScroll: Bool = false,
        maxHeight: CGFloat,
        contentVersion: AnyHashable? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.allowsHorizontalScroll = allowsHorizontalScroll
        self.maxHeight = maxHeight
        self.contentVersion = contentVersion
        self.content = content
    }

    private var isVerticallyScrollable: Bool {
        guard let measuredHeight else { return false }
        return measuredHeight > maxHeight + 0.5
    }

    private var effectiveContentVersion: AnyHashable? {
        guard let contentVersion else { return nil }
        var hasher = Hasher()
        hasher.combine(contentVersion)
        hasher.combine(palette.isDark)
        hasher.combine(OrbitLocalizationState.shared.revision)
        return hasher.finalize()
    }

    private func recordHeight(_ raw: CGFloat) {
        guard raw.isFinite else { return }
        let clamped = max(0, ceil(raw))
        // Never allow a transient 0pt probe during a layout pass or `NSHostingController`
        // update to flip `isVerticallyScrollable` `true -> false`, which would tear down
        // the scroll view or clamp its `NSClipView` bounds origin back to `y = 0`.
        if clamped <= 0.5, measuredHeight != nil {
            return
        }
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
        OrbitMacClampedHeightLayout(maxHeight: maxHeight, useBoundedProposal: isVerticallyScrollable) {
            Group {
                if !isVerticallyScrollable && !allowsHorizontalScroll {
                    content()
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .background(heightProbe)
                } else {
                    OrbitNestedDisclosureScrollViewRepresentable(
                        allowsVerticalScroll: isVerticallyScrollable,
                        allowsHorizontalScroll: allowsHorizontalScroll,
                        maxHeight: maxHeight,
                        contentVersion: effectiveContentVersion,
                        onMeasuredNaturalHeight: { height in
                            recordHeight(height)
                        }
                    ) {
                        content()
                            .fixedSize(horizontal: allowsHorizontalScroll, vertical: true)
                            .frame(maxWidth: allowsHorizontalScroll ? nil : .infinity, alignment: .topLeading)
                    }
                    .frame(height: isVerticallyScrollable ? maxHeight : measuredHeight, alignment: .top)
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

/// Flipped `NSView` container hosting an `NSHostingView` so nested disclosure content starts
/// pinned at the top edge (`y = 0`) without subclassing non-open `NSHostingView`.
@MainActor
private final class OrbitDisclosureFlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Pure scroll-gesture routing state machine for `OrbitNestedDisclosureNSScrollView`, exposed
/// for unit testing trackpad inertia/momentum handoff and edge forwarding without synthetic events.
enum OrbitNestedScrollAxis: Equatable {
    case vertical
    case horizontal
}

enum OrbitNestedScrollAction: Equatable {
    case passToSuper(replayPendingBegan: Bool)
    case consumeSilently
    case forwardToOuter(replayPendingBegan: Bool)
    case deferPendingBegan
}

struct OrbitNestedScrollGestureState: Equatable {
    var ownedAxis: OrbitNestedScrollAxis? = nil
    var awaitingDirectionalDelta: Bool = false
    var rejectedCurrentGesture: Bool = false

    mutating func handle(
        phase: NSEvent.Phase,
        momentumPhase: NSEvent.Phase,
        deltaX: CGFloat,
        deltaY: CGFloat,
        allowsVertical: Bool,
        allowsHorizontal: Bool,
        canScrollVertical: Bool,
        canScrollHorizontal: Bool,
        hasAnyScrollableOverflow: Bool
    ) -> OrbitNestedScrollAction {
        let isMomentum = !momentumPhase.isEmpty
        let isDiscrete = phase.isEmpty && momentumPhase.isEmpty
        let isZeroDelta = abs(deltaY) <= 0.01 && abs(deltaX) <= 0.01
        let dominantAxis: OrbitNestedScrollAxis = abs(deltaY) >= abs(deltaX) ? .vertical : .horizontal

        func canMove(on axis: OrbitNestedScrollAxis) -> Bool {
            switch axis {
            case .vertical: return allowsVertical && canScrollVertical
            case .horizontal: return allowsHorizontal && canScrollHorizontal
            }
        }

        // 1. Discrete mouse wheel click: immediate per-event routing, no sticky gesture lock.
        if isDiscrete {
            ownedAxis = nil
            awaitingDirectionalDelta = false
            rejectedCurrentGesture = false
            return canMove(on: dominantAxis) ? .passToSuper(replayPendingBegan: false) : .forwardToOuter(replayPendingBegan: false)
        }

        // 2. Trackpad momentum phase (after finger lift): keep locked to `ownedAxis` and ALWAYS
        //    deliver `.ended` / `.cancelled` to `super` so AppKit finishes VBL momentum cleanly
        //    and emits `didEndLiveScrollNotification`.
        if isMomentum {
            let isTerminal = momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled)
            if let axis = ownedAxis {
                if isTerminal {
                    ownedAxis = nil
                    awaitingDirectionalDelta = false
                    rejectedCurrentGesture = false
                    return .passToSuper(replayPendingBegan: false)
                }
                if isZeroDelta || canMove(on: axis) {
                    return .passToSuper(replayPendingBegan: false)
                }
                // Momentum reached the inner boundary: absorb cleanly without spilling to outer Stage.
                return .consumeSilently
            }
            if isTerminal {
                rejectedCurrentGesture = false
            }
            return .forwardToOuter(replayPendingBegan: false)
        }

        // 3. Trackpad `.mayBegin` / `.began`: start a fresh gesture decision.
        if phase.contains(.mayBegin) {
            ownedAxis = nil
            rejectedCurrentGesture = false
            if hasAnyScrollableOverflow {
                awaitingDirectionalDelta = true
                return .deferPendingBegan
            }
            awaitingDirectionalDelta = false
            return .forwardToOuter(replayPendingBegan: false)
        }

        if phase.contains(.began) {
            ownedAxis = nil
            rejectedCurrentGesture = false
            if isZeroDelta {
                if hasAnyScrollableOverflow {
                    awaitingDirectionalDelta = true
                    return .deferPendingBegan
                }
                awaitingDirectionalDelta = false
                return .forwardToOuter(replayPendingBegan: false)
            }
            awaitingDirectionalDelta = false
            if canMove(on: dominantAxis) {
                ownedAxis = dominantAxis
                return .passToSuper(replayPendingBegan: false)
            }
            rejectedCurrentGesture = true
            return .forwardToOuter(replayPendingBegan: false)
        }

        // 4. Trackpad `.stationary`: preserve current routing without mutating scroll position.
        if phase.contains(.stationary) {
            if ownedAxis != nil {
                return .passToSuper(replayPendingBegan: false)
            }
            if awaitingDirectionalDelta {
                return .deferPendingBegan
            }
            return .forwardToOuter(replayPendingBegan: false)
        }

        // 5. Trackpad `.ended` / `.cancelled`:
        //    CRITICAL: always forward `.ended`/`.cancelled` to `super` whenever we owned the
        //    gesture so AppKit hands off seamlessly into native 120Hz trackpad momentum!
        if phase.contains(.ended) || phase.contains(.cancelled) {
            let wasCancelled = phase.contains(.cancelled)
            if ownedAxis != nil {
                awaitingDirectionalDelta = false
                if wasCancelled {
                    ownedAxis = nil
                    rejectedCurrentGesture = false
                }
                return .passToSuper(replayPendingBegan: false)
            }
            if awaitingDirectionalDelta {
                awaitingDirectionalDelta = false
                rejectedCurrentGesture = false
                return .consumeSilently
            }
            if wasCancelled {
                rejectedCurrentGesture = false
            }
            return .forwardToOuter(replayPendingBegan: false)
        }

        // 6. Trackpad `.changed`:
        if let axis = ownedAxis {
            if isZeroDelta || canMove(on: axis) {
                return .passToSuper(replayPendingBegan: false)
            }
            return .consumeSilently
        }

        if awaitingDirectionalDelta {
            if isZeroDelta {
                return .deferPendingBegan
            }
            awaitingDirectionalDelta = false
            if canMove(on: dominantAxis) {
                ownedAxis = dominantAxis
                return .passToSuper(replayPendingBegan: true)
            }
            rejectedCurrentGesture = true
            return .forwardToOuter(replayPendingBegan: true)
        }

        if rejectedCurrentGesture {
            return .forwardToOuter(replayPendingBegan: false)
        }

        // Defensive fallback if a `.changed` arrived without a preceding `.began`:
        if !isZeroDelta && canMove(on: dominantAxis) {
            ownedAxis = dominantAxis
            return .passToSuper(replayPendingBegan: false)
        }
        return .forwardToOuter(replayPendingBegan: false)
    }
}

/// Native `NSScrollView` for bounded disclosure boxes (multi-step logs, command output, diffs):
/// - Shows a crisp overlay scrollbar whenever scrollable (`autohidesScrollers = false`, zero ugly track box).
/// - Calibrates wheel step to `40pt` and forwards the complete `.began -> .changed -> .ended -> momentum`
///   lifecycle to AppKit so trackpad scrolling keeps 100% native 120Hz inertia/deceleration.
/// - Locks active trackpad/momentum scroll gestures to the inner box so scrolling inside a diff
///   or log never drags the outer conversation stream along with it, while still forwarding fresh
///   gestures that begin already at an edge.
@MainActor
final class OrbitNestedDisclosureNSScrollView: NSScrollView {
    var allowsVerticalScroll: Bool = false
    var allowsHorizontalScroll: Bool = false
    var onLayoutSync: (() -> Void)?
    private var gestureState = OrbitNestedScrollGestureState()
    private var pendingBeganEvents: [NSEvent] = []
    private var didFlashOnScrollable: Bool = false

    var isOwningVerticalGesture: Bool {
        gestureState.ownedAxis == .vertical
    }

    var isOwningHorizontalGesture: Bool {
        gestureState.ownedAxis == .horizontal
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    override func layout() {
        super.layout()
        onLayoutSync?()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        drawsBackground = false
        borderType = .noBorder
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        scrollerStyle = .overlay
        autohidesScrollers = false
        verticalScrollElasticity = .none
        horizontalScrollElasticity = .none
        verticalLineScroll = OrbitMacScrollPhysicsDecision.targetLineScroll
        horizontalLineScroll = OrbitMacScrollPhysicsDecision.targetLineScroll
        verticalPageScroll = OrbitMacScrollPhysicsDecision.targetPageScroll
        horizontalPageScroll = OrbitMacScrollPhysicsDecision.targetPageScroll
        wantsLayer = true
    }

    func syncScrollCapabilities(vertical: Bool, horizontal: Bool) {
        let becameVerticallyScrollable = vertical && !allowsVerticalScroll
        allowsVerticalScroll = vertical
        allowsHorizontalScroll = horizontal
        if hasVerticalScroller != vertical {
            hasVerticalScroller = vertical
        }
        if hasHorizontalScroller != horizontal {
            hasHorizontalScroller = horizontal
        }
        if !vertical && gestureState.ownedAxis == .vertical {
            gestureState.ownedAxis = nil
            didFlashOnScrollable = false
        } else if !vertical {
            didFlashOnScrollable = false
        }
        if !horizontal && gestureState.ownedAxis == .horizontal {
            gestureState.ownedAxis = nil
        }
        if becameVerticallyScrollable && !didFlashOnScrollable {
            didFlashOnScrollable = true
            DispatchQueue.main.async { [weak self] in
                self?.flashScrollers()
            }
        }
    }

    func canScrollVertically(deltaY: CGFloat) -> Bool {
        guard allowsVerticalScroll, let doc = documentView, abs(deltaY) > 0.01 else { return false }
        let maxY = max(0, doc.frame.height - contentView.bounds.height)
        guard maxY > 0.5 else { return false }
        let currentY = contentView.bounds.origin.y
        // In AppKit scrollingDeltaY > 0 scrolls toward content top (smaller origin.y);
        // scrollingDeltaY < 0 scrolls toward content bottom (larger origin.y).
        return deltaY > 0 ? currentY > 0.5 : currentY < maxY - 0.5
    }

    func canScrollHorizontally(deltaX: CGFloat) -> Bool {
        guard allowsHorizontalScroll, let doc = documentView, abs(deltaX) > 0.01 else { return false }
        let maxX = max(0, doc.frame.width - contentView.bounds.width)
        guard maxX > 0.5 else { return false }
        let currentX = contentView.bounds.origin.x
        return deltaX > 0 ? currentX > 0.5 : currentX < maxX - 0.5
    }

    private var hasAnyScrollableOverflow: Bool {
        guard let doc = documentView else { return false }
        let vOverflow = allowsVerticalScroll && (doc.frame.height - contentView.bounds.height) > 0.5
        let hOverflow = allowsHorizontalScroll && (doc.frame.width - contentView.bounds.width) > 0.5
        return vOverflow || hOverflow
    }

    /// Pure ownership policy exposed for unit testing gesture isolation without synthetic NSEvents.
    static func shouldConsumeScroll(
        canMoveInDirection: Bool,
        isContinuationOfOwnedGesture: Bool,
        isNewGesture: Bool
    ) -> (consume: Bool, nextOwned: Bool) {
        if isContinuationOfOwnedGesture {
            return (true, true)
        }
        if isNewGesture && canMoveInDirection {
            return (true, true)
        }
        return (false, false)
    }

    override func scrollWheel(with event: NSEvent) {
        let action = gestureState.handle(
            phase: event.phase,
            momentumPhase: event.momentumPhase,
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            allowsVertical: allowsVerticalScroll,
            allowsHorizontal: allowsHorizontalScroll,
            canScrollVertical: canScrollVertically(deltaY: event.scrollingDeltaY),
            canScrollHorizontal: canScrollHorizontally(deltaX: event.scrollingDeltaX),
            hasAnyScrollableOverflow: hasAnyScrollableOverflow
        )

        switch action {
        case .deferPendingBegan:
            if pendingBeganEvents.count < 4 {
                pendingBeganEvents.append(event)
            }

        case let .passToSuper(replayPendingBegan):
            if replayPendingBegan && !pendingBeganEvents.isEmpty {
                let queued = pendingBeganEvents
                pendingBeganEvents.removeAll(keepingCapacity: true)
                for prior in queued {
                    super.scrollWheel(with: prior)
                }
            } else if !pendingBeganEvents.isEmpty {
                pendingBeganEvents.removeAll(keepingCapacity: true)
            }
            super.scrollWheel(with: event)

        case .consumeSilently:
            if !pendingBeganEvents.isEmpty {
                pendingBeganEvents.removeAll(keepingCapacity: true)
            }

        case let .forwardToOuter(replayPendingBegan):
            if replayPendingBegan && !pendingBeganEvents.isEmpty {
                let queued = pendingBeganEvents
                pendingBeganEvents.removeAll(keepingCapacity: true)
                for prior in queued {
                    nextResponder?.scrollWheel(with: prior)
                }
            } else if !pendingBeganEvents.isEmpty {
                pendingBeganEvents.removeAll(keepingCapacity: true)
            }
            nextResponder?.scrollWheel(with: event)
        }
    }
}

private struct OrbitNestedDisclosureScrollViewRepresentable<Content: View>: NSViewRepresentable {
    let allowsVerticalScroll: Bool
    let allowsHorizontalScroll: Bool
    let maxHeight: CGFloat
    let contentVersion: AnyHashable?
    let onMeasuredNaturalHeight: (CGFloat) -> Void
    @ViewBuilder let content: () -> Content

    final class Coordinator {
        var hostingController: NSHostingController<Content>?
        var allowsHorizontalScroll: Bool = false
        var lastContentVersion: AnyHashable? = nil
        var hasSetInitialRootView: Bool = false
        var contentDirty: Bool = true
        var lastMeasureWidth: CGFloat = -1
        var lastFittedSize: CGSize = .zero
        var lastSyncedViewportSize: CGSize = .zero
        var lastReportedNaturalHeight: CGFloat = -1
        var onMeasuredNaturalHeight: ((CGFloat) -> Void)?

        @MainActor
        func measureIfNeeded(measureWidth: CGFloat) -> CGSize {
            guard let hc = hostingController else { return .zero }
            let roundedWidth = ceil(measureWidth)
            if !contentDirty,
               lastFittedSize.height > 0.5,
               abs(lastMeasureWidth - roundedWidth) <= 0.5 {
                return lastFittedSize
            }
            let fit = hc.sizeThatFits(in: CGSize(width: roundedWidth, height: 100_000))
            let fitWidth = fit.width.isFinite ? min(ceil(fit.width), 100_000) : 0
            let fitHeight = fit.height.isFinite ? min(ceil(fit.height), 100_000) : 0
            if fitHeight > 0.5 || lastFittedSize.height <= 0.5 {
                lastMeasureWidth = roundedWidth
                lastFittedSize = CGSize(width: fitWidth, height: fitHeight)
                contentDirty = false
            }
            return lastFittedSize
        }

        @MainActor
        func syncDocumentLayout(in scrollView: OrbitNestedDisclosureNSScrollView, forceMeasure: Bool) {
            guard let doc = scrollView.documentView as? OrbitDisclosureFlippedDocumentView,
                  let hc = hostingController else {
                return
            }
            let viewport = scrollView.contentSize
            let viewportUnchanged = abs(viewport.width - lastSyncedViewportSize.width) <= 0.5
                && abs(viewport.height - lastSyncedViewportSize.height) <= 0.5
            if !forceMeasure && !contentDirty && viewportUnchanged && doc.frame.height > 0.5 {
                return
            }

            let measureWidth: CGFloat = allowsHorizontalScroll
                ? 100_000
                : max(viewport.width, 1)
            let fit = measureIfNeeded(measureWidth: measureWidth)
            let fitWidth = fit.width
            let fitHeight = fit.height

            // Guard against transient 0pt measurements shrinking an already-mounted document
            // and clamping the user's current scroll offset back to `y = 0`.
            if fitHeight <= 0.5 && doc.frame.height > 1.0 {
                return
            }

            let preservedOrigin = scrollView.contentView.bounds.origin
            let targetWidth = allowsHorizontalScroll
                ? max(viewport.width, fitWidth, 1)
                : max(viewport.width, 1)
            let targetHeight = max(viewport.height, fitHeight, 1)
            let docSizeChanged = abs(doc.frame.width - targetWidth) > 0.5
                || abs(doc.frame.height - targetHeight) > 0.5
            if docSizeChanged {
                doc.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
            }
            let targetHostFrame = NSRect(x: 0, y: 0, width: targetWidth, height: max(fitHeight, 1))
            if hc.view.frame != targetHostFrame {
                hc.view.frame = targetHostFrame
            }
            lastSyncedViewportSize = viewport

            // Preserve user scroll offset cleanly if resizing `doc` or replacing `hc.rootView`
            // caused `NSClipView` to shift/reset its bounds origin.
            if preservedOrigin.x > 0.5 || preservedOrigin.y > 0.5 {
                let maxX = max(0, targetWidth - viewport.width)
                let maxY = max(0, targetHeight - viewport.height)
                let clampedOrigin = NSPoint(
                    x: min(max(0, preservedOrigin.x), maxX),
                    y: min(max(0, preservedOrigin.y), maxY)
                )
                let currentOrigin = scrollView.contentView.bounds.origin
                if abs(currentOrigin.x - clampedOrigin.x) > 0.5 || abs(currentOrigin.y - clampedOrigin.y) > 0.5 {
                    scrollView.contentView.setBoundsOrigin(clampedOrigin)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }

            if fitHeight > 0.5 && abs(lastReportedNaturalHeight - fitHeight) > 0.5 {
                lastReportedNaturalHeight = fitHeight
                let callback = onMeasuredNaturalHeight
                DispatchQueue.main.async {
                    callback?(fitHeight)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> OrbitNestedDisclosureNSScrollView {
        let scrollView = OrbitNestedDisclosureNSScrollView()
        let doc = OrbitDisclosureFlippedDocumentView(frame: .zero)
        let hc = NSHostingController(rootView: content())
        hc.sizingOptions = []
        doc.addSubview(hc.view)
        context.coordinator.hostingController = hc
        context.coordinator.allowsHorizontalScroll = allowsHorizontalScroll
        context.coordinator.lastContentVersion = contentVersion
        context.coordinator.hasSetInitialRootView = true
        context.coordinator.contentDirty = true
        context.coordinator.onMeasuredNaturalHeight = onMeasuredNaturalHeight
        scrollView.documentView = doc
        scrollView.syncScrollCapabilities(
            vertical: allowsVerticalScroll,
            horizontal: allowsHorizontalScroll
        )
        let coordinator = context.coordinator
        scrollView.onLayoutSync = { [weak scrollView, weak coordinator] in
            guard let scrollView, let coordinator else { return }
            coordinator.syncDocumentLayout(in: scrollView, forceMeasure: false)
        }
        return scrollView
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView scrollView: OrbitNestedDisclosureNSScrollView,
        context: Context
    ) -> CGSize? {
        guard context.coordinator.hostingController != nil else { return nil }
        let proposedWidth: CGFloat = {
            if let w = proposal.width, w.isFinite, w > 1 {
                return w
            }
            return max(scrollView.bounds.width, 1)
        }()
        let measureWidth: CGFloat = allowsHorizontalScroll
            ? 100_000
            : proposedWidth
        let fitted = context.coordinator.measureIfNeeded(measureWidth: measureWidth)
        let naturalHeight = fitted.height > 0.5 ? fitted.height : 1
        let resolvedHeight: CGFloat = {
            let clamped = min(naturalHeight, maxHeight)
            if allowsVerticalScroll, let h = proposal.height, h.isFinite, h > 1 {
                return min(h, maxHeight)
            }
            return clamped
        }()
        return CGSize(width: proposedWidth, height: resolvedHeight)
    }

    func updateNSView(_ scrollView: OrbitNestedDisclosureNSScrollView, context: Context) {
        let coord = context.coordinator
        coord.onMeasuredNaturalHeight = onMeasuredNaturalHeight
        let horizontalChanged = coord.allowsHorizontalScroll != allowsHorizontalScroll
        coord.allowsHorizontalScroll = allowsHorizontalScroll
        scrollView.syncScrollCapabilities(
            vertical: allowsVerticalScroll,
            horizontal: allowsHorizontalScroll
        )
        guard let hc = coord.hostingController else {
            return
        }

        // Skip `hc.rootView = content()` and expensive `hc.sizeThatFits` completely when the
        // caller supplies a stable `contentVersion` that did not change (e.g. parent streaming
        // ticks or header hover flips on unchanged file-edit/shell/thinking step disclosures).
        let canSkipRootViewUpdate = coord.hasSetInitialRootView
            && !horizontalChanged
            && contentVersion != nil
            && coord.lastContentVersion == contentVersion
        if !canSkipRootViewUpdate {
            let preservedOrigin = scrollView.contentView.bounds.origin
            coord.lastContentVersion = contentVersion
            coord.hasSetInitialRootView = true
            coord.contentDirty = true
            hc.rootView = content()
            coord.syncDocumentLayout(in: scrollView, forceMeasure: true)
            if preservedOrigin.x > 0.5 || preservedOrigin.y > 0.5 {
                let viewport = scrollView.contentSize
                let docSize = scrollView.documentView?.frame.size ?? .zero
                let maxX = max(0, docSize.width - viewport.width)
                let maxY = max(0, docSize.height - viewport.height)
                let clamped = NSPoint(
                    x: min(max(0, preservedOrigin.x), maxX),
                    y: min(max(0, preservedOrigin.y), maxY)
                )
                let current = scrollView.contentView.bounds.origin
                if abs(current.x - clamped.x) > 0.5 || abs(current.y - clamped.y) > 0.5 {
                    scrollView.contentView.setBoundsOrigin(clamped)
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
            }
        } else {
            coord.syncDocumentLayout(in: scrollView, forceMeasure: false)
        }
    }
}

struct OrbitMacPulsingLucideIcon: View {
    let glyph: OrbitLucideGlyph
    var size: CGFloat = 13
    let isActive: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let roundedSize = round(size)
        let shouldAnimate = isActive && !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
        if shouldAnimate {
            OrbitMacGpuPulsingLucideView(
                glyph: glyph,
                size: roundedSize,
                color: NSColor(palette.fgMuted),
                isAnimating: true
            )
            .frame(width: roundedSize, height: roundedSize)
            .accessibilityHidden(true)
        } else {
            OrbitLucideIcon(glyph, size: roundedSize)
        }
    }
}

/// Single shared 1Hz visibility-gated clock for live elapsed counters and countdowns across
/// Stage steps, Overview runtime rows, Goal shelf, and Active Work shelf. Replaces N independent
/// SwiftUI `TimelineView(.periodic(by: 1.0))` display-link schedules with one synchronized ticker
/// that automatically suspends to 0% CPU whenever subscriberCount == 0 or the window is hidden.
@MainActor
@Observable
final class OrbitStageSecondClock {
    static let shared = OrbitStageSecondClock()

    private(set) var nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)

    @ObservationIgnored
    private var subscriberCount: Int = 0
    @ObservationIgnored
    private var tickTask: Task<Void, Never>?

    var activeSubscriberCountForTest: Int { subscriberCount }

    private init() {
        OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] isVisible in
            self?.handleVisibilityChange(isVisible)
        }
    }

    func retainSubscriber() {
        subscriberCount += 1
        startLoopIfNeeded()
    }

    func releaseSubscriber() {
        subscriberCount = max(0, subscriberCount - 1)
        if subscriberCount == 0 {
            tickTask?.cancel()
            tickTask = nil
        }
    }

    private func handleVisibilityChange(_ isVisible: Bool) {
        if isVisible {
            if subscriberCount > 0 {
                nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                startLoopIfNeeded()
            }
        } else {
            tickTask?.cancel()
            tickTask = nil
        }
    }

    private func startLoopIfNeeded() {
        guard subscriberCount > 0, OrbitMacAppVisibilityState.shared.isVisible else { return }
        if tickTask == nil {
            nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            tickTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(nanoseconds: 1_000_000_000)
                    } catch {
                        return
                    }
                    guard let self,
                          self.subscriberCount > 0,
                          OrbitMacAppVisibilityState.shared.isVisible else {
                        self?.tickTask = nil
                        return
                    }
                    self.nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
                }
            }
        }
    }
}

/// Leaf view isolating `OrbitStageSecondClock.shared.nowMs` observation so only the tiny elapsed
/// or countdown text leaf re-evaluates at 1Hz (never its parent row, card, or shelf).
struct OrbitMacSecondClockView<Content: View>: View {
    let isActive: Bool
    @ViewBuilder let content: (Int64) -> Content

    @State private var isSubscribed: Bool = false

    init(isActive: Bool = true, @ViewBuilder content: @escaping (Int64) -> Content) {
        self.isActive = isActive
        self.content = content
    }

    var body: some View {
        let nowMs = isActive
            ? OrbitStageSecondClock.shared.nowMs
            : Int64(Date().timeIntervalSince1970 * 1_000)
        content(nowMs)
            .onAppear {
                if isActive && !isSubscribed {
                    isSubscribed = true
                    OrbitStageSecondClock.shared.retainSubscriber()
                }
            }
            .onChange(of: isActive) { _, nextActive in
                if nextActive && !isSubscribed {
                    isSubscribed = true
                    OrbitStageSecondClock.shared.retainSubscriber()
                } else if !nextActive && isSubscribed {
                    isSubscribed = false
                    OrbitStageSecondClock.shared.releaseSubscriber()
                }
            }
            .onDisappear {
                if isSubscribed {
                    isSubscribed = false
                    OrbitStageSecondClock.shared.releaseSubscriber()
                }
            }
    }
}

struct OrbitMacLiveElapsedLabel: View {
    let startedAtMs: Int64

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        OrbitMacSecondClockView(isActive: true) { nowMs in
            elapsedText(nowMs: nowMs)
        }
    }

    @ViewBuilder
    private func elapsedText(nowMs: Int64) -> some View {
        let elapsedMs = max(0, nowMs - startedAtMs)
        if elapsedMs >= 1_000 {
            Text(OrbitMacStageLogic.formatCompactDuration(ms: elapsedMs))
                .font(.system(size: 13, weight: .regular).monospacedDigit())
                .foregroundStyle(palette.fgFaint)
        }
    }
}
