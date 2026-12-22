import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI
#if canImport(AppKit) && !canImport(UIKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Subagent Avatar Status & Roster Resolution

/// Live lifecycle status driving Orbit subagent avatar motion, attention halo, canceled
/// desaturation, and terminal status badges — matching Tauri Desktop (`SubagentAvatarStatus`).
public enum OrbitSubagentAvatarStatus: String, Sendable, Hashable {
    case running
    case awaitingPermission = "awaiting_permission"
    case completed
    case failed
    case canceled
    case idle

    /// True when the subagent is actively working or waiting for user approval (eligible for live GPU rig motion).
    public var isActive: Bool {
        self == .running || self == .awaitingPermission
    }

    /// True for settled terminal states that display the circular `✓` / `×` badge when `showStatusBadge` is enabled.
    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .canceled
    }

    /// Normalizes wire / FFI status strings into canonical `OrbitSubagentAvatarStatus`.
    public static func from(rawStatus: String) -> OrbitSubagentAvatarStatus {
        switch rawStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "active", "working", "in_progress", "in-progress", "queued", "pending":
            return .running
        case "awaiting_permission", "awaitingpermission", "waiting_permission", "permission", "needs_approval":
            return .awaitingPermission
        case "failed", "error", "errored", "timeout", "timed_out":
            return .failed
        case "canceled", "cancelled", "stopped", "aborted", "interrupted":
            return .canceled
        case "idle", "ready", "paused":
            return .idle
        default:
            return .completed
        }
    }
}

public extension OrbitSubagentAvatarRoster {
    /// Resolves a subagent's avatar using the same priority chain as Tauri Desktop & `orbit-client-core`:
    /// 1. Authoritative `avatarSlug` from Rust core (`orbit-client-core/src/subagents.rs`)
    /// 2. Sibling collision-free pre-assigned asset (`OrbitSubagentAvatarRoster.assign(seeds:)`)
    /// 3. Deterministic FNV-1a hash of the subagent's unique `seed`
    static func resolve(
        slug: String?,
        assigned: OrbitSubagentAvatarAsset? = nil,
        seed: String
    ) -> OrbitSubagentAvatarAsset {
        if let bySlug = asset(forSlug: slug) {
            return bySlug
        }
        if let assigned {
            return assigned
        }
        return asset(forSeed: seed)
    }
}

// MARK: - Motion Specification (1:1 Parity with Tauri Desktop CSS Keyframes)

public enum OrbitSubagentAvatarMotionMode: String, Sendable, Hashable {
    case working
    case awaiting
}

/// Pure, unit-testable keyframe specification mirroring `apps/desktop/src/index.css`
/// (`orbit-av-hop`, `orbit-av-tilt`, `orbit-av-blink`) for GPU `CAKeyframeAnimation`.
public enum OrbitSubagentAvatarMotionSpec {
    /// Transform-origin `(32, 37)` in `64×64` top-down SVG coordinates.
    public static let rigAnchorTopDown = CGPoint(x: 32.0 / 64.0, y: 37.0 / 64.0)

    public static let workingDuration: CFTimeInterval = 1.16
    public static let awaitingDuration: CFTimeInterval = 1.56
    public static let blinkDuration: CFTimeInterval = 3.40

    public static let workingKeyTimes: [NSNumber] = [0.0, 0.24, 0.50, 0.76, 1.0]
    public static let awaitingKeyTimes: [NSNumber] = [0.0, 0.42, 0.58, 1.0]
    public static let blinkKeyTimes: [NSNumber] = [0.0, 0.90, 0.925, 0.95, 1.0]
    public static let blinkScaleYValues: [CGFloat] = [1.0, 1.0, 0.12, 1.0, 1.0]

    public static func motionMode(
        for status: OrbitSubagentAvatarStatus?,
        reduceMotion: Bool
    ) -> OrbitSubagentAvatarMotionMode? {
        guard !reduceMotion, let status else { return nil }
        switch status {
        case .running:
            return .working
        case .awaitingPermission:
            return .awaiting
        case .completed, .failed, .canceled, .idle:
            return nil
        }
    }

    public static func shouldAnimate(
        status: OrbitSubagentAvatarStatus?,
        reduceMotion: Bool
    ) -> Bool {
        motionMode(for: status, reduceMotion: reduceMotion) != nil
    }

    /// Converts a top-down `[0, 1]` SVG point into `CALayer.anchorPoint` space.
    /// AppKit unflipped `CALayer`s use bottom-up Y (`isTopDown = false`); UIKit `CALayer`s use top-down Y (`isTopDown = true`).
    public static func layerAnchor(fromTopDown point: CGPoint, isTopDown: Bool) -> CGPoint {
        isTopDown ? point : CGPoint(x: point.x, y: 1.0 - point.y)
    }

