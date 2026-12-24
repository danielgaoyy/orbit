import AppKit
import OrbitAppleDesign
import SwiftUI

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

    /// Side-effect-free O(1) read safe inside `View.init` / `body` (no LRU array mutation).
    func peek(for key: String) -> Bool? {
        values[key]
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

// MARK: - Native Syntax-Highlighted Code Block (Line Numbers, >12L Collapse, Wrap, Run/Paste in Terminal)

struct OrbitMacStageCodeBlockView: View, Equatable {
    static let collapseThreshold: Int = 12
    static let collapsedVisibleLines: Int = 12
    private static let codeLineSpacing: CGFloat = 5.0

    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    let contentHash: String
    let codeFontSize: CGFloat
    let palette: OrbitPalette
    let highlightQuery: String
    let compact: Bool
    let isStreamingTail: Bool
    let router: OrbitMacStageActionRouter

    private var isDark: Bool { palette.isDark }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var wrapLines: Bool = false
    @State private var userLineNumbersOverride: Bool? = nil
    @State private var userExpandedOverride: Bool?
    @State private var terminalFeedback: String?
    @State private var feedbackResetTask: Task<Void, Never>?

    init(
        language: String,
        rawCode: String,
        lines: [FfiHighlightedLine],
        contentHash: String,
        codeFontSize: CGFloat,
        palette: OrbitPalette,
        highlightQuery: String,
        compact: Bool = false,
        isStreamingTail: Bool = false,
        router: OrbitMacStageActionRouter
    ) {
        self.language = language
        self.rawCode = rawCode
        self.lines = lines
        self.contentHash = contentHash
        self.codeFontSize = codeFontSize
        self.palette = palette
        self.highlightQuery = highlightQuery
        self.compact = compact
        self.isStreamingTail = isStreamingTail
        self.router = router

        let key = Self.expansionStorageKey(contentHash: contentHash, language: language, rawCode: rawCode)
        _userExpandedOverride = State(initialValue: OrbitStageCodeBlockExpansionStore.shared.peek(for: key))
    }

    static func == (lhs: OrbitMacStageCodeBlockView, rhs: OrbitMacStageCodeBlockView) -> Bool {
        guard lhs.router === rhs.router
            && lhs.contentHash == rhs.contentHash
            && lhs.language == rhs.language
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.compact == rhs.compact
            && lhs.isStreamingTail == rhs.isStreamingTail
            && lhs.lines.count == rhs.lines.count
            && lhs.rawCode.utf8.count == rhs.rawCode.utf8.count else {
            return false
        }
        if !lhs.contentHash.isEmpty {
            return true
        }
        return lhs.rawCode == rhs.rawCode && lhs.lines == rhs.lines
    }

    private var showLineNumbers: Bool {
        userLineNumbersOverride ?? (totalLineCount > 2)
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
                .fill(palette.hairline)
                .frame(height: 0.5)

            codeBodyView

            if isCollapsible && !isEffectivelyExpanded {
                Rectangle()
                    .fill(palette.hairline)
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
                        .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(palette.fgSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(palette.subtleFill.opacity(0.45))
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                        Text(displayLanguage)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                        Text("· \(totalLineCount) \(OrbitL10n.tr("lines"))")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgFaint)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .help(isEffectivelyExpanded ? OrbitL10n.tr("Collapse code block") : OrbitL10n.tr("Expand code block"))
            } else {
                Text(displayLanguage)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            if snippet.runnable {
                if snippet.safeToAutoExecute {
                    OrbitMacGhostActionButton(horizontalPadding: 6) {
                        triggerTerminal(code: snippet.cleanedCommand, execute: true)
                    } label: { isHovered in
                        HStack(spacing: 3.5) {
                            OrbitLucideIcon(terminalFeedback == "run" ? .check : .play, size: 11)
                            if !compact {
                                Text(terminalFeedback == "run" ? OrbitL10n.tr("Sent") : OrbitL10n.tr("Run"))
                                    .font(.system(size: 11, weight: .medium))
                            }
                        }
                        .foregroundStyle(
                            terminalFeedback == "run"
                                ? palette.direct
                                : (isHovered ? palette.fgPrimary : palette.fgMuted)
                        )
                    }
                    .help(OrbitL10n.tr("Run in Terminal"))
                }

                OrbitMacGhostActionButton(horizontalPadding: snippet.safeToAutoExecute ? 4 : 6) {
                    triggerTerminal(code: snippet.cleanedCommand, execute: false)
                } label: { isHovered in
                    HStack(spacing: 3.5) {
                        OrbitLucideIcon(terminalFeedback == "paste" ? .check : .terminal, size: 12)
                        if !snippet.safeToAutoExecute && !compact {
                            Text(terminalFeedback == "paste" ? OrbitL10n.tr("Pasted") : OrbitL10n.tr("Paste to Terminal"))
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .foregroundStyle(
                        terminalFeedback == "paste"
                            ? palette.direct
                            : (snippet.isPotentiallyDestructive
                                ? palette.warning
                                : (isHovered ? palette.fgPrimary : palette.fgMuted))
                    )
                }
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

            OrbitMacGhostActionButton(isActive: showLineNumbers, activeTint: palette.link, horizontalPadding: 4) {
                userLineNumbersOverride = !showLineNumbers
            } label: { isHovered in
                Image(systemName: "list.number")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        showLineNumbers ? palette.link : (isHovered ? palette.fgPrimary : palette.fgMuted)
                    )
            }
            .help(showLineNumbers ? OrbitL10n.tr("Hide line numbers") : OrbitL10n.tr("Show line numbers"))

            OrbitMacGhostActionButton(isActive: wrapLines, activeTint: palette.link, horizontalPadding: 4) {
                wrapLines.toggle()
            } label: { isHovered in
                Image(systemName: wrapLines ? "text.alignleft" : "arrow.right.to.line")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        wrapLines ? palette.link : (isHovered ? palette.fgPrimary : palette.fgMuted)
                    )
            }
            .help(wrapLines ? OrbitL10n.tr("Disable line wrap") : OrbitL10n.tr("Wrap long lines"))

            OrbitMacStageCopyButton(text: rawCode, showTextLabel: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private var codeBodyView: some View {
        let lineLimit = visibleLineCount
        if wrapLines {
            if showLineNumbers && lineLimit > 0 && lineLimit <= 200 {
                wrappedLineNumberedCodeView(limit: lineLimit)
            } else {
                let rendered = buildHighlightedNSAttributedCode(maxLines: isEffectivelyExpanded ? nil : lineLimit)
                OrbitMacInteractiveInlineTextView(
                    attributed: rendered.attributed,
                    signature: rendered.signature,
                    isDark: isDark,
                    textAlignment: .leading,
                    minLineHeight: ceil(codeFontSize + 2),
                    selectionRole: .codeBlock(language: language),
                    allowsHorizontalUnboundedWidth: false,
                    onOpenURL: { _ in }
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
        } else {
            let rendered = buildHighlightedNSAttributedCode(maxLines: isEffectivelyExpanded ? nil : lineLimit)
            HStack(alignment: .top, spacing: 0) {
                if showLineNumbers && lineLimit > 0 {
                    lineNumberGutter(lineCount: lineLimit)
                }
                ScrollView(.horizontal, showsIndicators: true) {
                    OrbitMacInteractiveInlineTextView(
                        attributed: rendered.attributed,
                        signature: rendered.signature,
                        isDark: isDark,
                        textAlignment: .leading,
                        minLineHeight: ceil(codeFontSize + 2),
                        selectionRole: .codeBlock(language: language),
                        allowsHorizontalUnboundedWidth: true,
                        onOpenURL: { _ in }
                    )
                    .padding(.leading, showLineNumbers && lineLimit > 0 ? 10 : 14)
                    .padding(.trailing, 14)
                    .padding(.vertical, 12)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
        }
    }

    private func lineNumberGutter(lineCount: Int) -> some View {
        OrbitMacCodeLineNumberGutterView(
            lineCount: lineCount,
            codeFontSize: codeFontSize,
            lineSpacing: Self.codeLineSpacing,
            minWidth: gutterDigitWidth,
            inkColor: NSColor(palette.fgFaint)
        )
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func wrappedLineNumberedCodeView(limit: Int) -> some View {
        let displayRows = buildPerLineNSAttributedRows(limit: limit)
        let blockKey = expansionKey
        let lineRole = OrbitStageSelectableRole.codeBlockLine(blockKey: blockKey, language: language)
        let gutterFirstBaseline = ceil(
            NSFont.monospacedSystemFont(ofSize: codeFontSize, weight: .regular).ascender
        )
        VStack(alignment: .leading, spacing: Self.codeLineSpacing) {
            ForEach(displayRows.indices, id: \.self) { idx in
                let row = displayRows[idx]
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    Text("\(idx + 1)")
                        .font(.system(size: codeFontSize, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgFaint)
                        .frame(width: gutterDigitWidth - 10, alignment: .trailing)
                        .padding(.trailing, 12)
                    OrbitMacInteractiveInlineTextView(
                        attributed: row.attributed,
                        signature: row.signature,
                        isDark: isDark,
                        textAlignment: .leading,
                        minLineHeight: ceil(codeFontSize + 2),
                        selectionRole: lineRole,
                        allowsHorizontalUnboundedWidth: false,
                        onOpenURL: { _ in }
                    )
                    .alignmentGuide(.firstTextBaseline) { _ in gutterFirstBaseline }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func buildPerLineNSAttributedRows(limit: Int) -> [(attributed: NSAttributedString, signature: Int)] {
        let defaultInk = NSColor(palette.fgPrimary)
        let sliceLines: [FfiHighlightedLine] = limit < lines.count ? Array(lines.prefix(limit)) : lines
        if !sliceLines.isEmpty {
            return sliceLines.enumerated().map { idx, line in
                let attr = OrbitStageMarkdownCache.buildHighlightedCodeNSAttributedString(
                    lines: [line],
                    rawFallback: " ",
                    codeFontSize: codeFontSize,
                    lineSpacing: Self.codeLineSpacing,
                    defaultInkColor: defaultInk,
                    isDark: isDark,
                    highlightQuery: highlightQuery
                )
                var h = Hasher()
                h.combine(expansionKey)
                h.combine(idx)
                h.combine(attr.string)
                h.combine(codeFontSize)
                h.combine(isDark)
                h.combine(highlightQuery)
                return (attr, h.finalize())
            }
        }
        let sliceRaw = limit < totalLineCount ? Self.prefixLines(of: rawCode, maxLines: limit) : rawCode
        let rawLines = sliceRaw.split(separator: "\n", omittingEmptySubsequences: false).prefix(limit)
        return rawLines.enumerated().map { idx, sub in
            let text = sub.isEmpty ? " " : String(sub)
            let attr = OrbitStageMarkdownCache.buildHighlightedCodeNSAttributedString(
                lines: [],
                rawFallback: text,
                codeFontSize: codeFontSize,
                lineSpacing: Self.codeLineSpacing,
                defaultInkColor: defaultInk,
                isDark: isDark,
                highlightQuery: highlightQuery
            )
            var h = Hasher()
            h.combine(expansionKey)
            h.combine(idx)
            h.combine(text)
            h.combine(codeFontSize)
            h.combine(isDark)
            h.combine(highlightQuery)
            return (attr, h.finalize())
        }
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

    private func buildPerLineAttributedRows(limit: Int) -> [AttributedString] {
        let isTruncated = limit < totalLineCount
        let sliceLines: [FfiHighlightedLine] = isTruncated ? Array(lines.prefix(limit)) : lines
        let sliceRaw: String = isTruncated ? Self.prefixLines(of: rawCode, maxLines: limit) : rawCode
        let effectiveHash = isTruncated ? "" : contentHash

        return OrbitStageMarkdownCache.cachedWrappedCode(
            contentHash: effectiveHash,
            rawCode: sliceRaw,
            lines: sliceLines,
            limit: limit,
            codeFontSize: codeFontSize,
            isDark: isDark,
            highlightQuery: highlightQuery,
            skipCacheWrite: isStreamingTail
        ) {
            if !sliceLines.isEmpty {
                return OrbitStageMarkdownCache.buildHighlightedLineRows(
                    lines: sliceLines,
                    codeFontSize: codeFontSize,
                    isDark: isDark,
                    highlightQuery: highlightQuery,
                    useStreamingPrefixCache: isStreamingTail
                )
            }
            let rawLines = sliceRaw.split(separator: "\n", omittingEmptySubsequences: false).prefix(limit)
            return rawLines.map { sub in
                var plain = AttributedString(sub.isEmpty ? " " : String(sub))
                plain.font = .system(size: codeFontSize, design: .monospaced)
                plain.foregroundColor = palette.fgPrimary
                OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &plain)
                return plain
            }
        }
    }

    private func buildHighlightedNSAttributedCode(maxLines: Int?) -> (attributed: NSAttributedString, signature: Int) {
        let sliceLines: [FfiHighlightedLine]
        let sliceRaw: String
        let effectiveHash: String
        if let maxLines, maxLines < totalLineCount {
            sliceLines = Array(lines.prefix(maxLines))
            sliceRaw = Self.prefixLines(of: rawCode, maxLines: maxLines)
            effectiveHash = ""
        } else {
            sliceLines = lines
            sliceRaw = rawCode
            effectiveHash = contentHash
        }

        let defaultInk = NSColor(palette.fgPrimary)
        let attr = OrbitStageMarkdownCache.cachedCodeNSAttributedString(
            contentHash: effectiveHash,
            rawCode: sliceRaw,
            lines: sliceLines,
            lineCount: sliceLines.count,
            codeFontSize: codeFontSize,
            lineSpacing: Self.codeLineSpacing,
            isDark: isDark,
            highlightQuery: highlightQuery,
            skipCacheWrite: isStreamingTail
        ) {
            OrbitStageMarkdownCache.buildHighlightedCodeNSAttributedString(
                lines: sliceLines,
                rawFallback: sliceRaw,
                codeFontSize: codeFontSize,
                lineSpacing: Self.codeLineSpacing,
                defaultInkColor: defaultInk,
                isDark: isDark,
                highlightQuery: highlightQuery
            )
        }

        var h = Hasher()
        h.combine(effectiveHash.isEmpty ? sliceRaw : effectiveHash)
        h.combine(sliceRaw.utf8.count)
        h.combine(sliceLines.count)
        h.combine(codeFontSize)
        h.combine(isDark)
        h.combine(highlightQuery)
        return (attr, h.finalize())
    }

    private func buildHighlightedAttributedCode(maxLines: Int?) -> AttributedString {
        let sliceLines: [FfiHighlightedLine]
        let sliceRaw: String
        let effectiveHash: String
        if let maxLines, maxLines < totalLineCount {
            sliceLines = Array(lines.prefix(maxLines))
            sliceRaw = Self.prefixLines(of: rawCode, maxLines: maxLines)
            // Hash the truncated first-`maxLines` slice (via unhashed cache path + exact slice equality)
            // instead of the full-block `contentHash`, so streaming lines past the fold never bust cache.
            effectiveHash = ""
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
            highlightQuery: highlightQuery,
            skipCacheWrite: isStreamingTail
        ) {
            if sliceLines.isEmpty {
                var plain = AttributedString(sliceRaw)
                plain.font = .system(size: codeFontSize, design: .monospaced)
                plain.foregroundColor = palette.fgPrimary
                OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &plain)
                return plain
            }
            return OrbitStageMarkdownCache.buildHighlightedCodeAttributedString(
                lines: sliceLines,
                codeFontSize: codeFontSize,
                isDark: isDark,
                highlightQuery: highlightQuery,
                useStreamingPrefixCache: isStreamingTail
            )
        }
    }
}

/// Non-selectable AppKit line-number gutter sharing the exact `OrbitTextLineMetrics`
/// (`minimumLineHeight` + `baselineOffset`) as the code `OrbitInlineLinkTextView`,
/// guaranteeing 0.0pt pixel alignment from line 1 through 1,000+.
struct OrbitMacCodeLineNumberGutterView: NSViewRepresentable {
    let lineCount: Int
    let codeFontSize: CGFloat
    let lineSpacing: CGFloat
    let minWidth: CGFloat
    let inkColor: NSColor

    final class Coordinator {
        var cachedKey: (lineCount: Int, fontSize: Int, lineSpacing: Int, minWidth: Int)?
        var cachedSize: CGSize?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSTextView {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = true
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(containerSize: NSSize(width: max(minWidth, 24), height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.widthTracksTextView = false
        lm.addTextContainer(tc)

        let tv = OrbitCodeGutterTextView(frame: .zero, textContainer: tc)
        tv.wantsLayer = true
        tv.layerContentsRedrawPolicy = .onSetNeedsDisplay
        tv.isEditable = false
        tv.isSelectable = false
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        applyContent(to: tv, coordinator: context.coordinator)
        return tv
    }

    func updateNSView(_ nsView: NSTextView, context: Context) {
        applyContent(to: nsView, coordinator: context.coordinator)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSTextView,
        context: Context
    ) -> CGSize? {
        let key = (
            lineCount: lineCount,
            fontSize: Int((codeFontSize * 10).rounded()),
            lineSpacing: Int((lineSpacing * 10).rounded()),
            minWidth: Int((minWidth * 10).rounded())
        )
        if let cached = context.coordinator.cachedSize,
           let prev = context.coordinator.cachedKey,
           prev == key {
            return cached
        }
        guard let lm = nsView.layoutManager, let tc = nsView.textContainer else {
            return CGSize(width: minWidth, height: ceil(codeFontSize + 2))
        }
        let targetWidth = max(minWidth, 24)
        if abs(tc.containerSize.width - targetWidth) > 0.5 {
            tc.containerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)
        let used = lm.usedRect(for: tc)
        let size = CGSize(
            width: max(minWidth, ceil(used.width)),
            height: max(ceil(codeFontSize + 2), ceil(used.height))
        )
        context.coordinator.cachedKey = key
        context.coordinator.cachedSize = size
        return size
    }

    private func applyContent(to textView: NSTextView, coordinator: Coordinator) {
        let numbers = OrbitStageMarkdownCache.gutterText(lineCount: lineCount)
        let font = OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: false, italic: false)
        let metrics = OrbitTextLineMetrics.resolve(for: font, desiredLineSpacing: lineSpacing)
        let para = NSMutableParagraphStyle()
        para.alignment = .right
        para.lineSpacing = 0
        para.minimumLineHeight = metrics.minimumLineHeight
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: inkColor,
            .paragraphStyle: para,
        ]
        if metrics.baselineOffset > 0.01 {
            attrs[.baselineOffset] = metrics.baselineOffset
        }
        let attributed = NSAttributedString(string: numbers, attributes: attrs)
        if textView.textStorage?.string != numbers
            || textView.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor != inkColor
            || (textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize != font.pointSize {
            coordinator.cachedKey = nil
            coordinator.cachedSize = nil
            textView.textStorage?.setAttributedString(attributed)
            textView.invalidateIntrinsicContentSize()
            textView.needsDisplay = true
        }
    }
}

/// Non-scrolling, non-selectable line-number gutter `NSTextView` that never allows AppKit
/// `viewDidEndLiveResize` or `NSLayoutManager` layout passes to hijack Stage's `NSScrollView`.
private final class OrbitCodeGutterTextView: NSTextView {
    override func scroll(_ point: NSPoint) {}

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        false
    }
}
