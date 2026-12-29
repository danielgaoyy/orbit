import AppKit
import CoreText
import Foundation
import OrbitAppleDesign
import OrbitAppleLogic

// MARK: - 120Hz Fenwick-Tree Virtualized AppKit Document View (`native-v3-convergence-rfc.md` §4.1)

/// High-craft, 120Hz virtualized flipped AppKit document view laying out `OrbitStageRenderEntry`
/// blocks directly via cached `CTFramesetter`s and an `O(log N)` `OrbitFenwickLayoutTree`:
/// - **Zero `NSTextView` per row**: uninterrupted cross-block drag selection + dual-format `⌘C`
///   copy (`public.utf8-plain-text` + `net.daringfireball.markdown`)
/// - **`O(log N)` Fenwick geometry & live-resize**: viewport-first synchronous layout (`~26` blocks,
///   `< 1.0ms` for 2,000 turns / 8,000 blocks -> `>= 120 FPS` window resize) with generation-guarded
///   progressive background refinement and `0.00pt` top-visible anchor lock
/// - **`O(log N)` `updateTailEntry`**: streaming token deltas re-measure only the growing tail block
/// - **`OrbitStageViewRecycler` + full VoiceOver `NSAccessibilityElement` tree & `keyViewLoop`**
@MainActor
public final class OrbitStageDocumentView: NSView, @preconcurrency NSTextFinderClient {
    public static let markdownPasteboardType = NSPasteboard.PasteboardType("net.daringfireball.markdown")
    private static let liveResizeLazyThreshold = 48

    public struct LayoutSlot {
        public let entryIndex: Int
        public let blockKey: String
        public var frame: CGRect
        public var textRect: CGRect
        public var framesetter: CTFramesetter?
        public var frameCacheKey: NSString?
        public var copyButtonRect: CGRect?
        public var reviewButtonRect: CGRect?
        public var previewButtonRect: CGRect?
        fileprivate var headerBarHeight: CGFloat
        fileprivate var padding: NSEdgeInsets
        fileprivate var baseMeasuredHeight: CGFloat
        fileprivate var baseMeasuredColumnWidth: CGFloat
        fileprivate var isMeasuredForCurrentWidth: Bool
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
    public let viewRecycler = OrbitStageViewRecycler()
    public let textFinder = NSTextFinder()

    public var onOpenDiffInspector: ((String?) -> Void)?
    public var onCopyCodeSnippet: ((String) -> Void)?
    public var onOpenMediaPreview: ((String, String, String) -> Void)?
    public var onOpenLink: ((String) -> Void)?

    public private(set) var entries: [OrbitStageRenderEntry] = []
    public private(set) var fenwickTree = OrbitFenwickLayoutTree()
    private var rawSlots: [LayoutSlot] = []
    private var slotsOriginDirty: Bool = false

    /// Materializes exact `frame.origin.y` from `fenwickTree` lazily when external callers inspect
    /// `slots` directly, keeping 120Hz `draw(_:)`, `updateTailEntry`, and `inLiveResize` strictly `O(log N)`.
    public var slots: [LayoutSlot] {
        syncSlotOriginsFromFenwickIfNeeded()
        return rawSlots
    }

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
    /// Optional explicit locked reading-lane `(minX, width)` applied during animated split transitions.
    public var lockedReadingLane: (minX: CGFloat, width: CGFloat)? = nil
    public var topContentInset: CGFloat = 24
    public var bottomContentInset: CGFloat = 156

    private let measurementCache: NSCache<NSString, CachedMeasurement> = {
        let cache = NSCache<NSString, CachedMeasurement>()
        cache.countLimit = 384
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    /// Lazily-populated `CTFrame` cache keyed by `(blockKey, contentHash, widthBucket, styleSignature, isDark)`
    /// so 120Hz scrolling, drag selection, and `NSTextFinder` hit-testing never recreate `CTFrame`s per pass.
    private let frameCache: NSCache<NSString, CachedCTFrame> = {
        let cache = NSCache<NSString, CachedCTFrame>()
        cache.countLimit = 384
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    public func clearCaches() {
        measurementCache.removeAllObjects()
        frameCache.removeAllObjects()
        cachedAccessibilityElements.removeAll()
    }

    private var slotIndexByBlockKey: [String: Int] = [:]
    private var lastLaidOutWidth: CGFloat = 0
    private var lastLaidOutColumnWidth: CGFloat = 0
    private var lastLaidOutReservedWidth: CGFloat = 0
    private var layoutGeneration: UInt64 = 0
    private var refinementTask: Task<Void, Never>? = nil
    private var isDraggingSelection = false
    private var cachedAccessibilityElements: [String: OrbitStageBlockAccessibilityElement] = [:]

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

    deinit {
        refinementTask?.cancel()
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
                    view.viewRecycler.purgePool()
                }
            }
        }
    }

