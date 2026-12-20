import QuartzCore
import SwiftUI
import UIKit

struct StageSessionKey: Hashable {
    let hostId: String?
    let agentId: String?

    var ownershipId: String {
        "\(hostId ?? "<nil>")::\(agentId ?? "<nil>")"
    }
}

// MARK: - DisplayLink & Pan Gesture Proxies

private final class StageScrollDisplayLinkProxy: NSObject {
    weak var owner: StageScrollAnchorController?
    weak var displayLink: CADisplayLink?

    init(owner: StageScrollAnchorController) {
        self.owner = owner
    }

    @objc func handleTick() {
        guard let owner else {
            displayLink?.invalidate()
            return
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                owner.handleDisplayLinkTick()
            }
        } else {
            Task { @MainActor [weak owner] in
                owner?.handleDisplayLinkTick()
            }
        }
    }
}

final class StageScrollPanGestureProxy: NSObject, @unchecked Sendable {
    weak var owner: StageScrollAnchorController?
    weak var gesture: UIPanGestureRecognizer?

    init(owner: StageScrollAnchorController, gesture: UIPanGestureRecognizer) {
        self.owner = owner
        self.gesture = gesture
        super.init()
    }

    func detach() {
        let targetGesture = gesture
        gesture = nil
        owner = nil
        guard let targetGesture else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                targetGesture.removeTarget(self, action: #selector(handlePan(_:)))
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    targetGesture.removeTarget(self, action: #selector(StageScrollPanGestureProxy.handlePan(_:)))
                }
            }
        }
    }

    @objc func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let owner else {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    recognizer.removeTarget(self, action: #selector(handlePan(_:)))
                }
            }
            return
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                owner.panStateChanged(recognizer)
            }
        } else {
            Task { @MainActor [weak owner, weak recognizer] in
                guard let owner, let recognizer else { return }
                owner.panStateChanged(recognizer)
            }
        }
    }
}

// MARK: - Prepend Anchor Restoration & Bottom-Seek Convergence (Zero Sync layoutIfNeeded)

extension StageScrollAnchorController {
    func startJumpToBottom(animated: Bool, materialiseTail: @escaping () -> Void) {
        cancelPrependRestore()
        cancelBottomFollow()
        pendingBottomSeek = nil
        suppressBottomFollowUntilUptime = 0
        suppressBottomFollowIsExpansion = false
        userJumpToBottomUntilUptime = 0
        lastReportedNearBottom = true
        lastReportedPinnedReleased = false
        lastOffsetChangeWasDownward = true

        let now = ProcessInfo.processInfo.systemUptime
        let canDriveNow = OrbitStageScrollOwnershipLogic.canDriveBottomSeekImmediately(
            hasAttachedScrollView: scrollView != nil,
            attachedSessionId: attachedScrollViewSessionId,
            activeOwnerSessionId: activeOwnerSessionId
        )
        if canDriveNow, let sv = scrollView {
            // Immediately halt any residual upward deceleration so it cannot fight or cancel the jump.
            if sv.isDecelerating {
                isRestoringAnchor = true
                sv.setContentOffset(sv.contentOffset, animated: false)
                lastObservedOffsetY = sv.contentOffset.y
                isRestoringAnchor = false
            }
            let maxY = maxBottomOffsetY(in: sv)
            let remaining = maxY - sv.contentOffset.y
            // Only animate directly when already within ~1.5 screens where LazyVStack heights are near-real;
            // for longer jumps, drive convergence frame-by-frame as tail rows materialize so we never undershoot.
            let shouldUseUIKitAnimation =
                animated && remaining > 0 && remaining <= max(sv.bounds.height * 1.5, 900) && hasVisibleTailContent
            activeBottomSeek = ActiveBottomSeek(
                materialiseTail: materialiseTail,
                startUptime: now,
                deadlineUptime: now + 1.25,
                animatedUntilUptime: shouldUseUIKitAnimation ? now + 0.30 : 0,
                quietFrameCount: 0,
                lastMaterialiseUptime: now,
                lastContentHeight: sv.contentSize.height
            )
            if shouldUseUIKitAnimation {
                if !hasVisibleTailContent {
                    materialiseTail()
                }
                isRestoringAnchor = true
                lastObservedOffsetY = maxY
                sv.setContentOffset(CGPoint(x: sv.contentOffset.x, y: maxY), animated: true)
                isRestoringAnchor = false
            } else {
                applyAnchorOffset(maxY, in: sv)
                if !hasVisibleTailContent || !isAlreadyFlushAtBottom {
                    materialiseTail()
                }
            }
            ensureDisplayLink()
        } else {
            // Defer bottom seek until `StageScrollViewBridge` attaches this session's UIScrollView.
            // Keeping `pendingBottomSeek` non-nil preserves `isBottomSeekActive == true` so early
            // viewport layout checks cannot unpin `wasPinnedToBottom` before convergence starts.
            pendingBottomSeek = PendingBottomSeek(animated: animated, materialiseTail: materialiseTail)
            materialiseTail()
        }
    }

