import SwiftUI
import UIKit

// MARK: - 1-Screen Auto-Prefetch Threshold Helper (H-09 / H-10)

/// Computes the 1-screen lookahead prefetch threshold in flattened rows:
/// `min(max(visibleRowSpan, 6), 14)` with a safe fallback of `8` when span is unknown.
func computeOlderPrefetchThresholdRows(visibleRowSpan: Int) -> Int {
    guard visibleRowSpan > 0 else { return 8 }
    return min(max(visibleRowSpan, 6), 14)
}

func computeOlderPrefetchThresholdRows(firstVisibleIndex: Int, lastVisibleIndex: Int) -> Int {
    guard firstVisibleIndex >= 0, lastVisibleIndex >= firstVisibleIndex else {
        return 8
    }
    return computeOlderPrefetchThresholdRows(visibleRowSpan: lastVisibleIndex - firstVisibleIndex + 1)
}

// MARK: - Stage Fold & Wakeup Filtering Logic (H-12 / H-17 Parity)

enum OrbitStageFoldLogic {
    /// Filters empty wakeups, `Waiting for ...` noise, and both English & Chinese
    /// background-task resume labels (`Resumed from background task` / `已从后台任务恢复`).
    static func isHiddenWakeupLabel(_ label: String) -> Bool {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if OrbitAgentLogic.isHiddenWakeupLabel(trimmed) { return true }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("waiting for ") { return true }
        if lower == "resumed from background task" || lower.contains("resumed from background task") {
            return true
        }
        if trimmed == "已从后台任务恢复" || trimmed.contains("已从后台任务恢复") {
            return true
        }
        return false
    }

    /// Removes hidden wakeups and deduplicates consecutive identical wakeup labels.
    static func filterVisibleSegments(_ segments: [FfiTurnLiveSegment]) -> [FfiTurnLiveSegment] {
        var result: [FfiTurnLiveSegment] = []
        result.reserveCapacity(segments.count)
        for segment in segments {
            if case let .wakeup(_, label) = segment {
                let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                if isHiddenWakeupLabel(trimmed) {
                    continue
                }
                if case let .wakeup(_, prevLabel)? = result.last,
                   prevLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    .caseInsensitiveCompare(trimmed) == .orderedSame {
                    continue
                }
            }
            result.append(segment)
        }
        return result
    }

    static func isFailedOrDeniedItem(_ item: FfiTimelineItem) -> Bool {
        switch item {
        case let .toolCall(_, _, status, _, _, _, descriptor, _, _):
            let failed = descriptor?.isFailed ?? (status == .failed)
            let denied = descriptor?.isDenied ?? (status == .denied)
            return failed || denied
        case let .permissionRequest(_, _, _, _, _, _, resolvedDecision, _, _, _, _):
            guard let decision = resolvedDecision?.lowercased() else { return false }
            return decision.contains("deny") || decision.contains("reject") || decision.contains("decline")
        default:
            return false
        }
    }

    static func isSucceededRecoveryItem(_ item: FfiTimelineItem) -> Bool {
        switch item {
        case let .toolCall(_, _, status, _, _, _, descriptor, _, _):
            let failed = descriptor?.isFailed ?? (status == .failed)
            let denied = descriptor?.isDenied ?? (status == .denied)
            let running = descriptor?.isRunning ?? (status == .running)
            return !failed && !denied && !running && status == .completed
        case .assistantMessage:
            return true
        default:
            return false
        }
    }

    /// Returns the index where trailing unrecovered failures begin, or `nil` if all
    /// earlier failures were recovered by subsequent successful steps.
    static func findTrailingUnrecoveredFailureStart(
        items: [FfiTimelineItem],
        foldHint: FfiTurnFoldHint? = nil
    ) -> Int? {
        if let hintStart = foldHint?.trailingFailureStart {
            let idx = Int(hintStart)
            if idx >= 0 && idx < items.count {
                return idx
            }
        }
        var lastFailureStart: Int? = nil
        for idx in stride(from: items.count - 1, through: 0, by: -1) {
            let item = items[idx]
            if isFailedOrDeniedItem(item) {
                lastFailureStart = idx
            } else if isSucceededRecoveryItem(item) {
                break
            }
        }
        return lastFailureStart
    }

    static func countTrailingUnrecoveredFailures(
        items: [FfiTimelineItem],
        foldHint: FfiTurnFoldHint? = nil,
        summaryUnrecoveredCount: UInt32? = nil
    ) -> UInt32 {
        if let start = findTrailingUnrecoveredFailureStart(items: items, foldHint: foldHint) {
            var count: UInt32 = 0
            for idx in start..<items.count where isFailedOrDeniedItem(items[idx]) {
                count += 1
            }
            if count > 0 { return count }
        }
        if let summaryUnrecoveredCount, summaryUnrecoveredCount > 0 {
            // Only honor summary count if trailing items actually contain an unrecovered failure.
            if findTrailingUnrecoveredFailureStart(items: items, foldHint: nil) != nil {
                return summaryUnrecoveredCount
            }
        }
        return 0
    }

    static func isThoughtOnlyGroup(_ items: [FfiTimelineItem], actionSteps: UInt32) -> Bool {
        guard actionSteps == 0, !items.isEmpty else { return false }
        return items.allSatisfy { item in
            if case .assistantThinking = item { return true }
            return false
        }
    }

    /// True when a step group contains exactly one thinking item so tapping the
    /// disclosure directly expands/collapses its reasoning body in 1 tap (`H-17`).
    static func singleThoughtItem(in items: [FfiTimelineItem]) -> (text: String, headline: String)? {
        guard items.count == 1,
              case let .assistantThinking(_, _, text, headline, _) = items[0] else {
            return nil
        }
        return (text, headline)
    }

    static func resolveEffectiveWorkDurationMs(turn: FfiStageTurn) -> Int64? {
        if let eff = turn.effectiveWorkDurationMs, eff > 0 {
            return eff
        }
        if let work = turn.workDurationMs, work > 0 {
            return work
        }
        let combined = max(0, turn.workDurationMs ?? 0) + max(0, turn.thoughtDurationMs ?? 0)
        if combined > 0 {
            return combined
        }
        if let total = turn.turnDurationMs, total > 0 {
            return total
        }
        return nil
    }

    static func settledSummaryLabel(
        rawSummaryLabel: String,
        itemCount: Int,
        isThoughtOnly: Bool,
        thoughtDurationMs: Int64?,
        effectiveWorkDurationMs: Int64?,
        isWorkedOnlyFoldable: Bool
    ) -> String {
        if isThoughtOnly {
            if let dur = OrbitFormatters.formatDurationMs(thoughtDurationMs) {
                return OrbitL10n.fmt("Thought for %@", dur)
            }
            return OrbitL10n.tr("Thought")
        }
        let trimmed = rawSummaryLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if isWorkedOnlyFoldable, let dur = OrbitFormatters.formatDurationMs(effectiveWorkDurationMs) {
            return OrbitL10n.fmt("Worked for %@", dur)
        }
        if !trimmed.isEmpty {
            return trimmed
        }
        if let dur = OrbitFormatters.formatDurationMs(effectiveWorkDurationMs) {
            return OrbitL10n.fmt("Worked for %@", dur)
        }
        return itemCount == 1
            ? OrbitL10n.tr("Completed 1 step")
            : OrbitL10n.fmt("Completed %d steps", itemCount)
    }

