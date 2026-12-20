import Foundation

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
        items: [FfiTimelineItem] = [],
        rawSummaryLabel: String,
        itemCount: Int,
        isThoughtOnly: Bool,
        thoughtDurationMs: Int64?,
        effectiveWorkDurationMs: Int64?,
        isWorkedOnlyFoldable: Bool
    ) -> (label: String, includesDuration: Bool) {
        if isThoughtOnly {
            let thoughtCount = items.isEmpty
                ? max(1, itemCount)
                : max(1, items.reduce(0) { acc, item in
                    if case .assistantThinking = item { return acc + 1 }
                    return acc
                })
            return OrbitFormatters.formatThoughtSummaryLabel(
                durationMs: thoughtDurationMs,
                thoughtCount: thoughtCount
            )
        }
        if isWorkedOnlyFoldable, let ms = effectiveWorkDurationMs, ms >= 1000 {
            return (OrbitL10n.fmt("Worked for %@", OrbitFormatters.formatStageDuration(ms)), true)
        }
        if !items.isEmpty, !OrbitL10n.isEnglish {
            let localized = OrbitStageLocalization.summarizeWorkChunk(
                items: items,
                thoughtDurationMs: thoughtDurationMs
            )
            if !localized.label.isEmpty {
                return (localized.label, localized.includesDuration)
            }
        }
        let trimmed = rawSummaryLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return (OrbitStageLocalization.localizeKnownSummaryFallback(trimmed), false)
        }
        if let ms = effectiveWorkDurationMs, ms >= 1000 {
            return (OrbitL10n.fmt("Worked for %@", OrbitFormatters.formatStageDuration(ms)), true)
        }
        if isWorkedOnlyFoldable {
            return (OrbitL10n.tr("Worked"), false)
        }
        let fallback = OrbitL10n.tr("Completed steps")
        return (fallback, false)
    }

    static func settledSummaryLabel(
        items: [FfiTimelineItem] = [],
        rawSummaryLabel: String,
        itemCount: Int,
        isThoughtOnly: Bool,
        thoughtDurationMs: Int64?,
        effectiveWorkDurationMs: Int64?,
        isWorkedOnlyFoldable: Bool
    ) -> String {
        settledSummary(
            items: items,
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
