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
        guard overflow > 1.5 else {
            let next = OrbitEdgeFadeState(left: false, right: false)
            if fadeState != next { fadeState = next }
            return
        }
        let hiddenLeft = -metrics.minX
        let hiddenRight = metrics.contentWidth + metrics.minX - viewport
        let next = OrbitEdgeFadeState(
            left: hiddenLeft > 1.5,
            right: hiddenRight > 1.5
        )
        if fadeState != next {
            fadeState = next
        }
    }
}

// MARK: - Thread-Safe LRU Styled Text Cache (H-21)

/// Thread-safe `NSCache`-backed cache for pre-styled `NSAttributedString` prose/code
/// and SwiftUI `AttributedString` table cells, keyed by `(rowKey, blockVersion, headingLevel, isDark, sizeCategory)`
/// so virtualized Stage cell reuse performs zero redundant Markdown styling work.
final class OrbitStyledTextCache: @unchecked Sendable {
    static let shared = OrbitStyledTextCache()

    private final class SwiftAttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private final class LineSplitBox: NSObject {
        let lines: [String]
        let sourceRaw: String?
        init(lines: [String], sourceRaw: String?) {
            self.lines = lines
            self.sourceRaw = sourceRaw
        }
    }

    private let attributedStrings: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 2048
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private let streamingAttributedStrings: NSCache<NSString, NSAttributedString> = {
        let cache = NSCache<NSString, NSAttributedString>()
        cache.countLimit = 64
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private let swiftAttributedStrings: NSCache<NSString, SwiftAttributedBox> = {
        let cache = NSCache<NSString, SwiftAttributedBox>()
        cache.countLimit = 1024
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private let streamingSwiftAttributedStrings: NSCache<NSString, SwiftAttributedBox> = {
        let cache = NSCache<NSString, SwiftAttributedBox>()
        cache.countLimit = 64
        cache.totalCostLimit = 1 * 1024 * 1024
        return cache
    }()

    private final class SegmentBox: NSObject {
        let segments: [MarkdownRenderSegment]
        let containsMath: Bool
        let sourceBlocks: [FfiRichBlock]?
        let sourceFallback: String?
        init(
            segments: [MarkdownRenderSegment],
            containsMath: Bool,
            sourceBlocks: [FfiRichBlock]? = nil,
            sourceFallback: String? = nil
        ) {
            self.segments = segments
            self.containsMath = containsMath
            self.sourceBlocks = sourceBlocks
            self.sourceFallback = sourceFallback
        }
    }

    private let markdownSegments: NSCache<NSString, SegmentBox> = {
        let cache = NSCache<NSString, SegmentBox>()
        cache.countLimit = 512
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    private let streamingMarkdownSegments: NSCache<NSString, SegmentBox> = {
        let cache = NSCache<NSString, SegmentBox>()
        cache.countLimit = 16
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    private let lineSplits: NSCache<NSString, LineSplitBox> = {
        let cache = NSCache<NSString, LineSplitBox>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    fileprivate func segments(
        forKey key: String,
        expectedBlocks: [FfiRichBlock]? = nil,
        expectedFallback: String? = nil,
        isStreaming: Bool = false,
        build: () -> (segments: [MarkdownRenderSegment], containsMath: Bool)
    ) -> (segments: [MarkdownRenderSegment], containsMath: Bool, verifiedCacheable: Bool) {
        let targetCache = isStreaming ? streamingMarkdownSegments : markdownSegments
        let nsKey = key as NSString
        if let cached = targetCache.object(forKey: nsKey) {
            let blocksMatch = expectedBlocks == nil || cached.sourceBlocks == expectedBlocks
            let fallbackMatch = expectedFallback == nil || cached.sourceFallback == expectedFallback
            if blocksMatch && fallbackMatch {
                return (cached.segments, cached.containsMath, true)
            }
            let built = build()
            return (built.segments, built.containsMath, false)
        }
        let built = build()
        let cost = max(128, built.segments.count * 256 + (expectedFallback?.utf8.count ?? 0))
        targetCache.setObject(
            SegmentBox(
                segments: built.segments,
                containsMath: built.containsMath,
                sourceBlocks: expectedBlocks,
                sourceFallback: expectedFallback
            ),
            forKey: nsKey,
            cost: cost
        )
        return (built.segments, built.containsMath, true)
    }

    func splitLines(for rawCode: String, contentHash: String = "") -> [String] {
        let isKeyed = !contentHash.isEmpty
        let key = isKeyed
            ? "h:\(contentHash)"
            : "r:\(rawCode.utf8.count):\(rawCode.hashValue)"
        let nsKey = key as NSString
        if let cached = lineSplits.object(forKey: nsKey) {
            if isKeyed || cached.sourceRaw == rawCode {
                return cached.lines
            }
            return Self.computeSplitLines(rawCode)
        }
        let split = Self.computeSplitLines(rawCode)
        let cost = max(64, rawCode.utf8.count + split.count * 16)
        lineSplits.setObject(
            LineSplitBox(lines: split, sourceRaw: isKeyed ? nil : rawCode),
            forKey: nsKey,
            cost: cost
        )
        return split
    }

    private static func computeSplitLines(_ rawCode: String) -> [String] {
        var split = rawCode.components(separatedBy: "\n")
        if split.count > 1 && split.last == "" {
            split.removeLast()
        }
        return split
    }

    enum TextMeasureIdentity: Hashable {
        case keyed(String)
        case unkeyed(length: Int, fingerprint: Int)
    }

    struct MeasurementKey: Hashable {
        let identity: TextMeasureIdentity
        let roundedWidth: Int?
        let maxLines: Int
        let stretchesToWidth: Bool
        let contentSizeCategory: UIContentSizeCategory
        let layoutDirection: UIUserInterfaceLayoutDirection
    }

    static func unkeyedFingerprint(for text: NSAttributedString) -> Int {
        var hasher = Hasher()
        let len = text.length
        hasher.combine(len)
        hasher.combine(text.string)
        if len > 0 {
            let maxSampledRuns = 24
            var runCount = 0
            var location = 0
            while location < len && runCount < maxSampledRuns {
                var effectiveRange = NSRange(location: 0, length: 0)
                if let font = text.attribute(.font, at: location, effectiveRange: &effectiveRange) as? UIFont {
                    hasher.combine(font.fontName)
                    hasher.combine(Int((font.pointSize * 10).rounded()))
                    hasher.combine(effectiveRange.length)
                } else {
                    hasher.combine(effectiveRange.length)
                }
                if let para = text.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle {
                    hasher.combine(Int((para.lineSpacing * 10).rounded()))
                    hasher.combine(Int((para.paragraphSpacing * 10).rounded()))
                    hasher.combine(Int((para.paragraphSpacingBefore * 10).rounded()))
                    hasher.combine(Int((para.firstLineHeadIndent * 10).rounded()))
                    hasher.combine(Int((para.headIndent * 10).rounded()))
                }
                let step = max(1, effectiveRange.length)
                location += step
                runCount += 1
            }
            if location < len {
                let tailIndex = len - 1
                if let tailFont = text.attribute(.font, at: tailIndex, effectiveRange: nil) as? UIFont {
                    hasher.combine(tailFont.fontName)
                    hasher.combine(Int((tailFont.pointSize * 10).rounded()))
                }
            }
        }
        return hasher.finalize()
    }

    private final class MeasurementCacheKey: NSObject {
        let value: MeasurementKey

        init(_ value: MeasurementKey) {
            self.value = value
        }

        override var hash: Int { value.hashValue }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? MeasurementCacheKey else { return false }
            return value == other.value
        }
    }

    private let textMeasurements: NSCache<MeasurementCacheKey, NSValue> = {
        let cache = NSCache<MeasurementCacheKey, NSValue>()
        cache.countLimit = 4096
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private let streamingTextMeasurements: NSCache<MeasurementCacheKey, NSValue> = {
        let cache = NSCache<MeasurementCacheKey, NSValue>()
        cache.countLimit = 128
        cache.totalCostLimit = 256 * 1024
        return cache
    }()

    private let colorLock = NSLock()
    private var hexColorMap: [String: Color] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.evictAll()
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func evictAll() {
        attributedStrings.removeAllObjects()
        streamingAttributedStrings.removeAllObjects()
        swiftAttributedStrings.removeAllObjects()
        streamingSwiftAttributedStrings.removeAllObjects()
        textMeasurements.removeAllObjects()
        streamingTextMeasurements.removeAllObjects()
        markdownSegments.removeAllObjects()
        streamingMarkdownSegments.removeAllObjects()
        lineSplits.removeAllObjects()
        colorLock.lock()
        hexColorMap.removeAll(keepingCapacity: false)
        colorLock.unlock()
    }

    static func proseKey(
        rowKey: String,
        blockVersion: String,
        headingLevel: UInt8,
        isDark: Bool,
        sizeCategory: String = ""
    ) -> String {
        if sizeCategory.isEmpty {
            return "p|\(rowKey)|\(blockVersion)|h\(headingLevel)|\(isDark ? 1 : 0)"
        }
        return "p|\(rowKey)|\(blockVersion)|h\(headingLevel)|\(isDark ? 1 : 0)|\(sizeCategory)"
    }

    static func codeKey(
        rowKey: String,
        blockVersion: String,
        showLineNumbers: Bool,
        visibleLineCount: Int,
        isDark: Bool,
        sizeCategory: String = ""
    ) -> String {
        if sizeCategory.isEmpty {
            return "c|\(rowKey)|\(blockVersion)|ln\(showLineNumbers ? 1 : 0)|v\(visibleLineCount)|\(isDark ? 1 : 0)"
        }
        return "c|\(rowKey)|\(blockVersion)|ln\(showLineNumbers ? 1 : 0)|v\(visibleLineCount)|\(isDark ? 1 : 0)|\(sizeCategory)"
    }

    func styledProse(
        rowKey: String,
        blockVersion: String,
        headingLevel: UInt8,
        isDark: Bool,
        sizeCategory: String = "",
        isStreaming: Bool = false,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        let key = Self.proseKey(
            rowKey: rowKey,
            blockVersion: blockVersion,
            headingLevel: headingLevel,
            isDark: isDark,
            sizeCategory: sizeCategory
        )
        return attributedString(forKey: key, isStreaming: isStreaming, build: build)
    }

    func styledCode(
        rowKey: String,
        blockVersion: String,
        showLineNumbers: Bool,
        visibleLineCount: Int,
        isDark: Bool,
        sizeCategory: String = "",
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        let key = Self.codeKey(
            rowKey: rowKey,
            blockVersion: blockVersion,
            showLineNumbers: showLineNumbers,
            visibleLineCount: visibleLineCount,
            isDark: isDark,
            sizeCategory: sizeCategory
        )
        return attributedString(forKey: key, build: build)
    }

    func attributedString(
        forKey key: String,
        isStreaming: Bool = false,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        let targetCache = isStreaming ? streamingAttributedStrings : attributedStrings
        let nsKey = key as NSString
        if let hit = targetCache.object(forKey: nsKey) {
            return hit
        }
        let built = build()
        targetCache.setObject(built, forKey: nsKey, cost: max(64, built.length * 4))
        return built
    }

    func swiftAttributedString(
        forKey key: String,
        isStreaming: Bool = false,
        build: () -> AttributedString
    ) -> AttributedString {
        let targetCache = isStreaming ? streamingSwiftAttributedStrings : swiftAttributedStrings
        let nsKey = key as NSString
        if let hit = targetCache.object(forKey: nsKey) {
            return hit.value
        }
        let built = build()
        targetCache.setObject(
            SwiftAttributedBox(built),
            forKey: nsKey,
            cost: max(64, built.characters.count * 4)
        )
        return built
    }

    func measuredSize(forKey key: MeasurementKey, isStreaming: Bool = false, build: () -> CGSize) -> CGSize {
        let targetCache = isStreaming ? streamingTextMeasurements : textMeasurements
        let nsKey = MeasurementCacheKey(key)
        if let hit = targetCache.object(forKey: nsKey) {
            return hit.cgSizeValue
        }
        let size = build()
        targetCache.setObject(NSValue(cgSize: size), forKey: nsKey, cost: 128)
        return size
    }

    func cachedColor(hex: String, isDark: Bool, fallback: Color) -> Color {
        let key = "\(isDark ? "d" : "l"):\(hex)"
        colorLock.lock()
        if let hit = hexColorMap[key] {
            colorLock.unlock()
            return hit
        }
        colorLock.unlock()

        let resolved: Color
        if !isDark {
            let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            var rgb: UInt64 = 0
            Scanner(string: clean).scanHexInt64(&rgb)
            let r = Double((rgb >> 16) & 0xFF) / 255.0
            let g = Double((rgb >> 8) & 0xFF) / 255.0
            let b = Double(rgb & 0xFF) / 255.0
            let luminance = 0.299 * r + 0.587 * g + 0.114 * b
            resolved = luminance > 0.78 ? fallback : Color(red: r * 0.72, green: g * 0.72, blue: b * 0.72)
        } else {
            resolved = Color(hex: hex)
        }

        colorLock.lock()
        if hexColorMap.count > 256 {
            hexColorMap.removeAll(keepingCapacity: true)
        }
        hexColorMap[key] = resolved
        colorLock.unlock()
        return resolved
    }
}

// MARK: - Stage File & Editor Link Logic (H-14 Parity)

enum OrbitStageLinkAction: Equatable {
    case openFile(OrbitPathLogic.FileTarget)
    case openExternalWeb(URL)
    case openMailto(URL)
    case openMathLightbox(title: String, tex: String, mathMl: String?)
    case blocked
    case ignored
}

enum OrbitStageLinkLogic {
    private static let disallowedSchemes: [String] = [
        "javascript:",
        "data:",
        "vbscript:",
        "blob:",
        "about:",
        "intent:",
        "content:",
        "android.resource:",
        "android-app:"
    ]

    private static let editorFilePrefixes: [String] = [
        "vscode://file/",
        "vscode-insiders://file/",
        "cursor://file/",
        "zed://file/"
    ]

    private static let editorDirectPrefixes: [String] = [
        "vscode://",
        "vscode-insiders://",
        "cursor://",
        "zed://"
    ]

    /// Safely encodes any raw Markdown link href (including relative workspace paths,
    /// spaces, `#L12-L40`, `:12:5`, and editor URLs) into a `URL` suitable for
    /// `NSAttributedString.Key.link` / `AttributedString.link`. Returns `nil` for disallowed schemes.
    static func encodeLinkAttributeURL(rawUrl: String) -> URL? {
        let trimmed = stripLeadingControlChars(rawUrl)
        guard !trimmed.isEmpty else { return nil }
        if isDisallowedScheme(trimmed) {
            return nil
        }
        if let direct = URL(string: trimmed),
           let scheme = direct.scheme?.lowercased(),
           (["http", "https", "mailto", "file", "vscode", "vscode-insiders", "cursor", "zed"].contains(scheme)
               || OrbitExternalLinkLogic.isSafeNonWebSchemeLink(trimmed)) {
            return direct
        }
        // Wrap arbitrary relative/local paths or unescaped editor URLs so neither
        // UITextView nor SwiftUI Text drops them or mangles `#L12-L40` / `:12:5`.
        let encoded = Data(trimmed.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "orbit-link://open?raw=\(encoded)")
    }

    static func encodeMathLightboxURL(tex: String, mathMl: String?) -> URL? {
        let texB64 = Data(tex.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var urlStr = "orbit-math://open?tex=\(texB64)"
        if let mathMl, !mathMl.isEmpty {
            let mlB64 = Data(mathMl.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            urlStr += "&ml=\(mlB64)"
        }
        return URL(string: urlStr)
    }

    static func isDisallowedScheme(_ raw: String) -> Bool {
        let normalized = stripLeadingControlChars(raw).lowercased()
        return disallowedSchemes.contains { normalized.hasPrefix($0) }
    }

    static func parse(url: URL, workspaceCwd: String? = nil) -> OrbitStageLinkAction {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "orbit-math" {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let texEncoded = comps.queryItems?.first(where: { $0.name == "tex" })?.value,
               let tex = decodeBase64Url(texEncoded), !tex.isEmpty {
                let mlEncoded = comps.queryItems?.first(where: { $0.name == "ml" })?.value
                let mathMl = mlEncoded.flatMap(decodeBase64Url)
                return .openMathLightbox(title: OrbitL10n.tr("Math Formula"), tex: tex, mathMl: mathMl)
            }
            return .ignored
        }
        if scheme == "orbit-link" {
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let rawEncoded = comps.queryItems?.first(where: { $0.name == "raw" })?.value,
               let raw = decodeBase64Url(rawEncoded) {
                return parse(rawLink: raw, workspaceCwd: workspaceCwd)
            }
            return .ignored
        }
        return parse(rawLink: url.absoluteString, workspaceCwd: workspaceCwd)
    }

    static func parse(rawLink: String, workspaceCwd: String? = nil) -> OrbitStageLinkAction {
        let trimmed = stripLeadingControlChars(rawLink)
        guard !trimmed.isEmpty else { return .ignored }

        // 1. Strict dangerous scheme rejection
        if isDisallowedScheme(trimmed) {
            return .blocked
        }

        let lower = trimmed.lowercased()

        // 2. Pure in-document fragment (`#section`)
        if trimmed.hasPrefix("#") {
            return .ignored
        }

        // 3. External web links
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            if let url = URL(string: trimmed) {
                return .openExternalWeb(url)
            }
            return .ignored
        }

        // 4. Mailto links
        if lower.hasPrefix("mailto:") {
            if let url = URL(string: trimmed) {
                return .openMailto(url)
            }
            return .ignored
        }

        // 5. Editor & `file://` deep links (`vscode://file/`, `vscode-insiders://`, `cursor://file/`, `zed://file/`, `file://`)
        if lower.hasPrefix("file://") {
            let stripped = extractFileUrlBody(trimmed)
            if let target = parseFilePathAndLocation(stripped, workspaceCwd: workspaceCwd) {
                return .openFile(target)
            }
            return .ignored
        }

        for prefix in editorFilePrefixes {
            if lower.hasPrefix(prefix) {
                let rest = String(trimmed.dropFirst(prefix.count))
                let decoded = rest.removingPercentEncoding ?? rest
                let normalized = ensureLeadingSlashIfUnixAbsolute(decoded)
                if let target = parseFilePathAndLocation(normalized, workspaceCwd: workspaceCwd) {
                    return .openFile(target)
                }
                return .ignored
            }
        }

        for prefix in editorDirectPrefixes {
            if lower.hasPrefix(prefix) {
                var rest = String(trimmed.dropFirst(prefix.count))
                if rest.lowercased().hasPrefix("file/") {
                    rest = String(rest.dropFirst("file/".count))
                } else if rest.lowercased().hasPrefix("/file/") {
                    rest = String(rest.dropFirst("/file/".count))
                }
                let decoded = rest.removingPercentEncoding ?? rest
                let normalized = ensureLeadingSlashIfUnixAbsolute(decoded)
                if let target = parseFilePathAndLocation(normalized, workspaceCwd: workspaceCwd) {
                    return .openFile(target)
                }
                return .ignored
            }
        }

        // 6. Safe non-web URI schemes (`tel:`, `sms:`, custom `app://...`) route to the OS,
        // while keeping Windows drive letters (`C:\...`) and `path:12` colon suffixes as file links.
        if OrbitExternalLinkLogic.isSafeNonWebSchemeLink(trimmed) {
            if let url = URL(string: trimmed) {
                return .openExternalWeb(url)
            }
            return .ignored
        }
        if hasUnrecognizedScheme(trimmed) {
            return .ignored
        }

        // 7. Bare absolute or workspace-relative file paths (`src/foo.rs#L12-L40`, `foo.swift:12:5`, `./README.md#12`)
        let decoded = trimmed.removingPercentEncoding ?? trimmed
        if looksLikeFilePath(decoded), let target = parseFilePathAndLocation(decoded, workspaceCwd: workspaceCwd) {
            return .openFile(target)
        }

        // Fallback to existing core link logic
        switch OrbitMarkdownLinkLogic.parseLink(trimmed, workspaceCwd: workspaceCwd) {
        case let .filePath(target):
            return .openFile(target)
        case let .externalWeb(url):
            return .openExternalWeb(url)
        case let .mailto(url):
            return .openMailto(url)
        case .anchor, .unknown:
            return .ignored
        }
    }

    /// Parses `#L12-L40`, `#L12-40`, `#L12C5`, `#L12`, `#12-40`, `#12`, `:12-20`, `:12:5`, `:12`
    /// and resolves relative to `workspaceCwd` when applicable.
    static func parseFilePathAndLocation(_ rawInput: String, workspaceCwd: String? = nil) -> OrbitPathLogic.FileTarget? {
        var working = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        // Drop query string if present (unless part of filename)
        if let qIdx = working.firstIndex(of: "?"), !working.contains("#") {
            working = String(working[..<qIdx])
        }

        var line: Int? = nil
        var endLine: Int? = nil

        // Fragment-based locations: `#L12-L40`, `#L12-40`, `#L12C5`, `#L12`, `#12-40`, `#12`
        if let hashIdx = working.lastIndex(of: "#") {
            let fragment = String(working[working.index(after: hashIdx)...])
            let base = String(working[..<hashIdx])
            let parsed = parseLineFragment(fragment)
            if parsed.line != nil {
                line = parsed.line
                endLine = parsed.endLine
                working = base
            }
        }

        // Colon-based locations: `:12-20`, `:12:5`, `:12`
        if line == nil {
            let parsed = stripTrailingColonLocation(working)
            if parsed.line != nil {
                working = parsed.path
                line = parsed.line
                endLine = parsed.endLine
            }
        }

        working = working.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !working.isEmpty else { return nil }

        // Normalize leading `./`
        while working.hasPrefix("./") {
            working = String(working.dropFirst(2))
        }

        // Strip workspaceCwd prefix if matching so workspace file viewer resolves cleanly
        if let cwd = workspaceCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let cleanCwd = cwd.hasSuffix("/") ? String(cwd.dropLast()) : cwd
            if working.hasPrefix(cleanCwd + "/") {
                working = String(working.dropFirst(cleanCwd.count + 1))
            }
        }

        guard !working.isEmpty else { return nil }
        return OrbitPathLogic.FileTarget(path: working, line: line, endLine: endLine)
    }

    private static func parseLineFragment(_ fragment: String) -> (line: Int?, endLine: Int?) {
        let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }

        // Strip optional leading `L` / `l`
        let upper = trimmed.uppercased()
        let cleaned = upper.hasPrefix("L") ? String(upper.dropFirst()) : upper

        // Handle range `12-L40`, `12-40`, `12C5-L40C2`
        if let dashIdx = cleaned.firstIndex(of: "-") {
            let leftPart = String(cleaned[..<dashIdx])
            var rightPart = String(cleaned[cleaned.index(after: dashIdx)...])
            if rightPart.hasPrefix("L") {
                rightPart = String(rightPart.dropFirst())
            }
            let startNum = leadingPositiveInt(leftPart)
            let endNum = leadingPositiveInt(rightPart)
            if let startNum {
                return (startNum, endNum)
            }
            return (nil, nil)
        }

        // Handle `12C5` or `12:5` or `12`
        if let num = leadingPositiveInt(cleaned) {
            return (num, nil)
        }
        return (nil, nil)
    }

    private static func leadingPositiveInt(_ raw: String) -> Int? {
        var digits = ""
        for ch in raw {
            if ch.isNumber {
                digits.append(ch)
            } else if ch == "C" || ch == ":" {
                break
            } else {
                return nil
            }
        }
        guard !digits.isEmpty, let value = Int(digits), value > 0 else { return nil }
        return value
    }

    private static func stripTrailingColonLocation(_ path: String) -> (path: String, line: Int?, endLine: Int?) {
        // Handle `:12-20` at end
        if let lastColon = path.lastIndex(of: ":") {
            let suffix = String(path[path.index(after: lastColon)...])
            let base = String(path[..<lastColon])
            if !base.isEmpty && base.count > 1 {
                if let dashIdx = suffix.firstIndex(of: "-") {
                    let s1 = String(suffix[..<dashIdx])
                    let s2 = String(suffix[suffix.index(after: dashIdx)...])
                    if let l1 = Int(s1), l1 > 0, let l2 = Int(s2), l2 > 0 {
                        return (base, l1, l2)
                    }
                }
                if let lastNum = Int(suffix), lastNum > 0 {
                    // Check for `:line:col`
                    if let prevColon = base.lastIndex(of: ":") {
                        let prevSuffix = String(base[base.index(after: prevColon)...])
                        let prevBase = String(base[..<prevColon])
                        if !prevBase.isEmpty && prevBase.count > 1, let lineNum = Int(prevSuffix), lineNum > 0 {
                            return (prevBase, lineNum, nil)
                        }
                    }
                    return (base, lastNum, nil)
                }
            }
        }
        return (path, nil, nil)
    }

    private static func extractFileUrlBody(_ raw: String) -> String {
        if let url = URL(string: raw), url.isFileURL {
            let p = url.path
            if let frag = url.fragment, !frag.isEmpty {
                return "\(p)#\(frag)"
            }
            return p
        }
        var rest = String(raw.dropFirst("file://".count))
        if rest.lowercased().hasPrefix("localhost/") {
            rest = String(rest.dropFirst("localhost".count))
        }
        return rest.removingPercentEncoding ?? rest
    }

    private static func ensureLeadingSlashIfUnixAbsolute(_ path: String) -> String {
        if path.hasPrefix("/") { return path }
        // Keep Windows paths (`C:/...` or `C:\...`) untouched
        if path.count >= 2 {
            let idx1 = path.index(after: path.startIndex)
            if path[path.startIndex].isLetter && path[idx1] == ":" {
                return path
            }
        }
        let firstSeg = path.split(separator: "/").first.map(String.init) ?? ""
        if ["Users", "home", "var", "tmp", "opt", "etc", "Volumes", "Workspace", "root"].contains(firstSeg) {
            return "/" + path
        }
        return path
    }

    private static func hasUnrecognizedScheme(_ raw: String) -> Bool {
        guard let colonIdx = raw.firstIndex(of: ":") else { return false }
        let prefix = String(raw[..<colonIdx])
        // Windows drive letter (`C:\...`) or single char is not a scheme
        if prefix.count <= 1 { return false }
        // File paths with line numbers (`src/foo.rs:12`) have `/` or `.` before `:`
        if prefix.contains("/") || prefix.contains(".") || prefix.contains("\\") { return false }
        let afterColon = raw[raw.index(after: colonIdx)...]
        // `README:12` where after colon is purely digits/range is a line suffix, not a scheme
        if let first = afterColon.first, first.isNumber { return false }
        return prefix.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" }
    }

    private static func looksLikeFilePath(_ raw: String) -> Bool {
        if raw.hasPrefix("/") || raw.hasPrefix("./") || raw.hasPrefix("../") || raw.hasPrefix("~/") {
            return true
        }
        if raw.contains("/") {
            return true
        }
        // Single filename with extension or line anchor (e.g. `Cargo.toml#L12`, `Package.swift:8`)
        let basePart = raw
            .split(separator: "#", maxSplits: 1).first.map(String.init) ?? raw
        let namePart = basePart
            .split(separator: ":", maxSplits: 1).first.map(String.init) ?? basePart
        if let dotIdx = namePart.lastIndex(of: "."), dotIdx > namePart.startIndex, dotIdx < namePart.index(before: namePart.endIndex) {
            let ext = namePart[namePart.index(after: dotIdx)...]
            return ext.count <= 12 && ext.allSatisfy { $0.isLetter || $0.isNumber }
        }
        return false
    }

    private static func stripLeadingControlChars(_ raw: String) -> String {
        raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
    }

    private static func decodeBase64Url(_ encoded: String) -> String? {
        var b64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Inline Code / Math Rounded Pill Renderer (TextKit 1)

private extension NSAttributedString.Key {
    static let orbitInlinePill = OrbitInlineCodeTextLogic.attributeKey
}

private final class OrbitInlinePillStyle: NSObject {
    let color: UIColor
    let cornerRadius: CGFloat
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat

    init(
        color: UIColor,
        cornerRadius: CGFloat = 4.5,
        horizontalPadding: CGFloat = 2.0,
        verticalPadding: CGFloat = 1.5
    ) {
        self.color = color
        self.cornerRadius = cornerRadius
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? OrbitInlinePillStyle else { return false }
        return color.isEqual(other.color)
            && cornerRadius == other.cornerRadius
            && horizontalPadding == other.horizontalPadding
            && verticalPadding == other.verticalPadding
    }

    override var hash: Int {
        var hasher = Hasher()
        hasher.combine(color)
        hasher.combine(cornerRadius)
        hasher.combine(horizontalPadding)
        hasher.combine(verticalPadding)
        return hasher.finalize()
    }
}

/// TextKit 1 layout manager that draws tight, rounded per-line backgrounds for `.orbitInlinePill`
/// runs. Unlike standard `NSAttributedString.Key.backgroundColor`, this anchors every segment to
/// actual laid-out glyph positions so wrapped inline code inside indented list items never bleeds
/// into the `headIndent` bullet gutter, skips trailing soft-wrap spaces, and leaves vertical
/// breathing room between stacked wrapped lines.
private final class OrbitInlinePillLayoutManager: NSLayoutManager {
    /// Set by `OrbitSelectableTextView` on content sync so plain prose, prompts, thinking text,
    /// code blocks, and line-number gutters skip `.orbitInlinePill` attribute enumeration in O(1).
    var hasInlinePills: Bool = false

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard hasInlinePills,
              let storage = textStorage,
              storage.length > 0,
              glyphsToShow.length > 0,
              let ctx = UIGraphicsGetCurrentContext() else {
            return
        }
        let nsString = storage.string as NSString
        let visibleCharRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard visibleCharRange.length > 0 else { return }
        var saved = false

        storage.enumerateAttribute(.orbitInlinePill, in: visibleCharRange, options: []) { value, attrCharRange, _ in
            guard let style = value as? OrbitInlinePillStyle, attrCharRange.length > 0 else { return }
            let runGlyphRange = glyphRange(forCharacterRange: attrCharRange, actualCharacterRange: nil)
            guard runGlyphRange.length > 0 else { return }
            let visibleRunGlyphs = NSIntersectionRange(runGlyphRange, glyphsToShow)
            guard visibleRunGlyphs.length > 0 else { return }

            enumerateLineFragments(forGlyphRange: visibleRunGlyphs) { lineRect, lineUsedRect, textContainer, lineGlyphRange, _ in
                var segRange = NSIntersectionRange(runGlyphRange, lineGlyphRange)
                guard segRange.length > 0 else { return }

                let isWrappedContinuation = segRange.location > runGlyphRange.location
                let continuesOntoNextLine = NSMaxRange(segRange) < NSMaxRange(runGlyphRange)

                // Trim control/null glyphs and soft-wrap trailing whitespace so wrapped runs never
                // paint an orphaned grey tail past the last visible character on the line.
                while segRange.length > 0 {
                    let lastGlyph = NSMaxRange(segRange) - 1
                    let prop = self.propertyForGlyph(at: lastGlyph)
                    if prop.contains(.controlCharacter) || prop.contains(.null) {
                        segRange.length -= 1
                        continue
                    }
                    let charIdx = self.characterIndexForGlyph(at: lastGlyph)
                    if charIdx < nsString.length {
                        let ch = nsString.character(at: charIdx)
                        let isNewline = (ch == 0x0A || ch == 0x0D)
                        let isSoftWrapSpace = continuesOntoNextLine && (ch == 0x20 || ch == 0x09)
                        if isNewline || isSoftWrapSpace {
                            segRange.length -= 1
                            continue
                        }
                    }
                    break
                }

                // Trim leading control/null glyphs and any soft-wrap space on continuation lines.
                while segRange.length > 0 {
                    let firstGlyph = segRange.location
                    let prop = self.propertyForGlyph(at: firstGlyph)
                    if prop.contains(.controlCharacter) || prop.contains(.null) {
                        segRange.location += 1
                        segRange.length -= 1
                        continue
                    }
                    let charIdx = self.characterIndexForGlyph(at: firstGlyph)
                    if charIdx < nsString.length {
                        let ch = nsString.character(at: charIdx)
                        let isNewline = (ch == 0x0A || ch == 0x0D)
                        let isLeadingWrapSpace = isWrappedContinuation && (ch == 0x20 || ch == 0x09)
                        if isNewline || isLeadingWrapSpace {
                            segRange.location += 1
                            segRange.length -= 1
                            continue
                        }
                    }
                    break
                }

                guard segRange.length > 0 else { return }

                let firstLoc = self.location(forGlyphAt: segRange.location)
                let lineOriginX = lineRect.minX
                let startLocX = lineOriginX + firstLoc.x
                let isAtLineStart = segRange.location == lineGlyphRange.location

                let endGlyph = NSMaxRange(segRange)
                let rawMinX: CGFloat
                let rawMaxX: CGFloat
                if endGlyph < NSMaxRange(lineGlyphRange) {
                    let nextProp = self.propertyForGlyph(at: endGlyph)
                    let nextIsControl = nextProp.contains(.controlCharacter) || nextProp.contains(.null)
                    if nextIsControl {
                        // Followed by a hard newline: end flush with the line's used glyph edge.
                        rawMinX = max(startLocX, lineUsedRect.minX)
                        rawMaxX = min(lineUsedRect.maxX, textContainer.size.width)
                    } else {
                        let nextLocX = lineOriginX + self.location(forGlyphAt: endGlyph).x
                        if nextLocX > startLocX {
                            // LTR fast path: skips redundant `boundingRect(forGlyphRange:in:)` call.
                            rawMinX = startLocX
                            rawMaxX = nextLocX
                        } else {
                            // RTL / BiDi fallback: compute exact glyph bounds clamped to used line.
                            let glyphBounds = self.boundingRect(forGlyphRange: segRange, in: textContainer)
                            rawMinX = max(glyphBounds.minX, lineUsedRect.minX)
                            rawMaxX = min(glyphBounds.maxX, lineUsedRect.maxX)
                        }
                    }
                } else {
                    let glyphBounds = self.boundingRect(forGlyphRange: segRange, in: textContainer)
                    rawMinX = max(startLocX, lineUsedRect.minX)
                    rawMaxX = min(max(glyphBounds.maxX, lineUsedRect.maxX), textContainer.size.width)
                }

                guard rawMaxX > rawMinX else { return }

                let firstCharIdx = min(self.characterIndexForGlyph(at: segRange.location), storage.length - 1)
                let runFont = (storage.attribute(.font, at: firstCharIdx, effectiveRange: nil) as? UIFont)
                    ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                let baselineY = lineRect.minY + firstLoc.y
                let unclampedTop = baselineY - runFont.ascender - style.verticalPadding
                let unclampedBottom = baselineY - runFont.descender + style.verticalPadding
                let minTop = lineRect.minY + 0.25
                let maxBottom = max(minTop + 1, lineRect.maxY - 0.75)
                let pillTop = max(minTop, unclampedTop)
                let pillBottom = min(maxBottom, unclampedBottom)
                guard pillBottom > pillTop else { return }

                let maxContainerWidth = textContainer.size.width.isFinite && textContainer.size.width > 0
                    ? textContainer.size.width
                    : rawMaxX + style.horizontalPadding
                // Preserve clean left margin alignment: never spill past x = 0 or into a list item's
                // hanging-indent bullet gutter.
                let lineAnchorX = isAtLineStart ? max(startLocX, lineUsedRect.minX) : lineUsedRect.minX
                let leftFloor = max(0, lineAnchorX - style.horizontalPadding)
                let pillMinX = max(leftFloor, rawMinX - style.horizontalPadding)
                let pillMaxX = min(maxContainerWidth, rawMaxX + style.horizontalPadding)
                guard pillMaxX > pillMinX else { return }

                let rect = CGRect(
                    x: origin.x + pillMinX,
                    y: origin.y + pillTop,
                    width: pillMaxX - pillMinX,
                    height: pillBottom - pillTop
                )
                if !saved {
                    ctx.saveGState()
                    saved = true
                }
                style.color.setFill()
                let radius = min(style.cornerRadius, min(rect.width, rect.height) * 0.5)
                let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
                ctx.addPath(path)
                ctx.fillPath()
            }
        }
        if saved {
            ctx.restoreGState()
        }
    }
}

private final class OrbitSelectableUITextView: UITextView {
    let pillLayoutManager: OrbitInlinePillLayoutManager

    init(frame: CGRect, textContainer: NSTextContainer, pillLayoutManager: OrbitInlinePillLayoutManager) {
        self.pillLayoutManager = pillLayoutManager
        super.init(frame: frame, textContainer: textContainer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func copy(_ sender: Any?) {
        let sel = selectedRange
        if sel.length > 0, let attributed = attributedText {
            let normalized = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(in: attributed, range: sel)
            let raw = (attributed.string as NSString).substring(with: NSIntersectionRange(sel, NSRange(location: 0, length: attributed.length)))
            if normalized != raw {
                UIPasteboard.general.string = normalized
                return
            }
        }
        super.copy(sender)
    }
}

/// Bounded main-actor reuse pool for `OrbitSelectableUITextView` + shared TextKit 1 measurement stack.
/// SwiftUI `LazyVStack` tears down and rebuilds `UIViewRepresentable` rows during rapid scrolling and
/// scrollbar thumb scrubbing; recycling configured TextKit 1 text views cuts mount+layout cost by ~6×.
@MainActor
private final class OrbitSelectableTextViewPool {
    static let shared = OrbitSelectableTextViewPool()

    private static let maxPoolSize = 28
    private static let emptyAttributed = NSAttributedString()
    private static let unboundedExtent: CGFloat = 10_000_000

    private var pool: [OrbitSelectableUITextView] = []
    private var lastKnownProseWidth: CGFloat = 358
    private var observers: [NSObjectProtocol] = []

    // Shared scratch stack for cold `sizeThatFits` measurements (avoids 3 ObjC allocations per miss).
    private let measureStorage = NSTextStorage()
    private let measureLayoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.usesFontLeading = true
        return lm
    }()
    private let measureContainer: NSTextContainer = {
        let tc = NSTextContainer(size: CGSize(width: 358, height: 10_000_000))
        tc.lineFragmentPadding = 0
        return tc
    }()

    private init() {
        pool.reserveCapacity(Self.maxPoolSize)
        measureLayoutManager.addTextContainer(measureContainer)
        measureStorage.addLayoutManager(measureLayoutManager)

        let center = NotificationCenter.default
        let memObs = center.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }
        let bgObs = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.drain() }
        }
        observers = [memObs, bgObs]
    }

    func recordObservedWidth(_ width: CGFloat) {
        guard width.isFinite, width >= 120, width <= 2000 else { return }
        lastKnownProseWidth = width
    }

    func dequeue() -> OrbitSelectableUITextView {
        while let reused = pool.popLast() {
            // Never hand SwiftUI a view still attached to an outgoing PlatformViewHost or window.
            guard reused.superview == nil, reused.window == nil else { continue }
            reused.textContainer.size = CGSize(width: lastKnownProseWidth, height: Self.unboundedExtent)
            return reused
        }
        let storage = NSTextStorage()
        let layoutManager = OrbitInlinePillLayoutManager()
        layoutManager.usesFontLeading = true
        let container = NSTextContainer(size: CGSize(width: lastKnownProseWidth, height: Self.unboundedExtent))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        let view = OrbitSelectableUITextView(
            frame: CGRect(x: 0, y: 0, width: lastKnownProseWidth, height: 1),
            textContainer: container,
            pillLayoutManager: layoutManager
        )
        view.isEditable = false
        view.isScrollEnabled = false
        view.showsVerticalScrollIndicator = false
        view.showsHorizontalScrollIndicator = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.dataDetectorTypes = []
        view.linkTextAttributes = [:]
        view.adjustsFontForContentSizeCategory = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func recycle(_ view: OrbitSelectableUITextView) {
        if view.isFirstResponder {
            view.resignFirstResponder()
        }
        view.delegate = nil
        view.selectedTextRange = nil
        view.pillLayoutManager.hasInlinePills = false
        view.textStorage.setAttributedString(Self.emptyAttributed)
        view.textContainer.maximumNumberOfLines = 0
        view.textContainer.lineBreakMode = .byWordWrapping
        view.linkTextAttributes = [:]
        view.overrideUserInterfaceStyle = .unspecified
        view.isHidden = false
        view.alpha = 1
        // Defer returning the view to the pool past the current SwiftUI teardown commit so a
        // same-transaction `makeUIView` never reparents a UIView still owned by an outgoing host.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard view.superview == nil, view.window == nil else { return }
                guard self.pool.count < Self.maxPoolSize else { return }
                guard !self.pool.contains(where: { $0 === view }) else { return }
                self.pool.append(view)
            }
        }
    }

    func measure(
        _ text: NSAttributedString,
        constrainedWidth: CGFloat?,
        maxLines: Int,
        stretchesToWidth: Bool
    ) -> CGSize {
        guard text.length > 0 else {
            return CGSize(width: stretchesToWidth ? (constrainedWidth ?? 1) : 1, height: 1)
        }
        let containerWidth = constrainedWidth ?? Self.unboundedExtent
        measureContainer.size = CGSize(width: containerWidth, height: Self.unboundedExtent)
        measureContainer.maximumNumberOfLines = maxLines
        measureContainer.lineBreakMode = maxLines > 0 ? .byTruncatingTail : .byWordWrapping
        measureStorage.setAttributedString(text)
        measureLayoutManager.ensureLayout(for: measureContainer)
        let used = measureLayoutManager.usedRect(for: measureContainer)
        // Release reference to potentially large attributed string immediately after measuring.
        measureStorage.setAttributedString(Self.emptyAttributed)
        let height = max(1, ceil(used.height))
        if let safeProposed = constrainedWidth {
            if stretchesToWidth {
                return CGSize(width: safeProposed, height: height)
            }
            let tightWidth = min(safeProposed, max(1, ceil(used.width) + 2))
            return CGSize(width: tightWidth, height: height)
        }
        return CGSize(width: max(1, ceil(used.width) + 2), height: height)
    }

    func drain() {
        pool.removeAll(keepingCapacity: false)
    }
}

private func orbitContainsInlinePillAttribute(_ text: NSAttributedString) -> Bool {
    guard text.length > 0 else { return false }
    var found = false
    text.enumerateAttribute(.orbitInlinePill, in: NSRange(location: 0, length: text.length), options: []) { value, _, stop in
        if value != nil {
            found = true
            stop.pointee = true
        }
    }
    return found
}

// MARK: - Native Auto-Sizing Selectable TextView (Genuine iOS Range Selection)

struct OrbitSelectableTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    var stretchesToProposedWidth: Bool = true
    var maxLines: Int = 0
    var isDarkAppearance: Bool = false
    var linkColor: UIColor = .label
    var workspaceCwd: String? = nil
    var onQuoteSelection: ((String) -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenMathLightbox: ((OrbitLightboxContent) -> Void)? = nil
    var cacheKey: String? = nil
    var isStreaming: Bool = false
    var isSelectable: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let view = OrbitSelectableTextViewPool.shared.dequeue()
        view.isSelectable = isSelectable
        view.isUserInteractionEnabled = isSelectable
        view.tintColor = linkColor
        // Preserve per-run foreground colors & underlines (e.g., sky-blue inline math links vs prose links).
        view.linkTextAttributes = [:]
        view.delegate = context.coordinator
        view.setContentHuggingPriority(stretchesToProposedWidth ? .defaultLow : .required, for: .horizontal)
        syncContentIfNeeded(on: view, coordinator: context.coordinator)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.parent = self
        uiView.setContentHuggingPriority(stretchesToProposedWidth ? .defaultLow : .required, for: .horizontal)
        syncContentIfNeeded(on: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: UITextView, coordinator: Coordinator) {
        coordinator.lastAttributedText = nil
        coordinator.lastCacheKey = nil
        coordinator.lastMeasuredText = nil
        coordinator.lastMeasurement = nil
        if let pooled = uiView as? OrbitSelectableUITextView {
            OrbitSelectableTextViewPool.shared.recycle(pooled)
        } else {
            uiView.delegate = nil
        }
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let coordinator = context.coordinator
        coordinator.parent = self

        let measurementWidth = proposal.width.flatMap { $0.isFinite && $0 > 1 ? $0 : nil }
        if let measurementWidth, stretchesToProposedWidth {
            OrbitSelectableTextViewPool.shared.recordObservedWidth(measurementWidth)
            if abs(uiView.textContainer.size.width - measurementWidth) > 0.5 && uiView.bounds.width <= 1 {
                uiView.textContainer.size = CGSize(width: measurementWidth, height: 10_000_000)
            }
        }
        let roundedWidth = measurementWidth.map { Int(($0 * 4).rounded()) }
        let contentSizeCategory = uiView.traitCollection.preferredContentSizeCategory
        let layoutDirection = uiView.effectiveUserInterfaceLayoutDirection

        if let prevText = coordinator.lastMeasuredText,
           prevText === attributedText,
           let cached = coordinator.lastMeasurement,
           cached.roundedWidth == roundedWidth,
           cached.maxLines == maxLines,
           cached.stretchesToWidth == stretchesToProposedWidth,
           cached.contentSizeCategory == contentSizeCategory,
           cached.layoutDirection == layoutDirection {
            if let safeProposed = measurementWidth, stretchesToProposedWidth {
                return CGSize(width: safeProposed, height: cached.size.height)
            }
            return cached.size
        }

        let identity: OrbitStyledTextCache.TextMeasureIdentity
        if let cacheKey, !cacheKey.isEmpty {
            identity = .keyed(cacheKey)
        } else {
            identity = .unkeyed(
                length: attributedText.length,
                fingerprint: OrbitStyledTextCache.unkeyedFingerprint(for: attributedText)
            )
        }

        let measureKey = OrbitStyledTextCache.MeasurementKey(
            identity: identity,
            roundedWidth: roundedWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToProposedWidth,
            contentSizeCategory: contentSizeCategory,
            layoutDirection: layoutDirection
        )

        let measured = OrbitStyledTextCache.shared.measuredSize(forKey: measureKey, isStreaming: isStreaming) {
            Self.measureAttributedText(
                attributedText,
                constrainedWidth: measurementWidth,
                maxLines: maxLines,
                stretchesToWidth: stretchesToProposedWidth
            )
        }
        coordinator.lastMeasuredText = attributedText
        coordinator.lastMeasurement = Coordinator.CachedMeasurement(
            roundedWidth: roundedWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToProposedWidth,
            contentSizeCategory: contentSizeCategory,
            layoutDirection: layoutDirection,
            size: measured
        )

        if let safeProposed = measurementWidth, stretchesToProposedWidth {
            return CGSize(width: safeProposed, height: measured.height)
        }
        return measured
    }

    @MainActor
    private static func measureAttributedText(
        _ text: NSAttributedString,
        constrainedWidth: CGFloat?,
        maxLines: Int,
        stretchesToWidth: Bool
    ) -> CGSize {
        OrbitSelectableTextViewPool.shared.measure(
            text,
            constrainedWidth: constrainedWidth,
            maxLines: maxLines,
            stretchesToWidth: stretchesToWidth
        )
    }

    private func syncContentIfNeeded(on uiView: UITextView, coordinator: Coordinator) {
        if coordinator.lastIsDark != isDarkAppearance {
            uiView.overrideUserInterfaceStyle = isDarkAppearance ? .dark : .light
            coordinator.lastIsDark = isDarkAppearance
        }
        if coordinator.lastIsSelectable != isSelectable {
            uiView.isSelectable = isSelectable
            uiView.isUserInteractionEnabled = isSelectable
            coordinator.lastIsSelectable = isSelectable
        }
        if coordinator.lastMaxLines != maxLines {
            uiView.textContainer.maximumNumberOfLines = maxLines
            uiView.textContainer.lineBreakMode = maxLines > 0 ? .byTruncatingTail : .byWordWrapping
            coordinator.lastMaxLines = maxLines
        }
        if coordinator.lastLinkColor != linkColor {
            uiView.tintColor = linkColor
            uiView.linkTextAttributes = [:]
            coordinator.lastLinkColor = linkColor
        }
        let unchanged: Bool
        if let prev = coordinator.lastAttributedText {
            if prev === attributedText {
                unchanged = true
            } else if let cacheKey, !cacheKey.isEmpty, coordinator.lastCacheKey == cacheKey {
                unchanged = true
            } else {
                unchanged = prev.isEqual(to: attributedText)
            }
        } else {
            unchanged = false
        }
        if !unchanged {
            if let pooled = uiView as? OrbitSelectableUITextView {
                pooled.pillLayoutManager.hasInlinePills = orbitContainsInlinePillAttribute(attributedText)
            }
            uiView.textStorage.setAttributedString(attributedText)
            coordinator.lastAttributedText = attributedText
            coordinator.lastCacheKey = cacheKey
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        struct CachedMeasurement {
            let roundedWidth: Int?
            let maxLines: Int
            let stretchesToWidth: Bool
            let contentSizeCategory: UIContentSizeCategory
            let layoutDirection: UIUserInterfaceLayoutDirection
            let size: CGSize
        }

        var parent: OrbitSelectableTextView
        var lastAttributedText: NSAttributedString?
        var lastCacheKey: String?
        var lastMaxLines: Int?
        var lastIsDark: Bool?
        var lastLinkColor: UIColor?
        var lastIsSelectable: Bool?
        var lastMeasuredText: NSAttributedString?
        var lastMeasurement: CachedMeasurement?

        init(parent: OrbitSelectableTextView) {
            self.parent = parent
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard let onQuote = parent.onQuoteSelection,
                  range.length > 0,
                  let attributed = textView.attributedText else {
                return nil
            }
            let selected = OrbitInlineCodeTextLogic.plainTextNormalizingInlinePills(in: attributed, range: range)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !selected.isEmpty else { return nil }

            let quoteAction = UIAction(
                title: OrbitL10n.tr("Quote"),
                image: UIImage(systemName: "text.quote")
            ) { _ in
                onQuote(selected)
                textView.selectedTextRange = nil
            }
            var actions = suggestedActions
            actions.insert(quoteAction, at: min(1, actions.count))
            return UIMenu(children: actions)
        }

        @available(iOS 17.0, *)
        func textView(
            _ textView: UITextView,
            primaryActionFor textItem: UITextItem,
            defaultAction: UIAction
        ) -> UIAction? {
            guard case let .link(url) = textItem.content else {
                return defaultAction
            }
            switch OrbitStageLinkLogic.parse(url: url, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                return UIAction { [weak self] _ in
                    self?.parent.onOpenFileLink?(target)
                }
            case let .openExternalWeb(externalUrl):
                return UIAction { _ in
                    OrbitExternalLinkRouter.open(externalUrl)
                }
            case let .openMailto(mailtoUrl):
                return UIAction { _ in
                    OrbitExternalLinkRouter.open(mailtoUrl)
                }
            case let .openMathLightbox(title, tex, mathMl):
                return UIAction { [weak self] _ in
                    self?.parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                }
            case .blocked, .ignored:
                return nil
            }
        }

        @available(iOS 17.0, *)
        func textView(
            _ textView: UITextView,
            menuConfigurationFor textItem: UITextItem,
            defaultMenu: UIMenu
        ) -> UITextItem.MenuConfiguration? {
            guard case let .link(url) = textItem.content else {
                return UITextItem.MenuConfiguration(menu: defaultMenu)
            }
            // Use `preview: nil` so custom `orbit-link://` / `orbit-math://` URIs are never leaked
            // and private/local links never trigger unsolicited link-preview fetches.
            switch OrbitStageLinkLogic.parse(url: url, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                let displayPath = target.line.map { "\(target.path):\($0)" } ?? target.path
                let openAction = UIAction(
                    title: OrbitL10n.tr("Open File"),
                    image: UIImage(systemName: "doc.text")
                ) { [weak self] _ in
                    self?.parent.onOpenFileLink?(target)
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Path"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = displayPath
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: displayPath, children: [openAction, copyAction])
                )
            case let .openExternalWeb(externalUrl):
                let title = externalUrl.host ?? externalUrl.absoluteString
                let openAction = UIAction(
                    title: OrbitL10n.tr("Open in Browser"),
                    image: UIImage(systemName: "safari")
                ) { _ in
                    OrbitExternalLinkRouter.open(externalUrl)
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Link"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = externalUrl.absoluteString
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: title, children: [openAction, copyAction])
                )
            case let .openMailto(mailtoUrl):
                let address = mailtoUrl.absoluteString.replacingOccurrences(
                    of: "mailto:",
                    with: "",
                    options: [.caseInsensitive, .anchored]
                )
                let openAction = UIAction(
                    title: OrbitL10n.tr("Open"),
                    image: UIImage(systemName: "envelope")
                ) { _ in
                    OrbitExternalLinkRouter.open(mailtoUrl)
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Link"),
                    image: UIImage(systemName: "doc.on.doc")
                ) { _ in
                    UIPasteboard.general.string = address
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: address, children: [openAction, copyAction])
                )
            case let .openMathLightbox(title, tex, mathMl):
                let expandAction = UIAction(
                    title: OrbitL10n.tr("Expand Math Formula"),
                    image: UIImage(systemName: "arrow.up.left.and.arrow.down.right")
                ) { [weak self] _ in
                    self?.parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                }
                let copyAction = UIAction(
                    title: OrbitL10n.tr("Copy Math Formula"),
                    image: UIImage(systemName: "square.on.square")
                ) { _ in
                    UIPasteboard.general.string = tex
                    OrbitHaptics.trigger(.light)
                }
                return UITextItem.MenuConfiguration(
                    preview: nil,
                    menu: UIMenu(title: title, children: [expandAction, copyAction])
                )
            case .blocked, .ignored:
                return nil
            }
        }

        // iOS 16.4–16.7 fallback delegate; ignore long-press preview/presentActions so text selection doesn't fire navigation.
        @available(iOS, deprecated: 17.0)
        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            guard interaction == .invokeDefaultAction else { return false }
            switch OrbitStageLinkLogic.parse(url: URL, workspaceCwd: parent.workspaceCwd) {
            case let .openFile(target):
                parent.onOpenFileLink?(target)
                return false
            case let .openExternalWeb(externalUrl):
                OrbitExternalLinkRouter.open(externalUrl)
                return false
            case let .openMailto(mailtoUrl):
                OrbitExternalLinkRouter.open(mailtoUrl)
                return false
            case let .openMathLightbox(title, tex, mathMl):
                parent.onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                return false
            case .blocked, .ignored:
                return false
            }
        }
    }
}

