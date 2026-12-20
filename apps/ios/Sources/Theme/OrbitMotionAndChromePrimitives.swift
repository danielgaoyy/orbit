import SwiftUI
import UIKit

// MARK: - Canonical Motion Tokens, Semantic Haptics & Disclosure Primitives

public enum OrbitHapticTier: Sendable {
    case light
    case selection
    case action
    case success
    case warning
}

/// Unified semantic haptics helper reusing warm `@MainActor` feedback generators (H-36).
public enum OrbitHaptics {
    @MainActor private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    @MainActor private static let selectionGenerator = UISelectionFeedbackGenerator()
    @MainActor private static let actionGenerator = UIImpactFeedbackGenerator(style: .medium)
    @MainActor private static let notificationGenerator = UINotificationFeedbackGenerator()

    @MainActor
    private static func fireOnMain(_ tier: OrbitHapticTier) {
        switch tier {
        case .light:
            lightGenerator.prepare()
            lightGenerator.impactOccurred()
        case .selection:
            selectionGenerator.prepare()
            selectionGenerator.selectionChanged()
        case .action:
            actionGenerator.prepare()
            actionGenerator.impactOccurred()
        case .success:
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.success)
        case .warning:
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.warning)
        }
    }

    public static func trigger(_ tier: OrbitHapticTier) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                fireOnMain(tier)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    fireOnMain(tier)
                }
            }
        }
    }
}

/// Layout-participating top-anchored vertical reveal (`progress` 0 -> 1).
/// Pins the child's top edge at `bounds.minY` while clipping strictly below, so expanding
/// a collapsible region always exposes the first row/line first and grows downward —
/// even inside bottom-docked cards like Todo List or Goal Shelf.
public struct OrbitTopAnchoredDisclosureLayout: Layout {
    public var progress: CGFloat

    public struct Cache {
        var lastWidthKey: CGFloat?
        var naturalSize: CGSize = .zero
        var hasMeasured: Bool = false
    }

    public init(progress: CGFloat) {
        self.progress = progress
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.hasMeasured = false
    }

    private func resolvedNaturalSize(
        width: CGFloat?,
        child: LayoutSubview,
        cache: inout Cache
    ) -> CGSize {
        let normalizedWidth: CGFloat? = width.flatMap { $0.isFinite ? ($0 * 2).rounded() / 2 : nil }
        if cache.hasMeasured, cache.lastWidthKey == normalizedWidth {
            return cache.naturalSize
        }
        let measured = child.sizeThatFits(ProposedViewSize(width: width, height: nil))
        cache.lastWidthKey = normalizedWidth
        cache.naturalSize = measured
        cache.hasMeasured = true
        return measured
    }

    public func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let clamped = max(0, min(1, progress))
        if clamped >= 1 {
            return resolvedNaturalSize(width: proposal.width, child: child, cache: &cache)
        }
        let natural = resolvedNaturalSize(width: proposal.width, child: child, cache: &cache)
        return CGSize(width: natural.width, height: natural.height * clamped)
    }

    public func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard let child = subviews.first else { return }
        let widthProposal = bounds.width > 0 ? bounds.width : proposal.width
        let natural = resolvedNaturalSize(width: widthProposal, child: child, cache: &cache)
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: widthProposal, height: natural.height)
        )
    }
}

private struct OrbitDisclosureClipShape: Shape {
    var clipTight: Bool

    func path(in rect: CGRect) -> Path {
        Path(clipTight ? rect : rect.insetBy(dx: -64, dy: -64))
    }
}

/// Animatable modifier backing `AnyTransition.orbitDisclosure(reduceMotion:)`.
public struct OrbitTopAnchoredDisclosureModifier: ViewModifier, Animatable {
    public var progress: CGFloat

    public var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    public init(progress: CGFloat) {
        self.progress = progress
    }

    public func body(content: Content) -> some View {
        let clamped = max(0, min(1, progress))
        OrbitTopAnchoredDisclosureLayout(progress: clamped) {
            content
        }
        .clipShape(OrbitDisclosureClipShape(clipTight: clamped < 0.999))
        .opacity(clamped >= 1 ? 1.0 : Double(min(1, clamped * 1.45)))
        .allowsHitTesting(clamped > 0.99)
    }
}

/// Identity-stable handler injected into Stage subtrees so inline disclosure toggles
/// (e.g. long prompt Show more/less, retry notice detail, code/math/diagram toggles)
/// suppress bottom-follow auto-scroll without invalidating `.equatable()` rows.
public struct OrbitManualDisclosureHandler: Equatable {
    private let identity: ObjectIdentifier?
    private let callback: @MainActor (Bool) -> Void

    public static let noop = OrbitManualDisclosureHandler()

    private init() {
        self.identity = nil
        self.callback = { _ in }
    }

