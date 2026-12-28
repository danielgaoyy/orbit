import AppKit
import Observation
import os
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native macOS Chrome Primitives

/// Crisp `0.5pt` retina specular divider matching dark obsidian glass & Alabaster light chrome.
struct OrbitMacHairline: View {
    var axis: Axis = .horizontal
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        Rectangle()
            .fill(palette.hairline)
            .frame(
                width: axis == .vertical ? 0.5 : nil,
                height: axis == .horizontal ? 0.5 : nil
            )
    }
}

/// Calm hover-responsive pointer pill button for macOS toolbars, cards, and inspector controls.
struct OrbitMacPillButton: View {
    let title: String
    var systemImage: String? = nil
    var isProminent: Bool = false
    var tint: Color? = nil
    let action: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 12, weight: isProminent ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, isProminent ? 12 : 10)
            .frame(height: 26)
            .background(backgroundColor, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: 0.5)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            isHovered = hovering
        }
    }

    private var foregroundColor: Color {
        if isProminent {
            return palette.onPrimary
        }
        return tint ?? (isHovered ? palette.fgPrimary : palette.fgSecondary)
    }

    private var backgroundColor: Color {
        if isProminent {
            return (tint ?? palette.primary).opacity(isHovered ? 0.88 : 1.0)
        }
        return isHovered ? palette.activeRowFill : palette.subtleFill
    }

    private var borderColor: Color {
        Color.clear
    }
}

/// Restrained macOS 26 capsule primary button style replacing loud rectangular `.borderedProminent`
/// buttons across modals, settings, review sheets, and workbench actions.
struct OrbitMacProminentCapsuleButtonStyle: ButtonStyle {
    var tint: Color? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let baseFill = tint ?? palette.primary
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(isEnabled ? palette.onPrimary : palette.fgFaint)
            .padding(.horizontal, 12)
            .frame(minHeight: 26)
            .background(
                Capsule().fill(
                    isEnabled
                        ? baseFill.opacity(configuration.isPressed ? 0.78 : 1.0)
                        : palette.subtleFill
                )
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Single-layer restrained grouped surface card matching native macOS 26 Tahoe aesthetics
/// (whisper-quiet translucent fill + featherlight hairline, zero heavy gradient box borders).
struct OrbitMacSurfaceCard<Content: View>: View {
    var cornerRadius: CGFloat = 12
    var fill: Color? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        let defaultFill = palette.isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.028)
        let rimColor = palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)
        content()
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fill ?? defaultFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(rimColor, lineWidth: 0.5)
            )
    }
}

/// Converts `OrbitPalette` colors cleanly to `NSColor` for AppKit CoreText / CALayer surfaces,
/// backed by a bounded thread-safe `NSCache` so syntax-highlighted tokens hit in O(1) with zero
/// parsing and zero full-wipe cache cliff under pressure.
private final class OrbitHexColorCacheBox: @unchecked Sendable {
    let cache: NSCache<NSString, NSColor> = {
        let c = NSCache<NSString, NSColor>()
        c.countLimit = 512
        return c
    }()
}

private enum OrbitHexColorCache {
    private static let box = OrbitHexColorCacheBox()

    static func baseColor(for hex: String) -> NSColor? {
        let key = hex as NSString
        if let cached = box.cache.object(forKey: key) {
            return cached
        }
        guard let parsed = OrbitTimeLogic.parseHexColor(hex) else {
            return nil
        }
        let color = NSColor(
            srgbRed: CGFloat(parsed.red),
            green: CGFloat(parsed.green),
            blue: CGFloat(parsed.blue),
            alpha: CGFloat(parsed.alpha)
        )
        box.cache.setObject(color, forKey: key)
        return color
    }
}

/// Shared AppKit occlusion & app-hide tracker so periodic Stage timers (`OrbitStageRelativeClock`,
/// `OrbitMacLiveElapsedLabel`, stall polling, failover polling, and `.pulse` animations) pause
/// automatically whenever the app is hidden, minimized, or completely occluded by another Space.
@MainActor
@Observable
final class OrbitMacAppVisibilityState {
    static let shared = OrbitMacAppVisibilityState()

    private(set) var isVisible: Bool = true

    @ObservationIgnored private var observerTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var listeners: [ObjectIdentifier: @MainActor (Bool) -> Void] = [:]

