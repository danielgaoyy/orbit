import SwiftUI
import UIKit

struct StageComposerHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

@MainActor
public final class OrbitStageDockMetrics: ObservableObject {
    public static let shared = OrbitStageDockMetrics()
    @Published public var bottomDockHeight: CGFloat = 0
    @Published public var topChromeHeight: CGFloat = 0
}

/// Stage avatar rendering uses the generated roster and parser without reparsing paths on scroll.
struct CachedSubagentAvatarView: View {
    let seed: String
    var size: CGFloat = 24
    var assetOverride: OrbitSubagentAvatarAsset? = nil
    var statusDotColor: Color? = nil
    var accessibilityLabelText: String? = nil

    @Environment(\.orbitPalette) private var palette

    @Environment(\.displayScale) private var displayScale

    private final class AvatarCache: @unchecked Sendable {
        private let pathLock = NSLock()
        private var pathsByAssetId: [String: [CGPath]] = [:]
        private let bitmaps: NSCache<NSString, UIImage> = {
            let cache = NSCache<NSString, UIImage>()
            cache.totalCostLimit = 4 * 1024 * 1024
            return cache
        }()

        private func paths(for asset: OrbitSubagentAvatarAsset) -> [CGPath] {
            pathLock.lock()
            defer { pathLock.unlock() }
            if let cached = pathsByAssetId[asset.id] { return cached }
            let paths = asset.layers.map { OrbitSvgPathBuilder.cgPath(from: $0.pathData).cgPath }
            pathsByAssetId[asset.id] = paths
            return paths
        }

        @MainActor
        func bitmap(for asset: OrbitSubagentAvatarAsset, size: CGFloat, displayScale: CGFloat, isDark: Bool) -> UIImage {
            let safeScale = max(displayScale, 1.0)
            let pixels = max(1, Int((size * safeScale).rounded()))
            let key = "\(asset.id):\(pixels):\(isDark ? 1 : 0)" as NSString
            if let cached = bitmaps.object(forKey: key) { return cached }

            let paths = paths(for: asset)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = false
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(pixels), height: CGFloat(pixels)), format: format)
            let image = renderer.image { context in
                let cg = context.cgContext
                let scale = CGFloat(pixels) / 64
                cg.scaleBy(x: scale, y: scale)
                cg.setFillColor(UIColor(Color(hex: isDark ? asset.darkBgHex : asset.lightBgHex)).cgColor)
                cg.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                for (layer, path) in zip(asset.layers, paths) {
                    cg.setFillColor(UIColor(Color(hex: layer.fillHex)).cgColor)
                    cg.setAlpha(CGFloat(layer.opacity))
                    cg.addPath(path)
                    cg.fillPath()
                }
            }
            bitmaps.setObject(image, forKey: key, cost: pixels * pixels * 4)
            return image
        }
    }

    private static let cache = AvatarCache()

    var body: some View {
        let asset = assetOverride ?? OrbitSubagentAvatarRoster.asset(forSeed: seed)
        let avatar = ZStack(alignment: .bottomTrailing) {
            Image(uiImage: Self.cache.bitmap(for: asset, size: size, displayScale: displayScale, isDark: palette.isDark))
                .resizable()
                .frame(width: size, height: size)
                .clipShape(Circle())
                .overlay(Circle().stroke(palette.hairline, lineWidth: 0.75))

            if let statusDotColor {
                let dotSize = max(7, size * 0.34)
                Circle()
                    .fill(statusDotColor)
                    .frame(width: dotSize, height: dotSize)
                    .overlay(Circle().stroke(palette.canvas, lineWidth: 1.25))
            }
        }
        .frame(width: size, height: size)

        if let label = accessibilityLabelText?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            avatar
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
        } else {
            avatar
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Appearance Mode

public enum OrbitAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .system: return OrbitL10n.tr("System")
        case .light: return OrbitL10n.tr("Light")
        case .dark: return OrbitL10n.tr("Dark")
        }
    }

    public var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }

    public static func fromStorage(_ raw: String) -> OrbitAppearanceMode {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "light":
            return .light
        case "dark", "graphite", "oled", "black":
            return .dark
        default:
            return .system
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }

    public func resolvedPalette(systemScheme: ColorScheme) -> OrbitPalette {
        switch self {
        case .light:
            return .light
        case .dark:
            return .graphiteDark
        case .system:
            return systemScheme == .dark ? .graphiteDark : .light
        }
    }
}

// MARK: - Quiet Precision Palette (Aligned 1:1 with Desktop OKLCH 258° Neutral Axis)

public struct OrbitPalette: Equatable, Sendable {
    public let isDark: Bool
    /// `--surface-base` (`#FCFCFE` light / `#17181E` dark)
    public let canvas: Color
    /// Grouped inset page backdrop (`#F1F3F6` light / `#111217` dark) behind raised cards (`#FFFFFF` / `#20222B`)
    public let groupedCanvas: Color
    /// `--surface-recessed` (`#F5F6F8` light / `#121318` dark)
    public let drawer: Color
    /// `--surface-raised` (`#FFFFFF` light / `#20222B` dark)
    public let elevated: Color
    /// `--surface-overlay` (`#FFFFFF` light / `#272A35` dark)
    public let overlay: Color
    /// Recessed code/diff/terminal surface (`#F5F6F8` light / `#121318` dark)
    public let code: Color
    /// `--ink-primary` (`#14161D` light / `#F1F2F7` dark)
    public let fgPrimary: Color
    /// `--ink-secondary` (`#4A5060` light / `#B2B6C7` dark)
    public let fgSecondary: Color
    /// `--ink-tertiary` / `--ink-muted` (`#6E7487` light / `#83889C` dark)
    public let fgMuted: Color
    /// `--ink-faint` (`#969CAE` light / `#5F6477` dark)
    public let fgFaint: Color
    /// `--border-subtle`
    public let hairline: Color
    /// `--border-default`
    public let borderDefault: Color
    /// `--border-strong`
    public let borderStrong: Color
    public let subtleFill: Color
    public let activeRowFill: Color

    // Semantic Accents (Desktop Monochrome Primary + WCAG AA Semantic Signals)
    public let primary: Color
    public let onPrimary: Color
    public let direct: Color
    public let added: Color
    public let relay: Color
    public let warning: Color
    public let danger: Color
    public let removed: Color
    public let accentSky: Color
    public let accentViolet: Color

    /// Alias matching Desktop `--surface-recessed`
    public var recessed: Color { drawer }

    /// Light — Alabaster Paper (OKLCH hue ~258°)
    public static let light = OrbitPalette(
        isDark: false,
        canvas: Color(hex: "#FCFCFE"),
        groupedCanvas: Color(hex: "#F1F3F6"),
        drawer: Color(hex: "#F5F6F8"),
        elevated: Color(hex: "#FFFFFF"),
        overlay: Color(hex: "#FFFFFF"),
        code: Color(hex: "#F5F6F8"),
        fgPrimary: Color(hex: "#14161D"),
        fgSecondary: Color(hex: "#4A5060"),
        fgMuted: Color(hex: "#6E7487"),
        fgFaint: Color(hex: "#969CAE"),
        hairline: Color(hex: "#14161D").opacity(0.08),
        borderDefault: Color(hex: "#14161D").opacity(0.12),
        borderStrong: Color(hex: "#14161D").opacity(0.22),
        subtleFill: Color(hex: "#14161D").opacity(0.05),
        activeRowFill: Color(hex: "#ECEEF3"),
        primary: Color(hex: "#14161D"),
        onPrimary: Color(hex: "#FCFCFE"),
        direct: Color(hex: "#0F7B55"),
        added: Color(hex: "#0F7B55"),
        relay: Color(hex: "#6D28D9"),
        warning: Color(hex: "#B45309"),
        danger: Color(hex: "#C8283B"),
        removed: Color(hex: "#C8283B"),
        accentSky: Color(hex: "#2563EB"),
        accentViolet: Color(hex: "#6D28D9")
    )

    /// Dark — Obsidian Graphite (OKLCH hue ~258°)
    public static let graphiteDark = OrbitPalette(
        isDark: true,
        canvas: Color(hex: "#17181E"),
        groupedCanvas: Color(hex: "#111217"),
        drawer: Color(hex: "#121318"),
        elevated: Color(hex: "#20222B"),
        overlay: Color(hex: "#272A35"),
        code: Color(hex: "#121318"),
        fgPrimary: Color(hex: "#F1F2F7"),
        fgSecondary: Color(hex: "#B2B6C7"),
        fgMuted: Color(hex: "#83889C"),
        fgFaint: Color(hex: "#5F6477"),
        hairline: Color.white.opacity(0.08),
        borderDefault: Color.white.opacity(0.12),
        borderStrong: Color.white.opacity(0.22),
        subtleFill: Color.white.opacity(0.07),
        activeRowFill: Color(hex: "#272A35"),
        primary: Color(hex: "#F1F2F7"),
        onPrimary: Color(hex: "#14161D"),
        direct: Color(hex: "#3ED598"),
        added: Color(hex: "#3ED598"),
        relay: Color(hex: "#A78BFA"),
        warning: Color(hex: "#F5B749"),
        danger: Color(hex: "#F87171"),
        removed: Color(hex: "#F87171"),
        accentSky: Color(hex: "#6FA8FF"),
        accentViolet: Color(hex: "#A78BFA")
    )