    /// Builds a `CATransform3D` equivalent to CSS `translate3d(tx, ty, 0) rotate(degrees)`
    /// where `(tx, ty)` are in `64×64` top-down SVG user units and positive `degrees` is clockwise.
    public static func transform(
        tx: CGFloat,
        ty: CGFloat,
        degrees: CGFloat = 0,
        size: CGFloat,
        isTopDown: Bool
    ) -> CATransform3D {
        let scale = max(size, 1.0) / 64.0
        let dx = tx * scale
        let dy = (isTopDown ? ty : -ty) * scale
        let radians = (isTopDown ? degrees : -degrees) * (.pi / 180.0)
        // `CATransform3DRotate(T, rad, ...)` rotates around the layer's anchorPoint first and
        // preserves translation `(dx, dy)` in `m41`/`m42`, matching CSS `translate() rotate()`.
        let translated = CATransform3DMakeTranslation(dx, dy, 0)
        guard radians != 0 else { return translated }
        return CATransform3DRotate(translated, radians, 0, 0, 1)
    }

    public static func rigAnimation(
        mode: OrbitSubagentAvatarMotionMode,
        size: CGFloat,
        isTopDown: Bool
    ) -> CAKeyframeAnimation {
        let identity = CATransform3DIdentity
        switch mode {
        case .working:
            let right = transform(tx: 0.8, ty: -3.8, degrees: 5.0, size: size, isTopDown: isTopDown)
            let left = transform(tx: -0.6, ty: -2.8, degrees: -4.0, size: size, isTopDown: isTopDown)
            return makeTransformAnimation(
                values: [identity, right, identity, left, identity],
                keyTimes: workingKeyTimes,
                duration: workingDuration
            )
        case .awaiting:
            let right = transform(tx: 0.0, ty: -1.1, degrees: 7.0, size: size, isTopDown: isTopDown)
            return makeTransformAnimation(
                values: [identity, right, right, identity],
                keyTimes: awaitingKeyTimes,
                duration: awaitingDuration
            )
        }
    }

    public static func backAnimation(
        mode: OrbitSubagentAvatarMotionMode,
        size: CGFloat,
        isTopDown: Bool
    ) -> CAKeyframeAnimation {
        let identity = CATransform3DIdentity
        let right = transform(tx: -1.4, ty: 0.0, size: size, isTopDown: isTopDown)
        switch mode {
        case .working:
            let left = transform(tx: 1.4, ty: 0.0, size: size, isTopDown: isTopDown)
            return makeTransformAnimation(
                values: [identity, right, identity, left, identity],
                keyTimes: workingKeyTimes,
                duration: workingDuration
            )
        case .awaiting:
            return makeTransformAnimation(
                values: [identity, right, right, identity],
                keyTimes: awaitingKeyTimes,
                duration: awaitingDuration
            )
        }
    }

    public static func faceAnimation(
        mode: OrbitSubagentAvatarMotionMode,
        size: CGFloat,
        isTopDown: Bool
    ) -> CAKeyframeAnimation {
        let identity = CATransform3DIdentity
        let right = transform(tx: 2.6, ty: -0.9, size: size, isTopDown: isTopDown)
        switch mode {
        case .working:
            let left = transform(tx: -2.6, ty: 0.9, size: size, isTopDown: isTopDown)
            return makeTransformAnimation(
                values: [identity, right, identity, left, identity],
                keyTimes: workingKeyTimes,
                duration: workingDuration
            )
        case .awaiting:
            return makeTransformAnimation(
                values: [identity, right, right, identity],
                keyTimes: awaitingKeyTimes,
                duration: awaitingDuration
            )
        }
    }

    public static func blinkAnimation() -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "transform.scale.y")
        anim.values = blinkScaleYValues.map { NSNumber(value: Double($0)) }
        anim.keyTimes = blinkKeyTimes
        anim.duration = blinkDuration
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        let linear = CAMediaTimingFunction(name: .linear)
        anim.timingFunctions = Array(repeating: linear, count: blinkKeyTimes.count - 1)
        return anim
    }

    private static func makeTransformAnimation(
        values: [CATransform3D],
        keyTimes: [NSNumber],
        duration: CFTimeInterval
    ) -> CAKeyframeAnimation {
        let anim = CAKeyframeAnimation(keyPath: "transform")
        anim.values = values.map { NSValue(caTransform3D: $0) }
        anim.keyTimes = keyTimes
        anim.duration = duration
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.timingFunctions = Array(repeating: ease, count: keyTimes.count - 1)
        return anim
    }
}

