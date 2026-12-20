import Combine
import QuartzCore
import SwiftUI
import UIKit

private struct StageSessionKey: Hashable {
    let hostId: String?
    let agentId: String?

    var ownershipId: String {
        "\(hostId ?? "<nil>")::\(agentId ?? "<nil>")"
    }
}

/// Tracks the native viewport without publishing a SwiftUI update for each scroll sample.
@MainActor
final class StageScrollAnchorController: NSObject, ObservableObject {
    private static let nearBottomEnterThreshold: CGFloat = 44
    private static let nearBottomExitThreshold: CGFloat = 84
    private static let prependSettleTimeout: TimeInterval = 0.35
    private static let prependMinSettleWindow: TimeInterval = 0.08
    private static let prependQuietFramesRequired: Int = 4

    private struct ReadingAnchor {
        let rowId: String
        let intraRowOffset: CGFloat
        let initialRowY: CGFloat
    }

    /// Excluded from reading-anchor capture during history prepends (never anchor on sentinels or wave).
    private static let nonContentRowIds: Set<String> = [
        "bottom_anchor",
        "stage_activity_wave",
        "top_anchor",
    ]

    /// Pure structural sentinels excluded from valid rendered-tail checks (`stage_activity_wave` IS a valid rendered tail).
    private static let sentinelRowIds: Set<String> = [
        "bottom_anchor",
        "top_anchor",
    ]

    private struct ActiveBottomSeek {
        let materialiseTail: () -> Void
        let startUptime: TimeInterval
        var deadlineUptime: TimeInterval
        var animatedUntilUptime: TimeInterval = 0
        var quietFrameCount: Int = 0
        var lastMaterialiseUptime: TimeInterval = 0
        var lastContentHeight: CGFloat
    }

    private struct PendingBottomSeek {
        let animated: Bool
        let materialiseTail: () -> Void
    }

    private struct ActivePrependRestore {
        let anchors: [ReadingAnchor]
        var resolvedAnchor: ReadingAnchor?
        var previousRowY: CGFloat?
        var didAttemptMount: Bool = false
        var needsPrependLayout: Bool = true
        var survivingRows: (String) -> Bool
        var mountRow: (String) -> Void
        let startUptime: TimeInterval
        var deadlineUptime: TimeInterval
        var quietFrameCount: Int = 0
    }

    private final class RowReference {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private final class DisplayLinkProxy: NSObject {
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

    private final class PanGestureProxy: NSObject, @unchecked Sendable {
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
                        targetGesture.removeTarget(self, action: #selector(PanGestureProxy.handlePan(_:)))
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

    weak var scrollView: UIScrollView?
    private var activeOwnerToken: UInt64 = 0
    private var activeOwnerSessionId: String?
    private var attachedScrollViewSessionId: String?
    private var panGestureProxy: PanGestureProxy?
    private var contentOffsetObservation: NSKeyValueObservation?
    private var contentSizeObservation: NSKeyValueObservation?
    private var rowViews: [String: RowReference] = [:]
    private var lastObservedOffsetY: CGFloat = 0
    private var isRestoringAnchor = false
    private var activePrependRestore: ActivePrependRestore?
    private var activeBottomSeek: ActiveBottomSeek?
    private var pendingBottomSeek: PendingBottomSeek?
    private var prependDisplayLink: CADisplayLink?
    private var bottomFollowTask: Task<Void, Never>?
    private var bottomFollowRetryTask: Task<Void, Never>?
    private var bottomFollowGeneration: UInt64 = 0
    private var pendingBottomFollow: ((Bool, UInt64) -> Void)?
    private var animateBottomFollow = false
    private var lastOffsetChangeWasDownward = false
    private var lastBoundsHeight: CGFloat = 0
    private var isViewportCheckScheduled = false
    private var viewportCheckGeneration: UInt64 = 0
    private var prefetchCheckQueued = false
    private var deferredPrefetchPending = false
    private var deferredPrefetchWorkItem: DispatchWorkItem?
    private var lastOffsetSampleUptime: TimeInterval = 0
    private var smoothedSpeedPtsPerSec: Double = 0
    private var interactionActive = false
    /// Strictly true only while actively touching/dragging (`.interacting`), NOT during `.decelerating`.
    private var phaseActivelyDragging = false
    private var lastScrollInteractionTime: TimeInterval = 0
    private var suppressBottomFollowUntilUptime: TimeInterval = 0
    private var suppressBottomFollowIsExpansion = false
    private var userJumpToBottomUntilUptime: TimeInterval = 0
    private var lastReportedNearBottom: Bool = true
    private var lastReportedInteracting: Bool? = nil
    private var lastReportedPinnedReleased: Bool = false

    var isBottomFollowSuppressedForDisclosure: Bool {
        OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            suppressUntilUptime: suppressBottomFollowUntilUptime
        )
    }

    var isBottomSeekActive: Bool {
        activeBottomSeek != nil || pendingBottomSeek != nil
    }

    var hasPendingBottomFollow: Bool {
        bottomFollowTask != nil || bottomFollowRetryTask != nil
    }

    var shouldAutoRepinAtBottom: Bool {
        lastOffsetChangeWasDownward || isBottomSeekActive
    }

    var isUserJumpToBottomInFlight: Bool {
        isBottomSeekActive || OrbitStageDisclosureScrollLogic.shouldSuppressBottomFollow(
            nowUptime: ProcessInfo.processInfo.systemUptime,
            suppressUntilUptime: userJumpToBottomUntilUptime
        )
    }

    func markUserJumpToBottomInFlight(duration: TimeInterval = 0.34) {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, duration)
        if deadline > userJumpToBottomUntilUptime {
            userJumpToBottomUntilUptime = deadline
        }
        cancelBottomFollow()
    }

    var currentBottomFollowGeneration: UInt64 {
        bottomFollowGeneration
    }

