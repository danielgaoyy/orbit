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

// MARK: - Complete Native macOS Conversation Turn Card

struct OrbitMacStageTurnCardView: View, Equatable {
    /// Unfolded turns with more than 6 top-level segments switch Markdown tables to lightweight
    /// SwiftUI text cells (while keeping eager `VStack` layout so `OrbitStageLaneReserveLayout`
    /// and `NSScrollView` always compute exact document height and reach the true bottom).
    static let lightweightTableSegmentThreshold: Int = 6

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
    var isAwaitingStaleRefresh: Bool = false
    var lifecyclePhase: OrbitStageTurnLifecyclePhase = .settled
    var foregroundPhase: FfiForegroundTurnPhase? = nil
    var liveSubagents: [OrbitOverviewSubagentItem] = []
    var subagentEntries: [FfiSessionSubagentEntry] = []
    var onAskSideQuestion: ((String) -> Void)? = nil
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil

    @Environment(\.orbitPalette) private var palette
    @State private var hoverState = OrbitTurnHoverState()
    /// Remembers stable assistant message segment keys (`"msg-<item_id>"`) that streamed live
    /// in this mounted turn card so `isStreaming: true -> false` preserves the exact standalone
    /// tail block even when `orbit-store` allocates a new coalesced `seq` upon settlement.
    @State private var liveStreamedMessageKeys: Set<String> = []

    static func subagentEntriesEqual(
        _ lhs: [FfiSessionSubagentEntry],
        _ rhs: [FfiSessionSubagentEntry],
        requiresLiveStatus: Bool
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        if requiresLiveStatus {
            return lhs == rhs
        }
        for idx in lhs.indices {
            let a = lhs[idx]
            let b = rhs[idx]
            if a.id != b.id
                || a.role != b.role
                || a.childAgentId != b.childAgentId
                || a.providerSubagentId != b.providerSubagentId
                || a.hostId != b.hostId
                || a.parentHostId != b.parentHostId
                || a.parentAgentId != b.parentAgentId
                || a.depth != b.depth
                || a.avatarSlug != b.avatarSlug {
                return false
            }
        }
        return true
    }

