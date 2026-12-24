import SwiftUI
import UIKit

// MARK: - RichMarkdownView Inline & Prose AttributedString Builders

extension RichMarkdownView {
    private static let strongMathCharacters = CharacterSet(
        charactersIn: "^=≤≥≠≈×÷±∞∑∫√∂∇∈∉⊂⊆∪∩∀∃→←↔⇒⇔αβγδεζηθικλμνξοπρστυφχψωΑΒΓΔΕΖΗΘΙΚΛΜΝΞΟΠΡΣΤΥΦΧΨΩ"
    )
    private static let binaryMathOperators = CharacterSet(charactersIn: "+-*<>")

    var inlineCodeFill: Color {
        currentPalette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.055)
    }

    func scaledBodyFont(weight: UIFont.Weight, italic: Bool = false) -> UIFont {
        OrbitDynamicType.scaledFont(
            size: 15,
            weight: weight,
            textStyle: .body,
            dynamicTypeSize: currentDynamicTypeSize,
            italic: italic,
            maximumPointSize: 28
        )
    }

    private func uiFont(
        size: CGFloat,
        weight: UIFont.Weight,
        textStyle: UIFont.TextStyle = .body,
        italic: Bool = false,
        monospaced: Bool = false,
        monospacedDigits: Bool = false,
        maximumPointSize: CGFloat = 28
    ) -> UIFont {
        OrbitDynamicType.scaledFont(
            size: size,
            weight: weight,
            textStyle: textStyle,
            dynamicTypeSize: currentDynamicTypeSize,
            italic: italic,
            monospaced: monospaced,
            monospacedDigits: monospacedDigits,
            maximumPointSize: maximumPointSize
        )
    }

    func bodyParagraphStyle(spacingAfter: CGFloat) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.bodyLineSpacing,
            referenceSize: 15,
            textStyle: .body,
            dynamicTypeSize: currentDynamicTypeSize
        )
        p.paragraphSpacing = spacingAfter
        return p
    }

    func buildPlainNSAttributed(
        _ text: String,
        color: UIColor,
        rootKey: String?
    ) -> (text: NSAttributedString, cacheKey: String?) {
        let dtToken = dynamicTypeToken
        let isDark = currentPalette.isDark
        let build: () -> NSAttributedString = {
            NSAttributedString(
                string: text,
                attributes: [
                    .font: scaledBodyFont(weight: .regular),
                    .foregroundColor: color,
                    .paragraphStyle: bodyParagraphStyle(spacingAfter: 0)
                ]
            )
        }
        if let rk = rowKey, let bv = blockVersion {
            let key = OrbitStyledTextCache.proseKey(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: 255,
                isDark: isDark,
                sizeCategory: dtToken
            )
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        if let rootKey {
            let key = "plain:\(isDark ? 1 : 0):\(dtToken):\(rootKey)"
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        return (build(), nil)
    }

    func buildCachedSingleInlineNSAttributed(
        _ spans: [FfiInlineSpan],
        cacheRowKey: String?,
        fallbackSegKey: String?,
        headingLevel: UInt8,
        baseColor: UIColor,
        paragraphStyle: NSParagraphStyle,
        sizeCategory: String
    ) -> (text: NSAttributedString, cacheKey: String?) {
        let isDark = currentPalette.isDark
        let build: () -> NSAttributedString = {
            buildInlineNSAttributed(spans, baseColor: baseColor, paragraphStyle: paragraphStyle)
        }
        if let rk = cacheRowKey, let bv = blockVersion {
            let key = OrbitStyledTextCache.proseKey(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: headingLevel,
                isDark: isDark,
                sizeCategory: sizeCategory
            )
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        if let fallbackSegKey {
            let key = "inl:\(isDark ? 1 : 0):h\(headingLevel):\(sizeCategory):\(fallbackSegKey)"
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        return (build(), nil)
    }

    func buildMergedProseNSAttributed(
        _ proseBlocks: [FfiRichBlock],
        cacheRowKey: String?,
        fallbackSegKey: String?,
        sizeCategory: String
    ) -> (text: NSAttributedString, cacheKey: String?) {
        let isDark = currentPalette.isDark
        if let rk = cacheRowKey, let bv = blockVersion {
            let leadingHeading: UInt8 = {
                if case let .heading(lvl, _)? = proseBlocks.first { return lvl }
                return 0
            }()
            let key = OrbitStyledTextCache.proseKey(
                rowKey: rk,
                blockVersion: bv,
                headingLevel: leadingHeading,
                isDark: isDark,
                sizeCategory: sizeCategory
            )
            let built = OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming) {
                buildMergedProseNSAttributedUncached(proseBlocks)
            }
            return (built, key)
        }
        if let fallbackSegKey {
            let key = "prose:\(isDark ? 1 : 0):\(sizeCategory):\(fallbackSegKey)"
            let built = OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming) {
                buildMergedProseNSAttributedUncached(proseBlocks)
            }
            return (built, key)
        }
        return (buildMergedProseNSAttributedUncached(proseBlocks), nil)
    }

    private func buildMergedProseNSAttributedUncached(_ proseBlocks: [FfiRichBlock]) -> NSAttributedString {
        let palette = currentPalette
        let dtSize = currentDynamicTypeSize
        let out = NSMutableAttributedString()
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiSecondary = UIColor(palette.fgSecondary)
        var lastFont = scaledBodyFont(weight: .regular)
        var lastParagraphStyle = bodyParagraphStyle(spacingAfter: 0)

        let bodyLineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.bodyLineSpacing,
            referenceSize: 15,
            textStyle: .body,
            dynamicTypeSize: dtSize
        )
        let headingLineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.subheadLineSpacing,
            referenceSize: 16,
            textStyle: .headline,
            dynamicTypeSize: dtSize
        )
        let indentStep = OrbitDynamicType.scaledValue(16, textStyle: .body, dynamicTypeSize: dtSize, maximum: 24)
        let markerGap = OrbitDynamicType.scaledValue(8, textStyle: .body, dynamicTypeSize: dtSize, maximum: 14)

        for (idx, block) in proseBlocks.enumerated() {
            let isFirst = idx == 0
            let isLast = idx == proseBlocks.count - 1
            if !isFirst {
                // Attribute the newline with the preceding block's font & paragraph style so TextKit 1
                // preserves paragraphSpacing / lineSpacing and never falls back to 12pt Helvetica.
                out.append(NSAttributedString(
                    string: "\n",
                    attributes: [
                        .font: lastFont,
                        .paragraphStyle: lastParagraphStyle
                    ]
                ))
            }

            switch block {
            case let .heading(level, spans):
                let p = NSMutableParagraphStyle()
                p.lineSpacing = headingLineSpacing
                p.paragraphSpacingBefore = isFirst ? 0 : (level <= 2 ? 12 : 8)
                p.paragraphSpacing = isLast ? 0 : 6
                let headingSize: CGFloat = level == 1 ? 18 : (level == 2 ? 16 : 15)
                let headingStyle: UIFont.TextStyle = level == 1 ? .title3 : .headline
                let headingMax: CGFloat = level == 1 ? 34 : (level == 2 ? 30 : 28)
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: headingSize,
                    textStyle: headingStyle,
                    maximumPointSize: headingMax,
                    isHeading: true,
                    paragraphStyle: p
                ))
                lastFont = uiFont(
                    size: headingSize,
                    weight: .semibold,
                    textStyle: headingStyle,
                    maximumPointSize: headingMax
                )
                lastParagraphStyle = p

            case let .paragraph(spans):
                let p = bodyParagraphStyle(spacingAfter: isLast ? 0 : 10)
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: 15,
                    textStyle: .body,
                    maximumPointSize: 28,
                    isHeading: false,
                    paragraphStyle: p
                ))
                lastFont = scaledBodyFont(weight: .regular)
                lastParagraphStyle = p

            case let .listItem(ordered, index, _, depth, spans):
                let nestedIndent = CGFloat(min(depth, 6)) * indentStep
                let markerText = ordered ? "\(index)." : ""
                let bulletGlyph: String = switch depth % 3 {
                case 1: "◦"
                case 2: "▪"
                default: "•"
                }
                let markerFont = ordered
                    ? uiFont(size: 13, weight: .medium, textStyle: .body, monospacedDigits: true, maximumPointSize: 24)
                    : uiFont(size: 15, weight: .semibold, textStyle: .body, maximumPointSize: 28)
                let measuredGlyphWidth = ((ordered ? markerText : bulletGlyph) as NSString)
                    .size(withAttributes: [.font: markerFont]).width
                let minOrderedGutter = OrbitDynamicType.scaledValue(26, textStyle: .body, dynamicTypeSize: dtSize, maximum: 48)
                let minBulletGutter = OrbitDynamicType.scaledValue(18, textStyle: .body, dynamicTypeSize: dtSize, maximum: 32)
                let markerGutter: CGFloat = ordered
                    ? max(minOrderedGutter, ceil(measuredGlyphWidth + markerGap))
                    : max(minBulletGutter, ceil(measuredGlyphWidth + markerGap))

                let p = NSMutableParagraphStyle()
                p.firstLineHeadIndent = 4 + nestedIndent
                p.headIndent = 4 + nestedIndent + markerGutter
                p.tabStops = [NSTextTab(textAlignment: .left, location: 4 + nestedIndent + markerGutter)]
                p.lineSpacing = bodyLineSpacing
                p.paragraphSpacing = isLast ? 0 : 6

                let marker = ordered ? "\(markerText)\t" : "\(bulletGlyph)\t"
                out.append(NSAttributedString(
                    string: marker,
                    attributes: [
                        .font: markerFont,
                        .foregroundColor: uiSecondary,
                        .paragraphStyle: p
                    ]
                ))
                out.append(buildInlineNSAttributed(
                    spans,
                    baseColor: uiPrimary,
                    baseSize: 15,
                    textStyle: .body,
                    maximumPointSize: 28,
                    isHeading: false,
                    paragraphStyle: p
                ))
                lastFont = scaledBodyFont(weight: .regular)
                lastParagraphStyle = p

            default:
                break
            }
        }
        return out
    }

    private func buildInlineNSAttributed(
        _ spans: [FfiInlineSpan],
        baseColor: UIColor,
        baseSize: CGFloat = 15,
        textStyle: UIFont.TextStyle = .body,
        maximumPointSize: CGFloat = 28,
        isHeading: Bool = false,
        paragraphStyle: NSParagraphStyle
    ) -> NSAttributedString {
        let palette = currentPalette
        let out = NSMutableAttributedString()
        let uiPrimary = UIColor(palette.fgPrimary)
        let uiCodeFill = UIColor(inlineCodeFill)
        let uiCodePill = OrbitInlinePillStyle(color: uiCodeFill)
        let uiLink = UIColor(palette.primary)
        let uiMathFg = UIColor(palette.accentSky)
        let uiMathBg = UIColor(palette.accentSky.opacity(palette.isDark ? 0.14 : 0.10))
        let uiMathPill = OrbitInlinePillStyle(color: uiMathBg)

        let cleanedSpans = splitInlineMathSpans(spans)
        let codeBaseSize: CGFloat = isHeading ? max(12, (baseSize * 0.87).rounded()) : 13
        let codeMaxSize: CGFloat = isHeading ? min(maximumPointSize, 26) : 24

        for span in cleanedSpans {
            var attrs: [NSAttributedString.Key: Any] = [
                .paragraphStyle: paragraphStyle
            ]
            let isMathSpan = !span.inlineCode && (span.mathMl != nil || span.mathUnicode != nil || span.mathComplex)
            if isMathSpan {
                attrs[.font] = uiFont(
                    size: max(13, baseSize - 1),
                    weight: .regular,
                    textStyle: textStyle,
                    italic: true,
                    maximumPointSize: maximumPointSize
                )
                attrs[.foregroundColor] = uiMathFg
                attrs[.orbitInlinePill] = uiMathPill
                if span.mathComplex,
                   let mathUrl = OrbitStageLinkLogic.encodeMathLightboxURL(tex: span.text, mathMl: span.mathMl) {
                    attrs[.link] = mathUrl
                }
            } else if span.inlineCode {
                attrs[.font] = uiFont(
                    size: codeBaseSize,
                    weight: .regular,
                    textStyle: .footnote,
                    monospaced: true,
                    maximumPointSize: codeMaxSize
                )
                attrs[.foregroundColor] = uiPrimary
                attrs[.orbitInlinePill] = uiCodePill
            } else if isHeading {
                attrs[.font] = uiFont(
                    size: baseSize,
                    weight: .semibold,
                    textStyle: textStyle,
                    italic: span.italic,
                    maximumPointSize: maximumPointSize
                )
                attrs[.foregroundColor] = baseColor
            } else {
                attrs[.font] = uiFont(
                    size: baseSize,
                    weight: span.bold ? .semibold : .regular,
                    textStyle: textStyle,
                    italic: span.italic,
                    maximumPointSize: maximumPointSize
                )
                attrs[.foregroundColor] = baseColor
            }

            if span.strikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let rawUrl = span.linkUrl {
                if rawUrl == "orbit-pending://link" {
                    attrs[.foregroundColor] = uiLink.withAlphaComponent(0.82)
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attrs[.underlineColor] = uiLink.withAlphaComponent(0.35)
                } else if let safeUrl = OrbitStageLinkLogic.encodeLinkAttributeURL(rawUrl: rawUrl) {
                    attrs[.link] = safeUrl
                    attrs[.foregroundColor] = uiLink
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attrs[.underlineColor] = uiLink.withAlphaComponent(0.55)
                }
            }

            let renderedText: String
            if isMathSpan {
                let rawMath: String
                if let unicode = span.mathUnicode, !unicode.isEmpty {
                    rawMath = unicode
                } else {
                    let formatted = OrbitMathFormatter.format(span.text)
                    let leading = span.text.hasPrefix(" ") ? " " : ""
                    let trailing = (span.text.hasSuffix(" ") && span.text.count > 1) ? " " : ""
                    rawMath = formatted.isEmpty ? span.text : "\(leading)\(formatted)\(trailing)"
                }
                renderedText = OrbitInlineCodeTextLogic.displayText(forInlinePill: rawMath)
            } else if span.inlineCode {
                renderedText = OrbitInlineCodeTextLogic.displayText(forInlinePill: span.text)
            } else {
                renderedText = span.text
            }
            out.append(NSAttributedString(string: renderedText, attributes: attrs))
        }
        return out
    }

    // MARK: - Inline Math Detection & Splitting

    private static func isEscapedDollar(in text: String, at index: String.Index) -> Bool {
        var backslashes = 0
        var cursor = index
        while cursor > text.startIndex {
            let prev = text.index(before: cursor)
            if text[prev] == "\\" {
                backslashes += 1
                cursor = prev
            } else {
                break
            }
        }
        return backslashes % 2 == 1
    }

    private static func isASCIIAlphanumeric(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }

    private static func findUnescapedDollar(in text: String, from start: String.Index) -> String.Index? {
        var idx = start
        while idx < text.endIndex {
            guard let found = text[idx...].firstIndex(of: "$") else { return nil }
            if !isEscapedDollar(in: text, at: found) {
                return found
            }
            idx = text.index(after: found)
        }
        return nil
    }

    private static func findUnescapedDoubleDollar(in text: String, from start: String.Index) -> Range<String.Index>? {
        var idx = start
        while idx < text.endIndex {
            guard let range = text.range(of: "$$", range: idx..<text.endIndex) else { return nil }
            if !isEscapedDollar(in: text, at: range.lowerBound) {
                return range
            }
            idx = text.index(after: range.lowerBound)
        }
        return nil
    }

    private static func isComplexLaTeX(_ inner: String) -> Bool {
        inner.contains("\\frac")
            || inner.contains("\\dfrac")
            || inner.contains("\\tfrac")
            || inner.contains("\\sum")
            || inner.contains("\\int")
            || inner.contains("\\prod")
            || inner.contains("\\lim")
            || inner.contains("\\begin{")
            || inner.contains("\\sqrt{")
            || inner.contains("\\binom")
    }

    private static func containsLaTeXCommand(_ inner: String) -> Bool {
        var idx = inner.startIndex
        while let slash = inner[idx...].firstIndex(of: "\\") {
            let next = inner.index(after: slash)
            if next < inner.endIndex, inner[next].isASCII, inner[next].isLetter {
                return true
            }
            if next >= inner.endIndex { break }
            idx = inner.index(after: next)
        }
        return false
    }

    private static func containsMathSubscript(_ inner: String) -> Bool {
        var idx = inner.startIndex
        while let under = inner[idx...].firstIndex(of: "_") {
            let next = inner.index(after: under)
            if next < inner.endIndex {
                let ch = inner[next]
                if ch == "{" { return true }
                if ch.isASCII && (ch.isNumber || ch.isLetter) {
                    let afterCh = inner.index(after: next)
                    // Allow single-character subscripts like `x_i`, `a_0`, `x_1 + y_2`, while rejecting snake_case words like `foo_bar`.
                    if afterCh == inner.endIndex || !inner[afterCh].isLetter {
                        let hasMultiLetterPrefix: Bool = {
                            guard under > inner.startIndex else { return false }
                            let p1 = inner.index(before: under)
                            guard p1 > inner.startIndex else { return false }
                            let p2 = inner.index(before: p1)
                            return inner[p1].isLetter && inner[p2].isLetter
                        }()
                        if !hasMultiLetterPrefix || ch.isNumber {
                            return true
                        }
                    }
                }
            }
            idx = next
        }
        return false
    }

    private static func isSimpleMathFunction(_ inner: String) -> Bool {
        guard inner.count >= 4, inner.count <= 20,
              let first = inner.first, first.isASCII, first.isLetter,
              inner.last == ")" else {
            return false
        }
        let secondIdx = inner.index(after: inner.startIndex)
        guard inner[secondIdx] == "(" else { return false }
        let arg = inner[inner.index(after: secondIdx)..<inner.index(before: inner.endIndex)]
        return !arg.isEmpty && !arg.contains("(") && !arg.contains(")")
    }

    private static func looksLikeInlineMath(_ inner: String) -> Bool {
        guard let first = inner.first, let last = inner.last else { return false }
        // Strict Pandoc/GFM flanking rules: no leading/trailing whitespace or line breaks.
        guard !first.isWhitespace, !last.isWhitespace, !inner.contains("\n"), !inner.contains("\r") else {
            return false
        }
        // Reject shell/env variable names (`$HOME$`, `$ORBIT_HOME$`, `$PATH_2$`).
        if inner.count >= 2 && inner.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") }) {
            return false
        }
        // Reject file paths and URLs.
        if inner.contains("://") || inner.hasPrefix("/") || inner.hasSuffix("/") || inner.contains("./") {
            return false
        }
        let hasCommand = containsLaTeXCommand(inner)
        let hasStrongMath = inner.rangeOfCharacter(from: strongMathCharacters) != nil
        // Reject bare currency or numbers like `$10` or `$3.14` unless paired with math syntax.
        if first.isNumber && !hasCommand && !hasStrongMath {
            return false
        }
        if hasCommand || hasStrongMath {
            return true
        }
        if containsMathSubscript(inner) {
            return true
        }
        // Single slash fraction between short tokens without file extension dots (e.g. `a/b`, `n/2`).
        if inner.contains("/") {
            let parts = inner.split(separator: "/", omittingEmptySubsequences: false)
            if parts.count == 2 {
                let lhs = parts[0].trimmingCharacters(in: .whitespaces)
                let rhs = parts[1].trimmingCharacters(in: .whitespaces)
                if !lhs.isEmpty && !rhs.isEmpty && lhs.count <= 6 && rhs.count <= 6
                    && !lhs.contains(".") && !rhs.contains(".") {
                    return true
                }
            }
            return false
        }
        if inner.rangeOfCharacter(from: binaryMathOperators) != nil {
            if inner.contains("+") || inner.contains("*") || inner.contains("<") || inner.contains(">") {
                return true
            }
            // For `-`, avoid matching ordinary hyphenated prose like `foo-bar`.
            if inner.contains(" - ") || first == "-" || inner.contains(where: { $0.isNumber }) {
                return true
            }
            let parts = inner.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 && parts[0].count == 1 && parts[1].count == 1 {
                return true
            }
            return false
        }
        // Single ASCII math variable (`$x$`, `$n$`, `$N$`).
        if inner.count == 1 && first.isASCII && first.isLetter {
            return true
        }
        return isSimpleMathFunction(inner)
    }

    private func splitInlineMathSpans(_ spans: [FfiInlineSpan]) -> [FfiInlineSpan] {
        var result: [FfiInlineSpan] = []
        result.reserveCapacity(spans.count)
        for span in spans {
            if span.inlineCode || span.linkUrl != nil || span.mathMl != nil || span.mathUnicode != nil || !span.text.contains("$") {
                result.append(span)
                continue
            }
            let text = span.text
            var cursor = text.startIndex
            while cursor < text.endIndex {
                guard let openIdx = Self.findUnescapedDollar(in: text, from: cursor) else {
                    let rem = String(text[cursor...])
                    if !rem.isEmpty {
                        result.append(FfiInlineSpan(text: rem, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                    }
                    break
                }
                let afterOpen = text.index(after: openIdx)
                if afterOpen < text.endIndex && text[afterOpen] == "$" {
                    let afterDoubleOpen = text.index(after: afterOpen)
                    if afterDoubleOpen < text.endIndex,
                       let closeDoubleRange = Self.findUnescapedDoubleDollar(in: text, from: afterDoubleOpen) {
                        let inner = String(text[afterDoubleOpen..<closeDoubleRange.lowerBound])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !inner.isEmpty {
                            let prefix = String(text[cursor..<openIdx])
                            if !prefix.isEmpty {
                                result.append(FfiInlineSpan(text: prefix, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                            }
                            let formatted = OrbitMathFormatter.format(inner)
                            result.append(FfiInlineSpan(
                                text: inner,
                                bold: false,
                                italic: true,
                                strikethrough: false,
                                inlineCode: false,
                                linkUrl: nil,
                                // Never forward untrusted raw TeX as MathML HTML.
                                mathMl: nil,
                                mathUnicode: formatted.isEmpty ? inner : formatted,
                                mathComplex: Self.isComplexLaTeX(inner)
                            ))
                            cursor = closeDoubleRange.upperBound
                            continue
                        }
                    }
                    let nextCursor = text.index(after: afterOpen)
                    let slice = String(text[cursor..<nextCursor])
                    result.append(FfiInlineSpan(text: slice, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                    cursor = nextCursor
                    continue
                }

                let hasAlnumBeforeOpen: Bool = {
                    guard openIdx > text.startIndex else { return false }
                    return Self.isASCIIAlphanumeric(text[text.index(before: openIdx)])
                }()
                if !hasAlnumBeforeOpen,
                   afterOpen < text.endIndex,
                   let closeIdx = Self.findUnescapedDollar(in: text, from: afterOpen),
                   openIdx != closeIdx {
                    let afterClose = text.index(after: closeIdx)
                    let closesIntoDouble = afterClose < text.endIndex && text[afterClose] == "$"
                    let hasAlnumAfterClose = afterClose < text.endIndex && Self.isASCIIAlphanumeric(text[afterClose])
                    let inner = String(text[afterOpen..<closeIdx])
                    if !closesIntoDouble && !hasAlnumAfterClose && Self.looksLikeInlineMath(inner) {
                        let prefix = String(text[cursor..<openIdx])
                        if !prefix.isEmpty {
                            result.append(FfiInlineSpan(text: prefix, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                        }
                        let formatted = OrbitMathFormatter.format(inner)
                        result.append(FfiInlineSpan(
                            text: inner,
                            bold: false,
                            italic: true,
                            strikethrough: false,
                            inlineCode: false,
                            linkUrl: nil,
                            // Never forward untrusted raw TeX as MathML HTML.
                            mathMl: nil,
                            mathUnicode: formatted.isEmpty ? inner : formatted,
                            mathComplex: Self.isComplexLaTeX(inner)
                        ))
                        cursor = afterClose
                        continue
                    }
                }
                let nextCursor = text.index(after: openIdx)
                let slice = String(text[cursor..<nextCursor])
                result.append(FfiInlineSpan(text: slice, bold: span.bold, italic: span.italic, strikethrough: span.strikethrough, inlineCode: false, linkUrl: nil, mathMl: nil))
                cursor = nextCursor
            }
        }
        return result
    }

    // MARK: - SwiftUI AttributedString Builder for Tables (H-13 & H-14)

    func buildTableCellAttributed(
        _ spans: [FfiInlineSpan],
        baseColor: Color,
        isHeader: Bool,
        cacheKey: String?
    ) -> AttributedString {
        let palette = currentPalette
        let dtSize = currentDynamicTypeSize
        let cellTextSize = OrbitDynamicType.scaledValue(13, textStyle: .subheadline, dynamicTypeSize: dtSize, maximum: 22)
        let cellCodeSize = OrbitDynamicType.scaledValue(12, textStyle: .footnote, dynamicTypeSize: dtSize, maximum: 20)
        let builder: () -> AttributedString = {
            var result = AttributedString()
            let processedSpans = splitInlineMathSpans(spans)
            for span in processedSpans {
                let isMath = !span.inlineCode && (span.mathMl != nil || span.mathUnicode != nil || span.mathComplex)
                let cellText: String
                if isMath {
                    if let uni = span.mathUnicode, !uni.isEmpty {
                        cellText = uni
                    } else {
                        cellText = OrbitMathFormatter.format(span.text)
                    }
                } else {
                    cellText = span.text
                }
                var part = AttributedString(cellText)
                if isMath {
                    part.font = .system(size: cellTextSize, weight: .regular, design: .default).italic()
                    part.foregroundColor = palette.accentSky
                    part.backgroundColor = palette.accentSky.opacity(palette.isDark ? 0.14 : 0.10)
                    if span.mathComplex,
                       let mathUrl = OrbitStageLinkLogic.encodeMathLightboxURL(tex: span.text, mathMl: span.mathMl) {
                        part.link = mathUrl
                    }
                } else if span.inlineCode {
                    part.font = .system(size: cellCodeSize, weight: .regular, design: .monospaced)
                    part.foregroundColor = palette.fgPrimary
                    part.backgroundColor = inlineCodeFill
                } else if isHeader {
                    part.font = .system(size: cellTextSize, weight: .semibold, design: .default)
                    part.foregroundColor = baseColor
                } else if span.bold && span.italic {
                    part.font = .system(size: cellTextSize, weight: .semibold, design: .default).italic()
                    part.foregroundColor = baseColor
                } else if span.bold {
                    part.font = .system(size: cellTextSize, weight: .semibold, design: .default)
                    part.foregroundColor = baseColor
                } else if span.italic {
                    part.font = .system(size: cellTextSize, weight: .regular, design: .default).italic()
                    part.foregroundColor = baseColor
                } else {
                    part.font = .system(size: cellTextSize, weight: .regular, design: .default)
                    part.foregroundColor = baseColor
                }

                if span.strikethrough {
                    part.strikethroughStyle = .single
                }
                if let rawUrl = span.linkUrl {
                    if rawUrl == "orbit-pending://link" {
                        part.foregroundColor = palette.primary.opacity(0.82)
                        part.underlineStyle = .single
                    } else if let safeUrl = OrbitStageLinkLogic.encodeLinkAttributeURL(rawUrl: rawUrl) {
                        part.link = safeUrl
                        part.foregroundColor = palette.primary
                        part.underlineStyle = .single
                    }
                }
                result.append(part)
            }
            return result
        }
        if let cacheKey {
            return OrbitStyledTextCache.shared.swiftAttributedString(
                forKey: cacheKey,
                isStreaming: isStreaming,
                build: builder
            )
        }
        return builder()
    }
}
