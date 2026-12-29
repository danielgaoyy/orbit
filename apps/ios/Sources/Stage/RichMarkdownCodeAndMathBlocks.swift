import OrbitAppleCore
import OrbitAppleDesign
import SwiftUI
import UIKit

// MARK: - Math Formula Block View (H-18 Unified Lightbox Support)

struct MathFormulaBlockView: View {
    let tex: String
    var mathMl: String? = nil
    var unicodeFallback: String? = nil
    var onExpandLightbox: ((OrbitLightboxContent) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var showSourceTex = false
    @State private var localLightbox: OrbitLightboxContent? = nil
    @State private var renderedVectorMath: (key: String, image: UIImage, size: CGSize)? = nil

    private var cleanedTex: String {
        tex.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var renderedMath: String {
        if showSourceTex { return cleanedTex }
        if let fb = unicodeFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            return fb
        }
        return OrbitMathFormatter.format(cleanedTex)
    }

    var body: some View {
        let formattedSize = OrbitDynamicType.scaledValue(15, textStyle: .body, dynamicTypeSize: dynamicTypeSize, maximum: 28)
        let sourceSize = OrbitDynamicType.scaledValue(12, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 20)
        let displayFormula = renderedMath

        VStack(alignment: .leading, spacing: 0) {
            OrbitBlockHeaderBar {
                HStack(spacing: 6) {
                    Image(systemName: "function")
                        .font(OrbitTypography.iconMicro)
                        .foregroundStyle(palette.accentSky)
                        .accessibilityHidden(true)
                    Text("math")
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
            } trailing: {
                HStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        let nextShowSource = !showSourceTex
                        manualDisclosureHandler.notify(expanding: nextShowSource)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            showSourceTex = nextShowSource
                        }
                    } label: {
                        Text(showSourceTex ? OrbitL10n.tr("Formatted") : "TeX")
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(showSourceTex ? palette.primary : palette.fgSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 9)
                            .frame(minHeight: 26)
                            .background(
                                Capsule().fill(showSourceTex ? palette.primary.opacity(palette.isDark ? 0.14 : 0.10) : palette.subtleFill)
                            )
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showSourceTex ? OrbitL10n.tr("Show formatted formula") : OrbitL10n.tr("Show TeX source"))
                    .accessibilityAddTraits(showSourceTex ? .isSelected : [])

                    Button {
                        openMathLightbox()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Expand Math Formula"))

                    Button {
                        copyFormula()
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                            .orbitSymbolReplaceTransition()
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Math Formula") : OrbitL10n.tr("Copy Math Formula"))
                }
            }

            OrbitHairline()

            OrbitHorizontalScrollFadeContainer(showsIndicators: true) {
                let vectorKey = "\(cleanedTex)|\(palette.isDark ? 1 : 0)|\(Int(formattedSize.rounded()))"
                if !showSourceTex, let vec = renderedVectorMath, vec.key == vectorKey {
                    Image(uiImage: vec.image)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: vec.size.width, height: vec.size.height)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.md)
                } else {
                    Text(displayFormula)
                        .font(
                            showSourceTex
                                ? .system(size: sourceSize, weight: .regular, design: .monospaced)
                                : .system(size: formattedSize, weight: .medium, design: .serif).italic()
                        )
                        .foregroundStyle(palette.fgPrimary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, OrbitSpacing.lg)
                        .padding(.vertical, OrbitSpacing.md)
                }
            }
            .task(id: "\(cleanedTex)|\(palette.isDark ? 1 : 0)|\(Int(formattedSize.rounded()))") {
                let src = cleanedTex
                guard !src.isEmpty else { return }
                let isDark = palette.isDark
                let key = "\(src)|\(isDark ? 1 : 0)|\(Int(formattedSize.rounded()))"
                let renderedBmp = await Task.detached(priority: .userInitiated) {
                    OrbitVectorDisplayListRenderer.renderMathToBitmap(
                        latex: src,
                        isDisplay: true,
                        fontSize: formattedSize,
                        isDark: isDark,
                        scale: 3.0
                    )
                }.value
                if !Task.isCancelled, let renderedBmp {
                    let uiImg = UIImage(cgImage: renderedBmp.cgImage, scale: renderedBmp.backingScale, orientation: .up)
                    renderedVectorMath = (key: key, image: uiImg, size: renderedBmp.logicalSize)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                openMathLightbox()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(OrbitL10n.tr("Math Formula"))
            .accessibilityValue(displayFormula)
            .accessibilityHint(OrbitL10n.tr("Double tap to expand"))
            .accessibilityAddTraits(.isButton)
        }
        .orbitBlockCard(cornerRadius: 12)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .background {
            if onExpandLightbox == nil {
                Color.clear
                    .frame(width: 0, height: 0)
                    .fullScreenCover(item: $localLightbox) { content in
                        OrbitMediaLightboxView(content: content) {
                            localLightbox = nil
                        }
                        .environment(\.orbitPalette, palette)
                    }
            }
        }
    }

    private func copyFormula() {
        UIPasteboard.general.string = cleanedTex
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }

    private func openMathLightbox() {
        OrbitHaptics.trigger(.light)
        let content = OrbitLightboxContent.math(
            title: OrbitL10n.tr("Math Formula"),
            tex: cleanedTex,
            mathMl: mathMl
        )
        if let onExpandLightbox {
            onExpandLightbox(content)
        } else {
            localLightbox = content
        }
    }
}

// MARK: - Syntax-Highlighted Code Block with 1-Tap Copy, Line Count & Sticky Line Numbers

struct CodeBlockView: View, Equatable {
    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    var isStreaming: Bool = false
    var rowKey: String? = nil
    var blockVersion: String? = nil
    var contentHash: String = ""

