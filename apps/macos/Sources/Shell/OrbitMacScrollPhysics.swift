import AppKit
import OrbitAppleDesign
import QuartzCore
import SwiftUI
import WebKit

// MARK: - Shared Split-Transition & Live-Resize Performance Gate

/// Lightweight main-actor coordinator letting TextKit (`OrbitInlineLinkTextView`),
/// `OrbitMacTurnFrameReporter`, and `OrbitMacScrollViewObserver` distinguish programmatic
/// split-pane animations and manual divider drags from steady-state layout.
/// Intentionally NOT `@Observable` so toggling it never invalidates any SwiftUI view body.
@MainActor
final class OrbitMacResizePerformanceState {
    static let shared = OrbitMacResizePerformanceState()

    private var activeSplitTransitionTokens: Set<UInt64> = []
    private var nextToken: UInt64 = 0
    var isDraggingSplitDivider: Bool = false

    var isAnimatingSplitTransition: Bool {
        !activeSplitTransitionTokens.isEmpty
    }

    func beginSplitTransition() -> UInt64 {
        nextToken &+= 1
        let token = nextToken
        activeSplitTransitionTokens.insert(token)
        return token
    }

    func endSplitTransition(token: UInt64) {
        activeSplitTransitionTokens.remove(token)
    }

    /// True ONLY during continuous manual mouse dragging (window edge live-resize or split
    /// divider dragging) where coarser `8pt` TextKit width bucketing reduces per-pixel reflow cost.
    /// Intentionally FALSE during programmatic split transitions (which lock Stage width once at
    /// Frame 0) so text always measures at exact `1pt` precision and never re-wraps on settle!
    func isCoarseTextMeasurementActive(for window: NSWindow?) -> Bool {
        isDraggingSplitDivider || (window?.inLiveResize == true)
    }

    /// True during programmatic split transitions, manual divider drags, OR window live-resize
    /// (used to preserve bottom scroll pinning and avoid polluting persistent turn height caches).
    func isSplitOrLiveResizeActive(for window: NSWindow?) -> Bool {
        isAnimatingSplitTransition || isDraggingSplitDivider || (window?.inLiveResize == true)
    }
}

// MARK: - Pure Scroll Physics Decision Model (Unit-Testable)

enum OrbitMacScrollPhysicsDecision {
    /// Target AppKit `lineScroll` matching WebKit / Tauri's crisp 40px wheel step
    /// (replaces AppKit / `SwiftUI.HostingScrollView`'s sluggish 10pt default).
    static let targetLineScroll: CGFloat = 40.0
    static let targetPageScroll: CGFloat = 40.0
    static let defaultThresholdToCalibrate: CGFloat = 24.0
    /// Tauri (`WKWebView`) on macOS uses exact 1.0× native AppKit trackpad `scrollingDeltaY`
    /// without artificial velocity multipliers (only discrete wheel steps differ: `40pt` vs `10pt`).
    /// Keep extra trackpad gain at `0.0` so macOS Stage trackpad travel, velocity curve, and
    /// momentum decay match Tauri 1:1 now that 120Hz scrolling and nested-scroll pass-through are smooth.
    static let trackpadBaseExtraGain: CGFloat = 0.0
    static let trackpadVelocityExtraGain: CGFloat = 0.0
    static let trackpadVelocityRampDelta: CGFloat = 14.0

    static func calibratedLineScroll(current: CGFloat) -> CGFloat {
        if current <= 0 || current <= defaultThresholdToCalibrate {
            return targetLineScroll
        }
        return current
    }

    /// Computes the clamped extra `contentView.bounds.origin.y` adjustment to layer on top of
    /// AppKit's native 1.0x trackpad handling without interfering with momentum or rubber-banding.
    /// Returns `nil` when overscrolled, nearly zero, or already pinned at the edge in that direction.
    static func extraTrackpadScrollOriginStepY(
        scrollingDeltaY: CGFloat,
        isFlipped: Bool,
        currentOriginY: CGFloat,
        minOriginY: CGFloat,
        maxOriginY: CGFloat
    ) -> CGFloat? {
        let absDelta = abs(scrollingDeltaY)
        guard absDelta > 0.01 else { return nil }
        guard maxOriginY - minOriginY > 1.0 else { return nil }
        // Never fight native AppKit elastic rubber-banding when already outside content bounds.
        guard currentOriginY >= minOriginY - 0.1 && currentOriginY <= maxOriginY + 0.1 else {
            return nil
        }
        let velocityFactor = min(1.0, absDelta / trackpadVelocityRampDelta)
        let extraGain = trackpadBaseExtraGain + trackpadVelocityExtraGain * velocityFactor
        let extraDelta = scrollingDeltaY * extraGain
        let rawStep = isFlipped ? -extraDelta : extraDelta
        let targetY = min(maxOriginY, max(minOriginY, currentOriginY + rawStep))
        let clampedStep = targetY - currentOriginY
        guard abs(clampedStep) >= 0.05 else { return nil }
        return clampedStep
    }

