import Combine
import SwiftUI
import UIKit

private struct StageBottomDockHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}

/// Tracks the native viewport without publishing a SwiftUI update for each scroll sample.
@MainActor
final class StageScrollAnchorController: NSObject, ObservableObject {
    private struct ReadingAnchor {
        let rowId: String
        let intraRowOffset: CGFloat
    }

    private final class RowReference {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    weak var scrollView: UIScrollView?
    private var contentOffsetObservation: NSKeyValueObservation?
    private var contentSizeObservation: NSKeyValueObservation?
    private var rowViews: [String: RowReference] = [:]
    private var lastObservedOffsetY: CGFloat = 0
    private var isRestoringAnchor = false
    private var prependRestoreTask: Task<Void, Never>?
    private var bottomFollowTask: Task<Void, Never>?
    private var pendingBottomFollow: ((Bool) -> Void)?
    private var animateBottomFollow = false
    private var viewportCheckTask: Task<Void, Never>?
    private var prefetchCheckQueued = false
    private var interactionActive = false
    private var lastScrollInteractionTime: TimeInterval = 0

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
        needsFreshUpwardScrollToPrefetch = false
        prefetchCheckQueued = false
        interactionActive = false
        lastScrollInteractionTime = 0
        lastObservedOffsetY = scrollView?.contentOffset.y ?? 0
        if lastReportedScrolledFromTop {
            lastReportedScrolledFromTop = false
            onScrolledFromTopChanged?(false)
        }
    }

    func rowMounted(_ id: String, view: UIView) {
        rowViews[id] = RowReference(view)
    }

    func rowUnmounted(_ id: String, view: UIView) {
        if rowViews[id]?.view === view { rowViews.removeValue(forKey: id) }
    }

    private func rowFrame(_ view: UIView, in scrollView: UIScrollView) -> CGRect? {
        guard view.isDescendant(of: scrollView), view.bounds.height > 0 else { return nil }
        return view.convert(view.bounds, to: scrollView)
    }

    /// Called by the committed head update before SwiftUI lays out the new rows.
    /// Measure surviving rows so a head splice may replace the first visible row.
    func restoreAfterCommittedPrepend(
        survivingRows: @escaping (String) -> Bool,
        mountRow: @escaping (String) -> Void
    ) {
        guard prependRestoreTask == nil, let sv = scrollView else { return }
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
        prependRestoreTask = Task { @MainActor [weak self, weak sv] in
            // Let the committed row identities and layout reach the ScrollView.
            do { try await Task.sleep(nanoseconds: 16_000_000) } catch { return }
            guard let self, let sv, self.scrollView === sv else { return }
            defer {
                if !Task.isCancelled { self.prependRestoreTask = nil }
            }
            guard let anchor = anchors.first(where: { survivingRows($0.rowId) }) else { return }
            sv.layoutIfNeeded()
            if self.rowViews[anchor.rowId]?.view.flatMap({ self.rowFrame($0, in: sv) }) == nil {
                self.isRestoringAnchor = true
                mountRow(anchor.rowId)
                sv.layoutIfNeeded()
                self.isRestoringAnchor = false
            }

            // A lazy stack can refine its estimates as the anchored row mounts.
            // Only correct movement of that row, including its partial visibility.
            var previousRowY: CGFloat?
            for _ in 0..<4 {
                if let view = self.rowViews[anchor.rowId]?.view,
                   let frame = self.rowFrame(view, in: sv) {
                    let desiredY = previousRowY.map { sv.contentOffset.y + frame.minY - $0 }
                        ?? (frame.minY + anchor.intraRowOffset - sv.adjustedContentInset.top)
                    self.applyAnchorOffset(desiredY, in: sv)
                    previousRowY = frame.minY
                }
                do { try await Task.sleep(nanoseconds: 16_000_000) } catch { return }
                sv.layoutIfNeeded()
            }
            self.checkViewportAfterLayout()
        }
    }

    private func applyAnchorOffset(_ offset: CGFloat, in scrollView: UIScrollView) {
        let minY = -scrollView.adjustedContentInset.top
        let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        let y = min(maxY, max(minY, offset))
        guard abs(y - scrollView.contentOffset.y) > 0.5 else { return }
        isRestoringAnchor = true
        lastObservedOffsetY = y
        scrollView.contentOffset = CGPoint(x: scrollView.contentOffset.x, y: y)
        isRestoringAnchor = false
    }

    func cancelPrependRestore() {
        prependRestoreTask?.cancel()
        prependRestoreTask = nil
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
            if sv.isDragging && prependRestoreTask == nil { needsFreshUpwardScrollToPrefetch = false }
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
            self.onNearBottomChanged?(remaining <= 8, interacting)
            if let onScrolledFromTopChanged = self.onScrolledFromTopChanged {
                let scrolledFromTop = (sv.contentOffset.y + sv.adjustedContentInset.top) > 4
                if scrolledFromTop != self.lastReportedScrolledFromTop {
                    self.lastReportedScrolledFromTop = scrolledFromTop
                    onScrolledFromTopChanged(scrolledFromTop)
                }
            }
            if movedUp,
               !self.needsFreshUpwardScrollToPrefetch,
               sv.contentOffset.y + sv.adjustedContentInset.top <= sv.bounds.height,
               self.canCheckPrefetch?() == true {
                self.onShouldCheckPrefetch?()
            }
        }
    }
}

