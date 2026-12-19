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
    private static var tailPlainSlot: (key: String, entry: PlainCacheEntry)?
    private static var tailCodeSlot: (key: String, entry: CodeCacheEntry)?
    private static var tailWrappedCodeSlot: (key: String, entry: WrappedCodeCacheEntry)?

    // Incremental settled-prefix accumulator for streaming code blocks so streaming a 300-line
    // code block at 30Hz only tokenizes the active tail line instead of re-highlighting lines 0..<N-1.
    private struct StreamingCodePrefixState {
        var fontSizeTenths: Int = 0
        var isDark: Bool = false
        var settledLines: [FfiHighlightedLine] = []
        var prefixAttributed: NSMutableAttributedString = NSMutableAttributedString()
    }

    private struct StreamingWrappedCodePrefixState {
        var fontSizeTenths: Int = 0
        var isDark: Bool = false
        var settledLines: [FfiHighlightedLine] = []
        var settledRows: [AttributedString] = []
    }

    private static var streamingCodePrefix = StreamingCodePrefixState()
    private static var streamingWrappedCodePrefix = StreamingWrappedCodePrefixState()

    // Multi-scope 8-entry LRU cache so Main Stage and Subagent/Peer panes never thrash each other.
    private static var subagentMatchersByKey: [Int: OrbitSubagentNameMatcher] = [:]
    private static var subagentMatcherOrder: [Int] = []
    private static var focusNonceCounter: UInt64 = 1

    static func nextFocusNonce() -> UInt64 {
        focusNonceCounter &+= 1
        return max(1, focusNonceCounter)
    }

    static func clearAll() {
        spansCache.removeAllObjects()
        interactiveSpansCache.removeAllObjects()
        plainCache.removeAllObjects()
        codeCache.removeAllObjects()
        wrappedCodeCache.removeAllObjects()
        gutterCache.removeAllObjects()
        tailSpansSlot = nil
        tailPlainSlot = nil
        tailCodeSlot = nil
        tailWrappedCodeSlot = nil
        streamingCodePrefix = StreamingCodePrefixState()
        streamingWrappedCodePrefix = StreamingWrappedCodePrefixState()
        subagentMatchersByKey.removeAll()
        subagentMatcherOrder.removeAll()
        OrbitMacDiagramCache.shared.clear()
        OrbitMathLatexRenderer.shared.clearCache()
        OrbitStageCodeBlockExpansionStore.shared.clear()
        OrbitStageImageCache.shared.clear()
        OrbitOffscreenWebKitSnapshotter.shared.reclaimResources()
    }

    static func gutterText(lineCount: Int) -> String {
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
        builder: () -> NSAttributedString
    ) -> NSAttributedString {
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
        let key = keyStr as NSString
        if let hit = interactiveSpansCache.object(forKey: key), hit.spans == spans {
            return hit.attributed
        }
        let built = builder()
        let entry = InteractiveSpansCacheEntry(spans: spans, attributed: built)
        interactiveSpansCache.setObject(entry, forKey: key, cost: max(128, built.length * 4))
        return built
    }

    static func cachedPlain(
        text: String,
        fontSize: CGFloat,
        highlightQuery: String,
        skipCacheWrite: Bool = false,
        build: () -> AttributedString
    ) -> AttributedString {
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
            if streamingCodePrefix.fontSizeTenths != fontTenths || streamingCodePrefix.isDark != isDark {
                streamingCodePrefix = StreamingCodePrefixState(
                    fontSizeTenths: fontTenths,
                    isDark: isDark,
                    settledLines: [],
                    prefixAttributed: NSMutableAttributedString()
                )
            }
            let cachedCount = streamingCodePrefix.settledLines.count
            let matchesPrefix = cachedCount <= settledCount
                && (cachedCount == 0 || (
                    streamingCodePrefix.settledLines[cachedCount - 1] == lines[cachedCount - 1]
                        && streamingCodePrefix.settledLines[0] == lines[0]
                        && lines.prefix(cachedCount).elementsEqual(streamingCodePrefix.settledLines)
                ))
            let startIdx: Int
            if matchesPrefix {
                startIdx = cachedCount
            } else {
                streamingCodePrefix.settledLines.removeAll(keepingCapacity: true)
                streamingCodePrefix.prefixAttributed = NSMutableAttributedString()
                startIdx = 0
            }
            if startIdx < settledCount {
                streamingCodePrefix.prefixAttributed.beginEditing()
                for idx in startIdx..<settledCount {
                    if idx > 0 {
                        streamingCodePrefix.prefixAttributed.append(newlineAttr)
                    }
                    appendTokens(
                        of: lines[idx],
                        baseFont: baseFont,
                        codeFontSize: codeFontSize,
                        isDark: isDark,
                        into: streamingCodePrefix.prefixAttributed
                    )
                    streamingCodePrefix.settledLines.append(lines[idx])
                }
                streamingCodePrefix.prefixAttributed.endEditing()
            }

            let combined = (streamingCodePrefix.prefixAttributed.mutableCopy() as? NSMutableAttributedString)
                ?? NSMutableAttributedString(attributedString: streamingCodePrefix.prefixAttributed)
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
            if streamingWrappedCodePrefix.fontSizeTenths != fontTenths || streamingWrappedCodePrefix.isDark != isDark {
                streamingWrappedCodePrefix = StreamingWrappedCodePrefixState(
                    fontSizeTenths: fontTenths,
                    isDark: isDark,
                    settledLines: [],
                    settledRows: []
                )
            }
            let cachedCount = streamingWrappedCodePrefix.settledLines.count
            let matchesPrefix = cachedCount <= settledCount
                && (cachedCount == 0 || (
                    streamingWrappedCodePrefix.settledLines[cachedCount - 1] == lines[cachedCount - 1]
                        && streamingWrappedCodePrefix.settledLines[0] == lines[0]
                        && lines.prefix(cachedCount).elementsEqual(streamingWrappedCodePrefix.settledLines)
                ))
            if !matchesPrefix {
                streamingWrappedCodePrefix.settledLines.removeAll(keepingCapacity: true)
                streamingWrappedCodePrefix.settledRows.removeAll(keepingCapacity: true)
            }
            let startIdx = streamingWrappedCodePrefix.settledLines.count
            if startIdx < settledCount {
                for idx in startIdx..<settledCount {
                    streamingWrappedCodePrefix.settledLines.append(lines[idx])
                    streamingWrappedCodePrefix.settledRows.append(buildSingleRow(lines[idx]))
                }
            }
            var rows = streamingWrappedCodePrefix.settledRows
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
                OrbitLucideIcon(copied ? .check : .copy, size: 12.5)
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

// MARK: - Native macOS Rich Markdown Renderer (Prose, Diagrams, Math, Code, Tables, Artifacts, Media)

struct OrbitMacStageMarkdownView: View, Equatable {
    let blocks: [FfiRichBlock]
    let fallbackText: String
    let density: OrbitPlatformDensity
    var compact: Bool = false
    var isBubble: Bool = false
    var highlightQuery: String = ""
    var isStreaming: Bool = false
    var subagentEntries: [FfiSessionSubagentEntry] = []
    let router: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.orbitPalette) private var environmentPalette

    static func == (lhs: OrbitMacStageMarkdownView, rhs: OrbitMacStageMarkdownView) -> Bool {
        lhs.router === rhs.router
            && lhs.compact == rhs.compact
            && lhs.isBubble == rhs.isBubble
            && lhs.isStreaming == rhs.isStreaming
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.density == rhs.density
            && lhs.subagentEntries == rhs.subagentEntries
            && lhs.fallbackText == rhs.fallbackText
            && lhs.blocks == rhs.blocks
    }

    private var baseFontSize: CGFloat {
        compact ? max(12.5, density.scaledReadingFontSize - 2.0) : density.scaledReadingFontSize
    }

    private var codeFontSize: CGFloat {
        compact ? max(11.5, density.scaledCodeFontSize - 1.0) : density.scaledCodeFontSize
    }

    private var bodyLineSpacing: CGFloat {
        compact ? 4.0 : 6.2
    }

    private var listLineSpacing: CGFloat {
        compact ? 3.5 : 5.0
    }

    private func proseInk(_ palette: OrbitPalette) -> Color {
        if isBubble {
            return palette.fgPrimary.opacity(palette.isDark ? 0.94 : 0.95)
        }
        return palette.fgPrimary.opacity(palette.isDark ? 0.90 : 0.92)
    }

    /// Semantic vertical spacing between adjacent Markdown blocks (matching Tauri's editorial
    /// prose rhythm: tight cohesive lists whose inter-item gap exceeds intra-item line spacing,
    /// natural lead-in attachment to lists, generous heading separation, and breathing room
    /// around heavy code/table/quote blocks).
    static func interBlockSpacing(
        previous: FfiRichBlock,
        current: FfiRichBlock,
        compact: Bool,
        isBubble: Bool
    ) -> CGFloat {
        if case .listItem = previous, case let .listItem(_, _, _, depth, _) = current {
            if compact || isBubble { return 4.5 }
            return depth > 0 ? 6.0 : 8.0
        }
        if case .heading = previous {
            return compact ? 4.0 : 6.0
        }
        if case let .heading(level, _) = current {
            switch level {
            case 1: return compact ? 12.0 : 20.0
            case 2: return compact ? 10.0 : 17.0
            default: return compact ? 8.0 : 14.0
            }
        }
        if case .horizontalRule = current { return compact ? 10.0 : 16.0 }
        if case .horizontalRule = previous { return compact ? 10.0 : 16.0 }

        func isHeavyBlock(_ block: FfiRichBlock) -> Bool {
            switch block {
            case .codeBlock, .table, .mathBlock, .media: return true
            default: return false
            }
        }
        if isHeavyBlock(previous) || isHeavyBlock(current) {
            return compact ? 8.0 : (isBubble ? 10.0 : 14.0)
        }
        if case .blockQuote = current { return compact ? 8.0 : 12.0 }
        if case .blockQuote = previous { return compact ? 8.0 : 12.0 }
        if case .paragraph = previous, case .listItem = current {
            return compact ? 5.0 : (isBubble ? 6.0 : 9.0)
        }
        if case .listItem = previous, case .paragraph = current {
            return compact ? 6.0 : (isBubble ? 8.0 : 10.0)
        }

        return compact ? 6.0 : (isBubble ? 8.0 : 12.0)
    }

    private var activePalette: OrbitPalette {
        let isDark = colorScheme == .dark
        if environmentPalette.isDark == isDark {
            return environmentPalette
        }
        return isDark ? .raycastObsidian : .light
    }

    private var activeSubagentMatcher: (matcher: OrbitSubagentNameMatcher?, tag: Int) {
        if let explicit = router.subagentMatcher {
            return (explicit, explicit.signature)
        }
        if !subagentEntries.isEmpty {
            return OrbitStageMarkdownCache.subagentMatcher(for: subagentEntries)
        }
        return (nil, 0)
    }

    private var extractedInlineDirectives: [OrbitParsedInlineArtifactDirective] {
        guard fallbackText.contains("<") else { return [] }
        let raw = OrbitInlineArtifactDirectives.extract(from: fallbackText)
        guard !raw.isEmpty else { return [] }
        var seen = Set<String>()
        var deduped: [OrbitParsedInlineArtifactDirective] = []
        for item in raw {
            let key = "\(item.id ?? "")::\(item.title ?? "")::\(item.resourceUri ?? "")"
            if seen.insert(key).inserted {
                deduped.append(item)
            }
        }
        return deduped
    }

    var body: some View {
        let palette = activePalette
        let subagentLookup = activeSubagentMatcher
        let directives = extractedInlineDirectives

        VStack(alignment: .leading, spacing: 0) {
            if blocks.isEmpty {
                fallbackProseView(palette: palette)
            } else {
                let lastBlockIndex = blocks.count - 1
                ForEach(blocks.indices, id: \.self) { idx in
                    let topGap: CGFloat = idx == 0
                        ? 0
                        : Self.interBlockSpacing(
                            previous: blocks[idx - 1],
                            current: blocks[idx],
                            compact: compact,
                            isBubble: isBubble
                        )
                    blockView(
                        blocks[idx],
                        palette: palette,
                        subagentMatcher: subagentLookup.matcher,
                        subagentKeyTag: subagentLookup.tag,
                        isStreamingTail: isStreaming && idx == lastBlockIndex
                    )
                    .padding(.top, topGap)
                }
            }

            if !directives.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(directives.indices, id: \.self) { idx in
                        inlineDirectiveView(directives[idx], palette: palette)
                    }
                }
                .padding(.top, blocks.isEmpty ? 0 : 10)
            }
        }
        .environment(\.orbitPalette, palette)
        .environment(\.openURL, OpenURLAction { url in
            handleOpenURL(url)
            return .handled
        })
    }

    // MARK: - Rich Link & Subagent Routing

    private func handleOpenURL(_ url: URL) {
        if let subagent = Self.decodeSubagentLink(from: url) {
            router.onOpenSubagent(subagent.agentId, subagent.title)
            return
        }

        let target = Self.decodeOrbitLinkTarget(from: url) ?? url.absoluteString
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Direct `agent://<id>` inline prose links -> `.subagent` inspector tab
        if let subagent = Self.parseAgentScheme(trimmed) {
            router.onOpenSubagent(subagent.agentId, subagent.title)
            return
        }

        guard let parsed = OrbitLinkTargetParser.parse(trimmed) else {
            return
        }

        let explicitScope = router.explicitScope
        let explicitCwd: String? = {
            if let cwd = router.explicitCwd, !cwd.isEmpty {
                return cwd
            }
            if let store = router.resolvedStore,
               let sc = explicitScope,
               !sc.isDraftScope,
               let scCwd = store.resolvedConversationCwd(hostId: sc.hostId, agentId: sc.agentId),
               !scCwd.isEmpty {
                return scCwd
            }
            return router.resolvedStore?.activeCwd
        }()

        switch parsed {
        case let .file(rawPath, startLine, endLine, column):
            let resolution = resolveWorkspaceFilePath(
                rawPath,
                explicitScope: explicitScope,
                explicitCwd: explicitCwd
            )
            let resolvedPath = resolution.path
            if let onOpenFileAtLine = router.onOpenFileAtLine {
                onOpenFileAtLine(resolvedPath, startLine, endLine, column)
                return
            }
            if let store = router.resolvedStore {
                let targetWithLocation = Self.appendFileLocationFragment(
                    path: resolvedPath,
                    startLine: startLine,
                    endLine: endLine,
                    column: column
                )
                store.openStageLink(targetWithLocation, in: explicitScope, cwd: explicitCwd)
                if resolution.needsDeferredBareFilenameLookup,
                   let wsKey = resolution.workspaceCacheKey {
                    Task { @MainActor [weak store] in
                        guard let store else { return }
                        for _ in 0..<15 {
                            if let loadedFiles = store.workbench.workspaceFilesByKey[wsKey], !loadedFiles.isEmpty {
                                if let unique = OrbitLinkTargetParser.resolveUniqueWorkspaceFileSuffix(
                                    candidate: resolvedPath,
                                    workspaceFiles: loadedFiles
                                ), unique != resolvedPath {
                                    let upgraded = Self.appendFileLocationFragment(
                                        path: unique,
                                        startLine: startLine,
                                        endLine: endLine,
                                        column: column
                                    )
                                    store.openStageLink(upgraded, in: explicitScope, cwd: explicitCwd)
                                }
                                break
                            }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                }
                return
            }
            router.onOpenFile(resolvedPath)

        case let .browser(browserURL):
            if let onOpenBrowser = router.onOpenBrowser {
                onOpenBrowser(browserURL)
                return
            }
            if let store = router.resolvedStore {
                store.openStageLink(browserURL, in: explicitScope, cwd: explicitCwd)
                return
            }
            router.onOpenLink(browserURL)

        case let .external(externalURL):
            router.onOpenLink(externalURL)

        case .anchor:
            router.onOpenLink(trimmed)
        }
    }

    private static func appendFileLocationFragment(
        path: String,
        startLine: Int?,
        endLine: Int?,
        column: Int?
    ) -> String {
        guard let startLine, startLine > 0 else { return path }
        var suffix = "#L\(startLine)"
        if let endLine, endLine > 0 {
            suffix += "-L\(endLine)"
        }
        if let column, column > 0 {
            suffix += "C\(column)"
        }
        return path + suffix
    }

    private func resolveWorkspaceFilePath(
        _ rawPath: String,
        explicitScope: OrbitSessionScopeKey?,
        explicitCwd: String?
    ) -> (path: String, needsDeferredBareFilenameLookup: Bool, workspaceCacheKey: String?) {
        guard let store = router.resolvedStore else { return (rawPath, false, nil) }
        let targetHostId = explicitScope?.hostId
            ?? store.activeInspectorScope?.hostId
            ?? store.fleet.selectedHostId
            ?? store.fleet.hosts.first?.hostId
        let targetCwd = (explicitCwd?.isEmpty == false ? explicitCwd! : store.activeCwd)
        let normalized = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(rawPath, cwd: targetCwd)

        var wsKey: String? = nil
        let scopedFiles: [String] = {
            if let hid = targetHostId, !hid.isEmpty, !targetCwd.isEmpty, targetCwd != "~" {
                let key = OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: hid, cwd: targetCwd)
                wsKey = key
                if let cached = store.workbench.workspaceFilesByKey[key] {
                    return cached
                }
            }
            return store.activeWorkspaceFiles
        }()

        let isBareCandidate = !normalized.hasPrefix("/") && !normalized.contains("/")
        if scopedFiles.isEmpty {
            if let hid = targetHostId, !hid.isEmpty, !targetCwd.isEmpty {
                store.requestWorkspaceFiles(hostId: hid, cwd: targetCwd)
            } else {
                store.ensureWorkspaceFilesLoaded()
            }
        }
        if let unique = OrbitLinkTargetParser.resolveUniqueWorkspaceFileSuffix(
            candidate: normalized,
            workspaceFiles: scopedFiles
        ) {
            return (unique, false, wsKey)
        }
        return (normalized, scopedFiles.isEmpty && isBareCandidate, wsKey)
    }

    @ViewBuilder
    private func inlineDirectiveView(
        _ directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette
    ) -> some View {
        // Distinguish `<agent-embed uri="agent://..." />` subagent cards from artifact cards.
        if let subagentTarget = Self.subagentTarget(from: directive) {
            let matchedEntry = subagentEntries.first(where: {
                $0.childAgentId == subagentTarget.agentId
                    || $0.providerSubagentId == subagentTarget.agentId
                    || $0.id == subagentTarget.agentId
            })
            let entryAvatarStatus: OrbitSubagentAvatarStatus = {
                switch matchedEntry?.status {
                case .running: return .running
                case .completed: return .completed
                case .failed: return .failed
                case .denied: return .canceled
                case nil: return .completed
                }
            }()
            let entrySeed = matchedEntry?.childAgentId
                ?? matchedEntry?.providerSubagentId
                ?? subagentTarget.agentId
            let assignedBySeed = OrbitSubagentAvatarRoster.assign(
                seeds: subagentEntries.map { $0.childAgentId ?? $0.providerSubagentId ?? $0.id }
            )
            let resolvedAsset = OrbitSubagentAvatarRoster.resolve(
                slug: matchedEntry?.avatarSlug,
                assigned: assignedBySeed[entrySeed],
                seed: entrySeed
            )
            Button {
                router.onOpenSubagent(subagentTarget.agentId, subagentTarget.title)
            } label: {
                HStack(spacing: 10) {
                    OrbitSubagentAvatarView(
                        seed: entrySeed,
                        size: 26,
                        assetOverride: resolvedAsset,
                        status: entryAvatarStatus,
                        showStatusBadge: !entryAvatarStatus.isActive
                    )
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(subagentTarget.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                        Text(subagentTarget.agentId)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.fgSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: 440, alignment: .leading)
                .orbitLiquidGlassSurface(cornerRadius: 11, interactive: true)
            }
            .buttonStyle(OrbitMacTactilePlainButtonStyle())
            .orbitPointingHandCursor()
            .help(OrbitL10n.fmt("Inspect subagent %@", subagentTarget.title))
        } else {
            OrbitMacInlineArtifactCard(
                optionalStore: router.resolvedStore,
                directive: directive,
                palette: palette,
                hostId: router.explicitScope?.hostId,
                onOpen: router.onOpenArtifact.map { handler in { handler(directive) } }
            )
        }
    }

    @ViewBuilder
    private func fallbackProseView(palette: OrbitPalette) -> some View {
        let stripped = Self.stripInlineDirectiveTags(from: fallbackText)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty {
            if let displayLatex = Self.extractStandaloneDisplayMath(from: stripped) {
                OrbitMacMathBlockView(
                    latex: displayLatex,
                    isDisplay: true,
                    fontSize: baseFontSize,
                    palette: palette,
                    isStreaming: isStreaming
                )
            } else {
                let attributed = Self.highlightedPlainAttributedString(
                    stripped,
                    fontSize: baseFontSize,
                    highlightQuery: highlightQuery,
                    skipCacheWrite: isStreaming
                )
                Text(attributed)
                    .lineSpacing(bodyLineSpacing)
                    .foregroundStyle(proseInk(palette))
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private func blockView(
        _ block: FfiRichBlock,
        palette: OrbitPalette,
        subagentMatcher: OrbitSubagentNameMatcher?,
        subagentKeyTag: Int,
        isStreamingTail: Bool
    ) -> some View {
        switch block {
        case let .heading(level, spans):
            let scale: CGFloat = switch level {
            case 1: 1.33
            case 2: 1.14
            case 3: 1.03
            default: 1.0
            }
            let tracking: CGFloat = switch level {
            case 1: -0.3
            case 2: -0.2
            case 3: -0.1
            default: 0
            }
            let size = (baseFontSize * scale).rounded(.toNearestOrAwayFromZero)
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            OrbitMacRichInlineTextView(
                spans: cleaned,
                baseSize: size,
                baseWeight: .semibold,
                codeSize: codeFontSize,
                lineSpacing: 3.5,
                foregroundColor: palette.fgPrimary,
                palette: palette,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag,
                isStreamingTail: isStreamingTail
            )
            .equatable()
            .tracking(tracking)

        case let .paragraph(spans):
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            let mediaLinks = Self.extractInlineAudioVideoLinks(from: cleaned)
            if let singleMedia = mediaLinks.first,
               mediaLinks.count == 1,
               Self.isParagraphOnlyMediaLink(cleaned, matching: singleMedia.url) {
                OrbitMacInlineMediaPlayerView(
                    optionalStore: router.resolvedStore,
                    pathOrUrl: singleMedia.url,
                    alt: singleMedia.label,
                    modality: singleMedia.modality,
                    palette: palette,
                    onResolveURL: router.onResolveMediaURL,
                    onExpandOverride: { router.onOpenMedia(singleMedia.url, singleMedia.label, singleMedia.modality.rawValue) },
                    onCiteOverride: router.onCiteMediaTimestamp
                )
            } else if let standaloneLatex = Self.extractStandaloneDisplayMath(from: cleaned) {
                OrbitMacMathBlockView(
                    latex: standaloneLatex,
                    isDisplay: true,
                    fontSize: baseFontSize,
                    palette: palette,
                    isStreaming: isStreamingTail
                )
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if !cleaned.isEmpty {
                        OrbitMacRichInlineTextView(
                            spans: cleaned,
                            baseSize: baseFontSize,
                            baseWeight: .regular,
                            codeSize: codeFontSize,
                            lineSpacing: bodyLineSpacing,
                            foregroundColor: proseInk(palette),
                            palette: palette,
                            highlightQuery: highlightQuery,
                            subagentMatcher: subagentMatcher,
                            subagentKeyTag: subagentKeyTag,
                            isStreamingTail: isStreamingTail
                        )
                        .equatable()
                    }
                    ForEach(mediaLinks.indices, id: \.self) { idx in
                        let item = mediaLinks[idx]
                        OrbitMacInlineMediaPlayerView(
                            optionalStore: router.resolvedStore,
                            pathOrUrl: item.url,
                            alt: item.label,
                            modality: item.modality,
                            palette: palette,
                            onResolveURL: router.onResolveMediaURL,
                            onExpandOverride: { router.onOpenMedia(item.url, item.label, item.modality.rawValue) },
                            onCiteOverride: router.onCiteMediaTimestamp
                        )
                    }
                }
            }

        case let .listItem(ordered, index, checked, depth, spans):
            let indent = CGFloat(min(depth, 4)) * 18
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                listMarkerView(ordered: ordered, index: index, checked: checked, depth: depth, palette: palette)
                    .frame(minWidth: ordered ? 20 : 12, alignment: ordered ? .trailing : .center)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: listLineSpacing,
                    foregroundColor: proseInk(palette),
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    isStreamingTail: isStreamingTail
                )
                .equatable()
            }
            .padding(.leading, indent)

        case let .blockQuote(spans):
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            HStack(alignment: .top, spacing: 12) {
                Capsule(style: .continuous)
                    .fill(palette.borderStrong)
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: listLineSpacing,
                    foregroundColor: palette.fgSecondary,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    isStreamingTail: isStreamingTail
                )
                .equatable()
            }
            .padding(.leading, 2)
            .padding(.vertical, 2)

        case .horizontalRule:
            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.75)

        case let .codeBlock(language, rawCode, lines, diagramKind, contentHash):
            let effectiveLanguage = (diagramKind?.isEmpty == false ? diagramKind : nil) ?? language
            if OrbitMacDiagramLanguage.detect(language: effectiveLanguage, source: rawCode) != nil {
                OrbitMacDiagramBlockView(
                    optionalStore: router.resolvedStore,
                    language: effectiveLanguage,
                    source: rawCode,
                    palette: palette,
                    lines: lines,
                    contentHash: contentHash,
                    codeFontSize: codeFontSize,
                    highlightQuery: highlightQuery,
                    isStreaming: isStreamingTail,
                    onRenderDiagram: router.onRenderDiagram
                )
            } else {
                OrbitMacStageCodeBlockView(
                    language: effectiveLanguage,
                    rawCode: rawCode,
                    lines: lines,
                    contentHash: contentHash,
                    codeFontSize: codeFontSize,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    compact: compact,
                    isStreamingTail: isStreamingTail,
                    router: router
                )
                .equatable()
            }

        case let .table(alignments, headers, rows):
            OrbitMacStageTableView(
                alignments: alignments,
                headers: headers,
                rows: rows,
                fontSize: max(12, baseFontSize - 1),
                codeSize: max(11, codeFontSize - 0.5),
                palette: palette,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag
            )
            .equatable()

        case let .mathBlock(tex, mathMl, unicodeFallback, _):
            OrbitMacMathBlockView(
                latex: tex,
                isDisplay: true,
                fontSize: baseFontSize,
                palette: palette,
                mathMl: mathMl.isEmpty ? nil : mathMl,
                unicodeFallback: unicodeFallback,
                isStreaming: isStreamingTail
            )

        case let .media(url, alt, mediaKind, _):
            let modality = OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: url)
            if modality == .video || modality == .audio {
                OrbitMacInlineMediaPlayerView(
                    optionalStore: router.resolvedStore,
                    pathOrUrl: url,
                    alt: alt,
                    modality: modality,
                    palette: palette,
                    onResolveURL: router.onResolveMediaURL,
                    onExpandOverride: { router.onOpenMedia(url, alt, mediaKind) },
                    onCiteOverride: router.onCiteMediaTimestamp
                )
            } else {
                OrbitMacStageInlineMediaCard(
                    pathOrUrl: url,
                    alt: alt,
                    mediaKind: mediaKind,
                    palette: palette,
                    router: router
                )
            }
        }
    }

    @ViewBuilder
    private func listMarkerView(
        ordered: Bool,
        index: UInt32,
        checked: Bool?,
        depth: UInt8,
        palette: OrbitPalette
    ) -> some View {
        if let checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: max(12, baseFontSize - 2), weight: .regular))
                .foregroundStyle(checked ? Color.accentColor : palette.fgMuted)
        } else if ordered {
            Text("\(index).")
                .font(.system(size: baseFontSize - 0.5, weight: .regular).monospacedDigit())
                .foregroundStyle(palette.fgMuted)
        } else {
            let bullets = ["•", "◦", "▪"]
            Text(bullets[Int(depth) % bullets.count])
                .font(.system(size: baseFontSize, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
        }
    }

    // MARK: - Rich Inline AttributedString Builder (Cached + Subagent Links + Rich Links)

    @MainActor
    static func buildAttributedString(
        from spans: [FfiInlineSpan],
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        codeSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        subagentMatcher: OrbitSubagentNameMatcher? = nil,
        subagentKeyTag: Int = 0,
        skipCacheWrite: Bool = false
    ) -> AttributedString {
        let weightTag = (baseWeight == .semibold || baseWeight == .bold) ? 1 : 0
        return OrbitStageMarkdownCache.cachedSpans(
            spans: spans,
            baseSize: baseSize,
            weightTag: weightTag,
            codeSize: codeSize,
            isDark: isDark,
            highlightQuery: highlightQuery,
            subagentKeyTag: subagentKeyTag,
            skipCacheWrite: skipCacheWrite
        ) {
            var result = AttributedString()
            for span in spans {
                let text = (span.mathUnicode?.isEmpty == false ? span.mathUnicode : nil) ?? span.text
                guard !text.isEmpty else { continue }

                if let rawLink = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLink.isEmpty {
                    let linkInk = OrbitPalette.linkColor(isDark: isDark)
                    let linkLine = OrbitPalette.linkUnderlineColor(isDark: isDark)
                    var piece = styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: baseWeight,
                        codeSize: codeSize,
                        isDark: isDark
                    )
                    piece.foregroundColor = linkInk
                    if let subagent = parseAgentScheme(rawLink) {
                        piece.underlineStyle = Text.LineStyle(
                            pattern: .dot,
                            color: linkInk.opacity(isDark ? 0.44 : 0.40)
                        )
                        if let url = encodeSubagentLinkURL(agentId: subagent.agentId, title: text.isEmpty ? subagent.title : text) {
                            piece.link = url
                        }
                    } else {
                        if !span.inlineCode {
                            piece.underlineStyle = Text.LineStyle(pattern: .solid, color: linkLine)
                        }
                        if let url = encodeOrbitLinkURL(rawLink) {
                            piece.link = url
                        }
                    }
                    result.append(piece)
                    continue
                }

                // Inline code matching exact subagent name -> clickable subagent reference
                if span.inlineCode {
                    var piece = styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: baseWeight,
                        codeSize: codeSize,
                        isDark: isDark
                    )
                    if let matchedNode = subagentMatcher?.matchExact(text) {
                        let targetId = matchedNode.childAgentId ?? matchedNode.key
                        let linkInk = OrbitPalette.linkColor(isDark: isDark)
                        piece.foregroundColor = linkInk
                        piece.underlineStyle = Text.LineStyle(
                            pattern: .dot,
                            color: linkInk.opacity(isDark ? 0.44 : 0.40)
                        )
                        if let url = encodeSubagentLinkURL(agentId: targetId, title: matchedNode.title) {
                            piece.link = url
                        }
                    }
                    result.append(piece)
                    continue
                }

                // Prose text: resolve subagent mentions (`@subagent`, matched names, `agent://...`)
                appendProseWithSubagentReferences(
                    text: text,
                    span: span,
                    baseSize: baseSize,
                    baseWeight: baseWeight,
                    codeSize: codeSize,
                    isDark: isDark,
                    subagentMatcher: subagentMatcher,
                    into: &result
                )
            }

            applySearchHighlight(query: highlightQuery, to: &result)
            return result
        }
    }

    private static func styledSpanPiece(
        text: String,
        span: FfiInlineSpan,
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        codeSize: CGFloat,
        isDark: Bool = false
    ) -> AttributedString {
        var piece = AttributedString(text)
        if span.inlineCode {
            let inlineCodeSize = max(11.5, min(codeSize, (baseSize * 0.87).rounded(.toNearestOrAwayFromZero)))
            piece.font = .system(size: inlineCodeSize, weight: span.bold ? .semibold : .regular, design: .monospaced)
            piece.backgroundColor = isDark
                ? Color.white.opacity(0.085)
                : Color.black.opacity(0.055)
        } else if span.mathMl?.isEmpty == false || span.mathUnicode?.isEmpty == false {
            piece.font = .system(size: baseSize, weight: baseWeight, design: .serif).italic()
        } else {
            var font = Font.system(size: baseSize, weight: span.bold ? .semibold : baseWeight)
            if span.italic {
                font = font.italic()
            }
            piece.font = font
            if span.bold {
                piece.foregroundColor = isDark ? OrbitPalette.raycastObsidian.fgPrimary : OrbitPalette.light.fgPrimary
            }
        }
        if span.strikethrough {
            piece.strikethroughStyle = .single
        }
        return piece
    }

    private static let inlineAgentSchemeRegex = try? NSRegularExpression(
        pattern: #"(?:agent://([A-Za-z0-9._:@/-]+))|(?:(?<![A-Za-z0-9._-])@([A-Za-z0-9][A-Za-z0-9._-]{1,63}))"#
    )

    private static func appendProseWithSubagentReferences(
        text: String,
        span: FfiInlineSpan,
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        codeSize: CGFloat,
        isDark: Bool,
        subagentMatcher: OrbitSubagentNameMatcher?,
        into result: inout AttributedString
    ) {
        // First pass: handle explicit `agent://...` and `@subagent` references.
        if (text.contains("agent://") || text.contains("@")), let regex = inlineAgentSchemeRegex {
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = regex.matches(in: text, options: [], range: nsRange)
            if !matches.isEmpty {
                var cursor = text.startIndex
                var emittedAnyLink = false
                for match in matches {
                    guard let fullRange = Range(match.range, in: text), fullRange.lowerBound >= cursor else {
                        continue
                    }
                    let token = String(text[fullRange])
                    var resolvedLink: (agentId: String, title: String)?
                    if match.range(at: 1).location != NSNotFound,
                       let idRange = Range(match.range(at: 1), in: text) {
                        let agentId = String(text[idRange])
                        resolvedLink = (agentId, agentId)
                    } else if match.range(at: 2).location != NSNotFound,
                              let handleRange = Range(match.range(at: 2), in: text) {
                        let handle = String(text[handleRange])
                        if let node = subagentMatcher?.matchExact(handle) {
                            resolvedLink = (node.childAgentId ?? node.key, node.title)
                        }
                    }

                    if let resolvedLink {
                        if fullRange.lowerBound > cursor {
                            let prefix = String(text[cursor..<fullRange.lowerBound])
                            appendSubagentNameMatchedSegments(
                                text: prefix,
                                span: span,
                                baseSize: baseSize,
                                baseWeight: baseWeight,
                                codeSize: codeSize,
                                isDark: isDark,
                                subagentMatcher: subagentMatcher,
                                into: &result
                            )
                        }
                        let linkInk = OrbitPalette.linkColor(isDark: isDark)
                        var linkPiece = styledSpanPiece(
                            text: token,
                            span: span,
                            baseSize: baseSize,
                            baseWeight: .medium,
                            codeSize: codeSize,
                            isDark: isDark
                        )
                        linkPiece.foregroundColor = linkInk
                        linkPiece.underlineStyle = Text.LineStyle(
                            pattern: .dot,
                            color: linkInk.opacity(isDark ? 0.44 : 0.40)
                        )
                        if let url = encodeSubagentLinkURL(agentId: resolvedLink.agentId, title: resolvedLink.title) {
                            linkPiece.link = url
                        }
                        result.append(linkPiece)
                        cursor = fullRange.upperBound
                        emittedAnyLink = true
                    }
                }
                if emittedAnyLink {
                    if cursor < text.endIndex {
                        let tail = String(text[cursor..<text.endIndex])
                        appendSubagentNameMatchedSegments(
                            text: tail,
                            span: span,
                            baseSize: baseSize,
                            baseWeight: baseWeight,
                            codeSize: codeSize,
                            isDark: isDark,
                            subagentMatcher: subagentMatcher,
                            into: &result
                        )
                    }
                    return
                }
            }
        }

        appendSubagentNameMatchedSegments(
            text: text,
            span: span,
            baseSize: baseSize,
            baseWeight: baseWeight,
            codeSize: codeSize,
            isDark: isDark,
            subagentMatcher: subagentMatcher,
            into: &result
        )
    }

    private static func appendSubagentNameMatchedSegments(
        text: String,
        span: FfiInlineSpan,
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        codeSize: CGFloat,
        isDark: Bool,
        subagentMatcher: OrbitSubagentNameMatcher?,
        into result: inout AttributedString
    ) {
        guard let subagentMatcher else {
            result.append(styledSpanPiece(
                text: text,
                span: span,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize,
                isDark: isDark
            ))
            return
        }
        for segment in subagentMatcher.splitText(text) {
            switch segment {
            case let .text(chunk):
                guard !chunk.isEmpty else { continue }
                result.append(styledSpanPiece(
                    text: chunk,
                    span: span,
                    baseSize: baseSize,
                    baseWeight: baseWeight,
                    codeSize: codeSize,
                    isDark: isDark
                ))
            case let .subagent(matchedText, node):
                let linkInk = OrbitPalette.linkColor(isDark: isDark)
                var linkPiece = styledSpanPiece(
                    text: matchedText,
                    span: span,
                    baseSize: baseSize,
                    baseWeight: .medium,
                    codeSize: codeSize,
                    isDark: isDark
                )
                linkPiece.foregroundColor = linkInk
                linkPiece.underlineStyle = Text.LineStyle(
                    pattern: .dot,
                    color: linkInk.opacity(isDark ? 0.44 : 0.40)
                )
                let targetId = node.childAgentId ?? node.key
                if let url = encodeSubagentLinkURL(agentId: targetId, title: node.title) {
                    linkPiece.link = url
                }
                result.append(linkPiece)
            }
        }
    }

    @MainActor
    static func highlightedPlainAttributedString(
        _ text: String,
        fontSize: CGFloat,
        highlightQuery: String,
        skipCacheWrite: Bool = false
    ) -> AttributedString {
        OrbitStageMarkdownCache.cachedPlain(
            text: text,
            fontSize: fontSize,
            highlightQuery: highlightQuery,
            skipCacheWrite: skipCacheWrite
        ) {
            var attr = AttributedString(text)
            attr.font = .system(size: fontSize, weight: .regular)
            applySearchHighlight(query: highlightQuery, to: &attr)
            return attr
        }
    }

    static func applySearchHighlight(query: String, to attributed: inout AttributedString) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return }
        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart..<attributed.endIndex].range(
                  of: needle,
                  options: [.caseInsensitive, .diacriticInsensitive]
              ) {
            attributed[range].backgroundColor = Color(nsColor: .findHighlightColor).opacity(0.65)
            attributed[range].foregroundColor = Color(nsColor: .black)
            // Clear bridged AppKit foreground color (used by syntax-highlighted code blocks) so dark-mode
            // light syntax colors never override the dark search-highlight ink over yellow background.
            attributed[range].appKit.foregroundColor = .black
            searchStart = range.upperBound
        }
    }

    static func encodeOrbitLinkURL(_ raw: String) -> URL? {
        if let direct = URL(string: raw),
           let scheme = direct.scheme?.lowercased(),
           scheme == "http" || scheme == "https" || scheme == "mailto" {
            return direct
        }
        var components = URLComponents()
        components.scheme = "orbit-stage-link"
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "target", value: raw)]
        return components.url
    }

    static func decodeOrbitLinkTarget(from url: URL) -> String? {
        guard url.scheme == "orbit-stage-link" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name == "target" })?
            .value
    }

    /// Formats a clean, human-readable hover tooltip for Markdown links (file paths, URLs, or subagent targets).
    static func linkTooltip(for rawLink: String, subagentTitle: String? = nil) -> String {
        if let title = subagentTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return OrbitL10n.fmt("Inspect subagent %@", title)
        }
        let trimmed = rawLink.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let sub = parseAgentScheme(trimmed) {
            return OrbitL10n.fmt("Inspect subagent %@", sub.title)
        }
        if trimmed.lowercased().hasPrefix("file://"), let url = URL(string: trimmed) {
            let path = url.path
            if let fragment = url.fragment, !fragment.isEmpty {
                return "\(OrbitPathLogic.shortPath(path))#\(fragment)"
            }
            return OrbitPathLogic.shortPath(path)
        }
        return trimmed
    }

    @MainActor
    static func buildInteractiveNSAttributedString(
        from spans: [FfiInlineSpan],
        baseSize: CGFloat,
        baseWeight: Font.Weight,
        codeSize: CGFloat,
        lineSpacing: CGFloat,
        textAlignment: TextAlignment,
        baseInkNSColor: NSColor,
        inkTag: Int,
        isDark: Bool,
        highlightQuery: String,
        subagentMatcher: OrbitSubagentNameMatcher? = nil,
        subagentKeyTag: Int = 0
    ) -> NSAttributedString {
        let weightTag = (baseWeight == .semibold || baseWeight == .bold) ? 1 : (baseWeight == .medium ? 2 : 0)
        let alignmentTag: Int = switch textAlignment {
        case .leading: 0
        case .center: 1
        case .trailing: 2
        }
        return OrbitStageMarkdownCache.cachedInteractiveSpans(
            spans: spans,
            baseSize: baseSize,
            weightTag: weightTag,
            codeSize: codeSize,
            lineSpacing: lineSpacing,
            alignmentTag: alignmentTag,
            inkTag: inkTag,
            isDark: isDark,
            highlightQuery: highlightQuery,
            subagentKeyTag: subagentKeyTag
        ) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.alignment = switch textAlignment {
            case .leading: .left
            case .center: .center
            case .trailing: .right
            }

            let nsBaseWeight: NSFont.Weight = switch baseWeight {
            case .bold: .bold
            case .semibold: .semibold
            case .medium: .medium
            default: .regular
            }
            let primaryBoldColor: NSColor = isDark
                ? .orbitHex("#F3F4F8")
                : .orbitHex("#14161D")
            let linkColor: NSColor = isDark
                ? .orbitHex(OrbitPalette.darkLinkHex)
                : .orbitHex(OrbitPalette.lightLinkHex)
            let linkUnderlineColor = linkColor.withAlphaComponent(isDark ? 0.34 : 0.30)
            let agentUnderlineColor = linkColor.withAlphaComponent(isDark ? 0.44 : 0.40)

            @MainActor
            func makeAttributes(
                for span: FfiInlineSpan,
                weightOverride: NSFont.Weight? = nil
            ) -> [NSAttributedString.Key: Any] {
                let effectiveWeight = weightOverride ?? (span.bold ? .semibold : nsBaseWeight)
                let font: NSFont
                if span.inlineCode {
                    let inlineCodeSize = max(11.5, min(codeSize, (baseSize * 0.87).rounded(.toNearestOrAwayFromZero)))
                    font = OrbitStageMarkdownCache.monospacedFont(size: inlineCodeSize, bold: span.bold, italic: false)
                } else if span.mathMl?.isEmpty == false || span.mathUnicode?.isEmpty == false {
                    let descriptor = NSFont.systemFont(ofSize: baseSize, weight: effectiveWeight)
                        .fontDescriptor
                        .withDesign(.serif)?
                        .withSymbolicTraits(.italic)
                    font = descriptor.flatMap { NSFont(descriptor: $0, size: baseSize) }
                        ?? NSFont.systemFont(ofSize: baseSize, weight: effectiveWeight)
                } else {
                    let sys = NSFont.systemFont(ofSize: baseSize, weight: effectiveWeight)
                    if span.italic {
                        let desc = sys.fontDescriptor.withSymbolicTraits(.italic)
                        font = NSFont(descriptor: desc, size: baseSize) ?? sys
                    } else {
                        font = sys
                    }
                }
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: span.bold ? primaryBoldColor : baseInkNSColor,
                    .paragraphStyle: paragraph,
                ]
                if span.inlineCode {
                    attrs[.orbitInlineCodePill] = NSNumber(value: true)
                }
                if span.strikethrough {
                    attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                }
                return attrs
            }

            let mutable = NSMutableAttributedString()
            mutable.beginEditing()

            @MainActor
            func appendSubagentMatched(_ chunk: String, span: FfiInlineSpan) {
                guard let subagentMatcher else {
                    mutable.append(NSAttributedString(string: chunk, attributes: makeAttributes(for: span)))
                    return
                }
                for seg in subagentMatcher.splitText(chunk) {
                    switch seg {
                    case let .text(plainChunk):
                        guard !plainChunk.isEmpty else { continue }
                        mutable.append(NSAttributedString(string: plainChunk, attributes: makeAttributes(for: span)))
                    case let .subagent(matchedText, node):
                        var attrs = makeAttributes(for: span, weightOverride: .medium)
                        attrs[.foregroundColor] = linkColor
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                        attrs[.underlineColor] = agentUnderlineColor
                        attrs[.orbitLinkKind] = "agent"
                        attrs[.orbitLinkTooltip] = linkTooltip(for: "", subagentTitle: node.title)
                        let targetId = node.childAgentId ?? node.key
                        if let url = encodeSubagentLinkURL(agentId: targetId, title: node.title) {
                            attrs[.link] = url
                        }
                        mutable.append(NSAttributedString(string: matchedText, attributes: attrs))
                    }
                }
            }

            for span in spans {
                let text = (span.mathUnicode?.isEmpty == false ? span.mathUnicode : nil) ?? span.text
                guard !text.isEmpty else { continue }

                if let rawLink = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLink.isEmpty {
                    var attrs = makeAttributes(for: span)
                    attrs[.foregroundColor] = linkColor
                    if let subagent = parseAgentScheme(rawLink) {
                        let resolvedTitle = text.isEmpty ? subagent.title : text
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                        attrs[.underlineColor] = agentUnderlineColor
                        attrs[.orbitLinkKind] = "agent"
                        attrs[.orbitLinkTooltip] = linkTooltip(for: rawLink, subagentTitle: resolvedTitle)
                        if let url = encodeSubagentLinkURL(agentId: subagent.agentId, title: resolvedTitle) {
                            attrs[.link] = url
                        }
                    } else {
                        if !span.inlineCode {
                            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                            attrs[.underlineColor] = linkUnderlineColor
                            attrs[.orbitLinkKind] = "prose"
                        } else {
                            attrs[.orbitLinkKind] = "code"
                        }
                        attrs[.orbitLinkTooltip] = linkTooltip(for: rawLink)
                        if let url = encodeOrbitLinkURL(rawLink) {
                            attrs[.link] = url
                        }
                    }
                    mutable.append(NSAttributedString(string: text, attributes: attrs))
                    continue
                }

                if span.inlineCode {
                    var attrs = makeAttributes(for: span)
                    if let matchedNode = subagentMatcher?.matchExact(text) {
                        let targetId = matchedNode.childAgentId ?? matchedNode.key
                        attrs[.foregroundColor] = linkColor
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                        attrs[.underlineColor] = agentUnderlineColor
                        attrs[.orbitLinkKind] = "agent"
                        attrs[.orbitLinkTooltip] = linkTooltip(for: "", subagentTitle: matchedNode.title)
                        if let url = encodeSubagentLinkURL(agentId: targetId, title: matchedNode.title) {
                            attrs[.link] = url
                        }
                    }
                    mutable.append(NSAttributedString(string: text, attributes: attrs))
                    continue
                }

                if (text.contains("agent://") || text.contains("@")), let regex = inlineAgentSchemeRegex {
                    let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
                    let matches = regex.matches(in: text, options: [], range: nsRange)
                    if !matches.isEmpty {
                        var cursor = text.startIndex
                        var emittedAnyLink = false
                        for match in matches {
                            guard let fullRange = Range(match.range, in: text), fullRange.lowerBound >= cursor else {
                                continue
                            }
                            let token = String(text[fullRange])
                            var resolvedLink: (agentId: String, title: String)?
                            if match.range(at: 1).location != NSNotFound,
                               let idRange = Range(match.range(at: 1), in: text) {
                                let agentId = String(text[idRange])
                                resolvedLink = (agentId, agentId)
                            } else if match.range(at: 2).location != NSNotFound,
                                      let handleRange = Range(match.range(at: 2), in: text) {
                                let handle = String(text[handleRange])
                                if let node = subagentMatcher?.matchExact(handle) {
                                    resolvedLink = (node.childAgentId ?? node.key, node.title)
                                }
                            }
                            if let resolvedLink {
                                if fullRange.lowerBound > cursor {
                                    appendSubagentMatched(String(text[cursor..<fullRange.lowerBound]), span: span)
                                }
                                var attrs = makeAttributes(for: span, weightOverride: .medium)
                                attrs[.foregroundColor] = linkColor
                                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                                attrs[.underlineColor] = agentUnderlineColor
                                attrs[.orbitLinkKind] = "agent"
                                attrs[.orbitLinkTooltip] = linkTooltip(for: "", subagentTitle: resolvedLink.title)
                                if let url = encodeSubagentLinkURL(agentId: resolvedLink.agentId, title: resolvedLink.title) {
                                    attrs[.link] = url
                                }
                                mutable.append(NSAttributedString(string: token, attributes: attrs))
                                cursor = fullRange.upperBound
                                emittedAnyLink = true
                            }
                        }
                        if emittedAnyLink {
                            if cursor < text.endIndex {
                                appendSubagentMatched(String(text[cursor..<text.endIndex]), span: span)
                            }
                            continue
                        }
                    }
                }

                appendSubagentMatched(text, span: span)
            }

            let needle = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty {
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
    }

    static func encodeSubagentLinkURL(agentId: String, title: String) -> URL? {
        var components = URLComponents()
        components.scheme = "orbit-subagent"
        components.host = "open"
        components.queryItems = [
            URLQueryItem(name: "agentId", value: agentId),
            URLQueryItem(name: "title", value: title),
        ]
        return components.url
    }

    static func decodeSubagentLink(from url: URL) -> (agentId: String, title: String)? {
        if url.scheme == "orbit-subagent" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let agentId = items.first(where: { $0.name == "agentId" })?.value, !agentId.isEmpty else {
                return nil
            }
            let title = items.first(where: { $0.name == "title" })?.value ?? agentId
            return (agentId, title)
        }
        if url.scheme?.lowercased() == "agent" {
            return parseAgentScheme(url.absoluteString)
        }
        return nil
    }

    private static func parseAgentScheme(_ raw: String) -> (agentId: String, title: String)? {
        let lower = raw.lowercased()
        guard lower.hasPrefix("agent://") else { return nil }
        let remainder = String(raw.dropFirst("agent://".count))
        let parts = remainder.split(separator: "?", maxSplits: 1)
        let rawId = String(parts.first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !rawId.isEmpty else { return nil }
        let decodedId = rawId.removingPercentEncoding ?? rawId
        let title: String = {
            if let comps = URLComponents(string: raw),
               let t = comps.queryItems?.first(where: { $0.name == "title" })?.value,
               !t.isEmpty {
                return t
            }
            return decodedId
        }()
        return (decodedId, title)
    }

    private static func subagentTarget(
        from directive: OrbitParsedInlineArtifactDirective
    ) -> (agentId: String, title: String)? {
        if let uri = directive.resourceUri, let parsed = parseAgentScheme(uri) {
            let title = (directive.title?.isEmpty == false ? directive.title : nil) ?? parsed.title
            return (parsed.agentId, title)
        }
        return nil
    }

    // MARK: - Inline Directive Stripping, Display Math & Audio/Video Link Detection

    private static let directiveTagStripRegex = try? NSRegularExpression(
        pattern: #"<(?:orbit-artifact|agent-embed)\b[^>]*?(?:/>|>[\s\S]*?</(?:orbit-artifact|agent-embed)>|>)"#,
        options: [.caseInsensitive]
    )

    private static func stripInlineDirectiveTags(from text: String) -> String {
        guard text.contains("<"), let regex = directiveTagStripRegex else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }

    private static func sanitizeDirectiveSpans(_ spans: [FfiInlineSpan]) -> [FfiInlineSpan] {
        guard spans.contains(where: { !$0.inlineCode && $0.text.contains("<") }) else {
            return spans
        }
        var out: [FfiInlineSpan] = []
        out.reserveCapacity(spans.count)
        for span in spans {
            if span.inlineCode || !span.text.contains("<") {
                out.append(span)
                continue
            }
            let stripped = stripInlineDirectiveTags(from: span.text)
            if !stripped.isEmpty {
                var updated = span
                updated.text = stripped
                out.append(updated)
            }
        }
        return out
    }

    private static func extractStandaloneDisplayMath(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$$"), trimmed.hasSuffix("$$"), trimmed.count > 4 else {
            return nil
        }
        let inner = String(trimmed.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty, !inner.contains("$$") else { return nil }
        return inner
    }

    private static func extractStandaloneDisplayMath(from spans: [FfiInlineSpan]) -> String? {
        guard !spans.isEmpty else { return nil }
        // Fast O(S) scan: 99%+ of prose paragraphs contain zero `$` characters — exit with zero allocations!
        var hasDollar = false
        for span in spans {
            if span.inlineCode || span.linkUrl != nil || span.mathMl != nil {
                return nil
            }
            if !hasDollar && span.text.contains("$") {
                hasDollar = true
            }
        }
        guard hasDollar else { return nil }
        if spans.count == 1 {
            return extractStandaloneDisplayMath(from: spans[0].text)
        }
        let joined = spans.map(\.text).joined()
        return extractStandaloneDisplayMath(from: joined)
    }

    private struct InlineAudioVideoLink: Equatable {
        let url: String
        let label: String
        let modality: OrbitMacMediaModality
    }

    private static func extractInlineAudioVideoLinks(from spans: [FfiInlineSpan]) -> [InlineAudioVideoLink] {
        guard spans.contains(where: { $0.linkUrl != nil }) else { return [] }
        var found: [InlineAudioVideoLink] = []
        var seen = Set<String>()
        for span in spans {
            guard let rawUrl = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawUrl.isEmpty else { continue }
            let modality = OrbitMacMediaModality.classify(mediaKind: "", mimeType: "", pathOrUrl: rawUrl)
            guard modality == .video || modality == .audio else { continue }
            guard seen.insert(rawUrl).inserted else { continue }
            let label = span.text.trimmingCharacters(in: .whitespacesAndNewlines)
            found.append(InlineAudioVideoLink(url: rawUrl, label: label, modality: modality))
        }
        return found
    }

    private static func isParagraphOnlyMediaLink(_ spans: [FfiInlineSpan], matching url: String) -> Bool {
        for span in spans {
            if let link = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), link == url {
                continue
            }
            if !span.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
        }
        return true
    }
}

