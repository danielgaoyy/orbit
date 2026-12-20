import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Inline Rich Text with Native WebKit MathML Embedding & AppKit Interactive Links/Pills

extension NSAttributedString.Key {
    static let orbitInlineCodePill = NSAttributedString.Key("com.orbit.inlineCodePill")
    static let orbitLinkKind = NSAttributedString.Key("com.orbit.linkKind")
    static let orbitLinkTooltip = NSAttributedString.Key("com.orbit.linkTooltip")
}

/// Custom TextKit 1 `NSLayoutManager` rendering crisp rounded inline-code capsules with subtle
/// hairline borders and hover-lifted link pill backgrounds — zero fake spaces injected into copy text.
private final class OrbitInlinePillLayoutManager: NSLayoutManager {
    var isDark: Bool = false
    var hoveredPillRange: NSRange?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0 else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard charRange.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        storage.enumerateAttribute(.orbitInlineCodePill, in: charRange, options: []) { value, attrRange, _ in
            guard value != nil else { return }
            let isHoveredLink = hoveredPillRange.map { NSIntersectionRange($0, attrRange).length > 0 } ?? false
            let fillColor: NSColor
            let strokeColor: NSColor
            if isDark {
                fillColor = NSColor.white.withAlphaComponent(isHoveredLink ? 0.145 : 0.085)
                strokeColor = NSColor.white.withAlphaComponent(isHoveredLink ? 0.18 : 0.08)
            } else {
                fillColor = NSColor.black.withAlphaComponent(isHoveredLink ? 0.095 : 0.055)
                strokeColor = NSColor.black.withAlphaComponent(isHoveredLink ? 0.13 : 0.06)
            }

            let pillGlyphRange = glyphRange(forCharacterRange: attrRange, actualCharacterRange: nil)
            guard pillGlyphRange.length > 0 else { return }

            enumerateEnclosingRects(
                forGlyphRange: pillGlyphRange,
                withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                in: textContainers[0]
            ) { rect, _ in
                guard rect.width > 0.5, rect.height > 0.5 else { return }
                let minX = max(origin.x, rect.minX + origin.x - 2.0)
                let maxX = rect.maxX + origin.x + 2.0
                let pillRect = NSRect(
                    x: minX,
                    y: rect.minY + origin.y + 1.0,
                    width: max(2, maxX - minX),
                    height: max(4, rect.height - 2.0)
                )
                let path = NSBezierPath(roundedRect: pillRect, xRadius: 4.5, yRadius: 4.5)
                fillColor.setFill()
                path.fill()
                path.lineWidth = 0.5
                strokeColor.setStroke()
                path.stroke()
            }
        }
    }
}

/// Read-only, non-scrolling AppKit `NSTextView` delivering Linear-grade hyperlink interaction:
/// per-character `NSCursor.pointingHand` / `iBeam`, hover ink brightening + underline deepening,
/// clean decoded URL/file/subagent hover tooltips, rounded code pills, and native selection/copy.
final class OrbitInlineLinkTextView: NSTextView {
    var onOpenURL: ((URL) -> Void)?
    var isMeasuringLayout: Bool = false
    var isDarkAppearance: Bool = false {
        didSet {
            if let lm = layoutManager as? OrbitInlinePillLayoutManager {
                lm.isDark = isDarkAppearance
            }
        }
    }

    private struct MeasuredCacheSlot {
        let signature: Int
        let widthBucket: Int
        let size: CGSize
    }

    private static let maxMeasuredCacheSlots = 4
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredLinkRange: NSRange?
    private var appliedContentSignature: Int = 0
    private var measuredSizeCache: [MeasuredCacheSlot] = []

    override var acceptsFirstResponder: Bool { true }

    override var firstBaselineOffsetFromTop: CGFloat {
        guard let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 else {
            return super.firstBaselineOffsetFromTop
        }
        lm.ensureLayout(for: tc)
        let lineRect = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let font = textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            ?? NSFont.systemFont(ofSize: 15)
        return lineRect.minY + font.ascender
    }

