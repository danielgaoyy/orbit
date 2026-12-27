import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Unified Inline Span Tokenizer (Shared by SwiftUI AttributedString & AppKit TextKit)

enum OrbitInlineSpanTokenizer {
    enum Piece {
        case plain(text: String, span: FfiInlineSpan)
        case orbitLink(text: String, rawLink: String, span: FfiInlineSpan)
        case pendingLink(text: String, span: FfiInlineSpan)
        case subagentLink(
            text: String,
            agentId: String,
            title: String,
            rawLink: String,
            span: FfiInlineSpan,
            emphasizeWeight: Bool
        )
    }

    private static let inlineAgentSchemeRegex = try? NSRegularExpression(
        pattern: #"(?:agent://([A-Za-z0-9._:@/-]+))|(?:(?<![A-Za-z0-9._-])@([A-Za-z0-9][A-Za-z0-9._-]{1,63}))"#
    )

    static func tokenize(
        spans: [FfiInlineSpan],
        subagentMatcher: OrbitSubagentNameMatcher?
    ) -> [Piece] {
        var pieces: [Piece] = []
        pieces.reserveCapacity(spans.count)

        func appendSubagentNameMatched(
            _ chunk: String,
            span: FfiInlineSpan
        ) {
            guard !chunk.isEmpty else { return }
            guard let subagentMatcher else {
                pieces.append(.plain(text: chunk, span: span))
                return
            }
            for seg in subagentMatcher.splitText(chunk) {
                switch seg {
                case let .text(plainChunk):
                    guard !plainChunk.isEmpty else { continue }
                    pieces.append(.plain(text: plainChunk, span: span))
                case let .subagent(matchedText, node):
                    let targetId = node.childAgentId ?? node.key
                    pieces.append(.subagentLink(
                        text: matchedText,
                        agentId: targetId,
                        title: node.title,
                        rawLink: "",
                        span: span,
                        emphasizeWeight: true
                    ))
                }
            }
        }

        for span in spans {
            let text = (span.mathUnicode?.isEmpty == false ? span.mathUnicode : nil) ?? span.text
            guard !text.isEmpty else { continue }

            if let rawLink = span.linkUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !rawLink.isEmpty {
                if rawLink == OrbitMacStageMarkdownView.pendingStreamingLinkURL {
                    pieces.append(.pendingLink(text: text, span: span))
                } else if let subagent = OrbitMacStageMarkdownView.parseAgentScheme(rawLink) {
                    let resolvedTitle = text.isEmpty ? subagent.title : text
                    pieces.append(.subagentLink(
                        text: text,
                        agentId: subagent.agentId,
                        title: resolvedTitle,
                        rawLink: rawLink,
                        span: span,
                        emphasizeWeight: false
                    ))
                } else {
                    pieces.append(.orbitLink(text: text, rawLink: rawLink, span: span))
                }
                continue
            }

            if span.inlineCode {
                if let matchedNode = subagentMatcher?.matchExact(text) {
                    let targetId = matchedNode.childAgentId ?? matchedNode.key
                    pieces.append(.subagentLink(
                        text: text,
                        agentId: targetId,
                        title: matchedNode.title,
                        rawLink: "",
                        span: span,
                        emphasizeWeight: false
                    ))
                } else {
                    pieces.append(.plain(text: text, span: span))
                }
                continue
            }

            if (text.contains("agent://") || (subagentMatcher != nil && text.contains("@"))),
               let regex = inlineAgentSchemeRegex {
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
                                appendSubagentNameMatched(String(text[cursor..<fullRange.lowerBound]), span: span)
                            }
                            pieces.append(.subagentLink(
                                text: token,
                                agentId: resolvedLink.agentId,
                                title: resolvedLink.title,
                                rawLink: "",
                                span: span,
                                emphasizeWeight: true
                            ))
                            cursor = fullRange.upperBound
                            emittedAnyLink = true
                        }
                    }
                    if emittedAnyLink {
                        if cursor < text.endIndex {
                            appendSubagentNameMatched(String(text[cursor..<text.endIndex]), span: span)
                        }
                        continue
                    }
                }
            }

            appendSubagentNameMatched(text, span: span)
        }

        return pieces
    }

    /// Determines whether inline spans require AppKit `OrbitInlineLinkTextView`.
    /// Settled markdown links (`span.linkUrl` present after closing `)`) and settled subagent mentions
    /// mount `OrbitInlineLinkTextView` immediately even while the trailing prose of the block is still
    /// streaming, eliminating mid-turn `SwiftUI.Text -> OrbitInlineLinkTextView` layout swaps!
    static func shouldUseInteractiveAppKitText(
        spans: [FfiInlineSpan],
        isStreamingTail: Bool = false,
        subagentMatcher: OrbitSubagentNameMatcher?,
        prefersAppKitInlineCodePills: Bool = false
    ) -> Bool {
        guard !spans.isEmpty else { return false }
        if prefersAppKitInlineCodePills && !isStreamingTail && spans.contains(where: \.inlineCode) {
            return true
        }
        // Fast pre-check: explicit markdown links (`[label](url)`) only materialize in `FfiInlineSpan`
        // once the closing `)` has streamed in, so they are always syntactically settled!
        if spans.contains(where: {
            if let link = $0.linkUrl, !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }) {
            return true
        }

        // Quick rejection when no `agent://` and no `subagentMatcher` exist.
        if subagentMatcher == nil && !spans.contains(where: { !$0.inlineCode && $0.text.contains("agent://") }) {
            return false
        }

        let pieces = tokenize(spans: spans, subagentMatcher: subagentMatcher)
        for (idx, piece) in pieces.enumerated() {
            switch piece {
            case .orbitLink, .pendingLink:
                return true
            case let .subagentLink(_, _, _, _, span, _):
                if !isStreamingTail {
                    return true
                }
                // During active tail streaming, treat the subagent link as settled as soon as either:
                // - it comes from a closed inline-code span (`\`Worker\``), OR
                // - another piece already follows it (`idx < pieces.count - 1`, e.g. trailing space/prose).
                if span.inlineCode || idx < pieces.count - 1 {
                    return true
                }
            case .plain:
                continue
            }
        }
        return false
    }
}