// MARK: - Inline Rich Text with Native WebKit MathML Embedding & AppKit Interactive Links/Pills

extension NSAttributedString.Key {
    static let orbitInlineCodePill = NSAttributedString.Key("com.orbit.inlineCodePill")
    static let orbitLinkKind = NSAttributedString.Key("com.orbit.linkKind")
    static let orbitLinkTooltip = NSAttributedString.Key("com.orbit.linkTooltip")
}

/// Custom TextKit 1 `NSLayoutManager` rendering crisp rounded inline-code capsules with subtle
/// hairline borders and hover-lifted link pill backgrounds — zero fake spaces injected into copy text.
private final class OrbitInlinePillLayoutManager: NSLayoutManager {
    var isDark: Bool = false
    var hoveredPillRange: NSRange?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0 else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard charRange.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        storage.enumerateAttribute(.orbitInlineCodePill, in: charRange, options: []) { value, attrRange, _ in
            guard value != nil else { return }
            let isHoveredLink = hoveredPillRange.map { NSIntersectionRange($0, attrRange).length > 0 } ?? false
            let fillColor: NSColor
            let strokeColor: NSColor
            if isDark {
                fillColor = NSColor.white.withAlphaComponent(isHoveredLink ? 0.145 : 0.085)
                strokeColor = NSColor.white.withAlphaComponent(isHoveredLink ? 0.18 : 0.08)
            } else {
                fillColor = NSColor.black.withAlphaComponent(isHoveredLink ? 0.095 : 0.055)
                strokeColor = NSColor.black.withAlphaComponent(isHoveredLink ? 0.13 : 0.06)
            }

            let pillGlyphRange = glyphRange(forCharacterRange: attrRange, actualCharacterRange: nil)
            guard pillGlyphRange.length > 0 else { return }

            enumerateEnclosingRects(
                forGlyphRange: pillGlyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainers[0]
            ) { rect, _ in
                guard rect.width > 0.5, rect.height > 0.5 else { return }
                let minX = max(origin.x, rect.minX + origin.x - 2.0)
                let maxX = rect.maxX + origin.x + 2.0
                let pillRect = NSRect(
                    x: minX,
                    y: rect.minY + origin.y + 1.0,
                    width: max(2, maxX - minX),
                    height: max(4, rect.height - 2.0)
                )
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 4.5, yRadius: 4.5)
                fillColor.setFill()
                path.fill()
                path.lineWidth = 0.5
                strokeColor.setStroke()
                path.stroke()
            }
        }
    }
}