    static func == (lhs: CodeBlockView, rhs: CodeBlockView) -> Bool {
        guard lhs.language == rhs.language,
              lhs.isStreaming == rhs.isStreaming,
              lhs.rowKey == rhs.rowKey,
              lhs.blockVersion == rhs.blockVersion,
              lhs.contentHash == rhs.contentHash else {
            return false
        }
        if !lhs.contentHash.isEmpty {
            return lhs.lines.count == rhs.lines.count && lhs.rawCode.utf8.count == rhs.rawCode.utf8.count
        }
        return lhs.rawCode == rhs.rawCode && lhs.lines == rhs.lines
    }

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>? = nil
    @State private var showLineNumbers = false
    @State private var showAllLines = false

    private static let maxPreviewLineCount = 80
    /// Hard cap on synchronous TextKit 1 layout lines so multi-thousand-line code blocks
    /// never hitch the main thread during expand or 120Hz scrolling.
    private static let maxExpandedSyncLineCount = 400

    private var displayLanguage: String {
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "code" : trimmed.lowercased()
    }

    private var dynamicTypeToken: String {
        OrbitDynamicType.cacheToken(for: dynamicTypeSize)
    }

    var body: some View {
        let lang = displayLanguage
        let isDiff = lang == "diff" || lang == "patch"
        let needsRawSplit = lines.isEmpty || isDiff
        let fallbackLines = needsRawSplit
            ? OrbitStyledTextCache.shared.splitLines(for: rawCode, contentHash: contentHash, isStreaming: isStreaming)
            : []
        let effectiveLineCount = needsRawSplit ? fallbackLines.count : lines.count
        let visibleCap: Int = {
            if isStreaming || !showAllLines {
                return Self.maxPreviewLineCount
            }
            return Self.maxExpandedSyncLineCount
        }()
        let visibleCount = min(effectiveLineCount, visibleCap)
        let isTruncatedAtSyncCap = !isStreaming && showAllLines && effectiveLineCount > Self.maxExpandedSyncLineCount

        let builtCode: (text: NSAttributedString, cacheKey: String) = {
            if isDiff {
                return buildDiffCodeNSAttributed(fallbackLines: fallbackLines, visibleCount: visibleCount)
            } else if lines.isEmpty {
                return buildFallbackCodeNSAttributed(fallbackLines: fallbackLines, visibleCount: visibleCount)
            } else {
                return buildHighlightedCodeNSAttributed(visibleCount: visibleCount)
            }
        }()

        VStack(alignment: .leading, spacing: 0) {
            OrbitBlockHeaderBar {
                HStack(spacing: 6) {
                    Text(lang)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if effectiveLineCount >= 8 {
                        Text("· " + OrbitL10n.fmt("%d lines", effectiveLineCount))
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted.opacity(0.9))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            } trailing: {
                HStack(spacing: 0) {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                            showLineNumbers.toggle()
                        }
                    } label: {
                        Text("#")
                            .font(OrbitTypography.code(.semibold))
                            .foregroundStyle(showLineNumbers ? palette.primary : palette.fgMuted)
                            .frame(width: 28, height: 28)
                            .background(
                                Capsule()
                                    .fill(showLineNumbers ? palette.primary.opacity(palette.isDark ? 0.14 : 0.10) : Color.clear)
                            )
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showLineNumbers ? OrbitL10n.tr("Hide Line Numbers") : OrbitL10n.tr("Show Line Numbers"))
                    .accessibilityAddTraits(showLineNumbers ? .isSelected : [])

                    Button {
                        copyCode()
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                            .orbitSymbolReplaceTransition()
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Code Block") : OrbitL10n.tr("Copy Code Block"))
                }
            }

            OrbitHairline()

            HStack(alignment: .top, spacing: 0) {
                if showLineNumbers && visibleCount > 0 {
                    let gutter = buildLineNumberGutterNSAttributed(visibleCount: visibleCount, totalCount: effectiveLineCount)
                    OrbitSelectableTextView(
                        attributedText: gutter.text,
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary),
                        cacheKey: gutter.cacheKey,
                        isStreaming: isStreaming,
                        isSelectable: false
                    )
                    .padding(.leading, OrbitSpacing.md)
                    .padding(.trailing, OrbitSpacing.sm)
                    .padding(.vertical, OrbitSpacing.md)
                    .background(palette.subtleFill.opacity(palette.isDark ? 0.42 : 0.35))
                    .overlay(alignment: .trailing) {
                        OrbitHairline(axis: .vertical)
                    }
                    .accessibilityHidden(true)
                }

                OrbitHorizontalScrollFadeContainer(showsIndicators: true) {
                    OrbitSelectableTextView(
                        attributedText: builtCode.text,
                        stretchesToProposedWidth: false,
                        isDarkAppearance: palette.isDark,
                        linkColor: UIColor(palette.primary),
                        cacheKey: builtCode.cacheKey,
                        isStreaming: isStreaming
                    )
                    .padding(OrbitSpacing.md)
                }
            }

            if isTruncatedAtSyncCap {
                OrbitHairline()
                HStack(spacing: OrbitSpacing.xs) {
                    Text(OrbitL10n.fmt("Showing first %d of %d lines · Copy for full output", visibleCount, effectiveLineCount))
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, OrbitSpacing.md)
                .padding(.vertical, OrbitSpacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill.opacity(0.45))
            }

            if effectiveLineCount > Self.maxPreviewLineCount {
                OrbitHairline()
                Button {
                    OrbitHaptics.trigger(.light)
                    let nextShowAll = !showAllLines
                    manualDisclosureHandler.notify(expanding: nextShowAll)
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        showAllLines = nextShowAll
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down")
                            .font(OrbitTypography.iconMicro)
                            .rotationEffect(.degrees(showAllLines ? 180 : 0))
                            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: showAllLines)
                            .accessibilityHidden(true)
                        Text(
                            showAllLines
                                ? OrbitL10n.tr("Show fewer lines")
                                : (effectiveLineCount > Self.maxExpandedSyncLineCount
                                    ? OrbitL10n.fmt("Show %d of %d lines", Self.maxExpandedSyncLineCount, effectiveLineCount)
                                    : OrbitL10n.fmt("Show all %d lines", effectiveLineCount))
                        )
                        .font(OrbitTypography.meta(.medium))
                        .monospacedDigit()
                    }
                    .foregroundStyle(palette.primary)
                    .frame(maxWidth: .infinity, minHeight: OrbitSpacing.hitTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .orbitBlockCard(cornerRadius: 12)
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
    }

    private func copyCode() {
        UIPasteboard.general.string = rawCode
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }

    private func codeUIFont(bold: Bool, italic: Bool) -> UIFont {
        OrbitDynamicType.scaledFont(
            size: 12,
            weight: bold ? .semibold : .regular,
            textStyle: .footnote,
            dynamicTypeSize: dynamicTypeSize,
            italic: italic,
            monospaced: true,
            maximumPointSize: 20
        )
    }

    private func codeParagraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = OrbitDynamicType.scaledLineSpacing(
            OrbitTypography.metaLineSpacing,
            referenceSize: 12,
            textStyle: .footnote,
            dynamicTypeSize: dynamicTypeSize
        )
        return p
    }

