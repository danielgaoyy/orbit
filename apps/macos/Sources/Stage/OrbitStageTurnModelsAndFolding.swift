import Foundation

// MARK: - Pure Presentation & Interaction Logic for the Native macOS Conversation Stage

public enum OrbitStagePromptBadgeKind: String, Equatable, Hashable, Sendable {
    case image
    case video
    case audio
    case pdf
    case file
    case folder
    case gitDiff = "git_diff"
    case slash
    case skill
    case command
    case pr
    case web
    case terminal
    case quote
    case paste
    case element
    case other

    public init(rawKind: String) {
        let normalized = rawKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self = OrbitStagePromptBadgeKind(rawValue: normalized) ?? .other
    }
}

public struct OrbitStagePromptPresentation: Equatable, Sendable {
    public let cleanText: String
    public let slashDirective: String?
    public let imageBadges: [FfiPromptBadge]
    public let videoBadges: [FfiPromptBadge]
    public let attachmentBadges: [FfiPromptBadge]
    public let sourceTitle: String?
    public let sourceAgentId: String?
    public let sourceHostId: String?
    public let deliveryStatus: FfiAgentMessageDeliveryStatus?
    public let timestampMs: Int64?
    public let shouldAllowCollapse: Bool
    public let copyPayload: String
    public let isEmpty: Bool

    public init(
        cleanText: String,
        slashDirective: String?,
        imageBadges: [FfiPromptBadge],
        videoBadges: [FfiPromptBadge],
        attachmentBadges: [FfiPromptBadge],
        sourceTitle: String?,
        sourceAgentId: String?,
        sourceHostId: String?,
        deliveryStatus: FfiAgentMessageDeliveryStatus?,
        timestampMs: Int64?,
        shouldAllowCollapse: Bool,
        copyPayload: String,
        isEmpty: Bool
    ) {
        self.cleanText = cleanText
        self.slashDirective = slashDirective
        self.imageBadges = imageBadges
        self.videoBadges = videoBadges
        self.attachmentBadges = attachmentBadges
        self.sourceTitle = sourceTitle
        self.sourceAgentId = sourceAgentId
        self.sourceHostId = sourceHostId
        self.deliveryStatus = deliveryStatus
        self.timestampMs = timestampMs
        self.shouldAllowCollapse = shouldAllowCollapse
        self.copyPayload = copyPayload
        self.isEmpty = isEmpty
    }
}

public struct OrbitStageCompletedWorkFold: Equatable, Sendable {
    public let shouldWrap: Bool
    public let items: [FfiTimelineItem]
    public let durationMs: Int64?
    public let fallbackLabel: String
    public let unrecoveredFailureCount: UInt32
    public let autoOpenForError: Bool
    public let foldHint: FfiTurnFoldHint?
    public let trailingSegment: FfiTurnLiveSegment?
    public let mergedWorkOrdinals: [Int]

    public init(
        shouldWrap: Bool,
        items: [FfiTimelineItem],
        durationMs: Int64?,
        fallbackLabel: String,
        unrecoveredFailureCount: UInt32,
        autoOpenForError: Bool,
        foldHint: FfiTurnFoldHint?,
        trailingSegment: FfiTurnLiveSegment?,
        mergedWorkOrdinals: [Int] = []
    ) {
        self.shouldWrap = shouldWrap
        self.items = items
        self.durationMs = durationMs
        self.fallbackLabel = fallbackLabel
        self.unrecoveredFailureCount = unrecoveredFailureCount
        self.autoOpenForError = autoOpenForError
        self.foldHint = foldHint
        self.trailingSegment = trailingSegment
        self.mergedWorkOrdinals = mergedWorkOrdinals
    }
}

public struct OrbitStageStepListVisibility: Equatable, Sendable {
    public let hiddenCount: Int
    public let visibleStartIndex: Int
}

/// Canonical 3-state turn lifecycle aligned with Codex Desktop & Claude Code Desktop:
/// - `foregroundRunning`: primary agent is actively streaming or invoking tools.
/// - `awaitingAsyncWork`: foreground stream paused, but the latest turn still has live non-timer
///   background tasks or running / awaiting-permission subagents in flight.
/// - `settled`: no foreground run and no live non-timer background/subagent work (long-lived
///   armed cron/conditional timers never block a turn from settling).
public enum OrbitStageTurnLifecyclePhase: Equatable, Sendable {
    case foregroundRunning
    case awaitingAsyncWork
    case settled
}

public struct OrbitStageTurnFooterModel: Equatable, Sendable {
    public let replyText: String?
    public let forkUpToSeq: UInt64?
    public let showFork: Bool
    public let completedAtMs: Int64?
    public let isAwaitingAsyncWork: Bool

    public init(
        replyText: String?,
        forkUpToSeq: UInt64?,
        showFork: Bool,
        completedAtMs: Int64?,
        isAwaitingAsyncWork: Bool = false
    ) {
        self.replyText = replyText
        self.forkUpToSeq = forkUpToSeq
        self.showFork = showFork
        self.completedAtMs = completedAtMs
        self.isAwaitingAsyncWork = isAwaitingAsyncWork
    }
}

public struct OrbitStageResolvedToolStep: Equatable, Sendable {
    public let kind: FfiToolStepKind
    public let iconKind: FfiToolIconKind
    public let verb: String
    public let target: String
    public let secondaryMeta: String?
    public let openPath: String?
    public let additions: UInt32
    public let deletions: UInt32
    public let exitCode: Int32?
    public let isRunning: Bool
    public let isFailed: Bool
    public let isDenied: Bool
    public let hasExpandableDetail: Bool
}

public struct OrbitStageActivityWaveModel: Equatable, Sendable {
    public let headline: String
    public let detail: String?
    public let hasRunningWork: Bool
}

public struct OrbitStageFindMatch: Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let turnKey: String
    public let turnIndex: Int
    public let preview: String
}

public struct OrbitStageTurnFindSummary: Equatable, Hashable, Sendable {
    public let turnKey: String
    public let turnIndex: Int
    public let anchorSeq: UInt64
    public let preview: String
    public let occurrenceCount: Int

