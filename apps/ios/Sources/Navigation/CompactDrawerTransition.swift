import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

@MainActor
struct ArchiveUndoPlacement<Banner: View>: View {
    @Environment(\.orbitStageDockMetrics) private var dockMetrics
    let viewportHeight: CGFloat
    let headerHeight: CGFloat
    let banner: Banner

    init(
        viewportHeight: CGFloat,
        headerHeight: CGFloat = OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2,
        @ViewBuilder banner: () -> Banner
    ) {
        self.viewportHeight = viewportHeight
        self.headerHeight = headerHeight
        self.banner = banner()
    }

    var body: some View {
        let clearance = max(76, (dockMetrics?.bottomDockHeight ?? 0) + 12)
        let topClearance = headerHeight + (dockMetrics?.topChromeHeight ?? 0) + OrbitSpacing.sm
        let placeAtTop = viewportHeight < clearance + 120
        banner
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(placeAtTop ? .top : .bottom, placeAtTop ? topClearance : clearance)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: placeAtTop ? .top : .bottom)
    }
}

// The two panes are built once by the shell. Interactive translation only invalidates this wrapper.
@MainActor
private extension View {
    @ViewBuilder
    func orbitScopedDrawerOffset<V: Equatable>(x: CGFloat, animation: Animation?, value: V) -> some View {
        if #available(iOS 17.0, *) {
            self.animation(animation) { content in
                content.offset(x: x)
            }
        } else {
            self.offset(x: x)
                .animation(animation, value: value)
        }
    }

    @ViewBuilder
    func orbitScopedDrawerOpacity<V: Equatable>(_ opacity: Double, animation: Animation?, value: V) -> some View {
        if #available(iOS 17.0, *) {
            self.animation(animation) { content in
                content.opacity(opacity)
            }
        } else {
            self.opacity(opacity)
                .animation(animation, value: value)
        }
    }
}

struct CompactDrawerTransition<Stage: View, Drawer: View>: View {
    let isEnabled: Bool
    let requireSafeEdgeForOpen: Bool
    let isModalPresented: Bool
    let canWarmMountDrawer: Bool
    @Binding var isOpen: Bool
    let drawerWidth: CGFloat
    let reduceMotion: Bool
    let onDismissKeyboard: () -> Void
    let stage: Stage
    let drawer: Drawer

    @Environment(\.orbitPalette) private var palette
    @State private var dragTranslation: CGFloat = 0
    @State private var isActivelyDragging = false
    @State private var isDrawerMounted = false
    @State private var isDrawerSettling = false
    @State private var activeSpring: Animation = OrbitMotion.drawerSpring
    @State private var settlingTask: Task<Void, Never>?
    @State private var settlingGeneration: UInt64 = 0

    init(
        isEnabled: Bool = true,
        requireSafeEdgeForOpen: Bool = false,
        isModalPresented: Bool = false,
        canWarmMountDrawer: Bool = true,
        isOpen: Binding<Bool>,
        drawerWidth: CGFloat,
        reduceMotion: Bool,
        onDismissKeyboard: @escaping () -> Void,
        @ViewBuilder stage: () -> Stage,
        @ViewBuilder drawer: () -> Drawer
    ) {
        self.isEnabled = isEnabled
        self.requireSafeEdgeForOpen = requireSafeEdgeForOpen
        self.isModalPresented = isModalPresented
        self.canWarmMountDrawer = canWarmMountDrawer
        _isOpen = isOpen
        self.drawerWidth = drawerWidth
        self.reduceMotion = reduceMotion
        self.onDismissKeyboard = onDismissKeyboard
        self.stage = stage()
        self.drawer = drawer()
    }

    private var progress: CGFloat {
        guard isEnabled, drawerWidth > 0 else { return 0 }
        let base: CGFloat = isOpen ? drawerWidth : 0
        return min(1, max(0, (base + dragTranslation) / drawerWidth))
    }