    func cancelBottomSeek() {
        activeBottomSeek = nil
        pendingBottomSeek = nil
        if activePrependRestore == nil {
            prependDisplayLink?.invalidate()
            prependDisplayLink = nil
        }
    }

    /// Called by a committed head update before SwiftUI lays out the new rows.
    /// Preserves the initial reading anchor across back-to-back prepends (e.g. Turn-0 merge continuations)
    /// and compensates via `contentSize` KVO deltas + a ProMotion-synced `CADisplayLink` settle window
    /// without invoking synchronous `layoutIfNeeded()` inside 120Hz display-link ticks.
    func restoreAfterCommittedPrepend(
        survivingRows: @escaping (String) -> Bool,
        mountRow: @escaping (String) -> Void
    ) {
        guard let sv = scrollView,
              !isPullToRefreshActive,
              sv.refreshControl?.isRefreshing != true else { return }

        let now = ProcessInfo.processInfo.systemUptime
        if var existing = activePrependRestore {
            existing.survivingRows = survivingRows
            existing.mountRow = mountRow
            if let resolved = existing.resolvedAnchor, !survivingRows(resolved.rowId) {
                existing.resolvedAnchor = nil
                existing.previousRowY = nil
                existing.didAttemptMount = false
            }
            existing.quietFrameCount = 0
            existing.deadlineUptime = now + Self.prependSettleTimeout
            activePrependRestore = existing
            ensureDisplayLink()
            return
        }

        let top = sv.contentOffset.y + sv.adjustedContentInset.top
        let bottom = sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom
        let anchors = rowViews.compactMap { id, reference -> ReadingAnchor? in
            guard !Self.nonContentRowIds.contains(id),
                  let view = reference.view, let frame = rowFrame(view, in: sv),
                  frame.maxY > top, frame.minY < bottom else { return nil }
            return ReadingAnchor(rowId: id, intraRowOffset: top - frame.minY, initialRowY: frame.minY)
        }.sorted { $0.intraRowOffset > $1.intraRowOffset }
        guard !anchors.isEmpty else { return }

        cancelBottomFollow()
        cancelBottomSeek()
        needsFreshUpwardScrollToPrefetch = true
        activePrependRestore = ActivePrependRestore(
            anchors: anchors,
            resolvedAnchor: nil,
            previousRowY: nil,
            didAttemptMount: false,
            survivingRows: survivingRows,
            mountRow: mountRow,
            startUptime: now,
            deadlineUptime: now + Self.prependSettleTimeout,
            quietFrameCount: 0
        )
        ensureDisplayLink()
    }

    func cancelPrependRestore() {
        activePrependRestore = nil
        if activeBottomSeek == nil {
            prependDisplayLink?.invalidate()
            prependDisplayLink = nil
        }
    }

