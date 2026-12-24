import CoreGraphics
import OrbitAppleLogic
import SwiftUI

// MARK: - Hex Color & Pure CoreGraphics Helpers

public extension Color {
    init(hex: String) {
        if let parsed = OrbitTimeLogic.parseHexColor(hex) {
            self.init(red: parsed.red, green: parsed.green, blue: parsed.blue, opacity: parsed.alpha)
        } else {
            self.init(red: 0, green: 0, blue: 0)
        }
    }
}

public enum OrbitCGColor {
    public static let sRGBSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public static func fromHex(_ hex: String, alphaOverride: CGFloat? = nil) -> CGColor {
        guard let parsed = OrbitTimeLogic.parseHexColor(hex) else {
            return CGColor(
                colorSpace: sRGBSpace,
                components: [0, 0, 0, alphaOverride ?? 1]
            ) ?? CGColor(gray: 0, alpha: alphaOverride ?? 1)
        }
        let alpha = alphaOverride ?? CGFloat(parsed.alpha)
        let components: [CGFloat] = [
            CGFloat(parsed.red),
            CGFloat(parsed.green),
            CGFloat(parsed.blue),
            alpha,
        ]
        return CGColor(colorSpace: sRGBSpace, components: components)
            ?? CGColor(gray: 0, alpha: alpha)
    }

    public static func withAlpha(_ color: CGColor, _ alpha: CGFloat) -> CGColor {
        color.copy(alpha: alpha) ?? color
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

// MARK: - Quiet Precision Palette (Calibrated to OKLCH ~258° Cool-Slate Neutral Axis)

public struct OrbitPalette: Equatable, Sendable {
    public let isDark: Bool
    /// `--surface-base` (`#FCFCFE` light / `#17181E` dark / `#0B0C10` Raycast obsidian)
    public let canvas: Color
    /// Grouped inset page backdrop (`#F1F3F6` light / `#111217` dark) behind raised cards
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
    /// `--border-subtle` (retina specular hairline)
    public let hairline: Color
    /// `--border-default`
    public let borderDefault: Color
    /// `--border-strong`
    public let borderStrong: Color
    public let subtleFill: Color
    public let activeRowFill: Color

    // Semantic Accents (Monochrome Primary + WCAG AA Semantic Signals)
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
    /// Linear-inspired calm indigo-periwinkle hyperlink ink (`#5562C8` light / `#8491EA` dark):
    /// clearly identifiable without macOS's electric neon `.linkColor` glare or overly dim slate.
    public let link: Color

    /// Canonical hex tokens shared by SwiftUI and AppKit rich-text renderers.
    public static let lightLinkHex = "#5562C8"
    public static let darkLinkHex = "#8491EA"
    public static let lightLinkHoverHex = "#3F4BB5"
    public static let darkLinkHoverHex = "#A3AEFF"

    /// Subtle translucent underline matching Linear's understated link decoration.
    public var linkUnderline: Color {
        link.opacity(isDark ? 0.34 : 0.30)
    }

    /// Hover-brightened Linear indigo link ink.
    public var linkHover: Color {
        Color(hex: isDark ? Self.darkLinkHoverHex : Self.lightLinkHoverHex)
    }

    /// Hover-deepened link underline ink.
    public var linkUnderlineHover: Color {
        linkHover.opacity(isDark ? 0.80 : 0.76)
    }

    /// Restrained Linear-style indigo focus ring for keyboard navigation & active composer focus.
    public var focusRing: Color {
        link.opacity(isDark ? 0.52 : 0.44)
    }

    /// Soft Surface Ladder step for user prompt bubbles over `canvas`.
    public var surfaceBubble: Color {
        isDark ? Color(hex: "#22242E") : Color(hex: "#F1F3F7")
    }

    public static func linkColor(isDark: Bool) -> Color {
        isDark ? raycastObsidian.link : light.link
    }

    public static func linkUnderlineColor(isDark: Bool) -> Color {
        isDark ? raycastObsidian.linkUnderline : light.linkUnderline
    }

    public static func linkHoverColor(isDark: Bool) -> Color {
        isDark ? raycastObsidian.linkHover : light.linkHover
    }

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
        accentViolet: Color(hex: "#6D28D9"),
        link: Color(hex: lightLinkHex)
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
        accentViolet: Color(hex: "#A78BFA"),
        link: Color(hex: darkLinkHex)
    )

    /// Deep Obsidian — Linear / macOS-harmonized dark desktop surface ramp
    /// (`#131419` recessed code -> `#14151B` drawer -> `#18191F` stage canvas -> `#1F212A` elevated -> `#262833` overlay)
    /// calibrated to sit seamlessly beside macOS Tahoe dark Liquid Glass sidebars without a harsh luminance cliff.
    public static let raycastObsidian = OrbitPalette(
        isDark: true,
        canvas: Color(hex: "#18191F"),
        groupedCanvas: Color(hex: "#121318"),
        drawer: Color(hex: "#14151B"),
        elevated: Color(hex: "#1F212A"),
        overlay: Color(hex: "#262833"),
        code: Color(hex: "#131419"),
        fgPrimary: Color(hex: "#F3F4F8"),
        fgSecondary: Color(hex: "#B5B9C9"),
        fgMuted: Color(hex: "#868B9E"),
        fgFaint: Color(hex: "#606578"),
        hairline: Color.white.opacity(0.075),
        borderDefault: Color.white.opacity(0.115),
        borderStrong: Color.white.opacity(0.20),
        subtleFill: Color.white.opacity(0.06),
        activeRowFill: Color.white.opacity(0.09),
        primary: Color(hex: "#F3F4F8"),
        onPrimary: Color(hex: "#121318"),
        direct: Color(hex: "#3ED598"),
        added: Color(hex: "#3ED598"),
        relay: Color(hex: "#A78BFA"),
        warning: Color(hex: "#F5B749"),
        danger: Color(hex: "#F87171"),
        removed: Color(hex: "#F87171"),
        accentSky: Color(hex: "#6FA8FF"),
        accentViolet: Color(hex: "#A78BFA"),
        link: Color(hex: darkLinkHex)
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
        accentViolet: Color(hex: "#A78BFA"),
        link: Color(hex: darkLinkHex)
    )

    public func providerBrandAccent(_ brand: OrbitProviderBrand) -> Color {
        switch brand {
        case .antigravity: return Color(hex: "#3186FF")
        case .codex: return Color(hex: "#6B8CFF")
        case .claudeCode: return Color(hex: "#D97757")
        case .openCode: return Color(hex: "#10B981")
        case .geminiCli: return Color(hex: "#4285F4")
        case .cursorAgent: return Color(hex: "#8B5CF6")
        case .copilot: return Color(hex: "#6366F1")
        case .goose: return Color(hex: "#F59E0B")
        case .pi: return Color(hex: "#EC4899")
        case .kimi: return Color(hex: "#06B6D4")
        case .cline: return Color(hex: "#14B8A6")
        case .mistralVibe: return Color(hex: "#F97316")
        case .augment: return Color(hex: "#3B82F6")
        case .dsh: return Color(hex: "#4D6BFE")
        case .acp: return Color(hex: "#64748B")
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

// MARK: - Strict 4-Tier Typography Scale (Mobile 18 / 15 / 13 / 12)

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

    public static let bodyLineSpacing: CGFloat = 5
    public static let subheadLineSpacing: CGFloat = 3
    public static let metaLineSpacing: CGFloat = 2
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