    var body: some View {
        let currentProgress = progress
        let showCompactDrawer = isEnabled && (isDrawerMounted || isOpen || currentProgress > 0 || isDrawerSettling)
        let drawerSlideAnimation: Animation? = (isEnabled && !isActivelyDragging)
            ? OrbitMotion.resolve(activeSpring, reduceMotion: reduceMotion)
            : nil
        let stageOffsetX: CGFloat = isEnabled ? drawerWidth * currentProgress : 0
        let scrimOpacity: Double = (isEnabled && (currentProgress > 0 || isDrawerSettling))
            ? (palette.isDark ? 0.38 : 0.14) * Double(currentProgress)
            : 0
        let edgeShadowOpacity: Double = (palette.isDark ? 0.24 : 0.065) * Double(currentProgress)

        return ZStack(alignment: .leading) {
            stage
                .overlay {
                    if isEnabled && (currentProgress > 0 || isDrawerSettling) {
                        Rectangle()
                            .fill(Color.black)
                            .orbitScopedDrawerOpacity(scrimOpacity, animation: drawerSlideAnimation, value: isOpen)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    // Release Stage hit-testing as soon as `isOpen` flips false (zero 650ms settle stall).
                    if isEnabled && isOpen {
                        Rectangle()
                            .fill(Color.clear)
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                closeDrawer()
                            }
                            .accessibilityLabel(OrbitL10n.tr("Close Sidebar"))
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAction {
                                closeDrawer()
                            }
                    }
                }
                .orbitScopedDrawerOffset(x: stageOffsetX, animation: drawerSlideAnimation, value: isOpen)
                .accessibilityHidden(isEnabled && isOpen)
                .ignoresSafeArea(.keyboard, edges: (isEnabled && isOpen) ? .bottom : [])

            if showCompactDrawer {
                HStack(spacing: 0) {
                    drawer
                    // Zero-cost edge depth feather (avoids offscreen alpha shadow blur over List + Liquid Glass).
                    LinearGradient(
                        colors: [Color.black, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .orbitScopedDrawerOpacity(edgeShadowOpacity, animation: drawerSlideAnimation, value: isOpen)
                    .frame(width: 14)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                .orbitScopedDrawerOffset(
                    x: drawerWidth * (currentProgress - 1),
                    animation: drawerSlideAnimation,
                    value: isOpen
                )
                .opacity(currentProgress > 0 || isOpen || isDrawerSettling ? 1 : 0)
                .allowsHitTesting(isOpen)
                .accessibilityHidden(!isOpen)
                .accessibilityAction(.escape) {
                    if isOpen { closeDrawer() }
                }
                .ignoresSafeArea(.keyboard, edges: isOpen ? [] : .bottom)
            }
        }
        .background {
            DrawerEdgePanBridge(
                isEnabled: isEnabled && !isModalPresented,
                requireSafeEdgeForOpen: requireSafeEdgeForOpen,
                isDrawerOpen: isOpen,
                drawerWidth: drawerWidth,
                onBegan: {
                    isActivelyDragging = true
                    cancelSettling()
                    onDismissKeyboard()
                },
                onChanged: { translation, isClosing in
                    if !isClosing && translation > 0 {
                        isDrawerMounted = true
                    }
                    dragTranslation = translation
                },
                onEnded: finishPan
            )
            .ignoresSafeArea(edges: .horizontal)
            .allowsHitTesting(false)
        }
        .task(id: isEnabled && canWarmMountDrawer) {
            // Warm-mount the compact drawer after initial fleet hydration settles so offscreen
            // List mounting never collides with the 0 -> N host hydration structural transition.
            guard isEnabled, canWarmMountDrawer, !isDrawerMounted else { return }
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isEnabled, canWarmMountDrawer else { return }
            isDrawerMounted = true
        }
        .onAppear {
            if isEnabled {
                isDrawerMounted = isDrawerMounted || isOpen
            } else {
                dragTranslation = 0
                isDrawerSettling = false
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                cancelSettling()
                isDrawerSettling = false
                isActivelyDragging = false
                dragTranslation = 0
                activeSpring = OrbitMotion.drawerSpring
            }
        }
        .onChange(of: drawerWidth) {
            if !isActivelyDragging {
                activeSpring = OrbitMotion.drawerSpring
            }
        }
        .onChange(of: isOpen) { _, open in
            guard isEnabled else {
                cancelSettling()
                isDrawerSettling = false
                dragTranslation = 0
                activeSpring = OrbitMotion.drawerSpring
                return
            }
            if !isActivelyDragging && !isDrawerSettling {
                activeSpring = OrbitMotion.drawerSpring
            }
            if open {
                isDrawerMounted = true
                cancelSettling()
                isDrawerSettling = false
                onDismissKeyboard()
            } else if reduceMotion {
                cancelSettling()
                isDrawerSettling = false
                activeSpring = OrbitMotion.drawerSpring
            } else if !isDrawerSettling {
                isDrawerSettling = true
                armSettlingFallback()
            }
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced && !isOpen {
                cancelSettling()
                isDrawerSettling = false
            }
        }
        .onDisappear { cancelSettling() }
    }

    private func finishPan(translation: CGFloat, velocity: CGFloat, isClosing: Bool, cancelled: Bool) {
        isActivelyDragging = false
        guard isEnabled, drawerWidth > 0 else {
            dragTranslation = 0
            return
        }
        if isClosing {
            let clamped = min(0, max(-drawerWidth, translation))
            let shouldClose = !cancelled && (clamped < -64 || clamped + velocity * 0.18 < -130)
            let startX = drawerWidth + clamped
            let targetX: CGFloat = shouldClose ? 0 : drawerWidth
            let spring = releaseSpring(startX: startX, targetX: targetX, velocity: velocity)
            activeSpring = spring
            runDrawerAnimation(spring: spring, keepVisibleUntilSettled: shouldClose) {
                dragTranslation = 0
                if shouldClose { isOpen = false }
            }
        } else {
            let clamped = max(0, min(drawerWidth, translation))
            let shouldOpen = !cancelled && (clamped > 72 || clamped + velocity * 0.18 > 140)
            let startX = clamped
            let targetX: CGFloat = shouldOpen ? drawerWidth : 0
            let spring = releaseSpring(startX: startX, targetX: targetX, velocity: velocity)
            activeSpring = spring
            runDrawerAnimation(spring: spring, keepVisibleUntilSettled: !shouldOpen && clamped > 0) {
                dragTranslation = 0
                if shouldOpen { isOpen = true }
            }
            if shouldOpen { OrbitHaptics.trigger(.selection) }
        }
    }

    private func closeDrawer() {
        onDismissKeyboard()
        activeSpring = OrbitMotion.drawerSpring
        runDrawerAnimation(spring: OrbitMotion.drawerSpring, keepVisibleUntilSettled: true) {
            dragTranslation = 0
            isOpen = false
        }
    }

    private func releaseSpring(startX: CGFloat, targetX: CGFloat, velocity: CGFloat) -> Animation {
        if #available(iOS 17.0, *) {
            let delta = targetX - startX
            let normalizedVelocity: Double = {
                guard abs(delta) > 1.0, velocity.isFinite else { return 0.0 }
                let raw = Double(velocity / delta)
                return min(12.0, max(-12.0, raw))
            }()
            return .interpolatingSpring(duration: 0.28, bounce: 0.0, initialVelocity: normalizedVelocity)
        }
        return OrbitMotion.drawerSpring
    }

    private func runDrawerAnimation(
        spring: Animation,
        keepVisibleUntilSettled: Bool,
        mutations: () -> Void
    ) {
        if reduceMotion {
            cancelSettling()
            isDrawerSettling = false
            mutations()
            return
        }
        if keepVisibleUntilSettled {
            cancelSettling()
            isDrawerSettling = true
            let generation = settlingGeneration
            if #available(iOS 17.0, *) {
                withAnimation(spring, completionCriteria: .removed) {
                    mutations()
                } completion: {
                    Task { @MainActor in
                        releaseSettling(generation: generation)
                    }
                }
                return
            }
            withAnimation(spring, mutations)
            armSettlingFallback()
        } else {
            let generation = settlingGeneration
            if #available(iOS 17.0, *) {
                withAnimation(spring, completionCriteria: .removed) {
                    mutations()
                } completion: {
                    Task { @MainActor in
                        if !isActivelyDragging && generation == settlingGeneration {
                            activeSpring = OrbitMotion.drawerSpring
                        }
                    }
                }
            } else {
                withAnimation(spring, mutations)
            }
        }
    }

