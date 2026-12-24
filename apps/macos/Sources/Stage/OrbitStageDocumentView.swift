import AppKit
import CoreText
import Foundation
import OrbitAppleDesign

// MARK: - 120Hz Virtualized AppKit Document View (`apple-native-client-rfc.md` §5.2)

/// High-craft, 120Hz virtualized flipped AppKit document view laying out `OrbitStageRenderEntry`
/// blocks directly via cached `CTFramesetter`s:
/// - **Zero `NSTextView` per row**: uninterrupted cross-block drag selection + `⌘C` Markdown/plaintext copy
/// - **O(log N + K_visible) draw**: binary-searches only blocks intersecting `dirtyRect`
/// - **Zero-drift O(K) upward history prepend**: captures topmost visible `(blockKey, intraOffset)` and
///   adjusts `NSClipView.bounds.origin.y` synchronously in the same layout pass
/// - **Native `NSTextFinder` + `NSTextFinderClient`**: full `⌘F` find bar with exact glyph rects
@MainActor
public final class OrbitStageDocumentView: NSView, @preconcurrency NSTextFinderClient {
    public struct LayoutSlot {
        public let entryIndex: Int
        public let blockKey: String
        public let frame: CGRect
        public let textRect: CGRect
        public let framesetter: CTFramesetter?
        public let frameCacheKey: NSString?
        public let copyButtonRect: CGRect?
        public let reviewButtonRect: CGRect?
        public let previewButtonRect: CGRect?
    }

    private final class CachedMeasurement {
        let framesetter: CTFramesetter
        let size: CGSize
        init(framesetter: CTFramesetter, size: CGSize) {
            self.framesetter = framesetter
            self.size = size
        }
    }

    private final class CachedCTFrame {
        let frame: CTFrame
        init(frame: CTFrame) {
            self.frame = frame
        }
    }

    public let selectionController = OrbitStageSelectionController()
    public let textFinder = NSTextFinder()

    public var onOpenDiffInspector: ((String?) -> Void)?
    public var onCopyCodeSnippet: ((String) -> Void)?
    public var onOpenMediaPreview: ((String, String, String) -> Void)?

    public private(set) var entries: [OrbitStageRenderEntry] = []
    public private(set) var slots: [LayoutSlot] = []
    public var isDark: Bool = true {
        didSet {
            if oldValue != isDark {
                clearCaches()
                needsDisplay = true
            }
        }
    }
    /// Encodes active typography/zoom/theme parameters (`readingFontSize|codeFontSize|uiScale|isDark`)
    /// so `⌘+`/`⌘-`/`⌘0` zoom and font adjustments always invalidate cached `CTFramesetter`s.
    public var styleSignature: String = "default" {
        didSet {
            if oldValue != styleSignature {
                clearCaches()
                needsDisplay = true
            }
        }
    }
    public var maxReadingWidth: CGFloat = 740
    /// Trailing horizontal reserve (e.g. `320pt` when the right-docked Overview panel is open)
    /// so the `740pt` reading column centers cleanly in the unobstructed reading lane.
    public var trailingReservedWidth: CGFloat = 0
    public var topContentInset: CGFloat = 24
    public var bottomContentInset: CGFloat = 156

