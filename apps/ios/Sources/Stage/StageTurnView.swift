import SwiftUI
import UIKit

let liveStepAutoCollapseThreshold = 5
let liveStepVisibleTailCount = 3

func orbitDisclosureTransition(reduceMotion: Bool) -> AnyTransition {
    .orbitDisclosure(reduceMotion: reduceMotion)
}

final class StageTurnRenderCacheEvictor {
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

enum ThinkingRenderCache {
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

    static func contentSizeCategory(for dynamicTypeSize: DynamicTypeSize) -> UIContentSizeCategory {
        switch dynamicTypeSize {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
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
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory(for: dynamicTypeSize))
        let scaledFont = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            maximumPointSize: 22,
            compatibleWith: traits
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = OrbitTypography.metaLineSpacing
        let built = NSAttributedString(
            string: cleanBody,
            attributes: [
                .font: scaledFont,
                .foregroundColor: foregroundColor,
                .paragraphStyle: paragraph
            ]
        )
        attributedStrings.setObject(built, forKey: key, cost: max(64, built.length * 2))
        return built
    }
}

func orbitCollapseWhitespace(_ text: String) -> String {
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
func orbitPrefixLines(_ text: String, limit: Int) -> (lines: [String], totalCount: Int) {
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

func orbitExceedsLineLimit(_ text: String, maxLines: Int) -> Bool {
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

enum OrbitOverflowFadeEdge {
    case leading
    case trailing
}

/// Horizontal `ScrollView` with subtle edge overflow fade when content exceeds the viewport
/// and optional full-viewport `minWidth` so short diff line backgrounds span edge-to-edge.
/// Uses a native `UIScrollView` so `DrawerEdgePanBridge.Coordinator` arbitrates drawer swipes systemically.
struct OrbitHorizontalOverflowScrollView<Content: View>: View {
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

var orbitPromptStripOverflowFadeEdge: OrbitOverflowFadeEdge {
    if #available(iOS 17.0, *) {
        return .leading
    }
    return .trailing
}

extension View {
    @ViewBuilder
    func orbitDefaultTrailingScrollAnchor() -> some View {
        if #available(iOS 17.0, *) {
            self.defaultScrollAnchor(.trailing)
        } else {
            self
        }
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
        .onChange(of: expandAllWorkGroupsByDefault) { _, expandAll in
            if expandAll && foldedStepsUserExpanded == nil {
                foldedStepsUserExpanded = true
            }
        }
        .onChange(of: expandFirstStepByDefault) { _, expandFirstStep in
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
