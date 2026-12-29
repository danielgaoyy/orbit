import AppKit
import OrbitAppleLogic
import QuartzCore
import SwiftUI

// MARK: - Isolated Scroll Observer Bridge (Prevents 32ms `stageStore.revision`/`latestSeq` Root Re-Evaluation)

struct OrbitMacStageScrollObserverBridge: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let stageStore: OrbitStageStore?
    @Bindable var controller: OrbitMacStageConversationController
    let scopeKey: String
    let compactMode: Bool
    var isTurnWindowingActive: Bool = false
    var shouldPreExpandWindowAtBottom: Bool = false
    var visibleTurnKeysOverride: [String]? = nil
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    let onFallbackScrollToTurn: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let baseOrderVersion = stageStore?.turnsOrderVersion ?? 0
        let chromeOrderSalt = visibleTurnKeysOverride != nil ? (stageStore?.turnLayoutChromeVersion ?? 0) : 0
        let turnsOrderVersion = baseOrderVersion &+ chromeOrderSalt
        let orderedKeys: [String] = {
            if let override = visibleTurnKeysOverride {
                return override
            }
            _ = baseOrderVersion
            return stageStore?.cachedOrderedTurnKeys ?? []
        }()
        let revision = stageStore?.revision ?? 0
        let latestSeq = stageStore?.latestSeq ?? 0
        let oldestLoadedSeq = stageStore?.oldestLoadedSeq ?? 0
        let prependCommitVersion = stageStore?.prependCommitVersion ?? 0
        let isLoadingOlder = stageStore?.isLoadingOlderTurns ?? false
        let canPaginateTop = (stageStore?.effectiveHasOlderHistory ?? false) && !isLoadingOlder

        OrbitMacScrollViewObserver(
            scopeKey: scopeKey,
            turnsCount: orderedKeys.count,
            turnsOrderVersion: turnsOrderVersion,
            contentRevision: revision,
            latestSeq: latestSeq,
            oldestLoadedSeq: oldestLoadedSeq,
            prependCommitVersion: prependCommitVersion,
            canPaginateTop: canPaginateTop,
            isLoadingOlderTurns: isLoadingOlder,
            isTurnWindowingActive: isTurnWindowingActive,
            shouldPreExpandWindowAtBottom: shouldPreExpandWindowAtBottom,
            scrollToBottomNonce: controller.scrollToBottomNonce,
            scrollToTurnKey: controller.scrollToTurnKey,
            scrollToTurnNonce: controller.scrollToTurnNonce,
            orderedTurnKeys: orderedKeys,
            anchorRegistry: anchorRegistry,
            onNearBottomChanged: { nearBottom in
                if controller.isNearBottom != nearBottom {
                    controller.isNearBottom = nearBottom
                }
            },
            onActiveTurnChanged: { activeKey in
                if controller.activeVisibleTurnKey != activeKey {
                    controller.activeVisibleTurnKey = activeKey
                }
            },
            onVisibleTurnWindowChanged: { nextWindow in
                if controller.visibleTurnWindow != nextWindow {
                    controller.visibleTurnWindow = nextWindow
                }
            },
            onTopSafeAreaInsetChanged: { topInset in
                controller.updateTopSafeAreaInset(topInset)
            },
            onRegisterWidthTransitionPrep: { handler in
                controller.scrollObserverOnPrepareForWidthTransition = handler
            },
            onRegisterWidthTransitionEnd: { handler in
                controller.scrollObserverOnDidEndWidthTransition = handler
            },
            onRegisterWindowMaterializePrep: { handler in
                controller.onPrepareForWindowMaterialize = handler
            },
            onFallbackScrollToTurn: onFallbackScrollToTurn,
            onReachedTop: { observedViewportWidth in
                guard let stageStore,
                      stageStore.effectiveHasOlderHistory,
                      !stageStore.isLoadingOlderTurns,
                      let core = store.session?.core else {
                    return
                }
                // Read presentation & insights lazily on pagination trigger so `insights` or
                // appearance updates never re-run `OrbitMacScrollViewObserver.updateNSView`.
                let palette = preferences.resolvedPalette(for: colorScheme)
                let density = preferences.density
                let maxColumnWidth = compactMode ? 680.0 : density.stageMaxReadingWidth
                let effectiveColumnWidth: CGFloat = {
                    guard let observedViewportWidth, observedViewportWidth > 0 else {
                        return maxColumnWidth
                    }
                    return max(
                        200,
                        OrbitStageLaneMetrics.readingColumnWidth(
                            forLaneWidth: observedViewportWidth,
                            maxReadingWidth: maxColumnWidth,
                            compactMode: compactMode
                        )
                    )
                }()
                let proseWidth = max(200, floor(effectiveColumnWidth - 16))
                let subagents = stageStore.insights?.subagents ?? []
                Task { @MainActor in
                    await stageStore.loadOlderTurns(
                        core: core,
                        pageSize: OrbitStagePaginationPrewarmer.defaultPageSize,
                        beforeCommit: { incomingTurns in
                            await OrbitStagePaginationPrewarmer.prewarm(
                                turns: incomingTurns,
                                palette: palette,
                                density: density,
                                compact: compactMode,
                                proseWidth: proseWidth,
                                subagentEntries: subagents
                            )
                        }
                    )
                }
            }
        )
    }
}

// MARK: - AppKit NSScrollView Observer Probe (Exact Bottom Pinning, Content-Shrink Pin Preservation & Prepend)

@MainActor
private final class OrbitMacScrollProbeView: NSView {
    var onHierarchyChanged: ((NSView) -> Void)?

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        onHierarchyChanged?(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onHierarchyChanged?(self)
    }
}

// MARK: - Pixel-Height + Scroll-Velocity Viewport Window Planner (Zero White Screen at 120Hz)

/// Pure, unit-testable sliding-window planner for long (`> 32`-turn) conversations.
/// Uses **pixel-height margins + directional scroll velocity lookahead** instead of a fixed
/// 2-turn count so rapid macOS trackpad flicks pre-mount multi-viewport runway well ahead of the
/// visible viewport, suppress redundant SwiftUI updates while scrolling inside the mounted runway,
/// avoid tearing down passed turns during active momentum, and cleanly trim far-offscreen turns
/// once scrolling settles.
enum OrbitStageViewportWindowPlanner {
    struct Plan: Equatable {
        let visibleRange: ClosedRange<Int>
        let mountedRange: ClosedRange<Int>
    }

    enum Decision: Equatable {
        case keepCurrent
        case update(Plan)
    }

    static let minimumViewportHeightPt: CGFloat = 480
    static let triggerBaseAbovePt: CGFloat = 960
    static let triggerBaseBelowPt: CGFloat = 960
    static let triggerViewportMultiplier: CGFloat = 1.35
    static let triggerVelocitySeconds: CGFloat = 0.35
    static let triggerVelocityCapPt: CGFloat = 2_400

    static let refillBaseAbovePt: CGFloat = 2_200
    static let refillBaseBelowPt: CGFloat = 2_200
    static let refillViewportMultiplier: CGFloat = 2.8
    static let refillVelocitySeconds: CGFloat = 0.50
    static let refillVelocityCapPt: CGFloat = 3_400

    static let minTriggerTurnsOverscan: Int = 2
    static let minRefillTurnsOverscan: Int = 6
    static let maxLiveMountedTurns: Int = 48
    static let restingTrimThresholdTurns: Int = 36
    static let minimumTrimSavingsTurns: Int = 5

    static func resolveTurnIndexRange(
        framesByKey: [String: CGRect],
        orderedTurnKeys: [String],
        topY: CGFloat,
        bottomY: CGFloat,
        fenwickTree: OrbitFenwickLayoutTree? = nil,
        fenwickTopOffset: CGFloat = 20
    ) -> ClosedRange<Int>? {
        let count = orderedTurnKeys.count
        guard count > 0, (!framesByKey.isEmpty || (fenwickTree?.count ?? 0) == count) else { return nil }
        let clampedTop = min(topY, bottomY)
        let clampedBottom = max(topY, bottomY)

        var lo = 0
        var hi = count - 1
        var firstVisible: Int?
        var missing = false
        while lo <= hi {
            let mid = (lo + hi) >> 1
            guard let rect = framesByKey[orderedTurnKeys[mid]] else {
                missing = true
                break
            }
            if rect.maxY >= clampedTop {
                firstVisible = mid
                hi = mid - 1
            } else {
                lo = mid + 1
            }
        }
        if !missing, let startIdx = firstVisible {
            var endIdx = startIdx
            var elo = startIdx
            var ehi = count - 1
            while elo <= ehi {
                let mid = (elo + ehi) >> 1
                guard let rect = framesByKey[orderedTurnKeys[mid]] else {
                    missing = true
                    break
                }
                if rect.minY <= clampedBottom {
                    endIdx = mid
                    elo = mid + 1
                } else {
                    ehi = mid - 1
                }
            }
            if !missing {
                return startIdx...max(startIdx, endIdx)
            }
        }

        // O(log N) Fenwick binary-lifting path for windowed long transcripts (2,000+ turns) where
        // unmounted off-screen turns have no live `GeometryReader` entry in `framesByKey`!
        if let tree = fenwickTree, tree.count == count {
            let relTop = Double(clampedTop - fenwickTopOffset)
            let relBottom = Double(clampedBottom - fenwickTopOffset)
            let startIdx = min(max(0, tree.firstIndex(intersectingRelativeY: relTop)), count - 1)
            let rawEnd = tree.firstIndex(intersectingRelativeY: relBottom)
            let endIdx = min(max(startIdx, rawEnd), count - 1)
            return startIdx...endIdx
        }

        var firstIdx: Int?
        var lastIdx: Int?
        var nearestIdx: Int?
        var nearestDistance: CGFloat = .greatestFiniteMagnitude
        for (idx, key) in orderedTurnKeys.enumerated() {
            guard let rect = framesByKey[key] else { continue }
            let dist = abs(rect.minY - clampedTop)
            if dist < nearestDistance {
                nearestDistance = dist
                nearestIdx = idx
            }
            if rect.maxY >= clampedTop && rect.minY <= clampedBottom {
                if firstIdx == nil { firstIdx = idx }
                lastIdx = idx
            }
        }
        if let firstIdx, let lastIdx {
            return firstIdx...lastIdx
        }
        if let nearestIdx {
            return nearestIdx...nearestIdx
        }
        return nil
    }

