import AppKit
import Foundation
import Observation
import os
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
            if OrbitMacStageLogic.isCompactionMarkerTurn(turn) {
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
        for turn in turns where !OrbitMacStageLogic.isCompactionMarkerTurn(turn) {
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

// MARK: - Persistent `@Observable` Rail State Box

/// Persistent `@Observable` state box for `OrbitStageOutlineRailView` so AppKit containers update
/// `entries` / `activeTurnKey` in place without ever overwriting `NSHostingView.rootView`, and
/// precompute the 17-tick partition + O(1) lookup set outside SwiftUI `body`.
@MainActor
@Observable
final class OrbitStageOutlineRailModel {
    var entries: [OrbitStageOutlineEntry] {
        didSet {
            if entries != oldValue {
                partition = OrbitStageOutlinePartition.partition(entries)
                if !partition.hasEarlier && isEarlierPopoverOpen {
                    isEarlierPopoverOpen = false
                }
            }
        }
    }

    private(set) var partition: OrbitStageOutlinePartition
    var activeTurnKey: String? = nil
    var jumpingTurnKey: String? = nil
    var isVisible: Bool = false {
        didSet {
            if !isVisible && oldValue {
                resetTransientState()
            }
        }
    }

    var isEarlierPopoverOpen: Bool = false {
        didSet {
            if isEarlierPopoverOpen != oldValue {
                syncTransientMonitorState()
            }
        }
    }

    @ObservationIgnored var isPreviewActive: Bool = false {
        didSet {
            if isPreviewActive != oldValue {
                syncTransientMonitorState()
            }
        }
    }

    private(set) var dismissTransientNonce: UInt64 = 0
    @ObservationIgnored var onTransientMonitorNeededChanged: ((Bool) -> Void)?
    @ObservationIgnored var onDismissTransientUI: (() -> Void)?
    @ObservationIgnored var onJumpToUnloadedSeq: ((UInt64) -> Void)?
    @ObservationIgnored private var clearJumpTask: Task<Void, Never>?

    init(
        entries: [OrbitStageOutlineEntry] = [],
        activeTurnKey: String? = nil,
        isVisible: Bool = false
    ) {
        self.entries = entries
        self.partition = OrbitStageOutlinePartition.partition(entries)
        self.activeTurnKey = activeTurnKey
        self.isVisible = isVisible
    }

    /// Binds unloaded full-history outline jumps directly to `store.ui.requestJump(hostId:agentId:seq:highlight:)`.
    func bindFullHistoryJump(store: OrbitMacAppStore, hostId: String, agentId: String) {
        onJumpToUnloadedSeq = { [weak store] seq in
            store?.ui.requestJump(hostId: hostId, agentId: agentId, seq: seq, highlight: false)
        }
    }

    /// Updates entries from both loaded `turns` and full-history `stageStore.insights?.outlinePrompts`.
    func syncEntries(from stageStore: OrbitStageStore?, store: OrbitMacAppStore? = nil) {
        guard let stageStore else {
            if !entries.isEmpty { entries = [] }
            onJumpToUnloadedSeq = nil
            return
        }
        let next = OrbitStageOutlineBuilder.build(stageStore: stageStore)
        if entries != next {
            entries = next
        }
        if let store {
            bindFullHistoryJump(
                store: store,
                hostId: stageStore.scope.hostId,
                agentId: stageStore.scope.agentId
            )
        }
    }

    func markJumping(to turnKey: String) {
        clearJumpTask?.cancel()
        jumpingTurnKey = turnKey
        clearJumpTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 320_000_000)
            } catch {
                return
            }
            guard let self, self.jumpingTurnKey == turnKey else { return }
            self.jumpingTurnKey = nil
        }
    }

    func dismissTransientUI() {
        if isEarlierPopoverOpen {
            isEarlierPopoverOpen = false
        }
        if isPreviewActive {
            isPreviewActive = false
        }
        dismissTransientNonce &+= 1
        onDismissTransientUI?()
    }

    func resetTransientState() {
        clearJumpTask?.cancel()
        clearJumpTask = nil
        if jumpingTurnKey != nil {
            jumpingTurnKey = nil
        }
        dismissTransientUI()
        onTransientMonitorNeededChanged?(false)
    }

    private func syncTransientMonitorState() {
        onTransientMonitorNeededChanged?(isVisible && (isEarlierPopoverOpen || isPreviewActive))
    }
}

