import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Zero-Cost AppKit Live-Scroll Tracker (Suppresses Per-Glyph Hover Hit-Testing at 120Hz)

@MainActor
final class OrbitStageLiveScrollTracker {
    static let shared = OrbitStageLiveScrollTracker()

    private let activeScrollViews = NSHashTable<NSScrollView>.weakObjects()
    private var willStartToken: NSObjectProtocol?
    private var didEndToken: NSObjectProtocol?

    private init() {
        let center = NotificationCenter.default
        willStartToken = center.addObserver(
            forName: NSScrollView.willStartLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                self?.activeScrollViews.add(sv)
            }
        }
        didEndToken = center.addObserver(
            forName: NSScrollView.didEndLiveScrollNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let sv = note.object as? NSScrollView else { return }
            MainActor.assumeIsolated {
                self?.activeScrollViews.remove(sv)
            }
        }
    }

    var hasActiveLiveScroll: Bool {
        activeScrollViews.count > 0
    }

    func isLiveScrolling(enclosing view: NSView) -> Bool {
        guard activeScrollViews.count > 0 else { return false }
        var cursor: NSView? = view
        while let current = cursor {
            if let sv = current as? NSScrollView, activeScrollViews.contains(sv) {
                return true
            }
            cursor = current.superview
        }
        return false
    }
}

// MARK: - Reference-Typed Stage Action Router (Zero Closure Reallocation for Equatable Diffing)

/// Stable reference-type action router passed across Stage turn, step, and markdown subviews.
/// Compared by reference identity (`===`) in `Equatable` views so historical turns never re-diff
/// due to fresh closure allocations on parent body evaluation.
@MainActor
final class OrbitMacStageActionRouter {
    var onOpenFile: (String) -> Void
    var onOpenDiff: (String) -> Void
    var onOpenSubagent: (String, String) -> Void
    var onOpenLink: (String) -> Void
    var onOpenMedia: (String, String, String) -> Void
    var onResolveMediaURL: ((String) async -> URL?)?
    var onSelectSourceSession: ((String, String) -> Void)?
    var onRequestRewind: ((UInt64, String) -> Void)?
    var onRequestFork: ((UInt64?, Bool) -> Void)?

    // Stage Parity optional hooks (defaulted so all existing callers remain 100% source-compatible)
    weak var store: OrbitMacAppStore?
    var explicitScope: OrbitSessionScopeKey?
    var explicitCwd: String?
    var onOpenFileAtLine: ((String, Int?, Int?, Int?) -> Void)?
    var onOpenBrowser: ((String) -> Void)?
    var onOpenArtifact: ((OrbitParsedInlineArtifactDirective) -> Void)?
    var onRunCodeInTerminal: ((String, Bool) -> Void)?
    var onCiteMediaTimestamp: ((String, Double) -> Void)?
    var onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)?
    var onAskSideQuestion: ((String) -> Void)?
    var onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)?
    var subagentMatcher: OrbitSubagentNameMatcher?

    init(
        onOpenFile: @escaping (String) -> Void = { _ in },
        onOpenDiff: @escaping (String) -> Void = { _ in },
        onOpenSubagent: @escaping (String, String) -> Void = { _, _ in },
        onOpenLink: @escaping (String) -> Void = { _ in },
        onOpenMedia: @escaping (String, String, String) -> Void = { _, _, _ in },
        onResolveMediaURL: ((String) async -> URL?)? = nil,
        onSelectSourceSession: ((String, String) -> Void)? = nil,
        onRequestRewind: ((UInt64, String) -> Void)? = nil,
        onRequestFork: ((UInt64?, Bool) -> Void)? = nil,
        store: OrbitMacAppStore? = nil,
        explicitScope: OrbitSessionScopeKey? = nil,
        explicitCwd: String? = nil,
        onOpenFileAtLine: ((String, Int?, Int?, Int?) -> Void)? = nil,
        onOpenBrowser: ((String) -> Void)? = nil,
        onOpenArtifact: ((OrbitParsedInlineArtifactDirective) -> Void)? = nil,
        onRunCodeInTerminal: ((String, Bool) -> Void)? = nil,
        onCiteMediaTimestamp: ((String, Double) -> Void)? = nil,
        onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)? = nil,
        onAskSideQuestion: ((String) -> Void)? = nil,
        onResolvePermissionCheckpoint: ((String, String, String, String) async -> Bool)? = nil,
        subagentMatcher: OrbitSubagentNameMatcher? = nil
    ) {
        self.onOpenFile = onOpenFile
        self.onOpenDiff = onOpenDiff
        self.onOpenSubagent = onOpenSubagent
        self.onOpenLink = onOpenLink
        self.onOpenMedia = onOpenMedia
        self.onResolveMediaURL = onResolveMediaURL
        self.onSelectSourceSession = onSelectSourceSession
        self.onRequestRewind = onRequestRewind
        self.onRequestFork = onRequestFork
        self.store = store
        self.explicitScope = explicitScope
        self.explicitCwd = explicitCwd
        self.onOpenFileAtLine = onOpenFileAtLine
        self.onOpenBrowser = onOpenBrowser
        self.onOpenArtifact = onOpenArtifact
        self.onRunCodeInTerminal = onRunCodeInTerminal
        self.onCiteMediaTimestamp = onCiteMediaTimestamp
        self.onRenderDiagram = onRenderDiagram
        self.onAskSideQuestion = onAskSideQuestion
        self.onResolvePermissionCheckpoint = onResolvePermissionCheckpoint
        self.subagentMatcher = subagentMatcher
    }

    var resolvedStore: OrbitMacAppStore? {
        store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
    }
}

// MARK: - Bounded AttributedString & Syntax Highlight Cache (120Hz Main-Thread Safe)

@MainActor
enum OrbitStageMarkdownCache {
    private final class SpansCacheEntry: NSObject {
        let spans: [FfiInlineSpan]
        let attributed: AttributedString
        init(spans: [FfiInlineSpan], attributed: AttributedString) {
            self.spans = spans
            self.attributed = attributed
        }
    }

    private final class PlainCacheEntry: NSObject {
        let text: String
        let attributed: AttributedString
        init(text: String, attributed: AttributedString) {
            self.text = text
            self.attributed = attributed
        }
    }

    private final class PlainNSAttributedCacheEntry: NSObject {
        let text: String
        let highlightQuery: String
        let attributed: NSAttributedString
        init(text: String, highlightQuery: String, attributed: NSAttributedString) {
            self.text = text
            self.highlightQuery = highlightQuery
            self.attributed = attributed
        }
    }

    private final class CodeCacheEntry: NSObject {
        let rawCode: String?
        let rawCodeLength: Int
        let lineCount: Int
        let lines: [FfiHighlightedLine]?
        let attributed: AttributedString
        init(
            rawCode: String?,
            rawCodeLength: Int,
            lineCount: Int,
            lines: [FfiHighlightedLine]?,
            attributed: AttributedString
        ) {
            self.rawCode = rawCode
            self.rawCodeLength = rawCodeLength
            self.lineCount = lineCount
            self.lines = lines
            self.attributed = attributed
        }
    }

    private final class WrappedCodeCacheEntry: NSObject {
        let rawCode: String?
        let rawCodeLength: Int
        let lineCount: Int
        let rows: [AttributedString]
        init(rawCode: String?, rawCodeLength: Int, lineCount: Int, rows: [AttributedString]) {
            self.rawCode = rawCode
            self.rawCodeLength = rawCodeLength
            self.lineCount = lineCount
            self.rows = rows
        }
    }