    public init(
        turnKey: String,
        turnIndex: Int,
        anchorSeq: UInt64,
        preview: String,
        occurrenceCount: Int
    ) {
        self.turnKey = turnKey
        self.turnIndex = turnIndex
        self.anchorSeq = anchorSeq
        self.preview = preview
        self.occurrenceCount = occurrenceCount
    }
}

public enum OrbitMacStageLogic {
    public static let longStepListThreshold: Int = 12
    public static let recentVisibleStepCount: Int = 8
    public static let promptCollapseCharacterThreshold: Int = 360
    public static let promptCollapseLineThreshold: Int = 7
    public static let promptPreviewMaxHeight: CGFloat = 176
    public static let jumpToLatestThresholdPx: CGFloat = 96
    public static let topPaginateThresholdPx: CGFloat = 120

    // MARK: - Canonical Chronological Segments

    /// Resolves chronological body segments matching Tauri's `StageTurnCard`:
    /// prefers Rust-projected `displaySegments`, falls back to `liveSegments`, and finally
    /// synthesizes minimal segments from legacy fields if neither array is populated.
    public static func resolvedSegments(for turn: FfiStageTurn) -> [FfiTurnLiveSegment] {
        if let display = turn.displaySegments, !display.isEmpty {
            return display
        }
        if !turn.liveSegments.isEmpty {
            return turn.liveSegments
        }
        var fallback: [FfiTurnLiveSegment] = []
        if !turn.foldedSteps.isEmpty {
            let summary = FfiWorkSummaryResult(
                counts: turn.workCounts,
                label: turn.workSummaryLabel,
                liveLabel: turn.workSummaryLiveLabel,
                liveDetail: turn.workSummaryLiveDetail,
                labelIncludesFailure: turn.workSummaryIncludesFailure
            )
            fallback.append(
                .stepGroup(
                    key: "\(turn.key):steps",
                    firstSeq: turn.anchorSeq,
                    items: turn.foldedSteps,
                    summary: summary,
                    thoughtDurationMs: turn.thoughtDurationMs,
                    workDurationMs: turn.workDurationMs,
                    startedAtMs: turn.startedAtMs,
                    latestActivityMs: turn.latestActivityMs,
                    hasFollowingContent: turn.terminalReply != nil || turn.lastAssistantReply != nil,
                    hasRunningStep: turn.hasActiveItem,
                    workOrdinal: 0,
                    foldHint: turn.foldHint
                )
            )
        }
        for (idx, compaction) in turn.compactions.enumerated() {
            fallback.append(.compaction(key: "\(turn.key):cmp:\(idx)", label: compaction.label))
        }
        for (idx, notice) in turn.notices.enumerated() {
            fallback.append(.notice(key: "\(turn.key):notice:\(idx)", item: notice))
        }
        if let reply = turn.terminalReply ?? turn.lastAssistantReply {
            fallback.append(.assistantMessage(key: "\(turn.key):reply", item: reply))
        }
        return fallback
    }

    /// True when the entire turn represents a standalone context compaction milestone.
    public static func isCompactionMarkerTurn(_ turn: FfiStageTurn) -> Bool {
        if turn.isCompactionCommand {
            return true
        }
        guard turn.userPrompt == nil,
              turn.agentMessage == nil,
              turn.terminalReply == nil,
              turn.lastAssistantReply == nil,
              turn.foldedSteps.isEmpty,
              turn.turnDiffs.isEmpty else {
            return false
        }
        let segments = resolvedSegments(for: turn)
        if !segments.isEmpty {
            return segments.allSatisfy { seg in
                if case .compaction = seg { return true }
                return false
            }
        }
        return !turn.compactions.isEmpty
    }

    /// Returns `true` when an `.agentMessage` timeline item must NOT render as a card in the
    /// macOS Stage conversation stream. Suppresses `.hidden` and all `.inlineCard` status / finish /
    /// failure / permission / peer cards while preserving `.directPromptBubble` (delegated prompt
    /// bubbles in child/worker sessions) and quiet `.heartbeat` wakeup dividers.
    public static func isSuppressedStageAgentMessage(_ item: FfiTimelineItem) -> Bool {
        guard case let .agentMessage(
            _, _, kind, _, _, _, _, _, _, _, _, _, permissionContext, _, _, _, _, _, _, visibility, _, _, _
        ) = item else {
            return false
        }
        switch visibility {
        case .directPromptBubble:
            return false
        case .hidden:
            return true
        case .inlineCard:
            return !(kind == .heartbeat && permissionContext == nil)
        }
    }

    /// Chronological body segments with suppressed `.agentMessage` status cards removed so
    /// work-folding, trailing-activity, height estimation, and VStack spacing stay exact.
    public static func visibleStageSegments(for turn: FfiStageTurn) -> [FfiTurnLiveSegment] {
        let raw = resolvedSegments(for: turn)
        let hasSuppressed = raw.contains { seg in
            if case let .agentMessage(_, item) = seg {
                return isSuppressedStageAgentMessage(item)
            }
            return false
        }
        guard hasSuppressed else { return raw }
        return raw.filter { seg in
            if case let .agentMessage(_, item) = seg {
                return !isSuppressedStageAgentMessage(item)
            }
            return true
        }
    }