// MARK: - Pass-Through AppKit Hosting View (Zero Click/Scroll Interference + Zero Idle Monitors)

/// Custom `NSHostingView` that:
/// 1. Passes clicks, text selection, and drags straight through transparent regions & the floating
///    gliding preview card to the Conversation Stage underneath.
/// 2. Forwards trackpad/mouse `scrollWheel(with:)` events to the Conversation `NSScrollView`
///    whenever the pointer is not inside an open `Earlier` popover (zero left-edge scroll dead-zone).
/// 3. Installs a lightweight local `NSEvent` monitor ONLY while a preview or `Earlier` popover is
///    active so Escape and outside clicks dismiss cleanly without ever stealing Composer focus.
private final class OrbitOutlineEventMonitorBox: @unchecked Sendable {
    private struct TokenBox: @unchecked Sendable {
        let token: Any
    }

    private let lock = OSAllocatedUnfairLock<Any?>(initialState: nil)

    var hasMonitor: Bool {
        lock.withLock { $0 != nil }
    }

    func store(_ monitor: Any?) {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = monitor
            return old
        }
        Self.removeIfNeeded(previous)
    }

    func invalidate() {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = nil
            return old
        }
        Self.removeIfNeeded(previous)
    }

    deinit {
        invalidate()
    }

    private static func removeIfNeeded(_ monitor: Any?) {
        guard let monitor else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(monitor)
        } else {
            let box = TokenBox(token: monitor)
            DispatchQueue.main.async {
                NSEvent.removeMonitor(box.token)
            }
        }
    }
}

@MainActor
final class OrbitOutlineRailHostingView: NSHostingView<OrbitStageOutlineRailView> {
    weak var railModel: OrbitStageOutlineRailModel? {
        didSet {
            oldValue?.onTransientMonitorNeededChanged = nil
            railModel?.onTransientMonitorNeededChanged = { [weak self] needed in
                self?.setTransientEventMonitorActive(needed)
            }
            let needed = railModel.map { $0.isVisible && ($0.isEarlierPopoverOpen || $0.isPreviewActive) } ?? false
            setTransientEventMonitorActive(needed)
        }
    }

    var onUnhandledScrollWheel: ((NSEvent) -> Void)?
    private let eventMonitorBox = OrbitOutlineEventMonitorBox()

    deinit {
        eventMonitorBox.invalidate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden,
              alphaValue > 0.01,
              let model = railModel,
              model.isVisible else {
            return nil
        }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        let topDown = topDownPoint(fromLocal: local)
        guard OrbitStageOutlineLayout.shouldInterceptHit(
            at: topDown,
            hostSize: bounds.size,
            partition: model.partition,
            isEarlierPopoverOpen: model.isEarlierPopoverOpen
        ) else {
            return nil
        }
        return super.hitTest(point)
    }

    override func scrollWheel(with event: NSEvent) {
        if let model = railModel,
           model.isEarlierPopoverOpen,
           model.partition.hasEarlier {
            let local = convert(event.locationInWindow, from: nil)
            let topDown = topDownPoint(fromLocal: local)
            let popRect = OrbitStageOutlineLayout.popoverVisualRect(
                inHostSize: bounds.size,
                earlierCount: model.partition.earlier.count,
                recentCount: model.partition.recent.count
            )
            if popRect.contains(topDown) {
                super.scrollWheel(with: event)
                return
            }
        }
        if let onUnhandledScrollWheel {
            onUnhandledScrollWheel(event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            teardownEventMonitor()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            teardownEventMonitor()
        } else if let model = railModel,
                  model.isVisible && (model.isEarlierPopoverOpen || model.isPreviewActive) {
            setTransientEventMonitorActive(true)
        }
    }

    func setTransientEventMonitorActive(_ active: Bool) {
        if !active {
            teardownEventMonitor()
            return
        }
        guard !eventMonitorBox.hasMonitor, window != nil else { return }
        let monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            guard let model = self.railModel else {
                self.teardownEventMonitor()
                return event
            }
            guard let window = self.window, event.window === window else {
                return event
            }
            if event.type == .keyDown {
                let hasModifiers = !event.modifierFlags
                    .intersection([.command, .option, .control, .shift])
                    .isEmpty
                if event.keyCode == 53 && !hasModifiers {
                    // Never hijack Escape while an IME has active marked composition text.
                    if let textInput = window.firstResponder as? NSTextInputClient,
                       textInput.hasMarkedText() {
                        return event
                    }
                    let wasPopoverOpen = model.isEarlierPopoverOpen
                    if wasPopoverOpen || model.isPreviewActive {
                        model.dismissTransientUI()
                        return wasPopoverOpen ? nil : event
                    }
                }
                return event
            }

            // Outside click closes an open `Earlier` popover without consuming the click.
            if model.isEarlierPopoverOpen {
                let local = self.convert(event.locationInWindow, from: nil)
                let topDown = self.topDownPoint(fromLocal: local)
                let insideInteractive = self.bounds.contains(local)
                    && OrbitStageOutlineLayout.shouldInterceptHit(
                        at: topDown,
                        hostSize: self.bounds.size,
                        partition: model.partition,
                        isEarlierPopoverOpen: true
                    )
                if !insideInteractive {
                    model.dismissTransientUI()
                }
            }
            return event
        }
        eventMonitorBox.store(monitor)
    }

