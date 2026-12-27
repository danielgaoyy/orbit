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
        // Include attributed styling hash so unhighlighted -> syntax-highlighted upgrades
        // cleanly invalidate `OrbitStageDocumentView` CTFramesetter/CTFrame caches.
        hasher.combine(attributedText.length)
        if attributedText.length > 0 {
            attributedText.enumerateAttributes(
                in: NSRange(location: 0, length: min(attributedText.length, 512)),
                options: []
            ) { attrs, range, _ in
                hasher.combine(range.location)
                hasher.combine(range.length)
                if let color = attrs[.foregroundColor] as? NSColor {
                    hasher.combine(color.hash)
                }
            }
        }
        self.contentHash = hasher.finalize()
    }

    public var isSelectableText: Bool {
        !plainText.isEmpty
    }
}

/// Builds high-craft CoreText / AppKit `NSAttributedString` blocks from Rust `FfiStageTurn`s
/// using `OrbitPlatformDensity` and Raycast-inspired typography & syntax highlighting.
public enum OrbitStageRichTextBuilder {
    private static func resolvedInlineFont(base: NSFont, bold: Bool, italic: Bool, monospaced: Bool) -> NSFont {
        guard bold || italic else { return base }
        let traits = base.fontDescriptor.symbolicTraits
        let effectiveBold = bold || traits.contains(.bold)
        let effectiveItalic = italic || traits.contains(.italic)
        let weight: NSFont.Weight = effectiveBold ? (monospaced ? .semibold : .bold) : .regular
        return OrbitPlatformDensity.resolveNSFont(
            family: nil,
            size: base.pointSize,
            weight: weight,
            italic: effectiveItalic,
            monospaced: monospaced
        )
    }

    public struct StyleContext {
        public let isDark: Bool
        public let readingFontSize: CGFloat
        public let codeFontSize: CGFloat
        public let primaryTextColor: NSColor
        public let secondaryTextColor: NSColor
        public let mutedTextColor: NSColor
        public let codeBgColor: NSColor
        public let inlineCodeBgColor: NSColor
        public let linkColor: NSColor
        public let readingFont: NSFont
        public let codeFont: NSFont
        let codeBoldFont: NSFont
        let codeItalicFont: NSFont
        let codeBoldItalicFont: NSFont

