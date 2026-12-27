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
    /// Deterministic 128-bit double-stream fingerprint so `NSCache` entries never retain heavy
    /// `[FfiInlineSpan]`, `[FfiRichBlock]`, or `[FfiHighlightedLine]` Swift arrays past eviction.
    private struct Fingerprint128: Equatable {
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        var count: Int = 0
        var byteLen: Int = 0

        mutating func mixByte(_ b: UInt8) {
            h1 ^= UInt64(b)
            h1 = h1 &* 0x100000001b3
            h2 = ((h2 &<< 5) &+ h2) ^ UInt64(b)
            h2 = h2 &* 0x9e3779b97f4a7c15
        }

        mutating func mixUInt64(_ v: UInt64) {
            var x = v
            for _ in 0..<8 {
                mixByte(UInt8(truncatingIfNeeded: x))
                x >>= 8
            }
        }

        mutating func mixString(_ s: String) {
            let utf8 = s.utf8
            byteLen &+= utf8.count
            mixUInt64(UInt64(utf8.count))
            for b in utf8 {
                mixByte(b)
            }
            mixByte(0x1f)
        }

        mutating func mixOptString(_ s: String?) {
            if let s {
                mixByte(1)
                mixString(s)
            } else {
                mixByte(0)
            }
        }

        mutating func mixSpan(_ span: FfiInlineSpan) {
            count &+= 1
            mixString(span.text)
            let flags: UInt8 = (span.bold ? 1 : 0)
                | (span.italic ? 2 : 0)
                | (span.strikethrough ? 4 : 0)
                | (span.inlineCode ? 8 : 0)
                | (span.mathComplex ? 16 : 0)
            mixByte(flags)
            mixOptString(span.linkUrl)
            mixOptString(span.mathMl)
            mixOptString(span.mathUnicode)
        }

        mutating func mixBlock(_ block: FfiRichBlock) {
            count &+= 1
            switch block {
            case let .heading(level, spans):
                mixByte(1)
                mixByte(level)
                for s in spans { mixSpan(s) }
            case let .paragraph(spans):
                mixByte(2)
                for s in spans { mixSpan(s) }
            case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
                mixByte(3)
                mixString(language)
                mixString(contentHash)
                if contentHash.isEmpty {
                    mixString(rawCode)
                    mixUInt64(UInt64(lines.count))
                } else {
                    mixUInt64(UInt64(rawCode.utf8.count))
                    mixUInt64(UInt64(lines.count))
                }
                mixOptString(diagramKind)
            case let .listItem(ordered, index, checked, depth, spans):
                mixByte(4)
                mixByte((ordered ? 1 : 0) | (checked == true ? 2 : (checked == false ? 4 : 0)))
                mixByte(depth)
                mixUInt64(UInt64(index))
                for s in spans { mixSpan(s) }
            case let .blockQuote(spans):
                mixByte(5)
                for s in spans { mixSpan(s) }
            case let .table(alignments, headers, rows):
                mixByte(6)
                mixUInt64(UInt64(alignments.count))
                for h in headers {
                    mixByte(0x1e)
                    for s in h.spans { mixSpan(s) }
                }
                for r in rows {
                    mixByte(0x1d)
                    for c in r.cells {
                        mixByte(0x1c)
                        for s in c.spans { mixSpan(s) }
                    }
                }
            case let .mathBlock(tex, mathMl, unicodeFallback, contentHash):
                mixByte(7)
                mixString(contentHash)
                mixString(tex)
                mixUInt64(UInt64(mathMl.utf8.count))
                mixOptString(unicodeFallback)
            case let .media(url, alt, mediaKind, contentHash):
                mixByte(8)
                mixString(url)
                mixString(alt)
                mixString(mediaKind)
                mixString(contentHash)
            case .horizontalRule:
                mixByte(9)
            }
        }

        static func of(spans: [FfiInlineSpan]) -> Self {
            var fp = Self()
            for s in spans { fp.mixSpan(s) }
            return fp
        }

        static func of(blocks: [FfiRichBlock]) -> Self {
            var fp = Self()
            for b in blocks { fp.mixBlock(b) }
            return fp
        }

        static func of(text: String, secondary: String = "") -> Self {
            var fp = Self()
            fp.mixString(text)
            if !secondary.isEmpty { fp.mixString(secondary) }
            return fp
        }

        static func ofCode(rawCode: String, lines: [FfiHighlightedLine]) -> Self {
            var fp = Self()
            fp.mixString(rawCode)
            fp.mixUInt64(UInt64(lines.count))
            for line in lines {
                fp.mixUInt64(UInt64(line.lineNumber))
                fp.mixUInt64(UInt64(line.tokens.count))
                for tok in line.tokens {
                    fp.mixString(tok.text)
                    if tok.fgRgb != 0 || tok.lightFgRgb != 0 {
                        fp.mixUInt64((UInt64(tok.fgRgb) << 32) | UInt64(tok.lightFgRgb))
                    } else {
                        fp.mixString(tok.fgHex)
                        fp.mixOptString(tok.lightFgHex)
                    }
                    fp.mixByte((tok.bold ? 1 : 0) | (tok.italic ? 2 : 0))
                }
            }
            return fp
        }
    }

    private final class SpansCacheEntry: NSObject {
        let fingerprint: Fingerprint128
        let attributed: AttributedString
        init(fingerprint: Fingerprint128, attributed: AttributedString) {
            self.fingerprint = fingerprint
            self.attributed = attributed
        }
    }

    private final class PlainCacheEntry: NSObject {
        let fingerprint: Fingerprint128
        let attributed: AttributedString
        init(fingerprint: Fingerprint128, attributed: AttributedString) {
            self.fingerprint = fingerprint
            self.attributed = attributed
        }
    }

    private final class PlainNSAttributedCacheEntry: NSObject {
        let fingerprint: Fingerprint128
        let attributed: NSAttributedString
        init(fingerprint: Fingerprint128, attributed: NSAttributedString) {
            self.fingerprint = fingerprint
            self.attributed = attributed
        }
    }

    private final class CodeCacheEntry: NSObject {
        let fingerprint: Fingerprint128?
        let rawCodeLength: Int
        let lineCount: Int
        let attributed: AttributedString
        init(
            fingerprint: Fingerprint128?,
            rawCodeLength: Int,
            lineCount: Int,
            attributed: AttributedString
        ) {
            self.fingerprint = fingerprint
            self.rawCodeLength = rawCodeLength
            self.lineCount = lineCount
            self.attributed = attributed
        }
    }

    private final class WrappedCodeCacheEntry: NSObject {
        let fingerprint: Fingerprint128?
        let rawCodeLength: Int
        let lineCount: Int
        let rows: [AttributedString]
        init(fingerprint: Fingerprint128?, rawCodeLength: Int, lineCount: Int, rows: [AttributedString]) {
            self.fingerprint = fingerprint
            self.rawCodeLength = rawCodeLength
            self.lineCount = lineCount
            self.rows = rows
        }
    }

    private final class InteractiveSpansCacheEntry: NSObject {
        let fingerprint: Fingerprint128
        let attributed: NSAttributedString
        init(fingerprint: Fingerprint128, attributed: NSAttributedString) {
            self.fingerprint = fingerprint
            self.attributed = attributed
        }
    }

    private final class ProseRunCacheEntry: NSObject {
        let fingerprint: Fingerprint128
        let attributed: NSAttributedString
        init(fingerprint: Fingerprint128, attributed: NSAttributedString) {
            self.fingerprint = fingerprint
            self.attributed = attributed
        }
    }

    private final class SegmentsCacheEntry: NSObject {
        let segments: [OrbitStageMarkdownSegment]
        init(segments: [OrbitStageMarkdownSegment]) {
            self.segments = segments
        }
    }

    private final class CodeNSAttributedCacheEntry: NSObject {
        let fingerprint: Fingerprint128?
        let rawCodeLength: Int
        let lineCount: Int
        let attributed: NSAttributedString
        init(
            fingerprint: Fingerprint128?,
            rawCodeLength: Int,
            lineCount: Int,
            attributed: NSAttributedString
        ) {
            self.fingerprint = fingerprint
            self.rawCodeLength = rawCodeLength
            self.lineCount = lineCount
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
        c.countLimit = 400
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()

    private static let interactiveSpansCache: NSCache<NSString, InteractiveSpansCacheEntry> = {
        let c = NSCache<NSString, InteractiveSpansCacheEntry>()
        c.countLimit = 400
        c.totalCostLimit = 3 * 1024 * 1024
        return c
    }()

    private static let proseRunCache: NSCache<NSString, ProseRunCacheEntry> = {
        let c = NSCache<NSString, ProseRunCacheEntry>()
        c.countLimit = 300
        c.totalCostLimit = 5 * 1024 * 1024
        return c
    }()

    private static let segmentsCache: NSCache<NSString, SegmentsCacheEntry> = {
        let c = NSCache<NSString, SegmentsCacheEntry>()
        c.countLimit = 128
        return c
    }()

    private static let plainCache: NSCache<NSString, PlainCacheEntry> = {
        let c = NSCache<NSString, PlainCacheEntry>()
        c.countLimit = 256
        c.totalCostLimit = 1 * 1024 * 1024
        return c
    }()

    private static let plainNSAttributedCache: NSCache<NSString, PlainNSAttributedCacheEntry> = {
        let c = NSCache<NSString, PlainNSAttributedCacheEntry>()
        c.countLimit = 256
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()

    private static let codeCache: NSCache<NSString, CodeCacheEntry> = {
        let c = NSCache<NSString, CodeCacheEntry>()
        c.countLimit = 128
        c.totalCostLimit = 3 * 1024 * 1024
        return c
    }()

    private static let codeNSAttributedCache: NSCache<NSString, CodeNSAttributedCacheEntry> = {
        let c = NSCache<NSString, CodeNSAttributedCacheEntry>()
        c.countLimit = 160
        c.totalCostLimit = 4 * 1024 * 1024
        return c
    }()

    private static let wrappedCodeCache: NSCache<NSString, WrappedCodeCacheEntry> = {
        let c = NSCache<NSString, WrappedCodeCacheEntry>()
        c.countLimit = 64
        c.totalCostLimit = 2 * 1024 * 1024
        return c
    }()

    private static let gutterCache: NSCache<NSNumber, NSString> = {
        let c = NSCache<NSNumber, NSString>()
        c.countLimit = 128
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

    private struct StreamingNSCodePrefixSlot {
        var firstLineHash: Int = 0
        var fontSizeTenths: Int = 0
        var lineSpacingTenths: Int = 0
        var isDark: Bool = false
        var lastAccessTick: UInt64 = 0
        var settledLines: [FfiHighlightedLine] = []
        var prefixAttributed: NSMutableAttributedString = NSMutableAttributedString()

        func matchesPrefix(
            of lines: [FfiHighlightedLine],
            settledCount: Int,
            firstLineHash: Int,
            fontSizeTenths: Int,
            lineSpacingTenths: Int,
            isDark: Bool
        ) -> Bool {
            guard self.firstLineHash == firstLineHash,
                  self.fontSizeTenths == fontSizeTenths,
                  self.lineSpacingTenths == lineSpacingTenths,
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

    private static var streamingNSCodePrefixRing: [StreamingNSCodePrefixSlot] = []

    // Multi-scope 8-entry LRU cache so Main Stage and Subagent/Peer panes never thrash each other.
    private static var subagentMatchersByKey: [Int: OrbitSubagentNameMatcher] = [:]
    private static var subagentMatcherOrder: [Int] = []

    static func purgeMemoryPressure() {
        spansCache.removeAllObjects()
        interactiveSpansCache.removeAllObjects()
        proseRunCache.removeAllObjects()
        segmentsCache.removeAllObjects()
        plainCache.removeAllObjects()
        plainNSAttributedCache.removeAllObjects()
        codeCache.removeAllObjects()
        codeNSAttributedCache.removeAllObjects()
        wrappedCodeCache.removeAllObjects()
        gutterCache.removeAllObjects()
        tailSpansSlot = nil
        tailInteractiveSpansSlot = nil
        streamingNSCodePrefixRing.removeAll()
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
        let fp = Fingerprint128.of(text: text, secondary: highlightQuery)
        let key = "pns_\(Int((fontSize * 2).rounded()))_\(Int((lineSpacing * 10).rounded()))_\(r)_\(g)_\(b)_\(a)_\(fp.h1)_\(fp.h2)" as NSString
        if let hit = plainNSAttributedCache.object(forKey: key),
           hit.fingerprint == fp {
            return hit.attributed
        }
        let built = builder()
        plainNSAttributedCache.setObject(
            PlainNSAttributedCacheEntry(fingerprint: fp, attributed: built),
            forKey: key,
            cost: max(256, text.utf8.count * 6)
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
        return OrbitPlatformDensity.resolveNSFont(
            family: nil,
            size: size,
            weight: bold ? .semibold : .regular,
            italic: italic,
            monospaced: true
        )
    }

    static func monospacedDigitSystemFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: (size * 2.0).rounded() / 2.0, weight: weight)
    }

    static func hasCachedProseRun(
        blocks: [FfiRichBlock],
        baseSize: CGFloat,
        codeSize: CGFloat,
        bodyLineSpacing: CGFloat,
        inkTag: Int,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int
    ) -> Bool {
        let fp = Fingerprint128.of(blocks: blocks)
        let keyStr = "prose|\(fp.h1)|\(fp.h2)|\(blocks.count)|\(Int((baseSize * 2).rounded()))|\(Int((codeSize * 2).rounded()))|\(Int((bodyLineSpacing * 10).rounded()))|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)"
        guard let hit = proseRunCache.object(forKey: keyStr as NSString) else { return false }
        return hit.fingerprint == fp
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
        let fp: Fingerprint128? = hasHash ? nil : Fingerprint128.ofCode(rawCode: rawCode, lines: lines)
        let unhashedTag = fp.map { ":\($0.h1):\($0.h2)" } ?? ""
        let keyStr = "ns:\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 2).rounded())):\(Int((lineSpacing * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        let key = keyStr as NSString
        if codeNSAttributedCache.object(forKey: key) != nil {
            return
        }
        let entry = CodeNSAttributedCacheEntry(
            fingerprint: fp,
            rawCodeLength: rawLen,
            lineCount: lineCount,
            attributed: attributed
        )
        codeNSAttributedCache.setObject(entry, forKey: key, cost: max(256, rawLen * 8))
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
        let fp: Fingerprint128? = hasHash ? nil : Fingerprint128.ofCode(rawCode: rawCode, lines: lines)
        let unhashedTag = fp.map { ":\($0.h1):\($0.h2)" } ?? ""
        let keyStr = "ns:\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 2).rounded())):\(Int((lineSpacing * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        guard let hit = codeNSAttributedCache.object(forKey: keyStr as NSString) else { return false }
        return hit.rawCodeLength == rawLen
            && hit.lineCount == lineCount
            && (hasHash || hit.fingerprint == fp)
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
        let baseFont = OrbitPlatformDensity.resolveNSFont(
            family: nil,
            size: codeFontSize,
            weight: .regular,
            italic: false,
            monospaced: true
        )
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
                let f = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .semibold, italic: false, monospaced: true)
                boldFontCache = f
                return f
            case (false, true):
                if let cached = italicFontCache { return cached }
                let f = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .regular, italic: true, monospaced: true)
                italicFontCache = f
                return f
            case (true, true):
                if let cached = boldItalicFontCache { return cached }
                let f = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeFontSize, weight: .semibold, italic: true, monospaced: true)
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
                    let packed = isDark ? token.fgRgb : (token.lightFgRgb != 0 ? token.lightFgRgb : token.fgRgb)
                    let fgColor: NSColor
                    if packed != 0, let fast = OrbitSyntaxHighlightRenderer.packedRgbNSColor(packed) {
                        fgColor = fast
                    } else {
                        let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                        fgColor = parseHex(hex)
                    }
                    var tokenAttrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: fgColor,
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

    static func cachedSegments(
        cacheKey: String,
        builder: () -> [OrbitStageMarkdownSegment]
    ) -> [OrbitStageMarkdownSegment] {
        ensurePurgeHookRegistered()
        let key = cacheKey as NSString
        if let hit = segmentsCache.object(forKey: key) {
            return hit.segments
        }
        let built = builder()
        segmentsCache.setObject(SegmentsCacheEntry(segments: built), forKey: key)
        return built
    }

    static func cachedProseRun(
        blocks: [FfiRichBlock],
        precomputedBlocksHash: Int? = nil,
        baseSize: CGFloat,
        codeSize: CGFloat,
        bodyLineSpacing: CGFloat,
        inkTag: Int,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int,
        skipCacheWrite: Bool = false,
        builder: () -> NSAttributedString
    ) -> NSAttributedString {
        ensurePurgeHookRegistered()
        _ = precomputedBlocksHash
        let fp = Fingerprint128.of(blocks: blocks)
        let keyStr = "prose|\(fp.h1)|\(fp.h2)|\(blocks.count)|\(Int((baseSize * 2).rounded()))|\(Int((codeSize * 2).rounded()))|\(Int((bodyLineSpacing * 10).rounded()))|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)"
        if skipCacheWrite,
           let slot = tailProseRunSlot,
           slot.key == keyStr,
           slot.entry.fingerprint == fp {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = proseRunCache.object(forKey: key), hit.fingerprint == fp {
            return hit.attributed
        }
        let built = builder()
        let entry = ProseRunCacheEntry(fingerprint: fp, attributed: built)
        if skipCacheWrite {
            tailProseRunSlot = (keyStr, entry)
        } else {
            proseRunCache.setObject(entry, forKey: key, cost: max(512, built.length * 6))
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
        let fp: Fingerprint128? = hasHash ? nil : Fingerprint128.ofCode(rawCode: rawCode, lines: lines)
        let unhashedTag = fp.map { ":\($0.h1):\($0.h2)" } ?? ""
        let keyStr = "ns:\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 2).rounded())):\(Int((lineSpacing * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailCodeNSAttributedSlot,
           slot.key == keyStr,
           slot.entry.rawCodeLength == rawLen,
           slot.entry.lineCount == lineCount,
           (hasHash || slot.entry.fingerprint == fp) {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = codeNSAttributedCache.object(forKey: key),
           hit.rawCodeLength == rawLen,
           hit.lineCount == lineCount,
           (hasHash || hit.fingerprint == fp) {
            return hit.attributed
        }
        let built = build()
        let entry = CodeNSAttributedCacheEntry(
            fingerprint: fp,
            rawCodeLength: rawLen,
            lineCount: lineCount,
            attributed: built
        )
        if skipCacheWrite {
            tailCodeNSAttributedSlot = (keyStr, entry)
        } else {
            codeNSAttributedCache.setObject(entry, forKey: key, cost: max(256, rawLen * 8))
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
        highlightQuery: String,
        useStreamingPrefixCache: Bool = false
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
        let newlineAttr = NSAttributedString(string: "\n", attributes: newlineAttrs)

        func appendNSLineTokens(_ line: FfiHighlightedLine, into target: NSMutableAttributedString) {
            guard !line.tokens.isEmpty else { return }
            for token in line.tokens {
                let font = (token.bold || token.italic)
                    ? monospacedFont(size: codeFontSize, bold: token.bold, italic: token.italic)
                    : baseFont
                var tokenAttrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: NSColor.orbitTokenColor(token, isDark: isDark, fallback: defaultInkColor),
                    .paragraphStyle: para,
                ]
                if metrics.baselineOffset > 0.01 {
                    tokenAttrs[.baselineOffset] = metrics.baselineOffset
                }
                target.append(NSAttributedString(string: token.text, attributes: tokenAttrs))
            }
        }

        let needle = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if useStreamingPrefixCache && needle.isEmpty && lines.count > 1 {
            let fontTenths = Int((codeFontSize * 10).rounded())
            let spacingTenths = Int((lineSpacing * 10).rounded())
            let settledCount = lines.count - 1
            let firstHash = lines[0].hashValue
            streamingPrefixAccessClock &+= 1
            let tick = streamingPrefixAccessClock

            let slotIdx: Int
            if let hitIdx = streamingNSCodePrefixRing.firstIndex(where: {
                $0.matchesPrefix(
                    of: lines,
                    settledCount: settledCount,
                    firstLineHash: firstHash,
                    fontSizeTenths: fontTenths,
                    lineSpacingTenths: spacingTenths,
                    isDark: isDark
                )
            }) {
                slotIdx = hitIdx
            } else if streamingNSCodePrefixRing.count < maxStreamingCodePrefixSlots {
                streamingNSCodePrefixRing.append(
                    StreamingNSCodePrefixSlot(
                        firstLineHash: firstHash,
                        fontSizeTenths: fontTenths,
                        lineSpacingTenths: spacingTenths,
                        isDark: isDark,
                        lastAccessTick: tick
                    )
                )
                slotIdx = streamingNSCodePrefixRing.count - 1
            } else {
                let lruIdx = streamingNSCodePrefixRing.enumerated()
                    .min(by: { $0.element.lastAccessTick < $1.element.lastAccessTick })?
                    .offset ?? 0
                streamingNSCodePrefixRing[lruIdx] = StreamingNSCodePrefixSlot(
                    firstLineHash: firstHash,
                    fontSizeTenths: fontTenths,
                    lineSpacingTenths: spacingTenths,
                    isDark: isDark,
                    lastAccessTick: tick
                )
                slotIdx = lruIdx
            }

            streamingNSCodePrefixRing[slotIdx].lastAccessTick = tick
            let startIdx = streamingNSCodePrefixRing[slotIdx].settledLines.count
            if startIdx < settledCount {
                let prefixMut = streamingNSCodePrefixRing[slotIdx].prefixAttributed
                prefixMut.beginEditing()
                for idx in startIdx..<settledCount {
                    if idx > 0 {
                        prefixMut.append(newlineAttr)
                    }
                    appendNSLineTokens(lines[idx], into: prefixMut)
                    streamingNSCodePrefixRing[slotIdx].settledLines.append(lines[idx])
                }
                prefixMut.endEditing()
            }

            let combined = NSMutableAttributedString(
                attributedString: streamingNSCodePrefixRing[slotIdx].prefixAttributed
            )
            combined.beginEditing()
            if settledCount > 0 {
                combined.append(newlineAttr)
            }
            appendNSLineTokens(lines[settledCount], into: combined)
            combined.endEditing()
            return combined
        }

        let mutable = NSMutableAttributedString()
        mutable.beginEditing()
        if lines.isEmpty {
            var fallbackAttrs = newlineAttrs
            fallbackAttrs[.foregroundColor] = defaultInkColor
            mutable.append(NSAttributedString(string: rawFallback, attributes: fallbackAttrs))
        } else {
            for (idx, line) in lines.enumerated() {
                if idx > 0 {
                    mutable.append(newlineAttr)
                }
                appendNSLineTokens(line, into: mutable)
            }
        }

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
        let fp = Fingerprint128.of(spans: spans)
        let keyStr = "\(fp.h1):\(fp.h2):\(spans.count):\(Int((baseSize * 2).rounded())):\(weightTag):\(Int((codeSize * 2).rounded())):\(isDark ? 1 : 0):\(subagentKeyTag):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailSpansSlot,
           slot.key == keyStr,
           slot.entry.fingerprint == fp {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = spansCache.object(forKey: key), hit.fingerprint == fp {
            return hit.attributed
        }
        let built = build()
        let entry = SpansCacheEntry(fingerprint: fp, attributed: built)
        if skipCacheWrite {
            tailSpansSlot = (keyStr, entry)
        } else {
            let cost = max(128, built.characters.count * 6)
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
        let fp = Fingerprint128.of(spans: spans)
        let keyStr = "ns|\(fp.h1)|\(fp.h2)|\(spans.count)|\(Int((baseSize * 2).rounded()))|\(weightTag)|\(Int((codeSize * 2).rounded()))|\(Int((lineSpacing * 10).rounded()))|\(alignmentTag)|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)|m\(mathSnapshotVersion)"
        if skipCacheWrite,
           let slot = tailInteractiveSpansSlot,
           slot.key == keyStr,
           slot.entry.fingerprint == fp {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = interactiveSpansCache.object(forKey: key), hit.fingerprint == fp {
            return hit.attributed
        }
        let built = builder()
        let entry = InteractiveSpansCacheEntry(fingerprint: fp, attributed: built)
        if skipCacheWrite {
            tailInteractiveSpansSlot = (keyStr, entry)
        } else {
            interactiveSpansCache.setObject(entry, forKey: key, cost: max(256, built.length * 6))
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
        let fp = Fingerprint128.of(text: text, secondary: highlightQuery)
        let keyStr = "\(fp.h1):\(fp.h2):\(text.utf8.count):\(Int((fontSize * 2).rounded())):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailPlainSlot,
           slot.key == keyStr,
           slot.entry.fingerprint == fp {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = plainCache.object(forKey: key), hit.fingerprint == fp {
            return hit.attributed
        }
        let built = build()
        let entry = PlainCacheEntry(fingerprint: fp, attributed: built)
        if skipCacheWrite {
            tailPlainSlot = (keyStr, entry)
        } else {
            let cost = max(128, text.utf8.count * 4)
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
        let fp: Fingerprint128? = hasHash ? nil : Fingerprint128.ofCode(rawCode: rawCode, lines: lines)
        let unhashedTag = fp.map { ":\($0.h1):\($0.h2)" } ?? ""
        let keyStr = "\(contentHash)\(unhashedTag):\(rawLen):\(lineCount):\(Int((codeFontSize * 2).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailCodeSlot,
           slot.key == keyStr,
           slot.entry.rawCodeLength == rawLen,
           slot.entry.lineCount == lineCount,
           (hasHash || slot.entry.fingerprint == fp) {
            return slot.entry.attributed
        }
        let key = keyStr as NSString
        if let hit = codeCache.object(forKey: key),
           hit.rawCodeLength == rawLen,
           hit.lineCount == lineCount,
           (hasHash || hit.fingerprint == fp) {
            return hit.attributed
        }
        let built = build()
        let entry = CodeCacheEntry(
            fingerprint: fp,
            rawCodeLength: rawLen,
            lineCount: lineCount,
            attributed: built
        )
        if skipCacheWrite {
            tailCodeSlot = (keyStr, entry)
        } else {
            let cost = max(256, rawLen * 8)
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
        let fp: Fingerprint128? = hasHash ? nil : Fingerprint128.ofCode(rawCode: rawCode, lines: lines)
        let unhashedTag = fp.map { ":\($0.h1):\($0.h2)" } ?? ""
        let keyStr = "w:\(contentHash)\(unhashedTag):\(rawLen):\(limit):\(Int((codeFontSize * 2).rounded())):\(isDark ? 1 : 0):\(highlightQuery)"
        if skipCacheWrite,
           let slot = tailWrappedCodeSlot,
           slot.key == keyStr,
           slot.entry.rawCodeLength == rawLen,
           slot.entry.lineCount == limit,
           (hasHash || slot.entry.fingerprint == fp) {
            return slot.entry.rows
        }
        let key = keyStr as NSString
        if let hit = wrappedCodeCache.object(forKey: key),
           hit.rawCodeLength == rawLen,
           hit.lineCount == limit,
           (hasHash || hit.fingerprint == fp) {
            return hit.rows
        }
        let built = build()
        let entry = WrappedCodeCacheEntry(
            fingerprint: fp,
            rawCodeLength: rawLen,
            lineCount: limit,
            rows: built
        )
        if skipCacheWrite {
            tailWrappedCodeSlot = (keyStr, entry)
        } else {
            let cost = max(256, rawLen * 8)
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

    private struct PrewarmedBlockGroup {
        let blocks: [FfiRichBlock]
        let isBubble: Bool
        let contentVersion: UInt64?
    }

    static func prewarm(
        turns: [FfiStageTurn],
        palette: OrbitPalette,
        density: OrbitPlatformDensity,
        compact: Bool,
        proseWidth: CGFloat,
        subagentEntries: [FfiSessionSubagentEntry],
        yieldDuringActiveScroll: Bool = false
    ) async {
        guard !turns.isEmpty, !Task.isCancelled else { return }

        let baseFontSize: CGFloat = compact
            ? max(13, (density.scaledReadingFontSize - 2.0).rounded())
            : density.scaledReadingFontSize.rounded()
        let codeFontSize: CGFloat = compact
            ? max(12, (density.scaledCodeFontSize - 1.0).rounded())
            : density.scaledCodeFontSize.rounded()
        let bodyLineSpacing = OrbitMacStageMarkdownView.bodyLineSpacing(compact: compact)
        let isDark = palette.isDark
        let subagentLookup = subagentMatcherIfNeeded(subagentEntries)

        // Extract strictly the top-level segments that mount immediately (skipping intermediate
        // segments collapsed inside `OrbitMacTurnWorkedDisclosure`) plus user prompt bubbles so
        // prewarming is 3-5x faster and hits 100% of render-time cache keys.
        var blockGroups: [PrewarmedBlockGroup] = []
        blockGroups.reserveCapacity(turns.count * 2)
        var codeJobs: [PrewarmedCodeJob] = []

        for turn in turns {
            if let promptItem = turn.userPrompt,
               case let .userPrompt(seq, messageId, _, _, _, _, _, blocks, _) = promptItem,
               !blocks.isEmpty {
                let pres = OrbitMacStageLogic.extractPromptPresentation(from: promptItem)
                if !pres.cleanText.isEmpty && !pres.cleanText.hasPrefix("<") {
                    let cleanId = messageId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let promptScope = cleanId.isEmpty ? "prompt-bubble::\(seq)" : "prompt-bubble::\(cleanId)"
                    let version = OrbitMacStageMarkdownView.stableContentVersion(
                        scopeKey: promptScope,
                        seq: seq,
                        text: pres.cleanText,
                        blockCount: blocks.count
                    )
                    blockGroups.append(
                        PrewarmedBlockGroup(blocks: blocks, isBubble: true, contentVersion: version)
                    )
                    collectCodeJobs(
                        from: blocks,
                        codeFontSize: codeFontSize,
                        isDark: isDark,
                        into: &codeJobs
                    )
                }
            }
            let segments = OrbitMacStageLogic.visibleStageSegments(for: turn)
            let workFold = OrbitMacStageLogic.resolveCompletedTurnWorkFold(
                turn: turn,
                segments: segments,
                isTurnActive: false
            )
            let mountedSegments: [FfiTurnLiveSegment] = {
                if workFold.shouldWrap, let trailing = workFold.trailingSegment {
                    return [trailing]
                }
                return segments
            }()
            for seg in mountedSegments {
                if case let .assistantMessage(_, item) = seg,
                   case let .assistantMessage(seq, _, text, _, blocks, _) = item,
                   !blocks.isEmpty {
                    let version = OrbitMacStageTurnCardView.settledMarkdownContentVersion(
                        turnKey: turn.key,
                        seq: seq,
                        text: text,
                        blockCount: blocks.count
                    )
                    blockGroups.append(
                        PrewarmedBlockGroup(blocks: blocks, isBubble: false, contentVersion: version)
                    )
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
                    let sleepNs: UInt64 = (yieldDuringActiveScroll && OrbitMacScrollPhysicsController.shared.isActivelyScrolling)
                        ? 16_000_000
                        : 1_000_000
                    try? await Task.sleep(nanoseconds: sleepNs)
                    sliceStart = CACurrentMediaTime()
                }
            }
        }

        // Phase 2: Cooperative <= 4ms time-sliced segmentation + prose run + TextKit layout pre-warming.
        var sliceStart = CACurrentMediaTime()
        let proseMinHeight = ceil(baseFontSize + 2)
        let bubbleProseWidth = max(180, floor(proseWidth * 0.78))
        let limits = OrbitMacStageMarkdownView.proseRunLimits(virtualized: false)
        for group in blockGroups {
            guard !Task.isCancelled else { return }
            if yieldDuringActiveScroll && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                try? await Task.sleep(nanoseconds: 16_000_000)
                sliceStart = CACurrentMediaTime()
                guard !Task.isCancelled else { return }
            }
            let blocks = group.blocks
            let isBubble = group.isBubble
            let segments: [OrbitStageMarkdownSegment] = {
                if let version = group.contentVersion {
                    let key = "seg|\(version)|\(blocks.count)|\(compact ? 1 : 0)|\(isBubble ? 1 : 0)|0|0"
                    return OrbitStageMarkdownCache.cachedSegments(cacheKey: key) {
                        OrbitStageMarkdownSegmenter.segmentBlocks(
                            blocks,
                            compact: compact,
                            isBubble: isBubble,
                            isStreaming: false,
                            maxBlocksPerProseRun: limits.maxBlocks,
                            maxCharsPerProseRun: limits.maxChars
                        )
                    }
                }
                return OrbitStageMarkdownSegmenter.segmentBlocks(
                    blocks,
                    compact: compact,
                    isBubble: isBubble,
                    isStreaming: false,
                    maxBlocksPerProseRun: limits.maxBlocks,
                    maxCharsPerProseRun: limits.maxChars
                )
            }()
            let targetWidth = isBubble ? bubbleProseWidth : proseWidth
            for seg in segments {
                guard !Task.isCancelled else { return }
                if case let .proseRun(runBlocks, _, _) = seg {
                    let nsAttr = OrbitStageProseDocumentBuilder.buildAttributedString(
                        blocks: runBlocks,
                        baseFontSize: baseFontSize,
                        codeFontSize: codeFontSize,
                        bodyLineSpacing: bodyLineSpacing,
                        compact: compact,
                        isBubble: isBubble,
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
                            compact: compact,
                            isBubble: isBubble,
                            isMutedTrace: false,
                            isDark: isDark,
                            highlightQuery: "",
                            subagentKeyTag: subagentLookup.tag
                        )
                        OrbitInlineLinkTextView.prewarmMeasuredSize(
                            attributed: nsAttr,
                            signature: sig,
                            forWidth: targetWidth,
                            minHeight: proseMinHeight
                        )
                    }
                    if CACurrentMediaTime() - sliceStart >= mainThreadSliceBudgetSeconds {
                        let sleepNs: UInt64 = (yieldDuringActiveScroll && OrbitMacScrollPhysicsController.shared.isActivelyScrolling)
                            ? 16_000_000
                            : 1_000_000
                        try? await Task.sleep(nanoseconds: sleepNs)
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