    private init() {
        installObservers()
        recompute()
    }

    func addListener(_ owner: AnyObject, handler: @escaping @MainActor (Bool) -> Void) {
        listeners[ObjectIdentifier(owner)] = handler
    }

    func removeListener(_ owner: AnyObject) {
        listeners.removeValue(forKey: ObjectIdentifier(owner))
    }

    private func installObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.willCloseNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recompute()
                }
            }
            observerTokens.append(token)
        }
    }

    func recompute() {
        guard let app = NSApp else {
            update(true)
            return
        }
        if app.isHidden {
            update(false)
            return
        }
        // Exclude invisible offscreen helper windows (e.g. WebKit snapshotter at alphaValue 0.004).
        let interactiveWindows = app.windows.filter { window in
            window.alphaValue > 0.05 && (window.canBecomeKey || window.isMiniaturized)
        }
        if interactiveWindows.isEmpty {
            // All interactive windows closed (tray-only mode): pause all visibility-gated timers & animations.
            update(false)
            return
        }
        let anyVisible = interactiveWindows.contains { window in
            window.isVisible
                && !window.isMiniaturized
                && window.occlusionState.contains(.visible)
        }
        update(anyVisible)
    }

    private func update(_ next: Bool) {
        guard isVisible != next else { return }
        isVisible = next
        for handler in listeners.values {
            handler(next)
        }
    }
}

extension NSColor {
    static func orbitHex(_ hex: String, alpha: CGFloat = 1.0) -> NSColor {
        guard let base = OrbitHexColorCache.baseColor(for: hex) else {
            return .labelColor
        }
        if abs(alpha - 1.0) < 0.001 {
            return base
        }
        return base.withAlphaComponent(base.alphaComponent * alpha)
    }

    /// Resolves a syntax token's foreground `NSColor` in `O(1)` using packed `0x01RRGGBB` integers
    /// (`fgRgb` / `lightFgRgb`), falling back to `orbitHex` only when `rgb == 0`.
    @inline(__always)
    static func orbitTokenColor(
        _ token: FfiHighlightedToken,
        isDark: Bool,
        fallback: NSColor = .labelColor
    ) -> NSColor {
        let rgb = isDark ? token.fgRgb : (token.lightFgRgb != 0 ? token.lightFgRgb : token.fgRgb)
        if rgb != 0, let fast = OrbitSyntaxHighlightRenderer.packedRgbNSColor(rgb) {
            return fast
        }
        let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
        guard !hex.isEmpty, let base = OrbitHexColorCache.baseColor(for: hex) else {
            return fallback
        }
        return base
    }
}

/// Groups adjacent macOS 26+ Liquid Glass floating cards (e.g., pending approval cards + Composer bar)
/// inside a single `GlassEffectContainer` compositing pass for unified refraction and higher 120Hz FPS.
struct OrbitLiquidGlassGroup<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private struct OrbitLiquidGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let fallbackShadowRadius: CGFloat
    let fallbackShadowY: CGFloat
    let fallbackShadowOpacity: Double
    let fallbackBorderOpacity: Double

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered: Bool = false

    func body(content: Content) -> some View {
        let showHover = interactive && isHovered && isEnabled
        let hoverFill = colorScheme == .dark
            ? Color.white.opacity(showHover ? 0.085 : 0.0)
            : Color.black.opacity(showHover ? 0.045 : 0.0)
        let hoverRim = colorScheme == .dark
            ? Color.white.opacity(showHover ? 0.22 : 0.0)
            : Color.white.opacity(showHover ? 0.55 : 0.0)

        let base: AnyView = {
            if #available(macOS 26.0, *) {
                return AnyView(
                    content
                        .overlay {
                            if interactive {
                                shape
                                    .fill(hoverFill)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            if interactive {
                                shape
                                    .strokeBorder(hoverRim, lineWidth: 0.75)
                                    .allowsHitTesting(false)
                            }
                        }
                        .contentShape(shape)
                        .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
                )
            } else {
                let borderOpacity = showHover ? min(0.92, fallbackBorderOpacity + 0.26) : fallbackBorderOpacity
                return AnyView(
                    content
                        .background(
                            shape
                                .fill(.regularMaterial)
                                .shadow(
                                    color: Color.black.opacity(fallbackShadowOpacity),
                                    radius: fallbackShadowRadius,
                                    x: 0,
                                    y: fallbackShadowY
                                )
                        )
                        .overlay {
                            if interactive {
                                shape
                                    .fill(hoverFill)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay(
                            shape
                                .strokeBorder(Color(nsColor: .separatorColor).opacity(borderOpacity), lineWidth: 0.5)
                                .allowsHitTesting(false)
                        )
                        .contentShape(shape)
                )
            }
        }()

        if interactive {
            base
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: showHover)
                .onHover { hovering in
                    if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                        return
                    }
                    if isHovered != hovering {
                        isHovered = hovering
                    }
                }
                .onDisappear {
                    isHovered = false
                }
        } else {
            base
        }
    }
}