/// Read-only, non-scrolling AppKit `NSTextView` delivering Linear-grade hyperlink interaction:
/// per-character `NSCursor.pointingHand` / `iBeam`, hover ink brightening + underline deepening,
/// clean decoded URL/file/subagent hover tooltips, rounded code pills, and native selection/copy.
final class OrbitInlineLinkTextView: NSTextView {
    var onOpenURL: ((URL) -> Void)?
    var isMeasuringLayout: Bool = false
    var isDarkAppearance: Bool = false {
        didSet {
            if let lm = layoutManager as? OrbitInlinePillLayoutManager {
                lm.isDark = isDarkAppearance
            }
        }
    }

    private struct MeasuredCacheSlot {
        let signature: Int
        let widthBucket: Int
        let size: CGSize
    }

    private static let maxMeasuredCacheSlots = 4
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredLinkRange: NSRange?
    private var appliedContentSignature: Int = 0
    private var measuredSizeCache: [MeasuredCacheSlot] = []

    override var acceptsFirstResponder: Bool { true }

    override var firstBaselineOffsetFromTop: CGFloat {
        guard let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 else {
            return super.firstBaselineOffsetFromTop
        }
        lm.ensureLayout(for: tc)
        let lineRect = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let font = textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            ?? NSFont.systemFont(ofSize: 15)
        return lineRect.minY + font.ascender
    }