// MARK: - Markdown Models & RichMarkdownView

struct MarkdownTableModel: Equatable {
    let alignments: [FfiTableAlignment]
    let headers: [[FfiInlineSpan]]
    let rows: [[[FfiInlineSpan]]]

    init(
        alignments: [FfiTableAlignment] = [],
        headers: [[FfiInlineSpan]],
        rows: [[[FfiInlineSpan]]]
    ) {
        self.alignments = alignments
        self.headers = headers
        self.rows = rows
    }

    var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    func alignment(forColumn col: Int) -> FfiTableAlignment {
        guard col < alignments.count else { return .none }
        return alignments[col]
    }
}

private enum MarkdownRenderSegment {
    case prose([FfiRichBlock])
    case checkListItem(checked: Bool, depth: UInt8, spans: [FfiInlineSpan])
    case blockQuote([FfiInlineSpan])
    case horizontalRule
    case mathBlock(tex: String, mathMl: String, unicodeFallback: String?)
    case media(url: String, alt: String, mediaKind: String)
    case codeBlock(
        language: String,
        rawCode: String,
        lines: [FfiHighlightedLine],
        resolvedDiagramKind: FfiDiagramKind?,
        contentHash: String
    )
    case table(MarkdownTableModel)
}

private func resolveRustDiagramKind(_ raw: String?) -> FfiDiagramKind? {
    switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "mermaid": return .mermaid
    case "svg": return .svg
    case "graphviz", "dot": return .graphviz
    default: return nil
    }
}