// MARK: - Shared GPU CALayer 2.5D Rig Controller (Zero CPU Per-Frame Redraws)

@MainActor
final class OrbitAvatarRigLayerController {
    private static let rigAnimKey = "orbit.avatar.rig"
    private static let backAnimKey = "orbit.avatar.back"
    private static let faceAnimKey = "orbit.avatar.face"
    private static let blinkAnimKey = "orbit.avatar.blink"

    private let isTopDown: Bool

    let frameLayer = CALayer()
    let rigLayer = CALayer()
    let backLayer = CALayer()
    let headLayer = CALayer()
    let faceLayer = CALayer()
    let eyesLayer = CALayer()

    private struct SpriteSignature: Equatable {
        let assetId: String
        let pixelSize: Int
        let isDark: Bool
    }

    private var renderedSignature: SpriteSignature?
    private var lastLayoutSize: CGFloat = 0
    private var lastEyesCenterTopDown = CGPoint(x: 0.5, y: 35.0 / 64.0)
    private var attachedMotionMode: OrbitSubagentAvatarMotionMode?
    private var attachedAnimationSize: CGFloat = 0

    var hasActiveAnimations: Bool {
        rigLayer.animation(forKey: Self.rigAnimKey) != nil
    }

    init(isTopDown: Bool) {
        self.isTopDown = isTopDown

        frameLayer.masksToBounds = true
        frameLayer.actions = Self.disabledActions

        for layer in [rigLayer, backLayer, headLayer, faceLayer, eyesLayer] {
            layer.masksToBounds = false
            layer.actions = Self.disabledActions
            layer.contentsGravity = .resize
            layer.magnificationFilter = .linear
            layer.minificationFilter = .linear
        }

        frameLayer.addSublayer(rigLayer)
        rigLayer.addSublayer(backLayer)
        rigLayer.addSublayer(headLayer)
        rigLayer.addSublayer(faceLayer)
        faceLayer.addSublayer(eyesLayer)
    }

    func attach(to hostLayer: CALayer) {
        if frameLayer.superlayer !== hostLayer {
            frameLayer.removeFromSuperlayer()
            hostLayer.addSublayer(frameLayer)
        }
    }

    func updateContent(
        asset: OrbitSubagentAvatarAsset,
        size: CGFloat,
        displayScale: CGFloat,
        isDark: Bool
    ) {
        let safeScale = OrbitRasterPixelClamp.clampedDisplayScale(displayScale, defaultScale: 2.0)
        let safeSize = OrbitRasterPixelClamp.clampedPointSize(size, defaultSize: 24)
        let pixels = OrbitRasterPixelClamp.clampedPixels(size: safeSize, displayScale: safeScale, defaultSize: 24)
        let signature = SpriteSignature(assetId: asset.id, pixelSize: pixels, isDark: isDark)

        let needsSprites = renderedSignature != signature
        let needsGeometry = abs(lastLayoutSize - safeSize) > 0.01

        guard needsSprites || needsGeometry else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if needsSprites {
            let sprites = OrbitAvatarRasterizer.shared.layerSprites(
                for: asset,
                size: safeSize,
                displayScale: safeScale
            )
            frameLayer.backgroundColor = OrbitCGColor.fromHex(isDark ? asset.darkBgHex : asset.lightBgHex)
            backLayer.contents = sprites.back
            headLayer.contents = sprites.head
            faceLayer.contents = sprites.face
            eyesLayer.contents = sprites.eyes
            for layer in [backLayer, headLayer, faceLayer, eyesLayer] {
                layer.contentsScale = safeScale
            }
            lastEyesCenterTopDown = sprites.eyesCenterTopDown
            renderedSignature = signature
            layoutLayers(size: safeSize, eyesCenterTopDown: sprites.eyesCenterTopDown)
        } else if needsGeometry {
            layoutLayers(size: safeSize, eyesCenterTopDown: lastEyesCenterTopDown)
        }
    }

    func syncAnimations(mode: OrbitSubagentAvatarMotionMode?, size: CGFloat, isVisible: Bool) {
        let effectiveMode: OrbitSubagentAvatarMotionMode? = isVisible ? mode : nil
        let safeSize = max(size, 1.0)

        if effectiveMode == attachedMotionMode {
            guard let effectiveMode else { return }
            if abs(safeSize - attachedAnimationSize) <= 0.01, hasActiveAnimations {
                return
            }
            attachAnimations(mode: effectiveMode, size: safeSize)
            return
        }

        guard let effectiveMode else {
            stopAnimations()
            return
        }
        attachAnimations(mode: effectiveMode, size: safeSize)
    }

