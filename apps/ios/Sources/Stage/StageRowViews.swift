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

// MARK: - Stage Localization & Semantic Icon Parity (Desktop Mirror)

enum OrbitStageLocalization {
    static func trailingActivityLabel(
        rawSegments: [FfiTurnLiveSegment],
        isTurnActive: Bool,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool
    ) -> String? {
        let lastKind: OrbitStageParityLogic.LastLiveSegmentKind = {
            switch rawSegments.last {
            case .none:
                return .none
            case let .assistantMessage(_, item):
                if case let .assistantMessage(_, _, _, isMsgStreaming, _, _) = item {
                    return .assistantMessage(isStreaming: isMsgStreaming)
                }
                return .assistantMessage(isStreaming: false)
            case .agentMessage:
                return .agentMessage
            case .notice:
                return .notice
            case let .wakeup(_, label):
                return .wakeup(label: label)
            case let .compaction(key, label):
                return OrbitStageParityLogic.isLiveCompactionSegment(key: key, label: label)
                    ? .liveCompaction
                    : .compaction
            case .stepGroup:
                return .stepGroup
            }
        }()

        guard let resolution = OrbitStageParityLogic.resolveTrailingActivity(
            isTurnActive: isTurnActive,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            agentStatusLabel: agentStatusLabel,
            lastSegment: lastKind
        ) else {
            return nil
        }

        switch resolution {
        case .working:
            return OrbitL10n.tr("Working…")
        case .thinking:
            return OrbitL10n.tr("Thinking…")
        case let .customStatus(raw):
            return localizeKnownStatusWithEllipsis(raw)
        }
    }

