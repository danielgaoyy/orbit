import SwiftUI
import UIKit

// MARK: - Dynamic Type Metrics Helper

enum OrbitDynamicType {
    static func uiContentSizeCategory(for size: DynamicTypeSize) -> UIContentSizeCategory {
        switch size {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        @unknown default: return .large
        }
    }

    static func traitCollection(for size: DynamicTypeSize) -> UITraitCollection {
        UITraitCollection(preferredContentSizeCategory: uiContentSizeCategory(for: size))
    }

    static func cacheToken(for size: DynamicTypeSize) -> String {
        uiContentSizeCategory(for: size).rawValue
    }

    static func scaledValue(
        _ base: CGFloat,
        textStyle: UIFont.TextStyle,
        dynamicTypeSize: DynamicTypeSize,
        maximum: CGFloat? = nil
    ) -> CGFloat {
        let traits = traitCollection(for: dynamicTypeSize)
        let scaled = UIFontMetrics(forTextStyle: textStyle).scaledValue(for: base, compatibleWith: traits)
        if let maximum {
            return min(scaled, maximum)
        }
        return scaled
    }

    static func scaledLineSpacing(
        _ base: CGFloat,
        referenceSize: CGFloat,
        textStyle: UIFont.TextStyle,
        dynamicTypeSize: DynamicTypeSize,
        maxScale: CGFloat = 1.35
    ) -> CGFloat {
        guard referenceSize > 0 else { return base }
        let scaledRef = scaledValue(referenceSize, textStyle: textStyle, dynamicTypeSize: dynamicTypeSize)
        let factor = max(0.85, min(maxScale, scaledRef / referenceSize))
        return (base * factor * 2).rounded() / 2
    }

    private static let fontCache: NSCache<NSString, UIFont> = {
        let cache = NSCache<NSString, UIFont>()
        cache.countLimit = 256
        return cache
    }()

    static func scaledFont(
        size: CGFloat,
        weight: UIFont.Weight,
        textStyle: UIFont.TextStyle,
        dynamicTypeSize: DynamicTypeSize,
        italic: Bool = false,
        monospaced: Bool = false,
        monospacedDigits: Bool = false,
        maximumPointSize: CGFloat
    ) -> UIFont {
        let key = "\(Int((size * 4).rounded()))|\(Int((weight.rawValue * 1000).rounded()))|\(textStyle.rawValue)|\(cacheToken(for: dynamicTypeSize))|\(italic ? 1 : 0)\(monospaced ? 1 : 0)\(monospacedDigits ? 1 : 0)|\(Int((maximumPointSize * 4).rounded()))" as NSString
        if let cached = fontCache.object(forKey: key) {
            return cached
        }
        var base: UIFont
        if monospaced {
            base = UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        } else if monospacedDigits {
            base = UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        } else {
            base = UIFont.systemFont(ofSize: size, weight: weight)
        }
        if italic,
           let desc = base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            base = UIFont(descriptor: desc, size: size)
        }
        let traits = traitCollection(for: dynamicTypeSize)
        let scaled = UIFontMetrics(forTextStyle: textStyle).scaledFont(
            for: base,
            maximumPointSize: maximumPointSize,
            compatibleWith: traits
        )
        fontCache.setObject(scaled, forKey: key)
        return scaled
    }
}

// MARK: - Shared Block Card Chrome & Horizontal Overflow Fade

struct OrbitBlockHeaderBar<Leading: View, Trailing: View>: View {
    @Environment(\.orbitPalette) private var palette
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: OrbitSpacing.xs) {
            leading()
                .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: OrbitSpacing.xs)
            trailing()
                .layoutPriority(1)
        }
        .padding(.leading, OrbitSpacing.md)
        .padding(.trailing, OrbitSpacing.xs)
        .frame(minHeight: OrbitSpacing.hitTarget)
        .background(palette.isDark ? Color.white.opacity(0.03) : Color.black.opacity(0.024))
    }
}

private struct OrbitBlockCardModifier: ViewModifier {
    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    var cornerRadius: CGFloat = 12

    func body(content: Content) -> some View {
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        let borderColor = palette.isDark ? palette.borderDefault : palette.hairline
        content
            .background(palette.code)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: strokeWidth)
            )
    }
}

extension View {
    func orbitBlockCard(cornerRadius: CGFloat = 12) -> some View {
        self.modifier(OrbitBlockCardModifier(cornerRadius: cornerRadius))
    }
}

private struct OrbitHorizontalScrollMetrics: Equatable {
    let minX: CGFloat
    let contentWidth: CGFloat
}

