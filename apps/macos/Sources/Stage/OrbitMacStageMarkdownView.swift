import AppKit
import SwiftUI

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
    var onOpenFileAtLine: ((String, Int?, Int?, Int?) -> Void)?
    var onOpenBrowser: ((String) -> Void)?
    var onOpenArtifact: ((OrbitParsedInlineArtifactDirective) -> Void)?
    var onRunCodeInTerminal: ((String, Bool) -> Void)?
    var onCiteMediaTimestamp: ((String, Double) -> Void)?
    var onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)?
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
        onOpenFileAtLine: ((String, Int?, Int?, Int?) -> Void)? = nil,
        onOpenBrowser: ((String) -> Void)? = nil,
        onOpenArtifact: ((OrbitParsedInlineArtifactDirective) -> Void)? = nil,
        onRunCodeInTerminal: ((String, Bool) -> Void)? = nil,
        onCiteMediaTimestamp: ((String, Double) -> Void)? = nil,
        onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)? = nil,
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
        self.onOpenFileAtLine = onOpenFileAtLine
        self.onOpenBrowser = onOpenBrowser
        self.onOpenArtifact = onOpenArtifact
        self.onRunCodeInTerminal = onRunCodeInTerminal
        self.onCiteMediaTimestamp = onCiteMediaTimestamp
        self.onRenderDiagram = onRenderDiagram
        self.subagentMatcher = subagentMatcher
    }

    var resolvedStore: OrbitMacAppStore? {
        store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
    }
}

// MARK: - Persistent Code Block Expand/Collapse State (256-Entry LRU Surviving Recycling)

@MainActor
final class OrbitStageCodeBlockExpansionStore {
    static let shared = OrbitStageCodeBlockExpansionStore(capacity: 256)

    private let capacity: Int
    private var values: [String: Bool] = [:]
    private var order: [String] = []

    init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    func value(for key: String) -> Bool? {
        guard let hit = values[key] else { return nil }
        if let idx = order.firstIndex(of: key), idx + 1 < order.count {
            order.remove(at: idx)
            order.append(key)
        }
        return hit
    }

    func set(_ expanded: Bool, for key: String) {
        if values[key] != nil {
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
        } else if values.count >= capacity, !order.isEmpty {
            let oldest = order.removeFirst()
            values.removeValue(forKey: oldest)
        }
        order.append(key)
        values[key] = expanded
    }

    func clear() {
        values.removeAll()
        order.removeAll()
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
        let rawCode: String
        let lineCount: Int
        let lines: [FfiHighlightedLine]?
        let attributed: AttributedString
        init(rawCode: String, lineCount: Int, lines: [FfiHighlightedLine]?, attributed: AttributedString) {
            self.rawCode = rawCode
            self.lineCount = lineCount
            self.lines = lines
            self.attributed = attributed
        }
    }

    private static let spansCache: NSCache<NSString, SpansCacheEntry> = {
        let c = NSCache<NSString, SpansCacheEntry>()
        c.countLimit = 1_500
        return c
    }()

    private static let plainCache: NSCache<NSString, PlainCacheEntry> = {
        let c = NSCache<NSString, PlainCacheEntry>()
        c.countLimit = 512
        return c
    }()

    private static let codeCache: NSCache<NSString, CodeCacheEntry> = {
        let c = NSCache<NSString, CodeCacheEntry>()
        c.countLimit = 384
        return c
    }()

    private static var monoFontsByKey: [Int: NSFont] = [:]
    private static var cachedSubagentMatcherKey: Int = 0
    private static var cachedSubagentMatcher: OrbitSubagentNameMatcher?
    private static var focusNonceCounter: UInt64 = 1

    static func nextFocusNonce() -> UInt64 {
        focusNonceCounter &+= 1
        return max(1, focusNonceCounter)
    }

    static func clearAll() {
        spansCache.removeAllObjects()
        plainCache.removeAllObjects()
        codeCache.removeAllObjects()
        cachedSubagentMatcherKey = 0
        cachedSubagentMatcher = nil
        OrbitMacDiagramCache.shared.clear()
        OrbitMathLatexRenderer.shared.clearCache()
        OrbitStageCodeBlockExpansionStore.shared.clear()
    }