    /// Mirrors HarmonyOS `OrbitStageRows.ets` & Android `StageRows.kt` (`H-17`):
    /// collapses multi-group pre-reply work segments into a single `Worked for X` disclosure
    /// once the turn has settled with a final reply.
    static func isTurnWorkedOnlyFoldableSettled(
        turn: FfiStageTurn,
        rawSegments: [FfiTurnLiveSegment],
        isTurnActive: Bool
    ) -> Bool {
        guard !isTurnActive else { return false }
        if let hint = turn.foldHint {
            return hint.isWorkedOnlyFoldable
        }
        let segs = filterVisibleSegments(rawSegments)
        guard segs.count >= 2 else { return false }
        guard case let .assistantMessage(_, lastItem) = segs.last,
              case let .assistantMessage(_, _, text, _, blocks, _) = lastItem,
              (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !blocks.isEmpty) else {
            return false
        }
        var totalActions: UInt32 = 0
        for idx in 0..<(segs.count - 1) {
            guard case let .stepGroup(_, _, _, summary, _, _, _, _, _, _, _, _) = segs[idx] else {
                return false
            }
            totalActions &+= summary.counts.actionSteps
        }
        return totalActions > 0
    }

    static func resolveCombinedWorkedSteps(
        for turn: FfiStageTurn,
        rawSegments: [FfiTurnLiveSegment]
    ) -> [FfiTimelineItem] {
        if !turn.foldedSteps.isEmpty {
            return turn.foldedSteps
        }
        guard rawSegments.count >= 2 else { return [] }
        var out: [FfiTimelineItem] = []
        for idx in 0..<(rawSegments.count - 1) {
            if case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _) = rawSegments[idx] {
                out.append(contentsOf: items)
            }
        }
        return out
    }

    static func resolveWorkedFinalReply(
        for turn: FfiStageTurn,
        rawSegments: [FfiTurnLiveSegment]
    ) -> FfiTimelineItem? {
        if let reply = turn.terminalReply {
            return reply
        }
        for seg in rawSegments.reversed() {
            if case let .assistantMessage(_, item) = seg {
                return item
            }
        }
        return nil
    }
}

// MARK: - Flattened Virtualized Stage Row Model (H-09)

enum StageDisplayRowSpacing: Equatable {
    case turnGap
    case sectionGap
    case blockGap
    case compactGap

    var topPadding: CGFloat {
        switch self {
        case .turnGap: return 22
        case .sectionGap: return OrbitSpacing.md
        case .blockGap: return 10
        case .compactGap: return OrbitSpacing.xs
        }
    }
}

enum StageDisplayRowKind: Equatable {
    case prompt(
        seq: UInt64,
        text: String,
        displayText: String,
        slashDirective: String?,
        badges: [FfiPromptBadge],
        inferredBadges: [FfiPromptBadge],
        blocks: [FfiRichBlock],
        timestampMs: Int64?
    )
    case stepGroup(
        groupId: String,
        items: [FfiTimelineItem],
        summary: FfiWorkSummaryResult,
        settledLabel: String,
        settledDurationMs: Int64?,
        unrecoveredFailureCount: UInt32,
        fallbackLiveLabel: String,
        fallbackLiveDetail: String?,
        startedAtMs: Int64?,
        latestActivityMs: Int64?,
        shouldFold: Bool,
        isLiveActive: Bool,
        showInlineDiffStat: Bool,
        isFirstStepBearingTurn: Bool,
        isFirstTurn: Bool,
        foldHint: FfiTurnFoldHint?
    )
    case thinking(
        item: FfiTimelineItem,
        isActivelyThinking: Bool
    )
    case tool(
        item: FfiTimelineItem,
        autoExpandOnAppear: Bool,
        autoExpandError: Bool
    )
    case markdownBlock(
        blocks: [FfiRichBlock],
        fallbackText: String,
        isStreaming: Bool,
        blockVersion: String
    )
    case diagram(
        kind: FfiDiagramKind,
        language: String,
        rawCode: String,
        lines: [FfiHighlightedLine],
        isStreaming: Bool
    )
    case agentMessage(
        item: FfiTimelineItem,
        isPersonalAgentReport: Bool
    )
    case personalAgentReportDetail(
        sourceHostId: String?,
        sourceAgentId: String?,
        sourceTitle: String?,
        text: String
    )
    case notice(
        level: String,
        message: String,
        retry: FfiRetryNotice?
    )
    case changesBar(
        diffs: [FfiTurnFileDiffSummary]
    )
    case turnFooter(
        isTurnActive: Bool,
        startedAtMs: Int64?,
        completedAtMs: Int64?,
        turnDurationMs: Int64?,
        workDurationMs: Int64?,
        thoughtDurationMs: Int64?,
        replyText: String?
    )
    case wakeup(
        label: String
    )
    case compaction(
        label: String
    )
    case trailingActivity(
        label: String,
        startedAtMs: Int64?
    )
}

struct StageDisplayRow: Identifiable, Equatable {
    /// Globally stable identity built exclusively from `(itemKey, blockKey)` — NEVER
    /// from volatile `turn.key` (`turn-init-*`) so boundary merges on prepend never
    /// recreate visible rows or drop scroll position / expansion state.
    let id: String
    let turnKey: String
    let turnAnchorSeq: UInt64
    let spacing: StageDisplayRowSpacing
    let kind: StageDisplayRowKind
}

// MARK: - Pure Row-Flattening Builder (H-09)