    private func buildLineNumberGutterNSAttributed(visibleCount: Int, totalCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let digits = max(2, "\(totalCount)".count)
        let key = "codegutter:\(palette.isDark ? 1 : 0):\(dynamicTypeToken):\(visibleCount):d\(digits)"
        let built = OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming) {
            let baseFont = codeUIFont(bold: false, italic: false)
            let p = codeParagraphStyle()
            var linesOut: [String] = []
            linesOut.reserveCapacity(visibleCount)
            for idx in 1...visibleCount {
                let num = "\(idx)"
                let pad = max(0, digits - num.count)
                linesOut.append(pad > 0 ? String(repeating: " ", count: pad) + num : num)
            }
            return NSAttributedString(
                string: linesOut.joined(separator: "\n"),
                attributes: [
                    .font: baseFont,
                    .foregroundColor: UIColor(palette.fgMuted.opacity(0.85)),
                    .paragraphStyle: p
                ]
            )
        }
        return (built, key)
    }

    private func cachedCode(
        kindTag: String,
        visibleCount: Int,
        fallbackKey: String,
        build: () -> NSAttributedString
    ) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        if let rk = rowKey, let bv = blockVersion {
            let key = OrbitStyledTextCache.codeKey(
                rowKey: "\(kindTag):\(rk)",
                blockVersion: bv,
                showLineNumbers: false,
                visibleLineCount: visibleCount,
                isDark: palette.isDark,
                sizeCategory: dtToken
            )
            return (OrbitStyledTextCache.shared.attributedString(forKey: key, isStreaming: isStreaming, build: build), key)
        }
        return (OrbitStyledTextCache.shared.attributedString(forKey: fallbackKey, isStreaming: isStreaming, build: build), fallbackKey)
    }

    private func buildDiffCodeNSAttributed(fallbackLines: [String], visibleCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        let key: String
        if !contentHash.isEmpty {
            key = "codediff:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(contentHash)"
        } else {
            key = "codediff:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(rawCode.utf8.count):\(rawCode.hashValue)"
        }
        return cachedCode(kindTag: "diff", visibleCount: visibleCount, fallbackKey: key) {
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            let baseFont = codeUIFont(bold: false, italic: false)
            let uiPrimary = UIColor(palette.fgPrimary)
            let uiAdded = UIColor(palette.added)
            let uiRemoved = UIColor(palette.removed)
            let uiHunk = UIColor(palette.primary)
            let addBg = uiAdded.withAlphaComponent(palette.isDark ? 0.14 : 0.10)
            let remBg = uiRemoved.withAlphaComponent(palette.isDark ? 0.14 : 0.10)

            for idx in 0..<visibleCount {
                if idx > 0 {
                    out.append(NSAttributedString(string: "\n", attributes: [.font: baseFont, .paragraphStyle: p]))
                }
                let rawLine = fallbackLines[idx]
                let isAdd = rawLine.hasPrefix("+") && !rawLine.hasPrefix("+++")
                let isRem = rawLine.hasPrefix("-") && !rawLine.hasPrefix("---")
                let isHunk = rawLine.hasPrefix("@@")
                let fg: UIColor = isAdd ? uiAdded : (isRem ? uiRemoved : (isHunk ? uiHunk : uiPrimary))
                let bg: UIColor? = isAdd ? addBg : (isRem ? remBg : nil)

                var bodyAttrs: [NSAttributedString.Key: Any] = [
                    .font: baseFont,
                    .foregroundColor: fg,
                    .paragraphStyle: p
                ]
                if let bg { bodyAttrs[.backgroundColor] = bg }
                out.append(NSAttributedString(string: rawLine, attributes: bodyAttrs))
            }
            return out
        }
    }

    private func buildFallbackCodeNSAttributed(fallbackLines: [String], visibleCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        let key: String
        if !contentHash.isEmpty {
            key = "codefb:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(contentHash)"
        } else {
            key = "codefb:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(rawCode.utf8.count):\(rawCode.hashValue)"
        }
        return cachedCode(kindTag: "fb", visibleCount: visibleCount, fallbackKey: key) {
            let baseFont = codeUIFont(bold: false, italic: false)
            let p = codeParagraphStyle()
            let uiPrimary = UIColor(palette.fgPrimary)
            if visibleCount >= fallbackLines.count {
                return NSAttributedString(
                    string: rawCode.hasSuffix("\n") ? String(rawCode.dropLast()) : rawCode,
                    attributes: [
                        .font: baseFont,
                        .foregroundColor: uiPrimary,
                        .paragraphStyle: p
                    ]
                )
            }
            let joined = fallbackLines.prefix(visibleCount).joined(separator: "\n")
            return NSAttributedString(
                string: joined,
                attributes: [
                    .font: baseFont,
                    .foregroundColor: uiPrimary,
                    .paragraphStyle: p
                ]
            )
        }
    }

    private func buildHighlightedCodeNSAttributed(visibleCount: Int) -> (text: NSAttributedString, cacheKey: String) {
        let dtToken = dynamicTypeToken
        let key: String
        if !contentHash.isEmpty {
            key = "codehl:\(palette.isDark ? 1 : 0):\(dtToken):\(visibleCount):\(contentHash)"
        } else {
            var hasher = Hasher()
            hasher.combine(palette.isDark)
            hasher.combine(dtToken)
            hasher.combine(visibleCount)
            hasher.combine(lines.count)
            hasher.combine(language)
            if !rawCode.isEmpty {
                hasher.combine(rawCode.utf8.count)
                hasher.combine(rawCode)
            } else {
                for idx in 0..<visibleCount {
                    hasher.combine(lines[idx])
                }
            }
            key = "codehl:\(lines.count):\(visibleCount):\(hasher.finalize())"
        }
        return cachedCode(kindTag: "hl", visibleCount: visibleCount, fallbackKey: key) {
            let out = NSMutableAttributedString()
            let p = codeParagraphStyle()
            // Pre-allocate all 4 font variants once outside the token loop.
            let regularFont = codeUIFont(bold: false, italic: false)
            let boldFont = codeUIFont(bold: true, italic: false)
            let italicFont = codeUIFont(bold: false, italic: true)
            let boldItalicFont = codeUIFont(bold: true, italic: true)
            let uiPrimary = UIColor(palette.fgPrimary)
            let newlineAttr = NSAttributedString(string: "\n", attributes: [.font: regularFont, .paragraphStyle: p])
            var localUIColors: [String: UIColor] = [:]
            var localRgbUIColors: [UInt32: UIColor] = [:]

            for idx in 0..<visibleCount {
                let line = lines[idx]
                if idx > 0 {
                    out.append(newlineAttr)
                }
                for token in line.tokens {
                    let directRgb: UInt32 = palette.isDark ? token.fgRgb : token.lightFgRgb
                    let fg: UIColor
                    if directRgb != 0 {
                        if let cached = localRgbUIColors[directRgb] {
                            fg = cached
                        } else if let shared = OrbitSyntaxHighlightRenderer.packedRgbUIColor(directRgb) {
                            localRgbUIColors[directRgb] = shared
                            fg = shared
                        } else {
                            let built = UIColor(
                                red: CGFloat((directRgb >> 16) & 0xFF) / 255.0,
                                green: CGFloat((directRgb >> 8) & 0xFF) / 255.0,
                                blue: CGFloat(directRgb & 0xFF) / 255.0,
                                alpha: 1.0
                            )
                            localRgbUIColors[directRgb] = built
                            fg = built
                        }
                    } else {
                        let lightHex: String?
                        if !palette.isDark,
                           let trimmedLight = token.lightFgHex?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !trimmedLight.isEmpty {
                            lightHex = trimmedLight
                        } else {
                            lightHex = nil
                        }
                        if lightHex == nil && token.fgHex.isEmpty {
                            fg = uiPrimary
                        } else {
                            let colorKey = lightHex.map { "L:\($0)" } ?? token.fgHex
                            if let cached = localUIColors[colorKey] {
                                fg = cached
                            } else {
                                let resolved = UIColor(adjustedTokenColor(hex: token.fgHex, lightHex: lightHex))
                                localUIColors[colorKey] = resolved
                                fg = resolved
                            }
                        }
                    }
                    let font: UIFont
                    switch (token.bold, token.italic) {
                    case (false, false): font = regularFont
                    case (true, false): font = boldFont
                    case (false, true): font = italicFont
                    case (true, true): font = boldItalicFont
                    }
                    out.append(NSAttributedString(
                        string: token.text,
                        attributes: [
                            .font: font,
                            .foregroundColor: fg,
                            .paragraphStyle: p
                        ]
                    ))
                }
            }
            return out
        }
    }

    private func adjustedTokenColor(hex: String, lightHex: String? = nil) -> Color {
        OrbitStyledTextCache.shared.cachedColor(
            hex: hex,
            lightHex: lightHex,
            isDark: palette.isDark,
            fallback: palette.fgPrimary
        )
    }
}
