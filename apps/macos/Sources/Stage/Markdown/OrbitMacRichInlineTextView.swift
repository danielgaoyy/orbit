import AppKit
import OrbitAppleDesign
import SwiftUI

// MARK: - Inline Rich Text with Native WebKit MathML Embedding & AppKit Interactive Links/Pills

/// Computes symmetric vertical half-leading (`minimumLineHeight` + `baselineOffset`) for AppKit
/// TextKit 1 so glyphs sit optically centered inside blue selection rects and inline-code pills
/// instead of clinging to the top edge of `NSParagraphStyle.lineSpacing`.
@MainActor
enum OrbitTextLineMetrics {
    private static let metricsLayoutManager = NSLayoutManager()

    struct Resolved: Equatable {
        let defaultLineHeight: CGFloat
        let minimumLineHeight: CGFloat
        let extraLeading: CGFloat
        let baselineOffset: CGFloat
    }

    static func resolve(for font: NSFont, desiredLineSpacing: CGFloat) -> Resolved {
        let defLH = metricsLayoutManager.defaultLineHeight(for: font)
        let clampedExtra = max(0, desiredLineSpacing)
        guard clampedExtra > 0.25 else {
            return Resolved(
                defaultLineHeight: defLH,
                minimumLineHeight: 0,
                extraLeading: 0,
                baselineOffset: 0
            )
        }
        let targetLH = (defLH + clampedExtra).rounded(.toNearestOrAwayFromZero)
        let actualExtra = max(0, targetLH - defLH)
        // Splits extra leading evenly and compensates SF Pro / PingFang SC optical vertical bias
        // (verified pixel-centered within <= 0.5pt across 12pt..22pt CJK, Latin & Monospace).
        let baselineOffset = actualExtra * 0.5 + 1.0
        return Resolved(
            defaultLineHeight: defLH,
            minimumLineHeight: targetLH,
            extraLeading: actualExtra,
            baselineOffset: baselineOffset
        )
    }
}

extension NSAttributedString.Key {
    static let orbitInlineCodePill = NSAttributedString.Key("com.orbit.inlineCodePill")
    static let orbitBlockQuoteAccent = NSAttributedString.Key("com.orbit.blockQuoteAccent")
    static let orbitLinkKind = NSAttributedString.Key("com.orbit.linkKind")
    static let orbitLinkTooltip = NSAttributedString.Key("com.orbit.linkTooltip")
    static let orbitCopyText = NSAttributedString.Key("com.orbit.copyText")
}

/// Custom TextKit 1 `NSLayoutManager` rendering crisp rounded inline-code capsules with subtle
/// hairline borders, blockquote vertical accent rails, hover-lifted link pills, and uniform
/// native accent selection fills across multi-block Stage selections.
private final class OrbitInlinePillLayoutManager: NSLayoutManager {
    var isDark: Bool = false
    var hoveredPillRange: NSRange?
    var isActiveCrossBlockParticipant: Bool = false
    weak var ownerTextView: OrbitInlineLinkTextView?

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage, storage.length > 0, !textContainers.isEmpty else { return }

        let charRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        guard charRange.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        // 1. Uniform active accent highlight across non-firstResponder blocks participating
        //    in a multi-block Stage drag selection while the host window is key.
        if isActiveCrossBlockParticipant,
           let tv = ownerTextView,
           let window = tv.window,
           window.isKeyWindow,
           window.firstResponder !== tv {
            let selRange = tv.selectedRange()
            let visibleSel = NSIntersectionRange(selRange, charRange)
            if visibleSel.length > 0 {
                let selGlyphRange = glyphRange(forCharacterRange: visibleSel, actualCharacterRange: nil)
                if selGlyphRange.length > 0 {
                    NSColor.selectedTextBackgroundColor.setFill()
                    enumerateEnclosingRects(
                        forGlyphRange: selGlyphRange,
                        withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                        in: textContainers[0]
                    ) { rect, _ in
                        guard rect.width > 0.5, rect.height > 0.5 else { return }
                        let drawRect = NSRect(
                            x: rect.minX + origin.x,
                            y: rect.minY + origin.y,
                            width: rect.width,
                            height: rect.height
                        )
                        drawRect.fill()
                    }
                }
            }
        }

