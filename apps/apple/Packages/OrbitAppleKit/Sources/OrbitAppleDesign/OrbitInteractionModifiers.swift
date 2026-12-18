import OrbitAppleLogic
import SwiftUI

// MARK: - Unified Cross-Platform Hover & Pointer Micro-Interaction (iPhone Duo Pencil / iPad / macOS)

/// Unified subtle hover feedback shared across macOS pointers, iPad trackpads, and iPhone Duo
/// Apple Pencil (USB-C) hover—strictly respecting Reduce Motion (`OrbitMotion.resolve`).
public struct OrbitHoverHighlightModifier: ViewModifier {
    public let cornerRadius: CGFloat
    public let isSelected: Bool
    public let showsHairline: Bool

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    public init(
        cornerRadius: CGFloat = 8,
        isSelected: Bool = false,
        showsHairline: Bool = true
    ) {
        self.cornerRadius = cornerRadius
        self.isSelected = isSelected
        self.showsHairline = showsHairline
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let fillColor: Color = {
            if isSelected { return palette.activeRowFill }
            if isHovered { return palette.subtleFill }
            return Color.clear
        }()
        let showBorder = showsHairline && isHovered && !isSelected

        let styled = content
            .background(
                shape
                    .fill(fillColor)
                    .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            )
            .overlay {
                if showBorder {
                    shape.stroke(palette.hairline, lineWidth: 0.5)
                }
            }
            .contentShape(shape)
            .onHover { hovering in
                isHovered = hovering
            }

        #if os(iOS)
        return styled.hoverEffect(.highlight)
        #else
        return styled
        #endif
    }
}

public extension View {
    /// Applies Orbit's canonical Raycast/HIG hover surface across macOS pointers and iOS/iPhone Duo
    /// Apple Pencil & trackpad hover interactions.
    func orbitHoverHighlight(
        cornerRadius: CGFloat = 8,
        isSelected: Bool = false,
        showsHairline: Bool = true
    ) -> some View {
        modifier(
            OrbitHoverHighlightModifier(
                cornerRadius: cornerRadius,
                isSelected: isSelected,
                showsHairline: showsHairline
            )
        )
    }
}

// MARK: - iPhone Duo Crease-Safe Grid Layout Metrics

/// Resolves crease-safe column counts and inter-column spacing for card grids (avatars, quotas,
/// media galleries) so cards never straddle iPhone Duo's physical vertical hinge.
public struct OrbitCreaseSafeGridMetrics: Equatable, Sendable {
    public let columnCount: Int
    public let horizontalSpacing: CGFloat

    public init(columnCount: Int, horizontalSpacing: CGFloat) {
        self.columnCount = columnCount
        self.horizontalSpacing = horizontalSpacing
    }

    public static func resolve(
        for layout: OrbitResolvedViewportLayout,
        preferredColumns: Int = 3,
        baseSpacing: CGFloat = 10
    ) -> OrbitCreaseSafeGridMetrics {
        let columns = OrbitViewportLayoutClassifier.recommendedGridColumnCount(
            for: layout,
            preferredColumns: preferredColumns
        )
        let spacing = layout.verticalHingeClearance > 0
            ? max(baseSpacing, CGFloat(layout.verticalHingeClearance))
            : baseSpacing
        return OrbitCreaseSafeGridMetrics(
            columnCount: columns,
            horizontalSpacing: spacing
        )
    }
}