private func spansPotentiallyContainMath(_ spans: [FfiInlineSpan]) -> Bool {
    spans.contains { span in
        guard !span.inlineCode else { return false }
        return span.mathMl != nil || span.mathUnicode != nil || span.mathComplex || span.text.contains("$")
    }
}

private func trimmedLeadingWhitespace(_ s: String) -> String {
    guard let idx = s.firstIndex(where: { !$0.isWhitespace }) else { return "" }
    return idx == s.startIndex ? s : String(s[idx...])
}

private func trimmedTrailingWhitespace(_ s: String) -> String {
    guard let idx = s.lastIndex(where: { !$0.isWhitespace }) else { return "" }
    let end = s.index(after: idx)
    return end == s.endIndex ? s : String(s[..<end])
}

struct RichMarkdownView: View, Equatable {
    let blocks: [FfiRichBlock]
    var fallbackText: String = ""
    var isStreaming: Bool = false
    var workspaceCwd: String? = nil
    var mediaHostId: String? = nil
    var rowKey: String? = nil
    var blockVersion: String? = nil
    var onQuoteSelection: ((String) -> Void)? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenMathLightbox: ((OrbitLightboxContent) -> Void)? = nil

    static func == (lhs: RichMarkdownView, rhs: RichMarkdownView) -> Bool {
        guard lhs.isStreaming == rhs.isStreaming,
              lhs.workspaceCwd == rhs.workspaceCwd,
              lhs.mediaHostId == rhs.mediaHostId,
              lhs.rowKey == rhs.rowKey,
              lhs.blockVersion == rhs.blockVersion else {
            return false
        }
        if let lVer = lhs.blockVersion, !lVer.isEmpty, lhs.rowKey != nil, lVer == rhs.blockVersion,
           lhs.blocks.count == rhs.blocks.count, lhs.fallbackText.utf8.count == rhs.fallbackText.utf8.count {
            return true
        }
        return lhs.fallbackText == rhs.fallbackText && lhs.blocks == rhs.blocks
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var mathLightboxContent: OrbitLightboxContent? = nil

    /// Box-drawing border & corner glyphs excluding standalone `│` so genuine `│`-delimited
    /// rows aren't contradicted while ASCII box art frames are still rejected cleanly.
    private static let boxBorderCharacters: Set<Character> = [
        "┃", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼",
        "─", "━", "═", "║", "╔", "╗", "╚", "╝", "╠", "╣", "╦", "╩", "╬"
    ]

    private static let strongMathCharacters = CharacterSet(
        charactersIn: "^=≤≥≠≈×÷±∞∑∫√∂∇∈∉⊂⊆∪∩∀∃→←↔⇒⇔αβγδεζηθικλμνξοπρστυφχψωΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΣΤΥΦΧΨΩ"
    )
    private static let binaryMathOperators = CharacterSet(charactersIn: "+-*<>")
    private static let pipeSeparatorAllowed = CharacterSet(charactersIn: "|-: ")

    private var dynamicTypeToken: String {
        OrbitDynamicType.cacheToken(for: dynamicTypeSize)
    }

    private func openLightbox(_ content: OrbitLightboxContent) {
        if let onOpenMathLightbox {
            onOpenMathLightbox(content)
        } else {
            mathLightboxContent = content
        }
    }

    private func resolveRootSegments() -> (rootKey: String?, segments: [MarkdownRenderSegment], containsMath: Bool) {
        if blocks.isEmpty {
            let key = "fallback|\(fallbackText.utf8.count)|\(fallbackText.hashValue)"
            let res = OrbitStyledTextCache.shared.segments(
                forKey: key,
                expectedFallback: fallbackText,
                isStreaming: isStreaming
            ) {
                buildSegments()
            }
            return (res.verifiedCacheable ? key : nil, res.segments, res.containsMath)
        }
        if let rowKey, let blockVersion {
            let key = "row|\(rowKey.utf8.count):\(rowKey)|\(blockVersion)"
            let res = OrbitStyledTextCache.shared.segments(
                forKey: key,
                isStreaming: isStreaming
            ) {
                buildSegments()
            }
            return (key, res.segments, res.containsMath)
        }
        let key = "blocks|\(blocks.count)|\(blocks.hashValue)"
        let res = OrbitStyledTextCache.shared.segments(
            forKey: key,
            expectedBlocks: blocks,
            isStreaming: isStreaming
        ) {
            buildSegments()
        }
        return (res.verifiedCacheable ? key : nil, res.segments, res.containsMath)
    }

    private func buildSegments() -> (segments: [MarkdownRenderSegment], containsMath: Bool) {
        guard !blocks.isEmpty else {
            let segs = parseFallbackSegments(from: fallbackText)
            return (segs, fallbackText.contains("$"))
        }
        var out: [MarkdownRenderSegment] = []
        var proseBuffer: [FfiRichBlock] = []
        var containsMath = false

        func flushProseBuffer() {
            guard !proseBuffer.isEmpty else { return }
            out.append(.prose(proseBuffer))
            proseBuffer.removeAll(keepingCapacity: true)
        }

        var idx = 0
        while idx < blocks.count {
            if case let .table(alignments, headers, rows) = blocks[idx] {
                flushProseBuffer()
                let headerSpans = headers.map(\.spans)
                let rowSpans = rows.map { $0.cells.map(\.spans) }
                if !containsMath {
                    containsMath = headerSpans.contains(where: spansPotentiallyContainMath)
                        || rowSpans.contains { $0.contains(where: spansPotentiallyContainMath) }
                }
                let model = MarkdownTableModel(
                    alignments: alignments,
                    headers: headerSpans,
                    rows: rowSpans
                )
                out.append(.table(model))
                idx += 1
                continue
            }
            if let tableRowCells = extractDelimitedTableCells(from: blocks[idx]) {
                var rawRows: [[[FfiInlineSpan]]] = [tableRowCells]
                var next = idx + 1
                while next < blocks.count, let moreCells = extractDelimitedTableCells(from: blocks[next]) {
                    rawRows.append(moreCells)
                    next += 1
                }
                if let model = normalizeTableModel(from: rawRows) {
                    flushProseBuffer()
                    if !containsMath {
                        containsMath = model.headers.contains(where: spansPotentiallyContainMath)
                            || model.rows.contains { $0.contains(where: spansPotentiallyContainMath) }
                    }
                    out.append(.table(model))
                    idx = next
                    continue
                }
            }

            let block = blocks[idx]
            switch block {
            case let .heading(_, spans), let .paragraph(spans):
                if !containsMath && spansPotentiallyContainMath(spans) {
                    containsMath = true
                }
                proseBuffer.append(block)
                if proseBuffer.count >= 24 {
                    flushProseBuffer()
                }
            case let .listItem(_, _, checked, depth, spans):
                if !containsMath && spansPotentiallyContainMath(spans) {
                    containsMath = true
                }
                if let checked = checked {
                    flushProseBuffer()
                    out.append(.checkListItem(checked: checked, depth: depth, spans: spans))
                } else {
                    proseBuffer.append(block)
                    if proseBuffer.count >= 24 {
                        flushProseBuffer()
                    }
                }
            case let .blockQuote(spans):
                if !containsMath && spansPotentiallyContainMath(spans) {
                    containsMath = true
                }
                flushProseBuffer()
                out.append(.blockQuote(spans))
            case .horizontalRule:
                flushProseBuffer()
                out.append(.horizontalRule)
            case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
                flushProseBuffer()
                let lowerLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowerLang == "math" || lowerLang == "latex" || lowerLang == "tex" {
                    containsMath = true
                    let cleaned = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
                    let preformatted = cleaned.isEmpty ? nil : OrbitMathFormatter.format(cleaned)
                    out.append(.mathBlock(tex: rawCode, mathMl: "", unicodeFallback: preformatted))
                } else {
                    // Resolve diagram kind once inside cached segment construction (fast pure-Swift prefix memoization).
                    let resolvedKind = resolveRustDiagramKind(diagramKind)
                        ?? (contentHash.isEmpty ? OrbitDiagramClassifier.detect(language: language, source: rawCode) : nil)
                    out.append(.codeBlock(
                        language: language,
                        rawCode: rawCode,
                        lines: lines,
                        resolvedDiagramKind: resolvedKind,
                        contentHash: contentHash
                    ))
                }
            case let .mathBlock(tex, mathMl, unicodeFallback, _):
                containsMath = true
                flushProseBuffer()
                let resolvedFallback: String?
                if let fb = unicodeFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
                    resolvedFallback = fb
                } else {
                    let cleaned = tex.trimmingCharacters(in: .whitespacesAndNewlines)
                    resolvedFallback = cleaned.isEmpty ? nil : OrbitMathFormatter.format(cleaned)
                }
                out.append(.mathBlock(tex: tex, mathMl: mathMl, unicodeFallback: resolvedFallback))
            case let .media(url, alt, mediaKind, _):
                flushProseBuffer()
                out.append(.media(url: url, alt: alt, mediaKind: mediaKind))
            case .table:
                break
            }
            idx += 1
        }
        flushProseBuffer()
        return (out, containsMath)
    }