    /// True when suppressing inline agent-message status cards leaves a turn with zero visible
    /// opening prompt, zero body segments, zero diffs, and no compaction milestone.
    public static func isSuppressedEmptyStageTurn(_ turn: FfiStageTurn) -> Bool {
        if isCompactionMarkerTurn(turn) {
            return false
        }
        if let prompt = turn.userPrompt, !extractPromptPresentation(from: prompt).isEmpty {
            return false
        }
        if let openingMsg = turn.agentMessage, !isSuppressedStageAgentMessage(openingMsg) {
            if case let .agentMessage(_, _, kind, _, _, _, _, _, _, _, _, _, permissionContext, _, _, _, _, _, _, visibility, _, _, _) = openingMsg {
                if visibility == .directPromptBubble {
                    if !extractPromptPresentation(from: openingMsg).isEmpty {
                        return false
                    }
                } else if kind == .heartbeat && permissionContext == nil {
                    return false
                }
            }
        }
        if !turn.turnDiffs.isEmpty {
            return false
        }
        if !visibleStageSegments(for: turn).isEmpty {
            return false
        }
        // Only suppress turns that actually had a suppressed agentMessage (never hide an
        // actively empty optimistic/placeholder turn that hasn't populated segments yet).
        if let openingMsg = turn.agentMessage, isSuppressedStageAgentMessage(openingMsg) {
            return true
        }
        return resolvedSegments(for: turn).contains { seg in
            if case let .agentMessage(_, item) = seg {
                return isSuppressedStageAgentMessage(item)
            }
            return false
        }
    }

