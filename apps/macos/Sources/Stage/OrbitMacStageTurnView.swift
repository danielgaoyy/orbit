import AppKit
import Observation
import SwiftUI

// MARK: - Isolated Hover State & Single Shared Low-Frequency Relative Clock

/// Isolated hover observable so hovering a turn or prompt bubble updates ONLY its 22pt action
/// footer leaf view without ever re-evaluating turn markdown or syntax-highlighted code blocks.
@MainActor
@Observable
final class OrbitTurnHoverState {
    var isHovered: Bool = false
}

/// Single shared 30-second relative timestamp clock for the entire Stage, replacing `2×N`
/// per-turn `TimelineView` schedules. Automatically stops when no visible recent labels subscribe
/// OR whenever the app is hidden/minimized/occluded.
@MainActor
@Observable
final class OrbitStageRelativeClock {
    static let shared = OrbitStageRelativeClock()

    private(set) var nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1_000)

    @ObservationIgnored
    private var subscriberCount: Int = 0
    @ObservationIgnored
    private var tickTask: Task<Void, Never>?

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
                        try await Task.sleep(nanoseconds: 30_000_000_000)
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

private struct OrbitPromptClampMaskModifier: ViewModifier {
    let shouldClamp: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if shouldClamp {
            content
                .frame(maxHeight: OrbitMacStageLogic.promptPreviewMaxHeight, alignment: .topLeading)
                .clipped()
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0.0),
                            .init(color: .black, location: 0.78),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
        } else {
            content
        }
    }
}

// MARK: - Complete Native macOS Conversation Turn Card

struct OrbitMacStageTurnCardView: View, Equatable {
    let turn: FfiStageTurn
    var turnVersion: UInt64 = 0
    let cwd: String
    let density: OrbitPlatformDensity
    let isTurnActive: Bool
    let isLastTurn: Bool
    let isHighlighted: Bool
    let canForkWorktree: Bool
    let highlightQuery: String
    let router: OrbitMacStageActionRouter
    var agentId: String = ""
    var stepDisplayMode: OrbitMacWindowPreferences.StepDisplayMode = .expandActive
    var isPersonalAgent: Bool = false
    var hasParentAgent: Bool = false
    var hasPlanSteps: Bool = false
    var isWaitingOnlyOnBackgroundTasks: Bool = false
    var foregroundPhase: FfiForegroundTurnPhase? = nil
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    var onAskSideQuestion: ((String) -> Void)? = nil
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil

    @State private var hoverState = OrbitTurnHoverState()

    static func == (lhs: OrbitMacStageTurnCardView, rhs: OrbitMacStageTurnCardView) -> Bool {
        guard lhs.router === rhs.router
            && lhs.isTurnActive == rhs.isTurnActive
            && lhs.isLastTurn == rhs.isLastTurn
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.canForkWorktree == rhs.canForkWorktree
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.agentId == rhs.agentId
            && lhs.stepDisplayMode == rhs.stepDisplayMode
            && lhs.isPersonalAgent == rhs.isPersonalAgent
            && lhs.hasParentAgent == rhs.hasParentAgent
            && lhs.hasPlanSteps == rhs.hasPlanSteps
            && lhs.isWaitingOnlyOnBackgroundTasks == rhs.isWaitingOnlyOnBackgroundTasks
            && lhs.foregroundPhase == rhs.foregroundPhase
            && lhs.liveSubagents == rhs.liveSubagents
            && lhs.subagentEntries == rhs.subagentEntries else {
            return false
        }
        // O(1) turn equality via monotonic per-turn version tracked by OrbitStageStore;
        // falls back to full structural equality for standalone callers/tests with turnVersion == 0.
        if lhs.turnVersion > 0 && rhs.turnVersion > 0 {
            return lhs.turnVersion == rhs.turnVersion && lhs.turn.key == rhs.turn.key
        }
        return lhs.turn == rhs.turn
    }

    var body: some View {
        let rawSegments = OrbitMacStageLogic.resolvedSegments(for: turn)
        let segments = OrbitSubagentTreeLogic.filterPlanNoticeSegments(
            rawSegments,
            hasPlanSteps: hasPlanSteps
        ) { seg in
            if case let .notice(_, item) = seg,
               case let .notice(_, _, message, retry, _) = item,
               retry == nil {
                return message
            }
            return nil
        }
        let isCompactionOnly = OrbitMacStageLogic.isCompactionMarkerTurn(turn)
        let workFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: turn,
            segments: segments,
            isTurnActive: isTurnActive
        )
        let footer = OrbitMacStageLogic.resolveTurnFooter(
            turn: turn,
            isTurnActive: isTurnActive,
            canFork: router.onRequestFork != nil
        )
        let needsTrailingActivity: Bool = {
            guard isTurnActive, !isWaitingOnlyOnBackgroundTasks else { return false }
            guard let last = segments.last else { return true }
            switch last {
            case let .assistantMessage(_, item):
                if case let .assistantMessage(_, _, _, streaming, _, _) = item {
                    return !streaming
                }
                return true
            case let .stepGroup(_, _, _, _, _, _, _, _, hasFollowing, hasRunning, _, _):
                return hasFollowing || !hasRunning
            case .notice, .wakeup, .compaction, .agentMessage:
                return true
            }
        }()