    private func ensureDisplayLink() {
        guard prependDisplayLink == nil else { return }
        let proxy = StageScrollDisplayLinkProxy(owner: self)
        let link = CADisplayLink(target: proxy, selector: #selector(StageScrollDisplayLinkProxy.handleTick))
        proxy.displayLink = link
        link.add(to: .main, forMode: .common)
        prependDisplayLink = link
    }

    func handleDisplayLinkTick() {
        if activePrependRestore != nil {
            handlePrependDisplayLinkTick()
        }
        if activeBottomSeek != nil {
            handleBottomSeekDisplayLinkTick()
        }
        if activePrependRestore == nil && activeBottomSeek == nil {
            prependDisplayLink?.invalidate()
            prependDisplayLink = nil
        }
    }

    private func handleBottomSeekDisplayLinkTick() {
        guard let sv = scrollView, var state = activeBottomSeek else {
            cancelBottomSeek()
            return
        }
        // Abort immediately if the user grabs the scroll view to scroll elsewhere.
        if sv.isDragging || sv.isTracking || phaseActivelyDragging {
            cancelBottomSeek()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let targetY = maxBottomOffsetY(in: sv)
        let contentGrew = abs(sv.contentSize.height - state.lastContentHeight) > 0.5
        state.lastContentHeight = sv.contentSize.height

        // Let an active UIKit animated jump finish uninterrupted unless content grew or tail is missing.
        if now < state.animatedUntilUptime && !contentGrew && hasVisibleTailContent {
            activeBottomSeek = state
            return
        }

        let needsMaterialise = !hasVisibleTailContent || contentGrew
        if needsMaterialise && (now - state.lastMaterialiseUptime >= 0.05 || !hasVisibleTailContent) {
            state.materialiseTail()
            state.lastMaterialiseUptime = now
        }

        let moved = applyAnchorOffset(targetY, in: sv)
        if moved || contentGrew || !hasVisibleTailContent || !isAlreadyFlushAtBottom {
            state.quietFrameCount = 0
        } else {
            state.quietFrameCount += 1
        }
        activeBottomSeek = state

        if (state.quietFrameCount >= 3 && hasVisibleTailContent && isAlreadyFlushAtBottom) || now >= state.deadlineUptime {
            let finalY = maxBottomOffsetY(in: sv)
            applyAnchorOffset(finalY, in: sv)
            cancelBottomSeek()
            lastReportedNearBottom = true
            lastReportedPinnedReleased = false
            checkViewportAfterLayout()
        }
    }

    private func handlePrependDisplayLinkTick() {
        guard let sv = scrollView,
              let state = activePrependRestore,
              !isPullToRefreshActive,
              sv.refreshControl?.isRefreshing != true else {
            cancelPrependRestore()
            return
        }

        stepPrependAnchorRestore(in: sv, fromContentSizeChange: false, contentSizeDelta: 0)

        let now = ProcessInfo.processInfo.systemUptime
        let updated = activePrependRestore ?? state
        let elapsed = now - updated.startUptime
        let settled = elapsed >= Self.prependMinSettleWindow
            && updated.quietFrameCount >= Self.prependQuietFramesRequired
        if settled || now >= updated.deadlineUptime || activePrependRestore == nil {
            cancelPrependRestore()
            checkViewportAfterLayout()
        }
    }

    func stepPrependAnchorRestore(
        in sv: UIScrollView,
        fromContentSizeChange: Bool,
        contentSizeDelta: CGFloat
    ) {
        guard scrollView === sv, var state = activePrependRestore else { return }

        if let current = state.resolvedAnchor, !state.survivingRows(current.rowId) {
            state.resolvedAnchor = nil
            state.previousRowY = nil
            state.didAttemptMount = false
        }
        if state.resolvedAnchor == nil {
            if let chosen = state.anchors.first(where: { state.survivingRows($0.rowId) }) {
                state.resolvedAnchor = chosen
                // Preserve pre-prepend Y when the anchor view stays mounted so tick 1 applies a
                // pure relative delta instead of snapping backward against upward deceleration/dragging.
                if let existingView = rowViews[chosen.rowId]?.view,
                   rowFrame(existingView, in: sv) != nil {
                    state.previousRowY = chosen.initialRowY
                } else {
                    state.previousRowY = nil
                }
            } else {
                if !fromContentSizeChange {
                    state.quietFrameCount += 1
                }
                if activePrependRestore != nil {
                    activePrependRestore = state
                }
                return
            }
        }

        guard let anchor = state.resolvedAnchor else { return }

        // Never fight an active scrollbar indicator thumb drag with programmatic offset writes or layout churn.
        let scrubbing = isIndicatorScrubbing(in: sv)
        if OrbitScrollScrubLogic.shouldSkipPrependOffsetWrite(isIndicatorScrubbing: scrubbing) {
            if let view = rowViews[anchor.rowId]?.view, let frame = rowFrame(view, in: sv) {
                state.previousRowY = frame.minY
            }
            state.quietFrameCount = 0
            if scrollView === sv, activePrependRestore != nil {
                activePrependRestore = state
            }
            return
        }

        // Never force synchronous `sv.layoutIfNeeded()` inside 120Hz display-link ticks.
        // Instead, apply `contentSizeDelta` immediately when `contentSize` KVO reports growth
        // and let `CATransaction` / UIKit's natural layout pass materialize unmounted anchor views.
        if !sv.isDragging,
           rowViews[anchor.rowId]?.view.flatMap({ rowFrame($0, in: sv) }) == nil,
           !state.didAttemptMount,
           !fromContentSizeChange {
            state.didAttemptMount = true
            activePrependRestore = state
            isRestoringAnchor = true
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self, weak sv] in
                Task { @MainActor [weak self, weak sv] in
                    guard let self, let sv, self.scrollView === sv else { return }
                    self.isRestoringAnchor = false
                    if self.activePrependRestore != nil {
                        self.stepPrependAnchorRestore(in: sv, fromContentSizeChange: true, contentSizeDelta: 0)
                    }
                }
            }
            state.mountRow(anchor.rowId)
            sv.setNeedsLayout()
            CATransaction.commit()
            return
        }

        if let view = rowViews[anchor.rowId]?.view,
           let frame = rowFrame(view, in: sv) {
            let desiredY: CGFloat? = {
                if let prevY = state.previousRowY {
                    return sv.contentOffset.y + frame.minY - prevY
                }
                // Without a previous Y reference, avoid absolute snap during an active drag.
                guard !sv.isDragging else { return nil }
                return frame.minY + anchor.intraRowOffset - sv.adjustedContentInset.top
            }()
            let moved = desiredY.map { applyAnchorOffset($0, in: sv) } ?? false
            let rowShifted = state.previousRowY.map { abs(frame.minY - $0) > 0.5 } ?? false
            state.previousRowY = frame.minY
            if moved || rowShifted || fromContentSizeChange {
                state.quietFrameCount = 0
            } else {
                state.quietFrameCount += 1
            }
        } else if fromContentSizeChange && contentSizeDelta > 0.5 {
            // Anchor view is temporarily off-screen while prepended content height expanded;
            // apply the measured contentSize delta smoothly without forcing synchronous layout.
            _ = applyAnchorOffset(sv.contentOffset.y + contentSizeDelta, in: sv)
            state.quietFrameCount = 0
        } else if !fromContentSizeChange {
            state.quietFrameCount += 1
        }

        if scrollView === sv, activePrependRestore != nil {
            activePrependRestore = state
        }
    }
}

