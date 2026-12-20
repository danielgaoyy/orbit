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
}

public struct OrbitStageStepListVisibility: Equatable, Sendable {
    public let hiddenCount: Int
    public let visibleStartIndex: Int
}

public struct OrbitStageTurnFooterModel: Equatable, Sendable {
    public let replyText: String?
    public let forkUpToSeq: UInt64?
    public let showFork: Bool
    public let completedAtMs: Int64?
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

    /// Counts visible rendered units across turns (prompts + chronological segments + diffs)
    /// so `OrbitStageContainerViewController.renderedDocumentEntriesCount` remains accurate.
    public static func countRenderedEntries(turns: [FfiStageTurn]) -> Int {
        var total = 0
        for turn in turns {
            if isCompactionMarkerTurn(turn) {
                total += 1
                continue
            }
            if let prompt = turn.userPrompt, !extractPromptPresentation(from: prompt).isEmpty {
                total += 1
            } else if let agentMsg = turn.agentMessage, !extractPromptPresentation(from: agentMsg).isEmpty {
                total += 1
            }
            let segments = resolvedSegments(for: turn)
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
                    if case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, _, _) = item,
                       visibility != .hidden,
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

    /// Mirrors Tauri's `resolveCompletedTurnWorkFold`: when a completed turn has pure pre-final
    /// tool-bearing step groups before a settled terminal assistant message, folds all pre-reply
    /// work into a single calm `Worked for Xs` disclosure. Interim assistant replies, milestones,
    /// notices, inter-agent reports, and pure thinking-only groups stay unwrapped so they keep
    /// their chronological visibility or dedicated `[Brain] Thought` disclosure.
    public static func resolveCompletedTurnWorkFold(
        turn: FfiStageTurn,
        segments: [FfiTurnLiveSegment],
        isTurnActive: Bool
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
        guard !isTurnActive, segments.count >= 2, let lastSeg = segments.last else {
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
        var stepGroupCount = 0
        var totalActionSteps: UInt32 = 0
        var unrecoveredFailures: UInt32 = 0
        var sumWorkMs: Int64 = 0
        var firstSummaryLabel = ""

        for seg in leading {
            switch seg {
            case let .stepGroup(_, _, items, summary, _, workDurationMs, _, _, _, _, _, _):
                stepGroupCount += 1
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
            trailingSegment: lastSeg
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

    /// Mirrors Tauri's `needsTrailingActivity` (`stage-turn-card.tsx:676`):
    /// While a turn is actively running, a trailing `.stepGroup` OWNS the live status indicator
    /// even between tool calls (`hasRunning == false`) so `isTrailingLatest` never flaps and the
    /// active step fold never collapses mid-turn or spawns a duplicate `"Thinking…"` spinner.
    public static func resolveNeedsTrailingActivity(
        isTurnActive: Bool,
        isWaitingOnlyOnBackgroundTasks: Bool,
        lastSegment: FfiTurnLiveSegment?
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
            return hasFollowing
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
            if visibility == .hidden {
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

    /// True when `turn` has any visible assistant/work/body content (using `turn.hasVisibleBody`
    /// plus a live-segment fallback so prompt-only/aborted turns never render empty footers).
    public static func turnHasVisibleBody(_ turn: FfiStageTurn) -> Bool {
        if isCompactionMarkerTurn(turn) {
            return false
        }
        if turn.hasVisibleBody {
            return true
        }
        if nonEmptyTrimmed(turn.footerReplyText) != nil || !turn.turnDiffs.isEmpty {
            return true
        }
        for seg in resolvedSegments(for: turn) {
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
                if case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, _, _) = item,
                   visibility != .hidden,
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

    public static func resolveTurnFooter(
        turn: FfiStageTurn,
        isTurnActive: Bool,
        isLastTurn: Bool = false,
        canFork: Bool
    ) -> OrbitStageTurnFooterModel? {
        guard !isTurnActive, turnHasVisibleBody(turn) else { return nil }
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
            completedAtMs: completedAt
        )
    }

    // MARK: - Tool Step Resolution & SF Symbols

    public static func resolveToolStep(
        status: FfiToolStatus,
        summaryTitle: String,
        detail: FfiToolCallDetail,
        descriptor: FfiToolStepDescriptor?,
        diffFiles: [FfiDiffFile],
        cwd: String
    ) -> OrbitStageResolvedToolStep {
        if let descriptor {
            let target = descriptor.target.isEmpty ? "" : stripWorkspacePrefix(descriptor.target, cwd: cwd)
            let hasDiff = !diffFiles.isEmpty || {
                if case let .fileEdit(_, diff) = detail {
                    return !(diff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                }
                return false
            }()
            let expandable = descriptor.hasExpandableDetail && {
                if case .fileEdit = detail { return hasDiff }
                return true
            }()
            return OrbitStageResolvedToolStep(
                kind: descriptor.kind,
                iconKind: descriptor.iconKind,
                verb: descriptor.verb,
                target: target,
                secondaryMeta: descriptor.secondaryMeta,
                openPath: descriptor.openPath,
                additions: descriptor.additions,
                deletions: descriptor.deletions,
                exitCode: descriptor.exitCode,
                isRunning: descriptor.isRunning || status == .running,
                isFailed: descriptor.isFailed || status == .failed,
                isDenied: descriptor.isDenied || status == .denied,
                hasExpandableDetail: expandable
            )
        }

        let isRunning = status == .running
        let isFailed = status == .failed
        let isDenied = status == .denied

        switch detail {
        case let .shell(command, _, exitCode, outputPreview):
            let cleanCmd = command.trimmingCharacters(in: .whitespacesAndNewlines)
            return OrbitStageResolvedToolStep(
                kind: .shell,
                iconKind: .shell,
                verb: isRunning ? OrbitL10n.tr("Running") : OrbitL10n.tr("Ran"),
                target: cleanCmd.isEmpty ? summaryTitle : cleanCmd,
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: exitCode,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: !cleanCmd.isEmpty || !(outputPreview?.isEmpty ?? true)
            )
        case let .fileRead(path, startLine, endLine):
            let rangeMeta: String? = {
                if let startLine, let endLine { return "L\(startLine)–\(endLine)" }
                if let startLine { return "L\(startLine)" }
                return nil
            }()
            return OrbitStageResolvedToolStep(
                kind: .fileRead,
                iconKind: .fileRead,
                verb: isRunning ? OrbitL10n.tr("Reading") : OrbitL10n.tr("Read"),
                target: stripWorkspacePrefix(path, cwd: cwd),
                secondaryMeta: rangeMeta,
                openPath: path,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: false
            )
        case let .fileEdit(path, unifiedDiff):
            let isCreate = summaryTitle.lowercased().hasPrefix("create")
                || (unifiedDiff?.contains("--- /dev/null") ?? false)
            let additions = diffFiles.reduce(UInt32(0)) { $0 + $1.additions }
            let deletions = diffFiles.reduce(UInt32(0)) { $0 + $1.deletions }
            let hasDiff = !(diffFiles.first?.lines.isEmpty ?? true)
                || !(unifiedDiff?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return OrbitStageResolvedToolStep(
                kind: isCreate ? .fileCreate : .fileEdit,
                iconKind: isCreate ? .fileCreate : .fileEdit,
                verb: isCreate
                    ? (isRunning ? OrbitL10n.tr("Creating") : OrbitL10n.tr("Created"))
                    : (isRunning ? OrbitL10n.tr("Editing") : OrbitL10n.tr("Edited")),
                target: stripWorkspacePrefix(path, cwd: cwd),
                secondaryMeta: nil,
                openPath: path,
                additions: additions,
                deletions: deletions,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: hasDiff
            )
        case let .search(query, scope):
            return OrbitStageResolvedToolStep(
                kind: .search,
                iconKind: .searchText,
                verb: isRunning ? OrbitL10n.tr("Searching") : OrbitL10n.tr("Searched"),
                target: query.isEmpty ? summaryTitle : query,
                secondaryMeta: scope.map { stripWorkspacePrefix($0, cwd: cwd) },
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: false
            )
        case let .subagent(_, role, promptPreview):
            return OrbitStageResolvedToolStep(
                kind: .subagent,
                iconKind: .subagent,
                verb: OrbitL10n.tr("Subagent"),
                target: role.isEmpty ? summaryTitle : role,
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: !promptPreview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        case let .generic(toolName, argumentsJson):
            let trimmedArgs = argumentsJson.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasArgs = !trimmedArgs.isEmpty && trimmedArgs != "{}" && trimmedArgs != "null"
            return OrbitStageResolvedToolStep(
                kind: .generic,
                iconKind: .generic,
                verb: summaryTitle.isEmpty ? toolName : summaryTitle,
                target: "",
                secondaryMeta: nil,
                openPath: nil,
                additions: 0,
                deletions: 0,
                exitCode: nil,
                isRunning: isRunning,
                isFailed: isFailed,
                isDenied: isDenied,
                hasExpandableDetail: hasArgs
            )
        }
    }

    public static func sfSymbol(for iconKind: FfiToolIconKind) -> String {
        switch iconKind {
        case .shell: return "terminal"
        case .fileRead: return "doc.text"
        case .fileCreate: return "doc.badge.plus"
        case .fileEdit: return "pencil.line"
        case .searchText: return "magnifyingglass"
        case .searchFiles: return "doc.text.magnifyingglass"
        case .web: return "globe"
        case .subagent: return "arrow.triangle.branch"
        case .timer: return "timer"
        case .message: return "bubble.left"
        case .plan: return "list.bullet.clipboard"
        case .mcp: return "puzzlepiece.extension"
        case .generic: return "wrench.and.screwdriver"
        }
    }

    /// Canonical Lucide glyph mapping for Stage conversation step traces (1:1 with Tauri Desktop `stage-tool-renderers.tsx`).
    public static func lucideGlyph(for iconKind: FfiToolIconKind) -> OrbitLucideGlyph {
        switch iconKind {
        case .shell: return .terminal
        case .fileRead: return .fileText
        case .fileCreate: return .filePlus2
        case .fileEdit: return .filePenLine
        case .searchText: return .search
        case .searchFiles: return .fileSearch
        case .web: return .globe
        case .subagent: return .gitBranch
        case .timer: return .timer
        case .message: return .messageSquareText
        case .plan: return .scrollText
        case .mcp: return .blocks
        case .generic: return .wrench
        }
    }

    public static func sfSymbol(for badgeKind: OrbitStagePromptBadgeKind) -> String {
        switch badgeKind {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .file: return "doc.text"
        case .folder: return "folder"
        case .gitDiff: return "arrow.left.arrow.right.square"
        case .slash: return "command"
        case .skill: return "sparkles"
        case .command, .terminal: return "terminal"
        case .pr: return "arrow.triangle.pull"
        case .web: return "globe"
        case .quote: return "text.quote"
        case .paste: return "doc.on.clipboard"
        case .element: return "scope"
        case .other: return "paperclip"
        }
    }

    /// Canonical Lucide glyph mapping for Prompt attachment badges (1:1 with Tauri Desktop `stage-prompt-controls.tsx`).
    public static func lucideGlyph(
        for badgeKind: OrbitStagePromptBadgeKind,
        label: String = ""
    ) -> OrbitLucideGlyph {
        switch badgeKind {
        case .image: return .fileImage
        case .video: return .film
        case .audio: return .music
        case .pdf: return .fileText
        case .file: return .fileText
        case .folder: return .folder
        case .gitDiff:
            return label.localizedCaseInsensitiveContains("staged") ? .gitCompareArrows : .fileDiff
        case .slash: return .command
        case .skill: return .sparkles
        case .command, .terminal: return .squareTerminal
        case .pr: return .gitPullRequest
        case .web: return .globe
        case .quote: return .quote
        case .paste: return .fileText
        case .element: return .crosshair
        case .other: return .paperclip
        }
    }

    /// Parses raw unified diff string into `FfiDiffLine` items when `item.diffFiles` has no pre-parsed lines.
    private final class DiffLinesBox: NSObject {
        let byteCost: Int
        let prefix64: String
        let suffix64: String
        let sampleHash: Int
        let lines: [FfiDiffLine]

        init(byteCost: Int, prefix64: String, suffix64: String, sampleHash: Int, lines: [FfiDiffLine]) {
            self.byteCost = byteCost
            self.prefix64 = prefix64
            self.suffix64 = suffix64
            self.sampleHash = sampleHash
            self.lines = lines
        }
    }

    private static let unifiedDiffCache: NSCache<NSString, DiffLinesBox> = {
        let cache = NSCache<NSString, DiffLinesBox>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    public static func clearCaches() {
        unifiedDiffCache.removeAllObjects()
        prettyJsonCache.removeAllObjects()
    }

    private static func contentFingerprint(for text: String) -> (key: NSString, byteCost: Int, prefix64: String, suffix64: String, sampleHash: Int) {
        let utf8 = text.utf8
        let byteCost = utf8.count
        let prefix64 = String(text.prefix(64))
        let suffix64 = String(text.suffix(64))
        var hasher = Hasher()
        hasher.combine(byteCost)
        hasher.combine(prefix64)
        hasher.combine(suffix64)
        if byteCost > 128 {
            // Sample 8 evenly spaced interior slices so large diffs/JSON collide with probability ~0 in O(1).
            let step = max(1, byteCost / 8)
            var offset = step
            while offset < byteCost - 16 {
                let start = utf8.index(utf8.startIndex, offsetBy: offset)
                let end = utf8.index(start, offsetBy: min(16, byteCost - offset))
                for byte in utf8[start..<end] {
                    hasher.combine(byte)
                }
                offset += step
            }
        }
        let sampleHash = hasher.finalize()
        let key: NSString = byteCost <= 4_096
            ? (text as NSString)
            : ("fp:\(byteCost):\(sampleHash)" as NSString)
        return (key, byteCost, prefix64, suffix64, sampleHash)
    }

    public static func parseUnifiedDiffFallback(_ rawDiff: String) -> [FfiDiffLine] {
        guard !rawDiff.isEmpty else { return [] }
        let fp = contentFingerprint(for: rawDiff)
        if let cached = unifiedDiffCache.object(forKey: fp.key),
           cached.byteCost == fp.byteCost,
           cached.sampleHash == fp.sampleHash,
           cached.prefix64 == fp.prefix64,
           cached.suffix64 == fp.suffix64 {
            return cached.lines
        }
        var result: [FfiDiffLine] = []
        rawDiff.enumerateLines { rawLine, _ in
            if rawLine.hasPrefix("+++") || rawLine.hasPrefix("---") || rawLine.hasPrefix("diff --git") || rawLine.hasPrefix("index ") {
                return
            }
            if rawLine.hasPrefix("@@") {
                result.append(FfiDiffLine(kind: .hunkHeader, oldLine: nil, newLine: nil, content: rawLine))
            } else if rawLine.hasPrefix("+") {
                result.append(FfiDiffLine(kind: .added, oldLine: nil, newLine: nil, content: String(rawLine.dropFirst())))
            } else if rawLine.hasPrefix("-") {
                result.append(FfiDiffLine(kind: .removed, oldLine: nil, newLine: nil, content: String(rawLine.dropFirst())))
            } else if rawLine.hasPrefix(" ") {
                result.append(FfiDiffLine(kind: .context, oldLine: nil, newLine: nil, content: String(rawLine.dropFirst())))
            } else if !rawLine.isEmpty {
                result.append(FfiDiffLine(kind: .context, oldLine: nil, newLine: nil, content: rawLine))
            }
        }
        let box = DiffLinesBox(
            byteCost: fp.byteCost,
            prefix64: fp.prefix64,
            suffix64: fp.suffix64,
            sampleHash: fp.sampleHash,
            lines: result
        )
        unifiedDiffCache.setObject(box, forKey: fp.key, cost: max(1, min(fp.byteCost, 512_000)))
        return result
    }

    // MARK: - Stage Activity Wave (Background Subagents / Tasks / Timers / Goal)

    public static func resolveActivityWave(
        isForegroundRunning: Bool,
        runningSubagentCount: Int,
        runningBackgroundTaskCount: Int,
        armedTimerCount: Int,
        hasActiveGoal: Bool
    ) -> OrbitStageActivityWaveModel? {
        guard !isForegroundRunning else { return nil }
        var parts: [String] = []
        if runningSubagentCount > 0 {
            parts.append(
                runningSubagentCount == 1
                    ? OrbitL10n.tr("1 subagent working")
                    : OrbitL10n.fmt("%d subagents working", runningSubagentCount)
            )
        }
        if runningBackgroundTaskCount > 0 {
            parts.append(
                runningBackgroundTaskCount == 1
                    ? OrbitL10n.tr("1 background task running")
                    : OrbitL10n.fmt("%d background tasks running", runningBackgroundTaskCount)
            )
        }
        if armedTimerCount > 0 {
            parts.append(
                armedTimerCount == 1
                    ? OrbitL10n.tr("1 timer armed")
                    : OrbitL10n.fmt("%d timers armed", armedTimerCount)
            )
        }
        if hasActiveGoal && parts.isEmpty {
            parts.append(OrbitL10n.tr("Goal mode active"))
        }
        guard !parts.isEmpty else { return nil }
        let hasRunning = runningSubagentCount > 0 || runningBackgroundTaskCount > 0
        return OrbitStageActivityWaveModel(
            headline: parts.joined(separator: " · "),
            detail: OrbitL10n.tr("Open Overview for live status"),
            hasRunningWork: hasRunning
        )
    }

    // MARK: - In-Stage Find (`⌘F`)

    /// Single-pass in-stage search that captures the first preview snippet AND counts per-turn
    /// occurrences up to `maxOccurrencesPerTurn` without allocating intermediate chunk arrays.
    public static func findMatchesWithOccurrences(
        query: String,
        in turns: [FfiStageTurn],
        maxOccurrencesPerTurn: Int = 25
    ) -> [OrbitStageTurnFindSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxOccurrencesPerTurn > 0 else { return [] }
        let cap = maxOccurrencesPerTurn
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var results: [OrbitStageTurnFindSummary] = []

        for (index, turn) in turns.enumerated() {
            var count = 0
            var firstPreview: String?

            func scan(_ raw: String?) {
                guard count < cap, let raw, !raw.isEmpty else { return }
                var searchStart = raw.startIndex
                while count < cap,
                      let range = raw.range(of: trimmed, options: options, range: searchStart..<raw.endIndex) {
                    if firstPreview == nil {
                        let preview = raw
                            .replacingOccurrences(of: "\n", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        firstPreview = preview.count > 80 ? String(preview.prefix(79)) + "…" : preview
                    }
                    count += 1
                    searchStart = range.upperBound
                }
            }

            if let prompt = turn.userPrompt {
                scan(extractPromptPresentation(from: prompt).cleanText)
            }
            if count < cap, let agentMsg = turn.agentMessage {
                scan(extractPromptPresentation(from: agentMsg).cleanText)
            }
            if count < cap {
                for seg in resolvedSegments(for: turn) {
                    guard count < cap else { break }
                    switch seg {
                    case let .assistantMessage(_, item):
                        if case let .assistantMessage(_, _, text, _, _, _) = item {
                            scan(text)
                        }
                    case let .stepGroup(_, _, items, summary, _, _, _, _, _, _, _, _):
                        scan(summary.label)
                        for item in items {
                            guard count < cap else { break }
                            switch item {
                            case let .assistantThinking(_, _, text, _, _):
                                scan(text)
                            case let .assistantMessage(_, _, text, _, _, _):
                                scan(text)
                            case let .toolCall(_, _, _, title, previewBody, detail, _, _, _):
                                scan(title)
                                scan(previewBody)
                                switch detail {
                                case let .shell(command, _, _, outputPreview):
                                    scan(command)
                                    scan(outputPreview)
                                case let .fileRead(path, _, _):
                                    scan(path)
                                case let .fileEdit(path, unifiedDiff):
                                    scan(path)
                                    scan(unifiedDiff)
                                case let .search(q, scope):
                                    scan(q)
                                    scan(scope)
                                case let .subagent(_, role, promptPreview):
                                    scan(role)
                                    scan(promptPreview)
                                case let .generic(toolName, argumentsJson):
                                    scan(toolName)
                                    scan(argumentsJson)
                                }
                            default:
                                break
                            }
                        }
                    case let .notice(_, item):
                        if case let .notice(_, _, message, retry, _) = item {
                            scan(message)
                            scan(retry?.summary)
                            scan(retry?.detail)
                        }
                    case let .agentMessage(_, item):
                        if case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, _, cleanText, _, _) = item {
                            scan(cleanText ?? text)
                        }
                    case let .compaction(_, label):
                        scan(label)
                    case let .wakeup(_, label):
                        scan(label)
                    }
                }
            }

            if count > 0 {
                results.append(
                    OrbitStageTurnFindSummary(
                        turnKey: turn.key,
                        turnIndex: index,
                        anchorSeq: turn.anchorSeq,
                        preview: firstPreview ?? "",
                        occurrenceCount: count
                    )
                )
            }
        }
        return results
    }

    public static func findMatches(query: String, in turns: [FfiStageTurn]) -> [OrbitStageFindMatch] {
        findMatchesWithOccurrences(query: query, in: turns, maxOccurrencesPerTurn: 1).map { summary in
            OrbitStageFindMatch(
                id: "\(summary.turnKey)#\(summary.turnIndex)",
                turnKey: summary.turnKey,
                turnIndex: summary.turnIndex,
                preview: summary.preview
            )
        }
    }

    // MARK: - Formatting & Path Helpers

    public static func formatCompactDuration(ms: Int64) -> String {
        let totalSeconds = max(0, Int(ms / 1_000))
        if totalSeconds < 60 {
            return "\(totalSeconds)s"
        }
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes < 60 {
            return seconds > 0 ? "\(minutes)m \(seconds)s" : "\(minutes)m"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes > 0 ? "\(hours)h \(remMinutes)m" : "\(hours)h"
    }

    public static func formatRelativeTime(timestampMs: Int64, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        let deltaSec = max(0, Int((nowMs - timestampMs) / 1_000))
        if deltaSec < 45 {
            return OrbitL10n.tr("just now")
        }
        let minutes = deltaSec / 60
        if minutes < 60 {
            return OrbitL10n.fmt("%dm ago", minutes)
        }
        let hours = minutes / 60
        if hours < 24 {
            return OrbitL10n.fmt("%dh ago", hours)
        }
        let days = hours / 24
        if days < 14 {
            return OrbitL10n.fmt("%dd ago", days)
        }
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000.0)
        return shortDateFormatter.string(from: date)
    }

    public static func formatFullTimestamp(timestampMs: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(timestampMs) / 1_000.0)
        return fullTimestampFormatter.string(from: date)
    }

    public static func stripWorkspacePrefix(_ path: String, cwd: String) -> String {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanPath.isEmpty else { return "" }
        let normalizedPath = cleanPath.replacingOccurrences(of: "\\", with: "/")
        if !cleanCwd.isEmpty {
            let prefix = "/\(cleanCwd)/"
            if normalizedPath.hasPrefix(prefix) {
                return String(normalizedPath.dropFirst(prefix.count))
            }
            if normalizedPath.hasPrefix("\(cleanCwd)/") {
                return String(normalizedPath.dropFirst(cleanCwd.count + 1))
            }
        }
        return cleanPath
    }

    private final class PrettyJsonBox: NSObject {
        let byteCost: Int
        let prefix64: String
        let suffix64: String
        let sampleHash: Int
        let formatted: String

        init(byteCost: Int, prefix64: String, suffix64: String, sampleHash: Int, formatted: String) {
            self.byteCost = byteCost
            self.prefix64 = prefix64
            self.suffix64 = suffix64
            self.sampleHash = sampleHash
            self.formatted = formatted
        }
    }

    private static let prettyJsonCache: NSCache<NSString, PrettyJsonBox> = {
        let cache = NSCache<NSString, PrettyJsonBox>()
        cache.countLimit = 128
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    public static func formatPrettyJSONPreview(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let fp = contentFingerprint(for: trimmed)
        if let cached = prettyJsonCache.object(forKey: fp.key),
           cached.byteCost == fp.byteCost,
           cached.sampleHash == fp.sampleHash,
           cached.prefix64 == fp.prefix64,
           cached.suffix64 == fp.suffix64 {
            return cached.formatted
        }
        let formatted: String
        if fp.byteCost > 262_144 {
            formatted = String(trimmed.prefix(32_768)) + "\n… [truncated \(fp.byteCost) bytes]"
        } else if let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
                  let output = String(data: pretty, encoding: .utf8) {
            formatted = output
        } else {
            formatted = trimmed
        }
        let box = PrettyJsonBox(
            byteCost: fp.byteCost,
            prefix64: fp.prefix64,
            suffix64: fp.suffix64,
            sampleHash: fp.sampleHash,
            formatted: formatted
        )
        prettyJsonCache.setObject(box, forKey: fp.key, cost: max(1, min(formatted.utf8.count, 512_000)))
        return formatted
    }

    public static func isVideoPath(_ pathOrName: String) -> Bool {
        let ext = (pathOrName as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext)
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let shortDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    /// Zero-allocation check whether `text` exceeds `threshold` lines, exiting immediately.
    static func lineCountExceeds(_ text: String, threshold: Int) -> Bool {
        if threshold < 0 { return true }
        if text.isEmpty { return false }
        if threshold == 0 { return true }
        var lines = 1
        var prevWasCR = false
        for byte in text.utf8 {
            if byte == 0x0A {
                if !prevWasCR {
                    lines += 1
                    if lines > threshold { return true }
                }
                prevWasCR = false
            } else if byte == 0x0D {
                lines += 1
                if lines > threshold { return true }
                prevWasCR = true
            } else {
                prevWasCR = false
            }
        }
        return false
    }

    private static let fullTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// Resolves which turn is currently active in the reading viewport for the Outline Jump Rail
    /// using O(log N) binary search over monotonically ordered turn frames (120Hz scroll safe).
    public static func resolveActiveVisibleTurnKey(
        framesByKey: [String: CGRect],
        orderedTurnKeys: [String],
        viewportAnchorY: CGFloat
    ) -> String? {
        guard !orderedTurnKeys.isEmpty else { return nil }
        if !framesByKey.isEmpty {
            var lo = 0
            var hi = orderedTurnKeys.count - 1
            var bestIdx: Int? = nil
            var missingFrame = false
            while lo <= hi {
                let mid = (lo + hi) >> 1
                guard let rect = framesByKey[orderedTurnKeys[mid]] else {
                    missingFrame = true
                    break
                }
                if rect.minY <= viewportAnchorY {
                    bestIdx = mid
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            if !missingFrame {
                if let bestIdx {
                    return orderedTurnKeys[bestIdx]
                }
                return orderedTurnKeys.first
            }
        }

        var active: String?
        for key in orderedTurnKeys {
            guard let rect = framesByKey[key] else { continue }
            if active == nil {
                active = key
            }
            if rect.minY <= viewportAnchorY {
                active = key
            } else {
                break
            }
        }
        return active ?? orderedTurnKeys.last
    }
}

/// Pure scroll-geometry model for `NSScrollView`-backed Stage streams.
/// Accounts for `isFlipped` and unified-toolbar `contentInsets` so bottom-pinning,
/// forward-only auto-follow, prepend compensation, and top-pagination never drift or bounce upward.
public struct OrbitMacStageScrollGeometry: Equatable, Sendable {
    public let documentHeight: CGFloat
    public let visibleHeight: CGFloat
    public let contentOriginY: CGFloat
    public let topInset: CGFloat
    public let bottomInset: CGFloat
    public let isFlipped: Bool

    public init(
        documentHeight: CGFloat,
        visibleHeight: CGFloat,
        contentOriginY: CGFloat,
        topInset: CGFloat = 0,
        bottomInset: CGFloat = 0,
        isFlipped: Bool = true
    ) {
        self.documentHeight = documentHeight
        self.visibleHeight = visibleHeight
        self.contentOriginY = contentOriginY
        self.topInset = topInset
        self.bottomInset = bottomInset
        self.isFlipped = isFlipped
    }

    public var minOriginY: CGFloat {
        -topInset
    }

    public var maxOriginY: CGFloat {
        max(minOriginY, documentHeight + bottomInset - visibleHeight)
    }

    public var scrollableHeight: CGFloat {
        max(0, maxOriginY - minOriginY)
    }

    public var topOriginY: CGFloat {
        isFlipped ? minOriginY : maxOriginY
    }

    public var bottomOriginY: CGFloat {
        isFlipped ? maxOriginY : minOriginY
    }

    public var distanceFromTop: CGFloat {
        if isFlipped {
            return max(0, contentOriginY - minOriginY)
        }
        return max(0, maxOriginY - contentOriginY)
    }

    public var distanceFromBottom: CGFloat {
        if isFlipped {
            return max(0, maxOriginY - contentOriginY)
        }
        return max(0, contentOriginY - minOriginY)
    }

    public var isNearBottom: Bool {
        scrollableHeight <= 16 || distanceFromBottom <= OrbitMacStageLogic.jumpToLatestThresholdPx
    }

    /// Tight threshold used to re-engage automatic bottom pinning when scrolling downward back to bottom.
    public var isInPinReengageZone: Bool {
        scrollableHeight <= 16 || distanceFromBottom <= 20
    }

    /// Returns the target `origin.y` to advance forward to the exact bottom during streaming or
    /// layout growth, or `nil` if already at/past bottom so auto-follow NEVER scrolls upward.
    public var forwardAutoFollowOriginY: CGFloat? {
        if isFlipped {
            return bottomOriginY > contentOriginY + 0.5 ? bottomOriginY : nil
        }
        return bottomOriginY < contentOriginY - 0.5 ? bottomOriginY : nil
    }

    /// Gates upward history pagination so opening a conversation never triggers a spurious prepend
    /// while the scroll view is still settling at the bottom.
    public func shouldTriggerTopPagination(initialScrollSettled: Bool) -> Bool {
        guard initialScrollSettled,
              scrollableHeight > 80,
              !isNearBottom else {
            return false
        }
        return distanceFromTop <= OrbitMacStageLogic.topPaginateThresholdPx
    }

    /// Target `origin.y` to bring a turn's `minY` (in top-down SwiftUI coordinates) cleanly below the unified toolbar.
    public func originYForTurn(frameMinY: CGFloat, topPadding: CGFloat = 16) -> CGFloat {
        let desired = isFlipped
            ? (frameMinY - topInset - topPadding)
            : (maxOriginY - (frameMinY - topPadding))
        return min(maxOriginY, max(minOriginY, desired))
    }

    /// Compensated `origin.y` after prepending older turns above the viewport (`0.0pt` drift).
    public func compensatedOriginYAfterPrepend(previousOriginY: CGFloat, addedHeight: CGFloat) -> CGFloat {
        guard addedHeight > 0.5 else { return previousOriginY }
        let shifted = isFlipped ? (previousOriginY + addedHeight) : previousOriginY
        return min(maxOriginY, max(minOriginY, shifted))
    }
}