    /// Counts visible rendered units across turns (prompts + chronological segments + diffs)
    /// so `OrbitStageContainerViewController.renderedDocumentEntriesCount` remains accurate.
    public static func countRenderedEntries(turns: [FfiStageTurn]) -> Int {
        var total = 0
        for turn in turns {
            if isSuppressedEmptyStageTurn(turn) {
                continue
            }
            if isCompactionMarkerTurn(turn) {
                total += 1
                continue
            }
            if let prompt = turn.userPrompt, !extractPromptPresentation(from: prompt).isEmpty {
                total += 1
            } else if let agentMsg = turn.agentMessage,
                      !isSuppressedStageAgentMessage(agentMsg),
                      !extractPromptPresentation(from: agentMsg).isEmpty {
                total += 1
            }
            let segments = visibleStageSegments(for: turn)
            for seg in segments {
                switch seg {
                case let .assistantMessage(_, item):
                    if case let .assistantMessage(_, _, text, _, blocks, _) = item,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !blocks.isEmpty {
                        total += 1
                    }
                case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _):
                    if !items.isEmpty {
                        total += 1
                    }
                case let .notice(_, item):
                    if case let .notice(_, _, message, _, _) = item,
                       !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        total += 1
                    }
                case .compaction, .wakeup:
                    total += 1
                case let .agentMessage(_, item):
                    if !isSuppressedStageAgentMessage(item),
                       case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _) = item,
                       !((cleanText ?? text).trimmingCharacters(in: .whitespacesAndNewlines)).isEmpty {
                        total += 1
                    }
                }
            }
            if !turn.turnDiffs.isEmpty {
                total += 1
            }
        }
        return total
    }

    // MARK: - Completed Turn Work Folding & Thought Summary Helpers

    /// Mirrors Tauri's `TurnActivityDisclosure` thought-only detection (`stage-step-group.tsx`):
    /// true when a step group has zero tool action steps and consists strictly of thinking items.
    public static func isThoughtOnlyStepGroup(
        items: [FfiTimelineItem],
        summary: FfiWorkSummaryResult
    ) -> Bool {
        guard summary.counts.actionSteps == 0 else { return false }
        if summary.counts.thoughtCount > 0 {
            return true
        }
        return !items.isEmpty && items.allSatisfy { item in
            if case .assistantThinking = item { return true }
            return false
        }
    }

    /// Mirrors Tauri's `formatThoughtSummaryLabel` (`timeline-coalesce.ts`):
    /// - `Thought for 6s` when duration >= 1s
    /// - `Thought process` (multiple blocks) or `Thought about it` (single block) otherwise.
    public static func formatThoughtSummaryLabel(durationMs: Int64?, thoughtCount: Int) -> String {
        if let durationMs, durationMs >= 1_000 {
            return OrbitL10n.fmt("Thought for %@", formatCompactDuration(ms: durationMs))
        }
        return thoughtCount > 1 ? OrbitL10n.tr("Thought process") : OrbitL10n.tr("Thought about it")
    }

    /// Mirrors Tauri's `StepItemRow` thinking disclosure label (`stage-tool-renderers.tsx:563-568`):
    /// NEVER leaks thinking prose / `headline` while collapsed — renders a calm active or settled summary.
    public static func resolveThinkingRowLabel(
        isActivelyThinking: Bool,
        thoughtDurationMs: Int64?
    ) -> String {
        if isActivelyThinking {
            return OrbitL10n.tr("Thinking…")
        }
        return formatThoughtSummaryLabel(durationMs: thoughtDurationMs, thoughtCount: 1)
    }

    /// Resolves per-item thinking duration inside a step timeline rail when timestamps or
    /// single-thought group duration are available (>= 1000ms).
    public static func resolveThinkingDurationMs(
        in items: [FfiTimelineItem],
        at index: Int,
        groupThoughtDurationMs: Int64?
    ) -> Int64? {
        guard items.indices.contains(index),
              case let .assistantThinking(_, _, _, _, ts) = items[index] else {
            return nil
        }
        var thoughtCount = 0
        for item in items {
            if case .assistantThinking = item {
                thoughtCount += 1
                if thoughtCount > 1 { break }
            }
        }
        if thoughtCount == 1, let groupMs = groupThoughtDurationMs, groupMs >= 1_000 {
            return groupMs
        }
        if let ts, ts > 0 {
            for nextIdx in (index + 1)..<items.count {
                if let nextTs = timelineItemTimestampMs(items[nextIdx]), nextTs > ts {
                    let delta = nextTs - ts
                    return delta >= 1_000 ? delta : nil
                }
            }
        }
        return nil
    }

    /// Mirrors Tauri's `resolveCompletedTurnWorkFold`: when a completed turn has pure pre-final
    /// tool-bearing step groups before a settled terminal assistant message, folds all pre-reply
    /// work into a single calm `Worked for Xs` disclosure. Interim assistant replies, milestones,
    /// notices, inter-agent reports, and pure thinking-only groups stay unwrapped so they keep
    /// their chronological visibility or dedicated `[Brain] Thought` disclosure.
    /// Resolves whether a turn card is actively live using Rust's authoritative `activeTurnKey`
    /// when available (which already keeps turns active across `AwaitingPermission` / `AwaitingQuestion`
    /// gates so step disclosures never collapse and bounce while awaiting user approval).
    public static func isTurnLiveActive(
        turnKey: String,
        isLastTurn: Bool,
        activeTurnKey: String?,
        isForegroundRunning: Bool,
        isAwaitingPermission: Bool,
        hasPendingDecisions: Bool
    ) -> Bool {
        if let activeTurnKey, !activeTurnKey.isEmpty {
            return activeTurnKey == turnKey
        }
        return isLastTurn && (isForegroundRunning || isAwaitingPermission || hasPendingDecisions)
    }

    /// Resolves the canonical 3-state lifecycle for a turn card (`foregroundRunning` →
    /// `awaitingAsyncWork` → `settled`). Historical turns (`!isLastTurn`) always settle immediately.
    public static func resolveTurnLifecyclePhase(
        isLastTurn: Bool,
        isForegroundRunning: Bool,
        hasLiveNonTimerBackgroundTasks: Bool,
        hasLiveSubagents: Bool,
        isAgentBackgroundWaitingFallback: Bool = false
    ) -> OrbitStageTurnLifecyclePhase {
        guard isLastTurn else { return .settled }
        if isForegroundRunning { return .foregroundRunning }
        if hasLiveNonTimerBackgroundTasks || hasLiveSubagents || isAgentBackgroundWaitingFallback {
            return .awaitingAsyncWork
        }
        return .settled
    }

    /// Mirrors Tauri's `resolveCompletedTurnWorkFold`: only collapses intermediate tool steps into
    /// `"Worked for…"` once the turn is fully `.settled` (never while foreground or async work runs).
    public static func resolveCompletedTurnWorkFold(
        turn: FfiStageTurn,
        segments: [FfiTurnLiveSegment],
        isTurnActive: Bool,
        lifecyclePhase: OrbitStageTurnLifecyclePhase = .settled
    ) -> OrbitStageCompletedWorkFold {
        let noFold = OrbitStageCompletedWorkFold(
            shouldWrap: false,
            items: [],
            durationMs: nil,
            fallbackLabel: "",
            unrecoveredFailureCount: 0,
            autoOpenForError: false,
            foldHint: nil,
            trailingSegment: nil
        )
        guard !isTurnActive, lifecyclePhase == .settled, segments.count >= 2, let lastSeg = segments.last else {
            return noFold
        }
        if let hint = turn.foldHint, !hint.isWorkedOnlyFoldable {
            return noFold
        }
        guard case let .assistantMessage(_, lastItem) = lastSeg,
              case let .assistantMessage(_, _, replyText, isStreaming, replyBlocks, _) = lastItem,
              !isStreaming,
              (!replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !replyBlocks.isEmpty) else {
            return noFold
        }

        let leading = segments.dropLast()
        var mergedItems: [FfiTimelineItem] = []
        var mergedWorkOrdinals: [Int] = []
        var stepGroupCount = 0
        var totalActionSteps: UInt32 = 0
        var unrecoveredFailures: UInt32 = 0
        var sumWorkMs: Int64 = 0
        var firstSummaryLabel = ""

        for seg in leading {
            switch seg {
            case let .stepGroup(_, _, items, summary, _, workDurationMs, _, _, _, _, workOrdinal, _):
                stepGroupCount += 1
                mergedWorkOrdinals.append(Int(workOrdinal))
                mergedItems.append(contentsOf: items)
                totalActionSteps &+= summary.counts.actionSteps
                if turn.hasUnrecoveredError {
                    unrecoveredFailures &+= summary.counts.unrecoveredFailureCount
                }
                if let workDurationMs, workDurationMs > 0 {
                    sumWorkMs += workDurationMs
                }
                if firstSummaryLabel.isEmpty && !summary.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    firstSummaryLabel = summary.label
                }
            case .assistantMessage, .compaction, .wakeup, .notice, .agentMessage:
                // Keep interim replies, milestones, notices, and inter-agent reports visible at top level.
                return noFold
            }
        }

        let hasToolAction = totalActionSteps > 0 || mergedItems.contains { item in
            if case .toolCall = item { return true }
            return false
        }
        guard stepGroupCount >= 1, !mergedItems.isEmpty, hasToolAction else {
            return noFold
        }

        let durationMs = turn.effectiveWorkDurationMs
            ?? turn.workDurationMs
            ?? turn.turnDurationMs
            ?? (sumWorkMs >= 1_000 ? sumWorkMs : nil)
        let fallbackLabel: String = {
            if !turn.workSummaryLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return turn.workSummaryLabel
            }
            if !firstSummaryLabel.isEmpty {
                return firstSummaryLabel
            }
            return OrbitL10n.tr("Worked")
        }()

        return OrbitStageCompletedWorkFold(
            shouldWrap: true,
            items: mergedItems,
            durationMs: durationMs,
            fallbackLabel: fallbackLabel,
            unrecoveredFailureCount: unrecoveredFailures,
            autoOpenForError: turn.hasUnrecoveredError && unrecoveredFailures > 0,
            foldHint: (turn.foldHint?.isWorkedOnlyFoldable == true) ? turn.foldHint : nil,
            trailingSegment: lastSeg,
            mergedWorkOrdinals: mergedWorkOrdinals
        )
    }

    /// Mirrors Tauri's `resolveStepTimelineRailVisibility`: lists > threshold (default 12)
    /// fold earlier items into a `Show N earlier steps` button showing the latest 8.
    public static func resolveStepListVisibility(
        totalCount: Int,
        revealedEarlier: Bool,
        foldHint: FfiTurnFoldHint?
    ) -> OrbitStageStepListVisibility {
        guard !revealedEarlier else {
            return OrbitStageStepListVisibility(hiddenCount: 0, visibleStartIndex: 0)
        }
        let threshold = max(1, Int(foldHint?.threshold ?? UInt32(longStepListThreshold)))
        let recent = max(1, Int(foldHint?.recentVisible ?? UInt32(recentVisibleStepCount)))
        guard totalCount > threshold, totalCount > recent else {
            return OrbitStageStepListVisibility(hiddenCount: 0, visibleStartIndex: 0)
        }
        let hidden = totalCount - recent
        return OrbitStageStepListVisibility(hiddenCount: hidden, visibleStartIndex: hidden)
    }

    /// Returns `true` when a `.stepGroup` at `segmentIndex` sits above a mid-turn auto-compaction
    /// divider with NO subsequent prose/reply interruption (`.assistantMessage`, `.agentMessage`,
    /// `.wakeup`, `.notice`) while the turn is still actively running. Keeps the pre-compaction
    /// step disclosure open in `expandActive` mode instead of abruptly collapsing mid-run.
    public static func shouldPreserveExpansionAcrossMidTurnCompaction(
        segments: [FfiTurnLiveSegment],
        segmentIndex: Int,
        isTurnActive: Bool,
        isLastTurn: Bool
    ) -> Bool {
        guard isTurnActive, isLastTurn, segments.indices.contains(segmentIndex) else {
            return false
        }
        guard case .stepGroup = segments[segmentIndex] else {
            return false
        }
        let nextIndex = segmentIndex + 1
        guard nextIndex < segments.count else {
            return false
        }
        var sawCompaction = false
        for seg in segments[nextIndex...] {
            switch seg {
            case .compaction:
                sawCompaction = true
            case .stepGroup:
                continue
            case .assistantMessage, .agentMessage, .wakeup, .notice:
                return false
            }
        }
        return sawCompaction
    }

    /// Mirrors Tauri's `needsTrailingActivity` (`stage-turn-card.tsx:676`):
    /// While a turn is actively running, a trailing `.stepGroup` OWNS the live status indicator
    /// even between tool calls (`hasRunning == false`) so `isTrailingLatest` never flaps and the
    /// active step fold never collapses mid-turn or spawns a duplicate `"Thinking…"` spinner.
    public static func resolveNeedsTrailingActivity(
        isTurnActive: Bool,
        isWaitingOnlyOnBackgroundTasks: Bool,
        lastSegment: FfiTurnLiveSegment?,
        isTrailingSettledDelegation: Bool = false
    ) -> Bool {
        guard isTurnActive, !isWaitingOnlyOnBackgroundTasks else { return false }
        guard let last = lastSegment else { return true }
        switch last {
        case let .assistantMessage(_, item):
            if case let .assistantMessage(_, _, _, streaming, _, _) = item {
                return !streaming
            }
            return true
        case let .stepGroup(_, _, _, _, _, _, _, _, hasFollowing, _, _, _):
            return hasFollowing || isTrailingSettledDelegation
        case let .compaction(_, label):
            let lowered = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !(lowered.contains("compacting") || lowered.hasSuffix("…"))
        case .notice, .wakeup, .agentMessage:
            return true
        }
    }

    /// Returns the first index of the trailing unrecovered failure streak in `items`, or
    /// `items.count` when every failed/denied tool call was later recovered by a completed call.
    /// Mirrors Tauri `findTrailingUnrecoveredFailureStartIndex` (`stage-step-group.tsx`).
    public static func findTrailingUnrecoveredFailureStartIndex(
        items: [FfiTimelineItem],
        foldHint: FfiTurnFoldHint?
    ) -> Int {
        if let hint = foldHint {
            if let start = hint.trailingFailureStart {
                return min(items.count, Int(start))
            }
            return items.count
        }
        var trailingFailureStartIdx = items.count
        for (idx, item) in items.enumerated() {
            guard case let .toolCall(_, _, status, _, _, _, _, _, _) = item else { continue }
            if status == .failed || status == .denied {
                if trailingFailureStartIdx == items.count {
                    trailingFailureStartIdx = idx
                }
            } else if status == .completed {
                trailingFailureStartIdx = items.count
            }
        }
        return trailingFailureStartIdx
    }

    /// Evaluates whether a disclosure/rail identity update represents the SAME turn scope
    /// (preserving live open/cooldown/reveal state across optimistic `anchorSeq == 0 -> > 0`
    /// daemon confirmation) vs. a new turn, agent switch, or rewind (`oldConfirmed > 0 && next != old`).
    public static func resolveDisclosureScopeTransition(
        previousStructuralKey: String,
        previousConfirmedAnchorSeq: Int64,
        nextStructuralKey: String,
        nextAnchorSeq: Int64
    ) -> (isSameScope: Bool, nextConfirmedAnchorSeq: Int64) {
        guard previousStructuralKey == nextStructuralKey else {
            return (false, nextAnchorSeq)
        }
        if previousConfirmedAnchorSeq == nextAnchorSeq {
            return (true, previousConfirmedAnchorSeq)
        }
        if previousConfirmedAnchorSeq == 0 && nextAnchorSeq > 0 {
            return (true, nextAnchorSeq)
        }
        return (false, nextAnchorSeq)
    }

    // MARK: - User Prompt Bubble Presentation

    public static func extractPromptPresentation(from item: FfiTimelineItem) -> OrbitStagePromptPresentation {
        switch item {
        case let .userPrompt(_, _, text, displayText, slashDirective, badges, inferredBadges, _, timestampMs):
            let primaryRaw = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : displayText
            let clean = stripWireScaffolding(primaryRaw)
            let effectiveBadges = badges.isEmpty ? inferredBadges : badges

            var images: [FfiPromptBadge] = []
            var videos: [FfiPromptBadge] = []
            var attachments: [FfiPromptBadge] = []
            var resolvedSlash = slashDirective?.trimmingCharacters(in: .whitespacesAndNewlines)

            for badge in effectiveBadges {
                let kind = OrbitStagePromptBadgeKind(rawKind: badge.kind)
                if kind == .slash {
                    if resolvedSlash == nil || resolvedSlash?.isEmpty == true {
                        resolvedSlash = badge.label.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    continue
                }
                if kind == .image {
                    images.append(badge)
                    continue
                }
                if kind == .video || (kind == .file && isVideoPath(badge.path ?? badge.label)) {
                    videos.append(badge)
                    continue
                }
                attachments.append(badge)
            }

            let hasSlash = resolvedSlash.map { !$0.isEmpty } ?? false
            let shouldCollapse = clean.count > promptCollapseCharacterThreshold
                || lineCountExceeds(clean, threshold: promptCollapseLineThreshold)
            let copyPayload = !clean.isEmpty ? clean : effectiveBadges.map(\.label).joined(separator: " ")
            let isEmpty = clean.isEmpty && !hasSlash && images.isEmpty && videos.isEmpty && attachments.isEmpty

            return OrbitStagePromptPresentation(
                cleanText: clean,
                slashDirective: hasSlash ? resolvedSlash : nil,
                imageBadges: images,
                videoBadges: videos,
                attachmentBadges: attachments,
                sourceTitle: nil,
                sourceAgentId: nil,
                sourceHostId: nil,
                deliveryStatus: nil,
                timestampMs: timestampMs,
                shouldAllowCollapse: shouldCollapse,
                copyPayload: copyPayload,
                isEmpty: isEmpty
            )

        case let .agentMessage(
            _,
            _,
            _,
            sourceAgentId,
            sourceHostId,
            sourceTitle,
            _,
            displaySourceAgentId,
            displaySourceHostId,
            displaySourceTitle,
            _,
            text,
            _,
            deliveryStatus,
            _,
            _,
            _,
            _,
            _,
            visibility,
            cleanText,
            _,
            timestampMs
        ):
            if visibility != .directPromptBubble {
                return OrbitStagePromptPresentation(
                    cleanText: "",
                    slashDirective: nil,
                    imageBadges: [],
                    videoBadges: [],
                    attachmentBadges: [],
                    sourceTitle: nil,
                    sourceAgentId: nil,
                    sourceHostId: nil,
                    deliveryStatus: nil,
                    timestampMs: nil,
                    shouldAllowCollapse: false,
                    copyPayload: "",
                    isEmpty: true
                )
            }
            let clean = stripWireScaffolding(cleanText ?? text)
            let resolvedSourceTitle = nonEmptyTrimmed(displaySourceTitle) ?? nonEmptyTrimmed(sourceTitle)
            let resolvedSourceAgentId = nonEmptyTrimmed(displaySourceAgentId) ?? nonEmptyTrimmed(sourceAgentId)
            let resolvedSourceHostId = nonEmptyTrimmed(displaySourceHostId) ?? nonEmptyTrimmed(sourceHostId)
            let shouldCollapse = clean.count > promptCollapseCharacterThreshold
                || lineCountExceeds(clean, threshold: promptCollapseLineThreshold)

            return OrbitStagePromptPresentation(
                cleanText: clean,
                slashDirective: nil,
                imageBadges: [],
                videoBadges: [],
                attachmentBadges: [],
                sourceTitle: resolvedSourceTitle,
                sourceAgentId: resolvedSourceAgentId,
                sourceHostId: resolvedSourceHostId,
                deliveryStatus: deliveryStatus,
                timestampMs: timestampMs,
                shouldAllowCollapse: shouldCollapse,
                copyPayload: clean,
                isEmpty: clean.isEmpty
            )

        default:
            return OrbitStagePromptPresentation(
                cleanText: "",
                slashDirective: nil,
                imageBadges: [],
                videoBadges: [],
                attachmentBadges: [],
                sourceTitle: nil,
                sourceAgentId: nil,
                sourceHostId: nil,
                deliveryStatus: nil,
                timestampMs: nil,
                shouldAllowCollapse: false,
                copyPayload: "",
                isEmpty: true
            )
        }
    }

    /// Strips legacy `<ATTACHED_CONTEXT>...</ATTACHED_CONTEXT>` or `<USER_REQUEST>` wrappers cleanly.
    public static func stripWireScaffolding(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }
        if let start = text.range(of: "<USER_REQUEST>"),
           let end = text.range(of: "</USER_REQUEST>", range: start.upperBound..<text.endIndex) {
            let inner = text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty {
                return inner
            }
        }
        // Strip leading `<ATTACHED_CONTEXT>...</ATTACHED_CONTEXT>` blocks if present.
        while text.hasPrefix("<ATTACHED_CONTEXT>"),
              let closeRange = text.range(of: "</ATTACHED_CONTEXT>") {
            text = String(text[closeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    // MARK: - Turn Sequence, Rhythm & Footer

    public static func timelineItemSeq(_ item: FfiTimelineItem) -> UInt64 {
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

    public static func timelineItemTimestampMs(_ item: FfiTimelineItem) -> Int64? {
        switch item {
        case let .userPrompt(_, _, _, _, _, _, _, _, ts),
             let .assistantThinking(_, _, _, _, ts),
             let .assistantMessage(_, _, _, _, _, ts),
             let .toolCall(_, _, _, _, _, _, _, _, ts),
             let .permissionRequest(_, _, _, _, _, _, _, _, _, _, ts),
             let .questionRequest(_, _, _, _, ts),
             let .notice(_, _, _, _, ts),
             let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, ts):
            return ts
        }
    }

    /// Resolves the highest positive sequence number belonging to `turn` across all items,
    /// segments, compactions, and `anchorSeq` so historical `"Fork Here"` never falls back to `nil`.
    public static func maxTurnSeq(_ turn: FfiStageTurn) -> UInt64? {
        var highest: UInt64 = turn.anchorSeq
        if let explicit = turn.forkUpToSeq, explicit > highest {
            highest = explicit
        }
        if let prompt = turn.userPrompt {
            highest = max(highest, timelineItemSeq(prompt))
        }
        if let agentMsg = turn.agentMessage {
            highest = max(highest, timelineItemSeq(agentMsg))
        }
        if let reply = turn.terminalReply {
            highest = max(highest, timelineItemSeq(reply))
        }
        if let lastReply = turn.lastAssistantReply {
            highest = max(highest, timelineItemSeq(lastReply))
        }
        for step in turn.foldedSteps {
            highest = max(highest, timelineItemSeq(step))
        }
        for notice in turn.notices {
            highest = max(highest, timelineItemSeq(notice))
        }
        for cmp in turn.compactions {
            highest = max(highest, cmp.seq)
        }
        for seg in resolvedSegments(for: turn) {
            switch seg {
            case let .assistantMessage(_, item),
                 let .notice(_, item),
                 let .agentMessage(_, item):
                highest = max(highest, timelineItemSeq(item))
            case let .stepGroup(_, firstSeq, items, _, _, _, _, _, _, _, _, _):
                highest = max(highest, firstSeq)
                for item in items {
                    highest = max(highest, timelineItemSeq(item))
                }
            case .compaction, .wakeup:
                break
            }
        }
        return highest > 0 ? highest : nil
    }

    /// True when `turn` has any visible assistant/work/body content (excluding suppressed inline
    /// agent-message status cards so inlineCard-only or aborted turns never render empty footers).
    public static func turnHasVisibleBody(_ turn: FfiStageTurn) -> Bool {
        if isCompactionMarkerTurn(turn) {
            return false
        }
        if nonEmptyTrimmed(turn.footerReplyText) != nil || !turn.turnDiffs.isEmpty {
            return true
        }
        let rawSegments = resolvedSegments(for: turn)
        if rawSegments.isEmpty {
            return turn.hasVisibleBody
        }
        for seg in visibleStageSegments(for: turn) {
            switch seg {
            case let .assistantMessage(_, item):
                if case let .assistantMessage(_, _, text, _, blocks, _) = item,
                   !blocks.isEmpty || nonEmptyTrimmed(text) != nil {
                    return true
                }
            case let .stepGroup(_, _, items, _, _, _, _, _, _, _, _, _):
                if !items.isEmpty {
                    return true
                }
            case let .notice(_, item):
                if case let .notice(_, _, message, _, _) = item,
                   nonEmptyTrimmed(message) != nil {
                    return true
                }
            case .compaction, .wakeup:
                return true
            case let .agentMessage(_, item):
                if !isSuppressedStageAgentMessage(item),
                   case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, _, _) = item,
                   visibility != .directPromptBubble,
                   nonEmptyTrimmed(cleanText ?? text) != nil {
                    return true
                }
            }
        }
        return false
    }

    /// Mirrors Tauri Desktop's `getTurnTopGapPx(turn, previousHasFooter)` inter-turn vertical rhythm.
    public static func turnTopGapPt(
        turn: FfiStageTurn,
        previousHasFooter: Bool?,
        compactMode: Bool = false
    ) -> CGFloat {
        guard let prevFooter = previousHasFooter else { return 0 }
        let hasOpeningBubble: Bool = {
            if turn.userPrompt != nil { return true }
            if case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, visibility, _, _, _)? = turn.agentMessage {
                return visibility == .directPromptBubble
            }
            return false
        }()
        if hasOpeningBubble {
            if compactMode {
                return prevFooter ? 12 : 18
            }
            return prevFooter ? 14 : 32
        }
        return prevFooter ? 8 : 12
    }

    /// Zero-allocation fast predicate matching `resolveTurnFooter(...) != nil` for O(N) `turnTopGaps`
    /// computation on every streaming frame without trimming reply strings or constructing footer models.
    public static func turnHasFooter(
        turn: FfiStageTurn,
        isTurnActive: Bool,
        isLastTurn: Bool = false,
        canFork: Bool,
        lifecyclePhase: OrbitStageTurnLifecyclePhase = .settled
    ) -> Bool {
        guard !isTurnActive,
              lifecyclePhase != .foregroundRunning,
              lifecyclePhase != .awaitingAsyncWork,
              turnHasVisibleBody(turn) else {
            return false
        }
        if let explicit = turn.footerReplyText, explicit.contains(where: { !$0.isWhitespace }) {
            return true
        }
        if (turn.completedAtMs ?? turn.latestActivityMs ?? turn.startedAtMs) != nil {
            return true
        }
        if canFork {
            if isLastTurn || (turn.forkUpToSeq ?? 0) > 0 || maxTurnSeq(turn) != nil {
                return true
            }
        }
        if case let .assistantMessage(_, _, text, _, _, _)? = turn.terminalReply ?? turn.lastAssistantReply,
           text.contains(where: { !$0.isWhitespace }) {
            return true
        }
        for seg in resolvedSegments(for: turn).reversed() {
            if case let .assistantMessage(_, item) = seg,
               case let .assistantMessage(_, _, text, _, _, _) = item,
               text.contains(where: { !$0.isWhitespace }) {
                return true
            }
        }
        return false
    }

    public static func resolveTurnFooter(
        turn: FfiStageTurn,
        isTurnActive: Bool,
        isLastTurn: Bool = false,
        canFork: Bool,
        lifecyclePhase: OrbitStageTurnLifecyclePhase = .settled
    ) -> OrbitStageTurnFooterModel? {
        guard !isTurnActive, lifecyclePhase != .foregroundRunning, turnHasVisibleBody(turn) else { return nil }
        let replyText: String? = {
            if let explicit = nonEmptyTrimmed(turn.footerReplyText) {
                return explicit
            }
            if case let .assistantMessage(_, _, text, _, _, _)? = turn.terminalReply ?? turn.lastAssistantReply {
                return nonEmptyTrimmed(text)
            }
            for seg in resolvedSegments(for: turn).reversed() {
                if case let .assistantMessage(_, item) = seg,
                   case let .assistantMessage(_, _, text, _, _, _) = item,
                   let clean = nonEmptyTrimmed(text) {
                    return clean
                }
            }
            return nil
        }()
        // While awaiting live background tasks or subagents, hide the turn footer completely
        // (aligned with Codex / Claude Code) so neither a premature completed toolbar nor an orphan
        // hover-only Copy strip reserves dead vertical space above the live activity wave.
        if lifecyclePhase == .awaitingAsyncWork {
            return nil
        }
        let completedAt = turn.completedAtMs ?? turn.latestActivityMs ?? turn.startedAtMs
        let explicitForkSeq = turn.forkUpToSeq.flatMap { $0 > 0 ? $0 : nil }
        let resolvedForkSeq = explicitForkSeq ?? maxTurnSeq(turn)
        let showFork = canFork && (isLastTurn || resolvedForkSeq != nil)
        if replyText == nil && !showFork && completedAt == nil {
            return nil
        }
        return OrbitStageTurnFooterModel(
            replyText: replyText,
            forkUpToSeq: resolvedForkSeq,
            showFork: showFork,
            completedAtMs: completedAt,
            isAwaitingAsyncWork: false
        )
    }

    /// Fast O(1)-per-block deterministic height estimator for unmeasured offscreen turns so
    /// switching conversations reserves realistic vertical heights for offscreen history while
    /// mounting only the visible tail turns on Frame 0 (mirroring Tauri's `getTurnItemHeight`).
    public static func estimateTurnHeight(
        turn: FfiStageTurn,
        columnWidth: CGFloat,
        density: OrbitPlatformDensity
    ) -> CGFloat {
        if isCompactionMarkerTurn(turn) {
            return 36
        }
        let safeWidth = max(320, columnWidth.isFinite ? columnWidth : 680)
        let readingSize = max(12, density.scaledReadingFontSize)
        let codeSize = max(11, density.scaledCodeFontSize)
        let lineHeight = readingSize + 6.2
        let charsPerLine = max(24, Int(floor(safeWidth / (readingSize * 0.56))))
        var total: CGFloat = 0

        if let prompt = turn.userPrompt {
            let textLen: Int
            let newlineCount: Int
            let badgeCount: Int
            switch prompt {
            case let .userPrompt(_, _, text, displayText, _, badges, _, _, _):
                let src = displayText.isEmpty ? text : displayText
                textLen = src.count
                newlineCount = src.reduce(into: 0) { if $1 == "\n" { $0 += 1 } }
                badgeCount = badges.count
            default:
                textLen = 0
                newlineCount = 0
                badgeCount = 0
            }
            if textLen > 0 || badgeCount > 0 {
                let bubbleCharsPerLine = max(18, Int(floor(CGFloat(charsPerLine) * 0.76)))
                let wrappedLines = max(1, (textLen + bubbleCharsPerLine - 1) / bubbleCharsPerLine + newlineCount)
                let rawHeight = CGFloat(wrappedLines) * lineHeight + 24
                let clampedHeight = (textLen > promptCollapseCharacterThreshold || wrappedLines > promptCollapseLineThreshold)
                    ? min(rawHeight, promptPreviewMaxHeight + 28)
                    : rawHeight
                total += clampedHeight + (badgeCount > 0 ? 34 : 0) + 20
            }
        } else if let openingMsg = turn.agentMessage, !isSuppressedStageAgentMessage(openingMsg) {
            total += 72
        }

        let segments = visibleStageSegments(for: turn)
        let workFold = resolveCompletedTurnWorkFold(turn: turn, segments: segments, isTurnActive: false)
        let segmentsToMeasure: [FfiTurnLiveSegment]
        if workFold.shouldWrap, let trailing = workFold.trailingSegment {
            total += 32 // Collapsed `Worked for ...` disclosure header
            segmentsToMeasure = [trailing]
        } else {
            segmentsToMeasure = segments
        }

        for seg in segmentsToMeasure {
            switch seg {
            case let .assistantMessage(_, item):
                if case let .assistantMessage(_, _, text, _, blocks, _) = item {
                    if blocks.isEmpty {
                        let lines = max(1, (text.count + charsPerLine - 1) / charsPerLine)
                        total += CGFloat(lines) * lineHeight + 14
                    } else {
                        for block in blocks {
                            total += estimateBlockHeight(
                                block,
                                charsPerLine: charsPerLine,
                                lineHeight: lineHeight,
                                codeLineHeight: codeSize + 5.0
                            )
                        }
                    }
                    total += 12
                }
            case .stepGroup:
                total += 34
            case .compaction, .wakeup:
                total += 32
            case .notice:
                total += 44
            case let .agentMessage(_, item):
                if !isSuppressedStageAgentMessage(item) {
                    total += 32
                }
            }
        }

        if !turn.turnDiffs.isEmpty {
            total += 44
        }
        // Completed turn footer + vertical slack.
        total += 34
        return max(48, total.rounded(.up))
    }

    private static func estimateBlockHeight(
        _ block: FfiRichBlock,
        charsPerLine: Int,
        lineHeight: CGFloat,
        codeLineHeight: CGFloat
    ) -> CGFloat {
        switch block {
        case .heading:
            return 38
        case let .paragraph(spans):
            let chars = spans.reduce(0) { $0 + $1.text.count }
            let lines = max(1, (chars + charsPerLine - 1) / charsPerLine)
            return CGFloat(lines) * lineHeight + 12
        case let .listItem(_, _, _, _, spans):
            let chars = spans.reduce(0) { $0 + $1.text.count }
            let listCols = max(18, charsPerLine - 4)
            let lines = max(1, (chars + listCols - 1) / listCols)
            return CGFloat(lines) * (lineHeight - 1.0) + 8
        case let .blockQuote(spans):
            let chars = spans.reduce(0) { $0 + $1.text.count }
            let lines = max(1, (chars + max(18, charsPerLine - 4) - 1) / max(18, charsPerLine - 4))
            return CGFloat(lines) * lineHeight + 16
        case .horizontalRule:
            return 22
        case let .codeBlock(_, rawCode, lines, _, _):
            let totalLines: Int = {
                if !lines.isEmpty { return lines.count }
                guard !rawCode.isEmpty else { return 1 }
                return rawCode.reduce(into: 1) { if $1 == "\n" { $0 += 1 } }
            }()
            let visibleLines = min(totalLines, 12)
            let expandFooter: CGFloat = totalLines > 12 ? 32 : 0
            return 36 + CGFloat(visibleLines) * codeLineHeight + 24 + expandFooter + 14
        case let .table(_, _, rows):
            return 42 + CGFloat(min(rows.count, 12)) * 30 + 14
        case .mathBlock:
            return 64
        case .media:
            return 210
        }
    }
}