    static func monospacedFont(size: CGFloat, bold: Bool, italic: Bool) -> NSFont {
        let key = Int((size * 10).rounded()) * 4 + (bold ? 2 : 0) + (italic ? 1 : 0)
        if let existing = monoFontsByKey[key] {
            return existing
        }
        var font = NSFont.monospacedSystemFont(ofSize: size, weight: bold ? .semibold : .regular)
        if italic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        if monoFontsByKey.count > 64 {
            monoFontsByKey.removeAll(keepingCapacity: true)
        }
        monoFontsByKey[key] = font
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
        if key == cachedSubagentMatcherKey, let cached = cachedSubagentMatcher {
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
        let matcher = OrbitSubagentTreeLogic.buildSubagentNameMatcher(subagents: nodes)
        cachedSubagentMatcherKey = key
        cachedSubagentMatcher = matcher
        return (matcher, matcher != nil ? key : 0)
    }

    static func cachedSpans(
        spans: [FfiInlineSpan],
        baseSize: CGFloat,
        weightTag: Int,
        codeSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int = 0,
        build: () -> AttributedString
    ) -> AttributedString {
        let key = "\(spans.hashValue):\(spans.count):\(Int((baseSize * 10).rounded())):\(weightTag):\(Int((codeSize * 10).rounded())):\(isDark ? 1 : 0):\(subagentKeyTag):\(highlightQuery)" as NSString
        if let hit = spansCache.object(forKey: key), hit.spans == spans {
            return hit.attributed
        }
        let built = build()
        spansCache.setObject(SpansCacheEntry(spans: spans, attributed: built), forKey: key)
        return built
    }

    static func cachedPlain(
        text: String,
        fontSize: CGFloat,
        highlightQuery: String,
        build: () -> AttributedString
    ) -> AttributedString {
        let key = "\(text.hashValue):\(text.utf8.count):\(Int((fontSize * 10).rounded())):\(highlightQuery)" as NSString
        if let hit = plainCache.object(forKey: key), hit.text == text {
            return hit.attributed
        }
        let built = build()
        plainCache.setObject(PlainCacheEntry(text: text, attributed: built), forKey: key)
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
        build: () -> AttributedString
    ) -> AttributedString {
        let unhashedTag = contentHash.isEmpty ? ":\(lines.hashValue)" : ""
        let key = "\(contentHash)\(unhashedTag):\(rawCode.utf8.count):\(lineCount):\(Int((codeFontSize * 10).rounded())):\(isDark ? 1 : 0):\(highlightQuery)" as NSString
        if let hit = codeCache.object(forKey: key),
           hit.rawCode == rawCode,
           hit.lineCount == lineCount,
           (!contentHash.isEmpty || hit.lines == lines) {
            return hit.attributed
        }
        let built = build()
        codeCache.setObject(
            CodeCacheEntry(
                rawCode: rawCode,
                lineCount: lineCount,
                lines: contentHash.isEmpty ? lines : nil,
                attributed: built
            ),
            forKey: key
        )
        return built
    }
}

// MARK: - Shared Native Stage Copy Button (Borderless macOS HIG Icon Button)

struct OrbitMacStageCopyButton: View {
    let text: String
    var label: String = OrbitL10n.tr("Copy")
    var showTextLabel: Bool = false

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
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11.5, weight: .medium))
                if showTextLabel {
                    Text(copied ? OrbitL10n.tr("Copied") : label)
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .foregroundStyle(
                copied
                    ? Color(nsColor: .systemGreen)
                    : (isHovered ? Color(nsColor: .labelColor) : Color(nsColor: .secondaryLabelColor))
            )
            .padding(.horizontal, showTextLabel ? 4 : 2)
            .frame(minWidth: 20, minHeight: 20)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
    var highlightQuery: String = ""
    let router: OrbitMacStageActionRouter

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.orbitPalette) private var environmentPalette

    static func == (lhs: OrbitMacStageMarkdownView, rhs: OrbitMacStageMarkdownView) -> Bool {
        lhs.router === rhs.router
            && lhs.compact == rhs.compact
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.density == rhs.density
            && lhs.fallbackText == rhs.fallbackText
            && lhs.blocks == rhs.blocks
    }

    private var baseFontSize: CGFloat {
        compact ? max(12.5, density.readingFontSize - 1.5) : density.readingFontSize
    }

    private var codeFontSize: CGFloat {
        compact ? max(11, density.codeFontSize - 1.0) : density.codeFontSize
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
            return (explicit, 1)
        }
        if let entries = router.resolvedStore?.activeStageStore?.insights?.subagents, !entries.isEmpty {
            return OrbitStageMarkdownCache.subagentMatcher(for: entries)
        }
        return (nil, 0)
    }

    private var extractedInlineDirectives: [OrbitParsedInlineArtifactDirective] {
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

        VStack(alignment: .leading, spacing: compact ? 6 : 10) {
            if blocks.isEmpty {
                fallbackProseView(palette: palette)
            } else {
                ForEach(blocks.indices, id: \.self) { idx in
                    blockView(
                        blocks[idx],
                        palette: palette,
                        subagentMatcher: subagentLookup.matcher,
                        subagentKeyTag: subagentLookup.tag
                    )
                }
            }

            if !directives.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(directives.indices, id: \.self) { idx in
                        inlineDirectiveView(directives[idx], palette: palette)
                    }
                }
                .padding(.top, 2)
            }
        }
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

        switch parsed {
        case let .file(rawPath, startLine, endLine, column):
            let resolvedPath = resolveWorkspaceFilePath(rawPath)
            if let onOpenFileAtLine = router.onOpenFileAtLine {
                onOpenFileAtLine(resolvedPath, startLine, endLine, column)
                return
            }
            if let store = router.resolvedStore, let scope = store.activeScope {
                let title = OrbitPathLogic.basename(resolvedPath)
                let tab = OrbitSidePanelTab(
                    id: "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(resolvedPath)",
                    kind: .fileViewer,
                    title: title.isEmpty ? resolvedPath : title,
                    targetId: resolvedPath,
                    focusLine: startLine,
                    focusEndLine: endLine,
                    focusColumn: column,
                    focusNonce: OrbitStageMarkdownCache.nextFocusNonce()
                )
                store.sidePanel.openTab(tab, in: scope)
                Task { @MainActor in
                    await store.loadFilePreview(path: resolvedPath)
                }
                return
            }
            router.onOpenFile(resolvedPath)

        case let .browser(browserURL):
            if let onOpenBrowser = router.onOpenBrowser {
                onOpenBrowser(browserURL)
                return
            }
            if let store = router.resolvedStore, store.activeScope != nil {
                let host = URL(string: browserURL)?.host ?? browserURL
                store.openInspectorTab(.browser, title: host, targetId: browserURL)
                return
            }
            router.onOpenLink(browserURL)

        case let .external(externalURL):
            router.onOpenLink(externalURL)

        case .anchor:
            router.onOpenLink(trimmed)
        }
    }

    private func resolveWorkspaceFilePath(_ rawPath: String) -> String {
        guard let store = router.resolvedStore else { return rawPath }
        let normalized = OrbitLinkTargetParser.normalizeWorkspacePathCandidate(rawPath, cwd: store.activeCwd)
        if let unique = OrbitLinkTargetParser.resolveUniqueWorkspaceFileSuffix(
            candidate: normalized,
            workspaceFiles: store.activeWorkspaceFiles
        ) {
            return unique
        }
        return normalized
    }

    @ViewBuilder
    private func inlineDirectiveView(
        _ directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette
    ) -> some View {
        // Distinguish `<agent-embed uri="agent://..." />` subagent cards from artifact cards.
        if let subagentTarget = Self.subagentTarget(from: directive) {
            Button {
                router.onOpenSubagent(subagentTarget.agentId, subagentTarget.title)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "person.2.wave.2")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 28, height: 28)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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
            .buttonStyle(.plain)
            .help(OrbitL10n.fmt("Inspect subagent %@", subagentTarget.title))
        } else {
            OrbitMacInlineArtifactCard(
                optionalStore: router.resolvedStore,
                directive: directive,
                palette: palette,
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
                    palette: palette
                )
            } else {
                let attributed = Self.highlightedPlainAttributedString(
                    stripped,
                    fontSize: baseFontSize,
                    highlightQuery: highlightQuery
                )
                Text(attributed)
                    .lineSpacing(compact ? 3 : 4.5)
                    .foregroundStyle(Color(nsColor: .labelColor))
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
        subagentKeyTag: Int
    ) -> some View {
        switch block {
        case let .heading(level, spans):
            let scale: CGFloat = switch level {
            case 1: 1.36
            case 2: 1.20
            case 3: 1.08
            default: 1.0
            }
            let size = (baseFontSize * scale).rounded(.toNearestOrAwayFromZero)
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            OrbitMacRichInlineTextView(
                spans: cleaned,
                baseSize: size,
                baseWeight: .semibold,
                codeSize: codeFontSize,
                lineSpacing: 3,
                foregroundColor: Color(nsColor: .labelColor),
                palette: palette,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag
            )
            .padding(.top, level <= 2 ? 6 : 3)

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
                    palette: palette
                )
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if !cleaned.isEmpty {
                        OrbitMacRichInlineTextView(
                            spans: cleaned,
                            baseSize: baseFontSize,
                            baseWeight: .regular,
                            codeSize: codeFontSize,
                            lineSpacing: compact ? 3 : 4.5,
                            foregroundColor: Color(nsColor: .labelColor),
                            palette: palette,
                            highlightQuery: highlightQuery,
                            subagentMatcher: subagentMatcher,
                            subagentKeyTag: subagentKeyTag
                        )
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
            let indent = CGFloat(min(depth, 4)) * 16
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                listMarkerView(ordered: ordered, index: index, checked: checked, depth: depth)
                    .frame(minWidth: ordered ? 18 : 12, alignment: ordered ? .trailing : .center)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: compact ? 3 : 4,
                    foregroundColor: Color(nsColor: .labelColor),
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag
                )
            }
            .padding(.leading, indent)

        case let .blockQuote(spans):
            let cleaned = Self.sanitizeDirectiveSpans(spans)
            HStack(alignment: .top, spacing: 10) {
                Capsule(style: .continuous)
                    .fill(Color(nsColor: .separatorColor))
                    .frame(width: 2.5)
                    .padding(.vertical, 2)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: compact ? 3 : 4,
                    foregroundColor: Color(nsColor: .secondaryLabelColor),
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag
                )
            }
            .padding(.vertical, 2)

        case .horizontalRule:
            Rectangle()
                .fill(Color(nsColor: .separatorColor))
                .frame(height: 0.5)
                .padding(.vertical, 6)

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
                    onRenderDiagram: router.onRenderDiagram
                )
            } else {
                OrbitMacStageCodeBlockView(
                    language: effectiveLanguage,
                    rawCode: rawCode,
                    lines: lines,
                    contentHash: contentHash,
                    codeFontSize: codeFontSize,
                    isDark: palette.isDark,
                    highlightQuery: highlightQuery,
                    compact: compact,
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
                unicodeFallback: unicodeFallback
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
    private func listMarkerView(ordered: Bool, index: UInt32, checked: Bool?, depth: UInt8) -> some View {
        if let checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: max(11, baseFontSize - 2), weight: .regular))
                .foregroundStyle(checked ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
        } else if ordered {
            Text("\(index).")
                .font(.system(size: baseFontSize - 0.5, weight: .regular).monospacedDigit())
                .foregroundStyle(Color(nsColor: .secondaryLabelColor))
        } else {
            let bullets = ["•", "◦", "▪"]
            Text(bullets[Int(depth) % bullets.count])
                .font(.system(size: baseFontSize, weight: .semibold))
                .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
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
        subagentKeyTag: Int = 0
    ) -> AttributedString {
        let weightTag = (baseWeight == .semibold || baseWeight == .bold) ? 1 : 0
        return OrbitStageMarkdownCache.cachedSpans(
            spans: spans,
            baseSize: baseSize,
            weightTag: weightTag,
            codeSize: codeSize,
            isDark: isDark,
            highlightQuery: highlightQuery,
            subagentKeyTag: subagentKeyTag
        ) {
            var result = AttributedString()
            for span in spans {
                let text = (span.mathUnicode?.isEmpty == false ? span.mathUnicode : nil) ?? span.text
                guard !text.isEmpty else { continue }

                if let rawLink = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLink.isEmpty {
                    var piece = styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: baseWeight,
                        codeSize: codeSize
                    )
                    piece.foregroundColor = Color(nsColor: .linkColor)
                    if let subagent = parseAgentScheme(rawLink) {
                        piece.underlineStyle = .single
                        if let url = encodeSubagentLinkURL(agentId: subagent.agentId, title: text.isEmpty ? subagent.title : text) {
                            piece.link = url
                        }
                    } else if let url = encodeOrbitLinkURL(rawLink) {
                        piece.link = url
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
                        codeSize: codeSize
                    )
                    if let matchedNode = subagentMatcher?.matchExact(text) {
                        let targetId = matchedNode.childAgentId ?? matchedNode.key
                        piece.foregroundColor = Color(nsColor: .linkColor)
                        piece.underlineStyle = .single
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
        codeSize: CGFloat
    ) -> AttributedString {
        var piece = AttributedString(text)
        if span.inlineCode {
            piece.font = .system(size: codeSize, weight: span.bold ? .semibold : .regular, design: .monospaced)
            piece.backgroundColor = Color(nsColor: .quaternarySystemFill)
        } else if span.mathMl?.isEmpty == false || span.mathUnicode?.isEmpty == false {
            piece.font = .system(size: baseSize, weight: baseWeight, design: .serif).italic()
        } else {
            var font = Font.system(size: baseSize, weight: span.bold ? .semibold : baseWeight)
            if span.italic {
                font = font.italic()
            }
            piece.font = font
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
                                subagentMatcher: subagentMatcher,
                                into: &result
                            )
                        }
                        var linkPiece = styledSpanPiece(
                            text: token,
                            span: span,
                            baseSize: baseSize,
                            baseWeight: .medium,
                            codeSize: codeSize
                        )
                        linkPiece.foregroundColor = Color(nsColor: .linkColor)
                        linkPiece.underlineStyle = .single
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
        subagentMatcher: OrbitSubagentNameMatcher?,
        into result: inout AttributedString
    ) {
        guard let subagentMatcher else {
            result.append(styledSpanPiece(
                text: text,
                span: span,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize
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
                    codeSize: codeSize
                ))
            case let .subagent(matchedText, node):
                var linkPiece = styledSpanPiece(
                    text: matchedText,
                    span: span,
                    baseSize: baseSize,
                    baseWeight: .medium,
                    codeSize: codeSize
                )
                linkPiece.foregroundColor = Color(nsColor: .linkColor)
                linkPiece.underlineStyle = .single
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
        highlightQuery: String
    ) -> AttributedString {
        OrbitStageMarkdownCache.cachedPlain(
            text: text,
            fontSize: fontSize,
            highlightQuery: highlightQuery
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
        guard !spans.isEmpty, spans.allSatisfy({ !$0.inlineCode && $0.linkUrl == nil && $0.mathMl == nil }) else {
            return nil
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

// MARK: - Inline Rich Text with Native WebKit MathML Image Embedding (`$...$`)

private struct OrbitMacRichInlineTextView: View {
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

    @State private var mathSnapshotVersion: UInt64 = 0

    private enum InlineSegment {
        case spans([FfiInlineSpan])
        case math(latex: String, mathMl: String?, unicodeFallback: String?)
    }

    private var hasInlineMath: Bool {
        spans.contains { span in
            if span.mathMl?.isEmpty == false { return true }
            if !span.inlineCode && span.linkUrl == nil && span.text.contains("$") {
                return Self.containsInlineDollarMath(span.text)
            }
            return false
        }
    }

    var body: some View {
        if !hasInlineMath {
            let attr = OrbitMacStageMarkdownView.buildAttributedString(
                from: spans,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag
            )
            if !attr.characters.isEmpty {
                Text(attr)
                    .lineSpacing(lineSpacing)
                    .foregroundStyle(foregroundColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        } else {
            let segments = buildSegments()
            let _ = mathSnapshotVersion
            buildCombinedText(segments: segments)
                .lineSpacing(lineSpacing)
                .foregroundStyle(foregroundColor)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .task(id: mathTaskKey(for: segments)) {
                    await populateInlineMathCache(for: segments)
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
                    subagentKeyTag: subagentKeyTag
                )
                combined = combined + Text(attr)

            case let .math(latex, _, unicodeFallback):
                if let cached = OrbitMathLatexRenderer.shared.cached(
                    latex: latex,
                    isDisplay: false,
                    isDark: palette.isDark,
                    fontSize: baseSize
                ) {
                    let offset = -max(1.5, (cached.logicalSize.height - baseSize) * 0.35)
                    combined = combined + Text(Image(nsImage: cached.image)).baselineOffset(offset)
                } else {
                    let fallback = (unicodeFallback?.isEmpty == false ? unicodeFallback : nil)
                        ?? OrbitMathLatexRenderer.latexToUnicodeFallback(latex)
                    var piece = AttributedString(fallback.isEmpty ? latex : fallback)
                    piece.font = .system(size: baseSize, weight: baseWeight, design: .serif).italic()
                    combined = combined + Text(piece)
                }
            }
        }
        return combined
    }

    private func buildSegments() -> [InlineSegment] {
        var out: [InlineSegment] = []
        var buffer: [FfiInlineSpan] = []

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
                continue
            }
            if !span.inlineCode && span.linkUrl == nil && span.text.contains("$") {
                let parts = Self.splitInlineDollarMath(span.text)
                if parts.count > 1 || (parts.count == 1 && parts[0].isMath) {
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
        flushBuffer()
        return out
    }

    private func mathTaskKey(for segments: [InlineSegment]) -> String {
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(Int((baseSize * 10).rounded()))
        for seg in segments {
            if case let .math(latex, _, _) = seg {
                hasher.combine(latex)
            }
        }
        return String(hasher.finalize())
    }

    private func populateInlineMathCache(for segments: [InlineSegment]) async {
        var didUpdate = false
        for seg in segments {
            guard !Task.isCancelled else { return }
            if case let .math(latex, mathMl, _) = seg {
                if OrbitMathLatexRenderer.shared.cached(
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

    private static let inlineDollarRegex = try? NSRegularExpression(
        pattern: #"(?<!\\)\$(?!\s|\$)([^\n$]+?)(?<!\s|\\)\$(?!\$)"#
    )

    private static func containsInlineDollarMath(_ text: String) -> Bool {
        guard let regex = inlineDollarRegex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func splitInlineDollarMath(_ text: String) -> [(text: String, isMath: Bool)] {
        guard let regex = inlineDollarRegex else { return [(text, false)] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return [(text, false)] }

        var parts: [(String, Bool)] = []
        var cursor = text.startIndex
        for match in matches {
            guard let fullRange = Range(match.range, in: text),
                  let innerRange = Range(match.range(at: 1), in: text),
                  fullRange.lowerBound >= cursor else {
                continue
            }
            if fullRange.lowerBound > cursor {
                parts.append((String(text[cursor..<fullRange.lowerBound]), false))
            }
            parts.append((String(text[innerRange]), true))
            cursor = fullRange.upperBound
        }
        if cursor < text.endIndex {
            parts.append((String(text[cursor..<text.endIndex]), false))
        }
        return parts
    }
}

// MARK: - Native Syntax-Highlighted Code Block (Line Numbers, >12L Collapse, Wrap, Run/Paste in Terminal)

private struct OrbitMacStageCodeBlockView: View, Equatable {
    static let collapseThreshold: Int = 12
    static let collapsedVisibleLines: Int = 12

    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    let contentHash: String
    let codeFontSize: CGFloat
    let isDark: Bool
    let highlightQuery: String
    let compact: Bool
    let router: OrbitMacStageActionRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wrapLines: Bool = false
    @State private var showLineNumbers: Bool
    @State private var userExpandedOverride: Bool?
    @State private var terminalFeedback: String?
    @State private var feedbackResetTask: Task<Void, Never>?

    init(
        language: String,
        rawCode: String,
        lines: [FfiHighlightedLine],
        contentHash: String,
        codeFontSize: CGFloat,
        isDark: Bool,
        highlightQuery: String,
        compact: Bool = false,
        router: OrbitMacStageActionRouter
    ) {
        self.language = language
        self.rawCode = rawCode
        self.lines = lines
        self.contentHash = contentHash
        self.codeFontSize = codeFontSize
        self.isDark = isDark
        self.highlightQuery = highlightQuery
        self.compact = compact
        self.router = router

        let count = Self.computeLineCount(rawCode: rawCode, lines: lines)
        _showLineNumbers = State(initialValue: count > 2)
        let key = Self.expansionStorageKey(contentHash: contentHash, language: language, rawCode: rawCode)
        _userExpandedOverride = State(initialValue: OrbitStageCodeBlockExpansionStore.shared.value(for: key))
    }

    static func == (lhs: OrbitMacStageCodeBlockView, rhs: OrbitMacStageCodeBlockView) -> Bool {
        lhs.router === rhs.router
            && lhs.contentHash == rhs.contentHash
            && lhs.language == rhs.language
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.isDark == rhs.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.compact == rhs.compact
            && lhs.lines.count == rhs.lines.count
            && lhs.rawCode == rhs.rawCode
            && (!lhs.contentHash.isEmpty || lhs.lines == rhs.lines)
    }

    private static func computeLineCount(rawCode: String, lines: [FfiHighlightedLine]) -> Int {
        if !lines.isEmpty {
            return lines.count
        }
        guard !rawCode.isEmpty else { return 0 }
        let trimmedTrailingNewline = rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode
        return trimmedTrailingNewline.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    private static func expansionStorageKey(contentHash: String, language: String, rawCode: String) -> String {
        if !contentHash.isEmpty {
            return "code::\(contentHash)"
        }
        return "code::\(language)::\(rawCode.hashValue)::\(rawCode.utf8.count)"
    }

    private var expansionKey: String {
        Self.expansionStorageKey(contentHash: contentHash, language: language, rawCode: rawCode)
    }

    private var totalLineCount: Int {
        Self.computeLineCount(rawCode: rawCode, lines: lines)
    }

    private var isCollapsible: Bool {
        totalLineCount > Self.collapseThreshold
    }

    private var hasSearchMatchInHiddenTail: Bool {
        let needle = highlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, isCollapsible else { return false }
        let rawLines = rawCode.split(separator: "\n", omittingEmptySubsequences: false)
        guard rawLines.count > Self.collapsedVisibleLines else { return false }
        for idx in Self.collapsedVisibleLines..<rawLines.count {
            if rawLines[idx].range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    private var isEffectivelyExpanded: Bool {
        if !isCollapsible { return true }
        if let explicit = userExpandedOverride { return explicit }
        return hasSearchMatchInHiddenTail
    }

    private var visibleLineCount: Int {
        isEffectivelyExpanded ? totalLineCount : min(totalLineCount, Self.collapsedVisibleLines)
    }

    private var hiddenLineCount: Int {
        max(0, totalLineCount - visibleLineCount)
    }

    private var displayLanguage: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? OrbitL10n.tr("Code") : trimmed
    }

    private var runnableSnippet: OrbitRunnableShellSnippet {
        OrbitStageParityLogic.classifyRunnableShellSnippet(language: language, rawCode: rawCode)
    }

    private var gutterDigitWidth: CGFloat {
        let digits = max(2, String(max(1, totalLineCount)).count)
        return CGFloat(digits) * (codeFontSize * 0.64) + 14
    }

    var body: some View {
        let snippet = runnableSnippet

        VStack(alignment: .leading, spacing: 0) {
            codeHeaderBar(snippet: snippet)

            Rectangle()
                .fill(Color(nsColor: .separatorColor).opacity(0.55))
                .frame(height: 0.5)

            codeBodyView

            if isCollapsible && !isEffectivelyExpanded {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.45))
                    .frame(height: 0.5)

                Button {
                    setExpanded(true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                        Text(
                            hiddenLineCount == 1
                                ? OrbitL10n.tr("Show 1 more line")
                                : OrbitL10n.fmt("Show %d more lines", hiddenLineCount)
                        )
                        .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Color(nsColor: .quaternarySystemFill).opacity(0.35))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onDisappear {
            feedbackResetTask?.cancel()
            feedbackResetTask = nil
        }
    }

    @ViewBuilder
    private func codeHeaderBar(snippet: OrbitRunnableShellSnippet) -> some View {
        HStack(spacing: 6) {
            if isCollapsible {
                Button {
                    setExpanded(!isEffectivelyExpanded)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isEffectivelyExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        Text(displayLanguage)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        Text("· \(totalLineCount) \(OrbitL10n.tr("lines"))")
                            .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isEffectivelyExpanded ? OrbitL10n.tr("Collapse code block") : OrbitL10n.tr("Expand code block"))
            } else {
                Text(displayLanguage)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if snippet.runnable {
                if snippet.safeToAutoExecute {
                    Button {
                        triggerTerminal(code: snippet.cleanedCommand, execute: true)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: terminalFeedback == "run" ? "checkmark" : "play.fill")
                                .font(.system(size: 9.5, weight: .semibold))
                            if !compact {
                                Text(terminalFeedback == "run" ? OrbitL10n.tr("Sent") : OrbitL10n.tr("Run"))
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                        }
                        .foregroundStyle(
                            terminalFeedback == "run"
                                ? Color(nsColor: .systemGreen)
                                : Color(nsColor: .secondaryLabelColor)
                        )
                        .padding(.horizontal, 5)
                        .frame(height: 20)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Run in Terminal"))
                }

                Button {
                    triggerTerminal(code: snippet.cleanedCommand, execute: false)
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: terminalFeedback == "paste" ? "checkmark" : "terminal")
                            .font(.system(size: 10.5, weight: .medium))
                        if !snippet.safeToAutoExecute && !compact {
                            Text(terminalFeedback == "paste" ? OrbitL10n.tr("Pasted") : OrbitL10n.tr("Paste to Terminal"))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                    }
                    .foregroundStyle(
                        terminalFeedback == "paste"
                            ? Color(nsColor: .systemGreen)
                            : (snippet.isPotentiallyDestructive
                                ? Color(nsColor: .systemOrange)
                                : Color(nsColor: .secondaryLabelColor))
                    )
                    .padding(.horizontal, snippet.safeToAutoExecute ? 0 : 5)
                    .frame(minWidth: 20, minHeight: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(
                    snippet.safeToAutoExecute
                        ? OrbitL10n.tr("Paste to Terminal")
                        : (snippet.isPotentiallyDestructive
                            ? OrbitL10n.tr("Paste to Terminal (auto-run disabled for potentially destructive commands)")
                            : (snippet.isMultiline
                                ? OrbitL10n.tr("Paste to Terminal (auto-run disabled for multi-line commands)")
                                : OrbitL10n.tr("Paste to Terminal (auto-run disabled for commands containing control characters)")))
                )
            }

            Button {
                showLineNumbers.toggle()
            } label: {
                Image(systemName: "list.number")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        showLineNumbers ? Color.accentColor : Color(nsColor: .secondaryLabelColor)
                    )
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(showLineNumbers ? OrbitL10n.tr("Hide line numbers") : OrbitL10n.tr("Show line numbers"))

            Button {
                wrapLines.toggle()
            } label: {
                Image(systemName: wrapLines ? "text.alignleft" : "arrow.right.to.line")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        wrapLines ? Color.accentColor : Color(nsColor: .secondaryLabelColor)
                    )
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(wrapLines ? OrbitL10n.tr("Disable line wrap") : OrbitL10n.tr("Wrap long lines"))

            OrbitMacStageCopyButton(text: rawCode, showTextLabel: true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .quaternarySystemFill).opacity(0.65))
    }

    @ViewBuilder
    private var codeBodyView: some View {
        let lineLimit = visibleLineCount
        if wrapLines {
            if showLineNumbers && lineLimit > 0 && lineLimit <= 200 {
                wrappedLineNumberedCodeView(limit: lineLimit)
            } else {
                Text(buildHighlightedAttributedCode(maxLines: isEffectivelyExpanded ? nil : lineLimit))
                    .lineSpacing(3.5)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .textSelection(.enabled)
            }
        } else {
            HStack(alignment: .top, spacing: 0) {
                if showLineNumbers && lineLimit > 0 {
                    lineNumberGutter(lineCount: lineLimit)
                    Rectangle()
                        .fill(Color(nsColor: .separatorColor).opacity(0.4))
                        .frame(width: 0.5)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    Text(buildHighlightedAttributedCode(maxLines: isEffectivelyExpanded ? nil : lineLimit))
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func lineNumberGutter(lineCount: Int) -> some View {
        let numbers = (1...lineCount).map(String.init).joined(separator: "\n")
        return Text(numbers)
            .font(.system(size: codeFontSize, design: .monospaced).monospacedDigit())
            .lineSpacing(3.5)
            .multilineTextAlignment(.trailing)
            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .frame(minWidth: gutterDigitWidth, alignment: .trailing)
            .background(Color(nsColor: .quaternarySystemFill).opacity(0.25))
            .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func wrappedLineNumberedCodeView(limit: Int) -> some View {
        let displayRows = buildPerLineAttributedRows(limit: limit)
        VStack(alignment: .leading, spacing: 3.5) {
            ForEach(displayRows.indices, id: \.self) { idx in
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("\(idx + 1)")
                        .font(.system(size: codeFontSize, design: .monospaced).monospacedDigit())
                        .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                        .frame(width: gutterDigitWidth - 8, alignment: .trailing)
                        .padding(.trailing, 10)
                    Text(displayRows[idx])
                        .lineSpacing(3.5)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private func setExpanded(_ expanded: Bool) {
        OrbitStageCodeBlockExpansionStore.shared.set(expanded, for: expansionKey)
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            userExpandedOverride = expanded
        }
    }

    private func triggerTerminal(code: String, execute: Bool) {
        if let custom = router.onRunCodeInTerminal {
            custom(code, execute)
        } else {
            router.resolvedStore?.runCodeBlockInTerminal(code: code, execute: execute)
        }
        terminalFeedback = execute ? "run" : "paste"
        feedbackResetTask?.cancel()
        feedbackResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                terminalFeedback = nil
            }
        }
    }

    private func buildPerLineAttributedRows(limit: Int) -> [AttributedString] {
        let baseFont = OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: false, italic: false)
        if !lines.isEmpty {
            let sliced = lines.prefix(limit)
            return sliced.map { line in
                let mutable = NSMutableAttributedString()
                mutable.beginEditing()
                for token in line.tokens {
                    let font = (token.bold || token.italic)
                        ? OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: token.bold, italic: token.italic)
                        : baseFont
                    let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                    mutable.append(NSAttributedString(
                        string: token.text,
                        attributes: [.font: font, .foregroundColor: NSColor.orbitHex(hex)]
                    ))
                }
                if mutable.length == 0 {
                    mutable.append(NSAttributedString(string: " ", attributes: [.font: baseFont]))
                }
                mutable.endEditing()
                var out = AttributedString(mutable)
                OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &out)
                return out
            }
        }
        let rawLines = rawCode.split(separator: "\n", omittingEmptySubsequences: false).prefix(limit)
        return rawLines.map { sub in
            var plain = AttributedString(sub.isEmpty ? " " : String(sub))
            plain.font = .system(size: codeFontSize, design: .monospaced)
            plain.foregroundColor = Color(nsColor: .labelColor)
            OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &plain)
            return plain
        }
    }

    private func buildHighlightedAttributedCode(maxLines: Int?) -> AttributedString {
        let sliceLines: [FfiHighlightedLine]
        let sliceRaw: String
        let effectiveHash: String
        if let maxLines, maxLines < totalLineCount {
            sliceLines = Array(lines.prefix(maxLines))
            let rawParts = rawCode.split(separator: "\n", omittingEmptySubsequences: false).prefix(maxLines)
            sliceRaw = rawParts.joined(separator: "\n")
            effectiveHash = contentHash.isEmpty ? "" : "\(contentHash)::\(maxLines)"
        } else {
            sliceLines = lines
            sliceRaw = rawCode
            effectiveHash = contentHash
        }

        return OrbitStageMarkdownCache.cachedCode(
            contentHash: effectiveHash,
            rawCode: sliceRaw,
            lines: sliceLines,
            lineCount: sliceLines.count,
            codeFontSize: codeFontSize,
            isDark: isDark,
            highlightQuery: highlightQuery
        ) {
            if sliceLines.isEmpty {
                var plain = AttributedString(sliceRaw)
                plain.font = .system(size: codeFontSize, design: .monospaced)
                plain.foregroundColor = Color(nsColor: .labelColor)
                OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &plain)
                return plain
            }
            // Build once inside `NSMutableAttributedString` using cached `NSFont` + `NSColor.orbitHex`
            // (orders of magnitude faster than O(T) `AttributedString.append` mutations).
            let mutable = NSMutableAttributedString()
            let baseFont = OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: false, italic: false)
            let newlineAttr = NSAttributedString(string: "\n", attributes: [.font: baseFont])
            mutable.beginEditing()
            for (idx, line) in sliceLines.enumerated() {
                if idx > 0 {
                    mutable.append(newlineAttr)
                }
                for token in line.tokens {
                    let font = (token.bold || token.italic)
                        ? OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: token.bold, italic: token.italic)
                        : baseFont
                    let hex = isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                    let fg = NSColor.orbitHex(hex)
                    mutable.append(NSAttributedString(
                        string: token.text,
                        attributes: [.font: font, .foregroundColor: fg]
                    ))
                }
            }
            mutable.endEditing()
            var out = AttributedString(mutable)
            OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &out)
            return out
        }
    }
}

// MARK: - Native Markdown Table View

private struct OrbitMacStageTableView: View, Equatable {
    let alignments: [FfiTableAlignment]
    let headers: [FfiTableCell]
    let rows: [FfiTableRow]
    let fontSize: CGFloat
    let codeSize: CGFloat
    let palette: OrbitPalette
    let highlightQuery: String
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int

    static func == (lhs: OrbitMacStageTableView, rhs: OrbitMacStageTableView) -> Bool {
        lhs.fontSize == rhs.fontSize
            && lhs.codeSize == rhs.codeSize
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && lhs.alignments == rhs.alignments
            && lhs.headers == rhs.headers
            && lhs.rows == rhs.rows
    }

    private var columnCount: Int {
        max(headers.count, rows.map(\.cells.count).max() ?? 0)
    }

    var body: some View {
        if columnCount > 0 {
            ScrollView(.horizontal, showsIndicators: true) {
                Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                    if !headers.isEmpty {
                        GridRow {
                            ForEach(0..<columnCount, id: \.self) { col in
                                let cell = col < headers.count ? headers[col] : FfiTableCell(spans: [])
                                cellView(cell: cell, column: col, isHeader: true)
                            }
                        }
                        .background(Color(nsColor: .quaternarySystemFill).opacity(0.8))

                        Rectangle()
                            .fill(Color(nsColor: .separatorColor).opacity(0.75))
                            .frame(height: 0.5)
                            .gridCellUnsizedAxes(.horizontal)
                    }

                    ForEach(rows.indices, id: \.self) { rowIdx in
                        let row = rows[rowIdx]
                        GridRow {
                            ForEach(0..<columnCount, id: \.self) { col in
                                let cell = col < row.cells.count ? row.cells[col] : FfiTableCell(spans: [])
                                cellView(cell: cell, column: col, isHeader: false)
                            }
                        }
                        .background(rowIdx % 2 == 1 ? Color(nsColor: .quaternarySystemFill).opacity(0.28) : Color.clear)

                        if rowIdx < rows.count - 1 {
                            Rectangle()
                                .fill(Color(nsColor: .separatorColor).opacity(0.45))
                                .frame(height: 0.5)
                                .gridCellUnsizedAxes(.horizontal)
                        }
                    }
                }
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.65), lineWidth: 0.5)
                )
            }
        }
    }

    private func cellView(cell: FfiTableCell, column: Int, isHeader: Bool) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .none
        let frameAlignment: Alignment = switch alignment {
        case .center: .center
        case .right: .trailing
        case .left, .none: .leading
        }
        let textAlignment: TextAlignment = switch alignment {
        case .center: .center
        case .right: .trailing
        case .left, .none: .leading
        }
        return OrbitMacRichInlineTextView(
            spans: cell.spans,
            baseSize: fontSize,
            baseWeight: isHeader ? .semibold : .regular,
            codeSize: codeSize,
            lineSpacing: 2.5,
            foregroundColor: Color(nsColor: .labelColor),
            palette: palette,
            highlightQuery: highlightQuery,
            subagentMatcher: subagentMatcher,
            subagentKeyTag: subagentKeyTag
        )
        .multilineTextAlignment(textAlignment)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(minWidth: 72, maxWidth: 320, alignment: frameAlignment)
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
    @State private var resolvedURL: URL?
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

    private var inlinePreviewImageURL: URL? {
        guard let resolvedURL else { return nil }
        return OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 1280, quality: 82) ?? resolvedURL
    }

    private var captionText: String? {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlt.isEmpty else { return nil }
        let fileName = (pathOrUrl as NSString).lastPathComponent
        return trimmedAlt == fileName ? nil : trimmedAlt
    }

    var body: some View {
        Group {
            if modality == .image, let imageURL = inlinePreviewImageURL {
                VStack(alignment: .leading, spacing: 5) {
                    ZStack(alignment: .topTrailing) {
                        Button {
                            router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                        } label: {
                            AsyncImage(url: imageURL) { phase in
                                switch phase {
                                case let .success(image):
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .frame(maxWidth: 460, maxHeight: 280)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 0.5)
                                        )
                                case .failure:
                                    imageFailureCard
                                case .empty:
                                    imageLoadingPlaceholder
                                @unknown default:
                                    attachmentCardFallback
                                }
                            }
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
            } else if modality == .image && !didFinishResolving {
                imageLoadingPlaceholder
            } else {
                attachmentCardFallback
            }
        }
        .task(id: "\(pathOrUrl)::\(retryNonce)") {
            guard modality == .image else { return }
            didFinishResolving = false
            if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pathOrUrl) {
                resolvedURL = direct
            } else if let onResolveMediaURL = router.onResolveMediaURL {
                resolvedURL = await onResolveMediaURL(pathOrUrl)
            } else if let store = router.resolvedStore {
                resolvedURL = await store.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            }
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