extension View {
    /// Applies native macOS 26+ Liquid Glass (`glassEffect`) for floating surfaces such as the
    /// Composer, autocomplete popover, and floating approval cards, with a unified interactive
    /// hover specular/tint overlay when `interactive == true` (single-action glass controls only).
    /// Multi-button bars and card containers should pass `interactive: false`.
    func orbitLiquidGlassSurface(cornerRadius: CGFloat = 20, interactive: Bool = false) -> some View {
        modifier(
            OrbitLiquidGlassSurfaceModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                interactive: interactive,
                fallbackShadowRadius: 14,
                fallbackShadowY: 6,
                fallbackShadowOpacity: 0.16,
                fallbackBorderOpacity: 0.65
            )
        )
    }

    /// Applies native macOS 26+ Liquid Glass (`glassEffect(..., in: Capsule())`) for pill buttons
    /// and floating capsules, with a unified hover specular/tint overlay when `interactive == true`.
    func orbitLiquidGlassCapsule(interactive: Bool = true) -> some View {
        modifier(
            OrbitLiquidGlassSurfaceModifier(
                shape: Capsule(),
                interactive: interactive,
                fallbackShadowRadius: 6,
                fallbackShadowY: 2,
                fallbackShadowOpacity: 0.10,
                fallbackBorderOpacity: 0.60
            )
        )
    }

    /// Applies native macOS 26+ Liquid Glass (`glassEffect(..., in: Circle())`) for circular
    /// icon buttons (such as Jump to latest), sharing the exact same hover/press contract.
    func orbitLiquidGlassCircle(interactive: Bool = true) -> some View {
        modifier(
            OrbitLiquidGlassSurfaceModifier(
                shape: Circle(),
                interactive: interactive,
                fallbackShadowRadius: 6,
                fallbackShadowY: 2,
                fallbackShadowOpacity: 0.14,
                fallbackBorderOpacity: 0.60
            )
        )
    }

    /// Applies macOS 26+ soft scroll-edge feathering inside Liquid Glass panels so scrolled rows
    /// dissolve smoothly beneath sticky headers and curved glass bezels.
    @ViewBuilder
    func orbitGlassScrollEdgeEffect(_ edges: Edge.Set = .vertical) -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: edges)
        } else {
            self
        }
    }

    /// Native vibrant interactive row surface for controls sitting inside Liquid Glass containers.
    func orbitGlassRowSurface(
        isSelected: Bool,
        isHovered: Bool,
        isPressed: Bool = false,
        cornerRadius: CGFloat = 10
    ) -> some View {
        modifier(
            OrbitMacGlassRowSurfaceModifier(
                isSelected: isSelected,
                isHovered: isHovered,
                isPressed: isPressed,
                cornerRadius: cornerRadius
            )
        )
    }
}

/// Official AppKit macOS 14+ / macOS 26+ Liquid Glass adaptive vibrancy color tokens so text,
/// separators, badges, and nested subcards inside Liquid Glass panels adapt to live backdrop
/// luminance with zero opaque rectangles.
enum OrbitMacGlassVibrancy {
    static var primaryLabel: Color { Color(nsColor: .labelColor) }
    static var secondaryLabel: Color { Color(nsColor: .secondaryLabelColor) }
    static var tertiaryLabel: Color { Color(nsColor: .tertiaryLabelColor) }
    static var quaternaryLabel: Color { Color(nsColor: .quaternaryLabelColor) }

    static var selectedFill: Color { Color(nsColor: .systemFill) }
    static var pressedFill: Color { Color(nsColor: .secondarySystemFill) }
    static var hoverFill: Color { Color(nsColor: .tertiarySystemFill) }
    static var subtlePillFill: Color { Color(nsColor: .quaternarySystemFill) }
    static var separator: Color { Color(nsColor: .separatorColor).opacity(0.55) }
    static var subtleBorder: Color { Color(nsColor: .separatorColor).opacity(0.45) }