    private let measurementCache: NSCache<NSString, CachedMeasurement> = {
        let cache = NSCache<NSString, CachedMeasurement>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    /// Lazily-populated `CTFrame` cache keyed by `(blockKey, contentHash, widthBucket, styleSignature, isDark)`
    /// so 120Hz scrolling, drag selection, and `NSTextFinder` hit-testing never recreate `CTFrame`s per pass.
    private let frameCache: NSCache<NSString, CachedCTFrame> = {
        let cache = NSCache<NSString, CachedCTFrame>()
        cache.countLimit = 256
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    public func clearCaches() {
        measurementCache.removeAllObjects()
        frameCache.removeAllObjects()
    }

    private var slotIndexByBlockKey: [String: Int] = [:]
    private var lastLaidOutWidth: CGFloat = 0
    private var lastLaidOutReservedWidth: CGFloat = 0
    private var isDraggingSelection = false

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        autoresizingMask = [.width]
        textFinder.client = self
        textFinder.isIncrementalSearchingEnabled = true
        Self.registerLiveInstanceForMemoryPurge(self)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        autoresizingMask = [.width]
        textFinder.client = self
        textFinder.isIncrementalSearchingEnabled = true
        Self.registerLiveInstanceForMemoryPurge(self)
    }

    private static let liveInstances = NSHashTable<OrbitStageDocumentView>.weakObjects()
    private static var didRegisterPurgeHook = false

    private static func registerLiveInstanceForMemoryPurge(_ view: OrbitStageDocumentView) {
        liveInstances.add(view)
        guard !didRegisterPurgeHook else { return }
        didRegisterPurgeHook = true
        OrbitDesignCacheManager.registerPurgeHook("OrbitStageDocumentView") {
            Task { @MainActor in
                for view in OrbitStageDocumentView.liveInstances.allObjects {
                    view.clearCaches()
                }
            }
        }
    }

    // MARK: - Data Updates & Synchronous O(K) Prepend Anchor Preservation

    /// Replaces or prepends blocks. Calls `textFinder.noteClientStringWillChange()` BEFORE mutating
    /// backing text per `NSTextFinderClient` contract. When `preserveTopAnchor` is true (history prepend),
    /// captures the topmost visible `(blockKey, intraBlockOffsetY)` BEFORE layout and adjusts
    /// `NSClipView.bounds.origin.y` synchronously in the same pass for 0.00pt visual drift!
    public func applyEntries(_ nextEntries: [OrbitStageRenderEntry], preserveTopAnchor: Bool = false) {
        let scrollView = enclosingScrollView
        let clipOriginY = scrollView?.contentView.bounds.origin.y ?? 0
        let anchor: (blockKey: String, intraOffsetY: CGFloat)? = preserveTopAnchor
            ? captureTopVisibleAnchor(at: clipOriginY)
            : nil

        // Per AppKit `NSTextFinderClient` contract, notify BEFORE mutating the backing string.
        textFinder.noteClientStringWillChange()

        entries = nextEntries
        selectionController.updateBlocks(
            nextEntries.compactMap { entry in
                guard entry.isSelectableText else { return nil }
                return (entry.blockKey, entry.plainText, entry.markdownText)
            }
        )

        let targetWidth = scrollView?.contentView.bounds.width ?? bounds.width
        rebuildLayout(forWidth: targetWidth > 0 ? targetWidth : 760)

        if let anchor,
           let scrollView,
           let matchedSlot = slot(forBlockKey: anchor.blockKey) {
            let maxOriginY = max(0, frame.height - scrollView.contentView.bounds.height)
            let targetY = min(maxOriginY, max(0, matchedSlot.frame.minY + anchor.intraOffsetY))
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        needsDisplay = true
    }

    public func captureTopVisibleAnchor(at visibleMinY: CGFloat) -> (blockKey: String, intraOffsetY: CGFloat)? {
        guard !slots.isEmpty else { return nil }
        let idx = firstSlotIndex(intersectingMinY: visibleMinY)
        guard idx < slots.count else { return nil }
        let slot = slots[idx]
        return (slot.blockKey, visibleMinY - slot.frame.minY)
    }

    public func topVisibleTurnKey(at visibleMinY: CGFloat) -> String? {
        guard !slots.isEmpty else { return nil }
        let idx = firstSlotIndex(intersectingMinY: visibleMinY + 32)
        guard idx < slots.count else { return entries.last?.turnKey }
        let entryIdx = slots[idx].entryIndex
        guard entryIdx < entries.count else { return nil }
        return entries[entryIdx].turnKey
    }

    public func scrollToBlockKey(_ blockKey: String) {
        guard let slot = slot(forBlockKey: blockKey), let scrollView = enclosingScrollView else { return }
        let maxOriginY = max(0, frame.height - scrollView.contentView.bounds.height)
        let targetY = min(maxOriginY, max(0, slot.frame.minY - 20))
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let reserved = max(0, trailingReservedWidth)
        if (abs(newSize.width - lastLaidOutWidth) > 1.0 || abs(reserved - lastLaidOutReservedWidth) > 0.5) && !entries.isEmpty {
            rebuildLayout(forWidth: newSize.width)
            needsDisplay = true
        }
    }

    /// Computes flat `LayoutSlot` geometry for all blocks using cached `CTFramesetter`s.
    public func rebuildLayout(forWidth viewportWidth: CGFloat) {
        let safeWidth = max(320, viewportWidth)
        let reserved = max(0, trailingReservedWidth)
        let effectiveWidth = max(320, safeWidth - reserved)
        lastLaidOutWidth = safeWidth
        lastLaidOutReservedWidth = reserved
        let columnWidth = min(maxReadingWidth, max(280, effectiveWidth - 48))
        let leadingX = floor((effectiveWidth - columnWidth) * 0.5)
        let widthBucket = Int((columnWidth / 4.0).rounded())

        var nextSlots: [LayoutSlot] = []
        nextSlots.reserveCapacity(entries.count)
        var y = topContentInset

        for (idx, entry) in entries.enumerated() {
            let padding = contentInsets(for: entry.kind)
            let availableTextWidth = max(120, columnWidth - padding.left - padding.right)
            var measuredHeight: CGFloat = 0
            var framesetter: CTFramesetter? = nil
            var frameCacheKey: NSString? = nil

            if entry.attributedText.length > 0 {
                let textWidthBucket = Int(availableTextWidth.rounded())
                let cacheKey = "\(entry.blockKey)|\(entry.contentHash)|\(widthBucket)|\(textWidthBucket)|\(styleSignature)|\(isDark ? 1 : 0)" as NSString
                frameCacheKey = cacheKey
                if let cached = measurementCache.object(forKey: cacheKey) {
                    framesetter = cached.framesetter
                    measuredHeight = cached.size.height
                } else {
                    let fs = CTFramesetterCreateWithAttributedString(entry.attributedText as CFAttributedString)
                    let constraints = CGSize(width: availableTextWidth, height: .greatestFiniteMagnitude)
                    let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
                        fs,
                        CFRange(location: 0, length: 0),
                        nil,
                        constraints,
                        nil
                    )
                    let size = CGSize(width: ceil(suggested.width), height: ceil(suggested.height))
                    let estCost = max(256, entry.attributedText.length * 16)
                    measurementCache.setObject(CachedMeasurement(framesetter: fs, size: size), forKey: cacheKey, cost: estCost)
                    framesetter = fs
                    measuredHeight = size.height
                }
            } else if case .horizontalRule = entry.kind {
                measuredHeight = 1
            }

            let headerBarHeight: CGFloat = {
                switch entry.kind {
                case .codeBlock, .diffCard, .mediaCard: return 28
                default: return 0
                }
            }()

            let totalHeight = max(16, headerBarHeight + padding.top + measuredHeight + padding.bottom)
            let frameRect = CGRect(x: leadingX, y: y, width: columnWidth, height: totalHeight)
            let textRect = CGRect(
                x: frameRect.minX + padding.left,
                y: frameRect.minY + headerBarHeight + padding.top,
                width: availableTextWidth,
                height: measuredHeight
            )

            var copyRect: CGRect? = nil
            var reviewRect: CGRect? = nil
            var previewRect: CGRect? = nil
            switch entry.kind {
            case .codeBlock:
                copyRect = CGRect(x: frameRect.maxX - 66, y: frameRect.minY + 4, width: 58, height: 20)
            case .diffCard:
                reviewRect = CGRect(x: frameRect.maxX - 96, y: frameRect.minY + 4, width: 88, height: 20)
            case .mediaCard:
                previewRect = CGRect(x: frameRect.maxX - 98, y: frameRect.minY + 4, width: 90, height: 20)
            default:
                break
            }

            nextSlots.append(
                LayoutSlot(
                    entryIndex: idx,
                    blockKey: entry.blockKey,
                    frame: frameRect,
                    textRect: textRect,
                    framesetter: framesetter,
                    frameCacheKey: frameCacheKey,
                    copyButtonRect: copyRect,
                    reviewButtonRect: reviewRect,
                    previewButtonRect: previewRect
                )
            )
            y = frameRect.maxY + verticalGap(after: entry.kind)
        }

        slots = nextSlots
        var indexMap: [String: Int] = Dictionary(minimumCapacity: nextSlots.count)
        for (slotIdx, slot) in nextSlots.enumerated() {
            indexMap[slot.blockKey] = slotIdx
        }
        slotIndexByBlockKey = indexMap
        let finalHeight = max(y + bottomContentInset, enclosingScrollView?.contentView.bounds.height ?? 0)
        if abs(frame.size.width - safeWidth) > 0.5 || abs(frame.size.height - finalHeight) > 0.5 {
            super.setFrameSize(NSSize(width: safeWidth, height: finalHeight))
        }
    }

    // MARK: - O(log N + K_visible) CoreText Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let canvasColor = isDark ? NSColor.orbitHex("#0E1015") : NSColor.orbitHex("#FCFCFE")
        ctx.setFillColor(canvasColor.cgColor)
        ctx.fill(dirtyRect)

        guard !slots.isEmpty else { return }
        let startIdx = firstSlotIndex(intersectingMinY: dirtyRect.minY)
        guard startIdx < slots.count else { return }

        for idx in startIdx..<slots.count {
            let slot = slots[idx]
            if slot.frame.minY > dirtyRect.maxY {
                break
            }
            let entry = entries[slot.entryIndex]
            drawCardChrome(for: entry, slot: slot, in: ctx)

            if slot.framesetter != nil, slot.textRect.height > 0, let ctFrame = resolveCTFrame(for: slot) {
                let selectionRange = selectionController.selectedLocalRange(forBlockKey: slot.blockKey)
                drawCoreTextBlock(
                    frame: ctFrame,
                    textRect: slot.textRect,
                    selectionRange: selectionRange,
                    in: ctx
                )
            }
        }
    }

