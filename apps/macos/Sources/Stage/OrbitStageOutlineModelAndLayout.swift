import AppKit
import Foundation
import SwiftUI

// MARK: - Inline Outline Jump Rail Data Model (`apple-native-client-rfc.md` §7.2 Phase 2)

public struct OrbitStageOutlineEntry: Identifiable, Equatable, Sendable {
    public var id: String { turnKey }
    public let index: Int
    public let turnKey: String
    public let firstBlockKey: String
    public let title: String
    public let hasDiff: Bool
    public let hasError: Bool
    public let anchorSeq: UInt64
    public let isLoaded: Bool

    public init(
        index: Int,
        turnKey: String,
        firstBlockKey: String,
        title: String,
        hasDiff: Bool,
        hasError: Bool,
        anchorSeq: UInt64 = 0,
        isLoaded: Bool = true
    ) {
        self.index = index
        self.turnKey = turnKey
        self.firstBlockKey = firstBlockKey
        self.title = title
        self.hasDiff = hasDiff
        self.hasError = hasError
        self.anchorSeq = anchorSeq
        self.isLoaded = isLoaded
    }
}

public enum OrbitStageOutlineBuilder {
    private static let maxPreviewLength = 120
    public static let unloadedSeqJumpTokenPrefix = "__orbit_unloaded_seq__:"

    public static func unloadedSeqJumpToken(seq: UInt64) -> String {
        "\(unloadedSeqJumpTokenPrefix)\(seq)"
    }

    public static func parseUnloadedSeqJumpToken(_ token: String) -> UInt64? {
        guard token.hasPrefix(unloadedSeqJumpTokenPrefix) else { return nil }
        let suffix = token.dropFirst(unloadedSeqJumpTokenPrefix.count)
        guard let seq = UInt64(suffix), seq > 0 else { return nil }
        return seq
    }