    static func toolIconSemantic(
        descriptor: FfiToolStepDescriptor?,
        detail: FfiToolCallDetail,
        summaryTitle: String
    ) -> OrbitStageParityLogic.StageToolIconSemantic {
        if let iconKind = descriptor?.iconKind {
            switch iconKind {
            case .shell:
                return .shell
            case .fileRead:
                return .fileRead
            case .fileCreate:
                return .fileCreate
            case .fileEdit:
                return .fileEdit
            case .searchText:
                return .searchText
            case .searchFiles:
                return .searchFiles
            case .web:
                return .web
            case .subagent:
                return .subagent
            case .timer:
                return .timer
            case .message:
                return .message
            case .plan:
                return .plan
            case .mcp:
                return .mcp
            case .generic:
                if case let .generic(toolName, argumentsJson) = detail {
                    if OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                        return .timer
                    }
                    if let sub = OrbitStageParityLogic.classifyGenericSubagentTool(toolName) {
                        return sub == .dispatch ? .subagent : .message
                    }
                    if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                        return .subagent
                    }
                }
                return .generic
            }
        }

        switch detail {
        case .shell:
            return .shell
        case .fileRead:
            return .fileRead
        case let .fileEdit(_, unifiedDiff):
            return OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
                ? .fileCreate
                : .fileEdit
        case let .search(query, _):
            switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle) {
            case .web: return .web
            case .glob: return .searchFiles
            case .grep: return .searchText
            }
        case .subagent:
            return .subagent
        case let .generic(toolName, argumentsJson):
            if OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                return .timer
            }
            if let sub = OrbitStageParityLogic.classifyGenericSubagentTool(toolName) {
                return sub == .dispatch ? .subagent : .message
            }
            if OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) != nil {
                return .subagent
            }
            return .generic
        }
    }

    static func toolIconSymbol(
        descriptor: FfiToolStepDescriptor?,
        detail: FfiToolCallDetail,
        summaryTitle: String
    ) -> String {
        OrbitStageParityLogic.sfSymbolName(
            for: toolIconSemantic(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)
        )
    }

    /// Mirrors Desktop `TurnActivityDisclosure`: picks the last running `toolCall`, else the tail `toolCall`,
    /// returning `nil` when thinking/empty so the caller shows pulsing `brain`.
    static func activeLiveToolIconSymbol(in items: [FfiTimelineItem]) -> String? {
        guard !items.isEmpty else { return nil }
        for item in items.reversed() {
            if case let .toolCall(_, _, status, summaryTitle, _, detail, descriptor, _, _) = item,
               (descriptor?.isRunning ?? (status == .running)) {
                return toolIconSymbol(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)
            }
        }
        if case let .toolCall(_, _, _, summaryTitle, _, detail, descriptor, _, _)? = items.last {
            return toolIconSymbol(descriptor: descriptor, detail: detail, summaryTitle: summaryTitle)
        }
        return nil
    }

    static func formatTimerToolLabel(_ parsed: OrbitStageParityLogic.ParsedTimerToolCall) -> String {
        switch parsed.action {
        case .cancel:
            return OrbitL10n.tr("Canceled timer")
        case .list:
            return OrbitL10n.tr("Listed timers")
        case .create:
            if let cron = parsed.cronExpression {
                return OrbitL10n.fmt("Scheduled (%@)", cron)
            }
            if let seconds = parsed.durationSeconds {
                let ms = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: seconds)
                return OrbitL10n.fmt("Timer (%@)", OrbitFormatters.formatStageDuration(ms))
            }
            return OrbitL10n.tr("Armed timer")
        }
    }

    static func localizedLiveStepLabel(
        items: [FfiTimelineItem],
        rawLiveLabel: String,
        fallbackLiveLabel: String
    ) -> String {
        if !items.isEmpty {
            let activeTail: FfiTimelineItem? = items.last(where: { item in
                if case let .toolCall(_, _, status, _, _, _, descriptor, _, _) = item {
                    return descriptor?.isRunning ?? (status == .running)
                }
                return false
            }) ?? items.last(where: { item in
                switch item {
                case let .permissionRequest(_, _, _, _, _, _, resolvedDecision, _, _, _, _):
                    return resolvedDecision == nil
                case let .questionRequest(_, _, _, resolvedAnswers, _):
                    return resolvedAnswers == nil
                default:
                    return false
                }
            }) ?? items.last(where: { item in
                switch item {
                case .toolCall, .assistantThinking:
                    return true
                default:
                    return false
                }
            }) ?? items.last

            let isTimerTail: Bool = {
                guard case let .toolCall(_, _, _, _, _, .generic(toolName, args), _, _, _)? = activeTail else {
                    return false
                }
                return OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: args) != nil
            }()

            if !OrbitL10n.isEnglish || isTimerTail {
                return buildLiveStepStatus(activeTail)
            }
        }

        let trimmedRaw = rawLiveLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRaw.isEmpty {
            return localizeKnownLiveFallback(trimmedRaw)
        }
        let trimmedFallback = fallbackLiveLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFallback.isEmpty {
            return localizeKnownLiveFallback(trimmedFallback)
        }
        return OrbitL10n.tr("Working…")
    }

    private static func buildLiveStepStatus(_ item: FfiTimelineItem?) -> String {
        guard let item else { return OrbitL10n.tr("Working…") }
        switch item {
        case .assistantThinking:
            return OrbitL10n.tr("Thinking…")
        case let .toolCall(_, _, _, summaryTitle, _, detail, _, _, _):
            switch detail {
            case let .fileRead(path, _, _):
                let name = OrbitStageParityLogic.basenameOfPath(path)
                return name.isEmpty
                    ? OrbitL10n.tr("Reading a file…")
                    : OrbitL10n.fmt("Reading %@…", name)
            case let .fileEdit(path, unifiedDiff):
                let isCreate = OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
                let name = OrbitStageParityLogic.basenameOfPath(path)
                if name.isEmpty {
                    return isCreate ? OrbitL10n.tr("Creating a file…") : OrbitL10n.tr("Editing a file…")
                }
                return isCreate
                    ? OrbitL10n.fmt("Creating %@…", name)
                    : OrbitL10n.fmt("Editing %@…", name)
            case let .search(query, _):
                switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle) {
                case .web:
                    return "\(OrbitL10n.tr("Searching the web"))…"
                case .glob:
                    return "\(OrbitL10n.tr("Looking for files"))…"
                case .grep:
                    let cleanQ = query
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .split(whereSeparator: { $0.isWhitespace })
                        .joined(separator: " ")
                    if !cleanQ.isEmpty && cleanQ.count <= 28 {
                        return OrbitL10n.fmt("Searching \"%@\"…", cleanQ)
                    }
                    return OrbitL10n.tr("Searching files…")
                }
            case let .shell(command, _, _, _):
                let firstLine = command
                    .components(separatedBy: .newlines)
                    .map { line in
                        line
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .split(whereSeparator: { $0.isWhitespace })
                            .joined(separator: " ")
                    }
                    .first(where: { !$0.isEmpty }) ?? ""
                guard !firstLine.isEmpty else {
                    return OrbitL10n.tr("Running a command…")
                }
                var shortCmd = String(firstLine.prefix(36)).trimmingCharacters(in: .whitespaces)
                if shortCmd.hasSuffix("…") {
                    shortCmd.removeLast()
                }
                return OrbitL10n.fmt("Running %@…", shortCmd)
            case let .subagent(_, role, _):
                let cleanRole = role
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: { $0.isWhitespace })
                    .joined(separator: " ")
                if !cleanRole.isEmpty && cleanRole.count <= 28 {
                    return OrbitL10n.fmt("Running %@…", cleanRole)
                }
                return "\(OrbitL10n.tr("Running subagent"))…"
            case let .generic(toolName, argumentsJson):
                if let parsedTimer = OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                    return formatTimerToolLabel(parsedTimer)
                }
                if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                    let base = waitCount <= 1
                        ? OrbitL10n.tr("Waiting for subagent")
                        : OrbitL10n.fmt("Waiting for %d subagents", waitCount)
                    return "\(base)…"
                }
                let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
                let trimmedTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let server = parsed.serverName, !server.isEmpty {
                    return OrbitL10n.fmt("Using %@…", server)
                }
                if !trimmedTool.isEmpty && !parsed.displayLabel.isEmpty {
                    return OrbitL10n.fmt("Using %@…", parsed.displayLabel)
                }
                return OrbitL10n.tr("Using a tool…")
            }
        case let .permissionRequest(_, _, _, _, _, _, resolvedDecision, _, _, _, _):
            return resolvedDecision == nil ? OrbitL10n.tr("Waiting for approval…") : OrbitL10n.tr("Thinking…")
        case let .questionRequest(_, _, _, resolvedAnswers, _):
            return resolvedAnswers == nil ? OrbitL10n.tr("Waiting for answer…") : OrbitL10n.tr("Thinking…")
        default:
            return OrbitL10n.tr("Working…")
        }
    }

    private struct WorkToolCallInfo {
        let status: FfiToolStatus
        let summaryTitle: String
        let detail: FfiToolCallDetail
    }

    static func summarizeWorkChunk(
        items: [FfiTimelineItem],
        thoughtDurationMs: Int64?
    ) -> (label: String, labelIncludesFailure: Bool, includesDuration: Bool) {
        var toolCalls: [WorkToolCallInfo] = []
        var thoughtCount = 0
        var narrationCount = 0
        var permissionCount = 0
        var questionCount = 0

        for item in items {
            switch item {
            case .assistantThinking:
                thoughtCount += 1
            case let .assistantMessage(_, _, text, _, _, _):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    narrationCount += 1
                }
            case .permissionRequest:
                permissionCount += 1
            case .questionRequest:
                questionCount += 1
            case let .toolCall(_, _, status, summaryTitle, _, detail, _, _, _):
                toolCalls.append(WorkToolCallInfo(status: status, summaryTitle: summaryTitle, detail: detail))
            default:
                break
            }
        }

        if toolCalls.isEmpty {
            if thoughtCount > 0 {
                let thought = OrbitFormatters.formatThoughtSummaryLabel(
                    durationMs: thoughtDurationMs,
                    thoughtCount: thoughtCount
                )
                return (thought.label, false, thought.includesDuration)
            }
            if questionCount > 0 {
                let lbl = questionCount == 1
                    ? OrbitL10n.tr("Asked a question")
                    : OrbitL10n.fmt("Asked %d questions", questionCount)
                return (lbl, false, false)
            }
            if permissionCount > 0 {
                return (OrbitL10n.tr("Checked permissions"), false, false)
            }
            if narrationCount > 0 {
                let lbl = narrationCount == 1
                    ? OrbitL10n.fmt("%d note", narrationCount)
                    : OrbitL10n.fmt("%d notes", narrationCount)
                return (lbl, false, false)
            }
            return (OrbitL10n.tr("Completed steps"), false, false)
        }

        if toolCalls.count == 1 {
            let single = summarizeSingleToolCall(toolCalls[0])
            return (single.0, single.1, false)
        }

        var deniedCount = 0
        var firstSeen: [String: Int] = [:]
        var seenOrder = 0
        func markSeen(_ key: String) {
            if firstSeen[key] == nil {
                firstSeen[key] = seenOrder
                seenOrder += 1
            }
        }
        func pushUnique(_ list: inout [String], _ value: String) {
            if !list.contains(value) { list.append(value) }
        }

        var editedPaths: [String] = []
        var editPathless = 0
        var editCalls = 0
        var createdPaths: [String] = []
        var createPathless = 0
        var createCalls = 0
        var readPaths: [String] = []
        var readPathless = 0
        var readCalls = 0
        var grepCount = 0
        var globCount = 0
        var webSearchCount = 0
        var commandCount = 0
        var subagentCount = 0
        var mcpServers: [String] = []
        var mcpCallCount = 0
        var otherToolCount = 0

        for tc in toolCalls {
            if tc.status == .denied { deniedCount += 1 }
            switch tc.detail {
            case let .fileEdit(path, unifiedDiff):
                let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                if OrbitStageParityLogic.isFileCreate(summaryTitle: tc.summaryTitle, unifiedDiff: unifiedDiff) {
                    markSeen("create")
                    createCalls += 1
                    if cleanPath.isEmpty { createPathless += 1 } else { pushUnique(&createdPaths, cleanPath) }
                } else {
                    markSeen("edit")
                    editCalls += 1
                    if cleanPath.isEmpty { editPathless += 1 } else { pushUnique(&editedPaths, cleanPath) }
                }
            case let .fileRead(path, _, _):
                markSeen("explore")
                readCalls += 1
                let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleanPath.isEmpty { readPathless += 1 } else { pushUnique(&readPaths, cleanPath) }
            case let .search(query, _):
                switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: tc.summaryTitle) {
                case .web:
                    markSeen("search_web")
                    webSearchCount += 1
                case .glob:
                    markSeen("explore")
                    globCount += 1
                case .grep:
                    markSeen("explore")
                    grepCount += 1
                }
            case .shell:
                markSeen("shell")
                commandCount += 1
            case .subagent:
                markSeen("subagent")
                subagentCount += 1
            case let .generic(toolName, _):
                let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
                if let server = parsed.serverName, !server.isEmpty {
                    markSeen("mcp")
                    mcpCallCount += 1
                    pushUnique(&mcpServers, server)
                } else {
                    markSeen("other")
                    otherToolCount += 1
                }
            }
        }

        if deniedCount == toolCalls.count {
            return (OrbitL10n.tr("You declined"), true, false)
        }

        struct Bucket {
            let label: String
            let tier: Int
            let rawCallCount: Int
            let firstOrder: Int
        }

        let isSoleCategory = firstSeen.count == 1
        var buckets: [Bucket] = []

        let editedFileCount = editedPaths.count + editPathless
        if editedFileCount > 0 {
            let soleName = isSoleCategory && editedPaths.count == 1
                ? OrbitStageParityLogic.basenameOfPath(editedPaths[0])
                : ""
            let lbl = !soleName.isEmpty
                ? OrbitL10n.fmt("Edited %@", soleName)
                : (editedFileCount == 1 ? OrbitL10n.tr("Edited a file") : OrbitL10n.tr("Edited files"))
            buckets.append(Bucket(label: lbl, tier: 1, rawCallCount: editCalls, firstOrder: firstSeen["edit"] ?? 0))
        }

        let createdFileCount = createdPaths.count + createPathless
        if createdFileCount > 0 {
            let soleName = isSoleCategory && createdPaths.count == 1
                ? OrbitStageParityLogic.basenameOfPath(createdPaths[0])
                : ""
            let lbl = !soleName.isEmpty
                ? OrbitL10n.fmt("Created %@", soleName)
                : (createdFileCount == 1 ? OrbitL10n.tr("Created a file") : OrbitL10n.tr("Created files"))
            buckets.append(Bucket(label: lbl, tier: 1, rawCallCount: createCalls, firstOrder: firstSeen["create"] ?? 0))
        }

        if subagentCount > 0 {
            let lbl = subagentCount == 1 ? OrbitL10n.tr("Ran an agent") : OrbitL10n.tr("Ran agents")
            buckets.append(Bucket(label: lbl, tier: 2, rawCallCount: subagentCount, firstOrder: firstSeen["subagent"] ?? 0))
        }

        if !mcpServers.isEmpty {
            let lbl = mcpServers.count == 1
                ? OrbitL10n.fmt("Used %@ integration", mcpServers[0])
                : OrbitL10n.tr("Used integrations")
            buckets.append(Bucket(label: lbl, tier: 2, rawCallCount: mcpCallCount, firstOrder: firstSeen["mcp"] ?? 0))
        }

        let readFileCount = readPaths.count + readPathless
        if readFileCount > 0 || grepCount > 0 || globCount > 0 {
            let exploreCalls = readCalls + grepCount + globCount
            let exploreLabel: String
            if readFileCount > 0 {
                let soleName = isSoleCategory && readPaths.count == 1 && grepCount == 0 && globCount == 0
                    ? OrbitStageParityLogic.basenameOfPath(readPaths[0])
                    : ""
                if !soleName.isEmpty {
                    exploreLabel = OrbitL10n.fmt("Read %@", soleName)
                } else if readFileCount == 1 && grepCount == 0 && globCount == 0 {
                    exploreLabel = OrbitL10n.tr("Read a file")
                } else {
                    exploreLabel = OrbitL10n.tr("Read files")
                }
            } else if grepCount > 0 {
                exploreLabel = OrbitL10n.tr("Searched files")
            } else {
                exploreLabel = OrbitL10n.tr("Looked for files")
            }
            buckets.append(Bucket(label: exploreLabel, tier: 3, rawCallCount: exploreCalls, firstOrder: firstSeen["explore"] ?? 0))
        }

        if webSearchCount > 0 {
            buckets.append(Bucket(label: OrbitL10n.tr("Searched the web"), tier: 3, rawCallCount: webSearchCount, firstOrder: firstSeen["search_web"] ?? 0))
        }

        if commandCount > 0 {
            let lbl = commandCount == 1 ? OrbitL10n.tr("Ran a command") : OrbitL10n.tr("Ran commands")
            buckets.append(Bucket(label: lbl, tier: 4, rawCallCount: commandCount, firstOrder: firstSeen["shell"] ?? 0))
        }

        if otherToolCount > 0 {
            let lbl = otherToolCount == 1 ? OrbitL10n.tr("Used a tool") : OrbitL10n.tr("Used tools")
            buckets.append(Bucket(label: lbl, tier: 4, rawCallCount: otherToolCount, firstOrder: firstSeen["other"] ?? 0))
        }

        buckets.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.rawCallCount != b.rawCallCount { return a.rawCallCount > b.rawCallCount }
            return a.firstOrder < b.firstOrder
        }

        let isEnglish = OrbitL10n.isEnglish
        let joined = buckets.enumerated().map { idx, bucket -> String in
            if idx == 0 || !isEnglish || bucket.label.isEmpty {
                return bucket.label
            }
            return bucket.label.prefix(1).lowercased() + bucket.label.dropFirst()
        }.joined(separator: isEnglish ? ", " : "、")

        return (joined.isEmpty ? OrbitL10n.tr("Used tools") : joined, false, false)
    }

    private static func summarizeSingleToolCall(_ tc: WorkToolCallInfo) -> (String, Bool) {
        if tc.status == .denied {
            if case .shell = tc.detail {
                return (OrbitL10n.tr("Stopped running the command"), true)
            }
            return (OrbitL10n.tr("You declined"), true)
        }
        let failed = tc.status == .failed
        func withFailed(_ base: String) -> (String, Bool) {
            failed ? (OrbitL10n.fmt("%@ (failed)", base), true) : (base, false)
        }

        switch tc.detail {
        case let .fileRead(path, _, _):
            let name = OrbitStageParityLogic.basenameOfPath(path)
            return withFailed(name.isEmpty ? OrbitL10n.tr("Read a file") : OrbitL10n.fmt("Read %@", name))
        case let .fileEdit(path, unifiedDiff):
            let isCreate = OrbitStageParityLogic.isFileCreate(summaryTitle: tc.summaryTitle, unifiedDiff: unifiedDiff)
            let name = OrbitStageParityLogic.basenameOfPath(path)
            if name.isEmpty {
                return withFailed(isCreate ? OrbitL10n.tr("Created a file") : OrbitL10n.tr("Edited a file"))
            }
            return withFailed(isCreate ? OrbitL10n.fmt("Created %@", name) : OrbitL10n.fmt("Edited %@", name))
        case let .search(query, _):
            switch OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: tc.summaryTitle) {
            case .web:
                return failed ? (OrbitL10n.tr("Failed to search the web"), true) : (OrbitL10n.tr("Searched the web"), false)
            case .glob:
                return withFailed(OrbitL10n.tr("Looked for files"))
            case .grep:
                return withFailed(OrbitL10n.tr("Searched files"))
            }
        case .shell:
            return failed ? (OrbitL10n.tr("Command failed"), true) : (OrbitL10n.tr("Ran a command"), false)
        case .subagent:
            return withFailed(OrbitL10n.tr("Ran an agent"))
        case let .generic(toolName, argumentsJson):
            if let parsedTimer = OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                return withFailed(formatTimerToolLabel(parsedTimer))
            }
            if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                let lbl = failed
                    ? OrbitL10n.tr("Subagent wait failed")
                    : (waitCount <= 1
                        ? OrbitL10n.tr("Waited for subagent")
                        : OrbitL10n.fmt("Waited for %d subagents", waitCount))
                return (lbl, failed)
            }
            let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
            if let server = parsed.serverName, !server.isEmpty {
                return withFailed(OrbitL10n.fmt("Used %@ integration", server))
            }
            if !parsed.displayLabel.isEmpty && parsed.displayLabel != "Tool" {
                return withFailed(OrbitL10n.fmt("Used %@", parsed.displayLabel))
            }
            return failed ? (OrbitL10n.tr("Failed"), true) : (OrbitL10n.tr("Used a tool"), false)
        }
    }

    /// Mirrors Desktop `describeToolStep`: consumes Rust core's precomputed descriptor verbatim in English
    /// (except structured timer tools), and formats localized verbs/meta in non-English locales.
    static func localizedToolStep(
        status: FfiToolStatus,
        isRunning: Bool,
        isFailed: Bool,
        isDenied: Bool,
        summaryTitle: String,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        cwd: String
    ) -> (verb: String, target: String, secondaryMeta: String?) {
        if OrbitL10n.isEnglish, let descriptor, descriptor.iconKind != .timer {
            return (descriptor.verb, descriptor.target, descriptor.secondaryMeta)
        }

        switch detail {
        case let .fileRead(path, startLine, endLine):
            let rel: String = {
                if let dTarget = descriptor?.target, !dTarget.isEmpty, dTarget != "file" {
                    return dTarget
                }
                let stripped = OrbitFormatters.stripWorkspacePrefix(path, cwd: cwd)
                return stripped.isEmpty ? OrbitL10n.tr("stage.file", defaultValue: "file") : stripped
            }()
            let range: String? = {
                if let s = startLine, let e = endLine, s > 0, e > 0 {
                    return "L\(s)–\(e)"
                }
                if let s = startLine, s > 0 {
                    return OrbitL10n.fmt("from L%d", Int(s))
                }
                return nil
            }()
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Declined read")
            } else if isFailed {
                verb = OrbitL10n.tr("Couldn't read")
            } else if isRunning {
                verb = OrbitL10n.tr("Reading")
            } else {
                verb = OrbitL10n.tr("overview.fileActionRead", defaultValue: "Read")
            }
            return (verb, rel, range)

        case let .fileEdit(path, unifiedDiff):
            let isCreate = descriptor?.kind == .fileCreate
                || OrbitStageParityLogic.isFileCreate(summaryTitle: summaryTitle, unifiedDiff: unifiedDiff)
            let rel: String = {
                if let dTarget = descriptor?.target, !dTarget.isEmpty, dTarget != "file" {
                    return dTarget
                }
                let stripped = OrbitFormatters.stripWorkspacePrefix(path, cwd: cwd)
                return stripped.isEmpty ? OrbitL10n.tr("stage.file", defaultValue: "file") : stripped
            }()
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Declined edit")
            } else if isFailed {
                verb = isCreate ? OrbitL10n.tr("Failed to create") : OrbitL10n.tr("Failed to edit")
            } else if isRunning {
                verb = isCreate ? OrbitL10n.tr("Creating") : OrbitL10n.tr("Editing")
            } else {
                verb = isCreate
                    ? OrbitL10n.tr("overview.fileActionCreated", defaultValue: "Created")
                    : OrbitL10n.tr("overview.fileActionEdited", defaultValue: "Edited")
            }
            return (verb, rel, nil)

        case let .search(query, scope):
            let sub = OrbitStageParityLogic.classifySearchTool(query: query, summaryTitle: summaryTitle)
            let verb: String
            switch sub {
            case .web:
                verb = isFailed
                    ? OrbitL10n.tr("Failed to search the web")
                    : (isRunning ? OrbitL10n.tr("Searching the web") : OrbitL10n.tr("Searched the web"))
            case .glob:
                verb = isFailed
                    ? OrbitL10n.tr("Failed to find files")
                    : (isRunning ? OrbitL10n.tr("Looking for files") : OrbitL10n.tr("Looked for files"))
            case .grep:
                verb = isFailed
                    ? OrbitL10n.tr("Search failed")
                    : (isRunning ? OrbitL10n.tr("Searching") : OrbitL10n.tr("Searched"))
            }
            let scopeMeta: String? = {
                guard let scope = scope?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty else {
                    return nil
                }
                let rel = OrbitFormatters.stripWorkspacePrefix(scope, cwd: cwd)
                return rel.isEmpty ? nil : OrbitL10n.fmt("in %@", rel)
            }()
            return (verb, query, scopeMeta)

        case let .shell(command, _, _, _):
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Stopped running the command")
            } else if isFailed {
                verb = OrbitL10n.tr("Command failed")
            } else if isRunning {
                verb = OrbitL10n.tr("Running")
            } else {
                verb = OrbitL10n.tr("Ran")
            }
            let target = command.isEmpty ? OrbitL10n.tr("command") : command
            return (verb, target, nil)

        case let .subagent(_, role, promptPreview):
            let verb: String
            if isDenied {
                verb = OrbitL10n.tr("Stopped subagent")
            } else if isFailed {
                verb = OrbitL10n.tr("Subagent failed")
            } else if isRunning {
                verb = OrbitL10n.tr("Running subagent")
            } else {
                verb = OrbitL10n.tr("Ran subagent")
            }
            let target = !role.isEmpty ? role : promptPreview
            return (verb, target, nil)

        case let .generic(toolName, argumentsJson):
            if let waitCount = OrbitStageParityLogic.parseWaitAgentsToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                let verb: String
                if isDenied {
                    verb = OrbitL10n.tr("Canceled subagent wait")
                } else if isFailed {
                    verb = OrbitL10n.tr("Subagent wait failed")
                } else if isRunning {
                    verb = waitCount <= 1
                        ? OrbitL10n.tr("Waiting for subagent")
                        : OrbitL10n.fmt("Waiting for %d subagents", waitCount)
                } else {
                    verb = waitCount <= 1
                        ? OrbitL10n.tr("Waited for subagent")
                        : OrbitL10n.fmt("Waited for %d subagents", waitCount)
                }
                return (verb, "", nil)
            }

            if let parsedTimer = OrbitStageParityLogic.parseTimerToolCall(toolName: toolName, argumentsJson: argumentsJson) {
                let base = formatTimerToolLabel(parsedTimer)
                let verb: String
                if isDenied {
                    verb = OrbitL10n.fmt("Declined %@", base)
                } else if isFailed {
                    verb = OrbitL10n.fmt("%@ failed", base)
                } else {
                    verb = base
                }
                return (verb, "", nil)
            }

            let trimmedTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedToolKey = trimmedTool
                .lowercased()
                .replacingOccurrences(of: "default_api:", with: "")
                .replacingOccurrences(of: "-", with: "_")
            if normalizedToolKey == "update_steps"
                || normalizedToolKey == "todowrite"
                || normalizedToolKey == "todo_write"
                || normalizedToolKey == "update_plan"
                || summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("Run update steps") == .orderedSame {
                let verb: String
                if isDenied {
                    verb = OrbitL10n.tr("Declined plan update")
                } else if isFailed {
                    verb = OrbitL10n.tr("Plan update failed")
                } else if isRunning {
                    verb = OrbitL10n.tr("Updating steps")
                } else {
                    verb = OrbitL10n.tr("Updated steps")
                }
                return (verb, "", nil)
            }

            let parsed = OrbitStageParityLogic.parseGenericToolName(toolName)
            let rawTitle = summaryTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let target: String = {
                if !rawTitle.isEmpty,
                   rawTitle.caseInsensitiveCompare(trimmedTool) != .orderedSame,
                   rawTitle.caseInsensitiveCompare(parsed.displayLabel) != .orderedSame {
                    return rawTitle
                }
                return ""
            }()
            let tool = trimmedTool.isEmpty ? OrbitL10n.tr("Tool") : parsed.displayLabel
            let verb: String
            if isDenied {
                verb = OrbitL10n.fmt("Declined %@", tool)
            } else if isFailed {
                verb = OrbitL10n.fmt("%@ failed", tool)
            } else {
                verb = tool
            }
            return (verb, target, nil)
        }
    }

    static func localizeCompactionLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return OrbitL10n.tr("Context compacted")
        }
        if trimmed == "Compacting context…" || trimmed == "Compacting context..." {
            return OrbitL10n.tr("Compacting context…")
        }
        let prefixes: [(String, String)] = [
            ("Context compacted for summary handoff on the next turn", OrbitL10n.tr("Context compacted for next turn")),
            ("Context compacted automatically", OrbitL10n.tr("Context compacted automatically")),
            ("Context compacted for next turn", OrbitL10n.tr("Context compacted for next turn")),
            ("Context compacted", OrbitL10n.tr("Context compacted")),
        ]
        for (enPrefix, localized) in prefixes {
            if trimmed == enPrefix {
                return localized
            }
            if trimmed.hasPrefix(enPrefix) {
                let rest = String(trimmed.dropFirst(enPrefix.count))
                return "\(localized)\(rest)"
            }
        }
        return trimmed
    }

    static func localizeWakeupLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return OrbitL10n.tr("Resumed")
        }
        switch trimmed {
        case "Heartbeat wakeup":
            return OrbitL10n.tr("Heartbeat wakeup")
        case "Resumed from background task":
            return OrbitL10n.tr("Resumed from background task")
        default:
            if trimmed.hasPrefix("Resumed from ") {
                let source = String(trimmed.dropFirst("Resumed from ".count))
                return OrbitL10n.fmt("Resumed from %@", OrbitL10n.tr(source))
            }
            return OrbitL10n.tr(trimmed)
        }
    }

    private static func localizeKnownStatusWithEllipsis(_ raw: String) -> String {
        let hasEllipsis = raw.hasSuffix("…")
        let base = hasEllipsis ? String(raw.dropLast()) : raw
        let localized = localizeWakeupLabel(base)
        return localized.hasSuffix("…") ? localized : "\(localized)…"
    }

    private static func localizeKnownLiveFallback(_ raw: String) -> String {
        switch raw {
        case "Working…", "Working...":
            return OrbitL10n.tr("Working…")
        case "Thinking…", "Thinking...":
            return OrbitL10n.tr("Thinking…")
        case "Running a command…":
            return OrbitL10n.tr("Running a command…")
        case "Reading a file…":
            return OrbitL10n.tr("Reading a file…")
        case "Editing a file…":
            return OrbitL10n.tr("Editing a file…")
        case "Creating a file…":
            return OrbitL10n.tr("Creating a file…")
        case "Searching files…":
            return OrbitL10n.tr("Searching files…")
        case "Using a tool…":
            return OrbitL10n.tr("Using a tool…")
        default:
            return raw
        }
    }

    static func localizeKnownSummaryFallback(_ raw: String) -> String {
        switch raw {
        case "Worked":
            return OrbitL10n.tr("Worked")
        case "Completed steps":
            return OrbitL10n.tr("Completed steps")
        case "Thought about it":
            return OrbitL10n.tr("Thought about it")
        case "Thought process":
            return OrbitL10n.tr("Thought process")
        case "Ran a command":
            return OrbitL10n.tr("Ran a command")
        case "Ran commands":
            return OrbitL10n.tr("Ran commands")
        case "Read a file":
            return OrbitL10n.tr("Read a file")
        case "Read files":
            return OrbitL10n.tr("Read files")
        case "Edited a file":
            return OrbitL10n.tr("Edited a file")
        case "Edited files":
            return OrbitL10n.tr("Edited files")
        case "Created a file":
            return OrbitL10n.tr("Created a file")
        case "Created files":
            return OrbitL10n.tr("Created files")
        case "Searched files":
            return OrbitL10n.tr("Searched files")
        case "Searched the web":
            return OrbitL10n.tr("Searched the web")
        case "Looked for files":
            return OrbitL10n.tr("Looked for files")
        case "Ran an agent":
            return OrbitL10n.tr("Ran an agent")
        case "Ran agents":
            return OrbitL10n.tr("Ran agents")
        case "Used a tool":
            return OrbitL10n.tr("Used a tool")
        case "Used tools":
            return OrbitL10n.tr("Used tools")
        case "Used integrations":
            return OrbitL10n.tr("Used integrations")
        case "Checked permissions":
            return OrbitL10n.tr("Checked permissions")
        case "Asked a question":
            return OrbitL10n.tr("Asked a question")
        case "You declined":
            return OrbitL10n.tr("You declined")
        case "Command failed":
            return OrbitL10n.tr("Command failed")
        case "Stopped running the command":
            return OrbitL10n.tr("Stopped running the command")
        default:
            return raw
        }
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
        foldHint: FfiTurnFoldHint?,
        itemsDigest: UInt64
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
        isStreaming: Bool,
        contentHash: String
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
    case liveCompaction(
        startedAtMs: Int64?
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
            .stepGroup(lId, lItems, lSummary, lLabel, lDur, lIncDur, lFail, lFbLabel, lFbDetail, lStart, lLatest, lMode, lKeepOpen, lAutoCand, lLive, lDiff, lFirstStep, lFirstTurn, lHint, lDigest),
            .stepGroup(rId, rItems, rSummary, rLabel, rDur, rIncDur, rFail, rFbLabel, rFbDetail, rStart, rLatest, rMode, rKeepOpen, rAutoCand, rLive, rDiff, rFirstStep, rFirstTurn, rHint, rDigest)
        ):
            guard lId == rId,
                  lItems.count == rItems.count,
                  lLive == rLive,
                  lDigest == rDigest,
                  lMode == rMode,
                  lKeepOpen == rKeepOpen,
                  lAutoCand == rAutoCand,
                  lIncDur == rIncDur,
                  lFail == rFail,
                  lDur == rDur,
                  lDiff == rDiff,
                  lFirstStep == rFirstStep,
                  lFirstTurn == rFirstTurn,
                  lStart == rStart,
                  lLatest == rLatest,
                  lLabel == rLabel,
                  lFbLabel == rFbLabel,
                  lFbDetail == rFbDetail,
                  lHint == rHint,
                  lSummary == rSummary else {
                return false
            }
            if !lLive && lDigest != 0 {
                return true
            }
            if lDigest != 0 {
                return lItems.last == rItems.last
            }
            return lItems.last == rItems.last && lItems == rItems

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
            // Trust deterministic FNV-1a / Rust block content hashes in O(1) without O(blocks + spans) deep traversal.
            if (!lStreaming && !lVer.isEmpty)
                || lVer.hasPrefix("fnv:")
                || lVer.hasPrefix("cb:")
                || lVer.hasPrefix("mb:")
                || lVer.hasPrefix("md:") {
                return true
            }
            return lBlocks == rBlocks

        case let (
            .diagram(lKind, lLang, lRaw, lLines, lStreaming, lHash),
            .diagram(rKind, rLang, rRaw, rLines, rStreaming, rHash)
        ):
            guard lStreaming == rStreaming,
                  lKind == rKind,
                  lLang == rLang,
                  lHash == rHash else {
                return false
            }
            if !lHash.isEmpty {
                return true
            }
            return lLines.count == rLines.count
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

        case let (.liveCompaction(lStart), .liveCompaction(rStart)):
            return lStart == rStart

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
        activeTurnKey: String? = nil,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool
    ) -> [StageDisplayRow] {
        let slices = flattenTurnRange(
            turns: turns,
            fromTurnIndex: 0,
            isLatestTurnActive: isLatestTurnActive,
            activeTurnKey: activeTurnKey,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: stepDisplayMode,
            isPersonalAgentSession: isPersonalAgentSession
        )
        let total = slices.reduce(0) { $0 + $1.count }
        var rows: [StageDisplayRow] = []
        rows.reserveCapacity(total)
        for slice in slices {
            rows.append(contentsOf: slice)
        }
        return rows
    }

    static func firstStepBearingTurnKey(
        in turns: [FfiStageTurn],
        isPersonalAgentSession: Bool
    ) -> String? {
        turns.first(where: { turnHasSteps($0, isPersonalAgentSession: isPersonalAgentSession) })?.key
    }

    /// Flattens `turns[fromTurnIndex...]` into per-turn row slices so streaming tail updates
    /// only re-flatten the mutated tail turn(s) while preserving identical row IDs & spacing.
    static func flattenTurnRange(
        turns: [FfiStageTurn],
        fromTurnIndex: Int,
        isLatestTurnActive: Bool,
        activeTurnKey: String? = nil,
        agentStatusLabel: String?,
        hasLiveBackgroundTasks: Bool,
        stepDisplayMode: OrbitStepDisplayMode,
        isPersonalAgentSession: Bool,
        firstStepBearingTurnKeyOverride: String? = nil,
        hasFirstStepBearingOverride: Bool = false,
        hasPriorRows: Bool = false,
        existingIdLookup: ((String) -> Bool)? = nil
    ) -> [[StageDisplayRow]] {
        let start = max(0, min(fromTurnIndex, turns.count))
        guard start < turns.count else { return [] }

        var slices: [[StageDisplayRow]] = []
        slices.reserveCapacity(turns.count - start)

        let firstTurnKey = turns.first?.key
        let lastTurnKey = turns.last?.key
        let firstStepBearingTurnKey = hasFirstStepBearingOverride
            ? firstStepBearingTurnKeyOverride
            : Self.firstStepBearingTurnKey(in: turns, isPersonalAgentSession: isPersonalAgentSession)

        var seenIds: Set<String> = []
        var anyEmittedYet = hasPriorRows

        let resolvedActiveTurnKey: String? = {
            if let explicit = activeTurnKey?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty,
               turns.contains(where: { $0.key == explicit }) {
                return explicit
            }
            return lastTurnKey
        }()

        for turnOffset in start..<turns.count {
            let turn = turns[turnOffset]
            var turnRows: [StageDisplayRow] = []
            turnRows.reserveCapacity(4)

            func appendRow(
                baseId: String,
                turn: FfiStageTurn,
                spacing: StageDisplayRowSpacing,
                kind: StageDisplayRowKind
            ) {
                var uniqueId = baseId
                let isTaken: (String) -> Bool = { candidate in
                    seenIds.contains(candidate) || (existingIdLookup?(candidate) == true)
                }
                if isTaken(uniqueId) {
                    var suffix = 2
                    while isTaken("\(baseId)#\(suffix)") {
                        suffix += 1
                    }
                    uniqueId = "\(baseId)#\(suffix)"
                }
                seenIds.insert(uniqueId)
                let resolvedSpacing: StageDisplayRowSpacing = anyEmittedYet ? spacing : .compactGap
                anyEmittedYet = true
                turnRows.append(StageDisplayRow(
                    id: uniqueId,
                    turnKey: turn.key,
                    turnAnchorSeq: turn.anchorSeq,
                    spacing: resolvedSpacing,
                    kind: kind
                ))
            }

            let isLastTurn = (turn.key == lastTurnKey)
            let isTurnActive = isLatestTurnActive && (turn.key == resolvedActiveTurnKey)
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
                case .stepGroup, .thinking, .tool, .markdownBlock, .diagram, .agentMessage, .personalAgentReportDetail, .notice, .liveCompaction, .trailingActivity:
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
                    kind: (isTurnActive && turn.compactions.isEmpty)
                        ? .liveCompaction(startedAtMs: turn.startedAtMs)
                        : .compaction(label: OrbitL10n.tr("Context compacted"))
                )
                slices.append(turnRows)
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
                rawSegments: visibleSegments,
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
                let isWorkedFoldable = (turn.foldHint?.isWorkedOnlyFoldable ?? false) || workedFoldableFromSegments
                let settled = OrbitStageFoldLogic.settledSummary(
                    items: combinedWorkedSteps,
                    rawSummaryLabel: turn.workSummaryLabel,
                    itemCount: combinedWorkedSteps.count,
                    isThoughtOnly: isThoughtOnly,
                    thoughtDurationMs: turn.thoughtDurationMs,
                    effectiveWorkDurationMs: effectiveWorkMs,
                    isWorkedOnlyFoldable: isWorkedFoldable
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
                        settledDurationMs: nil,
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
                        foldHint: turn.foldHint,
                        itemsDigest: stepGroupItemsDigest(combinedWorkedSteps)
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
                            items: items,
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
                                settledDurationMs: nil,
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
                                foldHint: effectiveFoldHint,
                                itemsDigest: stepGroupItemsDigest(items)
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
                        if OrbitStageParityLogic.isLiveCompactionSegment(key: segKey, label: label) {
                            if isTurnActive {
                                appendTurnRow(
                                    baseId: "compaction::\(cleanKey)",
                                    turn: turn,
                                    spacing: nextTurnSpacing(.sectionGap),
                                    kind: .liveCompaction(
                                        startedAtMs: turn.trailingActivityStartedAtMs ?? turn.latestActivityMs ?? turn.startedAtMs
                                    )
                                )
                            }
                        } else {
                            appendTurnRow(
                                baseId: "compaction::\(cleanKey)",
                                turn: turn,
                                spacing: nextTurnSpacing(.sectionGap),
                                kind: .compaction(label: OrbitStageLocalization.localizeCompactionLabel(label))
                            )
                        }

                    case let .wakeup(segKey, label):
                        let cleanKey = stableSegmentKey(segKey, fallbackAnchor: turnStableAnchor, index: segIdx, tag: "wk")
                        appendTurnRow(
                            baseId: "wakeup::\(cleanKey)",
                            turn: turn,
                            spacing: nextTurnSpacing(.sectionGap),
                            kind: .wakeup(label: OrbitStageLocalization.localizeWakeupLabel(label))
                        )
                    }
                }

                if let trailingLabel {
                    appendTurnRow(
                        baseId: "trailing::\(turnStableAnchor)",
                        turn: turn,
                        spacing: nextTurnSpacing(.compactGap),
                        kind: .trailingActivity(
                            label: trailingLabel,
                            startedAtMs: turn.trailingActivityStartedAtMs ?? turn.startedAtMs
                        )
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

            slices.append(turnRows)
        }

        return slices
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
                            isStreaming: isMsgStreaming,
                            contentHash: contentHash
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
            case .table, .mathBlock, .media, .blockQuote, .horizontalRule:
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
        OrbitStageLocalization.trailingActivityLabel(
            rawSegments: rawSegments,
            isTurnActive: isTurnActive,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks
        )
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
            case let .media(url, alt, _, _):
                let label = alt.trimmingCharacters(in: .whitespacesAndNewlines)
                parts.append(label.isEmpty ? url : "\(label) (\(url))")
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

    private static let fnv64OffsetBasis: UInt64 = 0xcbf29ce484222325
    private static let fnv64Prime: UInt64 = 0x00000100000001b3

    @inline(__always)
    private static func fnvMixByte(_ hash: inout UInt64, _ byte: UInt8) {
        hash ^= UInt64(byte)
        hash &*= fnv64Prime
    }

    @inline(__always)
    private static func fnvMixUInt64(_ hash: inout UInt64, _ value: UInt64) {
        var v = value
        for _ in 0..<8 {
            fnvMixByte(&hash, UInt8(truncatingIfNeeded: v))
            v >>= 8
        }
    }

    private static func fnvMixString(_ hash: inout UInt64, _ text: String) {
        fnvMixUInt64(&hash, UInt64(text.utf8.count))
        for b in text.utf8 {
            fnvMixByte(&hash, b)
        }
    }

    private static func fnvMixSpans(_ hash: inout UInt64, _ spans: [FfiInlineSpan], totalBytes: inout Int) {
        fnvMixUInt64(&hash, UInt64(spans.count))
        for span in spans {
            totalBytes &+= span.text.utf8.count
            var flags: UInt8 = 0
            if span.bold { flags |= 1 << 0 }
            if span.italic { flags |= 1 << 1 }
            if span.strikethrough { flags |= 1 << 2 }
            if span.inlineCode { flags |= 1 << 3 }
            if span.mathComplex { flags |= 1 << 4 }
            fnvMixByte(&hash, flags)
            fnvMixString(&hash, span.text)
            if let url = span.linkUrl {
                fnvMixByte(&hash, 1)
                fnvMixString(&hash, url)
            } else {
                fnvMixByte(&hash, 0)
            }
            if let mathMl = span.mathMl {
                fnvMixByte(&hash, 1)
                fnvMixString(&hash, mathMl)
            } else {
                fnvMixByte(&hash, 0)
            }
        }
    }

    private static func stepGroupItemsDigest(_ items: [FfiTimelineItem]) -> UInt64 {
        guard !items.isEmpty else { return 1 }
        var h = fnv64OffsetBasis
        fnvMixUInt64(&h, UInt64(items.count))
        for item in items {
            switch item {
            case let .assistantThinking(seq, id, text, headline, ts):
                fnvMixByte(&h, 1)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, headline)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
                fnvMixString(&h, text)
            case let .toolCall(seq, callId, status, summaryTitle, previewBody, _, stepDescriptor, diffs, ts):
                fnvMixByte(&h, 2)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, callId)
                switch status {
                case .running: fnvMixByte(&h, 1)
                case .completed: fnvMixByte(&h, 2)
                case .failed: fnvMixByte(&h, 3)
                case .denied: fnvMixByte(&h, 4)
                }
                fnvMixString(&h, summaryTitle)
                fnvMixString(&h, previewBody ?? "")
                fnvMixString(&h, stepDescriptor?.verb ?? "")
                fnvMixString(&h, stepDescriptor?.target ?? "")
                fnvMixUInt64(&h, UInt64(diffs.count))
                for diff in diffs {
                    fnvMixString(&h, diff.path)
                    fnvMixUInt64(&h, UInt64(diff.additions))
                    fnvMixUInt64(&h, UInt64(diff.deletions))
                }
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .notice(seq, level, msg, _, ts):
                fnvMixByte(&h, 3)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, level)
                fnvMixString(&h, msg)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .permissionRequest(seq, id, title, cmdOrPath, _, _, resolvedDecision, _, _, _, ts):
                fnvMixByte(&h, 4)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, title)
                fnvMixString(&h, cmdOrPath)
                fnvMixByte(&h, resolvedDecision != nil ? 1 : 0)
                fnvMixString(&h, resolvedDecision ?? "")
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .questionRequest(seq, id, _, resolvedAnswers, ts):
                fnvMixByte(&h, 5)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixByte(&h, resolvedAnswers != nil ? 1 : 0)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .assistantMessage(seq, id, text, isStreaming, blocks, ts):
                fnvMixByte(&h, 6)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixByte(&h, isStreaming ? 1 : 0)
                fnvMixUInt64(&h, UInt64(blocks.count))
                fnvMixString(&h, text)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .agentMessage(seq, id, _, _, _, _, _, _, _, _, _, text, _, status, _, _, _, _, _, _, cleanText, _, ts):
                fnvMixByte(&h, 7)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, cleanText ?? text)
                fnvMixString(&h, "\(String(describing: status))")
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            case let .userPrompt(seq, id, text, displayText, _, _, _, _, ts):
                fnvMixByte(&h, 8)
                fnvMixUInt64(&h, seq)
                fnvMixString(&h, id)
                fnvMixString(&h, displayText.isEmpty ? text : displayText)
                fnvMixUInt64(&h, UInt64(bitPattern: ts ?? -1))
            }
        }
        return h == 0 ? 1 : h
    }

    private static func blockChunkVersion(_ blocks: [FfiRichBlock]) -> String {
        if blocks.count == 1, let sole = blocks.first {
            switch sole {
            case let .codeBlock(language, _, _, diagramKind, contentHash) where !contentHash.isEmpty:
                return "cb:\(language):\(diagramKind ?? ""):\(contentHash)"
            case let .mathBlock(_, _, _, contentHash) where !contentHash.isEmpty:
                return "mb:\(contentHash)"
            case let .media(_, _, mediaKind, contentHash) where !contentHash.isEmpty:
                return "md:\(mediaKind):\(contentHash)"
            default:
                break
            }
        }
        var h = fnv64OffsetBasis
        var totalBytes = 0
        fnvMixUInt64(&h, UInt64(blocks.count))
        for block in blocks {
            switch block {
            case let .heading(level, spans):
                fnvMixByte(&h, 1)
                fnvMixByte(&h, level)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case let .paragraph(spans):
                fnvMixByte(&h, 2)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
                fnvMixByte(&h, 3)
                fnvMixString(&h, language)
                fnvMixString(&h, diagramKind ?? "")
                if !contentHash.isEmpty {
                    totalBytes &+= rawCode.utf8.count
                    fnvMixString(&h, contentHash)
                } else {
                    totalBytes &+= rawCode.utf8.count
                    fnvMixString(&h, rawCode)
                    fnvMixUInt64(&h, UInt64(lines.count))
                }
            case let .blockQuote(spans):
                fnvMixByte(&h, 4)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case let .listItem(ordered, index, checked, depth, spans):
                fnvMixByte(&h, 5)
                fnvMixByte(&h, ordered ? 1 : 0)
                fnvMixUInt64(&h, UInt64(index))
                fnvMixByte(&h, checked == nil ? 0 : (checked == true ? 2 : 1))
                fnvMixByte(&h, depth)
                fnvMixSpans(&h, spans, totalBytes: &totalBytes)
            case .horizontalRule:
                fnvMixByte(&h, 6)
            case let .table(alignments, headers, rows):
                fnvMixByte(&h, 7)
                fnvMixUInt64(&h, UInt64(alignments.count))
                for align in alignments {
                    switch align {
                    case .none: fnvMixByte(&h, 0)
                    case .left: fnvMixByte(&h, 1)
                    case .center: fnvMixByte(&h, 2)
                    case .right: fnvMixByte(&h, 3)
                    }
                }
                fnvMixUInt64(&h, UInt64(headers.count))
                for cell in headers {
                    fnvMixSpans(&h, cell.spans, totalBytes: &totalBytes)
                }
                fnvMixUInt64(&h, UInt64(rows.count))
                for row in rows {
                    fnvMixUInt64(&h, UInt64(row.cells.count))
                    for cell in row.cells {
                        fnvMixSpans(&h, cell.spans, totalBytes: &totalBytes)
                    }
                }
            case let .mathBlock(tex, mathMl, unicodeFallback, contentHash):
                fnvMixByte(&h, 8)
                totalBytes &+= tex.utf8.count
                if !contentHash.isEmpty {
                    fnvMixString(&h, contentHash)
                } else {
                    fnvMixString(&h, tex)
                    fnvMixString(&h, mathMl)
                    fnvMixString(&h, unicodeFallback ?? "")
                }
            case let .media(url, alt, mediaKind, contentHash):
                fnvMixByte(&h, 9)
                totalBytes &+= url.utf8.count
                fnvMixString(&h, mediaKind)
                if !contentHash.isEmpty {
                    fnvMixString(&h, contentHash)
                } else {
                    fnvMixString(&h, url)
                    fnvMixString(&h, alt)
                }
            }
        }
        return "fnv:\(blocks.count):\(totalBytes):\(String(h, radix: 16))"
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
        case .trailingActivity, .liveCompaction:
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
            foldHint,
            _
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
            .equatable()

        case let .diagram(kind, language, rawCode, lines, isStreaming, contentHash):
            DiagramBlockView(
                kind: kind,
                language: language,
                rawCode: rawCode,
                lines: lines,
                isStreaming: isStreaming,
                contentHash: contentHash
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
                        deliveryStatus: deliveryStatus,
                        onOpenImageGallery: onOpenImageGallery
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
            CompactionDividerView(
                label: OrbitStageLocalization.localizeWakeupLabel(label),
                icon: OrbitStageParityLogic.wakeupSymbol
            )
            .equatable()

        case let .compaction(label):
            CompactionDividerView(
                label: OrbitStageLocalization.localizeCompactionLabel(label),
                icon: OrbitStageParityLogic.compactionSymbol
            )
            .equatable()

        case let .liveCompaction(startedAtMs):
            InlineCompactingActivityView(
                startedAtMs: startedAtMs,
                isHostOnline: isHostOnline
            )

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

    nonisolated private static func decodeBoundedBase64Image(_ base64: String, maxPixelSize: Int = 2560) -> UIImage? {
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

// MARK: - Stage Live Activity Wave (Desktop `StageActivityWave` Parity)

private struct OrbitActivityWaveButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.58 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Quiet bottom-of-stream status line summarizing live background dependencies once the foreground
/// turn is idle (or immediately when a subagent is awaiting approval), mirroring Desktop
/// `StageActivityWave` with text-only GPU opacity shimmer and zero pill/border/dot chrome.
struct StageActivityWaveView: View, Equatable {
    let summary: OrbitStageActivitySummary
    let isInteractive: Bool
    var onTap: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: StageActivityWaveView, rhs: StageActivityWaveView) -> Bool {
        lhs.summary == rhs.summary && lhs.isInteractive == rhs.isInteractive
    }

    static func localizedText(for part: OrbitStageActivityPart) -> String {
        switch part.kind {
        case .awaitingSubagents:
            return part.count == 1
                ? OrbitL10n.tr("1 subagent awaiting approval")
                : OrbitL10n.fmt("%d subagents awaiting approval", part.count)
        case .runningSubagents:
            return part.count == 1
                ? OrbitL10n.tr("1 subagent running")
                : OrbitL10n.fmt("%d subagents running", part.count)
        case .backgroundTasks:
            return part.count == 1
                ? OrbitL10n.tr("1 background task running")
                : OrbitL10n.fmt("%d background tasks running", part.count)
        case .timers:
            return part.count == 1
                ? OrbitL10n.tr("1 timer waiting")
                : OrbitL10n.fmt("%d timers waiting", part.count)
        case .goal:
            return OrbitL10n.tr("Goal active")
        }
    }

    private var accessibleLabelText: String {
        let primary = summary.parts.map(Self.localizedText(for:)).joined(separator: " · ")
        if let hint = summary.secondaryHint, !hint.isEmpty {
            return "\(primary) · \(hint)"
        }
        return primary
    }

    private var wrappedAccessibilityText: Text {
        var result = Text("")
        for (idx, part) in summary.parts.enumerated() {
            if idx > 0 {
                result = result + Text(" · ")
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundColor(palette.fgMuted)
            }
            if part.tone == .warning {
                result = result + Text(Self.localizedText(for: part))
                    .font(OrbitTypography.subhead(.medium).monospacedDigit())
                    .foregroundColor(palette.warning)
            } else {
                result = result + Text(Self.localizedText(for: part))
                    .font(OrbitTypography.subhead(.regular).monospacedDigit())
                    .foregroundColor(palette.fgPrimary)
            }
        }
        if let hint = summary.secondaryHint, !hint.isEmpty {
            result = result + Text(" · ")
                .font(OrbitTypography.subhead(.regular))
                .foregroundColor(palette.fgMuted)
                + Text(hint)
                .font(OrbitTypography.subhead(.regular))
                .foregroundColor(palette.fgMuted)
        }
        return result
    }

    @ViewBuilder
    private var rowLabel: some View {
        let warningParts = summary.parts.filter { $0.tone == .warning }
        let normalParts = summary.parts.filter { $0.tone == .normal }

        wrappedAccessibilityText
            .multilineTextAlignment(.leading)
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
            .fixedSize(horizontal: false, vertical: true)
            .orbitStatusPulse(isActive: warningParts.isEmpty && !normalParts.isEmpty)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .contentShape(Rectangle())
    }

    var body: some View {
        Group {
            if isInteractive, let onTap {
                Button(action: onTap) {
                    rowLabel
                }
                .buttonStyle(OrbitActivityWaveButtonStyle())
            } else {
                rowLabel
            }
        }
        .padding(.top, 6)
        .transaction { $0.animation = nil }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibleLabelText)
        .accessibilityAddTraits(isInteractive && onTap != nil ? .isButton : .updatesFrequently)
        .accessibilityIdentifier("orbit.stage.activityWave")
    }
}

/// Reusable conversation stream viewport shared by secondary viewports (`SubagentInspectorSheet`)
/// so subagents render with the exact same `OrbitStageRowBuilder.flatten` + `StageDisplayRowView`
/// pipeline as the main `StreamStageView` (matching Desktop `SidePanelTurnList` / `SubagentTab`).
private struct ScopedScrollPhaseObserverModifier: ViewModifier {
    @Binding var isInteracting: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.onScrollPhaseChange { _, phase in
                let interacting = phase == .interacting || phase == .decelerating
                if isInteracting != interacting {
                    isInteracting = interacting
                }
            }
        } else {
            content
        }
    }
}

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
    var activityWave: OrbitStageActivitySummary? = nil
    var onTapActivityWave: (() -> Void)? = nil
    var onQuoteIntoSteer: ((String) -> Void)? = nil
    var onNavigateAgent: ((String, String) -> Void)? = nil

    @StateObject private var expansionStore = StageRowExpansionStore()
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isUserDragging: Bool = false
    @State private var isScrollPhaseInteracting: Bool = false
    @State private var isBottomAnchorVisible: Bool = true
    @State private var wasPinnedToBottom: Bool = true
    @State private var suppressAutoFollowUntilUptime: TimeInterval = 0
    @State private var suppressAutoFollowIsExpansion: Bool = false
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
    @State private var coalescedFollowTask: Task<Void, Never>? = nil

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
            onOpenDirectImage: { reqHostId, reqCwd, path in
                imageGalleryPresentation = PromptImageGalleryPresentation(
                    items: [
                        OrbitPromptImageGalleryItem(
                            index: 0,
                            path: path,
                            label: OrbitFormatters.shortPath(path),
                            hostId: reqHostId,
                            cwd: reqCwd
                        )
                    ],
                    initialIndex: 0
                )
            },
            onNavigateAgent: { hId, aId in
                if let onNavigateAgent {
                    onNavigateAgent(hId, aId)
                } else {
                    store.selectAgent(hostId: hId, agentId: aId)
                }
            },
            onManualDisclosureToggle: { expanding in
                let window: TimeInterval = expanding ? 0.65 : 0.35
                suppressAutoFollowUntilUptime = max(
                    suppressAutoFollowUntilUptime,
                    ProcessInfo.processInfo.systemUptime + window
                )
                if expanding {
                    suppressAutoFollowIsExpansion = true
                }
            }
        )
    }

    private struct ScopedProjectionToken: Equatable {
        let key: String
        let turns: [FfiStageTurn]
        let isLatestTurnActive: Bool
        let agentStatusLabel: String?
        let hasLiveBackgroundTasks: Bool
        let stepDisplayMode: OrbitStepDisplayMode

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.key == rhs.key
        }
    }

    private var currentProjectionToken: ScopedProjectionToken {
        ScopedProjectionToken(
            key: projectionKey,
            turns: turns,
            isLatestTurnActive: isLatestTurnActive,
            agentStatusLabel: agentStatusLabel,
            hasLiveBackgroundTasks: hasLiveBackgroundTasks,
            stepDisplayMode: store.stepDisplayMode
        )
    }

    @MainActor
    private func syncProjectionIfNeeded(using token: ScopedProjectionToken? = nil, force: Bool = false) {
        let resolved = token ?? currentProjectionToken
        if force || cachedProjectionKey != resolved.key {
            cachedRows = OrbitStageRowBuilder.flatten(
                turns: resolved.turns,
                isLatestTurnActive: resolved.isLatestTurnActive,
                agentStatusLabel: resolved.agentStatusLabel,
                hasLiveBackgroundTasks: resolved.hasLiveBackgroundTasks,
                stepDisplayMode: resolved.stepDisplayMode,
                isPersonalAgentSession: false
            )
            cachedProjectionKey = resolved.key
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
            guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        }
    }

    @MainActor
    private func scheduleCoalescedScopedFollow(proxy: ScrollViewProxy) {
        let isSuppressed = OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            suppressUntilUptime: suppressAutoFollowUntilUptime
        )
        guard wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting, !isSuppressed else { return }
        coalescedFollowTask?.cancel()
        coalescedFollowTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 48_000_000)
            guard !Task.isCancelled else { return }
            let stillSuppressed = OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
                nowUptime: ProcessInfo.processInfo.systemUptime,
                suppressUntilUptime: suppressAutoFollowUntilUptime
            )
            guard wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting, !stillSuppressed else { return }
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

    private func handleScopedOpenFile(
        path: String?,
        line: Int?,
        endLine: Int?,
        forceFileSheet: Bool = false
    ) {
        guard let rawPath = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty,
              !hostId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let resolved = OrbitPathLogic.resolveWorkspaceFilePath(rawPath, rootCwd: activeCwd)
        if !forceFileSheet, line == nil, OrbitPathLogic.isDirectImagePreviewPath(resolved) {
            imageGalleryPresentation = PromptImageGalleryPresentation(
                items: [
                    OrbitPromptImageGalleryItem(
                        index: 0,
                        path: resolved,
                        label: OrbitFormatters.shortPath(resolved),
                        hostId: hostId,
                        cwd: activeCwd
                    )
                ],
                initialIndex: 0
            )
            return
        }
        filePreviewRequest = ScopedStageFilePreviewRequest(
            hostId: hostId,
            cwd: activeCwd,
            path: resolved,
            line: line,
            endLine: endLine
        )
    }

    var body: some View {
        let currentProjection = currentProjectionToken
        let currentPermissionsKey = permissionsKey
        let currentHostsKey = hostsKey
        let currentActionsKey = actionsScopeKey
        let rows = turns.isEmpty
            ? []
            : (cachedProjectionKey != currentProjection.key ? computeFlattenedRows() : cachedRows)
        let actions = (cachedActions != nil && cachedActionsScopeKey == currentActionsKey)
            ? (cachedActions ?? buildActions())
            : buildActions()
        let disclosureHandler = OrbitManualDisclosureHandler(owner: actions) { [weak actions] expanding in
            actions?.notifyManualDisclosureToggle(expanding: expanding)
        }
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

                        if let wave = activityWave {
                            StageActivityWaveView(
                                summary: wave,
                                isInteractive: onTapActivityWave != nil,
                                onTap: onTapActivityWave
                            )
                            .equatable()
                            .id("scoped_stage_activity_wave")
                            .transaction { $0.animation = nil }
                        } else if isLatestTurnActive {
                            Color.clear
                                .frame(height: 36)
                                .id("scoped_stage_activity_wave_placeholder")
                                .accessibilityHidden(true)
                        }

                        Color.clear
                            .frame(height: max(12, bottomInset))
                            .id(bottomAnchorId)
                            .onAppear {
                                isBottomAnchorVisible = true
                                if !isUserDragging && !isScrollPhaseInteracting {
                                    wasPinnedToBottom = true
                                }
                            }
                            .onDisappear {
                                isBottomAnchorVisible = false
                                let isSuppressed = OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
                                    nowUptime: ProcessInfo.processInfo.systemUptime,
                                    suppressUntilUptime: suppressAutoFollowUntilUptime
                                )
                                if !isSuppressed {
                                    suppressAutoFollowIsExpansion = false
                                }
                                if isUserDragging
                                    || isScrollPhaseInteracting
                                    || OrbitStageDisclosureScrollLogic.shouldReleaseBottomPin(
                                        isSuppressedForExpansion: isSuppressed && suppressAutoFollowIsExpansion,
                                        isNearBottom: false
                                    ) {
                                    wasPinnedToBottom = false
                                }
                            }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.sm)
                }
                .environment(\.orbitManualDisclosureHandler, disclosureHandler)
                .modifier(ScopedScrollPhaseObserverModifier(isInteracting: $isScrollPhaseInteracting))
                .onChange(of: isScrollPhaseInteracting) { interacting in
                    if !interacting && isBottomAnchorVisible {
                        wasPinnedToBottom = true
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .updating($isUserDragging) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            if value.translation.height > 12 {
                                wasPinnedToBottom = false
                                initialScrollTask?.cancel()
                                coalescedFollowTask?.cancel()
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
                    coalescedFollowTask?.cancel()
                    coalescedFollowTask = nil
                }
                .onChange(of: currentProjection) { nextProjection in
                    syncProjectionIfNeeded(using: nextProjection)
                }
                .onChange(of: currentPermissionsKey) { nextPermissions in
                    if cachedPermissionsKey != nextPermissions {
                        cachedPendingPermissionIds = Set(nextPermissions)
                        cachedPermissionsKey = nextPermissions
                    }
                }
                .onChange(of: currentHostsKey) { _ in
                    syncHostDisplayNamesIfNeeded()
                }
                .onChange(of: currentActionsKey) { _ in
                    syncActionsIfNeeded()
                }
                .onChange(of: scopeKey) { _ in
                    expansionStore.reset()
                    cachedProjectionKey = ""
                    cachedActionsScopeKey = ""
                    isScrollPhaseInteracting = false
                    suppressAutoFollowUntilUptime = 0
                    suppressAutoFollowIsExpansion = false
                    wasPinnedToBottom = true
                    isBottomAnchorVisible = true
                    coalescedFollowTask?.cancel()
                    coalescedFollowTask = nil
                    scheduleInitialScroll(proxy: proxy)
                }
                .onChange(of: contentRevisionToken) { _ in
                    scheduleCoalescedScopedFollow(proxy: proxy)
                }
                .onChange(of: activityWave) { _ in
                    scheduleCoalescedScopedFollow(proxy: proxy)
                }
                .overlay(alignment: .bottom) {
                    let showJumpButton = !isBottomAnchorVisible && !rows.isEmpty
                    ZStack {
                        if showJumpButton {
                            StageJumpToBottomButton(
                                isStreaming: isLatestTurnActive,
                                reduceMotion: reduceMotion
                            ) {
                                OrbitHaptics.trigger(.light)
                                suppressAutoFollowUntilUptime = 0
                                suppressAutoFollowIsExpansion = false
                                wasPinnedToBottom = true
                                initialScrollTask?.cancel()
                                if let lastRowId = rows.last?.id {
                                    proxy.scrollTo(lastRowId, anchor: .bottom)
                                }
                                OrbitMotion.withResolvedAnimation(OrbitMotion.overlay, reduceMotion: reduceMotion) {
                                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                                }
                                initialScrollTask = Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 120_000_000)
                                    guard !Task.isCancelled, wasPinnedToBottom, !isUserDragging, !isScrollPhaseInteracting else { return }
                                    if let lastRowId = rows.last?.id {
                                        proxy.scrollTo(lastRowId, anchor: .bottom)
                                    }
                                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                                }
                            }
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.88))
                            )
                            .accessibilityLabel(OrbitL10n.tr("Scroll to latest"))
                        }
                    }
                    .padding(.bottom, OrbitSpacing.xs)
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                        value: showJumpButton
                    )
                }
            }
            .id(scopeKey)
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
                        handleScopedOpenFile(path: path, line: nil, endLine: nil, forceFileSheet: true)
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