    /// Returns true when a scroll-wheel event targeting a nested horizontal-only scroll view
    /// should bypass its inner `HostingScrollView` axis-lock (`orthogonalAccumulator`) and
    /// forward directly to the enclosing vertical `NSScrollView`.
    static func shouldForwardNestedHorizontalScrollToOuterVertical(
        deltaX: CGFloat,
        deltaY: CGFloat,
        innerDocumentWidth: CGFloat,
        innerViewportWidth: CGFloat,
        hasModifierKeys: Bool
    ) -> Bool {
        guard !hasModifierKeys else { return false }
        let absY = abs(deltaY)
        let absX = abs(deltaX)
        guard absY > 0.001 else { return false }

        let canScrollHorizontally = innerDocumentWidth > innerViewportWidth + 1.0
        if !canScrollHorizontally {
            // Non-overflowing horizontal strip (e.g. short code block/table/chip bar):
            // always forward vertical movement straight to the outer vertical scroller.
            return true
        }
        // Overflowing horizontal container: forward when gesture is predominantly vertical
        // so diagonal human trackpad swipes never stall against horizontal rubber-banding.
        return absY > absX * 1.15
    }
}

// MARK: - App-Wide Scroll Physics Calibration & Nested-Scroll Pass-Through Controller

/// Calibrates every `NSScrollView` (both `SwiftUI.HostingScrollView` and raw AppKit `NSScrollView`)
/// to match Tauri / WebKit scroll travel (`40pt` line scroll instead of AppKit's `10pt`), eliminates
/// nested horizontal `ScrollView` vertical-momentum stalls using 100% public AppKit APIs (zero
/// swizzling / zero private APIs), and exposes a unified `isActivelyScrolling` gate covering both
/// trackpad live scrolls and discrete mouse wheels so hover animations and tooltips stay silent at 120Hz.
@MainActor
final class OrbitMacScrollPhysicsController {
    static let shared = OrbitMacScrollPhysicsController()

    private struct CachedScrollGestureTarget {
        weak var window: NSWindow?
        var locationInWindow: NSPoint
        var mediaTime: CFTimeInterval
        var isWebView: Bool
        weak var innerScrollView: NSScrollView?
        weak var outerVerticalScrollView: NSScrollView?
    }

    private let notificationObservers = OrbitNotificationObserverHolder()
    private let wheelMonitor = OrbitEventMonitorHolder()
    private let activeLiveScrollViews = NSHashTable<NSScrollView>.weakObjects()
    private let boostedTrackpadScrollViews = NSHashTable<NSScrollView>.weakObjects()
    /// Zero-allocation monotonic media timestamp of the most recent scroll-wheel event.
    /// Replaces per-event `DispatchWorkItem` + `asyncAfter` churn at 120Hz.
    private var lastWheelEventMediaTime: CFTimeInterval = 0
    private var cachedGestureTarget: CachedScrollGestureTarget?
    /// True strictly during the pre-step `clipView.setBoundsOrigin` inside `applyTrackpadBoostIfEligible`
    /// so `OrbitStageScrollObserver` skips the redundant first `boundsDidChangeNotification` and lets
    /// AppKit's immediately-following `scrollWheel(with:)` deliver a single consolidated 120Hz update.
    private(set) var isApplyingTrackpadBoost: Bool = false
    private var isStarted: Bool = false

    private static let wheelCooldownSeconds: CFTimeInterval = 0.11

    private init() {}

    /// Registers a primary vertical stream `NSScrollView` (Main Stage + Subagent/Peer views)
    /// for smooth, native rubber-band-preserving trackpad travel calibration matching Tauri/WKWebView.
    func registerBoostedScrollView(_ scrollView: NSScrollView) {
        boostedTrackpadScrollViews.add(scrollView)
    }

