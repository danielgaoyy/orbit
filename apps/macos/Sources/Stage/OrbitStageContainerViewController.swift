import AppKit
import Observation
import os
import SwiftUI

// MARK: - AppKit Stage Container (Native macOS Conversation Stream + Floating Composer + Pending Decisions)

@MainActor
final class OrbitStageContainerViewController: NSViewController {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onOpenSettings: () -> Void
    private let paneDockMetrics = OrbitStageDockMetrics()
    private let conversationController = OrbitMacStageConversationController()
    private let outlineRailModel = OrbitStageOutlineRailModel()
    private let overviewHostState = OrbitStageOverviewHostState()
    private let bottomDockHostState = OrbitStageBottomDockHostState()
    private let emptyStateHostState = OrbitStageEmptyStateHostState()
    private let overviewPopoverMonitor = OrbitOverviewPopoverDismissMonitorBox()

    private var conversationHostingView: NSHostingView<OrbitMacStageConversationView>?
    private var workspacePanelHostingView: NSHostingView<OrbitMacWorkspacePanelsView>?
    private var emptyStateHostingView: NSHostingView<OrbitStageEmptyStateView>?
    private(set) var outlineRailHostingView: OrbitOutlineRailHostingView?
    private var bottomDockHostingView: NSHostingView<OrbitStageBottomDockView>?
    private var overviewPanelHostingView: OrbitOverviewPanelHostingView?
    private weak var cachedConversationScrollView: NSScrollView?
    private var emptyStateCenterXConstraint: NSLayoutConstraint?
    private var lastOverviewCanDock: Bool = true
    private(set) var currentOverviewReserveWidth: CGFloat = 0
    var onOverviewReserveWidthChanged: ((CGFloat) -> Void)?
    private var lastAppliedOverviewLayout: OrbitOverviewDockLayout? = nil
    private var lastLayoutStageSize: CGSize = .zero
    private var lastLayoutTopInset: CGFloat = -1
    private var lastMeasuredBottomDockHeight: CGFloat = 0
    private var lastOutlineScopeKey: String = ""
    private var lastOutlineFingerprint: String = ""
    private var isObserving = false
    private var observationGeneration: UInt64 = 0
    private var pendingDockInsetHeight: CGFloat? = nil
    private var pendingOverviewLayout: OrbitOverviewDockLayout? = nil

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        overviewPopoverMonitor.stop()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 680))
        root.wantsLayer = true
        self.view = root

        // 1. Native macOS Conversation Stream (unconstrained sizingOptions so window resizes freely)
        let conversationHost = NSHostingView(
            rootView: OrbitMacStageConversationView(
                store: store,
                preferences: preferences,
                controller: conversationController
            )
        )
        conversationHost.sizingOptions = []
        conversationHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(conversationHost)
        NSLayoutConstraint.activate([
            conversationHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            conversationHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            conversationHost.topAnchor.constraint(equalTo: root.topAnchor),
            conversationHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        conversationHostingView = conversationHost

        // 2. Empty / Boot State Overlay (unsubscribes when hidden via `emptyStateHostState.isVisible`)
        let emptyHost = NSHostingView(
            rootView: OrbitStageEmptyStateView(
                store: store,
                preferences: preferences,
                hostState: emptyStateHostState
            )
        )
        emptyHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(emptyHost)
        let emptyCenterX = emptyHost.centerXAnchor.constraint(equalTo: root.centerXAnchor)
        emptyStateCenterXConstraint = emptyCenterX
        NSLayoutConstraint.activate([
            emptyCenterX,
            emptyHost.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -48),
            emptyHost.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -48),
        ])
        emptyStateHostingView = emptyHost

        // 2b. Serene Leading-Edge macOS 26 Liquid Glass Outline Jump Rail
        // Fixed-width pass-through host: zero AutoLayout churn on hover/resize, zero Overview collision,
        // and forwards left-edge scroll-wheel gestures to the conversation scroll view.
        let outlineHost = OrbitOutlineRailHostingView(
            rootView: OrbitStageOutlineRailView(
                model: outlineRailModel,
                onJumpToBlock: { [weak self] turnKey in
                    self?.conversationController.requestScrollToTurn(turnKey, highlight: false)
                },
                preferences: preferences
            )
        )
        outlineHost.railModel = outlineRailModel
        outlineHost.sizingOptions = []
        outlineHost.onUnhandledScrollWheel = { [weak self] event in
            self?.forwardScrollWheelToConversation(event)
        }
        outlineHost.translatesAutoresizingMaskIntoConstraints = false
        outlineHost.isHidden = true
        root.addSubview(outlineHost)
        let outlineBottom = outlineHost.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -108)
        outlineBottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            outlineHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outlineHost.widthAnchor.constraint(equalToConstant: OrbitStageOutlineLayout.hostWidth),
            outlineHost.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 12),
            outlineBottom,
            outlineHost.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        outlineRailHostingView = outlineHost

        // 3. Bottom-Pinned Floating Composer + Pending Decisions Deck (zero `.rootView` resets)
        let bottomHost = NSHostingView(
            rootView: OrbitStageBottomDockView(
                store: store,
                preferences: preferences,
                dockMetrics: paneDockMetrics,
                hostState: bottomDockHostState
            )
        )
        bottomHost.sizingOptions = [.intrinsicContentSize]
        bottomHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bottomHost.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bottomHost)
        NSLayoutConstraint.activate([
            bottomHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        bottomDockHostingView = bottomHost

        // 3a. Native macOS Right-Side Stage Overview Panel (unsubscribes when hidden via `overviewHostState`,
        //     with unclipped shadow-bleed margins and click/scroll pass-through outside the visible 304pt glass card).
        let overviewHost = OrbitOverviewPanelHostingView(
            rootView: OrbitMacStageOverviewPanel(
                store: store,
                preferences: preferences,
                hostState: overviewHostState,
                onClose: { [weak self] in
                    guard let self else { return }
                    self.store.toggleOverviewPanel(preferences: self.preferences, openOverride: false)
                }
            )
        )
        overviewHost.sizingOptions = []
        overviewHost.clipsToBounds = false
        overviewHost.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        overviewHost.translatesAutoresizingMaskIntoConstraints = false
        overviewHost.isHidden = true
        root.addSubview(overviewHost)
        NSLayoutConstraint.activate([
            overviewHost.topAnchor.constraint(
                equalTo: root.safeAreaLayoutGuide.topAnchor,
                constant: OrbitOverviewHostBleedLayout.hostTopConstant
            ),
            overviewHost.trailingAnchor.constraint(
                equalTo: root.trailingAnchor,
                constant: OrbitOverviewHostBleedLayout.hostTrailingConstant
            ),
            overviewHost.widthAnchor.constraint(equalToConstant: OrbitOverviewHostBleedLayout.hostWidth),
        ])
        overviewPanelHostingView = overviewHost

        // 3b. Native macOS Workspace Panels (Automations & Personal Agent Overview when not in conversation mode)
        let panelHost = NSHostingView(
            rootView: OrbitMacWorkspacePanelsView(
                store: store,
                preferences: preferences,
                onOpenSettings: onOpenSettings
            )
        )
        panelHost.sizingOptions = []
        panelHost.translatesAutoresizingMaskIntoConstraints = false
        panelHost.isHidden = store.workspacePanel == .conversation
        root.addSubview(panelHost)
        NSLayoutConstraint.activate([
            panelHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            panelHost.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            panelHost.topAnchor.constraint(equalTo: root.topAnchor),
            panelHost.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        workspacePanelHostingView = panelHost
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        syncStageState()
        if !isObserving {
            isObserving = true
            observationGeneration &+= 1
            let gen = observationGeneration
            observeStateChanges(generation: gen)
            observeActiveOutlineTurn(generation: gen)
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        isObserving = false
        observationGeneration &+= 1
        overviewPopoverMonitor.stop()
        outlineRailModel.resetTransientState()
        outlineRailHostingView?.teardownEventMonitor()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let currentSize = view.bounds.size
        let currentTopInset = view.safeAreaInsets.top + 12
        if abs(currentSize.width - lastLayoutStageSize.width) > 0.5
            || abs(currentSize.height - lastLayoutStageSize.height) > 0.5
            || abs(currentTopInset - lastLayoutTopInset) > 0.5 {
            lastLayoutStageSize = currentSize
            lastLayoutTopInset = currentTopInset
            _ = syncOverviewLayout(deferStoreMutations: true)
        }

        // Gate bottom dock inset reactions strictly on visible laid-out height changes
        // without calling synchronous `fittingSize` inside `viewDidLayout()`.
        if let bottomHost = bottomDockHostingView, !bottomHost.isHidden {
            let visibleDockHeight = OrbitStageBottomDockLayout.visibleDockHeight(
                forHostingViewHeight: bottomHost.frame.height
            )
            if visibleDockHeight > 1.0, abs(lastMeasuredBottomDockHeight - visibleDockHeight) > 1.0 {
                lastMeasuredBottomDockHeight = visibleDockHeight
                let needsSchedule = pendingDockInsetHeight == nil
                pendingDockInsetHeight = visibleDockHeight
                if needsSchedule {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let height = self.pendingDockInsetHeight else { return }
                        self.pendingDockInsetHeight = nil
                        self.paneDockMetrics.updateBottomDockHeight(height)
                        if abs(self.conversationController.bottomDockInset - height) > 1.0 {
                            self.conversationController.bottomDockInset = height
                        }
                    }
                }
            }
        }
    }

    func focusComposer() {
        bottomDockHostState.focusNonce &+= 1
    }

    func performFindBarAction() {
        conversationController.openFindBar()
    }

    func performFindNextAction() {
        conversationController.requestStepFindMatch(delta: 1)
    }

    func performFindPreviousAction() {
        conversationController.requestStepFindMatch(delta: -1)
    }

    var renderedDocumentEntriesCount: Int {
        OrbitMacStageLogic.countRenderedEntries(turns: store.activeStageStore?.turns ?? [])
    }

    var isEmptyStateVisible: Bool {
        emptyStateHostingView?.isHidden == false
    }

    @discardableResult
    private func syncOverviewLayout(deferStoreMutations: Bool = false) -> Bool {
        let stageWidth = view.bounds.width
        let stageHeight = view.bounds.height
        let topInset = view.safeAreaInsets.top + 12
        let hasActiveConversation = store.workspacePanel == .conversation
            && !store.isDraftNewSession
            && store.activeScope != nil

        let layout = OrbitMacStageOverviewLogic.resolveDockLayout(
            stageWidth: stageWidth,
            stageHeight: stageHeight,
            topInset: topInset,
            wasDocked: lastOverviewCanDock,
            isDesktopOpenPref: preferences.isOverviewPanelOpen,
            isPopoverOpen: store.isOverviewPopoverOpen,
            hasActiveConversation: hasActiveConversation
        )
        lastOverviewCanDock = layout.canDock
        if deferStoreMutations {
            if lastAppliedOverviewLayout == layout && pendingOverviewLayout == nil {
                return false
            }
            // Coalesce ALL @Observable host updates & constraint constant writes off `viewDidLayout()`
            // into a single async main-queue pass so window resize never triggers re-entrant layout loops.
            let needsSchedule = pendingOverviewLayout == nil
            pendingOverviewLayout = layout
            if needsSchedule {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let pending = self.pendingOverviewLayout else { return }
                    self.pendingOverviewLayout = nil
                    _ = self.applyOverviewLayout(pending)
                }
            }
            return abs(currentOverviewReserveWidth - layout.reserveWidth) > 0.5
        }
        pendingOverviewLayout = nil
        return applyOverviewLayout(layout)
    }

    @discardableResult
    private func applyOverviewLayout(_ layout: OrbitOverviewDockLayout) -> Bool {
        lastAppliedOverviewLayout = layout
        let shouldUpdateSharedCanDock = view.window?.isKeyWindow == true || NSApp.keyWindow == nil
        if shouldUpdateSharedCanDock && store.stageCanDockOverview != layout.canDock {
            store.stageCanDockOverview = layout.canDock
            if layout.canDock && store.isOverviewPopoverOpen {
                store.isOverviewPopoverOpen = false
            }
        }

        if let overviewHost = overviewPanelHostingView {
            let targetHidden = !layout.isVisible
            if overviewHost.isHidden != targetHidden {
                overviewHost.sizingOptions = layout.isVisible ? [.intrinsicContentSize] : []
                overviewHost.isHidden = targetHidden
            }
        }
        if overviewHostState.isVisible != layout.isVisible {
            overviewHostState.isVisible = layout.isVisible
        }
        if overviewHostState.isDocked != layout.canDock {
            overviewHostState.isDocked = layout.canDock
        }
        if abs(overviewHostState.maxHeight - layout.maxHeight) > 1.0 {
            overviewHostState.maxHeight = layout.maxHeight
        }
        syncOverviewPopoverDismissMonitor(layout: layout)

        let targetEmptyX = -layout.reserveWidth * 0.5
        if emptyStateCenterXConstraint?.constant != targetEmptyX {
            emptyStateCenterXConstraint?.constant = targetEmptyX
        }

        let reserveChanged = abs(currentOverviewReserveWidth - layout.reserveWidth) > 0.5
        if reserveChanged {
            currentOverviewReserveWidth = layout.reserveWidth
            if abs(conversationController.overviewReserveWidth - layout.reserveWidth) > 0.5 {
                conversationController.overviewReserveWidth = layout.reserveWidth
            }
            if abs(bottomDockHostState.overviewReserveWidth - layout.reserveWidth) > 0.5 {
                bottomDockHostState.overviewReserveWidth = layout.reserveWidth
            }
            onOverviewReserveWidthChanged?(layout.reserveWidth)
        }
        return reserveChanged
    }

    /// Lightweight dedicated observation of `activeVisibleTurnKey` during 120Hz scrolling — updates
    /// ONLY `outlineRailModel.activeTurnKey` in O(1) without ever running `OrbitStageOutlineBuilder.build`.
    private func observeActiveOutlineTurn(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            _ = conversationController.activeVisibleTurnKey
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isObserving, self.observationGeneration == generation else { return }
                    let nextActive = self.conversationController.activeVisibleTurnKey
                        ?? self.outlineRailModel.entries.last?.turnKey
                    if self.outlineRailModel.activeTurnKey != nextActive {
                        self.outlineRailModel.activeTurnKey = nextActive
                    }
                    self.observeActiveOutlineTurn(generation: generation)
                }
            }
        }
    }

    /// Structural Stage observation: subscribes strictly to `outlineVersion` (never `turns`, `revision`,
    /// or `latestSeq`) so 30Hz streaming text tokens fire ZERO container syncs while turn additions,
    /// removals, prompt edits, diffs, and errors still update the Outline Jump Rail immediately.
    /// Uses `DispatchQueue.main.async` (zero cooperative-pool thread hop) so empty-state hide and
    /// outline updates commit on the very next Main RunLoop turn without a 1-frame empty-state flash.
    private func observeStateChanges(generation: UInt64) {
        guard isObserving, observationGeneration == generation else { return }
        withObservationTracking {
            _ = store.bootState
            _ = store.workspacePanel
            _ = store.isDraftNewSession
            _ = store.isOverviewPopoverOpen
            _ = store.sidePanel.isActiveScopeOpen
            _ = store.fleet.selectedHostId
            _ = store.fleet.selectedAgentId
            _ = store.activeStageStore
            _ = store.activeStageStore?.hasTurns
            _ = store.activeStageStore?.outlineVersion
            _ = store.activeStageStore?.auxRevision
            _ = store.activeStageStore?.prependCommitVersion
            _ = store.activeStageStore?.isHydrating
            _ = store.ui.rewoundToZeroScopes
            _ = preferences.isOverviewPanelOpen
        } onChange: { [weak self] in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isObserving, self.observationGeneration == generation else { return }
                    self.syncStageState()
                    self.observeStateChanges(generation: generation)
                }
            }
        }
    }

    private func syncStageState() {
        let stageStore = store.activeStageStore
        let turns = stageStore?.turns ?? []
        let isConversationMode = store.workspacePanel == .conversation

        _ = syncOverviewLayout(deferStoreMutations: false)

        if let panelHost = workspacePanelHostingView, panelHost.isHidden != isConversationMode {
            panelHost.isHidden = isConversationMode
        }
        if let convHost = conversationHostingView, convHost.isHidden != !isConversationMode {
            convHost.isHidden = !isConversationMode
        }
        if let bottomHost = bottomDockHostingView, bottomHost.isHidden != !isConversationMode {
            bottomHost.sizingOptions = isConversationMode ? [.intrinsicContentSize] : []
            bottomHost.isHidden = !isConversationMode
        }
        let scopeKey = store.activeScope?.storageKey ?? "__none__"
        let isRewoundToZero = store.ui.rewoundToZeroScopes.contains(scopeKey)
        let showEmpty = isConversationMode && turns.isEmpty && !isRewoundToZero
        if let emptyHost = emptyStateHostingView, emptyHost.isHidden != !showEmpty {
            emptyHost.isHidden = !showEmpty
        }
        if emptyStateHostState.isVisible != showEmpty {
            emptyStateHostState.isVisible = showEmpty
        }

        // Only rebuild outline entries when scope or `outlineVersion` (keys / prompts / diffs / errors) changed.
        if scopeKey != lastOutlineScopeKey {
            lastOutlineScopeKey = scopeKey
            outlineRailModel.resetTransientState()
            if let scope = store.activeScope {
                outlineRailModel.bindFullHistoryJump(store: store, hostId: scope.hostId, agentId: scope.agentId)
            } else {
                outlineRailModel.onJumpToUnloadedSeq = nil
            }
        }
        let outlineVer = stageStore?.outlineVersion ?? 0
        let outlinePrompts = stageStore?.insights?.outlinePrompts ?? []
        let firstPromptSeq = outlinePrompts.first?.seq ?? 0
        let lastPromptSeq = outlinePrompts.last?.seq ?? 0
        let fingerprint = "\(scopeKey):\(outlineVer):\(turns.count):\(outlinePrompts.count):\(firstPromptSeq):\(lastPromptSeq)"
        if fingerprint != lastOutlineFingerprint {
            lastOutlineFingerprint = fingerprint
            let nextOutline = OrbitStageOutlineBuilder.build(
                turns: turns,
                outlinePrompts: outlinePrompts
            )
            if outlineRailModel.entries != nextOutline {
                outlineRailModel.entries = nextOutline
            }
        }

        let nextActiveTurn = conversationController.activeVisibleTurnKey
            ?? outlineRailModel.entries.last?.turnKey
        if outlineRailModel.activeTurnKey != nextActiveTurn {
            outlineRailModel.activeTurnKey = nextActiveTurn
        }

        let showOutline = isConversationMode && outlineRailModel.entries.count >= 2
        outlineRailHostingView?.isHidden = !showOutline
        if outlineRailModel.isVisible != showOutline {
            outlineRailModel.isVisible = showOutline
        }
    }

    private func forwardScrollWheelToConversation(_ event: NSEvent) {
        if let scrollView = resolvedConversationScrollView() {
            scrollView.scrollWheel(with: event)
        }
    }

    private func syncOverviewPopoverDismissMonitor(layout: OrbitOverviewDockLayout) {
        let shouldMonitor = isObserving
            && !layout.canDock
            && layout.isVisible
            && store.isOverviewPopoverOpen
            && store.workspacePanel == .conversation
        if shouldMonitor {
            overviewPopoverMonitor.start { [weak self] event in
                self?.handleOverviewPopoverEvent(event) ?? event
            }
        } else {
            overviewPopoverMonitor.stop()
        }
    }

    private func handleOverviewPopoverEvent(_ event: NSEvent) -> NSEvent? {
        guard let win = view.window,
              event.window === win,
              win.attachedSheet == nil,
              !lastOverviewCanDock,
              store.isOverviewPopoverOpen,
              store.workspacePanel == .conversation else {
            return event
        }

        switch event.type {
        case .keyDown:
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard event.keyCode == 53, mods.isEmpty else { return event }
            if let textView = win.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }
            if conversationController.isFindOpen,
               let fieldView = win.firstResponder as? NSView,
               let convHost = conversationHostingView,
               fieldView.isDescendant(of: convHost),
               fieldView is NSText {
                return event
            }
            store.toggleOverviewPanel(preferences: preferences, openOverride: false)
            return nil

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            if let overviewHost = overviewPanelHostingView, !overviewHost.isHidden {
                if overviewHost.containsCardPoint(fromWindowLocation: event.locationInWindow) {
                    return event
                }
            }
            let ptInRoot = view.convert(event.locationInWindow, from: nil)
            let minContentY = view.isFlipped ? view.safeAreaInsets.top : 0
            let maxContentY = view.isFlipped
                ? view.bounds.height
                : max(0, view.bounds.height - view.safeAreaInsets.top)
            if ptInRoot.y >= minContentY && ptInRoot.y <= maxContentY {
                store.toggleOverviewPanel(preferences: preferences, openOverride: false)
            }
            return event

        default:
            return event
        }
    }

    private func resolvedConversationScrollView() -> NSScrollView? {
        if let cached = cachedConversationScrollView,
           cached.window != nil,
           let host = conversationHostingView,
           cached.isDescendant(of: host) {
            return cached
        }
        guard let host = conversationHostingView else { return nil }
        let found = Self.firstScrollView(in: host)
        cachedConversationScrollView = found
        return found
    }

    private static func firstScrollView(in root: NSView) -> NSScrollView? {
        if let scrollView = root as? NSScrollView {
            return scrollView
        }
        for child in root.subviews {
            if let found = firstScrollView(in: child) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Persistent Host State Boxes & Decoupled Stage Subviews

/// Unclipped Liquid Glass hosting view for the right-side Overview / Briefing card:
/// reserves transparent shadow-bleed margins around the `304pt` glass surface while passing
/// pointer hits and scroll-wheel events outside the visible card frame straight through to Stage.
@MainActor
final class OrbitOverviewPanelHostingView: NSHostingView<OrbitMacStageOverviewPanel> {
    var visibleCardBounds: CGRect {
        OrbitOverviewHostBleedLayout.visibleCardRect(inBounds: bounds, isFlipped: isFlipped)
    }

    func containsCardPoint(fromWindowLocation windowLocation: NSPoint) -> Bool {
        let local = convert(windowLocation, from: nil)
        return visibleCardBounds.contains(local)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01 else { return nil }
        let local = convert(point, from: superview)
        guard visibleCardBounds.contains(local) else { return nil }
        return super.hitTest(point)
    }
}

private final class OrbitOverviewPopoverDismissMonitorBox: Sendable {
    private struct TokenBox: @unchecked Sendable {
        let token: Any
    }

    private let lock = OSAllocatedUnfairLock<TokenBox?>(initialState: nil)

    func start(handler: @escaping @MainActor (NSEvent) -> NSEvent?) {
        let shouldInstall = lock.withLock { $0 == nil }
        guard shouldInstall else { return }
        guard let installed = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown],
            handler: { event in
                MainActor.assumeIsolated {
                    handler(event)
                }
            }
        ) else {
            return
        }
        let duplicate: TokenBox? = lock.withLock { state in
            if state == nil {
                state = TokenBox(token: installed)
                return nil
            }
            return TokenBox(token: installed)
        }
        if let duplicate {
            NSEvent.removeMonitor(duplicate.token)
        }
    }

    func stop() {
        let prev = lock.withLock { state -> TokenBox? in
            defer { state = nil }
            return state
        }
        if let prev {
            NSEvent.removeMonitor(prev.token)
        }
    }

    deinit {
        stop()
    }
}