    func applyAttributedContent(_ attributed: NSAttributedString, signature: Int, isDark: Bool) {
        isDarkAppearance = isDark
        guard appliedContentSignature != signature || textStorage?.string != attributed.string else {
            return
        }
        clearHoverLinkState()
        appliedContentSignature = signature
        measuredSizeCache.removeAll(keepingCapacity: true)
        textStorage?.setAttributedString(attributed)
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    /// Measures tight glyph bounds for `targetWidth` with a 4-slot ring cache so SwiftUI's
    /// alternating `width: nil` (`10_000`) and finite `width` probes hit cache in O(1) without
    /// thrashing `NSLayoutManager.ensureLayout(for:)`.
    func measureTightSize(forWidth targetWidth: CGFloat, minHeight: CGFloat) -> CGSize {
        let widthBucket = Int((targetWidth * 2).rounded())
        if let cached = measuredSizeCache.first(where: {
            $0.signature == appliedContentSignature && $0.widthBucket == widthBucket
        }) {
            return CGSize(width: cached.size.width, height: max(minHeight, cached.size.height))
        }
        guard let lm = layoutManager, let tc = textContainer else {
            return CGSize(width: max(1, targetWidth), height: minHeight)
        }
        isMeasuringLayout = true
        defer {
            if bounds.width > 1.0 && abs(tc.containerSize.width - bounds.width) > 0.5 {
                tc.containerSize = NSSize(width: bounds.width, height: CGFloat.greatestFiniteMagnitude)
                lm.ensureLayout(for: tc)
                needsDisplay = true
            }
            isMeasuringLayout = false
        }
        let targetContainerWidth = max(1, targetWidth)
        if abs(tc.containerSize.width - targetContainerWidth) > 0.5 {
            tc.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)

        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else {
            return CGSize(width: 1, height: minHeight)
        }
        var maxLineX: CGFloat = 0
        var maxLineY: CGFloat = 0
        var glyphIdx = 0
        var effectiveRange = NSRange(location: 0, length: 0)
        while glyphIdx < glyphCount {
            let used = lm.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: &effectiveRange)
            maxLineX = max(maxLineX, used.maxX)
            maxLineY = max(maxLineY, used.maxY)
            let next = NSMaxRange(effectiveRange)
            if next <= glyphIdx { break }
            glyphIdx = next
        }
        let usedFallback = lm.usedRect(for: tc)
        let measured = CGSize(
            width: max(1, min(targetWidth, ceil(maxLineX) + 4)),
            height: max(minHeight, ceil(max(maxLineY, usedFallback.maxY)))
        )
        if measuredSizeCache.count >= Self.maxMeasuredCacheSlots {
            measuredSizeCache.removeFirst()
        }
        measuredSizeCache.append(
            MeasuredCacheSlot(
                signature: appliedContentSignature,
                widthBucket: widthBucket,
                size: measured
            )
        )
        return measured
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !isMeasuringLayout, newSize.width > 1.0, let container = textContainer else { return }
        if abs(container.containerSize.width - newSize.width) > 0.5 {
            container.containerSize = NSSize(width: newSize.width, height: CGFloat.greatestFiniteMagnitude)
            layoutManager?.ensureLayout(for: container)
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if OrbitStageLiveScrollTracker.shared.isLiveScrolling(enclosing: self) {
            clearHoverLinkState()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
        super.mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverLinkState()
        super.mouseExited(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clearHoverLinkState()
        }
    }

    /// Resolves the exact link run under a view-local point (verifying the point lands inside
    /// the actual glyph bounding box so empty trailing line whitespace never false-triggers).
    func linkHit(at viewPoint: NSPoint) -> (range: NSRange, url: URL, kind: String, tooltip: String?)? {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage, storage.length > 0 else {
            return nil
        }
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let glyphIdx = lm.glyphIndex(for: containerPoint, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        guard glyphIdx < lm.numberOfGlyphs else { return nil }

        let glyphRect = lm.boundingRect(forGlyphRange: NSRange(location: glyphIdx, length: 1), in: tc)
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(containerPoint) else { return nil }

        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        guard charIdx < storage.length else { return nil }

        var effectiveRange = NSRange(location: 0, length: 0)
        guard let rawLink = storage.attribute(.link, at: charIdx, effectiveRange: &effectiveRange) else {
            return nil
        }
        let resolvedURL: URL? = (rawLink as? URL) ?? (rawLink as? String).flatMap { URL(string: $0) }
        guard let url = resolvedURL else { return nil }
        let kind = (storage.attribute(.orbitLinkKind, at: charIdx, effectiveRange: nil) as? String) ?? "prose"
        let tip = storage.attribute(.orbitLinkTooltip, at: charIdx, effectiveRange: nil) as? String
        return (effectiveRange, url, kind, tip)
    }

    private func updateHover(at viewPoint: NSPoint) {
        guard let hit = linkHit(at: viewPoint) else {
            clearHoverLinkState()
            return
        }
        if hoveredLinkRange == hit.range {
            NSCursor.pointingHand.set()
            return
        }
        clearHoverLinkState()
        hoveredLinkRange = hit.range

        let hoverColor: NSColor = isDarkAppearance
            ? .orbitHex(OrbitPalette.darkLinkHoverHex)
            : .orbitHex(OrbitPalette.lightLinkHoverHex)

        if let lm = layoutManager {
            var tempAttrs: [NSAttributedString.Key: Any] = [
                .foregroundColor: hoverColor,
            ]
            if hit.kind == "prose" {
                tempAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                tempAttrs[.underlineColor] = hoverColor.withAlphaComponent(isDarkAppearance ? 0.82 : 0.76)
            } else if hit.kind == "agent" {
                tempAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                tempAttrs[.underlineColor] = hoverColor.withAlphaComponent(isDarkAppearance ? 0.84 : 0.80)
            }
            lm.addTemporaryAttributes(tempAttrs, forCharacterRange: hit.range)
            if let pillLM = lm as? OrbitInlinePillLayoutManager {
                pillLM.hoveredPillRange = (hit.kind == "code") ? hit.range : nil
            }
        }
        toolTip = hit.tooltip
        NSCursor.pointingHand.set()
        needsDisplay = true
    }

    func clearHoverLinkState() {
        if let prev = hoveredLinkRange, let lm = layoutManager {
            let safeLen = min(prev.length, max(0, (textStorage?.length ?? 0) - prev.location))
            if safeLen > 0 {
                let safeRange = NSRange(location: prev.location, length: safeLen)
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: safeRange)
                lm.removeTemporaryAttribute(.underlineStyle, forCharacterRange: safeRange)
                lm.removeTemporaryAttribute(.underlineColor, forCharacterRange: safeRange)
            }
            if let pillLM = lm as? OrbitInlinePillLayoutManager {
                pillLM.hoveredPillRange = nil
            }
            hoveredLinkRange = nil
            needsDisplay = true
        }
        if toolTip != nil {
            toolTip = nil
        }
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = (link as? URL) ?? (link as? String).flatMap({ URL(string: $0) }),
           let onOpenURL {
            onOpenURL(url)
            return
        }
        super.clicked(onLink: link, at: charIndex)
    }
}

private struct OrbitMacInteractiveInlineTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    let signature: Int
    let isDark: Bool
    let textAlignment: TextAlignment
    let minLineHeight: CGFloat
    let onOpenURL: (URL) -> Void

    func makeNSView(context: Context) -> OrbitInlineLinkTextView {
        let storage = NSTextStorage()
        let layoutManager = OrbitInlinePillLayoutManager()
        layoutManager.isDark = isDark
        storage.addLayoutManager(layoutManager)

        let container = NSTextContainer(containerSize: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let tv = OrbitInlineLinkTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 24), textContainer: container)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.isHorizontallyResizable = false
        tv.isVerticallyResizable = false
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.displaysLinkToolTips = false
        tv.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        tv.onOpenURL = onOpenURL
        tv.applyAttributedContent(attributed, signature: signature, isDark: isDark)
        return tv
    }