    func unregisterBoostedScrollView(_ scrollView: NSScrollView) {
        boostedTrackpadScrollViews.remove(scrollView)
    }

    /// True while any `NSScrollView` is in a live trackpad scroll or within 110ms of a wheel event.
    var isActivelyScrolling: Bool {
        if activeLiveScrollViews.count > 0 {
            return true
        }
        guard lastWheelEventMediaTime > 0 else { return false }
        return (CACurrentMediaTime() - lastWheelEventMediaTime) < Self.wheelCooldownSeconds
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        notificationObservers.observe(
            name: NSScrollView.willStartLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeLiveScrollViews.add(sv)
                Self.calibrateScrollView(sv)
            }
        }

        notificationObservers.observe(
            name: NSScrollView.didEndLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                self?.activeLiveScrollViews.remove(sv)
                self?.cachedGestureTarget = nil
            }
        }

        wheelMonitor.installLocal(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                return self.handleLocalScrollWheel(event)
            }
        }
    }

    func stop() {
        isStarted = false
        notificationObservers.invalidate()
        wheelMonitor.invalidate()
        lastWheelEventMediaTime = 0
        cachedGestureTarget = nil
        isApplyingTrackpadBoost = false
        activeLiveScrollViews.removeAllObjects()
        boostedTrackpadScrollViews.removeAllObjects()
    }

    static func calibrateScrollView(_ scrollView: NSScrollView) {
        let nextVLine = OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: scrollView.verticalLineScroll)
        if abs(scrollView.verticalLineScroll - nextVLine) > 0.5 {
            scrollView.verticalLineScroll = nextVLine
        }
        let nextHLine = OrbitMacScrollPhysicsDecision.calibratedLineScroll(current: scrollView.horizontalLineScroll)
        if abs(scrollView.horizontalLineScroll - nextHLine) > 0.5 {
            scrollView.horizontalLineScroll = nextHLine
        }
        if scrollView.verticalPageScroll < OrbitMacScrollPhysicsDecision.targetPageScroll {
            scrollView.verticalPageScroll = OrbitMacScrollPhysicsDecision.targetPageScroll
        }
        if scrollView.horizontalPageScroll < OrbitMacScrollPhysicsDecision.targetPageScroll {
            scrollView.horizontalPageScroll = OrbitMacScrollPhysicsDecision.targetPageScroll
        }

        // Prevent non-overflowing nested horizontal scroll views from rubber-banding horizontally
        // and locking the gesture axis during vertical swipes.
        if scrollView.hasHorizontalScroller && !scrollView.hasVerticalScroller,
           enclosingVerticalScrollView(above: scrollView) != nil {
            let docWidth = scrollView.documentView?.frame.width ?? 0
            let clipWidth = scrollView.contentView.bounds.width
            if docWidth <= clipWidth + 1.0 && scrollView.horizontalScrollElasticity != .none {
                scrollView.horizontalScrollElasticity = .none
            } else if docWidth > clipWidth + 1.0 && scrollView.horizontalScrollElasticity == .none {
                scrollView.horizontalScrollElasticity = .automatic
            }
        }
    }

    private func markWheelActive() {
        lastWheelEventMediaTime = CACurrentMediaTime()
    }

    private func resolveScrollTarget(
        for event: NSEvent,
        in window: NSWindow,
        contentView: NSView
    ) -> (isWebView: Bool, innerSV: NSScrollView?, outerVertical: NSScrollView?, fromCache: Bool) {
        let phase = event.phase
        let momentumPhase = event.momentumPhase
        let isContinuation = phase == .changed || momentumPhase == .began || momentumPhase == .changed
        let isDiscreteWheel = !event.hasPreciseScrollingDeltas && phase.isEmpty && momentumPhase.isEmpty
        let isTerminalEnd = phase == .cancelled || momentumPhase == .ended || momentumPhase == .cancelled
        let loc = event.locationInWindow
        let now = CACurrentMediaTime()

        if let cached = cachedGestureTarget,
           cached.window === window {
            let canReuseTrackpad = isContinuation
                && hypot(loc.x - cached.locationInWindow.x, loc.y - cached.locationInWindow.y) <= 14.0
            let canReuseDiscreteWheel = isDiscreteWheel
                && (now - cached.mediaTime) < 0.16
                && hypot(loc.x - cached.locationInWindow.x, loc.y - cached.locationInWindow.y) <= 8.0
            if canReuseTrackpad || canReuseDiscreteWheel {
                cachedGestureTarget?.mediaTime = now
                if cached.isWebView {
                    return (true, nil, nil, true)
                }
                if let inner = cached.innerScrollView, inner.window === window {
                    let outer = (cached.outerVerticalScrollView?.window === window) ? cached.outerVerticalScrollView : nil
                    return (false, inner, outer, true)
                }
            }
        }

        let pointInContent = contentView.convert(loc, from: nil)
        guard let hitView = contentView.hitTest(pointInContent) else {
            cachedGestureTarget = nil
            return (false, nil, nil, false)
        }

        if Self.isInsideWebView(hitView) {
            cachedGestureTarget = isTerminalEnd ? nil : CachedScrollGestureTarget(
                window: window,
                locationInWindow: loc,
                mediaTime: now,
                isWebView: true,
                innerScrollView: nil,
                outerVerticalScrollView: nil
            )
            return (true, nil, nil, false)
        }

        let innerSV = Self.nearestScrollView(from: hitView)
        let outerVertical = innerSV.flatMap { Self.enclosingVerticalScrollView(above: $0) }
        cachedGestureTarget = (isTerminalEnd || innerSV == nil) ? nil : CachedScrollGestureTarget(
            window: window,
            locationInWindow: loc,
            mediaTime: now,
            isWebView: false,
            innerScrollView: innerSV,
            outerVerticalScrollView: outerVertical
        )
        return (false, innerSV, outerVertical, false)
    }

    private func handleLocalScrollWheel(_ event: NSEvent) -> NSEvent? {
        markWheelActive()

        guard let window = event.window,
              !(window is OrbitMacDiagramLightboxWindow),
              let contentView = window.contentView else {
            return event
        }

        let resolved = resolveScrollTarget(for: event, in: window, contentView: contentView)

        // Never interfere with native WebKit views (Browser / Artifacts / Diagrams) which run
        // their own compositor scrolling tree.
        if resolved.isWebView {
            return event
        }

        guard let innerSV = resolved.innerSV else {
            return event
        }

        let outerVertical = resolved.outerVertical
        if !resolved.fromCache {
            Self.calibrateScrollView(innerSV)
            if let outerVertical {
                Self.calibrateScrollView(outerVertical)
            }
        }

        // Forward vertical scroll events directly past nested horizontal-only scroll views
        // (code blocks, tables, math blocks, diagram previews, horizontal pill strips) to the
        // enclosing vertical scroll view so trackpad momentum and wheel clicks stay 1:1 responsive.
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if innerSV.hasHorizontalScroller && !innerSV.hasVerticalScroller,
           let outerVertical {
            let docWidth = innerSV.documentView?.frame.width ?? 0
            let clipWidth = innerSV.contentView.bounds.width
            if OrbitMacScrollPhysicsDecision.shouldForwardNestedHorizontalScrollToOuterVertical(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                innerDocumentWidth: docWidth,
                innerViewportWidth: clipWidth,
                hasModifierKeys: !mods.isEmpty
            ) {
                applyTrackpadBoostIfEligible(to: outerVertical, event: event, hasModifiers: !mods.isEmpty)
                outerVertical.scrollWheel(with: event)
                return nil
            }
        }

        // Apply calibrated trackpad travel gain ONLY to registered primary Stage streams (never
        // editors, popovers, WebKit views, or inner scrollable disclosures).
        applyTrackpadBoostIfEligible(to: innerSV, event: event, hasModifiers: !mods.isEmpty)

        // During continuous vertical trackpad/momentum frames on ANY top-level vertical NSScrollView
        // (Stage, Sidebar, Diff Review, File Viewer, Overview, Settings, Popovers, Command Palette),
        // dispatch directly to the locked `NSScrollView` so AppKit neither re-runs full-tree
        // `NSWindow.hitTest` at 120Hz nor lets passing horizontal code blocks / tables hijack momentum.
        if resolved.fromCache,
           mods.isEmpty,
           outerVertical == nil,
           innerSV.hasVerticalScroller,
           !innerSV.hasHorizontalScroller,
           (event.phase == .changed || event.momentumPhase == .changed),
           abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) * 1.15 {
            innerSV.scrollWheel(with: event)
            return nil
        }

        return event
    }

    private func applyTrackpadBoostIfEligible(
        to scrollView: NSScrollView,
        event: NSEvent,
        hasModifiers: Bool
    ) {
        guard OrbitMacScrollPhysicsDecision.trackpadBaseExtraGain > 0
                || OrbitMacScrollPhysicsDecision.trackpadVelocityExtraGain > 0 else {
            return
        }
        guard !hasModifiers,
              event.hasPreciseScrollingDeltas,
              boostedTrackpadScrollViews.contains(scrollView),
              abs(event.scrollingDeltaY) > 0.01,
              abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) * 1.1,
              let docView = scrollView.documentView else {
            return
        }
        let clipView = scrollView.contentView
        let insets = clipView.contentInsets
        let docHeight = docView.frame.height
        let visibleHeight = clipView.bounds.height
        let minOriginY: CGFloat = docView.isFlipped ? -insets.top : -insets.bottom
        let maxOriginY: CGFloat = docView.isFlipped
            ? max(minOriginY, docHeight + insets.bottom - visibleHeight)
            : max(minOriginY, docHeight + insets.top - visibleHeight)
        let currentOriginY = clipView.bounds.origin.y
        guard let stepY = OrbitMacScrollPhysicsDecision.extraTrackpadScrollOriginStepY(
            scrollingDeltaY: event.scrollingDeltaY,
            isFlipped: docView.isFlipped,
            currentOriginY: currentOriginY,
            minOriginY: minOriginY,
            maxOriginY: maxOriginY
        ) else {
            return
        }
        let targetY = currentOriginY + stepY
        // When interior to scrollable bounds, suppress the pre-step observer notification & skip
        // duplicate `reflectScrolledClipView` because AppKit's immediately-following `scrollWheel`
        // moves the clip view further and delivers a single consolidated notification + scroller update.
        let hitBoundary = (targetY <= minOriginY + 0.5) || (targetY >= maxOriginY - 0.5)
        if hitBoundary {
            clipView.setBoundsOrigin(NSPoint(x: clipView.bounds.origin.x, y: targetY))
            scrollView.reflectScrolledClipView(clipView)
        } else {
            isApplyingTrackpadBoost = true
            clipView.setBoundsOrigin(NSPoint(x: clipView.bounds.origin.x, y: targetY))
            isApplyingTrackpadBoost = false
        }
    }

    private static func isInsideWebView(_ view: NSView) -> Bool {
        var cursor: NSView? = view
        while let current = cursor {
            if current is WKWebView {
                return true
            }
            cursor = current.superview
        }
        return false
    }

    private static func nearestScrollView(from view: NSView) -> NSScrollView? {
        var cursor: NSView? = view
        while let current = cursor {
            if let sv = current as? NSScrollView {
                return sv
            }
            cursor = current.superview
        }
        return nil
    }

    private static func enclosingVerticalScrollView(above scrollView: NSScrollView) -> NSScrollView? {
        var cursor: NSView? = scrollView.superview
        while let current = cursor {
            if let sv = current as? NSScrollView, sv.hasVerticalScroller {
                return sv
            }
            cursor = current.superview
        }
        return nil
    }
}