    public init(owner: AnyObject, callback: @escaping @MainActor (Bool) -> Void) {
        self.identity = ObjectIdentifier(owner)
        self.callback = callback
    }

    public static func == (lhs: OrbitManualDisclosureHandler, rhs: OrbitManualDisclosureHandler) -> Bool {
        lhs.identity == rhs.identity
    }

    @MainActor
    public func notify(expanding: Bool) {
        callback(expanding)
    }
}

private struct OrbitManualDisclosureHandlerKey: EnvironmentKey {
    static let defaultValue: OrbitManualDisclosureHandler = .noop
}

public extension EnvironmentValues {
    var orbitManualDisclosureHandler: OrbitManualDisclosureHandler {
        get { self[OrbitManualDisclosureHandlerKey.self] }
        set { self[OrbitManualDisclosureHandlerKey.self] = newValue }
    }
}

/// Tracks active regions (such as inline queue drag-to-reorder handles) where window-level
/// drawer edge-pan gestures must yield immediately, even across flattened SwiftUI views.
@MainActor
public final class OrbitDrawerGestureExclusionRegistry {
    public static let shared = OrbitDrawerGestureExclusionRegistry()

    private final class WeakBox {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private var entries: [ObjectIdentifier: WeakBox] = [:]

    private init() {}

    public func register(_ view: UIView) {
        entries[ObjectIdentifier(view)] = WeakBox(view)
    }

    public func unregister(_ view: UIView) {
        entries.removeValue(forKey: ObjectIdentifier(view))
    }

    public func contains(windowPoint: CGPoint, in window: UIWindow) -> Bool {
        var staleKeys: [ObjectIdentifier] = []
        var matched = false
        for (key, box) in entries {
            guard let view = box.view else {
                staleKeys.append(key)
                continue
            }
            guard view.window === window,
                  !view.isHidden,
                  view.alpha > 0.01,
                  view.bounds.width > 0,
                  view.bounds.height > 0 else {
                continue
            }
            let local = view.convert(windowPoint, from: window)
            if view.bounds.contains(local) {
                matched = true
                break
            }
        }
        for key in staleKeys {
            entries.removeValue(forKey: key)
        }
        return matched
    }
}

private struct OrbitDrawerExclusionProbe: UIViewRepresentable {
    let active: Bool

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.isActiveExclusion = active
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.isActiveExclusion = active
        uiView.syncRegistration()
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: ()) {
        uiView.isActiveExclusion = false
        uiView.syncRegistration()
    }

    final class ProbeView: UIView {
        var isActiveExclusion = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            syncRegistration()
        }

        @MainActor
        func syncRegistration() {
            if isActiveExclusion, window != nil {
                OrbitDrawerGestureExclusionRegistry.shared.register(self)
            } else {
                OrbitDrawerGestureExclusionRegistry.shared.unregister(self)
            }
        }
    }
}

public extension View {
    /// Marks this view's screen bounds as excluded from window-level compact drawer pan capture.
    func orbitExcludeFromDrawerSwipe(_ active: Bool = true) -> some View {
        background(OrbitDrawerExclusionProbe(active: active))
    }
}

public extension AnyTransition {
    /// Shared top-anchored vertical reveal transition for all iOS collapsible regions.
    /// Avoids `.move(edge: .top)` reverse-curtain bugs where bottom content slides in before top content.
    static func orbitDisclosure(reduceMotion: Bool, fadeWhenReduced: Bool = false) -> AnyTransition {
        if reduceMotion {
            return fadeWhenReduced ? .opacity : .identity
        }
        return .modifier(
            active: OrbitTopAnchoredDisclosureModifier(progress: 0),
            identity: OrbitTopAnchoredDisclosureModifier(progress: 1)
        )
    }
}

public enum OrbitErrorFormatter {
    public static func humanize(_ error: Error) -> String {
        localizeFallback(OrbitErrorFormattingLogic.humanize(error))
    }

    public static func humanize(_ raw: String) -> String {
        localizeFallback(OrbitErrorFormattingLogic.humanize(raw))
    }

    private static func localizeFallback(_ message: String) -> String {
        switch message {
        case "An unexpected error occurred.":
            return OrbitL10n.tr("An unexpected error occurred.")
        case "Invalid pairing URI. Check the link and try again.":
            return OrbitL10n.tr("Invalid pairing URI. Check the link and try again.")
        case "Host unreachable. Check that the Orbit daemon is running and reachable.":
            return OrbitL10n.tr("Host unreachable. Check that the Orbit daemon is running and reachable.")
        case "Request timed out. Please check your connection and try again.":
            return OrbitL10n.tr("Request timed out. Please check your connection and try again.")
        default:
            return message
        }
    }
}

public struct OrbitHairline: View {
    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    public var axis: Axis = .horizontal

    public init(axis: Axis = .horizontal) {
        self.axis = axis
    }

