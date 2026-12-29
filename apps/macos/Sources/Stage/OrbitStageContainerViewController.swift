import AppKit
import Observation
import os
import SwiftUI

// MARK: - AppKit Stage Container (Native macOS Conversation Stream + Floating Composer + Pending Decisions)

/// Clipping backdrop wrapper for Stage's conversation stream + left conversation lane.
/// Clips strictly to Stage bounds (preventing width-locked split transitions from ever bleeding
/// across the split divider) while painting `palette.canvas` behind temporarily centered lanes
/// and leaving `outlineRailHostingView` / `overviewPanelHostingView` completely unclipped above.
@MainActor
private final class OrbitStageCanvasClipView: NSView {
    weak var preferences: OrbitMacWindowPreferences?

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        guard let layer else { return }
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if let palette = preferences?.resolvedPalette(for: isDark ? .dark : .light) {
            layer.backgroundColor = NSColor(palette.canvas).cgColor
        }
    }

    func syncCanvasColorImmediately() {
        wantsLayer = true
        updateLayer()
    }
}

/// Dedicated marker view for the left Stage conversation lane so overlays (e.g. Composer `/` & `@`
/// autocomplete) can anchor directly inside its coordinate space without screen-space `NSPanel` hacks.
@MainActor
final class OrbitStageConversationLaneView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        // Pass clicks, drags, links, and scroll-wheel gestures straight through empty lane area
        // to the full-width `conversationHostingView` underneath while keeping Composer, Empty State,
        // Outline Rail, and `/` `@` autocomplete overlays fully interactive.
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

@MainActor
final class OrbitStageContainerViewController: NSViewController {
    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onOpenSettings: () -> Void
    private let paneDockMetrics = OrbitStageDockMetrics()
    private(set) var conversationController = OrbitMacStageConversationController()
    private let outlineRailModel = OrbitStageOutlineRailModel()
    private let overviewHostState = OrbitStageOverviewHostState()
    private let bottomDockHostState = OrbitStageBottomDockHostState()
    private let emptyStateHostState = OrbitStageEmptyStateHostState()
    private let overviewPopoverMonitor = OrbitOverviewPopoverDismissMonitorBox()

    private var stageContentClipView = OrbitStageCanvasClipView()
    private(set) var conversationLaneView: NSView = OrbitStageConversationLaneView()
    private var conversationLaneLeadingConstraint: NSLayoutConstraint?
    private var conversationLaneTrailingConstraint: NSLayoutConstraint?
    private var conversationLaneWidthConstraint: NSLayoutConstraint?
    private var conversationHostingView: NSHostingView<OrbitMacStageConversationView>?
    private var workspacePanelHostingView: NSHostingView<OrbitMacWorkspacePanelsView>?
    private var emptyStateHostingView: NSHostingView<OrbitStageEmptyStateView>?
    private(set) var outlineRailHostingView: OrbitOutlineRailHostingView?
    private var bottomDockHostingView: NSHostingView<OrbitStageBottomDockView>?
    private var bottomDockDockedBottomConstraint: NSLayoutConstraint?
    private var bottomDockCenteredYConstraint: NSLayoutConstraint?
    private var bottomDockCenteredTopClampConstraint: NSLayoutConstraint?
    private var bottomDockCenteredBottomClampConstraint: NSLayoutConstraint?
    private var hasAppliedInitialLaunchpadLayout = false
    private let bottomDockFrameObserver = OrbitNotificationObserverHolder()
    private let stageContextObserver = OrbitNotificationObserverHolder()
    private(set) var overviewPanelHostingView: OrbitOverviewPanelHostingView?
    private(set) var lastLaunchpadSlideDeltaYForTest: CGFloat = 0

    nonisolated static let launchpadSlideDuration: CFTimeInterval = 0
    nonisolated static let launchpadSlideControlPoints: (Float, Float, Float, Float) = (0.22, 0.92, 0.28, 1.0)
    private var pendingLaunchpadSlideOriginPillY: CGFloat? = nil
    private var pendingLaunchpadSlideIsCentered: Bool = false
    private var pendingLaunchpadSlideHeightBefore: CGFloat = 0

    private static func withoutImplicitAnimations(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        body()
    }

    static func computeLaunchpadSlideDeltaY(
        oldFrameMinY: CGFloat,
        newFrameMinY: CGFloat,
        oldIsCentered: Bool,
        newIsCentered: Bool,
        hintsOffset: CGFloat = OrbitStageBottomDockLayout.launchpadHintsOffset
    ) -> CGFloat {
        let oldPillY = oldFrameMinY + (oldIsCentered ? hintsOffset : OrbitStageBottomDockLayout.bottomPadding)
        let newPillY = newFrameMinY + (newIsCentered ? hintsOffset : OrbitStageBottomDockLayout.bottomPadding)
        return oldPillY - newPillY
    }

    var isBottomDockInsideConversationLane: Bool {
        bottomDockHostingView?.superview === conversationLaneView
    }

    var conversationHostingFrameForTest: NSRect {
        conversationHostingView?.frame ?? .zero
    }

    var conversationScrollViewForTest: NSScrollView? {
        resolvedConversationScrollView()
    }

    private var activeStageScrollerAllowance: CGFloat {
        let style = resolvedConversationScrollView()?.scrollerStyle ?? .overlay
        return style == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
            : 0
    }

    var bottomDockHostingViewForTest: NSView? {
        bottomDockHostingView
    }

    var lockedReadingLaneGeometryForTest: OrbitStageSyncLaneGeometry {
        conversationController.syncReserveBox.geometry
    }

    var isLaunchpadCenteredForTest: Bool {
        bottomDockHostState.isCenteredLaunchpad
            && bottomDockCenteredYConstraint?.isActive == true
            && bottomDockDockedBottomConstraint?.isActive == false
    }

    func syncLaunchpadStateForTest() {
        syncStageState()
    }

    var visibleBottomDockHeightForTest: CGFloat {
        OrbitStageBottomDockLayout.visibleDockHeight(forHostingViewHeight: bottomDockHostingView?.frame.height ?? 0)
    }

    func setBottomDockFrameHeightForTest(_ height: CGFloat) {
        guard let host = bottomDockHostingView else { return }
        host.setFrameSize(NSSize(width: host.frame.width, height: height))
    }
    private weak var cachedConversationScrollView: NSScrollView?
    private var emptyStateCenterXConstraint: NSLayoutConstraint?
    private var lastOverviewCanDock: Bool = true
    private var lastOverviewScopeKey: String = ""
    private var lastOverviewHasActiveConversation: Bool = false
    private(set) var currentOverviewReserveWidth: CGFloat = 0
    var onOverviewReserveWidthChanged: ((CGFloat) -> Void)?
    private var lastAppliedOverviewLayout: OrbitOverviewDockLayout? = nil
    private var lastLayoutStageSize: CGSize = .zero
    private var lastLayoutTopInset: CGFloat = -1
    private var lastMeasuredTopSafeAreaInset: CGFloat = -1
    private var lastMeasuredBottomDockHeight: CGFloat = 0
    private var lastOutlineScopeKey: String = ""
    private var lastOutlineFingerprint: String = ""
    private var isObserving = false
    private var observationGeneration: UInt64 = 0
    private var pendingTopSafeAreaInset: CGFloat? = nil
    private var pendingDockInsetHeight: CGFloat? = nil
    private var pendingOverviewLayout: OrbitOverviewDockLayout? = nil
    private var overviewTransitionGeneration: UInt64 = 0
    private var overviewIdleTeardownTask: Task<Void, Never>? = nil
    private var isOverviewTargetVisible: Bool = false
    private var activeSplitTransitionPlan: OrbitStageSplitTransitionPlan? = nil
    private var lastSplitSyncedStageWidth: CGFloat = -1
    private var splitTransitionGeneration: UInt64 = 0
    private var splitTransitionFallbackWorkItem: DispatchWorkItem? = nil
    private var splitTransitionNeedsDelayedOverviewReveal: Bool = false
    private var splitTransitionPerfToken: UInt64? = nil