    private func armSettlingFallback() {
        settlingTask?.cancel()
        let generation = settlingGeneration
        settlingTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 340_000_000)
            } catch {
                return
            }
            releaseSettling(generation: generation)
        }
    }

    private func releaseSettling(generation: UInt64) {
        guard !isOpen, dragTranslation == 0, !isActivelyDragging, generation == settlingGeneration else { return }
        settlingTask?.cancel()
        settlingTask = nil
        isDrawerSettling = false
        activeSpring = OrbitMotion.drawerSpring
    }

    private func cancelSettling() {
        settlingTask?.cancel()
        settlingTask = nil
        settlingGeneration &+= 1
    }
}

@MainActor
private final class DrawerArbitratedPanGestureRecognizer: UIPanGestureRecognizer {
    var shouldFailOnEarlyMove: (@MainActor (CGPoint, CGPoint) -> Bool)?
    private var startPointInView: CGPoint?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first {
            startPointInView = touch.location(in: view)
        }
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible, let start = startPointInView, let touch = touches.first {
            let current = touch.location(in: view)
            if shouldFailOnEarlyMove?(start, current) == true {
                state = .failed
                return
            }
        }
        super.touchesMoved(touches, with: event)
    }

    override func reset() {
        startPointInView = nil
        super.reset()
    }
}

