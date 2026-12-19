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
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.5)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { hovering in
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
            return (tint ?? palette.primary).opacity(isHovered ? 0.90 : 1.0)
        }
        return isHovered ? palette.subtleFill : Color.clear
    }

    private var borderColor: Color {
        if isProminent {
            return Color.clear
        }
        return isHovered ? palette.borderDefault : palette.hairline
    }
}

/// Raycast-style glass-bordered surface card with subtle top-edge specular rim in dark mode.
struct OrbitMacSurfaceCard<Content: View>: View {
    var cornerRadius: CGFloat = 11
    var fill: Color? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        content()
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fill ?? palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: palette.isDark
                                ? [Color.white.opacity(0.11), Color.white.opacity(0.05)]
                                : [palette.borderDefault, palette.hairline],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.5
                    )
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

extension View {
    /// Applies native macOS 26+ Liquid Glass (`glassEffect`) for floating surfaces such as the
    /// Composer, autocomplete popover, and floating approval cards, with a clean `.regularMaterial`
    /// fallback on macOS 14–15 whose shadow is attached strictly to the backing shape layer
    /// (analytic CoreAnimation shadow — zero offscreen GPU alpha-mask pass over child text/controls).
    @ViewBuilder
    func orbitLiquidGlassSurface(cornerRadius: CGFloat = 20, interactive: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            self
                .background(
                    shape
                        .fill(.regularMaterial)
                        .shadow(color: Color.black.opacity(0.16), radius: 14, x: 0, y: 6)
                )
                .overlay(
                    shape.strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
                )
        }
    }

    /// Applies native macOS 26+ interactive Liquid Glass (`glassEffect(..., in: Capsule())`)
    /// for pill buttons (such as Sidebar footer Settings & Hosts controls), falling back cleanly
    /// to a crisp `.regularMaterial` capsule on macOS 14–15.
    @ViewBuilder
    func orbitLiquidGlassCapsule(interactive: Bool = true) -> some View {
        if #available(macOS 26.0, *) {
            self
                .contentShape(Capsule())
                .glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
        } else {
            self
                .background(
                    Capsule()
                        .fill(.regularMaterial)
                        .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.5)
                )
                .contentShape(Capsule())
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
        if clamped >= 1 {
            return measured
        }
        return CGSize(width: measured.width, height: measured.height * clamped)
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
        .onChange(of: resetIdentity) { _, _ in
            animationGeneration &+= 1
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                shouldMount = isExpanded
                progress = isExpanded ? 1 : 0
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            animate(toExpanded: expanded)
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

    /// Linear-style floating dark/light tooltip displaying a concise action label alongside
    /// structured keycap badges (`⌘K`, `⇧Tab`, etc.) without clipping inside scroll views or stealing focus.
    func orbitKbdTooltip(_ title: String, shortcut: String? = nil) -> some View {
        modifier(OrbitMacKbdTooltipModifier(title: title, shortcut: shortcut))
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
                    .font(.system(size: compact ? 9.5 : 10, weight: .medium, design: .monospaced))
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
        .orbitPointingHandCursor()
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

/// Non-activating AppKit floating panel displaying Linear-style action + keycap tooltips
/// that never clip inside ScrollViews and never steal keyboard focus.
@MainActor
final class OrbitMacKbdTooltipController {
    static let shared = OrbitMacKbdTooltipController()

    private var panel: NSPanel?
    private var showTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var observerTokens: [NSObjectProtocol] = []
    private var activeEventMonitor: Any?

    private init() {
        installDismissalObservers()
    }

    private func installDismissalObservers() {
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSScrollView.willStartLiveScrollNotification,
            NSWindow.willMoveNotification,
            NSWindow.didResizeNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification,
            NSApplication.didResignActiveNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.hide()
                }
            }
            observerTokens.append(token)
        }
    }

    private func installTransientInputMonitorIfNeeded() {
        guard activeEventMonitor == nil else { return }
        activeEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .scrollWheel, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            self?.hide()
            return event
        }
    }

    private func removeTransientInputMonitor() {
        if let monitor = activeEventMonitor {
            NSEvent.removeMonitor(monitor)
            activeEventMonitor = nil
        }
    }

    private struct TooltipContentView: View {
        let title: String
        let shortcut: String?
        let palette: OrbitPalette

        var body: some View {
            HStack(spacing: 7) {
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if let shortcut, !shortcut.isEmpty {
                    OrbitMacKbdBadge(shortcut, compact: true)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(palette.overlay)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(palette.isDark ? 0.42 : 0.14), radius: 10, y: 4)
            .environment(\.orbitPalette, palette)
            .fixedSize()
        }
    }

    func scheduleShow(
        token: UUID,
        title: String,
        shortcut: String?,
        anchorScreenRect: NSRect,
        palette: OrbitPalette
    ) {
        showTask?.cancel()
        activeToken = token
        installTransientInputMonitorIfNeeded()
        showTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 420_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, activeToken == token, NSApp.isActive else { return }
            present(title: title, shortcut: shortcut, anchorScreenRect: anchorScreenRect, palette: palette)
        }
    }

    func hide(token: UUID? = nil) {
        if let token, activeToken != token {
            return
        }
        showTask?.cancel()
        showTask = nil
        activeToken = nil
        removeTransientInputMonitor()
        panel?.orderOut(nil)
    }

    private func present(
        title: String,
        shortcut: String?,
        anchorScreenRect: NSRect,
        palette: OrbitPalette
    ) {
        let hosting = NSHostingView(rootView: TooltipContentView(title: title, shortcut: shortcut, palette: palette))
        let fitting = hosting.fittingSize
        let size = NSSize(width: ceil(fitting.width) + 2, height: ceil(fitting.height) + 2)
        hosting.frame = NSRect(origin: .zero, size: size)

        let tipPanel: NSPanel
        if let existing = panel {
            tipPanel = existing
        } else {
            let created = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = false
            created.ignoresMouseEvents = true
            created.level = .statusBar
            created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            created.hidesOnDeactivate = true
            panel = created
            tipPanel = created
        }

        tipPanel.contentView = hosting
        tipPanel.setContentSize(size)

        let screen = NSScreen.screens.first(where: { $0.frame.intersects(anchorScreenRect) }) ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let gap: CGFloat = 6
        var originX = anchorScreenRect.midX - size.width * 0.5
        originX = max(visibleFrame.minX + 8, min(originX, visibleFrame.maxX - size.width - 8))
        var originY = anchorScreenRect.maxY + gap
        if originY + size.height > visibleFrame.maxY - 8 {
            originY = anchorScreenRect.minY - size.height - gap
        }
        originY = max(visibleFrame.minY + 8, originY)

        tipPanel.setFrameOrigin(NSPoint(x: round(originX), y: round(originY)))
        tipPanel.orderFront(nil)
    }
}