    static func plan(
        framesByKey: [String: CGRect],
        orderedTurnKeys: [String],
        topY: CGFloat,
        visibleHeight: CGFloat,
        velocityPtPerSec: CGFloat,
        isActivelyScrolling: Bool,
        currentMountedRange: ClosedRange<Int>?,
        fenwickTree: OrbitFenwickLayoutTree? = nil,
        fenwickTopOffset: CGFloat = 20
    ) -> Decision? {
        let count = orderedTurnKeys.count
        guard count > 0, (!framesByKey.isEmpty || (fenwickTree?.count ?? 0) == count) else { return nil }
        let maxIdx = count - 1
        let vh = max(minimumViewportHeightPt, visibleHeight.isFinite ? visibleHeight : minimumViewportHeightPt)
        let safeTopY = topY.isFinite ? topY : 0
        let bottomY = safeTopY + vh
        guard let visibleRange = resolveTurnIndexRange(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedTurnKeys,
            topY: safeTopY,
            bottomY: bottomY,
            fenwickTree: fenwickTree,
            fenwickTopOffset: fenwickTopOffset
        ) else {
            return nil
        }

        let safeVelocity = velocityPtPerSec.isFinite ? velocityPtPerSec : 0
        let upwardSpeed = max(0, -safeVelocity)
        let downwardSpeed = max(0, safeVelocity)

        let triggerAbove = max(triggerBaseAbovePt, vh * triggerViewportMultiplier)
            + min(triggerVelocityCapPt, upwardSpeed * triggerVelocitySeconds)
        let triggerBelow = max(triggerBaseBelowPt, vh * triggerViewportMultiplier)
            + min(triggerVelocityCapPt, downwardSpeed * triggerVelocitySeconds)
        let pixelRequired = resolveTurnIndexRange(
            framesByKey: framesByKey,
            orderedTurnKeys: orderedTurnKeys,
            topY: safeTopY - triggerAbove,
            bottomY: bottomY + triggerBelow,
            fenwickTree: fenwickTree,
            fenwickTopOffset: fenwickTopOffset
        ) ?? visibleRange
        let requiredLo = max(0, min(pixelRequired.lowerBound, visibleRange.lowerBound - minTriggerTurnsOverscan))
        let requiredHi = min(maxIdx, max(pixelRequired.upperBound, visibleRange.upperBound + minTriggerTurnsOverscan))
        let requiredRange = requiredLo...requiredHi

        func resolveDesiredRange(upSpeed: CGFloat, downSpeed: CGFloat) -> ClosedRange<Int> {
            let refillAbove = max(refillBaseAbovePt, vh * refillViewportMultiplier)
                + min(refillVelocityCapPt, upSpeed * refillVelocitySeconds)
            let refillBelow = max(refillBaseBelowPt, vh * refillViewportMultiplier)
                + min(refillVelocityCapPt, downSpeed * refillVelocitySeconds)
            let pixelDesired = resolveTurnIndexRange(
                framesByKey: framesByKey,
                orderedTurnKeys: orderedTurnKeys,
                topY: safeTopY - refillAbove,
                bottomY: bottomY + refillBelow,
                fenwickTree: fenwickTree,
                fenwickTopOffset: fenwickTopOffset
            ) ?? visibleRange
            let desLo = max(0, min(pixelDesired.lowerBound, visibleRange.lowerBound - minRefillTurnsOverscan))
            let desHi = min(maxIdx, max(pixelDesired.upperBound, visibleRange.upperBound + minRefillTurnsOverscan))
            return desLo...desHi
        }

        if let current = currentMountedRange,
           current.lowerBound <= requiredRange.lowerBound,
           current.upperBound >= requiredRange.upperBound {
            if isActivelyScrolling {
                return .keepCurrent
            }
            if current.count > restingTrimThresholdTurns {
                let restingDesired = resolveDesiredRange(upSpeed: 0, downSpeed: 0)
                if restingDesired.count + minimumTrimSavingsTurns <= current.count {
                    return .update(Plan(visibleRange: visibleRange, mountedRange: restingDesired))
                }
            }
            return .keepCurrent
        }

        var nextMounted = resolveDesiredRange(upSpeed: upwardSpeed, downSpeed: downwardSpeed)
        if isActivelyScrolling, let current = currentMountedRange {
            let unionLo = min(current.lowerBound, nextMounted.lowerBound)
            let unionHi = max(current.upperBound, nextMounted.upperBound)
            let unionCount = unionHi - unionLo + 1
            if unionCount <= maxLiveMountedTurns {
                nextMounted = unionLo...unionHi
            } else if safeVelocity <= 0 {
                // Scrolling UP (toward index 0): keep leading edge `unionLo`, trim far trailing edge.
                let cappedHi = min(maxIdx, max(nextMounted.upperBound, unionLo + maxLiveMountedTurns - 1))
                nextMounted = unionLo...cappedHi
            } else {
                // Scrolling DOWN (toward `maxIdx`): keep leading edge `unionHi`, trim far trailing edge.
                let cappedLo = max(0, min(nextMounted.lowerBound, unionHi - maxLiveMountedTurns + 1))
                nextMounted = cappedLo...unionHi
            }
        }

        if currentMountedRange == nextMounted {
            return .keepCurrent
        }
        return .update(Plan(visibleRange: visibleRange, mountedRange: nextMounted))
    }
}

struct OrbitMacScrollViewObserver: NSViewRepresentable {
    static func isContentShrinkBoundsClamp(
        heightDelta: CGFloat,
        deltaFromLast: CGFloat,
        distanceFromBottom: CGFloat,
        hasUpwardWheelIntent: Bool
    ) -> Bool {
        heightDelta < -0.5
            && !hasUpwardWheelIntent
            && (distanceFromBottom <= 4.0 || deltaFromLast >= heightDelta - 2.0)
    }

    /// Returns `true` when an upward `origin.y` shift was caused by window/pane resize or clip-view
    /// re-anchoring rather than an explicit user scroll gesture (including scrollbar thumb dragging),
    /// so `isPinnedToBottom` stays locked during resizes without fighting scrollbar knob drags.
    static func shouldPreserveBottomPinOnResize(
        isLiveResize: Bool,
        visibleHeightDelta: CGFloat,
        hasUpwardWheelIntent: Bool
    ) -> Bool {
        guard !hasUpwardWheelIntent else { return false }
        return isLiveResize || abs(visibleHeightDelta) > 0.5
    }

    /// Distinguishes genuine AppKit live-resize / split-divider tracking from dragging the native
    /// `NSScroller` thumb/track inside `.eventTracking` runloop mode (where `visibleHeightDelta`
    /// and `heightDelta` are both ~0 while only `contentOriginY` moves).
    static func isEffectiveLiveResize(
        isSplitOrWindowLiveResize: Bool,
        isLiveScrolling: Bool,
        isEventTrackingRunLoop: Bool,
        visibleHeightDelta: CGFloat,
        heightDelta: CGFloat,
        isMouseDragEvent: Bool
    ) -> Bool {
        if isSplitOrWindowLiveResize {
            return true
        }
        guard !isLiveScrolling && isEventTrackingRunLoop else {
            return false
        }
        if isMouseDragEvent && abs(visibleHeightDelta) <= 0.5 && abs(heightDelta) <= 0.5 {
            return false
        }
        return abs(visibleHeightDelta) > 0.5 || abs(heightDelta) > 0.5
    }