// Install the unified open/close drawer recognizer on the window via a non-interactive probe.
// No transparent view covers Stage; Parity-2 horizontal UIScrollView arbitration protects tables/code/diffs/strips.
private struct DrawerEdgePanBridge: UIViewRepresentable {
    let isEnabled: Bool
    let requireSafeEdgeForOpen: Bool
    let isDrawerOpen: Bool
    let drawerWidth: CGFloat
    let onBegan: () -> Void
    let onChanged: (CGFloat, Bool) -> Void
    let onEnded: (CGFloat, CGFloat, Bool, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WindowProbe {
        let view = WindowProbe()
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        coordinator.probe = view
        view.onWindowChange = { [weak coordinator] window in
            coordinator?.attach(to: window)
        }
        return view
    }

    func updateUIView(_ view: WindowProbe, context: Context) {
        let coordinator = context.coordinator
        coordinator.isUpdatingUIView = true
        defer { coordinator.isUpdatingUIView = false }
        coordinator.requireSafeEdgeForOpen = requireSafeEdgeForOpen
        coordinator.isDrawerOpen = isDrawerOpen
        coordinator.drawerWidth = drawerWidth
        coordinator.onBegan = onBegan
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        if coordinator.pan.isEnabled != isEnabled {
            coordinator.pan.isEnabled = isEnabled
        }
    }

    static func dismantleUIView(_ view: WindowProbe, coordinator: Coordinator) {
        coordinator.attach(to: nil)
        view.onWindowChange = nil
    }

    final class WindowProbe: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private struct WeakScrollView {
            weak var view: UIScrollView?
        }

        private static let safeEdgeWidth: Double = 32.0
        private static let earlyMoveDeadzone: Double = 4.0
        private static let verticalCancelRatio: Double = 1.0

        weak var probe: WindowProbe?
        weak var activeHostRootView: UIView?
        var isUpdatingUIView = false
        var requireSafeEdgeForOpen = false
        var isDrawerOpen = false
        var drawerWidth: CGFloat = OrbitSpacing.drawerWidth
        var onBegan: (() -> Void)?
        var onChanged: ((CGFloat, Bool) -> Void)?
        var onEnded: ((CGFloat, CGFloat, Bool, Bool) -> Void)?

        private var panLock: OrbitDrawerPanLock = .undecided
        private var isClosingGesture = false
        private var isTouchTracked = false
        private var isTouchInSafeEdge = false
        private var isTouchRTL = false
        private var trackedHorizontalScrollers: [WeakScrollView] = []
        private var initialMaxScrollerOffset: Double = 0.0
        private var didEmitBegan = false

        lazy var pan: DrawerArbitratedPanGestureRecognizer = {
            let pan = DrawerArbitratedPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.delegate = self
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.shouldFailOnEarlyMove = { [weak self] start, current in
                self?.evaluateEarlyFailure(start: start, current: current) ?? false
            }
            return pan
        }()

        func attach(to window: UIWindow?) {
            guard pan.view !== window else { return }
            resetTracking()
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }

        private func resetTracking() {
            panLock = .undecided
            isTouchTracked = false
            isTouchInSafeEdge = false
            isClosingGesture = false
            trackedHorizontalScrollers.removeAll(keepingCapacity: true)
            initialMaxScrollerOffset = 0.0
            activeHostRootView = nil
            didEmitBegan = false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            // Never reset active single-finger tracking when a stray second finger/palm touches the window;
            // otherwise `didEmitBegan` is cleared mid-drag and the drawer remains frozen halfway open.
            if gestureRecognizer.state == .began
                || gestureRecognizer.state == .changed
                || (isTouchTracked && didEmitBegan) {
                return false
            }
            resetTracking()
            guard let probe,
                  let window = probe.window,
                  window.windowLevel == .normal,
                  !Self.hasPresentedModal(in: window),
                  let hostRoot = Self.nearestHostingRootView(for: probe),
                  let touchView = touch.view,
                  touchView.isDescendant(of: hostRoot) else {
                return false
            }

            let windowPoint = touch.location(in: window)
            let probePoint = touch.location(in: probe)
            guard probePoint.y >= 0, probePoint.y <= probe.bounds.height else {
                return false
            }

            let isRTL = probe.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let inSafeEdge = OrbitDrawerGestureArbitration.isWithinSafeEdge(
                locationX: Double(windowPoint.x),
                containerWidth: Double(window.bounds.width),
                safeAreaLeading: Double(window.safeAreaInsets.left),
                safeAreaTrailing: Double(window.safeAreaInsets.right),
                edgeWidth: Self.safeEdgeWidth,
                isRTL: isRTL
            )
            let closing = isDrawerOpen

            if !closing {
                if requireSafeEdgeForOpen {
                    guard inSafeEdge else {
                        return false
                    }
                } else {
                    guard inSafeEdge || probe.bounds.contains(probePoint) else {
                        return false
                    }
                }
            } else {
                guard probe.bounds.contains(probePoint) else {
                    return false
                }
            }

            if OrbitDrawerGestureExclusionRegistry.shared.contains(windowPoint: windowPoint, in: window) {
                return false
            }

            if Self.isInsideExcludedControl(touchView, upTo: hostRoot, isInSafeEdge: inSafeEdge && !closing) {
                return false
            }

            let horizontalScrollers = Self.collectAncestorHorizontalScrollers(from: touchView, upTo: hostRoot)
            let initialOffset = Self.maxCompetingOffset(
                for: horizontalScrollers,
                isClosing: closing,
                isRTL: isRTL
            )

            // Snapshot initial offset on touch-down: if scrolled past epsilon (> 0.5pt),
            // lock the entire gesture to horizontal scroll so mid-stroke reversals never pull the drawer.
            if !horizontalScrollers.isEmpty && initialOffset > OrbitDrawerGestureArbitration.leftEdgeEpsilon {
                panLock = .lockToHorizontalScroll
                return false
            }

            activeHostRootView = hostRoot
            isClosingGesture = closing
            isTouchTracked = true
            isTouchInSafeEdge = inSafeEdge
            isTouchRTL = isRTL
            trackedHorizontalScrollers = horizontalScrollers.map(WeakScrollView.init)
            initialMaxScrollerOffset = initialOffset
            panLock = .undecided
            return true
        }

        private func evaluateEarlyFailure(start: CGPoint, current: CGPoint) -> Bool {
            guard isTouchTracked else { return true }
            if panLock == .lockToHorizontalScroll { return true }
            let dx = Double(current.x - start.x)
            let dy = Double(current.y - start.y)
            let distance = hypot(dx, dy)
            guard distance >= Self.earlyMoveDeadzone else { return false }

            let liveScrollers = trackedHorizontalScrollers.compactMap(\.view)
            let hasHorizontal = !liveScrollers.isEmpty
            let effectiveOffset = max(
                initialMaxScrollerOffset,
                Self.maxCompetingOffset(for: liveScrollers, isClosing: isClosingGesture, isRTL: isTouchRTL)
            )
            let forwardDx = isTouchRTL ? -dx : dx

            if isClosingGesture {
                let decision = OrbitDrawerGestureArbitration.evaluateCloseStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerTrailingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )
                if decision == .lockToHorizontalScroll || forwardDx > Self.earlyMoveDeadzone {
                    panLock = .lockToHorizontalScroll
                    return true
                }
            } else {
                let decision = OrbitDrawerGestureArbitration.evaluateOpenStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerLeadingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )
                if decision == .lockToHorizontalScroll || forwardDx < -Self.earlyMoveDeadzone {
                    panLock = .lockToHorizontalScroll
                    return true
                }
            }