        Group {
            if isCompactionOnly {
                OrbitMacCompactionMilestoneRow(
                    label: turn.compactions.first?.label ?? OrbitL10n.tr("Context compacted"),
                    isCompacting: isTurnActive && turn.compactions.isEmpty
                )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if let promptItem = turn.userPrompt {
                        let pres = OrbitMacStageLogic.extractPromptPresentation(from: promptItem)
                        if !pres.isEmpty {
                            let badgeCount: Int = {
                                if case let .userPrompt(_, _, _, _, _, badges, _, _, _) = promptItem {
                                    return badges.count
                                }
                                return 0
                            }()
                            let isDelegated = OrbitSubagentTreeLogic.shouldRenderUserPromptAsDelegatedDirective(
                                isProviderSubagent: false,
                                turnIndex: Int(turn.turnIndex),
                                hasParentAgent: hasParentAgent,
                                badgeCount: badgeCount
                            )
                            OrbitMacUserPromptBubble(
                                item: promptItem,
                                presentation: pres,
                                cwd: cwd,
                                density: density,
                                highlightQuery: highlightQuery,
                                allowRewind: router.onRequestRewind != nil && !isDelegated,
                                router: router
                            )
                            .equatable()
                        }
                    } else if let openingAgentMessage = turn.agentMessage {
                        openingAgentMessageView(openingAgentMessage)
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        if workFold.shouldWrap, let trailingSeg = workFold.trailingSegment {
                            OrbitMacTurnWorkedDisclosure(
                                fold: workFold,
                                cwd: cwd,
                                density: density,
                                highlightQuery: highlightQuery,
                                router: router,
                                agentId: agentId,
                                turnIndex: Int(turn.turnIndex),
                                anchorSeq: Int64(turn.anchorSeq),
                                stepDisplayMode: stepDisplayMode,
                                liveSubagents: liveSubagents,
                                subagentEntries: subagentEntries,
                                onAskSideQuestion: onAskSideQuestion
                            )
                            segmentView(trailingSeg, isLastSegment: true, needsTrailingActivity: needsTrailingActivity)
                        } else {
                            let keyedSegments = segments.enumerated().map { idx, seg in
                                (id: segmentKey(seg, fallbackIndex: idx), isLast: idx == segments.count - 1, segment: seg)
                            }
                            ForEach(keyedSegments, id: \.id) { entry in
                                segmentView(
                                    entry.segment,
                                    isLastSegment: entry.isLast,
                                    needsTrailingActivity: needsTrailingActivity
                                )
                            }
                        }

                        if needsTrailingActivity {
                            trailingActivityRow
                        }

                        if !isTurnActive && !turn.turnDiffs.isEmpty {
                            OrbitMacTurnChangesBar(
                                diffs: turn.turnDiffs,
                                cwd: cwd,
                                router: router
                            )
                        }
                    }
                    .padding(.horizontal, 4)

                    if let footer {
                        OrbitMacTurnFooterView(
                            footer: footer,
                            isLastTurn: isLastTurn,
                            hoverState: hoverState,
                            canForkWorktree: canForkWorktree,
                            router: router
                        )
                        .padding(.horizontal, 4)
                    }
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHighlighted ? Color.accentColor.opacity(0.08) : Color.clear)
                .padding(.horizontal, -8)
                .padding(.vertical, -6)
        )
        .onHover { hovering in
            if hoverState.isHovered != hovering {
                hoverState.isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func openingAgentMessageView(_ item: FfiTimelineItem) -> some View {
        if case let .agentMessage(
            _, _, kind,
            sourceAgentId, sourceHostId, sourceTitle, event,
            displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent,
            text, permissionContext, deliveryStatus,
            _, _, _, _, _,
            visibility, cleanText, blocks, timestampMs
        ) = item {
            let resolvedTitle = displaySourceTitle ?? sourceTitle
            let resolvedAgentId = displaySourceAgentId ?? sourceAgentId
            let resolvedHostId = displaySourceHostId ?? sourceHostId
            let resolvedEvent = displayEvent ?? event

            switch visibility {
            case .hidden:
                EmptyView()
            case .directPromptBubble:
                let pres = OrbitMacStageLogic.extractPromptPresentation(from: item)
                if !pres.isEmpty {
                    OrbitMacUserPromptBubble(
                        item: item,
                        presentation: pres,
                        cwd: cwd,
                        density: density,
                        highlightQuery: highlightQuery,
                        allowRewind: false,
                        router: router
                    )
                    .equatable()
                }
            case .inlineCard:
                if kind == .finishNotification {
                    OrbitMacPersonalAgentFinishReportCard(
                        sourceTitle: resolvedTitle,
                        sourceAgentId: resolvedAgentId,
                        sourceHostId: resolvedHostId,
                        event: resolvedEvent,
                        text: cleanText ?? text,
                        blocks: blocks,
                        timestampMs: timestampMs,
                        permissionContext: permissionContext,
                        density: density,
                        highlightQuery: highlightQuery,
                        subagentEntries: subagentEntries,
                        router: router,
                        onResolvePermissionCheckpoint: onResolvePermissionCheckpoint
                    )
                } else {
                    OrbitMacInlineAgentMessageCard(
                        sourceTitle: resolvedTitle,
                        sourceAgentId: resolvedAgentId,
                        sourceHostId: resolvedHostId,
                        text: cleanText ?? text,
                        blocks: blocks,
                        density: density,
                        highlightQuery: highlightQuery,
                        subagentEntries: subagentEntries,
                        router: router,
                        kind: kind,
                        event: resolvedEvent,
                        permissionContext: permissionContext,
                        deliveryStatus: deliveryStatus,
                        onResolvePermissionCheckpoint: onResolvePermissionCheckpoint
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func segmentView(
        _ segment: FfiTurnLiveSegment,
        isLastSegment: Bool,
        needsTrailingActivity: Bool
    ) -> some View {
        switch segment {
        case let .assistantMessage(_, item):
            if case let .assistantMessage(_, _, text, streaming, blocks, _) = item {
                let isActivelyStreamingTail = streaming && isTurnActive && isLastSegment
                VStack(alignment: .leading, spacing: 8) {
                    OrbitMacStageMarkdownView(
                        blocks: blocks,
                        fallbackText: text,
                        density: density,
                        highlightQuery: highlightQuery,
                        isStreaming: isActivelyStreamingTail,
                        subagentEntries: subagentEntries,
                        router: router
                    )
                    .equatable()

                    if isActivelyStreamingTail {
                        OrbitMacStreamingSilenceRow(textLength: text.utf16.count)
                    }
                }
            }

        case let .stepGroup(_, _, items, summary, thoughtDurationMs, _, startedAtMs, _, hasFollowingContent, hasRunningStep, workOrdinal, foldHint):
            let hasFailures = summary.counts.unrecoveredFailureCount > 0
            let isWorkActive = isTurnActive
                && !hasFollowingContent
                && (hasRunningStep || (isLastSegment && !hasFailures))
            let isTrailingLatest = isLastTurn && isLastSegment && !hasFollowingContent && !needsTrailingActivity
            OrbitMacStepGroupDisclosure(
                items: items,
                summary: summary,
                isWorkActive: isWorkActive,
                isTrailingLatest: isTrailingLatest,
                thoughtDurationMs: thoughtDurationMs,
                autoOpenForError: !isWorkActive && !hasFollowingContent && hasFailures,
                liveStartedAtMs: startedAtMs ?? turn.startedAtMs,
                foldHint: foldHint,
                cwd: cwd,
                density: density,
                highlightQuery: highlightQuery,
                router: router,
                agentId: agentId,
                turnIndex: Int(turn.turnIndex),
                workOrdinal: Int(workOrdinal),
                anchorSeq: Int64(turn.anchorSeq),
                stepDisplayMode: stepDisplayMode,
                liveSubagents: liveSubagents,
                subagentEntries: subagentEntries,
                onAskSideQuestion: onAskSideQuestion
            )
            .equatable()

        case let .compaction(_, label):
            OrbitMacCompactionMilestoneRow(label: label)

        case let .wakeup(_, label):
            OrbitMacWakeupRow(label: label)

        case let .notice(_, item):
            if case let .notice(_, level, message, retry, timestampMs) = item {
                OrbitMacNoticeRow(
                    level: level,
                    message: message,
                    retry: retry,
                    timestampMs: timestampMs,
                    isTurnActive: isTurnActive
                )
            }

        case let .agentMessage(_, item):
            openingAgentMessageView(item)
        }
    }

    private var trailingActivityRow: some View {
        let startedAtMs = turn.trailingActivityStartedAtMs ?? turn.startedAtMs ?? turn.latestActivityMs
        let label = foregroundPhase == .compacting
            ? OrbitL10n.tr("Compacting context…")
            : OrbitL10n.tr("Thinking…")
        return HStack(spacing: 7) {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.78)
                .frame(width: 12, height: 12)
            Text(label)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            if let startedAtMs {
                OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
            }
        }
        .padding(.vertical, 3)
    }

    private func segmentKey(_ seg: FfiTurnLiveSegment, fallbackIndex: Int) -> String {
        switch seg {
        case let .stepGroup(key, _, _, _, _, _, _, _, _, _, _, _),
             let .assistantMessage(key, _),
             let .agentMessage(key, _),
             let .notice(key, _),
             let .compaction(key, _),
             let .wakeup(key, _):
            return key.isEmpty ? "\(turn.key):seg:\(fallbackIndex)" : key
        }
    }
}

// MARK: - Native Right-Aligned User Prompt Bubble

struct OrbitMacUserPromptBubble: View, Equatable {
    let item: FfiTimelineItem
    let presentation: OrbitStagePromptPresentation
    let cwd: String
    let density: OrbitPlatformDensity
    let highlightQuery: String
    let allowRewind: Bool
    let router: OrbitMacStageActionRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false
    @State private var hoverState = OrbitTurnHoverState()

    static func == (lhs: OrbitMacUserPromptBubble, rhs: OrbitMacUserPromptBubble) -> Bool {
        lhs.router === rhs.router
            && lhs.allowRewind == rhs.allowRewind
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.cwd == rhs.cwd
            && lhs.density == rhs.density
            && lhs.presentation == rhs.presentation
            && lhs.item == rhs.item
    }

    private var promptSeq: UInt64? {
        if case let .userPrompt(seq, _, _, _, _, _, _, _, _) = item, seq > 0 {
            return seq
        }
        return nil
    }

    private var precomputedBlocks: [FfiRichBlock] {
        switch item {
        case let .userPrompt(_, _, _, _, _, _, _, blocks, _): return blocks
        case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, blocks, _): return blocks
        default: return []
        }
    }

    private var rawPromptContainsWireScaffolding: Bool {
        switch item {
        case let .userPrompt(_, _, text, displayText, _, _, _, _, _):
            let source = displayText.isEmpty ? text : displayText
            return source.contains("<ATTACHED_CONTEXT>") || source.contains("<USER_REQUEST>")
        case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _):
            let source = cleanText ?? text
            return source.contains("<ATTACHED_CONTEXT>") || source.contains("<USER_REQUEST>")
        default:
            return false
        }
    }

    private var hasTextBubbleContent: Bool {
        !presentation.cleanText.isEmpty
            || presentation.slashDirective != nil
            || !presentation.attachmentBadges.isEmpty
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            if let sourceTitle = presentation.sourceTitle {
                sourceProvenanceRow(sourceTitle: sourceTitle)
            }

            if !presentation.imageBadges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(presentation.imageBadges.indices, id: \.self) { idx in
                        OrbitMacPromptImageThumb(
                            badge: presentation.imageBadges[idx],
                            router: router
                        )
                    }
                }
                .frame(maxWidth: density.stageMaxReadingWidth * 0.80, alignment: .trailing)
            }

            if !presentation.videoBadges.isEmpty {
                HStack(spacing: 6) {
                    ForEach(presentation.videoBadges.indices, id: \.self) { idx in
                        promptBadgeChip(presentation.videoBadges[idx])
                    }
                }
                .frame(maxWidth: density.stageMaxReadingWidth * 0.80, alignment: .trailing)
            }

            if hasTextBubbleContent {
                bubbleBody
            }

            OrbitMacPromptHoverToolbar(
                presentation: presentation,
                promptSeq: allowRewind ? promptSeq : nil,
                hoverState: hoverState,
                router: router
            )
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .onHover { hovering in
            if hoverState.isHovered != hovering {
                hoverState.isHovered = hovering
            }
        }
    }

    @ViewBuilder
    private func sourceProvenanceRow(sourceTitle: String) -> some View {
        HStack(spacing: 5) {
            if let onSelectSourceSession = router.onSelectSourceSession,
               let hostId = presentation.sourceHostId,
               let agentId = presentation.sourceAgentId {
                Button {
                    onSelectSourceSession(hostId, agentId)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 10, weight: .medium))
                        Text(OrbitL10n.fmt("From %@", sourceTitle))
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9.5, weight: .medium))
                    }
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                .buttonStyle(.plain)
            } else {
                Text(OrbitL10n.fmt("From %@", sourceTitle))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }

            if let delivery = presentation.deliveryStatus, delivery == .queued || delivery == .dropped {
                Text(delivery == .dropped ? OrbitL10n.tr("Dropped") : OrbitL10n.tr("Queued"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(
                        delivery == .dropped ? Color(nsColor: .systemRed) : Color(nsColor: .systemOrange)
                    )
            }
        }
        .padding(.trailing, 8)
    }

    private var bubbleBody: some View {
        let shouldClamp = presentation.shouldAllowCollapse && !isExpanded
        return VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 7) {
                if !presentation.attachmentBadges.isEmpty {
                    OrbitMacPromptBadgeWrapRow(
                        badges: presentation.attachmentBadges,
                        badgeView: { promptBadgeChip($0) }
                    )
                }

                if let slash = presentation.slashDirective {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(slash)
                            .font(.system(size: max(12, density.readingFontSize - 1.5), weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        if !presentation.cleanText.isEmpty {
                            Text(
                                OrbitMacStageMarkdownView.highlightedPlainAttributedString(
                                    presentation.cleanText,
                                    fontSize: density.readingFontSize,
                                    highlightQuery: highlightQuery
                                )
                            )
                            .lineSpacing(4)
                            .foregroundStyle(Color(nsColor: .labelColor))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        }
                    }
                } else if !presentation.cleanText.isEmpty {
                    if !precomputedBlocks.isEmpty
                        && !rawPromptContainsWireScaffolding
                        && !presentation.cleanText.hasPrefix("<") {
                        OrbitMacStageMarkdownView(
                            blocks: precomputedBlocks,
                            fallbackText: presentation.cleanText,
                            density: density,
                            highlightQuery: highlightQuery,
                            router: router
                        )
                        .equatable()
                    } else {
                        Text(
                            OrbitMacStageMarkdownView.highlightedPlainAttributedString(
                                presentation.cleanText,
                                fontSize: density.readingFontSize,
                                highlightQuery: highlightQuery
                            )
                        )
                        .lineSpacing(4)
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                    }
                }
            }
            .modifier(OrbitPromptClampMaskModifier(shouldClamp: shouldClamp))

            if presentation.shouldAllowCollapse {
                Button(isExpanded ? OrbitL10n.tr("Show less") : OrbitL10n.tr("Show more")) {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        isExpanded.toggle()
                    }
                }
                .buttonStyle(.link)
                .font(.system(size: 11.5, weight: .medium))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: density.stageMaxReadingWidth * 0.80, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder
    private func promptBadgeChip(_ badge: FfiPromptBadge) -> some View {
        let kind = OrbitStagePromptBadgeKind(rawKind: badge.kind)
        let target = badge.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (badge.path ?? badge.label)
            : badge.label
        let isClickableFile = (kind == .file || kind == .quote) && !target.isEmpty
        let isClickableMedia = (kind == .pdf || kind == .audio || kind == .video) && !target.isEmpty

        let chipLabel = HStack(spacing: 5) {
            Image(systemName: OrbitMacStageLogic.sfSymbol(for: kind))
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            Text(badge.label)
                .font(.system(size: 12, weight: .medium, design: (kind == .file || kind == .folder) ? .monospaced : .default))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
        )

        if isClickableMedia {
            Button {
                router.onOpenMedia(target, badge.label, kind.rawValue)
            } label: {
                chipLabel
            }
            .buttonStyle(.plain)
        } else if isClickableFile {
            Button {
                router.onOpenFile(target)
            } label: {
                chipLabel
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.fmt("Open %@", badge.label))
        } else {
            chipLabel
        }
    }
}

/// Isolated hover toolbar for `OrbitMacUserPromptBubble` so pointer hover never re-evaluates
/// prompt markdown or bubble layout.
private struct OrbitMacPromptHoverToolbar: View {
    let presentation: OrbitStagePromptPresentation
    let promptSeq: UInt64?
    @Bindable var hoverState: OrbitTurnHoverState
    let router: OrbitMacStageActionRouter