    /// Translucent elevated subcard well (e.g. Briefing Decision cards) that lifts cleanly off
    /// Liquid Glass in both Light and Dark mode without stamping an opaque rectangle.
    static func elevatedSubcardFill(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.065) : Color.white.opacity(0.54)
    }
}

/// Inset-friendly `0.5pt` vibrant separator designed for Liquid Glass floating panels so rules
/// never cut through the curved outer refractive bezel.
struct OrbitMacGlassSeparator: View {
    var horizontalInset: CGFloat = 12

    var body: some View {
        Rectangle()
            .fill(OrbitMacGlassVibrancy.separator)
            .frame(height: 0.5)
            .padding(.horizontal, horizontalInset)
    }
}

private struct OrbitMacGlassRowSurfaceModifier: ViewModifier {
    let isSelected: Bool
    let isHovered: Bool
    let isPressed: Bool
    var cornerRadius: CGFloat = 10

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let visualState: Int = {
            if isSelected {
                return isPressed ? 4 : 3
            }
            if isPressed { return 2 }
            if isHovered { return 1 }
            return 0
        }()
        let baseFill: Color = {
            switch visualState {
            case 4, 3: return OrbitMacGlassVibrancy.selectedFill
            case 2: return OrbitMacGlassVibrancy.pressedFill
            case 1: return OrbitMacGlassVibrancy.hoverFill
            default: return Color.clear
            }
        }()

        content
            .background(
                ZStack {
                    shape.fill(baseFill)
                    if visualState == 4 {
                        shape.fill(OrbitMacGlassVibrancy.subtlePillFill)
                    }
                }
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: visualState)
            )
            .contentShape(shape)
    }
}

/// Tactile, scroll-safe interactive row button style for Liquid Glass cards (Overview & Briefing).
struct OrbitMacGlassRowButtonStyle: ButtonStyle {
    var isSelected: Bool = false
    var isEnabled: Bool = true
    var cornerRadius: CGFloat = 10
    var externalHovered: Bool? = nil

    func makeBody(configuration: Configuration) -> some View {
        OrbitMacGlassRowButtonBody(
            configuration: configuration,
            isSelected: isSelected,
            isEnabled: isEnabled,
            cornerRadius: cornerRadius,
            externalHovered: externalHovered
        )
    }
}

private struct OrbitMacGlassRowButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isSelected: Bool
    let isEnabled: Bool
    let cornerRadius: CGFloat
    let externalHovered: Bool?

    @State private var localHovered: Bool = false

    var body: some View {
        let effectiveHover = isEnabled && (externalHovered ?? localHovered)
        let effectivePressed = isEnabled && configuration.isPressed
        Group {
            if externalHovered != nil {
                configuration.label
                    .orbitGlassRowSurface(
                        isSelected: isSelected,
                        isHovered: effectiveHover,
                        isPressed: effectivePressed,
                        cornerRadius: cornerRadius
                    )
            } else {
                configuration.label
                    .orbitGlassRowSurface(
                        isSelected: isSelected,
                        isHovered: effectiveHover,
                        isPressed: effectivePressed,
                        cornerRadius: cornerRadius
                    )
                    .onHover { hovering in
                        if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                            return
                        }
                        if localHovered != hovering {
                            localHovered = hovering
                        }
                    }
            }
        }
    }
}

// MARK: - Canonical Layout-Participating Collapsible Disclosure Container (120Hz, Zero Downward Jump)

enum OrbitMacDisclosureAnchor: Equatable, Sendable {
    /// Pins content to `bounds.minY` so top-anchored disclosures (Stage steps, Overview, Briefing)
    /// stay motionless while the bottom clip edge rises cleanly upward on collapse.
    case top
    /// Pins content to `bounds.maxY` so bottom-docked shelves (Plan / Goal shelves above Composer)
    /// keep checklist rows motionless in screen space while the header glides smoothly down.
    case bottom
}

enum OrbitMacDisclosureMotion {
    /// Exact match to Tauri Desktop `CollapsibleContent` (`180ms cubic-bezier(0.32, 0.72, 0, 1)`):
    /// monotonic deceleration with zero spring overshoot.
    static let curve: Animation = .timingCurve(0.32, 0.72, 0.0, 1.0, duration: 0.18)
}