    func scheduleBottomFollowRetry(
        generation: UInt64,
        delayNanoseconds: UInt64 = 120_000_000,
        action: @escaping @MainActor (UInt64) -> Void
    ) {
        bottomFollowRetryTask?.cancel()
        bottomFollowRetryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delayNanoseconds) } catch { return }
            guard let self, !Task.isCancelled, self.bottomFollowGeneration == generation else { return }
            self.bottomFollowRetryTask = nil
            action(generation)
        }
    }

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

    private func maxBottomOffsetY(in sv: UIScrollView) -> CGFloat {
        let minY = -sv.adjustedContentInset.top
        return max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
    }

    var isPullToRefreshActive: Bool = false

    var isUserScrollInteracting: Bool {
        if #available(iOS 18.0, *) { return interactionActive }
        return scrollView.map { $0.isDragging || $0.isDecelerating } ?? false
    }

    private var lastReportedScrolledFromTop: Bool = false

    /// Resting near the top after a load must not chain more requests.
    var needsFreshUpwardScrollToPrefetch = false
    var onNearBottomChanged: ((Bool, Bool) -> Void)?
    var canCheckPrefetch: (() -> Bool)?
    var onShouldCheckPrefetch: (() -> Void)?
    var onUserScrolledUp: (() -> Void)?
    var onContentHeightChanged: (() -> Void)?
    var onScrolledFromTopChanged: ((Bool) -> Void)?

    deinit {
        panGestureProxy?.detach()
        contentOffsetObservation?.invalidate()
        contentSizeObservation?.invalidate()
        prependDisplayLink?.invalidate()
        bottomFollowTask?.cancel()
        bottomFollowRetryTask?.cancel()
        deferredPrefetchWorkItem?.cancel()
    }

    func claimOwnership(forSessionId sessionId: String) -> UInt64 {
        activeOwnerToken = OrbitStageScrollOwnershipLogic.nextOwnerToken(current: activeOwnerToken)
        activeOwnerSessionId = sessionId
        resetForSessionSwitch()
        if OrbitStageScrollOwnershipLogic.shouldDetachMismatchedScrollView(
            hasAttachedScrollView: scrollView != nil,
            attachedSessionId: attachedScrollViewSessionId,
            incomingSessionId: sessionId
        ) {
            detach()
        }
        return activeOwnerToken
    }

    @discardableResult
    func releaseOwnershipAndClearCallbacks(ifOwnerToken token: UInt64) -> Bool {
        guard OrbitStageScrollOwnershipLogic.shouldReleaseOwnership(
            disappearingToken: token,
            activeToken: activeOwnerToken
        ) else {
            return false
        }
        detachAllAndClearCallbacks()
        return true
    }

    @discardableResult
    private func resumePendingBottomSeekIfReady(
        for scrollView: UIScrollView,
        sessionId: String
    ) -> Bool {
        guard self.scrollView === scrollView,
              OrbitStageScrollOwnershipLogic.shouldResumePendingBottomSeekOnAttach(
                  hasPendingBottomSeek: pendingBottomSeek != nil,
                  attachingSessionId: sessionId,
                  activeOwnerSessionId: activeOwnerSessionId
              ),
              let pending = pendingBottomSeek else {
            return false
        }
        pendingBottomSeek = nil
        startJumpToBottom(animated: pending.animated, materialiseTail: pending.materialiseTail)
        return true
    }

    func attach(to scrollView: UIScrollView, forSessionId sessionId: String) {
        if self.scrollView === scrollView {
            attachedScrollViewSessionId = sessionId
            resumePendingBottomSeekIfReady(for: scrollView, sessionId: sessionId)
            return
        }
        let preservedPendingSeek: PendingBottomSeek? =
            OrbitStageScrollOwnershipLogic.shouldResumePendingBottomSeekOnAttach(
                hasPendingBottomSeek: pendingBottomSeek != nil,
                attachingSessionId: sessionId,
                activeOwnerSessionId: activeOwnerSessionId
            ) ? pendingBottomSeek : nil
        detach()
        self.scrollView = scrollView
        self.attachedScrollViewSessionId = sessionId
        self.pendingBottomSeek = preservedPendingSeek
        lastObservedOffsetY = scrollView.contentOffset.y
        let panProxy = PanGestureProxy(owner: self, gesture: scrollView.panGestureRecognizer)
        scrollView.panGestureRecognizer.addTarget(panProxy, action: #selector(PanGestureProxy.handlePan(_:)))
        self.panGestureProxy = panProxy

        contentOffsetObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] sv, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleContentOffsetDidChange(sv) }
            } else {
                Task { @MainActor [weak self, weak sv] in
                    guard let sv else { return }
                    self?.handleContentOffsetDidChange(sv)
                }
            }
        }
        contentSizeObservation = scrollView.observe(\.contentSize, options: [.old, .new]) { [weak self] sv, change in
            guard change.oldValue?.height != change.newValue?.height else { return }
            let previousHeight = change.oldValue?.height
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleContentSizeDidChange(sv, previousHeight: previousHeight) }
            } else {
                Task { @MainActor [weak self, weak sv] in
                    guard let sv else { return }
                    self?.handleContentSizeDidChange(sv, previousHeight: previousHeight)
                }
            }
        }
        if !resumePendingBottomSeekIfReady(for: scrollView, sessionId: sessionId) {
            checkViewportAfterLayout()
        }
    }

    func detach(ifMatching target: UIScrollView? = nil) {
        if let target, scrollView !== target { return }
        panGestureProxy?.detach()
        panGestureProxy = nil
        contentOffsetObservation?.invalidate()
        contentOffsetObservation = nil
        contentSizeObservation?.invalidate()
        contentSizeObservation = nil
        viewportCheckGeneration &+= 1
        isViewportCheckScheduled = false
        prefetchCheckQueued = false
        cancelDeferredPrefetch()
        smoothedSpeedPtsPerSec = 0
        lastOffsetSampleUptime = 0
        interactionActive = false
        phaseActivelyDragging = false
        cancelPrependRestore()
        cancelBottomSeek()
        cancelBottomFollow()
        scrollView = nil
        attachedScrollViewSessionId = nil
        lastBoundsHeight = 0
        lastOffsetChangeWasDownward = false
        lastReportedScrolledFromTop = false
        lastReportedNearBottom = true
        lastReportedInteracting = nil
        lastReportedPinnedReleased = false
    }

    func detachAllAndClearCallbacks() {
        activeOwnerToken = 0
        activeOwnerSessionId = nil
        resetForSessionSwitch()
        detach()
        rowViews.removeAll()
        onNearBottomChanged = nil
        canCheckPrefetch = nil
        onShouldCheckPrefetch = nil
        onUserScrolledUp = nil
        onContentHeightChanged = nil
        onScrolledFromTopChanged = nil
    }

    func resetForSessionSwitch() {
        cancelBottomFollow()
        cancelBottomSeek()
        cancelPrependRestore()
        if let sv = scrollView {
            rowViews = rowViews.filter { _, ref in
                guard let view = ref.view else { return false }
                return view.isDescendant(of: sv)
            }
        } else {
            rowViews.removeAll()
        }
        needsFreshUpwardScrollToPrefetch = false
        prefetchCheckQueued = false
        cancelDeferredPrefetch()
        smoothedSpeedPtsPerSec = 0
        lastOffsetSampleUptime = 0
        interactionActive = false
        phaseActivelyDragging = false
        isPullToRefreshActive = false
        lastScrollInteractionTime = 0
        suppressBottomFollowUntilUptime = 0
        suppressBottomFollowIsExpansion = false
        userJumpToBottomUntilUptime = 0
        lastReportedNearBottom = true
        lastReportedInteracting = nil
        lastReportedPinnedReleased = false
        lastObservedOffsetY = scrollView?.contentOffset.y ?? 0
        if lastReportedScrolledFromTop {
            lastReportedScrolledFromTop = false
            onScrolledFromTopChanged?(false)
        }
    }

    func markPinnedToBottom() {
        suppressBottomFollowUntilUptime = 0
        suppressBottomFollowIsExpansion = false
        userJumpToBottomUntilUptime = 0
        lastReportedNearBottom = true
        lastReportedPinnedReleased = false
    }

    private func isIndicatorScrubbing(in sv: UIScrollView) -> Bool {
        let panState = sv.panGestureRecognizer.state
        let panActive = panState == .began || panState == .changed
        return OrbitScrollScrubLogic.isIndicatorScrubbing(
            isDragging: sv.isDragging,
            isTracking: sv.isTracking,
            isPhaseInteracting: phaseActivelyDragging,
            isPanGestureActive: panActive
        )
    }

    private func cancelDeferredPrefetch() {
        deferredPrefetchPending = false
        deferredPrefetchWorkItem?.cancel()
        deferredPrefetchWorkItem = nil
    }

    private func scheduleDeferredPrefetchFlush() {
        deferredPrefetchPending = true
        deferredPrefetchWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.flushDeferredPrefetchIfReady()
            }
        }
        deferredPrefetchWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + OrbitScrollScrubLogic.prefetchSettleDelaySeconds,
            execute: item
        )
    }

    private func flushDeferredPrefetchIfReady() {
        deferredPrefetchWorkItem = nil
        guard deferredPrefetchPending, let sv = scrollView else {
            deferredPrefetchPending = false
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastOffsetSampleUptime > OrbitScrollScrubLogic.prefetchSettleDelaySeconds {
            smoothedSpeedPtsPerSec = 0
        }
        let offsetFromTop = Double(sv.contentOffset.y + sv.adjustedContentInset.top)
        let scrubbing = isIndicatorScrubbing(in: sv)
        if offsetFromTop > Double(sv.bounds.height) {
            deferredPrefetchPending = false
            return
        }
        guard !needsFreshUpwardScrollToPrefetch,
              OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
                  offsetFromTop: offsetFromTop,
                  viewportHeight: Double(sv.bounds.height),
                  isPullToRefreshActive: isPullToRefreshActive || sv.refreshControl?.isRefreshing == true,
                  isIndicatorScrubbing: scrubbing,
                  speedPtsPerSec: smoothedSpeedPtsPerSec
              ) else {
            if scrubbing || sv.isDecelerating {
                scheduleDeferredPrefetchFlush()
            } else {
                deferredPrefetchPending = false
            }
            return
        }
        deferredPrefetchPending = false
        if canCheckPrefetch?() == true {
            onShouldCheckPrefetch?()
        }
    }

    /// Suppresses content-size auto-scroll-to-bottom briefly when the user manually toggles
    /// a disclosure region so the tapped header stays anchored and reveals top-to-bottom.
    func suppressBottomFollowForManualDisclosure(expanding: Bool, duration: TimeInterval? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let window = duration ?? (expanding ? 0.65 : 0.35)
        let deadline = now + max(0, window)
        if deadline > suppressBottomFollowUntilUptime {
            suppressBottomFollowUntilUptime = deadline
        }
        if expanding {
            suppressBottomFollowIsExpansion = true
        }
        cancelBottomFollow()
    }

    func rowMounted(_ id: String, view: UIView) {
        if rowViews[id]?.view === view { return }
        rowViews[id] = RowReference(view)
    }

    func rowUnmounted(_ id: String, view: UIView) {
        if rowViews[id]?.view === view { rowViews.removeValue(forKey: id) }
    }

    private func rowFrame(_ view: UIView, in scrollView: UIScrollView) -> CGRect? {
        guard view.isDescendant(of: scrollView), view.bounds.height > 0 else { return nil }
        return view.convert(view.bounds, to: scrollView)
    }

    /// Called by a committed head update before SwiftUI lays out the new rows.
    /// Preserves the initial reading anchor across back-to-back prepends (e.g. Turn-0 merge continuations)
    /// and compensates immediately via contentSize KVO + a ProMotion-synced `CADisplayLink` settle window.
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
            existing.needsPrependLayout = true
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
            needsPrependLayout: true,
            survivingRows: survivingRows,
            mountRow: mountRow,
            startUptime: now,
            deadlineUptime: now + Self.prependSettleTimeout,
            quietFrameCount: 0
        )
        ensureDisplayLink()
    }

    private func ensureDisplayLink() {
        guard prependDisplayLink == nil else { return }
        let proxy = DisplayLinkProxy(owner: self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleTick))
        proxy.displayLink = link
        link.add(to: .main, forMode: .common)
        prependDisplayLink = link
    }

    private func handleDisplayLinkTick() {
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

        stepPrependAnchorRestore(in: sv, fromContentSizeChange: false)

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

    private func stepPrependAnchorRestore(in sv: UIScrollView, fromContentSizeChange: Bool) {
        guard scrollView === sv, var state = activePrependRestore else { return }

        if fromContentSizeChange {
            state.needsPrependLayout = true
        }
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

        if !fromContentSizeChange && state.needsPrependLayout {
            sv.layoutIfNeeded()
            state.needsPrependLayout = false
        }

        // Never invoke programmatic `proxy.scrollTo` while the user's finger is actively dragging;
        // relative `contentOffset.y += deltaY` below still compensates smoothly mid-drag.
        if !sv.isDragging,
           rowViews[anchor.rowId]?.view.flatMap({ rowFrame($0, in: sv) }) == nil,
           !state.didAttemptMount,
           !fromContentSizeChange {
            state.didAttemptMount = true
            activePrependRestore = state
            isRestoringAnchor = true
            state.mountRow(anchor.rowId)
            sv.layoutIfNeeded()
            isRestoringAnchor = false
            state.needsPrependLayout = false
            guard scrollView === sv, activePrependRestore != nil else { return }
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
                if rowShifted {
                    state.needsPrependLayout = true
                }
            } else {
                state.quietFrameCount += 1
            }
        } else if !fromContentSizeChange {
            state.quietFrameCount += 1
        }

        if scrollView === sv, activePrependRestore != nil {
            activePrependRestore = state
        }
    }

    @discardableResult
    private func applyAnchorOffset(_ offset: CGFloat, in scrollView: UIScrollView) -> Bool {
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        let y = min(maxY, max(minY, offset))
        guard abs(y - scrollView.contentOffset.y) > 0.5 else { return false }
        isRestoringAnchor = true
        lastObservedOffsetY = y
        scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: y)
        isRestoringAnchor = false
        return true
    }

    func cancelPrependRestore() {
        activePrependRestore = nil
        if activeBottomSeek == nil {
            prependDisplayLink?.invalidate()
            prependDisplayLink = nil
        }
    }

    /// Coalesce sequence, row identity, and layout changes into one trailing follow.
    /// Updating the action while queued lets a continuous stream still follow periodically.
    func scheduleBottomFollow(animated: Bool, initial: Bool, action: @escaping (Bool, UInt64) -> Void) {
        bottomFollowRetryTask?.cancel()
        bottomFollowRetryTask = nil
        bottomFollowGeneration &+= 1
        let generation = bottomFollowGeneration
        pendingBottomFollow = action
        animateBottomFollow = animateBottomFollow || animated
        guard bottomFollowTask == nil else { return }
        let sinceInteraction = ProcessInfo.processInfo.systemUptime - lastScrollInteractionTime
        let delay = animated ? 0.064 : max(0.064, 0.25 - sinceInteraction)
        let delayNanoseconds: UInt64 = initial ? 16_000_000 : OrbitNumericSafety.clampedNanoseconds(fromSeconds: delay)
        bottomFollowTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delayNanoseconds) } catch { return }
            guard let self else { return }
            let action = self.pendingBottomFollow
            let animated = self.animateBottomFollow
            let activeGeneration = self.bottomFollowGeneration
            self.bottomFollowTask = nil
            self.pendingBottomFollow = nil
            self.animateBottomFollow = false
            action?(animated, activeGeneration)
        }
        _ = generation
    }

    func cancelBottomFollow() {
        bottomFollowGeneration &+= 1
        bottomFollowTask?.cancel()
        bottomFollowTask = nil
        bottomFollowRetryTask?.cancel()
        bottomFollowRetryTask = nil
        pendingBottomFollow = nil
        animateBottomFollow = false
    }

    func markInteraction(_ interacting: Bool, activelyDragging: Bool? = nil) {
        let wasInteracting = interactionActive
        let wasDragging = phaseActivelyDragging
        if interacting || interactionActive {
            lastScrollInteractionTime = ProcessInfo.processInfo.systemUptime
        }
        interactionActive = interacting
        phaseActivelyDragging = activelyDragging ?? interacting
        if (wasInteracting && !interacting) || (wasDragging && !phaseActivelyDragging) {
            if !interacting {
                smoothedSpeedPtsPerSec = 0
            }
            if deferredPrefetchPending {
                scheduleDeferredPrefetchFlush()
            }
            checkViewportAfterLayout()
        }
    }

    private func panStateChanged(_ recognizer: UIPanGestureRecognizer) {
        if deferredPrefetchPending,
           recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            scheduleDeferredPrefetchFlush()
        }
        checkViewportAfterLayout()
    }

    /// True when at least one real transcript row view is currently materialized inside the visible viewport bounds.
    var hasVisibleMountedRow: Bool {
        guard let sv = scrollView, sv.bounds.height > 0 else { return false }
        let top = sv.contentOffset.y + sv.adjustedContentInset.top
        let bottom = sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom
        for (rowId, ref) in rowViews {
            guard !Self.nonContentRowIds.contains(rowId),
                  let view = ref.view, let frame = rowFrame(view, in: sv) else { continue }
            if frame.maxY > top + 0.5 && frame.minY < bottom - 0.5 {
                return true
            }
        }
        return false
    }

    /// True when either a real transcript row OR the mounted `stage_activity_wave` tail view is visible
    /// inside the viewport bounds (keeps empty sentinels excluded while preventing false un-flushed loops
    /// when a tall keyboard/decision dock leaves the activity wave as the sole visible tail).
    var hasVisibleTailContent: Bool {
        guard let sv = scrollView, sv.bounds.height > 0 else { return false }
        let top = sv.contentOffset.y + sv.adjustedContentInset.top
        let bottom = sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom
        for (rowId, ref) in rowViews {
            guard !Self.sentinelRowIds.contains(rowId),
                  let view = ref.view, let frame = rowFrame(view, in: sv) else { continue }
            if frame.maxY > top + 0.5 && frame.minY < bottom - 0.5 {
                return true
            }
        }
        return false
    }

    /// True when the attached UIScrollView is already resting flush at its bottom extent
    /// (clamped for short conversations) AND has visible materialized tail content.
    var isAlreadyFlushAtBottom: Bool {
        guard let sv = scrollView else { return false }
        return OrbitStageDisclosureScrollLogic.isFlushAtBottom(
            contentHeight: Double(sv.contentSize.height),
            boundsHeight: Double(sv.bounds.height),
            topInset: Double(sv.adjustedContentInset.top),
            bottomInset: Double(sv.adjustedContentInset.bottom),
            offsetY: Double(sv.contentOffset.y),
            hasVisibleMountedRow: hasVisibleTailContent
        )
    }

    private func handleContentSizeDidChange(_ sv: UIScrollView, previousHeight: CGFloat?) {
        guard scrollView === sv else { return }
        if activePrependRestore != nil {
            if isPullToRefreshActive || sv.refreshControl?.isRefreshing == true {
                cancelPrependRestore()
            } else {
                stepPrependAnchorRestore(in: sv, fromContentSizeChange: true)
            }
            checkViewportAfterLayout()
            return
        }
        if var seek = activeBottomSeek {
            let targetY = maxBottomOffsetY(in: sv)
            seek.lastContentHeight = sv.contentSize.height
            seek.quietFrameCount = 0
            activeBottomSeek = seek
            applyAnchorOffset(targetY, in: sv)
            checkViewportAfterLayout()
            return
        }
        if !isBottomFollowSuppressedForDisclosure {
            onContentHeightChanged?()
        }
        checkViewportAfterLayout()
    }

    private func handleContentOffsetDidChange(_ sv: UIScrollView) {
        guard scrollView === sv, !isRestoringAnchor else { return }
        let currentY = sv.contentOffset.y
        let deltaY = currentY - lastObservedOffsetY
        let movedUp = deltaY < -0.5
        let movedDown = deltaY > 0.5
        lastObservedOffsetY = currentY

        if movedDown {
            lastOffsetChangeWasDownward = true
        } else if movedUp {
            lastOffsetChangeWasDownward = false
        }

        let now = ProcessInfo.processInfo.systemUptime
        if lastOffsetSampleUptime > 0 {
            smoothedSpeedPtsPerSec = OrbitScrollScrubLogic.smoothedSpeedPtsPerSec(
                deltaY: Double(deltaY),
                deltaTime: now - lastOffsetSampleUptime,
                previousSpeed: smoothedSpeedPtsPerSec
            )
        }
        lastOffsetSampleUptime = now

        let isIOS18OrNewer: Bool
        if #available(iOS 18.0, *) { isIOS18OrNewer = true } else { isIOS18OrNewer = false }
        let interacting = OrbitStageDisclosureScrollLogic.resolveInteractionState(
            isIOS18OrNewer: isIOS18OrNewer,
            uikitDragging: sv.isDragging,
            uikitTracking: sv.isTracking,
            uikitDecelerating: sv.isDecelerating,
            swiftUIPhaseInteracting: interactionActive
        )
        if !isIOS18OrNewer { markInteraction(interacting, activelyDragging: sv.isDragging || sv.isTracking) }
        if movedDown && deferredPrefetchPending {
            let offsetFromTop = currentY + sv.adjustedContentInset.top
            if offsetFromTop > sv.bounds.height {
                cancelDeferredPrefetch()
            }
        }
        if movedUp && interacting {
            cancelBottomSeek()
            cancelBottomFollow()
            if (sv.isDragging || sv.isTracking || interactionActive) && activePrependRestore == nil {
                needsFreshUpwardScrollToPrefetch = false
            }
        }
        checkViewportAfterLayout(upwardScroll: movedUp && interacting)
    }

    func checkViewportAfterLayout(upwardScroll: Bool = false) {
        prefetchCheckQueued = prefetchCheckQueued || upwardScroll
        guard !isViewportCheckScheduled else { return }
        isViewportCheckScheduled = true
        let generation = viewportCheckGeneration
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.viewportCheckGeneration == generation else { return }
                self.isViewportCheckScheduled = false
                let movedUp = self.prefetchCheckQueued
                self.prefetchCheckQueued = false
                guard let sv = self.scrollView else { return }
                let isIOS18OrNewer: Bool
                if #available(iOS 18.0, *) { isIOS18OrNewer = true } else { isIOS18OrNewer = false }
                let interacting = OrbitStageDisclosureScrollLogic.resolveInteractionState(
                    isIOS18OrNewer: isIOS18OrNewer,
                    uikitDragging: sv.isDragging,
                    uikitTracking: sv.isTracking,
                    uikitDecelerating: sv.isDecelerating,
                    swiftUIPhaseInteracting: self.interactionActive
                )
                if !isIOS18OrNewer, self.interactionActive != interacting {
                    self.markInteraction(interacting, activelyDragging: sv.isDragging || sv.isTracking)
                }
                let isSuppressed = self.isBottomFollowSuppressedForDisclosure
                if !isSuppressed {
                    self.suppressBottomFollowIsExpansion = false
                }
                // Detect viewport expansion (e.g., keyboard dismiss) so we don't accidentally re-pin.
                let boundsGrew = self.lastBoundsHeight > 0 && sv.bounds.height > self.lastBoundsHeight + 20
                self.lastBoundsHeight = sv.bounds.height
                if boundsGrew && !interacting && !self.isBottomSeekActive {
                    self.lastOffsetChangeWasDownward = false
                }
                let remaining = sv.contentSize.height + sv.adjustedContentInset.bottom - sv.contentOffset.y - sv.bounds.height
                let rawNearBottom = self.lastReportedNearBottom
                    ? remaining <= Self.nearBottomExitThreshold
                    : remaining <= Self.nearBottomEnterThreshold
                // Do not falsely flip `nearBottom = false` (which pops Jump-to-Bottom + veil over the bottom
                // status wave) when programmatic streaming content growth, pending retry, or bottom seek is active.
                let nearBottom = OrbitStageDisclosureScrollLogic.effectiveNearBottom(
                    rawNearBottom: rawNearBottom,
                    wasNearBottom: self.lastReportedNearBottom,
                    isBottomSeekActive: self.isBottomSeekActive,
                    hasPendingBottomFollow: self.hasPendingBottomFollow,
                    isInteracting: interacting,
                    movedUp: movedUp
                )
                let shouldReleasePin = movedUp || OrbitStageDisclosureScrollLogic.shouldReleaseBottomPin(
                    isSuppressedForExpansion: isSuppressed && self.suppressBottomFollowIsExpansion,
                    isNearBottom: nearBottom
                )
                if shouldReleasePin && !self.lastReportedPinnedReleased {
                    self.lastReportedPinnedReleased = true
                    self.onUserScrolledUp?()
                }
                let nearBottomChanged = nearBottom != self.lastReportedNearBottom
                let interactingChanged = interacting != self.lastReportedInteracting
                self.lastReportedNearBottom = nearBottom
                self.lastReportedInteracting = interacting
                if nearBottomChanged || interactingChanged {
                    if nearBottom && !interacting {
                        self.lastReportedPinnedReleased = false
                    }
                    self.onNearBottomChanged?(nearBottom, interacting)
                }
                if let onScrolledFromTopChanged = self.onScrolledFromTopChanged {
                    let scrolledFromTop = (sv.contentOffset.y + sv.adjustedContentInset.top) > 4
                    if scrolledFromTop != self.lastReportedScrolledFromTop {
                        self.lastReportedScrolledFromTop = scrolledFromTop
                        onScrolledFromTopChanged(scrolledFromTop)
                    }
                }
                let offsetFromTop = sv.contentOffset.y + sv.adjustedContentInset.top
                let isShortTimeline = sv.contentSize.height <= sv.bounds.height
                if movedUp,
                   !self.isPullToRefreshActive,
                   sv.refreshControl?.isRefreshing != true,
                   !self.needsFreshUpwardScrollToPrefetch,
                   (offsetFromTop >= -2 || (isShortTimeline && offsetFromTop >= -48)),
                   offsetFromTop <= sv.bounds.height,
                   self.canCheckPrefetch?() == true {
                    let scrubbing = self.isIndicatorScrubbing(in: sv)
                    if OrbitScrollScrubLogic.shouldDeferTopPrefetch(
                        speedPtsPerSec: self.smoothedSpeedPtsPerSec,
                        isIndicatorScrubbing: scrubbing
                    ) {
                        self.scheduleDeferredPrefetchFlush()
                    } else {
                        self.cancelDeferredPrefetch()
                        self.onShouldCheckPrefetch?()
                    }
                } else if self.deferredPrefetchPending {
                    if offsetFromTop > sv.bounds.height {
                        self.cancelDeferredPrefetch()
                    } else if OrbitScrollScrubLogic.shouldFlushDeferredTopPrefetch(
                        offsetFromTop: Double(offsetFromTop),
                        viewportHeight: Double(sv.bounds.height),
                        isPullToRefreshActive: self.isPullToRefreshActive || sv.refreshControl?.isRefreshing == true,
                        isIndicatorScrubbing: self.isIndicatorScrubbing(in: sv),
                        speedPtsPerSec: self.smoothedSpeedPtsPerSec
                    ) {
                        self.scheduleDeferredPrefetchFlush()
                    }
                }
            }
        }
    }
}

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