            if distance >= 8.0 && abs(dy) > abs(dx) * Self.verticalCancelRatio {
                return true
            }
            return false
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isTouchTracked, panLock != .lockToHorizontalScroll else { return false }
            let translation = pan.translation(in: pan.view)
            let velocity = pan.velocity(in: pan.view)
            let useTranslation = hypot(Double(translation.x), Double(translation.y)) >= 0.5
            let dx = Double(useTranslation ? translation.x : velocity.x)
            let dy = Double(useTranslation ? translation.y : velocity.y)

            let liveScrollers = trackedHorizontalScrollers.compactMap(\.view)
            let hasHorizontal = !liveScrollers.isEmpty
            let effectiveOffset = max(
                initialMaxScrollerOffset,
                Self.maxCompetingOffset(for: liveScrollers, isClosing: isClosingGesture, isRTL: isTouchRTL)
            )

            let decision: OrbitDrawerPanLock = isClosingGesture
                ? OrbitDrawerGestureArbitration.evaluateCloseStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerTrailingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )
                : OrbitDrawerGestureArbitration.evaluateOpenStart(
                    hasHorizontalScroller: hasHorizontal,
                    scrollerLeadingOffset: effectiveOffset,
                    dx: dx,
                    dy: dy,
                    isRTL: isTouchRTL
                )

            panLock = decision
            return decision == .allowDrawer
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            false
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            // Yield to FleetDrawerView's native List row trailing/leading `.swipeActions` when open.
            isClosingGesture && Self.isSwipeActionRecognizer(otherGestureRecognizer)
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard isTouchTracked,
                  panLock != .lockToHorizontalScroll,
                  let hostRoot = activeHostRootView,
                  !Self.isSwipeActionRecognizer(otherGestureRecognizer),
                  let scrollView = otherGestureRecognizer.view as? UIScrollView,
                  otherGestureRecognizer === scrollView.panGestureRecognizer,
                  scrollView.isDescendant(of: hostRoot) else {
                return false
            }
            return true
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            let rawDx = pan.translation(in: pan.view).x
            let rawVx = pan.velocity(in: pan.view).x
            let forwardDx = isTouchRTL ? -rawDx : rawDx
            let forwardVx = isTouchRTL ? -rawVx : rawVx
            let closing = isClosingGesture
            let clampedTranslation = closing
                ? min(0, max(-drawerWidth, forwardDx))
                : max(0, min(drawerWidth, forwardDx))

            switch pan.state {
            case .began:
                guard panLock == .allowDrawer else { return }
                didEmitBegan = true
                onBegan?()
                onChanged?(clampedTranslation, closing)
            case .changed:
                guard panLock == .allowDrawer, didEmitBegan else { return }
                onChanged?(clampedTranslation, closing)
            case .ended:
                let shouldDeliver = didEmitBegan && panLock == .allowDrawer
                resetTracking()
                guard shouldDeliver else { return }
                deliverEnded(translation: clampedTranslation, velocity: forwardVx, isClosing: closing, cancelled: false)
            case .cancelled, .failed:
                let shouldDeliver = didEmitBegan
                resetTracking()
                guard shouldDeliver else { return }
                deliverEnded(translation: clampedTranslation, velocity: 0, isClosing: closing, cancelled: true)
            default:
                break
            }
        }

        private func deliverEnded(translation: CGFloat, velocity: CGFloat, isClosing: Bool, cancelled: Bool) {
            if isUpdatingUIView {
                DispatchQueue.main.async { [weak self] in
                    self?.onEnded?(translation, velocity, isClosing, cancelled)
                }
            } else {
                onEnded?(translation, velocity, isClosing, cancelled)
            }
        }

        private static func hasPresentedModal(in window: UIWindow) -> Bool {
            guard let root = window.rootViewController else { return false }
            var current: UIViewController? = root
            while let vc = current {
                if let presented = vc.presentedViewController, !presented.isBeingDismissed {
                    return true
                }
                current = vc.presentedViewController
            }
            return false
        }

        private static func nearestHostingRootView(for view: UIView) -> UIView? {
            var responder: UIResponder? = view
            while let current = responder {
                if let vc = current as? UIViewController {
                    return vc.view
                }
                responder = current.next
            }
            return view.window
        }

        private static func isSwipeActionRecognizer(_ recognizer: UIGestureRecognizer) -> Bool {
            let className = NSStringFromClass(type(of: recognizer))
            return className.contains("SwipeAction") || className.contains("SwipeDismiss")
        }

        private static func isInsideExcludedControl(
            _ touchView: UIView,
            upTo rootView: UIView,
            isInSafeEdge: Bool
        ) -> Bool {
            var current: UIView? = touchView
            while let view = current {
                if view is UISlider
                    || view is UISwitch
                    || view is UIStepper
                    || view is UISegmentedControl
                    || view is UIDatePicker {
                    return true
                }
                if let textView = view as? UITextView {
                    if textView.selectedRange.length > 0 {
                        return true
                    }
                    if textView.isFirstResponder && !isInSafeEdge {
                        return true
                    }
                }
                if let textField = view as? UITextField, textField.isFirstResponder && !isInSafeEdge {
                    return true
                }
                if let scrollView = view as? UIScrollView {
                    if scrollView.isDecelerating || scrollView.isDragging {
                        return true
                    }
                    if scrollView.zoomScale > scrollView.minimumZoomScale + 0.01 {
                        return true
                    }
                }
                let className = NSStringFromClass(type(of: view))
                if className.contains("SelectionGrabber")
                    || className.contains("SelectionRange")
                    || className.contains("TextLoupe")
                    || className.contains("ScrollIndicator")
                    || className.contains("UIContextMenu")
                    || className.contains("UIPopover")
                    || className.contains("UIAlertController")
                    || className.contains("UISwipeActionPull") {
                    return true
                }
                if view === rootView { break }
                current = view.superview
            }
            return false
        }

        private static func isHorizontallyScrollable(_ scrollView: UIScrollView) -> Bool {
            guard scrollView.isScrollEnabled, !scrollView.isHidden, scrollView.alpha > 0.01 else {
                return false
            }
            let scrollableRange = (scrollView.contentSize.width
                + scrollView.adjustedContentInset.left
                + scrollView.adjustedContentInset.right) - scrollView.bounds.width
            return scrollableRange > 1.0
        }

        private static func collectAncestorHorizontalScrollers(
            from touchView: UIView,
            upTo rootView: UIView
        ) -> [UIScrollView] {
            var results: [UIScrollView] = []
            var current: UIView? = touchView
            while let view = current {
                if let scrollView = view as? UIScrollView, isHorizontallyScrollable(scrollView) {
                    results.append(scrollView)
                }
                if view === rootView { break }
                current = view.superview
            }
            return results
        }

        private static func maxCompetingOffset(
            for scrollViews: [UIScrollView],
            isClosing: Bool,
            isRTL: Bool
        ) -> Double {
            var maximum = 0.0
            for scrollView in scrollViews {
                let minX = -scrollView.adjustedContentInset.left
                let maxX = max(
                    minX,
                    scrollView.contentSize.width - scrollView.bounds.width + scrollView.adjustedContentInset.right
                )
                let x = scrollView.contentOffset.x
                let leadingOffset = isRTL ? max(0.0, Double(maxX - x)) : max(0.0, Double(x - minX))
                let trailingOffset = isRTL ? max(0.0, Double(x - minX)) : max(0.0, Double(maxX - x))
                let relevant = isClosing ? trailingOffset : leadingOffset
                if relevant > maximum {
                    maximum = relevant
                }
            }
            return maximum
        }
    }
}