    func stopAnimations() {
        guard attachedMotionMode != nil || hasActiveAnimations else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rigLayer.removeAnimation(forKey: Self.rigAnimKey)
        backLayer.removeAnimation(forKey: Self.backAnimKey)
        faceLayer.removeAnimation(forKey: Self.faceAnimKey)
        eyesLayer.removeAnimation(forKey: Self.blinkAnimKey)
        CATransaction.commit()
        attachedMotionMode = nil
        attachedAnimationSize = 0
    }

    func teardown() {
        stopAnimations()
        guard renderedSignature != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backLayer.contents = nil
        headLayer.contents = nil
        faceLayer.contents = nil
        eyesLayer.contents = nil
        renderedSignature = nil
        CATransaction.commit()
    }

    private func attachAnimations(mode: OrbitSubagentAvatarMotionMode, size: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rigLayer.removeAnimation(forKey: Self.rigAnimKey)
        backLayer.removeAnimation(forKey: Self.backAnimKey)
        faceLayer.removeAnimation(forKey: Self.faceAnimKey)
        eyesLayer.removeAnimation(forKey: Self.blinkAnimKey)

        rigLayer.add(
            OrbitSubagentAvatarMotionSpec.rigAnimation(mode: mode, size: size, isTopDown: isTopDown),
            forKey: Self.rigAnimKey
        )
        backLayer.add(
            OrbitSubagentAvatarMotionSpec.backAnimation(mode: mode, size: size, isTopDown: isTopDown),
            forKey: Self.backAnimKey
        )
        faceLayer.add(
            OrbitSubagentAvatarMotionSpec.faceAnimation(mode: mode, size: size, isTopDown: isTopDown),
            forKey: Self.faceAnimKey
        )
        eyesLayer.add(
            OrbitSubagentAvatarMotionSpec.blinkAnimation(),
            forKey: Self.blinkAnimKey
        )
        CATransaction.commit()

        attachedMotionMode = mode
        attachedAnimationSize = size
    }

    private func layoutLayers(size: CGFloat, eyesCenterTopDown: CGPoint) {
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        frameLayer.frame = rect
        frameLayer.cornerRadius = size * 0.5

        let rigAnchor = OrbitSubagentAvatarMotionSpec.layerAnchor(
            fromTopDown: OrbitSubagentAvatarMotionSpec.rigAnchorTopDown,
            isTopDown: isTopDown
        )
        rigLayer.anchorPoint = rigAnchor
        rigLayer.bounds = rect
        rigLayer.position = CGPoint(x: size * rigAnchor.x, y: size * rigAnchor.y)

        let center = CGPoint(x: size * 0.5, y: size * 0.5)
        for layer in [backLayer, headLayer, faceLayer] {
            layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer.bounds = rect
            layer.position = center
        }

        let eyesAnchor = OrbitSubagentAvatarMotionSpec.layerAnchor(
            fromTopDown: eyesCenterTopDown,
            isTopDown: isTopDown
        )
        eyesLayer.anchorPoint = eyesAnchor
        eyesLayer.bounds = rect
        eyesLayer.position = CGPoint(x: size * eyesAnchor.x, y: size * eyesAnchor.y)

        lastLayoutSize = size
    }

    private static let disabledActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "cornerRadius": NSNull(),
        "backgroundColor": NSNull(),
        "contents": NSNull(),
        "contentsScale": NSNull(),
        "transform": NSNull(),
        "anchorPoint": NSNull(),
    ]
}

// MARK: - Platform GPU Compositor Hosts (macOS AppKit & iOS UIKit)

#if canImport(AppKit) && !canImport(UIKit)

/// Zero-overhead `NSView` hosting a Core Animation `CALayer` rig for active visible subagent avatars.
/// Automatically pauses GPU animations when offscreen (`visibleRect.isEmpty`), window occluded/hidden,
/// or when app is hidden — matching Tauri Desktop's `IntersectionObserver` + `visibilitychange` guard.
public final class OrbitAnimatedAvatarNSView: NSView {
    private let rig = OrbitAvatarRigLayerController(isTopDown: false)
    private var desiredMotionMode: OrbitSubagentAvatarMotionMode?
    private var configuredSize: CGFloat = 24
    private var deferredSyncScheduled: Bool = false
    private weak var observedClipView: NSClipView?
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []

    /// Exposed for unit/integration tests verifying live GPU animation attach/pause/detach behavior.
    public var hasActiveRigAnimations: Bool {
        rig.hasActiveAnimations
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        ensureRigAttached()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
    }