private struct StageRowPositionMarker: UIViewRepresentable, Equatable {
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

private struct StageScrollViewBridge: UIViewRepresentable, Equatable {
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

// MARK: - Stream Stage View (Row-Flattened, 1-Screen Auto-Prefetch, Feather Veil, H-09..H-21, H-61)

struct StreamStageView: View {
    @ObservedObject var store: OrbitIosStore
    @ObservedObject private var stageState: OrbitStageStreamState
    @StateObject private var expansionStore = StageRowExpansionStore()
    @StateObject private var scrollController = StageScrollAnchorController()
    @StateObject private var turnActions: StageTurnActions

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isBottomAnchorMounted: Bool = true
    @State private var wasPinnedToBottom: Bool = true
    @State private var isAutoPrefetchInFlight: Bool = false
    @State private var autoPrefetchTask: Task<Void, Never>? = nil
    @State private var autoPrefetchGeneration: UInt64 = 0
    @State private var topChromeHeight: CGFloat = 0
    @State private var bottomDockHeight: CGFloat = 0
    @State private var isComposerDockMounted = false
    @State private var composerHeight: CGFloat = 0
    @State private var isAutocompleteActive: Bool
    @State private var isPlanEditorPresented = false
    @State private var hostDisplayNames: [String: String] = [:]
    @State private var livePendingPermissionIds: Set<String> = []
    @State private var isProjectPickerPresented: Bool = false
    @State private var projectSearchQuery: String = ""
    @State private var cachedFilteredLaunchpadProjects: [FfiLaunchpadProject] = []
    @State private var cachedFindMatchingTurnKeys: [String] = []
    @State private var findScanLastQuery: String = ""
    @State private var findScanTurnOrder: [String] = []
    @State private var findScanMatchesSet: Set<String> = []
    @State private var activeFindMatchIdx: Int = 0
    @FocusState private var isFindFieldFocused: Bool
    @State private var pendingScrollTargetTurnKey: String? = nil
    @State private var rewindRequest: OrbitRewindRequest? = nil
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil

    private let topHeaderInset: CGFloat
    private let isBriefingRailDockedVisible: Bool
    private let onOpenBriefingRail: (() -> Void)?
    private let onScrolledFromTopChanged: ((Bool) -> Void)?

    init(
        store: OrbitIosStore,
        topHeaderInset: CGFloat = 0,
        isBriefingRailDockedVisible: Bool = false,
        onOpenBriefingRail: (() -> Void)? = nil,
        onScrolledFromTopChanged: ((Bool) -> Void)? = nil
    ) {
        self.store = store
        self.topHeaderInset = max(0, topHeaderInset)
        self.isBriefingRailDockedVisible = isBriefingRailDockedVisible
        self.onOpenBriefingRail = onOpenBriefingRail
        self.onScrolledFromTopChanged = onScrolledFromTopChanged
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self._isAutocompleteActive = State(initialValue: store.composerState.isAutocompleteActive)
        self._cachedFilteredLaunchpadProjects = State(initialValue: store.launchpadProjects)
        self._turnActions = StateObject(wrappedValue: StageTurnActions(store: store))
    }

    private var turns: [FfiStageTurn] {
        stageState.agentStage?.turns ?? []
    }

    private var isShowingTurnStream: Bool {
        !(store.isShowingGlobalOverview && !store.hosts.isEmpty)
            && (store.isCoreReady || store.hasDemoStageOverlay || store.isDemoChatMode)
            && (!store.hosts.isEmpty || store.hasDemoStageOverlay || store.isDemoChatMode)
            && !turns.isEmpty
    }

    private var effectiveTopInset: CGFloat {
        topHeaderInset + topChromeHeight
    }

    private var usesNativeScrollContentMargins: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private struct RowProjectionInput: Equatable {
        let running: Bool
        let activeTurnKey: String?
        let status: String?
        let hasBackgroundTasks: Bool
        let stepDisplayMode: OrbitStepDisplayMode
        let isPersonalAgentSession: Bool
    }

    private var rowProjectionInput: RowProjectionInput {
        let agent = store.activeAgent
        let running = agent?.isForegroundRunning == true && !turns.isEmpty
        let hasLiveBg = stageState.agentStage?.insights.backgroundTasks.contains(where: { $0.status == .running }) ?? false
        return RowProjectionInput(
            running: running,
            activeTurnKey: stageState.activeTurnKey,
            status: running ? agent?.statusLabel : nil,
            hasBackgroundTasks: running && hasLiveBg,
            stepDisplayMode: store.stepDisplayMode,
            isPersonalAgentSession: agent?.isPersonalRouter == true
        )
    }

    private func updateRowProjection(_ input: RowProjectionInput) {
        stageState.updateCachedFlattenedRows(
            isLatestTurnActive: input.running,
            activeTurnKey: input.activeTurnKey,
            agentStatusLabel: input.status,
            hasLiveBackgroundTasks: input.hasBackgroundTasks,
            stepDisplayMode: input.stepDisplayMode,
            isPersonalAgentSession: input.isPersonalAgentSession
        )
    }

    private var sessionKey: StageSessionKey {
        StageSessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
    }

    private var delegatedPromptContext: StageDelegatedPromptContext {
        let agent = store.activeAgent ?? stageState.agentStage?.agent
        guard let rawParentId = agent?.parentAgentId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawParentId.isEmpty else {
            return .none
        }
        let rawParentHost = agent?.parentHostId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parentHostId = (rawParentHost?.isEmpty == false) ? rawParentHost : store.selectedHostId
        let parentTitle = turnActions.resolveDirectiveSourceTitle(
            hostId: parentHostId,
            agentId: rawParentId,
            explicitTitle: nil
        )
        return StageDelegatedPromptContext(
            isProviderSubagent: false,
            parentHostId: parentHostId,
            parentAgentId: rawParentId,
            parentTitle: parentTitle
        )
    }

    private var trailingDockClearance: CGFloat {
        guard showFloatingComposerDock && isComposerDockMounted else { return 0 }
        // Reserve 56pt above the composer dock so both the compact bottom feather veil (28-44pt)
        // and the 48pt Jump-to-Bottom FAB never obscure StageActivityWaveView or the final row.
        return OrbitDockLayoutLogic.computeTrailingDockClearance(dockHeight: bottomDockHeight, veilHeight: 56)
    }

    private var showFloatingComposerDock: Bool {
        !store.isShowingGlobalOverview
            && !store.isShowingPersonalAgentSetup
            && (!store.hosts.isEmpty || store.hasDemoStageOverlay || store.isDemoChatMode)
    }

    /// Keyboard avoidance guard (H-61): when a foreground sheet, full-screen cover (Settings /
    /// Automations / Camera / Gallery), inspector, or popover owns the keyboard, insulate
    /// background Stage from spurious scroll jumps or keyboard resize.
    private var isForegroundModalActive: Bool {
        foregroundModalCheck()()
    }

    private func foregroundModalCheck() -> () -> Bool {
        { [store, rewindRequest = _rewindRequest, imageGalleryPresentation = _imageGalleryPresentation,
           isPlanEditorPresented = _isPlanEditorPresented, isProjectPickerPresented = _isProjectPickerPresented] in
            store.isShellModalPresented
                || store.activeSheet != nil
                || store.pendingSheetDestination != nil
                || store.subagentInspectorTarget != nil
                || store.isModelPickerPresented
                || store.renameTarget != nil
                || store.isComposerModalPresented
                || store.presentedNativeMedia != nil
                || store.presentedDirectImageGallery != nil
                || rewindRequest.wrappedValue != nil
                || imageGalleryPresentation.wrappedValue != nil
                || isPlanEditorPresented.wrappedValue
                || isProjectPickerPresented.wrappedValue
        }
    }

    /// Canvas-matching feather veil (H-19), aligned dynamically with `palette.canvas`
    /// across Light (`#FCFCFE`), Graphite Dark (`#17181E`), and Pure OLED (`#000000`).
    private var featherVeilBaseColor: Color {
        palette.canvas
    }