    let scopeKey: String
    let turnsCount: Int
    let turnsOrderVersion: UInt64
    let contentRevision: UInt64
    let latestSeq: UInt64
    let oldestLoadedSeq: UInt64
    let prependCommitVersion: UInt64
    let canPaginateTop: Bool
    let isLoadingOlderTurns: Bool
    var isTurnWindowingActive: Bool = false
    var shouldPreExpandWindowAtBottom: Bool = false
    let scrollToBottomNonce: Int
    let scrollToTurnKey: String?
    let scrollToTurnNonce: Int
    let orderedTurnKeys: [String]
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    let onNearBottomChanged: (Bool) -> Void
    let onActiveTurnChanged: (String?) -> Void
    let onVisibleTurnWindowChanged: (OrbitVisibleTurnWindow?) -> Void
    var onTopSafeAreaInsetChanged: ((CGFloat) -> Void)? = nil
    var onRegisterWidthTransitionPrep: ((@escaping @MainActor () -> Void) -> Void)? = nil
    var onRegisterWidthTransitionEnd: ((@escaping @MainActor () -> Void) -> Void)? = nil
    var onRegisterWindowMaterializePrep: ((@escaping @MainActor () -> Void) -> Void)? = nil
    let onFallbackScrollToTurn: (String) -> Void
    let onReachedTop: (CGFloat?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let probe = OrbitMacScrollProbeView(frame: .zero)
        probe.isHidden = true
        let coordinator = context.coordinator
        probe.onHierarchyChanged = { [weak coordinator] view in
            coordinator?.handleProbeHierarchyChanged(view)
        }
        coordinator.syncFromSwiftUI(self, probeView: probe)
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.syncFromSwiftUI(self, probeView: nsView)
    }

    @MainActor
    final class Coordinator {
        weak var observedScrollView: NSScrollView?
        private weak var observedDocumentView: NSView?
        private var boundsObserver: NSObjectProtocol?
        private var clipFrameObserver: NSObjectProtocol?
        private var docFrameObserver: NSObjectProtocol?
        private var willLiveScrollObserver: NSObjectProtocol?
        private var didLiveScrollObserver: NSObjectProtocol?
        private var scrollerStyleObserver: NSObjectProtocol?
        private var hasScheduledResizeBottomSync: Bool = false

        private var onNearBottom: ((Bool) -> Void)?
        private var onActiveTurnChanged: ((String?) -> Void)?
        private var onVisibleTurnWindowChanged: ((OrbitVisibleTurnWindow?) -> Void)?
        private var onTopSafeAreaInsetChanged: ((CGFloat) -> Void)?
        private var onFallbackScrollToTurn: ((String) -> Void)?
        private var onTop: ((CGFloat?) -> Void)?
        private var orderedTurnKeys: [String] = []
        private var turnIndexByKey: [String: Int] = [:]
        private var anchorRegistry: OrbitMacStageTurnAnchorRegistry?

        private var lastScopeKey: String = ""
        private var lastTurnsCount: Int = 0
        private var lastTurnsOrderVersion: UInt64 = 0
        private var lastContentRevision: UInt64 = 0
        private var lastLatestSeq: UInt64 = 0
        private var lastOldestLoadedSeq: UInt64 = 0
        private var lastPrependVersion: UInt64 = 0
        private var lastScrollToBottomNonce: Int = 0
        private var lastScrollToTurnNonce: Int = 0

        private var lastKnownContentHeight: CGFloat = 0
        private var lastKnownVisibleHeight: CGFloat = 0
        private var lastKnownOriginY: CGFloat = 0
        private var lastReportedNearBottom: Bool = true
        private var lastReportedActiveTurnKey: String?
        private var lastActiveTurnPublishMediaTime: CFTimeInterval = 0
        private var lastReportedVisibleRange: ClosedRange<Int>?
        private var lastReportedVisibleWindow: OrbitVisibleTurnWindow?
        private var lastReportedVisibleTurnCount: Int = 0
        private var lastReportedTopSafeAreaInset: CGFloat = -1
        private var scrollVelocityPtPerSec: CGFloat = 0
        private var lastVelocitySampleMediaTime: CFTimeInterval = 0
        private var postScrollTrimWorkItem: DispatchWorkItem?

        private var isPinnedToBottom: Bool = true
        private var isLiveScrolling: Bool = false
        private var programmaticScrollDepth: Int = 0
        private var isProgrammaticScroll: Bool { programmaticScrollDepth > 0 }
        private var isRestoringPrepend: Bool = false
        private var initialScrollSettled: Bool = false
        private var canPaginateTop: Bool = false
        private var lastIsLoadingOlderTurns: Bool = false
        private var isTurnWindowingActive: Bool = false
        private var shouldPreExpandWindowAtBottom: Bool = false
        private var topPaginationLatched: Bool = false
        private var initialScrollToken: UInt64 = 0
        private var explicitScrollBottomToken: UInt64 = 0

        private static let prependQuietSettleDelay: TimeInterval = 0.24
        private static let prependMaxStabilizeDuration: TimeInterval = 1.10
        private static let windowMaterializeQuietSettleDelay: TimeInterval = 0.20
        private static let windowMaterializeMaxDuration: TimeInterval = 0.60
        private static let postScrollTrimDelay: TimeInterval = 0.24

        private var lastStablePrependAnchor: OrbitPrependAnchorState?
        private var lastStablePrependFirstKey: String?
        private var armedTopPaginationAnchor: OrbitPrependAnchorState?
        private var pendingPrepend: OrbitPrependAnchorState?
        private var prependSettleWorkItem: DispatchWorkItem?
        private var prependToken: UInt64 = 0
        private var windowMaterializeAnchor: OrbitPrependAnchorState?
        private var windowMaterializeSettleWorkItem: DispatchWorkItem?
        private var windowMaterializeToken: UInt64 = 0

        deinit {
            prependSettleWorkItem?.cancel()
            windowMaterializeSettleWorkItem?.cancel()
            postScrollTrimWorkItem?.cancel()
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let clipFrameObserver { NotificationCenter.default.removeObserver(clipFrameObserver) }
            if let docFrameObserver { NotificationCenter.default.removeObserver(docFrameObserver) }
            if let willLiveScrollObserver { NotificationCenter.default.removeObserver(willLiveScrollObserver) }
            if let didLiveScrollObserver { NotificationCenter.default.removeObserver(didLiveScrollObserver) }
            if let scrollerStyleObserver { NotificationCenter.default.removeObserver(scrollerStyleObserver) }
        }

        func syncFromSwiftUI(_ rep: OrbitMacScrollViewObserver, probeView: NSView) {
            onNearBottom = rep.onNearBottomChanged
            onActiveTurnChanged = rep.onActiveTurnChanged
            onVisibleTurnWindowChanged = rep.onVisibleTurnWindowChanged
            onTopSafeAreaInsetChanged = rep.onTopSafeAreaInsetChanged
            onFallbackScrollToTurn = rep.onFallbackScrollToTurn
            onTop = rep.onReachedTop
            rep.onRegisterWidthTransitionPrep? { [weak self] in
                self?.armWidthTransitionAnchorIfNeeded()
            }
            rep.onRegisterWidthTransitionEnd? { [weak self] in
                self?.finishWidthTransitionSync()
            }
            rep.onRegisterWindowMaterializePrep? { [weak self] in
                self?.armWindowMaterializeAnchorIfNeeded()
            }
            if anchorRegistry !== rep.anchorRegistry {
                anchorRegistry?.onFrameUpdated = nil
                anchorRegistry = rep.anchorRegistry
            }
            rep.anchorRegistry.onFrameUpdated = { [weak self] turnKey, frame in
                self?.handleAnchorFrameUpdated(turnKey: turnKey, frame: frame)
            }

            attachIfNeeded(to: probeView)
            reattachDocumentObserverIfNeeded()

            let scopeChanged = rep.scopeKey != lastScopeKey
            let prependChanged = !scopeChanged && rep.prependCommitVersion != lastPrependVersion
            let oldestChanged = !scopeChanged && rep.oldestLoadedSeq != lastOldestLoadedSeq
            let prevTurnsCount = lastTurnsCount
            let prevOrderedKeys = orderedTurnKeys
            let turnsCountChanged = rep.turnsCount != lastTurnsCount
            let contentChanged = !scopeChanged && !prependChanged && (
                turnsCountChanged
                    || rep.contentRevision != lastContentRevision
                    || rep.latestSeq != lastLatestSeq
            )
            let explicitScrollBottom = rep.scrollToBottomNonce != lastScrollToBottomNonce
            let explicitScrollTurn = rep.scrollToTurnNonce != lastScrollToTurnNonce
            let loadingFinished = lastIsLoadingOlderTurns && !rep.isLoadingOlderTurns
            canPaginateTop = rep.canPaginateTop
            lastIsLoadingOlderTurns = rep.isLoadingOlderTurns
            isTurnWindowingActive = rep.isTurnWindowingActive
            shouldPreExpandWindowAtBottom = rep.shouldPreExpandWindowAtBottom

            let turnsOrderChanged = !scopeChanged && rep.turnsOrderVersion != lastTurnsOrderVersion
            let keysChanged = scopeChanged
                || turnsOrderChanged
                || turnsCountChanged
                || prependChanged
                || oldestChanged
                || orderedTurnKeys.first != rep.orderedTurnKeys.first
                || orderedTurnKeys.last != rep.orderedTurnKeys.last
            if keysChanged {
                orderedTurnKeys = rep.orderedTurnKeys
                var nextIndexMap: [String: Int] = [:]
                nextIndexMap.reserveCapacity(rep.orderedTurnKeys.count)
                for (idx, key) in rep.orderedTurnKeys.enumerated() {
                    nextIndexMap[key] = idx
                }
                turnIndexByKey = nextIndexMap
                rep.anchorRegistry.prune(keeping: Set(rep.orderedTurnKeys))
                if !prependChanged && !scopeChanged && prevOrderedKeys.first != rep.orderedTurnKeys.first {
                    lastStablePrependFirstKey = rep.orderedTurnKeys.first
                    lastStablePrependAnchor = nil
                    armedTopPaginationAnchor = nil
                }
            }

            lastScopeKey = rep.scopeKey
            lastTurnsCount = rep.turnsCount
            lastTurnsOrderVersion = rep.turnsOrderVersion
            lastContentRevision = rep.contentRevision
            lastLatestSeq = rep.latestSeq
            lastOldestLoadedSeq = rep.oldestLoadedSeq
            lastPrependVersion = rep.prependCommitVersion
            lastScrollToBottomNonce = rep.scrollToBottomNonce
            lastScrollToTurnNonce = rep.scrollToTurnNonce

            // Only release top-pagination latch immediately when loading finished WITHOUT an
            // active prepend commit; when a prepend committed, keep the latch held until anchor
            // stabilization completes so back-to-back pages cannot overlap before offset shifts.
            if loadingFinished && !prependChanged && pendingPrepend == nil {
                topPaginationLatched = false
            }

            if scopeChanged {
                if let sv = observedScrollView {
                    OrbitStageCrossBlockSelectionCoordinator.attach(to: sv).clearAllSelections()
                }
                initialScrollSettled = false
                topPaginationLatched = false
                isPinnedToBottom = true
                cancelPendingPrepend()
                lastStablePrependAnchor = nil
                lastStablePrependFirstKey = nil
                armedTopPaginationAnchor = nil
                lastReportedNearBottom = true
                lastReportedActiveTurnKey = nil
                lastReportedVisibleRange = nil
                lastReportedVisibleWindow = nil
                lastReportedVisibleTurnCount = 0
                scrollVelocityPtPerSec = 0
                lastVelocitySampleMediaTime = 0
                postScrollTrimWorkItem?.cancel()
                postScrollTrimWorkItem = nil
                DispatchQueue.main.async { [weak self] in
                    self?.onNearBottom?(true)
                    self?.onVisibleTurnWindowChanged?(nil)
                }
                if rep.turnsCount > 0 {
                    scheduleInitialBottomSettle(for: rep.scopeKey)
                }
                return
            }

            if explicitScrollBottom {
                cancelPendingPrepend()
                isPinnedToBottom = true
                publishNearBottom(true)
                scheduleScrollToBottom(animated: true)
                return
            }

            if explicitScrollTurn, let targetKey = rep.scrollToTurnKey {
                cancelPendingPrepend()
                scrollToTurn(key: targetKey)
                return
            }

            if prependChanged {
                beginPrependCompensation(previousOrderedKeys: prevOrderedKeys)
                return
            }

            if !initialScrollSettled && prevTurnsCount == 0 && rep.turnsCount > 0 {
                isPinnedToBottom = true
                scheduleInitialBottomSettle(for: rep.scopeKey)
                return
            }

            if contentChanged && isPinnedToBottom && !isLiveScrolling && !isRestoringPrepend {
                if let docHeight = observedScrollView?.documentView?.frame.height,
                   abs(docHeight - lastKnownContentHeight) > 0.5 {
                    followBottomForwardIfPinned()
                }
            }
        }