enum OrbitStageRowBuilder {
    static func flatten(
        turns: [FfiStageTurn],
        isLatestTurnActive: Bool,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        coalesceExploration: Bool,
        isPersonalAgentSession: Bool
    ) -> [StageDisplayRow] {
        var rows: [StageDisplayRow] = []
        rows.reserveCapacity(turns.count * 4)

        let firstTurnKey = turns.first?.key
        let lastTurnKey = turns.last?.key
        let firstStepBearingTurnKey = turns.first(where: { turnHasSteps($0, isPersonalAgentSession: isPersonalAgentSession) })?.key

        var seenIds: Set<String> = []

        func appendRow(
            baseId: String,
            turn: FfiStageTurn,
            spacing: StageDisplayRowSpacing,
            kind: StageDisplayRowKind
        ) {
            var uniqueId = baseId
            if seenIds.contains(uniqueId) {
                var suffix = 2
                while seenIds.contains("\(baseId)#\(suffix)") {
                    suffix += 1
                }
                uniqueId = "\(baseId)#\(suffix)"
            }
            seenIds.insert(uniqueId)
            rows.append(StageDisplayRow(
                id: uniqueId,
                turnKey: turn.key,
                turnAnchorSeq: turn.anchorSeq,
                spacing: rows.isEmpty ? .compactGap : spacing,
                kind: kind
            ))
        }

        for (turnOffset, turn) in turns.enumerated() {
            let isTurnActive = (turn.key == lastTurnKey) && isLatestTurnActive
            let isFirstTurn = (turn.key == firstTurnKey)
            let isFirstStepBearingTurn = (turn.key == firstStepBearingTurnKey)
            let turnStableAnchor = stableTurnAnchorKey(for: turn)
            let turnStartSpacing: StageDisplayRowSpacing = turnOffset == 0 ? .compactGap : .turnGap
            var emittedInTurn = false

            func nextTurnSpacing(_ normal: StageDisplayRowSpacing) -> StageDisplayRowSpacing {
                if !emittedInTurn {
                    emittedInTurn = true
                    return turnStartSpacing
                }
                return normal
            }

            // Pure compaction command turn
            if turn.isCompactionCommand && effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession).isEmpty && turn.terminalReply == nil {
                appendRow(
                    baseId: "compaction::\(turnStableAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .compaction(label: OrbitL10n.tr("Context compacted"))
                )
                continue
            }

            // 1. User Prompt Bubble
            if let promptItem = turn.userPrompt,
               case let .userPrompt(promptSeq, _, text, displayText, slashDirective, badges, inferredBadges, blocks, timestampMs) = promptItem {
                let itemKey = stableItemKey(promptItem)
                appendRow(
                    baseId: "prompt::\(itemKey)",
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .prompt(
                        seq: promptSeq,
                        text: text,
                        displayText: displayText,
                        slashDirective: slashDirective,
                        badges: badges,
                        inferredBadges: inferredBadges,
                        blocks: blocks,
                        timestampMs: timestampMs
                    )
                )
            }

            // 2. Top-level Inter-Agent Message / Personal Agent Report Header
            var personalAgentDetailPayload: (itemKey: String, sourceHostId: String?, sourceAgentId: String?, sourceTitle: String?, text: String)? = nil
            if let agentMsg = turn.agentMessage,
               case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, _, displaySourceAgentId, displaySourceHostId, displaySourceTitle, _, text, permissionContext, _, _, _, _, _, _, visibility, cleanText, _, _) = agentMsg {
                let isPersonalReport = isPersonalAgentSession && permissionContext == nil && kind != .heartbeat
                if visibility != .hidden || isPersonalReport {
                    let itemKey = stableItemKey(agentMsg)
                    appendRow(
                        baseId: isPersonalReport ? "pareport-hdr::\(itemKey)" : "agmsg::\(itemKey)",
                        turn: turn,
                        spacing: nextTurnSpacing(.sectionGap),
                        kind: .agentMessage(item: agentMsg, isPersonalAgentReport: isPersonalReport)
                    )
                    if isPersonalReport {
                        personalAgentDetailPayload = (
                            itemKey,
                            displaySourceHostId ?? sourceHostId,
                            displaySourceAgentId ?? sourceAgentId,
                            displaySourceTitle ?? sourceTitle,
                            cleanText ?? text
                        )
                    }
                }
            }