    func teardownEventMonitor() {
        eventMonitorBox.invalidate()
    }

    private func topDownPoint(fromLocal local: NSPoint) -> CGPoint {
        CGPoint(
            x: local.x,
            y: isFlipped ? local.y : (bounds.height - local.y)
        )
    }
}

// MARK: - Serene Leading-Edge macOS 26 Liquid Glass Jump Rail

struct OrbitStageOutlineRailView: View {
    @Bindable var model: OrbitStageOutlineRailModel
    let onJumpToBlock: (String) -> Void
    var onJumpToUnloadedSeq: ((UInt64) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Keyed by stable `turnKey` (never slot index) so appending turns past 17 never stales
    /// `.equatable()` row closures or shifts the hovered tick to the wrong prompt.
    @State private var hoveredTurnKey: String? = nil
    @State private var lastPreviewTickIndex: Int = 0
    @State private var isPreviewGliding: Bool = false
    @State private var isClusterHovered: Bool = false
    @State private var isPopoverHovered: Bool = false
    @State private var isEarlierPinned: Bool = false
    @State private var previewDismissTask: Task<Void, Never>? = nil
    @State private var earlierCloseTask: Task<Void, Never>? = nil
    @State private var tickIntentCloseEarlierTask: Task<Void, Never>? = nil

    var body: some View {
        let partition = model.partition
        let shouldShow = model.isVisible && partition.totalCount >= 2

        Group {
            if shouldShow {
                GeometryReader { proxy in
                    let hostSize = proxy.size
                    let activeTurnKey = model.activeTurnKey
                    let jumpingTurnKey = model.jumpingTurnKey
                    let isEarlierOpen = model.isEarlierPopoverOpen && partition.hasEarlier
                    let hoveredIdx = hoveredTurnKey.flatMap { partition.recentIndex(of: $0) }
                    let resolvedPreviewIdx = hoveredIdx ?? min(lastPreviewTickIndex, max(0, partition.recent.count - 1))
                    let currentPreviewY = OrbitStageOutlineLayout.previewCenterY(
                        inHostSize: hostSize,
                        tickIndex: resolvedPreviewIdx,
                        recentCount: partition.recent.count,
                        hasEarlier: partition.hasEarlier
                    )

                    ZStack(alignment: .topLeading) {
                        // 1. Leading-Edge Vertical Rail (Optional 3-bar Earlier cluster + up to 17 recent ticks)
                        // Vertically centered via layout frame (not `.offset`) so AppKit hitTest,
                        // NSTrackingArea hover rects, and VoiceOver frames align 1:1 with geometry math.
                        VStack(alignment: .leading, spacing: 0) {
                            if partition.hasEarlier {
                                OrbitOutlineEarlierClusterButton(
                                    earlierCount: partition.earlier.count,
                                    isActiveInEarlier: partition.isActiveInEarlier(activeTurnKey),
                                    isJumpingInEarlier: partition.isActiveInEarlier(jumpingTurnKey),
                                    isHovered: isClusterHovered,
                                    isOpen: isEarlierOpen,
                                    reduceMotion: reduceMotion,
                                    onHoverChanged: { hovering in
                                        handleClusterHover(hovering)
                                    },
                                    onTap: {
                                        handleClusterTap()
                                    }
                                )
                                .equatable()
                                .padding(.bottom, OrbitStageOutlineLayout.earlierClusterBottomGap)
                            }

                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(partition.recent.enumerated()), id: \.element.id) { idx, entry in
                                    let isActive = entry.turnKey == activeTurnKey
                                    let isJumping = entry.turnKey == jumpingTurnKey
                                    let metrics = OrbitStageOutlineLayout.tickMetrics(
                                        index: idx,
                                        hoveredIndex: isEarlierOpen ? nil : hoveredIdx,
                                        isActive: isActive,
                                        isJumping: isJumping
                                    )
                                    let entryTurnKey = entry.turnKey
                                    OrbitOutlineTickRow(
                                        entry: entry,
                                        metrics: metrics,
                                        isActive: isActive,
                                        reduceMotion: reduceMotion,
                                        onHoverChanged: { hovering in
                                            handleTickHover(
                                                turnKey: entryTurnKey,
                                                hovering: hovering
                                            )
                                        },
                                        onSelect: {
                                            jumpTo(entry)
                                        }
                                    )
                                    .equatable()
                                }
                            }
                            .onHover { hovering in
                                if !hovering {
                                    tickIntentCloseEarlierTask?.cancel()
                                    tickIntentCloseEarlierTask = nil
                                    clearTickHoverImmediately()
                                }
                            }
                        }
                        .padding(.vertical, OrbitStageOutlineLayout.railVerticalPadding)
                        .padding(.leading, OrbitStageOutlineLayout.railLeadingPadding)
                        .frame(height: hostSize.height, alignment: .leading)

                        // 2. Non-Interactive Gliding Liquid Glass Preview Pill (mounted ONLY while hovering a tick).
                        // Positioning lives on the outer anchor so `.transition(.scale(...))` pivots strictly
                        // around the pill's own leading edge with zero vertical drift toward y = 0.
                        Color.clear
                            .frame(
                                width: OrbitStageOutlineLayout.previewMaxWidth,
                                height: 0,
                                alignment: .leading
                            )
                            .overlay(alignment: .leading) {
                                if !isEarlierOpen,
                                   let idx = hoveredIdx,
                                   idx < partition.recent.count {
                                    let entry = partition.recent[idx]
                                    OrbitOutlineGlidingPreviewCard(
                                        entry: entry,
                                        isActive: entry.turnKey == activeTurnKey
                                    )
                                    .equatable()
                                    .transition(
                                        .opacity.combined(
                                            with: .scale(scale: 0.96, anchor: .leading)
                                        )
                                    )
                                }
                            }
                            .offset(
                                x: OrbitStageOutlineLayout.previewLeadingX,
                                y: currentPreviewY
                            )
                            .animation(
                                isPreviewGliding
                                    ? OrbitMotion.resolve(.easeOut(duration: 0.10), reduceMotion: reduceMotion)
                                    : nil,
                                value: currentPreviewY
                            )
                            .allowsHitTesting(false)

                        // 3. Lazy Scrollable `Earlier` Liquid Glass Popover (mounted ONLY when open).
                        // Outer anchor positions at `(popoverHitBridgeMinX, popRect.minY)` so `.transition(.scale)`
                        // pivots at the popover's own top-leading corner and bridge starts flush at x = 28 (zero tick overlap).
                        if partition.hasEarlier {
                            let popRect = OrbitStageOutlineLayout.popoverVisualRect(
                                inHostSize: hostSize,
                                earlierCount: partition.earlier.count,
                                recentCount: partition.recent.count
                            )
                            let bridgeWidth = max(0, popRect.minX - OrbitStageOutlineLayout.popoverHitBridgeMinX)

                            Color.clear
                                .frame(width: 0, height: 0)
                                .overlay(alignment: .topLeading) {
                                    if isEarlierOpen {
                                        HStack(alignment: .top, spacing: 0) {
                                            Color.clear
                                                .frame(width: bridgeWidth, height: popRect.height)
                                                .contentShape(Rectangle())

                                            OrbitOutlineEarlierPopover(
                                                earlier: partition.earlier,
                                                activeTurnKey: activeTurnKey,
                                                isActiveInEarlier: partition.isActiveInEarlier(activeTurnKey),
                                                jumpingTurnKey: jumpingTurnKey,
                                                width: popRect.width,
                                                height: popRect.height,
                                                onSelect: { entry in
                                                    closeEarlierPopoverImmediately()
                                                    jumpTo(entry)
                                                }
                                            )
                                        }
                                        .onHover { hovering in
                                            handlePopoverHover(hovering)
                                        }
                                        .transition(
                                            .opacity.combined(
                                                with: .scale(scale: 0.96, anchor: .topLeading)
                                            )
                                        )
                                    }
                                }
                                .padding(.leading, OrbitStageOutlineLayout.popoverHitBridgeMinX)
                                .padding(.top, popRect.minY)
                        }
                    }
                    .frame(width: hostSize.width, height: hostSize.height, alignment: .topLeading)
                }
            }
        }
        .onChange(of: model.dismissTransientNonce) { _, _ in
            dismissAllLocalHover()
        }
        .onDisappear {
            dismissAllLocalHover()
            model.isEarlierPopoverOpen = false
        }
        .onChange(of: shouldShow) { _, visible in
            if !visible {
                dismissAllLocalHover()
                model.isEarlierPopoverOpen = false
            }
        }
        .onChange(of: model.isEarlierPopoverOpen) { _, open in
            if !open {
                earlierCloseTask?.cancel()
                earlierCloseTask = nil
                tickIntentCloseEarlierTask?.cancel()
                tickIntentCloseEarlierTask = nil
                isPopoverHovered = false
                isClusterHovered = false
                isEarlierPinned = false
            }
        }
        .onChange(of: partition) { _, newPartition in
            if let key = hoveredTurnKey, newPartition.recentIndex(of: key) == nil {
                clearTickHoverImmediately()
            }
        }
    }

    // MARK: - Interaction State Machine

    private func handleTickHover(turnKey: String, hovering: Bool) {
        if hovering {
            previewDismissTask?.cancel()
            previewDismissTask = nil

            if model.isEarlierPopoverOpen {
                // Grace delay prevents diagonal pointer movement from the Earlier cluster across
                // Tick 0 into the popover from slamming the popover closed unintentionally.
                tickIntentCloseEarlierTask?.cancel()
                tickIntentCloseEarlierTask = Task { @MainActor in
                    do {
                        try await Task.sleep(nanoseconds: 140_000_000)
                    } catch {
                        return
                    }
                    guard !isPopoverHovered && !isClusterHovered else { return }
                    if model.isEarlierPopoverOpen {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            model.isEarlierPopoverOpen = false
                        }
                    }
                    activateTickPreview(turnKey: turnKey)
                }
                return
            }

            activateTickPreview(turnKey: turnKey)
        } else {
            tickIntentCloseEarlierTask?.cancel()
            tickIntentCloseEarlierTask = nil
            if hoveredTurnKey == turnKey {
                // Brief 40ms grace avoids flicker when SwiftUI emits leave(i) before enter(i+1).
                previewDismissTask?.cancel()
                previewDismissTask = Task { @MainActor in
                    do {
                        try await Task.sleep(nanoseconds: 40_000_000)
                    } catch {
                        return
                    }
                    if hoveredTurnKey == turnKey {
                        OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.095), reduceMotion: reduceMotion) {
                            hoveredTurnKey = nil
                        }
                        isPreviewGliding = false
                        model.isPreviewActive = false
                    }
                }
            }
        }
    }

    private func activateTickPreview(turnKey: String) {
        guard let idx = model.partition.recentIndex(of: turnKey) else { return }
        let wasOpen = hoveredTurnKey != nil
        isPreviewGliding = wasOpen
        lastPreviewTickIndex = idx
        if hoveredTurnKey != turnKey {
            let anim: Animation = wasOpen ? .easeOut(duration: 0.10) : OrbitMotion.fast
            OrbitMotion.withResolvedAnimation(anim, reduceMotion: reduceMotion) {
                hoveredTurnKey = turnKey
            }
        }
        model.isPreviewActive = true
    }

    private func clearTickHoverImmediately() {
        previewDismissTask?.cancel()
        previewDismissTask = nil
        if hoveredTurnKey != nil {
            OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.095), reduceMotion: reduceMotion) {
                hoveredTurnKey = nil
            }
        }
        isPreviewGliding = false
        model.isPreviewActive = false
    }

    private func handleClusterHover(_ hovering: Bool) {
        isClusterHovered = hovering
        if hovering {
            earlierCloseTask?.cancel()
            earlierCloseTask = nil
            tickIntentCloseEarlierTask?.cancel()
            tickIntentCloseEarlierTask = nil
            clearTickHoverImmediately()
            if !model.isEarlierPopoverOpen {
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                    model.isEarlierPopoverOpen = true
                }
            }
        } else {
            scheduleEarlierCloseIfUnhovered()
        }
    }

    private func handlePopoverHover(_ hovering: Bool) {
        isPopoverHovered = hovering
        if hovering {
            earlierCloseTask?.cancel()
            earlierCloseTask = nil
            tickIntentCloseEarlierTask?.cancel()
            tickIntentCloseEarlierTask = nil
        } else {
            scheduleEarlierCloseIfUnhovered()
        }
    }

    /// Hovering the 3-bar cluster opens `Earlier` transiently; clicking while open pins it instead
    /// of immediately slamming it shut, and clicking again while pinned closes it cleanly.
    private func handleClusterTap() {
        earlierCloseTask?.cancel()
        earlierCloseTask = nil
        tickIntentCloseEarlierTask?.cancel()
        tickIntentCloseEarlierTask = nil
        clearTickHoverImmediately()
        if !model.isEarlierPopoverOpen {
            isEarlierPinned = true
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                model.isEarlierPopoverOpen = true
            }
        } else if !isEarlierPinned {
            isEarlierPinned = true
        } else {
            closeEarlierPopoverImmediately()
        }
    }

    private func scheduleEarlierCloseIfUnhovered() {
        guard !isEarlierPinned else { return }
        earlierCloseTask?.cancel()
        earlierCloseTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            if !isEarlierPinned && !isClusterHovered && !isPopoverHovered && model.isEarlierPopoverOpen {
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    model.isEarlierPopoverOpen = false
                }
            }
        }
    }

    private func closeEarlierPopoverImmediately() {
        earlierCloseTask?.cancel()
        earlierCloseTask = nil
        tickIntentCloseEarlierTask?.cancel()
        tickIntentCloseEarlierTask = nil
        isClusterHovered = false
        isPopoverHovered = false
        isEarlierPinned = false
        if model.isEarlierPopoverOpen {
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                model.isEarlierPopoverOpen = false
            }
        }
    }

    private func dismissAllLocalHover() {
        previewDismissTask?.cancel()
        previewDismissTask = nil
        earlierCloseTask?.cancel()
        earlierCloseTask = nil
        tickIntentCloseEarlierTask?.cancel()
        tickIntentCloseEarlierTask = nil
        isClusterHovered = false
        isPopoverHovered = false
        isEarlierPinned = false
        if hoveredTurnKey != nil {
            OrbitMotion.withResolvedAnimation(.easeOut(duration: 0.095), reduceMotion: reduceMotion) {
                hoveredTurnKey = nil
            }
        }
        isPreviewGliding = false
        model.isPreviewActive = false
    }

    private func jumpTo(_ entry: OrbitStageOutlineEntry) {
        if model.isEarlierPopoverOpen {
            closeEarlierPopoverImmediately()
        }
        model.markJumping(to: entry.turnKey)
        if !entry.isLoaded, entry.anchorSeq > 0 {
            if let handler = onJumpToUnloadedSeq ?? model.onJumpToUnloadedSeq {
                handler(entry.anchorSeq)
            } else {
                onJumpToBlock(OrbitStageOutlineBuilder.unloadedSeqJumpToken(seq: entry.anchorSeq))
            }
            return
        }
        onJumpToBlock(entry.firstBlockKey)
    }
}