/// Animatable, layout-participating vertical reveal (`progress` 0 <-> 1) for macOS disclosures.
/// Deterministic eager adaptive multi-column grid `Layout` for use inside `ScrollView -> VStack`
/// or `LazyVStack` containers where SwiftUI's `LazyVGrid` can miscalculate content heights or
/// degrade scrolling stability. Computes exact column count and uniform row heights eagerly.
struct OrbitMacAdaptiveGridLayout: Layout {
    var minItemWidth: CGFloat
    var maxColumns: Int? = nil
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    static func columnCount(
        availableWidth: CGFloat,
        minItemWidth: CGFloat,
        horizontalSpacing: CGFloat,
        maxColumns: Int?
    ) -> Int {
        guard availableWidth.isFinite, availableWidth > 0, minItemWidth.isFinite, minItemWidth > 0 else { return 1 }
        let safeSpacing = horizontalSpacing.isFinite ? max(0, horizontalSpacing) : 0
        let upperCap = max(1, maxColumns ?? 64)
        let denominator = minItemWidth + safeSpacing
        guard denominator.isFinite, denominator > 0 else { return 1 }
        let quotient = floor((availableWidth + safeSpacing) / denominator)
        guard quotient.isFinite, quotient >= 1 else { return 1 }
        let capped = min(CGFloat(upperCap), quotient)
        return max(1, Int(capped))
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let availableWidth = proposal.width ?? minItemWidth
        let cols = Self.columnCount(
            availableWidth: availableWidth,
            minItemWidth: minItemWidth,
            horizontalSpacing: horizontalSpacing,
            maxColumns: maxColumns
        )
        let totalSpacingX = horizontalSpacing * CGFloat(max(0, cols - 1))
        let colWidth = availableWidth.isFinite && availableWidth > 0
            ? max(1, (availableWidth - totalSpacingX) / CGFloat(cols))
            : minItemWidth
        let cellProposal = ProposedViewSize(width: colWidth, height: nil)

        var totalHeight: CGFloat = 0
        var rowIndex = 0
        var idx = 0
        while idx < subviews.count {
            let rowEnd = min(idx + cols, subviews.count)
            var rowHeight: CGFloat = 0
            for j in idx..<rowEnd {
                let sz = subviews[j].sizeThatFits(cellProposal)
                if sz.height > rowHeight { rowHeight = sz.height }
            }
            if rowIndex > 0 { totalHeight += verticalSpacing }
            totalHeight += rowHeight
            rowIndex += 1
            idx = rowEnd
        }
        let resolvedWidth = availableWidth.isFinite && availableWidth > 0
            ? availableWidth
            : (colWidth * CGFloat(cols) + totalSpacingX)
        return CGSize(width: resolvedWidth, height: totalHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let safeSpacingX = horizontalSpacing.isFinite ? max(0, horizontalSpacing) : 0
        let safeSpacingY = verticalSpacing.isFinite ? max(0, verticalSpacing) : 0
        let rawAvailable: CGFloat = (bounds.width.isFinite && bounds.width > 0)
            ? bounds.width
            : ((proposal.width?.isFinite == true && (proposal.width ?? 0) > 0) ? (proposal.width ?? minItemWidth) : minItemWidth)
        let cols = Self.columnCount(
            availableWidth: rawAvailable,
            minItemWidth: minItemWidth,
            horizontalSpacing: safeSpacingX,
            maxColumns: maxColumns
        )
        let totalSpacingX = safeSpacingX * CGFloat(max(0, cols - 1))
        let colWidth = max(1, (rawAvailable - totalSpacingX) / CGFloat(cols))
        let cellProposal = ProposedViewSize(width: colWidth, height: nil)

        var y = bounds.minY
        var idx = 0
        while idx < subviews.count {
            let rowEnd = min(idx + cols, subviews.count)
            var rowHeight: CGFloat = 0
            for j in idx..<rowEnd {
                let sz = subviews[j].sizeThatFits(cellProposal)
                if sz.height > rowHeight { rowHeight = sz.height }
            }
            let uniformProposal = ProposedViewSize(width: colWidth, height: rowHeight)
            for col in 0..<(rowEnd - idx) {
                let x = bounds.minX + CGFloat(col) * (colWidth + safeSpacingX)
                subviews[idx + col].place(
                    at: CGPoint(x: x, y: y),
                    anchor: .topLeading,
                    proposal: uniformProposal
                )
            }
            y += rowHeight + safeSpacingY
            idx = rowEnd
        }
    }
}

/// Mirrors Tauri `CollapsibleContent` (`overflow-hidden transition-[height,opacity] 180ms --ease-panel`)
/// by interpolating live `sizeThatFits` height every frame so sibling content moves in lockstep
/// without Frame-0 layout snaps, detached transition ghosts, or downward content drift.
struct OrbitMacTopAnchoredDisclosureLayout: Layout {
    var progress: CGFloat
    var anchor: OrbitMacDisclosureAnchor = .top

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    struct Cache {
        var lastWidthKey: CGFloat?
        var naturalSize: CGSize = .zero
        var hasMeasured: Bool = false
    }