    func applyAttributedContent(_ attributed: NSAttributedString, signature: Int, isDark: Bool) {
        isDarkAppearance = isDark
        guard appliedContentSignature != signature || textStorage?.string != attributed.string else {
            return
        }
        clearHoverLinkState()
        appliedContentSignature = signature
        measuredSizeCache.removeAll(keepingCapacity: true)
        textStorage?.setAttributedString(attributed)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// Measures tight glyph bounds for `targetWidth` with a 4-slot ring cache so SwiftUI's
    /// alternating `width: nil` (`10_000`) and finite `width` probes hit cache in O(1) without
    /// thrashing `NSLayoutManager.ensureLayout(for:)`.
    func measureTightSize(forWidth targetWidth: CGFloat, minHeight: CGFloat) -> CGSize {
        let widthBucket = Int((targetWidth * 2).rounded())
        if let cached = measuredSizeCache.first(where: {
            $0.signature == appliedContentSignature && $0.widthBucket == widthBucket
        }) {
            return CGSize(width: cached.size.width, height: max(minHeight, cached.size.height))
        }
        guard let lm = layoutManager, let tc = textContainer else {
            return CGSize(width: max(1, targetWidth), height: minHeight)
        }
        isMeasuringLayout = true
        defer {
            // Only restore container width and re-layout if the view already has a mounted frame
            // (`bounds.width > 1.0`) whose width actually differs from the probe width.
            if bounds.width > 1.0 && abs(tc.containerSize.width - bounds.width) > 0.5 {
                tc.containerSize = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
                lm.ensureLayout(for: tc)
                needsDisplay = true
            }
            isMeasuringLayout = false
        }
        let targetContainerWidth = max(1, targetWidth)
        if abs(tc.containerSize.width - targetContainerWidth) > 0.5 {
            tc.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)

        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else {
            return CGSize(width: 1, height: minHeight)
        }
        var maxLineX: CGFloat = 0
        var maxLineY: CGFloat = 0
        var glyphIdx = 0
        var effectiveRange = NSRange(location: 0, length: 0)
        while glyphIdx < glyphCount {
            let used = lm.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: &effectiveRange)
            maxLineX = max(maxLineX, used.maxX)
            maxLineY = max(maxLineY, used.maxY)
            let next = NSMaxRange(effectiveRange)
            if next <= glyphIdx { break }
            glyphIdx = next
        }
        let usedFallback = lm.usedRect(for: tc)
        let measured = CGSize(
            width: max(1, min(targetWidth, ceil(maxLineX) + 4)),
            height: max(minHeight, ceil(max(maxLineY, usedFallback.maxY)))
        )
        if measuredSizeCache.count >= Self.maxMeasuredCacheSlots {
            measuredSizeCache.removeFirst()
        }
        measuredSizeCache.append(
            MeasuredCacheSlot(
                signature: appliedContentSignature,
                widthBucket: widthBucket,
                size: measured
            )
        )
        return measured
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !isMeasuringLayout, newSize.width > 1.0, let container = textContainer else { return }
        if abs(container.containerSize.width - newSize.width) > 0.5 {
            container.containerSize = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager?.ensureLayout(for: container)
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if OrbitStageLiveScrollTracker.shared.isLiveScrolling(enclosing: self) {
            clearHoverLinkState()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverLinkState()
        super.mouseExited(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clearHoverLinkState()
        }
    }

    /// Resolves the exact link run under a view-local point (verifying the point lands inside
    /// the actual glyph bounding box so empty trailing line whitespace never false-triggers).
    func linkHit(at viewPoint: NSPoint) -> (range: NSRange, url: URL, kind: String, tooltip: String?)? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else {
            return nil
        }
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let glyphIdx = lm.glyphIndex(for: containerPoint, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        guard glyphIdx < lm.numberOfGlyphs else { return nil }

        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: tc)
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(containerPoint) else { return nil }

        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        guard charIdx < storage.length else { return nil }

        var effectiveRange = NSRange(location: 0, length: 0)
        guard let rawLink = storage.attribute(.link, at: charIdx, effectiveRange: &effectiveRange) else {
            return nil
        }
        let resolvedURL: URL? = (rawLink as? URL) ?? (rawLink as? String).flatMap { URL(string: $0) }
        guard let url = resolvedURL else { return nil }
        let kind = (storage.attribute(.orbitLinkKind, at: charIdx, effectiveRange: nil) as? String) ?? "prose"
        let tip = storage.attribute(.orbitLinkTooltip, at: charIdx, effectiveRange: nil) as? String
        return (effectiveRange, url, kind, tip)
    }

    private func updateHover(at viewPoint: NSPoint) {
        guard let hit = linkHit(at: viewPoint) else {
            clearHoverLinkState()
            return
        }
        if hoveredLinkRange == hit.range {
            NSCursor.pointingHand.set()
            return
        }
        clearHoverLinkState()
        hoveredLinkRange = hit.range

        let hoverColor: NSColor = isDarkAppearance
            ? .orbitHex(OrbitPalette.darkLinkHoverHex)
            : .orbitHex(OrbitPalette.lightLinkHoverHex)

        if let lm = layoutManager {
            var tempAttrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: hoverColor,
            ]
            if hit.kind == "prose" {
                tempAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                tempAttrs[.underlineColor] = hoverColor.withAlphaComponent(isDarkAppearance ? 0.82 : 0.76)
            } else if hit.kind == "agent" {
                tempAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                tempAttrs[.underlineColor] = hoverColor.withAlphaComponent(isDarkAppearance ? 0.84 : 0.80)
            }
            lm.addTemporaryAttributes(tempAttrs, forCharacterRange: hit.range)
            if let pillLM = lm as? OrbitInlinePillLayoutManager {
                pillLM.hoveredPillRange = (hit.kind == "code") ? hit.range : nil
            }
        }
        toolTip = hit.tooltip
        NSCursor.pointingHand.set()
        needsDisplay = true
    }