    private static func firstNonEmptyCompactLine(in raw: String, fallbackIndex: Int) -> String {
        var found = ""
        raw.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                found = trimmed
                stop = true
            }
        }
        if found.isEmpty {
            return "Turn \(fallbackIndex + 1)"
        }
        if found.count > maxPreviewLength {
            return String(found.prefix(maxPreviewLength - 1)) + "…"
        }
        return found
    }

    private static func promptSeq(of turn: FfiStageTurn) -> UInt64 {
        if case let .userPrompt(seq, _, _, _, _, _, _, _, _)? = turn.userPrompt, seq > 0 {
            return seq
        }
        return turn.anchorSeq
    }

    /// Extracts a compact jump-rail outline directly from stage turns (for native conversation view).
    public static func build(turns: [FfiStageTurn]) -> [OrbitStageOutlineEntry] {
        var result: [OrbitStageOutlineEntry] = []
        result.reserveCapacity(turns.count)

        for turn in turns {
            if OrbitMacStageLogic.isCompactionMarkerTurn(turn)
                || OrbitMacStageLogic.isSuppressedEmptyStageTurn(turn) {
                continue
            }
            let displayIndex = result.count
            let rawPrompt: String = {
                if let prompt = turn.userPrompt {
                    let pres = OrbitMacStageLogic.extractPromptPresentation(from: prompt)
                    if !pres.cleanText.isEmpty { return pres.cleanText }
                }
                return ""
            }()
            let compactTitle = firstNonEmptyCompactLine(in: rawPrompt, fallbackIndex: displayIndex)
            let hasDiff = !turn.turnDiffs.isEmpty
            let hasError = turn.hasError || turn.workSummaryIncludesFailure
            let anchorSeq = promptSeq(of: turn)

            result.append(
                OrbitStageOutlineEntry(
                    index: displayIndex + 1,
                    turnKey: turn.key,
                    firstBlockKey: turn.key,
                    title: compactTitle,
                    hasDiff: hasDiff,
                    hasError: hasError,
                    anchorSeq: anchorSeq,
                    isLoaded: true
                )
            )
        }
        return result
    }

    /// Merges full-history Rust `insights.outlinePrompts` with currently loaded `turns` so long
    /// conversations show every prompt from turn 1 while preserving loaded diff/error indicators
    /// and routing unloaded clicks cleanly to `paginateUntilSeqLoaded`.
    public static func build(
        turns: [FfiStageTurn],
        outlinePrompts: [SessionOutlinePromptView]
    ) -> [OrbitStageOutlineEntry] {
        let loaded = build(turns: turns)
        guard !outlinePrompts.isEmpty else {
            return loaded
        }

        // Map loaded entries by both `turn.anchorSeq` and `userPrompt.seq` for exact reconciliation.
        var loadedIndexBySeq: [UInt64: Int] = Dictionary(minimumCapacity: loaded.count * 2)
        var loadedTurnCursor = 0
        for turn in turns where !OrbitMacStageLogic.isCompactionMarkerTurn(turn)
            && !OrbitMacStageLogic.isSuppressedEmptyStageTurn(turn) {
            guard loadedTurnCursor < loaded.count else { break }
            if turn.anchorSeq > 0 {
                loadedIndexBySeq[turn.anchorSeq] = loadedTurnCursor
            }
            let pSeq = promptSeq(of: turn)
            if pSeq > 0 {
                loadedIndexBySeq[pSeq] = loadedTurnCursor
            }
            loadedTurnCursor += 1
        }

        // Deduplicate and order outline prompts chronologically.
        var seenSeqs = Set<UInt64>()
        var uniquePrompts: [SessionOutlinePromptView] = []
        uniquePrompts.reserveCapacity(outlinePrompts.count)
        for prompt in outlinePrompts where prompt.seq > 0 {
            if seenSeqs.insert(prompt.seq).inserted {
                uniquePrompts.append(prompt)
            }
        }
        uniquePrompts.sort { $0.seq < $1.seq }

        var consumedLoadedIndices = Set<Int>()
        var merged: [OrbitStageOutlineEntry] = []
        merged.reserveCapacity(max(uniquePrompts.count, loaded.count))

        for prompt in uniquePrompts {
            let nextIndex = merged.count + 1
            if let loadedIdx = loadedIndexBySeq[prompt.seq],
               consumedLoadedIndices.insert(loadedIdx).inserted {
                let item = loaded[loadedIdx]
                let resolvedTitle: String = {
                    if item.title.hasPrefix("Turn "), !prompt.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return firstNonEmptyCompactLine(in: prompt.preview, fallbackIndex: nextIndex - 1)
                    }
                    return item.title
                }()
                merged.append(
                    OrbitStageOutlineEntry(
                        index: nextIndex,
                        turnKey: item.turnKey,
                        firstBlockKey: item.firstBlockKey,
                        title: resolvedTitle,
                        hasDiff: item.hasDiff,
                        hasError: item.hasError,
                        anchorSeq: item.anchorSeq > 0 ? item.anchorSeq : prompt.seq,
                        isLoaded: true
                    )
                )
            } else {
                let title = firstNonEmptyCompactLine(in: prompt.preview, fallbackIndex: nextIndex - 1)
                merged.append(
                    OrbitStageOutlineEntry(
                        index: nextIndex,
                        turnKey: "seq-\(prompt.seq)",
                        firstBlockKey: unloadedSeqJumpToken(seq: prompt.seq),
                        title: title,
                        hasDiff: false,
                        hasError: false,
                        anchorSeq: prompt.seq,
                        isLoaded: false
                    )
                )
            }
        }

        // Append any trailing loaded turns newer than `outlinePrompts` (e.g., optimistic or in-flight turns).
        for (idx, item) in loaded.enumerated() where !consumedLoadedIndices.contains(idx) {
            let nextIndex = merged.count + 1
            merged.append(
                OrbitStageOutlineEntry(
                    index: nextIndex,
                    turnKey: item.turnKey,
                    firstBlockKey: item.firstBlockKey,
                    title: item.title,
                    hasDiff: item.hasDiff,
                    hasError: item.hasError,
                    anchorSeq: item.anchorSeq,
                    isLoaded: true
                )
            )
        }

        return merged
    }

    /// Convenience builder reading both loaded turns and full-history `stage?.insights.outlinePrompts`.
    @MainActor
    public static func build(stageStore: OrbitStageStore) -> [OrbitStageOutlineEntry] {
        let prompts = stageStore.insights?.outlinePrompts ?? stageStore.stage?.insights.outlinePrompts ?? []
        return build(turns: stageStore.turns, outlinePrompts: prompts)
    }

    /// Extracts a compact jump-rail outline from stage turns and flattened render entries.
    public static func build(
        turns: [FfiStageTurn],
        entries: [OrbitStageRenderEntry]
    ) -> [OrbitStageOutlineEntry] {
        var firstBlockByTurn: [String: String] = Dictionary(minimumCapacity: turns.count)
        for entry in entries where firstBlockByTurn[entry.turnKey] == nil {
            firstBlockByTurn[entry.turnKey] = entry.blockKey
        }

        var result: [OrbitStageOutlineEntry] = []
        result.reserveCapacity(turns.count)

        for turn in turns {
            guard let firstBlockKey = firstBlockByTurn[turn.key] else { continue }
            let displayIndex = result.count
            let rawPrompt: String = {
                if case let .userPrompt(_, _, text, displayText, _, _, _, _, _)? = turn.userPrompt {
                    let cleanDisplay = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
                    return cleanDisplay.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : cleanDisplay
                }
                return ""
            }()
            let compactTitle = firstNonEmptyCompactLine(in: rawPrompt, fallbackIndex: displayIndex)
            let hasDiff = !turn.turnDiffs.isEmpty
            let hasError = turn.hasError || turn.workSummaryIncludesFailure

            result.append(
                OrbitStageOutlineEntry(
                    index: displayIndex + 1,
                    turnKey: turn.key,
                    firstBlockKey: firstBlockKey,
                    title: compactTitle,
                    hasDiff: hasDiff,
                    hasError: hasError,
                    anchorSeq: promptSeq(of: turn),
                    isLoaded: true
                )
            )
        }
        return result
    }
}