    public override func makeBackingLayer() -> CALayer {
        let root = CALayer()
        rig.attach(to: root)
        return root
    }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        // Transparent to pointer events so surrounding buttons / rows receive clicks directly.
        nil
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        teardownObservers()
        if newWindow == nil {
            rig.stopAnimations()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        ensureRigAttached()
        installObservers()
        syncAnimationVisibility()
        scheduleDeferredVisibilitySyncIfNeeded()
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if window != nil {
            ensureRigAttached()
            if observedClipView !== enclosingScrollView?.contentView {
                installObservers()
            }
            syncAnimationVisibility()
            scheduleDeferredVisibilitySyncIfNeeded()
        }
    }

    public override func setFrameOrigin(_ newOrigin: NSPoint) {
        super.setFrameOrigin(newOrigin)
        if window != nil {
            syncAnimationVisibility()
        }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if window != nil {
            ensureRigAttached()
            syncAnimationVisibility()
        }
    }

    public override func setBoundsSize(_ newSize: NSSize) {
        super.setBoundsSize(newSize)
        if window != nil {
            syncAnimationVisibility()
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        syncAnimationVisibility()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        ensureRigAttached()
        syncAnimationVisibility()
        scheduleDeferredVisibilitySyncIfNeeded()
    }

    public override func layout() {
        super.layout()
        ensureRigAttached()
        if window != nil, observedClipView !== enclosingScrollView?.contentView {
            installObservers()
        }
        syncAnimationVisibility()
        scheduleDeferredVisibilitySyncIfNeeded()
    }

    func configure(
        asset: OrbitSubagentAvatarAsset,
        size: CGFloat,
        displayScale: CGFloat,
        isDark: Bool,
        motionMode: OrbitSubagentAvatarMotionMode?
    ) {
        wantsLayer = true
        ensureRigAttached()
        configuredSize = max(size, 1.0)
        desiredMotionMode = motionMode
        rig.updateContent(asset: asset, size: configuredSize, displayScale: displayScale, isDark: isDark)
        syncAnimationVisibility()
        scheduleDeferredVisibilitySyncIfNeeded()
    }

    public func teardown() {
        desiredMotionMode = nil
        deferredSyncScheduled = false
        teardownObservers()
        rig.teardown()
    }

    private func ensureRigAttached() {
        if let root = layer {
            rig.attach(to: root)
        }
    }

    private var isInVisibleViewport: Bool {
        guard let window, bounds.width > 0, bounds.height > 0 else { return false }
        if !visibleRect.isEmpty {
            return true
        }
        // Inside SwiftUI `NSHostingView` / `ScrollView` / sliding `NSSplitView` transitions,
        // AppKit's cached `visibleRect` can briefly report `.zero` even when our geometry
        // already intersects the clip view or window content bounds. Check geometry directly
        // so Overview / Inspector / Stage avatars animate immediately on mount.
        if let clipView = enclosingScrollView?.contentView {
            let rectInClip = convert(bounds, to: clipView)
            return !rectInClip.isNull && !rectInClip.isEmpty && clipView.bounds.intersects(rectInClip)
        }
        if let contentView = window.contentView {
            let rectInContent = convert(bounds, to: contentView)
            return !rectInContent.isNull && !rectInContent.isEmpty && contentView.bounds.intersects(rectInContent)
        }
        return false
    }

    private var isEffectivelyVisible: Bool {
        guard desiredMotionMode != nil, !isHiddenOrHasHiddenAncestor else { return false }
        guard let window else { return false }
        guard window.isVisible, !window.isMiniaturized, !(NSApp?.isHidden ?? false) else { return false }
        guard window.occlusionState.contains(.visible) else { return false }
        return isInVisibleViewport
    }

    private func syncAnimationVisibility() {
        ensureRigAttached()
        rig.syncAnimations(mode: desiredMotionMode, size: configuredSize, isVisible: isEffectivelyVisible)
    }

    /// Coalesced next-runloop re-check when an active avatar mounted before SwiftUI/NSSplitView
    /// finished laying out its ancestor frames (e.g., opening the Right Inspector Overview tab).
    private func scheduleDeferredVisibilitySyncIfNeeded() {
        guard !deferredSyncScheduled,
              desiredMotionMode != nil,
              window != nil,
              !hasActiveRigAnimations else {
            return
        }
        deferredSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.deferredSyncScheduled = false
            guard self.window != nil, self.desiredMotionMode != nil else { return }
            if self.observedClipView !== self.enclosingScrollView?.contentView {
                self.installObservers()
            }
            self.syncAnimationVisibility()
        }
    }