// MARK: - Zero-CPU GPU-Composited CoreAnimation Spinner & Pulse Views (Replaces SwiftUI `.repeatForever`)

/// True GPU-composited monochrome arc spinner running 100% on `CARenderServer` via
/// `CABasicAnimation("transform.rotation.z")` with **0% main-thread CPU** and **zero
/// `NSHostingView.layout()` / `ViewGraph` wakeups** (unlike SwiftUI `.repeatForever`).
struct OrbitMacGpuSpinnerView: NSViewRepresentable {
    let size: CGFloat
    let color: NSColor
    let lineWidth: CGFloat
    let isAnimating: Bool

    init(
        size: CGFloat = 12,
        color: NSColor,
        lineWidth: CGFloat = 1.5,
        isAnimating: Bool = true
    ) {
        self.size = size
        self.color = color
        self.lineWidth = lineWidth
        self.isAnimating = isAnimating
    }

    func makeNSView(context: Context) -> SpinnerLayerView {
        let view = SpinnerLayerView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.configure(size: size, color: color, lineWidth: lineWidth, isAnimating: isAnimating)
        return view
    }

    func updateNSView(_ nsView: SpinnerLayerView, context: Context) {
        nsView.configure(size: size, color: color, lineWidth: lineWidth, isAnimating: isAnimating)
    }