// MARK: - Pooled Row Position Markers & UIScrollView Bridge

@MainActor
private final class StageRowPositionMarkerPool {
    static let shared = StageRowPositionMarkerPool()
    private static let maxPoolSize = 64
    private var pool: [StageRowPositionMarker.Marker] = []
    private var observers: [NSObjectProtocol] = []

    private init() {
        pool.reserveCapacity(Self.maxPoolSize)
        let center = NotificationCenter.default
        let memObs = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pool.removeAll(keepingCapacity: false) }
        }
        let bgObs = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pool.removeAll(keepingCapacity: false) }
        }
        observers = [memObs, bgObs]
    }

    func dequeue() -> StageRowPositionMarker.Marker {
        while let reused = pool.popLast() {
            // Never reuse a marker still attached to an outgoing PlatformViewHost or window.
            guard reused.superview == nil, reused.window == nil else { continue }
            return reused
        }
        let view = StageRowPositionMarker.Marker()
        view.isUserInteractionEnabled = false
        // Geometry (`frame`/`convert(_:to:)`) stays exact while skipping CoreAnimation compositing.
        view.isHidden = true
        return view
    }

    func recycle(_ view: StageRowPositionMarker.Marker) {
        view.rowId = ""
        view.controller = nil
        view.isRegisteredMounted = false
        // Defer returning the marker to the pool past the current SwiftUI teardown transaction.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard view.superview == nil, view.window == nil else { return }
                guard self.pool.count < Self.maxPoolSize else { return }
                guard !self.pool.contains(where: { $0 === view }) else { return }
                self.pool.append(view)
            }
        }
    }
}

struct StageRowPositionMarker: UIViewRepresentable, Equatable {
    let rowId: String
    let controller: StageScrollAnchorController

    static func == (lhs: StageRowPositionMarker, rhs: StageRowPositionMarker) -> Bool {
        lhs.rowId == rhs.rowId && lhs.controller === rhs.controller
    }