    var body: some View {
        let resolved = resolveRootSegments()
        let renderSegments = resolved.segments
        let rootKey = resolved.rootKey
        let needsLocalLightbox = onOpenMathLightbox == nil && resolved.containsMath
        Group {
            if renderSegments.isEmpty {
                if !fallbackText.isEmpty {
                    let built = buildPlainNSAttributed(fallbackText, color: UIColor(palette.fgPrimary), rootKey: rootKey)
                    OrbitSelectableTextView(
                        attributedText: built.text,
                        stretchesToProposedWidth: true,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary),
                        workspaceCwd: workspaceCwd,
                        onQuoteSelection: onQuoteSelection,
                        onOpenFileLink: onOpenFileLink,
                        onOpenMathLightbox: { openLightbox($0) },
                        cacheKey: built.cacheKey,
                        isStreaming: isStreaming
                    )
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(renderSegments.enumerated()), id: \.offset) { segIdx, segment in
                        segmentView(segment, segmentIndex: segIdx, rootKey: rootKey)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Attach `.fullScreenCover` inside a conditional zero-size background so non-math rows
        // (and rows hosted by a parent lightbox callback) instantiate zero idle presentation hosts
        // without altering foreground structural identity if math streams in later.
        .background {
            if needsLocalLightbox {
                Color.clear
                    .frame(width: 0, height: 0)
                    .fullScreenCover(item: $mathLightboxContent) { content in
                        OrbitMediaLightboxView(content: content) {
                            mathLightboxContent = nil
                        }
                        .environment(\.orbitPalette, palette)
                    }
            }
        }
    }

    @ViewBuilder
    private func segmentView(_ segment: MarkdownRenderSegment, segmentIndex: Int, rootKey: String?) -> some View {
        let segRowKey = rowKey.map { "\($0)#s\(segmentIndex)" }
        let segCacheBase = rootKey.map { "\($0)#s\(segmentIndex)" }
        let dtToken = dynamicTypeToken

        switch segment {
        case let .prose(proseBlocks):
            let built = buildMergedProseNSAttributed(
                proseBlocks,
                cacheRowKey: segRowKey,
                fallbackSegKey: segCacheBase,
                sizeCategory: dtToken
            )
            OrbitSelectableTextView(
                attributedText: built.text,
                stretchesToProposedWidth: true,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                workspaceCwd: workspaceCwd,
                onQuoteSelection: onQuoteSelection,
                onOpenFileLink: onOpenFileLink,
                onOpenMathLightbox: { openLightbox($0) },
                cacheKey: built.cacheKey,
                isStreaming: isStreaming
            )

        case let .checkListItem(checked, depth, spans):
            let bodyLineHeight = ceil(scaledBodyFont(weight: .regular).lineHeight)
            let checkboxBoxWidth = max(18, ceil(OrbitDynamicType.scaledValue(18, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 28)))
            let built = buildCachedSingleInlineNSAttributed(
                spans,
                cacheRowKey: segRowKey,
                fallbackSegKey: segCacheBase,
                headingLevel: 0,
                baseColor: UIColor(palette.fgPrimary),
                paragraphStyle: bodyParagraphStyle(spacingAfter: 0),
                sizeCategory: dtToken
            )
            HStack(alignment: .top, spacing: OrbitSpacing.sm) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(OrbitTypography.iconSmall)
                    .foregroundStyle(checked ? palette.primary : palette.fgMuted)
                    .frame(width: checkboxBoxWidth, height: bodyLineHeight, alignment: .center)
                    .accessibilityLabel(checked ? OrbitL10n.tr("Completed") : OrbitL10n.tr("Pending"))

                OrbitSelectableTextView(
                    attributedText: built.text,
                    stretchesToProposedWidth: true,
                    isDarkAppearance: palette.isDark,
                    linkColor: UIColor(palette.primary),
                    workspaceCwd: workspaceCwd,
                    onQuoteSelection: onQuoteSelection,
                    onOpenFileLink: onOpenFileLink,
                    onOpenMathLightbox: { openLightbox($0) },
                    cacheKey: built.cacheKey
                )
            }
            .padding(.leading, 4 + CGFloat(min(depth, 6)) * 16)

        case let .blockQuote(spans):
            let built = buildCachedSingleInlineNSAttributed(
                spans,
                cacheRowKey: segRowKey,
                fallbackSegKey: segCacheBase,
                headingLevel: 254,
                baseColor: UIColor(palette.fgSecondary),
                paragraphStyle: bodyParagraphStyle(spacingAfter: 0),
                sizeCategory: dtToken
            )
            OrbitSelectableTextView(
                attributedText: built.text,
                stretchesToProposedWidth: true,
                isDarkAppearance: palette.isDark,
                linkColor: UIColor(palette.primary),
                workspaceCwd: workspaceCwd,
                onQuoteSelection: onQuoteSelection,
                onOpenFileLink: onOpenFileLink,
                onOpenMathLightbox: { openLightbox($0) },
                cacheKey: built.cacheKey,
                isStreaming: isStreaming
            )
            .padding(.leading, OrbitSpacing.md + 2.5)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(palette.fgMuted.opacity(palette.isDark ? 0.45 : 0.35))
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
                    .allowsHitTesting(false)
            }

        case .horizontalRule:
            OrbitHairline()
                .padding(.vertical, OrbitSpacing.xs)

        case let .mathBlock(tex, mathMl, unicodeFallback):
            MathFormulaBlockView(
                tex: tex,
                mathMl: mathMl.isEmpty ? nil : mathMl,
                unicodeFallback: unicodeFallback,
                onExpandLightbox: { content in
                    openLightbox(content)
                }
            )

        case let .media(url, alt, mediaKind):
            OrbitInlineMediaBlockView(
                url: url,
                alt: alt,
                mediaKind: mediaKind,
                hostId: mediaHostId ?? OrbitPromptImageCache.shared.activeHostId,
                cwd: workspaceCwd ?? "~"
            )

        case let .codeBlock(language, rawCode, lines, resolvedDiagramKind, contentHash):
            if let diagramKind = resolvedDiagramKind {
                DiagramBlockView(
                    kind: diagramKind,
                    language: language,
                    rawCode: rawCode,
                    lines: lines,
                    isStreaming: isStreaming,
                    contentHash: contentHash,
                    onExpandLightbox: onOpenMathLightbox
                )
            } else {
                CodeBlockView(
                    language: language,
                    rawCode: rawCode,
                    lines: lines,
                    isStreaming: isStreaming,
                    rowKey: segRowKey,
                    blockVersion: blockVersion,
                    contentHash: contentHash
                )
            }

        case let .table(tableModel):
            MarkdownTableView(
                model: tableModel,
                workspaceCwd: workspaceCwd,
                onOpenFileLink: onOpenFileLink,
                onOpenMathLightbox: { openLightbox($0) },
                buildAttributed: { spans, baseColor, isHeader, cellKey in
                    let cacheKey: String?
                    if let version = blockVersion, let rk = segRowKey {
                        cacheKey = "tc|\(rk)|\(version)|\(cellKey)|\(isHeader ? 1 : 0)|\(palette.isDark ? 1 : 0)|\(dtToken)"
                    } else if let base = segCacheBase {
                        cacheKey = "tcf|\(base)|\(cellKey)|\(isHeader ? 1 : 0)|\(palette.isDark ? 1 : 0)|\(dtToken)"
                    } else {
                        cacheKey = nil
                    }
                    return buildTableCellAttributed(
                        spans,
                        baseColor: baseColor,
                        isHeader: isHeader,
                        cacheKey: cacheKey
                    )
                }
            )
        }
    }

