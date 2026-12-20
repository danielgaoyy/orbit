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
        var prefixAttributed: NSMutableAttributedString = NSMutableAttributedString()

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
        plainCache.removeAllObjects()
        codeCache.removeAllObjects()
        wrappedCodeCache.removeAllObjects()
        gutterCache.removeAllObjects()
        tailSpansSlot = nil
        tailInteractiveSpansSlot = nil
        tailPlainSlot = nil
        tailCodeSlot = nil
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
                streamingCodePrefixRing[slotIdx].prefixAttributed.beginEditing()
                for idx in startIdx..<settledCount {
                    if idx > 0 {
                        streamingCodePrefixRing[slotIdx].prefixAttributed.append(newlineAttr)
                    }
                    appendTokens(
                        of: lines[idx],
                        baseFont: baseFont,
                        codeFontSize: codeFontSize,
                        isDark: isDark,
                        into: streamingCodePrefixRing[slotIdx].prefixAttributed
                    )
                    streamingCodePrefixRing[slotIdx].settledLines.append(lines[idx])
                }
                streamingCodePrefixRing[slotIdx].prefixAttributed.endEditing()
            }

            let prefixAttr = streamingCodePrefixRing[slotIdx].prefixAttributed
            let combined = (prefixAttr.mutableCopy() as? NSMutableAttributedString)
                ?? NSMutableAttributedString(attributedString: prefixAttr)
            combined.beginEditing()
            if settledCount > 0 {
                combined.append(newlineAttr)
            }
            appendTokens(
                of: lines[settledCount],
                baseFont: baseFont,
                codeFontSize: codeFontSize,
                isDark: isDark,
                into: combined
            )
            combined.endEditing()
            return AttributedString(combined)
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
            HStack(spacing: 4) {
                OrbitLucideIcon(copied ? .check : .copy, size: 12)
                if showTextLabel {
                    Text(copied ? OrbitL10n.tr("Copied") : label)
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(
                copied
                    ? palette.direct
                    : (isHovered ? palette.fgPrimary : palette.fgMuted)
            )
            .padding(.horizontal, showTextLabel ? 6 : 4)
            .frame(minWidth: 22, minHeight: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? palette.subtleFill : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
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
