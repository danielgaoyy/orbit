import AppKit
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
    var visibleTurnsOverride: [FfiStageTurn]? = nil
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    let onFallbackScrollToTurn: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let currentTurns = visibleTurnsOverride ?? (stageStore?.turns ?? [])
        let orderedKeys: [String] = {
            if let override = visibleTurnsOverride {
                return override.map(\.key)
            }
            return stageStore?.cachedOrderedTurnKeys ?? currentTurns.map(\.key)
        }()
        let turnsOrderVersion = stageStore?.turnsOrderVersion ?? 0
        let revision = stageStore?.revision ?? 0
        let latestSeq = stageStore?.latestSeq ?? 0
        let oldestLoadedSeq = stageStore?.oldestLoadedSeq ?? 0
        let prependCommitVersion = stageStore?.prependCommitVersion ?? 0
        let isLoadingOlder = stageStore?.isLoadingOlderTurns ?? false
        let canPaginateTop = (stageStore?.effectiveHasOlderHistory ?? false) && !isLoadingOlder

        OrbitMacScrollViewObserver(
            scopeKey: scopeKey,
            turnsCount: currentTurns.count,
            turnsOrderVersion: turnsOrderVersion,
            contentRevision: revision,
            latestSeq: latestSeq,
            oldestLoadedSeq: oldestLoadedSeq,
            prependCommitVersion: prependCommitVersion,
            canPaginateTop: canPaginateTop,
            isLoadingOlderTurns: isLoadingOlder,
            isTurnWindowingActive: isTurnWindowingActive,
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
            onRegisterWidthTransitionPrep: { handler in
                controller.onPrepareForWidthTransition = handler
            },
            onRegisterWidthTransitionEnd: { handler in
                controller.onDidEndWidthTransition = handler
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
                let horizontalInset: CGFloat = compactMode ? 14 : 34
                let effectiveColumnWidth: CGFloat = {
                    guard let observedViewportWidth, observedViewportWidth > 0 else {
                        return maxColumnWidth
                    }
                    return min(maxColumnWidth, max(200, observedViewportWidth - horizontalInset * 2))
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
    /// re-anchoring rather than an explicit user scroll gesture, so `isPinnedToBottom` stays locked.
    static func shouldPreserveBottomPinOnResize(
        isLiveResize: Bool,
        visibleHeightDelta: CGFloat,
        hasUpwardWheelIntent: Bool
    ) -> Bool {
        guard !hasUpwardWheelIntent else { return false }
        return isLiveResize || abs(visibleHeightDelta) > 0.5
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
    let scrollToBottomNonce: Int
    let scrollToTurnKey: String?
    let scrollToTurnNonce: Int
    let orderedTurnKeys: [String]
    let anchorRegistry: OrbitMacStageTurnAnchorRegistry
    let onNearBottomChanged: (Bool) -> Void
    let onActiveTurnChanged: (String?) -> Void
    let onVisibleTurnWindowChanged: (OrbitVisibleTurnWindow?) -> Void
    var onRegisterWidthTransitionPrep: ((@escaping @MainActor () -> Void) -> Void)? = nil
    var onRegisterWidthTransitionEnd: ((@escaping @MainActor () -> Void) -> Void)? = nil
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
        private var hasScheduledResizeBottomSync: Bool = false

        private var onNearBottom: ((Bool) -> Void)?
        private var onActiveTurnChanged: ((String?) -> Void)?
        private var onVisibleTurnWindowChanged: ((OrbitVisibleTurnWindow?) -> Void)?
        private var onFallbackScrollToTurn: ((String) -> Void)?
        private var onTop: ((CGFloat?) -> Void)?
        private var orderedTurnKeys: [String] = []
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

        private var isPinnedToBottom: Bool = true
        private var isLiveScrolling: Bool = false
        private var programmaticScrollDepth: Int = 0
        private var isProgrammaticScroll: Bool { programmaticScrollDepth > 0 }
        private var isRestoringPrepend: Bool = false
        private var initialScrollSettled: Bool = false
        private var canPaginateTop: Bool = false
        private var lastIsLoadingOlderTurns: Bool = false
        private var isTurnWindowingActive: Bool = false
        private var topPaginationLatched: Bool = false
        private var initialScrollToken: UInt64 = 0
        private var explicitScrollBottomToken: UInt64 = 0

        private static let prependQuietSettleDelay: TimeInterval = 0.24
        private static let prependMaxStabilizeDuration: TimeInterval = 1.10
        private static let windowMaterializeQuietSettleDelay: TimeInterval = 0.20
        private static let windowMaterializeMaxDuration: TimeInterval = 0.60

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
            if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
            if let clipFrameObserver { NotificationCenter.default.removeObserver(clipFrameObserver) }
            if let docFrameObserver { NotificationCenter.default.removeObserver(docFrameObserver) }
            if let willLiveScrollObserver { NotificationCenter.default.removeObserver(willLiveScrollObserver) }
            if let didLiveScrollObserver { NotificationCenter.default.removeObserver(didLiveScrollObserver) }
        }

        func syncFromSwiftUI(_ rep: OrbitMacScrollViewObserver, probeView: NSView) {
            onNearBottom = rep.onNearBottomChanged
            onActiveTurnChanged = rep.onActiveTurnChanged
            onVisibleTurnWindowChanged = rep.onVisibleTurnWindowChanged
            onFallbackScrollToTurn = rep.onFallbackScrollToTurn
            onTop = rep.onReachedTop
            rep.onRegisterWidthTransitionPrep? { [weak self] in
                self?.armWidthTransitionAnchorIfNeeded()
            }
            rep.onRegisterWidthTransitionEnd? { [weak self] in
                self?.finishWidthTransitionSync()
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

            observedScrollView = scrollView
            OrbitMacScrollPhysicsController.calibrateScrollView(scrollView)
            OrbitMacScrollPhysicsController.shared.registerBoostedScrollView(scrollView)
            OrbitStageCrossBlockSelectionCoordinator.attach(to: scrollView)
            scrollView.contentView.postsBoundsChangedNotifications = true
            scrollView.contentView.postsFrameChangedNotifications = true
            lastKnownVisibleHeight = scrollView.contentView.bounds.height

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
                    self.handleBoundsDidChange()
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

        private func publishVisibleTurnWindow(for range: ClosedRange<Int>?) {
            guard pendingPrepend == nil else { return }
            let nextWindow: OrbitVisibleTurnWindow? = {
                guard let range,
                      orderedTurnKeys.indices.contains(range.lowerBound),
                      orderedTurnKeys.indices.contains(range.upperBound) else {
                    return nil
                }
                return OrbitVisibleTurnWindow(
                    firstKey: orderedTurnKeys[range.lowerBound],
                    lastKey: orderedTurnKeys[range.upperBound]
                )
            }()
            let prevRange = lastReportedVisibleRange
            if let prev = prevRange,
               let next = range,
               lastReportedVisibleWindow != nil,
               lastReportedVisibleTurnCount == orderedTurnKeys.count {
                // Slide windowed turns in small 2-turn increments during live 120Hz scrolling so
                // upward flicks trickle turns smoothly with >= 4 buffered turns always ahead.
                // NEVER suppress transitions that reach the first or last turn boundary (otherwise
                // smaller windowed conversations could get trapped away from the bottom turn).
                let maxIdx = orderedTurnKeys.count - 1
                let reachedTopBoundary = (next.lowerBound == 0 && prev.lowerBound > 0)
                let reachedBottomBoundary = (next.upperBound == maxIdx && prev.upperBound < maxIdx)
                let hysteresis = 2
                if !reachedTopBoundary
                    && !reachedBottomBoundary
                    && abs(prev.lowerBound - next.lowerBound) < hysteresis
                    && abs(prev.upperBound - next.upperBound) < hysteresis {
                    return
                }
            } else if lastReportedVisibleWindow == nil && nextWindow == nil {
                return
            }
            let expandedUpward: Bool = {
                guard !isPinnedToBottom, let next = range else { return false }
                guard let prev = prevRange else { return true }
                return next.lowerBound < prev.lowerBound
            }()
            if expandedUpward {
                armWindowMaterializeAnchorIfNeeded()
            }
            lastReportedVisibleRange = range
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
        /// changes the reading column width so scrolled-up readers stay anchored to the exact turn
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
                token: token
            )
            guard anchor.anchorTurnKey != nil else { return }
            windowMaterializeAnchor = anchor
            scheduleWindowMaterializeSettleCheck(token: token)
        }

        func finishWidthTransitionSync() {
            guard !isLiveScrolling, !isRestoringPrepend else { return }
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
                        if !firstPassOk {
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
               orderedTurnKeys.contains(key) {
                let targetWindow = OrbitVisibleTurnWindow(firstKey: key, lastKey: key)
                lastReportedVisibleWindow = targetWindow
                if let idx = orderedTurnKeys.firstIndex(of: key) {
                    lastReportedVisibleRange = idx...idx
                }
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
            let targetY = geometry.originYForTurn(frameMinY: frame.minY, topPadding: 16)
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
            token: UInt64
        ) -> OrbitPrependAnchorState {
            let geometry = makeGeometry(scrollView: scrollView, docView: docView)
            let topY = geometry.distanceFromTop
            var anchorKey: String?
            var anchorPrevMinY: CGFloat = 0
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
                    intraOffset = topY - rect.minY
                }
            }
            return OrbitPrependAnchorState(
                anchorTurnKey: anchorKey,
                lastAnchorMinY: anchorPrevMinY,
                anchorIntraOffsetY: intraOffset,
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
            let isLiveResize = OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: scrollView.window)
                || (!isLiveScrolling && RunLoop.main.currentMode == .eventTracking)
            let hasUpwardWheelIntent: Bool = {
                guard geometry.scrollableHeight > 16,
                      let ev = NSApp?.currentEvent,
                      ev.type == .scrollWheel,
                      ev.window === scrollView.window else {
                    return false
                }
                return ev.scrollingDeltaY > 0.5
            }()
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

            // Keep `visibleTurnWindow` populated whenever windowing is active or scrolled away from
            // bottom so crossing `longTranscriptWindowThreshold` or scrolling down in heavy 4–8 turn
            // transcripts ALWAYS tracks visible turns and materializes the bottom turn reliably.
            if (isTurnWindowingActive || orderedTurnKeys.count > OrbitMacStageConversationView.windowingTurnThreshold)
                && (!isPinnedToBottom
                    || isTurnWindowingActive
                    || orderedTurnKeys.count > OrbitMacStageConversationView.longTranscriptWindowThreshold) {
                let range = resolveVisibleTurnIndexRange(
                    framesByKey: anchorRegistry.framesByKey,
                    orderedTurnKeys: orderedTurnKeys,
                    topY: geometry.distanceFromTop,
                    bottomY: geometry.distanceFromTop + geometry.visibleHeight
                )
                publishVisibleTurnWindow(for: range)
            } else if lastReportedVisibleWindow != nil {
                publishVisibleTurnWindow(for: nil)
            }
        }

        private func resolveVisibleTurnIndexRange(
            framesByKey: [String: CGRect],
            orderedTurnKeys: [String],
            topY: CGFloat,
            bottomY: CGFloat
        ) -> ClosedRange<Int>? {
            let count = orderedTurnKeys.count
            guard count > 0, !framesByKey.isEmpty else { return nil }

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
                if rect.maxY >= topY {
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
                    if rect.minY <= bottomY {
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

            var firstIdx: Int?
            var lastIdx: Int?
            var nearestIdx: Int?
            var nearestDistance: CGFloat = .greatestFiniteMagnitude
            for (idx, key) in orderedTurnKeys.enumerated() {
                guard let rect = framesByKey[key] else { continue }
                let dist = abs(rect.minY - topY)
                if dist < nearestDistance {
                    nearestDistance = dist
                    nearestIdx = idx
                }
                if rect.maxY >= topY && rect.minY <= bottomY {
                    if firstIdx == nil { firstIdx = idx }
                    lastIdx = idx
                }
            }
            if let firstIdx, let lastIdx {
                return firstIdx...lastIdx
            }
            // Never return `nil` on transient mid-jump frames when we have at least one measured
            // anchor — collapsing back to `initialTailStartIndex` paints a pure white viewport.
            if let nearestIdx {
                return nearestIdx...nearestIdx
            }
            return nil
        }
    }
}