    func clearHoverLinkState() {
        if let prev = hoveredLinkRange, let lm = layoutManager {
            let safeLen = min(prev.length, max(0, (textStorage?.length ?? 0) - prev.location))
            if safeLen > 0 {
                let safeRange = NSRange(location: prev.location, length: safeLen)
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: safeRange)
                lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: safeRange)
                lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: safeRange)
            }
            if let pillLM = lm as? OrbitInlinePillLayoutManager {
                pillLM.hoveredPillRange = nil
            }
            hoveredLinkRange = nil
            needsDisplay = true
        }
        if toolTip != nil {
            toolTip = nil
        }
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = (link as? URL) ?? (link as? String).flatMap({ URL(string: $0) }),
           let onOpenURL {
            onOpenURL(url)
            return
        }
        super.clicked(onLink: link, at: charIndex)
    }
}

private struct OrbitMacInteractiveInlineTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    let signature: Int
    let isDark: Bool
    let textAlignment: TextAlignment
    let minLineHeight: CGFloat
    let onOpenURL: (URL) -> Void

    func makeNSView(context: Context) -> OrbitInlineLinkTextView {
        let storage = NSTextStorage()
        let layoutManager = OrbitInlinePillLayoutManager()
        layoutManager.isDark = isDark
        storage.addLayoutManager(layoutManager)

        let container = NSTextContainer(containerSize: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let tv = OrbitInlineLinkTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 24), textContainer: container)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.displaysLinkToolTips = false
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.onOpenURL = onOpenURL
        tv.applyAttributedContent(attributed, signature: signature, isDark: isDark)
        return tv
    }

    func updateNSView(_ nsView: OrbitInlineLinkTextView, context: Context) {
        nsView.onOpenURL = onOpenURL
        nsView.applyAttributedContent(attributed, signature: signature, isDark: isDark)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: OrbitInlineLinkTextView,
        context: Context
    ) -> CGSize? {
        if let w = proposal.width, w.isFinite {
            if w <= 1.0 {
                return CGSize(width: 1, height: minLineHeight)
            }
            let tight = nsView.measureTightSize(forWidth: w, minHeight: minLineHeight)
            return CGSize(
                width: textAlignment == .leading ? tight.width : w,
                height: tight.height
            )
        }
        return nsView.measureTightSize(forWidth: 10_000, minHeight: minLineHeight)
    }
}