    var isSplitTransitionActive: Bool {
        activeSplitTransitionPlan != nil
    }

    var currentSplitTransitionPlanForTest: OrbitStageSplitTransitionPlan? {
        activeSplitTransitionPlan
    }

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
        splitTransitionFallbackWorkItem?.cancel()
        overviewIdleTeardownTask?.cancel()
        overviewPopoverMonitor.stop()
        bottomDockFrameObserver.invalidate()
        stageContextObserver.invalidate()
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 680))
        root.wantsLayer = true
        self.view = root

        // Dedicated clipping backdrop wrapper for conversation stream + conversation lane so
        // width-locked split transitions clip cleanly at the divider edge while Overview and
        // Outline Rail stay unclipped above with full Liquid Glass shadows.
        let clipView = OrbitStageCanvasClipView(frame: root.bounds)
        clipView.preferences = preferences
        clipView.wantsLayer = true
        clipView.clipsToBounds = true
        clipView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(clipView)
        NSLayoutConstraint.activate([
            clipView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            clipView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            clipView.topAnchor.constraint(equalTo: root.topAnchor),
            clipView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        clipView.syncCanvasColorImmediately()
        stageContentClipView = clipView

        // 1. Native macOS Conversation Stream (`OrbitMacStageConversationView` backed by Fenwick-tree
        //    `O(log N)` turn windowing & zero-WebView CoreGraphics `OVDL` v1 vector math/diagrams)
        //    — ALWAYS pinned to 100% full Stage width so its `NSScrollView`, vertical overlay scrollbar,
        //    hit-test region, and macOS 26 Liquid Glass top scroll-edge pocket NEVER shrink or jump inward
        //    during sidebar/inspector transitions. Inner reading-lane width locking & glide read directly
        //    from `syncReserveBox` while preserving all 15 interactive Stage workflows & unit tests.
        let conversationHost = NSHostingView(
            rootView: OrbitMacStageConversationView(
                store: store,
                preferences: preferences,
                controller: conversationController,
                hasFloatingBottomDock: true
            )
        )
        conversationHost.sizingOptions = []
        conversationHost.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(conversationHost)
        NSLayoutConstraint.activate([
            conversationHost.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            conversationHost.trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            conversationHost.topAnchor.constraint(equalTo: clipView.topAnchor),
            conversationHost.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
        ])
        conversationHostingView = conversationHost

        // 0. True Left Conversation Lane Overlay (pass-through container for Empty State +
        //    Composer + `/` `@` autocomplete). When Overview is docked on the right (`>= 996pt`),
        //    `conversationLaneTrailingConstraint` physically stops at `-320pt` so Composer & chrome
        //    never overlap Overview. During animated split transitions, glides in 1:1 lockstep with
        //    `conversationHostingView` at constant `lockedLaneWidth`.
        let lane = OrbitStageConversationLaneView(frame: root.bounds)
        lane.wantsLayer = true
        lane.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(lane)
        let laneLeading = lane.leadingAnchor.constraint(equalTo: clipView.leadingAnchor)
        let laneTrailing = lane.trailingAnchor.constraint(equalTo: clipView.trailingAnchor)
        let laneWidth = lane.widthAnchor.constraint(equalToConstant: 760)
        laneWidth.isActive = false
        conversationLaneLeadingConstraint = laneLeading
        conversationLaneTrailingConstraint = laneTrailing
        conversationLaneWidthConstraint = laneWidth
        NSLayoutConstraint.activate([
            laneLeading,
            laneTrailing,
            lane.topAnchor.constraint(equalTo: clipView.topAnchor),
            lane.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
        ])
        conversationLaneView = lane

        // 2. Empty / Boot State Overlay (centered naturally inside `conversationLaneView`!)
        let emptyHost = NSHostingView(
            rootView: OrbitStageEmptyStateView(
                store: store,
                preferences: preferences,
                hostState: emptyStateHostState
            )
        )
        emptyHost.translatesAutoresizingMaskIntoConstraints = false
        lane.addSubview(emptyHost)
        let emptyCenterX = emptyHost.centerXAnchor.constraint(equalTo: lane.centerXAnchor)
        emptyStateCenterXConstraint = emptyCenterX
        NSLayoutConstraint.activate([
            emptyCenterX,
            emptyHost.centerYAnchor.constraint(equalTo: lane.centerYAnchor, constant: -48),
            emptyHost.widthAnchor.constraint(lessThanOrEqualTo: lane.widthAnchor, constant: -48),
        ])
        emptyStateHostingView = emptyHost

        // 2b. Serene Leading-Edge macOS 26 Liquid Glass Outline Jump Rail
        // Mounted directly on `root` at `leading = 0` so it stays glued to Stage's leading edge
        // during locked-lane split glides and its Liquid Glass popovers are never clipped.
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

        // 3. Bottom-Pinned Floating Composer + Pending Decisions Deck (physically scoped inside left lane!)
        let bottomHost = NSHostingView(
            rootView: OrbitStageBottomDockView(
                store: store,
                preferences: preferences,
                dockMetrics: paneDockMetrics,
                hostState: bottomDockHostState
            )
        )
        bottomHost.sizingOptions = [.intrinsicContentSize]
        bottomHost.postsFrameChangedNotifications = true
        bottomHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bottomHost.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomHost.translatesAutoresizingMaskIntoConstraints = false
        lane.addSubview(bottomHost)
        let dockedBottom = bottomHost.bottomAnchor.constraint(equalTo: lane.bottomAnchor)
        let centeredY = bottomHost.centerYAnchor.constraint(equalTo: lane.centerYAnchor, constant: -16)
        centeredY.priority = .defaultHigh
        let centeredTopClamp = bottomHost.topAnchor.constraint(
            greaterThanOrEqualTo: lane.safeAreaLayoutGuide.topAnchor,
            constant: 16
        )
        let centeredBottomClamp = bottomHost.bottomAnchor.constraint(
            lessThanOrEqualTo: lane.bottomAnchor,
            constant: -16
        )
        NSLayoutConstraint.activate([
            bottomHost.leadingAnchor.constraint(equalTo: lane.leadingAnchor),
            bottomHost.trailingAnchor.constraint(equalTo: lane.trailingAnchor),
            dockedBottom,
        ])
        bottomDockDockedBottomConstraint = dockedBottom
        bottomDockCenteredYConstraint = centeredY
        bottomDockCenteredTopClampConstraint = centeredTopClamp
        bottomDockCenteredBottomClampConstraint = centeredBottomClamp
        bottomDockHostingView = bottomHost
        // React synchronously in the same RunLoop tick as `selectSession` / `startNewSessionDraft` /
        // `openAutomations` / `openPersonalAgent` so `conversationLaneTrailingConstraint` and the
        // Overview column are at their final width BEFORE SwiftUI paints the first frame.
        stageContextObserver.observe(
            name: OrbitMacAppStore.stageContextDidChangeNotification,
            object: store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isViewLoaded else { return }
                self.syncStageState()
            }
        }
        // Observe `frameDidChangeNotification` directly on `bottomDockHostingView` because intrinsic
        // SwiftUI height shrinks inside `conversationLaneView` (e.g. clearing a draft/image after Send,
        // collapsing Plan/Goal shelves, or switching sessions) do NOT always trigger `root.viewDidLayout()`.
        bottomDockFrameObserver.observe(
            name: NSView.frameDidChangeNotification,
            object: bottomHost,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.rebaseLaunchpadSlideAfterHeightChangeIfNeeded()
                    self?.syncBottomDockHeightIfNeeded()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.rebaseLaunchpadSlideAfterHeightChangeIfNeeded()
                    self?.syncBottomDockHeightIfNeeded()
                }
            }
        }

        // 3a. Native macOS Right-Side Stage Overview Liquid Glass Card:
        //     - On wide windows (`>= 996pt`), sits beside `conversationLaneView` in a TRUE left/right split
        //       (`conversationLaneTrailingConstraint = -320pt`) while preserving its unclipped Liquid Glass card style.
        //     - On narrow windows (`< 996pt`), appears only as an explicit floating Liquid Glass popover.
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
        overviewHost.sizingOptions = [.intrinsicContentSize]
        overviewHost.isInteractiveForHitTest = false
        overviewHost.isDockedColumnMode = false
        overviewHost.clipsToBounds = false
        overviewHost.wantsLayer = true
        overviewHost.alphaValue = 0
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

    override func viewWillAppear() {
        super.viewWillAppear()
        syncTopSafeAreaInsetIfNeeded(immediate: true)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        syncTopSafeAreaInsetIfNeeded(immediate: true)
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
        endSplitTransition()
        overviewIdleTeardownTask?.cancel()
        overviewIdleTeardownTask = nil
        isObserving = false
        observationGeneration &+= 1
        overviewPopoverMonitor.stop()
        outlineRailModel.resetTransientState()
        outlineRailHostingView?.teardownEventMonitor()
    }

    override func viewWillLayout() {
        super.viewWillLayout()
        if activeSplitTransitionPlan != nil {
            let currentSize = view.bounds.size
            let heightChanged = abs(currentSize.height - lastLayoutStageSize.height) > 1.0
            if !heightChanged && (view.window?.inLiveResize != true) {
                if abs(currentSize.width - lastSplitSyncedStageWidth) > 0.25 {
                    lastSplitSyncedStageWidth = currentSize.width
                    lastLayoutStageSize = currentSize
                    updateSplitTransitionProgress(forStageWidth: currentSize.width, fromWillLayout: true)
                }
            }
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let currentSize = view.bounds.size
        let currentTopInset = view.safeAreaInsets.top + 12
        syncTopSafeAreaInsetIfNeeded()
        if activeSplitTransitionPlan != nil {
            let heightChanged = abs(currentSize.height - lastLayoutStageSize.height) > 1.0
            if heightChanged || (view.window?.inLiveResize == true) {
                lastLayoutStageSize = currentSize
                lastLayoutTopInset = currentTopInset
                endSplitTransition()
            } else if abs(currentSize.width - lastSplitSyncedStageWidth) > 0.25 {
                lastSplitSyncedStageWidth = currentSize.width
                lastLayoutStageSize = currentSize
                lastLayoutTopInset = currentTopInset
                updateSplitTransitionProgress(forStageWidth: currentSize.width, fromWillLayout: false)
                return
            } else {
                return
            }
        }
        if abs(currentSize.width - lastLayoutStageSize.width) > 0.5
            || abs(currentSize.height - lastLayoutStageSize.height) > 0.5
            || abs(currentTopInset - lastLayoutTopInset) > 0.5 {
            lastLayoutStageSize = currentSize
            lastLayoutTopInset = currentTopInset
            _ = syncOverviewLayout(deferStoreMutations: true)
        }
        syncBottomDockHeightIfNeeded()
    }

    // MARK: - Zero-Reflow Split-Pane Transition Coordination

    /// Begins a coordinated Stage transition synchronized 1:1 with AppKit's split-pane
    /// collapse/expand animation: `conversationHostingView` (`NSScrollView` + vertical scrollbar)
    /// stays permanently pinned to 100% full Stage width while ONLY the inner reading lane &
    /// Composer lock once to `min(laneTo, capWidth)` and glide horizontally at 120Hz with zero
    /// intermediate TextKit / SwiftUI reflows and 0.0pt settle delta on completion.
    @discardableResult
    func beginSplitTransition(
        targetStageWidth: CGFloat,
        duration: TimeInterval = 0.22
    ) -> UInt64 {
        loadViewIfNeeded()
        splitTransitionGeneration &+= 1
        let gen = splitTransitionGeneration
        splitTransitionFallbackWorkItem?.cancel()
        splitTransitionFallbackWorkItem = nil

        let currentStageWidth = view.bounds.width
        let stageHeight = view.bounds.height
        let topInset = view.safeAreaInsets.top + 12
        guard store.workspacePanel == .conversation,
              currentStageWidth > 1,
              targetStageWidth > 1,
              abs(targetStageWidth - currentStageWidth) > 0.5 else {
            if activeSplitTransitionPlan != nil || splitTransitionPerfToken != nil {
                endSplitTransition(generation: gen)
            }
            _ = syncOverviewLayout(deferStoreMutations: false)
            return gen
        }

        let hasActiveConversation = !store.isDraftNewSession && store.activeScope != nil
        let previousPlan = activeSplitTransitionPlan
        let overrideStartCenterX: CGFloat? = {
            guard let prev = previousPlan else { return nil }
            let liveGeo = conversationController.syncReserveBox.geometry
            let currentMinX = liveGeo.lockedLaneWidth != nil
                ? liveGeo.lockedMinX
                : (conversationLaneLeadingConstraint?.constant ?? prev.startMinX)
            return currentMinX + prev.lockedLaneWidth * 0.5
        }()
        let liveCurrentReserve = currentOverviewReserveWidth
        let scrollerAllowance = activeStageScrollerAllowance
        let plan = OrbitMacStageOverviewLogic.planSplitTransition(
            currentStageWidth: currentStageWidth,
            targetStageWidth: targetStageWidth,
            stageHeight: stageHeight,
            topInset: topInset,
            wasDocked: lastOverviewCanDock,
            currentOverviewReserve: liveCurrentReserve,
            isDesktopOpenPref: preferences.isOverviewPanelOpen,
            isPopoverOpen: store.isOverviewPopoverOpen,
            hasActiveConversation: hasActiveConversation,
            maxReadingWidth: preferences.density.stageMaxReadingWidth,
            scrollerAllowance: scrollerAllowance,
            overrideStartCenterX: overrideStartCenterX
        )

        if splitTransitionPerfToken == nil {
            splitTransitionPerfToken = OrbitMacResizePerformanceState.shared.beginSplitTransition()
        }
        let willReflowAtStart = plan.readingColumnWidthChanges
        if willReflowAtStart {
            conversationController.notifyPrepareForWidthTransition()
        }

        // Pre-apply the predicted final Overview layout at Frame 0 (zero mid-flight whiplash).
        let wasOverviewVisible = isOverviewTargetVisible
            || (overviewPanelHostingView?.isHidden == false && (overviewPanelHostingView?.alphaValue ?? 0) > 0.01)
        let targetLayout = plan.targetOverviewLayout
        lastOverviewCanDock = targetLayout.canDock
        pendingOverviewLayout = nil
        lastAppliedOverviewLayout = targetLayout
        lastLayoutStageSize = view.bounds.size
        lastLayoutTopInset = topInset

        let shouldUpdateSharedCanDock = view.window?.isKeyWindow == true || NSApp.keyWindow == nil
        if shouldUpdateSharedCanDock && store.stageCanDockOverview != targetLayout.canDock {
            store.stageCanDockOverview = targetLayout.canDock
            if targetLayout.canDock && store.isOverviewPopoverOpen {
                store.isOverviewPopoverOpen = false
            }
        }
        if overviewHostState.isDocked != targetLayout.isDocked {
            overviewHostState.isDocked = targetLayout.isDocked
        }
        if abs(overviewHostState.maxHeight - targetLayout.maxHeight) > 1.0 {
            overviewHostState.maxHeight = targetLayout.maxHeight
        }
        syncOverviewPopoverDismissMonitor(layout: targetLayout)
        overviewPanelHostingView?.isDockedColumnMode = false

        let allowMotion = (view.window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if wasOverviewVisible && !targetLayout.isVisible {
            // Overview is undocking as the side panel enters: fade out immediately at Frame 0.
            splitTransitionNeedsDelayedOverviewReveal = false
            applyOverviewPanelVisibility(
                wantsVisible: false,
                shouldAnimate: allowMotion,
                fadeOutDuration: 0.14
            )
        } else if !wasOverviewVisible
            && targetLayout.isVisible
            && targetLayout.isDocked
            && targetStageWidth > currentStageWidth
            && currentStageWidth < plan.overviewRevealStageWidth {
            // Overview is newly docking as Stage expands: wait until the retreating panel clears
            // `overviewRevealStageWidth` so Overview fades cleanly into open space without overlap.
            splitTransitionNeedsDelayedOverviewReveal = true
        } else {
            splitTransitionNeedsDelayedOverviewReveal = false
            applyOverviewPanelVisibility(
                wantsVisible: targetLayout.isVisible,
                shouldAnimate: allowMotion
            )
        }

        activeSplitTransitionPlan = plan
        lastSplitSyncedStageWidth = currentStageWidth
        syncOutlineRailVisibility(forLaneWidth: max(1, targetStageWidth - targetLayout.reserveWidth))
        stageContentClipView.syncCanvasColorImmediately()

        // Lock ONLY the inner reading lane width (`syncReserveBox`) and Composer lane while
        // keeping `conversationHostingView` (`NSScrollView` + vertical scrollbar) pinned to
        // 100% full Stage width at all times — 0 TextKit reflows and 0 scrollbar/scroll-area shift!
        Self.withoutImplicitAnimations {
            let transitionOverlayReserve: CGFloat = splitTransitionNeedsDelayedOverviewReveal
                ? 0
                : plan.targetOverviewReserve
            conversationController.setOverviewReserveWidth(transitionOverlayReserve)
            conversationController.syncReserveBox.setLockedLane(
                width: plan.lockedLaneWidth,
                minX: plan.startMinX
            )
            conversationController.bumpLaneLayoutRevision()
            if abs(bottomDockHostState.overviewReserveWidth) > 0.5 {
                bottomDockHostState.overviewReserveWidth = 0
            }

            conversationLaneTrailingConstraint?.isActive = false
            conversationLaneWidthConstraint?.constant = plan.lockedLaneWidth
            conversationLaneWidthConstraint?.isActive = true
            conversationLaneLeadingConstraint?.constant = plan.startMinX

            conversationHostingView?.needsLayout = true
            stageContentClipView.layoutSubtreeIfNeeded()
        }
        // Immediately sync Composer's laid-out `bottomDockInset` on Tick 0 whenever the reading
        // column changed width so wrapped dock height settles BEFORE the slide starts instead
        // of shifting bottom conversation content a second time after completion.
        if willReflowAtStart {
            syncBottomDockHeightIfNeeded(immediate: true)
        }

        if abs(currentOverviewReserveWidth - targetLayout.reserveWidth) > 0.5 {
            currentOverviewReserveWidth = targetLayout.reserveWidth
            onOverviewReserveWidthChanged?(targetLayout.reserveWidth)
        }

        // Safety fallback so Stage can never remain in transition mode if AppKit cancels completion.
        let fallbackDelay = max(0.28, duration + 0.16)
        let fallbackItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.endSplitTransition(generation: gen)
            }
        }
        splitTransitionFallbackWorkItem = fallbackItem
        DispatchQueue.main.asyncAfter(deadline: .now() + fallbackDelay, execute: fallbackItem)
        return gen
    }

    /// Synchronizes Stage lane geometry 1:1 with AppKit's live split width on every frame
    /// (invoked from `viewWillLayout()` BEFORE subviews lay out for zero 1-frame lag).
    func updateSplitTransitionProgress(forStageWidth stageWidth: CGFloat, fromWillLayout: Bool = false) {
        guard let plan = activeSplitTransitionPlan else { return }
        let nextMinX = plan.interpolatedMinX(forStageWidth: stageWidth)
        let currentMinX = conversationController.syncReserveBox.geometry.lockedMinX
        if abs(currentMinX - nextMinX) > 0.25 {
            Self.withoutImplicitAnimations {
                conversationController.syncReserveBox.setLockedLane(
                    width: plan.lockedLaneWidth,
                    minX: nextMinX
                )
                conversationLaneLeadingConstraint?.constant = nextMinX
                if !fromWillLayout {
                    conversationHostingView?.needsLayout = true
                    stageContentClipView.layoutSubtreeIfNeeded()
                }
            }
        }
        if splitTransitionNeedsDelayedOverviewReveal && stageWidth >= plan.overviewRevealStageWidth {
            splitTransitionNeedsDelayedOverviewReveal = false
            // Yield trailing bottom-fade / jump-to-latest reserve as Overview fades in; the inner
            // reading lane remains locked at `(lockedLaneWidth, nextMinX)` so text never shifts.
            conversationController.setOverviewReserveWidth(plan.targetOverviewReserve)
            let allowMotion = (view.window?.isVisible == true)
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            applyOverviewPanelVisibility(
                wantsVisible: plan.targetOverviewLayout.isVisible,
                shouldAnimate: allowMotion,
                fadeInDuration: 0.18
            )
        }
    }

    /// Finalizes the split transition and reconciles resting `@Observable` reserve / scroll state
    /// against Stage's exact final bounds (0.0pt visual shift on completion).
    func endSplitTransition(generation: UInt64? = nil) {
        if let generation, generation != splitTransitionGeneration {
            return
        }
        splitTransitionFallbackWorkItem?.cancel()
        splitTransitionFallbackWorkItem = nil

        let completedPlan = activeSplitTransitionPlan
        let hadTransition = (completedPlan != nil) || (splitTransitionPerfToken != nil)
        activeSplitTransitionPlan = nil
        lastSplitSyncedStageWidth = -1
        splitTransitionNeedsDelayedOverviewReveal = false

        let perfTokenToRelease = splitTransitionPerfToken
        splitTransitionPerfToken = nil
        defer {
            if let perfTokenToRelease {
                OrbitMacResizePerformanceState.shared.endSplitTransition(token: perfTokenToRelease)
            }
            if hadTransition {
                conversationController.notifyDidEndWidthTransition()
            }
        }
        guard hadTransition else { return }

        Self.withoutImplicitAnimations {
            // Pre-compute final Overview layout & update `syncReserveBox` BEFORE unlocking
            // `conversationHostingView` back to full Stage width so `OrbitStageLaneReserveLayout`
            // observes the exact matching `(finalStageWidth, finalReserve)` pair synchronously
            // on the very first layout pass (zero 1-frame over-expansion or vertical jump!).
            lastAppliedOverviewLayout = nil
            let finalLayout = OrbitMacStageOverviewLogic.resolveDockLayout(
                stageWidth: view.bounds.width,
                stageHeight: view.bounds.height,
                topInset: view.safeAreaInsets.top + 12,
                wasDocked: lastOverviewCanDock,
                isDesktopOpenPref: preferences.isOverviewPanelOpen,
                isPopoverOpen: store.isOverviewPopoverOpen,
                hasActiveConversation: store.workspacePanel == .conversation
                    && !store.isDraftNewSession
                    && store.activeScope != nil
            )
            let liveGeo = conversationController.syncReserveBox.geometry
            let finalLaneWidth = max(1, view.bounds.width - finalLayout.reserveWidth)
            let scrollerAllowance = activeStageScrollerAllowance
            let finalInset = OrbitStageLaneMetrics.horizontalInset(forLaneWidth: finalLaneWidth)
            let expectedCap = preferences.density.stageMaxReadingWidth + finalInset * 2 + scrollerAllowance
            let expectedFinalLockedWidth = max(1, min(finalLaneWidth, expectedCap))
            let expectedFinalLockedMinX = max(0, (finalLaneWidth - expectedFinalLockedWidth) * 0.5)
            let needsConversationLaneRelayout: Bool = {
                guard let lockedW = liveGeo.lockedLaneWidth else { return true }
                return abs(lockedW - expectedFinalLockedWidth) > 0.5
                    || abs(liveGeo.lockedMinX - expectedFinalLockedMinX) > 0.5
            }()
            conversationController.syncReserveBox.clearLockedLane(trailingReserve: finalLayout.reserveWidth)
            conversationController.setOverviewReserveWidth(finalLayout.reserveWidth)
            if needsConversationLaneRelayout {
                conversationController.bumpLaneLayoutRevision()
            }
            conversationLaneTrailingConstraint?.constant = -finalLayout.reserveWidth

            conversationLaneWidthConstraint?.isActive = false
            conversationLaneLeadingConstraint?.constant = 0
            conversationLaneTrailingConstraint?.isActive = true

            _ = syncOverviewLayout(deferStoreMutations: false)
            if needsConversationLaneRelayout {
                conversationHostingView?.needsLayout = true
            }
            stageContentClipView.layoutSubtreeIfNeeded()
        }
        lastLayoutStageSize = view.bounds.size
        syncRestingLaneMetrics()
        syncBottomDockHeightIfNeeded(immediate: true)
    }

    /// Reconciles exact 1pt TextKit wrapping, turn-height cache width bucket, Outline Rail
    /// visibility, and bottom dock inset once a live split-divider drag ends (snapping cleanly
    /// out of `8pt` coarse drag measurements with 0pt lingering scroll gap).
    func finishLiveSplitDividerDrag() {
        guard isViewLoaded, activeSplitTransitionPlan == nil else { return }
        _ = syncOverviewLayout(deferStoreMutations: false)
        syncRestingLaneMetrics()
        Self.withoutImplicitAnimations {
            conversationController.bumpLaneLayoutRevision()
            conversationHostingView?.needsLayout = true
            stageContentClipView.layoutSubtreeIfNeeded()
        }
        syncBottomDockHeightIfNeeded(immediate: true)
        conversationController.notifyDidEndWidthTransition()
    }

    private func syncRestingLaneMetrics() {
        let stageWidth = view.bounds.width
        guard stageWidth > 1 else { return }
        let laneWidth = max(1, stageWidth - currentOverviewReserveWidth)
        let scrollerAllowance = activeStageScrollerAllowance
        let colWidth = OrbitStageLaneMetrics.readingColumnWidth(
            forLaneWidth: laneWidth,
            maxReadingWidth: preferences.density.stageMaxReadingWidth,
            compactMode: false,
            scrollerAllowance: scrollerAllowance
        )
        conversationController.updateRestingReadingColumnWidth(colWidth)
        syncOutlineRailVisibility(forLaneWidth: laneWidth)
    }

    private func syncOutlineRailVisibility(forLaneWidth laneWidth: CGFloat? = nil) {
        let isConversationMode = store.workspacePanel == .conversation
        let resolvedLaneWidth: CGFloat = {
            if let laneWidth, laneWidth > 1 { return laneWidth }
            let stageW = view.bounds.width
            return stageW > 1 ? max(1, stageW - currentOverviewReserveWidth) : OrbitStageLaneMetrics.regularInsetMinLaneWidth
        }()
        let showOutline = isConversationMode
            && outlineRailModel.entries.count >= 2
            && OrbitStageLaneMetrics.showsOutlineRail(forLaneWidth: resolvedLaneWidth)
        if outlineRailHostingView?.isHidden != !showOutline {
            outlineRailHostingView?.isHidden = !showOutline
        }
        if outlineRailModel.isVisible != showOutline {
            outlineRailModel.isVisible = showOutline
        }
    }

    func syncTopSafeAreaInsetIfNeeded(immediate: Bool = false) {
        let topSafe = view.safeAreaInsets.top.isFinite ? max(0, view.safeAreaInsets.top) : 0
        if !immediate, abs(lastMeasuredTopSafeAreaInset - topSafe) <= 0.5 {
            return
        }
        lastMeasuredTopSafeAreaInset = topSafe
        if immediate {
            pendingTopSafeAreaInset = nil
            conversationController.updateTopSafeAreaInset(topSafe)
            return
        }
        let needsSchedule = pendingTopSafeAreaInset == nil
        pendingTopSafeAreaInset = topSafe
        if needsSchedule {
            DispatchQueue.main.async { [weak self] in
                guard let self, let inset = self.pendingTopSafeAreaInset else { return }
                self.pendingTopSafeAreaInset = nil
                self.conversationController.updateTopSafeAreaInset(inset)
            }
        }
    }

    func syncBottomDockHeightIfNeeded(immediate: Bool = false) {
        // Gate bottom dock inset reactions strictly on visible laid-out height changes
        // without calling synchronous `fittingSize` inside `viewDidLayout()`.
        guard !bottomDockHostState.isCenteredLaunchpad,
              let bottomHost = bottomDockHostingView,
              !bottomHost.isHidden else { return }
        let visibleDockHeight = OrbitStageBottomDockLayout.visibleDockHeight(
            forHostingViewHeight: bottomHost.frame.height
        )
        guard visibleDockHeight > 1.0 else { return }
        if !immediate, abs(lastMeasuredBottomDockHeight - visibleDockHeight) <= 1.0 {
            return
        }
        lastMeasuredBottomDockHeight = visibleDockHeight
        if immediate {
            pendingDockInsetHeight = nil
            paneDockMetrics.updateBottomDockHeight(visibleDockHeight)
            if abs(conversationController.bottomDockInset - visibleDockHeight) > 1.0 {
                conversationController.bottomDockInset = visibleDockHeight
            }
            return
        }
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
    func syncOverviewLayout(deferStoreMutations: Bool = false) -> Bool {
        if activeSplitTransitionPlan != nil {
            let currentScopeKey = store.activeScope?.storageKey ?? "__none__"
            let switchedAwayFromConversation = store.workspacePanel != .conversation
                || (!lastOverviewScopeKey.isEmpty && currentScopeKey != lastOverviewScopeKey)
            if switchedAwayFromConversation {
                endSplitTransition()
            } else {
                // Keep the predicted target Overview layout locked until the split animation settles
                // so mid-flight `observeStateChanges` or `viewDidLayout` ticks never trigger whiplash.
                return false
            }
        }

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
        // Synchronously update the non-observed reserve mirror BEFORE SwiftUI lays out this frame
        // so dragging across the `996pt` dock boundary never hits a 1-frame `(narrowWidth, 320pt)`
        // text-column crush while `@Observable` host updates coalesce cleanly on the next turn.
        conversationController.syncReserveBox.trailingReserve = layout.reserveWidth
        if deferStoreMutations {
            let liveLaneWidth = max(1, stageWidth - layout.reserveWidth)
            let wantsOutline = store.workspacePanel == .conversation
                && outlineRailModel.entries.count >= 2
                && OrbitStageLaneMetrics.showsOutlineRail(forLaneWidth: liveLaneWidth)
            if outlineRailHostingView?.isHidden != !wantsOutline {
                outlineRailHostingView?.isHidden = !wantsOutline
            }
            if lastAppliedOverviewLayout == layout && pendingOverviewLayout == nil {
                if !OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: view.window) {
                    DispatchQueue.main.async { [weak self] in
                        self?.syncRestingLaneMetrics()
                    }
                }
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
                    guard self.activeSplitTransitionPlan == nil else { return }
                    _ = self.applyOverviewLayout(pending)
                }
            }
            return abs(currentOverviewReserveWidth - layout.reserveWidth) > 0.5
        }
        pendingOverviewLayout = nil
        return applyOverviewLayout(layout)
    }

    private func applyOverviewPanelVisibility(
        wantsVisible: Bool,
        shouldAnimate: Bool,
        fadeInDuration: CFTimeInterval = 0.20,
        fadeOutDuration: CFTimeInterval = 0.16
    ) {
        guard let overviewHost = overviewPanelHostingView else {
            if overviewHostState.isVisible != wantsVisible {
                overviewHostState.isVisible = wantsVisible
            }
            return
        }
        guard isOverviewTargetVisible != wantsVisible
            || (wantsVisible && overviewHost.isHidden)
            || (!wantsVisible && !overviewHost.isHidden && overviewHost.alphaValue > 0.01) else {
            return
        }
        isOverviewTargetVisible = wantsVisible
        overviewTransitionGeneration &+= 1
        let gen = overviewTransitionGeneration
        overviewHost.wantsLayer = true
        overviewHost.isInteractiveForHitTest = wantsVisible

        if wantsVisible {
            overviewIdleTeardownTask?.cancel()
            overviewIdleTeardownTask = nil
            if !overviewHostState.isVisible {
                overviewHostState.isVisible = true
            }
            if shouldAnimate {
                let startAlpha: CGFloat = overviewHost.isHidden ? 0 : overviewHost.alphaValue
                Self.withoutImplicitAnimations {
                    overviewHost.isHidden = false
                    overviewHost.alphaValue = 1
                    overviewHost.layer?.transform = CATransform3DIdentity
                }
                if let layer = overviewHost.layer {
                    layer.removeAnimation(forKey: "orbit.overviewFade")
                    layer.removeAnimation(forKey: "orbit.overviewSlide")
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = Float(startAlpha)
                    fade.toValue = 1.0
                    fade.duration = fadeInDuration
                    fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    layer.add(fade, forKey: "orbit.overviewFade")

                    let slide = CABasicAnimation(keyPath: "transform.translation.x")
                    slide.fromValue = startAlpha <= 0.02 ? 14.0 : 0.0
                    slide.toValue = 0.0
                    slide.duration = fadeInDuration
                    slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    layer.add(slide, forKey: "orbit.overviewSlide")
                }
            } else {
                Self.withoutImplicitAnimations {
                    overviewHost.layer?.removeAnimation(forKey: "orbit.overviewFade")
                    overviewHost.layer?.removeAnimation(forKey: "orbit.overviewSlide")
                    overviewHost.alphaValue = 1
                    overviewHost.layer?.transform = CATransform3DIdentity
                    overviewHost.isHidden = false
                }
            }
        } else if shouldAnimate && !overviewHost.isHidden {
            let startAlpha = overviewHost.alphaValue
            Self.withoutImplicitAnimations {
                overviewHost.alphaValue = 0
                overviewHost.layer?.transform = CATransform3DIdentity
            }
            if let layer = overviewHost.layer {
                layer.removeAnimation(forKey: "orbit.overviewFade")
                layer.removeAnimation(forKey: "orbit.overviewSlide")
                CATransaction.begin()
                CATransaction.setCompletionBlock { [weak self, weak overviewHost] in
                    Task { @MainActor [weak self, weak overviewHost] in
                        guard let self,
                              let overviewHost,
                              self.overviewTransitionGeneration == gen,
                              !self.isOverviewTargetVisible else {
                            return
                        }
                        Self.withoutImplicitAnimations {
                            overviewHost.isHidden = true
                            overviewHost.layer?.transform = CATransform3DIdentity
                        }
                        self.scheduleOrApplyOverviewTeardownAfterHide(generation: gen)
                    }
                }
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = Float(startAlpha)
                fade.toValue = 0.0
                fade.duration = fadeOutDuration
                fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
                layer.add(fade, forKey: "orbit.overviewFade")

                let slide = CABasicAnimation(keyPath: "transform.translation.x")
                slide.fromValue = 0.0
                slide.toValue = 14.0
                slide.duration = fadeOutDuration
                slide.timingFunction = CAMediaTimingFunction(name: .easeIn)
                layer.add(slide, forKey: "orbit.overviewSlide")
                CATransaction.commit()
            }
        } else {
            Self.withoutImplicitAnimations {
                overviewHost.layer?.removeAnimation(forKey: "orbit.overviewFade")
                overviewHost.layer?.removeAnimation(forKey: "orbit.overviewSlide")
                overviewHost.alphaValue = 0
                overviewHost.layer?.transform = CATransform3DIdentity
                overviewHost.isHidden = true
            }
            scheduleOrApplyOverviewTeardownAfterHide(generation: gen)
        }
    }

    /// Keeps `OrbitMacStageOverviewPanel` + its macOS 26 Tahoe `NSGlassEffectView` warm for 20s
    /// when temporarily parked by an open Right Inspector (`isOverviewPanelOpen == true`), so
    /// collapsing the Inspector reveals Overview via a `<0.3ms` pure-GPU fade instead of a 60ms
    /// mid-animation SwiftUI + Liquid Glass mount stall. Explicitly closed Overviews tear down
    /// immediately; parked Overviews still tear down cleanly after 20s idle.
    private func scheduleOrApplyOverviewTeardownAfterHide(generation: UInt64) {
        overviewIdleTeardownTask?.cancel()
        overviewIdleTeardownTask = nil
        let isTemporarilyParkedForSplit = preferences.isOverviewPanelOpen
            && store.workspacePanel == .conversation
            && !store.isDraftNewSession
            && store.activeScope != nil
        if !isTemporarilyParkedForSplit {
            if overviewHostState.isVisible {
                overviewHostState.isVisible = false
            }
            return
        }
        overviewIdleTeardownTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.overviewTransitionGeneration == generation,
                  !self.isOverviewTargetVisible else {
                return
            }
            if self.overviewHostState.isVisible {
                self.overviewHostState.isVisible = false
            }
        }
    }

    @discardableResult
    private func applyOverviewLayout(_ layout: OrbitOverviewDockLayout) -> Bool {
        let shouldUpdateSharedCanDock = view.window?.isKeyWindow == true || NSApp.keyWindow == nil
        let currentScopeKey = store.activeScope?.storageKey ?? "__none__"
        let hasActiveConversation = store.workspacePanel == .conversation
            && !store.isDraftNewSession
            && store.activeScope != nil
        // Short-circuit duplicate `observeStateChanges` ticks that arrive immediately after
        // synchronous `stageContextDidChangeNotification` when layout + visibility already match.
        if lastAppliedOverviewLayout == layout
            && currentScopeKey == lastOverviewScopeKey
            && hasActiveConversation == lastOverviewHasActiveConversation
            && pendingOverviewLayout == nil
            && (!shouldUpdateSharedCanDock || store.stageCanDockOverview == layout.canDock)
            && overviewHostState.isDocked == layout.isDocked
            && isOverviewTargetVisible == layout.isVisible {
            return false
        }
        lastAppliedOverviewLayout = layout
        if shouldUpdateSharedCanDock && store.stageCanDockOverview != layout.canDock {
            store.stageCanDockOverview = layout.canDock
            if layout.canDock && store.isOverviewPopoverOpen {
                store.isOverviewPopoverOpen = false
            }
        }

        let isDockedColumn = layout.isDocked
        if overviewHostState.isDocked != isDockedColumn {
            overviewHostState.isDocked = isDockedColumn
        }
        if abs(overviewHostState.maxHeight - layout.maxHeight) > 1.0 {
            overviewHostState.maxHeight = layout.maxHeight
        }
        syncOverviewPopoverDismissMonitor(layout: layout)

        let isSameConversationContext = (currentScopeKey == lastOverviewScopeKey)
            && (hasActiveConversation == lastOverviewHasActiveConversation)
        lastOverviewScopeKey = currentScopeKey
        lastOverviewHasActiveConversation = hasActiveConversation
        // Snap immediately when entering/switching conversations (so Overview never squeezes the
        // conversation stream from right to left on load); only animate explicit toggles within
        // the same active conversation.
        let shouldAnimate = isSameConversationContext
            && (view.window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        // Preserve the native macOS 26 Liquid Glass card geometry in BOTH docked split mode
        // and narrow popover mode; `conversationLaneTrailingConstraint = -320pt` physically
        // isolates the entire left lane (Stream, Scrollbar, Composer, Empty State, Banners)
        // while transparent shadow-bleed margins pass clicks straight through.
        overviewPanelHostingView?.isDockedColumnMode = false

        // Update the TRUE Auto Layout left/right split width (`conversationLaneTrailingConstraint`).
        let targetLaneTrailing = -layout.reserveWidth
        let laneTrailingChanged: Bool = {
            guard let laneTrailing = conversationLaneTrailingConstraint else { return false }
            return abs(laneTrailing.constant - targetLaneTrailing) > 0.5
        }()
        if let laneTrailing = conversationLaneTrailingConstraint, laneTrailingChanged {
            Self.withoutImplicitAnimations {
                laneTrailing.constant = targetLaneTrailing
                conversationLaneView.superview?.layoutSubtreeIfNeeded()
            }
        }

        // Smooth GPU-composited show/hide transition for the Overview column / popover.
        applyOverviewPanelVisibility(wantsVisible: layout.isVisible, shouldAnimate: shouldAnimate)

        // `conversationHostingView` spans the full Stage width so its native macOS overlay
        // scrollbar hugs the far-right window edge; inner content/overlays reserve `layout.reserveWidth`
        // so nothing ever slides beneath the docked Overview card. Meanwhile `conversationLaneView`
        // physically stops at `-320pt`, so Composer & Empty State keep reserve `0` (zero double-reserve!).
        conversationController.setOverviewReserveWidth(layout.reserveWidth)
        if abs(bottomDockHostState.overviewReserveWidth) > 0.5 {
            bottomDockHostState.overviewReserveWidth = 0
        }
        if let emptyX = emptyStateCenterXConstraint, abs(emptyX.constant) > 0.5 {
            emptyX.constant = 0
        }

        let reserveChanged = abs(currentOverviewReserveWidth - layout.reserveWidth) > 0.5
        if reserveChanged {
            currentOverviewReserveWidth = layout.reserveWidth
            onOverviewReserveWidthChanged?(layout.reserveWidth)
        }
        if !OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: view.window) {
            syncRestingLaneMetrics()
        } else {
            syncOutlineRailVisibility()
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
        // New conversation launchpad (aligned with Raycast Agents, Codex & Claude):
        // unify heading, project/worktree context bar, floating Composer, and quiet shortcut hints
        // into one optically centered unit, then glide smoothly to the bottom dock on first send.
        let isCenteredLaunchpad = isConversationMode
            && store.bootState == .ready
            && store.isDraftNewSession
            && turns.isEmpty
            && !isRewoundToZero
        let showEmpty = isConversationMode && turns.isEmpty && !isRewoundToZero && !isCenteredLaunchpad
        if let emptyHost = emptyStateHostingView, emptyHost.isHidden != !showEmpty {
            emptyHost.isHidden = !showEmpty
        }
        if emptyStateHostState.isVisible != showEmpty {
            emptyStateHostState.isVisible = showEmpty
        }
        applyBottomDockLaunchpadLayout(isCentered: isCenteredLaunchpad)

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

        syncOutlineRailVisibility()
    }

    private func applyBottomDockLaunchpadLayout(isCentered: Bool) {
        let wasCentered = bottomDockHostState.isCenteredLaunchpad
        let needsConstraintSync = !hasAppliedInitialLaunchpadLayout
            || (isCentered && bottomDockCenteredYConstraint?.isActive != true)
            || (!isCentered && bottomDockDockedBottomConstraint?.isActive != true)
        guard wasCentered != isCentered || needsConstraintSync else { return }

        hasAppliedInitialLaunchpadLayout = true
        pendingLaunchpadSlideOriginPillY = nil
        lastLaunchpadSlideDeltaYForTest = 0

        // Snap Auto Layout + SwiftUI state synchronously with ALL implicit & GPU slide animations
        // disabled so Composer never glides or shifts when switching conversations or Launchpad.
        Self.withoutImplicitAnimations {
            bottomDockHostingView?.layer?.removeAnimation(forKey: "orbit.launchpadSlide")
            bottomDockHostState.isCenteredLaunchpad = isCentered
            if isCentered {
                bottomDockDockedBottomConstraint?.isActive = false
                bottomDockCenteredTopClampConstraint?.isActive = true
                bottomDockCenteredBottomClampConstraint?.isActive = true
                bottomDockCenteredYConstraint?.isActive = true
            } else {
                bottomDockCenteredYConstraint?.isActive = false
                bottomDockCenteredTopClampConstraint?.isActive = false
                bottomDockCenteredBottomClampConstraint?.isActive = false
                bottomDockDockedBottomConstraint?.isActive = true
            }
            conversationLaneView.layoutSubtreeIfNeeded()
            bottomDockHostingView?.invalidateIntrinsicContentSize()
            bottomDockHostingView?.layoutSubtreeIfNeeded()
        }

        if !isCentered {
            lastMeasuredBottomDockHeight = 0
            syncBottomDockHeightIfNeeded()
        }
    }

    private func rebaseLaunchpadSlideAfterHeightChangeIfNeeded() {
        pendingLaunchpadSlideOriginPillY = nil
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
    var isInteractiveForHitTest: Bool = true
    /// When `true`, the view fills a true docked right column beside `conversationLaneView`
    /// with full-bounds hit-testing; when `false`, it hosts the narrow-window floating Liquid Glass
    /// popover and passes clicks outside `visibleCardBounds` through to Stage.
    var isDockedColumnMode: Bool = false

    var visibleCardBounds: CGRect {
        isDockedColumnMode
            ? bounds
            : OrbitOverviewHostBleedLayout.visibleCardRect(inBounds: bounds, isFlipped: isFlipped)
    }

    func containsCardPoint(fromWindowLocation windowLocation: NSPoint) -> Bool {
        let local = convert(windowLocation, from: nil)
        return visibleCardBounds.contains(local)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractiveForHitTest, !isHidden, alphaValue > 0.01 else { return nil }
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
    var isCenteredLaunchpad: Bool = false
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
                    OrbitMacActivitySpinner(.compact)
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
                    .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                    .orbitPointingHandCursor()
                case .ready:
                    if isHydratingConversation {
                        if showDelayedHydrationSpinner {
                            OrbitMacActivitySpinner(.compact)
                            Text(OrbitL10n.tr("Loading conversation…"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                        } else {
                            // Calm 90ms grace period avoids flashing a spinner during fast local SQLite loads.
                            Color.clear
                                .frame(width: 1, height: 1)
                        }
                    } else if store.fleet.hosts.isEmpty {
                        let bootstrap = store.fleet.localBootstrap
                        let stage = bootstrap?.stage ?? "idle"
                        let optedOut = bootstrap?.optedOut ?? false
                        if !optedOut && (stage == "installing_runtime" || stage == "starting_daemon" || stage == "connecting" || stage == "idle") {
                            OrbitMacActivitySpinner(.compact)
                            Text(
                                stage == "installing_runtime"
                                    ? OrbitL10n.tr("Preparing local Orbit runtime…")
                                    : (stage == "connecting"
                                        ? OrbitL10n.tr("Connecting to this Mac…")
                                        : OrbitL10n.tr("Starting local Orbit engine…"))
                            )
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                        } else {
                            Image(systemName: "laptopcomputer")
                                .font(.system(size: 22, weight: .light))
                                .foregroundStyle(palette.fgMuted)
                            Text(
                                stage == "failed"
                                    ? OrbitL10n.tr("Couldn't start local Orbit engine")
                                    : OrbitL10n.tr("This Mac is disconnected")
                            )
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            if let err = bootstrap?.error, !err.isEmpty {
                                Text(err)
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.danger)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 400)
                            }
                            HStack(spacing: 10) {
                                Button(optedOut ? OrbitL10n.tr("Connect This Mac") : OrbitL10n.tr("Retry")) {
                                    if let desktop = store.session?.desktop {
                                        Task.detached(priority: .userInitiated) {
                                            try? desktop.ensureLocalDaemonReady(forceRetry: true)
                                        }
                                    }
                                }
                                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                                .orbitPointingHandCursor()

                                Button(OrbitL10n.tr("Add Remote Host")) {
                                    store.onOpenSettingsRequested?(.hosts)
                                }
                                .controlSize(.small)
                                .orbitPointingHandCursor()
                            }
                            .padding(.top, 4)
                        }
                    } else if store.isDraftNewSession,
                              let activeHost = store.fleet.activeHost,
                              (activeHost.connectionState == .onlineDirect || activeHost.connectionState == .onlineRelay),
                              activeHost.availableProviders.isEmpty,
                              (store.fleet.detail(forHostId: activeHost.hostId)?.acpAgents.contains(where: { $0.installed && $0.spec.enabled }) != true) {
                        OrbitMacZeroCliInstallCard(
                            store: store,
                            hostId: activeHost.hostId,
                            palette: palette
                        )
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
    /// Bottom padding + quiet shortcut row height reserved beneath the Composer pill in centered Launchpad mode.
    static let launchpadHintsOffset: CGFloat = 12 + 14 + 18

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

                if hostState.isCenteredLaunchpad {
                    OrbitStageLaunchpadHeaderView(palette: palette)
                        .frame(maxWidth: preferences.density.stageMaxReadingWidth)
                        .padding(.bottom, 22)
                }

                OrbitMacComposerBarView(
                    store: store,
                    preferences: preferences,
                    focusNonce: hostState.focusNonce
                )
                .frame(maxWidth: preferences.density.stageMaxReadingWidth)

                if hostState.isCenteredLaunchpad {
                    OrbitStageLaunchpadHintsRow(palette: palette)
                        .frame(maxWidth: preferences.density.stageMaxReadingWidth)
                        .frame(height: 18)
                        .padding(.top, 14)
                }
            }
        }
        .padding(.top, OrbitStageBottomDockLayout.topShadowBleedPadding)
        .padding(.bottom, hostState.isCenteredLaunchpad ? 12 : OrbitStageBottomDockLayout.bottomPadding)
        .modifier(OrbitStageResponsiveDockHorizontalPadding(trailingReserve: hostState.overviewReserveWidth))
        .frame(maxWidth: .infinity)
        .environment(\.orbitPalette, palette)
        .environment(\.orbitDensity, preferences.density)
        .environment(\.orbitStageDockMetrics, dockMetrics)
    }
}