    @State private var isRewindHovered: Bool = false

    var body: some View {
        let isHovered = hoverState.isHovered
        HStack(spacing: 6) {
            if let ts = presentation.timestampMs, ts > 0 {
                OrbitMacRelativeTimestampLabel(timestampMs: ts, isVisible: isHovered)
            }
            if !presentation.copyPayload.isEmpty {
                OrbitMacStageCopyButton(text: presentation.copyPayload)
            }
            if let onRequestRewind = router.onRequestRewind, let seq = promptSeq {
                Button {
                    onRequestRewind(seq, presentation.cleanText)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(
                            isRewindHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                        )
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isRewindHovered = hovering
                }
                .help(OrbitL10n.tr("Undo to this turn"))
            }
        }
        .padding(.trailing, 8)
        .frame(height: 20)
        .opacity(isHovered ? 1 : 0)
        .animation(.easeOut(duration: 0.14), value: isHovered)
    }
}

private struct OrbitMacPromptBadgeWrapRow<BadgeView: View>: View {
    let badges: [FfiPromptBadge]
    @ViewBuilder let badgeView: (FfiPromptBadge) -> BadgeView

    var body: some View {
        // Horizontal flow inside a compact scrollable strip when many files are attached.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(badges.indices, id: \.self) { idx in
                    badgeView(badges[idx])
                }
            }
        }
    }
}

