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

struct OrbitMacLiveElapsedLabel: View {
    let startedAtMs: Int64

    @Environment(\.orbitPalette) private var palette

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
                .font(.system(size: 12, weight: .regular).monospacedDigit())
                .foregroundStyle(palette.fgFaint)
        }
    }
}