/// Applies the exact same `OrbitStageLaneMetrics.horizontalInset(forLaneWidth:)` as
/// `OrbitStageLaneReserveLayout` synchronously on the single SwiftUI layout pass so Composer
/// and Stage prose align to `0.0pt` across `360pt..2560pt` with zero `@Observable` bounce.
private struct OrbitStageResponsiveDockHorizontalLayout: Layout {
    let trailingReserve: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let effectiveLaneWidth = proposal.width.map { max(1, $0 - trailingReserve) }
            ?? OrbitStageLaneMetrics.regularInsetMinLaneWidth
        let inset = OrbitStageLaneMetrics.horizontalInset(forLaneWidth: effectiveLaneWidth)
        let availableWidth = proposal.width.map { max(1, $0 - inset * 2 - trailingReserve) }
        let childSize = child.sizeThatFits(ProposedViewSize(width: availableWidth, height: proposal.height))
        let totalWidth = proposal.width ?? (childSize.width + inset * 2 + trailingReserve)
        return CGSize(width: totalWidth, height: childSize.height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let child = subviews.first else { return }
        let effectiveLaneWidth = max(1, bounds.width - trailingReserve)
        let inset = OrbitStageLaneMetrics.horizontalInset(forLaneWidth: effectiveLaneWidth)
        let contentWidth = max(1, effectiveLaneWidth - inset * 2)
        child.place(
            at: CGPoint(x: bounds.minX + inset + contentWidth * 0.5, y: bounds.minY),
            anchor: .top,
            proposal: ProposedViewSize(width: contentWidth, height: bounds.height)
        )
    }
}

