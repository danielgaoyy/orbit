import SwiftUI
import UIKit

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

    private let streamingLineSplits: NSCache<NSString, LineSplitBox> = {
        let cache = NSCache<NSString, LineSplitBox>()
        cache.countLimit = 16
        cache.totalCostLimit = 1 * 1024 * 1024
        return cache
    }()

    func segments(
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

    func splitLines(for rawCode: String, contentHash: String = "", isStreaming: Bool = false) -> [String] {
        let targetCache = isStreaming ? streamingLineSplits : lineSplits
        let isKeyed = !contentHash.isEmpty
        let key = isKeyed
            ? "h:\(contentHash)"
            : "r:\(rawCode.utf8.count):\(rawCode.hashValue)"
        let nsKey = key as NSString
        if let cached = targetCache.object(forKey: nsKey) {
            if isKeyed || cached.sourceRaw == rawCode {
                return cached.lines
            }
            return Self.computeSplitLines(rawCode)
        }
        let split = Self.computeSplitLines(rawCode)
        let cost = max(64, rawCode.utf8.count + split.count * 16)
        targetCache.setObject(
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
        streamingLineSplits.removeAllObjects()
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
        isStreaming: Bool = false,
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
        return attributedString(forKey: key, isStreaming: isStreaming, build: build)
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
        cachedColor(hex: hex, lightHex: nil, isDark: isDark, fallback: fallback)
    }

    /// Resolves syntax token colors using `lightHex` (`token.lightFgHex`) directly in light mode
    /// so light-theme code uses calibrated high-contrast hues rather than darkened dark-mode hexes.
    func cachedColor(hex: String, lightHex: String?, isDark: Bool, fallback: Color) -> Color {
        let trimmedLight = lightHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usesPrecalibratedLight = !isDark && (trimmedLight?.isEmpty == false)
        let effectiveHex = usesPrecalibratedLight ? (trimmedLight ?? hex) : hex
        let key = "\(isDark ? "d" : (usesPrecalibratedLight ? "lp" : "l")):\(effectiveHex)"

        colorLock.lock()
        if let hit = hexColorMap[key] {
            colorLock.unlock()
            return hit
        }
        colorLock.unlock()

        let resolved: Color
        if !isDark {
            let clean = effectiveHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if clean.count == 6, let rgb = UInt64(clean, radix: 16) {
                let r = Double((rgb >> 16) & 0xFF) / 255.0
                let g = Double((rgb >> 8) & 0xFF) / 255.0
                let b = Double(rgb & 0xFF) / 255.0
                let luminance = 0.299 * r + 0.587 * g + 0.114 * b
                if luminance > 0.78 {
                    resolved = fallback
                } else if usesPrecalibratedLight {
                    resolved = Color(red: r, green: g, blue: b)
                } else {
                    resolved = Color(red: r * 0.72, green: g * 0.72, blue: b * 0.72)
                }
            } else {
                resolved = fallback
            }
        } else {
            resolved = Color(hex: effectiveHex)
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