private struct OrbitHorizontalScrollMetricsKey: PreferenceKey {
    static var defaultValue: OrbitHorizontalScrollMetrics? = nil
    static func reduce(value: inout OrbitHorizontalScrollMetrics?, nextValue: () -> OrbitHorizontalScrollMetrics?) {
        if let next = nextValue() {
            value = next
        }
    }
}

private struct OrbitEdgeFadeState: Equatable {
    var left: Bool = false
    var right: Bool = false
}

private final class OrbitScrollMetricsStore: ObservableObject {
    var latestMetrics: OrbitHorizontalScrollMetrics?
}

/// Native horizontal `ScrollView` with palette-independent soft edge fades driven strictly by live overflow.
/// Does not attach any custom `UIPanGestureRecognizer` so window-level drawer swipe arbitration remains unified.
struct OrbitHorizontalScrollFadeContainer<Content: View>: View {
    var showsIndicators: Bool = true
    var fadeWidth: CGFloat = 18
    var onViewportWidthChanged: ((CGFloat) -> Void)? = nil
    @ViewBuilder let content: () -> Content

    @State private var viewportWidth: CGFloat = 0
    @State private var fadeState = OrbitEdgeFadeState()
    @StateObject private var metricsStore = OrbitScrollMetricsStore()

    private let spaceName = "orbit.horizontal.scroll.fade"

    var body: some View {
        scrollBody
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .mask(edgeFadeMask)
    }

    @ViewBuilder
    private var scrollBody: some View {
        if #available(iOS 18.0, *) {
            ScrollView(.horizontal, showsIndicators: showsIndicators) {
                content()
            }
            .onScrollGeometryChange(for: OrbitHorizontalScrollMetrics.self) { geo in
                OrbitHorizontalScrollMetrics(
                    minX: ((-geo.contentOffset.x - geo.contentInsets.leading) * 2).rounded() / 2,
                    contentWidth: (geo.contentSize.width * 2).rounded() / 2
                )
            } action: { _, metrics in
                metricsStore.latestMetrics = metrics
                recomputeFade(metrics: metrics, viewport: viewportWidth)
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                (geo.containerSize.width * 2).rounded() / 2
            } action: { _, width in
                updateViewport(width)
            }
        } else {
            ScrollView(.horizontal, showsIndicators: showsIndicators) {
                content()
                    .background(
                        GeometryReader { proxy in
                            let frame = proxy.frame(in: .named(spaceName))
                            Color.clear.preference(
                                key: OrbitHorizontalScrollMetricsKey.self,
                                value: OrbitHorizontalScrollMetrics(
                                    minX: (frame.minX * 2).rounded() / 2,
                                    contentWidth: (frame.width * 2).rounded() / 2
                                )
                            )
                        }
                    )
            }
            .coordinateSpace(name: spaceName)
            .onPreferenceChange(OrbitHorizontalScrollMetricsKey.self) { metrics in
                guard let metrics else { return }
                metricsStore.latestMetrics = metrics
                recomputeFade(metrics: metrics, viewport: viewportWidth)
            }
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            updateViewport(geo.size.width)
                        }
                        .onChange(of: geo.size.width) { _, newWidth in
                            updateViewport(newWidth)
                        }
                }
            )
        }
    }

    @ViewBuilder
    private var edgeFadeMask: some View {
        if fadeState.left || fadeState.right {
            HStack(spacing: 0) {
                if fadeState.left {
                    LinearGradient(
                        colors: [Color.black.opacity(0.08), Color.black],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: fadeWidth)
                }
                Color.black
                if fadeState.right {
                    LinearGradient(
                        colors: [Color.black, Color.black.opacity(0.08)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: fadeWidth)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        } else {
            Color.black
        }
    }

    private func updateViewport(_ width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        if abs(viewportWidth - width) > 0.5 {
            viewportWidth = width
            onViewportWidthChanged?(width)
            if let latest = metricsStore.latestMetrics {
                recomputeFade(metrics: latest, viewport: width)
            }
        }
    }

    private func recomputeFade(metrics: OrbitHorizontalScrollMetrics, viewport: CGFloat) {
        guard viewport > 1, metrics.contentWidth > 0 else { return }
        let overflow = metrics.contentWidth - viewport
        guard overflow > 2 else {
            let next = OrbitEdgeFadeState(left: false, right: false)
            if fadeState != next { fadeState = next }
            return
        }
        let hiddenLeft = -metrics.minX
        let hiddenRight = metrics.contentWidth + metrics.minX - viewport
        let next = OrbitEdgeFadeState(
            left: hiddenLeft > 2,
            right: hiddenRight > 2
        )
        if fadeState != next {
            fadeState = next
        }
    }
}
