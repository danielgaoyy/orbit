import AppKit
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

/// Converts `OrbitPalette` colors cleanly to `NSColor` for AppKit CoreText / CALayer surfaces.
extension NSColor {
    static func orbitHex(_ hex: String, alpha: CGFloat = 1.0) -> NSColor {
        guard let parsed = OrbitTimeLogic.parseHexColor(hex) else {
            return .labelColor
        }
        return NSColor(
            srgbRed: CGFloat(parsed.red),
            green: CGFloat(parsed.green),
            blue: CGFloat(parsed.blue),
            alpha: alpha * CGFloat(parsed.alpha)
        )
    }
}