    private func installObservers() {
        teardownObservers()
        guard let window else { return }
        let center = NotificationCenter.default

        let syncBlock: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncAnimationVisibility()
            }
        }

        observerTokens.append(
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main, using: syncBlock)
        )
        observerTokens.append(
            center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main, using: syncBlock)
        )
        observerTokens.append(
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main, using: syncBlock)
        )
        observerTokens.append(
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main, using: syncBlock)
        )
        observerTokens.append(
            center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main, using: syncBlock)
        )
        if let app = NSApp {
            observerTokens.append(
                center.addObserver(forName: NSApplication.didHideNotification, object: app, queue: .main, using: syncBlock)
            )
            observerTokens.append(
                center.addObserver(forName: NSApplication.didUnhideNotification, object: app, queue: .main, using: syncBlock)
            )
        }

        if let clipView = enclosingScrollView?.contentView {
            observedClipView = clipView
            if !clipView.postsBoundsChangedNotifications {
                clipView.postsBoundsChangedNotifications = true
            }
            if !clipView.postsFrameChangedNotifications {
                clipView.postsFrameChangedNotifications = true
            }
            observerTokens.append(
                center.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main, using: syncBlock)
            )
            observerTokens.append(
                center.addObserver(forName: NSView.frameDidChangeNotification, object: clipView, queue: .main, using: syncBlock)
            )
        } else {
            observedClipView = nil
        }
    }

    private func teardownObservers() {
        observedClipView = nil
        guard !observerTokens.isEmpty else { return }
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
        observerTokens.removeAll(keepingCapacity: false)
    }
}

private struct OrbitAnimatedAvatarRepresentable: NSViewRepresentable {
    let asset: OrbitSubagentAvatarAsset
    let size: CGFloat
    let displayScale: CGFloat
    let isDark: Bool
    let motionMode: OrbitSubagentAvatarMotionMode

    func makeNSView(context: Context) -> OrbitAnimatedAvatarNSView {
        let view = OrbitAnimatedAvatarNSView(frame: NSRect(x: 0, y: 0, width: size, height: size))
        view.configure(
            asset: asset,
            size: size,
            displayScale: displayScale,
            isDark: isDark,
            motionMode: motionMode
        )
        return view
    }

    func updateNSView(_ nsView: OrbitAnimatedAvatarNSView, context: Context) {
        nsView.configure(
            asset: asset,
            size: size,
            displayScale: displayScale,
            isDark: isDark,
            motionMode: motionMode
        )
    }

    static func dismantleNSView(_ nsView: OrbitAnimatedAvatarNSView, coordinator: ()) {
        nsView.teardown()
    }
}

#elseif canImport(UIKit)

private final class OrbitAnimatedAvatarUIView: UIView {
    private let rig = OrbitAvatarRigLayerController(isTopDown: true)
    private var desiredMotionMode: OrbitSubagentAvatarMotionMode?
    private var configuredSize: CGFloat = 24
    private var lastVisible: Bool?
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
    nonisolated(unsafe) private var scrollOffsetObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        rig.attach(to: layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        scrollOffsetObservation?.invalidate()
        scrollOffsetObservation = nil
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil {
            teardownObservers()
            lastVisible = nil
            rig.stopAnimations()
        }
        super.willMove(toWindow: newWindow)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            installObservers()
        } else {
            teardownObservers()
        }
        lastVisible = nil
        syncAnimationVisibility(fromScroll: false)
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if window != nil && scrollOffsetObservation == nil {
            installScrollObserver()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncAnimationVisibility(fromScroll: false)
    }

    func configure(
        asset: OrbitSubagentAvatarAsset,
        size: CGFloat,
        displayScale: CGFloat,
        isDark: Bool,
        motionMode: OrbitSubagentAvatarMotionMode?
    ) {
        configuredSize = max(size, 1.0)
        desiredMotionMode = motionMode
        rig.updateContent(asset: asset, size: configuredSize, displayScale: displayScale, isDark: isDark)
        syncAnimationVisibility(fromScroll: false)
    }

    func teardown() {
        desiredMotionMode = nil
        lastVisible = nil
        teardownObservers()
        rig.teardown()
    }

    private func enclosingScrollView() -> UIScrollView? {
        var cursor = superview
        while let current = cursor {
            if let scrollView = current as? UIScrollView {
                return scrollView
            }
            cursor = current.superview
        }
        return nil
    }