    static func == (lhs: OrbitMacStageTurnCardView, rhs: OrbitMacStageTurnCardView) -> Bool {
        let requiresLiveSubagentStatus = !lhs.liveSubagents.isEmpty || !rhs.liveSubagents.isEmpty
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
            && lhs.isAwaitingStaleRefresh == rhs.isAwaitingStaleRefresh
            && lhs.lifecyclePhase == rhs.lifecyclePhase
            && lhs.foregroundPhase == rhs.foregroundPhase
            && lhs.liveSubagents == rhs.liveSubagents
            && Self.subagentEntriesEqual(
                lhs.subagentEntries,
                rhs.subagentEntries,
                requiresLiveStatus: requiresLiveSubagentStatus
            ) else {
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
        let _ = OrbitLocalizationState.shared.revision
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
        let effectiveLifecyclePhase: OrbitStageTurnLifecyclePhase = isTurnActive
            ? .foregroundRunning
            : (isLastTurn ? lifecyclePhase : .settled)
        let workFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
            turn: turn,
            segments: segments,
            isTurnActive: isTurnActive,
            lifecyclePhase: effectiveLifecyclePhase
        )
        let footer = OrbitMacStageLogic.resolveTurnFooter(
            turn: turn,
            isTurnActive: isTurnActive,
            isLastTurn: isLastTurn,
            canFork: router.onRequestFork != nil,
            lifecyclePhase: effectiveLifecyclePhase
        )
        let isTrailingSettledDelegation: Bool = {
            guard isTurnActive,
                  case let .stepGroup(_, _, items, _, _, _, _, _, hasFollowing, _, _, _)? = segments.last,
                  !hasFollowing,
                  let lastItem = items.last,
                  case let .toolCall(_, _, status, _, _, detail, stepDescriptor, _, _) = lastItem else {
                return false
            }
            let isSubagentTool: Bool = {
                if case .subagent = detail { return true }
                return stepDescriptor?.iconKind == .subagent
            }()
            guard isSubagentTool, status != .running else { return false }
            let hasLiveChild = liveSubagents.contains { $0.status == .running || $0.status == .awaitingPermission }
            return !hasLiveChild
        }()
        let needsTrailingActivity = OrbitMacStageLogic.resolveNeedsTrailingActivity(
            isTurnActive: isTurnActive,
            isWaitingOnlyOnBackgroundTasks: isWaitingOnlyOnBackgroundTasks,
            lastSegment: segments.last,
            isTrailingSettledDelegation: isTrailingSettledDelegation
        )

        Group {
            if isCompactionOnly {
                OrbitMacCompactionMilestoneRow(
                    label: turn.compactions.first?.label ?? OrbitL10n.tr("Context compacted"),
                    isCompacting: isTurnActive && turn.compactions.isEmpty
                )
            } else {
                VStack(alignment: .leading, spacing: 14) {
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

                    VStack(alignment: .leading, spacing: 14) {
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
                            .equatable()
                            segmentView(
                                trailingSeg,
                                segmentIndex: max(0, segments.count - 1),
                                allSegments: segments,
                                isLastSegment: true,
                                needsTrailingActivity: needsTrailingActivity
                            )
                        } else {
                            let keyedSegments = segments.enumerated().map { idx, seg in
                                (id: segmentKey(seg, fallbackIndex: idx), index: idx, isLast: idx == segments.count - 1, segment: seg)
                            }
                            ForEach(keyedSegments, id: \.id) { entry in
                                segmentView(
                                    entry.segment,
                                    segmentIndex: entry.index,
                                    allSegments: segments,
                                    isLastSegment: entry.isLast,
                                    needsTrailingActivity: needsTrailingActivity
                                )
                            }
                        }

                        if needsTrailingActivity {
                            trailingActivityRow
                        }

                        if effectiveLifecyclePhase == .settled && !isTurnActive && !turn.turnDiffs.isEmpty {
                            OrbitMacTurnChangesBar(
                                diffs: turn.turnDiffs,
                                cwd: cwd,
                                router: router
                            )
                            .equatable()
                        }
                    }
                    .padding(.horizontal, 8)

                    if let footer {
                        OrbitMacTurnFooterView(
                            footer: footer,
                            isLastTurn: isLastTurn,
                            hoverState: hoverState,
                            canForkWorktree: canForkWorktree,
                            router: router
                        )
                        .equatable()
                        .padding(.horizontal, 8)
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
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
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
                        liveSubagents: liveSubagents,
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
                        liveSubagents: liveSubagents,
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
        segmentIndex: Int,
        allSegments: [FfiTurnLiveSegment],
        isLastSegment: Bool,
        needsTrailingActivity: Bool
    ) -> some View {
        switch segment {
        case let .assistantMessage(segKey, item):
            if case let .assistantMessage(seq, _, text, streaming, blocks, _) = item {
                let isActivelyStreamingTail = streaming && isTurnActive && isLastSegment
                let keepTrailingStandalone = isActivelyStreamingTail || liveStreamedMessageKeys.contains(segKey)
                let markdownContentVersion: UInt64? = isActivelyStreamingTail
                    ? nil
                    : Self.settledMarkdownContentVersion(
                        turnKey: turn.key,
                        seq: seq,
                        text: text,
                        blockCount: blocks.count
                    )
                let preferLightweightTables = !isActivelyStreamingTail
                    && allSegments.count > Self.lightweightTableSegmentThreshold
                VStack(alignment: .leading, spacing: 8) {
                    OrbitMacStageMarkdownView(
                        blocks: blocks,
                        fallbackText: text,
                        density: density,
                        highlightQuery: highlightQuery,
                        isStreaming: isActivelyStreamingTail,
                        keepTrailingBlockStandalone: keepTrailingStandalone,
                        virtualized: false,
                        preferLightweightTables: preferLightweightTables,
                        contentVersion: markdownContentVersion,
                        liveSubagents: liveSubagents,
                        subagentEntries: subagentEntries,
                        router: router
                    )
                    .equatable()
                    .onChange(of: isActivelyStreamingTail, initial: true) { _, active in
                        if active && !liveStreamedMessageKeys.contains(segKey) {
                            liveStreamedMessageKeys.insert(segKey)
                        }
                    }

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
            let preserveExpandedForCompaction = OrbitMacStageLogic.shouldPreserveExpansionAcrossMidTurnCompaction(
                segments: allSegments,
                segmentIndex: segmentIndex,
                isTurnActive: isTurnActive,
                isLastTurn: isLastTurn
            )
            OrbitMacStepGroupDisclosure(
                items: items,
                summary: summary,
                isWorkActive: isWorkActive,
                isTrailingLatest: isTrailingLatest,
                preserveExpandedForCompaction: preserveExpandedForCompaction,
                isAwaitingStaleRefresh: isAwaitingStaleRefresh,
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
                    isTurnActive: isTurnActive,
                    highlightQuery: highlightQuery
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
            OrbitMacActivitySpinner(.inline)
            Text(label)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(palette.fgMuted)
            if let startedAtMs {
                OrbitMacLiveElapsedLabel(startedAtMs: startedAtMs)
            }
        }
        .padding(.vertical, 3)
    }

    /// Deterministic, collision-resistant content version for settled Stage Markdown messages so
    /// `OrbitStageMarkdownCache.cachedSegments` and `OrbitMacStageMarkdownView.==` hit in O(1)
    /// across re-renders and conversation switches without colliding across turns sharing a router.
    static func settledMarkdownContentVersion(
        turnKey: String,
        seq: UInt64,
        text: String,
        blockCount: Int
    ) -> UInt64 {
        OrbitMacStageMarkdownView.stableContentVersion(
            scopeKey: turnKey,
            seq: seq,
            text: text,
            blockCount: blockCount
        )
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