private struct OrbitStageResponsiveDockHorizontalPadding: ViewModifier {
    let trailingReserve: CGFloat

    func body(content: Content) -> some View {
        OrbitStageResponsiveDockHorizontalLayout(trailingReserve: trailingReserve) {
            content
        }
    }
}

/// Cohesive centered new-conversation heading (inspired by Raycast Agents, Codex & Claude).
/// Omits duplicate `cwd · branch` pills because `OrbitMacComposerHeroHeaderView` directly beneath
/// already renders live Host / Project / Group / Worktree selectors.
private struct OrbitStageLaunchpadHeaderView: View {
    let palette: OrbitPalette

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(palette.subtleFill)
                    .frame(width: 40, height: 40)
                Image(systemName: "sparkles")
                    .font(.system(size: 17, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(palette.fgPrimary.opacity(0.85))
            }
            Text(OrbitL10n.tr("Start a new conversation"))
                .font(.system(size: 24, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(palette.fgPrimary)
                .multilineTextAlignment(.center)
        }
    }
}

/// Whisper-quiet single-line keyboard affordance row below the centered Launchpad composer.
private struct OrbitStageLaunchpadHintsRow: View {
    let palette: OrbitPalette

    var body: some View {
        HStack(spacing: 16) {
            hint(chord: "⌘K", label: OrbitL10n.tr("Commands"))
            hint(chord: "/", label: OrbitL10n.tr("Directives"))
            hint(chord: "@", label: OrbitL10n.tr("Context"))
        }
    }

    private func hint(chord: String, label: String) -> some View {
        HStack(spacing: 5) {
            OrbitMacKbdBadge(chord, compact: true)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.fgFaint)
        }
    }
}