    init(progress: CGFloat, anchor: OrbitMacDisclosureAnchor = .top) {
        self.progress = progress
        self.anchor = anchor
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.hasMeasured = false
    }

    private static func normalizedWidthKey(_ width: CGFloat?) -> CGFloat? {
        width.flatMap { $0.isFinite ? ($0 * 2).rounded() / 2 : nil }
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let clamped = max(0, min(1, progress))
        // Always measure fresh in `sizeThatFits` so nested disclosure expansions/collapses
        // immediately update ancestor disclosure height without stale cached geometry.
        let measured = child.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        cache.lastWidthKey = Self.normalizedWidthKey(proposal.width)
        cache.naturalSize = measured
        cache.hasMeasured = true
        let resolvedWidth: CGFloat = {
            if let proposedWidth = proposal.width, proposedWidth.isFinite {
                return min(measured.width, proposedWidth)
            }
            return measured.width
        }()
        if clamped >= 1 {
            return CGSize(width: resolvedWidth, height: measured.height)
        }
        return CGSize(width: resolvedWidth, height: measured.height * clamped)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard let child = subviews.first else { return }
        let clamped = max(0, min(1, progress))
        let widthProposal = bounds.width > 0 ? bounds.width : proposal.width
        let placementPoint: CGPoint
        let unitAnchor: UnitPoint
        switch anchor {
        case .top:
            placementPoint = CGPoint(x: bounds.minX, y: bounds.minY)
            unitAnchor = .topLeading
        case .bottom:
            placementPoint = CGPoint(x: bounds.minX, y: bounds.maxY)
            unitAnchor = .bottomLeading
        }

        if clamped >= 1 {
            let targetHeight: CGFloat? = bounds.height > 0 ? bounds.height : nil
            child.place(
                at: placementPoint,
                anchor: unitAnchor,
                proposal: ProposedViewSize(width: widthProposal, height: targetHeight)
            )
            return
        }
        let widthKey = Self.normalizedWidthKey(widthProposal)
        let natural: CGSize
        if cache.hasMeasured, cache.lastWidthKey == widthKey {
            natural = cache.naturalSize
        } else {
            natural = child.sizeThatFits(ProposedViewSize(width: widthProposal, height: nil))
            cache.lastWidthKey = widthKey
            cache.naturalSize = natural
            cache.hasMeasured = true
        }
        child.place(
            at: placementPoint,
            anchor: unitAnchor,
            proposal: ProposedViewSize(width: widthProposal, height: natural.height)
        )
    }
}

/// Shared collapsible region that keeps an `Animatable` layout node mounted across expand/collapse
/// so SwiftUI animates live container height every frame (`0 <-> naturalHeight`), then lazily
/// unmounts heavy child subtrees once collapse finishes (interruptible mid-flight).
struct OrbitMacCollapsibleRegion<Content: View>: View {
    let isExpanded: Bool
    var anchor: OrbitMacDisclosureAnchor = .top
    var animation: Animation = OrbitMacDisclosureMotion.curve
    var resetIdentity: AnyHashable? = nil
    var showTopHairline: Bool = false
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shouldMount: Bool
    @State private var progress: CGFloat
    @State private var animationGeneration: UInt64 = 0
    @State private var lastAppliedResetIdentity: AnyHashable?