struct OrbitMacRichInlineTextView: View, Equatable {
    let spans: [FfiInlineSpan]
    let baseSize: CGFloat
    let baseWeight: Font.Weight
    let codeSize: CGFloat
    let lineSpacing: CGFloat
    let foregroundColor: Color
    let palette: OrbitPalette
    let highlightQuery: String
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int
    var isStreamingTail: Bool = false
    var prefersAppKitInlineCodePills: Bool = false
    var textAlignment: TextAlignment = .leading

    @Environment(\.openURL) private var openURL
    @State private var mathSnapshotVersion: UInt64 = 0

    static func == (lhs: OrbitMacRichInlineTextView, rhs: OrbitMacRichInlineTextView) -> Bool {
        lhs.baseSize == rhs.baseSize
            && lhs.baseWeight == rhs.baseWeight
            && lhs.codeSize == rhs.codeSize
            && lhs.lineSpacing == rhs.lineSpacing
            && lhs.foregroundColor == rhs.foregroundColor
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && lhs.isStreamingTail == rhs.isStreamingTail
            && lhs.prefersAppKitInlineCodePills == rhs.prefersAppKitInlineCodePills
            && lhs.textAlignment == rhs.textAlignment
            && lhs.spans == rhs.spans
    }

    private enum InlineSegment {
        case spans([FfiInlineSpan])
        case math(latex: String, mathMl: String?, unicodeFallback: String?)
    }