    private final class InteractiveSpansCacheEntry: NSObject {
        let spans: [FfiInlineSpan]
        let attributed: NSAttributedString
        init(spans: [FfiInlineSpan], attributed: NSAttributedString) {
            self.spans = spans
            self.attributed = attributed
        }
    }

    private final class ProseRunCacheEntry: NSObject {
        let blocks: [FfiRichBlock]
        let attributed: NSAttributedString
        init(blocks: [FfiRichBlock], attributed: NSAttributedString) {
            self.blocks = blocks
            self.attributed = attributed
        }
    }

    private final class CodeNSAttributedCacheEntry: NSObject {
        let rawCode: String?
        let rawCodeLength: Int
        let lineCount: Int
        let lines: [FfiHighlightedLine]?
        let attributed: NSAttributedString
        init(
            rawCode: String?,
            rawCodeLength: Int,
            lineCount: Int,
            lines: [FfiHighlightedLine]?,
            attributed: NSAttributedString
        ) {
            self.rawCode = rawCode
            self.rawCodeLength = rawCodeLength
            self.lineCount = lineCount
            self.lines = lines
            self.attributed = attributed
        }
    }

    private static let purgeHookRegistration: Void = {
        OrbitDesignCacheManager.registerPurgeHook("OrbitStageMarkdownCache") {
            Task { @MainActor in
                OrbitStageMarkdownCache.purgeMemoryPressure()
            }
        }
    }()

    private static func ensurePurgeHookRegistered() {
        _ = purgeHookRegistration
    }