    private func syncAnimationVisibility(fromScroll: Bool) {
        let appActive = UIApplication.shared.applicationState != .background
        let inViewport: Bool = {
            guard let window, bounds.width > 0, bounds.height > 0 else { return false }
            let rectInWindow = convert(bounds, to: window)
            return !rectInWindow.isNull && !rectInWindow.isEmpty && window.bounds.intersects(rectInWindow)
        }()
        let visible = desiredMotionMode != nil && !isHidden && alpha > 0 && appActive && inViewport
        if fromScroll && lastVisible == visible {
            return
        }
        lastVisible = visible
        rig.syncAnimations(mode: desiredMotionMode, size: configuredSize, isVisible: visible)
    }

    private func installScrollObserver() {
        scrollOffsetObservation?.invalidate()
        scrollOffsetObservation = nil
        guard let scrollView = enclosingScrollView() else { return }
        scrollOffsetObservation = scrollView.observe(
            \.contentOffset,
            options: [.new]
        ) { [weak self] _, _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.syncAnimationVisibility(fromScroll: true)
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.syncAnimationVisibility(fromScroll: true)
                }
            }
        }
    }

    private func installObservers() {
        teardownObservers()
        let center = NotificationCenter.default
        let syncBlock: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncAnimationVisibility(fromScroll: false)
            }
        }
        observerTokens.append(
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: syncBlock)
        )
        observerTokens.append(
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main, using: syncBlock)
        )
        installScrollObserver()
    }

    private func teardownObservers() {
        scrollOffsetObservation?.invalidate()
        scrollOffsetObservation = nil
        guard !observerTokens.isEmpty else { return }
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
        observerTokens.removeAll(keepingCapacity: false)
    }
}

private struct OrbitAnimatedAvatarRepresentable: UIViewRepresentable {
    let asset: OrbitSubagentAvatarAsset
    let size: CGFloat
    let displayScale: CGFloat
    let isDark: Bool
    let motionMode: OrbitSubagentAvatarMotionMode

    func makeUIView(context: Context) -> OrbitAnimatedAvatarUIView {
        let view = OrbitAnimatedAvatarUIView(frame: CGRect(x: 0, y: 0, width: size, height: size))
        view.configure(
            asset: asset,
            size: size,
            displayScale: displayScale,
            isDark: isDark,
            motionMode: motionMode
        )
        return view
    }

    func updateUIView(_ uiView: OrbitAnimatedAvatarUIView, context: Context) {
        uiView.configure(
            asset: asset,
            size: size,
            displayScale: displayScale,
            isDark: isDark,
            motionMode: motionMode
        )
    }

    static func dismantleUIView(_ uiView: OrbitAnimatedAvatarUIView, coordinator: ()) {
        uiView.teardown()
    }
}

#endif

// MARK: - Unified SwiftUI Subagent Avatar Renderer

