import ImageIO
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

    static func settledSummary(
        rawSummaryLabel: String,
        itemCount: Int,
        isThoughtOnly: Bool,
        thoughtDurationMs: Int64?,
        effectiveWorkDurationMs: Int64?,
        isWorkedOnlyFoldable: Bool
    ) -> (label: String, includesDuration: Bool) {
        if isThoughtOnly {
            if let dur = OrbitFormatters.formatDurationMs(thoughtDurationMs) {
                return (OrbitL10n.fmt("Thought for %@", dur), true)
            }
            return (OrbitL10n.tr("Thought"), false)
        }
        let trimmed = rawSummaryLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if isWorkedOnlyFoldable, let dur = OrbitFormatters.formatDurationMs(effectiveWorkDurationMs) {
            return (OrbitL10n.fmt("Worked for %@", dur), true)
        }
        if !trimmed.isEmpty {
            return (trimmed, false)
        }
        if let dur = OrbitFormatters.formatDurationMs(effectiveWorkDurationMs) {
            return (OrbitL10n.fmt("Worked for %@", dur), true)
        }
        let fallback = itemCount == 1
            ? OrbitL10n.tr("Completed 1 step")
            : OrbitL10n.fmt("Completed %d steps", itemCount)
        return (fallback, false)
    }

    static func settledSummaryLabel(
        rawSummaryLabel: String,
        itemCount: Int,
        isThoughtOnly: Bool,
        thoughtDurationMs: Int64?,
        effectiveWorkDurationMs: Int64?,
        isWorkedOnlyFoldable: Bool
    ) -> String {
        settledSummary(
            rawSummaryLabel: rawSummaryLabel,
            itemCount: itemCount,
            isThoughtOnly: isThoughtOnly,
            thoughtDurationMs: thoughtDurationMs,
            effectiveWorkDurationMs: effectiveWorkDurationMs,
            isWorkedOnlyFoldable: isWorkedOnlyFoldable
        ).label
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
        turnIndex: UInt32,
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
        labelIncludesDuration: Bool,
        unrecoveredFailureCount: UInt32,
        fallbackLiveLabel: String,
        fallbackLiveDetail: String?,
        startedAtMs: Int64?,
        latestActivityMs: Int64?,
        stepDisplayMode: OrbitStepDisplayMode,
        keepOpenForTrailingFailure: Bool,
        isAutoExpandCandidate: Bool,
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
        replyText: String?,
        forkUpToSeq: UInt64?,
        isLastTurn: Bool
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

    static func == (lhs: StageDisplayRowKind, rhs: StageDisplayRowKind) -> Bool {
        switch (lhs, rhs) {
        case let (
            .prompt(lTurnIdx, lSeq, lText, lDisplay, lSlash, lBadges, lInferred, lBlocks, lTs),
            .prompt(rTurnIdx, rSeq, rText, rDisplay, rSlash, rBadges, rInferred, rBlocks, rTs)
        ):
            return lTurnIdx == rTurnIdx
                && lSeq == rSeq
                && lTs == rTs
                && lSlash == rSlash
                && lDisplay == rDisplay
                && lText == rText
                && lBadges == rBadges
                && lInferred == rInferred
                && lBlocks == rBlocks

        case let (
            .stepGroup(lId, lItems, lSummary, lLabel, lDur, lIncDur, lFail, lFbLabel, lFbDetail, lStart, lLatest, lMode, lKeepOpen, lAutoCand, lLive, lDiff, lFirstStep, lFirstTurn, lHint),
            .stepGroup(rId, rItems, rSummary, rLabel, rDur, rIncDur, rFail, rFbLabel, rFbDetail, rStart, rLatest, rMode, rKeepOpen, rAutoCand, rLive, rDiff, rFirstStep, rFirstTurn, rHint)
        ):
            return lId == rId
                && lLive == rLive
                && lMode == rMode
                && lKeepOpen == rKeepOpen
                && lAutoCand == rAutoCand
                && lIncDur == rIncDur
                && lFail == rFail
                && lDur == rDur
                && lItems.count == rItems.count
                && lDiff == rDiff
                && lFirstStep == rFirstStep
                && lFirstTurn == rFirstTurn
                && lStart == rStart
                && lLatest == rLatest
                && lLabel == rLabel
                && lFbLabel == rFbLabel
                && lFbDetail == rFbDetail
                && lHint == rHint
                && lSummary == rSummary
                && lItems.last == rItems.last
                && lItems == rItems

        case let (.thinking(lItem, lActive), .thinking(rItem, rActive)):
            return lActive == rActive && lItem == rItem

        case let (.tool(lItem, lAuto, lErr), .tool(rItem, rAuto, rErr)):
            return lAuto == rAuto && lErr == rErr && lItem == rItem

        case let (
            .markdownBlock(lBlocks, lFallback, lStreaming, lVer),
            .markdownBlock(rBlocks, rFallback, rStreaming, rVer)
        ):
            guard lStreaming == rStreaming,
                  lVer == rVer,
                  lBlocks.count == rBlocks.count,
                  lFallback == rFallback else {
                return false
            }
            // Fast-path single Rust-hashed code/math blocks to avoid deep token-span diffs during streaming.
            if lVer.hasPrefix("cb:") || lVer.hasPrefix("mb:") {
                return true
            }
            return lBlocks == rBlocks

        case let (
            .diagram(lKind, lLang, lRaw, lLines, lStreaming),
            .diagram(rKind, rLang, rRaw, rLines, rStreaming)
        ):
            return lStreaming == rStreaming
                && lKind == rKind
                && lLang == rLang
                && lLines.count == rLines.count
                && lRaw == rRaw
                && lLines == rLines

        case let (.agentMessage(lItem, lReport), .agentMessage(rItem, rReport)):
            return lReport == rReport && lItem == rItem

        case let (
            .personalAgentReportDetail(lHost, lAgent, lTitle, lText),
            .personalAgentReportDetail(rHost, rAgent, rTitle, rText)
        ):
            return lHost == rHost && lAgent == rAgent && lTitle == rTitle && lText == rText

        case let (.notice(lLevel, lMsg, lRetry), .notice(rLevel, rMsg, rRetry)):
            return lLevel == rLevel && lMsg == rMsg && lRetry == rRetry

        case let (.changesBar(lDiffs), .changesBar(rDiffs)):
            return lDiffs == rDiffs

        case let (
            .turnFooter(lActive, lStart, lEnd, lTurnDur, lWorkDur, lThoughtDur, lReply, lFork, lIsLast),
            .turnFooter(rActive, rStart, rEnd, rTurnDur, rWorkDur, rThoughtDur, rReply, rFork, rIsLast)
        ):
            return lActive == rActive
                && lIsLast == rIsLast
                && lFork == rFork
                && lStart == rStart
                && lEnd == rEnd
                && lTurnDur == rTurnDur
                && lWorkDur == rWorkDur
                && lThoughtDur == rThoughtDur
                && lReply == rReply

        case let (.wakeup(lLabel), .wakeup(rLabel)):
            return lLabel == rLabel

        case let (.compaction(lLabel), .compaction(rLabel)):
            return lLabel == rLabel

        case let (.trailingActivity(lLabel, lStart), .trailingActivity(rLabel, rStart)):
            return lStart == rStart && lLabel == rLabel

        default:
            return false
        }
    }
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
        stepDisplayMode: OrbitStepDisplayMode,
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
            let isLastTurn = (turn.key == lastTurnKey)
            let isTurnActive = isLastTurn && isLatestTurnActive
            let isFirstTurn = (turn.key == firstTurnKey)
            let isFirstStepBearingTurn = (turn.key == firstStepBearingTurnKey)
            let turnStableAnchor = stableTurnAnchorKey(for: turn)
            let turnTailAnchor = stableTurnTailAnchorKey(for: turn)
            let turnStartSpacing: StageDisplayRowSpacing = turnOffset == 0 ? .compactGap : .turnGap
            var emittedInTurn = false
            var emittedAssistantBody = false

            func appendTurnRow(
                baseId: String,
                turn: FfiStageTurn,
                spacing: StageDisplayRowSpacing,
                kind: StageDisplayRowKind
            ) {
                switch kind {
                case .prompt, .wakeup, .compaction, .changesBar, .turnFooter:
                    break
                case .stepGroup, .thinking, .tool, .markdownBlock, .diagram, .agentMessage, .personalAgentReportDetail, .notice, .trailingActivity:
                    emittedAssistantBody = true
                }
                appendRow(baseId: baseId, turn: turn, spacing: spacing, kind: kind)
            }

            func nextTurnSpacing(_ normal: StageDisplayRowSpacing) -> StageDisplayRowSpacing {
                if !emittedInTurn {
                    emittedInTurn = true
                    return turnStartSpacing
                }
                return normal
            }

            // Pure compaction command turn
            if turn.isCompactionCommand && effectiveDisplaySegments(for: turn, isPersonalAgentSession: isPersonalAgentSession).isEmpty && turn.terminalReply == nil {
                appendTurnRow(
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
                appendTurnRow(
                    baseId: "prompt::\(itemKey)",
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .prompt(
                        turnIndex: turn.turnIndex,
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
                let isEmptyDirectDirective = !isPersonalReport
                    && visibility == .directPromptBubble
                    && permissionContext == nil
                    && OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(cleanText ?? text).isEmpty
                if (visibility != .hidden && !isEmptyDirectDirective) || isPersonalReport {
                    let itemKey = stableItemKey(agentMsg)
                    appendTurnRow(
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
            let canFoldPreReplyWork = workedFinalReply != nil
                && !combinedWorkedSteps.isEmpty
                && (rawSegments.isEmpty || workedFoldableFromSegments)

            let effectiveWorkMs = OrbitStageFoldLogic.resolveEffectiveWorkDurationMs(turn: turn)

            if canFoldPreReplyWork {
                let firstItemKey = combinedWorkedSteps.first.map(stableItemKey) ?? turnStableAnchor
                // Unified `grp::` prefix keeps expansion state intact when a live turn settles.
                let groupId = "grp::\(firstItemKey)"
                let isThoughtOnly = OrbitStageFoldLogic.isThoughtOnlyGroup(
                    combinedWorkedSteps,
                    actionSteps: turn.workCounts.actionSteps
                )
                let unrecovered = OrbitStageFoldLogic.countTrailingUnrecoveredFailures(
                    items: combinedWorkedSteps,
                    foldHint: turn.foldHint,
                    summaryUnrecoveredCount: turn.workCounts.unrecoveredFailureCount
                )
                let settled = OrbitStageFoldLogic.settledSummary(
                    rawSummaryLabel: turn.workSummaryLabel,
                    itemCount: combinedWorkedSteps.count,
                    isThoughtOnly: isThoughtOnly,
                    thoughtDurationMs: turn.thoughtDurationMs,
                    effectiveWorkDurationMs: effectiveWorkMs,
                    isWorkedOnlyFoldable: (turn.foldHint?.isWorkedOnlyFoldable ?? false) || workedFoldableFromSegments
                )
                let summary = FfiWorkSummaryResult(
                    counts: turn.workCounts,
                    label: settled.label,
                    liveLabel: turn.workSummaryLiveLabel,
                    liveDetail: turn.workSummaryLiveDetail,
                    labelIncludesFailure: turn.workSummaryIncludesFailure
                )
                let keepOpenForTrailingFailure = turn.hasUnrecoveredError && unrecovered > 0
                appendTurnRow(
                    baseId: groupId,
                    turn: turn,
                    spacing: nextTurnSpacing(.sectionGap),
                    kind: .stepGroup(
                        groupId: groupId,
                        items: combinedWorkedSteps,
                        summary: summary,
                        settledLabel: settled.label,
                        settledDurationMs: (isThoughtOnly || settled.includesDuration) ? nil : effectiveWorkMs,
                        labelIncludesDuration: settled.includesDuration,
                        unrecoveredFailureCount: unrecovered,
                        fallbackLiveLabel: turn.workSummaryLiveLabel,
                        fallbackLiveDetail: turn.workSummaryLiveDetail,
                        startedAtMs: turn.startedAtMs,
                        latestActivityMs: nil,
                        stepDisplayMode: stepDisplayMode,
                        keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                        isAutoExpandCandidate: false,
                        isLiveActive: false,
                        showInlineDiffStat: false,
                        isFirstStepBearingTurn: isFirstStepBearingTurn,
                        isFirstTurn: isFirstTurn,
                        foldHint: turn.foldHint
                    )
                )

                for noticeItem in turn.notices {
                    if case let .notice(seq, level, message, retry, _) = noticeItem {
                        appendTurnRow(
                            baseId: "notice::seq-\(seq)",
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
                        append: appendTurnRow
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
                        let keepOpenForTrailingFailure = !isSegLiveActive && !hasFollowingContent && unrecovered > 0
                        let isAutoExpandCandidate = OrbitStepGroupExpansionLogic.isAutoExpandCandidate(
                            stepDisplayMode: stepDisplayMode,
                            isLiveActive: isSegLiveActive,
                            hasFollowingContent: hasFollowingContent,
                            isLastVisibleSegment: isLastVisible,
                            isLastTurn: isLastTurn,
                            itemCount: items.count
                        )
                        // Always keep the outer step-group disclosure container across all three modes
                        // (`always_collapsed` / `expand_active` / `always_expanded`) so outer-only auto-expand,
                        // 300ms settle debounce, inner earlier-step folding, and manual collapse stay intact
                        // with a stable `grp::` row ID.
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
                        let settled = OrbitStageFoldLogic.settledSummary(
                            rawSummaryLabel: summary.label,
                            itemCount: items.count,
                            isThoughtOnly: isThoughtOnly,
                            thoughtDurationMs: thoughtDurationMs,
                            effectiveWorkDurationMs: combinedDurationMs,
                            isWorkedOnlyFoldable: effectiveFoldHint?.isWorkedOnlyFoldable ?? false
                        )
                        appendTurnRow(
                            baseId: groupId,
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .stepGroup(
                                groupId: groupId,
                                items: items,
                                summary: summary,
                                settledLabel: settled.label,
                                settledDurationMs: settled.includesDuration ? nil : combinedDurationMs,
                                labelIncludesDuration: settled.includesDuration,
                                unrecoveredFailureCount: unrecovered,
                                fallbackLiveLabel: turn.workSummaryLiveLabel,
                                fallbackLiveDetail: turn.workSummaryLiveDetail,
                                startedAtMs: segStartedAtMs ?? turn.startedAtMs,
                                latestActivityMs: segLatestActivityMs,
                                stepDisplayMode: stepDisplayMode,
                                keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                                isAutoExpandCandidate: isAutoExpandCandidate,
                                isLiveActive: isSegLiveActive,
                                showInlineDiffStat: isTurnActive,
                                isFirstStepBearingTurn: isFirstStepBearingTurn,
                                isFirstTurn: isFirstTurn,
                                foldHint: effectiveFoldHint
                            )
                        )

                    case let .assistantMessage(_, item):
                        appendAssistantMessageRows(
                            item: item,
                            turn: turn,
                            nextSpacing: { nextTurnSpacing($0) },
                            append: appendTurnRow
                        )

                    case let .agentMessage(_, item):
                        let itemKey = stableItemKey(item)
                        if case let .agentMessage(_, _, kind, sourceAgentId, sourceHostId, sourceTitle, _, displaySourceAgentId, displaySourceHostId, displaySourceTitle, _, text, permissionContext, _, _, _, _, _, _, visibility, cleanText, _, _) = item {
                            let isPersonalReport = isPersonalAgentSession && permissionContext == nil && kind != .heartbeat
                            if isPersonalReport {
                                appendTurnRow(
                                    baseId: "pareport-hdr::\(itemKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.sectionGap),
                                    kind: .agentMessage(item: item, isPersonalAgentReport: true)
                                )
                                appendTurnRow(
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
                                let isEmptyDirectDirective = visibility == .directPromptBubble
                                    && permissionContext == nil
                                    && OrbitSubagentDisplayLogic.sanitizeDelegatedDirectiveText(cleanText ?? text).isEmpty
                                if !isEmptyDirectDirective {
                                    appendTurnRow(
                                        baseId: "agmsg::\(itemKey)",
                                        turn: turn,
                                        spacing: nextTurnSpacing(.sectionGap),
                                        kind: .agentMessage(item: item, isPersonalAgentReport: false)
                                    )
                                }
                            }
                        }

                    case let .notice(_, item):
                        if case let .notice(seq, level, message, retry, _) = item {
                            appendTurnRow(
                                baseId: "notice::seq-\(seq)",
                                turn: turn,
                                spacing: nextTurnSpacing(.blockGap),
                                kind: .notice(level: level, message: message, retry: retry)
                            )
                        }

                    case let .compaction(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "cmp")
                        appendTurnRow(
                            baseId: "compaction::\(cleanKey)",
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .compaction(label: label.isEmpty ? OrbitL10n.tr("Context compacted") : label)
                        )

                    case let .wakeup(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "wk")
                        appendTurnRow(
                            baseId: "wakeup::\(cleanKey)",
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .wakeup(label: label.isEmpty ? OrbitL10n.tr("Resumed") : label)
                        )
                    }
                }

                if let trailingLabel {
                    appendTurnRow(
                        baseId: "trailing::\(turnStableAnchor)",
                        turn: turn,
                        spacing: nextTurnSpacing(.compactGap),
                        kind: .trailingActivity(label: trailingLabel, startedAtMs: turn.startedAtMs)
                    )
                }
            } else {
                for noticeItem in turn.notices {
                    if case let .notice(seq, level, message, retry, _) = noticeItem {
                        appendTurnRow(
                            baseId: "notice::seq-\(seq)",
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
                        append: appendTurnRow
                    )
                }
            }

            // 4. Personal Agent Report Collapsible Detail
            if let detail = personalAgentDetailPayload {
                appendTurnRow(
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

            // 5. Turn-End Aggregated File Changes Bar (anchored to tail item for prepend stability)
            if !isTurnActive && !turn.turnDiffs.isEmpty {
                appendTurnRow(
                    baseId: "changes::\(turnTailAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.blockGap),
                    kind: .changesBar(diffs: turn.turnDiffs)
                )
            }

            // 6. Settled Turn Footer (copy, quote, fork, timestamp, compact duration)
            let replyText = resolveFooterReplyText(turn: turn)
            let hasFooterBody = !isTurnActive && (replyText != nil || turn.completedAtMs != nil)
            let hasAssistantBody = emittedAssistantBody || turn.hasVisibleBody || replyText != nil
            if hasFooterBody && hasAssistantBody {
                appendTurnRow(
                    baseId: "footer::\(turnTailAnchor)",
                    turn: turn,
                    spacing: nextTurnSpacing(.compactGap),
                    kind: .turnFooter(
                        isTurnActive: isTurnActive,
                        startedAtMs: turn.startedAtMs,
                        completedAtMs: turn.completedAtMs,
                        turnDurationMs: turn.turnDurationMs,
                        workDurationMs: effectiveWorkMs ?? turn.workDurationMs,
                        thoughtDurationMs: turn.thoughtDurationMs,
                        replyText: replyText,
                        forkUpToSeq: turn.forkUpToSeq,
                        isLastTurn: isLastTurn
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

    /// Anchors settled tail rows (`changes::`, `footer::`) to the tail-most immutable item so
    /// prepending a previously unloaded `userPrompt` onto the head of a turn preserves row IDs.
    private static func stableTurnTailAnchorKey(for turn: FfiStageTurn) -> String {
        if let reply = turn.terminalReply ?? turn.lastAssistantReply {
            return stableItemKey(reply)
        }
        if let lastStep = turn.foldedSteps.last {
            return stableItemKey(lastStep)
        }
        for segment in (turn.displaySegments ?? turn.liveSegments).reversed() {
            switch segment {
            case let .assistantMessage(_, item),
                 let .agentMessage(_, item),
                 let .notice(_, item):
                return stableItemKey(item)
            case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _):
                if let lastItem = items.last {
                    return stableItemKey(lastItem)
                }
            case .compaction, .wakeup:
                continue
            }
        }
        if let lastNotice = turn.notices.last {
            return stableItemKey(lastNotice)
        }
        return stableTurnAnchorKey(for: turn)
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
        if blocks.count == 1, let sole = blocks.first {
            switch sole {
            case let .codeBlock(language, _, _, diagramKind, contentHash) where !contentHash.isEmpty:
                return "cb:\(language):\(diagramKind ?? ""):\(contentHash)"
            case let .mathBlock(_, _, _, contentHash) where !contentHash.isEmpty:
                return "mb:\(contentHash)"
            default:
                break
            }
        }
        var hasher = Hasher()
        hasher.combine(blocks.count)
        for block in blocks {
            switch block {
            case let .codeBlock(language, _, _, diagramKind, contentHash) where !contentHash.isEmpty:
                hasher.combine(UInt8(3))
                hasher.combine(language)
                hasher.combine(diagramKind)
                hasher.combine(contentHash)
            case let .mathBlock(_, _, _, contentHash) where !contentHash.isEmpty:
                hasher.combine(UInt8(8))
                hasher.combine(contentHash)
            default:
                hasher.combine(block)
            }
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
    @Published var userExpanded: Bool? = nil
    private var didApplyDefault = false

    func expandByDefaultIfNeeded(_ shouldExpand: Bool) {
        guard shouldExpand, !didApplyDefault else { return }
        didApplyDefault = true
        if userExpanded == nil { userExpanded = true }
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
    var delegatedPromptContext: StageDelegatedPromptContext = .none
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void

    static func == (lhs: StageDisplayRowView, rhs: StageDisplayRowView) -> Bool {
        guard lhs.actions === rhs.actions, lhs.row == rhs.row else { return false }
        switch lhs.row.kind {
        case .prompt:
            return lhs.activeCwd == rhs.activeCwd
                && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
                && lhs.delegatedPromptContext == rhs.delegatedPromptContext
                && lhs.actions.allowRewind == rhs.actions.allowRewind
        case .stepGroup:
            return lhs.activeCwd == rhs.activeCwd
                && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isHostOnline == rhs.isHostOnline
                && lhs.expansionStore === rhs.expansionStore
                && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
                && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
                && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
        case .tool:
            return lhs.selectedHostId == rhs.selectedHostId && lhs.activeCwd == rhs.activeCwd
        case .thinking, .personalAgentReportDetail:
            return lhs.selectedHostId == rhs.selectedHostId
        case .markdownBlock, .changesBar:
            return lhs.activeCwd == rhs.activeCwd
        case .agentMessage(_, true):
            return lhs.selectedHostId == rhs.selectedHostId && lhs.hostName == rhs.hostName
        case .agentMessage(_, false):
            return lhs.selectedHostId == rhs.selectedHostId && lhs.activeCwd == rhs.activeCwd
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
                && lhs.isPermissionLive == rhs.isPermissionLive
        case .turnFooter:
            return lhs.isHostOnline == rhs.isHostOnline
                && lhs.activeCwd == rhs.activeCwd
                && lhs.selectedHostId == rhs.selectedHostId
                && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
        case .trailingActivity:
            return lhs.isHostOnline == rhs.isHostOnline
        case .diagram, .notice, .wakeup, .compaction:
            return true
        }
    }

    var body: some View {
        rowContent
            .padding(.top, row.spacing.topPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var rowContent: some View {
        switch row.kind {
        case let .prompt(turnIndex, seq, text, displayText, slashDirective, badges, inferredBadges, blocks, timestampMs):
            let resolvedCopyText = OrbitAgentLogic.resolvedUserPromptText(
                displayText: displayText,
                slashDirective: slashDirective,
                rawText: text
            )
            if OrbitSubagentDisplayLogic.shouldRenderUserPromptAsDelegatedDirective(
                isProviderSubagent: delegatedPromptContext.isProviderSubagent,
                turnIndex: Int(turnIndex),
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
                    onOpenImageGallery: onOpenImageGallery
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
            }

        case let .stepGroup(
            groupId,
            items,
            summary,
            settledLabel,
            settledDurationMs,
            labelIncludesDuration,
            unrecoveredFailureCount,
            fallbackLiveLabel,
            fallbackLiveDetail,
            startedAtMs,
            latestActivityMs,
            stepDisplayMode,
            keepOpenForTrailingFailure,
            isAutoExpandCandidate,
            isLiveActive,
            showInlineDiffStat,
            isFirstStepBearingTurn,
            isFirstTurn,
            foldHint
        ):
            StageRowStepGroupHostView(
                groupId: groupId,
                selectedHostId: selectedHostId,
                activeCwd: activeCwd,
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
                labelIncludesDuration: labelIncludesDuration,
                unrecoveredFailureCount: unrecoveredFailureCount,
                fallbackLiveLabel: fallbackLiveLabel,
                fallbackLiveDetail: fallbackLiveDetail,
                startedAtMs: startedAtMs,
                latestActivityMs: latestActivityMs,
                isHostOnline: isHostOnline,
                stepDisplayMode: stepDisplayMode,
                keepOpenForTrailingFailure: keepOpenForTrailingFailure,
                isAutoExpandCandidate: isAutoExpandCandidate,
                isLiveActive: isLiveActive,
                showInlineDiffStat: showInlineDiffStat,
                foldHint: foldHint
            )

        case let .thinking(item, isActivelyThinking):
            StepRowView(
                selectedHostId: selectedHostId,
                activeCwd: activeCwd,
                actions: actions,
                item: item,
                autoExpandOnAppear: false,
                autoExpandError: false,
                isActivelyThinking: isActivelyThinking
            )
            .equatable()

        case let .tool(item, autoExpandOnAppear, autoExpandError):
            StepRowView(
                selectedHostId: selectedHostId,
                activeCwd: activeCwd,
                actions: actions,
                item: item,
                autoExpandOnAppear: autoExpandOnAppear,
                autoExpandError: autoExpandError,
                isActivelyThinking: false
            )
            .equatable()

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
                .equatable()

        case let .changesBar(diffs):
            TurnChangesBarView(
                diffs: diffs,
                cwd: activeCwd,
                onOpenDiff: { path in
                    actions.hapticLight()
                    actions.openGitDiff(focusFilePath: path)
                }
            )
            .equatable()

        case let .turnFooter(isTurnActive, startedAtMs, completedAtMs, turnDurationMs, workDurationMs, thoughtDurationMs, replyText, forkUpToSeq, isLastTurn):
            let canShowFork = isHostOnline && actions.canFork && (isLastTurn || forkUpToSeq != nil)
            TurnFooterView(
                isTurnActive: isTurnActive,
                startedAtMs: startedAtMs,
                completedAtMs: completedAtMs,
                turnDurationMs: turnDurationMs,
                workDurationMs: workDurationMs,
                thoughtDurationMs: thoughtDurationMs,
                replyText: replyText,
                isGitRepo: canShowFork ? actions.isActiveCwdGitRepo : false,
                isForkFromEarlierTurn: !isLastTurn,
                onCopy: { reply in
                    actions.copyAssistantReply(reply)
                },
                onQuote: { reply in
                    actions.quoteAssistantReply(turnKey: row.turnKey, text: reply)
                },
                onFork: canShowFork ? { worktree in
                    actions.forkConversation(upToSeq: isLastTurn ? nil : forkUpToSeq, worktree: worktree)
                } : nil
            )

        case let .wakeup(label):
            CompactionDividerView(label: label, icon: "arrow.triangle.2.circlepath")
                .equatable()

        case let .compaction(label):
            CompactionDividerView(label: label, icon: "scissors")
                .equatable()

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
    let activeCwd: String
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
    let labelIncludesDuration: Bool
    let unrecoveredFailureCount: UInt32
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

    private var shouldDefaultExpand: Bool {
        if expandAllWorkGroupsByDefault { return true }
        if expandFirstStepByDefault && isFirstStepBearingTurn { return true }
        if expandFirstTurnByDefault && (isFirstTurn || isFirstStepBearingTurn) { return true }
        return false
    }

    var body: some View {
        LiveStepGroupView(
            selectedHostId: selectedHostId,
            activeCwd: activeCwd,
            expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
            expandFirstStepByDefault: expandFirstStepByDefault && isFirstStepBearingTurn,
            actions: actions,
            segmentKey: groupId,
            items: items,
            summary: summary,
            settledLabel: settledLabel,
            settledDurationMs: settledDurationMs,
            labelIncludesDuration: labelIncludesDuration,
            unrecoveredFailureCountOverride: unrecoveredFailureCount,
            fallbackLiveLabel: fallbackLiveLabel,
            fallbackLiveDetail: fallbackLiveDetail,
            startedAtMs: startedAtMs,
            latestActivityMs: latestActivityMs,
            isHostOnline: isHostOnline,
            stepDisplayMode: stepDisplayMode,
            keepOpenForTrailingFailure: keepOpenForTrailingFailure,
            isAutoExpandCandidate: isAutoExpandCandidate,
            isLiveActive: isLiveActive,
            showInlineDiffStat: showInlineDiffStat,
            foldHint: foldHint,
            userExpanded: $expansion.userExpanded
        )
        .equatable()
        .onAppear { expansion.expandByDefaultIfNeeded(shouldDefaultExpand) }
        .onChange(of: shouldDefaultExpand) { next in
            expansion.expandByDefaultIfNeeded(next)
        }
    }
}

// MARK: - Shared Scoped Stage Conversation Stream (Main-Stage Parity for Subagents)

private struct ScopedStageFilePreviewRequest: Identifiable, Equatable {
    let id = UUID()
    let hostId: String
    let cwd: String
    let path: String
    let line: Int?
    let endLine: Int?
}

/// Read-only in-sheet file preview used by `StageScopedConversationView` so tapping a file link or
/// diff path inside a subagent never mutates the main Stage's `selectedHostId` or `activeCwd`,
/// and never re-renders on unrelated monolithic store ticks.
private struct ScopedStageFilePreviewSheet: View {
    let request: ScopedStageFilePreviewRequest
    let readFile: @MainActor (_ hostId: String, _ cwd: String, _ path: String) async -> OrbitScopedOutcome<FfiWorkspaceFile>

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette
    @State private var file: FfiWorkspaceFile? = nil
    @State private var decodedImage: UIImage? = nil
    @State private var isDecodingImage: Bool = false
    @State private var textLines: [String] = []
    @State private var highlightedByLine: [Int: [FfiHighlightedToken]] = [:]
    @State private var errorMessage: String? = nil
    @State private var isLoading: Bool = true
    @State private var didJumpToTargetLine: Bool = false

    private var targetLineRange: ClosedRange<Int>? {
        guard let start = request.line, start > 0 else { return nil }
        let end = max(start, request.endLine ?? start)
        return start...end
    }

    private var lineNumberColumnWidth: CGFloat {
        let digits = max(2, String(max(textLines.count, 1)).count)
        return CGFloat(digits) * 8 + 8
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private static func decodeBoundedBase64Image(_ base64: String, maxPixelSize: Int = 2560) -> UIImage? {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
            return nil
        }
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        return UIImage(data: data)
    }

    private func attributedLine(index: Int, raw: String) -> AttributedString {
        let lineNum = index + 1
        guard let tokens = highlightedByLine[lineNum], !tokens.isEmpty else {
            var plain = AttributedString(raw.isEmpty ? " " : raw)
            plain.foregroundColor = palette.fgPrimary
            return plain
        }
        var combined = AttributedString()
        for token in tokens {
            guard !token.text.isEmpty else { continue }
            var piece = AttributedString(token.text)
            let hex = palette.isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
            piece.foregroundColor = hex.isEmpty ? palette.fgPrimary : Color(hex: hex)
            if token.bold && token.italic {
                piece.font = OrbitTypography.codeItalic(.semibold)
            } else if token.bold {
                piece.font = OrbitTypography.code(.semibold)
            } else if token.italic {
                piece.font = OrbitTypography.codeItalic(.regular)
            }
            combined.append(piece)
        }
        if combined.characters.isEmpty {
            var empty = AttributedString(" ")
            empty.foregroundColor = palette.fgPrimary
            return empty
        }
        return combined
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    VStack(spacing: OrbitSpacing.sm) {
                        OrbitSpinnerRingView(color: palette.fgMuted, size: 20)
                        Text(OrbitL10n.tr("Loading file…"))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let errorMessage {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(errorMessage)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.lg)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let file {
                    if file.contentKind == "image" {
                        if let decodedImage {
                            ScrollView(.vertical, showsIndicators: true) {
                                Image(uiImage: decodedImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: .infinity)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                                    )
                                    .padding(OrbitSpacing.lg)
                                    .accessibilityLabel(OrbitPathLogic.basename(file.path))
                            }
                        } else if isDecodingImage {
                            VStack(spacing: OrbitSpacing.sm) {
                                OrbitSpinnerRingView(color: palette.fgMuted, size: 18)
                                Text(OrbitL10n.tr("Loading file…"))
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            VStack(spacing: OrbitSpacing.sm) {
                                Image(systemName: "photo")
                                    .font(.system(size: 28, weight: .medium))
                                    .foregroundStyle(palette.fgMuted)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Image preview unavailable"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgMuted)
                                    .monospacedDigit()
                            }
                            .padding(OrbitSpacing.xl)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if file.contentKind != "text" {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "doc.zipper")
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Binary file preview unavailable"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .monospacedDigit()
                        }
                        .padding(OrbitSpacing.xl)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 0) {
                            if file.truncated || targetLineRange != nil {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Text(Self.formatBytes(file.sizeBytes))
                                        .font(OrbitTypography.meta(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .monospacedDigit()
                                    if !textLines.isEmpty {
                                        Text("· \(OrbitL10n.fmt("%d lines", textLines.count))")
                                            .font(OrbitTypography.meta(.regular))
                                            .foregroundStyle(palette.fgMuted)
                                            .monospacedDigit()
                                    }
                                    if let range = targetLineRange {
                                        let badge = range.lowerBound == range.upperBound
                                            ? "L\(range.lowerBound)"
                                            : "L\(range.lowerBound)–L\(range.upperBound)"
                                        Text("· \(badge)")
                                            .font(OrbitTypography.meta(.medium))
                                            .foregroundStyle(palette.fgSecondary)
                                            .monospacedDigit()
                                    }
                                    Spacer(minLength: 0)
                                    if let target = request.line, target > textLines.count {
                                        Text(OrbitL10n.fmt("Line %d is outside the loaded preview.", target))
                                            .font(OrbitTypography.meta(.regular))
                                            .foregroundStyle(palette.warning)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.md)
                                .padding(.vertical, OrbitSpacing.xs + 2)
                                .background(palette.drawer)
                                OrbitHairline()
                            }

                            ScrollViewReader { proxy in
                                ScrollView(.vertical, showsIndicators: true) {
                                    ScrollView(.horizontal, showsIndicators: true) {
                                        LazyVStack(alignment: .leading, spacing: 0) {
                                            ForEach(textLines.indices, id: \.self) { idx in
                                                let lineNum = idx + 1
                                                let isTargeted = targetLineRange?.contains(lineNum) ?? false
                                                HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                                                    Text("\(lineNum)")
                                                        .font(OrbitTypography.code(.regular))
                                                        .foregroundStyle(isTargeted ? palette.fgPrimary : palette.fgMuted)
                                                        .monospacedDigit()
                                                        .frame(width: lineNumberColumnWidth, alignment: .trailing)
                                                        .accessibilityHidden(true)

                                                    Text(attributedLine(index: idx, raw: textLines[idx]))
                                                        .font(OrbitTypography.code(.regular))
                                                        .textSelection(.enabled)
                                                        .fixedSize(horizontal: true, vertical: false)
                                                }
                                                .padding(.horizontal, OrbitSpacing.md)
                                                .padding(.vertical, 2)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(
                                                    isTargeted
                                                        ? palette.primary.opacity(palette.isDark ? 0.14 : 0.08)
                                                        : Color.clear
                                                )
                                                .overlay(alignment: .leading) {
                                                    if isTargeted {
                                                        Rectangle()
                                                            .fill(palette.primary)
                                                            .frame(width: 2)
                                                    }
                                                }
                                                .id(lineNum)
                                            }
                                        }
                                        .padding(.vertical, OrbitSpacing.sm)
                                    }
                                }
                                .onAppear {
                                    guard !didJumpToTargetLine,
                                          let target = request.line,
                                          target > 0,
                                          target <= textLines.count else {
                                        return
                                    }
                                    didJumpToTargetLine = true
                                    proxy.scrollTo(target, anchor: .center)
                                }
                            }
                        }
                    }
                } else {
                    Text(OrbitL10n.tr("File unavailable"))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle(OrbitPathLogic.basename(request.path))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(OrbitL10n.tr("Done")) { dismiss() }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                }
            }
            .task(id: request.id) {
                isLoading = true
                errorMessage = nil
                file = nil
                decodedImage = nil
                isDecodingImage = false
                textLines = []
                highlightedByLine = [:]
                didJumpToTargetLine = false

                let outcome = await readFile(request.hostId, request.cwd, request.path)
                guard !Task.isCancelled else { return }
                switch outcome {
                case .stale:
                    return
                case let .failure(message):
                    errorMessage = message.isEmpty ? OrbitL10n.tr("Unable to load file") : message
                    isLoading = false
                case let .success(loaded):
                    file = loaded
                    if loaded.contentKind == "text" {
                        let content = loaded.content
                        let rawHighlights = loaded.highlightedLines
                        let prepared = await Task.detached(priority: .userInitiated) { () -> ([String], [Int: [FfiHighlightedToken]]) in
                            let split = content.components(separatedBy: .newlines)
                            var map: [Int: [FfiHighlightedToken]] = [:]
                            map.reserveCapacity(rawHighlights.count)
                            for hl in rawHighlights {
                                map[Int(hl.lineNumber)] = hl.tokens
                            }
                            return (split, map)
                        }.value
                        guard !Task.isCancelled else { return }
                        textLines = prepared.0
                        highlightedByLine = prepared.1
                        isLoading = false
                    } else if loaded.contentKind == "image" {
                        isLoading = false
                        isDecodingImage = true
                        let base64 = loaded.content
                        let img = await Task.detached(priority: .userInitiated) {
                            Self.decodeBoundedBase64Image(base64)
                        }.value
                        guard !Task.isCancelled else { return }
                        decodedImage = img
                        isDecodingImage = false
                    } else {
                        isLoading = false
                    }
                }
            }
        }
    }
}

/// Reusable conversation stream viewport shared by secondary viewports (`SubagentInspectorSheet`)
/// so subagents render with the exact same `OrbitStageRowBuilder.flatten` + `StageDisplayRowView`
/// pipeline as the main `StreamStageView` (matching Desktop `SidePanelTurnList` / `SubagentTab`).
struct StageScopedConversationView: View {
    @ObservedObject var store: OrbitIosStore
    let scopeKey: String
    let turns: [FfiStageTurn]
    let contentRevisionToken: String
    let hostId: String
    let agentId: String
    let activeCwd: String
    let isLatestTurnActive: Bool
    let agentStatusLabel: String?
    let hasLiveBackgroundTasks: Bool
    let isHostOnline: Bool
    let allowInterrupt: Bool
    let bottomInset: CGFloat
    var delegatedPromptContext: StageDelegatedPromptContext = .none
    var onQuoteIntoSteer: ((String) -> Void)? = nil
    var onNavigateAgent: ((String, String) -> Void)? = nil

    @StateObject private var expansionStore = StageRowExpansionStore()
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isUserDragging: Bool = false
    @State private var isBottomAnchorVisible: Bool = true
    @State private var wasPinnedToBottom: Bool = true
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil
    @State private var filePreviewRequest: ScopedStageFilePreviewRequest? = nil
    @State private var cachedRows: [StageDisplayRow] = []
    @State private var cachedProjectionKey: String = ""
    @State private var cachedPendingPermissionIds: Set<String> = []
    @State private var cachedPermissionsKey: [String] = []
    @State private var cachedHostDisplayNames: [String: String] = [:]
    @State private var cachedHostsKey: [String] = []
    @State private var cachedActions: StageTurnActions? = nil
    @State private var cachedActionsScopeKey: String = ""
    @State private var initialScrollTask: Task<Void, Never>? = nil

    private let bottomAnchorId = "scoped_stage_bottom_anchor"

    private var projectionKey: String {
        "\(scopeKey)|\(contentRevisionToken)|\(isLatestTurnActive)|\(agentStatusLabel ?? "")|\(hasLiveBackgroundTasks)|\(store.stepDisplayMode.rawValue)|\(turns.count)"
    }

    private var permissionsKey: [String] {
        store.cachedGlobalPendingDecisions.compactMap { $0.isQuestion ? nil : $0.id }
    }

    private var hostsKey: [String] {
        store.hosts.map { "\($0.hostId)|\($0.displayName)|\($0.hostname)|\($0.customDirectEndpoint ?? "")" }
    }

    private var actionsScopeKey: String {
        "\(hostId)::\(agentId)::\(activeCwd)::\(allowInterrupt)::\(onQuoteIntoSteer != nil)::\(onNavigateAgent != nil)"
    }

    private func computeFlattenedRows() -> [StageDisplayRow] {
        OrbitStageRowBuilder.flatten(
            turns: turns,
            isLatestTurnActive: isLatestTurnActive,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: store.stepDisplayMode,
            isPersonalAgentSession: false
        )
    }

    private func computeHostDisplayNames() -> [String: String] {
        let allHosts = store.hosts
        return Dictionary(
            allHosts.map { host in
                (host.hostId, OrbitFormatters.compactHostLabel(for: host, in: allHosts))
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    @MainActor
    private func buildActions() -> StageTurnActions {
        StageTurnActions(
            store: store,
            scopedHostId: hostId,
            scopedAgentId: agentId,
            scopedCwd: activeCwd,
            allowRewind: false,
            allowInterrupt: allowInterrupt,
            allowFork: false,
            onQuoteReply: { _, text in handleScopedQuote(text) },
            onOpenFile: { path, line, endLine in handleScopedOpenFile(path: path, line: line, endLine: endLine) },
            onOpenDiff: { path in handleScopedOpenFile(path: path, line: nil, endLine: nil) },
            onNavigateAgent: { hId, aId in
                if let onNavigateAgent {
                    onNavigateAgent(hId, aId)
                } else {
                    store.selectAgent(hostId: hId, agentId: aId)
                }
            }
        )
    }

    @MainActor
    private func syncProjectionIfNeeded(force: Bool = false) {
        let nextKey = projectionKey
        if force || cachedProjectionKey != nextKey {
            cachedRows = computeFlattenedRows()
            cachedProjectionKey = nextKey
        }
    }

    @MainActor
    private func syncPermissionsIfNeeded(force: Bool = false) {
        let nextKey = permissionsKey
        if force || cachedPermissionsKey != nextKey {
            cachedPendingPermissionIds = Set(nextKey)
            cachedPermissionsKey = nextKey
        }
    }

    @MainActor
    private func syncHostDisplayNamesIfNeeded(force: Bool = false) {
        let nextKey = hostsKey
        if force || cachedHostsKey != nextKey {
            cachedHostDisplayNames = computeHostDisplayNames()
            cachedHostsKey = nextKey
        }
    }

    @MainActor
    private func syncActionsIfNeeded(force: Bool = false) {
        let nextKey = actionsScopeKey
        if force || cachedActions == nil || cachedActionsScopeKey != nextKey {
            cachedActions = buildActions()
            cachedActionsScopeKey = nextKey
        }
    }

    @MainActor
    private func scheduleInitialScroll(proxy: ScrollViewProxy) {
        initialScrollTask?.cancel()
        initialScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        }
    }

    private func handleScopedQuote(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let onQuoteIntoSteer {
            OrbitHaptics.trigger(.light)
            onQuoteIntoSteer(trimmed)
        } else {
            store.copyAssistantReply(trimmed)
        }
    }

    private func handleScopedOpenFile(path: String?, line: Int?, endLine: Int?) {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              !hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
        filePreviewRequest = ScopedStageFilePreviewRequest(
            hostId: hostId,
            cwd: activeCwd,
            path: resolved,
            line: line,
            endLine: endLine
        )
    }

    var body: some View {
        let currentProjectionKey = projectionKey
        let currentPermissionsKey = permissionsKey
        let currentHostsKey = hostsKey
        let currentActionsKey = actionsScopeKey
        let rows = cachedProjectionKey == currentProjectionKey ? cachedRows : computeFlattenedRows()
        let actions = (cachedActions != nil && cachedActionsScopeKey == currentActionsKey)
            ? (cachedActions ?? buildActions())
            : buildActions()
        let pendingPermIds = cachedPermissionsKey == currentPermissionsKey
            ? cachedPendingPermissionIds
            : Set(currentPermissionsKey)
        let hostNames = cachedHostsKey == currentHostsKey
            ? cachedHostDisplayNames
            : computeHostDisplayNames()

        ZStack(alignment: .bottom) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows, id: \.id) { row in
                            StageDisplayRowView(
                                row: row,
                                activeCwd: activeCwd,
                                selectedHostId: hostId,
                                isHostOnline: isHostOnline,
                                isActiveAgentTurnBusy: isLatestTurnActive,
                                expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                                expandFirstStepByDefault: store.expandFirstStepByDefault,
                                expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                                isPermissionLive: row.permissionContext.map { context in
                                    let targetHost = context.childHostId ?? hostId
                                    return pendingPermIds.contains(
                                        "\(targetHost)::\(context.childAgentId)::\(context.permissionRequestId)"
                                    )
                                } ?? false,
                                hostName: row.isPersonalAgentReport && hostNames.count > 1
                                    ? hostNames[row.reportSourceHostId ?? hostId]
                                    : nil,
                                delegatedPromptContext: delegatedPromptContext,
                                actions: actions,
                                expansionStore: expansionStore,
                                onRequestRewind: { _, _ in },
                                onOpenImageGallery: { presentation in
                                    imageGalleryPresentation = presentation
                                }
                            )
                            .equatable()
                            .id(row.id)
                        }

                        Color.clear
                            .frame(height: max(OrbitSpacing.lg, bottomInset))
                            .id(bottomAnchorId)
                            .onAppear {
                                isBottomAnchorVisible = true
                                if !isUserDragging {
                                    wasPinnedToBottom = true
                                }
                            }
                            .onDisappear {
                                isBottomAnchorVisible = false
                                if isUserDragging {
                                    wasPinnedToBottom = false
                                }
                            }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.sm)
                }
                .id(scopeKey)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .updating($isUserDragging) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            if value.translation.height > 12 {
                                wasPinnedToBottom = false
                                initialScrollTask?.cancel()
                            }
                        }
                        .onEnded { _ in
                            if isBottomAnchorVisible {
                                wasPinnedToBottom = true
                            }
                        }
                )
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    syncProjectionIfNeeded(force: true)
                    syncPermissionsIfNeeded(force: true)
                    syncHostDisplayNamesIfNeeded(force: true)
                    syncActionsIfNeeded(force: true)
                    wasPinnedToBottom = true
                    isBottomAnchorVisible = true
                    scheduleInitialScroll(proxy: proxy)
                }
                .onDisappear {
                    initialScrollTask?.cancel()
                    initialScrollTask = nil
                }
                .onChange(of: currentProjectionKey) { _ in
                    syncProjectionIfNeeded()
                }
                .onChange(of: currentPermissionsKey) { _ in
                    syncPermissionsIfNeeded()
                }
                .onChange(of: currentHostsKey) { _ in
                    syncHostDisplayNamesIfNeeded()
                }
                .onChange(of: currentActionsKey) { _ in
                    syncActionsIfNeeded()
                }
                .onChange(of: scopeKey) { _ in
                    expansionStore.reset()
                    syncProjectionIfNeeded(force: true)
                    syncActionsIfNeeded(force: true)
                    wasPinnedToBottom = true
                    isBottomAnchorVisible = true
                    scheduleInitialScroll(proxy: proxy)
                }
                .onChange(of: contentRevisionToken) { _ in
                    guard wasPinnedToBottom, !isUserDragging else { return }
                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                }
                .overlay(alignment: .bottom) {
                    if !isBottomAnchorVisible && !rows.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.light)
                            wasPinnedToBottom = true
                            OrbitMotion.withResolvedAnimation(OrbitMotion.overlay, reduceMotion: reduceMotion) {
                                proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                            }
                        } label: {
                            ZStack {
                                if isLatestTurnActive {
                                    OrbitSpinnerRingView(color: palette.fgMuted, size: 26)
                                }
                                Image(systemName: "arrow.down")
                                    .font(OrbitTypography.iconSmall)
                                    .foregroundStyle(palette.fgPrimary)
                                    .accessibilityHidden(true)
                            }
                            .frame(width: 36, height: 36)
                            .orbitGlassSurface(
                                in: Circle(),
                                interactive: true,
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.borderDefault,
                                fallbackShadowOpacity: palette.isDark ? 0.24 : 0.10
                            )
                            .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, OrbitSpacing.xs)
                        .accessibilityLabel(OrbitL10n.tr("Scroll to latest"))
                    }
                }
            }
        }
        .sheet(item: $filePreviewRequest) { req in
            let storeRef = store
            ScopedStageFilePreviewSheet(
                request: req,
                readFile: { [weak storeRef] reqHostId, reqCwd, path in
                    guard let storeRef else {
                        return .failure(OrbitL10n.tr("Unable to load file"))
                    }
                    return await storeRef.readWorkspaceFileChunk(
                        hostId: reqHostId,
                        cwd: reqCwd,
                        path: path
                    )
                }
            )
            .environment(\.orbitPalette, palette)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $imageGalleryPresentation) { presentation in
            PromptImageGalleryView(
                presentation: presentation,
                reader: { reqHostId, reqCwd, path in
                    await actions.readWorkspaceFile(hostId: reqHostId, cwd: reqCwd, path: path)
                },
                onOpenFile: { path in
                    imageGalleryPresentation = nil
                    DispatchQueue.main.async {
                        actions.openWorkspaceFiles(initialPath: path, line: nil)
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
