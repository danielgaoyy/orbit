import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - O(1) Content-Hash-First Rich Block Equality

extension FfiRichBlock {
    /// Compares two `FfiRichBlock` values in O(1) for code blocks carrying Rust's precomputed
    /// `contentHash` (which UniFFI places *after* `rawCode` and `lines: [FfiHighlightedLine]`,
    /// causing synthesized `==` to compare every highlighted token before checking the hash).
    static func fastEquals(_ lhs: FfiRichBlock, _ rhs: FfiRichBlock) -> Bool {
        if case let (.codeBlock(lLang, lRaw, lLines, lDiagram, lHash),
                     .codeBlock(rLang, rRaw, rLines, rDiagram, rHash)) = (lhs, rhs) {
            if !lHash.isEmpty && !rHash.isEmpty {
                return lHash == rHash
                    && lLang == rLang
                    && lDiagram == rDiagram
                    && lLines.count == rLines.count
                    && lRaw.utf8.count == rRaw.utf8.count
            }
        }
        return lhs == rhs
    }

    static func fastArrayEquals(_ lhs: [FfiRichBlock], _ rhs: [FfiRichBlock]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for idx in lhs.indices {
            if !fastEquals(lhs[idx], rhs[idx]) {
                return false
            }
        }
        return true
    }
}

// MARK: - Equatable Per-Block Row Wrapper (Short-Circuits Settled 0..<B-1 Blocks in O(1) at 32ms Cadence)

struct OrbitMacMarkdownBlockRow: View, Equatable {
    let block: FfiRichBlock
    let topGap: CGFloat
    let baseFontSize: CGFloat
    let codeFontSize: CGFloat
    let bodyLineSpacing: CGFloat
    let compact: Bool
    let isBubble: Bool
    var isMutedTrace: Bool = false
    let highlightQuery: String
    let isStreamingTail: Bool
    var preferLightweightTables: Bool = false
    let palette: OrbitPalette
    let subagentMatcher: OrbitSubagentNameMatcher?
    let subagentKeyTag: Int
    let router: OrbitMacStageActionRouter

    static func == (lhs: OrbitMacMarkdownBlockRow, rhs: OrbitMacMarkdownBlockRow) -> Bool {
        lhs.router === rhs.router
            && lhs.isStreamingTail == rhs.isStreamingTail
            && lhs.preferLightweightTables == rhs.preferLightweightTables
            && lhs.topGap == rhs.topGap
            && lhs.compact == rhs.compact
            && lhs.isBubble == rhs.isBubble
            && lhs.isMutedTrace == rhs.isMutedTrace
            && lhs.baseFontSize == rhs.baseFontSize
            && lhs.codeFontSize == rhs.codeFontSize
            && lhs.bodyLineSpacing == rhs.bodyLineSpacing
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && FfiRichBlock.fastEquals(lhs.block, rhs.block)
    }

    var body: some View {
        blockContent
            .padding(.top, topGap)
    }

    @ViewBuilder
    private var blockContent: some View {
        let proseInk = OrbitMacStageMarkdownView.proseInk(
            palette,
            isBubble: isBubble,
            isMutedTrace: isMutedTrace
        )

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
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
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
                isStreamingTail: isStreamingTail,
                participatesInCrossBlockSelection: true
            )
            .equatable()
            .tracking(tracking)

        case let .paragraph(spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            let mediaLinks = OrbitMacStageMarkdownView.extractInlineAudioVideoLinks(from: cleaned)
            if let singleMedia = mediaLinks.first,
               mediaLinks.count == 1,
               OrbitMacStageMarkdownView.isParagraphOnlyMediaLink(cleaned, matching: singleMedia.url) {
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
            } else if let standaloneLatex = OrbitMacStageMarkdownView.extractStandaloneDisplayMath(from: cleaned) {
                OrbitMacMathBlockView(
                    latex: standaloneLatex,
                    isDisplay: true,
                    fontSize: baseFontSize,
                    palette: palette,
                    isStreaming: isStreamingTail
                )
                .equatable()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    if !cleaned.isEmpty {
                        OrbitMacRichInlineTextView(
                            spans: cleaned,
                            baseSize: baseFontSize,
                            baseWeight: .regular,
                            codeSize: codeFontSize,
                            lineSpacing: bodyLineSpacing,
                            foregroundColor: proseInk,
                            palette: palette,
                            highlightQuery: highlightQuery,
                            subagentMatcher: subagentMatcher,
                            subagentKeyTag: subagentKeyTag,
                            isStreamingTail: isStreamingTail,
                            participatesInCrossBlockSelection: true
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
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                listMarkerView(ordered: ordered, index: index, checked: checked, depth: depth)
                    .frame(minWidth: ordered ? 20 : 12, alignment: ordered ? .trailing : .center)
                OrbitMacRichInlineTextView(
                    spans: cleaned,
                    baseSize: baseFontSize,
                    baseWeight: .regular,
                    codeSize: codeFontSize,
                    lineSpacing: bodyLineSpacing,
                    foregroundColor: proseInk,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    isStreamingTail: isStreamingTail,
                    participatesInCrossBlockSelection: true
                )
                .equatable()
            }
            .padding(.leading, indent)

        case let .blockQuote(spans):
            let cleaned = OrbitMacStageMarkdownView.sanitizeDirectiveSpans(spans)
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
                    lineSpacing: bodyLineSpacing,
                    foregroundColor: palette.fgSecondary,
                    palette: palette,
                    highlightQuery: highlightQuery,
                    subagentMatcher: subagentMatcher,
                    subagentKeyTag: subagentKeyTag,
                    isStreamingTail: isStreamingTail,
                    participatesInCrossBlockSelection: true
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
            if let resolvedDiagram = OrbitMacDiagramLanguage.resolve(rustDiagramKind: diagramKind, language: language) {
                OrbitMacDiagramBlockView(
                    optionalStore: router.resolvedStore,
                    language: resolvedDiagram.rawValue,
                    source: rawCode,
                    palette: palette,
                    lines: lines,
                    contentHash: contentHash,
                    codeFontSize: codeFontSize,
                    highlightQuery: highlightQuery,
                    isStreaming: isStreamingTail,
                    onRenderDiagram: router.onRenderDiagram
                )
                .equatable()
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
                fontSize: max(12, (baseFontSize - 1).rounded()),
                codeSize: max(11, codeFontSize.rounded()),
                palette: palette,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag,
                preferLightweightCells: preferLightweightTables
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
            .equatable()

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
        depth: UInt8
    ) -> some View {
        if let checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: max(12, (baseFontSize - 2).rounded()), weight: .regular))
                .foregroundStyle(checked ? Color.accentColor : palette.fgMuted)
        } else if ordered {
            Text("\(index).")
                .font(.system(size: max(12, (baseFontSize - 1).rounded()), weight: .regular).monospacedDigit())
                .foregroundStyle(palette.fgMuted)
        } else {
            let bullets = ["•", "◦", "▪"]
            Text(bullets[Int(depth) % bullets.count])
                .font(.system(size: baseFontSize, weight: .semibold))
                .foregroundStyle(palette.fgMuted)
        }
    }
}