    public static let oledPure = OrbitPalette(
        isDark: true,
        canvas: Color(hex: "#000000"),
        groupedCanvas: Color(hex: "#000000"),
        drawer: Color(hex: "#0A0B0F"),
        elevated: Color(hex: "#14161C"),
        overlay: Color(hex: "#1C1F28"),
        code: Color(hex: "#0A0B0F"),
        fgPrimary: Color(hex: "#F1F2F7"),
        fgSecondary: Color(hex: "#B2B6C7"),
        fgMuted: Color(hex: "#83889C"),
        fgFaint: Color(hex: "#5F6477"),
        hairline: Color.white.opacity(0.10),
        borderDefault: Color.white.opacity(0.14),
        borderStrong: Color.white.opacity(0.24),
        subtleFill: Color.white.opacity(0.08),
        activeRowFill: Color.white.opacity(0.10),
        primary: Color(hex: "#F1F2F7"),
        onPrimary: Color(hex: "#000000"),
        direct: Color(hex: "#3ED598"),
        added: Color(hex: "#3ED598"),
        relay: Color(hex: "#A78BFA"),
        warning: Color(hex: "#F5B749"),
        danger: Color(hex: "#F87171"),
        removed: Color(hex: "#F87171"),
        accentSky: Color(hex: "#6FA8FF"),
        accentViolet: Color(hex: "#A78BFA")
    )

    public func connectionColor(_ state: FfiConnectionState) -> Color {
        switch state {
        case .onlineDirect:
            return direct
        case .onlineRelay:
            return relay
        case .connectingDirect, .connectingRelay:
            return warning
        case .disconnected:
            return fgMuted
        }
    }

    public func providerAccent(_ provider: FfiProviderKind) -> Color {
        switch provider {
        case .antigravity:
            return Color(hex: "#3186FF")
        case .codex:
            return Color(hex: "#6B8CFF")
        case .claudeCode:
            return Color(hex: "#D97757")
        case .openCode:
            return Color(hex: "#10B981")
        case .geminiCli:
            return Color(hex: "#4285F4")
        case .cursorAgent:
            return Color(hex: "#8B5CF6")
        case .copilot:
            return Color(hex: "#6366F1")
        case .goose:
            return Color(hex: "#F59E0B")
        case .pi:
            return Color(hex: "#EC4899")
        case .kimi:
            return Color(hex: "#06B6D4")
        case .cline:
            return Color(hex: "#14B8A6")
        case .mistralVibe:
            return Color(hex: "#F97316")
        case .augment:
            return Color(hex: "#3B82F6")
        case .acp:
            return Color(hex: "#64748B")
        }
    }
}

private struct OrbitPaletteKey: EnvironmentKey {
    static let defaultValue: OrbitPalette = .light
}

public extension EnvironmentValues {
    var orbitPalette: OrbitPalette {
        get { self[OrbitPaletteKey.self] }
        set { self[OrbitPaletteKey.self] = newValue }
    }
}

// MARK: - Strict 4-Tier Typography Scale (18 / 15 / 13 / 12 ONLY)

public enum OrbitTypography {
    /// Tier 1: 18pt Semibold — Sheet headers, Empty-state greeting, Onboarding headline
    public static let title: Font = .system(size: 18, weight: .semibold, design: .default)

    /// Tier 2: 15pt — Assistant Markdown prose, User prompt text, Composer input, Drawer primary row titles
    public static func body(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 15, weight: weight, design: .default)
    }

    public static func bodyItalic(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 15, weight: weight, design: .default).italic()
    }

    /// Tier 2b: 14pt — Strict 2-line sidebar/list row titles (H-01)
    public static func rowTitle(_ weight: Font.Weight = .medium) -> Font {
        .system(size: 14, weight: weight, design: .default)
    }

    /// Tier 3: 13pt — Top bar session title, Settled step summary row, Button labels, Approval header, Drawer subtitles
    public static func subhead(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 13, weight: weight, design: .default)
    }

    public static func subheadItalic(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 13, weight: weight, design: .default).italic()
    }

    /// Tier 4a: 12pt Proportional with Monospaced Digits — Timestamps, +N -M counts, RTT ms, model pills
    public static func meta(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 12, weight: weight, design: .default).monospacedDigit()
    }

    /// Tier 4b: 12pt Monospaced — Code blocks, inline code, file paths, diffs, shell commands, PTY grid
    public static func code(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 12, weight: weight, design: .monospaced)
    }

    public static func codeItalic(_ weight: Font.Weight = .regular) -> Font {
        .system(size: 12, weight: weight, design: .monospaced).italic()
    }

    /// Refined SF Symbol sizing aligned strictly to the 4-tier scale
    public static let icon: Font = .system(size: 15, weight: .medium, design: .default)
    public static let iconSmall: Font = .system(size: 13, weight: .medium, design: .default)
    public static let iconMicro: Font = .system(size: 12, weight: .semibold, design: .default)

    /// Native UIFont for exact PTY terminal character cell measurement (12pt monospaced)
    public static let terminalUIFont: UIFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    public static let bodyLineSpacing: CGFloat = 5
    public static let subheadLineSpacing: CGFloat = 3
    public static let metaLineSpacing: CGFloat = 2

    private static let cachedTerminalCellMetrics: (width: CGFloat, height: CGFloat) = {
        let sample = ("M" as NSString).size(withAttributes: [.font: terminalUIFont])
        let cellWidth = max(sample.width, 7.2)
        let cellHeight = max(ceil(terminalUIFont.lineHeight) + metaLineSpacing, 16.0)
        return (cellWidth, cellHeight)
    }()

    public static func terminalCellMetrics() -> (width: CGFloat, height: CGFloat) {
        cachedTerminalCellMetrics
    }
}

// MARK: - Strict 4pt Spatial Grid (4 / 8 / 12 / 16 / 24 / 32)

public enum OrbitSpacing {
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 24
    public static let xxl: CGFloat = 32

    public static let hitTarget: CGFloat = 44
    public static let topBarHeight: CGFloat = 44
    public static let chromeCircleSize: CGFloat = 40
    public static let topBarVerticalPadding: CGFloat = 6
    public static let sidebarWidth: CGFloat = 260
    public static let drawerWidth: CGFloat = 316
    public static let inspectorWidth: CGFloat = 360
    public static let briefingRailWidth: CGFloat = 304
    /// Unified 300ms long-press duration across interactive surfaces (H-32)
    public static let longPressDuration: TimeInterval = 0.30
}

// MARK: - Typography & Touch Target Modifiers

public extension View {
    func orbitTitleStyle() -> some View {
        self.font(OrbitTypography.title)
    }

    func orbitBodyStyle(_ weight: Font.Weight = .regular) -> some View {
        self.font(OrbitTypography.body(weight))
            .lineSpacing(OrbitTypography.bodyLineSpacing)
    }

    func orbitSubheadStyle(_ weight: Font.Weight = .regular) -> some View {
        self.font(OrbitTypography.subhead(weight))
            .lineSpacing(OrbitTypography.subheadLineSpacing)
    }

    func orbitMetaStyle(_ weight: Font.Weight = .regular) -> some View {
        self.font(OrbitTypography.meta(weight))
            .lineSpacing(OrbitTypography.metaLineSpacing)
    }

    func orbitCodeStyle(_ weight: Font.Weight = .regular) -> some View {
        self.font(OrbitTypography.code(weight))
            .lineSpacing(OrbitTypography.metaLineSpacing)
    }

    func orbitHitTarget() -> some View {
        self.frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
    }

    /// Floating iOS 26+ Liquid Glass surface with a translucent `.ultraThinMaterial` hairline fallback on iOS 16.4–18.
    @ViewBuilder
    func orbitGlassSurface<S: InsettableShape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        fallbackFill: Color,
        fallbackBorder: Color,
        fallbackShadowOpacity: Double = 0
    ) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            let glass: Glass = {
                var value = Glass.regular
                if let tint {
                    value = value.tint(tint)
                }
                if interactive {
                    value = value.interactive()
                }
                return value
            }()
            self.glassEffect(glass, in: shape)
        } else {
            self.modifier(
                OrbitGlassFallbackModifier(
                    shape: shape,
                    tint: tint,
                    fallbackFill: fallbackFill,
                    fallbackBorder: fallbackBorder,
                    fallbackShadowOpacity: fallbackShadowOpacity
                )
            )
        }
        #else
        self.modifier(
            OrbitGlassFallbackModifier(
                shape: shape,
                tint: tint,
                fallbackFill: fallbackFill,
                fallbackBorder: fallbackBorder,
                fallbackShadowOpacity: fallbackShadowOpacity
            )
        )
        #endif
    }

    /// Soft top edge effect on iOS 26+ so scrolled content dissolves under the floating header
    /// without double-blurring the bottom composer feather veil.
    @ViewBuilder
    func orbitSoftScrollEdgeEffect() -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .top)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Subtle symbol replacement transition on iOS 17+ for copy/checkmark toggles.
    @ViewBuilder
    func orbitSymbolReplaceTransition() -> some View {
        if #available(iOS 17.0, *) {
            self.contentTransition(.symbolEffect(.replace))
        } else {
            self
        }
    }

    /// Reusable grouped inset card surface (`palette.elevated` + `palette.hairline` over `palette.groupedCanvas`, H-59).
    func orbitGroupedInsetCard(
        cornerRadius: CGFloat = 14,
        borderColor: Color? = nil,
        borderWidth: CGFloat = 0.5
    ) -> some View {
        self.modifier(
            OrbitGroupedInsetCardModifier(
                cornerRadius: cornerRadius,
                borderColor: borderColor,
                borderWidth: borderWidth
            )
        )
    }
}

