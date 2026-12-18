import AppKit
import Foundation

// MARK: - Rich AppKit Attributed-Text Builder & Raycast-Grade Stream Block Entries

/// Flattened, layout-ready block entry consumed by `OrbitStageDocumentView`.
public struct OrbitStageRenderEntry: Equatable {
    public enum Kind: Equatable {
        case userPrompt
        case assistantProse
        case heading(level: UInt8)
        case codeBlock(language: String, rawCode: String)
        case blockQuote
        case executionSummary(countLabel: String, hasFailure: Bool)
        case diffCard(files: [FfiTurnFileDiffSummary])
        case mediaCard(pathOrUrl: String, alt: String, mediaKind: String)
        case notice(level: String)
        case horizontalRule
    }

    public let blockKey: String
    public let turnKey: String
    public let kind: Kind
    public let attributedText: NSAttributedString
    public let plainText: String
    public let markdownText: String
    public let contentHash: Int

    public init(
        blockKey: String,
        turnKey: String,
        kind: Kind,
        attributedText: NSAttributedString,
        plainText: String,
        markdownText: String
    ) {
        self.blockKey = blockKey
        self.turnKey = turnKey
        self.kind = kind
        self.attributedText = attributedText
        self.plainText = plainText
        self.markdownText = markdownText
        var hasher = Hasher()
        hasher.combine(blockKey)
        hasher.combine(plainText)
        hasher.combine(markdownText)
        self.contentHash = hasher.finalize()
    }

    public var isSelectableText: Bool {
        !plainText.isEmpty
    }
}

/// Builds high-craft CoreText / AppKit `NSAttributedString` blocks from Rust `FfiStageTurn`s
/// using `OrbitPlatformDensity` and Raycast-inspired typography & syntax highlighting.
public enum OrbitStageRichTextBuilder {
    public struct StyleContext {
        public let isDark: Bool
        public let readingFontSize: CGFloat
        public let codeFontSize: CGFloat

        public init(isDark: Bool, density: OrbitPlatformDensity) {
            self.isDark = isDark
            self.readingFontSize = (density.readingFontSize * density.uiScale).rounded()
            self.codeFontSize = (density.codeFontSize * density.uiScale).rounded()
        }

        public var primaryTextColor: NSColor {
            isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
        }

        public var secondaryTextColor: NSColor {
            isDark ? .orbitHex("#B2B6C7") : .orbitHex("#4A5060")
        }

        public var mutedTextColor: NSColor {
            isDark ? .orbitHex("#83889C") : .orbitHex("#6E7487")
        }

        public var codeBgColor: NSColor {
            isDark ? .orbitHex("#0B0C10") : .orbitHex("#F5F6F8")
        }

        public var inlineCodeBgColor: NSColor {
            isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06)
        }

        public var linkColor: NSColor {
            isDark ? .orbitHex("#6FA8FF") : .orbitHex("#2563EB")
        }

        public var readingFont: NSFont {
            .systemFont(ofSize: readingFontSize, weight: .regular)
        }