            // 3. Body: Prefer Wave 0 `displaySegments` when present (except Personal Agent sessions,
            // which preserve inline worker finish reports from `liveSegments`).
            let rawSegments = effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession)
            let visibleSegments = OrbitStageFoldLogic.filterVisibleSegments(rawSegments)
            let trailingLabel = computeTrailingActivityLabel(
                turn: turn,
                rawSegments: turn.liveSegments,
                isTurnActive: isTurnActive,
                agentStatusLabel: agentStatusLabel,
                hasLiveBackgroundTasks: hasLiveBackgroundTasks
            )
            let workedFoldableFromSegments = OrbitStageFoldLogic.isTurnWorkedOnlyFoldableSettled(
                turn: turn,
                rawSegments: rawSegments,
                isTurnActive: isTurnActive
            )
            let combinedWorkedSteps: [FfiTimelineItem] = workedFoldableFromSegments
                ? OrbitStageFoldLogic.resolveCombinedWorkedSteps(for: turn, rawSegments: rawSegments)
                : turn.foldedSteps
            let workedFinalReply: FfiTimelineItem? = workedFoldableFromSegments
                ? OrbitStageFoldLogic.resolveWorkedFinalReply(for: turn, rawSegments: rawSegments)
                : turn.terminalReply
            let canFoldPreReplyWork = coalesceExploration
                && workedFinalReply != nil
                && !combinedWorkedSteps.isEmpty
                && (rawSegments.isEmpty || workedFoldableFromSegments)

            let effectiveWorkMs = OrbitStageFoldLogic.resolveEffectiveWorkDurationMs(turn: turn)

            if canFoldPreReplyWork {
                let firstItemKey = combinedWorkedSteps.first.map(stableItemKey) ?? turnStableAnchor
                let groupId = "settled-grp::\(firstItemKey)"
                let isThoughtOnly = OrbitStageFoldLogic.isThoughtOnlyGroup(
                    combinedWorkedSteps,
                    actionSteps: turn.workCounts.actionSteps
                )
                let unrecovered = OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
                    items: combinedWorkedSteps,
                    foldHint: turn.foldHint,
                    summaryUnrecoveredCount: turn.workCounts.unrecoveredFailureCount
                )
                let settledLabel = OrbitStageFoldLogic.settledSummaryLabel(
                    rawSummaryLabel: turn.workSummaryLabel,
                    itemCount: combinedWorkedSteps.count,
                    isThoughtOnly: isThoughtOnly,
                    thoughtDurationMs: turn.thoughtDurationMs,
                    effectiveWorkDurationMs: effectiveWorkMs,
                    isWorkedOnlyFoldable: (turn.foldHint?.isWorkedOnlyFoldable ?? false) || workedFoldableFromSegments
                )
                let summary = FfiWorkSummaryResult(
                    counts: turn.workCounts,
                    label: settledLabel,
                    liveLabel: turn.workSummaryLiveLabel,
                    liveDetail: turn.workSummaryLiveDetail,
                    labelIncludesFailure: turn.workSummaryIncludesFailure
                )
                let shouldFoldGroup = !(turn.hasUnrecoveredError && unrecovered > 0)
                appendRow(
                    baseId: groupId,
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .stepGroup(
                        groupId: groupId,
                        items: combinedWorkedSteps,
                        summary: summary,
                        settledLabel: settledLabel,
                        settledDurationMs: isThoughtOnly ? nil : effectiveWorkMs,
                        unrecoveredFailureCount: unrecovered,
                        fallbackLiveLabel: turn.workSummaryLiveLabel,
                        fallbackLiveDetail: turn.workSummaryLiveDetail,
                        startedAtMs: turn.startedAtMs,
                        latestActivityMs: nil,
                        shouldFold: shouldFoldGroup,
                        isLiveActive: false,
                        showInlineDiffStat: false,
                        isFirstStepBearingTurn: isFirstStepBearingTurn,
                        isFirstTurn: isFirstTurn,
                        foldHint: turn.foldHint
                    )
                )

                for (nIdx, noticeItem) in turn.notices.enumerated() {
                    if case let .notice(seq, level, message, retry, _) = noticeItem {
                        appendRow(
                            baseId: "notice::seq-\(seq)-\(nIdx)",
                            turn: turn,
                            spacing: nextTurnSpacing(.blockGap),
                            kind: .notice(level: level, message: message, retry: retry)
                        )
                    }
                }

                if let replyItem = workedFinalReply {
                    appendAssistantMessageRows(
                        item: replyItem,
                        turn: turn,
                        nextSpacing: { nextTurnSpacing($0) },
                        append: appendRow
                    )
                }
            } else if !visibleSegments.isEmpty || trailingLabel != nil {
                for (segIdx, segment) in visibleSegments.enumerated() {
                    switch segment {
                    case let .stepGroup(_, _, items, summary, thoughtDurationMs, workDurationMs, segStartedAtMs, segLatestActivityMs, hasFollowingContent, hasRunningStep, _, segFoldHint):
                        let isLastVisible = (segIdx == visibleSegments.count - 1)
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
                        let keepOpenForTrailingFailure = !hasFollowingContent && unrecovered > 0
                        let shouldFold = coalesceExploration && !isSegLiveActive && !keepOpenForTrailingFailure

                        if !shouldFold && !isSegLiveActive && items.count <= 4 {
                            // Flatten small unfolded settled steps into independent virtualized rows
                            // (`thinking` / `tool` / etc.) for crisp cell recycling.
                            for (itemIdx, stepItem) in items.enumerated() {
                                let stepKey = stableItemKey(stepItem)
                                switch stepItem {
                                case .assistantThinking:
                                    appendRow(
                                        baseId: "think-row::\(stepKey)",
                                        turn: turn,
                                        spacing: nextTurnSpacing(itemIdx == 0 ? .sectionGap : .compactGap),
                                        kind: .thinking(item: stepItem, isActivelyThinking: false)
                                    )
                                case .toolCall:
                                    appendRow(
                                        baseId: "tool-row::\(stepKey)",
                                        turn: turn,
                                        spacing: nextTurnSpacing(itemIdx == 0 ? .sectionGap : .compactGap),
                                        kind: .tool(
                                            item: stepItem,
                                            autoExpandOnAppear: false,
                                            autoExpandError: unrecovered > 0
                                        )
                                    )
                                default:
                                    // Keep heterogeneous step group together if it contains non-thinking/tool items
                                    let grpId = "grp::\(stepKey)"
                                    appendRow(
                                        baseId: grpId,
                                        turn: turn,
                                        spacing: nextTurnSpacing(.compactGap),
                                        kind: .stepGroup(
                                            groupId: grpId,
                                            items: [stepItem],
                                            summary: summary,
                                            settledLabel: summary.label,
                                            settledDurationMs: nil,
                                            unrecoveredFailureCount: unrecovered,
                                            fallbackLiveLabel: turn.workSummaryLiveLabel,
                                            fallbackLiveDetail: turn.workSummaryLiveDetail,
                                            startedAtMs: segStartedAtMs ?? turn.startedAtMs,
                                            latestActivityMs: segLatestActivityMs,
                                            shouldFold: false,
                                            isLiveActive: false,
                                            showInlineDiffStat: isTurnActive,
                                            isFirstStepBearingTurn: isFirstStepBearingTurn,
                                            isFirstTurn: isFirstTurn,
                                            foldHint: effectiveFoldHint
                                        )
                                    )
                                }
                            }
                        } else {
                            let firstItemKey = items.first.map(stableItemKey) ?? "\(turnStableAnchor)-sg\(segIdx)"
                            let groupId = "grp::\(firstItemKey)"
                            let isThoughtOnly = OrbitStageFoldLogic.isThoughtOnlyGroup(
                                items,
                                actionSteps: summary.counts.actionSteps
                            )
                            let combinedDurationMs: Int64? = {
                                if isThoughtOnly { return nil }
                                let sum = max(0, workDurationMs ?? 0) + max(0, thoughtDurationMs ?? 0)
                                if sum > 0 { return sum }
                                return effectiveWorkMs
                            }()
                            let settledGroupLabel = OrbitStageFoldLogic.settledSummaryLabel(
                                rawSummaryLabel: summary.label,
                                itemCount: items.count,
                                isThoughtOnly: isThoughtOnly,
                                thoughtDurationMs: thoughtDurationMs,
                                effectiveWorkDurationMs: combinedDurationMs,
                                isWorkedOnlyFoldable: effectiveFoldHint?.isWorkedOnlyFoldable ?? false
                            )
                            appendRow(
                                baseId: groupId,
                                turn: turn,
                                spacing: nextTurnSpacing(.sectionGap),
                                kind: .stepGroup(
                                    groupId: groupId,
                                    items: items,
                                    summary: summary,
                                    settledLabel: settledGroupLabel,
                                    settledDurationMs: combinedDurationMs,
                                    unrecoveredFailureCount: unrecovered,
                                    fallbackLiveLabel: turn.workSummaryLiveLabel,
                                    fallbackLiveDetail: turn.workSummaryLiveDetail,
                                    startedAtMs: segStartedAtMs ?? turn.startedAtMs,
                                    latestActivityMs: segLatestActivityMs,
                                    shouldFold: shouldFold,
                                    isLiveActive: isSegLiveActive,
                                    showInlineDiffStat: isTurnActive,
                                    isFirstStepBearingTurn: isFirstStepBearingTurn,
                                    isFirstTurn: isFirstTurn,
                                    foldHint: effectiveFoldHint
                                )
                            )
                        }

                    case let .assistantMessage(_, item):
                        appendAssistantMessageRows(
                            item: item,
                            turn: turn,
                            nextSpacing: { nextTurnSpacing($0) },
                            append: appendRow
                        )

                    case let .agentMessage(_, item):
                        let itemKey = stableItemKey(item)
                        if case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, _, displaySourceAgentId, displaySourceHostId, displaySourceTitle, _, text, permissionContext, _, _, _, _, _, _, visibility, cleanText, _, _) = item {
                            let isPersonalReport = isPersonalAgentSession && permissionContext == nil && kind != .heartbeat
                            if isPersonalReport {
                                appendRow(
                                    baseId: "pareport-hdr::\(itemKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.sectionGap),
                                    kind: .agentMessage(item: item, isPersonalAgentReport: true)
                                )
                                appendRow(
                                    baseId: "pareport-dtl::\(itemKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.compactGap),
                                    kind: .personalAgentReportDetail(
                                        sourceHostId: displaySourceHostId ?? sourceHostId,
                                        sourceAgentId: displaySourceAgentId ?? sourceAgentId,
                                        sourceTitle: displaySourceTitle ?? sourceTitle,
                                        text: cleanText ?? text
                                    )
                                )
                            } else if visibility != .hidden {
                                appendRow(
                                    baseId: "agmsg::\(itemKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.sectionGap),
                                    kind: .agentMessage(item: item, isPersonalAgentReport: false)
                                )
                            }
                        }

                    case let .notice(_, item):
                        if case let .notice(seq, level, message, retry, _) = item {
                            appendRow(
                                baseId: "notice::seq-\(seq)",
                                turn: turn,
                                spacing: nextTurnSpacing(.blockGap),
                                kind: .notice(level: level, message: message, retry: retry)
                            )
                        }

                    case let .compaction(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "cmp")
                        appendRow(
                            baseId: "compaction::\(cleanKey)",
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .compaction(label: label.isEmpty ? OrbitL10n.tr("Context compacted") : label)
                        )

                    case let .wakeup(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "wk")
                        appendRow(
                            baseId: "wakeup::\(cleanKey)",
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .wakeup(label: label.isEmpty ? OrbitL10n.tr("Resumed") : label)
                        )
                    }
                }

                if let trailingLabel {
                    appendRow(
                        baseId: "trailing::\(turnStableAnchor)",
                        turn: turn,
                        spacing: nextTurnSpacing(.compactGap),
                        kind: .trailingActivity(label: trailingLabel, startedAtMs: turn.startedAtMs)
                    )
                }
            } else {
                for (nIdx, noticeItem) in turn.notices.enumerated() {
                    if case let .notice(seq, level, message, retry, _) = noticeItem {
                        appendRow(
                            baseId: "notice::seq-\(seq)-\(nIdx)",
                            turn: turn,
                            spacing: nextTurnSpacing(.blockGap),
                            kind: .notice(level: level, message: message, retry: retry)
                        )
                    }
                }

                if let replyItem = turn.terminalReply {
                    appendAssistantMessageRows(
                        item: replyItem,
                        turn: turn,
                        nextSpacing: { nextTurnSpacing($0) },
                        append: appendRow
                    )
                }
            }

            // 4. Personal Agent Report Collapsible Detail
            if let detail = personalAgentDetailPayload {
                appendRow(
                    baseId: "pareport-dtl::\(detail.itemKey)",
                    turn: turn,
                    spacing: nextTurnSpacing(.compactGap),
                    kind: .personalAgentReportDetail(
                        sourceHostId: detail.sourceHostId,
                        sourceAgentId: detail.sourceAgentId,
                        sourceTitle: detail.sourceTitle,
                        text: detail.text
                    )
                )
            }

            // 5. Turn-End Aggregated File Changes Bar
            if !isTurnActive && !turn.turnDiffs.isEmpty {
                appendRow(
                    baseId: "changes::\(turnStableAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.blockGap),
                    kind: .changesBar(diffs: turn.turnDiffs)
                )
            }

            // 6. Settled Turn Footer (copy, quote, timestamp, compact duration)
            let replyText = resolveFooterReplyText(turn: turn)
            let hasFooterBody = !isTurnActive && (replyText != nil || turn.completedAtMs != nil)
            let hasAssistantBody = emittedInTurn || turn.hasVisibleBody || replyText != nil
            if hasFooterBody && hasAssistantBody {
                appendRow(
                    baseId: "footer::\(turnStableAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.compactGap),
                    kind: .turnFooter(
                        isTurnActive: isTurnActive,
                        startedAtMs: turn.startedAtMs,
                        completedAtMs: turn.completedAtMs,
                        turnDurationMs: turn.turnDurationMs,
                        workDurationMs: effectiveWorkMs ?? turn.workDurationMs,
                        thoughtDurationMs: turn.thoughtDurationMs,
                        replyText: replyText
                    )
                )
            }
        }

        return rows
    }

    static func firstRowId(forTurnKey turnKey: String, in rows: [StageDisplayRow]) -> String? {
        rows.first(where: { $0.turnKey == turnKey })?.id
    }

    // MARK: - Block-Level Assistant Message Flattening

    private static func appendAssistantMessageRows(
        item: FfiTimelineItem,
        turn: FfiStageTurn,
        nextSpacing: (StageDisplayRowSpacing) -> StageDisplayRowSpacing,
        append: (String, FfiStageTurn, StageDisplayRowSpacing, StageDisplayRowKind) -> Void
    ) {
        guard case let .assistantMessage(_, _, text, isMsgStreaming, blocks, _) = item else { return }
        let itemKey = stableItemKey(item)

        if blocks.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let version = "raw:\(trimmed.utf8.count):\(trimmed.hashValue)"
            append(
                "md::\(itemKey)::raw",
                turn,
                nextSpacing(.sectionGap),
                .markdownBlock(
                    blocks: [],
                    fallbackText: text,
                    isStreaming: isMsgStreaming,
                    blockVersion: version
                )
            )
            return
        }

        // Split heavy blocks (code, diagram, table, math, quote, checklist, hr) into their own
        // virtualized rows while batching adjacent prose blocks (up to 4) for smooth selection.
        var proseChunk: [FfiRichBlock] = []
        var chunkIndex = 0

        func flushProseChunk() {
            guard !proseChunk.isEmpty else { return }
            let version = blockChunkVersion(proseChunk)
            let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
            append(
                "md::\(itemKey)::p\(chunkIndex)",
                turn,
                nextSpacing(spacing),
                .markdownBlock(
                    blocks: proseChunk,
                    fallbackText: "",
                    isStreaming: isMsgStreaming,
                    blockVersion: version
                )
            )
            chunkIndex += 1
            proseChunk.removeAll(keepingCapacity: true)
        }

        for (bIdx, block) in blocks.enumerated() {
            switch block {
            case .heading, .paragraph:
                proseChunk.append(block)
                if proseChunk.count >= 4 {
                    flushProseChunk()
                }
            case let .listItem(_, _, checked, _, _):
                if checked != nil {
                    flushProseChunk()
                    let version = blockChunkVersion([block])
                    let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
                    append(
                        "md::\(itemKey)::chk-\(bIdx)",
                        turn,
                        nextSpacing(spacing),
                        .markdownBlock(blocks: [block], fallbackText: "", isStreaming: isMsgStreaming, blockVersion: version)
                    )
                    chunkIndex += 1
                } else {
                    proseChunk.append(block)
                    if proseChunk.count >= 4 {
                        flushProseChunk()
                    }
                }
            case let .codeBlock(language, rawCode, lines, rustDiagramKind, contentHash):
                flushProseChunk()
                let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
                let resolvedDiagramKind: FfiDiagramKind? = {
                    switch rustDiagramKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    case "mermaid": return .mermaid
                    case "svg": return .svg
                    case "graphviz", "dot": return .graphviz
                    default:
                        return contentHash.isEmpty ? detectDiagramKind(language: language, source: rawCode) : nil
                    }
                }()
                if let diagramKind = resolvedDiagramKind {
                    append(
                        "diag::\(itemKey)::b\(bIdx)",
                        turn,
                        nextSpacing(spacing),
                        .diagram(
                            kind: diagramKind,
                            language: language,
                            rawCode: rawCode,
                            lines: lines,
                            isStreaming: isMsgStreaming
                        )
                    )
                } else {
                    let version = blockChunkVersion([block])
                    append(
                        "md::\(itemKey)::code-\(bIdx)",
                        turn,
                        nextSpacing(spacing),
                        .markdownBlock(blocks: [block], fallbackText: "", isStreaming: isMsgStreaming, blockVersion: version)
                    )
                }
                chunkIndex += 1
            case .table, .mathBlock, .blockQuote, .horizontalRule:
                flushProseChunk()
                let version = blockChunkVersion([block])
                let spacing: StageDisplayRowSpacing = chunkIndex == 0 ? .sectionGap : .blockGap
                append(
                    "md::\(itemKey)::blk-\(bIdx)",
                    turn,
                    nextSpacing(spacing),
                    .markdownBlock(blocks: [block], fallbackText: "", isStreaming: isMsgStreaming, blockVersion: version)
                )
                chunkIndex += 1
            }
        }
        flushProseChunk()
    }

    // MARK: - Stable Key Helpers (Never Volatile `turn.key`)

    static func stableItemKey(_ item: FfiTimelineItem) -> String {
        switch item {
        case let .userPrompt(seq, id, _, _, _, _, _, _, _):
            return id.isEmpty ? "up-s\(seq)" : "up-\(id)"
        case let .assistantThinking(seq, id, _, _, _):
            return id.isEmpty ? "th-s\(seq)" : "th-\(id)"
        case let .assistantMessage(seq, id, _, _, _, _):
            return id.isEmpty ? "am-s\(seq)" : "am-\(id)"
        case let .toolCall(seq, callId, _, _, _, _, _, _, _):
            return callId.isEmpty ? "tc-s\(seq)" : "tc-\(callId)"
        case let .permissionRequest(seq, id, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "pr-s\(seq)" : "pr-\(id)"
        case let .questionRequest(seq, id, _, _, _):
            return id.isEmpty ? "qr-s\(seq)" : "qr-\(id)"
        case let .notice(seq, _, msg, _, _):
            return "nt-s\(seq)-\(msg.utf8.count)"
        case let .agentMessage(seq, id, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _):
            return id.isEmpty ? "ag-s\(seq)" : "ag-\(id)"
        }
    }

    private static func stableTurnAnchorKey(for turn: FfiStageTurn) -> String {
        if let prompt = turn.userPrompt {
            return stableItemKey(prompt)
        }
        if let reply = turn.terminalReply ?? turn.lastAssistantReply {
            return stableItemKey(reply)
        }
        if let agentMsg = turn.agentMessage {
            return stableItemKey(agentMsg)
        }
        if let firstStep = turn.foldedSteps.first {
            return stableItemKey(firstStep)
        }
        return "seq-\(turn.anchorSeq)"
    }

    private static func stableSegmentKey(_ segKey: String, fallbackAnchor: String, index: Int, tag: String) -> String {
        let trimmed = segKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.contains("turn-init-") {
            return "\(fallbackAnchor)-\(tag)\(index)"
        }
        return trimmed
    }

    private static func effectiveDisplaySegments(
        for turn: FfiStageTurn,
        isPersonalAgentSession: Bool = false
    ) -> [FfiTurnLiveSegment] {
        if isPersonalAgentSession {
            return turn.liveSegments
        }
        return turn.displaySegments ?? turn.liveSegments
    }

    private static func turnHasSteps(_ turn: FfiStageTurn, isPersonalAgentSession: Bool = false) -> Bool {
        if !turn.foldedSteps.isEmpty { return true }
        return effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession).contains { segment in
            if case .stepGroup = segment { return true }
            return false
        }
    }

    private static func computeTrailingActivityLabel(
        turn: FfiStageTurn,
        rawSegments: [FfiTurnLiveSegment],
        isTurnActive: Bool,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool
    ) -> String? {
        guard isTurnActive else { return nil }
        if hasLiveBackgroundTasks || OrbitAgentLogic.isBackgroundWaitingStatusLabel(agentStatusLabel) {
            return nil
        }
        if case let .wakeup(_, label)? = rawSegments.last,
           OrbitAgentLogic.isWaitingWakeupLabel(label) {
            return nil
        }
        let needsTrailing: Bool
        switch rawSegments.last {
        case .none:
            needsTrailing = true
        case let .assistantMessage(_, item):
            if case let .assistantMessage(_, _, _, isMsgStreaming, _, _) = item {
                needsTrailing = !isMsgStreaming
            } else {
                needsTrailing = true
            }
        case .agentMessage, .notice, .wakeup, .compaction:
            needsTrailing = true
        case .stepGroup:
            needsTrailing = false
        }
        guard needsTrailing else { return nil }
        let lowerStatus = (agentStatusLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowerStatus.contains("think") {
            return OrbitL10n.tr("Thinking…")
        }
        return OrbitL10n.tr("Working…")
    }

    private static func resolveFooterReplyText(turn: FfiStageTurn) -> String? {
        if let precomputed = turn.footerReplyText?.trimmingCharacters(in: .whitespacesAndNewlines), !precomputed.isEmpty {
            return precomputed
        }
        guard let replyItem = turn.terminalReply ?? turn.lastAssistantReply,
              case let .assistantMessage(_, _, text, _, blocks, _) = replyItem else {
            return nil
        }
        let resolved = extractPlainReplyText(text: text, blocks: blocks)
        return resolved.isEmpty ? nil : resolved
    }

    private static func extractPlainReplyText(text: String, blocks: [FfiRichBlock]) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        var parts: [String] = []
        for block in blocks {
            switch block {
            case let .heading(_, spans),
                 let .paragraph(spans),
                 let .listItem(_, _, _, _, spans),
                 let .blockQuote(spans):
                let joined = spans.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty { parts.append(joined) }
            case let .codeBlock(_, rawCode, _, _, _):
                let clean = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { parts.append(clean) }
            case let .mathBlock(tex, _, _, _):
                let clean = tex.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { parts.append("$$\n\(clean)\n$$") }
            case let .table(_, headers, rows):
                let headerLine = headers.map { $0.spans.map(\.text).joined() }.joined(separator: " | ")
                if !headerLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    parts.append(headerLine)
                }
                for r in rows {
                    let rowLine = r.cells.map { $0.spans.map(\.text).joined() }.joined(separator: " | ")
                    if !rowLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        parts.append(rowLine)
                    }
                }
            case .horizontalRule:
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func blockChunkVersion(_ blocks: [FfiRichBlock]) -> String {
        var hasher = Hasher()
        hasher.combine(blocks.count)
        for block in blocks {
            hasher.combine(block)
        }
        return "v\(blocks.count)-\(hasher.finalize())"
    }
}