// MARK: - Canonical 17-Tick Partition & Pure Leading-Edge Layout Geometry

/// Partitions outline entries according to `docs/design/desktop-design-system.md` §6.1:
/// up to 17 recent individual ticks on the leading edge, folding earlier turns `1…N` into a
/// compact 3-bar cluster with a lazy scrollable Liquid Glass popover and O(1) active lookup.
public struct OrbitStageOutlinePartition: Equatable, Sendable {
    public static let maxVisibleRecentTicks: Int = 17

    public let earlier: [OrbitStageOutlineEntry]
    public let recent: [OrbitStageOutlineEntry]
    public let earlierTurnKeys: Set<String>
    public let recentIndexByTurnKey: [String: Int]

    public var hasEarlier: Bool { !earlier.isEmpty }
    public var totalCount: Int { earlier.count + recent.count }
    public var firstRecentNumber: Int { earlier.count + 1 }

    public func isActiveInEarlier(_ turnKey: String?) -> Bool {
        guard let turnKey else { return false }
        return earlierTurnKeys.contains(turnKey)
    }

    public func recentIndex(of turnKey: String?) -> Int? {
        guard let turnKey else { return nil }
        return recentIndexByTurnKey[turnKey]
    }

    public static func partition(
        _ entries: [OrbitStageOutlineEntry],
        maxRecent: Int = maxVisibleRecentTicks
    ) -> OrbitStageOutlinePartition {
        let cap = max(1, maxRecent)
        guard entries.count > cap else {
            var recentIndex: [String: Int] = Dictionary(minimumCapacity: entries.count)
            for (idx, entry) in entries.enumerated() {
                recentIndex[entry.turnKey] = idx
            }
            return OrbitStageOutlinePartition(
                earlier: [],
                recent: entries,
                earlierTurnKeys: [],
                recentIndexByTurnKey: recentIndex
            )
        }
        let splitIndex = entries.count - cap
        let earlier = Array(entries[..<splitIndex])
        let recent = Array(entries[splitIndex...])
        var keys = Set<String>()
        keys.reserveCapacity(earlier.count)
        for entry in earlier {
            keys.insert(entry.turnKey)
        }
        var recentIndex: [String: Int] = Dictionary(minimumCapacity: recent.count)
        for (idx, entry) in recent.enumerated() {
            recentIndex[entry.turnKey] = idx
        }
        return OrbitStageOutlinePartition(
            earlier: earlier,
            recent: recent,
            earlierTurnKeys: keys,
            recentIndexByTurnKey: recentIndex
        )
    }
}

/// Deterministic layout & optical-cascade math shared 1:1 between SwiftUI rendering and AppKit
/// `OrbitOutlineRailHostingView.hitTest(_:)` / `scrollWheel(with:)` — zero `GeometryReader`
/// feedback loops and zero AutoLayout churn on hover or 120Hz scrolling.
public enum OrbitStageOutlineLayout {
    public enum TickEmphasis: Equatable, Sendable {
        case hovered
        case neighborNear
        case neighborFar
        case jumping
        case active
        case resting
    }

