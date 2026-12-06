import Combine
import QuartzCore
import SwiftUI
import UIKit

private struct StageTopChromeHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct StageBottomDockHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

private struct StageSessionKey: Hashable {
    let hostId: String?
    let agentId: String?
}

/// Tracks the native viewport without publishing a SwiftUI update for each scroll sample.
@MainActor
final class StageScrollAnchorController: NSObject, ObservableObject {
    private static let nearBottomEnterThreshold: CGFloat = 24
    private static let nearBottomExitThreshold: CGFloat = 64
    private static let prependSettleTimeout: TimeInterval = 0.35
    private static let prependMinSettleWindow: TimeInterval = 0.08
    private static let prependQuietFramesRequired: Int = 4

    private struct ReadingAnchor {
        let rowId: String
        let intraRowOffset: CGFloat
    }

    private struct ActivePrependRestore {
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
                    owner.handlePrependDisplayLinkTick()
                }
            } else {
                Task { @MainActor [weak owner] in
                    owner?.handlePrependDisplayLinkTick()
                }
            }
        }
    }

    weak var scrollView: UIScrollView?
    private var contentOffsetObservation: NSKeyValueObservation?
    private var contentSizeObservation: NSKeyValueObservation?
    private var rowViews: [String: RowReference] = [:]
    private var lastObservedOffsetY: CGFloat = 0
    private var isRestoringAnchor = false
    private var activePrependRestore: ActivePrependRestore?
    private var prependDisplayLink: CADisplayLink?
    private var bottomFollowTask: Task<Void, Never>?
    private var pendingBottomFollow: ((Bool) -> Void)?
    private var animateBottomFollow = false
    private var viewportCheckTask: Task<Void, Never>?
    private var prefetchCheckQueued = false
    private var interactionActive = false
    private var lastScrollInteractionTime: TimeInterval = 0
    private var lastReportedNearBottom: Bool = true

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

    func attach(to scrollView: UIScrollView) {
        guard self.scrollView !== scrollView else { return }
        detach()
        self.scrollView = scrollView
        lastObservedOffsetY = scrollView.contentOffset.y
        scrollView.panGestureRecognizer.addTarget(self, action: #selector(panStateChanged(_:)))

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
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleContentSizeDidChange(sv) }
            } else {
                Task { @MainActor [weak self, weak sv] in
                    guard let sv else { return }
                    self?.handleContentSizeDidChange(sv)
                }
            }
        }
        checkViewportAfterLayout()
    }

    func detach(ifMatching target: UIScrollView? = nil) {
        if let target, scrollView !== target { return }
        scrollView?.panGestureRecognizer.removeTarget(self, action: #selector(panStateChanged(_:)))
        contentOffsetObservation?.invalidate()
        contentOffsetObservation = nil
        contentSizeObservation?.invalidate()
        contentSizeObservation = nil
        viewportCheckTask?.cancel()
        viewportCheckTask = nil
        prefetchCheckQueued = false
        cancelPrependRestore()
        scrollView = nil
        lastReportedScrolledFromTop = false
        lastReportedNearBottom = true
    }

    func detachAllAndClearCallbacks() {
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
        cancelPrependRestore()
        rowViews.removeAll()
        needsFreshUpwardScrollToPrefetch = false
        prefetchCheckQueued = false
        interactionActive = false
        isPullToRefreshActive = false
        lastScrollInteractionTime = 0
        lastReportedNearBottom = true
        lastObservedOffsetY = scrollView?.contentOffset.y ?? 0
        if lastReportedScrolledFromTop {
            lastReportedScrolledFromTop = false
            onScrolledFromTopChanged?(false)
        }
    }

    func markPinnedToBottom() {
        lastReportedNearBottom = true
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
              sv.refreshControl?.isRefreshing != true,
              !sv.isDragging else { return }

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
            ensurePrependDisplayLink()
            return
        }

        let top = sv.contentOffset.y + sv.adjustedContentInset.top
        let bottom = sv.contentOffset.y + sv.bounds.height - sv.adjustedContentInset.bottom
        let anchors = rowViews.compactMap { id, reference -> ReadingAnchor? in
            guard let view = reference.view, let frame = rowFrame(view, in: sv),
                  frame.maxY > top, frame.minY < bottom else { return nil }
            return ReadingAnchor(rowId: id, intraRowOffset: top - frame.minY)
        }.sorted { $0.intraRowOffset > $1.intraRowOffset }
        guard !anchors.isEmpty else { return }

        cancelBottomFollow()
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
        ensurePrependDisplayLink()
    }

    private func ensurePrependDisplayLink() {
        guard prependDisplayLink == nil else { return }
        let proxy = DisplayLinkProxy(owner: self)
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.handleTick))
        proxy.displayLink = link
        link.add(to: .main, forMode: .common)
        prependDisplayLink = link
    }

    private func handlePrependDisplayLinkTick() {
        guard let sv = scrollView,
              let state = activePrependRestore,
              !isPullToRefreshActive,
              sv.refreshControl?.isRefreshing != true,
              !sv.isDragging else {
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

        if let current = state.resolvedAnchor, !state.survivingRows(current.rowId) {
            state.resolvedAnchor = nil
            state.previousRowY = nil
            state.didAttemptMount = false
        }
        if state.resolvedAnchor == nil {
            if let chosen = state.anchors.first(where: { state.survivingRows($0.rowId) }) {
                state.resolvedAnchor = chosen
                state.previousRowY = nil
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

        if !fromContentSizeChange {
            sv.layoutIfNeeded()
        }

        if rowViews[anchor.rowId]?.view.flatMap({ rowFrame($0, in: sv) }) == nil,
           !state.didAttemptMount,
           !fromContentSizeChange {
            state.didAttemptMount = true
            activePrependRestore = state
            isRestoringAnchor = true
            state.mountRow(anchor.rowId)
            sv.layoutIfNeeded()
            isRestoringAnchor = false
            guard scrollView === sv, activePrependRestore != nil else { return }
        }

        if let view = rowViews[anchor.rowId]?.view,
           let frame = rowFrame(view, in: sv) {
            let desiredY = state.previousRowY.map { sv.contentOffset.y + frame.minY - $0 }
                ?? (frame.minY + anchor.intraRowOffset - sv.adjustedContentInset.top)
            let moved = applyAnchorOffset(desiredY, in: sv)
            let rowShifted = state.previousRowY.map { abs(frame.minY - $0) > 0.5 } ?? false
            state.previousRowY = frame.minY
            if moved || rowShifted || fromContentSizeChange {
                state.quietFrameCount = 0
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
        prependDisplayLink?.invalidate()
        prependDisplayLink = nil
        activePrependRestore = nil
    }

    /// Coalesce sequence, row identity, and layout changes into one trailing follow.
    /// Updating the action while queued lets a continuous stream still follow periodically.
    func scheduleBottomFollow(animated: Bool, initial: Bool, action: @escaping (Bool) -> Void) {
        pendingBottomFollow = action
        animateBottomFollow = animateBottomFollow || animated
        guard bottomFollowTask == nil else { return }
        let sinceInteraction = ProcessInfo.processInfo.systemUptime - lastScrollInteractionTime
        let delay = animated ? 0.064 : max(0.064, 0.25 - sinceInteraction)
        let delayNanoseconds: UInt64 = initial ? 16_000_000 : UInt64(delay * 1_000_000_000)
        bottomFollowTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delayNanoseconds) } catch { return }
            guard let self else { return }
            let action = self.pendingBottomFollow
            let animated = self.animateBottomFollow
            self.bottomFollowTask = nil
            self.pendingBottomFollow = nil
            self.animateBottomFollow = false
            action?(animated)
        }
    }

    func cancelBottomFollow() {
        bottomFollowTask?.cancel()
        bottomFollowTask = nil
        pendingBottomFollow = nil
        animateBottomFollow = false
    }

    func markInteraction(_ interacting: Bool) {
        if interacting || interactionActive {
            lastScrollInteractionTime = ProcessInfo.processInfo.systemUptime
        }
        interactionActive = interacting
    }

    @objc private func panStateChanged(_ recognizer: UIPanGestureRecognizer) {
        if recognizer.state == .began { cancelPrependRestore() }
        checkViewportAfterLayout()
    }

    private func handleContentSizeDidChange(_ sv: UIScrollView) {
        guard scrollView === sv else { return }
        if activePrependRestore != nil {
            if isPullToRefreshActive || sv.refreshControl?.isRefreshing == true || sv.isDragging {
                cancelPrependRestore()
            } else {
                stepPrependAnchorRestore(in: sv, fromContentSizeChange: true)
            }
            checkViewportAfterLayout()
            return
        }
        onContentHeightChanged?()
        checkViewportAfterLayout()
    }

    private func handleContentOffsetDidChange(_ sv: UIScrollView) {
        guard scrollView === sv, !isRestoringAnchor else { return }
        let currentY = sv.contentOffset.y
        let movedUp = currentY < lastObservedOffsetY - 0.5
        lastObservedOffsetY = currentY
        let interacting = sv.isDragging || sv.isDecelerating
        if #unavailable(iOS 18.0) { markInteraction(interacting) }
        if movedUp && interacting {
            cancelBottomFollow()
            if sv.isDragging && activePrependRestore == nil { needsFreshUpwardScrollToPrefetch = false }
        }
        checkViewportAfterLayout(upwardScroll: movedUp && interacting)
    }

    func checkViewportAfterLayout(upwardScroll: Bool = false) {
        prefetchCheckQueued = prefetchCheckQueued || upwardScroll
        guard viewportCheckTask == nil else { return }
        viewportCheckTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.viewportCheckTask = nil
            let movedUp = self.prefetchCheckQueued
            self.prefetchCheckQueued = false
            guard let sv = self.scrollView else { return }
            let interacting = sv.isDragging || sv.isDecelerating
            if #unavailable(iOS 18.0), self.interactionActive != interacting {
                self.markInteraction(interacting)
            }
            if movedUp { self.onUserScrolledUp?() }
            let remaining = sv.contentSize.height + sv.adjustedContentInset.bottom - sv.contentOffset.y - sv.bounds.height
            let nearBottom = self.lastReportedNearBottom
                ? remaining <= Self.nearBottomExitThreshold
                : remaining <= Self.nearBottomEnterThreshold
            self.lastReportedNearBottom = nearBottom
            self.onNearBottomChanged?(nearBottom, interacting)
            if let onScrolledFromTopChanged = self.onScrolledFromTopChanged {
                let scrolledFromTop = (sv.contentOffset.y + sv.adjustedContentInset.top) > 4
                if scrolledFromTop != self.lastReportedScrolledFromTop {
                    self.lastReportedScrolledFromTop = scrolledFromTop
                    onScrolledFromTopChanged(scrolledFromTop)
                }
            }
            if movedUp,
               !self.isPullToRefreshActive,
               sv.refreshControl?.isRefreshing != true,
               !self.needsFreshUpwardScrollToPrefetch,
               sv.contentOffset.y + sv.adjustedContentInset.top <= sv.bounds.height,
               self.canCheckPrefetch?() == true {
                self.onShouldCheckPrefetch?()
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
        let view = Marker()
        view.isUserInteractionEnabled = false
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
        view.controller?.rowUnmounted(view.rowId, view: view)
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

    static func == (lhs: StageScrollViewBridge, rhs: StageScrollViewBridge) -> Bool {
        lhs.controller === rhs.controller
    }

    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.controller = controller
        view.onResolveScrollView = { [weak controller] sv in
            controller?.attach(to: sv)
        }
        return view
    }

    func updateUIView(_ uiView: BridgeView, context: Context) {
        if uiView.controller === controller,
           let resolved = uiView.resolvedScrollView,
           resolved.window != nil,
           controller.scrollView === resolved {
            return
        }
        uiView.controller = controller
        uiView.onResolveScrollView = { [weak controller] sv in
            controller?.attach(to: sv)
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
        weak var resolvedScrollView: UIScrollView?
        var onResolveScrollView: (@MainActor (UIScrollView) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            tryResolveScrollView()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            tryResolveScrollView()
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
    private let turnActions: StageTurnActions

    @Environment(\.orbitPalette) private var palette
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
    @State private var activeFindMatchIdx: Int = 0
    @State private var pendingScrollTargetTurnKey: String? = nil
    @State private var rewindRequest: OrbitRewindRequest? = nil
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil

    private let topHeaderInset: CGFloat
    private let onScrolledFromTopChanged: ((Bool) -> Void)?

    init(
        store: OrbitIosStore,
        topHeaderInset: CGFloat = 0,
        onScrolledFromTopChanged: ((Bool) -> Void)? = nil
    ) {
        self.store = store
        self.topHeaderInset = max(0, topHeaderInset)
        self.onScrolledFromTopChanged = onScrolledFromTopChanged
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self._isAutocompleteActive = State(initialValue: store.composerState.isAutocompleteActive)
        self._cachedFilteredLaunchpadProjects = State(initialValue: store.launchpadProjects)
        self.turnActions = StageTurnActions(store: store)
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
        let status: String?
        let hasBackgroundTasks: Bool
        let stepDisplayMode: OrbitStepDisplayMode
        let isPersonalAgentSession: Bool
    }

    private var rowProjectionInput: RowProjectionInput {
        let agent = store.activeAgent
        let running = agent?.isForegroundRunning == true && !turns.isEmpty
        return RowProjectionInput(
            running: running,
            status: running ? agent?.statusLabel : nil,
            hasBackgroundTasks: running && !(stageState.agentStage?.insights.backgroundTasks.isEmpty ?? true),
            stepDisplayMode: store.stepDisplayMode,
            isPersonalAgentSession: agent?.isPersonalRouter == true
        )
    }

    private func updateRowProjection(_ input: RowProjectionInput) {
        stageState.updateCachedFlattenedRows(
            isLatestTurnActive: input.running,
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
        return OrbitDockLayoutLogic.computeTrailingDockClearance(dockHeight: bottomDockHeight, veilHeight: 36)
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

    private func recomputeFindMatchingTurnKeys() {
        guard store.isStageFindBarVisible else {
            if !cachedFindMatchingTurnKeys.isEmpty { cachedFindMatchingTurnKeys = [] }
            activeFindMatchIdx = 0
            return
        }
        let q = store.stageFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            if !cachedFindMatchingTurnKeys.isEmpty { cachedFindMatchingTurnKeys = [] }
            activeFindMatchIdx = 0
            return
        }
        let next = turns.compactMap { turn -> String? in
            var haystack = ""
            if case let .userPrompt(_, _, text, displayText, slashDirective, _, _, _, _)? = turn.userPrompt {
                haystack.append(
                    OrbitAgentLogic.resolvedUserPromptText(
                        displayText: displayText,
                        slashDirective: slashDirective,
                        rawText: text
                    )
                )
            }
            if case let .assistantMessage(_, _, text, _, _, _)? = (turn.terminalReply ?? turn.lastAssistantReply) {
                haystack.append("\n" + text)
            }
            return haystack.lowercased().contains(q) ? turn.key : nil
        }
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
        !store.hosts.isEmpty || store.isStageFindBarVisible
    }

    var body: some View {
        ZStack(alignment: .top) {
            GeometryReader { stageGeo in
                let bottomClearance = trailingDockClearance
                let isDockVisible = showFloatingComposerDock && isComposerDockMounted

                ZStack(alignment: .bottom) {
                    stageContent(
                        topInset: effectiveTopInset,
                        bottomInset: bottomClearance
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if isDockVisible {
                        VStack(spacing: 0) {
                            // For active turn streams, `StageTurnStreamView` paints the 36pt feather veil
                            // directly beneath its Jump-to-Bottom FAB so scrolled rows dissolve smoothly
                            // while the glass FAB remains crisp above the veil.
                            if !isShowingTurnStream {
                                LinearGradient(
                                    colors: [featherVeilBaseColor.opacity(0.0), featherVeilBaseColor],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(height: 36)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            }

                            let viewportHeight = stageGeo.size.height
                            let budgets = OrbitDockLayoutLogic.allocateDockBudgets(
                                viewportHeight: viewportHeight,
                                composerHeight: composerHeight,
                                veilHeight: 36,
                                hasDecisions: StickyDecisionDock.hasContent(store: store),
                                hasPlanShelf: SessionPlanShelfView.hasContent(store: store),
                                isAutocompleteActive: isAutocompleteActive
                            )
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
                                OmniComposerView(
                                    store: store,
                                    autocompleteHeightLimit: budgets.autocompleteBudget
                                )
                            }
                            .background(
                                GeometryReader { dockGeo in
                                    Color.clear
                                        .preference(key: StageBottomDockHeightKey.self, value: dockGeo.size.height)
                                }
                            )
                            .background(featherVeilBaseColor.ignoresSafeArea(edges: .bottom))
                        }
                    }
                }
            }

            if hasTopPinnedChromeContainer {
                VStack(spacing: 0) {
                    if !store.hosts.isEmpty {
                        ConnectionStatusBannerView(store: store)
                        if !store.isShowingGlobalOverview && !store.isShowingPersonalAgentSetup {
                            if store.isActiveAgentPersonalAgent {
                                personalAgentAwayBanner
                            } else {
                                WorkspacePeerStripView(store: store)
                            }
                        }
                    }

                    if store.isStageFindBarVisible {
                        findInChatBar
                    }
                }
                .background(
                    GeometryReader { chromeGeo in
                        Color.clear
                            .preference(key: StageTopChromeHeightKey.self, value: chromeGeo.size.height)
                            .onAppear {
                                let clamped = hasTopPinnedChromeContainer ? max(0, chromeGeo.size.height) : 0
                                if abs(topChromeHeight - clamped) > 0.5 {
                                    var tx = Transaction()
                                    tx.disablesAnimations = true
                                    withTransaction(tx) { topChromeHeight = clamped }
                                }
                            }
                            .onChange(of: chromeGeo.size.height) { newHeight in
                                let clamped = hasTopPinnedChromeContainer ? max(0, newHeight) : 0
                                if abs(topChromeHeight - clamped) > 0.5 {
                                    var tx = Transaction()
                                    tx.disablesAnimations = true
                                    withTransaction(tx) { topChromeHeight = clamped }
                                }
                            }
                    }
                )
                .padding(.top, topHeaderInset)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas.ignoresSafeArea())
        .ignoresSafeArea(isForegroundModalActive ? SafeAreaRegions.keyboard : SafeAreaRegions(), edges: .bottom)
        .task(id: showFloatingComposerDock) {
            guard showFloatingComposerDock, !isComposerDockMounted else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            isComposerDockMounted = true
        }
        .onAppear {
            updateRowProjection(rowProjectionInput)
            updateHostDisplayNames(store.hosts)
            updateLivePermissionIds(store.cachedGlobalPendingDecisions)
            recomputeFilteredLaunchpadProjects()
            recomputeFindMatchingTurnKeys()
            publishDockHeight()
        }
        .onChange(of: rowProjectionInput, perform: updateRowProjection)
        .onReceive(store.composerState.$isAutocompleteActive.removeDuplicates()) { active in
            if isAutocompleteActive != active { isAutocompleteActive = active }
        }
        .onChange(of: store.hosts, perform: updateHostDisplayNames)
        .onChange(of: store.cachedGlobalPendingDecisions, perform: updateLivePermissionIds)
        .onChange(of: projectSearchQuery) { _ in
            recomputeFilteredLaunchpadProjects()
        }
        .onChange(of: store.launchpadProjects) { projects in
            if projects.count <= 8 && isProjectPickerPresented {
                isProjectPickerPresented = false
            }
            recomputeFilteredLaunchpadProjects()
        }
        .onChange(of: store.isStageFindBarVisible) { _ in
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
        }
        .onChange(of: store.stageFindQuery) { _ in
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
        }
        .onChange(of: sessionKey) { _ in
            activeFindMatchIdx = 0
            recomputeFindMatchingTurnKeys()
        }
        .onChange(of: stageState.agentStage?.revision) { _ in
            if store.isStageFindBarVisible {
                recomputeFindMatchingTurnKeys()
            }
        }
        .onChange(of: hasTopPinnedChromeContainer) { visible in
            if !visible && topChromeHeight != 0 {
                topChromeHeight = 0
            }
        }
        .onChange(of: store.selectedAgentId) { _ in
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: store.selectedHostId) { _ in
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: store.isShowingGlobalOverview) { _ in
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: store.isDraftNewSession) { _ in
            onScrolledFromTopChanged?(false)
        }
        .onChange(of: turns.isEmpty) { isEmpty in
            if isEmpty {
                onScrolledFromTopChanged?(false)
            }
        }
        .onDisappear {
            cancelOlderPrefetch()
            scrollController.detachAllAndClearCallbacks()
            topChromeHeight = 0
            bottomDockHeight = 0
            composerHeight = 0
            OrbitStageDockMetrics.shared.bottomDockHeight = 0
        }
        .onPreferenceChange(StageTopChromeHeightKey.self) { height in
            let nextHeight = hasTopPinnedChromeContainer ? max(0, height) : 0
            if abs(topChromeHeight - nextHeight) > 0.5 {
                topChromeHeight = nextHeight
            }
        }
        .onPreferenceChange(StageBottomDockHeightKey.self) { height in
            let nextHeight = showFloatingComposerDock ? height : 0
            if abs(bottomDockHeight - nextHeight) > 0.5 {
                bottomDockHeight = nextHeight
            }
        }
        .onPreferenceChange(StageComposerHeightKey.self) { height in
            let nextHeight = showFloatingComposerDock ? height : 0
            if abs(composerHeight - nextHeight) > 0.5 { composerHeight = nextHeight }
        }
        .onChange(of: bottomDockHeight) { _ in publishDockHeight() }
        .onChange(of: showFloatingComposerDock) { visible in
            if !visible {
                bottomDockHeight = 0
                composerHeight = 0
            }
            publishDockHeight()
        }
        .onChange(of: store.jumpToTurnKey) { turnKey in
            guard let turnKey else { return }
            store.jumpToTurnKey = nil
            pendingScrollTargetTurnKey = turnKey
        }
        .modifier(OrbitRewindConfirmationModifier(
            request: $rewindRequest,
            actions: turnActions
        ))
        .fullScreenCover(item: $imageGalleryPresentation) { presentation in
            AnyView(
                PromptImageGalleryView(
                    presentation: presentation,
                    reader: { hostId, cwd, path in
                        await turnActions.readWorkspaceFile(hostId: hostId, cwd: cwd, path: path)
                    },
                    onOpenFile: { path in
                        turnActions.openWorkspaceFiles(initialPath: path, line: nil)
                    },
                    onDismiss: {
                        imageGalleryPresentation = nil
                    }
                )
                .environment(\.orbitPalette, palette)
            )
        }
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
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 6)
        .background(palette.elevated)
        .overlay(alignment: .bottom) { OrbitHairline() }
    }

    private func activeEmptyOrHydratingState(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        GeometryReader { viewport in
            let centeredHeight = usesNativeScrollContentMargins
                ? max(0, viewport.size.height - topInset - bottomInset)
                : viewport.size.height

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
                        Image(systemName: "text.bubble")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Ready — send a message to continue"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Spacer(minLength: 24)
                }
                .padding(.top, topInset)
                .padding(.bottom, usesNativeScrollContentMargins ? 0 : bottomInset)
                .frame(maxWidth: .infinity, minHeight: centeredHeight)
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
        if OrbitStageDockMetrics.shared.bottomDockHeight != height {
            OrbitStageDockMetrics.shared.bottomDockHeight = height
        }
    }

    // MARK: - Row-Flattened Turn Stream

    private func cancelOlderPrefetch() {
        autoPrefetchTask?.cancel()
        autoPrefetchTask = nil
        autoPrefetchGeneration &+= 1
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

        autoPrefetchTask = Task { @MainActor [weak scrollController, store, stageState,
                                               autoPrefetchTask = $autoPrefetchTask,
                                               autoPrefetchGeneration = $autoPrefetchGeneration,
                                               isAutoPrefetchInFlight = $isAutoPrefetchInFlight] in
            defer {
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
                    localPageSize: 8,
                    remoteEventStep: 48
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
    private func stageContent(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        if store.isShowingPersonalAgentSetup && !store.hosts.isEmpty {
            AnyView(PersonalAgentSetupCardView(store: store, topHeaderInset: topInset))
        } else if store.isShowingGlobalOverview && !store.hosts.isEmpty {
            AnyView(GlobalOverviewView(store: store, topHeaderInset: topInset))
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
                expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                expandFirstStepByDefault: store.expandFirstStepByDefault,
                expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                livePendingPermissionIds: livePendingPermissionIds,
                hostDisplayNames: hostDisplayNames,
                delegatedPromptContext: delegatedPromptContext,
                topInset: topInset,
                bottomDockHeight: bottomDockHeight,
                trailingDockClearance: bottomInset,
                showBottomVeil: showFloatingComposerDock && isComposerDockMounted,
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
                onRequestRewind: { seq, promptText in
                    rewindRequest = OrbitRewindRequest(seq: seq, promptText: promptText)
                },
                onOpenImageGallery: { presentation in
                    imageGalleryPresentation = presentation
                },
                onScrolledFromTopChanged: onScrolledFromTopChanged
            )
        }
    }

    // MARK: - Unpaired Onboarding Zero-State

    private func unpairedZeroState(topInset: CGFloat, bottomInset: CGFloat) -> some View {
        VStack(spacing: OrbitSpacing.lg) {
            Spacer()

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

                Text(OrbitL10n.tr("Run `orbit pair` on your Mac or Linux workstation to stream agents over LAN or E2EE Relay."))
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

            Spacer()
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.top, topInset)
        .padding(.bottom, bottomInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            let centeredHeight = usesNativeScrollContentMargins
                ? max(0, geo.size.height - topInset - bottomInset)
                : geo.size.height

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
                .padding(.top, usesNativeScrollContentMargins ? 0 : topInset)
                .padding(.bottom, usesNativeScrollContentMargins ? OrbitSpacing.md : bottomInset + OrbitSpacing.md)
                .frame(minWidth: geo.size.width, minHeight: centeredHeight)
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
            .onChange(of: store.activeCwd) { nextCwd in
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
    let expandAllWorkGroupsByDefault: Bool
    let expandFirstStepByDefault: Bool
    let expandFirstTurnByDefault: Bool
    let livePendingPermissionIds: Set<String>
    let hostDisplayNames: [String: String]
    let delegatedPromptContext: StageDelegatedPromptContext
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
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void
    let onScrolledFromTopChanged: ((Bool) -> Void)?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let bottomAnchorId = "bottom_anchor"

    private var usesNativeScrollContentMargins: Bool {
        if #available(iOS 17.0, *) { return true }
        return false
    }

    private func showScrollToBottomPill(totalHeight: CGFloat) -> Bool {
        guard !wasPinnedToBottom else { return false }
        return OrbitDockLayoutLogic.computeScrollToBottomPillVisibility(
            hasRows: !stageState.cachedFlattenedRows.isEmpty,
            isBottomAnchorMounted: isBottomAnchorMounted,
            unobscuredViewportHeight: OrbitDockLayoutLogic.computeUnobscuredStageViewportHeight(
                totalHeight: totalHeight,
                dockHeight: trailingDockClearance
            ),
            minimumViewportHeight: 60
        )
    }

    var body: some View {
        let rows = stageState.cachedFlattenedRows
        let showLoadEarlierButton = stageState.effectiveHasOlderHistory && !stageState.isLoadingOlderTurns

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
                        rows: rows,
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
                        showLoadEarlierButton: showLoadEarlierButton,
                        topPadding: contentTopPadding,
                        bottomAnchorHeight: bottomAnchorHeight,
                        bottomAnchorId: bottomAnchorId,
                        actions: turnActions,
                        expansionStore: expansionStore,
                        scrollController: scrollController,
                        onLoadEarlier: {
                            onTriggerOlderPrefetch(true)
                        },
                        onRequestRewind: onRequestRewind,
                        onOpenImageGallery: onOpenImageGallery
                    )
                    .equatable()
                }
                .id(sessionKey)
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
                    configureScrollControllerCallbacks(proxy: proxy)
                    scrollToInitialPosition(proxy: proxy)
                }
                .onDisappear {
                    onCancelOlderPrefetch()
                    scrollController.detachAllAndClearCallbacks()
                }
                .onChange(of: outerGeo.size.height) { [previousHeight = outerGeo.size.height] height in
                    if height < previousHeight {
                        scheduleBottomFollow(proxy: proxy, animated: true)
                    }
                    scrollController.checkViewportAfterLayout()
                }
                .onChange(of: bottomDockHeight) { [previousHeight = bottomDockHeight] height in
                    if OrbitDockLayoutLogic.shouldRestoreBottomAnchorAfterDockGrowth(
                        wasPinnedToBottom: wasPinnedToBottom,
                        oldDockHeight: previousHeight,
                        newDockHeight: height
                    ) {
                        scheduleBottomFollow(proxy: proxy, animated: true)
                    }
                    scrollController.checkViewportAfterLayout()
                }
                .onReceive(stageState.$prependCommitVersion.removeDuplicates().dropFirst()) { _ in
                    restoreReadingAnchor(proxy: proxy)
                }
                .onReceive(stageState.$oldestLoadedSeq) { seq in
                    // Captures pre-layout anchor on delta/slice commits and handles full-read fallbacks
                    // that widen history without incrementing prependCommitVersion.
                    if seq > 0 && seq < stageState.oldestLoadedSeq {
                        restoreReadingAnchor(proxy: proxy)
                    }
                }
                .onChange(of: pendingScrollTargetTurnKey) { targetKey in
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
                .onChange(of: sessionKey) { _ in
                    onCancelOlderPrefetch()
                    expansionStore.reset()
                    scrollController.resetForSessionSwitch()
                    configureScrollControllerCallbacks(proxy: proxy)
                    scrollToInitialPosition(proxy: proxy)
                }
                .onChange(of: stageState.agentStage?.latestSeq) { _ in
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: rows.last?.id) { _ in
                    scheduleBottomFollow(proxy: proxy)
                }
                .onChange(of: isForegroundModalActive) { active in
                    if active { scrollController.cancelBottomFollow() }
                    else { scheduleBottomFollow(proxy: proxy) }
                }
                // Subtle canvas-matching bottom feather veil overlaid directly on the scrolling transcript
                // so messages dissolve smoothly into the floating composer dock without a dead layout gap.
                .overlay(alignment: .bottom) {
                    if showBottomVeil {
                        LinearGradient(
                            colors: [palette.canvas.opacity(0.0), palette.canvas],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 36)
                        .padding(.bottom, bottomDockHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                // Subtle non-layout-shifting top loading pill below floating header & pinned chrome (H-10)
                .overlay(alignment: .top) {
                    ZStack {
                        if stageState.isLoadingOlderTurns {
                            HStack(spacing: 6) {
                                OrbitSpinnerRingView(color: palette.primary, size: 13)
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
                            .padding(.top, topInset + OrbitSpacing.sm)
                            .transition(.move(edge: .top).combined(with: .opacity))
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("orbit.stage.loadingOlderSpinner")
                        }
                    }
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion),
                        value: stageState.isLoadingOlderTurns
                    )
                }
                // Desktop / Harmony Jump-to-Bottom Button (H-11):
                // 36x36pt Liquid Glass / translucent circle + 14pt arrow.down + concentric 32x32pt rotating arc,
                // centered inside an invisible 48x48pt touch target crisp above the 36pt feather veil.
                .overlay(alignment: .bottom) {
                    ZStack {
                        if shouldShowJumpToBottom {
                            StageJumpToBottomButton(
                                isRunning: isActiveAgentTurnBusy,
                                reduceMotion: reduceMotion
                            ) {
                                onHapticLight()
                                onClearKeepStageScrolledToTop()
                                wasPinnedToBottom = true
                                isBottomAnchorMounted = true
                                scrollController.markPinnedToBottom()
                                scrollController.cancelPrependRestore()
                                let anim: Animation? = reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)
                                withAnimation(anim) {
                                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                                }
                            }
                            .padding(.bottom, fabBottomPadding)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .accessibilityLabel(
                                isActiveAgentTurnBusy
                                    ? OrbitL10n.tr("Scroll to Streaming Output")
                                    : OrbitL10n.tr("Scroll to Latest Turn")
                            )
                        }
                    }
                    .animation(
                        OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion),
                        value: shouldShowJumpToBottom
                    )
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
        scrollController.onNearBottomChanged = { [isBottomAnchorMounted = $isBottomAnchorMounted,
                                                  wasPinnedToBottom = $wasPinnedToBottom,
                                                  getKeepStageScrolledToTop] nearBottom, interacting in
            if isBottomAnchorMounted.wrappedValue != nearBottom {
                isBottomAnchorMounted.wrappedValue = nearBottom
            }
            if getKeepStageScrolledToTop() {
                if wasPinnedToBottom.wrappedValue { wasPinnedToBottom.wrappedValue = false }
            } else if nearBottom && !interacting && !wasPinnedToBottom.wrappedValue {
                wasPinnedToBottom.wrappedValue = true
            }
        }
        scrollController.onContentHeightChanged = bottomFollowCallback(proxy: proxy, animated: false, initial: false)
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
        if shouldPin {
            scrollController.markPinnedToBottom()
            scheduleBottomFollow(proxy: proxy, initial: true)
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
            scrollController.scheduleBottomFollow(animated: animated, initial: initial) { [weak scrollController] animate in
                guard let scrollController, getCurrentSession() == scope,
                      wasPinnedToBottom.wrappedValue, !getKeepStageScrolledToTop(),
                      !isAutoPrefetchInFlight.wrappedValue, !stageState.isLoadingOlderTurns,
                      !getIsShowingGlobalOverview(), !isModalActiveCheck(), !scrollController.isUserScrollInteracting
                else { return }
                withAnimation(animate && !reduceMotion ? OrbitMotion.overlay : nil) {
                    proxy.scrollTo(bottomAnchorId, anchor: .bottom)
                }
            }
        }
    }
}

private struct StageFlattenedRowsList: View, Equatable {
    let rows: [StageDisplayRow]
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
    let showLoadEarlierButton: Bool
    let topPadding: CGFloat
    let bottomAnchorHeight: CGFloat
    let bottomAnchorId: String
    let actions: StageTurnActions
    let expansionStore: StageRowExpansionStore
    let scrollController: StageScrollAnchorController
    let onLoadEarlier: () -> Void
    let onRequestRewind: (UInt64, String) -> Void
    let onOpenImageGallery: (PromptImageGalleryPresentation) -> Void

    @Environment(\.orbitPalette) private var palette

    static func == (lhs: StageFlattenedRowsList, rhs: StageFlattenedRowsList) -> Bool {
        lhs.selectedHostId == rhs.selectedHostId
            && lhs.activeCwd == rhs.activeCwd
            && lhs.isHostOnline == rhs.isHostOnline
            && lhs.isActiveAgentTurnBusy == rhs.isActiveAgentTurnBusy
            && lhs.expandAllWorkGroupsByDefault == rhs.expandAllWorkGroupsByDefault
            && lhs.expandFirstStepByDefault == rhs.expandFirstStepByDefault
            && lhs.expandFirstTurnByDefault == rhs.expandFirstTurnByDefault
            && lhs.showLoadEarlierButton == rhs.showLoadEarlierButton
            && lhs.topPadding == rhs.topPadding
            && lhs.bottomAnchorHeight == rhs.bottomAnchorHeight
            && lhs.bottomAnchorId == rhs.bottomAnchorId
            && lhs.expansionStore === rhs.expansionStore
            && lhs.scrollController === rhs.scrollController
            && lhs.livePendingPermissionIds == rhs.livePendingPermissionIds
            && lhs.hostDisplayNames == rhs.hostDisplayNames
            && lhs.delegatedPromptContext == rhs.delegatedPromptContext
            && lhs.rows == rhs.rows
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

            if showLoadEarlierButton {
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

            Color.clear
                .frame(height: bottomAnchorHeight)
                .id(bottomAnchorId)
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .background(StageScrollViewBridge(controller: scrollController).equatable())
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

// MARK: - Desktop / Harmony 1:1 Jump-to-Bottom Button (H-11)

private struct StageJumpToBottomButton: View {
    let isRunning: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var rotationDegrees: Double = 0
    @State private var isSpinningActive: Bool = false

    private var shouldSpin: Bool {
        isRunning && !reduceMotion
    }

    private func stopSpinningImmediately() {
        isSpinningActive = false
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            rotationDegrees = 0
        }
    }

    private func syncSpinState() {
        if shouldSpin {
            guard !isSpinningActive else { return }
            isSpinningActive = true
            var reset = Transaction()
            reset.disablesAnimations = true
            withTransaction(reset) {
                rotationDegrees = 0
            }
            withAnimation(.linear(duration: 0.95).repeatForever(autoreverses: false)) {
                rotationDegrees = 360
            }
        } else {
            stopSpinningImmediately()
        }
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
                        fallbackShadowOpacity: palette.isDark ? 0.24 : 0.08
                    )

                if isRunning {
                    Circle()
                        .trim(from: 0.08, to: 0.72)
                        .stroke(
                            palette.primary,
                            style: StrokeStyle(lineWidth: 1.75, lineCap: .round)
                        )
                        .frame(width: 32, height: 32)
                        .rotationEffect(.degrees(shouldSpin ? rotationDegrees : 0))
                        .onAppear {
                            syncSpinState()
                        }
                        .onDisappear {
                            stopSpinningImmediately()
                        }
                        .onChange(of: shouldSpin) { _ in
                            syncSpinState()
                        }
                }

                Image(systemName: "arrow.down")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(StageJumpToBottomButtonStyle())
        .accessibilityIdentifier("orbit.stage.jumpToBottom")
    }
}

private struct StageScrollObserverModifier: ViewModifier {
    let controller: StageScrollAnchorController
    let onScrolledFromTopChanged: ((Bool) -> Void)?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollPhaseChange { _, phase in
                    controller.markInteraction(phase == .interacting || phase == .decelerating)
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