// MARK: - Persistent Row Expansion State (H-17: Never Auto-Expands Old Groups on Deltas)

@MainActor
final class StageRowExpansionStore: ObservableObject {
    private var groups: [String: StageGroupExpansion] = [:]

    fileprivate func group(for id: String) -> StageGroupExpansion {
        if let group = groups[id] { return group }
        let group = StageGroupExpansion()
        groups[id] = group
        return group
    }

    func reset() {
        groups.removeAll()
    }
}

@MainActor
private final class StageGroupExpansion: ObservableObject {
    @Published var isExpanded = false
    @Published var isLiveCollapsed = true
    private var didApplyDefault = false

    func expandByDefaultIfNeeded(_ shouldExpand: Bool) {
        guard shouldExpand, !didApplyDefault else { return }
        didApplyDefault = true
        if !isExpanded { isExpanded = true }
    }
}

extension StageDisplayRow {
    var permissionContext: FfiPermissionCheckpointRef? {
        guard case let .agentMessage(item, false) = kind,
              case let .agentMessage(
                _, _, _, _, _, _, _, _, _, _, _, _, context, _, _, _, _, _, _, visibility, _, _, _
              ) = item,
              visibility != .hidden else { return nil }
        return context
    }

    var isPersonalAgentReport: Bool {
        if case .agentMessage(_, true) = kind { return true }
        return false
    }