    final class SpinnerLayerView: NSView {
        private static let animationKey = "orbit.gpu.spinner.rotation"
        private let trackLayer = CAShapeLayer()
        private let spinnerContainerLayer = CALayer()
        private let gradientLayer = CAGradientLayer()
        private let maskRingLayer = CAShapeLayer()
        private let headDotLayer = CAShapeLayer()
        private var currentSize: CGFloat = 0
        private var currentLineWidth: CGFloat = 1.5
        private var currentColor: NSColor = .secondaryLabelColor
        private var desiredAnimating: Bool = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false

            trackLayer.fillColor = NSColor.clear.cgColor
            layer?.addSublayer(trackLayer)

            spinnerContainerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            gradientLayer.type = .conic
            gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.5)
            gradientLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
            gradientLayer.locations = [0.0, 0.22, 0.58, 0.88, 1.0]
            maskRingLayer.fillColor = NSColor.clear.cgColor
            gradientLayer.mask = maskRingLayer
            spinnerContainerLayer.addSublayer(gradientLayer)
            spinnerContainerLayer.addSublayer(headDotLayer)
            layer?.addSublayer(spinnerContainerLayer)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            NSSize(width: currentSize, height: currentSize)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            syncGeometryAndColors()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncAnimationState()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            syncGeometryAndColors()
        }

        func configure(size: CGFloat, color: NSColor, lineWidth: CGFloat, isAnimating: Bool) {
            let geometryChanged = abs(currentSize - size) > 0.1 || abs(currentLineWidth - lineWidth) > 0.05
            currentSize = size
            currentLineWidth = lineWidth
            currentColor = color
            desiredAnimating = isAnimating
            if geometryChanged {
                invalidateIntrinsicContentSize()
            }
            syncGeometryAndColors()
            syncAnimationState()
        }

        private func syncGeometryAndColors() {
            let side = max(4, currentSize)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let inset = currentLineWidth * 0.5
            let rect = CGRect(x: inset, y: inset, width: max(1, side - currentLineWidth), height: max(1, side - currentLineWidth))
            let circlePath = CGPath(ellipseIn: rect, transform: nil)
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let localBounds = CGRect(x: 0, y: 0, width: side, height: side)

            trackLayer.bounds = localBounds
            trackLayer.position = center
            trackLayer.lineWidth = currentLineWidth
            trackLayer.path = circlePath
            trackLayer.contentsScale = scale

            spinnerContainerLayer.bounds = localBounds
            spinnerContainerLayer.position = center
            spinnerContainerLayer.contentsScale = scale

            gradientLayer.frame = localBounds
            gradientLayer.contentsScale = scale
            maskRingLayer.frame = localBounds
            maskRingLayer.lineWidth = currentLineWidth
            maskRingLayer.path = circlePath
            maskRingLayer.contentsScale = scale

            // Crisp rounded comet head dot pinned to the 3 o'clock (`location == 0.0`) leading edge
            // so the gradient sweep (`0.0 -> 0.88 -> 1.0`) terminates seamlessly with zero hard seam.
            let dotRect = CGRect(
                x: side - currentLineWidth,
                y: (side - currentLineWidth) * 0.5,
                width: currentLineWidth,
                height: currentLineWidth
            )
            headDotLayer.frame = localBounds
            headDotLayer.path = CGPath(ellipseIn: dotRect, transform: nil)
            headDotLayer.contentsScale = scale

            effectiveAppearance.performAsCurrentDrawingAppearance {
                trackLayer.strokeColor = currentColor.withAlphaComponent(0.14).cgColor
                gradientLayer.colors = [
                    currentColor.cgColor,
                    currentColor.withAlphaComponent(0.76).cgColor,
                    currentColor.withAlphaComponent(0.28).cgColor,
                    currentColor.withAlphaComponent(0.0).cgColor,
                    currentColor.withAlphaComponent(0.0).cgColor,
                ]
                maskRingLayer.strokeColor = NSColor.black.cgColor
                headDotLayer.fillColor = currentColor.cgColor
            }
            CATransaction.commit()
        }

        private func syncAnimationState() {
            let shouldRun = desiredAnimating && window != nil && !isHiddenOrHasHiddenAncestor
            if shouldRun {
                if spinnerContainerLayer.animation(forKey: Self.animationKey) == nil {
                    let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                    anim.fromValue = 0.0
                    anim.toValue = -Double.pi * 2.0
                    anim.duration = 0.85
                    anim.repeatCount = .infinity
                    anim.isRemovedOnCompletion = false
                    spinnerContainerLayer.add(anim, forKey: Self.animationKey)
                }
            } else {
                spinnerContainerLayer.removeAnimation(forKey: Self.animationKey)
            }
        }
    }
}