    // MARK: - Table Cell Extraction & Normalization

    private func extractDelimitedTableCells(from block: FfiRichBlock) -> [[FfiInlineSpan]]? {
        guard case let .paragraph(spans) = block else { return nil }
        // Fast O(spans) short-circuit before joining or splitting any strings.
        guard spans.contains(where: { $0.text.contains("│") }) else { return nil }
        // Reject ASCII/Unicode box-drawing art containing borders/corners while allowing standalone `│` column delimiters.
        if spans.contains(where: { span in span.text.contains(where: { Self.boxBorderCharacters.contains($0) }) }) {
            return nil
        }

        var cells: [[FfiInlineSpan]] = []
        var currentCell: [FfiInlineSpan] = []

        for span in spans {
            if span.text.contains("│") {
                let pieces = span.text.components(separatedBy: "│")
                for (pieceIdx, rawPiece) in pieces.enumerated() {
                    let trimmedPiece: String
                    if pieceIdx == 0 {
                        trimmedPiece = trimmedTrailingWhitespace(rawPiece)
                    } else if pieceIdx == pieces.count - 1 {
                        trimmedPiece = trimmedLeadingWhitespace(rawPiece)
                    } else {
                        trimmedPiece = rawPiece.trimmingCharacters(in: .whitespaces)
                    }
                    if !trimmedPiece.isEmpty {
                        currentCell.append(
                            FfiInlineSpan(
                                text: trimmedPiece,
                                bold: span.bold,
                                italic: span.italic,
                                strikethrough: span.strikethrough,
                                inlineCode: span.inlineCode,
                                linkUrl: span.linkUrl,
                                mathMl: span.mathMl,
                                mathUnicode: span.mathUnicode,
                                mathComplex: span.mathComplex
                            )
                        )
                    }
                    if pieceIdx < pieces.count - 1 {
                        cells.append(currentCell)
                        currentCell = []
                    }
                }
            } else {
                currentCell.append(span)
            }
        }

        let trailingText = currentCell.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        if !trailingText.isEmpty {
            cells.append(currentCell)
        }

        return cells.count >= 2 ? cells : nil
    }

    private func normalizeTableModel(from rawRows: [[[FfiInlineSpan]]]) -> MarkdownTableModel? {
        guard let first = rawRows.first, !first.isEmpty else { return nil }

        if rawRows.count >= 2 {
            let secondCount = rawRows[1].count
            if secondCount >= 2 && first.count == secondCount * 2 {
                let headers = Array(first.prefix(secondCount))
                let firstDataRow = Array(first.dropFirst(secondCount))
                let body = [firstDataRow] + Array(rawRows.dropFirst())
                return MarkdownTableModel(headers: headers, rows: body)
            }
            return MarkdownTableModel(headers: first, rows: Array(rawRows.dropFirst()))
        } else if first.count >= 4 && first.count % 2 == 0 {
            let colCount = first.count / 2
            let headers = Array(first.prefix(colCount))
            let singleRow = Array(first.dropFirst(colCount))
            return MarkdownTableModel(headers: headers, rows: [singleRow])
        }
        return nil
    }

    private func parseFallbackSegments(from raw: String) -> [MarkdownRenderSegment] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let lines = raw.components(separatedBy: .newlines)
        var segments: [MarkdownRenderSegment] = []
        var textBuffer: [String] = []
        var i = 0

        func flushTextBuffer() {
            let joined = textBuffer.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            textBuffer.removeAll()
            guard !joined.isEmpty else { return }
            segments.append(
                .prose([
                    .paragraph(spans: [
                        FfiInlineSpan(
                            text: joined,
                            bold: false,
                            italic: false,
                            strikethrough: false,
                            inlineCode: false,
                            linkUrl: nil,
                            mathMl: nil
                        )
                    ])
                ])
            )
        }