public struct OrbitGroupedInsetCardModifier: ViewModifier {
    @Environment(\.orbitPalette) private var palette
    public var cornerRadius: CGFloat
    public var borderColor: Color?
    public var borderWidth: CGFloat

    public init(
        cornerRadius: CGFloat = 14,
        borderColor: Color? = nil,
        borderWidth: CGFloat = 0.5
    ) {
        self.cornerRadius = cornerRadius
        self.borderColor = borderColor
        self.borderWidth = borderWidth
    }

    public func body(content: Content) -> some View {
        content
            .background(palette.elevated)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor ?? palette.hairline, lineWidth: borderWidth)
            )
    }
}

private struct OrbitGlassFallbackModifier<S: InsettableShape>: ViewModifier {
    @Environment(\.displayScale) private var displayScale
    let shape: S
    let tint: Color?
    let fallbackFill: Color
    let fallbackBorder: Color
    let fallbackShadowOpacity: Double

    func body(content: Content) -> some View {
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        content
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(fallbackFill.opacity(0.35))
                    if let tint {
                        shape.fill(tint)
                    }
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(fallbackBorder, lineWidth: strokeWidth))
            .shadow(
                color: fallbackShadowOpacity > 0 ? Color.black.opacity(fallbackShadowOpacity) : .clear,
                radius: fallbackShadowOpacity > 0 ? 10 : 0,
                y: fallbackShadowOpacity > 0 ? 2 : 0
            )
    }
}

public struct OrbitGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = OrbitSpacing.sm, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Top-edge canvas gradient fade scrim behind floating header chrome.
/// Stays solid across the title + subtitle band so scrolled conversation text never bleeds through,
/// then softly feathers beneath the bar edge.
public struct OrbitHeaderVeil: View {
    public var height: CGFloat
    @Environment(\.orbitPalette) private var palette

    public init(height: CGFloat = OrbitSpacing.topBarHeight + OrbitSpacing.topBarVerticalPadding * 2) {
        self.height = height
    }

