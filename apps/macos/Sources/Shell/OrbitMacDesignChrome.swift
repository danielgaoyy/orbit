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
        }
        .buttonStyle(.plain)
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
            update(true)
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
}