    init(
        isExpanded: Bool,
        anchor: OrbitMacDisclosureAnchor = .top,
        animation: Animation = OrbitMacDisclosureMotion.curve,
        resetIdentity: AnyHashable? = nil,
        showTopHairline: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.anchor = anchor
        self.animation = animation
        self.resetIdentity = resetIdentity
        self.showTopHairline = showTopHairline
        self.content = content
        _shouldMount = State(initialValue: isExpanded)
        _progress = State(initialValue: isExpanded ? 1 : 0)
        _lastAppliedResetIdentity = State(initialValue: resetIdentity)
    }

    var body: some View {
        OrbitMacTopAnchoredDisclosureLayout(progress: progress, anchor: anchor) {
            if shouldMount {
                content()
            } else {
                Color.clear
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
        }
        .clipped()
        .overlay(alignment: .top) {
            if showTopHairline && (shouldMount || progress > 0) {
                OrbitMacHairline()
                    .opacity(progress >= 1 ? 1.0 : Double(max(0, min(1, progress * 1.4))))
            }
        }
        .contentShape(Rectangle())
        .opacity(progress >= 1 ? 1.0 : Double(max(0, min(1, progress))))
        .allowsHitTesting(isExpanded && progress > 0.95)
        .accessibilityHidden(!isExpanded)
        .onChange(of: resetIdentity) { _, nextReset in
            snapWithoutAnimation(toExpanded: isExpanded, resetIdentity: nextReset)
        }
        .onChange(of: isExpanded) { _, expanded in
            if resetIdentity != lastAppliedResetIdentity {
                snapWithoutAnimation(toExpanded: expanded, resetIdentity: resetIdentity)
            } else {
                animate(toExpanded: expanded)
            }
        }
    }

    private func snapWithoutAnimation(toExpanded expanded: Bool, resetIdentity nextReset: AnyHashable?) {
        lastAppliedResetIdentity = nextReset
        animationGeneration &+= 1
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            shouldMount = expanded
            progress = expanded ? 1 : 0
        }
    }

    private func animate(toExpanded expanded: Bool) {
        animationGeneration &+= 1
        let token = animationGeneration

        if reduceMotion {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                shouldMount = expanded
                progress = expanded ? 1 : 0
            }
            return
        }

        if expanded {
            if !shouldMount {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    shouldMount = true
                }
            }
            withAnimation(animation) {
                progress = 1
            }
        } else {
            guard shouldMount else {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    progress = 0
                }
                return
            }
            withAnimation(animation) {
                progress = 0
            } completion: {
                guard animationGeneration == token, !isExpanded else { return }
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    shouldMount = false
                }
            }
        }
    }
}

// MARK: - Linear-Grade Pointer Cursor, Tactile Button, Kbd Badge & Floating Shortcut Tooltip

/// Tactile plain button style providing crisp sub-100ms press attenuation without distorting layout.
struct OrbitMacTactilePlainButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.72 : 1.0)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

/// Safe pointing-hand cursor modifier: uses macOS 15+ native `.pointerStyle(.link)` (zero cursor stack
/// leakage across scroll views & sheets) with a balanced `NSCursor.pointingHand` fallback on macOS 14.
private struct OrbitMacPointingHandCursorModifier: ViewModifier {
    let enabled: Bool
    @State private var isPushed: Bool = false

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            if enabled {
                content.pointerStyle(.link)
            } else {
                content
            }
        } else {
            content
                .onHover { hovering in
                    let shouldPush = enabled && hovering
                    if shouldPush && !isPushed {
                        NSCursor.pointingHand.push()
                        isPushed = true
                    } else if !shouldPush && isPushed {
                        NSCursor.pop()
                        isPushed = false
                    }
                }
                .onChange(of: enabled) { _, nowEnabled in
                    if !nowEnabled && isPushed {
                        NSCursor.pop()
                        isPushed = false
                    }
                }
                .onDisappear {
                    if isPushed {
                        NSCursor.pop()
                        isPushed = false
                    }
                }
        }
    }
}