        public var codeFont: NSFont {
            .monospacedSystemFont(ofSize: codeFontSize, weight: .regular)
        }
    }

    /// Flattens a slice of Rust `FfiStageTurn`s into deterministic `OrbitStageRenderEntry` blocks.
    public static func buildEntries(
        turns: [FfiStageTurn],
        isDark: Bool,
        density: OrbitPlatformDensity
    ) -> [OrbitStageRenderEntry] {
        let style = StyleContext(isDark: isDark, density: density)
        var entries: [OrbitStageRenderEntry] = []
        entries.reserveCapacity(turns.count * 3)

        for turn in turns {
            // 1. User Prompt
            if case let .userPrompt(_, _, text, displayText, _, _, _, _, _)? = turn.userPrompt {
                let resolved = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : displayText
                let clean = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    let attr = attributedParagraph(
                        text: clean,
                        font: .systemFont(ofSize: style.readingFontSize, weight: .medium),
                        color: style.primaryTextColor,
                        lineSpacing: 4
                    )
                    entries.append(
                        OrbitStageRenderEntry(
                            blockKey: "\(turn.key)::prompt",
                            turnKey: turn.key,
                            kind: .userPrompt,
                            attributedText: attr,
                            plainText: clean,
                            markdownText: clean
                        )
                    )
                }
            }

            // 2. Execution / Tool Summary Pill (Raycast-style compact glanceable bar)
            let summaryText = turn.hasActiveItem && !turn.workSummaryLiveLabel.isEmpty
                ? turn.workSummaryLiveLabel
                : turn.workSummaryLabel
            if !summaryText.isEmpty || !turn.foldedSteps.isEmpty {
                let label = summaryText.isEmpty
                    ? OrbitL10n.fmt("%d steps", turn.foldedSteps.count)
                    : summaryText
                let attr = attributedParagraph(
                    text: label,
                    font: .systemFont(ofSize: max(11, style.readingFontSize - 2), weight: .medium),
                    color: turn.workSummaryIncludesFailure
                        ? (style.isDark ? .orbitHex("#F87171") : .orbitHex("#C8283B"))
                        : style.mutedTextColor,
                    lineSpacing: 2
                )
                entries.append(
                    OrbitStageRenderEntry(
                        blockKey: "\(turn.key)::work",
                        turnKey: turn.key,
                        kind: .executionSummary(countLabel: label, hasFailure: turn.workSummaryIncludesFailure),
                        attributedText: attr,
                        plainText: label,
                        markdownText: "_\(label)_"
                    )
                )
            }

            // 3. Glanceable Inline Diff Card (when turn modified files)
            if !turn.turnDiffs.isEmpty {
                let summaryLines = turn.turnDiffs.map { file in
                    "\(file.path)  +\(file.additions) -\(file.deletions)"
                }.joined(separator: "\n")
                let attr = attributedDiffSummary(turn.turnDiffs, style: style)
                entries.append(
                    OrbitStageRenderEntry(
                        blockKey: "\(turn.key)::diffs",
                        turnKey: turn.key,
                        kind: .diffCard(files: turn.turnDiffs),
                        attributedText: attr,
                        plainText: summaryLines,
                        markdownText: summaryLines
                    )
                )
            }

            // 4. Assistant Reply (Rust-parsed FfiRichBlock AST with syntect highlighting)
            let replyItem = turn.terminalReply ?? turn.lastAssistantReply
            if case let .assistantMessage(_, _, text, _, blocks, _)? = replyItem {
                if !blocks.isEmpty {
                    for (bIdx, block) in blocks.enumerated() {
                        if let entry = buildRichBlockEntry(
                            block: block,
                            blockKey: "\(turn.key)::reply::\(bIdx)",
                            turnKey: turn.key,
                            style: style
                        ) {
                            entries.append(entry)
                        }
                    }
                } else {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty {
                        entries.append(
                            OrbitStageRenderEntry(
                                blockKey: "\(turn.key)::reply::raw",
                                turnKey: turn.key,
                                kind: .assistantProse,
                                attributedText: attributedParagraph(
                                    text: clean,
                                    font: style.readingFont,
                                    color: style.primaryTextColor,
                                    lineSpacing: 5
                                ),
                                plainText: clean,
                                markdownText: clean
                            )
                        )
                    }
                }
            }

            // 5. Notices
            for (nIdx, notice) in turn.notices.enumerated() {
                if case let .notice(_, level, message, _, _) = notice {
                    let clean = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !clean.isEmpty else { continue }
                    let color: NSColor = (level == "error")
                        ? (style.isDark ? .orbitHex("#F87171") : .orbitHex("#C8283B"))
                        : style.mutedTextColor
                    entries.append(
                        OrbitStageRenderEntry(
                            blockKey: "\(turn.key)::notice::\(nIdx)",
                            turnKey: turn.key,
                            kind: .notice(level: level),
                            attributedText: attributedParagraph(
                                text: clean,
                                font: .systemFont(ofSize: max(11, style.readingFontSize - 1.5), weight: .regular),
                                color: color,
                                lineSpacing: 3
                            ),
                            plainText: clean,
                            markdownText: clean
                        )
                    )
                }
            }
        }

        return entries
    }

    private static func buildRichBlockEntry(
        block: FfiRichBlock,
        blockKey: String,
        turnKey: String,
        style: StyleContext
    ) -> OrbitStageRenderEntry? {
        switch block {
        case let .heading(level, spans):
            let sizeDelta: CGFloat = level <= 1 ? 6 : (level == 2 ? 3.5 : (level == 3 ? 1.5 : 0))
            let baseFont = NSFont.systemFont(ofSize: style.readingFontSize + sizeDelta, weight: .semibold)
            let (attr, plain, md) = attributedSpans(spans, baseFont: baseFont, baseColor: style.primaryTextColor, lineSpacing: 4, style: style)
            guard !plain.isEmpty else { return nil }
            let hashes = String(repeating: "#", count: Int(min(max(level, 1), 6)))
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .heading(level: level),
                attributedText: attr,
                plainText: plain,
                markdownText: "\(hashes) \(md)"
            )

        case let .paragraph(spans):
            let (attr, plain, md) = attributedSpans(spans, baseFont: style.readingFont, baseColor: style.primaryTextColor, lineSpacing: 5, style: style)
            guard !plain.isEmpty else { return nil }
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .assistantProse,
                attributedText: attr,
                plainText: plain,
                markdownText: md
            )

        case let .codeBlock(language, rawCode, lines, _, _):
            let attr = attributedCodeBlock(rawCode: rawCode, lines: lines, style: style)
            let fenceLang = language.trimmingCharacters(in: .whitespacesAndNewlines)
            // Keep `plainText` 1:1 identical to `attr.string` so CoreText UTF-16 selection &
            // NSTextFinder indices never drift when `rawCode` has trailing `\n` or `\r\n`.
            let renderedText = attr.string
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .codeBlock(language: fenceLang, rawCode: rawCode),
                attributedText: attr,
                plainText: renderedText,
                markdownText: "```\(fenceLang)\n\(rawCode)\n```"
            )

        case let .listItem(ordered, index, checked, depth, spans):
            let indent = String(repeating: "  ", count: Int(min(depth, 4)))
            let prefix: String
            if let checked {
                prefix = "\(indent)\(checked ? "☑" : "☐") "
            } else if ordered {
                prefix = "\(indent)\(index). "
            } else {
                prefix = "\(indent)• "
            }
            let (innerAttr, innerPlain, innerMd) = attributedSpans(
                spans,
                baseFont: style.readingFont,
                baseColor: style.primaryTextColor,
                lineSpacing: 4.5,
                style: style
            )
            let combined = NSMutableAttributedString(
                string: prefix,
                attributes: [
                    .font: style.readingFont,
                    .foregroundColor: style.mutedTextColor,
                ]
            )
            combined.append(innerAttr)
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .assistantProse,
                attributedText: combined,
                plainText: prefix + innerPlain,
                markdownText: prefix + innerMd
            )

        case let .blockQuote(spans):
            let (attr, plain, md) = attributedSpans(
                spans,
                baseFont: style.readingFont,
                baseColor: style.secondaryTextColor,
                lineSpacing: 4.5,
                style: style
            )
            guard !plain.isEmpty else { return nil }
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .blockQuote,
                attributedText: attr,
                plainText: plain,
                markdownText: "> \(md)"
            )

        case let .table(_, headers, rows):
            let headerLine = headers.map { $0.spans.map(\.text).joined() }.joined(separator: " | ")
            let rowLines = rows.map { row in
                row.cells.map { $0.spans.map(\.text).joined() }.joined(separator: " | ")
            }
            let full = ([headerLine] + rowLines).filter { !$0.isEmpty }.joined(separator: "\n")
            guard !full.isEmpty else { return nil }
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .codeBlock(language: "table", rawCode: full),
                attributedText: attributedParagraph(
                    text: full,
                    font: style.codeFont,
                    color: style.primaryTextColor,
                    lineSpacing: 4
                ),
                plainText: full,
                markdownText: full
            )

        case .horizontalRule:
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .horizontalRule,
                attributedText: NSAttributedString(),
                plainText: "",
                markdownText: "---"
            )

        case let .mathBlock(tex, _, unicodeFallback, _):
            let rendered = (unicodeFallback?.isEmpty == false ? unicodeFallback : nil) ?? tex
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .codeBlock(language: "math", rawCode: rendered),
                attributedText: attributedParagraph(
                    text: rendered,
                    font: style.codeFont,
                    color: style.primaryTextColor,
                    lineSpacing: 4
                ),
                plainText: rendered,
                markdownText: "$$\n\(tex)\n$$"
            )

        case let .media(url, alt, mediaKind, _):
            let displayName = alt.isEmpty
                ? ((url as NSString).lastPathComponent.isEmpty ? url : (url as NSString).lastPathComponent)
                : alt
            let subtitle = displayName == url ? url : "\(displayName)\n\(url)"
            return OrbitStageRenderEntry(
                blockKey: blockKey,
                turnKey: turnKey,
                kind: .mediaCard(pathOrUrl: url, alt: displayName, mediaKind: mediaKind),
                attributedText: attributedParagraph(
                    text: subtitle,
                    font: style.readingFont,
                    color: style.linkColor,
                    lineSpacing: 3.5
                ),
                plainText: subtitle,
                markdownText: "![\(alt)](\(url))"
            )
        }
    }

    private static func attributedSpans(
        _ spans: [FfiInlineSpan],
        baseFont: NSFont,
        baseColor: NSColor,
        lineSpacing: CGFloat,
        style: StyleContext
    ) -> (NSAttributedString, String, String) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping

        let out = NSMutableAttributedString()
        var plain = ""
        var md = ""

        for span in spans {
            let text = (span.mathUnicode?.isEmpty == false ? span.mathUnicode : nil) ?? span.text
            guard !text.isEmpty else { continue }
            plain.append(text)

            var mdToken = text
            if span.inlineCode { mdToken = "`\(mdToken)`" }
            if span.bold { mdToken = "**\(mdToken)**" }
            if span.italic { mdToken = "*\(mdToken)*" }
            if let link = span.linkUrl, !link.isEmpty { mdToken = "[\(mdToken)](\(link))" }
            md.append(mdToken)

            var font = span.inlineCode ? style.codeFont : baseFont
            if span.bold && span.italic {
                font = NSFontManager.shared.convert(font, toHaveTrait: [.boldFontMask, .italicFontMask])
            } else if span.bold {
                font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            } else if span.italic {
                font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }

            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: (span.linkUrl != nil) ? style.linkColor : baseColor,
                .paragraphStyle: paragraph,
            ]
            if span.inlineCode {
                attrs[.backgroundColor] = style.inlineCodeBgColor
            }
            if span.strikethrough {
                attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = span.linkUrl, let url = URL(string: link) {
                attrs[.link] = url
            }
            out.append(NSAttributedString(string: text, attributes: attrs))
        }

        return (out, plain, md)
    }

    private static func attributedCodeBlock(
        rawCode: String,
        lines: [FfiHighlightedLine],
        style: StyleContext
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3.5
        paragraph.lineBreakMode = .byCharWrapping

        guard !lines.isEmpty else {
            return NSAttributedString(
                string: rawCode,
                attributes: [
                    .font: style.codeFont,
                    .foregroundColor: style.primaryTextColor,
                    .paragraphStyle: paragraph,
                ]
            )
        }

        let out = NSMutableAttributedString()
        for (idx, line) in lines.enumerated() {
            if idx > 0 {
                out.append(NSAttributedString(
                    string: "\n",
                    attributes: [.font: style.codeFont, .paragraphStyle: paragraph]
                ))
            }
            for token in line.tokens {
                let hex = style.isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                var font = style.codeFont
                if token.bold {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                }
                if token.italic {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                out.append(
                    NSAttributedString(
                        string: token.text,
                        attributes: [
                            .font: font,
                            .foregroundColor: NSColor.orbitHex(hex),
                            .paragraphStyle: paragraph,
                        ]
                    )
                )
            }
        }
        return out
    }

    private static func attributedDiffSummary(
        _ files: [FfiTurnFileDiffSummary],
        style: StyleContext
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let addedColor: NSColor = style.isDark ? .orbitHex("#3ED598") : .orbitHex("#0F7B55")
        let removedColor: NSColor = style.isDark ? .orbitHex("#F87171") : .orbitHex("#C8283B")

        let out = NSMutableAttributedString()
        for (idx, file) in files.enumerated() {
            if idx > 0 {
                out.append(NSAttributedString(string: "\n", attributes: [.font: style.codeFont, .paragraphStyle: paragraph]))
            }
            out.append(NSAttributedString(
                string: file.path + "  ",
                attributes: [.font: style.codeFont, .foregroundColor: style.primaryTextColor, .paragraphStyle: paragraph]
            ))
            out.append(NSAttributedString(
                string: "+\(file.additions)",
                attributes: [.font: style.codeFont, .foregroundColor: addedColor, .paragraphStyle: paragraph]
            ))
            out.append(NSAttributedString(
                string: " -\(file.deletions)",
                attributes: [.font: style.codeFont, .foregroundColor: removedColor, .paragraphStyle: paragraph]
            ))
        }
        return out
    }

    public static func attributedParagraph(
        text: String,
        font: NSFont,
        color: NSColor,
        lineSpacing: CGFloat
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
        )
    }
}