    private static func turnMatchesFindQuery(_ turn: FfiStageTurn, query: String) -> Bool {
        if case let .userPrompt(_, _, text, displayText, slashDirective, _, _, _, _)? = turn.userPrompt {
            let promptText = OrbitAgentLogic.resolvedUserPromptText(
                displayText: displayText,
                slashDirective: slashDirective,
                rawText: text
            )
            if promptText.range(of: query, options: .caseInsensitive) != nil {
                return true
            }
        }
        if case let .assistantMessage(_, _, text, _, _, _)? = (turn.terminalReply ?? turn.lastAssistantReply) {
            if text.range(of: query, options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    private func resetCachedFindScanState() {
        if !cachedFindMatchingTurnKeys.isEmpty { cachedFindMatchingTurnKeys = [] }
        if !findScanLastQuery.isEmpty { findScanLastQuery = "" }
        if !findScanTurnOrder.isEmpty { findScanTurnOrder = [] }
        if !findScanMatchesSet.isEmpty { findScanMatchesSet = [] }
        activeFindMatchIdx = 0
    }

    private func recomputeFindMatchingTurnKeys(incrementalOnly: Bool = false) {
        guard store.isStageFindBarVisible else {
            resetCachedFindScanState()
            return
        }
        let q = store.stageFindQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            resetCachedFindScanState()
            return
        }
        let normalizedQuery = q.lowercased()
        let currentTurns = turns
        guard !currentTurns.isEmpty else {
            findScanLastQuery = normalizedQuery
            findScanTurnOrder = []
            findScanMatchesSet = []
            if !cachedFindMatchingTurnKeys.isEmpty { cachedFindMatchingTurnKeys = [] }
            activeFindMatchIdx = 0
            return
        }

        if incrementalOnly,
           normalizedQuery == findScanLastQuery,
           !findScanTurnOrder.isEmpty {
            let oldCount = findScanTurnOrder.count
            // Fast path 1: 32ms tail streaming tick — historical prefix is unchanged, so only re-scan
            // the active turn, trailing turn, and any newly appended tail turns.
            if currentTurns.count >= oldCount,
               currentTurns.first?.key == findScanTurnOrder.first {
                var dirtyIndices = IndexSet()
                for idx in max(0, oldCount - 1)..<currentTurns.count {
                    dirtyIndices.insert(idx)
                }
                if let activeKey = stageState.activeTurnKey,
                   !activeKey.isEmpty,
                   let activeIdx = currentTurns.lastIndex(where: { $0.key == activeKey }) {
                    dirtyIndices.insert(activeIdx)
                }
                var updatedSet = findScanMatchesSet
                var setMutated = currentTurns.count != oldCount
                for idx in dirtyIndices {
                    let turn = currentTurns[idx]
                    let matches = Self.turnMatchesFindQuery(turn, query: q)
                    if matches {
                        if updatedSet.insert(turn.key).inserted { setMutated = true }
                    } else if updatedSet.remove(turn.key) != nil {
                        setMutated = true
                    }
                }
                if currentTurns.count > oldCount {
                    for idx in oldCount..<currentTurns.count {
                        findScanTurnOrder.append(currentTurns[idx].key)
                    }
                } else if let lastIdx = currentTurns.indices.last,
                          findScanTurnOrder[lastIdx] != currentTurns[lastIdx].key {
                    updatedSet.remove(findScanTurnOrder[lastIdx])
                    findScanTurnOrder[lastIdx] = currentTurns[lastIdx].key
                    setMutated = true
                }
                if setMutated {
                    findScanMatchesSet = updatedSet
                    let next = currentTurns.compactMap { updatedSet.contains($0.key) ? $0.key : nil }
                    if cachedFindMatchingTurnKeys != next {
                        cachedFindMatchingTurnKeys = next
                    }
                    if next.isEmpty {
                        activeFindMatchIdx = 0
                    } else if activeFindMatchIdx >= next.count {
                        activeFindMatchIdx = next.count - 1
                    }
                }
                return
            }

            // Fast path 2: upward history prepend while Find is open — only scan prepended head turns.
            if currentTurns.count > oldCount,
               let alignedOldHead = currentTurns.firstIndex(where: { $0.key == findScanTurnOrder[0] }),
               alignedOldHead > 0,
               alignedOldHead + oldCount == currentTurns.count {
                var updatedSet = findScanMatchesSet
                for idx in 0...alignedOldHead {
                    let turn = currentTurns[idx]
                    if Self.turnMatchesFindQuery(turn, query: q) {
                        updatedSet.insert(turn.key)
                    } else {
                        updatedSet.remove(turn.key)
                    }
                }
                findScanTurnOrder = currentTurns.map(\.key)
                findScanMatchesSet = updatedSet
                let next = currentTurns.compactMap { updatedSet.contains($0.key) ? $0.key : nil }
                if cachedFindMatchingTurnKeys != next {
                    cachedFindMatchingTurnKeys = next
                }
                if next.isEmpty {
                    activeFindMatchIdx = 0
                } else if activeFindMatchIdx >= next.count {
                    activeFindMatchIdx = next.count - 1
                }
                return
            }
        }

        // Full scan when opening Find, editing the query, switching sessions, or full stage resets.
        var matchedSet = Set<String>()
        var next: [String] = []
        for turn in currentTurns where Self.turnMatchesFindQuery(turn, query: q) {
            matchedSet.insert(turn.key)
            next.append(turn.key)
        }
        findScanLastQuery = normalizedQuery
        findScanTurnOrder = currentTurns.map(\.key)
        findScanMatchesSet = matchedSet
        if cachedFindMatchingTurnKeys != next {
            cachedFindMatchingTurnKeys = next
        }
        if next.isEmpty {
            activeFindMatchIdx = 0
        } else if activeFindMatchIdx >= next.count {
            activeFindMatchIdx = next.count - 1
        }
    }

    private var hasTopPinnedChromeContainer: Bool {
        (!store.hosts.isEmpty && !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup)
            || store.isStageFindBarVisible
    }

    private var stageCanvasStack: some View {
        ZStack(alignment: .top) {
            GeometryReader { stageGeo in
                stageViewportBody(stageHeight: stageGeo.size.height)
            }

            if hasTopPinnedChromeContainer {
                stageTopPinnedChromeOverlay
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas.ignoresSafeArea())
        .ignoresSafeArea(isForegroundModalActive ? SafeAreaRegions.keyboard : SafeAreaRegions(), edges: .bottom)
    }

    @ViewBuilder
    private func stageViewportBody(stageHeight: CGFloat) -> some View {
        let bottomClearance = trailingDockClearance
        let isDockVisible = showFloatingComposerDock && isComposerDockMounted
        let viewportLayout = store.resolvedViewportLayout
        let isTabletop = viewportLayout.layoutClass == .duoTabletop
        let isLowerHalfDocked = isTabletop && viewportLayout.tabletopComposerPlacement == .lowerHalfDocked
        let isLiftedAboveCrease = isTabletop && viewportLayout.tabletopComposerPlacement == .liftedAboveCrease

        let tabletopUpperHeight: CGFloat = isLowerHalfDocked
            ? min(
                stageHeight,
                CGFloat(viewportLayout.tabletopUpperPaneHeight ?? Double(stageHeight * 0.5))
            )
            : stageHeight
        let tabletopHingeHeight: CGFloat = isLowerHalfDocked ? CGFloat(viewportLayout.horizontalHingeHeight) : 0
        let tabletopLowerDeckHeight: CGFloat = isLowerHalfDocked
            ? max(0, stageHeight - tabletopUpperHeight)
            : 0
        let tabletopLiftClearance: CGFloat = {
            guard isLiftedAboveCrease,
                  let effectiveUpper = viewportLayout.tabletopEffectiveUpperPaneHeight else {
                return 0
            }
            return max(0, stageHeight - CGFloat(effectiveUpper))
        }()
        let stageBottomExternalPadding: CGFloat = isLowerHalfDocked ? tabletopLowerDeckHeight : 0
        let stageScrollBottomInset: CGFloat = isLowerHalfDocked
            ? 12
            : (bottomClearance + tabletopLiftClearance)

        ZStack(alignment: .bottom) {
            stageContent(
                topInset: effectiveTopInset,
                bottomInset: stageScrollBottomInset,
                isTabletopLowerHalfDocked: isLowerHalfDocked
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, stageBottomExternalPadding)

            if isDockVisible {
                stageFloatingDockView(
                    stageHeight: stageHeight,
                    isLowerHalfDocked: isLowerHalfDocked,
                    tabletopHingeHeight: tabletopHingeHeight,
                    tabletopLowerDeckHeight: tabletopLowerDeckHeight,
                    tabletopLiftClearance: tabletopLiftClearance
                )
            }
        }
    }

    private func stageFloatingDockView(
        stageHeight: CGFloat,
        isLowerHalfDocked: Bool,
        tabletopHingeHeight: CGFloat,
        tabletopLowerDeckHeight: CGFloat,
        tabletopLiftClearance: CGFloat
    ) -> some View {
        let availableStageHeight = isLowerHalfDocked
            ? max(120, tabletopLowerDeckHeight - tabletopHingeHeight)
            : max(0, stageHeight - effectiveTopInset - tabletopLiftClearance)
        let budgets = OrbitDockLayoutLogic.allocateDockBudgets(
            viewportHeight: availableStageHeight,
            composerHeight: composerHeight,
            veilHeight: isLowerHalfDocked ? 0 : 36,
            hasDecisions: StickyDecisionDock.hasContent(store: store),
            hasPlanShelf: SessionPlanShelfView.hasContent(store: store),
            isAutocompleteActive: isAutocompleteActive
        )

        return VStack(spacing: 0) {
            if isLowerHalfDocked {
                // Clear the physical horizontal crease on half-folded iPhone Duo.
                ZStack {
                    featherVeilBaseColor
                    OrbitHairline()
                }
                .frame(height: max(1, tabletopHingeHeight))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else if !isShowingTurnStream {
                // For active turn streams, `StageTurnStreamView` paints the 36pt feather veil
                // directly beneath its Jump-to-Bottom FAB so scrolled rows dissolve smoothly
                // while the glass FAB remains crisp above the veil.
                LinearGradient(
                    colors: [featherVeilBaseColor.opacity(0.0), featherVeilBaseColor],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 36)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }

            VStack(spacing: 0) {
                StickyDecisionDock(
                    store: store,
                    availableHeight: budgets.decisionBudget,
                    isPlanEditorPresented: $isPlanEditorPresented
                )
                .id(sessionKey)
                SessionPlanShelfView(
                    store: store,
                    viewportCap: budgets.planShelfBudget
                )
                .id(sessionKey)
                if isLowerHalfDocked {
                    Spacer(minLength: 0)
                }
                OmniComposerView(
                    store: store,
                    autocompleteHeightLimit: budgets.autocompleteBudget >= OrbitSpacing.hitTarget ? budgets.autocompleteBudget : 0
                )
                .onPreferenceChange(StageComposerHeightKey.self) { height in
                    let nextHeight = showFloatingComposerDock ? height : 0
                    if abs(composerHeight - nextHeight) > 0.5 {
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { composerHeight = nextHeight }
                    }
                }
            }
            .frame(
                maxHeight: isLowerHalfDocked ? max(0, tabletopLowerDeckHeight - tabletopHingeHeight) : nil,
                alignment: .bottom
            )
            .background(
                GeometryReader { dockGeo in
                    Color.clear
                        .onAppear {
                            let nextHeight = showFloatingComposerDock ? dockGeo.size.height : 0
                            if abs(bottomDockHeight - nextHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { bottomDockHeight = nextHeight }
                            }
                        }
                        .onChange(of: dockGeo.size.height) { _, newHeight in
                            let nextHeight = showFloatingComposerDock ? newHeight : 0
                            if abs(bottomDockHeight - nextHeight) > 0.5 {
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) { bottomDockHeight = nextHeight }
                            }
                        }
                }
            )
            .background(featherVeilBaseColor.ignoresSafeArea(edges: .bottom))
        }
        .padding(.bottom, tabletopLiftClearance)
    }

    private var stageTopPinnedChromeOverlay: some View {
        VStack(spacing: 0) {
            if !store.hosts.isEmpty && !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup {
                if store.isActiveAgentPersonalAgent {
                    personalAgentAwayBanner
                } else {
                    WorkspacePeerStripView(store: store)
                }
            }

            if store.isStageFindBarVisible && isShowingTurnStream {
                findInChatBar
            }
        }
        .background(palette.canvas)
        .background(
            GeometryReader { chromeGeo in
                Color.clear
                    .onAppear {
                        let clamped = hasTopPinnedChromeContainer ? max(0, chromeGeo.size.height) : 0
                        if abs(topChromeHeight - clamped) > 0.5 {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { topChromeHeight = clamped }
                        }
                    }
                    .onChange(of: chromeGeo.size.height) { _, newHeight in
                        let clamped = hasTopPinnedChromeContainer ? max(0, newHeight) : 0
                        if abs(topChromeHeight - clamped) > 0.5 {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) { topChromeHeight = clamped }
                        }
                    }
            }
        )
        .overlay(alignment: .bottom) {
            if topChromeHeight > 0.5 {
                LinearGradient(
                    colors: [palette.canvas.opacity(0.95), palette.canvas.opacity(0.0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 18)
                .offset(y: 18)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .padding(.top, topHeaderInset)
    }

    private func handleStageDisappear() {
        turnActions.onOpenDirectImage = nil
        cancelOlderPrefetch()
        scrollController.detachAllAndClearCallbacks()
        topChromeHeight = 0
        bottomDockHeight = 0
        composerHeight = 0
        dockMetrics?.reset()
    }

    private var stageWithCoreObservers: some View {
        stageCanvasStack
        .task(id: showFloatingComposerDock) {
            guard showFloatingComposerDock, !isComposerDockMounted else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            isComposerDockMounted = true
        }
        .onAppear {
            turnActions.onOpenDirectImage = { hostId, cwd, path in
                imageGalleryPresentation = PromptImageGalleryPresentation(
                    items: [
                        OrbitPromptImageGalleryItem(
                            index: 0,
                            path: path,
                            label: OrbitFormatters.shortPath(path),
                            hostId: hostId,
                            cwd: cwd
                        )
                    ],
                    initialIndex: 0
                )
            }
            updateRowProjection(rowProjectionInput)
            updateHostDisplayNames(store.hosts)
            updateLivePermissionIds(store.cachedGlobalPendingDecisions)
            recomputeFilteredLaunchpadProjects()
            recomputeFindMatchingTurnKeys()
            publishDockHeight()
        }
        .onChange(of: rowProjectionInput) { _, nextInput in
            updateRowProjection(nextInput)
        }
        .onReceive(store.composerState.$isAutocompleteActive.removeDuplicates()) { active in
            if isAutocompleteActive != active { isAutocompleteActive = active }
        }
        .onChange(of: store.hosts) { _, nextHosts in
            updateHostDisplayNames(nextHosts)
        }
        .onChange(of: store.cachedGlobalPendingDecisions) { _, nextDecisions in
            updateLivePermissionIds(nextDecisions)
        }
        .onChange(of: projectSearchQuery) {
            recomputeFilteredLaunchpadProjects()
        }
        .onChange(of: store.launchpadProjects) { _, projects in
            if projects.count <= 8 && isProjectPickerPresented {
                isProjectPickerPresented = false
            }
            recomputeFilteredLaunchpadProjects()
        }
        .onChange(of: store.isStageFindBarVisible) { _, visible in
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
            isFindFieldFocused = visible
        }
        .onChange(of: store.stageFindQuery) { _, query in
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let firstMatch = cachedFindMatchingTurnKeys.first {
                pendingScrollTargetTurnKey = firstMatch
            }
        }
    }

    private var stageWithNavigationObservers: some View {
        stageWithCoreObservers
        .onChange(of: sessionKey) {
            cancelOlderPrefetch()
            expansionStore.reset()
            rewindRequest = nil
            imageGalleryPresentation = nil
            store.presentedNativeMedia = nil
            store.presentedDirectImageGallery = nil
            if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
            if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
            isFindFieldFocused = false
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
        }
        .onChange(of: stageState.agentStage?.revision) {
            if store.isStageFindBarVisible {
                recomputeFindMatchingTurnKeys(incrementalOnly: true)
            }
        }
        .onChange(of: stageState.prependCommitVersion) {
            if store.isStageFindBarVisible {
                recomputeFindMatchingTurnKeys(incrementalOnly: true)
            }
        }
        .onChange(of: hasTopPinnedChromeContainer) { _, visible in
            if !visible && topChromeHeight != 0 {
                topChromeHeight = 0
            }
            publishTopChromeHeight()
        }
        .onChange(of: topChromeHeight) {
            publishTopChromeHeight()
        }
        .onChange(of: store.selectedAgentId) {
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: store.selectedHostId) {
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: store.isShowingGlobalOverview) { _, showing in
            if showing {
                if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
                isFindFieldFocused = false
            }
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: store.isDraftNewSession) { _, draft in
            if draft {
                if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
                isFindFieldFocused = false
            }
            onScrolledFromTopChanged?(false)
        }
    }

    var body: some View {
        stageWithNavigationObservers
        .onChange(of: store.isShowingPersonalAgentSetup) { _, showing in
            if showing {
                if store.isStageFindBarVisible { store.isStageFindBarVisible = false }
                if !store.stageFindQuery.isEmpty { store.stageFindQuery = "" }
                isFindFieldFocused = false
            }
        }
        .onChange(of: turns.isEmpty) { _, isEmpty in
            if isEmpty {
                onScrolledFromTopChanged?(false)
            }
        }
        .onDisappear(perform: handleStageDisappear)
        .onChange(of: bottomDockHeight) { publishDockHeight() }
        .onChange(of: showFloatingComposerDock) { _, visible in
            if !visible {
                bottomDockHeight = 0
                composerHeight = 0
            }
            publishDockHeight()
        }
        .onChange(of: store.jumpToTurnKey) { _, turnKey in
            guard let turnKey else { return }
            store.jumpToTurnKey = nil
            pendingScrollTargetTurnKey = turnKey
        }
        .modifier(OrbitRewindConfirmationModifier(
            request: $rewindRequest,
            actions: turnActions
        ))
        .fullScreenCover(item: $imageGalleryPresentation) { presentation in
            PromptImageGalleryView(
                presentation: presentation,
                reader: { hostId, cwd, path in
                    await turnActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                },
                onOpenFile: { path in
                    imageGalleryPresentation = nil
                    turnActions.openWorkspaceFiles(initialPath: path, line: nil, forceFileViewer: true)
                },
                onDismiss: {
                    imageGalleryPresentation = nil
                }
            )
            .environment(\.orbitPalette, palette)
        }
        .background(
            Color.clear
                .fullScreenCover(item: $store.presentedDirectImageGallery) { presentation in
                    PromptImageGalleryView(
                        presentation: presentation,
                        reader: { hostId, cwd, path in
                            await turnActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                        },
                        onOpenFile: { path in
                            store.presentedDirectImageGallery = nil
                            turnActions.openWorkspaceFiles(initialPath: path, line: nil, forceFileViewer: true)
                        },
                        onDismiss: {
                            store.presentedDirectImageGallery = nil
                        }
                    )
                    .environment(\.orbitPalette, palette)
                }
                .background(
                    Color.clear
                        .fullScreenCover(item: $store.presentedNativeMedia) { presentation in
                            OrbitNativeMediaPlayerSheet(presentation: presentation) {
                                store.presentedNativeMedia = nil
                            }
                            .environment(\.orbitPalette, palette)
                        }
                )
        )
    }

    private var findInChatBar: some View {
        let matches = cachedFindMatchingTurnKeys
        let currentIndex = matches.isEmpty ? 0 : min(activeFindMatchIdx + 1, matches.count)
        return HStack(spacing: OrbitSpacing.xs) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
                TextField(OrbitL10n.tr("Find in conversation…"), text: $store.stageFindQuery)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($isFindFieldFocused)
                    .submitLabel(.search)
                    .onSubmit {
                        guard !matches.isEmpty else { return }
                        OrbitHaptics.trigger(.selection)
                        activeFindMatchIdx = (activeFindMatchIdx + 1) % matches.count
                        pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
                    }
                if !store.stageFindQuery.isEmpty {
                    Text(matches.isEmpty ? "0" : "\(currentIndex)/\(matches.count)")
                        .font(OrbitTypography.meta(.medium))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                        .accessibilityLabel(
                            matches.isEmpty
                                ? OrbitL10n.tr("No matches")
                                : OrbitL10n.fmt("Match %d of %d", currentIndex, matches.count)
                        )
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 36)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                guard !matches.isEmpty else { return }
                OrbitHaptics.trigger(.selection)
                activeFindMatchIdx = (activeFindMatchIdx - 1 + matches.count) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.up")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(matches.isEmpty ? palette.fgFaint : palette.fgPrimary)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .accessibilityLabel(OrbitL10n.tr("Previous match"))

            Button {
                guard !matches.isEmpty else { return }
                OrbitHaptics.trigger(.selection)
                activeFindMatchIdx = (activeFindMatchIdx + 1) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.down")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(matches.isEmpty ? palette.fgFaint : palette.fgPrimary)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)
            .accessibilityLabel(OrbitL10n.tr("Next match"))

            Button {
                OrbitHaptics.trigger(.selection)
                store.isStageFindBarVisible = false
                store.stageFindQuery = ""
            } label: {
                Image(systemName: "xmark")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.tr("Close find bar"))
        }
        .padding(.leading, OrbitSpacing.lg)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .background(palette.elevated)
        .overlay(alignment: .bottom) { OrbitHairline() }
    }

    private func activeEmptyOrHydratingState(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        GeometryReader { viewport in
            let centeredHeight = max(0, viewport.size.height - topInset - bottomInset)

            ScrollView {
                VStack(spacing: OrbitSpacing.md) {
                    Spacer(minLength: 24)
                    if stageState.isStageHydrating {
                        OrbitSpinnerRingView(color: palette.primary, size: 22)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Loading conversation…"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    } else if let err = stageState.activeStageLoadError, !err.isEmpty {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.warning)
                            .accessibilityHidden(true)
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            if let hid = store.selectedHostId, let aid = store.selectedAgentId {
                                store.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 8)
                                .background(palette.subtleFill, in: Capsule())
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if store.isActiveAgentPersonalAgent {
                        Image(systemName: "sparkles")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Ask your Personal Agent to coordinate hosts, sessions, or tasks"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                    } else {
                        let isOnline = store.activeHost.map { OrbitFormatters.isHostOnline($0.connectionState) } ?? true
                        Image(systemName: isOnline ? "text.bubble" : "wifi.slash")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(
                            isOnline
                                ? OrbitL10n.tr("Ready — send a message to continue")
                                : OrbitL10n.tr("Host offline — reconnect to continue")
                        )
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, OrbitSpacing.xl)
                    }
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity, minHeight: centeredHeight)
                .padding(.top, topInset)
                .padding(.bottom, usesNativeScrollContentMargins ? 0 : bottomInset)
            }
            .modifier(StageScrollInsetsModifier(top: topInset, bottom: bottomInset))
            .orbitSoftScrollEdgeEffect()
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func updateHostDisplayNames(_ hosts: [FfiHostCard]) {
        hostDisplayNames = Dictionary(
            hosts.map { ($0.hostId, OrbitFormatters.compactHostLabel(for: $0, in: hosts)) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func updateLivePermissionIds(_ decisions: [OrbitGlobalPendingDecision]) {
        livePendingPermissionIds = Set(decisions.lazy.filter { !$0.isQuestion }.map(\.id))
    }

    private func publishDockHeight() {
        let height = showFloatingComposerDock ? bottomDockHeight : 0
        dockMetrics?.updateBottomDockHeight(height)
    }

    private func publishTopChromeHeight() {
        let height = hasTopPinnedChromeContainer ? topChromeHeight : 0
        dockMetrics?.updateTopChromeHeight(height)
    }

    // MARK: - Row-Flattened Turn Stream

    private func cancelOlderPrefetch() {
        autoPrefetchTask?.cancel()
        autoPrefetchTask = nil
        autoPrefetchGeneration &+= 1
        if isAutoPrefetchInFlight {
            stageState.cancelOlderTurnsLoading()
        }
        isAutoPrefetchInFlight = false
    }

    private func triggerOlderPrefetch(userInitiated: Bool) {
        let canProceed = stageState.effectiveHasOlderHistory
            && !stageState.isLoadingOlderTurns
            && !isAutoPrefetchInFlight
            && (userInitiated || (!scrollController.needsFreshUpwardScrollToPrefetch && !store.keepStageScrolledToTop))
        guard canProceed else { return }

        autoPrefetchTask?.cancel()
        autoPrefetchGeneration &+= 1
        let myGen = autoPrefetchGeneration
        let capturedSession = StageSessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
        isAutoPrefetchInFlight = true
        wasPinnedToBottom = false
        isBottomAnchorMounted = false

        let hoistedLoadGeneration = stageState.beginLoadingOlderTurns()

        autoPrefetchTask = Task { @MainActor [weak scrollController, store, stageState,
                                               autoPrefetchTask = $autoPrefetchTask,
                                               autoPrefetchGeneration = $autoPrefetchGeneration,
                                               isAutoPrefetchInFlight = $isAutoPrefetchInFlight] in
            defer {
                if !stageState.isOlderTurnsLoadingHandedOffToFallback(generation: hoistedLoadGeneration) {
                    stageState.endLoadingOlderTurns(generation: hoistedLoadGeneration)
                }
                if myGen == autoPrefetchGeneration.wrappedValue {
                    isAutoPrefetchInFlight.wrappedValue = false
                    autoPrefetchTask.wrappedValue = nil
                }
            }
            let maxTurnZeroMergeContinuations = 3
            var continuationCount = 0

            while true {
                guard myGen == autoPrefetchGeneration.wrappedValue,
                      !Task.isCancelled,
                      store.selectedHostId == capturedSession.hostId,
                      store.selectedAgentId == capturedSession.agentId else {
                    break
                }
                let result = await store.loadOlderStagePrependParity(
                    localPageSize: 20,
                    remoteEventStep: 200,
                    managedLoadingGeneration: hoistedLoadGeneration
                )
                guard myGen == autoPrefetchGeneration.wrappedValue,
                      !Task.isCancelled,
                      store.selectedHostId == capturedSession.hostId,
                      store.selectedAgentId == capturedSession.agentId else {
                    break
                }

                // If the fetched page merged completely into Turn 0 without prepending visible rows
                // and `hasOlderHistory` / `outlineProvesOlder` proves more history exists, auto-continue
                // smoothly without forcing another scroll gesture (H-10).
                if result.mergedIntoFirstTurnOnly
                    && (result.hasOlderHistory || stageState.outlineProvesOlder)
                    && continuationCount < maxTurnZeroMergeContinuations {
                    continuationCount += 1
                    continue
                }

                // Disarm after restore so resting at top never loops infinitely.
                scrollController?.needsFreshUpwardScrollToPrefetch = true
                break
            }
        }
    }

    @ViewBuilder
    private var personalAgentAwayBanner: some View {
        if let since = store.personalAgentBriefing?.sinceLastVisit,
           (since.completed > 0 || since.autoHandled > 0) {
            let bannerKey = "\(since.completed):\(since.autoHandled)"
            if store.dismissedAwayBannerKey != bannerKey {
                let summary: String = {
                    var parts: [String] = []
                    if since.completed > 0 {
                        parts.append(OrbitL10n.fmt("%d completed", Int(since.completed)))
                    }
                    if since.autoHandled > 0 {
                        parts.append(OrbitL10n.fmt("%d handled", Int(since.autoHandled)))
                    }
                    return parts.joined(separator: " · ")
                }()
                HStack(spacing: OrbitSpacing.sm) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.presentSheetSafely(.personalAgentBriefing)
                    } label: {
                        HStack(spacing: OrbitSpacing.xs + 2) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.fgSecondary)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("While you were away"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgPrimary)
                            Text(summary)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        OrbitHaptics.trigger(.light)
                        store.dismissedAwayBannerKey = bannerKey
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 28, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Dismiss"))
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, 4)
                .background(palette.elevated)
                .overlay(alignment: .bottom) {
                    OrbitHairline()
                }
            }
        }
    }

    @ViewBuilder
    private func stageContent(
        topInset: CGFloat,
        bottomInset: CGFloat,
        isTabletopLowerHalfDocked: Bool = false
    ) -> some View {
        if store.isShowingPersonalAgentSetup && !store.hosts.isEmpty {
            PersonalAgentSetupCardView(store: store, topHeaderInset: topInset)
        } else if store.isShowingGlobalOverview && !store.hosts.isEmpty {
            GlobalOverviewView(store: store, topHeaderInset: topInset)
        } else if !store.isCoreReady && !store.hasDemoStageOverlay && !store.isDemoChatMode {
            VStack {
                Spacer()
                OrbitSpinnerRingView(color: palette.primary, size: 22)
                Spacer()
            }
            .padding(.top, topInset)
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.hosts.isEmpty && !store.hasDemoStageOverlay && !store.isDemoChatMode {
            unpairedZeroState(topInset: topInset, bottomInset: bottomInset)
        } else if store.isDraftNewSession && turns.isEmpty {
            newSessionZeroState(topInset: topInset, bottomInset: bottomInset)
        } else if turns.isEmpty {
            activeEmptyOrHydratingState(topInset: topInset, bottomInset: bottomInset)
        } else {
            let isLatestTurnActive = store.activeAgent?.isForegroundRunning == true && !turns.isEmpty
            let waveSummary: OrbitStageActivitySummary? = store.isDraftNewSession
                ? nil
                : store.stageActivityWaveState(
                    forHostId: store.selectedHostId,
                    agentId: store.selectedAgentId,
                    parentAgent: store.activeAgent ?? stageState.agentStage?.agent,
                    insights: stageState.agentStage?.insights,
                    isForegroundRunning: isLatestTurnActive
                )?.summary
            let isOverviewDockedOpen = store.isActiveAgentPersonalAgent
                ? isBriefingRailDockedVisible
                : (store.canShowInlineDiffInspector && store.isPadDiffInspectorVisible && store.padInspectorTab == .overview)
            let isWaveInteractive = !isOverviewDockedOpen

            StageTurnStreamView(
                stageState: stageState,
                scrollController: scrollController,
                expansionStore: expansionStore,
                turnActions: turnActions,
                sessionKey: sessionKey,
                activeCwd: store.activeCwd,
                selectedHostId: store.selectedHostId,
                isHostOnline: store.activeHost.map { OrbitFormatters.isHostOnline($0.connectionState) } ?? true,
                isActiveAgentTurnBusy: store.isActiveAgentTurnBusy,
                isActiveAgentStreaming: store.isActiveAgentRunning,
                expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                expandFirstStepByDefault: store.expandFirstStepByDefault,
                expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                livePendingPermissionIds: livePendingPermissionIds,
                hostDisplayNames: hostDisplayNames,
                delegatedPromptContext: delegatedPromptContext,
                activityWaveSummary: waveSummary,
                isActivityWaveInteractive: isWaveInteractive,
                topInset: topInset,
                bottomDockHeight: isTabletopLowerHalfDocked ? 0 : bottomDockHeight,
                trailingDockClearance: bottomInset,
                showBottomVeil: !isTabletopLowerHalfDocked && showFloatingComposerDock && isComposerDockMounted,
                isForegroundModalActive: isForegroundModalActive,
                pendingScrollTargetTurnKey: $pendingScrollTargetTurnKey,
                isBottomAnchorMounted: $isBottomAnchorMounted,
                wasPinnedToBottom: $wasPinnedToBottom,
                isAutoPrefetchInFlight: $isAutoPrefetchInFlight,
                getCurrentSession: { [store] in
                    StageSessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
                },
                getKeepStageScrolledToTop: { [store] in store.keepStageScrolledToTop },
                getIsShowingGlobalOverview: { [store] in store.isShowingGlobalOverview },
                isModalActiveCheck: foregroundModalCheck(),
                onClearKeepStageScrolledToTop: { [store] in
                    store.keepStageScrolledToTop = false
                },
                onTriggerOlderPrefetch: { userInitiated in
                    triggerOlderPrefetch(userInitiated: userInitiated)
                },
                onCancelOlderPrefetch: {
                    cancelOlderPrefetch()
                },
                onPullToRefresh: { [store] in
                    await store.pullToRefreshStage()
                },
                onHapticLight: { [store] in
                    store.hapticLight()
                },
                onTapActivityWave: { [store, onOpenBriefingRail] section in
                    if store.isActiveAgentPersonalAgent {
                        store.hapticLight()
                        if let onOpenBriefingRail {
                            onOpenBriefingRail()
                        } else {
                            store.presentSheetSafely(.personalAgentBriefing)
                        }
                    } else if section == .goals {
                        store.hapticLight()
                        store.presentSheetSafely(.automations)
                    } else {
                        store.openSessionOverview(focusSection: section)
                    }
                },
                onRequestRewind: { seq, promptText in
                    rewindRequest = OrbitRewindRequest(
                        hostId: store.selectedHostId,
                        agentId: store.selectedAgentId,
                        seq: seq,
                        promptText: promptText
                    )
                },
                onOpenImageGallery: { presentation in
                    imageGalleryPresentation = presentation
                },
                onScrolledFromTopChanged: onScrolledFromTopChanged
            )
            .id(sessionKey)
        }
    }

    // MARK: - Unpaired Onboarding Zero-State

    private func unpairedZeroState(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        GeometryReader { viewport in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: OrbitSpacing.lg) {
                    Spacer(minLength: 24)

                    VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "network")
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.primary)
                    .frame(width: 48, height: 48)
                    .background(palette.primary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)

                Text(OrbitL10n.tr("Pair Your First Host"))
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.fgPrimary)
                    .accessibilityAddTraits(.isHeader)

                let pairHintRaw = OrbitL10n.tr("Run `orbit pair` on your Mac or Linux workstation to stream agents over LAN or E2EE Relay.")
                Group {
                    if let parsed = try? AttributedString(
                        markdown: pairHintRaw,
                        options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
                    ) {
                        Text(parsed)
                    } else {
                        Text(pairHintRaw.replacingOccurrences(of: "`", with: ""))
                    }
                }
                .orbitSubheadStyle()
                .foregroundStyle(palette.fgSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, OrbitSpacing.xl)
            }

            VStack(spacing: OrbitSpacing.sm) {
                if store.localDaemonUri != nil {
                    Button {
                        _ = store.connectLocalSimulatorHost()
                    } label: {
                        HStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "bolt.horizontal.circle.fill")
                                .font(OrbitTypography.icon)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Connect Local Simulator Host"))
                                .font(OrbitTypography.subhead(.semibold))
                        }
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .frame(minWidth: 240, minHeight: OrbitSpacing.hitTarget)
                        .background(palette.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    store.hapticLight()
                    store.presentSheetSafely(.qrPair)
                } label: {
                    HStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "qrcode.viewfinder")
                            .font(OrbitTypography.icon)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Scan QR Code"))
                            .font(OrbitTypography.subhead(.semibold))
                    }
                    .foregroundStyle(store.localDaemonUri == nil ? palette.onPrimary : palette.fgPrimary)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .frame(minWidth: 240, minHeight: OrbitSpacing.hitTarget)
                    .background(store.localDaemonUri == nil ? palette.primary : palette.elevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(store.localDaemonUri == nil ? Color.clear : palette.hairline, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)

                if store.pasteboardHasStrings {
                    Button {
                        if let uri = store.readPairingUriFromClipboard() {
                            _ = store.pairHost(uri: uri)
                        } else {
                            store.presentSheetSafely(.qrPair)
                        }
                    } label: {
                        HStack(spacing: OrbitSpacing.xs) {
                            Image(systemName: "doc.on.clipboard")
                                .font(OrbitTypography.iconSmall)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Paste Pairing URI"))
                                .font(OrbitTypography.subhead(.medium))
                        }
                        .foregroundStyle(palette.fgSecondary)
                        .frame(minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

                    Spacer(minLength: 24)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, topInset)
                .padding(.bottom, bottomInset)
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
            .orbitSoftScrollEdgeEffect()
        }
    }

    // MARK: - New Session Minimalist Zen Canvas (Plan B)

    private var activeProjectLabel: String {
        if let matched = store.launchpadProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, store.activeCwd)
        }) {
            return matched.name
        }
        return OrbitFormatters.shortPath(store.activeCwd)
    }

    private var activeLaunchpadProject: FfiLaunchpadProject? {
        store.launchpadProjects.first(where: {
            OrbitPathLogic.areCanonicalPathsEqual($0.path, store.activeCwd)
        })
    }

    private var activeGitInspection: FfiGitReposInspection? {
        store.gitReposInspection(for: store.activeCwd)
    }

    private var isActiveFolderGitRepo: Bool {
        if let insp = activeGitInspection { return insp.isGitRepo }
        if let proj = activeLaunchpadProject { return proj.isGitRepo }
        return store.activeGitBranch != nil
    }

    private var activeNestedGitRepos: [FfiNestedGitRepo] {
        if let insp = activeGitInspection, !insp.nestedGitRepos.isEmpty {
            return insp.nestedGitRepos
        }
        return activeLaunchpadProject?.nestedGitRepos ?? []
    }

    private var activeWorktreeLabel: String {
        guard store.draftUseWorktree else { return OrbitL10n.tr("Local") }
        if let nestedPath = store.draftWorktreeRepoPath, !nestedPath.isEmpty {
            return OrbitL10n.fmt("Worktree · %@", OrbitFormatters.shortPath(nestedPath))
        }
        return OrbitL10n.tr("Worktree")
    }

    private var draftSelectedWorkspaceTitle: String {
        if let wsId = store.draftWorkspaceId,
           let ws = store.activeProjectCuratedWorkspaces.first(where: { $0.workspaceId == wsId }) {
            return ws.title
        }
        return OrbitL10n.tr("Unassigned")
    }

    private func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private func newSessionZeroState(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        GeometryReader { geo in
            let centeredHeight = max(0, geo.size.height - topInset - bottomInset - OrbitSpacing.md)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: OrbitSpacing.xl)

                    Text(OrbitL10n.tr("What would you like to build?"))
                        .font(.system(size: 23, weight: .medium, design: .default))
                        .tracking(-0.35)
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)
                        .accessibilityAddTraits(.isHeader)

                    // Compact Contextual Readiness Pills: [Project ▾] [Workspace ▾] [Host ▾] [Local / Worktree ▾]
                    launchpadReadinessPillsRow
                        .padding(.top, 10)

                    // Quiet single-line Git branch or host connection caption
                    if let host = store.activeHost, !OrbitFormatters.isHostOnline(host.connectionState) {
                        let compactHost = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette.connectionColor(host.connectionState))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text("\(OrbitFormatters.compactTopBarConnectionLabel(for: host)) · \(compactHost)")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 6)
                        .accessibilityElement(children: .combine)
                    } else if let branch = store.activeGitBranch, !branch.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                                .accessibilityHidden(true)
                            Text(store.draftUseWorktree ? OrbitL10n.fmt("Worktree from %@", branch) : branch)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 6)
                        .accessibilityElement(children: .combine)
                    } else if !isActiveFolderGitRepo {
                        let nestedCount = activeNestedGitRepos.count
                        Text(
                            nestedCount == 0
                                ? OrbitL10n.tr("Local folder (not a Git repo)")
                                : (nestedCount == 1
                                    ? OrbitL10n.fmt("Multi-repo folder · %d nested Git repo", nestedCount)
                                    : OrbitL10n.fmt("Multi-repo folder · %d nested Git repos", nestedCount))
                        )
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .padding(.top, 6)
                    }

                    Spacer(minLength: OrbitSpacing.xl)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(minWidth: geo.size.width, minHeight: centeredHeight)
                .padding(.top, topInset)
                .padding(.bottom, usesNativeScrollContentMargins ? OrbitSpacing.md : bottomInset + OrbitSpacing.md)
            }
            .modifier(StageScrollInsetsModifier(top: topInset, bottom: bottomInset))
            .orbitSoftScrollEdgeEffect()
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await store.pullToRefreshStage()
            }
            .onAppear {
                store.requestGitReposInspection(for: store.activeCwd)
            }
            .onChange(of: store.activeCwd) { _, nextCwd in
                store.requestGitReposInspection(for: nextCwd)
            }
        }
    }