// MARK: - Equatable Leaf Subviews (O(1) Diffing at 120Hz)

private struct OrbitOutlineTickRow: View, Equatable {
    let entry: OrbitStageOutlineEntry
    let metrics: OrbitStageOutlineLayout.TickVisualMetrics
    let isActive: Bool
    let reduceMotion: Bool
    let onHoverChanged: (Bool) -> Void
    let onSelect: () -> Void

    static func == (lhs: OrbitOutlineTickRow, rhs: OrbitOutlineTickRow) -> Bool {
        lhs.entry == rhs.entry
            && lhs.metrics == rhs.metrics
            && lhs.isActive == rhs.isActive
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 0) {
                Capsule(style: .continuous)
                    .fill(tickFillColor)
                    .frame(width: metrics.width, height: metrics.height)
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                        value: metrics
                    )
                Spacer(minLength: 0)
            }
            .frame(
                width: OrbitStageOutlineLayout.railHitWidth,
                height: OrbitStageOutlineLayout.tickRowHeight,
                alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChanged)
        .accessibilityLabel("#\(entry.index) \(entry.title)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var tickFillColor: Color {
        if entry.hasError {
            switch metrics.emphasis {
            case .hovered, .jumping, .active:
                return Color(nsColor: .systemRed)
            case .neighborNear:
                return Color(nsColor: .systemRed).opacity(0.84)
            case .neighborFar:
                return Color(nsColor: .systemRed).opacity(0.70)
            case .resting:
                return Color(nsColor: .systemRed).opacity(0.62)
            }
        }
        switch metrics.emphasis {
        case .hovered:
            return Color(nsColor: .labelColor)
        case .jumping:
            return Color(nsColor: .labelColor).opacity(0.92)
        case .active:
            return Color(nsColor: .labelColor).opacity(0.74)
        case .neighborNear:
            return Color(nsColor: .secondaryLabelColor).opacity(0.82)
        case .neighborFar:
            return Color(nsColor: .secondaryLabelColor).opacity(0.50)
        case .resting:
            return Color(nsColor: .tertiaryLabelColor).opacity(0.62)
        }
    }
}