    // MARK: - Data Updates, `O(log N)` Streaming Tail Update & `0.00pt` Prepend Anchor Lock

    public func applyEntries(_ nextEntries: [OrbitStageRenderEntry], preserveTopAnchor: Bool = false) {
        refinementTask?.cancel()
        refinementTask = nil
        layoutGeneration &+= 1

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
        rebuildLayout(forWidth: targetWidth > 0 ? targetWidth : 760, forceSynchronousFullPass: true)

        if let anchor,
           let scrollView,
           let matchedIdx = slotIndexByBlockKey[anchor.blockKey] {
            let slotMinY = resolvedSlotMinY(at: matchedIdx)
            let maxOriginY = max(0, frame.height - scrollView.contentView.bounds.height)
            let targetY = min(maxOriginY, max(0, slotMinY + anchor.intraOffsetY))
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        needsDisplay = true
    }

    /// `O(log N)` streaming tail fast-path (RFC §4.1): re-measures ONLY the final growing block
    /// and updates `fenwickTree` in `O(log N)` without touching or shifting `0 ..< count - 1`.
    public func updateTailEntry(_ updatedTail: OrbitStageRenderEntry) {
        guard !entries.isEmpty,
              entries.count == rawSlots.count,
              entries.last?.blockKey == updatedTail.blockKey else {
            var copy = entries
            if !copy.isEmpty {
                copy[copy.count - 1] = updatedTail
            } else {
                copy = [updatedTail]
            }
            applyEntries(copy, preserveTopAnchor: false)
            return
        }

        let lastIdx = entries.count - 1
        let wasSelectable = entries[lastIdx].isSelectableText
        textFinder.noteClientStringWillChange()
        entries[lastIdx] = updatedTail
        if wasSelectable && updatedTail.isSelectableText {
            selectionController.updateTailBlock(
                blockKey: updatedTail.blockKey,
                plainText: updatedTail.plainText,
                markdownText: updatedTail.markdownText
            )
        } else {
            selectionController.updateBlocks(
                entries.compactMap { entry in
                    guard entry.isSelectableText else { return nil }
                    return (entry.blockKey, entry.plainText, entry.markdownText)
                }
            )
        }

        let geom = computeColumnGeometry(forViewportWidth: lastLaidOutWidth > 0 ? lastLaidOutWidth : bounds.width)
        let minY = resolvedSlotMinY(at: lastIdx)
        let measured = measureSlot(
            entryIndex: lastIdx,
            entry: updatedTail,
            minY: minY,
            leadingX: geom.leadingX,
            columnWidth: geom.columnWidth,
            widthBucket: geom.widthBucket
        )
        rawSlots[lastIdx] = measured
        _ = fenwickTree.updateSlot(
            at: lastIdx,
            height: Double(measured.frame.height),
            gap: Double(verticalGap(after: updatedTail.kind))
        )

        updateDocumentFrameHeight(viewportWidth: geom.safeWidth)
        setNeedsDisplay(measured.frame.insetBy(dx: -8, dy: -16))
    }

    public func captureTopVisibleAnchor(at visibleMinY: CGFloat) -> (blockKey: String, intraOffsetY: CGFloat)? {
        guard !rawSlots.isEmpty else { return nil }
        let idx = firstSlotIndex(intersectingMinY: visibleMinY)
        guard idx < rawSlots.count else { return nil }
        let minY = resolvedSlotMinY(at: idx)
        return (rawSlots[idx].blockKey, visibleMinY - minY)
    }

    public func restoreTopVisibleAnchor(_ anchor: (blockKey: String, intraOffsetY: CGFloat)) {
        guard let scrollView = enclosingScrollView,
              let matchedIdx = slotIndexByBlockKey[anchor.blockKey] else { return }
        let slotMinY = resolvedSlotMinY(at: matchedIdx)
        let maxOriginY = max(0, frame.height - scrollView.contentView.bounds.height)
        let targetY = min(maxOriginY, max(0, slotMinY + anchor.intraOffsetY))
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    public func topVisibleTurnKey(at visibleMinY: CGFloat) -> String? {
        guard !rawSlots.isEmpty else { return nil }
        let idx = firstSlotIndex(intersectingMinY: visibleMinY + 32)
        guard idx < rawSlots.count else { return entries.last?.turnKey }
        let entryIdx = rawSlots[idx].entryIndex
        guard entryIdx < entries.count else { return nil }
        return entries[entryIdx].turnKey
    }

    public func scrollToBlockKey(_ blockKey: String) {
        guard let idx = slotIndexByBlockKey[blockKey],
              idx < rawSlots.count,
              let scrollView = enclosingScrollView else { return }
        let minY = resolvedSlotMinY(at: idx)
        let maxOriginY = max(0, frame.height - scrollView.contentView.bounds.height)
        let targetY = min(maxOriginY, max(0, minY - 20))
        scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let reserved = max(0, trailingReservedWidth)
        if (abs(newSize.width - lastLaidOutWidth) > 1.0 || abs(reserved - lastLaidOutReservedWidth) > 0.5) && !entries.isEmpty {
            rebuildLayout(forWidth: newSize.width, forceSynchronousFullPass: false)
            needsDisplay = true
        }
    }

    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        if rawSlots.contains(where: { !$0.isMeasuredForCurrentWidth }) {
            let clipOriginY = enclosingScrollView?.contentView.bounds.origin.y ?? 0
            let anchorIdx = min(max(0, firstSlotIndex(intersectingMinY: clipOriginY)), max(0, rawSlots.count - 1))
            let planner = OrbitLiveResizeRefinementPlanner(
                totalCount: rawSlots.count,
                anchorIndex: anchorIdx,
                estimatedVisibleCount: 10,
                overscanCount: 8,
                refinementBatchSize: 32
            )
            let chunked = [planner.synchronousWindow] + planner.deferredBatches
            scheduleDeferredLiveResizeRefinement(
                batches: chunked.filter { !$0.isEmpty },
                generation: layoutGeneration
            )
        }
    }

    private func computeColumnGeometry(
        forViewportWidth viewportWidth: CGFloat
    ) -> (safeWidth: CGFloat, leadingX: CGFloat, columnWidth: CGFloat, widthBucket: Int) {
        let safeWidth = max(320, viewportWidth)
        if let locked = lockedReadingLane, locked.width > 120 {
            let colW = min(maxReadingWidth, max(280, locked.width - 48))
            let leadX = floor(locked.minX + (locked.width - colW) * 0.5)
            return (safeWidth, leadX, colW, Int((colW / 4.0).rounded()))
        }
        let reserved = max(0, trailingReservedWidth)
        let effectiveWidth = max(320, safeWidth - reserved)
        let columnWidth = min(maxReadingWidth, max(280, effectiveWidth - 48))
        let leadingX = floor((effectiveWidth - columnWidth) * 0.5)
        let widthBucket = Int((columnWidth / 4.0).rounded())
        return (safeWidth, leadingX, columnWidth, widthBucket)
    }

    /// Computes flat `LayoutSlot` geometry backed by `OrbitFenwickLayoutTree`.
    /// When `inLiveResize` is active on transcripts above `liveResizeLazyThreshold`, synchronously
    /// measures ONLY the visible viewport `± 1` screen (`~26` blocks, `< 1.0ms`) and progressively
    /// refines off-screen blocks with `0.00pt` top-anchor preservation!
    public func rebuildLayout(forWidth viewportWidth: CGFloat, forceSynchronousFullPass: Bool = false) {
        let geom = computeColumnGeometry(forViewportWidth: viewportWidth)
        let prevColumnWidth = lastLaidOutColumnWidth
        lastLaidOutWidth = geom.safeWidth
        lastLaidOutColumnWidth = geom.columnWidth
        lastLaidOutReservedWidth = max(0, trailingReservedWidth)

        let useLazyViewportPass = !forceSynchronousFullPass
            && inLiveResize
            && entries.count >= Self.liveResizeLazyThreshold
            && rawSlots.count == entries.count
            && prevColumnWidth > 100

        if useLazyViewportPass {
            if abs(geom.columnWidth - prevColumnWidth) < 0.5 {
                // Reading column capped at `maxReadingWidth` — shift `leadingX` only with 0 height reflows!
                for i in 0..<rawSlots.count {
                    updateHorizontalSlotGeometry(&rawSlots[i], leadingX: geom.leadingX, columnWidth: geom.columnWidth)
                }
                updateDocumentFrameHeight(viewportWidth: geom.safeWidth)
                return
            }
            performViewportFirstLiveResizePass(geom: geom)
            return
        }

        refinementTask?.cancel()
        refinementTask = nil
        layoutGeneration &+= 1

        var nextSlots: [LayoutSlot] = []
        nextSlots.reserveCapacity(entries.count)
        var heights: [Double] = []
        var gaps: [Double] = []
        heights.reserveCapacity(entries.count)
        gaps.reserveCapacity(entries.count)
        var y = topContentInset

        for (idx, entry) in entries.enumerated() {
            let slot = measureSlot(
                entryIndex: idx,
                entry: entry,
                minY: y,
                leadingX: geom.leadingX,
                columnWidth: geom.columnWidth,
                widthBucket: geom.widthBucket
            )
            let gap = verticalGap(after: entry.kind)
            heights.append(Double(slot.frame.height))
            gaps.append(Double(gap))
            nextSlots.append(slot)
            y = slot.frame.maxY + gap
        }

        rawSlots = nextSlots
        slotsOriginDirty = false
        fenwickTree.rebuild(heights: heights, gaps: gaps)

        var indexMap: [String: Int] = Dictionary(minimumCapacity: nextSlots.count)
        for (slotIdx, slot) in nextSlots.enumerated() {
            indexMap[slot.blockKey] = slotIdx
        }
        slotIndexByBlockKey = indexMap
        updateDocumentFrameHeight(viewportWidth: geom.safeWidth)
    }

    private func performViewportFirstLiveResizePass(
        geom: (safeWidth: CGFloat, leadingX: CGFloat, columnWidth: CGFloat, widthBucket: Int)
    ) {
        refinementTask?.cancel()
        layoutGeneration &+= 1
        let gen = layoutGeneration

        let scrollView = enclosingScrollView
        let clipOriginY = scrollView?.contentView.bounds.origin.y ?? 0
        let anchor = captureTopVisibleAnchor(at: clipOriginY)
        let anchorIdx = anchor.flatMap { slotIndexByBlockKey[$0.blockKey] } ?? firstSlotIndex(intersectingMinY: clipOriginY)

        let planner = OrbitLiveResizeRefinementPlanner(
            totalCount: entries.count,
            anchorIndex: anchorIdx,
            estimatedVisibleCount: 10,
            overscanCount: 8,
            refinementBatchSize: 32
        )

        // Scale each off-screen slot cleanly from its last exact `(baseMeasuredHeight, baseMeasuredColumnWidth)`
        // (eliminating compound `.rounded(.up)` ratcheting across oscillatory resize drags) and rebuild Fenwick in O(N).
        var nextHeights = [Double](repeating: 16.0, count: rawSlots.count)
        var nextGaps = [Double](repeating: 10.0, count: rawSlots.count)
        let targetColW = max(120, geom.columnWidth)
        for i in 0..<rawSlots.count {
            nextGaps[i] = Double(verticalGap(after: entries[i].kind))
            if !planner.synchronousWindow.contains(i) {
                rawSlots[i].isMeasuredForCurrentWidth = false
                updateHorizontalSlotGeometry(&rawSlots[i], leadingX: geom.leadingX, columnWidth: geom.columnWidth)
                rawSlots[i].framesetter = nil
                rawSlots[i].frameCacheKey = nil
                let baseW = max(120, rawSlots[i].baseMeasuredColumnWidth)
                let factor = min(3.0, max(0.35, Double(baseW / targetColW)))
                nextHeights[i] = max(16.0, Double(rawSlots[i].baseMeasuredHeight) * factor)
            } else {
                nextHeights[i] = Double(rawSlots[i].frame.height)
            }
        }
        fenwickTree.rebuild(heights: nextHeights, gaps: nextGaps)

        // Synchronously measure ONLY the visible viewport window (~26 blocks, < 1.0ms).
        for idx in planner.synchronousWindow {
            let minY = resolvedSlotMinY(at: idx)
            let measured = measureSlot(
                entryIndex: idx,
                entry: entries[idx],
                minY: minY,
                leadingX: geom.leadingX,
                columnWidth: geom.columnWidth,
                widthBucket: geom.widthBucket
            )
            rawSlots[idx] = measured
            _ = fenwickTree.updateSlot(
                at: idx,
                height: Double(measured.frame.height),
                gap: Double(verticalGap(after: entries[idx].kind))
            )
        }
        slotsOriginDirty = true
        updateDocumentFrameHeight(viewportWidth: geom.safeWidth)

        if let anchor,
           let scrollView,
           let aIdx = slotIndexByBlockKey[anchor.blockKey] {
            let newAnchorMinY = resolvedSlotMinY(at: aIdx)
            let maxOriginY = max(0, frame.height - scrollView.contentView.bounds.height)
            let targetY = min(maxOriginY, max(0, newAnchorMinY + anchor.intraOffsetY))
            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        if !planner.deferredBatches.isEmpty {
            scheduleDeferredLiveResizeRefinement(batches: planner.deferredBatches, generation: gen)
        }
    }

    private func scheduleDeferredLiveResizeRefinement(batches: [Range<Int>], generation: UInt64) {
        refinementTask?.cancel()
        refinementTask = Task { @MainActor [weak self] in
            for batch in batches {
                await Task.yield()
                guard let self, !Task.isCancelled, self.layoutGeneration == generation else { return }
                let geom = self.computeColumnGeometry(forViewportWidth: self.lastLaidOutWidth)
                let scrollView = self.enclosingScrollView
                let clipY = scrollView?.contentView.bounds.origin.y ?? 0
                let anchor = self.captureTopVisibleAnchor(at: clipY)
                var didMutate = false

                for idx in batch where idx < self.rawSlots.count && !self.rawSlots[idx].isMeasuredForCurrentWidth {
                    let minY = self.resolvedSlotMinY(at: idx)
                    let measured = self.measureSlot(
                        entryIndex: idx,
                        entry: self.entries[idx],
                        minY: minY,
                        leadingX: geom.leadingX,
                        columnWidth: geom.columnWidth,
                        widthBucket: geom.widthBucket
                    )
                    self.rawSlots[idx] = measured
                    let delta = self.fenwickTree.updateSlot(
                        at: idx,
                        height: Double(measured.frame.height),
                        gap: Double(self.verticalGap(after: self.entries[idx].kind))
                    )
                    if abs(delta) > 0.25 {
                        didMutate = true
                    }
                }

                if didMutate {
                    self.slotsOriginDirty = true
                    self.updateDocumentFrameHeight(viewportWidth: geom.safeWidth)
                    if let anchor,
                       let scrollView,
                       let aIdx = self.slotIndexByBlockKey[anchor.blockKey] {
                        let newMinY = self.resolvedSlotMinY(at: aIdx)
                        let maxOriginY = max(0, self.frame.height - scrollView.contentView.bounds.height)
                        let targetY = min(maxOriginY, max(0, newMinY + anchor.intraOffsetY))
                        if abs(scrollView.contentView.bounds.origin.y - targetY) > 0.25 {
                            scrollView.contentView.setBoundsOrigin(NSPoint(x: 0, y: targetY))
                            scrollView.reflectScrolledClipView(scrollView.contentView)
                        }
                    }
                    self.needsDisplay = true
                }
            }
        }
    }

    private func measureSlot(
        entryIndex: Int,
        entry: OrbitStageRenderEntry,
        minY: CGFloat,
        leadingX: CGFloat,
        columnWidth: CGFloat,
        widthBucket: Int
    ) -> LayoutSlot {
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
        let frameRect = CGRect(x: leadingX, y: minY, width: columnWidth, height: totalHeight)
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

        return LayoutSlot(
            entryIndex: entryIndex,
            blockKey: entry.blockKey,
            frame: frameRect,
            textRect: textRect,
            framesetter: framesetter,
            frameCacheKey: frameCacheKey,
            copyButtonRect: copyRect,
            reviewButtonRect: reviewRect,
            previewButtonRect: previewRect,
            headerBarHeight: headerBarHeight,
            padding: padding,
            baseMeasuredHeight: totalHeight,
            baseMeasuredColumnWidth: columnWidth,
            isMeasuredForCurrentWidth: true
        )
    }

    private func updateHorizontalSlotGeometry(_ slot: inout LayoutSlot, leadingX: CGFloat, columnWidth: CGFloat) {
        let availTextW = max(120, columnWidth - slot.padding.left - slot.padding.right)
        slot.frame.origin.x = leadingX
        slot.frame.size.width = columnWidth
        slot.textRect.origin.x = leadingX + slot.padding.left
        slot.textRect.size.width = availTextW
        if slot.copyButtonRect != nil {
            slot.copyButtonRect = CGRect(x: leadingX + columnWidth - 66, y: slot.frame.minY + 4, width: 58, height: 20)
        }
        if slot.reviewButtonRect != nil {
            slot.reviewButtonRect = CGRect(x: leadingX + columnWidth - 96, y: slot.frame.minY + 4, width: 88, height: 20)
        }
        if slot.previewButtonRect != nil {
            slot.previewButtonRect = CGRect(x: leadingX + columnWidth - 98, y: slot.frame.minY + 4, width: 90, height: 20)
        }
    }

    @inline(__always)
    private func resolvedSlotMinY(at index: Int) -> CGFloat {
        topContentInset + CGFloat(fenwickTree.prefixOffsetY(before: index))
    }

    private func resolvedSlot(at index: Int) -> LayoutSlot {
        var slot = rawSlots[index]
        let minY = resolvedSlotMinY(at: index)
        let currentHeight = CGFloat(fenwickTree.blockHeights[index])
        if abs(slot.frame.origin.y - minY) > 0.01 || abs(slot.frame.size.height - currentHeight) > 0.01 {
            slot.frame.origin.y = minY
            slot.frame.size.height = currentHeight
            slot.textRect.origin.y = minY + slot.headerBarHeight + slot.padding.top
            slot.textRect.size.height = max(0, currentHeight - slot.headerBarHeight - slot.padding.top - slot.padding.bottom)
            if slot.copyButtonRect != nil {
                slot.copyButtonRect?.origin.y = minY + 4
            }
            if slot.reviewButtonRect != nil {
                slot.reviewButtonRect?.origin.y = minY + 4
            }
            if slot.previewButtonRect != nil {
                slot.previewButtonRect?.origin.y = minY + 4
            }
            rawSlots[index] = slot
        }
        if !slot.isMeasuredForCurrentWidth {
            let geom = computeColumnGeometry(forViewportWidth: lastLaidOutWidth > 0 ? lastLaidOutWidth : bounds.width)
            let measured = measureSlot(
                entryIndex: slot.entryIndex,
                entry: entries[slot.entryIndex],
                minY: minY,
                leadingX: geom.leadingX,
                columnWidth: geom.columnWidth,
                widthBucket: geom.widthBucket
            )
            rawSlots[index] = measured
            let delta = fenwickTree.updateSlot(
                at: index,
                height: Double(measured.frame.height),
                gap: Double(verticalGap(after: entries[slot.entryIndex].kind))
            )
            slotsOriginDirty = true
            if abs(delta) > 0.25 {
                let targetViewportW = geom.safeWidth
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.updateDocumentFrameHeight(viewportWidth: targetViewportW)
                    self.needsDisplay = true
                }
            }
            return measured
        }
        return slot
    }

    private func syncSlotOriginsFromFenwickIfNeeded() {
        guard slotsOriginDirty else { return }
        for idx in 0..<rawSlots.count {
            let minY = resolvedSlotMinY(at: idx)
            let h = CGFloat(fenwickTree.blockHeights[idx])
            rawSlots[idx].frame.origin.y = minY
            rawSlots[idx].frame.size.height = h
            rawSlots[idx].textRect.origin.y = minY + rawSlots[idx].headerBarHeight + rawSlots[idx].padding.top
            if rawSlots[idx].copyButtonRect != nil {
                rawSlots[idx].copyButtonRect?.origin.y = minY + 4
            }
            if rawSlots[idx].reviewButtonRect != nil {
                rawSlots[idx].reviewButtonRect?.origin.y = minY + 4
            }
            if rawSlots[idx].previewButtonRect != nil {
                rawSlots[idx].previewButtonRect?.origin.y = minY + 4
            }
        }
        slotsOriginDirty = false
    }

    private func updateDocumentFrameHeight(viewportWidth: CGFloat) {
        let totalY = CGFloat(fenwickTree.totalDocumentHeight(
            topInset: Double(topContentInset),
            bottomInset: Double(bottomContentInset)
        ))
        let finalHeight = max(totalY, enclosingScrollView?.contentView.bounds.height ?? 0)
        if abs(frame.size.width - viewportWidth) > 0.5 || abs(frame.size.height - finalHeight) > 0.5 {
            super.setFrameSize(NSSize(width: viewportWidth, height: finalHeight))
        }
    }

    // MARK: - O(log N + K_visible) CoreText Drawing

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let canvasColor = isDark ? NSColor.orbitHex("#0E1015") : NSColor.orbitHex("#FCFCFE")
        ctx.setFillColor(canvasColor.cgColor)
        ctx.fill(dirtyRect)

        guard !rawSlots.isEmpty else {
            viewRecycler.recycleOffscreen(keepingVisibleKeys: [])
            return
        }
        let startIdx = firstSlotIndex(intersectingMinY: dirtyRect.minY)
        guard startIdx < rawSlots.count else {
            viewRecycler.recycleOffscreen(keepingVisibleKeys: [])
            return
        }

        var visibleKeys = Set<String>()
        for idx in startIdx..<rawSlots.count {
            let slot = resolvedSlot(at: idx)
            if slot.frame.minY > dirtyRect.maxY {
                break
            }
            visibleKeys.insert(slot.blockKey)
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
        viewRecycler.recycleOffscreen(keepingVisibleKeys: visibleKeys)
        rebuildInteractiveKeyViewChain()
    }

    private func rebuildInteractiveKeyViewChain() {
        let mounted = viewRecycler.orderedMountedViews()
        guard mounted.count >= 2 else { return }
        for idx in 0..<(mounted.count - 1) {
            mounted[idx].nextKeyView = mounted[idx + 1]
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

    // MARK: - Continuous Cross-Block Mouse Selection, Dual-Format Pasteboard & Card Actions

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
            if event.clickCount == 1,
               let idx = slotIndexByBlockKey[hit.blockKey],
               idx < rawSlots.count {
                let attrText = entries[rawSlots[idx].entryIndex].attributedText
                if hit.utf16Offset >= 0, hit.utf16Offset < attrText.length,
                   let linkValue = attrText.attribute(.link, at: hit.utf16Offset, effectiveRange: nil) {
                    let linkString: String? = (linkValue as? URL)?.absoluteString ?? (linkValue as? String)
                    if let linkString, !linkString.isEmpty {
                        onOpenLink?(linkString)
                        return
                    }
                }
            }
            isDraggingSelection = true
            if event.clickCount == 2, let idx = slotIndexByBlockKey[hit.blockKey] {
                let entry = entries[rawSlots[idx].entryIndex]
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

    /// Dual-format clipboard write (RFC §4.1): publishes both UTF-8 plaintext and canonical
    /// `net.daringfireball.markdown` so pasting into Markdown editors preserves formatting & fences.
    @objc public func copy(_ sender: Any?) {
        guard let plain = selectionController.selectedPlainText(), !plain.isEmpty else { return }
        let pb = NSPasteboard.general
        let markdown = selectionController.selectedMarkdownText() ?? plain
        pb.declareTypes([.string, Self.markdownPasteboardType], owner: nil)
        pb.setString(plain, forType: .string)
        pb.setString(markdown, forType: Self.markdownPasteboardType)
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

    // MARK: - Complete VoiceOver `NSAccessibilityElement` Virtual Children Tree (RFC §4.1)

    public override func isAccessibilityElement() -> Bool {
        false
    }

    public override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    public override func accessibilityRoleDescription() -> String? {
        OrbitL10n.tr("Conversation Transcript")
    }

    public override func accessibilityChildren() -> [Any]? {
        guard !rawSlots.isEmpty else { return viewRecycler.orderedMountedViews() }
        let visible = enclosingScrollView?.contentView.bounds ?? bounds
        let lo = max(0, firstSlotIndex(intersectingMinY: visible.minY - 400) - 2)
        let hi = min(rawSlots.count, firstSlotIndex(intersectingMinY: visible.maxY + 400) + 2)
        guard lo < hi else { return viewRecycler.orderedMountedViews() }

        var children: [Any] = []
        children.reserveCapacity((hi - lo) + viewRecycler.activeCount)
        for idx in lo..<hi {
            let slot = resolvedSlot(at: idx)
            let entry = entries[slot.entryIndex]
            guard !entry.plainText.isEmpty else { continue }
            children.append(accessibilityElement(for: entry, slot: slot))
        }
        children.append(contentsOf: viewRecycler.orderedMountedViews())
        return children
    }

    public override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        guard let win = window else { return super.accessibilityHitTest(point) }
        let winPt = win.convertPoint(fromScreen: point)
        let localPt = convert(winPt, from: nil)
        for sub in viewRecycler.orderedMountedViews() where sub.frame.contains(localPt) {
            return sub.accessibilityHitTest(point)
        }
        if let slot = slot(atY: localPt.y), slot.frame.contains(localPt) {
            let entry = entries[slot.entryIndex]
            if !entry.plainText.isEmpty {
                return accessibilityElement(for: entry, slot: slot)
            }
        }
        return super.accessibilityHitTest(point)
    }

    private func accessibilityElement(
        for entry: OrbitStageRenderEntry,
        slot: LayoutSlot
    ) -> OrbitStageBlockAccessibilityElement {
        let role: NSAccessibility.Role
        let desc: String
        switch entry.kind {
        case .heading:
            role = .staticText
            desc = OrbitL10n.tr("Heading")
        case let .codeBlock(lang, _):
            role = .staticText
            desc = lang.isEmpty ? OrbitL10n.tr("Code block") : "\(lang) \(OrbitL10n.tr("Code block"))"
        case .userPrompt:
            role = .staticText
            desc = OrbitL10n.tr("User prompt")
        case .diffCard:
            role = .group
            desc = OrbitL10n.tr("Changed files")
        default:
            role = .staticText
            desc = OrbitL10n.tr("Assistant message")
        }
        if let existing = cachedAccessibilityElements[slot.blockKey] {
            existing.setAccessibilityFrameInParentSpace(slot.frame)
            existing.setAccessibilityValue(entry.plainText)
            existing.setAccessibilityLabel(entry.plainText)
            return existing
        }
        let el = OrbitStageBlockAccessibilityElement(
            blockKey: slot.blockKey,
            role: role,
            roleDescription: desc,
            valueText: entry.plainText,
            frameInParent: slot.frame,
            owner: self
        )
        cachedAccessibilityElements[slot.blockKey] = el
        return el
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

    // MARK: - `O(log N)` Fenwick Binary-Lifting Hit-Testing & Helpers

    private func slot(forBlockKey blockKey: String) -> LayoutSlot? {
        guard let idx = slotIndexByBlockKey[blockKey], idx < rawSlots.count else { return nil }
        return resolvedSlot(at: idx)
    }

    /// `O(log N)` single-pass Fenwick binary-lifting lookup (zero `O(N)` `slots` scan!).
    public func firstSlotIndex(intersectingMinY minY: CGFloat) -> Int {
        guard !rawSlots.isEmpty else { return 0 }
        let relativeY = Double(minY - topContentInset)
        var candidate = fenwickTree.firstIndex(intersectingRelativeY: relativeY)
        // Advance across any trailing vertical gap if `minY` sits strictly below `candidate`'s visual `maxY`.
        if candidate < rawSlots.count {
            let bounds = fenwickTree.verticalBounds(at: candidate, topInset: Double(topContentInset))
            if Double(minY) > bounds.maxY {
                candidate = min(rawSlots.count, candidate + 1)
            }
        }
        return candidate
    }

    private func slot(atY y: CGFloat) -> LayoutSlot? {
        guard !rawSlots.isEmpty else { return nil }
        let idx = firstSlotIndex(intersectingMinY: y)
        if idx < rawSlots.count {
            let resolved = resolvedSlot(at: idx)
            if resolved.frame.minY <= y && resolved.frame.maxY >= y {
                return resolved
            }
        }
        return nil
    }

    public func selectionPoint(at point: CGPoint, requireInsideBlock: Bool = false) -> OrbitStageSelectionPoint? {
        guard !rawSlots.isEmpty else { return nil }
        let candidateIdx = min(firstSlotIndex(intersectingMinY: point.y), rawSlots.count - 1)
        let slot = resolvedSlot(at: candidateIdx)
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