/// Unified GPU-composited ring spinner replacing native macOS daisy-wheel `OrbitMacActivitySpinner(.regular)`
/// indicators across Stage, Composer, Plan Shelf, Trace, Inspector, Workbench, Modals, and Settings.
/// Runs 100% on `CARenderServer` (0% main-thread CPU) and honors Reduce Motion & app visibility.
struct OrbitMacActivitySpinner: View {
    enum Scale {
        case inline   // 13pt, 1.6pt stroke — Plan items, trace fold headers, step rows, chips
        case compact  // 14pt, 1.7pt stroke — Banners, headers, row actions, compact cards
        case regular  // 20pt, 2.0pt stroke — Loading panes, modals, sheets, previews

        var diameter: CGFloat {
            switch self {
            case .inline: return 13
            case .compact: return 14
            case .regular: return 20
            }
        }

        var lineWidth: CGFloat {
            switch self {
            case .inline: return 1.6
            case .compact: return 1.7
            case .regular: return 2.0
            }
        }
    }

    let scale: Scale
    var tint: Color? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ scale: Scale = .compact, tint: Color? = nil) {
        self.scale = scale
        self.tint = tint
    }

    var body: some View {
        let resolvedColor: NSColor = tint.map { NSColor($0) } ?? NSColor(palette.fgMuted)
        OrbitMacGpuSpinnerView(
            size: scale.diameter,
            color: resolvedColor,
            lineWidth: scale.lineWidth,
            isAnimating: !reduceMotion && OrbitMacAppVisibilityState.shared.isVisible
        )
        .frame(width: scale.diameter, height: scale.diameter)
        .accessibilityLabel(OrbitL10n.tr("Loading"))
    }
}