private struct StageRowPositionMarker: UIViewRepresentable {
    let rowId: String
    let controller: StageScrollAnchorController

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: Marker, context: Context) {
        if view.rowId != rowId {
            view.controller?.rowUnmounted(view.rowId, view: view)
            view.rowId = rowId
        }
        view.controller = controller
        if view.window != nil { controller.rowMounted(rowId, view: view) }
    }

    static func dismantleUIView(_ view: Marker, coordinator: ()) {
        view.controller?.rowUnmounted(view.rowId, view: view)
    }

    final class Marker: UIView {
        var rowId = ""
        weak var controller: StageScrollAnchorController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                controller?.rowMounted(rowId, view: self)
            } else {
                controller?.rowUnmounted(rowId, view: self)
            }
        }
    }
}

private struct StageScrollViewBridge: UIViewRepresentable {
    let controller: StageScrollAnchorController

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
    @State private var bottomDockHeight: CGFloat = 0
    @State private var isComposerDockMounted = false
    @State private var composerHeight: CGFloat = 0
    @State private var isAutocompleteActive: Bool
    @State private var isPlanEditorPresented = false
    @State private var hostDisplayNames: [String: String] = [:]
    @State private var livePendingPermissionIds: Set<String> = []
    @State private var isProjectPickerPresented: Bool = false
    @State private var isWorkspacePickerPresented: Bool = false
    @State private var isHostPickerPresented: Bool = false
    @State private var isEnvironmentPickerPresented: Bool = false
    @State private var projectSearchQuery: String = ""
    @State private var activeFindMatchIdx: Int = 0
    @State private var pendingScrollTargetTurnKey: String? = nil
    @State private var rewindRequest: OrbitRewindRequest? = nil
    @State private var imageGalleryPresentation: PromptImageGalleryPresentation? = nil

    private let onScrolledFromTopChanged: ((Bool) -> Void)?

    init(store: OrbitIosStore, onScrolledFromTopChanged: ((Bool) -> Void)? = nil) {
        self.store = store
        self.onScrolledFromTopChanged = onScrolledFromTopChanged
        self._stageState = ObservedObject(wrappedValue: store.stageState)
        self._isAutocompleteActive = State(initialValue: store.composerState.isAutocompleteActive)
        self.turnActions = StageTurnActions(store: store)
    }

    private let bottomAnchorId = "bottom_anchor"

    private var turns: [FfiStageTurn] {
        stageState.agentStage?.turns ?? []
    }

    private struct RowProjectionInput: Equatable {
        let running: Bool
        let status: String?
        let hasBackgroundTasks: Bool
        let coalesceExploration: Bool
        let isPersonalAgentSession: Bool
    }

    private var rowProjectionInput: RowProjectionInput {
        let agent = store.activeAgent
        let running = agent?.isForegroundRunning == true && !turns.isEmpty
        return RowProjectionInput(
            running: running,
            status: running ? agent?.statusLabel : nil,
            hasBackgroundTasks: running && !(stageState.agentStage?.insights.backgroundTasks.isEmpty ?? true),
            coalesceExploration: store.coalesceExploration,
            isPersonalAgentSession: agent?.isPersonalRouter == true
        )
    }

    private func updateRowProjection(_ input: RowProjectionInput) {
        stageState.updateCachedFlattenedRows(
            isLatestTurnActive: input.running,
            agentStatusLabel: input.status,
            hasLiveBackgroundTasks: input.hasBackgroundTasks,
            coalesceExploration: input.coalesceExploration,
            isPersonalAgentSession: input.isPersonalAgentSession
        )
    }

    private struct SessionKey: Hashable {
        let hostId: String?
        let agentId: String?
    }

    private var sessionKey: SessionKey {
        SessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
    }

    private var trailingDockClearance: CGFloat {
        guard showFloatingComposerDock && isComposerDockMounted else { return 0 }
        return OrbitDockLayoutLogic.computeTrailingDockClearance(dockHeight: bottomDockHeight, veilHeight: 36)
    }

    private var bottomScrollTargetId: String {
        bottomAnchorId
    }

    private var showFloatingComposerDock: Bool {
        !store.isShowingGlobalOverview && (!store.hosts.isEmpty || store.hasDemoStageOverlay || store.isDemoChatMode)
    }

    /// Keyboard avoidance guard (H-61): when a foreground sheet, full-screen cover (Settings /
    /// Automations / Camera / Gallery), inspector, or popover owns the keyboard, insulate
    /// background Stage from spurious scroll jumps or keyboard resize.
    private var isForegroundModalActive: Bool {
        foregroundModalCheck()()
    }

    private func foregroundModalCheck() -> () -> Bool {
        { [store, rewindRequest = _rewindRequest, imageGalleryPresentation = _imageGalleryPresentation,
           isPlanEditorPresented = _isPlanEditorPresented, isProjectPickerPresented = _isProjectPickerPresented,
           isWorkspacePickerPresented = _isWorkspacePickerPresented, isHostPickerPresented = _isHostPickerPresented,
           isEnvironmentPickerPresented = _isEnvironmentPickerPresented] in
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
                || isWorkspacePickerPresented.wrappedValue
                || isHostPickerPresented.wrappedValue
                || isEnvironmentPickerPresented.wrappedValue
        }
    }

