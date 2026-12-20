import SwiftUI
import UIKit

struct StageComposerHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - iOS UIKit Extensions for Shared OrbitAppleDesign Tokens

public extension OrbitAppearanceMode {
    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public extension OrbitTypography {
    /// Native UIFont for exact PTY terminal character cell measurement (12pt monospaced)
    static let terminalUIFont: UIFont = UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private static let cachedTerminalCellMetrics: (width: CGFloat, height: CGFloat) = {
        let sample = ("M" as NSString).size(withAttributes: [.font: terminalUIFont])
        let cellWidth = max(sample.width, 7.2)
        let cellHeight = max(ceil(terminalUIFont.lineHeight) + metaLineSpacing, 16.0)
        return (cellWidth, cellHeight)
    }()

    static func terminalCellMetrics() -> (width: CGFloat, height: CGFloat) {
        cachedTerminalCellMetrics
    }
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
                        .overlay(Circle().stroke(palette.canvas, lineWidth: 2))
                        .offset(x: -4, y: 4)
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