/// True GPU-composited pulsing circle dot running 100% on `CARenderServer` via
/// `CABasicAnimation("opacity")` with 0% main-thread CPU.
struct OrbitMacGpuPulseDotView: NSViewRepresentable {
    let size: CGFloat
    let color: NSColor
    let minOpacity: Float
    let duration: CFTimeInterval
    let isAnimating: Bool

    init(
        size: CGFloat = 6,
        color: NSColor,
        minOpacity: Float = 0.35,
        duration: CFTimeInterval = 1.0,
        isAnimating: Bool = true
    ) {
        self.size = size
        self.color = color
        self.minOpacity = minOpacity
        self.duration = duration
        self.isAnimating = isAnimating
    }

    func makeNSView(context: Context) -> PulseDotLayerView {
        let view = PulseDotLayerView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.configure(size: size, color: color, minOpacity: minOpacity, duration: duration, isAnimating: isAnimating)
        return view
    }

    func updateNSView(_ nsView: PulseDotLayerView, context: Context) {
        nsView.configure(size: size, color: color, minOpacity: minOpacity, duration: duration, isAnimating: isAnimating)
    }

    final class PulseDotLayerView: NSView {
        private static let animationKey = "orbit.gpu.pulse.opacity"
        private let dotLayer = CALayer()
        private var currentSize: CGFloat = 6
        private var currentColor: NSColor = .systemGreen
        private var currentMinOpacity: Float = 0.35
        private var currentDuration: CFTimeInterval = 1.0
        private var desiredAnimating: Bool = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.addSublayer(dotLayer)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            NSSize(width: currentSize, height: currentSize)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            syncLayer()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncAnimationState()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            syncLayer()
        }

        func configure(size: CGFloat, color: NSColor, minOpacity: Float, duration: CFTimeInterval, isAnimating: Bool) {
            currentSize = size
            currentColor = color
            currentMinOpacity = minOpacity
            currentDuration = duration
            desiredAnimating = isAnimating
            syncLayer()
            syncAnimationState()
        }

        private func syncLayer() {
            let side = max(2, currentSize)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dotLayer.frame = CGRect(
                x: (bounds.width - side) * 0.5,
                y: (bounds.height - side) * 0.5,
                width: side,
                height: side
            )
            dotLayer.cornerRadius = side * 0.5
            effectiveAppearance.performAsCurrentDrawingAppearance {
                dotLayer.backgroundColor = currentColor.cgColor
            }
            CATransaction.commit()
        }