    private var launchpadReadinessPillsRow: some View {
        OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: 0, alignment: .center) {
            launchpadProjectPickerControl

            if store.isDraftNewSession && !store.activeProjectCuratedWorkspaces.isEmpty {
                launchpadWorkspaceMenu
            }

            if store.hosts.count > 1, let activeHost = store.activeHost {
                launchpadHostMenu(activeHost: activeHost)
            }

            if store.isDraftNewSession {
                launchpadExecutionMenu
            }
        }
    }

    @ViewBuilder
    private var launchpadProjectPickerControl: some View {
        let pillLabel = launchpadPillLabel {
            Image(systemName: "folder")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .accessibilityHidden(true)
            Text(activeProjectLabel)
                .font(OrbitTypography.subhead(.medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
                .accessibilityHidden(true)
        }

        if store.launchpadProjects.count <= 8 {
            Menu {
                Section(OrbitL10n.tr("Projects")) {
                    if store.launchpadProjects.isEmpty {
                        Button {} label: {
                            Text(OrbitL10n.tr("No projects"))
                        }
                        .disabled(true)
                    } else {
                        ForEach(store.launchpadProjects) { proj in
                            let isSelected = OrbitPathLogic.areCanonicalPathsEqual(proj.path, store.activeCwd)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                store.draftWorkspaceId = nil
                                store.selectWorkspaceDirectory(proj.path)
                            } label: {
                                launchpadMenuItemLabel(
                                    title: proj.name,
                                    subtitle: nonEmptyTrimmed(proj.branch),
                                    systemImage: "folder",
                                    isSelected: isSelected
                                )
                            }
                        }
                    }
                }

                Section {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.openDirectoryBrowser()
                    } label: {
                        Label(OrbitL10n.tr("Add new project…"), systemImage: "folder.badge.plus")
                    }
                }
            } label: {
                pillLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Project: %@", activeProjectLabel))
        } else {
            Button {
                store.hapticLight()
                projectSearchQuery = ""
                recomputeFilteredLaunchpadProjects()
                isProjectPickerPresented.toggle()
            } label: {
                pillLabel
            }
            .buttonStyle(.plain)
            .accessibilityLabel(OrbitL10n.fmt("Project: %@", activeProjectLabel))
            .orbitCompactPopover(
                isPresented: $isProjectPickerPresented,
                arrowEdge: .top,
                palette: palette
            ) {
                projectPickerPopover(projects: cachedFilteredLaunchpadProjects)
            }
        }
    }

    private var launchpadWorkspaceMenu: some View {
        Menu {
            Section(OrbitL10n.tr("Target Workspace")) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.draftWorkspaceId = nil
                } label: {
                    launchpadMenuItemLabel(
                        title: OrbitL10n.tr("Unassigned"),
                        subtitle: OrbitL10n.tr("Start standalone in project inbox"),
                        systemImage: "tray",
                        isSelected: store.draftWorkspaceId == nil
                    )
                }

                ForEach(store.activeProjectCuratedWorkspaces, id: \.workspaceId) { ws in
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.draftWorkspaceId = ws.workspaceId
                    } label: {
                        launchpadMenuItemLabel(
                            title: ws.title,
                            subtitle: nonEmptyTrimmed(ws.missionGoal),
                            systemImage: "square.stack.3d.up",
                            isSelected: store.draftWorkspaceId == ws.workspaceId
                        )
                    }
                }
            }
        } label: {
            launchpadPillLabel {
                Image(systemName: store.draftWorkspaceId != nil ? "square.stack.3d.up" : "tray")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(store.draftWorkspaceId != nil ? palette.accentViolet : palette.fgSecondary)
                    .accessibilityHidden(true)
                Text(draftSelectedWorkspaceTitle)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Workspace: %@", draftSelectedWorkspaceTitle))
    }

    private func launchpadHostMenu(activeHost: FfiHostCard) -> some View {
        let activeHostLabel = OrbitFormatters.compactHostLabel(for: activeHost, in: store.hosts)
        return Menu {
            Section(OrbitL10n.tr("Hosts")) {
                ForEach(store.hosts, id: \.hostId) { host in
                    let label = OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
                    let route = OrbitFormatters.compactTopBarConnectionLabel(for: host)
                    let detail = host.lastPingMs.map { "\(route) · \($0)ms" } ?? route
                    let isSelected = host.hostId == store.selectedHostId
                    let icon = OrbitFormatters.isHostOnline(host.connectionState)
                        ? "desktopcomputer"
                        : "bolt.slash"
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.selectHost(host.hostId)
                    } label: {
                        launchpadMenuItemLabel(
                            title: label,
                            subtitle: detail,
                            systemImage: icon,
                            isSelected: isSelected
                        )
                    }
                }
            }
        } label: {
            launchpadPillLabel {
                Circle()
                    .fill(palette.connectionColor(activeHost.connectionState))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(activeHostLabel)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Host: %@", activeHostLabel))
    }

    private var launchpadExecutionMenu: some View {
        let canWorktreeRoot = isActiveFolderGitRepo
        let nestedRepos = activeNestedGitRepos
        let branch = nonEmptyTrimmed(store.activeGitBranch)
        let localSubtitle = branch.map { OrbitL10n.fmt("Edit directly on %@", $0) }
            ?? OrbitL10n.tr("Work directly in project folder")
        let worktreeSubtitle = branch.map { OrbitL10n.fmt("New branch from %@", $0) }
            ?? OrbitL10n.tr("Isolated Git worktree for parallel tasks")

        return Menu {
            Section(OrbitL10n.tr("Execution")) {
                Button {
                    OrbitHaptics.trigger(.selection)
                    store.draftWorktreeRepoPath = nil
                    store.setDraftUseWorktree(false)
                } label: {
                    launchpadMenuItemLabel(
                        title: OrbitL10n.tr("Local"),
                        subtitle: localSubtitle,
                        systemImage: "laptopcomputer",
                        isSelected: !store.draftUseWorktree
                    )
                }

                if canWorktreeRoot {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        store.draftWorktreeRepoPath = nil
                        store.setDraftUseWorktree(true)
                    } label: {
                        launchpadMenuItemLabel(
                            title: OrbitL10n.tr("Worktree"),
                            subtitle: worktreeSubtitle,
                            systemImage: "arrow.triangle.branch",
                            isSelected: store.draftUseWorktree && store.draftWorktreeRepoPath == nil
                        )
                    }
                } else if nestedRepos.isEmpty {
                    Button {} label: {
                        launchpadMenuItemLabel(
                            title: OrbitL10n.tr("Worktree unavailable"),
                            subtitle: OrbitL10n.tr("Selected folder is not a Git repository"),
                            systemImage: "arrow.triangle.branch",
                            isSelected: false
                        )
                    }
                    .disabled(true)
                }
            }

            if !canWorktreeRoot && !nestedRepos.isEmpty {
                Section(OrbitL10n.tr("Worktree in Nested Repo")) {
                    ForEach(nestedRepos) { repo in
                        let isSelected = store.draftUseWorktree
                            && OrbitPathLogic.areCanonicalPathsEqual(store.draftWorktreeRepoPath ?? "", repo.path)
                        Button {
                            OrbitHaptics.trigger(.selection)
                            store.draftWorktreeRepoPath = repo.path
                            store.setDraftUseWorktree(true)
                        } label: {
                            launchpadMenuItemLabel(
                                title: repo.name,
                                subtitle: nonEmptyTrimmed(repo.gitBranch ?? repo.relativePath),
                                systemImage: "arrow.triangle.branch",
                                isSelected: isSelected
                            )
                        }
                    }
                }
            }
        } label: {
            launchpadPillLabel {
                Image(systemName: store.draftUseWorktree ? "arrow.triangle.branch" : "laptopcomputer")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)
                    .accessibilityHidden(true)
                Text(activeWorktreeLabel)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Execution environment: %@", activeWorktreeLabel))
    }

    @ViewBuilder
    private func launchpadMenuItemLabel(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        isSelected: Bool
    ) -> some View {
        let icon = isSelected ? "checkmark" : systemImage
        if let subtitle = nonEmptyTrimmed(subtitle) {
            Text(title)
            Text(subtitle)
            Image(systemName: icon)
        } else {
            Label(title, systemImage: icon)
        }
    }

    private var isPathProjectQuery: Bool {
        projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).contains("/")
    }

    private func recomputeFilteredLaunchpadProjects() {
        let source = store.launchpadProjects
        let q = projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            if cachedFilteredLaunchpadProjects != source {
                cachedFilteredLaunchpadProjects = source
            }
            return
        }

        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else {
            if cachedFilteredLaunchpadProjects != source {
                cachedFilteredLaunchpadProjects = source
            }
            return
        }

        let isPathMode = q.contains("/")

        func isSegmentBoundary(_ text: String, at index: String.Index) -> Bool {
            guard index > text.startIndex else { return true }
            guard index < text.endIndex else { return false }
            let prevIdx = text.index(before: index)
            let prev = text[prevIdx]
            if prev == "-" || prev == "_" || prev == "." || prev == "/" || prev == " " {
                return true
            }
            let curr = text[index]
            return prev.isLowercase && curr.isUppercase
        }

        func scoreToken(_ originalText: String, tokenLower: String) -> Int? {
            let lower = originalText.lowercased()
            if lower == tokenLower { return 0 }
            if lower.hasPrefix(tokenLower) { return 1 }

            var searchStart = lower.startIndex
            var firstMatch: String.Index?
            while searchStart < lower.endIndex,
                  let range = lower.range(of: tokenLower, range: searchStart..<lower.endIndex)
            {
                if firstMatch == nil { firstMatch = range.lowerBound }
                let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if let origIdx = originalText.index(
                    originalText.startIndex,
                    offsetBy: offset,
                    limitedBy: originalText.endIndex
                ), isSegmentBoundary(originalText, at: origIdx) {
                    return 2
                }
                searchStart = lower.index(after: range.lowerBound)
            }
            return firstMatch != nil ? 3 : nil
        }

        func scoreProject(_ proj: FfiLaunchpadProject) -> Int? {
            if isPathMode {
                let tildePath = OrbitPathLogic.compactPath(proj.path)
                var worst = 0
                for token in tokens {
                    let r1 = scoreToken(tildePath, tokenLower: token)
                    let r2 = scoreToken(proj.path, tokenLower: token)
                    let best: Int
                    switch (r1, r2) {
                    case let (lhs?, rhs?): best = min(lhs, rhs)
                    case let (lhs?, nil): best = lhs
                    case let (nil, rhs?): best = rhs
                    case (nil, nil): return nil
                    }
                    worst = max(worst, best)
                }
                return worst
            }

            if tokens.count == 1 {
                return scoreToken(proj.name, tokenLower: tokens[0])
            }

            var worst = 0
            for token in tokens {
                guard let rank = scoreToken(proj.name, tokenLower: token) else {
                    return nil
                }
                worst = max(worst, rank)
            }
            return worst + 1
        }

        let next = source.enumerated()
            .compactMap { idx, proj -> (idx: Int, rank: Int, proj: FfiLaunchpadProject)? in
                guard let rank = scoreProject(proj) else { return nil }
                return (idx, rank, proj)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.idx < rhs.idx
            }
            .map(\.proj)

        if cachedFilteredLaunchpadProjects != next {
            cachedFilteredLaunchpadProjects = next
        }
    }

    private func compactParentDir(for path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        guard let slashIdx = trimmed.lastIndex(of: "/"), slashIdx > trimmed.startIndex else {
            return OrbitPathLogic.compactPath(trimmed)
        }
        return OrbitPathLogic.compactPath(String(trimmed[..<slashIdx]))
    }

    private func projectPickerPopover(projects: [FfiLaunchpadProject]) -> some View {
        let count = max(1, projects.count)
        let listHeight = min(CGFloat(count) * 48 + 8, 248)
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: OrbitL10n.tr("Projects"))
                .padding(.horizontal, 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                    .accessibilityHidden(true)
                TextField(OrbitL10n.tr("Filter projects…"), text: $projectSearchQuery)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 32)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)

            ScrollView(.vertical, showsIndicators: true) {
                projectRowsStack(projects: projects)
            }
            .frame(height: listHeight)

            OrbitHairline()
                .padding(.horizontal, 20)
                .padding(.vertical, 2)

            OrbitPopoverActionRow(
                title: OrbitL10n.tr("Add new project…"),
                systemImage: "folder.badge.plus"
            ) {
                isProjectPickerPresented = false
                store.openDirectoryBrowser()
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 10)
        .frame(width: 276)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func projectRowsStack(projects: [FfiLaunchpadProject]) -> some View {
        let pathMode = isPathProjectQuery
        return VStack(alignment: .leading, spacing: 2) {
            if projects.isEmpty {
                Text(projectSearchQuery.isEmpty ? OrbitL10n.tr("No projects") : OrbitL10n.tr("No matching projects"))
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            } else {
                ForEach(projects) { proj in
                    let isSelected = OrbitPathLogic.areCanonicalPathsEqual(proj.path, store.activeCwd)
                    let rawSubtitle = pathMode ? compactParentDir(for: proj.path) : proj.branch
                    OrbitPopoverOptionRow(
                        title: proj.name,
                        subtitle: nonEmptyTrimmed(rawSubtitle),
                        systemImage: "folder",
                        isSelected: isSelected
                    ) {
                        OrbitHaptics.trigger(.selection)
                        store.draftWorkspaceId = nil
                        store.selectWorkspaceDirectory(proj.path)
                        isProjectPickerPresented = false
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private func launchpadPillLabel<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(minHeight: 32)
        .background(palette.subtleFill)
        .clipShape(Capsule())
        .frame(minHeight: OrbitSpacing.hitTarget)
        .contentShape(Rectangle())
    }
}

// MARK: - Isolated Turn Stream Viewport (Prevents Broad OrbitIosStore Fanout)

private struct StageTurnStreamView: View {
    @ObservedObject var stageState: OrbitStageStreamState
    let scrollController: StageScrollAnchorController
    let expansionStore: StageRowExpansionStore
    let turnActions: StageTurnActions

    let sessionKey: StageSessionKey
    let activeCwd: String
    let selectedHostId: String?
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let isActiveAgentStreaming: Bool
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let livePendingPermissionIds: Set<String>
    let hostDisplayNames: [String: String]
    let delegatedPromptContext: StageDelegatedPromptContext
    let activityWaveSummary: OrbitStageActivitySummary?
    let isActivityWaveInteractive: Bool
    let topInset: CGFloat
    let bottomDockHeight: CGFloat
    let trailingDockClearance: CGFloat
    let showBottomVeil: Bool
    let isForegroundModalActive: Bool

    @Binding var pendingScrollTargetTurnKey: String?
    @Binding var isBottomAnchorMounted: Bool
    @Binding var wasPinnedToBottom: Bool
    @Binding var isAutoPrefetchInFlight: Bool

    let getCurrentSession: () -> StageSessionKey
    let getKeepStageScrolledToTop: () -> Bool
    let getIsShowingGlobalOverview: () -> Bool
    let isModalActiveCheck: () -> Bool
    let onClearKeepStageScrolledToTop: () -> Void
    let onTriggerOlderPrefetch: (Bool) -> Void
    let onCancelOlderPrefetch: () -> Void
    let onPullToRefresh: () async -> Void
    let onHapticLight: () -> Void
    let onTapActivityWave: (OrbitStageActivityPrimarySection) -> Void
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void
    let onScrolledFromTopChanged: ((Bool) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showDebouncedOlderSpinner = false
    @State private var scrollOwnerToken: UInt64 = 0
    @State private var previousOldestLoadedSeq: UInt64 = 0

    private let bottomAnchorId = "bottom_anchor"

    private var usesNativeScrollContentMargins: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private func showScrollToBottomPill(totalHeight: CGFloat) -> Bool {
        let effectivelyUnpinned = !wasPinnedToBottom
            || (!isBottomAnchorMounted && !scrollController.isBottomSeekActive && !scrollController.hasPendingBottomFollow)
        guard effectivelyUnpinned else { return false }
        return OrbitDockLayoutLogic.computeScrollToBottomPillVisibility(
            hasRows: !stageState.cachedFlattenedRows.isEmpty,
            isBottomAnchorMounted: isBottomAnchorMounted,
            unobscuredViewportHeight: OrbitDockLayoutLogic.computeUnobscuredStageViewportHeight(
                totalHeight: max(0, totalHeight - topInset),
                dockHeight: bottomDockHeight
            ),
            minimumViewportHeight: 60
        )
    }

    var body: some View {
        let rows = stageState.cachedFlattenedRows
        let rowsVersion = stageState.rowsVersion
        let hasOlderHistory = stageState.effectiveHasOlderHistory
        let isLoadingOlder = stageState.isLoadingOlderTurns
        let actionsOwner = turnActions
        let disclosureHandler = OrbitManualDisclosureHandler(owner: actionsOwner) { [weak actionsOwner] expanding in
            actionsOwner?.notifyManualDisclosureToggle(expanding: expanding)
        }

        GeometryReader { outerGeo in
            let shouldShowJumpToBottom = showScrollToBottomPill(totalHeight: outerGeo.size.height)
            let fabBottomPadding: CGFloat = showBottomVeil && bottomDockHeight > 0 ? bottomDockHeight + 8 : 12
            let contentTopPadding: CGFloat = topInset + OrbitSpacing.md
            let bottomAnchorHeight: CGFloat = usesNativeScrollContentMargins
                ? OrbitSpacing.sm
                : OrbitSpacing.sm + trailingDockClearance

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    StageFlattenedRowsList(
                        sessionKey: sessionKey,
                        rows: rows,
                        rowsVersion: rowsVersion,
                        activeCwd: activeCwd,
                        selectedHostId: selectedHostId,
                        isHostOnline: isHostOnline,
                        isActiveAgentTurnBusy: isActiveAgentTurnBusy,
                        expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                        expandFirstStepByDefault: expandFirstStepByDefault,
                        expandFirstTurnByDefault: expandFirstTurnByDefault,
                        livePendingPermissionIds: livePendingPermissionIds,
                        hostDisplayNames: hostDisplayNames,
                        delegatedPromptContext: delegatedPromptContext,
                        activityWaveSummary: activityWaveSummary,
                        isActivityWaveInteractive: isActivityWaveInteractive,
                        hasOlderHistory: hasOlderHistory,
                        isLoadingOlderTurns: isLoadingOlder,
                        topPadding: contentTopPadding,
                        bottomAnchorHeight: bottomAnchorHeight,
                        bottomAnchorId: bottomAnchorId,
                        actions: turnActions,
                        expansionStore: expansionStore,
                        scrollController: scrollController,
                        onLoadEarlier: {
                            onTriggerOlderPrefetch(true)
                        },
                        onTapActivityWave: onTapActivityWave,
                        onRequestRewind: onRequestRewind,
                        onOpenImageGallery: onOpenImageGallery
                    )
                    .equatable()
                }
                .environment(\.orbitManualDisclosureHandler, disclosureHandler)
                .modifier(StageScrollInsetsModifier(top: topInset, bottom: trailingDockClearance))
                .modifier(
                    StageScrollObserverModifier(
                        controller: scrollController,
                        onScrolledFromTopChanged: onScrolledFromTopChanged
                    )
                )
                .frame(width: outerGeo.size.width, height: outerGeo.size.height)
                .accessibilityIdentifier("orbit.stage.scrollView")
                .orbitSoftScrollEdgeEffect()
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    scrollController.isPullToRefreshActive = true
                    scrollController.cancelPrependRestore()
                    defer { scrollController.isPullToRefreshActive = false }
                    await onPullToRefresh()
                }
                .onAppear {
                    previousOldestLoadedSeq = stageState.oldestLoadedSeq
                    scrollOwnerToken = scrollController.claimOwnership(forSessionId: sessionKey.ownershipId)
                    configureScrollControllerCallbacks(proxy: proxy)
                    scrollToInitialPosition(proxy: proxy)
                }
                .onChange(of: sessionKey) { _, _ in
                    previousOldestLoadedSeq = stageState.oldestLoadedSeq
                }
                .onDisappear {
                    if scrollController.releaseOwnershipAndClearCallbacks(ifOwnerToken: scrollOwnerToken) {
                        onCancelOlderPrefetch()
                        turnActions.onManualDisclosureToggle = nil
                    }
                }
                .onChange(of: outerGeo.size.height) { previousHeight, height in
                    if height < previousHeight {
                        // Keep automatic viewport shrink compensation non-animated so it stays locked 1:1
                        // instead of competing with delayed follow retries.
                        scheduleBottomFollow(proxy: proxy, animated: false)
                    }
                    scrollController.checkViewportAfterLayout()
                }
                .onChange(of: bottomDockHeight) { previousHeight, height in
                    if OrbitDockLayoutLogic.shouldRestoreBottomAnchorAfterDockGrowth(
                        wasPinnedToBottom: wasPinnedToBottom,
                        oldDockHeight: previousHeight,
                        newDockHeight: height
                    ) {
                        scheduleBottomFollow(proxy: proxy, animated: false)
                    }
                    scrollController.checkViewportAfterLayout()
                }
                .onReceive(stageState.$prependCommitVersion.removeDuplicates().dropFirst()) { _ in
                    restoreReadingAnchor(proxy: proxy)
                }
                .onReceive(stageState.$oldestLoadedSeq.removeDuplicates()) { seq in
                    // Track `previousOldestLoadedSeq` explicitly instead of relying on `@Published` `willSet` lag.
                    let prev = previousOldestLoadedSeq
                    previousOldestLoadedSeq = seq
                    if prev > 0 && seq > 0 && seq < prev {
                        restoreReadingAnchor(proxy: proxy)
                    }
                }
                .onChange(of: pendingScrollTargetTurnKey) { _, targetKey in
                    guard let key = targetKey else { return }
                    pendingScrollTargetTurnKey = nil
                    wasPinnedToBottom = false
                    scrollController.cancelBottomFollow()
                    scrollController.cancelPrependRestore()
                    let targetRowId = OrbitStageRowBuilder.firstRowId(forTurnKey: key, in: stageState.cachedFlattenedRows) ?? key
                    let anim: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
                    withAnimation(anim) {
                        proxy.scrollTo(targetRowId, anchor: .center)
                    }
                }
                .onChange(of: stageState.agentStage?.latestSeq) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onReceive(stageState.$userPromptSubmittedVersion.dropFirst()) { _ in
                    onClearKeepStageScrolledToTop()
                    onCancelOlderPrefetch()
                    wasPinnedToBottom = true
                    isBottomAnchorMounted = true
                    scrollController.startJumpToBottom(animated: !reduceMotion) {
                        if !scrollController.hasVisibleTailContent,
                           let lastRowId = stageState.cachedFlattenedRows.last?.id {
                            proxy.scrollTo(lastRowId, anchor: .bottom)
                        }
                        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                    }
                }
                .onChange(of: rowsVersion) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: rows.last?.id) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: activityWaveSummary) {
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: isForegroundModalActive) { _, active in
                    if active { scrollController.cancelBottomFollow() }
                    else { scheduleBottomFollow(proxy: proxy) }
                }
                // Subtle canvas-matching bottom feather veil overlaid directly on the scrolling transcript
                // so messages dissolve smoothly into the floating composer dock without a dead layout gap.
                .overlay(alignment: .bottom) {
                    if showBottomVeil {
                        LinearGradient(
                            stops: shouldShowJumpToBottom
                                ? [
                                    .init(color: palette.canvas.opacity(0.0), location: 0.0),
                                    .init(color: palette.canvas.opacity(0.55), location: 0.52),
                                    .init(color: palette.canvas, location: 1.0)
                                ]
                                : [
                                    .init(color: palette.canvas.opacity(0.0), location: 0.0),
                                    .init(color: palette.canvas, location: 1.0)
                                ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: shouldShowJumpToBottom ? 44 : 28)
                        .padding(.bottom, bottomDockHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .animation(
                            OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                            value: shouldShowJumpToBottom
                        )
                    }
                }
                // Subtle non-layout-shifting top loading pill below floating header & pinned chrome (H-10).
                // Debounced by 150ms so instant local cached page prepends never cause a brief flicker.
                .overlay(alignment: .top) {
                    ZStack {
                        if showDebouncedOlderSpinner {
                            HStack(spacing: 6) {
                                OrbitSpinnerRingView(color: palette.fgSecondary, size: 13)
                                    .accessibilityHidden(true)
                                Text(OrbitL10n.tr("Loading earlier messages…"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(minHeight: 28)
                            .orbitGlassSurface(
                                in: Capsule(),
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.borderDefault,
                                fallbackShadowOpacity: palette.isDark ? 0.22 : 0.08
                            )
                            .transition(
                                reduceMotion
                                    ? .opacity
                                    : .opacity.combined(with: .scale(scale: 0.92, anchor: .top))
                            )
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("orbit.stage.loadingOlderSpinner")
                        }
                    }
                    .padding(.top, topInset + OrbitSpacing.sm)
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                        value: showDebouncedOlderSpinner
                    )
                    .task(id: stageState.isLoadingOlderTurns) {
                        if stageState.isLoadingOlderTurns {
                            do {
                                try await Task.sleep(nanoseconds: 150_000_000)
                            } catch {
                                return
                            }
                            guard !Task.isCancelled, stageState.isLoadingOlderTurns else { return }
                            showDebouncedOlderSpinner = true
                        } else {
                            showDebouncedOlderSpinner = false
                        }
                    }
                }
                // Pure iOS-native Liquid Glass Jump-to-Bottom circular button (animation kept inside
                // bottom padding so dock height changes reposition immediately instead of flying vertically).
                .overlay(alignment: .bottom) {
                    ZStack {
                        if shouldShowJumpToBottom {
                            StageJumpToBottomButton(
                                isStreaming: isActiveAgentStreaming,
                                reduceMotion: reduceMotion
                            ) {
                                onHapticLight()
                                onClearKeepStageScrolledToTop()
                                onCancelOlderPrefetch()
                                wasPinnedToBottom = true
                                isBottomAnchorMounted = true
                                scrollController.startJumpToBottom(animated: !reduceMotion) {
                                    if !scrollController.hasVisibleTailContent,
                                       let lastRowId = stageState.cachedFlattenedRows.last?.id {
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
                            .accessibilityLabel(
                                isActiveAgentStreaming
                                    ? OrbitL10n.tr("Scroll to Streaming Output")
                                    : OrbitL10n.tr("Scroll to Latest Turn")
                            )
                        }
                    }
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion),
                        value: shouldShowJumpToBottom
                    )
                    .padding(.bottom, fabBottomPadding)
                }
            }
        }
    }

    private func configureScrollControllerCallbacks(proxy: ScrollViewProxy) {
        let canPrefetch = { [weak scrollController, stageState,
                             isAutoPrefetchInFlight = $isAutoPrefetchInFlight,
                             getKeepStageScrolledToTop] in
            guard let scrollController else { return false }
            return stageState.effectiveHasOlderHistory
                && !stageState.isLoadingOlderTurns
                && !isAutoPrefetchInFlight.wrappedValue
                && !scrollController.needsFreshUpwardScrollToPrefetch
                && !getKeepStageScrolledToTop()
        }
        scrollController.canCheckPrefetch = canPrefetch
        scrollController.onShouldCheckPrefetch = { [onTriggerOlderPrefetch] in
            onTriggerOlderPrefetch(false)
        }
        scrollController.onUserScrolledUp = { [wasPinnedToBottom = $wasPinnedToBottom] in
            if wasPinnedToBottom.wrappedValue {
                wasPinnedToBottom.wrappedValue = false
            }
        }
        scrollController.onNearBottomChanged = { [weak scrollController,
                                                  isBottomAnchorMounted = $isBottomAnchorMounted,
                                                  wasPinnedToBottom = $wasPinnedToBottom,
                                                  getKeepStageScrolledToTop] nearBottom, interacting in
            if isBottomAnchorMounted.wrappedValue != nearBottom {
                isBottomAnchorMounted.wrappedValue = nearBottom
            }
            if getKeepStageScrolledToTop() {
                if wasPinnedToBottom.wrappedValue { wasPinnedToBottom.wrappedValue = false }
            } else if nearBottom && !interacting && !wasPinnedToBottom.wrappedValue {
                if scrollController?.shouldAutoRepinAtBottom ?? true {
                    wasPinnedToBottom.wrappedValue = true
                }
            } else if !nearBottom && !interacting && wasPinnedToBottom.wrappedValue {
                let activelySeeking = (scrollController?.isBottomSeekActive ?? false)
                    || (scrollController?.hasPendingBottomFollow ?? false)
                if !activelySeeking {
                    wasPinnedToBottom.wrappedValue = false
                }
            }
        }
        scrollController.onContentHeightChanged = bottomFollowCallback(proxy: proxy, animated: false, initial: false)
        turnActions.onManualDisclosureToggle = { [weak scrollController] expanding in
            scrollController?.suppressBottomFollowForManualDisclosure(expanding: expanding)
        }
        if #available(iOS 18.0, *) {
            scrollController.onScrolledFromTopChanged = nil
        } else {
            scrollController.onScrolledFromTopChanged = onScrolledFromTopChanged
        }
    }

    private func restoreReadingAnchor(proxy: ScrollViewProxy) {
        guard !wasPinnedToBottom,
              !scrollController.isPullToRefreshActive,
              let stage = stageState.agentStage else { return }
        let current = getCurrentSession()
        guard stage.hostId == current.hostId,
              stage.agent?.agentId == current.agentId else { return }
        scrollController.restoreAfterCommittedPrepend(
            survivingRows: { [stageState, getCurrentSession] rowId in
                getCurrentSession() == current && stageState.cachedRowIndexById[rowId] != nil
            },
            mountRow: { proxy.scrollTo($0, anchor: .top) }
        )
    }

    private func scrollToInitialPosition(proxy: ScrollViewProxy) {
        let shouldPin = !getKeepStageScrolledToTop()
        wasPinnedToBottom = shouldPin
        isBottomAnchorMounted = shouldPin
        if shouldPin {
            scrollController.startJumpToBottom(animated: false) {
                if !scrollController.hasVisibleTailContent,
                   let lastRowId = stageState.cachedFlattenedRows.last?.id {
                    proxy.scrollTo(lastRowId, anchor: .bottom)
                }
                proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            }
        } else {
            proxy.scrollTo("top_anchor", anchor: .top)
        }
    }

    private func scheduleBottomFollow(proxy: ScrollViewProxy, animated: Bool = false, initial: Bool = false) {
        bottomFollowCallback(proxy: proxy, animated: animated, initial: initial)()
    }

    private func bottomFollowCallback(proxy: ScrollViewProxy, animated: Bool, initial: Bool) -> () -> Void {
        { [weak scrollController, stageState, reduceMotion, bottomAnchorId,
           wasPinnedToBottom = $wasPinnedToBottom, isAutoPrefetchInFlight = $isAutoPrefetchInFlight,
           getCurrentSession, getKeepStageScrolledToTop, getIsShowingGlobalOverview, isModalActiveCheck] in
            guard let scrollController, wasPinnedToBottom.wrappedValue,
                  !getKeepStageScrolledToTop(), !isAutoPrefetchInFlight.wrappedValue else { return }
            let scope = getCurrentSession()
            scrollController.scheduleBottomFollow(animated: animated, initial: initial) { [weak scrollController] animate, generation in
                guard let scrollController, getCurrentSession() == scope,
                      wasPinnedToBottom.wrappedValue, !getKeepStageScrolledToTop(),
                      !isAutoPrefetchInFlight.wrappedValue, !stageState.isLoadingOlderTurns,
                      !getIsShowingGlobalOverview(), !isModalActiveCheck(), !scrollController.isUserScrollInteracting,
                      !scrollController.isBottomFollowSuppressedForDisclosure,
                      !scrollController.isBottomSeekActive,
                      (animate || !scrollController.isUserJumpToBottomInFlight),
                      !scrollController.isAlreadyFlushAtBottom
                else { return }
                // Automatic bottom follow stays non-animated so it never conflicts with follow-up geometry
                // retries; explicit animated scrolls remain gated by `animate`.
                withAnimation(animate && !reduceMotion ? OrbitMotion.overlay : nil) {
                    if !scrollController.hasVisibleTailContent,
                       let lastRowId = stageState.cachedFlattenedRows.last?.id {
                        proxy.scrollTo(lastRowId, anchor: .bottom)
                    }
                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                }
                // Secondary safety check when initial LazyVStack layout lands in estimated space
                // OR when a tall streaming tail grows after the first scroll pass.
                if (initial && !scrollController.hasVisibleTailContent) || !scrollController.isAlreadyFlushAtBottom {
                    scrollController.scheduleBottomFollowRetry(
                        generation: generation,
                        delayNanoseconds: animate ? 220_000_000 : 120_000_000
                    ) { [weak scrollController] retryGeneration in
                        guard let scrollController,
                              getCurrentSession() == scope,
                              wasPinnedToBottom.wrappedValue,
                              !getKeepStageScrolledToTop(),
                              !isAutoPrefetchInFlight.wrappedValue,
                              !stageState.isLoadingOlderTurns,
                              !getIsShowingGlobalOverview(),
                              !isModalActiveCheck(),
                              !scrollController.isBottomFollowSuppressedForDisclosure,
                              OrbitStageDisclosureScrollLogic.isValidFollowRetry(
                                  scheduledGeneration: retryGeneration,
                                  currentGeneration: scrollController.currentBottomFollowGeneration,
                                  isBottomSeekActive: scrollController.isBottomSeekActive,
                                  isUserInteracting: scrollController.isUserScrollInteracting,
                                  hasVisibleTailContent: scrollController.hasVisibleTailContent,
                                  isFlushAtBottom: scrollController.isAlreadyFlushAtBottom
                              ) else { return }
                        if !scrollController.hasVisibleTailContent,
                           let lastRowId = stageState.cachedFlattenedRows.last?.id {
                            proxy.scrollTo(lastRowId, anchor: .bottom)
                        }
                        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                        scrollController.checkViewportAfterLayout()
                    }
                }
            }
        }
    }
}

private struct StageFlattenedRowsList: View, Equatable {
    let sessionKey: StageSessionKey
    let rows: [StageDisplayRow]
    let rowsVersion: UInt64
    let activeCwd: String
    let selectedHostId: String?
    let isHostOnline: Bool
    let isActiveAgentTurnBusy: Bool
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let livePendingPermissionIds: Set<String>
    let hostDisplayNames: [String: String]
    let delegatedPromptContext: StageDelegatedPromptContext
    let activityWaveSummary: OrbitStageActivitySummary?
    let isActivityWaveInteractive: Bool
    let hasOlderHistory: Bool
    let isLoadingOlderTurns: Bool
    let topPadding: CGFloat
    let bottomAnchorHeight: CGFloat
    let bottomAnchorId: String
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let scrollController: StageScrollAnchorController
    let onLoadEarlier: () -> Void
    let onTapActivityWave: (OrbitStageActivityPrimarySection) -> Void
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: StageFlattenedRowsList, rhs: StageFlattenedRowsList) -> Bool {
        lhs.sessionKey == rhs.sessionKey
            && lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.isHostOnline == rhs.isHostOnline
            && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
            && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
            && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
            && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
            && lhs.hasOlderHistory == rhs.hasOlderHistory
            && lhs.isLoadingOlderTurns == rhs.isLoadingOlderTurns
            && lhs.topPadding == rhs.topPadding
            && lhs.bottomAnchorHeight == rhs.bottomAnchorHeight
            && lhs.bottomAnchorId == rhs.bottomAnchorId
            && lhs.expansionStore === rhs.expansionStore
            && lhs.scrollController === rhs.scrollController
            && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
            && lhs.hostDisplayNames == rhs.hostDisplayNames
            && lhs.delegatedPromptContext == rhs.delegatedPromptContext
            && lhs.activityWaveSummary == rhs.activityWaveSummary
            && lhs.isActivityWaveInteractive == rhs.isActivityWaveInteractive
            && lhs.rowsVersion == rhs.rowsVersion
            && lhs.rows.count == rhs.rows.count
    }

    var body: some View {
        let hasMultipleHosts = hostDisplayNames.count > 1
        let rewindHandler = onRequestRewind
        let galleryHandler = onOpenImageGallery

        LazyVStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: topPadding)
                .id("top_anchor")
                .accessibilityHidden(true)

            if hasOlderHistory {
                Button {
                    OrbitHaptics.trigger(.selection)
                    onLoadEarlier()
                } label: {
                    Text(OrbitL10n.tr("Load earlier messages"))
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.horizontal, OrbitSpacing.md)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isLoadingOlderTurns ? 0 : 1)
                .disabled(isLoadingOlderTurns)
                .accessibilityHidden(isLoadingOlderTurns)
                .accessibilityIdentifier("orbit.stage.loadEarlierButton")
            }

            ForEach(rows, id: \.id) { row in
                StageDisplayRowView(
                    row: row,
                    activeCwd: activeCwd,
                    selectedHostId: selectedHostId,
                    isHostOnline: isHostOnline,
                    isActiveAgentTurnBusy: isActiveAgentTurnBusy,
                    expandAllWorkGroupsByDefault: expandAllWorkGroupsByDefault,
                    expandFirstStepByDefault: expandFirstStepByDefault,
                    expandFirstTurnByDefault: expandFirstTurnByDefault,
                    isPermissionLive: row.permissionContext.map { context in
                        let host = context.childHostId ?? selectedHostId ?? ""
                        return livePendingPermissionIds.contains(
                            "\(host)::\(context.childAgentId)::\(context.permissionRequestId)"
                        )
                    } ?? false,
                    hostName: row.isPersonalAgentReport && hasMultipleHosts
                        ? (row.reportSourceHostId ?? selectedHostId).flatMap { hostDisplayNames[$0] }
                        : nil,
                    delegatedPromptContext: delegatedPromptContext,
                    actions: actions,
                    expansionStore: expansionStore,
                    onRequestRewind: rewindHandler,
                    onOpenImageGallery: galleryHandler
                )
                .equatable()
                .id(row.id)
                .background(StageRowPositionMarker(rowId: row.id, controller: scrollController).equatable())
            }

            if let wave = activityWaveSummary {
                StageActivityWaveView(
                    summary: wave,
                    isInteractive: isActivityWaveInteractive,
                    onTap: isActivityWaveInteractive ? { onTapActivityWave(wave.primarySection) } : nil
                )
                .equatable()
                .id("stage_activity_wave")
                .background(StageRowPositionMarker(rowId: "stage_activity_wave", controller: scrollController).equatable())
                .transaction { $0.animation = nil }
            } else if isActiveAgentTurnBusy {
                // Reserve calm tail space while foreground execution suppresses non-blocking wave,
                // matching Desktop `StageActivityWave` (`32px`) so foreground -> idle/timer transitions
                // do not jump `bottom_anchor` vertically.
                Color.clear
                    .frame(height: 36)
                    .id("stage_activity_wave_placeholder")
                    .accessibilityHidden(true)
            }

            Color.clear
                .frame(height: bottomAnchorHeight)
                .id(bottomAnchorId)
                .background(StageRowPositionMarker(rowId: bottomAnchorId, controller: scrollController).equatable())
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .background(StageScrollViewBridge(controller: scrollController, sessionKey: sessionKey).equatable())
    }
}