private struct OrbitMacPromptImageThumb: View {
    let badge: FfiPromptBadge
    let router: OrbitMacStageActionRouter

    @State private var loadedImage: NSImage?

    private var targetPath: String {
        badge.path?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? (badge.path ?? badge.label)
            : badge.label
    }

    var body: some View {
        Button {
            router.onOpenMedia(targetPath, badge.label, "image")
        } label: {
            Group {
                if let loadedImage {
                    Image(nsImage: loadedImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    placeholderThumb
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.fmt("Preview %@", badge.label))
        .task(id: targetPath) {
            let resolvedURL: URL?
            if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(targetPath) {
                resolvedURL = direct
            } else if let onResolveMediaURL = router.onResolveMediaURL {
                resolvedURL = await onResolveMediaURL(targetPath)
            } else {
                resolvedURL = nil
            }
            guard !Task.isCancelled, let resolvedURL else {
                loadedImage = nil
                return
            }
            let previewURL = OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 192, quality: 80) ?? resolvedURL
            if let cached = OrbitStageImageCache.shared.cachedImage(for: previewURL, maxPixelDimension: 168) {
                loadedImage = cached
                return
            }
            let img = await OrbitStageImageCache.shared.loadImage(url: previewURL, maxPixelDimension: 168)
            if !Task.isCancelled {
                loadedImage = img
            }
        }
    }

    private var placeholderThumb: some View {
        ZStack {
            Color(nsColor: .quaternarySystemFill)
            Image(systemName: "photo")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        }
    }
}

// MARK: - Native Turn Changes Bar (Links Directly to Diff Review)

struct OrbitMacTurnChangesBar: View {
    let diffs: [FfiTurnFileDiffSummary]
    let cwd: String
    let router: OrbitMacStageActionRouter

    @State private var isHovered: Bool = false

    var body: some View {
        let totalAdd = diffs.reduce(UInt32(0)) { $0 + $1.additions }
        let totalDel = diffs.reduce(UInt32(0)) { $0 + $1.deletions }
        let primaryPath = diffs.first?.path ?? ""
        let titleText: String = {
            if diffs.count == 1, !primaryPath.isEmpty {
                let rel = OrbitMacStageLogic.stripWorkspacePrefix(primaryPath, cwd: cwd)
                return OrbitL10n.fmt("Edited %@", rel)
            }
            return diffs.count == 1
                ? OrbitL10n.tr("1 file changed")
                : OrbitL10n.fmt("%d files changed", diffs.count)
        }()

        Button {
            router.onOpenDiff(primaryPath)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))

                Text(titleText)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                    .truncationMode(.middle)

                if totalAdd > 0 || totalDel > 0 {
                    HStack(spacing: 4) {
                        if totalAdd > 0 {
                            Text("+\(totalAdd)")
                                .foregroundStyle(Color(nsColor: .systemGreen))
                        }
                        if totalDel > 0 {
                            Text("-\(totalDel)")
                                .foregroundStyle(Color(nsColor: .systemRed))
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
                }

                HStack(spacing: 2) {
                    Text(OrbitL10n.tr("Review"))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isHovered
                            ? Color(nsColor: .quaternarySystemFill)
                            : Color(nsColor: .controlBackgroundColor)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

// MARK: - Completed Turn Footer (Copy · Fork · Relative Timestamp)

struct OrbitMacTurnFooterView: View {
    let footer: OrbitStageTurnFooterModel
    let isLastTurn: Bool
    @Bindable var hoverState: OrbitTurnHoverState
    let canForkWorktree: Bool
    let router: OrbitMacStageActionRouter

    @State private var isForkHovered: Bool = false

    private var visible: Bool {
        isLastTurn || hoverState.isHovered
    }

    var body: some View {
        HStack(spacing: 6) {
            if let replyText = footer.replyText {
                OrbitMacStageCopyButton(text: replyText)
            }

            if footer.showFork, let onRequestFork = router.onRequestFork {
                let targetSeq: UInt64? = isLastTurn ? nil : footer.forkUpToSeq
                if canForkWorktree {
                    Menu {
                        Button {
                            onRequestFork(targetSeq, false)
                        } label: {
                            Label(OrbitL10n.tr("Fork here"), systemImage: "arrow.triangle.branch")
                        }
                        Button {
                            onRequestFork(targetSeq, true)
                        } label: {
                            Label(OrbitL10n.tr("Fork in new worktree"), systemImage: "point.3.connected.trianglepath.dotted")
                        }
                    } label: {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                isForkHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                            )
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .onHover { hovering in
                        isForkHovered = hovering
                    }
                    .help(OrbitL10n.tr("Fork conversation from here"))
                } else {
                    Button {
                        onRequestFork(targetSeq, false)
                    } label: {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                isForkHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                            )
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        isForkHovered = hovering
                    }
                    .help(OrbitL10n.tr("Fork conversation from here"))
                }
            }

            if let completedAtMs = footer.completedAtMs, completedAtMs > 0 {
                OrbitMacRelativeTimestampLabel(timestampMs: completedAtMs, isVisible: visible)
            }
        }
        .frame(height: 22)
        .opacity(visible ? 1 : 0)
        .animation(.easeOut(duration: 0.14), value: visible)
    }
}

struct OrbitMacRelativeTimestampLabel: View {
    let timestampMs: Int64
    var isVisible: Bool = true

    @State private var fullTooltip: String = ""
    @State private var subscribed: Bool = false

    private static let maxLiveAgeMs: Int64 = 14 * 86_400_000

    init(timestampMs: Int64, isVisible: Bool = true) {
        self.timestampMs = timestampMs
        self.isVisible = isVisible
    }

    var body: some View {
        let wallNow = Int64(Date().timeIntervalSince1970 * 1_000)
        let shouldTrackLiveClock = isVisible && abs(wallNow - timestampMs) < Self.maxLiveAgeMs
        // Always read `shared.nowMs` while tracking (registering @Observable dependency) while taking
        // `max(shared.nowMs, wallNow)` so the first frame after idle never flashes stale `"just now"`.
        let nowMs = shouldTrackLiveClock
            ? max(OrbitStageRelativeClock.shared.nowMs, wallNow)
            : wallNow

        Text(OrbitMacStageLogic.formatRelativeTime(timestampMs: timestampMs, nowMs: nowMs))
            .font(.system(size: 11).monospacedDigit())
            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            .help(fullTooltip)
            .onAppear {
                refreshTooltipIfVisible()
                updateSubscription(shouldSubscribe: shouldTrackLiveClock)
            }
            .onChange(of: isVisible) { _, _ in
                refreshTooltipIfVisible()
            }
            .onChange(of: shouldTrackLiveClock) { _, next in
                updateSubscription(shouldSubscribe: next)
            }
            .onChange(of: timestampMs) { _, nextTs in
                if isVisible {
                    fullTooltip = OrbitMacStageLogic.formatFullTimestamp(timestampMs: nextTs)
                } else {
                    fullTooltip = ""
                }
            }
            .onDisappear {
                updateSubscription(shouldSubscribe: false)
            }
    }

    private func refreshTooltipIfVisible() {
        guard isVisible, fullTooltip.isEmpty else { return }
        fullTooltip = OrbitMacStageLogic.formatFullTimestamp(timestampMs: timestampMs)
    }

    private func updateSubscription(shouldSubscribe: Bool) {
        guard subscribed != shouldSubscribe else { return }
        subscribed = shouldSubscribe
        if shouldSubscribe {
            OrbitStageRelativeClock.shared.retainSubscriber()
        } else {
            OrbitStageRelativeClock.shared.releaseSubscriber()
        }
    }
}

// MARK: - 10s Streaming Silence Indicator (Active Assistant Stream)

/// Reference timestamp tracker avoiding 30Hz `@State` mutations & `Task` cancel/recreate storms.
@MainActor
private final class OrbitStreamingGrowthTracker {
    var lastTextLength: Int = -1
    var lastGrowthAt: Date = Date()

    func record(length: Int) -> Bool {
        guard length != lastTextLength else { return false }
        lastTextLength = length
        lastGrowthAt = Date()
        return true
    }
}

/// Shows a calm hairline indicator when an actively streaming assistant message produces no new
/// characters for >= 10 seconds, without interrupting markdown rendering, scroll position, or
/// cancelling/spawning Tasks at 30Hz.
private struct OrbitMacStreamingSilenceRow: View {
    let textLength: Int

    @State private var tracker = OrbitStreamingGrowthTracker()
    @State private var isSilent: Bool = false
    @State private var silentSinceMs: Int64 = 0

    var body: some View {
        let grew = tracker.record(length: textLength)
        let isVisible = OrbitMacAppVisibilityState.shared.isVisible

        Group {
            if isSilent && !grew {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                        .frame(width: 11, height: 11)
                    Text(OrbitL10n.tr("Waiting for response…"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    OrbitMacLiveElapsedLabel(startedAtMs: silentSinceMs)
                }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
        .task(id: isVisible) {
            guard isVisible else { return }
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(tracker.lastGrowthAt)
                if elapsed >= 10.0 {
                    let ts = Int64(tracker.lastGrowthAt.timeIntervalSince1970 * 1_000)
                    if !isSilent || silentSinceMs != ts {
                        silentSinceMs = ts
                        isSilent = true
                    }
                    do {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    } catch {
                        return
                    }
                } else {
                    if isSilent {
                        isSilent = false
                    }
                    let waitSec = max(1.0, 10.0 - elapsed)
                    let nanos = UInt64(waitSec * 1_000_000_000)
                    do {
                        try await Task.sleep(nanoseconds: nanos)
                    } catch {
                        return
                    }
                }
            }
        }
    }
}

// MARK: - Stage Activity Wave & Forked-From Provenance Banner

/// Overview-aware Stage Activity Wave supporting warning amber subagent approval alerts and
/// deep-linking straight to `model.primarySection` inside the Stage Overview panel.
struct OrbitMacStageOverviewActivityWaveView: View {
    let model: OrbitStageOverviewActivityWave
    let onOpenOverview: (OrbitOverviewSectionID) -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        let isAlert = model.hasApprovalAlert
        let borderColor: Color = isAlert
            ? Color(nsColor: .systemOrange).opacity(isHovered ? 0.65 : 0.45)
            : Color(nsColor: .separatorColor).opacity(0.5)
        let fillColor: Color = isAlert
            ? Color(nsColor: .systemOrange).opacity(isHovered ? 0.14 : 0.09)
            : (isHovered
                ? Color(nsColor: .quaternarySystemFill)
                : Color(nsColor: .controlBackgroundColor).opacity(0.6))

        Button {
            onOpenOverview(model.primarySection)
        } label: {
            HStack(spacing: 8) {
                if isAlert {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(nsColor: .systemOrange))
                } else if model.hasRunningWork {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "timer")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }

                Text(model.headline)
                    .font(.system(size: 12, weight: isAlert ? .semibold : .medium))
                    .foregroundStyle(
                        isAlert
                            ? Color(nsColor: .labelColor)
                            : (isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
                    )
                    .lineLimit(1)

                if let detail = model.detail, !detail.isEmpty {
                    Text("· \(detail)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(
                        isAlert ? Color(nsColor: .systemOrange) : Color(nsColor: .tertiaryLabelColor)
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fillColor))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(borderColor, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .padding(.horizontal, 4)
    }
}

struct OrbitMacStageActivityWaveView: View {
    let model: OrbitStageActivityWaveModel
    let onOpenOverview: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button {
            onOpenOverview()
        } label: {
            HStack(spacing: 8) {
                if model.hasRunningWork {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "timer")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
                Text(model.headline)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor)
                    )
                if let detail = model.detail {
                    Text("· \(detail)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isHovered
                            ? Color(nsColor: .quaternarySystemFill)
                            : Color(nsColor: .controlBackgroundColor).opacity(0.6)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .padding(.horizontal, 4)
    }
}

struct OrbitMacForkedFromBanner: View {
    let parentTitle: String
    let canJump: Bool
    let onJump: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            if canJump {
                Button {
                    onJump()
                } label: {
                    Text(OrbitL10n.fmt("Forked from %@", parentTitle))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                }
                .buttonStyle(.link)
            } else {
                Text(OrbitL10n.fmt("Forked from %@", parentTitle))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }
}

// MARK: - Native macOS Rewind Turn Confirmation Sheet

struct OrbitMacRewindConfirmSheet: View {
    let seq: UInt64
    let promptPreview: String
    let preview: FfiRewindPreview?
    let isLoadingPreview: Bool
    let isSubmitting: Bool
    let cwd: String
    let onCancel: () -> Void
    let onConfirm: (Bool) -> Void

    @State private var restoreFiles: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.uturn.backward.circle.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Undo to this turn?"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(OrbitL10n.tr("Conversation history after this turn will be removed and the prompt returned to the composer."))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
            }

            if !promptPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(promptPreview)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(3)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .quaternarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if isLoadingPreview {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(OrbitL10n.tr("Checking modified files…"))
                        .font(.system(size: 12))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                }
            } else if let preview, !preview.files.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(
                        OrbitL10n.fmt("Also restore %d modified file(s)", preview.files.count),
                        isOn: $restoreFiles
                    )
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5, weight: .medium))

                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(preview.files, id: \.path) { file in
                                HStack(spacing: 6) {
                                    Text(OrbitMacStageLogic.stripWorkspacePrefix(file.path, cwd: cwd))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                    if file.hasExternalConflict {
                                        Text(OrbitL10n.tr("Modified externally"))
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Color(nsColor: .systemOrange))
                                    }
                                    if file.additions > 0 || file.deletions > 0 {
                                        Text("+\(file.additions) -\(file.deletions)")
                                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                                    }
                                }
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 130)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                    )
                }
            }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isSubmitting)

                Button {
                    onConfirm((preview?.files.isEmpty ?? true) ? false : restoreFiles)
                } label: {
                    if isSubmitting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(OrbitL10n.tr("Undo Turn"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