private struct OrbitOutlineEarlierClusterButton: View, Equatable {
    let earlierCount: Int
    let isActiveInEarlier: Bool
    let isJumpingInEarlier: Bool
    let isHovered: Bool
    let isOpen: Bool
    let reduceMotion: Bool
    let onHoverChanged: (Bool) -> Void
    let onTap: () -> Void

    static func == (lhs: OrbitOutlineEarlierClusterButton, rhs: OrbitOutlineEarlierClusterButton) -> Bool {
        lhs.earlierCount == rhs.earlierCount
            && lhs.isActiveInEarlier == rhs.isActiveInEarlier
            && lhs.isJumpingInEarlier == rhs.isJumpingInEarlier
            && lhs.isHovered == rhs.isHovered
            && lhs.isOpen == rhs.isOpen
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 2.5) {
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: barWidth(for: 0), height: 2.0)
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: barWidth(for: 1), height: 2.0)
                Capsule(style: .continuous)
                    .fill(barColor)
                    .frame(width: barWidth(for: 2), height: 2.0)
            }
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: visualTier
            )
            .frame(
                width: OrbitStageOutlineLayout.railHitWidth,
                height: OrbitStageOutlineLayout.earlierClusterHeight,
                alignment: .leading
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover(perform: onHoverChanged)
        .accessibilityLabel("\(OrbitL10n.tr("Earlier")) (1–\(earlierCount))")
    }

    private var visualTier: Int {
        if isOpen || isHovered { return 2 }
        if isActiveInEarlier || isJumpingInEarlier { return 1 }
        return 0
    }

    private func barWidth(for row: Int) -> CGFloat {
        if isOpen || isHovered {
            switch row {
            case 0: return 9.5
            case 1: return 14.0
            default: return 11.0
            }
        }
        if isActiveInEarlier || isJumpingInEarlier {
            switch row {
            case 0: return 7.0
            case 1: return 11.0
            default: return 8.5
            }
        }
        switch row {
        case 0: return 4.5
        case 1: return 7.5
        default: return 5.5
        }
    }

    private var barColor: Color {
        if isOpen || isHovered {
            return Color(nsColor: .labelColor)
        }
        if isActiveInEarlier || isJumpingInEarlier {
            return Color(nsColor: .secondaryLabelColor).opacity(0.88)
        }
        return Color(nsColor: .tertiaryLabelColor).opacity(0.68)
    }
}