        public init(isDark: Bool, density: OrbitPlatformDensity) {
            self.isDark = isDark
            let readingSize = (density.readingFontSize * density.uiScale).rounded()
            let codeSize = (density.codeFontSize * density.uiScale).rounded()
            self.readingFontSize = readingSize
            self.codeFontSize = codeSize
            self.primaryTextColor = isDark ? .orbitHex("#F3F4F8") : .orbitHex("#14161D")
            self.secondaryTextColor = isDark ? .orbitHex("#B2B6C7") : .orbitHex("#4A5060")
            self.mutedTextColor = isDark ? .orbitHex("#83889C") : .orbitHex("#6E7487")
            self.codeBgColor = isDark ? .orbitHex("#0B0C10") : .orbitHex("#F5F6F8")
            self.inlineCodeBgColor = isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.06)
            self.linkColor = isDark
                ? .orbitHex(OrbitPalette.darkLinkHex)
                : .orbitHex(OrbitPalette.lightLinkHex)
            self.readingFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: readingSize, weight: .regular, italic: false, monospaced: false)
            self.codeFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeSize, weight: .regular, italic: false, monospaced: true)
            self.codeBoldFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeSize, weight: .semibold, italic: false, monospaced: true)
            self.codeItalicFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeSize, weight: .regular, italic: true, monospaced: true)
            self.codeBoldItalicFont = OrbitPlatformDensity.resolveNSFont(family: nil, size: codeSize, weight: .semibold, italic: true, monospaced: true)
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
            // 1. User Prompt (or delegated Agent Directive when turn has no human prompt)
            if case let .userPrompt(_, _, text, displayText, _, _, _, _, _)? = turn.userPrompt {
                let resolved = displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : displayText
                let clean = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    let attr = attributedParagraph(
                        text: clean,
                        font: .systemFont(ofSize: style.readingFontSize, weight: .medium),
                        color: style.primaryTextColor,
                        lineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false)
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
            } else if let openingMsg = turn.agentMessage,
                      !OrbitMacStageLogic.isSuppressedStageAgentMessage(openingMsg),
                      case let .agentMessage(_, _, _, _, _, _, _, _, _, _, _, text, _, _, _, _, _, _, _, visibility, cleanText, _, _) = openingMsg,
                      visibility == .directPromptBubble {
                let resolved = (cleanText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? cleanText! : text)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !resolved.isEmpty {
                    let attr = attributedParagraph(
                        text: resolved,
                        font: .systemFont(ofSize: style.readingFontSize, weight: .medium),
                        color: style.primaryTextColor,
                        lineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false)
                    )
                    entries.append(
                        OrbitStageRenderEntry(
                            blockKey: "\(turn.key)::agent-prompt",
                            turnKey: turn.key,
                            kind: .userPrompt,
                            attributedText: attr,
                            plainText: resolved,
                            markdownText: resolved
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

            // 4. Assistant Reply (Rust-parsed FfiRichBlock AST with syntect highlighting;
            //    prefer block-rich displaySegments/liveSegments when present so compacted turns
            //    never downgrade to block-less `lastAssistantReply`).
            let replyItems: [FfiTimelineItem] = {
                let segments = turn.displaySegments ?? turn.liveSegments
                let segReplies = segments.compactMap { seg -> FfiTimelineItem? in
                    if case let .assistantMessage(_, item) = seg {
                        return item
                    }
                    return nil
                }
                if !segReplies.isEmpty {
                    return segReplies
                }
                if let primary = turn.terminalReply ?? turn.lastAssistantReply {
                    return [primary]
                }
                return []
            }()
            for (rIdx, replyItem) in replyItems.enumerated() {
                let replyPrefix = replyItems.count == 1 ? "\(turn.key)::reply" : "\(turn.key)::reply\(rIdx)"
                if case let .assistantMessage(_, _, text, _, blocks, _) = replyItem {
                    if !blocks.isEmpty {
                        for (bIdx, block) in blocks.enumerated() {
                            if let entry = buildRichBlockEntry(
                                block: block,
                                blockKey: "\(replyPrefix)::\(bIdx)",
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
                                    blockKey: "\(replyPrefix)::raw",
                                    turnKey: turn.key,
                                    kind: .assistantProse,
                                    attributedText: attributedParagraph(
                                        text: clean,
                                        font: style.readingFont,
                                        color: style.primaryTextColor,
                                        lineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false)
                                    ),
                                    plainText: clean,
                                    markdownText: clean
                                )
                            )
                        }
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
                                font: .systemFont(ofSize: max(11, (style.readingFontSize - 2).rounded()), weight: .regular),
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
            let sizeDelta: CGFloat = level <= 1 ? 6 : (level == 2 ? 4 : (level == 3 ? 2 : 0))
            let baseFont = NSFont.systemFont(ofSize: (style.readingFontSize + sizeDelta).rounded(), weight: .semibold)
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
            let (attr, plain, md) = attributedSpans(
                spans,
                baseFont: style.readingFont,
                baseColor: style.primaryTextColor,
                lineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
                style: style
            )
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
                lineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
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
                lineSpacing: OrbitMacStageMarkdownView.bodyLineSpacing(compact: false),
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

            let fontBase = span.inlineCode ? style.codeFont : baseFont
            let font = resolvedInlineFont(
                base: fontBase,
                bold: span.bold,
                italic: span.italic,
                monospaced: span.inlineCode
            )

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
                if !span.inlineCode {
                    attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    attrs[.underlineColor] = style.linkColor.withAlphaComponent(style.isDark ? 0.34 : 0.30)
                }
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
                let font: NSFont
                if token.bold && token.italic {
                    font = style.codeBoldItalicFont
                } else if token.bold {
                    font = style.codeBoldFont
                } else if token.italic {
                    font = style.codeItalicFont
                } else {
                    font = style.codeFont
                }
                out.append(
                    NSAttributedString(
                        string: token.text,
                        attributes: [
                            .font: font,
                            .foregroundColor: NSColor.orbitTokenColor(
                                token,
                                isDark: style.isDark,
                                fallback: style.primaryTextColor
                            ),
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
