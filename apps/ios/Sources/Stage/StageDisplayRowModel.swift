import SwiftUI
import UIKit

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

// MARK: - Persistent Row Expansion State (H-17: Never Auto-Expands Old Groups on Deltas)

@MainActor
final class StageRowExpansionStore: ObservableObject {
    private var groups: [String: StageGroupExpansion] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneToUserCustomizedOnly()
            }
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func group(for id: String) -> StageGroupExpansion {
        if let group = groups[id] { return group }
        if groups.count >= 512 {
            pruneToUserCustomizedOnly()
        }
        let group = StageGroupExpansion()
        groups[id] = group
        return group
    }

    /// Prunes entries without an explicit user toggle (or trims to <= 128 on memory pressure).
    func pruneToUserCustomizedOnly() {
        groups = groups.filter { $0.value.userExpanded != nil }
        if groups.count > 128 {
            groups.removeAll()
        }
    }

    func reset() {
        groups.removeAll()
    }
}

@MainActor
final class StageGroupExpansion: ObservableObject {
    @Published var userExpanded: Bool? = nil
    private var didApplyDefault = false

    func expandByDefaultIfNeeded(_ shouldExpand: Bool) {
        guard shouldExpand, !didApplyDefault else { return }
        didApplyDefault = true
        if userExpanded == nil { userExpanded = true }
    }
}
