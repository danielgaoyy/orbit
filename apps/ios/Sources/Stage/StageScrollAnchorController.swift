import QuartzCore
import SwiftUI
import UIKit

/// Tracks the native viewport without publishing a SwiftUI update for each scroll sample.
@MainActor
final class StageScrollAnchorController: NSObject, ObservableObject {
    static let nearBottomEnterThreshold: CGFloat = 44
    static let nearBottomExitThreshold: CGFloat = 84
    static let prependSettleTimeout: TimeInterval = 0.35
    static let prependMinSettleWindow: TimeInterval = 0.08
    static let prependQuietFramesRequired: Int = 4

    struct ReadingAnchor {
        let rowId: String
        let intraRowOffset: CGFloat
        let initialRowY: CGFloat
    }

    /// Excluded from reading-anchor capture during history prepends (never anchor on sentinels or wave).
    static let nonContentRowIds: Set<String> = [
        "bottom_anchor",
        "stage_activity_wave",
        "top_anchor",
    ]

    /// Pure structural sentinels excluded from valid rendered-tail checks (`stage_activity_wave` IS a valid rendered tail).
    static let sentinelRowIds: Set<String> = [
        "bottom_anchor",
        "top_anchor",
    ]

    struct ActiveBottomSeek {
        let materialiseTail: () -> Void
        let startUptime: TimeInterval
        var deadlineUptime: TimeInterval
        var animatedUntilUptime: TimeInterval = 0
        var quietFrameCount: Int = 0
        var lastMaterialiseUptime: TimeInterval = 0
        var lastContentHeight: CGFloat
    }

    struct PendingBottomSeek {
        let animated: Bool
        let materialiseTail: () -> Void
    }

    struct ActivePrependRestore {
        let anchors: [ReadingAnchor]
        var resolvedAnchor: ReadingAnchor?
        var previousRowY: CGFloat?
        var didAttemptMount: Bool = false
        var survivingRows: (String) -> Bool
        var mountRow: (String) -> Void
        let startUptime: TimeInterval
        var deadlineUptime: TimeInterval
        var quietFrameCount: Int = 0
    }

    final class RowReference {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    weak var scrollView: UIScrollView?
    var activeOwnerToken: UInt64 = 0
    var activeOwnerSessionId: String?
    var attachedScrollViewSessionId: String?
    var panGestureProxy: StageScrollPanGestureProxy?
    private var contentOffsetObservation: NSKeyValueObservation?
    private var contentSizeObservation: NSKeyValueObservation?
    var rowViews: [String: RowReference] = [:]
    var lastObservedOffsetY: CGFloat = 0
    var isRestoringAnchor = false
    var activePrependRestore: ActivePrependRestore?
    var activeBottomSeek: ActiveBottomSeek?
    var pendingBottomSeek: PendingBottomSeek?
    var prependDisplayLink: CADisplayLink?
    private var bottomFollowTask: Task<Void, Never>?
    private var bottomFollowRetryTask: Task<Void, Never>?
    private var bottomFollowGeneration: UInt64 = 0
    private var pendingBottomFollow: ((Bool, UInt64) -> Void)?
    private var animateBottomFollow = false
    var lastOffsetChangeWasDownward = false
    private var lastBoundsHeight: CGFloat = 0
    private var isViewportCheckScheduled = false
    private var viewportCheckGeneration: UInt64 = 0
    private var prefetchCheckQueued = false
    private var deferredPrefetchPending = false
    private var deferredPrefetchWorkItem: DispatchWorkItem?
    private var lastOffsetSampleUptime: TimeInterval = 0
    private var smoothedSpeedPtsPerSec: Double = 0
    var interactionActive = false
    /// Strictly true only while actively touching/dragging (`.interacting`), NOT during `.decelerating`.
    var phaseActivelyDragging = false
    private var lastScrollInteractionTime: TimeInterval = 0
    var suppressBottomFollowUntilUptime: TimeInterval = 0
    var suppressBottomFollowIsExpansion = false
    var userJumpToBottomUntilUptime: TimeInterval = 0
    var lastReportedNearBottom: Bool = true
    private var lastReportedInteracting: Bool? = nil
    var lastReportedPinnedReleased: Bool = false
    private var lastReportedScrolledFromTop: Bool = false

    var isPullToRefreshActive: Bool = false

    /// Resting near the top after a load must not chain more requests.
    var needsFreshUpwardScrollToPrefetch = false
    var onNearBottomChanged: ((Bool, Bool) -> Void)?
    var canCheckPrefetch: (() -> Bool)?
    var onShouldCheckPrefetch: (() -> Void)?
    var onUserScrolledUp: (() -> Void)?
    var onContentHeightChanged: (() -> Void)?
    var onScrolledFromTopChanged: ((Bool) -> Void)?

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

    var currentBottomFollowGeneration: UInt64 {
        bottomFollowGeneration
    }

    var isUserScrollInteracting: Bool {
        if #available(iOS 18.0, *) { return interactionActive }
        return scrollView.map { $0.isDragging || $0.isDecelerating } ?? false
    }

    deinit {
        panGestureProxy?.detach()
        contentOffsetObservation?.invalidate()
        contentSizeObservation?.invalidate()
        prependDisplayLink?.invalidate()
        bottomFollowTask?.cancel()
        bottomFollowRetryTask?.cancel()
        deferredPrefetchWorkItem?.cancel()
        Task { @MainActor in
            OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(false)
        }
    }

    func markUserJumpToBottomInFlight(duration: TimeInterval = 0.34) {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, duration)
        if deadline > userJumpToBottomUntilUptime {
            userJumpToBottomUntilUptime = deadline
        }
        cancelBottomFollow()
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

    func maxBottomOffsetY(in sv: UIScrollView) -> CGFloat {
        let minY = -sv.adjustedContentInset.top
        return max(minY, sv.contentSize.height - sv.bounds.height + sv.adjustedContentInset.bottom)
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
        let panProxy = StageScrollPanGestureProxy(owner: self, gesture: scrollView.panGestureRecognizer)
        scrollView.panGestureRecognizer.addTarget(panProxy, action: #selector(StageScrollPanGestureProxy.handlePan(_:)))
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
        if interactionActive {
            OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(false)
        }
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
        if interactionActive {
            OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(false)
        }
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

    func isIndicatorScrubbing(in sv: UIScrollView) -> Bool {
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

    func rowFrame(_ view: UIView, in scrollView: UIScrollView) -> CGRect? {
        guard view.isDescendant(of: scrollView), view.bounds.height > 0 else { return nil }
        return view.convert(view.bounds, to: scrollView)
    }

    @discardableResult
    func applyAnchorOffset(_ offset: CGFloat, in scrollView: UIScrollView) -> Bool {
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
        if wasInteracting != interacting {
            OrbitDiagramOffscreenRasterizer.shared.setStageScrolling(interacting)
        }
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

    func panStateChanged(_ recognizer: UIPanGestureRecognizer) {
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
        let contentSizeDelta = previousHeight.map { sv.contentSize.height - $0 } ?? 0
        if activePrependRestore != nil {
            if isPullToRefreshActive || sv.refreshControl?.isRefreshing == true {
                cancelPrependRestore()
            } else {
                stepPrependAnchorRestore(
                    in: sv,
                    fromContentSizeChange: true,
                    contentSizeDelta: contentSizeDelta
                )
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
