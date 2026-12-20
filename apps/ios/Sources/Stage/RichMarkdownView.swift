import SwiftUI
import UIKit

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

enum MarkdownRenderSegment {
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

    var currentPalette: OrbitPalette { palette }
    var currentDynamicTypeSize: DynamicTypeSize { dynamicTypeSize }

    /// Box-drawing border & corner glyphs excluding standalone `│` so genuine `│`-delimited
    /// rows aren't contradicted while ASCII box art frames are still rejected cleanly.
    private static let boxBorderCharacters: Set<Character> = [
        "┃", "┌", "┐", "└", "┘", "├", "┤", "┬", "┴", "┼",
        "─", "━", "═", "║", "╔", "╗", "╚", "╝", "╠", "╣", "╦", "╩", "╬"
    ]
    private static let pipeSeparatorAllowed = CharacterSet(charactersIn: "|-: ")

    var dynamicTypeToken: String {
        OrbitDynamicType.cacheToken(for: dynamicTypeSize)
    }

    private var resolvedMediaHostId: String {
        if let explicit = mediaHostId?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        return OrbitPromptImageCache.shared.activeHostId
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
            .padding(.leading, OrbitSpacing.md + 3)
            .padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(palette.fgMuted.opacity(palette.isDark ? 0.45 : 0.35))
                    .frame(width: 3)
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
                hostId: resolvedMediaHostId,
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
                .equatable()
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
                .equatable()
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