    var reportSourceHostId: String? {
        guard case let .agentMessage(item, true) = kind,
              case let .agentMessage(
                _, _, _, _, sourceHost, _, _, _, displayHost, _, _, _, _, _, _, _, _, _, _, _, _, _, _
              ) = item
        else { return nil }
        return displayHost ?? sourceHost
    }
}

// MARK: - Flattened Stage Row Renderer (`StageDisplayRowView`)

struct StageDisplayRowView: View, Equatable {
    let row: StageDisplayRow
    let activeCwd: String
    let selectedHostId: String?
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let isPermissionLive: Bool
    let hostName: String?
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void

    static func == (lhs: StageDisplayRowView, rhs: StageDisplayRowView) -> Bool {
        guard lhs.row == rhs.row else { return false }
        switch lhs.row.kind {
        case .prompt:
            return lhs.activeCwd == rhs.activeCwd && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
        case .stepGroup:
            return lhs.selectedHostId == rhs.selectedHostId && lhs.isHostOnline == rhs.isHostOnline
                && lhs.expansionStore === rhs.expansionStore
                && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
                && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
                && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
        case .tool, .thinking, .personalAgentReportDetail:
            return lhs.selectedHostId == rhs.selectedHostId
        case .markdownBlock, .changesBar:
            return lhs.activeCwd == rhs.activeCwd
        case .agentMessage(_, true):
            return lhs.selectedHostId == rhs.selectedHostId && lhs.hostName == rhs.hostName
        case .agentMessage(_, false):
            return lhs.selectedHostId == rhs.selectedHostId && lhs.activeCwd == rhs.activeCwd
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
                && lhs.isPermissionLive == rhs.isPermissionLive
        case .trailingActivity:
            return lhs.isHostOnline == rhs.isHostOnline
        case .diagram, .notice, .turnFooter, .wakeup, .compaction:
            return true
        }
    }

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        rowContent
            .padding(.top, row.spacing.topPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var rowContent: some View {
        switch row.kind {
        case let .prompt(seq, text, displayText, slashDirective, badges, inferredBadges, blocks, timestampMs):
            let resolvedCopyText = OrbitAgentLogic.resolvedUserPromptText(
                displayText: displayText,
                slashDirective: slashDirective,
                rawText: text
            )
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
                onRewind: !isActiveAgentTurnBusy ? {
                    onRequestRewind(seq, resolvedCopyText)
                } : nil,
                onOpenFileLink: { path, line, endLine in
                    actions.openWorkspaceFiles(initialPath: path, line: line, endLine: endLine)
                },
                onOpenImageGallery: onOpenImageGallery,
                imageReader: { hostId, cwd, path in
                    await actions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                }
            )

        case let .stepGroup(
            groupId,
            items,
            summary,
            settledLabel,
            settledDurationMs,
            unrecoveredFailureCount,
            fallbackLiveLabel,
            fallbackLiveDetail,
            startedAtMs,
            latestActivityMs,
            shouldFold,
            isLiveActive,
            showInlineDiffStat,
            isFirstStepBearingTurn,
            isFirstTurn,
            foldHint
        ):
            StageRowStepGroupHostView(
                groupId: groupId,
                selectedHostId: selectedHostId,
                expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                expandFirstStepByDefault: expandFirstStepByDefault,
                expandFirstTurnByDefault: expandFirstTurnByDefault,
                isFirstStepBearingTurn: isFirstStepBearingTurn,
                isFirstTurn: isFirstTurn,
                actions: actions,
                expansion: expansionStore.group(for: groupId),
                items: items,
                summary: summary,
                settledLabel: settledLabel,
                settledDurationMs: settledDurationMs,
                unrecoveredFailureCount: unrecoveredFailureCount,
                fallbackLiveLabel: fallbackLiveLabel,
                fallbackLiveDetail: fallbackLiveDetail,
                startedAtMs: startedAtMs,
                latestActivityMs: latestActivityMs,
                isHostOnline: isHostOnline,
                shouldFold: shouldFold,
                isLiveActive: isLiveActive,
                showInlineDiffStat: showInlineDiffStat,
                foldHint: foldHint
            )

        case let .thinking(item, isActivelyThinking):
            StepRowView(
                selectedHostId: selectedHostId,
                actions: actions,
                item: item,
                autoExpandOnAppear: false,
                autoExpandError: false,
                isActivelyThinking: isActivelyThinking
            )

        case let .tool(item, autoExpandOnAppear, autoExpandError):
            StepRowView(
                selectedHostId: selectedHostId,
                actions: actions,
                item: item,
                autoExpandOnAppear: autoExpandOnAppear,
                autoExpandError: autoExpandError,
                isActivelyThinking: false
            )

        case let .markdownBlock(blocks, fallbackText, isStreaming, blockVersion):
            RichMarkdownView(
                blocks: blocks,
                fallbackText: fallbackText,
                isStreaming: isStreaming,
                workspaceCwd: activeCwd,
                rowKey: row.id,
                blockVersion: blockVersion,
                onQuoteSelection: { selected in
                    actions.quoteAssistantReply(turnKey: row.turnKey, text: selected)
                },
                onOpenFileLink: { target in
                    actions.openWorkspaceFiles(
                        initialPath: target.path,
                        line: target.line,
                        endLine: target.endLine
                    )
                }
            )

        case let .diagram(kind, language, rawCode, lines, isStreaming):
            DiagramBlockView(
                kind: kind,
                language: language,
                rawCode: rawCode,
                lines: lines,
                isStreaming: isStreaming
            )

        case let .agentMessage(item, isPersonalAgentReport):
            if case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, event, displaySourceAgentId, displaySourceHostId, displaySourceTitle, displayEvent, text, permissionContext, deliveryStatus, _, _, queuedAtMs, dispatchedAtMs, settledAtMs, visibility, cleanText, blocks, timestampMs) = item {
                let resolvedSourceAgentId = displaySourceAgentId ?? sourceAgentId
                let resolvedSourceHostId = displaySourceHostId ?? sourceHostId
                let resolvedSourceTitle = displaySourceTitle ?? sourceTitle
                let resolvedEvent = displayEvent ?? event
                let resolvedBody = cleanText ?? text
                if isPersonalAgentReport {
                    PersonalAgentReportHeaderView(
                        selectedHostId: selectedHostId,
                        sourceHostId: resolvedSourceHostId,
                        sourceAgentId: resolvedSourceAgentId,
                        sourceTitle: resolvedSourceTitle,
                        event: resolvedEvent,
                        text: resolvedBody,
                        hostName: hostName,
                        actions: actions
                    )
                } else if visibility == .directPromptBubble || (kind == .directMessage && permissionContext == nil && visibility != .hidden) {
                    // H-15: Incoming delegated directMessage renders as right-aligned delegated prompt bubble
                    // with subtle `"From <source>"` caption.
                    let rawSender = resolvedSourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let senderLabel = rawSender.isEmpty ? OrbitL10n.tr("Peer") : rawSender
                    let canJumpToSource: Bool = {
                        guard let aid = resolvedSourceAgentId, !aid.isEmpty else { return false }
                        if let shid = resolvedSourceHostId, !shid.isEmpty, shid != selectedHostId {
                            return false
                        }
                        return true
                    }()
                    UserPromptBubbleView(
                        text: resolvedBody,
                        badges: [FfiPromptBadge(kind: "source", label: senderLabel, path: nil)],
                        displayText: resolvedBody,
                        blocks: blocks,
                        timestampMs: timestampMs,
                        hostId: selectedHostId,
                        cwd: activeCwd,
                        isBusy: isActiveAgentTurnBusy,
                        onCopy: {
                            actions.copyPromptText(resolvedBody)
                        },
                        onRewind: nil,
                        onOpenFileLink: { path, line, endLine in
                            actions.openWorkspaceFiles(initialPath: path, line: line, endLine: endLine)
                        },
                        onOpenImageGallery: onOpenImageGallery,
                        imageReader: { hostId, cwd, path in
                            await actions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                        },
                        onOpenProvenanceSource: (canJumpToSource && resolvedSourceAgentId != nil) ? {
                            if let aid = resolvedSourceAgentId {
                                actions.hapticLight()
                                if let shid = resolvedSourceHostId, !shid.isEmpty {
                                    actions.openSourceAgent(shid, aid)
                                } else {
                                    actions.selectAgent(aid)
                                }
                            }
                        } : nil
                    )
                } else if visibility != .hidden {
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
                        isPermissionStillLive: isPermissionLive,
                        deliveryStatus: deliveryStatus,
                        queuedAtMs: queuedAtMs,
                        dispatchedAtMs: dispatchedAtMs,
                        settledAtMs: settledAtMs,
                        blocks: blocks,
                        timestampMs: timestampMs
                    )
                }
            }