/// Safe grab / grabbing cursor modifier for draggable reorder rows: uses macOS 15+ native
/// `.pointerStyle(.grabIdle / .grabActive)` with balanced `NSCursor.openHand` / `closedHand` fallback on macOS 14.
private struct OrbitMacGrabCursorModifier: ViewModifier {
    let enabled: Bool
    let isDragging: Bool
    @State private var isHovered: Bool = false
    @State private var pushedCursor: NSCursor? = nil

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            if enabled {
                content.pointerStyle(isDragging ? .grabActive : .grabIdle)
            } else {
                content
            }
        } else {
            content
                .onHover { hovering in
                    isHovered = hovering
                    syncFallbackCursor()
                }
                .onChange(of: enabled) { _, _ in
                    syncFallbackCursor()
                }
                .onChange(of: isDragging) { _, _ in
                    syncFallbackCursor()
                }
                .onDisappear {
                    if pushedCursor != nil {
                        NSCursor.pop()
                        pushedCursor = nil
                    }
                }
        }
    }

    private func syncFallbackCursor() {
        let desired: NSCursor? = {
            guard enabled else { return nil }
            if isDragging { return .closedHand }
            if isHovered { return .openHand }
            return nil
        }()
        if desired === pushedCursor { return }
        if pushedCursor != nil {
            NSCursor.pop()
            pushedCursor = nil
        }
        if let desired {
            desired.push()
            pushedCursor = desired
        }
    }
}

extension View {
    func orbitPointingHandCursor(_ enabled: Bool = true) -> some View {
        modifier(OrbitMacPointingHandCursorModifier(enabled: enabled))
    }

    func orbitGrabCursor(enabled: Bool = true, isDragging: Bool = false) -> some View {
        modifier(OrbitMacGrabCursorModifier(enabled: enabled, isDragging: isDragging))
    }
}

/// Linear-style crisp keycap chip (`⌘`, `K`, `Esc`, `↵`) for command palette footers, empty states,
/// and floating shortcut tooltips.
struct OrbitMacKbdBadge: View {
    let keys: [String]
    var compact: Bool = false

    @Environment(\.orbitPalette) private var palette

    init(_ shortcut: String, compact: Bool = false) {
        self.keys = Self.tokenize(shortcut)
        self.compact = compact
    }

    init(keys: [String], compact: Bool = false) {
        self.keys = keys
        self.compact = compact
    }

    /// Splits a compact shortcut string like `"⌘⇧T"` or `"Esc"` into discrete keycap glyphs.
    static func tokenize(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.contains(" ") {
            return trimmed.split(separator: " ").map(String.init)
        }
        let multiCharWords = ["Esc", "Tab", "Enter", "Space", "Del", "PgUp", "PgDn"]
        if multiCharWords.contains(where: { trimmed.caseInsensitiveCompare($0) == .orderedSame }) {
            return [trimmed]
        }
        var tokens: [String] = []
        var remainder = ""
        let modifierGlyphs: Set<Character> = ["⌘", "⇧", "⌥", "⌃", "↑", "↓", "←", "→", "↵", "⌫"]
        for ch in trimmed {
            if modifierGlyphs.contains(ch) {
                if !remainder.isEmpty {
                    tokens.append(remainder)
                    remainder = ""
                }
                tokens.append(String(ch))
            } else {
                remainder.append(ch)
            }
        }
        if !remainder.isEmpty {
            tokens.append(remainder)
        }
        return tokens
    }

    var body: some View {
        HStack(spacing: compact ? 2 : 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, key.count == 1 ? (compact ? 4 : 4.5) : (compact ? 5 : 6))
                    .frame(minWidth: compact ? 16 : 18, minHeight: compact ? 16 : 18)
                    .background(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .strokeBorder(palette.isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10), lineWidth: 0.5)
                    )
            }
        }
    }
}

/// Shared hoverable ghost icon/pill button surface with `120ms` ease-out hover lift,
/// tactile press attenuation, and pointing-hand cursor.
struct OrbitMacGhostActionButton<Label: View>: View {
    var isActive: Bool = false
    var activeTint: Color? = nil
    var cornerRadius: CGFloat = 6
    var horizontalPadding: CGFloat = 5
    var minSize: CGSize = CGSize(width: 22, height: 22)
    let action: () -> Void
    @ViewBuilder let label: (_ isHovered: Bool) -> Label

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            label(isHovered)
                .padding(.horizontal, horizontalPadding)
                .frame(minWidth: minSize.width, minHeight: minSize.height)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            isActive
                                ? (activeTint ?? palette.primary).opacity(palette.isDark ? 0.16 : 0.10)
                                : (isHovered ? palette.subtleFill : Color.clear)
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            isHovered = hovering
        }
    }
}