// MARK: - Rich Inline AttributedString & NSAttributedString Builders

extension OrbitMacStageMarkdownView {
    private static let searchHighlightFillColor = Color(red: 0.98, green: 0.80, blue: 0.08).opacity(0.65)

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
            let linkInk = OrbitPalette.linkColor(isDark: isDark)
            let linkLine = OrbitPalette.linkUnderlineColor(isDark: isDark)
            let pieces = OrbitInlineSpanTokenizer.tokenize(spans: spans, subagentMatcher: subagentMatcher)

            for piece in pieces {
                switch piece {
                case let .plain(text, span):
                    result.append(styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: baseWeight,
                        codeSize: codeSize,
                        isDark: isDark
                    ))

                case let .pendingLink(text, span):
                    var attrPiece = styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: baseWeight,
                        codeSize: codeSize,
                        isDark: isDark
                    )
                    attrPiece.foregroundColor = linkInk.opacity(0.84)
                    if !span.inlineCode {
                        attrPiece.underlineStyle = Text.LineStyle(pattern: .solid, color: linkLine.opacity(0.75))
                    }
                    result.append(attrPiece)

                case let .orbitLink(text, rawLink, span):
                    var attrPiece = styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: baseWeight,
                        codeSize: codeSize,
                        isDark: isDark
                    )
                    attrPiece.foregroundColor = linkInk
                    if !span.inlineCode {
                        attrPiece.underlineStyle = Text.LineStyle(pattern: .solid, color: linkLine)
                    }
                    if let url = encodeOrbitLinkURL(rawLink) {
                        attrPiece.link = url
                    }
                    result.append(attrPiece)

                case let .subagentLink(text, agentId, title, _, span, emphasizeWeight):
                    var attrPiece = styledSpanPiece(
                        text: text,
                        span: span,
                        baseSize: baseSize,
                        baseWeight: emphasizeWeight ? .medium : baseWeight,
                        codeSize: codeSize,
                        isDark: isDark
                    )
                    attrPiece.foregroundColor = linkInk
                    attrPiece.underlineStyle = Text.LineStyle(
                        pattern: .dot,
                        color: linkInk.opacity(isDark ? 0.44 : 0.40)
                    )
                    if let url = encodeSubagentLinkURL(agentId: agentId, title: title) {
                        attrPiece.link = url
                    }
                    result.append(attrPiece)
                }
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
            let inlineCodeSize = max(12, min(codeSize.rounded(), (baseSize * 0.87).rounded(.toNearestOrAwayFromZero)))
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
            attributed[range].backgroundColor = searchHighlightFillColor
            attributed[range].foregroundColor = Color.black
            // Clear bridged AppKit foreground color (used by syntax-highlighted code blocks) so dark-mode
            // light syntax colors never override the dark search-highlight ink over yellow background.
            attributed[range].appKit.foregroundColor = .black
            searchStart = range.upperBound
        }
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
        subagentKeyTag: Int = 0,
        mathSnapshotVersion: UInt64 = 0,
        skipCacheWrite: Bool = false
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
            subagentKeyTag: subagentKeyTag,
            mathSnapshotVersion: mathSnapshotVersion,
            skipCacheWrite: skipCacheWrite
        ) {
            let nsBaseWeight: NSFont.Weight = switch baseWeight {
            case .bold: .bold
            case .semibold: .semibold
            case .medium: .medium
            default: .regular
            }
            let baseMetricsFont = NSFont.systemFont(ofSize: baseSize, weight: nsBaseWeight)
            let lineMetrics = OrbitTextLineMetrics.resolve(
                for: baseMetricsFont,
                desiredLineSpacing: lineSpacing
            )

            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = 0
            paragraph.minimumLineHeight = lineMetrics.minimumLineHeight
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.alignment = switch textAlignment {
            case .leading: .left
            case .center: .center
            case .trailing: .right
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
                    let inlineCodeSize = max(12, min(codeSize.rounded(), (baseSize * 0.87).rounded(.toNearestOrAwayFromZero)))
                    font = OrbitStageMarkdownCache.monospacedFont(size: inlineCodeSize, bold: span.bold, italic: false)
                } else if span.mathMl?.isEmpty == false || span.mathUnicode?.isEmpty == false {
                    font = OrbitPlatformDensity.resolveSerifItalicNSFont(size: baseSize, weight: effectiveWeight)
                } else {
                    font = OrbitPlatformDensity.resolveNSFont(
                        family: nil,
                        size: baseSize,
                        weight: effectiveWeight,
                        italic: span.italic,
                        monospaced: false
                    )
                }
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: span.bold ? primaryBoldColor : baseInkNSColor,
                    .paragraphStyle: paragraph,
                ]
                if lineMetrics.baselineOffset > 0.01 {
                    attrs[.baselineOffset] = lineMetrics.baselineOffset
                }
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
            func appendInlineMath(
                latex: String,
                unicodeFallback: String?,
                span: FfiInlineSpan
            ) {
                let mathInk = span.bold ? primaryBoldColor : baseInkNSColor
                if let nativeAttr = OrbitMathLatexRenderer.renderNativeInlineAttributedString(
                    latex: latex,
                    baseSize: baseSize,
                    baseBaselineOffset: lineMetrics.baselineOffset,
                    textColor: mathInk,
                    paragraphStyle: paragraph
                ) {
                    mutable.append(nativeAttr)
                    return
                }
                let fallbackText: String = {
                    if let unicodeFallback, !unicodeFallback.isEmpty {
                        return unicodeFallback
                    }
                    let converted = OrbitMathLatexRenderer.latexToUnicodeFallback(latex)
                    return converted.isEmpty ? latex : converted
                }()
                if let cached = OrbitMathLatexRenderer.shared.peekCached(
                    latex: latex,
                    isDisplay: false,
                    isDark: isDark,
                    fontSize: baseSize
                ) {
                    let attachment = NSTextAttachment()
                    attachment.image = cached.image
                    let verticalShift = -max(1.5, (cached.logicalSize.height - baseSize) * 0.35)
                    attachment.bounds = CGRect(
                        x: 0,
                        y: verticalShift,
                        width: cached.logicalSize.width,
                        height: cached.logicalSize.height
                    )
                    let attached = NSMutableAttributedString(attachment: attachment)
                    var attachAttrs: [NSAttributedString.Key: Any] = [
                        .paragraphStyle: paragraph,
                        .orbitCopyText: fallbackText,
                    ]
                    if lineMetrics.baselineOffset > 0.01 {
                        attachAttrs[.baselineOffset] = lineMetrics.baselineOffset
                    }
                    attached.addAttributes(attachAttrs, range: NSRange(location: 0, length: attached.length))
                    mutable.append(attached)
                    return
                }
                let fallbackFont = OrbitPlatformDensity.resolveSerifItalicNSFont(
                    size: baseSize,
                    weight: span.bold ? .semibold : nsBaseWeight
                )
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: fallbackFont,
                    .foregroundColor: mathInk,
                    .paragraphStyle: paragraph,
                ]
                if lineMetrics.baselineOffset > 0.01 {
                    attrs[.baselineOffset] = lineMetrics.baselineOffset
                }
                mutable.append(NSAttributedString(string: fallbackText, attributes: attrs))
            }

            let pieces = OrbitInlineSpanTokenizer.tokenize(spans: spans, subagentMatcher: subagentMatcher)

            for piece in pieces {
                switch piece {
                case let .plain(text, span):
                    if span.mathMl?.isEmpty == false {
                        let latexSource = span.text.isEmpty ? text : span.text
                        appendInlineMath(
                            latex: latexSource,
                            unicodeFallback: span.mathUnicode,
                            span: span
                        )
                    } else if !span.inlineCode && span.linkUrl == nil && text.contains("$") {
                        let parts = OrbitMacRichInlineTextView.splitInlineDollarMath(text)
                        if parts.contains(where: \.isMath) {
                            let plainAttrs = makeAttributes(for: span)
                            for part in parts {
                                if part.isMath {
                                    appendInlineMath(
                                        latex: part.text,
                                        unicodeFallback: nil,
                                        span: span
                                    )
                                } else if !part.text.isEmpty {
                                    mutable.append(NSAttributedString(string: part.text, attributes: plainAttrs))
                                }
                            }
                        } else {
                            mutable.append(NSAttributedString(string: text, attributes: makeAttributes(for: span)))
                        }
                    } else {
                        mutable.append(NSAttributedString(string: text, attributes: makeAttributes(for: span)))
                    }

                case let .pendingLink(text, span):
                    var attrs = makeAttributes(for: span)
                    attrs[.foregroundColor] = linkColor.withAlphaComponent(0.84)
                    if !span.inlineCode {
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                        attrs[.underlineColor] = linkUnderlineColor.withAlphaComponent(isDark ? 0.26 : 0.22)
                    }
                    mutable.append(NSAttributedString(string: text, attributes: attrs))

                case let .orbitLink(text, rawLink, span):
                    var attrs = makeAttributes(for: span)
                    attrs[.foregroundColor] = linkColor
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
                    mutable.append(NSAttributedString(string: text, attributes: attrs))

                case let .subagentLink(text, agentId, title, rawLink, span, emphasizeWeight):
                    var attrs = makeAttributes(
                        for: span,
                        weightOverride: emphasizeWeight ? .medium : nil
                    )
                    attrs[.foregroundColor] = linkColor
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                    attrs[.underlineColor] = agentUnderlineColor
                    attrs[.orbitLinkKind] = "agent"
                    attrs[.orbitLinkTooltip] = linkTooltip(for: rawLink, subagentTitle: title)
                    if let url = encodeSubagentLinkURL(agentId: agentId, title: title) {
                        attrs[.link] = url
                    }
                    mutable.append(NSAttributedString(string: text, attributes: attrs))
                }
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

    // MARK: - Link Encoding, Decoding & Hover Tooltips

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

    static func parseAgentScheme(_ raw: String) -> (agentId: String, title: String)? {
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
}