private struct OrbitOutlineGlidingPreviewCard: View, Equatable {
    let entry: OrbitStageOutlineEntry
    let isActive: Bool

    static func == (lhs: OrbitOutlineGlidingPreviewCard, rhs: OrbitOutlineGlidingPreviewCard) -> Bool {
        lhs.entry == rhs.entry && lhs.isActive == rhs.isActive
    }

    var body: some View {
        HStack(alignment: .top, spacing: 7) {
            Text("\(entry.index)")
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(
                    isActive
                        ? Color(nsColor: .labelColor).opacity(0.85)
                        : Color(nsColor: .tertiaryLabelColor)
                )
                .padding(.top, 1.5)

            Text(entry.title)
                .font(.system(size: 12.5, weight: isActive ? .medium : .regular))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(2)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if entry.hasError || entry.hasDiff {
                Circle()
                    .fill(
                        entry.hasError
                            ? Color(nsColor: .systemRed)
                            : Color(nsColor: .systemGreen).opacity(0.85)
                    )
                    .frame(width: 5, height: 5)
                    .padding(.top, 5.5)
            } else if !entry.isLoaded {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    .padding(.top, 3)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7.5)
        .fixedSize(horizontal: false, vertical: true)
        .orbitLiquidGlassSurface(cornerRadius: 12)
    }
}

private struct OrbitOutlineEarlierPopover: View {
    let earlier: [OrbitStageOutlineEntry]
    let activeTurnKey: String?
    let isActiveInEarlier: Bool
    let jumpingTurnKey: String?
    let width: CGFloat
    let height: CGFloat
    let onSelect: (OrbitStageOutlineEntry) -> Void