        case let .personalAgentReportDetail(sourceHostId, sourceAgentId, sourceTitle, text):
            PersonalAgentReportDetailDisclosure(
                selectedHostId: selectedHostId,
                sourceHostId: sourceHostId,
                sourceAgentId: sourceAgentId,
                sourceTitle: sourceTitle,
                text: text,
                actions: actions
            )

        case let .notice(level, message, retry):
            TurnNoticeRow(level: level, message: message, retry: retry)

        case let .changesBar(diffs):
            TurnChangesBarView(
                diffs: diffs,
                cwd: activeCwd,
                onOpenDiff: { path in
                    actions.hapticLight()
                    actions.openGitDiff(focusFilePath: path)
                }
            )

        case let .turnFooter(isTurnActive, startedAtMs, completedAtMs, turnDurationMs, workDurationMs, thoughtDurationMs, replyText):
            TurnFooterView(
                isTurnActive: isTurnActive,
                startedAtMs: startedAtMs,
                completedAtMs: completedAtMs,
                turnDurationMs: turnDurationMs,
                workDurationMs: workDurationMs,
                thoughtDurationMs: thoughtDurationMs,
                replyText: replyText,
                onCopy: { reply in
                    actions.copyAssistantReply(reply)
                },
                onQuote: { reply in
                    actions.quoteAssistantReply(turnKey: row.turnKey, text: reply)
                }
            )