        func handleProbeHierarchyChanged(_ view: NSView) {
            if let scrollView = view.enclosingScrollView {
                let wasAttached = observedScrollView === scrollView
                installObservers(on: scrollView)
                if !wasAttached && !initialScrollSettled && lastTurnsCount > 0 {
                    scheduleInitialBottomSettle(for: lastScopeKey)
                }
            }
        }

        private func attachIfNeeded(to view: NSView) {
            if observedScrollView != nil { return }
            if let immediateScrollView = view.enclosingScrollView {
                installObservers(on: immediateScrollView)
                return
            }
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, let view, let scrollView = view.enclosingScrollView else { return }
                let wasAttached = self.observedScrollView === scrollView
                self.installObservers(on: scrollView)
                if !wasAttached && !self.initialScrollSettled && self.lastTurnsCount > 0 {
                    self.scheduleInitialBottomSettle(for: self.lastScopeKey)
                }
            }
        }

        private func installObservers(on scrollView: NSScrollView) {
            guard observedScrollView !== scrollView else { return }
            if let old = observedScrollView {
                OrbitMacScrollPhysicsController.shared.unregisterBoostedScrollView(old)
                OrbitStageCrossBlockSelectionCoordinator.detach(from: old)
            }
            if let old = boundsObserver { NotificationCenter.default.removeObserver(old) }
            if let old = clipFrameObserver { NotificationCenter.default.removeObserver(old) }
            if let old = willLiveScrollObserver { NotificationCenter.default.removeObserver(old) }
            if let old = didLiveScrollObserver { NotificationCenter.default.removeObserver(old) }
            if let old = scrollerStyleObserver { NotificationCenter.default.removeObserver(old) }

            observedScrollView = scrollView
            if scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
            scrollerStyleObserver = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak scrollView] _ in
                MainActor.assumeIsolated {
                    if let scrollView, scrollView.scrollerStyle != .overlay {
                        scrollView.scrollerStyle = .overlay
                    }
                }
            }
            OrbitMacScrollPhysicsController.calibrateScrollView(scrollView)
            OrbitMacScrollPhysicsController.shared.registerBoostedScrollView(scrollView)
            OrbitStageCrossBlockSelectionCoordinator.attach(to: scrollView)
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollView.contentView.postsFrameChangedNotifications = true
            lastKnownVisibleHeight = scrollView.contentView.bounds.height
            publishTopSafeAreaInset(scrollView.contentView.contentInsets.top)

            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleBoundsDidChange()
                }
            }

            clipFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleClipFrameDidChange()
                }
            }

            willLiveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.willStartLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Never cancel an in-flight prepend stabilization window when the user continues
                    // scrolling upward; `OrbitPrependAnchorState.recordUserScroll` folds live user
                    // motion into the anchor offset so scrolling stays silky-smooth with 0pt jumps.
                    self.isLiveScrolling = true
                }
            }

            didLiveScrollObserver = NotificationCenter.default.addObserver(
                forName: NSScrollView.didEndLiveScrollNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isLiveScrolling = false
                    self.scrollVelocityPtPerSec = 0
                    self.lastVelocitySampleMediaTime = 0
                    self.handleBoundsDidChange()
                    self.schedulePostScrollWindowTrimIfNeeded()
                }
            }

            reattachDocumentObserverIfNeeded()
        }

        private func reattachDocumentObserverIfNeeded() {
            guard let docView = observedScrollView?.documentView else { return }
            guard observedDocumentView !== docView else { return }
            if let old = docFrameObserver {
                NotificationCenter.default.removeObserver(old)
            }
            observedDocumentView = docView
            docView.postsFrameChangedNotifications = true
            docFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: docView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleDocumentFrameDidChange()
                }
            }
            lastKnownContentHeight = docView.frame.height
            lastKnownVisibleHeight = observedScrollView?.contentView.bounds.height ?? lastKnownVisibleHeight
            lastKnownOriginY = observedScrollView?.contentView.bounds.origin.y ?? 0
        }

        private func publishNearBottom(_ nearBottom: Bool) {
            guard nearBottom != lastReportedNearBottom else { return }
            lastReportedNearBottom = nearBottom
            DispatchQueue.main.async { [weak self] in
                self?.onNearBottom?(nearBottom)
            }
        }

        private func publishTopSafeAreaInset(_ rawInset: CGFloat) {
            let clamped = rawInset.isFinite ? max(0, rawInset) : 0
            guard abs(clamped - lastReportedTopSafeAreaInset) > 0.5 else { return }
            lastReportedTopSafeAreaInset = clamped
            DispatchQueue.main.async { [weak self] in
                self?.onTopSafeAreaInsetChanged?(clamped)
            }
        }

        private func publishActiveTurn(_ turnKey: String?) {
            guard turnKey != lastReportedActiveTurnKey else { return }
            if isLiveScrolling {
                let now = CACurrentMediaTime()
                if now - lastActiveTurnPublishMediaTime < 0.14 {
                    return
                }
                lastActiveTurnPublishMediaTime = now
            } else {
                lastActiveTurnPublishMediaTime = CACurrentMediaTime()
            }
            lastReportedActiveTurnKey = turnKey
            DispatchQueue.main.async { [weak self] in
                self?.onActiveTurnChanged?(turnKey)
            }
        }

        private func currentPublishedMountedRange() -> ClosedRange<Int>? {
            guard let existing = lastReportedVisibleWindow,
                  !orderedTurnKeys.isEmpty else {
                return nil
            }
            let firstKey = existing.mountedFirstKey ?? existing.firstKey
            let lastKey = existing.mountedLastKey ?? existing.lastKey
            guard let lo = turnIndexByKey[firstKey] ?? turnIndexByKey[existing.firstKey],
                  let hi = turnIndexByKey[lastKey] ?? turnIndexByKey[existing.lastKey] else {
                return nil
            }
            return min(lo, hi)...max(lo, hi)
        }

        private func schedulePostScrollWindowTrimIfNeeded() {
            guard isTurnWindowingActive,
                  let mounted = currentPublishedMountedRange(),
                  mounted.count > OrbitStageViewportWindowPlanner.restingTrimThresholdTurns else {
                postScrollTrimWorkItem?.cancel()
                postScrollTrimWorkItem = nil
                return
            }
            postScrollTrimWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          !self.isLiveScrolling,
                          !OrbitMacScrollPhysicsController.shared.isActivelyScrolling else {
                        return
                    }
                    self.postScrollTrimWorkItem = nil
                    self.scrollVelocityPtPerSec = 0
                    self.updateActiveTurnFromCurrentBounds()
                }
            }
            postScrollTrimWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.postScrollTrimDelay, execute: item)
        }

        private func publishVisibleTurnWindowPlan(_ plan: OrbitStageViewportWindowPlanner.Plan?) {
            guard pendingPrepend == nil else { return }
            guard let plan else {
                guard lastReportedVisibleWindow != nil else { return }
                lastReportedVisibleRange = nil
                lastReportedVisibleWindow = nil
                lastReportedVisibleTurnCount = orderedTurnKeys.count
                DispatchQueue.main.async { [weak self] in
                    self?.onVisibleTurnWindowChanged?(nil)
                }
                return
            }
            guard orderedTurnKeys.indices.contains(plan.visibleRange.lowerBound),
                  orderedTurnKeys.indices.contains(plan.visibleRange.upperBound),
                  orderedTurnKeys.indices.contains(plan.mountedRange.lowerBound),
                  orderedTurnKeys.indices.contains(plan.mountedRange.upperBound) else {
                return
            }
            let nextWindow = OrbitVisibleTurnWindow(
                firstKey: orderedTurnKeys[plan.visibleRange.lowerBound],
                lastKey: orderedTurnKeys[plan.visibleRange.upperBound],
                mountedFirstKey: orderedTurnKeys[plan.mountedRange.lowerBound],
                mountedLastKey: orderedTurnKeys[plan.mountedRange.upperBound]
            )
            if lastReportedVisibleWindow == nextWindow
                && lastReportedVisibleTurnCount == orderedTurnKeys.count {
                return
            }
            let prevMounted = currentPublishedMountedRange()
            let expandedUpward: Bool = {
                guard !isPinnedToBottom else { return false }
                guard let prev = prevMounted else { return true }
                return plan.mountedRange.lowerBound < prev.lowerBound
            }()
            if expandedUpward {
                armWindowMaterializeAnchorIfNeeded()
            }
            lastReportedVisibleRange = plan.visibleRange
            lastReportedVisibleWindow = nextWindow
            lastReportedVisibleTurnCount = orderedTurnKeys.count
            DispatchQueue.main.async { [weak self] in
                self?.onVisibleTurnWindowChanged?(nextWindow)
            }
        }

        private func publishReachedTop() {
            let viewportWidth = observedScrollView?.contentSize.width
            DispatchQueue.main.async { [weak self] in
                self?.onTop?(viewportWidth)
            }
        }

        private func cancelPendingPrepend() {
            prependSettleWorkItem?.cancel()
            prependSettleWorkItem = nil
            pendingPrepend = nil
            armedTopPaginationAnchor = nil
            isRestoringPrepend = false
            cancelWindowMaterializeAnchor()
        }

        private func cancelWindowMaterializeAnchor() {
            windowMaterializeSettleWorkItem?.cancel()
            windowMaterializeSettleWorkItem = nil
            windowMaterializeAnchor = nil
        }

        private func armWindowMaterializeAnchorIfNeeded() {
            guard !isPinnedToBottom,
                  pendingPrepend == nil,
                  (isTurnWindowingActive || orderedTurnKeys.count > OrbitMacStageConversationView.windowingTurnThreshold),
                  let scrollView = observedScrollView,
                  let docView = scrollView.documentView else {
                return
            }
            windowMaterializeToken &+= 1
            let token = windowMaterializeToken
            let anchor = captureLivePrependAnchor(
                scrollView: scrollView,
                docView: docView,
                turnKeys: orderedTurnKeys,
                token: token
            )
            guard anchor.anchorTurnKey != nil else { return }
            windowMaterializeAnchor = anchor
            scheduleWindowMaterializeSettleCheck(token: token)
        }

        /// Captures the currently visible top turn immediately before a split-pane width transition
        /// changes the reading column width so scrolled-up readers stay anchored to the exact line
        /// they were viewing across re-wrapping (applies to conversations of any turn count).
        func armWidthTransitionAnchorIfNeeded() {
            guard !isPinnedToBottom,
                  pendingPrepend == nil,
                  !orderedTurnKeys.isEmpty,
                  let scrollView = observedScrollView,
                  let docView = scrollView.documentView else {
                return
            }
            windowMaterializeToken &+= 1
            let token = windowMaterializeToken
            let anchor = captureLivePrependAnchor(
                scrollView: scrollView,
                docView: docView,
                turnKeys: orderedTurnKeys,
                token: token,
                scaleIntraOffsetWithHeight: true
            )
            guard anchor.anchorTurnKey != nil else { return }
            windowMaterializeAnchor = anchor
            scheduleWindowMaterializeSettleCheck(token: token)
        }

        func finishWidthTransitionSync() {
            guard !isLiveScrolling, !isRestoringPrepend else { return }
            if windowMaterializeAnchor?.scaleIntraOffsetWithHeight == true {
                cancelWindowMaterializeAnchor()
            }
            if isPinnedToBottom {
                followBottomForwardIfPinned()
            } else {
                updateActiveTurnFromCurrentBounds()
            }
        }

        private func scheduleWindowMaterializeSettleCheck(token: UInt64) {
            windowMaterializeSettleWorkItem?.cancel()
            guard let anchor = windowMaterializeAnchor, anchor.token == token else { return }
            let elapsed = max(0, CACurrentMediaTime() - anchor.startedAtMediaTime)
            let remaining = max(0, Self.windowMaterializeMaxDuration - elapsed)
            let delay = min(Self.windowMaterializeQuietSettleDelay, remaining)
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.windowMaterializeAnchor?.token == token else { return }
                    self.cancelWindowMaterializeAnchor()
                }
            }
            windowMaterializeSettleWorkItem = item
            if delay <= 0.005 {
                DispatchQueue.main.async(execute: item)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }

        private func makeGeometry(scrollView: NSScrollView, docView: NSView) -> OrbitMacStageScrollGeometry {
            let clipView = scrollView.contentView
            let insets = clipView.contentInsets
            return OrbitMacStageScrollGeometry(
                documentHeight: docView.frame.height,
                visibleHeight: clipView.bounds.height,
                contentOriginY: clipView.bounds.origin.y,
                topInset: insets.top,
                bottomInset: insets.bottom,
                isFlipped: docView.isFlipped
            )
        }

        private func scheduleInitialBottomSettle(for expectedScope: String) {
            initialScrollToken &+= 1
            let token = initialScrollToken
            DispatchQueue.main.async { [weak self] in
                guard let self, self.initialScrollToken == token, self.lastScopeKey == expectedScope else { return }
                let firstPassOk = self.performScrollToBottom(animated: false, allowLayoutPass: true)
                let heightAfterFirstPass = self.observedScrollView?.documentView?.frame.height ?? 0
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
                    guard let self, self.initialScrollToken == token, self.lastScopeKey == expectedScope else { return }
                    var settled = firstPassOk
                    if self.isPinnedToBottom && !self.isLiveScrolling {
                        let currentHeight = self.observedScrollView?.documentView?.frame.height ?? 0
                        let heightChanged = abs(currentHeight - heightAfterFirstPass) > 0.5
                        let alreadyAtBottom: Bool = {
                            guard firstPassOk,
                                  !heightChanged,
                                  let sv = self.observedScrollView,
                                  let doc = sv.documentView else {
                                return false
                            }
                            let geo = self.makeGeometry(scrollView: sv, docView: doc)
                            return abs(geo.contentOriginY - geo.bottomOriginY) <= 0.5
                        }()
                        if alreadyAtBottom {
                            settled = true
                        } else if self.performScrollToBottom(animated: false, allowLayoutPass: !firstPassOk || heightChanged) {
                            settled = true
                        }
                    } else if (self.observedScrollView?.documentView?.frame.height ?? 0) > 0 {
                        settled = true
                    }
                    if settled {
                        self.initialScrollSettled = true
                        if !firstPassOk || (self.shouldPreExpandWindowAtBottom && self.lastReportedVisibleWindow == nil) {
                            self.updateActiveTurnFromCurrentBounds()
                        }
                    }
                }
            }
        }

        private func scheduleScrollToBottom(animated: Bool) {
            explicitScrollBottomToken &+= 1
            let token = explicitScrollBottomToken
            DispatchQueue.main.async { [weak self] in
                guard let self, self.explicitScrollBottomToken == token else { return }
                self.performScrollToBottom(animated: animated, allowLayoutPass: true)
                // Re-check once after the newly sent user bubble / activity wave finishes its
                // layout pass (typically 1–3 frames after Send) so Stage never stops short of bottom.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                    guard let self,
                          self.explicitScrollBottomToken == token,
                          self.isPinnedToBottom,
                          !self.isLiveScrolling,
                          !self.isRestoringPrepend else {
                        return
                    }
                    self.followBottomForwardIfPinned()
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                    guard let self,
                          self.explicitScrollBottomToken == token,
                          self.isPinnedToBottom,
                          !self.isLiveScrolling,
                          !self.isRestoringPrepend else {
                        return
                    }
                    self.followBottomForwardIfPinned()
                }
            }
        }

        @discardableResult
        private func performScrollToBottom(animated: Bool, allowLayoutPass: Bool = true) -> Bool {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return false }
            if allowLayoutPass {
                scrollView.layoutSubtreeIfNeeded()
            }
            guard docView.frame.height > 0 else { return false }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let targetY = geometry.bottomOriginY

            isPinnedToBottom = true
            programmaticScrollDepth += 1
            let shouldAnimate = animated
                && (scrollView.window?.isVisible == true)
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if shouldAnimate {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
                }, completionHandler: { [weak self, weak scrollView] in
                    Task { @MainActor [weak self, weak scrollView] in
                        guard let self else { return }
                        self.programmaticScrollDepth = max(0, self.programmaticScrollDepth - 1)
                        guard let scrollView else { return }
                        scrollView.reflectScrolledClipView(scrollView.contentView)
                        // Re-follow bottom immediately in case a newly sent user bubble or activity
                        // wave grew `docView.frame.height` while this 0.16s animation was in flight
                        // (when `isProgrammaticScroll` suppressed `handleDocumentFrameDidChange`).
                        if self.isPinnedToBottom && !self.isLiveScrolling && !self.isRestoringPrepend {
                            self.followBottomForwardIfPinned()
                            self.scheduleCoalescedResizeBottomFollow()
                        } else {
                            self.lastKnownContentHeight = scrollView.documentView?.frame.height ?? self.lastKnownContentHeight
                            self.lastKnownOriginY = scrollView.contentView.bounds.origin.y
                            self.publishNearBottom(true)
                            self.updateActiveTurnFromCurrentBounds()
                        }
                    }
                })
            } else {
                clipView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
                scrollView.reflectScrolledClipView(clipView)
                lastKnownContentHeight = docView.frame.height
                lastKnownVisibleHeight = clipView.bounds.height
                lastKnownOriginY = clipView.bounds.origin.y
                programmaticScrollDepth = max(0, programmaticScrollDepth - 1)
                publishNearBottom(true)
                updateActiveTurnFromCurrentBounds()
            }
            return true
        }

        private func scheduleCoalescedResizeBottomFollow() {
            guard !hasScheduledResizeBottomSync else { return }
            hasScheduledResizeBottomSync = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.hasScheduledResizeBottomSync = false
                guard self.isPinnedToBottom, !self.isLiveScrolling, !self.isRestoringPrepend else { return }
                self.followBottomForwardIfPinned()
            }
        }

        private func handleClipFrameDidChange() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            publishTopSafeAreaInset(scrollView.contentView.contentInsets.top)
            let nextVisibleHeight = scrollView.contentView.bounds.height
            let visibleChanged = abs(nextVisibleHeight - lastKnownVisibleHeight) > 0.5
            lastKnownVisibleHeight = nextVisibleHeight
            guard pendingPrepend == nil else { return }
            if isPinnedToBottom && !isLiveScrolling && !isRestoringPrepend && !isProgrammaticScroll {
                followBottomForwardIfPinned()
                // SwiftUI may finalize wrapped text/document height at the end of the layout tick;
                // schedule one coalesced follow-up check so shrinking never leaves a trailing gap.
                if visibleChanged || OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: scrollView.window) {
                    scheduleCoalescedResizeBottomFollow()
                }
                return
            }
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = geometry.contentOriginY
            publishNearBottom(geometry.isNearBottom)
        }

        private func followBottomForwardIfPinned() {
            guard isPinnedToBottom,
                  !isLiveScrolling,
                  !isRestoringPrepend,
                  !isProgrammaticScroll,
                  let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            guard let forwardY = geometry.forwardAutoFollowOriginY else {
                lastKnownContentHeight = docView.frame.height
                lastKnownVisibleHeight = clipView.bounds.height
                lastKnownOriginY = clipView.bounds.origin.y
                updateActiveTurn(using: geometry)
                return
            }
            programmaticScrollDepth += 1
            clipView.setBoundsOrigin(NSPoint(x: 0, y: forwardY))
            scrollView.reflectScrolledClipView(clipView)
            lastKnownContentHeight = docView.frame.height
            lastKnownVisibleHeight = clipView.bounds.height
            lastKnownOriginY = clipView.bounds.origin.y
            programmaticScrollDepth = max(0, programmaticScrollDepth - 1)
            publishNearBottom(true)
            let updatedGeometry = makeGeometry(scrollView: scrollView, docView: docView)
            updateActiveTurn(using: updatedGeometry)
        }

        private func scrollToTurn(key: String) {
            guard !key.hasPrefix("__orbit_unloaded_seq__:") else { return }
            isPinnedToBottom = false
            // Eagerly move the mounted turn window onto `key` so long windowed transcripts never
            // scroll into a blank viewport of `Color.clear` placeholders during the 0.2s jump.
            if (isTurnWindowingActive || orderedTurnKeys.count > OrbitMacStageConversationView.longTranscriptWindowThreshold),
               let idx = turnIndexByKey[key] ?? orderedTurnKeys.firstIndex(of: key) {
                let lo = max(0, idx - OrbitMacStageConversationView.restingBottomOverscanAbove)
                let hi = min(orderedTurnKeys.count - 1, idx + OrbitMacStageConversationView.restingBottomOverscanBelow)
                let targetWindow = OrbitVisibleTurnWindow(
                    firstKey: key,
                    lastKey: key,
                    mountedFirstKey: orderedTurnKeys[lo],
                    mountedLastKey: orderedTurnKeys[hi]
                )
                lastReportedVisibleWindow = targetWindow
                lastReportedVisibleRange = idx...idx
                lastReportedVisibleTurnCount = orderedTurnKeys.count
                DispatchQueue.main.async { [weak self] in
                    self?.onVisibleTurnWindowChanged?(targetWindow)
                }
            }
            if anchorRegistry?.frame(for: key) == nil {
                observedScrollView?.layoutSubtreeIfNeeded()
            }
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView,
                  let frame = anchorRegistry?.frame(for: key) else {
                programmaticScrollDepth += 1
                onFallbackScrollToTurn?(key)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.observedScrollView?.layoutSubtreeIfNeeded()
                    self.programmaticScrollDepth = max(0, self.programmaticScrollDepth - 1)
                    self.handleBoundsDidChange()
                }
                return
            }
            let clipView = scrollView.contentView
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let targetY = geometry.originYForTurn(frameMinY: frame.minY, topPadding: 20)
            guard targetY.isFinite else {
                OrbitMacLogger.shared.log(
                    category: "stage",
                    level: .warning,
                    message: "Skipped non-finite scrollToTurn targetY for key=\(key)"
                )
                return
            }
            programmaticScrollDepth += 1
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clipView.animator().setBoundsOrigin(NSPoint(x: 0, y: targetY))
            }, completionHandler: { [weak self, weak scrollView] in
                Task { @MainActor [weak self, weak scrollView] in
                    guard let self else { return }
                    self.programmaticScrollDepth = max(0, self.programmaticScrollDepth - 1)
                    guard let scrollView else { return }
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    self.handleBoundsDidChange()
                }
            })
        }

        private func captureLivePrependAnchor(
            scrollView: NSScrollView,
            docView: NSView,
            turnKeys: [String],
            token: UInt64,
            scaleIntraOffsetWithHeight: Bool = false
        ) -> OrbitPrependAnchorState {
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let topY = geometry.distanceFromTop
            var anchorKey: String?
            var anchorPrevMinY: CGFloat = 0
            var anchorPrevHeight: CGFloat = 0
            var intraOffset: CGFloat = 0
            if let anchorRegistry {
                let resolvedKey = OrbitMacStageLogic.resolveActiveVisibleTurnKey(
                    framesByKey: anchorRegistry.framesByKey,
                    orderedTurnKeys: turnKeys,
                    viewportAnchorY: topY + 24
                ) ?? turnKeys.first(where: { (anchorRegistry.frame(for: $0)?.height ?? 0) > 0 })
                if let resolved = resolvedKey, let rect = anchorRegistry.frame(for: resolved) {
                    anchorKey = resolved
                    anchorPrevMinY = rect.minY
                    anchorPrevHeight = rect.height
                    intraOffset = topY - rect.minY
                }
            }
            return OrbitPrependAnchorState(
                anchorTurnKey: anchorKey,
                lastAnchorMinY: anchorPrevMinY,
                lastAnchorHeight: anchorPrevHeight,
                anchorIntraOffsetY: intraOffset,
                scaleIntraOffsetWithHeight: scaleIntraOffsetWithHeight,
                lastDocHeight: docView.frame.height,
                lastObservedTopY: topY,
                token: token,
                startedAtMediaTime: CACurrentMediaTime()
            )
        }

        private func beginPrependCompensation(previousOrderedKeys: [String]) {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView,
                  lastKnownContentHeight > 0 else { return }
            prependSettleWorkItem?.cancel()
            prependSettleWorkItem = nil
            prependToken &+= 1
            let token = prependToken
            let now = CACurrentMediaTime()

            // Pick the freshest pre-prepend anchor belonging strictly to `previousOrderedKeys`
            // (never a newly prepended turn). Detect already-expanded layout using BOTH the
            // preserved anchor's pre-prepend `lastDocHeight` / `lastAnchorMinY` AND `lastKnownContentHeight`
            // so a `handleDocumentFrameDidChange` firing before `syncFromSwiftUI` can never erase the jump!
            let candidateStable: OrbitPrependAnchorState? = {
                let prevKeySet = Set(previousOrderedKeys)
                if let stable = lastStablePrependAnchor,
                   let key = stable.anchorTurnKey,
                   prevKeySet.isEmpty || prevKeySet.contains(key) {
                    return stable
                }
                if let armed = armedTopPaginationAnchor,
                   let key = armed.anchorTurnKey,
                   prevKeySet.isEmpty || prevKeySet.contains(key) {
                    return armed
                }
                return lastStablePrependAnchor ?? armedTopPaginationAnchor
            }()
            armedTopPaginationAnchor = nil

            let currentStableAnchorRect = candidateStable?.anchorTurnKey.flatMap { anchorRegistry?.frame(for: $0) }
            let layoutAlreadyExpanded = OrbitPrependAnchorState.didPrependLayoutAlreadyShift(
                stableAnchor: candidateStable,
                currentDocHeight: docView.frame.height,
                currentAnchorFrame: currentStableAnchorRect,
                lastKnownContentHeight: lastKnownContentHeight
            )
            let snapshot: OrbitPrependAnchorState
            if layoutAlreadyExpanded, let stable = candidateStable {
                snapshot = OrbitPrependAnchorState(
                    anchorTurnKey: stable.anchorTurnKey,
                    lastAnchorMinY: stable.lastAnchorMinY,
                    anchorIntraOffsetY: stable.anchorIntraOffsetY,
                    lastDocHeight: stable.lastDocHeight,
                    lastObservedTopY: stable.lastObservedTopY,
                    token: token,
                    startedAtMediaTime: now
                )
            } else {
                let candidateKeys = previousOrderedKeys.isEmpty ? orderedTurnKeys : previousOrderedKeys
                snapshot = captureLivePrependAnchor(
                    scrollView: scrollView,
                    docView: docView,
                    turnKeys: candidateKeys,
                    token: token
                )
            }

            isPinnedToBottom = false
            isRestoringPrepend = true
            topPaginationLatched = true
            pendingPrepend = snapshot

            _ = applyPrependDocumentHeightCompensation(in: scrollView)
            schedulePrependSettleCheck(token: token)

            // Trigger an immediate layout pass on the next RunLoop turn so Pass-1 compensation lands
            // without waiting for an external scroll event, while keeping the stabilization window
            // alive across Pass-2 / Pass-3 TextKit, table, code, and image height refinements.
            DispatchQueue.main.async { [weak self, weak scrollView] in
                guard let self,
                      let pending = self.pendingPrepend,
                      pending.token == token,
                      let scrollView else { return }
                scrollView.layoutSubtreeIfNeeded()
                _ = self.applyPrependDocumentHeightCompensation(in: scrollView)
            }
        }

        private func schedulePrependSettleCheck(token: UInt64) {
            prependSettleWorkItem?.cancel()
            guard let pending = pendingPrepend, pending.token == token else { return }
            let elapsed = max(0, CACurrentMediaTime() - pending.startedAtMediaTime)
            let remaining = max(0, Self.prependMaxStabilizeDuration - elapsed)
            let delay = min(Self.prependQuietSettleDelay, remaining)
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.finishPrependStabilization(token: token)
                }
            }
            prependSettleWorkItem = item
            if delay <= 0.005 {
                DispatchQueue.main.async(execute: item)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }

        private func finishPrependStabilization(token: UInt64) {
            guard let pending = pendingPrepend, pending.token == token else { return }
            prependSettleWorkItem = nil
            pendingPrepend = nil
            isRestoringPrepend = false
            topPaginationLatched = false
            if let scrollView = observedScrollView, let docView = scrollView.documentView {
                lastKnownContentHeight = docView.frame.height
                lastKnownOriginY = scrollView.contentView.bounds.origin.y
                lastStablePrependAnchor = captureLivePrependAnchor(
                    scrollView: scrollView,
                    docView: docView,
                    turnKeys: orderedTurnKeys,
                    token: prependToken
                )
                lastStablePrependFirstKey = orderedTurnKeys.first
            }
            updateActiveTurnFromCurrentBounds()
        }

        private func applyPrependOrigin(_ targetOriginY: CGFloat, in scrollView: NSScrollView, docView: NSView) {
            let clipView = scrollView.contentView
            programmaticScrollDepth += 1
            clipView.setBoundsOrigin(NSPoint(x: 0, y: targetOriginY))
            scrollView.reflectScrolledClipView(clipView)
            programmaticScrollDepth = max(0, programmaticScrollDepth - 1)
            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = clipView.bounds.origin.y
        }

        @discardableResult
        private func applyPrependDocumentHeightCompensation(in scrollView: NSScrollView) -> Bool {
            guard var pending = pendingPrepend,
                  let docView = scrollView.documentView else { return false }
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let anchorFrame = pending.anchorTurnKey.flatMap { anchorRegistry?.frame(for: $0) }
            let targetY = pending.compensateForDocumentHeightChange(
                geometry: geometry,
                anchorFrame: anchorFrame
            )
            pendingPrepend = pending
            if let targetY {
                applyPrependOrigin(targetY, in: scrollView, docView: docView)
                schedulePrependSettleCheck(token: pending.token)
                return true
            }
            return false
        }

        private func handleAnchorFrameUpdated(turnKey: String, frame: CGRect) {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            if var pending = pendingPrepend, pending.anchorTurnKey == turnKey {
                let geometry = makeGeometry(scrollView: scrollView, docView: docView)
                let targetY = pending.compensateForAnchorFrameUpdate(
                    turnKey: turnKey,
                    rect: frame,
                    geometry: geometry
                )
                pendingPrepend = pending
                if let targetY {
                    applyPrependOrigin(targetY, in: scrollView, docView: docView)
                    schedulePrependSettleCheck(token: pending.token)
                }
                return
            }
            if !isPinnedToBottom,
               var materialize = windowMaterializeAnchor,
               materialize.anchorTurnKey == turnKey {
                let geometry = makeGeometry(scrollView: scrollView, docView: docView)
                let targetY = materialize.compensateForAnchorFrameUpdate(
                    turnKey: turnKey,
                    rect: frame,
                    geometry: geometry
                )
                windowMaterializeAnchor = materialize
                if let targetY {
                    applyPrependOrigin(targetY, in: scrollView, docView: docView)
                    scheduleWindowMaterializeSettleCheck(token: materialize.token)
                }
            }
        }

        private func handleDocumentFrameDidChange() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            if pendingPrepend != nil {
                _ = applyPrependDocumentHeightCompensation(in: scrollView)
                return
            }
            if !initialScrollSettled && lastTurnsCount > 0 && isPinnedToBottom {
                performScrollToBottom(animated: false, allowLayoutPass: false)
                return
            }
            if isPinnedToBottom && !isLiveScrolling && !isRestoringPrepend && !isProgrammaticScroll {
                followBottomForwardIfPinned()
                if OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: scrollView.window) {
                    scheduleCoalescedResizeBottomFollow()
                }
                return
            }
            if !isPinnedToBottom,
               var materialize = windowMaterializeAnchor,
               let anchorKey = materialize.anchorTurnKey,
               let anchorFrame = anchorRegistry?.frame(for: anchorKey) {
                let geometry = makeGeometry(scrollView: scrollView, docView: docView)
                // Only compensate when the anchored turn itself actually shifted (placeholder
                // materialization above viewport); ignore height deltas appended BELOW the viewport!
                let targetY = materialize.compensateForAnchorFrameUpdate(
                    turnKey: anchorKey,
                    rect: anchorFrame,
                    geometry: geometry
                )
                windowMaterializeAnchor = materialize
                if let targetY {
                    applyPrependOrigin(targetY, in: scrollView, docView: docView)
                    scheduleWindowMaterializeSettleCheck(token: materialize.token)
                    return
                }
            }
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            lastKnownContentHeight = docView.frame.height
            lastKnownOriginY = geometry.contentOriginY
            publishNearBottom(geometry.isNearBottom)
        }

        private func handleBoundsDidChange() {
            guard !isProgrammaticScroll,
                  !OrbitMacScrollPhysicsController.shared.isApplyingTrackpadBoost,
                  let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }

            let currentDocHeight = docView.frame.height
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)

            // During an active prepend stabilization window, keep live user scroll responsive by
            // folding the user's delta into `pendingPrepend` rather than cancelling or freezing it.
            // If `docView` height also changed in the same frame, apply height compensation FIRST
            // so document growth is never misrecorded as user scroll delta.
            if var pending = pendingPrepend {
                if abs(currentDocHeight - pending.lastDocHeight) > 0.5 {
                    if applyPrependDocumentHeightCompensation(in: scrollView) {
                        return
                    }
                    pending = pendingPrepend ?? pending
                }
                pending.recordUserScroll(currentTopY: geometry.distanceFromTop)
                pendingPrepend = pending
                lastKnownContentHeight = currentDocHeight
                lastKnownOriginY = geometry.contentOriginY
                return
            }

            let heightDelta = currentDocHeight - lastKnownContentHeight
            let visibleHeightDelta = geometry.visibleHeight - lastKnownVisibleHeight
            let deltaFromLast = geometry.isFlipped
                ? (geometry.contentOriginY - lastKnownOriginY)
                : (lastKnownOriginY - geometry.contentOriginY)
            let currentEvent = NSApp?.currentEvent
            let isMouseDragEvent = currentEvent?.type == .leftMouseDragged || currentEvent?.type == .leftMouseDown
            let isLiveResize = OrbitMacScrollViewObserver.isEffectiveLiveResize(
                isSplitOrWindowLiveResize: OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: scrollView.window),
                isLiveScrolling: isLiveScrolling,
                isEventTrackingRunLoop: RunLoop.main.currentMode == .eventTracking,
                visibleHeightDelta: visibleHeightDelta,
                heightDelta: heightDelta,
                isMouseDragEvent: isMouseDragEvent
            )
            let hasUpwardWheelIntent: Bool = {
                guard geometry.scrollableHeight > 16,
                      let ev = currentEvent,
                      ev.type == .scrollWheel,
                      ev.window === scrollView.window else {
                    return false
                }
                return ev.scrollingDeltaY > 0.5
            }()
            // Track smoothed vertical scroll velocity (negative = scrolling UP toward older turns,
            // positive = scrolling DOWN toward newer turns) for directional window lookahead.
            let now = CACurrentMediaTime()
            if !isLiveResize && abs(deltaFromLast) > 0.25 {
                let dt = now - lastVelocitySampleMediaTime
                if lastVelocitySampleMediaTime > 0 && dt > 0.001 && dt < 0.16 {
                    let instant = max(-12_000, min(12_000, deltaFromLast / CGFloat(dt)))
                    scrollVelocityPtPerSec = scrollVelocityPtPerSec * 0.45 + instant * 0.55
                } else {
                    scrollVelocityPtPerSec = max(-8_000, min(8_000, deltaFromLast * 60.0))
                }
                lastVelocitySampleMediaTime = now
            } else if lastVelocitySampleMediaTime > 0 && (now - lastVelocitySampleMediaTime) > 0.16 {
                scrollVelocityPtPerSec = 0
            }
            // Only fold genuine user scroll gestures into `windowMaterializeAnchor`; never let
            // AppKit's resize/width-transition bounds clamping corrupt `anchorIntraOffsetY`!
            if var materialize = windowMaterializeAnchor,
               (isLiveScrolling || hasUpwardWheelIntent || !isLiveResize) {
                materialize.recordUserScroll(currentTopY: geometry.distanceFromTop)
                windowMaterializeAnchor = materialize
            }
            // Distinguish AppKit `NSClipView` bounds clamping on content shrink (e.g. `OrbitMacStepGroupDisclosure`
            // auto-collapsing 300ms after tool finish, or `DecisionDock` shrinking after approval) from genuine
            // user upward scroll so `isPinnedToBottom` is NEVER detached by shrinking content!
            let isContentShrinkClamp = OrbitMacScrollViewObserver.isContentShrinkBoundsClamp(
                heightDelta: heightDelta,
                deltaFromLast: deltaFromLast,
                distanceFromBottom: geometry.distanceFromBottom,
                hasUpwardWheelIntent: hasUpwardWheelIntent
            )
            // Also preserve bottom lock across window/split resize and clip-view frame changes when
            // the user did NOT issue an explicit scroll-wheel gesture — otherwise wrapped text growth
            // during shrinking pushes the bottom conversation downward out of the viewport.
            let preserveForResize = isPinnedToBottom && OrbitMacScrollViewObserver.shouldPreserveBottomPinOnResize(
                isLiveResize: isLiveResize,
                visibleHeightDelta: visibleHeightDelta,
                hasUpwardWheelIntent: hasUpwardWheelIntent
            )
            let movedUpward = (deltaFromLast < -1.5 && !isContentShrinkClamp && !preserveForResize) || hasUpwardWheelIntent
            let movedDownward = deltaFromLast > 0.5 && !hasUpwardWheelIntent

            if movedUpward {
                isPinnedToBottom = false
                explicitScrollBottomToken &+= 1
            } else if preserveForResize {
                lastKnownContentHeight = currentDocHeight
                lastKnownVisibleHeight = geometry.visibleHeight
                lastKnownOriginY = geometry.contentOriginY
                followBottomForwardIfPinned()
                scheduleCoalescedResizeBottomFollow()
                return
            } else if (movedDownward || geometry.scrollableHeight <= 16) && geometry.isInPinReengageZone {
                isPinnedToBottom = true
            }

            let nearTopPaginationZone = !isPinnedToBottom
                && (canPaginateTop || lastIsLoadingOlderTurns || topPaginationLatched)
                && (geometry.distanceFromTop <= OrbitMacStageLogic.topPaginateThresholdPx + 600
                    || topPaginationLatched
                    || lastIsLoadingOlderTurns)
            if nearTopPaginationZone
                && abs(heightDelta) <= 1.0
                && abs(visibleHeightDelta) <= 1.0
                && !orderedTurnKeys.isEmpty
                && (lastStablePrependFirstKey == nil || orderedTurnKeys.first == lastStablePrependFirstKey) {
                let captured = captureLivePrependAnchor(
                    scrollView: scrollView,
                    docView: docView,
                    turnKeys: orderedTurnKeys,
                    token: prependToken
                )
                lastStablePrependAnchor = captured
                lastStablePrependFirstKey = orderedTurnKeys.first
                if topPaginationLatched && lastIsLoadingOlderTurns {
                    armedTopPaginationAnchor = captured
                }
            }

            lastKnownContentHeight = currentDocHeight
            lastKnownVisibleHeight = geometry.visibleHeight
            lastKnownOriginY = geometry.contentOriginY

            publishNearBottom(geometry.isNearBottom)
            updateActiveTurn(using: geometry)
            if isTurnWindowingActive && !isLiveScrolling {
                schedulePostScrollWindowTrimIfNeeded()
            }

            if geometry.distanceFromTop > OrbitMacStageLogic.topPaginateThresholdPx + 60 {
                topPaginationLatched = false
                armedTopPaginationAnchor = nil
            } else if canPaginateTop
                && !topPaginationLatched
                && geometry.shouldTriggerTopPagination(initialScrollSettled: initialScrollSettled) {
                topPaginationLatched = true
                let captured = captureLivePrependAnchor(
                    scrollView: scrollView,
                    docView: docView,
                    turnKeys: orderedTurnKeys,
                    token: prependToken
                )
                lastStablePrependAnchor = captured
                lastStablePrependFirstKey = orderedTurnKeys.first
                armedTopPaginationAnchor = captured
                publishReachedTop()
            }
        }

        private func updateActiveTurnFromCurrentBounds() {
            guard let scrollView = observedScrollView,
                  let docView = scrollView.documentView else { return }
            updateActiveTurn(using: makeGeometry(scrollView: scrollView, docView: docView))
        }

        private func updateActiveTurn(using geometry: OrbitMacStageScrollGeometry) {
            // Avoid publishing outline/windowing `@Observable` updates mid-split-animation so long
            // windowed conversations never mount/unmount turns during a 220ms fluid width glide.
            guard !OrbitMacResizePerformanceState.shared.isAnimatingSplitTransition else { return }
            guard let anchorRegistry, !orderedTurnKeys.isEmpty else { return }
            let anchorY = geometry.distanceFromTop + min(160, geometry.visibleHeight * 0.25)
            let resolved = OrbitMacStageLogic.resolveActiveVisibleTurnKey(
                framesByKey: anchorRegistry.framesByKey,
                orderedTurnKeys: orderedTurnKeys,
                viewportAnchorY: anchorY
            )
            publishActiveTurn(resolved)

            // Plan pixel+velocity-buffered mounted turn window ONLY while turn windowing is active.
            // - Standard `<= 32`-turn conversations drop `isTurnWindowingActive` to `false` once
            //   progressive backfill finishes, incurring 0 windowing work during steady-state 120Hz scrolling.
            // - While resting at bottom on Frame 0 (`!initialScrollSettled`), defer expansion so
            //   conversation switches stay instant (<10ms), then pre-expand resting runway on settle
            //   for long (`> 32`-turn) transcripts.
            if isTurnWindowingActive {
                let shouldPlanNow = !isPinnedToBottom
                    || (shouldPreExpandWindowAtBottom && initialScrollSettled)
                if shouldPlanNow {
                    let activelyScrolling = isLiveScrolling
                        || OrbitMacScrollPhysicsController.shared.isActivelyScrolling
                        || RunLoop.main.currentMode == .eventTracking
                    if let decision = OrbitStageViewportWindowPlanner.plan(
                        framesByKey: anchorRegistry.framesByKey,
                        orderedTurnKeys: orderedTurnKeys,
                        topY: geometry.distanceFromTop,
                        visibleHeight: geometry.visibleHeight,
                        velocityPtPerSec: scrollVelocityPtPerSec,
                        isActivelyScrolling: activelyScrolling,
                        currentMountedRange: currentPublishedMountedRange(),
                        fenwickTree: anchorRegistry.fenwickTree.count == orderedTurnKeys.count ? anchorRegistry.fenwickTree : nil,
                        fenwickTopOffset: anchorRegistry.fenwickTopOffset
                    ) {
                        if case let .update(plan) = decision {
                            publishVisibleTurnWindowPlan(plan)
                        }
                    }
                }
            } else if lastReportedVisibleWindow != nil {
                publishVisibleTurnWindowPlan(nil)
            }
        }
    }
}