    private var indexColumnWidth: CGFloat {
        let maxIndex = max(earlier.count, earlier.last?.index ?? 1)
        let digits = max(1, String(maxIndex).count)
        switch digits {
        case 1: return 10
        case 2: return 17
        default: return CGFloat(digits) * 7.2 + 2
        }
    }

    var body: some View {
        let numWidth = indexColumnWidth
        let alignTrailing = earlier.count >= 10 || (earlier.last?.index ?? 0) >= 10
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(OrbitL10n.tr("Earlier"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                Spacer(minLength: 4)
                Text("1–\(earlier.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 12)
            .frame(height: OrbitStageOutlineLayout.popoverHeaderHeight)

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.55))
                .frame(height: 0.5)

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(earlier) { entry in
                            OrbitOutlineEarlierRow(
                                entry: entry,
                                indexColumnWidth: numWidth,
                                alignIndexTrailing: alignTrailing,
                                isActive: entry.turnKey == activeTurnKey,
                                isJumping: entry.turnKey == jumpingTurnKey,
                                onSelect: { onSelect(entry) }
                            )
                            .equatable()
                            .id(entry.turnKey)
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, OrbitStageOutlineLayout.popoverListVerticalPadding * 0.5)
                }
                .onAppear {
                    if isActiveInEarlier, let activeTurnKey {
                        proxy.scrollTo(activeTurnKey, anchor: .center)
                    }
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .orbitLiquidGlassSurface(cornerRadius: 13)
    }
}

private struct OrbitOutlineEarlierRow: View, Equatable {
    let entry: OrbitStageOutlineEntry
    let indexColumnWidth: CGFloat
    let alignIndexTrailing: Bool
    let isActive: Bool
    let isJumping: Bool
    let onSelect: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    static func == (lhs: OrbitOutlineEarlierRow, rhs: OrbitOutlineEarlierRow) -> Bool {
        lhs.entry == rhs.entry
            && lhs.indexColumnWidth == rhs.indexColumnWidth
            && lhs.alignIndexTrailing == rhs.alignIndexTrailing
            && lhs.isActive == rhs.isActive
            && lhs.isJumping == rhs.isJumping
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 7) {
                Text("\(entry.index)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(
                        isActive
                            ? Color(nsColor: .labelColor).opacity(0.80)
                            : Color(nsColor: .tertiaryLabelColor)
                    )
                    .frame(width: indexColumnWidth, alignment: alignIndexTrailing ? .trailing : .leading)

                Text(entry.title)
                    .font(.system(size: 12, weight: isActive ? .medium : .regular))
                    .foregroundStyle(
                        isActive || isHovered
                            ? Color(nsColor: .labelColor)
                            : Color(nsColor: .secondaryLabelColor)
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if entry.hasError {
                    Circle()
                        .fill(Color(nsColor: .systemRed))
                        .frame(width: 5, height: 5)
                } else if entry.hasDiff {
                    Circle()
                        .fill(Color(nsColor: .systemGreen).opacity(0.85))
                        .frame(width: 5, height: 5)
                } else if !entry.isLoaded {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                }
            }
            .padding(.horizontal, 7)
            .frame(height: OrbitStageOutlineLayout.popoverRowHeight)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(rowBackgroundColor)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .accessibilityLabel("#\(entry.index) \(entry.title)")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    private var rowBackgroundColor: Color {
        if isActive || isJumping {
            return Color(nsColor: .labelColor).opacity(0.095)
        }
        if isHovered {
            return Color(nsColor: .labelColor).opacity(0.06)
        }
        return Color.clear
    }
}