    func updateNSView(_ nsView: OrbitInlineLinkTextView, context: Context) {
        nsView.onOpenURL = onOpenURL
        nsView.applyAttributedContent(attributed, signature: signature, isDark: isDark)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: OrbitInlineLinkTextView,
        context: Context
    ) -> CGSize? {
        if let w = proposal.width, w.isFinite {
            if w <= 1.0 {
                return CGSize(width: 1, height: minLineHeight)
            }
            let tight = nsView.measureTightSize(forWidth: w, minHeight: minLineHeight)
            return CGSize(
                width: textAlignment == .leading ? tight.width : w,
                height: tight.height
            )
        }
        return nsView.measureTightSize(forWidth: 10_000, minHeight: minLineHeight)
    }
}

struct OrbitMacRichInlineTextView: View, Equatable {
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
    var isStreamingTail: Bool = false
    var prefersAppKitInlineCodePills: Bool = false
    var textAlignment: TextAlignment = .leading

    @Environment(\.openURL) private var openURL
    @State private var mathSnapshotVersion: UInt64 = 0

    static func == (lhs: OrbitMacRichInlineTextView, rhs: OrbitMacRichInlineTextView) -> Bool {
        lhs.baseSize == rhs.baseSize
            && lhs.baseWeight == rhs.baseWeight
            && lhs.codeSize == rhs.codeSize
            && lhs.lineSpacing == rhs.lineSpacing
            && lhs.foregroundColor == rhs.foregroundColor
            && lhs.palette.isDark == rhs.palette.isDark
            && lhs.highlightQuery == rhs.highlightQuery
            && lhs.subagentKeyTag == rhs.subagentKeyTag
            && lhs.isStreamingTail == rhs.isStreamingTail
            && lhs.prefersAppKitInlineCodePills == rhs.prefersAppKitInlineCodePills
            && lhs.textAlignment == rhs.textAlignment
            && lhs.spans == rhs.spans
    }