    private static let spansCache: NSCache<NSString, SpansCacheEntry> = {
        let c = NSCache<NSString, SpansCacheEntry>()
        c.countLimit = 1_500
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    private static let interactiveSpansCache: NSCache<NSString, InteractiveSpansCacheEntry> = {
        let c = NSCache<NSString, InteractiveSpansCacheEntry>()
        c.countLimit = 1_000
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    private static let proseRunCache: NSCache<NSString, ProseRunCacheEntry> = {
        let c = NSCache<NSString, ProseRunCacheEntry>()
        c.countLimit = 800
        c.totalCostLimit = 12 * 1024 * 1024
        return c
    }()

    private static let plainCache: NSCache<NSString, PlainCacheEntry> = {
        let c = NSCache<NSString, PlainCacheEntry>()
        c.countLimit = 512
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()

    private static let plainNSAttributedCache: NSCache<NSString, PlainNSAttributedCacheEntry> = {
        let c = NSCache<NSString, PlainNSAttributedCacheEntry>()
        c.countLimit = 512
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    private static let codeCache: NSCache<NSString, CodeCacheEntry> = {
        let c = NSCache<NSString, CodeCacheEntry>()
        c.countLimit = 384
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private static let codeNSAttributedCache: NSCache<NSString, CodeNSAttributedCacheEntry> = {
        let c = NSCache<NSString, CodeNSAttributedCacheEntry>()
        c.countLimit = 384
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private static let wrappedCodeCache: NSCache<NSString, WrappedCodeCacheEntry> = {
        let c = NSCache<NSString, WrappedCodeCacheEntry>()
        c.countLimit = 128
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    private static let gutterCache: NSCache<NSNumber, NSString> = {
        let c = NSCache<NSNumber, NSString>()
        c.countLimit = 256
        return c
    }()

    private static let monoFontsCache: NSCache<NSNumber, NSFont> = {
        let c = NSCache<NSNumber, NSFont>()
        c.countLimit = 64
        return c
    }()

    // Dedicated single-slot caches for the actively streaming tail block so 30Hz streaming tokens
    // never evict settled historical markdown / code entries from the bounded NSCaches above.
    private static var tailSpansSlot: (key: String, entry: SpansCacheEntry)?
    private static var tailInteractiveSpansSlot: (key: String, entry: InteractiveSpansCacheEntry)?
    private static var tailProseRunSlot: (key: String, entry: ProseRunCacheEntry)?
    private static var tailCodeNSAttributedSlot: (key: String, entry: CodeNSAttributedCacheEntry)?
    private static var tailPlainSlot: (key: String, entry: PlainCacheEntry)?
    private static var tailCodeSlot: (key: String, entry: CodeCacheEntry)?
    private static var tailWrappedCodeSlot: (key: String, entry: WrappedCodeCacheEntry)?

    // 4-slot LRU rings keyed by `(firstLineHash, fontSizeTenths, isDark)` for incremental settled-prefix
    // accumulation so concurrent streaming code blocks across Main Stage + Subagent/Peer panes never thrash!
    private static let maxStreamingCodePrefixSlots = 4
    private static var streamingPrefixAccessClock: UInt64 = 0

    private struct StreamingCodePrefixSlot {
        var firstLineHash: Int = 0
        var fontSizeTenths: Int = 0
        var isDark: Bool = false
        var lastAccessTick: UInt64 = 0
        var settledLines: [FfiHighlightedLine] = []
        var prefixAttributed: AttributedString = AttributedString()

        func matchesPrefix(
            of lines: [FfiHighlightedLine],
            settledCount: Int,
            firstLineHash: Int,
            fontSizeTenths: Int,
            isDark: Bool
        ) -> Bool {
            guard self.firstLineHash == firstLineHash,
                  self.fontSizeTenths == fontSizeTenths,
                  self.isDark == isDark else {
                return false
            }
            let cachedCount = settledLines.count
            guard cachedCount <= settledCount else { return false }
            guard cachedCount > 0 else { return true }
            return settledLines[cachedCount - 1] == lines[cachedCount - 1]
                && settledLines[0] == lines[0]
                && lines.prefix(cachedCount).elementsEqual(settledLines)
        }
    }

    private struct StreamingWrappedCodePrefixSlot {
        var firstLineHash: Int = 0
        var fontSizeTenths: Int = 0
        var isDark: Bool = false
        var lastAccessTick: UInt64 = 0
        var settledLines: [FfiHighlightedLine] = []
        var settledRows: [AttributedString] = []

        func matchesPrefix(
            of lines: [FfiHighlightedLine],
            settledCount: Int,
            firstLineHash: Int,
            fontSizeTenths: Int,
            isDark: Bool
        ) -> Bool {
            guard self.firstLineHash == firstLineHash,
                  self.fontSizeTenths == fontSizeTenths,
                  self.isDark == isDark else {
                return false
            }
            let cachedCount = settledLines.count
            guard cachedCount <= settledCount else { return false }
            guard cachedCount > 0 else { return true }
            return settledLines[cachedCount - 1] == lines[cachedCount - 1]
                && settledLines[0] == lines[0]
                && lines.prefix(cachedCount).elementsEqual(settledLines)
        }
    }

    private static var streamingCodePrefixRing: [StreamingCodePrefixSlot] = []
    private static var streamingWrappedCodePrefixRing: [StreamingWrappedCodePrefixSlot] = []

    // Multi-scope 8-entry LRU cache so Main Stage and Subagent/Peer panes never thrash each other.
    private static var subagentMatchersByKey: [Int: OrbitSubagentNameMatcher] = [:]
    private static var subagentMatcherOrder: [Int] = []

    private static func purgeMemoryPressure() {
        spansCache.removeAllObjects()
        interactiveSpansCache.removeAllObjects()
        proseRunCache.removeAllObjects()
        plainCache.removeAllObjects()
        plainNSAttributedCache.removeAllObjects()
        codeCache.removeAllObjects()
        codeNSAttributedCache.removeAllObjects()
        wrappedCodeCache.removeAllObjects()
        gutterCache.removeAllObjects()
        tailSpansSlot = nil
        tailInteractiveSpansSlot = nil
        tailProseRunSlot = nil
        tailPlainSlot = nil
        tailCodeSlot = nil
        tailCodeNSAttributedSlot = nil
        tailWrappedCodeSlot = nil
        streamingCodePrefixRing.removeAll()
        streamingWrappedCodePrefixRing.removeAll()
        subagentMatchersByKey.removeAll()
        subagentMatcherOrder.removeAll()
    }

    static func plainProseNSAttributedString(
        text: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        inkColor: NSColor,
        highlightQuery: String,
        builder: () -> NSAttributedString
    ) -> NSAttributedString {
        ensurePurgeHookRegistered()
        let rgb = inkColor.usingColorSpace(.sRGB) ?? inkColor
        let r = Int((rgb.redComponent * 255.0).rounded())
        let g = Int((rgb.greenComponent * 255.0).rounded())
        let b = Int((rgb.blueComponent * 255.0).rounded())
        let a = Int((rgb.alphaComponent * 255.0).rounded())
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(highlightQuery)
        let key = "pns_\(Int((fontSize * 10).rounded()))_\(Int((lineSpacing * 10).rounded()))_\(r)_\(g)_\(b)_\(a)_\(text.utf8.count)_\(hasher.finalize())" as NSString
        if let hit = plainNSAttributedCache.object(forKey: key),
           hit.text == text,
           hit.highlightQuery == highlightQuery {
            return hit.attributed
        }
        let built = builder()
        plainNSAttributedCache.setObject(
            PlainNSAttributedCacheEntry(text: text, highlightQuery: highlightQuery, attributed: built),
            forKey: key,
            cost: max(128, text.utf8.count * 4)
        )
        return built
    }

    static func clearAll() {
        purgeMemoryPressure()
        OrbitMacDiagramCache.shared.clear()
        OrbitMathLatexRenderer.shared.clearCache()
        OrbitStageCodeBlockExpansionStore.shared.clear()
        OrbitStageImageCache.shared.clear()
        OrbitStageTurnHeightCache.shared.clear()
        OrbitInlineLinkTextView.clearSharedMeasuredSizeCache()
        OrbitOffscreenWebKitSnapshotter.shared.reclaimResources()
    }

    static func gutterText(lineCount: Int) -> String {
        ensurePurgeHookRegistered()
        guard lineCount > 0 else { return "" }
        let key = NSNumber(value: lineCount)
        if let hit = gutterCache.object(forKey: key) {
            return hit as String
        }
        var out = ""
        out.reserveCapacity(lineCount * 4)
        for i in 1...lineCount {
            if i > 1 { out.append("\n") }
            out.append(String(i))
        }
        gutterCache.setObject(out as NSString, forKey: key)
        return out
    }

    static func monospacedFont(size: CGFloat, bold: Bool, italic: Bool) -> NSFont {
        ensurePurgeHookRegistered()
        let key = NSNumber(value: Int((size * 10).rounded()) * 4 + (bold ? 2 : 0) + (italic ? 1 : 0))
        if let existing = monoFontsCache.object(forKey: key) {
            return existing
        }
        var font = NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
        if italic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        monoFontsCache.setObject(font, forKey: key)
        return font
    }

    static func monospacedDigitSystemFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    }

    static func hasCachedProseRun(
        blocks: [FfiRichBlock],
        baseSize: CGFloat,
        codeSize: CGFloat,
        bodyLineSpacing: CGFloat,
        listLineSpacing: CGFloat,
        inkTag: Int,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int
    ) -> Bool {
        var hasher = Hasher()
        hasher.combine(blocks)
        let h = hasher.finalize()
        let keyStr = "prose|\(h)|\(blocks.count)|\(Int((baseSize * 10).rounded()))|\(Int((codeSize * 10).rounded()))|\(Int((bodyLineSpacing * 10).rounded()))|\(Int((listLineSpacing * 10).rounded()))|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)"
        guard let hit = proseRunCache.object(forKey: keyStr as NSString) else { return false }
        return hit.blocks == blocks
    }

    static func insertPrewarmedCodeNSAttributedString(
        contentHash: String,
        rawCode: String,
        lines: [FfiHighlightedLine],
        lineCount: Int,
        codeFontSize: CGFloat,
        lineSpacing: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        attributed: NSAttributedString
    ) {
        ensurePurgeHookRegistered()
        let hasHash = !contentHash.isEmpty
        let rawLen = rawCode.utf8.count
        let unhashedTag = hasHash ? "" : ":\(rawCode.hashValue):\(lines.hashValue)"
        let keyStr = "ns:\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 10).rounded())):\(Int((lineSpacing * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        let key = keyStr as NSString
        if codeNSAttributedCache.object(forKey: key) != nil {
            return
        }
        let entry = CodeNSAttributedCacheEntry(
            rawCode: hasHash ? nil : rawCode,
            rawCodeLength: rawLen,
            lineCount: lineCount,
            lines: hasHash ? nil : lines,
            attributed: attributed
        )
        codeNSAttributedCache.setObject(entry, forKey: key, cost: max(128, rawLen * 4))
    }

    static func hasCachedCodeNSAttributedString(
        contentHash: String,
        rawCode: String,
        lines: [FfiHighlightedLine],
        lineCount: Int,
        codeFontSize: CGFloat,
        lineSpacing: CGFloat,
        isDark: Bool,
        highlightQuery: String
    ) -> Bool {
        let hasHash = !contentHash.isEmpty
        let rawLen = rawCode.utf8.count
        let unhashedTag = hasHash ? "" : ":\(rawCode.hashValue):\(lines.hashValue)"
        let keyStr = "ns:\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 10).rounded())):\(Int((lineSpacing * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        guard let hit = codeNSAttributedCache.object(forKey: keyStr as NSString) else { return false }
        return hit.rawCodeLength == rawLen
            && hit.lineCount == lineCount
            && (hasHash || (hit.rawCode == rawCode && hit.lines == lines))
    }

    /// Thread-safe, lock-free syntax-highlighted code `NSAttributedString` builder safe to run on
    /// background worker threads during pre-commit history pagination warmup.
    nonisolated static func buildHighlightedCodeNSAttributedStringOffMain(
        lines: [FfiHighlightedLine],
        rawFallback: String,
        codeFontSize: CGFloat,
        lineSpacing: CGFloat,
        defaultInkRed: CGFloat,
        defaultInkGreen: CGFloat,
        defaultInkBlue: CGFloat,
        defaultInkAlpha: CGFloat,
        isDark: Bool
    ) -> NSAttributedString {
        let baseFont = NSFont.monospacedSystemFont(ofSize: codeFontSize, weight: .regular)
        let localLM = NSLayoutManager()
        let defLH = localLM.defaultLineHeight(for: baseFont)
        let clampedExtra = max(0, lineSpacing)
        let targetLH: CGFloat
        let baselineOffset: CGFloat
        if clampedExtra > 0.25 {
            targetLH = (defLH + clampedExtra).rounded(.toNearestOrAwayFromZero)
            let actualExtra = max(0, targetLH - defLH)
            baselineOffset = actualExtra * 0.5 + 1.0
        } else {
            targetLH = 0
            baselineOffset = 0
        }

        let para = NSMutableParagraphStyle()
        para.lineSpacing = 0
        para.minimumLineHeight = targetLH
        para.lineBreakMode = .byWordWrapping

        var newlineAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .paragraphStyle: para,
        ]
        if baselineOffset > 0.01 {
            newlineAttrs[.baselineOffset] = baselineOffset
        }

        var localColorCache: [String: NSColor] = [:]
        var boldFontCache: NSFont?
        var italicFontCache: NSFont?
        var boldItalicFontCache: NSFont?

        func resolveFont(bold: Bool, italic: Bool) -> NSFont {
            switch (bold, italic) {
            case (false, false): return baseFont
            case (true, false):
                if let cached = boldFontCache { return cached }
                let f = NSFont.monospacedSystemFont(ofSize: codeFontSize, weight: .semibold)
                boldFontCache = f
                return f
            case (false, true):
                if let cached = italicFontCache { return cached }
                let f = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
                italicFontCache = f
                return f
            case (true, true):
                if let cached = boldItalicFontCache { return cached }
                let boldF = NSFont.monospacedSystemFont(ofSize: codeFontSize, weight: .semibold)
                let f = NSFontManager.shared.convert(boldF, toHaveTrait: .italicFontMask)
                boldItalicFontCache = f
                return f
            }
        }

        func parseHex(_ hex: String) -> NSColor {
            if let hit = localColorCache[hex] { return hit }
            let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            var value: UInt64 = 0
            let resolved: NSColor
            if Scanner(string: stripped).scanHexInt64(&value) {
                if stripped.count == 6 {
                    resolved = NSColor(
                        srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
                        green: CGFloat((value >> 8) & 0xFF) / 255.0,
                        blue: CGFloat(value & 0xFF) / 255.0,
                        alpha: 1.0
                    )
                } else if stripped.count == 8 {
                    resolved = NSColor(
                        srgbRed: CGFloat((value >> 24) & 0xFF) / 255.0,
                        green: CGFloat((value >> 16) & 0xFF) / 255.0,
                        blue: CGFloat((value >> 8) & 0xFF) / 255.0,
                        alpha: CGFloat(value & 0xFF) / 255.0
                    )
                } else {
                    resolved = NSColor(srgbRed: defaultInkRed, green: defaultInkGreen, blue: defaultInkBlue, alpha: defaultInkAlpha)
                }
            } else {
                resolved = NSColor(srgbRed: defaultInkRed, green: defaultInkGreen, blue: defaultInkBlue, alpha: defaultInkAlpha)
            }
            localColorCache[hex] = resolved
            return resolved
        }

        let mutable = NSMutableAttributedString()
        mutable.beginEditing()
        if lines.isEmpty {
            var fallbackAttrs = newlineAttrs
            fallbackAttrs[.foregroundColor] = NSColor(
                srgbRed: defaultInkRed,
                green: defaultInkGreen,
                blue: defaultInkBlue,
                alpha: defaultInkAlpha
            )
            mutable.append(NSAttributedString(string: rawFallback, attributes: fallbackAttrs))
        } else {
            let newlineAttr = NSAttributedString(string: "\n", attributes: newlineAttrs)
            for (idx, line) in lines.enumerated() {
                if idx > 0 {
                    mutable.append(newlineAttr)
                }
                if line.tokens.isEmpty {
                    continue
                }
                for token in line.tokens {
                    let font = (token.bold || token.italic)
                        ? resolveFont(bold: token.bold, italic: token.italic)
                        : baseFont
                    let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                    var tokenAttrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: parseHex(hex),
                        .paragraphStyle: para,
                    ]
                    if baselineOffset > 0.01 {
                        tokenAttrs[.baselineOffset] = baselineOffset
                    }
                    mutable.append(NSAttributedString(string: token.text, attributes: tokenAttrs))
                }
            }
        }
        mutable.endEditing()
        return mutable.copy() as? NSAttributedString ?? mutable
    }

    static func cachedProseRun(
        blocks: [FfiRichBlock],
        baseSize: CGFloat,
        codeSize: CGFloat,
        bodyLineSpacing: CGFloat,
        listLineSpacing: CGFloat,
        inkTag: Int,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int,
        skipCacheWrite: Bool = false,
        builder: () -> NSAttributedString
    ) -> NSAttributedString {
        ensurePurgeHookRegistered()
        var hasher = Hasher()
        hasher.combine(blocks)
        let h = hasher.finalize()
        let keyStr = "prose|\(h)|\(blocks.count)|\(Int((baseSize * 10).rounded()))|\(Int((codeSize * 10).rounded()))|\(Int((bodyLineSpacing * 10).rounded()))|\(Int((listLineSpacing * 10).rounded()))|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)"
        if skipCacheWrite,
           let slot = tailProseRunSlot,
           slot.key == keyStr,
           slot.entry.blocks == blocks {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = proseRunCache.object(forKey: key), hit.blocks == blocks {
            return hit.attributed
        }
        let built = builder()
        let entry = ProseRunCacheEntry(blocks: blocks, attributed: built)
        if skipCacheWrite {
            tailProseRunSlot = (keyStr, entry)
        } else {
            proseRunCache.setObject(entry, forKey: key, cost: max(256, built.length * 4))
        }
        return built
    }

    static func cachedCodeNSAttributedString(
        contentHash: String,
        rawCode: String,
        lines: [FfiHighlightedLine] = [],
        lineCount: Int,
        codeFontSize: CGFloat,
        lineSpacing: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        skipCacheWrite: Bool = false,
        build: () -> NSAttributedString
    ) -> NSAttributedString {
        ensurePurgeHookRegistered()
        let hasHash = !contentHash.isEmpty
        let rawLen = rawCode.utf8.count
        let unhashedTag = hasHash ? "" : ":\(rawCode.hashValue):\(lines.hashValue)"
        let keyStr = "ns:\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 10).rounded())):\(Int((lineSpacing * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailCodeNSAttributedSlot,
           slot.key == keyStr,
           slot.entry.rawCodeLength == rawLen,
           slot.entry.lineCount == lineCount,
           (hasHash || (slot.entry.rawCode == rawCode && slot.entry.lines == lines)) {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = codeNSAttributedCache.object(forKey: key),
           hit.rawCodeLength == rawLen,
           hit.lineCount == lineCount,
           (hasHash || (hit.rawCode == rawCode && hit.lines == lines)) {
            return hit.attributed
        }
        let built = build()
        let entry = CodeNSAttributedCacheEntry(
            rawCode: hasHash ? nil : rawCode,
            rawCodeLength: rawLen,
            lineCount: lineCount,
            lines: hasHash ? nil : lines,
            attributed: built
        )
        if skipCacheWrite {
            tailCodeNSAttributedSlot = (keyStr, entry)
        } else {
            codeNSAttributedCache.setObject(entry, forKey: key, cost: max(128, rawLen * 4))
        }
        return built
    }

    static func buildHighlightedCodeNSAttributedString(
        lines: [FfiHighlightedLine],
        rawFallback: String,
        codeFontSize: CGFloat,
        lineSpacing: CGFloat,
        defaultInkColor: NSColor,
        isDark: Bool,
        highlightQuery: String
    ) -> NSAttributedString {
        let baseFont = monospacedFont(size: codeFontSize, bold: false, italic: false)
        let metrics = OrbitTextLineMetrics.resolve(for: baseFont, desiredLineSpacing: lineSpacing)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 0
        para.minimumLineHeight = metrics.minimumLineHeight
        para.lineBreakMode = .byWordWrapping

        var newlineAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .paragraphStyle: para,
        ]
        if metrics.baselineOffset > 0.01 {
            newlineAttrs[.baselineOffset] = metrics.baselineOffset
        }

        let mutable = NSMutableAttributedString()
        mutable.beginEditing()
        if lines.isEmpty {
            var fallbackAttrs = newlineAttrs
            fallbackAttrs[.foregroundColor] = defaultInkColor
            mutable.append(NSAttributedString(string: rawFallback, attributes: fallbackAttrs))
        } else {
            let newlineAttr = NSAttributedString(string: "\n", attributes: newlineAttrs)
            for (idx, line) in lines.enumerated() {
                if idx > 0 {
                    mutable.append(newlineAttr)
                }
                if line.tokens.isEmpty {
                    continue
                }
                for token in line.tokens {
                    let font = (token.bold || token.italic)
                        ? monospacedFont(size: codeFontSize, bold: token.bold, italic: token.italic)
                        : baseFont
                    let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                    var tokenAttrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: NSColor.orbitHex(hex),
                        .paragraphStyle: para,
                    ]
                    if metrics.baselineOffset > 0.01 {
                        tokenAttrs[.baselineOffset] = metrics.baselineOffset
                    }
                    mutable.append(NSAttributedString(string: token.text, attributes: tokenAttrs))
                }
            }
        }

        let needle = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty, mutable.length > 0 {
            let fullStr = mutable.string as NSString
            var searchRange = NSRange(location: 0, length: fullStr.length)
            while searchRange.length > 0 {
                let found = fullStr.range(
                    of: needle,
                    options: [.caseInsensitive, .diacriticInsensitive],
                    range: searchRange
                )
                guard found.location != NSNotFound else { break }
                mutable.addAttributes(
                    [
                        .backgroundColor: NSColor.findHighlightColor.withAlphaComponent(0.68),
                        .foregroundColor: NSColor.black,
                    ],
                    range: found
                )
                let nextLoc = found.location + found.length
                searchRange = NSRange(location: nextLoc, length: max(0, fullStr.length - nextLoc))
            }
        }
        mutable.endEditing()
        return mutable.copy() as? NSAttributedString ?? mutable
    }

    static func subagentMatcher(
        for entries: [FfiSessionSubagentEntry]
    ) -> (matcher: OrbitSubagentNameMatcher?, tag: Int) {
        ensurePurgeHookRegistered()
        guard !entries.isEmpty else { return (nil, 0) }
        var hasher = Hasher()
        hasher.combine(entries.count)
        for entry in entries {
            hasher.combine(entry.id)
            hasher.combine(entry.role)
            hasher.combine(entry.childAgentId)
        }
        let key = hasher.finalize()
        if let cached = subagentMatchersByKey[key] {
            return (cached, key)
        }
        let nodes: [OrbitSubagentTreeNode] = entries.map { entry in
            OrbitSubagentTreeNode(
                key: entry.id,
                callId: entry.id,
                title: entry.role,
                status: .running,
                childHostId: entry.hostId ?? "",
                childAgentId: entry.childAgentId ?? entry.providerSubagentId ?? entry.id,
                parentHostId: entry.parentHostId,
                parentAgentId: entry.parentAgentId,
                depth: max(1, Int(entry.depth))
            )
        }
        guard let matcher = OrbitSubagentTreeLogic.buildSubagentNameMatcher(subagents: nodes) else {
            return (nil, 0)
        }
        if subagentMatchersByKey.count >= 8, !subagentMatcherOrder.isEmpty {
            let evicted = subagentMatcherOrder.removeFirst()
            subagentMatchersByKey.removeValue(forKey: evicted)
        }
        subagentMatchersByKey[key] = matcher
        subagentMatcherOrder.append(key)
        return (matcher, key)
    }

    static func cachedSpans(
        spans: [FfiInlineSpan],
        baseSize: CGFloat,
        weightTag: Int,
        codeSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int = 0,
        skipCacheWrite: Bool = false,
        build: () -> AttributedString
    ) -> AttributedString {
        ensurePurgeHookRegistered()
        let keyStr = "\(spans.hashValue):\(spans.count):\(Int((baseSize * 10).rounded())):\(weightTag):\(Int((codeSize * 10).rounded())):\(isDark ? 1 : 0):\(subagentKeyTag):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailSpansSlot,
           slot.key == keyStr,
           slot.entry.spans == spans {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = spansCache.object(forKey: key), hit.spans == spans {
            return hit.attributed
        }
        let built = build()
        let entry = SpansCacheEntry(spans: spans, attributed: built)
        if skipCacheWrite {
            tailSpansSlot = (keyStr, entry)
        } else {
            let cost = max(64, built.characters.count * 4)
            spansCache.setObject(entry, forKey: key, cost: cost)
        }
        return built
    }

    static func cachedInteractiveSpans(
        spans: [FfiInlineSpan],
        baseSize: CGFloat,
        weightTag: Int,
        codeSize: CGFloat,
        lineSpacing: CGFloat,
        alignmentTag: Int,
        inkTag: Int,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int,
        mathSnapshotVersion: UInt64 = 0,
        skipCacheWrite: Bool = false,
        builder: () -> NSAttributedString
    ) -> NSAttributedString {
        ensurePurgeHookRegistered()
        var hasher = Hasher()
        for span in spans {
            hasher.combine(span.text)
            hasher.combine(span.bold)
            hasher.combine(span.italic)
            hasher.combine(span.strikethrough)
            hasher.combine(span.inlineCode)
            hasher.combine(span.linkUrl)
            hasher.combine(span.mathMl)
            hasher.combine(span.mathUnicode)
        }
        let h = hasher.finalize()
        let keyStr = "ns|\(h)|\(spans.count)|\(Int((baseSize * 10).rounded()))|\(weightTag)|\(Int((codeSize * 10).rounded()))|\(Int((lineSpacing * 10).rounded()))|\(alignmentTag)|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)|m\(mathSnapshotVersion)"
        if skipCacheWrite,
           let slot = tailInteractiveSpansSlot,
           slot.key == keyStr,
           slot.entry.spans == spans {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = interactiveSpansCache.object(forKey: key), hit.spans == spans {
            return hit.attributed
        }
        let built = builder()
        let entry = InteractiveSpansCacheEntry(spans: spans, attributed: built)
        if skipCacheWrite {
            tailInteractiveSpansSlot = (keyStr, entry)
        } else {
            interactiveSpansCache.setObject(entry, forKey: key, cost: max(128, built.length * 4))
        }
        return built
    }

    static func cachedPlain(
        text: String,
        fontSize: CGFloat,
        highlightQuery: String,
        skipCacheWrite: Bool = false,
        build: () -> AttributedString
    ) -> AttributedString {
        ensurePurgeHookRegistered()
        let keyStr = "\(text.hashValue):\(text.utf8.count):\(Int((fontSize * 10).rounded())):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailPlainSlot,
           slot.key == keyStr,
           slot.entry.text == text {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = plainCache.object(forKey: key), hit.text == text {
            return hit.attributed
        }
        let built = build()
        let entry = PlainCacheEntry(text: text, attributed: built)
        if skipCacheWrite {
            tailPlainSlot = (keyStr, entry)
        } else {
            let cost = max(64, text.utf8.count * 2)
            plainCache.setObject(entry, forKey: key, cost: cost)
        }
        return built
    }

    static func cachedCode(
        contentHash: String,
        rawCode: String,
        lines: [FfiHighlightedLine] = [],
        lineCount: Int,
        codeFontSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        skipCacheWrite: Bool = false,
        build: () -> AttributedString
    ) -> AttributedString {
        ensurePurgeHookRegistered()
        let hasHash = !contentHash.isEmpty
        let rawLen = rawCode.utf8.count
        let unhashedTag = hasHash ? "" : ":\(rawCode.hashValue):\(lines.hashValue)"
        let keyStr = "\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailCodeSlot,
           slot.key == keyStr,
           slot.entry.rawCodeLength == rawLen,
           slot.entry.lineCount == lineCount,
           (hasHash || (slot.entry.rawCode == rawCode && slot.entry.lines == lines)) {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = codeCache.object(forKey: key),
           hit.rawCodeLength == rawLen,
           hit.lineCount == lineCount,
           (hasHash || (hit.rawCode == rawCode && hit.lines == lines)) {
            return hit.attributed
        }
        let built = build()
        let entry = CodeCacheEntry(
            rawCode: hasHash ? nil : rawCode,
            rawCodeLength: rawLen,
            lineCount: lineCount,
            lines: hasHash ? nil : lines,
            attributed: built
        )
        if skipCacheWrite {
            tailCodeSlot = (keyStr, entry)
        } else {
            let cost = max(128, rawLen * 4)
            codeCache.setObject(entry, forKey: key, cost: cost)
        }
        return built
    }

    static func cachedWrappedCode(
        contentHash: String,
        rawCode: String,
        lines: [FfiHighlightedLine] = [],
        limit: Int,
        codeFontSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        skipCacheWrite: Bool = false,
        build: () -> [AttributedString]
    ) -> [AttributedString] {
        ensurePurgeHookRegistered()
        let hasHash = !contentHash.isEmpty
        let rawLen = rawCode.utf8.count
        let unhashedTag = hasHash ? "" : ":\(rawCode.hashValue):\(lines.hashValue)"
        let keyStr = "w:\(contentHash)\(unhashedTag):\(rawLen):\(limit):\(Int((codeFontSize * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailWrappedCodeSlot,
           slot.key == keyStr,
           slot.entry.rawCodeLength == rawLen,
           slot.entry.lineCount == limit,
           (hasHash || slot.entry.rawCode == rawCode) {
            return slot.entry.rows
        }
        let key = keyStr as NSString
        if let hit = wrappedCodeCache.object(forKey: key),
           hit.rawCodeLength == rawLen,
           hit.lineCount == limit,
           (hasHash || hit.rawCode == rawCode) {
            return hit.rows
        }
        let built = build()
        let entry = WrappedCodeCacheEntry(
            rawCode: hasHash ? nil : rawCode,
            rawCodeLength: rawLen,
            lineCount: limit,
            rows: built
        )
        if skipCacheWrite {
            tailWrappedCodeSlot = (keyStr, entry)
        } else {
            let cost = max(128, rawLen * 4)
            wrappedCodeCache.setObject(entry, forKey: key, cost: cost)
        }
        return built
    }

    private static func appendTokens(
        of line: FfiHighlightedLine,
        baseFont: NSFont,
        codeFontSize: CGFloat,
        isDark: Bool,
        into mutable: NSMutableAttributedString
    ) {
        for token in line.tokens {
            let font = (token.bold || token.italic)
                ? monospacedFont(size: codeFontSize, bold: token.bold, italic: token.italic)
                : baseFont
            let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
            mutable.append(NSAttributedString(
                string: token.text,
                attributes: [.font: font, .foregroundColor: NSColor.orbitHex(hex)]
            ))
        }
    }

    static func buildHighlightedCodeAttributedString(
        lines: [FfiHighlightedLine],
        codeFontSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        useStreamingPrefixCache: Bool
    ) -> AttributedString {
        guard !lines.isEmpty else { return AttributedString() }
        let baseFont = monospacedFont(size: codeFontSize, bold: false, italic: false)
        let newlineAttr = NSAttributedString(string: "\n", attributes: [.font: baseFont])

        if useStreamingPrefixCache && highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lines.count > 1 {
            let fontTenths = Int((codeFontSize * 10).rounded())
            let settledCount = lines.count - 1
            let firstHash = lines[0].hashValue
            streamingPrefixAccessClock &+= 1
            let tick = streamingPrefixAccessClock

            let slotIdx: Int
            if let hitIdx = streamingCodePrefixRing.firstIndex(where: {
                $0.matchesPrefix(
                    of: lines,
                    settledCount: settledCount,
                    firstLineHash: firstHash,
                    fontSizeTenths: fontTenths,
                    isDark: isDark
                )
            }) {
                slotIdx = hitIdx
            } else if streamingCodePrefixRing.count < maxStreamingCodePrefixSlots {
                streamingCodePrefixRing.append(
                    StreamingCodePrefixSlot(
                        firstLineHash: firstHash,
                        fontSizeTenths: fontTenths,
                        isDark: isDark,
                        lastAccessTick: tick
                    )
                )
                slotIdx = streamingCodePrefixRing.count - 1
            } else {
                let lruIdx = streamingCodePrefixRing.enumerated()
                    .min(by: { $0.element.lastAccessTick < $1.element.lastAccessTick })?
                    .offset ?? 0
                streamingCodePrefixRing[lruIdx] = StreamingCodePrefixSlot(
                    firstLineHash: firstHash,
                    fontSizeTenths: fontTenths,
                    isDark: isDark,
                    lastAccessTick: tick
                )
                slotIdx = lruIdx
            }

            streamingCodePrefixRing[slotIdx].lastAccessTick = tick
            let startIdx = streamingCodePrefixRing[slotIdx].settledLines.count
            if startIdx < settledCount {
                let deltaMutable = NSMutableAttributedString()
                deltaMutable.beginEditing()
                for idx in startIdx..<settledCount {
                    if idx > 0 {
                        deltaMutable.append(newlineAttr)
                    }
                    appendTokens(
                        of: lines[idx],
                        baseFont: baseFont,
                        codeFontSize: codeFontSize,
                        isDark: isDark,
                        into: deltaMutable
                    )
                    streamingCodePrefixRing[slotIdx].settledLines.append(lines[idx])
                }
                deltaMutable.endEditing()
                streamingCodePrefixRing[slotIdx].prefixAttributed.append(AttributedString(deltaMutable))
            }

            let tailMutable = NSMutableAttributedString()
            tailMutable.beginEditing()
            if settledCount > 0 {
                tailMutable.append(newlineAttr)
            }
            appendTokens(
                of: lines[settledCount],
                baseFont: baseFont,
                codeFontSize: codeFontSize,
                isDark: isDark,
                into: tailMutable
            )
            tailMutable.endEditing()
            var combined = streamingCodePrefixRing[slotIdx].prefixAttributed
            combined.append(AttributedString(tailMutable))
            return combined
        }

        let mutable = NSMutableAttributedString()
        mutable.beginEditing()
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                mutable.append(newlineAttr)
            }
            appendTokens(of: line, baseFont: baseFont, codeFontSize: codeFontSize, isDark: isDark, into: mutable)
        }
        mutable.endEditing()
        var out = AttributedString(mutable)
        OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &out)
        return out
    }

    static func buildHighlightedLineRows(
        lines: [FfiHighlightedLine],
        codeFontSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        useStreamingPrefixCache: Bool
    ) -> [AttributedString] {
        guard !lines.isEmpty else { return [] }
        let baseFont = monospacedFont(size: codeFontSize, bold: false, italic: false)

        func buildSingleRow(_ line: FfiHighlightedLine) -> AttributedString {
            let mutable = NSMutableAttributedString()
            mutable.beginEditing()
            appendTokens(of: line, baseFont: baseFont, codeFontSize: codeFontSize, isDark: isDark, into: mutable)
            if mutable.length == 0 {
                mutable.append(NSAttributedString(string: " ", attributes: [.font: baseFont]))
            }
            mutable.endEditing()
            var out = AttributedString(mutable)
            OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &out)
            return out
        }

        if useStreamingPrefixCache && highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && lines.count > 1 {
            let fontTenths = Int((codeFontSize * 10).rounded())
            let settledCount = lines.count - 1
            let firstHash = lines[0].hashValue
            streamingPrefixAccessClock &+= 1
            let tick = streamingPrefixAccessClock

            let slotIdx: Int
            if let hitIdx = streamingWrappedCodePrefixRing.firstIndex(where: {
                $0.matchesPrefix(
                    of: lines,
                    settledCount: settledCount,
                    firstLineHash: firstHash,
                    fontSizeTenths: fontTenths,
                    isDark: isDark
                )
            }) {
                slotIdx = hitIdx
            } else if streamingWrappedCodePrefixRing.count < maxStreamingCodePrefixSlots {
                streamingWrappedCodePrefixRing.append(
                    StreamingWrappedCodePrefixSlot(
                        firstLineHash: firstHash,
                        fontSizeTenths: fontTenths,
                        isDark: isDark,
                        lastAccessTick: tick
                    )
                )
                slotIdx = streamingWrappedCodePrefixRing.count - 1
            } else {
                let lruIdx = streamingWrappedCodePrefixRing.enumerated()
                    .min(by: { $0.element.lastAccessTick < $1.element.lastAccessTick })?
                    .offset ?? 0
                streamingWrappedCodePrefixRing[lruIdx] = StreamingWrappedCodePrefixSlot(
                    firstLineHash: firstHash,
                    fontSizeTenths: fontTenths,
                    isDark: isDark,
                    lastAccessTick: tick
                )
                slotIdx = lruIdx
            }

            streamingWrappedCodePrefixRing[slotIdx].lastAccessTick = tick
            let startIdx = streamingWrappedCodePrefixRing[slotIdx].settledLines.count
            if startIdx < settledCount {
                for idx in startIdx..<settledCount {
                    streamingWrappedCodePrefixRing[slotIdx].settledLines.append(lines[idx])
                    streamingWrappedCodePrefixRing[slotIdx].settledRows.append(buildSingleRow(lines[idx]))
                }
            }
            var rows = streamingWrappedCodePrefixRing[slotIdx].settledRows
            rows.append(buildSingleRow(lines[settledCount]))
            return rows
        }

        return lines.map(buildSingleRow)
    }
}

// MARK: - Shared Native Stage Copy Button (Borderless macOS HIG Icon Button)

struct OrbitMacStageCopyButton: View {
    let text: String
    var label: String = OrbitL10n.tr("Copy")
    var showTextLabel: Bool = false

    @Environment(\.orbitPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied: Bool = false
    @State private var isHovered: Bool = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            copied = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    return
                }
                if !Task.isCancelled {
                    copied = false
                }
            }
        } label: {
            let iconSize: CGFloat = showTextLabel ? 12 : OrbitStageFooterStyle.iconSize
            let iconStroke: CGFloat = showTextLabel ? 1.75 : OrbitStageFooterStyle.iconStrokeWidth
            let foreground: Color = copied
                ? palette.direct
                : (isHovered
                    ? OrbitStageFooterStyle.hoveredActionForeground(in: palette)
                    : OrbitStageFooterStyle.restingForeground(in: palette))
            HStack(spacing: 4) {
                OrbitLucideIcon(copied ? .check : .copy, size: iconSize, strokeWidth: iconStroke)
                    .foregroundStyle(foreground)
                if showTextLabel {
                    Text(copied ? OrbitL10n.tr("Copied") : label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(foreground)
                }
            }
            .padding(.horizontal, showTextLabel ? 6 : 0)
            .frame(
                minWidth: OrbitStageFooterStyle.buttonSize,
                minHeight: OrbitStageFooterStyle.buttonSize
            )
            .background(
                RoundedRectangle(cornerRadius: OrbitStageFooterStyle.buttonCornerRadius, style: .continuous)
                    .fill(isHovered ? palette.subtleFill : Color.clear)
            )
            .contentShape(
                RoundedRectangle(cornerRadius: OrbitStageFooterStyle.buttonCornerRadius, style: .continuous)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: copied)
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            if isHovered != hovering {
                isHovered = hovering
            }
        }
        .help(copied ? OrbitL10n.tr("Copied") : label)
        .onDisappear {
            resetTask?.cancel()
        }
    }
}

// MARK: - Background + Time-Sliced Pagination Pre-Warmer (Eliminates Prepend Frame Spikes)

/// Pre-warms Markdown prose `NSAttributedString`s, syntax-highlighted code blocks, and TextKit
/// layout metrics for newly fetched historical turns BEFORE they commit to `OrbitStageStore.turns`.
/// - Phase 1 (off-main `Task.detached`): builds all initial collapsed code block `NSAttributedString`s.
/// - Phase 2 (<= 4ms cooperative MainActor slices): deposits code caches, builds prose runs, and
///   populates `OrbitInlineLinkTextView.sharedMeasuredSizeCache` while yielding cleanly to 120Hz scrolling.
@MainActor
enum OrbitStagePaginationPrewarmer {
    /// Reduced per-page turn batch size (down from 24) to cap single-frame mount bursts on macOS Stage.
    static let defaultPageSize: UInt32 = 10
    private static let mainThreadSliceBudgetSeconds: CFTimeInterval = 0.004
    private static let codeCollapseLimit: Int = OrbitMacStageCodeBlockView.collapseThreshold
    private static let codeLineSpacing: CGFloat = 5.0

    private struct PrewarmedCodeJob: Sendable {
        let effectiveHash: String
        let sliceRaw: String
        let sliceLines: [FfiHighlightedLine]
        let codeSignature: Int
    }

    private struct PrewarmedCodeOutput: @unchecked Sendable {
        let job: PrewarmedCodeJob
        let attributed: NSAttributedString
    }

    static func prewarm(
        turns: [FfiStageTurn],
        palette: OrbitPalette,
        density: OrbitPlatformDensity,
        compact: Bool,
        proseWidth: CGFloat,
        subagentEntries: [FfiSessionSubagentEntry]
    ) async {
        guard !turns.isEmpty, !Task.isCancelled else { return }

        let baseFontSize: CGFloat = compact
            ? max(13, (density.scaledReadingFontSize - 2.0).rounded())
            : density.scaledReadingFontSize.rounded()
        let codeFontSize: CGFloat = compact
            ? max(12, (density.scaledCodeFontSize - 1.0).rounded())
            : density.scaledCodeFontSize.rounded()
        let bodyLineSpacing: CGFloat = compact ? 4.0 : 6.2
        let listLineSpacing: CGFloat = compact ? 3.5 : 5.0
        let isDark = palette.isDark
        let subagentLookup = subagentMatcherIfNeeded(subagentEntries)

        // Extract visible top-level assistant message blocks (matching what mounts immediately on prepend).
        var blockGroups: [[FfiRichBlock]] = []
        blockGroups.reserveCapacity(turns.count * 2)
        var codeJobs: [PrewarmedCodeJob] = []

        for turn in turns {
            let segments = OrbitMacStageLogic.resolvedSegments(for: turn)
            for seg in segments {
                if case let .assistantMessage(_, item) = seg,
                   case let .assistantMessage(_, _, _, _, blocks, _) = item,
                   !blocks.isEmpty {
                    blockGroups.append(blocks)
                    collectCodeJobs(
                        from: blocks,
                        codeFontSize: codeFontSize,
                        isDark: isDark,
                        into: &codeJobs
                    )
                }
            }
        }

        // Phase 1: Off-main detached syntax-highlighted code NSAttributedString compilation.
        if !codeJobs.isEmpty {
            let inkColor = NSColor(palette.fgPrimary).usingColorSpace(.sRGB) ?? NSColor.labelColor
            let inkR = inkColor.redComponent
            let inkG = inkColor.greenComponent
            let inkB = inkColor.blueComponent
            let inkA = inkColor.alphaComponent
            let jobsSnapshot = codeJobs
            let capturedCodeLineSpacing = Self.codeLineSpacing
            let builtOutputs: [PrewarmedCodeOutput] = await Task.detached(priority: .userInitiated) {
                var results: [PrewarmedCodeOutput] = []
                results.reserveCapacity(jobsSnapshot.count)
                for job in jobsSnapshot {
                    if Task.isCancelled { break }
                    let attr = OrbitStageMarkdownCache.buildHighlightedCodeNSAttributedStringOffMain(
                        lines: job.sliceLines,
                        rawFallback: job.sliceRaw,
                        codeFontSize: codeFontSize,
                        lineSpacing: capturedCodeLineSpacing,
                        defaultInkRed: inkR,
                        defaultInkGreen: inkG,
                        defaultInkBlue: inkB,
                        defaultInkAlpha: inkA,
                        isDark: isDark
                    )
                    results.append(PrewarmedCodeOutput(job: job, attributed: attr))
                }
                return results
            }.value

            guard !Task.isCancelled else { return }
            var sliceStart = CACurrentMediaTime()
            let codeMinHeight = ceil(codeFontSize + 2)
            for out in builtOutputs {
                guard !Task.isCancelled else { return }
                OrbitStageMarkdownCache.insertPrewarmedCodeNSAttributedString(
                    contentHash: out.job.effectiveHash,
                    rawCode: out.job.sliceRaw,
                    lines: out.job.sliceLines,
                    lineCount: out.job.sliceLines.count,
                    codeFontSize: codeFontSize,
                    lineSpacing: codeLineSpacing,
                    isDark: isDark,
                    highlightQuery: "",
                    attributed: out.attributed
                )
                OrbitInlineLinkTextView.prewarmMeasuredSize(
                    attributed: out.attributed,
                    signature: out.job.codeSignature,
                    forWidth: 1_000_000,
                    minHeight: codeMinHeight
                )
                if CACurrentMediaTime() - sliceStart >= mainThreadSliceBudgetSeconds {
                    try? await Task.sleep(nanoseconds: 1_000_000)
                    sliceStart = CACurrentMediaTime()
                }
            }
        }

        // Phase 2: Cooperative <= 4ms time-sliced prose run + TextKit layout pre-warming.
        var sliceStart = CACurrentMediaTime()
        let proseMinHeight = ceil(baseFontSize + 2)
        for blocks in blockGroups {
            guard !Task.isCancelled else { return }
            let segments = OrbitStageMarkdownSegmenter.segmentBlocks(
                blocks,
                compact: compact,
                isBubble: false,
                isStreaming: false
            )
            for seg in segments {
                guard !Task.isCancelled else { return }
                if case let .proseRun(runBlocks, _, _) = seg {
                    let nsAttr = OrbitStageProseDocumentBuilder.buildAttributedString(
                        blocks: runBlocks,
                        baseFontSize: baseFontSize,
                        codeFontSize: codeFontSize,
                        bodyLineSpacing: bodyLineSpacing,
                        listLineSpacing: listLineSpacing,
                        compact: compact,
                        isBubble: false,
                        isMutedTrace: false,
                        palette: palette,
                        highlightQuery: "",
                        subagentMatcher: subagentLookup.matcher,
                        subagentKeyTag: subagentLookup.tag
                    )
                    if nsAttr.length > 0 {
                        let sig = OrbitMacRichProseBlockView.proseSignature(
                            length: nsAttr.length,
                            blocks: runBlocks,
                            baseFontSize: baseFontSize,
                            codeFontSize: codeFontSize,
                            bodyLineSpacing: bodyLineSpacing,
                            listLineSpacing: listLineSpacing,
                            compact: compact,
                            isBubble: false,
                            isMutedTrace: false,
                            isDark: isDark,
                            highlightQuery: "",
                            subagentKeyTag: subagentLookup.tag
                        )
                        OrbitInlineLinkTextView.prewarmMeasuredSize(
                            attributed: nsAttr,
                            signature: sig,
                            forWidth: proseWidth,
                            minHeight: proseMinHeight
                        )
                    }
                    if CACurrentMediaTime() - sliceStart >= mainThreadSliceBudgetSeconds {
                        try? await Task.sleep(nanoseconds: 1_000_000)
                        sliceStart = CACurrentMediaTime()
                    }
                }
            }
        }
    }

    private static func subagentMatcherIfNeeded(
        _ entries: [FfiSessionSubagentEntry]
    ) -> (matcher: OrbitSubagentNameMatcher?, tag: Int) {
        guard !entries.isEmpty else { return (nil, 0) }
        return OrbitStageMarkdownCache.subagentMatcher(for: entries)
    }

    private static func prefixLines(of text: String, maxLines: Int) -> String {
        guard maxLines > 0, !text.isEmpty else { return "" }
        var newlinesFound = 0
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "\n" {
                newlinesFound += 1
                if newlinesFound == maxLines {
                    return String(text[..<idx])
                }
            }
            idx = text.index(after: idx)
        }
        return text
    }

    private static func collectCodeJobs(
        from blocks: [FfiRichBlock],
        codeFontSize: CGFloat,
        isDark: Bool,
        into jobs: inout [PrewarmedCodeJob]
    ) {
        for block in blocks {
            guard case let .codeBlock(language, rawCode, lines, diagramKind, contentHash) = block else { continue }
            let effectiveLanguage = (diagramKind?.isEmpty == false ? diagramKind : nil) ?? language
            if OrbitMacDiagramLanguage.detect(language: effectiveLanguage, source: rawCode) != nil {
                continue
            }
            let totalLines: Int = {
                if !lines.isEmpty { return lines.count }
                guard !rawCode.isEmpty else { return 0 }
                let trimmed = rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode
                return trimmed.split(separator: "\n", omittingEmptySubsequences: false).count
            }()
            let isTruncated = totalLines > codeCollapseLimit
            let sliceLines = isTruncated ? Array(lines.prefix(codeCollapseLimit)) : lines
            let sliceRaw = isTruncated ? prefixLines(of: rawCode, maxLines: codeCollapseLimit) : rawCode
            let effectiveHash = isTruncated ? "" : contentHash

            if OrbitStageMarkdownCache.hasCachedCodeNSAttributedString(
                contentHash: effectiveHash,
                rawCode: sliceRaw,
                lines: sliceLines,
                lineCount: sliceLines.count,
                codeFontSize: codeFontSize,
                lineSpacing: codeLineSpacing,
                isDark: isDark,
                highlightQuery: ""
            ) {
                continue
            }

            var h = Hasher()
            h.combine(effectiveHash.isEmpty ? sliceRaw : effectiveHash)
            h.combine(sliceRaw.utf8.count)
            h.combine(sliceLines.count)
            h.combine(codeFontSize)
            h.combine(isDark)
            h.combine("")
            jobs.append(
                PrewarmedCodeJob(
                    effectiveHash: effectiveHash,
                    sliceRaw: sliceRaw,
                    sliceLines: sliceLines,
                    codeSignature: h.finalize()
                )
            )
        }
    }
}