    public struct TickVisualMetrics: Equatable, Sendable {
        public let width: CGFloat
        public let height: CGFloat
        public let emphasis: TickEmphasis
    }

    /// Fixed host width so floating Liquid Glass previews and the `Earlier` popover never trigger
    /// AppKit AutoLayout relayout passes or clip shadows while transparent regions pass clicks through.
    public static let hostWidth: CGFloat = 304
    public static let railLeadingPadding: CGFloat = 6
    public static let railHitWidth: CGFloat = 22
    /// Horizontal hit cutoff (`6 + 22 + 2`) for the resting/scrubbing left rail strip.
    public static let railStripHitMaxX: CGFloat = 30
    public static let tickRowHeight: CGFloat = 14
    public static let earlierClusterHeight: CGFloat = 22
    public static let earlierClusterBottomGap: CGFloat = 4
    public static let railVerticalPadding: CGFloat = 6

    /// Horizontal origin of the gliding Liquid Glass preview card (`6 + 22 + 6 gap`).
    public static let previewLeadingX: CGFloat = 34
    public static let previewMaxWidth: CGFloat = 236
    public static let previewVerticalClampPadding: CGFloat = 34

    /// Horizontal origin & geometry of the lazy scrollable `Earlier` Liquid Glass popover.
    public static let popoverLeadingX: CGFloat = 34
    /// Starts flush at the trailing edge of the tick buttons (`6 + 22 = 28`) so the hover bridge
    /// eliminates any gap into the popover without overlapping clickable rail buttons (`[6, 28]`).
    public static let popoverHitBridgeMinX: CGFloat = 28
    public static let popoverWidth: CGFloat = 262
    public static let popoverMaxHeight: CGFloat = 264
    public static let popoverHeaderHeight: CGFloat = 32
    public static let popoverRowHeight: CGFloat = 30
    public static let popoverListVerticalPadding: CGFloat = 8

    /// Computes restrained monochrome optical neighbor cascade metrics for a leading-edge tick.
    public static func tickMetrics(
        index: Int,
        hoveredIndex: Int?,
        isActive: Bool,
        isJumping: Bool
    ) -> TickVisualMetrics {
        if let hoveredIndex {
            let distance = abs(index - hoveredIndex)
            if distance == 0 {
                return TickVisualMetrics(width: 16, height: 3.0, emphasis: .hovered)
            }
            if distance == 1 {
                return TickVisualMetrics(
                    width: isActive ? 13 : 11,
                    height: 2.25,
                    emphasis: .neighborNear
                )
            }
            if distance == 2 {
                return TickVisualMetrics(
                    width: isActive ? 12 : 8.5,
                    height: 2.0,
                    emphasis: .neighborFar
                )
            }
        }
        if isJumping {
            return TickVisualMetrics(width: 13, height: 2.5, emphasis: .jumping)
        }
        if isActive {
            return TickVisualMetrics(width: 12, height: 2.5, emphasis: .active)
        }
        return TickVisualMetrics(width: 6, height: 2.0, emphasis: .resting)
    }

    public static func railStackHeight(recentCount: Int, hasEarlier: Bool) -> CGFloat {
        let cluster = hasEarlier ? (earlierClusterHeight + earlierClusterBottomGap) : 0
        let ticks = CGFloat(max(0, recentCount)) * tickRowHeight
        return cluster + ticks + railVerticalPadding * 2
    }

    /// Top-down hit rectangle of the leading-edge rail strip inside the host view.
    public static func railHitRect(
        inHostSize hostSize: CGSize,
        recentCount: Int,
        hasEarlier: Bool
    ) -> CGRect {
        guard hostSize.width > 0, hostSize.height > 0, recentCount > 0 else { return .zero }
        let totalH = railStackHeight(recentCount: recentCount, hasEarlier: hasEarlier)
        let padY: CGFloat = 4
        let rectH = min(hostSize.height, totalH + padY * 2)
        let minY = max(0, (hostSize.height - rectH) * 0.5)
        return CGRect(x: 0, y: minY, width: min(hostSize.width, railStripHitMaxX), height: rectH)
    }