@MainActor
@Observable
private final class OrbitStageEmptyStateHostState {
    var isVisible: Bool = true
}

@MainActor
@Observable
private final class OrbitStageBottomDockHostState {
    var focusNonce: Int = 0
    var overviewReserveWidth: CGFloat = 0
}

private struct OrbitStageEmptyStateView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hostState: OrbitStageEmptyStateHostState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showDelayedHydrationSpinner: Bool = false

    var body: some View {
        if !hostState.isVisible {
            EmptyView()
        } else {
            let palette = preferences.resolvedPalette(for: colorScheme)
            let scopeKey = store.activeScope?.storageKey ?? "__none__"
            let stageStore = store.activeStageStore
            let isHydratingConversation = store.bootState == .ready
                && !store.isDraftNewSession
                && store.activeScope != nil
                && (stageStore?.isHydrating == true
                    || ((store.activeAgent?.latestSeq ?? 0) > 0 && stageStore?.hasTurns != true))

            VStack(spacing: 12) {
                switch store.bootState {
                case .idle, .booting:
                    ProgressView()
                        .controlSize(.small)
                    Text(OrbitL10n.tr("Starting Orbit Core…"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                case let .failed(message):
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.danger)
                    Text(OrbitL10n.tr("Failed to open local Orbit store"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                    Text(message)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Button(OrbitL10n.tr("Retry")) {
                        Task { @MainActor in await store.bootstrap() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                case .ready:
                    if isHydratingConversation {
                        if showDelayedHydrationSpinner {
                            ProgressView()
                                .controlSize(.small)
                            Text(OrbitL10n.tr("Loading conversation…"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        } else {
                            // Calm 90ms grace period avoids flashing a spinner during fast local SQLite loads.
                            Color.clear
                                .frame(width: 1, height: 1)
                        }
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(palette.fgFaint)
                        Text(
                            store.isDraftNewSession
                                ? OrbitL10n.tr("Start a new conversation")
                                : OrbitL10n.tr("Ready — send a message to continue")
                        )
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        if !store.activeCwd.isEmpty {
                            HStack(spacing: 6) {
                                Text(OrbitPathLogic.shortPath(store.activeCwd))
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                if let branch = store.activeBranch?.trimmingCharacters(in: .whitespacesAndNewlines),
                                   !branch.isEmpty {
                                    Text("·")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgFaint)
                                    OrbitLucideIcon(.gitBranch, size: 11)
                                        .foregroundStyle(palette.fgMuted)
                                    Text(branch)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(palette.elevated, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                        }
                        HStack(spacing: 14) {
                            HStack(spacing: 5) {
                                OrbitMacKbdBadge("⌘K", compact: true)
                                Text(OrbitL10n.tr("Commands"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            HStack(spacing: 5) {
                                OrbitMacKbdBadge("/", compact: true)
                                Text(OrbitL10n.tr("Directives"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                            HStack(spacing: 5) {
                                OrbitMacKbdBadge("@", compact: true)
                                Text(OrbitL10n.tr("Context"))
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.fgFaint)
                            }
                        }
                        .padding(.top, 4)
                    }
                }
            }
            .padding(24)
            .environment(\.orbitPalette, palette)
            .task(id: "\(scopeKey)::\(isHydratingConversation)") {
                showDelayedHydrationSpinner = false
                guard isHydratingConversation else { return }
                do {
                    try await Task.sleep(nanoseconds: 90_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                showDelayedHydrationSpinner = true
            }
        }
    }
}

enum OrbitStageBottomDockLayout {
    /// Unclipped top breathing room inside `bottomDockHostingView` so macOS 26 Liquid Glass rims
    /// and macOS 14–15 soft drop shadows above the topmost dock surface never clip at the host edge.
    /// Subtracted when computing `visibleDockHeight` so `bottomDockInset` equals the exact visible
    /// top border of the topmost dock card (Composer, Plan Shelf, Goal Shelf, Queue, or Decision).
    static let topShadowBleedPadding: CGFloat = 12
    static let bottomPadding: CGFloat = 18

    static func visibleDockHeight(forHostingViewHeight hostingHeight: CGFloat) -> CGFloat {
        guard hostingHeight.isFinite, hostingHeight > 0 else { return 0 }
        return max(0, hostingHeight - topShadowBleedPadding)
    }
}

private struct OrbitStageBottomDockView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let dockMetrics: OrbitStageDockMetrics
    @Bindable var hostState: OrbitStageBottomDockHostState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)

        OrbitLiquidGlassGroup(spacing: 10) {
            // Use `spacing: 0` and apply per-card bottom spacing strictly inside active card
            // branches so hidden Live Stall / Failover / Pending Decision overlays contribute
            // exactly 0pt height above the Composer (eliminating phantom top air that detached
            // the bottom scroll fade from the Composer/Plan Shelf top rim).
            VStack(spacing: 0) {
                if !store.isDraftNewSession,
                   let scope = store.activeScope,
                   let stageStore = store.activeStageStore {
                    OrbitMacStageLiveStallBanner(
                        store: store,
                        stageStore: stageStore,
                        scope: scope,
                        bottomSpacing: 10
                    )
                    .frame(maxWidth: preferences.density.stageMaxReadingWidth)

                    OrbitMacStageFailoverDock(
                        store: store,
                        preferences: preferences,
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        bottomSpacing: 10
                    )
                    .frame(maxWidth: preferences.density.stageMaxReadingWidth)

                    OrbitMacStagePendingDecisionsDeck(
                        store: store,
                        preferences: preferences,
                        stageStore: stageStore,
                        hostId: scope.hostId,
                        agentId: scope.agentId,
                        bottomSpacing: 10
                    )
                    .frame(maxWidth: preferences.density.stageMaxReadingWidth)
                }

                OrbitMacComposerBarView(
                    store: store,
                    preferences: preferences,
                    focusNonce: hostState.focusNonce
                )
                .frame(maxWidth: preferences.density.stageMaxReadingWidth)
            }
        }
        .padding(.leading, 34)
        .padding(.trailing, 34 + hostState.overviewReserveWidth)
        .padding(.top, OrbitStageBottomDockLayout.topShadowBleedPadding)
        .padding(.bottom, OrbitStageBottomDockLayout.bottomPadding)
        .frame(maxWidth: .infinity)
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .environment(\.orbitStageDockMetrics, dockMetrics)
    }
}