    public var body: some View {
        LinearGradient(
            stops: [
                .init(color: palette.canvas, location: 0.0),
                .init(color: palette.canvas.opacity(0.99), location: 0.66),
                .init(color: palette.canvas.opacity(0.76), location: 0.81),
                .init(color: palette.canvas.opacity(0.28), location: 0.92),
                .init(color: palette.canvas.opacity(0.0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct OrbitFloatingChromeButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            configuration.label
        } else {
            fallbackBody(configuration)
        }
        #else
        fallbackBody(configuration)
        #endif
    }

    private func fallbackBody(_ configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1.0)
            .opacity(configuration.isPressed ? 0.78 : 1.0)
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

/// Restrained `40pt` floating circular chrome control centered inside a `44x44pt` HIG hit target.
/// Note: Never pass `badgeColor` on the `•••` header button for context occupancy.
public struct OrbitFloatingChromeButton: View {
    public let systemName: String
    public let accessibilityLabel: String
    public var isActive: Bool
    public var badgeColor: Color?
    public let action: () -> Void

    @Environment(\.orbitPalette) private var palette

    public init(
        systemName: String,
        accessibilityLabel: String,
        isActive: Bool = false,
        badgeColor: Color? = nil,
        action: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.accessibilityLabel = accessibilityLabel
        self.isActive = isActive
        self.badgeColor = badgeColor
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: systemName)
                    .font(OrbitTypography.icon)
                    .imageScale(.medium)
                    .foregroundStyle(isActive ? palette.primary : palette.fgPrimary)
                    .frame(width: OrbitSpacing.chromeCircleSize, height: OrbitSpacing.chromeCircleSize)
                    .orbitGlassSurface(
                        in: Circle(),
                        tint: isActive ? palette.primary.opacity(palette.isDark ? 0.16 : 0.08) : nil,
                        interactive: true,
                        fallbackFill: palette.elevated,
                        fallbackBorder: isActive ? palette.borderDefault : palette.hairline,
                        fallbackShadowOpacity: palette.isDark ? 0.18 : 0.06
                    )

                if let badgeColor {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(palette.canvas, lineWidth: 1.5))
                        .offset(x: -4.5, y: 4.5)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitFloatingChromeButtonStyle())
        .accessibilityLabel(self.accessibilityLabel)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - Shared Components & Formatters

// MARK: - Canonical Motion Tokens, Semantic Haptics & Localization Helper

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

public enum OrbitMotion {
    /// 110ms — tactile press, micro highlights
    public static let fast: Animation = .easeOut(duration: 0.11)
    /// 150ms — controls, toggles, cross-dissolve
    public static let ui: Animation = .easeOut(duration: 0.15)
    /// 190ms — popovers, docks, overlays
    public static let overlay: Animation = .easeOut(duration: 0.19)
    /// 240ms — structural panes & sheets
    public static let panel: Animation = .spring(response: 0.26, dampingFraction: 0.90)
    /// Critically-damped physical spring for interactive drawer glide (zero bounce, H-05)
    public static let drawerSpring: Animation = .spring(response: 0.28, dampingFraction: 1.0)

    /// Returns `nil` when Reduce Motion is enabled, otherwise returns `animation` (H-36).
    public static func resolve(
        _ animation: Animation,
        reduceMotion: Bool? = nil
    ) -> Animation? {
        let isReduced = reduceMotion ?? UIAccessibility.isReduceMotionEnabled
        return isReduced ? nil : animation
    }

    /// Executes `body` with `OrbitMotion.resolve(...)` so reduced-motion users never get motion sickness.
    @discardableResult
    public static func withResolvedAnimation<Result>(
        _ animation: Animation = ui,
        reduceMotion: Bool? = nil,
        _ body: () throws -> Result
    ) rethrows -> Result {
        try withAnimation(resolve(animation, reduceMotion: reduceMotion), body)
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

public enum OrbitL10n {
    private static let languageDefaultsKey = "orbit.ios.preferredLanguage"

    private final class CacheState: @unchecked Sendable {
        private let lock = NSLock()
        private var needsRefresh = true
        private var generation: UInt64 = 0
        private var cachedLanguageCode: String?
        private var cachedResolvedLanguageCode: String = Bundle.main.preferredLocalizations.first ?? "en"
        private var cachedBundle: Bundle = .main
        private var cachedLocale: Locale = .autoupdatingCurrent
        private var defaultsObserver: NSObjectProtocol?

        init() {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: nil
            ) { [weak self] _ in
                self?.invalidate()
            }
        }

        deinit {
            if let defaultsObserver {
                NotificationCenter.default.removeObserver(defaultsObserver)
            }
        }

        func invalidate() {
            lock.lock()
            generation &+= 1
            needsRefresh = true
            lock.unlock()
        }

        func resolved() -> (bundle: Bundle, locale: Locale, languageCode: String) {
            lock.lock()
            if !needsRefresh {
                let snapshot = (cachedBundle, cachedLocale, cachedResolvedLanguageCode)
                lock.unlock()
                return snapshot
            }
            let seenGeneration = generation
            lock.unlock()

            let code = UserDefaults.standard.string(forKey: languageDefaultsKey) ?? ""

            lock.lock()
            defer { lock.unlock() }
            if cachedLanguageCode == code {
                if generation == seenGeneration {
                    needsRefresh = false
                }
                return (cachedBundle, cachedLocale, cachedResolvedLanguageCode)
            }
            let resolvedBundle: Bundle
            let resolvedLang: String
            if !code.isEmpty,
               let path = Bundle.main.path(forResource: code, ofType: "lproj"),
               let localized = Bundle(path: path) {
                resolvedBundle = localized
                resolvedLang = code
            } else {
                resolvedBundle = .main
                resolvedLang = Bundle.main.preferredLocalizations.first ?? "en"
            }
            let resolvedLocale = code.isEmpty ? Locale.autoupdatingCurrent : Locale(identifier: code)
            cachedLanguageCode = code
            cachedResolvedLanguageCode = resolvedLang
            cachedBundle = resolvedBundle
            cachedLocale = resolvedLocale
            if generation == seenGeneration {
                needsRefresh = false
            }
            return (resolvedBundle, resolvedLocale, resolvedLang)
        }
    }

    private static let cacheState = CacheState()

    public static func invalidateCache() {
        cacheState.invalidate()
    }

    public static var effectiveLocale: Locale {
        cacheState.resolved().locale
    }

    /// Resolved bundle localization identifier (`en`, `zh-Hans`, `ja`, etc.).
    public static var resolvedLanguageCode: String {
        cacheState.resolved().languageCode
    }

    public static var isEnglish: Bool {
        resolvedLanguageCode.lowercased().hasPrefix("en")
    }

    /// Looks up a localized string from `Localizable.xcstrings` (`en`, `zh-Hans`, `ja`) with optional in-app language override.
    public static func tr(_ key: String) -> String {
        let bundle = cacheState.resolved().bundle
        return NSLocalizedString(key, tableName: nil, bundle: bundle, value: key, comment: "")
    }

    /// Looks up a disambiguated localization key while providing a human-readable fallback string.
    public static func tr(_ key: String, defaultValue: String) -> String {
        let bundle = cacheState.resolved().bundle
        return NSLocalizedString(key, tableName: nil, bundle: bundle, value: defaultValue, comment: "")
    }

    public static func fmt(_ key: String, _ args: CVarArg...) -> String {
        let resolved = cacheState.resolved()
        let format = NSLocalizedString(key, tableName: nil, bundle: resolved.bundle, value: key, comment: "")
        return String(format: format, locale: resolved.locale, arguments: args)
    }

    /// Formats a disambiguated localization key with a human-readable fallback format string.
    public static func fmtKey(_ key: String, defaultValue: String, _ args: CVarArg...) -> String {
        let resolved = cacheState.resolved()
        let format = NSLocalizedString(key, tableName: nil, bundle: resolved.bundle, value: defaultValue, comment: "")
        return String(format: format, locale: resolved.locale, arguments: args)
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
    @State private var isPulsing = false

    public init(color: Color, size: CGFloat = 6) {
        self.color = color
        self.size = size
    }

    private var shouldAnimate: Bool {
        scenePhase == .active && !reduceMotion
    }

    public var body: some View {
        Circle()
            .fill(color)
            .opacity(shouldAnimate && isPulsing ? 0.38 : 1.0)
            .animation(
                shouldAnimate ? .easeInOut(duration: 1.0).repeatForever(autoreverses: true) : nil,
                value: isPulsing
            )
            .frame(width: size, height: size)
            .task(id: shouldAnimate) {
                if shouldAnimate {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if !isPulsing { isPulsing = true }
                } else if isPulsing {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { isPulsing = false }
                }
            }
            .onDisappear {
                if isPulsing {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { isPulsing = false }
                }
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
    @State private var isPulsing = false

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
        Image(systemName: systemName)
            .font(font)
            .foregroundStyle(color)
            .opacity(shouldAnimate && isPulsing ? 0.36 : 1.0)
            .animation(
                shouldAnimate ? .easeInOut(duration: 1.0).repeatForever(autoreverses: true) : nil,
                value: isPulsing
            )
            .task(id: shouldAnimate) {
                if shouldAnimate {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if !isPulsing { isPulsing = true }
                } else if isPulsing {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { isPulsing = false }
                }
            }
            .onDisappear {
                if isPulsing {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { isPulsing = false }
                }
            }
            .accessibilityHidden(true)
    }
}

/// GPU-composited monochrome text shimmer (`orbit-status-pulse`: `0.92 ↔ 0.48`, `1.8s` full cycle),
/// matching Desktop `@utility shimmer` and pausing automatically when hidden, backgrounded, or
/// under Reduce Motion.
public struct OrbitStatusPulseModifier: ViewModifier {
    public let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var isPulsing = false

    private var shouldAnimate: Bool {
        isActive && scenePhase == .active && !reduceMotion
    }

    public func body(content: Content) -> some View {
        content
            .opacity(isActive ? (shouldAnimate && isPulsing ? 0.48 : 0.92) : 1.0)
            .animation(
                shouldAnimate ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil,
                value: isPulsing
            )
            .task(id: shouldAnimate) {
                if shouldAnimate {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if !isPulsing { isPulsing = true }
                } else if isPulsing {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { isPulsing = false }
                }
            }
            .onDisappear {
                if isPulsing {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) { isPulsing = false }
                }
            }
    }
}

public extension View {
    func orbitStatusPulse(isActive: Bool = true) -> some View {
        modifier(OrbitStatusPulseModifier(isActive: isActive))
    }
}

/// Shared iOS-native circular activity indicator (`UIActivityIndicatorView` via SwiftUI `ProgressView`),
/// scaled cleanly to compact inline diameters (`10–26pt`) and paused when inactive or under Reduce Motion.
public struct OrbitSpinnerRingView: View {
    public let color: Color
    public var size: CGFloat = 12.5
    public var lineWidth: CGFloat = 1.5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    public init(color: Color, size: CGFloat = 12.5, lineWidth: CGFloat = 1.5) {
        self.color = color
        self.size = size
        self.lineWidth = lineWidth
    }

    public var body: some View {
        let shouldAnimate = scenePhase == .active && !reduceMotion
        Group {
            if shouldAnimate {
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.regular)
                    .tint(color)
                    .scaleEffect(max(0.52, size / 20.0))
            } else {
                Image(systemName: "circle.dotted")
                    .font(.system(size: max(9, size * 0.92), weight: .medium))
                    .foregroundStyle(color.opacity(0.75))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

public enum OrbitFormatters {
    private static func hostLabelInput(for host: FfiHostCard) -> OrbitHostLabelInput {
        let custom = host.customDirectEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryEndpoint: String? = {
            if let custom, !custom.isEmpty {
                return custom
            }
            if let sanitized = OrbitEndpointLogic.sanitizeDirectEndpoints(host.directEndpoints).first {
                return sanitized
            }
            return host.relayUrl
        }()
        return OrbitHostLabelInput(
            hostId: host.hostId,
            displayName: host.displayName,
            hostname: host.hostname,
            fallbackEndpoint: primaryEndpoint
        )
    }

    public static func compactHostLabel(for host: FfiHostCard, in allHosts: [FfiHostCard] = []) -> String {
        let target = hostLabelInput(for: host)
        if allHosts.isEmpty || (allHosts.count == 1 && allHosts[0].hostId == host.hostId) {
            return OrbitHostLabelLogic.label(for: target, among: [target])
        }
        var inputs = allHosts.map(hostLabelInput(for:))
        if !inputs.contains(where: { $0.hostId == target.hostId }) {
            inputs.append(target)
        }
        return OrbitHostLabelLogic.label(for: target, among: inputs)
    }

    public static func compactHostLabel(
        hostId: String,
        displayName: String,
        hostname: String = "",
        in allHosts: [FfiHostCard] = []
    ) -> String {
        if let matched = allHosts.first(where: { $0.hostId == hostId }) {
            let effectiveDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? matched.displayName
                : displayName
            let effectiveHostname = hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? matched.hostname
                : hostname
            let target = OrbitHostLabelInput(
                hostId: hostId,
                displayName: effectiveDisplay,
                hostname: effectiveHostname,
                fallbackEndpoint: hostLabelInput(for: matched).fallbackEndpoint
            )
            let inputs = allHosts.map { $0.hostId == hostId ? target : hostLabelInput(for: $0) }
            return OrbitHostLabelLogic.label(for: target, among: inputs)
        }
        let target = OrbitHostLabelInput(hostId: hostId, displayName: displayName, hostname: hostname)
        if allHosts.isEmpty {
            return OrbitHostLabelLogic.label(for: target, among: [target])
        }
        return OrbitHostLabelLogic.label(for: target, among: allHosts.map(hostLabelInput(for:)) + [target])
    }

    public static func connectionLabel(_ state: FfiConnectionState) -> String {
        switch state {
        case .onlineDirect:
            return OrbitL10n.tr("LAN Direct")
        case .onlineRelay:
            return OrbitL10n.tr("E2EE Relay")
        case .connectingDirect:
            return OrbitL10n.tr("Connecting Direct…")
        case .connectingRelay:
            return OrbitL10n.tr("Connecting Relay…")
        case .disconnected:
            return OrbitL10n.tr("Offline")
        }
    }

    public static func compactTopBarConnectionLabel(for host: FfiHostCard) -> String {
        switch host.connectionState {
        case .onlineDirect:
            return (host.viaSshTunnel || host.routeMode == .sshTunnel)
                ? OrbitL10n.tr("SSH")
                : OrbitL10n.tr("Direct")
        case .onlineRelay:
            return OrbitL10n.tr("Relay")
        case .connectingDirect, .connectingRelay:
            return OrbitL10n.tr("Connecting")
        case .disconnected:
            return OrbitL10n.tr("Offline")
        }
    }

    public static func providerLabel(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity:
            return "Antigravity"
        case .codex:
            return "Codex"
        case .claudeCode:
            return "Claude Code"
        case .openCode:
            return "OpenCode"
        case .geminiCli:
            return "Gemini CLI"
        case .cursorAgent:
            return "Cursor Agent"
        case .copilot:
            return "GitHub Copilot"
        case .goose:
            return "Goose"
        case .pi:
            return "Pi"
        case .kimi:
            return "Kimi"
        case .cline:
            return "Cline"
        case .mistralVibe:
            return "Mistral Vibe"
        case .augment:
            return "Augment"
        case .acp:
            return "ACP Agent"
        }
    }

    public static func providerShortLabel(_ provider: FfiProviderKind) -> String {
        switch provider {
        case .antigravity:
            return "Antigravity"
        case .codex:
            return "Codex"
        case .claudeCode:
            return "Claude"
        case .openCode:
            return "OpenCode"
        case .geminiCli:
            return "Gemini"
        case .cursorAgent:
            return "Cursor"
        case .copilot:
            return "Copilot"
        case .goose:
            return "Goose"
        case .pi:
            return "Pi"
        case .kimi:
            return "Kimi"
        case .cline:
            return "Cline"
        case .mistralVibe:
            return "Mistral"
        case .augment:
            return "Augment"
        case .acp:
            return "ACP"
        }
    }

    public static func compactEffortLabel(_ effort: FfiReasoningEffort) -> String {
        switch effort {
        case .off:
            return OrbitL10n.tr("composer.effortOff", defaultValue: "Off")
        case .low:
            return OrbitL10n.tr("composer.effortLow", defaultValue: "Low")
        case .medium:
            return OrbitL10n.tr("composer.effortMediumCompact", defaultValue: "Med")
        case .high:
            return OrbitL10n.tr("composer.effortHigh", defaultValue: "High")
        case .xhigh:
            return OrbitL10n.tr("composer.effortXhighCompact", defaultValue: "XHigh")
        case .max:
            return OrbitL10n.tr("composer.effortMax", defaultValue: "Max")
        case .ultra:
            return OrbitL10n.tr("composer.effortUltra", defaultValue: "Ultra")
        }
    }

    public static func normalizePermissionMode(_ mode: FfiSessionMode) -> FfiSessionMode {
        mode
    }

    public static func sessionModeLabel(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default:
            return OrbitL10n.tr("Always Ask")
        case .plan:
            return OrbitL10n.tr("Plan Mode")
        case .acceptEdits:
            return OrbitL10n.tr("Accept Edits")
        case .auto:
            return OrbitL10n.tr("Auto (Guardian)")
        case .fullAccess:
            return OrbitL10n.tr("Full Access")
        case let .custom(name):
            return name
        }
    }

    public static func sessionModeIcon(_ mode: FfiSessionMode) -> String {
        switch normalizePermissionMode(mode) {
        case .default, .custom:
            return "shield"
        case .plan:
            return "list.bullet.clipboard"
        case .acceptEdits:
            return "checkmark.shield"
        case .auto:
            return "sparkles"
        case .fullAccess:
            return "shield.slash"
        }
    }

    public static func routeModeLabel(_ mode: FfiHostRouteMode) -> String {
        switch mode {
        case .auto:
            return OrbitL10n.tr("Auto")
        case .directOnly:
            return OrbitL10n.tr("Direct Only")
        case .relayOnly:
            return OrbitL10n.tr("Relay Only")
        case .sshTunnel:
            return OrbitL10n.tr("SSH Tunnel")
        }
    }

    public static func formatDurationMs(_ ms: Int64?) -> String? {
        guard let ms = ms, ms > 0 else { return nil }
        let seconds = Double(ms) / 1000.0
        if seconds < 1.0 {
            return "\(ms)ms"
        } else if seconds < 60.0 {
            let rounded = Int(seconds.rounded())
            return "\(max(1, rounded))s"
        } else {
            let mins = Int(seconds) / 60
            let secs = Int(seconds) % 60
            return secs > 0 ? "\(mins)m \(secs)s" : "\(mins)m"
        }
    }

    public static func shortPath(_ rawPath: String) -> String {
        let normalized = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        guard !normalized.isEmpty else { return "~" }
        if normalized == "~" || normalized == "/" { return normalized }
        if normalized.count <= 3,
           normalized.count >= 2,
           normalized.first?.isLetter == true,
           normalized.dropFirst().first == ":" {
            return normalized.hasSuffix("/") ? String(normalized.dropLast()) : normalized
        }
        let parts = normalized.split(separator: "/").map(String.init)
        if let last = parts.last, !last.isEmpty {
            return last
        }
        return normalized
    }

    public static func compactPath(_ rawPath: String) -> String {
        var normalized = rawPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        guard !normalized.isEmpty else { return "~" }
        let parts = normalized.split(separator: "/").map(String.init)
        if parts.count >= 2, parts[0].caseInsensitiveCompare("Users") == .orderedSame, normalized.hasPrefix("/") {
            let rest = parts.dropFirst(2)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        if parts.count >= 3,
           parts[0].count == 2,
           parts[0].first?.isLetter == true,
           parts[0].last == ":",
           parts[1].caseInsensitiveCompare("Users") == .orderedSame {
            let rest = parts.dropFirst(3)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        if parts.count >= 2, parts[0] == "home", normalized.hasPrefix("/") {
            let rest = parts.dropFirst(2)
            return rest.isEmpty ? "~" : "~/" + rest.joined(separator: "/")
        }
        return normalized
    }

    public static func arePathsEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        let normLhs = normalizeTildePath(lhs)
        let normRhs = normalizeTildePath(rhs)
        return !normLhs.isEmpty && normLhs == normRhs
    }

    private static func normalizeTildePath(_ rawPath: String) -> String {
        var compact = compactPath(rawPath)
        while compact.count > 1 && compact.hasSuffix("/") {
            compact.removeLast()
        }
        return compact
    }

    private final class Rfc3339Fallback: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private let plain = ISO8601DateFormatter()
        private var dates: [String: Date] = [:]

        func parse(_ raw: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            if let date = dates[raw] { return date }
            guard let date = fractional.date(from: raw) ?? plain.date(from: raw) else { return nil }
            if dates.count >= 512 { dates.removeAll(keepingCapacity: true) }
            dates[raw] = date
            return date
        }
    }

    private static let rfc3339Fallback = Rfc3339Fallback()

    static func parseRfc3339(_ raw: String) -> Date? {
        if let seconds = OrbitDateLogic.parseRfc3339EpochSeconds(raw) {
            return Date(timeIntervalSince1970: seconds)
        }
        return rfc3339Fallback.parse(raw)
    }

    public static func resetCountdown(rfc3339: String?) -> String? {
        guard let raw = rfc3339?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        var date = parseRfc3339(raw)
        if date == nil, let epoch = Double(raw) {
            let secs = epoch > 10_000_000_000 ? epoch / 1000.0 : epoch
            date = Date(timeIntervalSince1970: secs)
        }
        guard let target = date else { return nil }
        let delta = Int(target.timeIntervalSinceNow)
        if delta <= 0 {
            return OrbitL10n.tr("Resets soon")
        }
        let hours = delta / 3600
        let minutes = (delta % 3600) / 60
        if hours >= 24 {
            let days = hours / 24
            let remHours = hours % 24
            return remHours > 0
                ? OrbitL10n.fmt("Resets in %dd %dh", days, remHours)
                : OrbitL10n.fmt("Resets in %dd", days)
        } else if hours > 0 {
            return OrbitL10n.fmt("Resets in %dh %dm", hours, minutes)
        } else {
            return OrbitL10n.fmt("Resets in %dm", max(1, minutes))
        }
    }

    public static func relativeUpdatedTime(rfc3339: String) -> String {
        guard !rfc3339.isEmpty else { return "" }
        guard let parsed = parseRfc3339(rfc3339) else { return "" }
        let elapsed = max(0, Int(Date().timeIntervalSince(parsed)))
        if elapsed < 45 {
            return OrbitL10n.tr("now")
        } else if elapsed < 3600 {
            return OrbitL10n.fmt("%dm", elapsed / 60)
        } else if elapsed < 86400 {
            return OrbitL10n.fmt("%dh", elapsed / 3600)
        } else {
            return OrbitL10n.fmt("%dd", elapsed / 86400)
        }
    }

    private final class ShortDateFormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedLocaleId: String?
        private var sameYearFormatter: DateFormatter?
        private var withYearFormatter: DateFormatter?

        func string(from date: Date, sameYear: Bool, locale: Locale) -> String {
            let localeId = locale.identifier
            lock.lock()
            defer { lock.unlock() }
            if cachedLocaleId != localeId || sameYearFormatter == nil || withYearFormatter == nil {
                let same = DateFormatter()
                same.locale = locale
                same.setLocalizedDateFormatFromTemplate("MMMd")
                let withYear = DateFormatter()
                withYear.locale = locale
                withYear.setLocalizedDateFormatFromTemplate("MMMdyyyy")
                cachedLocaleId = localeId
                sameYearFormatter = same
                withYearFormatter = withYear
            }
            guard let formatter = sameYear ? sameYearFormatter : withYearFormatter else {
                return ""
            }
            return formatter.string(from: date)
        }
    }

    private static let shortDateCache = ShortDateFormatterCache()

    public static func relativeTimeLabel(
        timestampMs: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        let diffSec = max(0, Int((nowMs - timestampMs) / 1000))
        if diffSec < 60 {
            return OrbitL10n.tr("just now")
        }
        let mins = diffSec / 60
        if mins < 60 {
            return OrbitL10n.fmt("%dm ago", mins)
        }
        let hours = mins / 60
        if hours < 24 {
            return OrbitL10n.fmt("%dh ago", hours)
        }
        let days = hours / 24
        if days < 30 {
            return OrbitL10n.fmt("%dd ago", days)
        }
        let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000.0)
        let nowDate = Date(timeIntervalSince1970: Double(nowMs) / 1000.0)
        let cal = Calendar.current
        let sameYear = cal.component(.year, from: date) == cal.component(.year, from: nowDate)
        return shortDateCache.string(from: date, sameYear: sameYear, locale: OrbitL10n.effectiveLocale)
    }

    public static func stripWorkspacePrefix(_ rawPath: String, cwd: String) -> String {
        OrbitPathLogic.stripWorkspacePrefix(rawPath, cwd: cwd)
    }

    public static func decisionLabel(_ raw: String) -> String {
        OrbitL10n.tr(OrbitDecisionLogic.decisionLabel(raw))
    }

    /// Localizes raw daemon/provider agent status strings (`Working`, `Idle`, `Thinking`, `Running`, etc.)
    /// uniformly across Overview, Peer Strip, and Subagent Track views.
    public static func localizedStatusLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return OrbitL10n.tr("Idle") }
        switch trimmed.lowercased() {
        case "working", "working…", "working...":
            return OrbitL10n.tr("Working")
        case "thinking", "thinking…", "thinking...":
            return OrbitL10n.tr("Thinking")
        case "running", "running…", "running...", "in progress":
            return OrbitL10n.tr("Running")
        case "idle", "ready":
            return OrbitL10n.tr("Idle")
        case "completed", "done", "finished", "succeeded":
            return OrbitL10n.tr("Completed")
        case "waiting", "awaiting approval", "awaiting permission", "needs permission", "needs approval":
            return OrbitL10n.tr("Waiting")
        case "waiting for background task", "waiting for background tasks", "waiting for background task…", "waiting for background tasks…":
            return OrbitL10n.tr("Waiting for background task")
        case "waiting for subagent", "waiting for subagents":
            return OrbitL10n.tr("Waiting for subagent")
        case "paused":
            return OrbitL10n.tr("Paused")
        case "queued":
            return OrbitL10n.tr("Queued")
        case "failed", "error":
            return OrbitL10n.tr("Failed")
        case "canceled", "cancelled", "stopped", "interrupted", "closed":
            return OrbitL10n.tr("Canceled")
        case "offline", "disconnected":
            return OrbitL10n.tr("Offline")
        case "starting", "hydrating", "connecting":
            return OrbitL10n.tr("Connecting")
        default:
            return OrbitL10n.tr(trimmed)
        }
    }

    private static let lockfileNames: Set<String> = [
        "cargo.lock", "package-lock.json", "pnpm-lock.yaml", "yarn.lock",
        "bun.lock", "bun.lockb", "flake.lock", "poetry.lock", "uv.lock"
    ]

    private static let codeExtensions: Set<String> = [
        "rs", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "go", "swift",
        "kt", "kts", "java", "c", "h", "cc", "cpp", "hpp", "cs", "rb",
        "php", "lua", "zig", "nix", "proto", "graphql", "gql", "css",
        "scss", "less", "html", "vue", "svelte", "astro"
    ]

    /// Semantic monochrome SF Symbol aligned 1:1 with Desktop Lucide file icons.
    public static func semanticFileIcon(for basename: String) -> String {
        let lower = basename.lowercased()
        if lockfileNames.contains(lower) || lower.hasSuffix(".lock") {
            return "lock.doc"
        }
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.")
            || lower.hasPrefix(".env") || lower.contains(".config.") {
            return "doc.badge.gearshape"
        }
        if lower == "makefile" || lower == "justfile" {
            return "terminal"
        }
        if lower == "license" || lower.hasPrefix("readme") || lower.hasPrefix("changelog") {
            return "doc.text"
        }
        let ext = (lower as NSString).pathExtension
        switch ext {
        case "json", "jsonc", "jsonl":
            return "curlybraces"
        case "toml", "yaml", "yml", "ini", "conf", "plist":
            return "doc.badge.gearshape"
        case "sh", "zsh", "bash", "fish", "ps1":
            return "terminal"
        case "md", "mdx", "txt", "rst", "adoc":
            return "doc.text"
        case "png", "jpg", "jpeg", "webp", "gif", "svg", "ico", "icns", "bmp", "heic":
            return "photo"
        case "sql", "sqlite", "db", "prisma":
            return "cylinder.split.1x2"
        default:
            return codeExtensions.contains(ext) ? "chevron.left.forwardslash.chevron.right" : "doc"
        }
    }

    public static func connectionPhase(_ state: FfiConnectionState) -> OrbitHostConnectionPhase {
        switch state {
        case .onlineDirect:
            return .onlineDirect
        case .onlineRelay:
            return .onlineRelay
        case .connectingDirect:
            return .connectingDirect
        case .connectingRelay:
            return .connectingRelay
        case .disconnected:
            return .disconnected
        }
    }

    public static func isHostOnline(_ state: FfiConnectionState) -> Bool {
        OrbitHostConnectionLogic.isOnline(connectionPhase(state))
    }

    public static func isHostConnecting(_ state: FfiConnectionState) -> Bool {
        OrbitHostConnectionLogic.isConnecting(connectionPhase(state))
    }

    public static func shouldConnectHostOnRefresh(_ state: FfiConnectionState?) -> Bool {
        OrbitHostConnectionLogic.shouldConnectOnRefresh(state.map(connectionPhase))
    }

    public static func isGenericHarnessHandle(_ raw: String?) -> Bool {
        OrbitAgentLogic.isGenericHarnessHandle(raw)
    }

    public static func semanticAgentTabLabel(
        handle: String?,
        title: String,
        taskSummary: String?,
        agentId: String
    ) -> String {
        let genericTitles: Set<String> = [
            "new thread",
            "new session",
            "new conversation",
            "conversation",
            "新会话",
            "新对话",
            "新しい会話",
            "新しいセッション",
        ]
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty,
           !genericTitles.contains(cleanTitle.lowercased()),
           !isGenericHarnessHandle(cleanTitle) {
            return cleanTitle.count > 26 ? String(cleanTitle.prefix(25)) + "…" : cleanTitle
        }
        if let rawHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@")),
           !rawHandle.isEmpty,
           !isGenericHarnessHandle(rawHandle) {
            return rawHandle
        }
        if let summary = taskSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return summary.count > 26 ? String(summary.prefix(25)) + "…" : summary
        }
        if !cleanTitle.isEmpty {
            return cleanTitle.count > 26 ? String(cleanTitle.prefix(25)) + "…" : cleanTitle
        }
        if let rawHandle = handle?.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@")),
           !rawHandle.isEmpty {
            return rawHandle
        }
        return String(agentId.prefix(10))
    }

    public static func normalizeSemver(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("v") || trimmed.hasPrefix("V")
            ? String(trimmed.dropFirst())
            : trimmed
        let corePart = stripped.split(separator: "-").first.map(String.init) ?? stripped
        let parts = corePart.split(separator: ".")
        guard parts.count >= 2, parts.allSatisfy({ Int($0) != nil }) else { return nil }
        return corePart
    }

    public static func compareSemver(_ lhs: String, _ rhs: String) -> Int {
        let a = lhs.split(separator: ".").compactMap { Int($0) }
        let b = rhs.split(separator: ".").compactMap { Int($0) }
        let maxCount = max(a.count, b.count)
        for idx in 0..<maxCount {
            let av = idx < a.count ? a[idx] : 0
            let bv = idx < b.count ? b[idx] : 0
            if av < bv { return -1 }
            if av > bv { return 1 }
        }
        return 0
    }

    public static func shortFileLabel(_ path: String, rootCwd: String) -> String {
        OrbitPathLogic.shortFileLabel(path, rootCwd: rootCwd)
    }

    public static func formatDurationCompact(_ milliseconds: UInt64) -> String {
        OrbitTimeLogic.formatDurationCompact(milliseconds)
    }

    /// Locale-aware Stage elapsed duration mirroring Desktop `formatDurationCompact(ms, locale)`
    /// (`12s` / `12秒`, `1m 12s` / `1分12秒`, `1h 5m` / `1小时5分`).
    public static func formatStageDuration(_ milliseconds: Int64) -> String {
        let parts = OrbitStageParityLogic.resolvedStageDurationParts(milliseconds)
        if parts.hours > 0 {
            return parts.minutes > 0
                ? OrbitL10n.fmtKey("stage.elapsedHoursMinutes", defaultValue: "%dh %dm", parts.hours, parts.minutes)
                : OrbitL10n.fmtKey("stage.elapsedHours", defaultValue: "%dh", parts.hours)
        }
        if parts.minutes > 0 {
            return parts.seconds > 0
                ? OrbitL10n.fmtKey("stage.elapsedMinutesSeconds", defaultValue: "%dm %ds", parts.minutes, parts.seconds)
                : OrbitL10n.fmtKey("stage.elapsedMinutes", defaultValue: "%dm", parts.minutes)
        }
        return OrbitL10n.fmtKey("stage.elapsedSeconds", defaultValue: "%ds", parts.seconds)
    }

    /// Mirrors Desktop `formatThoughtSummaryLabel`:
    /// - `Thought for {duration}` (`思考用时 6秒`) when rounded duration >= 1s
    /// - `Thought process` (`思考过程`) when multiple blocks and duration unavailable
    /// - `Thought about it` (`已思考`) for single block without duration
    public static func formatThoughtSummaryLabel(
        durationMs: Int64?,
        thoughtCount: Int = 1
    ) -> (label: String, includesDuration: Bool) {
        if let durationMs, durationMs > 0 {
            let roundedSec = Int((Double(durationMs) / 1000.0).rounded())
            if roundedSec >= 1 {
                return (OrbitL10n.fmt("Thought for %@", formatStageDuration(durationMs)), true)
            }
        }
        let fallback = thoughtCount > 1
            ? OrbitL10n.tr("Thought process")
            : OrbitL10n.tr("Thought about it")
        return (fallback, false)
    }

    public static func isAgentForegroundRunning(statusRaw: String?, hasActiveTurn: Bool) -> Bool {
        OrbitAgentLogic.isAgentForegroundRunning(statusRaw: statusRaw, hasActiveTurn: hasActiveTurn)
    }

    public static func isAgentBackgroundWaiting(statusRaw: String?, hasActiveTurn: Bool, hasBackgroundTasks: Bool) -> Bool {
        OrbitAgentLogic.isAgentBackgroundWaiting(
            statusRaw: statusRaw,
            hasActiveTurn: hasActiveTurn,
            hasBackgroundTasks: hasBackgroundTasks
        )
    }

    public static func iconName(forSlashCommandId id: String) -> String {
        OrbitComposerLogic.iconName(forSlashCommandId: id)
    }

    public static func relativeTimeFromRfc3339(_ rfc3339: String?) -> String {
        guard let raw = rfc3339?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        guard let date = parseRfc3339(raw) else { return "" }
        let ms = OrbitNumericSafety.clampedInt64Milliseconds(fromSeconds: date.timeIntervalSince1970)
        return relativeTimeLabel(timestampMs: ms)
    }

    private static func stripLeadingClaudePrefix(_ value: String) -> String {
        let prefix = "claude"
        guard value.count > prefix.count else {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let prefixEnd = value.index(value.startIndex, offsetBy: prefix.count)
        guard value[..<prefixEnd].caseInsensitiveCompare(prefix) == .orderedSame,
              value[prefixEnd].isWhitespace else {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value[prefixEnd...]
            .drop(while: \.isWhitespace)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Compact model label aligned with HarmonyOS `resolveCompactAgentModelLabel` (H-01).
    public static func compactAgentModelLabel(
        agent: FfiAgentCard?,
        catalogs: [FfiProviderModelCatalog]
    ) -> String {
        guard let agent else { return "" }
        let rawModel = (agent.model ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawModel.isEmpty, rawModel.lowercased() != "default" else { return "" }
        if agent.provider == .acp {
            return rawModel
        }
        var formatted = rawModel
        if let catalog = catalogs.first(where: { $0.provider == agent.provider }),
           let spec = catalog.models.first(where: { $0.id == rawModel }) {
            formatted = spec.label
        }
        let compact: String
        if agent.provider == .claudeCode {
            compact = stripLeadingClaudePrefix(formatted)
        } else {
            compact = formatted.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (!compact.isEmpty && compact.lowercased() != "default") ? compact : ""
    }

    /// Fallback label when model is unset/default (H-01).
    public static func agentFallbackProviderLabel(for agent: FfiAgentCard) -> String {
        if agent.provider == .acp {
            if let direct = agent.acpAgentId?.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
                return direct
            }
            if let labeled = (agent.labels["orbit.acp_agent_id"] ?? agent.labels["acp_agent_id"])?
                .trimmingCharacters(in: .whitespacesAndNewlines), !labeled.isEmpty {
                return labeled
            }
            return providerShortLabel(.acp)
        }
        return providerShortLabel(agent.provider)
    }

    public struct CompactAgentStatusBadge: Equatable, Sendable {
        public let label: String
        public let isWarning: Bool
        public let isDanger: Bool
    }

    /// Non-idle status badge for Line 2 of strict 2-line conversation rows (H-01).
    public static func compactAgentStatusSummary(for agent: FfiAgentCard) -> CompactAgentStatusBadge? {
        if agent.isAwaitingPermission {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Approval required"),
                isWarning: true,
                isDanger: false
            )
        }
        let lower = agent.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("error") || lower.contains("fail") {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Failed"),
                isWarning: false,
                isDanger: true
            )
        }
        if agent.isForegroundRunning || agent.isAsyncWorkRunning {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Working"),
                isWarning: false,
                isDanger: false
            )
        }
        if lower.contains("cancel") || lower.contains("interrupt") || lower.contains("stopped") {
            return CompactAgentStatusBadge(
                label: OrbitL10n.tr("Stopped"),
                isWarning: false,
                isDanger: false
            )
        }
        return nil
    }

    /// Compact elapsed label from epoch ms (`now` / `3m` / `2h` / `4d`) for Briefing & Overview rows.
    public static func briefingElapsedLabel(
        timestampMs: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        guard timestampMs > 0 else { return "" }
        let diffSec = max(0, Int((nowMs - timestampMs) / 1000))
        if diffSec < 45 {
            return OrbitL10n.tr("now")
        } else if diffSec < 3600 {
            return OrbitL10n.fmt("%dm", diffSec / 60)
        } else if diffSec < 86400 {
            return OrbitL10n.fmt("%dh", diffSec / 3600)
        } else {
            return OrbitL10n.fmt("%dd", diffSec / 86400)
        }
    }

    /// Compact countdown label for armed timers / waits in Briefing Rail.
    public static func waitCountdownLabel(
        dueAtMs: Int64,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String {
        let diffSec = Int((dueAtMs - nowMs) / 1000)
        if diffSec <= 0 {
            return OrbitL10n.tr("due")
        }
        if diffSec < 60 {
            return "\(diffSec)s"
        }
        let mins = diffSec / 60
        if mins < 60 {
            return "\(mins)m"
        }
        let hours = mins / 60
        let remMins = mins % 60
        return remMins > 0 ? "\(hours)h \(remMins)m" : "\(hours)h"
    }
}

/// Shared Line-2 metadata strip for strict 2-line agent rows (`[OrbitProviderIcon 11pt][Model][Effort] · [Status] · [secondaryMeta]`, H-01).
public struct OrbitAgentMetaLineView: View {
    public let provider: FfiProviderKind
    public let modelLabel: String
    public let effortLabel: String?
    public let fallbackLabel: String
    public let statusText: String?
    public let statusColor: Color?
    public let statusEmphasis: Bool
    public let secondaryMeta: String?

    @Environment(\.orbitPalette) private var palette

    public init(
        provider: FfiProviderKind,
        modelLabel: String,
        effortLabel: String? = nil,
        fallbackLabel: String? = nil,
        statusText: String? = nil,
        statusColor: Color? = nil,
        statusEmphasis: Bool = false,
        secondaryMeta: String? = nil
    ) {
        self.provider = provider
        self.modelLabel = modelLabel
        self.effortLabel = effortLabel
        self.fallbackLabel = fallbackLabel ?? OrbitFormatters.providerShortLabel(provider)
        self.statusText = statusText
        self.statusColor = statusColor
        self.statusEmphasis = statusEmphasis
        self.secondaryMeta = secondaryMeta
    }

    public var body: some View {
        let trimmedModel = modelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let showModel = !trimmedModel.isEmpty && trimmedModel.lowercased() != "default"
        let trimmedEffort = effortLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedStatus = statusText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecondary = secondaryMeta?.trimmingCharacters(in: .whitespacesAndNewlines)

        HStack(spacing: 4) {
            OrbitProviderIcon(provider: provider, size: 11)
                .frame(width: 11, height: 11)

            if showModel {
                Text(trimmedModel)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let effort = trimmedEffort, !effort.isEmpty {
                    Text(effort)
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
            } else {
                Text(fallbackLabel)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
            }

            if let status = trimmedStatus, !status.isEmpty {
                Text("·")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgFaint)
                    .accessibilityHidden(true)

                Text(status)
                    .font(OrbitTypography.meta(statusEmphasis ? .medium : .regular))
                    .foregroundStyle(statusColor ?? palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
            }

            if let secondary = trimmedSecondary, !secondary.isEmpty {
                Text("·")
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgFaint)
                    .accessibilityHidden(true)

                Text(secondary)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Compact Liquid Glass Popover Primitives

private struct OrbitPopoverRowButtonStyle: ButtonStyle {
    let isSelected: Bool
    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                ZStack {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.activeRowFill.opacity(0.85))
                    }
                    if configuration.isPressed {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.subtleFill)
                    }
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .animation(
                OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion),
                value: configuration.isPressed
            )
    }
}

public struct OrbitPopoverSectionHeader: View {
    public let title: String
    public let trailing: String?

    @Environment(\.orbitPalette) private var palette

    public init(title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    public var body: some View {
        let trimmedTrailing = trailing?.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 8) {
            Text(title)
                .font(OrbitTypography.meta(.medium))
                .foregroundStyle(palette.fgMuted)
                .lineLimit(1)

            Spacer(minLength: 8)

            if let trimmedTrailing, !trimmedTrailing.isEmpty {
                Text(trimmedTrailing)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(minHeight: 24)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

public struct OrbitPopoverLeadingIcon: View {
    public let systemName: String?
    public let color: Color?

    @Environment(\.orbitPalette) private var palette

    public init(systemName: String?, color: Color? = nil) {
        self.systemName = systemName
        self.color = color
    }

    @ViewBuilder
    public var body: some View {
        if let systemName {
            Image(systemName: systemName)
                .font(OrbitTypography.iconSmall)
                .foregroundStyle(color ?? palette.fgSecondary)
                .frame(width: 16, alignment: .center)
                .accessibilityHidden(true)
        }
    }
}

public struct OrbitPopoverOptionRow<Leading: View, TrailingBadge: View>: View {
    public let title: String
    public let subtitle: String?
    public let isSelected: Bool
    public let action: () -> Void
    private let hasLeading: Bool
    private let leading: Leading
    private let trailingBadge: TrailingBadge

    @Environment(\.orbitPalette) private var palette

    public init(
        title: String,
        subtitle: String? = nil,
        isSelected: Bool,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailingBadge: () -> TrailingBadge
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isSelected: isSelected,
            hasLeading: Leading.self != EmptyView.self,
            action: action,
            leading: leading,
            trailingBadge: trailingBadge
        )
    }

    fileprivate init(
        title: String,
        subtitle: String? = nil,
        isSelected: Bool,
        hasLeading: Bool,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder trailingBadge: () -> TrailingBadge
    ) {
        self.title = title
        self.subtitle = subtitle
        self.isSelected = isSelected
        self.hasLeading = hasLeading
        self.action = action
        self.leading = leading()
        self.trailingBadge = trailingBadge()
    }

    public var body: some View {
        let trimmedSubtitle = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSubtitle = !(trimmedSubtitle?.isEmpty ?? true)
        let firstLineBoxHeight: CGFloat = 18

        Button(action: action) {
            HStack(alignment: hasSubtitle ? .top : .center, spacing: 8) {
                if hasLeading {
                    leading
                        .frame(minHeight: hasSubtitle ? firstLineBoxHeight : nil, alignment: .center)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(OrbitTypography.subhead(isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgPrimary.opacity(0.88))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let trimmedSubtitle, !trimmedSubtitle.isEmpty {
                        Text(trimmedSubtitle)
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                trailingBadge

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.fgPrimary)
                        .frame(height: hasSubtitle ? firstLineBoxHeight : nil, alignment: .center)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, hasSubtitle ? 8 : 10)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitPopoverRowButtonStyle(isSelected: isSelected))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension OrbitPopoverOptionRow where Leading == OrbitPopoverLeadingIcon, TrailingBadge == EmptyView {
    public init(
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        iconColor: Color? = nil,
        isSelected: Bool,
        action: @escaping () -> Void
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            isSelected: isSelected,
            hasLeading: systemImage != nil,
            action: action,
            leading: {
                OrbitPopoverLeadingIcon(systemName: systemImage, color: iconColor)
            },
            trailingBadge: { EmptyView() }
        )
    }
}

public struct OrbitPopoverActionRow: View {
    public let title: String
    public let systemImage: String
    public let action: () -> Void

    @Environment(\.orbitPalette) private var palette

    public init(title: String, systemImage: String, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 16, alignment: .center)
                    .accessibilityHidden(true)

                Text(title)
                    .font(OrbitTypography.subhead(.regular))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(OrbitPopoverRowButtonStyle(isSelected: false))
    }
}

private struct OrbitCompactPopoverBackgroundModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            content
        } else {
            content.presentationBackground(.ultraThinMaterial)
        }
        #else
        content.presentationBackground(.ultraThinMaterial)
        #endif
    }
}

public extension View {
    func orbitCompactPopover<PopoverContent: View>(
        isPresented: Binding<Bool>,
        arrowEdge: Edge = .top,
        palette: OrbitPalette,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) -> some View {
        self.popover(
            isPresented: isPresented,
            attachmentAnchor: .rect(.bounds),
            arrowEdge: arrowEdge
        ) {
            content()
                .environment(\.orbitPalette, palette)
                .presentationCompactAdaptation(.popover)
                .modifier(OrbitCompactPopoverBackgroundModifier())
        }
    }
}

/// Flow-wrapping layout for compact Launchpad pills & tags that automatically wraps onto new rows
/// within tight phone viewports instead of clipping past the trailing screen edge.
public struct OrbitFlowLayout: Layout {
    public var spacing: CGFloat
    public var rowSpacing: CGFloat
    public var alignment: HorizontalAlignment

    public struct Cache {
        var lastMaxWidth: CGFloat?
        var sizes: [CGSize] = []
    }

    public init(spacing: CGFloat = 8, rowSpacing: CGFloat = 8, alignment: HorizontalAlignment = .center) {
        self.spacing = spacing
        self.rowSpacing = rowSpacing
        self.alignment = alignment
    }

    public func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    public func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.lastMaxWidth = nil
        cache.sizes.removeAll(keepingCapacity: true)
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let maxWidth: CGFloat = {
            if let w = proposal.width, w.isFinite, w > 1 {
                return w
            }
            return .infinity
        }()
        let rows = computeRows(maxWidth: maxWidth, subviews: subviews, cache: &cache)
        let height = rows.enumerated().reduce(CGFloat(0)) { total, item in
            let rowHeight = item.element.map(\.size.height).max() ?? 0
            return total + rowHeight + (item.offset > 0 ? rowSpacing : 0)
        }
        let maxRowWidth = rows.map { row in
            row.enumerated().reduce(CGFloat(0)) { w, elem in
                w + elem.element.size.width + (elem.offset > 0 ? spacing : 0)
            }
        }.max() ?? 0
        let resolvedWidth = maxWidth.isFinite ? maxWidth : maxRowWidth
        return CGSize(width: resolvedWidth, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let rows = computeRows(maxWidth: max(1, bounds.width), subviews: subviews, cache: &cache)
        var y = bounds.minY
        for row in rows {
            let rowWidth = row.enumerated().reduce(CGFloat(0)) { w, elem in
                w + elem.element.size.width + (elem.offset > 0 ? spacing : 0)
            }
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x: CGFloat = {
                switch alignment {
                case .leading: return bounds.minX
                case .trailing: return bounds.maxX - rowWidth
                default: return bounds.minX + max(0, (bounds.width - rowWidth) / 2)
                }
            }()
            for item in row {
                item.subview.place(
                    at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                    proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += rowHeight + rowSpacing
        }
    }

    private func computeRows(
        maxWidth: CGFloat,
        subviews: Subviews,
        cache: inout Cache
    ) -> [[(subview: LayoutSubview, size: CGSize)]] {
        let widthKey = maxWidth.isFinite ? (maxWidth * 2).rounded() / 2 : CGFloat.infinity
        let sizes: [CGSize]
        if cache.lastMaxWidth == widthKey && cache.sizes.count == subviews.count {
            sizes = cache.sizes
        } else {
            let itemProposal = maxWidth.isFinite ? ProposedViewSize(width: maxWidth, height: nil) : .unspecified
            var measured: [CGSize] = []
            measured.reserveCapacity(subviews.count)
            for subview in subviews {
                var size = subview.sizeThatFits(itemProposal)
                if maxWidth.isFinite, size.width > maxWidth {
                    size.width = maxWidth
                }
                measured.append(size)
            }
            cache.lastMaxWidth = widthKey
            cache.sizes = measured
            sizes = measured
        }

        var rows: [[(subview: LayoutSubview, size: CGSize)]] = []
        var currentRow: [(subview: LayoutSubview, size: CGSize)] = []
        var currentWidth: CGFloat = 0

        for (index, subview) in subviews.enumerated() {
            let size = sizes[index]
            let needed = currentRow.isEmpty ? size.width : currentWidth + spacing + size.width
            if !currentRow.isEmpty && needed > maxWidth {
                rows.append(currentRow)
                currentRow = [(subview, size)]
                currentWidth = size.width
            } else {
                currentRow.append((subview, size))
                currentWidth = needed
            }
        }
        if !currentRow.isEmpty {
            rows.append(currentRow)
        }
        return rows
    }
}

// MARK: - Hex Color Extension

public extension Color {
    init(hex: String) {
        if let parsed = OrbitTimeLogic.parseHexColor(hex) {
            self.init(red: parsed.red, green: parsed.green, blue: parsed.blue, opacity: parsed.alpha)
        } else {
            self.init(red: 0, green: 0, blue: 0)
        }
    }
}