        case let .wakeup(label):
            CompactionDividerView(label: label, icon: "arrow.triangle.2.circlepath")

        case let .compaction(label):
            CompactionDividerView(label: label, icon: "scissors")

        case let .trailingActivity(label, startedAtMs):
            InlineTrailingActivityView(
                label: label,
                startedAtMs: startedAtMs,
                isHostOnline: isHostOnline
            )
        }
    }
}

// MARK: - Step Group Host Connecting ExpansionStore + Single-Thought 1-Tap Expand (H-17)

private struct StageRowStepGroupHostView: View {
    let groupId: String
    let selectedHostId: String?
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let isFirstStepBearingTurn: Bool
    let isFirstTurn: Bool
    let actions: StageTurnActions
    @ObservedObject var expansion: StageGroupExpansion
    let items: [FfiTimelineItem]
    let summary: FfiWorkSummaryResult
    let settledLabel: String
    let settledDurationMs: Int64?
    let unrecoveredFailureCount: UInt32
    let fallbackLiveLabel: String
    let fallbackLiveDetail: String?
    let startedAtMs: Int64?
    let latestActivityMs: Int64?
    let isHostOnline: Bool
    let shouldFold: Bool
    let isLiveActive: Bool
    let showInlineDiffStat: Bool
    let foldHint: FfiTurnFoldHint?

    private var shouldDefaultExpand: Bool {
        if expandAllWorkGroupsByDefault { return true }
        if expandFirstStepByDefault && isFirstStepBearingTurn { return true }
        if expandFirstTurnByDefault && (isFirstTurn || isFirstStepBearingTurn) { return true }
        return false
    }

    var body: some View {
        LiveStepGroupView(
            selectedHostId: selectedHostId,
            expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
            expandFirstStepByDefault: expandFirstStepByDefault && isFirstStepBearingTurn,
            actions: actions,
            segmentKey: groupId,
            items: items,
            summary: summary,
            settledLabel: settledLabel,
            settledDurationMs: settledDurationMs,
            unrecoveredFailureCountOverride: unrecoveredFailureCount,
            fallbackLiveLabel: fallbackLiveLabel,
            fallbackLiveDetail: fallbackLiveDetail,
            startedAtMs: startedAtMs,
            latestActivityMs: latestActivityMs,
            isHostOnline: isHostOnline,
            shouldFold: shouldFold,
            isLiveActive: isLiveActive,
            showInlineDiffStat: showInlineDiffStat,
            foldHint: foldHint,
            isManualExpanded: $expansion.isExpanded,
            isLiveCollapsedOverride: $expansion.isLiveCollapsed
        )
        .onAppear { expansion.expandByDefaultIfNeeded(shouldDefaultExpand) }
        .onChange(of: shouldDefaultExpand) { expansion.expandByDefaultIfNeeded($0) }
    }
}