    private func drawCardChrome(for entry: OrbitStageRenderEntry, slot: LayoutSlot, in ctx: CGContext) {
        let hairline = (isDark ? NSColor.white.withAlphaComponent(0.08) : NSColor.orbitHex("#14161D", alpha: 0.09)).cgColor

        switch entry.kind {
        case .userPrompt:
            let fill = (isDark ? NSColor.orbitHex("#17181E") : NSColor.orbitHex("#F3F4F8")).cgColor
            let path = CGPath(roundedRect: slot.frame, cornerWidth: 11, cornerHeight: 11, transform: nil)
            ctx.setFillColor(fill)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(hairline)
            ctx.setLineWidth(0.5)
            ctx.addPath(path)
            ctx.strokePath()

        case let .codeBlock(language, _):
            let fill = (isDark ? NSColor.orbitHex("#0B0C10") : NSColor.orbitHex("#F5F6F8")).cgColor
            let path = CGPath(roundedRect: slot.frame, cornerWidth: 10, cornerHeight: 10, transform: nil)
            ctx.setFillColor(fill)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(hairline)
            ctx.setLineWidth(0.5)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setFillColor(hairline)
            ctx.fill(CGRect(x: slot.frame.minX, y: slot.frame.minY + 28, width: slot.frame.width, height: 0.5))
            let langLabel = (language.isEmpty ? "code" : language) as NSString
            langLabel.draw(
                at: NSPoint(x: slot.frame.minX + 12, y: slot.frame.minY + 7),
                withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: isDark ? NSColor.orbitHex("#83889C") : NSColor.orbitHex("#6E7487"),
                ]
            )
            if let copyRect = slot.copyButtonRect {
                drawInlinePillButton(title: OrbitL10n.tr("Copy"), rect: copyRect, in: ctx)
            }

        case let .diffCard(files):
            let fill = (isDark ? NSColor.orbitHex("#121318") : NSColor.orbitHex("#F8F9FB")).cgColor
            let path = CGPath(roundedRect: slot.frame, cornerWidth: 10, cornerHeight: 10, transform: nil)
            ctx.setFillColor(fill)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(hairline)
            ctx.setLineWidth(0.5)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setFillColor(hairline)
            ctx.fill(CGRect(x: slot.frame.minX, y: slot.frame.minY + 28, width: slot.frame.width, height: 0.5))
            let totalAdd = files.reduce(0) { $0 + Int($1.additions) }
            let totalDel = files.reduce(0) { $0 + Int($1.deletions) }
            let title = "\(files.count) \(files.count == 1 ? "file" : "files") changed  +\(totalAdd) -\(totalDel)" as NSString
            title.draw(
                at: NSPoint(x: slot.frame.minX + 12, y: slot.frame.minY + 7),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: isDark ? NSColor.orbitHex("#B2B6C7") : NSColor.orbitHex("#4A5060"),
                ]
            )
            if let reviewRect = slot.reviewButtonRect {
                drawInlinePillButton(title: OrbitL10n.tr("Review ↗"), rect: reviewRect, in: ctx)
            }

