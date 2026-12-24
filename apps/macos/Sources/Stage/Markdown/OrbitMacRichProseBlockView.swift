import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Layer 1: Unified Contiguous Prose Segmenter & Multi-Block NSAttributedString Renderer

enum OrbitStageMarkdownSegment: Equatable {
    /// Contiguous sequence of prose-compatible blocks (`.heading`, `.paragraph`, `.listItem`,
    /// `.blockQuote`) rendered in a single AppKit `OrbitInlineLinkTextView` for 100% native
    /// cross-paragraph / cross-heading / cross-list selection and minimal view-tree depth.
    case proseRun(blocks: [FfiRichBlock], startIndex: Int, topGap: CGFloat)
    /// Standalone block requiring bespoke SwiftUI layout (code block, table, horizontal rule,
    /// math block, inline media player, inline WebKit math, or actively streaming tail block).
    case standalone(block: FfiRichBlock, index: Int, topGap: CGFloat)

    var id: Int {
        switch self {
        case let .proseRun(_, startIndex, _): return startIndex
        case let .standalone(_, index, _): return index
        }
    }
}

enum OrbitStageMarkdownSegmenter {
    /// Returns `true` when `block` can be compiled cleanly into a unified `NSAttributedString`
    /// prose run without losing async WebKit math snapshots or interactive inline audio/video players.
    /// Simple inline math (subscripts, superscripts, Greek, operators) renders natively inside the
    /// unified prose run with zero WebKit overhead and seamless single-view cross-block selection.
    static func isMergeableProseBlock(_ block: FfiRichBlock) -> Bool {
        switch block {
        case let .heading(_, spans):
            return !spansRequireAsyncWebKitInlineMath(spans)

        case let .paragraph(spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            if cleaned.isEmpty { return false }
            if !OrbitMacStageMarkdownView.extractInlineAudioVideoLinks(from: cleaned).isEmpty {
                return false
            }
            if OrbitMacStageMarkdownView.extractStandaloneDisplayMath(from: cleaned) != nil {
                return false
            }
            if spansRequireAsyncWebKitInlineMath(cleaned) {
                return false
            }
            return true

        case let .listItem(_, _, _, _, spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            return !spansRequireAsyncWebKitInlineMath(cleaned)

        case let .blockQuote(spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            return !spansRequireAsyncWebKitInlineMath(cleaned)

        case .horizontalRule, .codeBlock, .table, .mathBlock, .media:
            return false
        }
    }

    private static func spansRequireAsyncWebKitInlineMath(_ spans: [FfiInlineSpan]) -> Bool {
        for span in spans {
            if let mml = span.mathMl, !mml.isEmpty {
                if !OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(span.text) {
                    return true
                }
                continue
            }
            if !span.inlineCode && span.linkUrl == nil && span.text.contains("$") {
                let parts = OrbitMacRichInlineTextView.splitInlineDollarMath(span.text)
                for part in parts where part.isMath {
                    if !OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(part.text) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func estimatedProseCharCount(of block: FfiRichBlock) -> Int {
        switch block {
        case let .heading(_, spans),
             let .paragraph(spans),
             let .listItem(_, _, _, _, spans),
             let .blockQuote(spans):
            var total = 0
            for span in spans {
                total += span.text.utf8.count
            }
            return total
        default:
            return 0
        }
    }

    /// Coalesces contiguous mergeable prose blocks into `.proseRun` segments while keeping
    /// heavy blocks (and the actively streaming tail block during 30Hz generation) standalone.
    /// When `maxBlocksPerProseRun` / `maxCharsPerProseRun` are supplied (document-scale Markdown
    /// previews), long prose runs are split cleanly at heading boundaries or chunk limits so
    /// `LazyVStack` can virtualize each chunk without allocating multi-thousand-point `NSTextView`
    /// backing textures.
    static func segmentBlocks(
        _ blocks: [FfiRichBlock],
        compact: Bool,
        isBubble: Bool,
        isStreaming: Bool,
        maxBlocksPerProseRun: Int? = nil,
        maxCharsPerProseRun: Int? = nil
    ) -> [OrbitStageMarkdownSegment] {
        guard !blocks.isEmpty else { return [] }
        let lastIndex = blocks.count - 1
        var segments: [OrbitStageMarkdownSegment] = []
        var currentRun: [FfiRichBlock] = []
        var currentRunStartIndex = 0
        var currentRunTopGap: CGFloat = 0
        var currentRunChars = 0

        func flushRun() {
            guard !currentRun.isEmpty else { return }
            segments.append(
                .proseRun(
                    blocks: currentRun,
                    startIndex: currentRunStartIndex,
                    topGap: currentRunTopGap
                )
            )
            currentRun.removeAll(keepingCapacity: true)
            currentRunChars = 0
        }

        for idx in blocks.indices {
            let block = blocks[idx]
            let topGap: CGFloat = idx == 0
                ? 0
                : OrbitMacStageMarkdownView.interBlockSpacing(
                    previous: blocks[idx - 1],
                    current: block,
                    compact: compact,
                    isBubble: isBubble
                )
            let isStreamingTail = isStreaming && idx == lastIndex
            if !isStreamingTail && isMergeableProseBlock(block) {
                let blockChars = (maxCharsPerProseRun != nil) ? estimatedProseCharCount(of: block) : 0
                if !currentRun.isEmpty {
                    let hitBlockLimit = maxBlocksPerProseRun.map { currentRun.count >= $0 } ?? false
                    let hitCharLimit = maxCharsPerProseRun.map { currentRunChars + blockChars > $0 } ?? false
                    let shouldBreakBeforeHeading: Bool = {
                        guard case .heading = block else { return false }
                        let softBlocks = maxBlocksPerProseRun.map { max(4, $0 / 2) }
                        let softChars = maxCharsPerProseRun.map { max(800, $0 / 2) }
                        let overSoftBlocks = softBlocks.map { currentRun.count >= $0 } ?? false
                        let overSoftChars = softChars.map { currentRunChars >= $0 } ?? false
                        return overSoftBlocks || overSoftChars
                    }()
                    if hitBlockLimit || hitCharLimit || shouldBreakBeforeHeading {
                        flushRun()
                    }
                }
                if currentRun.isEmpty {
                    currentRunStartIndex = idx
                    currentRunTopGap = topGap
                }
                currentRun.append(block)
                currentRunChars += blockChars
            } else {
                flushRun()
                segments.append(.standalone(block: block, index: idx, topGap: topGap))
            }
        }

        flushRun()
        return segments
    }
}

// MARK: - Unified Multi-Block Prose NSAttributedString Builder

@MainActor
enum OrbitStageProseDocumentBuilder {
    static func buildAttributedString(
        blocks: [FfiRichBlock],
        baseFontSize: CGFloat,
        codeFontSize: CGFloat,
        bodyLineSpacing: CGFloat,
        compact: Bool,
        isBubble: Bool,
        isMutedTrace: Bool,
        palette: OrbitPalette,
        highlightQuery: String,
        subagentMatcher: OrbitSubagentNameMatcher?,
        subagentKeyTag: Int,
        precomputedBlocksHash: Int? = nil,
        skipCacheWrite: Bool = false
    ) -> NSAttributedString {
        let proseInkColor = NSColor(
            OrbitMacStageMarkdownView.proseInk(palette, isBubble: isBubble, isMutedTrace: isMutedTrace)
        )
        let primaryInkColor = NSColor(palette.fgPrimary)
        let secondaryInkColor = NSColor(palette.fgSecondary)
        let mutedInkColor = NSColor(palette.fgMuted)
        let accentInkColor = NSColor.controlAccentColor
        let inkTag: Int = {
            var h = Hasher()
            h.combine(isBubble)
            h.combine(isMutedTrace)
            h.combine(compact)
            h.combine(proseInkColor.hashValue)
            return h.finalize()
        }()

        return OrbitStageMarkdownCache.cachedProseRun(
            blocks: blocks,
            precomputedBlocksHash: precomputedBlocksHash,
            baseSize: baseFontSize,
            codeSize: codeFontSize,
            bodyLineSpacing: bodyLineSpacing,
            inkTag: inkTag,
            isDark: palette.isDark,
            highlightQuery: highlightQuery,
            subagentKeyTag: subagentKeyTag,
            skipCacheWrite: skipCacheWrite
        ) {
            let document = NSMutableAttributedString()
            document.beginEditing()
            var lastParagraphStyle: NSParagraphStyle? = nil
            var lastBlockExtraLeading: CGFloat = 0

            for idx in blocks.indices {
                let block = blocks[idx]
                let rawSpacingBefore: CGFloat = idx == 0
                    ? 0
                    : OrbitMacStageMarkdownView.interBlockSpacing(
                        previous: blocks[idx - 1],
                        current: block,
                        compact: compact,
                        isBubble: isBubble
                    )
                // Because `minimumLineHeight` bakes the previous block's extra leading into its
                // final line box, subtract `lastBlockExtraLeading` so inter-block visual rhythm
                // stays identical to standalone blocks.
                let spacingBefore: CGFloat = idx == 0
                    ? 0
                    : max(0, rawSpacingBefore - lastBlockExtraLeading)

                if idx > 0 && document.length > 0 {
                    let newlineFont = NSFont.systemFont(ofSize: baseFontSize, weight: .regular)
                    var newlineAttrs: [NSAttributedString.Key: Any] = [.font: newlineFont]
                    if let prevStyle = lastParagraphStyle {
                        newlineAttrs[.paragraphStyle] = prevStyle
                    }
                    document.append(NSAttributedString(string: "\n", attributes: newlineAttrs))
                }

                let blockStart = document.length
                var currentParagraphStyle: NSParagraphStyle? = nil
                var currentBlockExtraLeading: CGFloat = 0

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
                    let headingMetrics = OrbitTextLineMetrics.resolve(
                        for: NSFont.systemFont(ofSize: size, weight: .semibold),
                        desiredLineSpacing: 3.5
                    )
                    currentBlockExtraLeading = headingMetrics.extraLeading
                    let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
                    let rendered = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
                        from: cleaned,
                        baseSize: size,
                        baseWeight: .semibold,
                        codeSize: codeFontSize,
                        lineSpacing: 3.5,
                        textAlignment: .leading,
                        baseInkNSColor: primaryInkColor,
                        inkTag: primaryInkColor.hashValue,
                        isDark: palette.isDark,
                        highlightQuery: highlightQuery,
                        subagentMatcher: subagentMatcher,
                        subagentKeyTag: subagentKeyTag,
                        skipCacheWrite: true
                    )
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = 0
                    para.minimumLineHeight = headingMetrics.minimumLineHeight
                    para.paragraphSpacingBefore = spacingBefore
                    para.lineBreakMode = .byWordWrapping
                    currentParagraphStyle = para
                    let mutable = NSMutableAttributedString(attributedString: rendered)
                    let fullRange = NSRange(location: 0, length: mutable.length)
                    if fullRange.length > 0 {
                        mutable.addAttribute(.paragraphStyle, value: para, range: fullRange)
                        if abs(tracking) > 0.01 {
                            mutable.addAttribute(.kern, value: tracking, range: fullRange)
                        }
                    }
                    document.append(mutable)

                case let .paragraph(spans):
                    let bodyMetrics = OrbitTextLineMetrics.resolve(
                        for: NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                        desiredLineSpacing: bodyLineSpacing
                    )
                    currentBlockExtraLeading = bodyMetrics.extraLeading
                    let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
                    let rendered = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
                        from: cleaned,
                        baseSize: baseFontSize,
                        baseWeight: .regular,
                        codeSize: codeFontSize,
                        lineSpacing: bodyLineSpacing,
                        textAlignment: .leading,
                        baseInkNSColor: proseInkColor,
                        inkTag: proseInkColor.hashValue,
                        isDark: palette.isDark,
                        highlightQuery: highlightQuery,
                        subagentMatcher: subagentMatcher,
                        subagentKeyTag: subagentKeyTag,
                        skipCacheWrite: true
                    )
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = 0
                    para.minimumLineHeight = bodyMetrics.minimumLineHeight
                    para.paragraphSpacingBefore = spacingBefore
                    para.lineBreakMode = .byWordWrapping
                    currentParagraphStyle = para
                    let mutable = NSMutableAttributedString(attributedString: rendered)
                    let fullRange = NSRange(location: 0, length: mutable.length)
                    if fullRange.length > 0 {
                        mutable.addAttribute(.paragraphStyle, value: para, range: fullRange)
                    }
                    document.append(mutable)

                case let .listItem(ordered, index, checked, depth, spans):
                    let listMetrics = OrbitTextLineMetrics.resolve(
                        for: NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                        desiredLineSpacing: bodyLineSpacing
                    )
                    currentBlockExtraLeading = listMetrics.extraLeading
                    let indent = CGFloat(min(depth, 4)) * 18.0
                    let markerColumnWidth: CGFloat = ordered ? 26.0 : 18.0
                    let textStart = indent + markerColumnWidth
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = 0
                    para.minimumLineHeight = listMetrics.minimumLineHeight
                    para.paragraphSpacingBefore = spacingBefore
                    para.firstLineHeadIndent = indent
                    para.headIndent = textStart
                    para.tabStops = [NSTextTab(textAlignment: .left, location: textStart)]
                    para.lineBreakMode = .byWordWrapping
                    currentParagraphStyle = para

                    let markerText: String
                    let markerFont: NSFont
                    let markerColor: NSColor
                    if let checked {
                        markerText = checked ? "☑\t" : "☐\t"
                        markerFont = NSFont.systemFont(ofSize: max(12, (baseFontSize - 1).rounded()), weight: .regular)
                        markerColor = checked ? accentInkColor : mutedInkColor
                    } else if ordered {
                        markerText = "\(index).\t"
                        markerFont = OrbitStageMarkdownCache.monospacedDigitSystemFont(
                            size: max(12, (baseFontSize - 1).rounded()),
                            weight: .regular
                        )
                        markerColor = mutedInkColor
                    } else {
                        let bullets = ["•", "◦", "▪"]
                        markerText = "\(bullets[Int(depth) % bullets.count])\t"
                        markerFont = NSFont.systemFont(ofSize: baseFontSize, weight: .semibold)
                        markerColor = mutedInkColor
                    }

                    var markerAttrs: [NSAttributedString.Key: Any] = [
                        .font: markerFont,
                        .foregroundColor: markerColor,
                        .paragraphStyle: para,
                    ]
                    if listMetrics.baselineOffset > 0.01 {
                        markerAttrs[.baselineOffset] = listMetrics.baselineOffset
                    }
                    document.append(NSAttributedString(string: markerText, attributes: markerAttrs))

                    let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
                    let rendered = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
                        from: cleaned,
                        baseSize: baseFontSize,
                        baseWeight: .regular,
                        codeSize: codeFontSize,
                        lineSpacing: bodyLineSpacing,
                        textAlignment: .leading,
                        baseInkNSColor: proseInkColor,
                        inkTag: proseInkColor.hashValue,
                        isDark: palette.isDark,
                        highlightQuery: highlightQuery,
                        subagentMatcher: subagentMatcher,
                        subagentKeyTag: subagentKeyTag,
                        skipCacheWrite: true
                    )
                    let mutable = NSMutableAttributedString(attributedString: rendered)
                    let fullRange = NSRange(location: 0, length: mutable.length)
                    if fullRange.length > 0 {
                        mutable.addAttribute(.paragraphStyle, value: para, range: fullRange)
                    }
                    document.append(mutable)

                case let .blockQuote(spans):
                    let quoteMetrics = OrbitTextLineMetrics.resolve(
                        for: NSFont.systemFont(ofSize: baseFontSize, weight: .regular),
                        desiredLineSpacing: bodyLineSpacing
                    )
                    currentBlockExtraLeading = quoteMetrics.extraLeading
                    let para = NSMutableParagraphStyle()
                    para.lineSpacing = 0
                    para.minimumLineHeight = quoteMetrics.minimumLineHeight
                    para.paragraphSpacingBefore = spacingBefore
                    para.firstLineHeadIndent = 15.0
                    para.headIndent = 15.0
                    para.lineBreakMode = .byWordWrapping
                    currentParagraphStyle = para

                    let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
                    let rendered = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
                        from: cleaned,
                        baseSize: baseFontSize,
                        baseWeight: .regular,
                        codeSize: codeFontSize,
                        lineSpacing: bodyLineSpacing,
                        textAlignment: .leading,
                        baseInkNSColor: secondaryInkColor,
                        inkTag: secondaryInkColor.hashValue,
                        isDark: palette.isDark,
                        highlightQuery: highlightQuery,
                        subagentMatcher: subagentMatcher,
                        subagentKeyTag: subagentKeyTag,
                        skipCacheWrite: true
                    )
                    let mutable = NSMutableAttributedString(attributedString: rendered)
                    let fullRange = NSRange(location: 0, length: mutable.length)
                    if fullRange.length > 0 {
                        mutable.addAttribute(.paragraphStyle, value: para, range: fullRange)
                        mutable.addAttribute(.orbitBlockQuoteAccent, value: NSNumber(value: true), range: fullRange)
                    }
                    document.append(mutable)

                default:
                    break
                }

                if document.length == blockStart && idx > 0 {
                    document.deleteCharacters(in: NSRange(location: document.length - 1, length: 1))
                } else if let currentParagraphStyle {
                    lastParagraphStyle = currentParagraphStyle
                    lastBlockExtraLeading = currentBlockExtraLeading
                }
            }

            document.endEditing()
            return document.copy() as? NSAttributedString ?? document
        }
    }
}

// MARK: - Equatable Unified Prose Run View

struct OrbitMacRichProseBlockView: View, Equatable {
    let blocks: [FfiRichBlock]
    let topGap: CGFloat
    let baseFontSize: CGFloat
    let codeFontSize: CGFloat
    let bodyLineSpacing: CGFloat
    let compact: Bool
    let isBubble: Bool
    let isMutedTrace: Bool
    let highlightQuery: String
    let palette: OrbitPalette
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int
    var fillsColumnWidth: Bool = false
    let router: OrbitMacStageActionRouter

    @Environment(\.openURL) private var openURL

    static func == (lhs: OrbitMacRichProseBlockView, rhs: OrbitMacRichProseBlockView) -> Bool {
        lhs.router === rhs.router
            && lhs.topGap == rhs.topGap
            && lhs.compact == rhs.compact
            && lhs.isBubble == rhs.isBubble
            && lhs.isMutedTrace == rhs.isMutedTrace
            && lhs.fillsColumnWidth == rhs.fillsColumnWidth
            && lhs.baseFontSize == rhs.baseFontSize
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.bodyLineSpacing == rhs.bodyLineSpacing
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && FfiRichBlock.fastArrayEquals(lhs.blocks, rhs.blocks)
    }

    static func proseSignature(
        length: Int,
        blocks: [FfiRichBlock],
        baseFontSize: CGFloat,
        codeFontSize: CGFloat,
        bodyLineSpacing: CGFloat,
        compact: Bool,
        isBubble: Bool,
        isMutedTrace: Bool,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int
    ) -> Int {
        var blocksHasher = Hasher()
        blocksHasher.combine(blocks)
        return proseSignature(
            length: length,
            blocksHash: blocksHasher.finalize(),
            baseFontSize: baseFontSize,
            codeFontSize: codeFontSize,
            bodyLineSpacing: bodyLineSpacing,
            compact: compact,
            isBubble: isBubble,
            isMutedTrace: isMutedTrace,
            isDark: isDark,
            highlightQuery: highlightQuery,
            subagentKeyTag: subagentKeyTag
        )
    }

    static func proseSignature(
        length: Int,
        blocksHash: Int,
        baseFontSize: CGFloat,
        codeFontSize: CGFloat,
        bodyLineSpacing: CGFloat,
        compact: Bool,
        isBubble: Bool,
        isMutedTrace: Bool,
        isDark: Bool,
        highlightQuery: String,
        subagentKeyTag: Int
    ) -> Int {
        var h = Hasher()
        h.combine(length)
        h.combine(blocksHash)
        h.combine(baseFontSize)
        h.combine(codeFontSize)
        h.combine(bodyLineSpacing)
        h.combine(compact)
        h.combine(isBubble)
        h.combine(isMutedTrace)
        h.combine(isDark)
        h.combine(highlightQuery)
        h.combine(subagentKeyTag)
        return h.finalize()
    }

    var body: some View {
        let blocksHash: Int = {
            var h = Hasher()
            h.combine(blocks)
            return h.finalize()
        }()
        let nsAttr = OrbitStageProseDocumentBuilder.buildAttributedString(
            blocks: blocks,
            baseFontSize: baseFontSize,
            codeFontSize: codeFontSize,
            bodyLineSpacing: bodyLineSpacing,
            compact: compact,
            isBubble: isBubble,
            isMutedTrace: isMutedTrace,
            palette: palette,
            highlightQuery: highlightQuery,
            subagentMatcher: subagentMatcher,
            subagentKeyTag: subagentKeyTag,
            precomputedBlocksHash: blocksHash
        )
        if nsAttr.length > 0 {
            let sig = Self.proseSignature(
                length: nsAttr.length,
                blocksHash: blocksHash,
                baseFontSize: baseFontSize,
                codeFontSize: codeFontSize,
                bodyLineSpacing: bodyLineSpacing,
                compact: compact,
                isBubble: isBubble,
                isMutedTrace: isMutedTrace,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                subagentKeyTag: subagentKeyTag
            )
            OrbitMacInteractiveInlineTextView(
                attributed: nsAttr,
                signature: sig,
                isDark: palette.isDark,
                textAlignment: .leading,
                minLineHeight: ceil(baseFontSize + 2),
                selectionRole: .prose,
                fillsProposedWidth: fillsColumnWidth && !isBubble,
                onOpenURL: { url in
                    openURL(url)
                }
            )
            .padding(.top, topGap)
        }
    }
}