    func makeUIView(context: Context) -> Marker {
        let view = StageRowPositionMarkerPool.shared.dequeue()
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: Marker, context: Context) {
        if view.rowId != rowId || view.controller !== controller {
            if !view.rowId.isEmpty {
                view.controller?.rowUnmounted(view.rowId, view: view)
            }
            view.rowId = rowId
            view.controller = controller
            view.isRegisteredMounted = false
        }
        if view.window != nil, !view.isRegisteredMounted {
            controller.rowMounted(rowId, view: view)
            view.isRegisteredMounted = true
        }
    }

    static func dismantleUIView(_ view: Marker, coordinator: ()) {
        view.isRegisteredMounted = false
        if !view.rowId.isEmpty {
            view.controller?.rowUnmounted(view.rowId, view: view)
        }
        StageRowPositionMarkerPool.shared.recycle(view)
    }

    final class Marker: UIView {
        var rowId = ""
        var isRegisteredMounted = false
        weak var controller: StageScrollAnchorController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                if !isRegisteredMounted {
                    controller?.rowMounted(rowId, view: self)
                    isRegisteredMounted = true
                }
            } else {
                isRegisteredMounted = false
                controller?.rowUnmounted(rowId, view: self)
            }
        }
    }
}

struct StageScrollViewBridge: UIViewRepresentable, Equatable {
    let controller: StageScrollAnchorController
    let sessionKey: StageSessionKey

    static func == (lhs: StageScrollViewBridge, rhs: StageScrollViewBridge) -> Bool {
        lhs.controller === rhs.controller && lhs.sessionKey == rhs.sessionKey
    }

    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.controller = controller
        view.sessionKey = sessionKey
        let sessionId = sessionKey.ownershipId
        view.onResolveScrollView = { [weak controller, sessionId] sv in
            controller?.attach(to: sv, forSessionId: sessionId)
        }
        return view
    }

    func updateUIView(_ uiView: BridgeView, context: Context) {
        if uiView.controller === controller,
           uiView.sessionKey == sessionKey,
           let resolved = uiView.resolvedScrollView,
           resolved.window != nil,
           controller.scrollView === resolved {
            return
        }
        uiView.controller = controller
        uiView.sessionKey = sessionKey
        let sessionId = sessionKey.ownershipId
        uiView.onResolveScrollView = { [weak controller, sessionId] sv in
            controller?.attach(to: sv, forSessionId: sessionId)
        }
        uiView.tryResolveScrollView()
    }

    static func dismantleUIView(_ uiView: BridgeView, coordinator: ()) {
        let oldScrollView = uiView.resolvedScrollView
        let ctrl = uiView.controller
        uiView.onResolveScrollView = nil
        uiView.controller = nil
        uiView.resolvedScrollView = nil
        if let oldScrollView {
            ctrl?.detach(ifMatching: oldScrollView)
        }
    }

    final class BridgeView: UIView {
        weak var controller: StageScrollAnchorController?
        var sessionKey: StageSessionKey = StageSessionKey(hostId: nil, agentId: nil)
        weak var resolvedScrollView: UIScrollView?
        var onResolveScrollView: (@MainActor (UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                tryResolveScrollView()
            }
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            if superview != nil {
                tryResolveScrollView()
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if window != nil && (resolvedScrollView == nil || resolvedScrollView?.window == nil) {
                tryResolveScrollView()
            }
        }

        func tryResolveScrollView() {
            var cursor: UIView? = superview
            while let current = cursor {
                if let sv = current as? UIScrollView {
                    resolvedScrollView = sv
                    onResolveScrollView?(sv)
                    return
                }
                cursor = current.superview
            }
        }
    }
}

struct StageScrollInsetsModifier: ViewModifier {
    let top: CGFloat
    let bottom: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .contentMargins(.top, top, for: .scrollIndicators)
                .contentMargins(.bottom, bottom, for: .scrollContent)
                .contentMargins(.bottom, bottom, for: .scrollIndicators)
        } else {
            content
        }
    }
}

struct StageScrollObserverModifier: ViewModifier {
    let controller: StageScrollAnchorController
    let onScrolledFromTopChanged: ((Bool) -> Void)?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, phase in
                    controller.markInteraction(
                        phase == .interacting || phase == .decelerating,
                        activelyDragging: phase == .interacting
                    )
                }
                .onScrollGeometryChange(for: Bool.self) { geo in
                    (geo.contentOffset.y + geo.contentInsets.top) > 4
                } action: { _, scrolled in
                    onScrolledFromTopChanged?(scrolled)
                }
        } else {
            content
        }
    }
}