        while i < lines.count {
            if i + 1 < lines.count,
               lines[i].contains("|"),
               !OrbitMarkdownLinkLogic.isASCIIBoxTableFalsePositive([lines[i], lines[i + 1]]),
               isPipeSeparatorRow(lines[i + 1]) {
                flushTextBuffer()
                let headers = splitPipeRow(lines[i])
                let alignments = parsePipeAlignments(lines[i + 1])
                i += 2
                var rows: [[[FfiInlineSpan]]] = []
                while i < lines.count && lines[i].contains("|") {
                    let rowCells = splitPipeRow(lines[i])
                    if !rowCells.isEmpty {
                        rows.append(rowCells)
                    }
                    i += 1
                }
                if !headers.isEmpty {
                    segments.append(.table(MarkdownTableModel(alignments: alignments, headers: headers, rows: rows)))
                    continue
                }
            }
            textBuffer.append(lines[i])
            i += 1
        }
        flushTextBuffer()
        return segments
    }

    private func isPipeSeparatorRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|") && trimmed.contains("-") else { return false }
        return trimmed.unicodeScalars.allSatisfy { Self.pipeSeparatorAllowed.contains($0) }
    }

    private func parsePipeAlignments(_ line: String) -> [FfiTableAlignment] {
        var clean = line.trimmingCharacters(in: .whitespaces)
        if clean.hasPrefix("|") { clean.removeFirst() }
        if clean.hasSuffix("|") { clean.removeLast() }
        return clean.components(separatedBy: "|").map { cell in
            let t = cell.trimmingCharacters(in: .whitespaces)
            let left = t.hasPrefix(":")
            let right = t.hasSuffix(":")
            if left && right { return .center }
            if right { return .right }
            if left { return .left }
            return .none
        }
    }

    private func splitPipeRow(_ line: String) -> [[FfiInlineSpan]] {
        var clean = line.trimmingCharacters(in: .whitespaces)
        if clean.hasPrefix("|") { clean.removeFirst() }
        if clean.hasSuffix("|") { clean.removeLast() }
        return clean.components(separatedBy: "|").map { cell in
            [
                FfiInlineSpan(
                    text: cell.trimmingCharacters(in: .whitespaces),
                    bold: false,
                    italic: false,
                    strikethrough: false,
                    inlineCode: false,
                    linkUrl: nil,
                    mathMl: nil
                )
            ]
        }
    }

    // MARK: - NSAttributedString Builders for Rich Prose Range Selection

    private var inlineCodeFill: Color {
        palette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.055)
    }

    private func scaledBodyFont(weight: UIFont.Weight, italic: Bool = false) -> UIFont {
        OrbitDynamicType.scaledFont(
            size: 15,
            weight: weight,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize,
            italic: italic,
            maximumPointSize: 28
        )
    }

    private func uiFont(
        size: CGFloat,
        weight: UIFont.Weight,
        textStyle: UIFont.TextStyle = .body,
        italic: Bool = false,
        monospaced: Bool = false,
        monospacedDigits: Bool = false,
        maximumPointSize: CGFloat = 28
    ) -> UIFont {
        OrbitDynamicType.scaledFont(
            size: size,
            weight: weight,
            textStyle: textStyle,
            dynamicTypeSize: dynamicTypeSize,
            italic: italic,
            monospaced: monospaced,
            monospacedDigits: monospacedDigits,
            maximumPointSize: maximumPointSize
        )
    }

    private func bodyParagraphStyle(spacingAfter: CGFloat) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.bodyLineSpacing,
            referenceSize: 15,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize
        )
        p.paragraphSpacing = spacingAfter
        return p
    }

    private func buildPlainNSAttributed(
        _ text: String,
        color: UIColor,
        rootKey: String?
    ) -> (text: NSAttributedString, cacheKey: String?) {
        let dtToken = dynamicTypeToken
        let build: () -> NSAttributedString = {
            NSAttributedString(
                string: text,
                attributes: [
                    .font: scaledBodyFont(weight: .regular),
                    .foregroundColor: color,
                    .paragraphStyle: bodyParagraphStyle(spacingAfter: 0)
                ]
            )
        }
        if let rk = rowKey, let bv = blockVersion {
            let key = OrbitStyledTextCache.proseKey(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: 255,
                isDark: palette.isDark,
                sizeCategory: dtToken
            )
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        if let rootKey {
            let key = "plain:\(palette.isDark ? 1 : 0):\(dtToken):\(rootKey)"
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        return (build(), nil)
    }

    private func buildCachedSingleInlineNSAttributed(
        _ spans: [FfiInlineSpan],
        cacheRowKey: String?,
        fallbackSegKey: String?,
        headingLevel: UInt8,
        baseColor: UIColor,
        paragraphStyle: NSParagraphStyle,
        sizeCategory: String
    ) -> (text: NSAttributedString, cacheKey: String?) {
        let build: () -> NSAttributedString = {
            buildInlineNSAttributed(spans, baseColor: baseColor, paragraphStyle: paragraphStyle)
        }
        if let rk = cacheRowKey, let bv = blockVersion {
            let key = OrbitStyledTextCache.proseKey(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: headingLevel,
                isDark: palette.isDark,
                sizeCategory: sizeCategory
            )
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        if let fallbackSegKey {
            let key = "inl:\(palette.isDark ? 1 : 0):h\(headingLevel):\(sizeCategory):\(fallbackSegKey)"
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        return (build(), nil)
    }

    private func buildMergedProseNSAttributed(
        _ proseBlocks: [FfiRichBlock],
        cacheRowKey: String?,
        fallbackSegKey: String?,
        sizeCategory: String
    ) -> (text: NSAttributedString, cacheKey: String?) {
        if let rk = cacheRowKey, let bv = blockVersion {
            let leadingHeading: UInt8 = {
                if case let .heading(lvl, _)? = proseBlocks.first { return lvl }
                return 0
            }()
            let key = OrbitStyledTextCache.proseKey(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: leadingHeading,
                isDark: palette.isDark,
                sizeCategory: sizeCategory
            )
            let built = OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming) {
                buildMergedProseNSAttributedUncached(proseBlocks)
            }
            return (built, key)
        }
        if let fallbackSegKey {
            let key = "prose:\(palette.isDark ? 1 : 0):\(sizeCategory):\(fallbackSegKey)"
            let built = OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming) {
                buildMergedProseNSAttributedUncached(proseBlocks)
            }
            return (built, key)
        }
        return (buildMergedProseNSAttributedUncached(proseBlocks), nil)
    }

    private func buildMergedProseNSAttributedUncached(_ proseBlocks: [FfiRichBlock]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiSecondary = UIColor(palette.fgSecondary)
        var lastFont = scaledBodyFont(weight: .regular)
        var lastParagraphStyle = bodyParagraphStyle(spacingAfter: 0)

        let bodyLineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.bodyLineSpacing,
            referenceSize: 15,
            textStyle: .body,
            dynamicTypeSize: dynamicTypeSize
        )
        let headingLineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.subheadLineSpacing,
            referenceSize: 16,
            textStyle: .headline,
            dynamicTypeSize: dynamicTypeSize
        )
        let indentStep = OrbitDynamicType.scaledValue(16, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 24)
        let markerGap = OrbitDynamicType.scaledValue(8, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 14)

        for (idx, block) in proseBlocks.enumerated() {
            let isFirst = idx == 0
            let isLast = idx == proseBlocks.count - 1
            if !isFirst {
                // Attribute the newline with the preceding block's font & paragraph style so TextKit 1
                // preserves paragraphSpacing / lineSpacing and never falls back to 12pt Helvetica.
                out.append(NSAttributedString(
                    string: "\n",
                    attributes: [
                        .font: lastFont,
                        .paragraphStyle: lastParagraphStyle
                    ]
                ))
            }

            switch block {
            case let .heading(level, spans):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = headingLineSpacing
                p.paragraphSpacingBefore = isFirst ? 0 : (level <= 2 ? 12 : 8)
                p.paragraphSpacing = isLast ? 0 : 6
                let headingSize: CGFloat = level == 1 ? 18 : (level == 2 ? 16 : 15)
                let headingStyle: UIFont.TextStyle = level == 1 ? .title3 : .headline
                let headingMax: CGFloat = level == 1 ? 34 : (level == 2 ? 30 : 28)
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: headingSize,
                    textStyle: headingStyle,
                    maximumPointSize: headingMax,
                    isHeading: true,
                    paragraphStyle: p
                ))
                lastFont = uiFont(
                    size: headingSize,
                    weight: .semibold,
                    textStyle: headingStyle,
                    maximumPointSize: headingMax
                )
                lastParagraphStyle = p

            case let .paragraph(spans):
                let p = bodyParagraphStyle(spacingAfter: isLast ? 0 : 10)
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: 15,
                    textStyle: .body,
                    maximumPointSize: 28,
                    isHeading: false,
                    paragraphStyle: p
                ))
                lastFont = scaledBodyFont(weight: .regular)
                lastParagraphStyle = p

            case let .listItem(ordered, index, _, depth, spans):
                let nestedIndent = CGFloat(min(depth, 6)) * indentStep
                let markerText = ordered ? "\(index)." : ""
                let bulletGlyph: String = switch depth % 3 {
                case 1: "◦"
                case 2: "▪"
                default: "•"
                }
                let markerFont = ordered
                    ? uiFont(size: 13, weight: .medium, textStyle: .body, monospacedDigits: true, maximumPointSize: 24)
                    : uiFont(size: 15, weight: .semibold, textStyle: .body, maximumPointSize: 28)
                let measuredGlyphWidth = ((ordered ? markerText : bulletGlyph) as NSString)
                    .size(withAttributes: [.font: markerFont]).width
                let minOrderedGutter = OrbitDynamicType.scaledValue(26, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 48)
                let minBulletGutter = OrbitDynamicType.scaledValue(18, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 32)
                let markerGutter: CGFloat = ordered
                    ? max(minOrderedGutter, ceil(measuredGlyphWidth + markerGap))
                    : max(minBulletGutter, ceil(measuredGlyphWidth + markerGap))

                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 4 + nestedIndent
                p.headIndent = 4 + nestedIndent + markerGutter
                p.tabStops = [NSTextTab(textAlignment: .left, location: 4 + nestedIndent + markerGutter)]
                p.lineSpacing = bodyLineSpacing
                p.paragraphSpacing = isLast ? 0 : 6

                let marker = ordered ? "\(markerText)\t" : "\(bulletGlyph)\t"
                out.append(NSAttributedString(
                    string: marker,
                    attributes: [
                        .font: markerFont,
                        .foregroundColor: uiSecondary,
                        .paragraphStyle: p
                    ]
                ))
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: 15,
                    textStyle: .body,
                    maximumPointSize: 28,
                    isHeading: false,
                    paragraphStyle: p
                ))
                lastFont = scaledBodyFont(weight: .regular)
                lastParagraphStyle = p

            default:
                break
            }
        }
        return out
    }

    private func buildInlineNSAttributed(
        _ spans: [FfiInlineSpan],
        baseColor: UIColor,
        baseSize: CGFloat = 15,
        textStyle: UIFont.TextStyle = .body,
        maximumPointSize: CGFloat = 28,
        isHeading: Bool = false,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiCodeFill = UIColor(inlineCodeFill)
        let uiCodePill = OrbitInlinePillStyle(color: uiCodeFill)
        let uiLink = UIColor(palette.primary)
        let uiMathFg = UIColor(palette.accentSky)
        let uiMathBg = UIColor(palette.accentSky.opacity(palette.isDark ? 0.14 : 0.10))
        let uiMathPill = OrbitInlinePillStyle(color: uiMathBg)

        let cleanedSpans = splitInlineMathSpans(spans)
        let codeBaseSize: CGFloat = isHeading ? max(12, (baseSize * 0.87).rounded()) : 13
        let codeMaxSize: CGFloat = isHeading ? min(maximumPointSize, 26) : 24

        for span in cleanedSpans {
            var attrs: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraphStyle
            ]
            let isMathSpan = !span.inlineCode && (span.mathMl != nil || span.mathUnicode != nil || span.mathComplex)
            if isMathSpan {
                attrs[.font] = uiFont(
                    size: max(13, baseSize - 0.5),
                    weight: .regular,
                    textStyle: textStyle,
                    italic: true,
                    maximumPointSize: maximumPointSize
                )
                attrs[.foregroundColor] = uiMathFg
                attrs[.orbitInlinePill] = uiMathPill
                if span.mathComplex,
                   let mathUrl = OrbitStageLinkLogic.encodeMathLightboxURL(tex: span.text, mathMl: span.mathMl) {
                    attrs[.link] = mathUrl
                }
            } else if span.inlineCode {
                attrs[.font] = uiFont(
                    size: codeBaseSize,
                    weight: .regular,
                    textStyle: .footnote,
                    monospaced: true,
                    maximumPointSize: codeMaxSize
                )
                attrs[.foregroundColor] = uiPrimary
                attrs[.orbitInlinePill] = uiCodePill
            } else if isHeading {
                attrs[.font] = uiFont(
                    size: baseSize,
                    weight: .semibold,
                    textStyle: textStyle,
                    italic: span.italic,
                    maximumPointSize: maximumPointSize
                )
                attrs[.foregroundColor] = baseColor
            } else {
                attrs[.font] = uiFont(
                    size: baseSize,
                    weight: span.bold ? .semibold : .regular,
                    textStyle: textStyle,
                    italic: span.italic,
                    maximumPointSize: maximumPointSize
                )
                attrs[.foregroundColor] = baseColor
            }

            if span.strikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let rawUrl = span.linkUrl,
               let safeUrl = OrbitStageLinkLogic.encodeLinkAttributeURL(rawUrl: rawUrl) {
                attrs[.link] = safeUrl
                attrs[.foregroundColor] = uiLink
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attrs[.underlineColor] = uiLink.withAlphaComponent(0.55)
            }

            let renderedText: String
            if isMathSpan {
                let rawMath: String
                if let unicode = span.mathUnicode, !unicode.isEmpty {
                    rawMath = unicode
                } else {
                    let formatted = OrbitMathFormatter.format(span.text)
                    let leading = span.text.hasPrefix(" ") ? " " : ""
                    let trailing = (span.text.hasSuffix(" ") && span.text.count > 1) ? " " : ""
                    rawMath = formatted.isEmpty ? span.text : "\(leading)\(formatted)\(trailing)"
                }
                renderedText = OrbitInlineCodeTextLogic.displayText(forInlinePill: rawMath)
            } else if span.inlineCode {
                renderedText = OrbitInlineCodeTextLogic.displayText(forInlinePill: span.text)
            } else {
                renderedText = span.text
            }
            out.append(NSAttributedString(string: renderedText, attributes: attrs))
        }
        return out
    }

    private static func isEscapedDollar(in text: String, at index: String.Index) -> Bool {
        var backslashes = 0
        var cursor = index
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            if text[prev] == "\\" {
                backslashes += 1
                cursor = prev
            } else {
                break
            }
        }
        return backslashes % 2 == 1
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    private static func findUnescapedDollar(in text: String, from start: String.Index) -> String.Index? {
        var idx = start
        while idx < text.endIndex {
            guard let found = text[idx...].firstIndex(of: "$") else { return nil }
            if !isEscapedDollar(in: text, at: found) {
                return found
            }
            idx = text.index(after: found)
        }
        return nil
    }

    private static func findUnescapedDoubleDollar(in text: String, from start: String.Index) -> Range<String.Index>? {
        var idx = start
        while idx < text.endIndex {
            guard let range = text.range(of: "$$", range: idx..<text.endIndex) else { return nil }
            if !isEscapedDollar(in: text, at: range.lowerBound) {
                return range
            }
            idx = text.index(after: range.lowerBound)
        }
        return nil
    }

    private static func isComplexLaTeX(_ inner: String) -> Bool {
        inner.contains("\\frac")
            || inner.contains("\\dfrac")
            || inner.contains("\\tfrac")
            || inner.contains("\\sum")
            || inner.contains("\\int")
            || inner.contains("\\prod")
            || inner.contains("\\lim")
            || inner.contains("\\begin{")
            || inner.contains("\\sqrt{")
            || inner.contains("\\binom")
    }

    private static func containsLaTeXCommand(_ inner: String) -> Bool {
        var idx = inner.startIndex
        while let slash = inner[idx...].firstIndex(of: "\\") {
            let next = inner.index(after: slash)
            if next < inner.endIndex, inner[next].isASCII, inner[next].isLetter {
                return true
            }
            if next >= inner.endIndex { break }
            idx = inner.index(after: next)
        }
        return false
    }

    private static func containsMathSubscript(_ inner: String) -> Bool {
        var idx = inner.startIndex
        while let under = inner[idx...].firstIndex(of: "_") {
            let next = inner.index(after: under)
            if next < inner.endIndex {
                let ch = inner[next]
                if ch == "{" { return true }
                if ch.isASCII && (ch.isNumber || ch.isLetter) {
                    let afterCh = inner.index(after: next)
                    // Allow single-character subscripts like `x_i`, `a_0`, `x_1 + y_2`, while rejecting snake_case words like `foo_bar`.
                    if afterCh == inner.endIndex || !inner[afterCh].isLetter {
                        let hasMultiLetterPrefix: Bool = {
                            guard under > inner.startIndex else { return false }
                            let p1 = inner.index(before: under)
                            guard p1 > inner.startIndex else { return false }
                            let p2 = inner.index(before: p1)
                            return inner[p1].isLetter && inner[p2].isLetter
                        }()
                        if !hasMultiLetterPrefix || ch.isNumber {
                            return true
                        }
                    }
                }
            }
            idx = next
        }
        return false
    }

    private static func isSimpleMathFunction(_ inner: String) -> Bool {
        guard inner.count >= 4, inner.count <= 20,
              let first = inner.first, first.isASCII, first.isLetter,
              inner.last == ")" else {
            return false
        }
        let secondIdx = inner.index(after: inner.startIndex)
        guard inner[secondIdx] == "(" else { return false }
        let arg = inner[inner.index(after: secondIdx)..<inner.index(before: inner.endIndex)]
        return !arg.isEmpty && !arg.contains("(") && !arg.contains(")")
    }

    private static func looksLikeInlineMath(_ inner: String) -> Bool {
        guard let first = inner.first, let last = inner.last else { return false }
        // Strict Pandoc/GFM flanking rules: no leading/trailing whitespace or line breaks.
        guard !first.isWhitespace, !last.isWhitespace, !inner.contains("\n"), !inner.contains("\r") else {
            return false
        }
        // Reject shell/env variable names (`$HOME$`, `$ORBIT_HOME$`, `$PATH_2$`).
        if inner.count >= 2 && inner.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") }) {
            return false
        }
        // Reject file paths and URLs.
        if inner.contains("://") || inner.hasPrefix("/") || inner.hasSuffix("/") || inner.contains("./") {
            return false
        }
        let hasCommand = containsLaTeXCommand(inner)
        let hasStrongMath = inner.rangeOfCharacter(from: strongMathCharacters) != nil
        // Reject bare currency or numbers like `$10` or `$3.14` unless paired with math syntax.
        if first.isNumber && !hasCommand && !hasStrongMath {
            return false
        }
        if hasCommand || hasStrongMath {
            return true
        }
        if containsMathSubscript(inner) {
            return true
        }
        // Single slash fraction between short tokens without file extension dots (e.g. `a/b`, `n/2`).
        if inner.contains("/") {
            let parts = inner.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let lhs = parts[0].trimmingCharacters(in: .whitespaces)
                let rhs = parts[1].trimmingCharacters(in: .whitespaces)
                if !lhs.isEmpty && !rhs.isEmpty && lhs.count <= 6 && rhs.count <= 6
                    && !lhs.contains(".") && !rhs.contains(".") {
                    return true
                }
            }
            return false
        }
        if inner.rangeOfCharacter(from: binaryMathOperators) != nil {
            if inner.contains("+") || inner.contains("*") || inner.contains("<") || inner.contains(">") {
                return true
            }
            // For `-`, avoid matching ordinary hyphenated prose like `foo-bar`.
            if inner.contains(" - ") || first == "-" || inner.contains(where: { $0.isNumber }) {
                return true
            }
            let parts = inner.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 && parts[0].count == 1 && parts[1].count == 1 {
                return true
            }
            return false
        }
        // Single ASCII math variable (`$x$`, `$n$`, `$N$`).
        if inner.count == 1 && first.isASCII && first.isLetter {
            return true
        }
        return isSimpleMathFunction(inner)
    }

    private func splitInlineMathSpans(_ spans: [FfiInlineSpan]) -> [FfiInlineSpan] {
        var result: [FfiInlineSpan] = []
        result.reserveCapacity(spans.count)
        for span in spans {
            if span.inlineCode || span.linkUrl != nil || span.mathMl != nil || span.mathUnicode != nil || !span.text.contains("$") {
                result.append(span)
                continue
            }
            let text = span.text
            var cursor = text.startIndex
            while cursor < text.endIndex {
                guard let openIdx = Self.findUnescapedDollar(in: text, from: cursor) else {
                    let rem = String(text[cursor...])
                    if !rem.isEmpty {
                        result.append(FfiInlineSpan(text: rem, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                    }
                    break
                }
                let afterOpen = text.index(after: openIdx)
                if afterOpen < text.endIndex && text[afterOpen] == "$" {
                    let afterDoubleOpen = text.index(after: afterOpen)
                    if afterDoubleOpen < text.endIndex,
                       let closeDoubleRange = Self.findUnescapedDoubleDollar(in: text, from: afterDoubleOpen) {
                        let inner = String(text[afterDoubleOpen..<closeDoubleRange.lowerBound])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !inner.isEmpty {
                            let prefix = String(text[cursor..<openIdx])
                            if !prefix.isEmpty {
                                result.append(FfiInlineSpan(text: prefix, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                            }
                            let formatted = OrbitMathFormatter.format(inner)
                            result.append(FfiInlineSpan(
                                text: inner,
                                bold: false,
                                italic: true,
                                strikethrough: false,
                                inlineCode: false,
                                linkUrl: nil,
                                // Never forward untrusted raw TeX as MathML HTML.
                                mathMl: nil,
                                mathUnicode: formatted.isEmpty ? inner : formatted,
                                mathComplex: Self.isComplexLaTeX(inner)
                            ))
                            cursor = closeDoubleRange.upperBound
                            continue
                        }
                    }
                    let nextCursor = text.index(after: afterOpen)
                    let slice = String(text[cursor..<nextCursor])
                    result.append(FfiInlineSpan(text: slice, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                    cursor = nextCursor
                    continue
                }

                let hasAlnumBeforeOpen: Bool = {
                    guard openIdx > text.startIndex else { return false }
                    return Self.isASCIIAlphanumeric(text[text.index(before: openIdx)])
                }()
                if !hasAlnumBeforeOpen,
                   afterOpen < text.endIndex,
                   let closeIdx = Self.findUnescapedDollar(in: text, from: afterOpen),
                   openIdx != closeIdx {
                    let afterClose = text.index(after: closeIdx)
                    let closesIntoDouble = afterClose < text.endIndex && text[afterClose] == "$"
                    let hasAlnumAfterClose = afterClose < text.endIndex && Self.isASCIIAlphanumeric(text[afterClose])
                    let inner = String(text[afterOpen..<closeIdx])
                    if !closesIntoDouble && !hasAlnumAfterClose && Self.looksLikeInlineMath(inner) {
                        let prefix = String(text[cursor..<openIdx])
                        if !prefix.isEmpty {
                            result.append(FfiInlineSpan(text: prefix, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                        }
                        let formatted = OrbitMathFormatter.format(inner)
                        result.append(FfiInlineSpan(
                            text: inner,
                            bold: false,
                            italic: true,
                            strikethrough: false,
                            inlineCode: false,
                            linkUrl: nil,
                            // Never forward untrusted raw TeX as MathML HTML.
                            mathMl: nil,
                            mathUnicode: formatted.isEmpty ? inner : formatted,
                            mathComplex: Self.isComplexLaTeX(inner)
                        ))
                        cursor = afterClose
                        continue
                    }
                }
                let nextCursor = text.index(after: openIdx)
                let slice = String(text[cursor..<nextCursor])
                result.append(FfiInlineSpan(text: slice, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                cursor = nextCursor
            }
        }
        return result
    }

    // MARK: - SwiftUI AttributedString Builder for Tables (H-13 & H-14)

    private func buildTableCellAttributed(
        _ spans: [FfiInlineSpan],
        baseColor: Color,
        isHeader: Bool,
        cacheKey: String?
    ) -> AttributedString {
        let cellTextSize = OrbitDynamicType.scaledValue(13, textStyle: .subheadline, dynamicTypeSize: dynamicTypeSize, maximum: 22)
        let cellCodeSize = OrbitDynamicType.scaledValue(12, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 20)
        let builder: () -> AttributedString = {
            var result = AttributedString()
            let processedSpans = splitInlineMathSpans(spans)
            for span in processedSpans {
                let isMath = !span.inlineCode && (span.mathMl != nil || span.mathUnicode != nil || span.mathComplex)
                let cellText: String
                if isMath {
                    if let uni = span.mathUnicode, !uni.isEmpty {
                        cellText = uni
                    } else {
                        cellText = OrbitMathFormatter.format(span.text)
                    }
                } else {
                    cellText = span.text
                }
                var part = AttributedString(cellText)
                if isMath {
                    part.font = .system(size: cellTextSize, weight: .regular, design: .default).italic()
                    part.foregroundColor = palette.accentSky
                    part.backgroundColor = palette.accentSky.opacity(palette.isDark ? 0.14 : 0.10)
                    if span.mathComplex,
                       let mathUrl = OrbitStageLinkLogic.encodeMathLightboxURL(tex: span.text, mathMl: span.mathMl) {
                        part.link = mathUrl
                    }
                } else if span.inlineCode {
                    part.font = .system(size: cellCodeSize, weight: .regular, design: .monospaced)
                    part.foregroundColor = palette.fgPrimary
                    part.backgroundColor = inlineCodeFill
                } else if isHeader {
                    part.font = .system(size: cellTextSize, weight: .semibold, design: .default)
                    part.foregroundColor = baseColor
                } else if span.bold && span.italic {
                    part.font = .system(size: cellTextSize, weight: .semibold, design: .default).italic()
                    part.foregroundColor = baseColor
                } else if span.bold {
                    part.font = .system(size: cellTextSize, weight: .semibold, design: .default)
                    part.foregroundColor = baseColor
                } else if span.italic {
                    part.font = .system(size: cellTextSize, weight: .regular, design: .default).italic()
                    part.foregroundColor = baseColor
                } else {
                    part.font = .system(size: cellTextSize, weight: .regular, design: .default)
                    part.foregroundColor = baseColor
                }

                if span.strikethrough {
                    part.strikethroughStyle = .single
                }
                if let rawUrl = span.linkUrl,
                   let safeUrl = OrbitStageLinkLogic.encodeLinkAttributeURL(rawUrl: rawUrl) {
                    part.link = safeUrl
                    part.foregroundColor = palette.primary
                    part.underlineStyle = .single
                }
                result.append(part)
            }
            return result
        }
        if let cacheKey {
            return OrbitStyledTextCache.shared.swiftAttributedString(
                forKey: cacheKey,
                isStreaming: isStreaming,
                build: builder
            )
        }
        return builder()
    }
}

// MARK: - Horizontal-Scrolling GFM Markdown Table View (Shared OrbitTableGridLayout)

struct MarkdownTableView: View {
    let model: MarkdownTableModel
    var workspaceCwd: String? = nil
    var onOpenFileLink: ((OrbitPathLogic.FileTarget) -> Void)? = nil
    var onOpenMathLightbox: ((OrbitLightboxContent) -> Void)? = nil
    let buildAttributed: ([FfiInlineSpan], Color, Bool, String) -> AttributedString

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var availableWidth: CGFloat = 0

    private func cellSpans(in row: [[FfiInlineSpan]], at col: Int) -> [FfiInlineSpan] {
        guard col < row.count else { return [] }
        return row[col]
    }

    private func topFrameAlignment(for alignment: FfiTableAlignment) -> Alignment {
        switch alignment {
        case .center: return .top
        case .right: return .topTrailing
        case .left, .none: return .topLeading
        }
    }

    private func textAlignment(for alignment: FfiTableAlignment) -> TextAlignment {
        switch alignment {
        case .center: return .center
        case .right: return .trailing
        case .left, .none: return .leading
        }
    }

    private func updateAvailableWidth(_ rawWidth: CGFloat) {
        guard rawWidth.isFinite, rawWidth > 1 else { return }
        let quantized = floor(rawWidth)
        if abs(quantized - availableWidth) > 0.5 {
            availableWidth = quantized
        }
    }

    private func cellView(
        spans: [FfiInlineSpan],
        column: Int,
        isHeader: Bool,
        cacheTag: String,
        cellBaseSize: CGFloat
    ) -> some View {
        let colAlign = model.alignment(forColumn: column)
        let topAlign = topFrameAlignment(for: colAlign)
        let txtAlign = textAlignment(for: colAlign)
        let weight: Font.Weight = isHeader ? .semibold : .regular
        let hasVisibleText = spans.contains { !$0.text.isEmpty }

        // Wrap in a single ZStack so empty cells always yield strictly 1 Layout subview,
        // preserving exact row-major index alignment in `OrbitTableGridLayout`.
        return ZStack(alignment: topAlign) {
            if hasVisibleText {
                Text(buildAttributed(spans, palette.fgPrimary, isHeader, cacheTag))
                    .font(.system(size: cellBaseSize, weight: weight, design: .default))
                    .foregroundStyle(palette.fgPrimary)
                    .multilineTextAlignment(txtAlign)
            } else {
                Text(" ")
                    .font(.system(size: cellBaseSize, weight: weight, design: .default))
                    .hidden()
            }
        }
        .padding(.horizontal, OrbitSpacing.md)
        .padding(.vertical, OrbitSpacing.sm)
        .accessibilityAddTraits(isHeader ? .isHeader : [])
    }

    var body: some View {
        let colCount = model.columnCount
        let hasHeader = !model.headers.isEmpty
        let totalRows = (hasHeader ? 1 : 0) + model.rows.count

        if colCount > 0 && totalRows > 0 {
            let dividerCount = max(0, totalRows - 1)
            let mappedAlignments = (0..<colCount).map {
                OrbitTableColumnAlignment(ffi: model.alignment(forColumn: $0))
            }
            let cellBaseSize = OrbitDynamicType.scaledValue(
                13,
                textStyle: .subheadline,
                dynamicTypeSize: dynamicTypeSize,
                maximum: 22
            )

            OrbitHorizontalScrollFadeContainer(
                showsIndicators: true,
                fadeWidth: 18,
                onViewportWidthChanged: { width in
                    updateAvailableWidth(width)
                }
            ) {
                OrbitTableGridLayout(
                    columnCount: colCount,
                    rowCount: totalRows,
                    hasHeader: hasHeader,
                    alignments: mappedAlignments,
                    viewportWidth: availableWidth
                ) {
                    if hasHeader {
                        Rectangle()
                            .fill(palette.subtleFill)
                    }

                    ForEach(0..<dividerCount, id: \.self) { divIdx in
                        Rectangle()
                            .fill(hasHeader && divIdx == 0 ? palette.borderDefault : palette.hairline)
                    }

                    if hasHeader {
                        ForEach(0..<colCount, id: \.self) { col in
                            cellView(
                                spans: cellSpans(in: model.headers, at: col),
                                column: col,
                                isHeader: true,
                                cacheTag: "h:\(col)",
                                cellBaseSize: cellBaseSize
                            )
                        }
                    }

                    ForEach(0..<(model.rows.count * colCount), id: \.self) { flatIdx in
                        let rowIdx = flatIdx / colCount
                        let col = flatIdx % colCount
                        cellView(
                            spans: cellSpans(in: model.rows[rowIdx], at: col),
                            column: col,
                            isHeader: false,
                            cacheTag: "r\(rowIdx):\(col)",
                            cellBaseSize: cellBaseSize
                        )
                    }
                }
                .textSelection(.enabled)
                .environment(\.openURL, OpenURLAction { url in
                    switch OrbitStageLinkLogic.parse(url: url, workspaceCwd: workspaceCwd) {
                    case let .openFile(target):
                        onOpenFileLink?(target)
                        return .handled
                    case let .openExternalWeb(externalUrl):
                        OrbitExternalLinkRouter.open(externalUrl)
                        return .handled
                    case let .openMailto(mailtoUrl):
                        OrbitExternalLinkRouter.open(mailtoUrl)
                        return .handled
                    case let .openMathLightbox(title, tex, mathMl):
                        onOpenMathLightbox?(.math(title: title, tex: tex, mathMl: mathMl))
                        return .handled
                    case .blocked, .ignored:
                        return .handled
                    }
                })
            }
            .background(
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { updateAvailableWidth(proxy.size.width) }
                        .onChange(of: proxy.size.width) { _, newWidth in
                            updateAvailableWidth(newWidth)
                        }
                }
            )
            .orbitBlockCard(cornerRadius: 12)
        }
    }
}

// MARK: - Math Formula Block View (H-18 Unified Lightbox Support)

struct MathFormulaBlockView: View {
    let tex: String
    var mathMl: String? = nil
    var unicodeFallback: String? = nil
    var onExpandLightbox: ((OrbitLightboxContent) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var showSourceTex = false
    @State private var localLightbox: OrbitLightboxContent? = nil

    private var cleanedTex: String {
        tex.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var renderedMath: String {
        if showSourceTex { return cleanedTex }
        if let fb = unicodeFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            return fb
        }
        return OrbitMathFormatter.format(cleanedTex)
    }

    var body: some View {
        let formattedSize = OrbitDynamicType.scaledValue(15, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 28)
        let sourceSize = OrbitDynamicType.scaledValue(12, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 20)
        let displayFormula = renderedMath

        VStack(alignment: .leading, spacing: 0) {
            OrbitBlockHeaderBar {
                HStack(spacing: 6) {
                    Image(systemName: "function")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.accentSky)
                        .accessibilityHidden(true)
                    Text("math")
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            } trailing: {
                HStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        let nextShowSource = !showSourceTex
                        manualDisclosureHandler.notify(expanding: nextShowSource)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            showSourceTex = nextShowSource
                        }
                    } label: {
                        Text(showSourceTex ? OrbitL10n.tr("Formatted") : "TeX")
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(showSourceTex ? palette.primary : palette.fgSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 9)
                            .frame(minHeight: 26)
                            .background(
                                Capsule().fill(showSourceTex ? palette.primary.opacity(palette.isDark ? 0.14 : 0.10) : palette.subtleFill)
                            )
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showSourceTex ? OrbitL10n.tr("Show formatted formula") : OrbitL10n.tr("Show TeX source"))
                    .accessibilityAddTraits(showSourceTex ? .isSelected : [])

                    Button {
                        openMathLightbox()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Expand Math Formula"))

                    Button {
                        copyFormula()
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                            .orbitSymbolReplaceTransition()
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Math Formula") : OrbitL10n.tr("Copy Math Formula"))
                }
            }

            OrbitHairline()

            OrbitHorizontalScrollFadeContainer(showsIndicators: true) {
                Text(displayFormula)
                    .font(
                        showSourceTex
                            ? .system(size: sourceSize, weight: .regular, design: .monospaced)
                            : .system(size: formattedSize, weight: .medium, design: .serif).italic()
                    )
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.md)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                openMathLightbox()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(OrbitL10n.tr("Math Formula"))
            .accessibilityValue(displayFormula)
            .accessibilityHint(OrbitL10n.tr("Double tap to expand"))
            .accessibilityAddTraits(.isButton)
        }
        .orbitBlockCard(cornerRadius: 12)
        .background {
            if onExpandLightbox == nil {
                Color.clear
                    .frame(width: 0, height: 0)
                    .fullScreenCover(item: $localLightbox) { content in
                        OrbitMediaLightboxView(content: content) {
                            localLightbox = nil
                        }
                        .environment(\.orbitPalette, palette)
                    }
            }
        }
    }

    private func copyFormula() {
        UIPasteboard.general.string = cleanedTex
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }

    private func openMathLightbox() {
        OrbitHaptics.trigger(.light)
        let content = OrbitLightboxContent.math(
            title: OrbitL10n.tr("Math Formula"),
            tex: cleanedTex,
            mathMl: mathMl
        )
        if let onExpandLightbox {
            onExpandLightbox(content)
        } else {
            localLightbox = content
        }
    }
}

// MARK: - Syntax-Highlighted Code Block with 1-Tap Copy, Line Count & Sticky Line Numbers

struct CodeBlockView: View {
    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    var isStreaming: Bool = false
    var rowKey: String? = nil
    var blockVersion: String? = nil
    var contentHash: String = ""

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var showLineNumbers = false
    @State private var showAllLines = false

    private static let maxPreviewLineCount = 80

    private var displayLanguage: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "code" : trimmed.lowercased()
    }

    private var dynamicTypeToken: String {
        OrbitDynamicType.cacheToken(for: dynamicTypeSize)
    }

    var body: some View {
        let lang = displayLanguage
        let isDiff = lang == "diff" || lang == "patch"
        let needsRawSplit = lines.isEmpty || isDiff
        let fallbackLines = needsRawSplit
            ? OrbitStyledTextCache.shared.splitLines(for: rawCode, contentHash: contentHash)
            : []
        let effectiveLineCount = needsRawSplit ? fallbackLines.count : lines.count
        let visibleCap = showAllLines ? Int.max : Self.maxPreviewLineCount
        let visibleCount = min(effectiveLineCount, visibleCap)

        let builtCode: (text: NSAttributedString, cacheKey: String) = {
            if isDiff {
                return buildDiffCodeNSAttributed(fallbackLines: fallbackLines, visibleCount: visibleCount)
            } else if lines.isEmpty {
                return buildFallbackCodeNSAttributed(fallbackLines: fallbackLines, visibleCount: visibleCount)
            } else {
                return buildHighlightedCodeNSAttributed(visibleCount: visibleCount)
            }
        }()

        VStack(alignment: .leading, spacing: 0) {
            OrbitBlockHeaderBar {
                HStack(spacing: 6) {
                    Text(lang)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if effectiveLineCount >= 8 {
                        Text("· " + OrbitL10n.fmt("%d lines", effectiveLineCount))
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted.opacity(0.9))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            } trailing: {
                HStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            showLineNumbers.toggle()
                        }
                    } label: {
                        Text("#")
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(showLineNumbers ? palette.primary : palette.fgMuted)
                            .frame(width: 28, height: 28)
                            .background(
                                Capsule()
                                    .fill(showLineNumbers ? palette.primary.opacity(palette.isDark ? 0.14 : 0.10) : Color.clear)
                            )
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showLineNumbers ? OrbitL10n.tr("Hide Line Numbers") : OrbitL10n.tr("Show Line Numbers"))
                    .accessibilityAddTraits(showLineNumbers ? .isSelected : [])

                    Button {
                        copyCode()
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                            .orbitSymbolReplaceTransition()
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Code Block") : OrbitL10n.tr("Copy Code Block"))
                }
            }

            OrbitHairline()

            HStack(alignment: .top, spacing: 0) {
                if showLineNumbers && visibleCount > 0 {
                    let gutter = buildLineNumberGutterNSAttributed(visibleCount: visibleCount, totalCount: effectiveLineCount)
                    OrbitSelectableTextView(
                        attributedText: gutter.text,
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary),
                        cacheKey: gutter.cacheKey,
                        isStreaming: isStreaming,
                        isSelectable: false
                    )
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.sm)
                    .padding(.vertical, OrbitSpacing.md)
                    .background(palette.subtleFill.opacity(palette.isDark ? 0.42 : 0.35))
                    .overlay(alignment: .trailing) {
                        OrbitHairline(axis: .vertical)
                    }
                    .accessibilityHidden(true)
                }

                OrbitHorizontalScrollFadeContainer(showsIndicators: true) {
                    OrbitSelectableTextView(
                        attributedText: builtCode.text,
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary),
                        cacheKey: builtCode.cacheKey,
                        isStreaming: isStreaming
                    )
                    .padding(OrbitSpacing.md)
                }
            }

            if effectiveLineCount > Self.maxPreviewLineCount {
                OrbitHairline()
                Button {
                    OrbitHaptics.trigger(.light)
                    let nextShowAll = !showAllLines
                    manualDisclosureHandler.notify(expanding: nextShowAll)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        showAllLines = nextShowAll
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down")
                            .font(OrbitTypography.iconMicro)
                            .rotationEffect(.degrees(showAllLines ? 180 : 0))
                            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: showAllLines)
                            .accessibilityHidden(true)
                        Text(showAllLines ? OrbitL10n.tr("Show fewer lines") : OrbitL10n.fmt("Show all %d lines", effectiveLineCount))
                            .font(OrbitTypography.meta(.medium))
                            .monospacedDigit()
                    }
                    .foregroundStyle(palette.primary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .orbitBlockCard(cornerRadius: 12)
    }

    private func copyCode() {
        UIPasteboard.general.string = rawCode
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }

    private func codeUIFont(bold: Bool, italic: Bool) -> UIFont {
        OrbitDynamicType.scaledFont(
            size: 12,
            weight: bold ? .semibold : .regular,
            textStyle: .footnote,
            dynamicTypeSize: dynamicTypeSize,
            italic: italic,
            monospaced: true,
            maximumPointSize: 20
        )
    }

    private func codeParagraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.metaLineSpacing,
            referenceSize: 12,
            textStyle: .footnote,
            dynamicTypeSize: dynamicTypeSize
        )
        return p
    }

    private func buildLineNumberGutterNSAttributed(visibleCount: Int, totalCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let digits = max(2, "\(totalCount)".count)
        let key = "codegutter:\(palette.isDark ? 1 : 0):\(dynamicTypeToken):\(visibleCount):d\(digits)"
        let built = OrbitStyledTextCache.shared.attributedString(forKey: key) {
            let baseFont = codeUIFont(bold: false, italic: false)
            let p = codeParagraphStyle()
            var linesOut: [String] = []
            linesOut.reserveCapacity(visibleCount)
            for idx in 1...visibleCount {
                let num = "\(idx)"
                let pad = max(0, digits - num.count)
                linesOut.append(pad > 0 ? String(repeating: " ", count: pad) + num : num)
            }
            return NSAttributedString(
                string: linesOut.joined(separator: "\n"),
                attributes: [
                    .font: baseFont,
                    .foregroundColor: UIColor(palette.fgMuted.opacity(0.85)),
                    .paragraphStyle: p
                ]
            )
        }
        return (built, key)
    }

    private func cachedCode(
        kindTag: String,
        visibleCount: Int,
        fallbackKey: String,
        build: () -> NSAttributedString
    ) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        if let rk = rowKey, let bv = blockVersion {
            let key = OrbitStyledTextCache.codeKey(
                rowKey: "\(kindTag):\(rk)",
                blockVersion: bv,
                showLineNumbers: false,
                visibleLineCount: visibleCount,
                isDark: palette.isDark,
                sizeCategory: dtToken
            )
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, build: build), key)
        }
        return (OrbitStyledTextCache.shared.attributedString(forKey: fallbackKey, build: build), fallbackKey)
    }

    private func buildDiffCodeNSAttributed(fallbackLines: [String], visibleCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        let key: String
        if !contentHash.isEmpty {
            key = "codediff:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(contentHash)"
        } else {
            key = "codediff:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(rawCode.utf8.count):\(rawCode.hashValue)"
        }
        return cachedCode(kindTag: "diff", visibleCount: visibleCount, fallbackKey: key) {
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            let baseFont = codeUIFont(bold: false, italic: false)
            let uiPrimary = UIColor(palette.fgPrimary)
            let uiAdded = UIColor(palette.added)
            let uiRemoved = UIColor(palette.removed)
            let uiHunk = UIColor(palette.primary)
            let addBg = uiAdded.withAlphaComponent(palette.isDark ? 0.14 : 0.10)
            let remBg = uiRemoved.withAlphaComponent(palette.isDark ? 0.14 : 0.10)

            for idx in 0..<visibleCount {
                if idx > 0 {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: p]))
                }
                let rawLine = fallbackLines[idx]
                let isAdd = rawLine.hasPrefix("+") && !rawLine.hasPrefix("+++")
                let isRem = rawLine.hasPrefix("-") && !rawLine.hasPrefix("---")
                let isHunk = rawLine.hasPrefix("@@")
                let fg: UIColor = isAdd ? uiAdded : (isRem ? uiRemoved : (isHunk ? uiHunk : uiPrimary))
                let bg: UIColor? = isAdd ? addBg : (isRem ? remBg : nil)

                var bodyAttrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: fg,
                    .paragraphStyle: p
                ]
                if let bg { bodyAttrs[.backgroundColor] = bg }
                out.append(NSAttributedString(string: rawLine, attributes: bodyAttrs))
            }
            return out
        }
    }

    private func buildFallbackCodeNSAttributed(fallbackLines: [String], visibleCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        let key: String
        if !contentHash.isEmpty {
            key = "codefb:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(contentHash)"
        } else {
            key = "codefb:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(rawCode.utf8.count):\(rawCode.hashValue)"
        }
        return cachedCode(kindTag: "fb", visibleCount: visibleCount, fallbackKey: key) {
            let baseFont = codeUIFont(bold: false, italic: false)
            let p = codeParagraphStyle()
            let uiPrimary = UIColor(palette.fgPrimary)
            if visibleCount >= fallbackLines.count {
                return NSAttributedString(
                    string: rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode,
                    attributes: [
                        .font: baseFont,
                        .foregroundColor: uiPrimary,
                        .paragraphStyle: p
                    ]
                )
            }
            let joined = fallbackLines.prefix(visibleCount).joined(separator: "\n")
            return NSAttributedString(
                string: joined,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: uiPrimary,
                    .paragraphStyle: p
                ]
            )
        }
    }

    private func buildHighlightedCodeNSAttributed(visibleCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        let key: String
        if !contentHash.isEmpty {
            key = "codehl:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(contentHash)"
        } else {
            var hasher = Hasher()
            hasher.combine(palette.isDark)
            hasher.combine(dtToken)
            hasher.combine(visibleCount)
            hasher.combine(lines.count)
            hasher.combine(language)
            if !rawCode.isEmpty {
                hasher.combine(rawCode.utf8.count)
                hasher.combine(rawCode)
            } else {
                for idx in 0..<visibleCount {
                    hasher.combine(lines[idx])
                }
            }
            key = "codehl:\(lines.count):\(visibleCount):\(hasher.finalize())"
        }
        return cachedCode(kindTag: "hl", visibleCount: visibleCount, fallbackKey: key) {
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            // Pre-allocate all 4 font variants once outside the token loop.
            let regularFont = codeUIFont(bold: false, italic: false)
            let boldFont = codeUIFont(bold: true, italic: false)
            let italicFont = codeUIFont(bold: false, italic: true)
            let boldItalicFont = codeUIFont(bold: true, italic: true)
            let uiPrimary = UIColor(palette.fgPrimary)
            let newlineAttr = NSAttributedString(string: "\n", attributes: [.font: regularFont, .paragraphStyle: p])
            var localUIColors: [String: UIColor] = [:]

            for idx in 0..<visibleCount {
                let line = lines[idx]
                if idx > 0 {
                    out.append(newlineAttr)
                }
                for token in line.tokens {
                    let fg: UIColor
                    if token.fgHex.isEmpty {
                        fg = uiPrimary
                    } else if let cached = localUIColors[token.fgHex] {
                        fg = cached
                    } else {
                        let resolved = UIColor(adjustedTokenColor(hex: token.fgHex))
                        localUIColors[token.fgHex] = resolved
                        fg = resolved
                    }
                    let font: UIFont
                    switch (token.bold, token.italic) {
                    case (false, false): font = regularFont
                    case (true, false): font = boldFont
                    case (false, true): font = italicFont
                    case (true, true): font = boldItalicFont
                    }
                    out.append(NSAttributedString(
                        string: token.text,
                        attributes: [
                            .font: font,
                            .foregroundColor: fg,
                            .paragraphStyle: p
                        ]
                    ))
                }
            }
            return out
        }
    }

    private func adjustedTokenColor(hex: String) -> Color {
        OrbitStyledTextCache.shared.cachedColor(hex: hex, isDark: palette.isDark, fallback: palette.fgPrimary)
    }
}