        // 2. Blockquote vertical capsule accent bar (matches standalone SwiftUI blockquote chrome).
        storage.enumerateAttribute(.orbitBlockQuoteAccent, in: charRange, options: []) { value, attrRange, _ in
            guard value != nil else { return }
            let quoteGlyphRange = glyphRange(forCharacterRange: attrRange, actualCharacterRange: nil)
            guard quoteGlyphRange.length > 0 else { return }

            var minY = CGFloat.greatestFiniteMagnitude
            var maxY: CGFloat = 0
            enumerateLineFragments(forGlyphRange: quoteGlyphRange) { rect, _, _, _, _ in
                minY = min(minY, rect.minY)
                maxY = max(maxY, rect.maxY)
            }
            guard maxY > minY + 1.0 else { return }
            let barRect = NSRect(
                x: origin.x + 2.0,
                y: origin.y + minY + 2.0,
                width: 2.5,
                height: max(4.0, (maxY - minY) - 4.0)
            )
            let barColor: NSColor = isDark
                ? NSColor.white.withAlphaComponent(0.22)
                : NSColor.black.withAlphaComponent(0.18)
            barColor.setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 1.25, yRadius: 1.25).fill()
        }

        // 3. Rounded inline-code capsules with hairline borders.
        //    Use per-line tight glyph bounds rather than `enumerateEnclosingRects` so wrapped
        //    inline code inside list items / blockquotes respects `headIndent` and never protrudes
        //    into the left bullet margin or stretches across trailing line whitespace.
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

            let pillRects = OrbitInlineCodePillLayout.pillRects(
                in: self,
                textContainer: textContainers[0],
                textStorage: storage,
                glyphRange: pillGlyphRange,
                origin: origin
            )
            for pillRect in pillRects {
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

/// Computes tight per-line rounded capsule rects for inline-code glyph ranges in TextKit 1.
/// Preserves paragraph `headIndent` on wrapped continuation lines and trims soft-wrap trailing
/// spaces on intermediate lines so pills never bleed into bullet margins or overextend right.
@MainActor
enum OrbitInlineCodePillLayout {
    static func pillRects(
        in layoutManager: NSLayoutManager,
        textContainer: NSTextContainer,
        textStorage: NSTextStorage,
        glyphRange pillGlyphRange: NSRange,
        origin: NSPoint
    ) -> [NSRect] {
        guard pillGlyphRange.length > 0 else { return [] }
        let nsText = textStorage.string as NSString
        let totalLength = nsText.length
        let pillMaxGlyph = NSMaxRange(pillGlyphRange)
        var results: [NSRect] = []

        layoutManager.enumerateLineFragments(forGlyphRange: pillGlyphRange) { _, _, _, lineGlyphRange, _ in
            var segment = NSIntersectionRange(pillGlyphRange, lineGlyphRange)
            guard segment.length > 0 else { return }

            // On intermediate wrapped lines, trim trailing soft-wrap whitespace so the capsule
            // hugs the final visible glyph instead of extending an empty gray tail.
            if NSMaxRange(segment) < pillMaxGlyph {
                while segment.length > 0 {
                    let lastGlyph = NSMaxRange(segment) - 1
                    let charIdx = layoutManager.characterIndexForGlyph(at: lastGlyph)
                    guard charIdx < totalLength else { break }
                    let ch = nsText.character(at: charIdx)
                    if ch == 0x20 || ch == 0x09 {
                        segment.length -= 1
                    } else {
                        break
                    }
                }
            }
            guard segment.length > 0 else { return }

            let glyphRect = layoutManager.boundingRect(forGlyphRange: segment, in: textContainer)
            guard glyphRect.width > 0.5, glyphRect.height > 0.5 else { return }

            let horizontalPad: CGFloat = 2.0
            let minX = max(origin.x, glyphRect.minX + origin.x - horizontalPad)
            let maxX = glyphRect.maxX + origin.x + horizontalPad
            let verticalInset = min(2.5, max(1.0, (glyphRect.height - 17.0) * 0.4))
            results.append(
                NSRect(
                    x: minX,
                    y: glyphRect.minY + origin.y + verticalInset,
                    width: max(2.0, maxX - minX),
                    height: max(4.0, glyphRect.height - verticalInset * 2.0)
                )
            )
        }
        return results
    }
}

struct OrbitWrappedCodeGutterStyle: Equatable {
    let gutterWidth: CGFloat
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let inkColor: NSColor
}

/// Read-only, non-scrolling AppKit `NSTextView` delivering Linear-grade hyperlink interaction,
/// unified multi-paragraph prose rendering, rounded code pills, blockquote rails, and seamless
/// Stage-wide cross-block drag selection + smart copy via `OrbitStageCrossBlockSelectionCoordinator`.
final class OrbitInlineLinkTextView: NSTextView {
    var onOpenURL: ((URL) -> Void)?
    var isMeasuringLayout: Bool = false
    var selectionRole: OrbitStageSelectableRole = .prose
    var allowsHorizontalUnboundedWidth: Bool = false
    var wrappedLineNumberGutter: OrbitWrappedCodeGutterStyle? = nil {
        didSet {
            guard oldValue != wrappedLineNumberGutter else { return }
            measuredSizeCache.removeAll(keepingCapacity: true)
            cachedNaturalUnwrappedSize = nil
            lastLeadingLayoutRange = nil
            if !isMeasuringLayout, bounds.width > 1.0, let container = textContainer {
                let gutterWidth = wrappedLineNumberGutter?.gutterWidth ?? 0
                let bodyWidth = max(1, bounds.width - gutterWidth)
                let targetWidth = allowsHorizontalUnboundedWidth ? max(bodyWidth, 1_000_000) : bodyWidth
                if abs(container.containerSize.width - targetWidth) > 0.5 {
                    container.containerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
                }
            }
            rebuildLineStartOffsetsIfNeeded()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    private var lineStartCharOffsets: [Int] = []
    var isPartOfActiveCrossBlockSelection: Bool = false {
        didSet {
            if let lm = layoutManager as? OrbitInlinePillLayoutManager {
                lm.isActiveCrossBlockParticipant = isPartOfActiveCrossBlockSelection
            }
            if oldValue != isPartOfActiveCrossBlockSelection {
                needsDisplay = true
            }
        }
    }
    var isDarkAppearance: Bool = false {
        didSet {
            if let lm = layoutManager as? OrbitInlinePillLayoutManager {
                lm.isDark = isDarkAppearance
            }
            if oldValue != isDarkAppearance {
                needsDisplay = true
            }
        }
    }

    private weak var registeredCoordinator: OrbitStageCrossBlockSelectionCoordinator?

    private struct MeasuredCacheSlot {
        let signature: Int
        let widthBucket: Int
        let size: CGSize
    }

    private static let maxMeasuredCacheSlots = 8
    private static let sharedMeasuredSizeCache: NSCache<NSString, NSValue> = {
        let c = NSCache<NSString, NSValue>()
        c.countLimit = 4_000
        return c
    }()
    private static let sharedCachePurgeRegistration: Void = {
        OrbitDesignCacheManager.registerPurgeHook("OrbitInlineLinkTextView.measuredSizeCache") {
            Task { @MainActor in
                OrbitInlineLinkTextView.sharedMeasuredSizeCache.removeAllObjects()
            }
        }
    }()
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var hasInteractiveLinks: Bool = false
    var hasCustomHoverTrackingArea: Bool { hoverTrackingArea != nil }
    private var hoveredLinkRange: NSRange?
    private var hasAppliedContent: Bool = false
    private var appliedContentSignature: Int = 0
    private var appliedContentLength: Int = -1
    private var measuredSizeCache: [MeasuredCacheSlot] = []
    /// Tracks the container width and tight leading content width from the latest TextKit layout
    /// so `setFrameSize` does not shrink `containerSize.width` and invalidate glyphs we just laid out.
    private var lastLeadingLayoutRange: (signature: Int, containerWidth: CGFloat, tightWidth: CGFloat)? = nil
    var preservesLeadingContainerWidth: Bool = false
    /// Cached single-line / unwrapped natural bounds for the active content signature.
    /// Any proposed `targetWidth >= naturalBounds.width` can return immediately in O(1)
    /// without invoking `NSLayoutManager.ensureLayout(for:)` during window resizes.
    private var cachedNaturalUnwrappedSize: (signature: Int, length: Int, size: CGSize)? = nil

    private static let scratchMeasureStorage = NSTextStorage()
    private static let scratchMeasureLayoutManager: NSLayoutManager = {
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = false
        scratchMeasureStorage.addLayoutManager(lm)
        lm.addTextContainer(scratchMeasureContainer)
        return lm
    }()
    private static let scratchMeasureContainer: NSTextContainer = {
        let tc = NSTextContainer(containerSize: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.widthTracksTextView = false
        return tc
    }()

    static func clearSharedMeasuredSizeCache() {
        sharedMeasuredSizeCache.removeAllObjects()
    }

    static func hasCachedMeasuredSize(signature: Int, length: Int, forWidth targetWidth: CGFloat) -> Bool {
        let bucketedWidth = max(1, targetWidth.rounded(.up))
        let sharedKey = "\(signature)|\(length)|\(Int(bucketedWidth))" as NSString
        return sharedMeasuredSizeCache.object(forKey: sharedKey) != nil
    }

    /// Pre-measures `attributed` into `sharedMeasuredSizeCache` using a single reusable scratch
    /// TextKit pipeline (zero `NSTextView` allocation) so newly prepended historical turns hit
    /// O(1) cached heights on their very first SwiftUI layout frame.
    static func prewarmMeasuredSize(
        attributed: NSAttributedString,
        signature: Int,
        forWidth targetWidth: CGFloat,
        minHeight: CGFloat
    ) {
        _ = sharedCachePurgeRegistration
        let length = attributed.length
        guard length > 0, targetWidth.isFinite, targetWidth > 1 else { return }
        let bucketedWidth = max(1, targetWidth.rounded(.up))
        let sharedKey = "\(signature)|\(length)|\(Int(bucketedWidth))" as NSString
        if sharedMeasuredSizeCache.object(forKey: sharedKey) != nil {
            return
        }
        let lm = scratchMeasureLayoutManager
        let tc = scratchMeasureContainer
        if abs(tc.containerSize.width - bucketedWidth) > 0.5 {
            tc.containerSize = NSSize(width: bucketedWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        scratchMeasureStorage.setAttributedString(attributed)
        lm.ensureLayout(for: tc)
        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else {
            scratchMeasureStorage.setAttributedString(NSAttributedString())
            return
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
        let rawWidth = ceil(maxLineX) + 4
        let rawHeight = max(minHeight, ceil(max(maxLineY, usedFallback.maxY)))
        let measured = CGSize(
            width: max(1, min(bucketedWidth, rawWidth)),
            height: rawHeight
        )
        sharedMeasuredSizeCache.setObject(NSValue(size: measured), forKey: sharedKey)
        scratchMeasureStorage.setAttributedString(NSAttributedString())
    }

    override var acceptsFirstResponder: Bool { true }

    override var firstBaselineOffsetFromTop: CGFloat {
        guard let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 else {
            return super.firstBaselineOffsetFromTop
        }
        lm.ensureLayout(for: tc)
        let lineRect = lm.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        let glyphBaseline = lm.location(forGlyphAt: 0).y
        let baselineOffset = (textStorage?.attribute(.baselineOffset, at: 0, effectiveRange: nil) as? NSNumber)
            .map { CGFloat($0.doubleValue) } ?? 0
        return lineRect.minY + glyphBaseline - baselineOffset
    }

    private static func containsLinkAttribute(in attributed: NSAttributedString) -> Bool {
        guard attributed.length > 0 else { return false }
        var found = false
        attributed.enumerateAttribute(
            .link,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private static let incrementalPatchAttributeKeys: [NSAttributedString.Key] = [
        .font,
        .foregroundColor,
        .backgroundColor,
        .link,
        .underlineStyle,
        .underlineColor,
        .strikethroughStyle,
        .baselineOffset,
        .attachment,
        .paragraphStyle,
        .kern,
        .orbitInlineCodePill,
        .orbitLinkKind,
        .orbitLinkTooltip,
        .orbitBlockQuoteAccent,
        .orbitCopyText,
    ]

    private static func attributesEqualForIncrementalPatch(
        _ lhs: [NSAttributedString.Key: Any],
        _ rhs: [NSAttributedString.Key: Any]
    ) -> Bool {
        if lhs.count != rhs.count { return false }
        var checkedKeys = Set<NSAttributedString.Key>(incrementalPatchAttributeKeys)
        for key in lhs.keys { checkedKeys.insert(key) }
        for key in rhs.keys { checkedKeys.insert(key) }
        for key in checkedKeys {
            let lv = lhs[key]
            let rv = rhs[key]
            switch (lv, rv) {
            case (nil, nil):
                continue
            case let (lObj as NSObject, rObj as NSObject):
                if !lObj.isEqual(rObj) { return false }
            default:
                return false
            }
        }
        return true
    }

    /// Snaps a UTF-16 diff offset backward to a composed-character boundary on both strings
    /// so incremental patch replacements never slice through surrogate pairs (Emoji / non-BMP)
    /// or combining grapheme clusters.
    private static func alignToComposedCharacterBoundary(
        _ offset: Int,
        lhs: NSString,
        rhs: NSString
    ) -> Int {
        var aligned = offset
        while aligned > 0 {
            var next = aligned
            if next < lhs.length {
                let lhsStart = lhs.rangeOfComposedCharacterSequence(at: next).location
                if lhsStart < next { next = lhsStart }
            }
            if next < rhs.length {
                let rhsStart = rhs.rangeOfComposedCharacterSequence(at: next).location
                if rhsStart < next { next = rhsStart }
            }
            if next == aligned { break }
            aligned = next
        }
        return aligned
    }

    /// Finds the first UTF-16 offset where either text or visual attributes differ between the
    /// existing `NSTextStorage` and the incoming `NSAttributedString` so streaming appends only
    /// replace the changed tail instead of nuking glyph layout and drag-selection from glyph 0.
    static func firstDiffUTF16Offset(
        between lhs: NSAttributedString,
        and rhs: NSAttributedString
    ) -> Int {
        let minLen = min(lhs.length, rhs.length)
        guard minLen > 0 else { return 0 }
        let lhsStr = lhs.string as NSString
        let rhsStr = rhs.string as NSString
        var offset = 0
        while offset < minLen {
            var r1 = NSRange(location: 0, length: 0)
            var r2 = NSRange(location: 0, length: 0)
            let a1 = lhs.attributes(at: offset, effectiveRange: &r1)
            let a2 = rhs.attributes(at: offset, effectiveRange: &r2)
            if !attributesEqualForIncrementalPatch(a1, a2) {
                return alignToComposedCharacterBoundary(offset, lhs: lhsStr, rhs: rhsStr)
            }
            let runEnd = min(minLen, min(NSMaxRange(r1), NSMaxRange(r2)))
            let spanLen = runEnd - offset
            if spanLen > 0 {
                let sliceRange = NSRange(location: offset, length: spanLen)
                if lhsStr.substring(with: sliceRange) != rhsStr.substring(with: sliceRange) {
                    var idx = offset
                    while idx < runEnd {
                        if lhsStr.character(at: idx) != rhsStr.character(at: idx) {
                            return alignToComposedCharacterBoundary(idx, lhs: lhsStr, rhs: rhsStr)
                        }
                        idx += 1
                    }
                }
            }
            offset = max(offset + 1, runEnd)
        }
        return alignToComposedCharacterBoundary(minLen, lhs: lhsStr, rhs: rhsStr)
    }

    func applyAttributedContent(_ attributed: NSAttributedString, signature: Int, isDark: Bool) {
        isDarkAppearance = isDark
        let nextLength = attributed.length
        guard !hasAppliedContent
            || appliedContentSignature != signature
            || appliedContentLength != nextLength else {
            return
        }
        clearHoverLinkState()
        let hadPrevious = hasAppliedContent
        hasAppliedContent = true
        appliedContentSignature = signature
        appliedContentLength = nextLength
        measuredSizeCache.removeAll(keepingCapacity: true)
        cachedNaturalUnwrappedSize = nil
        lastLeadingLayoutRange = nil
        if let storage = textStorage {
            if hadPrevious, storage.length > 0, nextLength > 0 {
                let diffStart = Self.firstDiffUTF16Offset(between: storage, and: attributed)
                if diffStart == storage.length && diffStart == nextLength {
                    return
                }
                if diffStart > 0 {
                    let prevSel = selectedRange()
                    let preserveSelection = prevSel.length > 0 && NSMaxRange(prevSel) <= diffStart
                    let replaceRange = NSRange(location: diffStart, length: storage.length - diffStart)
                    let suffixRange = NSRange(location: diffStart, length: nextLength - diffStart)
                    storage.beginEditing()
                    storage.replaceCharacters(
                        in: replaceRange,
                        with: attributed.attributedSubstring(from: suffixRange)
                    )
                    storage.endEditing()
                    if preserveSelection {
                        setSelectedRange(prevSel)
                    }
                } else {
                    storage.setAttributedString(attributed)
                }
            } else {
                storage.setAttributedString(attributed)
            }
        }
        let nextHasLinks = Self.containsLinkAttribute(in: attributed)
        if hasInteractiveLinks != nextHasLinks {
            hasInteractiveLinks = nextHasLinks
            syncHoverTrackingArea()
        }
        rebuildLineStartOffsetsIfNeeded()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    private func rebuildLineStartOffsetsIfNeeded() {
        guard wrappedLineNumberGutter != nil, let storage = textStorage else {
            if !lineStartCharOffsets.isEmpty {
                lineStartCharOffsets.removeAll(keepingCapacity: true)
            }
            return
        }
        let ns = storage.string as NSString
        let len = ns.length
        lineStartCharOffsets.removeAll(keepingCapacity: true)
        lineStartCharOffsets.append(0)
        guard len > 0 else { return }
        var searchLoc = 0
        while searchLoc < len {
            let found = ns.range(
                of: "\n",
                options: .literal,
                range: NSRange(location: searchLoc, length: len - searchLoc)
            )
            guard found.location != NSNotFound else { break }
            let nextStart = found.location + found.length
            lineStartCharOffsets.append(nextStart)
            searchLoc = nextStart
        }
    }

    override var textContainerOrigin: NSPoint {
        if let gutter = wrappedLineNumberGutter {
            return NSPoint(x: gutter.gutterWidth, y: 0)
        }
        return super.textContainerOrigin
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let gutter = wrappedLineNumberGutter,
              dirtyRect.minX < gutter.gutterWidth,
              let lm = layoutManager,
              let tc = textContainer,
              let storage = textStorage else {
            return
        }
        if lineStartCharOffsets.isEmpty {
            rebuildLineStartOffsetsIfNeeded()
        }
        guard !lineStartCharOffsets.isEmpty else { return }

        let font = OrbitStageMarkdownCache.monospacedFont(size: gutter.fontSize, bold: false, italic: false)
        let metrics = OrbitTextLineMetrics.resolve(for: font, desiredLineSpacing: gutter.lineSpacing)
        let para = NSMutableParagraphStyle()
        para.alignment = .right
        para.lineSpacing = 0
        para.minimumLineHeight = metrics.minimumLineHeight
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: gutter.inkColor,
            .paragraphStyle: para,
        ]
        if metrics.baselineOffset > 0.01 {
            attrs[.baselineOffset] = metrics.baselineOffset
        }

        let drawWidth = max(8, gutter.gutterWidth - 12)
        let len = storage.length
        if len == 0 {
            let lineH = max(metrics.defaultLineHeight, metrics.minimumLineHeight)
            ("1" as NSString).draw(in: NSRect(x: 0, y: 0, width: drawWidth, height: lineH), withAttributes: attrs)
            return
        }

        lm.ensureLayout(for: tc)
        let containerDirty = NSRect(
            x: 0,
            y: max(0, dirtyRect.minY - 4),
            width: max(1, tc.containerSize.width),
            height: dirtyRect.height + 8
        )
        let visibleGlyphs = lm.glyphRange(forBoundingRect: containerDirty, in: tc)
        let visibleChars = visibleGlyphs.length > 0
            ? lm.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
            : NSRange(location: 0, length: len)

        var lo = 0
        var hi = lineStartCharOffsets.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lineStartCharOffsets[mid] <= visibleChars.location {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let startLineIdx = max(0, lo - 1)
        let maxVisibleChar = NSMaxRange(visibleChars)

        for lineIdx in startLineIdx..<lineStartCharOffsets.count {
            let charStart = lineStartCharOffsets[lineIdx]
            if charStart > maxVisibleChar && charStart < len {
                break
            }
            let lineRect: NSRect
            if charStart < len {
                let glyphIdx = lm.glyphIndexForCharacter(at: charStart)
                guard glyphIdx < lm.numberOfGlyphs else { continue }
                lineRect = lm.lineFragmentRect(forGlyphAt: glyphIdx, effectiveRange: nil)
            } else if lm.extraLineFragmentTextContainer != nil, lm.extraLineFragmentRect.height > 0.5 {
                lineRect = lm.extraLineFragmentRect
            } else {
                continue
            }
            if lineRect.maxY < dirtyRect.minY - 4 { continue }
            if lineRect.minY > dirtyRect.maxY + 4 { break }
            ("\(lineIdx + 1)" as NSString).draw(
                in: NSRect(x: 0, y: lineRect.minY, width: drawWidth, height: lineRect.height),
                withAttributes: attrs
            )
        }
    }

    /// Measures tight glyph bounds for `targetWidth` with:
    /// 1. O(1) natural unwrapped width short-circuit (wide resizes never re-layout short blocks);
    /// 2. Live-resize width bucketing (`4pt` during `inLiveResize`, `1pt` at rest) to eliminate
    ///    sub-pixel `NSLayoutManager.ensureLayout(for:)` storms across every mounted turn;
    /// 3. 8-slot local ring cache + bounded shared `NSCache`.
    func measureTightSize(forWidth targetWidth: CGFloat, minHeight: CGFloat) -> CGSize {
        _ = Self.sharedCachePurgeRegistration
        if let natural = cachedNaturalUnwrappedSize,
           natural.signature == appliedContentSignature,
           natural.length == appliedContentLength,
           targetWidth >= natural.size.width {
            return CGSize(width: natural.size.width, height: max(minHeight, natural.size.height))
        }
        let isLiveResize = OrbitMacResizePerformanceState.shared.isCoarseTextMeasurementActive(for: window)
        let bucketStep: CGFloat = isLiveResize ? 8.0 : 1.0
        let bucketedWidth = max(1, (targetWidth / bucketStep).rounded(.up) * bucketStep)
        let widthBucket = Int(bucketedWidth) | (isLiveResize ? 0x4000_0000 : 0)
        if let cached = measuredSizeCache.first(where: {
            $0.signature == appliedContentSignature && $0.widthBucket == widthBucket
        }) {
            return CGSize(width: min(targetWidth, cached.size.width), height: max(minHeight, cached.size.height))
        }
        let sharedKey = "\(appliedContentSignature)|\(appliedContentLength)|\(Int(bucketedWidth))" as NSString
        if let sharedHit = Self.sharedMeasuredSizeCache.object(forKey: sharedKey) {
            let sz = sharedHit.sizeValue
            let clamped = CGSize(width: min(targetWidth, sz.width), height: max(minHeight, sz.height))
            if measuredSizeCache.count >= Self.maxMeasuredCacheSlots {
                measuredSizeCache.removeFirst()
            }
            measuredSizeCache.append(
                MeasuredCacheSlot(
                    signature: appliedContentSignature,
                    widthBucket: widthBucket,
                    size: sz
                )
            )
            return clamped
        }
        guard let lm = layoutManager, let tc = textContainer else {
            return CGSize(width: max(1, targetWidth), height: minHeight)
        }
        let keepMeasuredContainerWidth = isLiveResize
            || OrbitMacResizePerformanceState.shared.isSplitOrLiveResizeActive(for: window)
        let gutterWidth = wrappedLineNumberGutter?.gutterWidth ?? 0
        isMeasuringLayout = true
        defer {
            // During active split transitions or live resizes, `setFrameSize` immediately adopts
            // `targetContainerWidth` on the same frame — resetting `containerSize` back to stale
            // `bounds.width` here would discard the glyph layout we just computed and double work!
            let settledBodyWidth = max(1, bounds.width - gutterWidth)
            if !keepMeasuredContainerWidth && bounds.width > 1.0 && abs(tc.containerSize.width - settledBodyWidth) > 0.5 {
                tc.containerSize = NSSize(width: settledBodyWidth, height: CGFloat.greatestFiniteMagnitude)
            }
            isMeasuringLayout = false
        }
        let targetContainerWidth = max(1, isLiveResize ? bucketedWidth : targetWidth)
        if abs(tc.containerSize.width - targetContainerWidth) > 0.5 {
            tc.containerSize = NSSize(width: targetContainerWidth, height: CGFloat.greatestFiniteMagnitude)
        }
        lm.ensureLayout(for: tc)

        let glyphCount = lm.numberOfGlyphs
        guard glyphCount > 0 else {
            return CGSize(width: 1, height: minHeight)
        }
        let usedFallback = lm.usedRect(for: tc)
        var maxLineX: CGFloat = 0
        var maxLineY: CGFloat = 0
        var lineCount = 0
        // Fast O(1) bounding-box path for large multi-line blocks (`> 256` glyphs) where TextKit's
        // cached `usedRect(for:)` avoids walking hundreds of line fragments on `@MainActor` at 120Hz.
        if glyphCount > 256 {
            var firstRange = NSRange(location: 0, length: 0)
            let firstUsed = lm.lineFragmentUsedRect(forGlyphAt: 0, effectiveRange: &firstRange)
            if NSMaxRange(firstRange) >= glyphCount {
                lineCount = 1
                maxLineX = firstUsed.maxX
                maxLineY = firstUsed.maxY
            } else {
                lineCount = 2
                maxLineX = usedFallback.maxX
                maxLineY = usedFallback.maxY
            }
        } else {
            var glyphIdx = 0
            var effectiveRange = NSRange(location: 0, length: 0)
            while glyphIdx < glyphCount {
                let used = lm.lineFragmentUsedRect(forGlyphAt: glyphIdx, effectiveRange: &effectiveRange)
                maxLineX = max(maxLineX, used.maxX)
                maxLineY = max(maxLineY, used.maxY)
                lineCount += 1
                let next = NSMaxRange(effectiveRange)
                if next <= glyphIdx { break }
                glyphIdx = next
            }
        }
        let rawWidth = ceil(maxLineX) + 4
        let rawHeight = max(minHeight, ceil(max(maxLineY, usedFallback.maxY)))
        let measured = CGSize(
            width: max(1, min(bucketedWidth, rawWidth)),
            height: rawHeight
        )
        if preservesLeadingContainerWidth {
            lastLeadingLayoutRange = (
                signature: appliedContentSignature,
                containerWidth: targetContainerWidth,
                tightWidth: measured.width
            )
        }
        // A single-line block with no hard newline and spare room on the right is guaranteed
        // to keep the exact same size for every wider width proposal.
        if lineCount == 1 && rawWidth + 2 < targetContainerWidth,
           let s = textStorage?.string, !s.contains("\n") {
            cachedNaturalUnwrappedSize = (
                signature: appliedContentSignature,
                length: appliedContentLength,
                size: CGSize(width: max(1, rawWidth), height: rawHeight)
            )
        }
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
        if !isLiveResize || abs(bucketedWidth - targetWidth) <= 1.0 {
            Self.sharedMeasuredSizeCache.setObject(NSValue(size: measured), forKey: sharedKey)
        }
        return CGSize(width: min(targetWidth, measured.width), height: measured.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        syncHoverTrackingArea()
    }

    private func syncHoverTrackingArea() {
        if hasInteractiveLinks {
            if hoverTrackingArea == nil {
                let area = NSTrackingArea(
                    rect: .zero,
                    options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                    owner: self,
                    userInfo: nil
                )
                addTrackingArea(area)
                hoverTrackingArea = area
            }
        } else if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
            hoverTrackingArea = nil
        }
    }

    /// Non-scrolling inline prose cell embedded inside an outer `NSScrollView` (cross-block drag
    /// autoscrolling is owned by `OrbitStageCrossBlockSelectionCoordinator`): never let `NSTextView`
    /// or `NSLayoutManager` (`_resizeTextViewForTextContainer:`, `viewDidEndLiveResize`, focus, or
    /// layout passes) hijack the ancestor scroll view via `scroll(_:)` or `scrollToVisible(_:)`.
    override func scroll(_ point: NSPoint) {}

    override func scrollToVisible(_ rect: NSRect) -> Bool {
        false
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        guard !isMeasuringLayout, newSize.width > 1.0, let container = textContainer else { return }
        let gutterWidth = wrappedLineNumberGutter?.gutterWidth ?? 0
        let bodyWidth = max(1, newSize.width - gutterWidth)
        let targetWidth = allowsHorizontalUnboundedWidth ? max(bodyWidth, 1_000_000) : bodyWidth
        if !allowsHorizontalUnboundedWidth,
           preservesLeadingContainerWidth,
           let range = lastLeadingLayoutRange,
           range.signature == appliedContentSignature,
           abs(container.containerSize.width - range.containerWidth) <= 0.5,
           targetWidth >= range.tightWidth - 0.5,
           targetWidth <= range.containerWidth + 0.5 {
            return
        }
        if abs(container.containerSize.width - targetWidth) > 0.5 {
            container.containerSize = NSSize(width: targetWidth, height: CGFloat.greatestFiniteMagnitude)
            lastLeadingLayoutRange = nil
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        if OrbitMacScrollPhysicsController.shared.isActivelyScrolling
            || OrbitStageLiveScrollTracker.shared.isLiveScrolling(enclosing: self) {
            clearHoverLinkState()
            return
        }
        guard hasInteractiveLinks else {
            super.mouseMoved(with: event)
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

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        syncSelectionCoordinatorRegistration()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            clearHoverLinkState()
        }
        syncSelectionCoordinatorRegistration()
    }

    func attachResolvedCoordinatorIfNeeded(_ coordinator: OrbitStageCrossBlockSelectionCoordinator) {
        if registeredCoordinator !== coordinator {
            registeredCoordinator?.unregister(self)
            registeredCoordinator = coordinator
            coordinator.register(self)
        }
    }

    private func syncSelectionCoordinatorRegistration() {
        let nextCoordinator: OrbitStageCrossBlockSelectionCoordinator? = window != nil
            ? OrbitStageCrossBlockSelectionCoordinator.coordinator(for: self)
            : nil
        if registeredCoordinator !== nextCoordinator {
            registeredCoordinator?.unregister(self)
            registeredCoordinator = nextCoordinator
            nextCoordinator?.register(self)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if registeredCoordinator == nil, window != nil {
            syncSelectionCoordinatorRegistration()
        }
        if let coordinator = registeredCoordinator,
           coordinator.handleMouseDown(on: self, event: event) {
            return
        }
        super.mouseDown(with: event)
    }

    override func copy(_ sender: Any?) {
        if let coordinator = registeredCoordinator, coordinator.hasCrossBlockSelection {
            if coordinator.copySelectionToPasteboard() {
                return
            }
        }
        let range = selectedRange()
        if range.length > 0, let storage = textStorage, NSMaxRange(range) <= storage.length {
            let sub = OrbitStageCrossBlockSelectionCoordinator.extractPlainText(from: storage, range: range)
            let formatted = OrbitStageCrossBlockSelectionCoordinator.assembleCopiedText(
                from: [(sub, selectionRole)]
            )
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(formatted, forType: .string)
            return
        }
        super.copy(sender)
    }

    override func selectAll(_ sender: Any?) {
        registeredCoordinator?.clearAllSelections(except: self)
        super.selectAll(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(NSText.copy(_:)) {
            if selectedRange().length > 0 {
                return true
            }
            if registeredCoordinator?.hasAnySelection == true {
                return true
            }
        }
        return super.validateUserInterfaceItem(item)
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

struct OrbitMacInteractiveInlineTextView: NSViewRepresentable {
    let attributed: NSAttributedString
    let signature: Int
    let isDark: Bool
    let textAlignment: TextAlignment
    let minLineHeight: CGFloat
    var selectionRole: OrbitStageSelectableRole = .prose
    var allowsHorizontalUnboundedWidth: Bool = false
    var fillsProposedWidth: Bool = false
    var wrappedLineNumberGutter: OrbitWrappedCodeGutterStyle? = nil
    let onOpenURL: (URL) -> Void

    func makeNSView(context: Context) -> OrbitInlineLinkTextView {
        let storage = NSTextStorage()
        let layoutManager = OrbitInlinePillLayoutManager()
        layoutManager.isDark = isDark
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)

        let container = NSTextContainer(containerSize: NSSize(width: 10_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)

        let tv = OrbitInlineLinkTextView(frame: .zero, textContainer: container)
        layoutManager.ownerTextView = tv
        tv.wantsLayer = true
        tv.layerContentsRedrawPolicy = .onSetNeedsDisplay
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
        tv.selectionRole = selectionRole
        tv.allowsHorizontalUnboundedWidth = allowsHorizontalUnboundedWidth
        tv.wrappedLineNumberGutter = wrappedLineNumberGutter
        tv.preservesLeadingContainerWidth = (textAlignment == .leading && wrappedLineNumberGutter == nil)
        tv.onOpenURL = onOpenURL
        tv.applyAttributedContent(attributed, signature: signature, isDark: isDark)
        return tv
    }

    func updateNSView(_ nsView: OrbitInlineLinkTextView, context: Context) {
        nsView.selectionRole = selectionRole
        nsView.allowsHorizontalUnboundedWidth = allowsHorizontalUnboundedWidth
        nsView.wrappedLineNumberGutter = wrappedLineNumberGutter
        nsView.preservesLeadingContainerWidth = (textAlignment == .leading && wrappedLineNumberGutter == nil)
        nsView.onOpenURL = onOpenURL
        nsView.applyAttributedContent(attributed, signature: signature, isDark: isDark)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: OrbitInlineLinkTextView,
        context: Context
    ) -> CGSize? {
        let gutterWidth = wrappedLineNumberGutter?.gutterWidth ?? 0
        if allowsHorizontalUnboundedWidth {
            let tight = nsView.measureTightSize(forWidth: 1_000_000, minHeight: minLineHeight)
            return CGSize(width: tight.width + gutterWidth, height: tight.height)
        }
        if let w = proposal.width, w.isFinite {
            if w <= 1.0 + gutterWidth {
                return CGSize(width: max(1, w), height: minLineHeight)
            }
            let tight = nsView.measureTightSize(forWidth: max(1, w - gutterWidth), minHeight: minLineHeight)
            return CGSize(
                width: (fillsProposedWidth || textAlignment != .leading || gutterWidth > 0)
                    ? w
                    : min(w, tight.width + gutterWidth),
                height: tight.height
            )
        }
        let tight = nsView.measureTightSize(forWidth: 10_000, minHeight: minLineHeight)
        return CGSize(width: tight.width + gutterWidth, height: tight.height)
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
    var participatesInCrossBlockSelection: Bool = false
    var selectionRole: OrbitStageSelectableRole = .prose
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
            && lhs.participatesInCrossBlockSelection == rhs.participatesInCrossBlockSelection
            && lhs.selectionRole == rhs.selectionRole
            && lhs.textAlignment == rhs.textAlignment
            && lhs.spans == rhs.spans
    }

    private struct AsyncInlineMathItem {
        let latex: String
        let mathMl: String?
    }

    private static func hasPotentialDollarMathPair(_ text: String) -> Bool {
        guard let first = text.firstIndex(of: "$") else { return false }
        let rest = text[text.index(after: first)...]
        return rest.contains("$")
    }

    private var mightContainInlineMath: Bool {
        spans.contains { span in
            if span.mathMl?.isEmpty == false { return true }
            return !span.inlineCode && span.linkUrl == nil && Self.hasPotentialDollarMathPair(span.text)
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
        let asyncMathItems: [AsyncInlineMathItem] = mightContainInlineMath ? extractAsyncWebKitMathItems() : []
        if shouldUseInteractiveAppKitText || participatesInCrossBlockSelection || mightContainInlineMath {
            let effectiveMathVersion = asyncMathItems.isEmpty ? 0 : mathSnapshotVersion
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
                mathSnapshotVersion: effectiveMathVersion,
                skipCacheWrite: isStreamingTail
            )
            if nsAttr.length > 0 {
                let weightTag: Int = switch baseWeight {
                case .bold: 3
                case .semibold: 2
                case .medium: 1
                default: 0
                }
                let sig: Int = {
                    var h = Hasher()
                    h.combine(nsAttr.length)
                    h.combine(spans.count)
                    for span in spans {
                        h.combine(span.text)
                        h.combine(span.bold)
                        h.combine(span.italic)
                        h.combine(span.strikethrough)
                        h.combine(span.inlineCode)
                        h.combine(span.linkUrl)
                        h.combine(span.mathMl)
                        h.combine(span.mathUnicode)
                    }
                    h.combine(baseSize)
                    h.combine(weightTag)
                    h.combine(codeSize)
                    h.combine(lineSpacing)
                    h.combine(palette.isDark)
                    h.combine(highlightQuery)
                    h.combine(subagentKeyTag)
                    h.combine(inkTag)
                    h.combine(effectiveMathVersion)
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
                let textView = OrbitMacInteractiveInlineTextView(
                    attributed: nsAttr,
                    signature: sig,
                    isDark: palette.isDark,
                    textAlignment: textAlignment,
                    minLineHeight: ceil(baseSize + 2),
                    selectionRole: selectionRole,
                    onOpenURL: { url in
                        openURL(url)
                    }
                )
                .alignmentGuide(.firstTextBaseline) { _ in firstBaseline }

                if asyncMathItems.isEmpty {
                    textView
                } else {
                    textView
                        .task(id: mathTaskKey(for: asyncMathItems)) {
                            await populateInlineMathCache(for: asyncMathItems)
                        }
                }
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
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private func extractAsyncWebKitMathItems() -> [AsyncInlineMathItem] {
        var out: [AsyncInlineMathItem] = []
        for span in spans {
            if let mml = span.mathMl, !mml.isEmpty {
                if !OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(span.text) {
                    out.append(AsyncInlineMathItem(latex: span.text, mathMl: mml))
                }
                continue
            }
            if !span.inlineCode && span.linkUrl == nil && Self.hasPotentialDollarMathPair(span.text) {
                let parts = Self.splitInlineDollarMath(span.text)
                for part in parts where part.isMath {
                    if !OrbitMathLatexRenderer.canRenderNativelyAsAttributedString(part.text) {
                        out.append(AsyncInlineMathItem(latex: part.text, mathMl: nil))
                    }
                }
            }
        }
        return out
    }

    private func mathTaskKey(for items: [AsyncInlineMathItem]) -> String {
        var hasher = Hasher()
        hasher.combine(palette.isDark)
        hasher.combine(Int((baseSize * 10).rounded()))
        hasher.combine(isStreamingTail)
        for item in items {
            hasher.combine(item.latex)
        }
        return String(hasher.finalize())
    }

    private func populateInlineMathCache(for items: [AsyncInlineMathItem]) async {
        if isStreamingTail {
            do {
                try await Task.sleep(nanoseconds: 280_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }
        var didUpdate = false
        for item in items {
            guard !Task.isCancelled else { return }
            if OrbitMathLatexRenderer.shared.peekCached(
                latex: item.latex,
                isDisplay: false,
                isDark: palette.isDark,
                fontSize: baseSize
            ) == nil {
                if await OrbitMathLatexRenderer.shared.render(
                    latex: item.latex,
                    mathMl: item.mathMl,
                    isDisplay: false,
                    isDark: palette.isDark,
                    fontSize: baseSize
                ) != nil {
                    didUpdate = true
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
        guard hasPotentialDollarMathPair(text), let regex = inlineDollarRegex else {
            return [(text, false)]
        }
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