/// Shared SwiftUI renderer backing `OrbitSubagentAvatarView` and `CachedSubagentAvatarView`.
///
/// Performance strategy:
/// - **Static / terminal / idle / reduce-motion avatars** use a single pre-clipped Retina `CGImage`
///   texture blit from `OrbitAvatarRasterizer` with zero `NSView`/`UIView` or `CALayer` overhead.
/// - **Active (`running` / `awaitingPermission`) avatars** mount a 5-layer GPU `CAKeyframeAnimation`
///   rig over cached transparent layer sprites (`back`, `head`, `face`, `eyes`), pausing automatically
///   whenever scrolled offscreen, hidden, or window-occluded.
public struct OrbitSubagentAvatarRendererView: View {
    public let seed: String
    public var size: CGFloat
    public var assetOverride: OrbitSubagentAvatarAsset?
    public var status: OrbitSubagentAvatarStatus?
    public var showStatusBadge: Bool
    public var statusDotColor: Color?
    public var reduceMotionOverride: Bool?
    public var accessibilityLabelText: String?

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        seed: String,
        size: CGFloat = 24,
        assetOverride: OrbitSubagentAvatarAsset? = nil,
        status: OrbitSubagentAvatarStatus? = nil,
        showStatusBadge: Bool = false,
        statusDotColor: Color? = nil,
        reduceMotionOverride: Bool? = nil,
        accessibilityLabelText: String? = nil
    ) {
        self.seed = seed
        self.size = size
        self.assetOverride = assetOverride
        self.status = status
        self.showStatusBadge = showStatusBadge
        self.statusDotColor = statusDotColor
        self.reduceMotionOverride = reduceMotionOverride
        self.accessibilityLabelText = accessibilityLabelText
    }

    private var resolvedAsset: OrbitSubagentAvatarAsset {
        assetOverride ?? OrbitSubagentAvatarRoster.asset(forSeed: seed)
    }

    public var body: some View {
        let current = resolvedAsset
        let safeScale = max(displayScale, 1.0)
        let effectiveReduceMotion = reduceMotionOverride ?? reduceMotion
        let motionMode = OrbitSubagentAvatarMotionSpec.motionMode(
            for: status,
            reduceMotion: effectiveReduceMotion
        )
        let isAwaiting = status == .awaitingPermission
        let isCanceled = status == .canceled
        let showsTerminalBadge = showStatusBadge && (status?.isTerminal ?? false)
        // Inset optical rim matching Tauri CSS (`#00000017` light / `#ffffff21` dark, 1px inset).
        let rimColor = palette.isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.09)

        let content = ZStack(alignment: .bottomTrailing) {
            portraitContent(
                asset: current,
                safeScale: safeScale,
                motionMode: motionMode
            )
            .overlay(
                Circle()
                    .strokeBorder(rimColor, lineWidth: 1.0)
            )
            .saturation(isCanceled ? 0.65 : 1.0)
            .opacity(isCanceled ? 0.75 : 1.0)
            .background {
                if isAwaiting {
                    // Double outer halo matching CSS:
                    // `0 0 0 1.5px var(--surface-base), 0 0 0 3px var(--signal-warning)`
                    ZStack {
                        Circle()
                            .stroke(palette.canvas, lineWidth: 1.5)
                            .frame(width: size + 1.5, height: size + 1.5)
                        Circle()
                            .stroke(palette.warning, lineWidth: 1.5)
                            .frame(width: size + 4.5, height: size + 4.5)
                    }
                    .allowsHitTesting(false)
                }
            }

            if showsTerminalBadge, let status {
                terminalBadge(for: status)
                    .offset(x: 2, y: 2)
            } else if let dotColor = statusDotColor {
                let dotSize = max(7, size * 0.34)
                Circle()
                    .fill(dotColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(Circle().stroke(palette.canvas, lineWidth: 1.25))
            }
        }
        .frame(width: size, height: size)

        if let label = accessibilityLabelText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !label.isEmpty {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
        } else {
            content
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private func portraitContent(
        asset: OrbitSubagentAvatarAsset,
        safeScale: CGFloat,
        motionMode: OrbitSubagentAvatarMotionMode?
    ) -> some View {
        #if canImport(AppKit) || canImport(UIKit)
        if let motionMode {
            OrbitAnimatedAvatarRepresentable(
                asset: asset,
                size: size,
                displayScale: safeScale,
                isDark: palette.isDark,
                motionMode: motionMode
            )
            .frame(width: size, height: size)
        } else {
            staticPortrait(asset: asset, safeScale: safeScale)
        }
        #else
        staticPortrait(asset: asset, safeScale: safeScale)
        #endif
    }

    @ViewBuilder
    private func staticPortrait(
        asset: OrbitSubagentAvatarAsset,
        safeScale: CGFloat
    ) -> some View {
        if let cgImage = OrbitAvatarRasterizer.shared.cgImage(
            for: asset,
            size: size,
            displayScale: safeScale,
            isDark: palette.isDark
        ) {
            Image(decorative: cgImage, scale: safeScale)
                .resizable()
                .frame(width: size, height: size)
        } else {
            let bgHex = palette.isDark ? asset.darkBgHex : asset.lightBgHex
            let cachedPaths = OrbitAvatarRasterizer.shared.cachedPaths(for: asset)
            Canvas { context, canvasSize in
                let scale = min(canvasSize.width, canvasSize.height) / 64.0
                context.scaleBy(x: scale, y: scale)
                for (layer, cgPath) in zip(asset.layers, cachedPaths) {
                    context.fill(
                        Path(cgPath),
                        with: .color(Color(hex: layer.fillHex).opacity(layer.opacity))
                    )
                }
            }
            .frame(width: size, height: size)
            .background(Color(hex: bgHex), in: Circle())
            .clipShape(Circle())
        }
    }

    @ViewBuilder
    private func terminalBadge(for status: OrbitSubagentAvatarStatus) -> some View {
        let badgeSize: CGFloat = size >= 28 ? 11 : 10
        let symbolName = status == .completed ? "checkmark" : "xmark"
        let fillColor: Color = {
            switch status {
            case .completed:
                return palette.direct
            case .failed:
                return palette.danger
            case .canceled, .idle, .running, .awaitingPermission:
                return palette.fgMuted
            }
        }()

        ZStack {
            Circle()
                .fill(fillColor)
            Image(systemName: symbolName)
                .font(.system(size: badgeSize * 0.56, weight: .bold))
                .foregroundStyle(Color.white)
        }
        .frame(width: badgeSize, height: badgeSize)
        .overlay(
            Circle()
                .stroke(palette.canvas, lineWidth: 1.5)
        )
        .allowsHitTesting(false)
    }
}