    private enum InlineSegment {
        case spans([FfiInlineSpan])
        case math(latex: String, mathMl: String?, unicodeFallback: String?)
    }

    private var mightContainInlineMath: Bool {
        spans.contains { span in
            if span.mathMl?.isEmpty == false { return true }
            return !span.inlineCode && span.linkUrl == nil && span.text.contains("$")
        }
    }

    private var shouldUseInteractiveAppKitText: Bool {
        Self.shouldUseInteractiveAppKitText(
            spans: spans,
            isStreamingTail: isStreamingTail,
            subagentMatcher: subagentMatcher,
            prefersAppKitInlineCodePills: prefersAppKitInlineCodePills
        )
    }

    static func shouldUseInteractiveAppKitText(
        spans: [FfiInlineSpan],
        isStreamingTail: Bool = false,
        subagentMatcher: OrbitSubagentNameMatcher?,
        prefersAppKitInlineCodePills: Bool = false
    ) -> Bool {
        OrbitInlineSpanTokenizer.shouldUseInteractiveAppKitText(
            spans: spans,
            isStreamingTail: isStreamingTail,
            subagentMatcher: subagentMatcher,
            prefersAppKitInlineCodePills: prefersAppKitInlineCodePills
        )
    }

    var body: some View {
        let parsedSegments: [InlineSegment]? = mightContainInlineMath ? buildSegmentsIfHasMath() : nil
        if let segments = parsedSegments {
            let _ = mathSnapshotVersion
            buildCombinedText(segments: segments)
                .lineSpacing(lineSpacing)
                .foregroundStyle(foregroundColor)
                .tint(palette.link)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .task(id: mathTaskKey(for: segments)) {
                    await populateInlineMathCache(for: segments)
                }
        } else if shouldUseInteractiveAppKitText {
            let nsColor = NSColor(foregroundColor)
            let inkTag = nsColor.hashValue
            let nsAttr = OrbitMacStageMarkdownView.buildInteractiveNSAttributedString(
                from: spans,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize,
                lineSpacing: lineSpacing,
                textAlignment: textAlignment,
                baseInkNSColor: nsColor,
                inkTag: inkTag,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag,
                skipCacheWrite: isStreamingTail
            )
            if nsAttr.length > 0 {
                let sig: Int = {
                    var h = Hasher()
                    h.combine(nsAttr.string)
                    h.combine(baseSize)
                    h.combine(codeSize)
                    h.combine(lineSpacing)
                    h.combine(palette.isDark)
                    h.combine(highlightQuery)
                    h.combine(subagentKeyTag)
                    h.combine(inkTag)
                    h.combine(textAlignment == .leading ? 0 : (textAlignment == .center ? 1 : 2))
                    return h.finalize()
                }()
                let nsWeight: NSFont.Weight = switch baseWeight {
                case .bold: .bold
                case .semibold: .semibold
                case .medium: .medium
                default: .regular
                }
                let firstBaseline = ceil(NSFont.systemFont(ofSize: baseSize, weight: nsWeight).ascender)
                OrbitMacInteractiveInlineTextView(
                    attributed: nsAttr,
                    signature: sig,
                    isDark: palette.isDark,
                    textAlignment: textAlignment,
                    minLineHeight: ceil(baseSize + 2),
                    onOpenURL: { url in
                        openURL(url)
                    }
                )
                .alignmentGuide(.firstTextBaseline) { _ in firstBaseline }
            }
        } else {
            let attr = OrbitMacStageMarkdownView.buildAttributedString(
                from: spans,
                baseSize: baseSize,
                baseWeight: baseWeight,
                codeSize: codeSize,
                isDark: palette.isDark,
                highlightQuery: highlightQuery,
                subagentMatcher: subagentMatcher,
                subagentKeyTag: subagentKeyTag,
                skipCacheWrite: isStreamingTail
            )
            if !attr.characters.isEmpty {
                Text(attr)
                    .lineSpacing(lineSpacing)
                    .foregroundStyle(foregroundColor)
                    .tint(palette.link)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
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
                    subagentKeyTag: subagentKeyTag,
                    skipCacheWrite: isStreamingTail
                )
                combined = Text("\(combined)\(Text(attr))")

            case let .math(latex, _, unicodeFallback):
                if let cached = OrbitMathLatexRenderer.shared.peekCached(
                    latex: latex,
                    isDisplay: false,
                    isDark: palette.isDark,
                    fontSize: baseSize
                ) {
                    let offset = -max(1.5, (cached.logicalSize.height - baseSize) * 0.35)
                    let imgText = Text(Image(nsImage: cached.image)).baselineOffset(offset)
                    combined = Text("\(combined)\(imgText)")
                } else {
                    let fallback = (unicodeFallback?.isEmpty == false ? unicodeFallback : nil)
                        ?? OrbitMathLatexRenderer.latexToUnicodeFallback(latex)
                    var piece = AttributedString(fallback.isEmpty ? latex : fallback)
                    piece.font = .system(size: baseSize, weight: baseWeight, design: .serif).italic()
                    combined = Text("\(combined)\(Text(piece))")
                }
            }
        }
        return combined
    }

    private func buildSegmentsIfHasMath() -> [InlineSegment]? {
        var out: [InlineSegment] = []
        var buffer: [FfiInlineSpan] = []
        var foundMath = false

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
                foundMath = true
                continue
            }
            if !span.inlineCode && span.linkUrl == nil && span.text.contains("$") {
                let parts = Self.splitInlineDollarMath(span.text)
                if parts.contains(where: { $0.isMath }) {
                    foundMath = true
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
        guard foundMath else { return nil }
        flushBuffer()
        return out
    }

    private func mathTaskKey(for segments: [InlineSegment]) -> String {
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(Int((baseSize * 10).rounded()))
        hasher.combine(isStreamingTail)
        for seg in segments {
            if case let .math(latex, _, _) = seg {
                hasher.combine(latex)
            }
        }
        return String(hasher.finalize())
    }

    private func populateInlineMathCache(for segments: [InlineSegment]) async {
        if isStreamingTail {
            do {
                try await Task.sleep(nanoseconds: 280_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }
        var didUpdate = false
        for seg in segments {
            guard !Task.isCancelled else { return }
            if case let .math(latex, mathMl, _) = seg {
                if OrbitMathLatexRenderer.shared.peekCached(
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
        pattern: #"(?<![\\A-Za-z0-9_])\$(?!\s|\$)([^\n$]+?)(?<!\s|\\)\$(?![\$A-Za-z0-9_])"#
    )

    private static func isPlausibleInlineMath(_ inner: String) -> Bool {
        let trimmed = inner.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 240 else { return false }
        if let first = trimmed.first, first.isNumber {
            let hasMathSyntax = trimmed.contains { ch in
                ch == "\\" || ch == "^" || ch == "_" || ch == "=" || ch == "<" || ch == ">"
                    || ch == "+" || ch == "*" || ch == "/" || ch == "(" || ch == ")" || ch == "{"
                    || ch == "}"
            }
            if !hasMathSyntax {
                return false
            }
        }
        return true
    }

    static func splitInlineDollarMath(_ text: String) -> [(text: String, isMath: Bool)] {
        guard let regex = inlineDollarRegex else { return [(text, false)] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        guard !matches.isEmpty else { return [(text, false)] }

        var parts: [(String, Bool)] = []
        var cursor = text.startIndex
        var matchedAny = false
        for match in matches {
            guard let fullRange = Range(match.range, in: text),
                  let innerRange = Range(match.range(at: 1), in: text),
                  fullRange.lowerBound >= cursor else {
                continue
            }
            let inner = String(text[innerRange])
            guard isPlausibleInlineMath(inner) else { continue }
            if fullRange.lowerBound > cursor {
                parts.append((String(text[cursor..<fullRange.lowerBound]), false))
            }
            parts.append((inner, true))
            cursor = fullRange.upperBound
            matchedAny = true
        }
        guard matchedAny else { return [(text, false)] }
        if cursor < text.endIndex {
            parts.append((String(text[cursor..<text.endIndex]), false))
        }
        return parts
    }
}

// MARK: - Native Inline Image / PDF Attachment Preview Card

struct OrbitMacStageInlineMediaCard: View {
    let pathOrUrl: String
    let alt: String
    let mediaKind: String
    let palette: OrbitPalette
    let router: OrbitMacStageActionRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loadedImage: NSImage?
    @State private var didFailLoading: Bool = false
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

    private var captionText: String? {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAlt.isEmpty else { return nil }
        let fileName = (pathOrUrl as NSString).lastPathComponent
        return trimmedAlt == fileName ? nil : trimmedAlt
    }

    var body: some View {
        Group {
            if modality == .image, let loadedImage {
                VStack(alignment: .leading, spacing: 5) {
                    ZStack(alignment: .topTrailing) {
                        Button {
                            router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                        } label: {
                            Image(nsImage: loadedImage)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 460, maxHeight: 280)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.fmt("Preview %@", displayTitle))

                        HStack(spacing: 4) {
                            Button {
                                router.onOpenMedia(pathOrUrl, displayTitle, mediaKind)
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .semibold))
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
                            .font(.system(size: 12))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(2)
                    }
                }
            } else if modality == .image && didFailLoading {
                imageFailureCard
            } else if modality == .image && !didFinishResolving {
                imageLoadingPlaceholder
            } else {
                attachmentCardFallback
            }
        }
        .task(id: "\(pathOrUrl)::\(retryNonce)") {
            guard modality == .image else { return }
            didFailLoading = false
            didFinishResolving = false
            let resolvedURL: URL?
            if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pathOrUrl) {
                resolvedURL = direct
            } else if let onResolveMediaURL = router.onResolveMediaURL {
                resolvedURL = await onResolveMediaURL(pathOrUrl)
            } else if let store = router.resolvedStore {
                resolvedURL = await store.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
            } else {
                resolvedURL = nil
            }
            guard !Task.isCancelled else { return }
            guard let resolvedURL else {
                loadedImage = nil
                didFinishResolving = true
                return
            }
            let previewURL = OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 1280, quality: 82) ?? resolvedURL
            if let cached = OrbitStageImageCache.shared.cachedImage(for: previewURL, maxPixelDimension: 1024) {
                loadedImage = cached
                didFinishResolving = true
                return
            }
            let image = await OrbitStageImageCache.shared.loadImage(url: previewURL, maxPixelDimension: 1024)
            guard !Task.isCancelled else { return }
            loadedImage = image
            didFailLoading = (image == nil)
            didFinishResolving = true
        }
    }

    private var imageLoadingPlaceholder: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(palette.subtleFill)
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
                .fill(palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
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
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(pathOrUrl)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Text(modality.badgeLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .frame(maxWidth: 420, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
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