private struct StageScrollInsetsModifier: ViewModifier {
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

private struct StageJumpToBottomButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            configuration.label
        } else {
            fallbackBody(configuration)
        }
        #else
        fallbackBody(configuration)
        #endif
    }

    private func fallbackBody(_ configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1.0)
            .opacity(configuration.isPressed ? 0.80 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

// MARK: - iOS-Native Liquid Glass Jump-to-Bottom Button (H-11)

struct StageJumpToBottomButton: View {
    let isStreaming: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase

    private var shouldPulse: Bool {
        isStreaming && scenePhase == .active && !reduceMotion
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Color.clear
                    .frame(width: 36, height: 36)
                    .orbitGlassSurface(
                        in: Circle(),
                        interactive: true,
                        fallbackFill: palette.elevated,
                        fallbackBorder: palette.borderDefault,
                        fallbackShadowOpacity: palette.isDark ? 0.24 : 0.10
                    )

                arrowGlyph
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(StageJumpToBottomButtonStyle())
        .accessibilityIdentifier("orbit.stage.jumpToBottom")
        .accessibilityValue(isStreaming ? OrbitL10n.tr("Running") : "")
    }

    @ViewBuilder
    private var arrowGlyph: some View {
        let base = Image(systemName: "arrow.down")
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(palette.fgPrimary)
        if #available(iOS 17.0, *) {
            base.symbolEffect(
                .pulse.byLayer,
                options: .repeating.speed(0.75),
                isActive: shouldPulse
            )
        } else {
            base
        }
    }
}

private struct StageScrollObserverModifier: ViewModifier {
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