private struct OrbitMacTooltipAnchorReader: NSViewRepresentable {
    let onFrameProvider: (@escaping @MainActor () -> NSRect?) -> Void

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            onFrameProvider { [weak view] in
                guard let view, let window = view.window else { return nil }
                let rectInWindow = view.convert(view.bounds, to: nil)
                return window.convertToScreen(rectInWindow)
            }
        }
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {}
}

private struct OrbitMacKbdTooltipModifier: ViewModifier {
    let title: String
    let shortcut: String?

    @Environment(\.orbitPalette) private var palette
    @State private var token = UUID()
    @State private var screenRectProvider: (@MainActor () -> NSRect?)?

    func body(content: Content) -> some View {
        content
            .background(
                OrbitMacTooltipAnchorReader { provider in
                    screenRectProvider = provider
                }
            )
            .onHover { hovering in
                if hovering, let rect = screenRectProvider?() {
                    OrbitMacKbdTooltipController.shared.scheduleShow(
                        token: token,
                        title: title,
                        shortcut: shortcut,
                        anchorScreenRect: rect,
                        palette: palette
                    )
                } else {
                    OrbitMacKbdTooltipController.shared.hide(token: token)
                }
            }
            .simultaneousGesture(
                TapGesture().onEnded {
                    OrbitMacKbdTooltipController.shared.hide(token: token)
                }
            )
            .onDisappear {
                OrbitMacKbdTooltipController.shared.hide(token: token)
            }
            .accessibilityHint(shortcut.map { "\(title) (\($0))" } ?? title)
    }
}
