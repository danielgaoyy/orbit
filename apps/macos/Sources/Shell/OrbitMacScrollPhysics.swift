import AppKit
import OrbitAppleDesign
import QuartzCore
import SwiftUI
import WebKit

// MARK: - Pure Scroll Physics Decision Model (Unit-Testable)

enum OrbitMacScrollPhysicsDecision {
    /// Target AppKit `lineScroll` matching WebKit / Tauri's crisp 40px wheel step
    /// (replaces AppKit / `SwiftUI.HostingScrollView`'s sluggish 10pt default).
    static let targetLineScroll: CGFloat = 40.0
    static let targetPageScroll: CGFloat = 40.0
    static let defaultThresholdToCalibrate: CGFloat = 24.0

    static func calibratedLineScroll(current: CGFloat) -> CGFloat {
        if current <= 0 || current <= defaultThresholdToCalibrate {
            return targetLineScroll
        }
        return current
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

    private let notificationObservers = OrbitNotificationObserverHolder()
    private let wheelMonitor = OrbitEventMonitorHolder()
    private let activeLiveScrollViews = NSHashTable<NSScrollView>.weakObjects()
    private var wheelCooldownWorkItem: DispatchWorkItem?
    private var isWheelRecentlyActive: Bool = false
    private var isStarted: Bool = false

    private init() {}

    /// True while any `NSScrollView` is in a live trackpad scroll or within 110ms of a wheel event.
    var isActivelyScrolling: Bool {
        activeLiveScrollViews.count > 0 || isWheelRecentlyActive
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
            }
        }

        wheelMonitor.installLocal(matching: .scrollWheel) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleLocalScrollWheel(event) ?? event
            }
        }
    }

    func stop() {
        isStarted = false
        notificationObservers.invalidate()
        wheelMonitor.invalidate()
        wheelCooldownWorkItem?.cancel()
        wheelCooldownWorkItem = nil
        isWheelRecentlyActive = false
        activeLiveScrollViews.removeAllObjects()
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
        isWheelRecentlyActive = true
        wheelCooldownWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.isWheelRecentlyActive = false
            }
        }
        wheelCooldownWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.11, execute: item)
    }

    private func handleLocalScrollWheel(_ event: NSEvent) -> NSEvent? {
        markWheelActive()

        guard let window = event.window,
              !(window is OrbitMacDiagramLightboxWindow),
              let contentView = window.contentView else {
            return event
        }

        let pointInContent = contentView.convert(event.locationInWindow, from: nil)
        guard let hitView = contentView.hitTest(pointInContent) else {
            return event
        }

        // Never interfere with native WebKit views (Browser / Artifacts / Diagrams) which run
        // their own compositor scrolling tree.
        if Self.isInsideWebView(hitView) {
            return event
        }

        guard let innerSV = Self.nearestScrollView(from: hitView) else {
            return event
        }

        Self.calibrateScrollView(innerSV)

        let outerVertical = Self.enclosingVerticalScrollView(above: innerSV)
        if let outerVertical {
            Self.calibrateScrollView(outerVertical)
        }

        // Forward vertical scroll events directly past nested horizontal-only scroll views
        // (code blocks, tables, math blocks, diagram previews, horizontal pill strips) to the
        // enclosing vertical scroll view so trackpad momentum and wheel clicks stay 1:1 responsive.
        if innerSV.hasHorizontalScroller && !innerSV.hasVerticalScroller,
           let outerVertical {
            let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let docWidth = innerSV.documentView?.frame.width ?? 0
            let clipWidth = innerSV.contentView.bounds.width
            if OrbitMacScrollPhysicsDecision.shouldForwardNestedHorizontalScrollToOuterVertical(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                innerDocumentWidth: docWidth,
                innerViewportWidth: clipWidth,
                hasModifierKeys: !mods.isEmpty
            ) {
                outerVertical.scrollWheel(with: event)
                return nil
            }
        }

        return event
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
        private let arcLayer = CAShapeLayer()
        private var currentSize: CGFloat = 0
        private var currentLineWidth: CGFloat = 1.5
        private var currentColor: NSColor = .secondaryLabelColor
        private var desiredAnimating: Bool = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = false
            arcLayer.fillColor = NSColor.clear.cgColor
            arcLayer.lineCap = .round
            arcLayer.strokeStart = 0.08
            arcLayer.strokeEnd = 0.78
            arcLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer?.addSublayer(arcLayer)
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
            arcLayer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            arcLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            arcLayer.lineWidth = currentLineWidth
            let inset = currentLineWidth * 0.5
            let rect = CGRect(x: inset, y: inset, width: max(1, side - currentLineWidth), height: max(1, side - currentLineWidth))
            arcLayer.path = CGPath(ellipseIn: rect, transform: nil)
            arcLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
            effectiveAppearance.performAsCurrentDrawingAppearance {
                arcLayer.strokeColor = currentColor.cgColor
            }
            CATransaction.commit()
        }

        private func syncAnimationState() {
            let shouldRun = desiredAnimating && window != nil && !isHiddenOrHasHiddenAncestor
            if shouldRun {
                if arcLayer.animation(forKey: Self.animationKey) == nil {
                    let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                    anim.fromValue = 0.0
                    anim.toValue = -Double.pi * 2.0
                    anim.duration = 0.85
                    anim.repeatCount = .infinity
                    anim.isRemovedOnCompletion = false
                    arcLayer.add(anim, forKey: Self.animationKey)
                }
            } else {
                arcLayer.removeAnimation(forKey: Self.animationKey)
            }
        }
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