        private func syncAnimationState() {
            let shouldRun = desiredAnimating && window != nil && !isHiddenOrHasHiddenAncestor
            if shouldRun {
                if dotLayer.animation(forKey: Self.animationKey) == nil {
                    let anim = CABasicAnimation(keyPath: "opacity")
                    anim.fromValue = 1.0
                    anim.toValue = currentMinOpacity
                    anim.duration = currentDuration
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.isRemovedOnCompletion = false
                    dotLayer.add(anim, forKey: Self.animationKey)
                }
            } else {
                dotLayer.removeAnimation(forKey: Self.animationKey)
                dotLayer.opacity = 1.0
            }
        }
    }
}

/// True GPU-composited pulsing Lucide icon rendered via a cached `CGImage` mask layer with
/// `CABasicAnimation("opacity")` on `CARenderServer` — eliminates the 120Hz `NSHostingView.layout()`
/// AttributeGraph storm inside the Conversation Stage whenever a tool or thinking step is active.
struct OrbitMacGpuPulsingLucideView: NSViewRepresentable {
    let glyph: OrbitLucideGlyph
    let size: CGFloat
    let color: NSColor
    let isAnimating: Bool

    func makeNSView(context: Context) -> PulsingGlyphLayerView {
        let view = PulsingGlyphLayerView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.configure(glyph: glyph, size: size, color: color, isAnimating: isAnimating)
        return view
    }

    func updateNSView(_ nsView: PulsingGlyphLayerView, context: Context) {
        nsView.configure(glyph: glyph, size: size, color: color, isAnimating: isAnimating)
    }

    final class PulsingGlyphLayerView: NSView {
        private static let animationKey = "orbit.gpu.lucide.pulse"
        private let tintLayer = CALayer()
        private let maskLayer = CALayer()
        private var currentGlyph: OrbitLucideGlyph = .brain
        private var currentSize: CGFloat = 13
        private var currentColor: NSColor = .secondaryLabelColor
        private var desiredAnimating: Bool = false
        private var renderedScale: CGFloat = 0
        private var renderedGlyph: OrbitLucideGlyph?
        private var renderedSize: CGFloat = 0

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            maskLayer.contentsGravity = .resizeAspect
            tintLayer.mask = maskLayer
            layer?.addSublayer(tintLayer)
        }

        required init?(coder: NSCoder) { nil }

        override var intrinsicContentSize: NSSize {
            NSSize(width: currentSize, height: currentSize)
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            syncLayer()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            syncLayer()
            syncAnimationState()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            syncLayer()
        }

        func configure(glyph: OrbitLucideGlyph, size: CGFloat, color: NSColor, isAnimating: Bool) {
            currentGlyph = glyph
            currentSize = round(size)
            currentColor = color
            desiredAnimating = isAnimating
            syncLayer()
            syncAnimationState()
        }

        private func syncLayer() {
            let side = max(8, currentSize)
            let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let frame = CGRect(
                x: (bounds.width - side) * 0.5,
                y: (bounds.height - side) * 0.5,
                width: side,
                height: side
            )
            tintLayer.frame = frame
            maskLayer.frame = CGRect(origin: .zero, size: frame.size)
            if renderedGlyph != currentGlyph || abs(renderedSize - side) > 0.1 || abs(renderedScale - scale) > 0.1 {
                renderedGlyph = currentGlyph
                renderedSize = side
                renderedScale = scale
                maskLayer.contentsScale = scale
                maskLayer.contents = OrbitLucideIconRenderer.shared.cgImage(
                    for: currentGlyph,
                    size: side,
                    displayScale: scale
                )
            }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                tintLayer.backgroundColor = currentColor.cgColor
            }
            CATransaction.commit()
        }

        private func syncAnimationState() {
            let shouldRun = desiredAnimating && window != nil && !isHiddenOrHasHiddenAncestor
            if shouldRun {
                if tintLayer.animation(forKey: Self.animationKey) == nil {
                    let anim = CABasicAnimation(keyPath: "opacity")
                    anim.fromValue = 1.0
                    anim.toValue = 0.42
                    anim.duration = 0.95
                    anim.autoreverses = true
                    anim.repeatCount = .infinity
                    anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    anim.isRemovedOnCompletion = false
                    tintLayer.add(anim, forKey: Self.animationKey)
                }
            } else {
                tintLayer.removeAnimation(forKey: Self.animationKey)
                tintLayer.opacity = 1.0
            }
        }
    }
}