    /// Top-down vertical center for the gliding Liquid Glass preview card beside `tickIndex`.
    public static func previewCenterY(
        inHostSize hostSize: CGSize,
        tickIndex: Int,
        recentCount: Int,
        hasEarlier: Bool
    ) -> CGFloat {
        guard hostSize.height > 0, recentCount > 0 else { return 0 }
        let totalH = railStackHeight(recentCount: recentCount, hasEarlier: hasEarlier)
        let railTopY = (hostSize.height - totalH) * 0.5
        let ticksTopY = railTopY + railVerticalPadding
            + (hasEarlier ? (earlierClusterHeight + earlierClusterBottomGap) : 0)
        let clampedIdx = min(max(0, tickIndex), max(0, recentCount - 1))
        let rawY = ticksTopY + (CGFloat(clampedIdx) + 0.5) * tickRowHeight
        let pad = min(previewVerticalClampPadding, hostSize.height * 0.5)
        return min(max(pad, rawY), max(pad, hostSize.height - pad))
    }

    public static func popoverHeight(earlierCount: Int, availableHeight: CGFloat) -> CGFloat {
        let count = max(1, earlierCount)
        let rowGaps = CGFloat(max(0, count - 1))
        let natural = popoverHeaderHeight + 1 + popoverListVerticalPadding
            + CGFloat(count) * popoverRowHeight + rowGaps
        let cap = min(popoverMaxHeight, max(96, availableHeight - 16))
        return min(natural, cap)
    }

    /// Top-down visual frame of the `Earlier` Liquid Glass popover aligned beside the top cluster.
    public static func popoverVisualRect(
        inHostSize hostSize: CGSize,
        earlierCount: Int,
        recentCount: Int
    ) -> CGRect {
        guard hostSize.width > 0, hostSize.height > 0, earlierCount > 0 else { return .zero }
        let totalH = railStackHeight(recentCount: recentCount, hasEarlier: true)
        let railTopY = (hostSize.height - totalH) * 0.5
        let clusterCenterY = railTopY + railVerticalPadding + earlierClusterHeight * 0.5
        let popH = popoverHeight(earlierCount: earlierCount, availableHeight: hostSize.height)
        let idealMinY = clusterCenterY - 22
        let clampedMinY = min(max(8, idealMinY), max(8, hostSize.height - popH - 8))
        let clampedWidth = min(popoverWidth, max(120, hostSize.width - popoverLeadingX - 6))
        return CGRect(x: popoverLeadingX, y: clampedMinY, width: clampedWidth, height: popH)
    }

    /// Top-down interactive hit rectangle for the `Earlier` popover including its 8pt hover bridge.
    public static func popoverInteractiveHitRect(
        inHostSize hostSize: CGSize,
        earlierCount: Int,
        recentCount: Int
    ) -> CGRect {
        let visual = popoverVisualRect(
            inHostSize: hostSize,
            earlierCount: earlierCount,
            recentCount: recentCount
        )
        guard !visual.isEmpty else { return .zero }
        let deltaX = max(0, visual.minX - popoverHitBridgeMinX)
        return CGRect(
            x: popoverHitBridgeMinX,
            y: visual.minY,
            width: visual.width + deltaX,
            height: visual.height
        )
    }

    /// Exact hit-testing rule shared by `OrbitOutlineRailHostingView` and unit tests:
    /// - Transparent areas outside the narrow left rail pass clicks/selection/scroll straight through.
    /// - The non-interactive gliding preview card NEVER blocks hits (`isEarlierPopoverOpen == false`).
    /// - Only the rail strip and (when open) the `Earlier` popover + bridge accept pointer events.
    public static func shouldInterceptHit(
        at topDownPoint: CGPoint,
        hostSize: CGSize,
        partition: OrbitStageOutlinePartition,
        isEarlierPopoverOpen: Bool
    ) -> Bool {
        guard partition.totalCount >= 2 else { return false }
        let railRect = railHitRect(
            inHostSize: hostSize,
            recentCount: partition.recent.count,
            hasEarlier: partition.hasEarlier
        )
        if railRect.contains(topDownPoint) {
            return true
        }
        if isEarlierPopoverOpen && partition.hasEarlier {
            let popRect = popoverInteractiveHitRect(
                inHostSize: hostSize,
                earlierCount: partition.earlier.count,
                recentCount: partition.recent.count
            )
            return popRect.contains(topDownPoint)
        }
        return false
    }
}
