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
            hasher.combine(span.mathUnicode)
        }
        let h = hasher.finalize()
        let keyStr = "ns|\(h)|\(spans.count)|\(Int((baseSize * 10).rounded()))|\(weightTag)|\(Int((codeSize * 10).rounded()))|\(Int((lineSpacing * 10).rounded()))|\(alignmentTag)|\(inkTag)|\(isDark ? 1 : 0)|\(highlightQuery)|\(subagentKeyTag)"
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
            isHovered = hovering
        }
        .help(copied ? OrbitL10n.tr("Copied") : label)
        .onDisappear {
            resetTask?.cancel()
        }
    }
}