        case let .mediaCard(pathOrUrl, _, mediaKind):
            let fill = (isDark ? NSColor.orbitHex("#121318") : NSColor.orbitHex("#F8F9FB")).cgColor
            let path = CGPath(roundedRect: slot.frame, cornerWidth: 10, cornerHeight: 10, transform: nil)
            ctx.setFillColor(fill)
            ctx.addPath(path)
            ctx.fillPath()
            ctx.setStrokeColor(hairline)
            ctx.setLineWidth(0.5)
            ctx.addPath(path)
            ctx.strokePath()

            ctx.setFillColor(hairline)
            ctx.fill(CGRect(x: slot.frame.minX, y: slot.frame.minY + 28, width: slot.frame.width, height: 0.5))
            let modality = OrbitMacMediaModality.classify(mediaKind: mediaKind, mimeType: "", pathOrUrl: pathOrUrl)
            let headerTitle = "[\(modality.badgeLabel)] \(OrbitL10n.tr("Attachment"))" as NSString
            headerTitle.draw(
                at: NSPoint(x: slot.frame.minX + 12, y: slot.frame.minY + 7),
                withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: isDark ? NSColor.orbitHex("#6FA8FF") : NSColor.orbitHex("#2563EB"),
                ]
            )
            if let previewRect = slot.previewButtonRect {
                drawInlinePillButton(title: OrbitL10n.tr("Preview ↗"), rect: previewRect, in: ctx)
            }

        case .blockQuote:
            let barColor = (isDark ? NSColor.white.withAlphaComponent(0.18) : NSColor.orbitHex("#14161D", alpha: 0.20)).cgColor
            ctx.setFillColor(barColor)
            ctx.fill(CGRect(x: slot.frame.minX + 2, y: slot.frame.minY + 2, width: 2.5, height: max(4, slot.frame.height - 4)))

        case let .executionSummary(_, hasFailure):
            let dotColor = hasFailure
                ? (isDark ? NSColor.orbitHex("#F87171") : NSColor.orbitHex("#C8283B"))
                : (isDark ? NSColor.orbitHex("#3ED598") : NSColor.orbitHex("#0F7B55"))
            ctx.setFillColor(dotColor.cgColor)
            ctx.fillEllipse(in: CGRect(x: slot.frame.minX + 6, y: slot.frame.midY - 3, width: 6, height: 6))

        case .horizontalRule:
            ctx.setFillColor(hairline)
            ctx.fill(CGRect(x: slot.frame.minX, y: slot.frame.midY, width: slot.frame.width, height: 0.5))

        case .assistantProse, .heading, .notice:
            break
        }
    }

    private func drawInlinePillButton(title: String, rect: CGRect, in ctx: CGContext) {
        let fill = (isDark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.05)).cgColor
        let path = CGPath(roundedRect: rect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.setFillColor(fill)
        ctx.addPath(path)
        ctx.fillPath()
        let str = title as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: isDark ? NSColor.orbitHex("#B2B6C7") : NSColor.orbitHex("#4A5060"),
        ]
        let size = str.size(withAttributes: attrs)
        str.draw(
            at: NSPoint(x: rect.midX - size.width * 0.5, y: rect.midY - size.height * 0.5),
            withAttributes: attrs
        )
    }

    private func resolveCTFrame(for slot: LayoutSlot) -> CTFrame? {
        guard let framesetter = slot.framesetter, slot.textRect.height > 0 else { return nil }
        if let key = slot.frameCacheKey, let cached = frameCache.object(forKey: key) {
            return cached.frame
        }
        let localPath = CGPath(rect: CGRect(origin: .zero, size: slot.textRect.size), transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), localPath, nil)
        if let key = slot.frameCacheKey {
            let textLen = slot.entryIndex < entries.count ? entries[slot.entryIndex].attributedText.length : 0
            frameCache.setObject(CachedCTFrame(frame: frame), forKey: key, cost: max(256, textLen * 16))
        }
        return frame
    }

    private func drawCoreTextBlock(
        frame: CTFrame,
        textRect: CGRect,
        selectionRange: NSRange?,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.translateBy(x: textRect.minX, y: textRect.maxY)
        ctx.scaleBy(x: 1, y: -1)

        if let selectionRange, selectionRange.length > 0 {
            ctx.setFillColor(NSColor.selectedTextBackgroundColor.cgColor)
            for rect in localCoreTextRects(in: frame, for: selectionRange) {
                ctx.fill(rect)
            }
        }

        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    /// Computes exact CoreText glyph rects in unflipped block-local coordinates for any local UTF-16 range.
    private func localCoreTextRects(in frame: CTFrame, for range: NSRange) -> [CGRect] {
        let lines = CTFrameGetLines(frame) as? [CTLine] ?? []
        guard !lines.isEmpty, range.length > 0 else { return [] }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: lines.count), &origins)

        let selStart = range.location
        let selEnd = NSMaxRange(range)
        var rects: [CGRect] = []

        for (i, line) in lines.enumerated() {
            let lineRange = CTLineGetStringRange(line)
            let lineStart = lineRange.location
            let lineEnd = lineRange.location + lineRange.length
            let overlapStart = max(selStart, lineStart)
            let overlapEnd = min(selEnd, lineEnd)
            guard overlapEnd > overlapStart else { continue }

            let x1 = CTLineGetOffsetForStringIndex(line, overlapStart, nil)
            let x2 = CTLineGetOffsetForStringIndex(line, overlapEnd, nil)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            rects.append(
                CGRect(
                    x: origins[i].x + min(x1, x2),
                    y: origins[i].y - descent,
                    width: max(2, abs(x2 - x1)),
                    height: ascent + descent
                )
            )
        }
        return rects
    }

    /// Transforms block-local unflipped CoreText rects into flipped `OrbitStageDocumentView` coordinates.
    public func viewRects(forLocalRange range: NSRange, in slot: LayoutSlot) -> [CGRect] {
        guard range.length > 0, let frame = resolveCTFrame(for: slot) else {
            return []
        }
        return localCoreTextRects(in: frame, for: range).map { localRect in
            CGRect(
                x: slot.textRect.minX + localRect.minX,
                y: slot.textRect.maxY - localRect.maxY,
                width: localRect.width,
                height: localRect.height
            )
        }
    }

    // MARK: - Continuous Cross-Block Mouse Selection & Card Actions

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)

        if let slot = slot(atY: point.y) {
            if let copyRect = slot.copyButtonRect, copyRect.contains(point),
               case let .codeBlock(_, rawCode) = entries[slot.entryIndex].kind {
                onCopyCodeSnippet?(rawCode)
                return
            }
            if let reviewRect = slot.reviewButtonRect, reviewRect.contains(point),
               case let .diffCard(files) = entries[slot.entryIndex].kind {
                onOpenDiffInspector?(files.first?.path)
                return
            }
            if let previewRect = slot.previewButtonRect, previewRect.contains(point),
               case let .mediaCard(pathOrUrl, alt, mediaKind) = entries[slot.entryIndex].kind {
                onOpenMediaPreview?(pathOrUrl, alt, mediaKind)
                return
            }
            if event.clickCount == 2,
               case let .mediaCard(pathOrUrl, alt, mediaKind) = entries[slot.entryIndex].kind {
                onOpenMediaPreview?(pathOrUrl, alt, mediaKind)
                return
            }
        }

        if let hit = selectionPoint(at: point, requireInsideBlock: true) {
            isDraggingSelection = true
            if event.clickCount == 2, let slot = slots.first(where: { $0.blockKey == hit.blockKey }) {
                let entry = entries[slot.entryIndex]
                selectionController.selection = OrbitStageSelectionRange(
                    anchor: OrbitStageSelectionPoint(blockKey: entry.blockKey, utf16Offset: 0),
                    focus: OrbitStageSelectionPoint(blockKey: entry.blockKey, utf16Offset: (entry.plainText as NSString).length)
                )
            } else {
                selectionController.beginSelection(at: hit)
            }
            needsDisplay = true
        } else {
            selectionController.clearSelection()
            needsDisplay = true
        }
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isDraggingSelection else { return }
        autoscroll(with: event)
        let point = convert(event.locationInWindow, from: nil)
        if let hit = selectionPoint(at: point, requireInsideBlock: false) {
            selectionController.extendSelection(to: hit)
            needsDisplay = true
        }
    }

    public override func mouseUp(with event: NSEvent) {
        isDraggingSelection = false
    }

    @objc public func copy(_ sender: Any?) {
        guard let plain = selectionController.selectedPlainText(), !plain.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(plain, forType: .string)
    }

    public override func selectAll(_ sender: Any?) {
        selectionController.selectAll()
        needsDisplay = true
    }

    public override func performTextFinderAction(_ sender: Any?) {
        guard let menuItem = sender as? NSMenuItem,
              let action = NSTextFinder.Action(rawValue: menuItem.tag) else {
            textFinder.performAction(.showFindInterface)
            return
        }
        textFinder.performAction(action)
    }

    // MARK: - `NSTextFinderClient` Conformance (Native `⌘F` Find Bar with Exact Glyph Rects)

    public var isSelectable: Bool { true }
    public var allowsMultipleSelection: Bool { false }

    public func stringLength() -> Int {
        selectionController.totalGlobalUtf16Length
    }

    public func string(
        at characterIndex: Int,
        effectiveRange outRange: NSRangePointer,
        endsWithSearchBoundary outFlag: UnsafeMutablePointer<ObjCBool>
    ) -> String {
        guard let chunk = selectionController.finderChunk(at: characterIndex) else {
            outRange.pointee = NSRange(location: 0, length: 0)
            outFlag.pointee = true
            return ""
        }
        outRange.pointee = chunk.effectiveRange
        outFlag.pointee = ObjCBool(chunk.endsWithBoundary)
        return chunk.string
    }

    public var firstSelectedRange: NSRange {
        selectionController.globalSelectionRange() ?? NSRange(location: 0, length: 0)
    }

    public var selectedRanges: [NSValue] {
        get {
            if let range = selectionController.globalSelectionRange() {
                return [NSValue(range: range)]
            }
            return []
        }
        set {
            if let first = newValue.first?.rangeValue, first.length > 0 {
                selectionController.selectGlobalRange(first)
                needsDisplay = true
            } else {
                selectionController.clearSelection()
                needsDisplay = true
            }
        }
    }

    public func scrollRangeToVisible(_ range: NSRange) {
        guard let pos = selectionController.blockPosition(forGlobalUtf16Index: range.location) else { return }
        let targetKey = selectionController.blocks[pos.blockIndex].blockKey
        guard let slot = slot(forBlockKey: targetKey) else { return }
        let localLen = min(range.length, max(1, selectionController.blocks[pos.blockIndex].utf16Length - pos.localOffset))
        let rects = viewRects(forLocalRange: NSRange(location: pos.localOffset, length: localLen), in: slot)
        let targetRect = rects.first ?? slot.frame
        scrollToVisible(targetRect.insetBy(dx: -24, dy: -64))
    }

    public func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        outRange.pointee = NSRange(location: 0, length: stringLength())
        return self
    }

    public func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard range.length > 0,
              let startPos = selectionController.blockPosition(forGlobalUtf16Index: range.location) else {
            return nil
        }
        let endGlobal = min(selectionController.totalGlobalUtf16Length, NSMaxRange(range))
        let endPos = selectionController.blockPosition(forGlobalUtf16Index: max(range.location, endGlobal - 1)) ?? startPos

        var out: [NSValue] = []
        for idx in startPos.blockIndex...endPos.blockIndex {
            let block = selectionController.blocks[idx]
            guard let slot = slot(forBlockKey: block.blockKey) else { continue }
            let localStart = (idx == startPos.blockIndex) ? startPos.localOffset : 0
            let localEnd = (idx == endPos.blockIndex) ? min(block.utf16Length, endPos.localOffset + 1) : block.utf16Length
            guard localEnd > localStart else { continue }
            let glyphRects = viewRects(
                forLocalRange: NSRange(location: localStart, length: localEnd - localStart),
                in: slot
            )
            for rect in glyphRects {
                out.append(NSValue(rect: rect))
            }
        }
        return out.isEmpty ? nil : out
    }

    // MARK: - Binary Search Hit-Testing (Typographic Bounds) & Helpers

    private func slot(forBlockKey blockKey: String) -> LayoutSlot? {
        guard let idx = slotIndexByBlockKey[blockKey], idx < slots.count else { return nil }
        return slots[idx]
    }

    public func firstSlotIndex(intersectingMinY minY: CGFloat) -> Int {
        var lo = 0
        var hi = slots.count
        while lo < hi {
            let mid = (lo + hi) >> 1
            if slots[mid].frame.maxY < minY {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func slot(atY y: CGFloat) -> LayoutSlot? {
        guard !slots.isEmpty else { return nil }
        let idx = firstSlotIndex(intersectingMinY: y)
        if idx < slots.count && slots[idx].frame.minY <= y && slots[idx].frame.maxY >= y {
            return slots[idx]
        }
        return nil
    }

    public func selectionPoint(at point: CGPoint, requireInsideBlock: Bool = false) -> OrbitStageSelectionPoint? {
        guard !slots.isEmpty else { return nil }
        let candidateIdx = min(firstSlotIndex(intersectingMinY: point.y), slots.count - 1)
        let slot = slots[candidateIdx]
        if requireInsideBlock {
            guard slot.textRect.insetBy(dx: -8, dy: -6).contains(point) else {
                return nil
            }
        }
        let entry = entries[slot.entryIndex]
        guard entry.isSelectableText, let ctFrame = resolveCTFrame(for: slot) else { return nil }
        let lines = CTFrameGetLines(ctFrame) as? [CTLine] ?? []
        guard !lines.isEmpty else {
            return OrbitStageSelectionPoint(blockKey: entry.blockKey, utf16Offset: 0)
        }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(ctFrame, CFRange(location: 0, length: lines.count), &origins)

        // Convert flipped document point into CoreText block coordinates (origin at bottom-left of textRect).
        let localX = max(0, min(slot.textRect.width, point.x - slot.textRect.minX))
        let localY = slot.textRect.maxY - point.y

        // Hit-test against actual typographic bounds `[origin.y - descent, origin.y + ascent]`
        // (falling back to nearest band only inside inter-line leading gaps).
        var bestLineIdx = 0
        var bestGapDist = CGFloat.greatestFiniteMagnitude
        for (i, line) in lines.enumerated() {
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            let bottomY = origins[i].y - descent
            let topY = origins[i].y + ascent
            if localY >= bottomY && localY <= topY {
                bestLineIdx = i
                break
            }
            let gapDist = localY < bottomY ? (bottomY - localY) : (localY - topY)
            if gapDist < bestGapDist {
                bestGapDist = gapDist
                bestLineIdx = i
            }
        }

        let line = lines[bestLineIdx]
        let rawIndex = CTLineGetStringIndexForPosition(line, CGPoint(x: localX - origins[bestLineIdx].x, y: 0))
        let nsText = entry.plainText as NSString
        var safeOffset = rawIndex == kCFNotFound ? 0 : min(max(0, rawIndex), nsText.length)
        if safeOffset < nsText.length {
            let seq = nsText.rangeOfComposedCharacterSequence(at: safeOffset)
            if safeOffset > seq.location {
                safeOffset = NSMaxRange(seq)
            }
        }
        return OrbitStageSelectionPoint(blockKey: entry.blockKey, utf16Offset: safeOffset)
    }

    private func contentInsets(for kind: OrbitStageRenderEntry.Kind) -> NSEdgeInsets {
        switch kind {
        case .userPrompt:
            return NSEdgeInsets(top: 12, left: 16, bottom: 12, right: 16)
        case .codeBlock, .diffCard, .mediaCard:
            return NSEdgeInsets(top: 10, left: 14, bottom: 12, right: 14)
        case .blockQuote:
            return NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 8)
        case .executionSummary:
            return NSEdgeInsets(top: 4, left: 18, bottom: 4, right: 8)
        default:
            return NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        }
    }

    private func verticalGap(after kind: OrbitStageRenderEntry.Kind) -> CGFloat {
        switch kind {
        case .userPrompt: return 14
        case .heading: return 8
        case .codeBlock, .diffCard, .mediaCard: return 14
        case .executionSummary: return 10
        case .horizontalRule: return 14
        default: return 10
        }
    }
}