    private var mightContainInlineMath: Bool {
        spans.contains { span in
            if span.mathMl?.isEmpty == false { return true }
            return !span.inlineCode && span.linkUrl == nil && span.text.contains("$")
        }
    }

    private static let atHandleDetectionRegex = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9._-])@([A-Za-z0-9][A-Za-z0-9._-]{1,63})"#
    )

    private static func hasMatchedAtMention(in text: String, matcher: OrbitSubagentNameMatcher) -> Bool {
        guard text.contains("@"), let regex = atHandleDetectionRegex else { return false }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, options: [], range: nsRange) {
            if match.range(at: 1).location != NSNotFound,
               let handleRange = Range(match.range(at: 1), in: text),
               matcher.matchExact(String(text[handleRange])) != nil {
                return true
            }
        }
        return false
    }

    /// Activates the native AppKit TextKit path ONLY when settled rich spans actually contain
    /// clickable hyperlinks, actual matched subagent mentions, or table inline-code pills.
    /// Plain prose paragraphs & bullets (even when the session has subagents or inline backticks)
    /// stay on pure `SwiftUI.Text`, eliminating 500–1,000+ `NSTextView` allocations and avoiding
    /// mid-stream `SwiftUI.Text -> NSTextView` swaps when `isStreamingTail` flips `true -> false`.
    private var shouldUseInteractiveAppKitText: Bool {
        Self.shouldUseInteractiveAppKitText(
            spans: spans,
            isStreamingTail: isStreamingTail,
            subagentMatcher: subagentMatcher,
            prefersAppKitInlineCodePills: prefersAppKitInlineCodePills
        )
    }

    static func shouldUseInteractiveAppKitText(
        spans: [FfiInlineSpan],
        isStreamingTail: Bool = false,
        subagentMatcher: OrbitSubagentNameMatcher?,
        prefersAppKitInlineCodePills: Bool = false
    ) -> Bool {
        guard !isStreamingTail else { return false }
        for span in spans {
            if prefersAppKitInlineCodePills && span.inlineCode {
                return true
            }
            if let link = span.linkUrl, !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            let text = (span.mathUnicode?.isEmpty == false ? span.mathUnicode : nil) ?? span.text
            guard !text.isEmpty else { continue }
            if !span.inlineCode && text.contains("agent://") {
                return true
            }
            if let matcher = subagentMatcher {
                if span.inlineCode {
                    if matcher.matchExact(text) != nil {
                        return true
                    }
                } else {
                    if Self.hasMatchedAtMention(in: text, matcher: matcher) {
                        return true
                    }
                    if matcher.splitText(text).contains(where: {
                        if case .subagent = $0 { return true }
                        return false
                    }) {
                        return true
                    }
                }
            }
        }
        return false
    }

    var body: some View {
        let parsedSegments: [InlineSegment]? = mightContainInlineMath ? buildSegmentsIfHasMath() : nil
        if let segments = parsedSegments {
            let _ = mathSnapshotVersion
            buildCombinedText(segments: segments)
                .lineSpacing(lineSpacing)
                .foregroundStyle(foregroundColor)
                .tint(palette.link)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .task(id: mathTaskKey(for: segments)) {
                    await populateInlineMathCache(for: segments)
                }
        } else if shouldUseInteractiveAppKitText {
            let nsColor = NSColor(foregroundColor)
            let inkTag = nsColor.hashValue
            let nsAttr = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
                from: spans,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize,
                lineSpacing: lineSpacing,
                textAlignment: textAlignment,
                baseInkNSColor: nsColor,
                inkTag: inkTag,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag
            )
            if nsAttr.length > 0 {
                let sig: Int = {
                    var h = Hasher()
                    h.combine(nsAttr.string)
                    h.combine(baseSize)
                    h.combine(codeSize)
                    h.combine(lineSpacing)
                    h.combine(palette.isDark)
                    h.combine(highlightQuery)
                    h.combine(subagentKeyTag)
                    h.combine(inkTag)
                    h.combine(textAlignment == .leading ? 0 : (textAlignment == .center ? 1 : 2))
                    return h.finalize()
                }()
                let nsWeight: NSFont.Weight = switch baseWeight {
                case .bold: .bold
                case .semibold: .semibold
                case .medium: .medium
                default: .regular
                }
                let firstBaseline = ceil(NSFont.systemFont(ofSize: baseSize, weight: nsWeight).ascender)
                OrbitMacInteractiveInlineTextView(
                    attributed: nsAttr,
                    signature: sig,
                    isDark: palette.isDark,
                    textAlignment: textAlignment,
                    minLineHeight: ceil(baseSize + 2),
                    onOpenURL: { url in
                        openURL(url)
                    }
                )
                .alignmentGuide(.firstTextBaseline) { _ in firstBaseline }
            }
        } else {
            let attr = OrbitMacStageMarkdownView.buildAttributedString(
                from: spans,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag,
                skipCacheWrite: isStreamingTail
            )
            if !attr.characters.isEmpty {
                Text(attr)
                    .lineSpacing(lineSpacing)
                    .foregroundStyle(foregroundColor)
                    .tint(palette.link)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func buildCombinedText(segments: [InlineSegment]) -> Text {
        var combined = Text("")
        for segment in segments {
            switch segment {
            case let .spans(chunk):
                let attr = OrbitMacStageMarkdownView.buildAttributedString(
                    from: chunk,
                    baseSize: baseSize,
                    baseWeight: baseWeight,
                    codeSize: codeSize,
                    isDark: palette.isDark,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    skipCacheWrite: isStreamingTail
                )
                combined = Text("\(combined)\(Text(attr))")

            case let .math(latex, _, unicodeFallback):
                if let cached = OrbitMathLatexRenderer.shared.peekCached(
                    latex: latex,
                    isDisplay: false,
                    isDark: palette.isDark,
                    fontSize: baseSize
                ) {
                    let offset = -max(1.5, (cached.logicalSize.height - baseSize) * 0.35)
                    let imgText = Text(Image(nsImage: cached.image)).baselineOffset(offset)
                    combined = Text("\(combined)\(imgText)")
                } else {
                    let fallback = (unicodeFallback?.isEmpty == false ? unicodeFallback : nil)
                        ?? OrbitMathLatexRenderer.latexToUnicodeFallback(latex)
                    var piece = AttributedString(fallback.isEmpty ? latex : fallback)
                    piece.font = .system(size: baseSize, weight: baseWeight, design: .serif).italic()
                    combined = Text("\(combined)\(Text(piece))")
                }
            }
        }
        return combined
    }

    /// Single-pass segment builder returning `nil` if no real math segments exist (avoids double regex scan).
    private func buildSegmentsIfHasMath() -> [InlineSegment]? {
        var out: [InlineSegment] = []
        var buffer: [FfiInlineSpan] = []
        var foundMath = false

        func flushBuffer() {
            if !buffer.isEmpty {
                out.append(.spans(buffer))
                buffer.removeAll(keepingCapacity: true)
            }
        }

        for span in spans {
            if let mml = span.mathMl, !mml.isEmpty {
                flushBuffer()
                out.append(.math(latex: span.text, mathMl: mml, unicodeFallback: span.mathUnicode))
                foundMath = true
                continue
            }
            if !span.inlineCode && span.linkUrl == nil && span.text.contains("$") {
                let parts = Self.splitInlineDollarMath(span.text)
                if parts.contains(where: { $0.isMath }) {
                    foundMath = true
                    for part in parts {
                        if part.isMath {
                            flushBuffer()
                            out.append(.math(latex: part.text, mathMl: nil, unicodeFallback: nil))
                        } else if !part.text.isEmpty {
                            var sub = span
                            sub.text = part.text
                            buffer.append(sub)
                        }
                    }
                    continue
                }
            }
            buffer.append(span)
        }
        guard foundMath else { return nil }
        flushBuffer()
        return out
    }

    private func mathTaskKey(for segments: [InlineSegment]) -> String {
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(Int((baseSize * 10).rounded()))
        hasher.combine(isStreamingTail)
        for seg in segments {
            if case let .math(latex, _, _) = seg {
                hasher.combine(latex)
            }
        }
        return String(hasher.finalize())
    }

    private func populateInlineMathCache(for segments: [InlineSegment]) async {
        if isStreamingTail {
            do {
                try await Task.sleep(nanoseconds: 280_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }
        var didUpdate = false
        for seg in segments {
            guard !Task.isCancelled else { return }
            if case let .math(latex, mathMl, _) = seg {
                if OrbitMathLatexRenderer.shared.peekCached(
                    latex: latex,
                    isDisplay: false,
                    isDark: palette.isDark,
                    fontSize: baseSize
                ) == nil {
                    if await OrbitMathLatexRenderer.shared.render(
                        latex: latex,
                        mathMl: mathMl,
                        isDisplay: false,
                        isDark: palette.isDark,
                        fontSize: baseSize
                    ) != nil {
                        didUpdate = true
                    }
                }
            }
        }
        if didUpdate && !Task.isCancelled {
            mathSnapshotVersion &+= 1
        }
    }

    /// Rejects shell env vars (`$HOME/$USER`), currency ranges (`$10-$20`), and escaped dollars (`\$`),
    /// while matching genuine inline LaTeX (`$x^2 + y^2$`, `$\alpha_i$`, `$x$的平方`).
    private static let inlineDollarRegex = try? NSRegularExpression(
        pattern: #"(?<![\\A-Za-z0-9_])\$(?!\s|\$)([^\n$]+?)(?<!\s|\\)\$(?![\$A-Za-z0-9_])"#
    )

    private static func isPlausibleInlineMath(_ inner: String) -> Bool {
        let trimmed = inner.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return false }
        // Reject currency amounts like `$100` / `$1,200.50` / `$50%` unless they contain math syntax.
        if let first = trimmed.first, first.isNumber {
            let hasMathSyntax = trimmed.contains { ch in
                ch == "\\" || ch == "^" || ch == "_" || ch == "=" || ch == "<" || ch == ">"
                    || ch == "+" || ch == "*" || ch == "/" || ch == "(" || ch == ")" || ch == "{"
                    || ch == "}"
            }
            if !hasMathSyntax {
                return false
            }
        }
        return true
    }

    static func splitInlineDollarMath(_ text: String) -> [(text: String, isMath: Bool)] {
        guard let regex = inlineDollarRegex else { return [(text, false)] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return [(text, false)] }

        var parts: [(String, Bool)] = []
        var cursor = text.startIndex
        var matchedAny = false
        for match in matches {
            guard let fullRange = Range(match.range, in: text),
                  let innerRange = Range(match.range(at: 1), in: text),
                  fullRange.lowerBound >= cursor else {
                continue
            }
            let inner = String(text[innerRange])
            guard isPlausibleInlineMath(inner) else { continue }
            if fullRange.lowerBound > cursor {
                parts.append((String(text[cursor..<fullRange.lowerBound]), false))
            }
            parts.append((inner, true))
            cursor = fullRange.upperBound
            matchedAny = true
        }
        guard matchedAny else { return [(text, false)] }
        if cursor < text.endIndex {
            parts.append((String(text[cursor..<text.endIndex]), false))
        }
        return parts
    }
}

// MARK: - Native Inline Image / PDF Attachment Preview Card

private struct OrbitMacStageInlineMediaCard: View {
    let pathOrUrl: String
    let alt: String
    let mediaKind: String
    let palette: OrbitPalette
    let router: OrbitMacStageActionRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var didFailLoading: Bool = false
    @State private var didFinishResolving: Bool = false
    @State private var isHovered: Bool = false
    @State private var retryNonce: UInt64 = 0

    private var modality: OrbitMacMediaModality {
        OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: pathOrUrl)
    }

    private var displayTitle: String {
        if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return alt
        }
        let name = (pathOrUrl as NSString).lastPathComponent
        return name.isEmpty ? pathOrUrl : name
    }

    private var captionText: String? {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlt.isEmpty else { return nil }
        let fileName = (pathOrUrl as NSString).lastPathComponent
        return trimmedAlt == fileName ? nil : trimmedAlt
    }

    var body: some View {
        Group {
            if modality == .image, let loadedImage {
                VStack(alignment: .leading, spacing: 5) {
                    ZStack(alignment: .topTrailing) {
                        Button {
                            router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                        } label: {
                            Image(nsImage: loadedImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 460, maxHeight: 280)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.fmt("Preview %@", displayTitle))

                        HStack(spacing: 4) {
                            Button {
                                router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.fgPrimary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Expand"))
                        }
                        .padding(3)
                        .orbitLiquidGlassSurface(cornerRadius: 8, interactive: true)
                        .padding(8)
                        .opacity(isHovered ? 1.0 : 0.0)
                        .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
                    }
                    .onHover { hovering in
                        isHovered = hovering
                    }

                    if let captionText {
                        Text(captionText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                }
            } else if modality == .image && didFailLoading {
                imageFailureCard
            } else if modality == .image && !didFinishResolving {
                imageLoadingPlaceholder
            } else {
                attachmentCardFallback
            }
        }
        .task(id: "\(pathOrUrl)::\(retryNonce)") {
            guard modality == .image else { return }
            didFailLoading = false
            didFinishResolving = false
            let resolvedURL: URL?
            if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pathOrUrl) {
                resolvedURL = direct
            } else if let onResolveMediaURL = router.onResolveMediaURL {
                resolvedURL = await onResolveMediaURL(pathOrUrl)
            } else if let store = router.resolvedStore {
                resolvedURL = await store.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            } else {
                resolvedURL = nil
            }
            guard !Task.isCancelled else { return }
            guard let resolvedURL else {
                loadedImage = nil
                didFinishResolving = true
                return
            }
            let previewURL = OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 1280, quality: 82) ?? resolvedURL
            if let cached = OrbitStageImageCache.shared.cachedImage(for: previewURL, maxPixelDimension: 1024) {
                loadedImage = cached
                didFinishResolving = true
                return
            }
            let image = await OrbitStageImageCache.shared.loadImage(url: previewURL, maxPixelDimension: 1024)
            guard !Task.isCancelled else { return }
            loadedImage = image
            didFailLoading = (image == nil)
            didFinishResolving = true
        }
    }

    private var imageLoadingPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .quaternarySystemFill))
            .frame(width: 220, height: 140)
            .overlay(ProgressView().controlSize(.small))
    }

    private var imageFailureCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 14))
                .foregroundStyle(palette.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(OrbitL10n.tr("Image failed to load"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }
            Spacer(minLength: 8)
            Button(OrbitL10n.tr("Retry")) {
                retryNonce &+= 1
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 420, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        )
    }

    private var attachmentCardFallback: some View {
        Button {
            router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: modalityIcon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)
                    Text(pathOrUrl)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(modality.badgeLabel)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: 420, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    private var modalityIcon: String {
        switch modality {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .pdf: return "doc.richtext"
        case .unknown: return "doc"
        }
    }
}