    /// Canvas-matching feather veil (H-19), aligned dynamically with `palette.canvas`
    /// across Light (`#FCFCFE`), Graphite Dark (`#17181E`), and Pure OLED (`#000000`).
    private var featherVeilBaseColor: Color {
        palette.canvas
    }

    private var findMatchingTurnKeys: [String] {
        let q = store.stageFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return turns.compactMap { turn in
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
    }

    private func showScrollToBottomPill(totalHeight: CGFloat) -> Bool {
        OrbitDockLayoutLogic.computeScrollToBottomPillVisibility(
            hasRows: !stageState.cachedFlattenedRows.isEmpty,
            isBottomAnchorMounted: isBottomAnchorMounted,
            unobscuredViewportHeight: OrbitDockLayoutLogic.computeUnobscuredStageViewportHeight(
                totalHeight: totalHeight, dockHeight: trailingDockClearance
            ),
            minimumViewportHeight: 60
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if !store.hosts.isEmpty {
                ConnectionStatusBannerView(store: store)
                if !store.isShowingGlobalOverview {
                    WorkspacePeerStripView(store: store)
                }
            }

            if store.isStageFindBarVisible {
                findInChatBar
            }

            GeometryReader { stageGeo in
                VStack(spacing: 0) {
                    stageContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    // Floating Composer Dock with canvas-matching RGB feather veil (H-19)
                    if showFloatingComposerDock && isComposerDockMounted {
                        LinearGradient(
                            colors: [featherVeilBaseColor.opacity(0.0), featherVeilBaseColor],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 36)
                        .allowsHitTesting(false)

                        let viewportHeight = stageGeo.size.height
                        let budgets = OrbitDockLayoutLogic.allocateDockBudgets(
                            viewportHeight: viewportHeight, composerHeight: composerHeight, veilHeight: 36,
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
            publishDockHeight()
        }
        .onChange(of: rowProjectionInput, perform: updateRowProjection)
        .onReceive(store.composerState.$isAutocompleteActive.removeDuplicates()) { active in
            if isAutocompleteActive != active { isAutocompleteActive = active }
        }
        .onChange(of: store.hosts, perform: updateHostDisplayNames)
        .onChange(of: store.cachedGlobalPendingDecisions, perform: updateLivePermissionIds)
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
            bottomDockHeight = 0
            composerHeight = 0
            OrbitStageDockMetrics.shared.bottomDockHeight = 0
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
        let matches = findMatchingTurnKeys
        return HStack(spacing: OrbitSpacing.xs) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(OrbitTypography.iconMicro)
                    .foregroundStyle(palette.fgMuted)
                TextField(OrbitL10n.tr("Find in conversation…"), text: $store.stageFindQuery)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if !store.stageFindQuery.isEmpty {
                    Text(matches.isEmpty ? "0" : "\(min(activeFindMatchIdx + 1, matches.count))/\(matches.count)")
                        .font(OrbitTypography.meta(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            Button {
                guard !matches.isEmpty else { return }
                activeFindMatchIdx = (activeFindMatchIdx - 1 + matches.count) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.up")
                    .font(OrbitTypography.iconMicro)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)

            Button {
                guard !matches.isEmpty else { return }
                activeFindMatchIdx = (activeFindMatchIdx + 1) % matches.count
                pendingScrollTargetTurnKey = matches[activeFindMatchIdx]
            } label: {
                Image(systemName: "chevron.down")
                    .font(OrbitTypography.iconMicro)
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.isEmpty)

            Button {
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
        }
        .padding(.horizontal, OrbitSpacing.lg)
        .padding(.vertical, 6)
        .background(palette.elevated)
        .overlay(alignment: .bottom) { OrbitHairline() }
    }

    private var activeEmptyOrHydratingState: some View {
        GeometryReader { viewport in
            ScrollView {
                VStack(spacing: OrbitSpacing.md) {
                    Spacer(minLength: 24)
                    if stageState.isStageHydrating {
                        OrbitSpinnerRingView(color: palette.primary, size: 22)
                        Text(OrbitL10n.tr("Loading conversation…"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    } else if let err = stageState.activeStageLoadError, !err.isEmpty {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.warning)
                        Text(err)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                        Button(OrbitL10n.tr("Retry")) {
                            if let hid = store.selectedHostId, let aid = store.selectedAgentId {
                                store.reloadAgentStage(hostId: hid, agentId: aid)
                            }
                        }
                        .font(OrbitTypography.subhead(.semibold))
                        .foregroundStyle(palette.primary)
                    } else {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitL10n.tr("Ready — send a message to continue"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgSecondary)
                    }
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func updateHostDisplayNames(_ hosts: [FfiHostCard]) {
        hostDisplayNames = Dictionary(
            hosts.map { ($0.hostId, $0.displayName.isEmpty ? $0.hostname : $0.displayName) },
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

    private func olderAutoPrefetchCallback(canPrefetch: @escaping () -> Bool) -> () -> Void {
        { [weak scrollController, store, stageState,
           autoPrefetchTask = $autoPrefetchTask, autoPrefetchGeneration = $autoPrefetchGeneration,
           isAutoPrefetchInFlight = $isAutoPrefetchInFlight, wasPinnedToBottom = $wasPinnedToBottom,
           isBottomAnchorMounted = $isBottomAnchorMounted] in
            guard canPrefetch() else { return }

            autoPrefetchTask.wrappedValue?.cancel()
            autoPrefetchGeneration.wrappedValue &+= 1
            let myGen = autoPrefetchGeneration.wrappedValue
            let capturedSession = SessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
            isAutoPrefetchInFlight.wrappedValue = true
            wasPinnedToBottom.wrappedValue = false
            isBottomAnchorMounted.wrappedValue = false

            autoPrefetchTask.wrappedValue = Task { @MainActor in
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
    }

    @ViewBuilder
    private var stageContent: some View {
        if store.isShowingGlobalOverview && !store.hosts.isEmpty {
            AnyView(GlobalOverviewView(store: store))
        } else if !store.isCoreReady && !store.hasDemoStageOverlay && !store.isDemoChatMode {
            VStack {
                Spacer()
                OrbitSpinnerRingView(color: palette.primary, size: 22)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.hosts.isEmpty && !store.hasDemoStageOverlay && !store.isDemoChatMode {
            unpairedZeroState
        } else if store.isDraftNewSession && turns.isEmpty {
            newSessionZeroState
        } else if turns.isEmpty {
            activeEmptyOrHydratingState
        } else {
            turnStreamScrollView
        }
    }

    private var turnStreamScrollView: some View {
        let rows = stageState.cachedFlattenedRows
        let hostOnline = store.activeHost.map(isHostOnline(_:)) ?? true
        let hostId = store.selectedHostId
        let isTurnBusy = store.isActiveAgentTurnBusy

        return GeometryReader { outerGeo in
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows, id: \.id) { row in
                            StageDisplayRowView(
                                row: row,
                                activeCwd: store.activeCwd,
                                selectedHostId: hostId,
                                isHostOnline: hostOnline,
                                isActiveAgentTurnBusy: isTurnBusy,
                                expandAllWorkGroupsByDefault: store.expandAllWorkGroupsByDefault,
                                expandFirstStepByDefault: store.expandFirstStepByDefault,
                                expandFirstTurnByDefault: store.expandFirstTurnByDefault,
                                isPermissionLive: row.permissionContext.map { context in
                                    let host = context.childHostId ?? hostId ?? ""
                                    return livePendingPermissionIds.contains(
                                        "\(host)::\(context.childAgentId)::\(context.permissionRequestId)"
                                    )
                                } ?? false,
                                hostName: row.isPersonalAgentReport && hostDisplayNames.count > 1
                                    ? (row.reportSourceHostId ?? hostId).flatMap { hostDisplayNames[$0] }
                                    : nil,
                                actions: turnActions,
                                expansionStore: expansionStore,
                                onRequestRewind: { seq, promptText in
                                    rewindRequest = OrbitRewindRequest(seq: seq, promptText: promptText)
                                },
                                onOpenImageGallery: { presentation in
                                    imageGalleryPresentation = presentation
                                }
                            )
                            .equatable()
                            .id(row.id)
                            .background(StageRowPositionMarker(rowId: row.id, controller: scrollController))
                        }

                        Color.clear
                            .frame(height: OrbitSpacing.sm)
                            .id(bottomAnchorId)
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.top, OrbitSpacing.md)
                    .background(StageScrollViewBridge(controller: scrollController))
                }
                .id(sessionKey)
                .modifier(
                    StageScrollObserverModifier(
                        controller: scrollController,
                        onScrolledFromTopChanged: onScrolledFromTopChanged
                    )
                )
                .frame(width: outerGeo.size.width, height: outerGeo.size.height)
                .clipped()
                .accessibilityIdentifier("orbit.stage.scrollView")
                .orbitSoftScrollEdgeEffect()
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await store.pullToRefreshStage()
                }
                .onAppear {
                    configureScrollControllerCallbacks(proxy: proxy)
                    scrollToInitialPosition(proxy: proxy)
                }
                .onDisappear {
                    cancelOlderPrefetch()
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
                .onReceive(stageState.$windowStartTurnIndex) { start in
                    if start < stageState.windowStartTurnIndex { restoreReadingAnchor(proxy: proxy) }
                }
                .onReceive(stageState.$oldestLoadedSeq) { seq in
                    // A full-read fallback can widen history without incrementing prependCommitVersion.
                    if seq > 0 && seq < stageState.oldestLoadedSeq { restoreReadingAnchor(proxy: proxy) }
                }
                .onChange(of: pendingScrollTargetTurnKey) { targetKey in
                    guard let key = targetKey else { return }
                    pendingScrollTargetTurnKey = nil
                    wasPinnedToBottom = false
                    scrollController.cancelBottomFollow()
                    scrollController.cancelPrependRestore()
                    let targetRowId = OrbitStageRowBuilder.firstRowId(forTurnKey: key, in: rows) ?? key
                    let anim: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)
                    withAnimation(anim) {
                        proxy.scrollTo(targetRowId, anchor: .center)
                    }
                }
                .onChange(of: sessionKey) { _ in
                    cancelOlderPrefetch()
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
                // Subtle non-layout-shifting top loading spinner in safe top inset (H-10)
                .overlay(alignment: .top) {
                    if stageState.isLoadingOlderTurns {
                        HStack(spacing: 6) {
                            OrbitSpinnerRingView(color: palette.primary, size: 13)
                            Text(OrbitL10n.tr("Loading earlier messages…"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 28)
                        .background(palette.elevated.opacity(0.95), in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5))
                        .shadow(color: Color.black.opacity(palette.isDark ? 0.24 : 0.08), radius: 8, y: 2)
                        .padding(.top, OrbitSpacing.sm)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("orbit.stage.loadingOlderSpinner")
                    }
                }
                // Desktop / Harmony 1:1 Jump-to-Bottom Button (H-11):
                // 32x32pt raised circle + 16pt arrow.down + concentric 28x28pt rotating arc while running,
                // centered inside an invisible 48x48pt touch target.
                .overlay(alignment: .bottom) {
                    if showScrollToBottomPill(totalHeight: outerGeo.size.height + trailingDockClearance) {
                        StageJumpToBottomButton(
                            isRunning: store.isActiveAgentTurnBusy,
                            reduceMotion: reduceMotion
                        ) {
                            store.hapticLight()
                            store.keepStageScrolledToTop = false
                            wasPinnedToBottom = true
                            scrollController.cancelPrependRestore()
                            let anim: Animation? = reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)
                            withAnimation(anim) {
                                proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                            }
                        }
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .accessibilityLabel(
                            store.isActiveAgentTurnBusy
                                ? OrbitL10n.tr("Scroll to Streaming Output")
                                : OrbitL10n.tr("Scroll to Latest Turn")
                        )
                    }
                }
                .clipped()
            }
        }
    }

    private func configureScrollControllerCallbacks(proxy: ScrollViewProxy) {
        // Capture the state bindings directly so the installed callbacks do not own the Stage view.
        let canPrefetch = { [weak scrollController, store, stageState,
                             isAutoPrefetchInFlight = $isAutoPrefetchInFlight] in
            guard let scrollController else { return false }
            return stageState.effectiveHasOlderHistory
                && !stageState.isLoadingOlderTurns
                && !isAutoPrefetchInFlight.wrappedValue
                && !scrollController.needsFreshUpwardScrollToPrefetch
                && !store.keepStageScrolledToTop
        }
        scrollController.canCheckPrefetch = canPrefetch
        scrollController.onShouldCheckPrefetch = olderAutoPrefetchCallback(canPrefetch: canPrefetch)
        scrollController.onUserScrolledUp = { [wasPinnedToBottom = $wasPinnedToBottom] in
            wasPinnedToBottom.wrappedValue = false
        }
        scrollController.onNearBottomChanged = { [store, isBottomAnchorMounted = $isBottomAnchorMounted,
                                                  wasPinnedToBottom = $wasPinnedToBottom] nearBottom, interacting in
            if isBottomAnchorMounted.wrappedValue != nearBottom { isBottomAnchorMounted.wrappedValue = nearBottom }
            if store.keepStageScrolledToTop {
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
              let stage = stageState.agentStage,
              stage.hostId == store.selectedHostId,
              stage.agent?.agentId == store.selectedAgentId else { return }
        let scope = sessionKey
        scrollController.restoreAfterCommittedPrepend(
            survivingRows: { [store, stageState] rowId in
                store.selectedHostId == scope.hostId && store.selectedAgentId == scope.agentId
                    && stageState.cachedRowIndexById[rowId] != nil
            },
            mountRow: { proxy.scrollTo($0, anchor: .top) }
        )
    }

    private func scrollToInitialPosition(proxy: ScrollViewProxy) {
        wasPinnedToBottom = !store.keepStageScrolledToTop
        if wasPinnedToBottom {
            scheduleBottomFollow(proxy: proxy, initial: true)
        } else if let first = stageState.cachedFlattenedRows.first {
            proxy.scrollTo(first.id, anchor: .top)
        }
    }

    private func scheduleBottomFollow(proxy: ScrollViewProxy, animated: Bool = false, initial: Bool = false) {
        bottomFollowCallback(proxy: proxy, animated: animated, initial: initial)()
    }

    private func bottomFollowCallback(proxy: ScrollViewProxy, animated: Bool, initial: Bool) -> () -> Void {
        { [weak scrollController, store, stageState, reduceMotion, bottomScrollTargetId,
           wasPinnedToBottom = $wasPinnedToBottom, isAutoPrefetchInFlight = $isAutoPrefetchInFlight,
           isModalActive = foregroundModalCheck()] in
            guard let scrollController, wasPinnedToBottom.wrappedValue,
                  !store.keepStageScrolledToTop, !isAutoPrefetchInFlight.wrappedValue else { return }
            let scope = SessionKey(hostId: store.selectedHostId, agentId: store.selectedAgentId)
            scrollController.scheduleBottomFollow(animated: animated, initial: initial) { [weak scrollController] animate in
                guard let scrollController, store.selectedHostId == scope.hostId, store.selectedAgentId == scope.agentId,
                      wasPinnedToBottom.wrappedValue, !store.keepStageScrolledToTop,
                      !isAutoPrefetchInFlight.wrappedValue, !stageState.isLoadingOlderTurns,
                      !store.isShowingGlobalOverview, !isModalActive(), !scrollController.isUserScrollInteracting
                else { return }
                withAnimation(animate && !reduceMotion ? OrbitMotion.overlay : nil) {
                    proxy.scrollTo(bottomScrollTargetId, anchor: .bottom)
                }
            }
        }
    }

    // MARK: - Unpaired Onboarding Zero-State

    private var unpairedZeroState: some View {
        VStack(spacing: OrbitSpacing.lg) {
            Spacer()

            VStack(spacing: OrbitSpacing.sm) {
                Image(systemName: "network")
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.primary)
                    .frame(width: 48, height: 48)
                    .background(palette.primary.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Text(OrbitL10n.tr("Pair Your First Host"))
                    .font(OrbitTypography.title)
                    .foregroundStyle(palette.fgPrimary)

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
                        Text("Scan QR Code")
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
                            Text("Paste Pairing URI")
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

    private func isHostOnline(_ host: FfiHostCard) -> Bool {
        switch host.connectionState {
        case .onlineDirect, .onlineRelay:
            return true
        case .connectingDirect, .connectingRelay, .disconnected:
            return false
        }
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
        guard store.draftUseWorktree else { return "Local" }
        if let nestedPath = store.draftWorktreeRepoPath, !nestedPath.isEmpty {
            return "Worktree · \(OrbitFormatters.shortPath(nestedPath))"
        }
        return "Worktree"
    }

    private var draftSelectedWorkspaceTitle: String {
        if let wsId = store.draftWorkspaceId,
           let ws = store.activeProjectCuratedWorkspaces.first(where: { $0.workspaceId == wsId }) {
            return ws.title
        }
        return "Unassigned"
    }

    private var newSessionZeroState: some View {
        GeometryReader { geo in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: OrbitSpacing.xl)

                    Text("What would you like to build?")
                        .font(.system(size: 23, weight: .medium, design: .default))
                        .tracking(-0.35)
                        .foregroundStyle(palette.fgPrimary)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .minimumScaleFactor(0.84)

                    // Compact Contextual Readiness Pills: [Project ▾] [Workspace ▾] [Host ▾] [Local / Worktree ▾]
                    launchpadReadinessPillsRow
                        .padding(.top, 14)

                    // Quiet single-line Git branch or host connection caption
                    if let host = store.activeHost, !isHostOnline(host) {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(palette.connectionColor(host.connectionState))
                                .frame(width: 6, height: 6)
                            Text("\(OrbitFormatters.compactTopBarConnectionLabel(for: host)) · \(host.displayName)")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                        }
                        .padding(.top, 10)
                    } else if let branch = store.activeGitBranch, !branch.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text(store.draftUseWorktree ? "Worktree from \(branch)" : branch)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.top, 10)
                    } else if !isActiveFolderGitRepo {
                        let nestedCount = activeNestedGitRepos.count
                        Text(nestedCount == 0
                            ? "Local folder (not a Git repo)"
                            : "Multi-repo folder · \(nestedCount) nested Git \(nestedCount == 1 ? "repo" : "repos")")
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .padding(.top, 10)
                    }

                    Spacer(minLength: OrbitSpacing.xl)
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.bottom, OrbitSpacing.xl)
                .frame(minWidth: geo.size.width, minHeight: geo.size.height)
            }
            .orbitSoftScrollEdgeEffect()
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await store.pullToRefreshStage()
            }
        }
    }

    private var launchpadReadinessPillsRow: some View {
        OrbitFlowLayout(spacing: OrbitSpacing.sm, rowSpacing: OrbitSpacing.xs + 2, alignment: .center) {
            Button {
                store.hapticLight()
                projectSearchQuery = ""
                isProjectPickerPresented.toggle()
            } label: {
                launchpadPillLabel {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text(activeProjectLabel)
                        .font(OrbitTypography.subhead(.medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.fgMuted)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Project: \(activeProjectLabel)")
            .orbitCompactPopover(
                isPresented: $isProjectPickerPresented,
                arrowEdge: .top,
                palette: palette
            ) {
                projectPickerPopover
            }

            if store.isDraftNewSession && !store.activeProjectCuratedWorkspaces.isEmpty {
                Button {
                    store.hapticLight()
                    isWorkspacePickerPresented.toggle()
                } label: {
                    launchpadPillLabel {
                        Image(systemName: store.draftWorkspaceId != nil ? "square.stack.3d.up" : "tray")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(store.draftWorkspaceId != nil ? palette.accentViolet : palette.fgSecondary)
                        Text(draftSelectedWorkspaceTitle)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Workspace: \(draftSelectedWorkspaceTitle)")
                .orbitCompactPopover(
                    isPresented: $isWorkspacePickerPresented,
                    arrowEdge: .top,
                    palette: palette
                ) {
                    draftWorkspacePickerPopover
                }
            }

            if store.hosts.count > 1, let activeHost = store.activeHost {
                Button {
                    store.hapticLight()
                    isHostPickerPresented.toggle()
                } label: {
                    launchpadPillLabel {
                        Circle()
                            .fill(palette.connectionColor(activeHost.connectionState))
                            .frame(width: 6, height: 6)
                        Text(activeHost.displayName)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Host: \(activeHost.displayName)")
                .orbitCompactPopover(
                    isPresented: $isHostPickerPresented,
                    arrowEdge: .top,
                    palette: palette
                ) {
                    OrbitHostPickerPopover(
                        store: store,
                        showPairingActions: false,
                        onSelectHost: { hostId in
                            store.hapticLight()
                            store.selectHost(hostId)
                            isHostPickerPresented = false
                        }
                    )
                }
            }

            if store.isDraftNewSession {
                Button {
                    store.hapticLight()
                    store.requestGitReposInspection(for: store.activeCwd)
                    isEnvironmentPickerPresented.toggle()
                } label: {
                    launchpadPillLabel {
                        Image(systemName: store.draftUseWorktree ? "arrow.triangle.branch" : "laptopcomputer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        Text(activeWorktreeLabel)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Execution environment: \(activeWorktreeLabel)")
                .orbitCompactPopover(
                    isPresented: $isEnvironmentPickerPresented,
                    arrowEdge: .top,
                    palette: palette
                ) {
                    environmentPickerPopover
                }
            }
        }
    }

    private var isPathProjectQuery: Bool {
        projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).contains("/")
    }

    private var filteredLaunchpadProjects: [FfiLaunchpadProject] {
        let q = projectSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return store.launchpadProjects }

        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return store.launchpadProjects }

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

        func compactHomePath(_ rawPath: String) -> String {
            let trimmed = rawPath.count > 1 ? rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) : rawPath
            let normalized = rawPath.hasPrefix("/") ? "/\(trimmed)" : trimmed
            let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count >= 3 && parts[0].isEmpty && (parts[1] == "Users" || parts[1] == "home") {
                let rest = parts.dropFirst(3).joined(separator: "/")
                return rest.isEmpty ? "~" : "~/\(rest)"
            }
            return normalized
        }

        func scoreProject(_ proj: FfiLaunchpadProject) -> Int? {
            if isPathMode {
                let tildePath = compactHomePath(proj.path)
                var worst = 0
                for token in tokens {
                    let r1 = scoreToken(tildePath, tokenLower: token)
                    let r2 = scoreToken(proj.path, tokenLower: token)
                    guard let best = (r1 != nil && r2 != nil) ? min(r1!, r2!) : (r1 ?? r2) else {
                        return nil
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

        return store.launchpadProjects.enumerated()
            .compactMap { idx, proj -> (idx: Int, rank: Int, proj: FfiLaunchpadProject)? in
                guard let rank = scoreProject(proj) else { return nil }
                return (idx, rank, proj)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.idx < rhs.idx
            }
            .map(\.proj)
    }

    private func compactParentDir(for path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        guard let slashIdx = trimmed.lastIndex(of: "/"), slashIdx > trimmed.startIndex else {
            return trimmed
        }
        let parent = String(trimmed[..<slashIdx])
        let parts = parent.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count >= 3 && parts[0].isEmpty && (parts[1] == "Users" || parts[1] == "home") {
            let rest = parts.dropFirst(3).joined(separator: "/")
            return rest.isEmpty ? "~" : "~/\(rest)"
        }
        return parent
    }

    private var projectPickerPopover: some View {
        let count = max(1, filteredLaunchpadProjects.count)
        let listHeight = min(CGFloat(count) * 44 + 8, 220)
        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: "Projects")
                .padding(.horizontal, 10)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.fgMuted)
                TextField("Filter projects…", text: $projectSearchQuery)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)

            ScrollView(.vertical, showsIndicators: true) {
                projectRowsStack
            }
            .frame(height: listHeight)

            OrbitHairline()
                .padding(.horizontal, 20)
                .padding(.vertical, 2)

            OrbitPopoverActionRow(
                title: "Add new project…",
                systemImage: "folder.badge.plus"
            ) {
                isProjectPickerPresented = false
                store.openDirectoryBrowser()
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 10)
        .frame(width: 268)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var projectRowsStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            if filteredLaunchpadProjects.isEmpty {
                Text(projectSearchQuery.isEmpty ? "No projects" : "No matching projects")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            } else {
                ForEach(filteredLaunchpadProjects) { proj in
                    let isSelected = OrbitPathLogic.areCanonicalPathsEqual(proj.path, store.activeCwd)
                    let subtitle = isPathProjectQuery ? compactParentDir(for: proj.path) : proj.branch
                    OrbitPopoverOptionRow(
                        title: proj.name,
                        subtitle: subtitle,
                        systemImage: "folder",
                        isSelected: isSelected
                    ) {
                        store.draftWorkspaceId = nil
                        store.selectWorkspaceDirectory(proj.path)
                        isProjectPickerPresented = false
                    }
                }
            }
        }
        .padding(.horizontal, 10)
    }

    private var draftWorkspacePickerPopover: some View {
        VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: "Target Workspace")
                .padding(.horizontal, 10)

            VStack(alignment: .leading, spacing: 2) {
                OrbitPopoverOptionRow(
                    title: "Unassigned",
                    subtitle: "Start standalone in project inbox",
                    systemImage: "tray",
                    isSelected: store.draftWorkspaceId == nil
                ) {
                    store.draftWorkspaceId = nil
                    isWorkspacePickerPresented = false
                }

                ForEach(store.activeProjectCuratedWorkspaces, id: \.workspaceId) { ws in
                    OrbitPopoverOptionRow(
                        title: ws.title,
                        subtitle: ws.missionGoal,
                        systemImage: "square.stack.3d.up",
                        isSelected: store.draftWorkspaceId == ws.workspaceId
                    ) {
                        store.draftWorkspaceId = ws.workspaceId
                        isWorkspacePickerPresented = false
                    }
                }
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 10)
        .frame(width: 268)
    }

    private var environmentPickerPopover: some View {
        let canWorktreeRoot = isActiveFolderGitRepo
        let nestedRepos = activeNestedGitRepos

        let branch = store.activeGitBranch
        let localSubtitle = branch.map { "Edit directly on \($0)" } ?? "Work directly in project folder"
        let worktreeSubtitle = branch.map { "New branch from \($0)" } ?? "Isolated Git worktree for parallel tasks"

        return VStack(alignment: .leading, spacing: 6) {
            OrbitPopoverSectionHeader(title: "Execution")

            VStack(alignment: .leading, spacing: 2) {
                OrbitPopoverOptionRow(
                    title: "Local",
                    subtitle: localSubtitle,
                    systemImage: "laptopcomputer",
                    isSelected: !store.draftUseWorktree
                ) {
                    store.draftWorktreeRepoPath = nil
                    store.setDraftUseWorktree(false)
                    isEnvironmentPickerPresented = false
                }

                if canWorktreeRoot {
                    OrbitPopoverOptionRow(
                        title: "Worktree",
                        subtitle: worktreeSubtitle,
                        systemImage: "arrow.triangle.branch",
                        isSelected: store.draftUseWorktree && store.draftWorktreeRepoPath == nil
                    ) {
                        store.draftWorktreeRepoPath = nil
                        store.setDraftUseWorktree(true)
                        isEnvironmentPickerPresented = false
                    }
                } else if !nestedRepos.isEmpty {
                    OrbitHairline()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)

                    OrbitPopoverSectionHeader(title: "Worktree in Nested Repo")

                    ForEach(nestedRepos) { repo in
                        let isSelected = store.draftUseWorktree
                            && OrbitPathLogic.areCanonicalPathsEqual(store.draftWorktreeRepoPath ?? "", repo.path)
                        OrbitPopoverOptionRow(
                            title: repo.name,
                            subtitle: repo.gitBranch ?? repo.relativePath,
                            systemImage: "arrow.triangle.branch",
                            isSelected: isSelected
                        ) {
                            store.draftWorktreeRepoPath = repo.path
                            store.setDraftUseWorktree(true)
                            isEnvironmentPickerPresented = false
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted.opacity(0.6))
                            .frame(width: 16)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Worktree unavailable")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text("Selected folder is not a Git repository")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.fgMuted.opacity(0.8))
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .frame(width: 292)
    }

    private func launchpadPillLabel<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 5) {
            content()
        }
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(palette.subtleFill)
        .clipShape(Capsule())
        .contentShape(Capsule())
    }
}

// MARK: - Desktop / Harmony 1:1 Jump-to-Bottom Button (H-11)

private struct StageJumpToBottomButton: View {
    let isRunning: Bool
    let reduceMotion: Bool
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var rotationDegrees: Double = 0

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(palette.elevated)
                    .frame(width: 32, height: 32)
                    .overlay(
                        Circle()
                            .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                    )
                    .shadow(
                        color: Color.black.opacity(palette.isDark ? 0.28 : 0.10),
                        radius: 6,
                        x: 0,
                        y: 2
                    )

                if isRunning {
                    Circle()
                        .trim(from: 0.08, to: 0.72)
                        .stroke(
                            palette.primary,
                            style: StrokeStyle(lineWidth: 1.75, lineCap: .round)
                        )
                        .frame(width: 28, height: 28)
                        .rotationEffect(.degrees(reduceMotion ? 0 : rotationDegrees))
                        .onAppear {
                            guard !reduceMotion else { return }
                            rotationDegrees = 0
                            withAnimation(.linear(duration: 0.95).repeatForever(autoreverses: false)) {
                                rotationDegrees = 360
                            }
                        }
                        .onDisappear {
                            rotationDegrees = 0
                        }
                        .onChange(of: reduceMotion) { reduced in
                            if reduced {
                                rotationDegrees = 0
                            } else {
                                rotationDegrees = 0
                                withAnimation(.linear(duration: 0.95).repeatForever(autoreverses: false)) {
                                    rotationDegrees = 360
                                }
                            }
                        }
                }

                Image(systemName: "arrow.down")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
            }
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