    public var body: some View {
        let thickness = 1.0 / max(displayScale, 1.0)
        Group {
            if axis == .horizontal {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: thickness)
            } else {
                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: thickness)
            }
        }
        .accessibilityHidden(true)
    }
}

public struct PulsingDotView: View {
    public let color: Color
    public var size: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(color: Color, size: CGFloat = 6) {
        self.color = color
        self.size = size
    }

    private var shouldAnimate: Bool {
        scenePhase == .active && !reduceMotion
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
            let opacity = shouldAnimate
                ? OrbitStageDisclosureScrollLogic.pulseOpacity(
                    at: timeline.date.timeIntervalSinceReferenceDate,
                    halfPeriod: 1.0,
                    minOpacity: 0.38,
                    maxOpacity: 1.0
                )
                : 1.0
            Circle()
                .fill(color)
                .opacity(opacity)
                .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }
}

/// Restrained monochrome pulsing SF Symbol used for live Stage activity rows
/// (e.g., pulsing `brain` for thinking, semantic tool icon while running),
/// mirroring Desktop `ThinkingGlyph` / `TraceIcon` and pausing cleanly when hidden or backgrounded.
public struct OrbitPulsingSymbolView: View {
    public let systemName: String
    public var isActive: Bool = true
    public let color: Color
    public var font: Font = OrbitTypography.iconSmall
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(
        systemName: String,
        isActive: Bool = true,
        color: Color,
        font: Font = OrbitTypography.iconSmall
    ) {
        self.systemName = systemName
        self.isActive = isActive
        self.color = color
        self.font = font
    }

    private var shouldAnimate: Bool {
        isActive && scenePhase == .active && !reduceMotion
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
            let opacity = shouldAnimate
                ? OrbitStageDisclosureScrollLogic.pulseOpacity(
                    at: timeline.date.timeIntervalSinceReferenceDate,
                    halfPeriod: 1.0,
                    minOpacity: 0.36,
                    maxOpacity: 1.0
                )
                : 1.0
            Image(systemName: systemName)
                .font(font)
                .foregroundStyle(color)
                .opacity(opacity)
        }
        .accessibilityHidden(true)
    }
}

/// GPU-composited monochrome text shimmer (`orbit-status-pulse`: `0.92 ↔ 0.48`, `1.8s` full cycle),
/// matching Desktop `@utility shimmer` and pausing automatically when hidden, backgrounded, or
/// under Reduce Motion. Uses `TimelineView` instead of `.repeatForever` SwiftUI animation so
/// `LazyVStack` layout/position updates can never be captured into an infinite bounce.
public struct OrbitStatusPulseModifier: ViewModifier {
    public let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var shouldAnimate: Bool {
        isActive && scenePhase == .active && !reduceMotion
    }

    public func body(content: Content) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
            let opacity: Double = {
                guard isActive else { return 1.0 }
                guard shouldAnimate else { return 0.92 }
                return OrbitStageDisclosureScrollLogic.pulseOpacity(
                    at: timeline.date.timeIntervalSinceReferenceDate,
                    halfPeriod: 0.9,
                    minOpacity: 0.48,
                    maxOpacity: 0.92
                )
            }()
            content.opacity(opacity)
        }
    }
}

public extension View {
    func orbitStatusPulse(isActive: Bool = true) -> some View {
        modifier(OrbitStatusPulseModifier(isActive: isActive))
    }
}

/// Crisp stroke-accurate circular activity indicator honoring `lineWidth` across compact inline
/// diameters (`10–26pt`) and pausing cleanly when backgrounded or under Reduce Motion.
public struct OrbitSpinnerRingView: View {
    public let color: Color
    public var size: CGFloat = 12
    public var lineWidth: CGFloat = 2
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(color: Color, size: CGFloat = 12, lineWidth: CGFloat = 2) {
        self.color = color
        self.size = size
        self.lineWidth = lineWidth
    }

    public var body: some View {
        let shouldAnimate = scenePhase == .active && !reduceMotion
        let strokeWidth = max(1, lineWidth)
        Group {
            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !shouldAnimate)) { timeline in
                    let period = 0.85
                    let progress = timeline.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: period) / period
                    ZStack {
                        Circle()
                            .stroke(color.opacity(0.18), lineWidth: strokeWidth)
                        Circle()
                            .trim(from: 0.06, to: 0.72)
                            .stroke(
                                color,
                                style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                            )
                            .rotationEffect(.degrees(progress * 360.0))
                    }
                    .padding(strokeWidth / 2)
                }
            } else {
                Circle()
                    .stroke(
                        color.opacity(0.72),
                        style: StrokeStyle(
                            lineWidth: strokeWidth,
                            lineCap: .round,
                            dash: [max(2, strokeWidth), max(3, strokeWidth * 2)]
                        )
                    )
                    .padding(strokeWidth / 2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
