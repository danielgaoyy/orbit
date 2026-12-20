import CoreText
import SwiftUI
import UIKit

// MARK: - Virtual Full-File Code Model (O(newChunk) Appends + 160-Line Highlight Paging, H-39)

final class OrbitVirtualCodeModel {
    static let highlightPageLines: Int = 160
    static let maxDisplayLineChars: Int = 2048
    static let maxHighlightLineChars: Int = 4096

    private(set) var rawLines: [String] = []
    private(set) var maxLineVisualCells: Int = 40
    private(set) var endedWithNewline: Bool = false
    private(set) var highlightedByIndex: [Int: [FfiHighlightedToken]] = [:]
    private(set) var highlightedPages: Set<Int> = []
    private(set) var inFlightPages: Set<Int> = []
    private(set) var dirtyChunkIndices: Set<Int> = []
    private(set) var structureRevision: UInt64 = 0

    var lineCount: Int { rawLines.count }

    func reset(content: String, initialHighlighted: [FfiHighlightedLine]) {
        let split = Self.splitLines(content)
        rawLines = split.lines
        maxLineVisualCells = split.maxVisualCells
        endedWithNewline = split.endedWithNewline
        highlightedByIndex.removeAll(keepingCapacity: true)
        highlightedPages.removeAll(keepingCapacity: true)
        inFlightPages.removeAll(keepingCapacity: true)
        dirtyChunkIndices.removeAll(keepingCapacity: true)

        if !initialHighlighted.isEmpty && !rawLines.isEmpty {
            var coveredCountsByPage: [Int: Int] = [:]
            for hl in initialHighlighted {
                let idx0 = Int(hl.lineNumber) - 1
                if idx0 >= 0 && idx0 < rawLines.count {
                    highlightedByIndex[idx0] = hl.tokens
                    let pageIdx = idx0 / Self.highlightPageLines
                    coveredCountsByPage[pageIdx, default: 0] += 1
                }
            }
            for (pageIdx, count) in coveredCountsByPage {
                let expected = min(Self.highlightPageLines, rawLines.count - pageIdx * Self.highlightPageLines)
                if expected > 0 && count >= expected {
                    highlightedPages.insert(pageIdx)
                }
            }
        }
        structureRevision &+= 1
    }

    /// Incrementally appends newly streamed chunk bytes in O(newChunk), stitching any split
    /// final line (including CRLF split across chunk boundaries) without re-splitting prior lines.
    @discardableResult
    func appendChunkContent(_ chunkText: String) -> Int {
        guard !chunkText.isEmpty else { return rawLines.count }
        if rawLines.isEmpty {
            reset(content: chunkText, initialHighlighted: [])
            return rawLines.count
        }

        if !endedWithNewline {
            let prevLastIdx = rawLines.count - 1
            let stitchedSlice = rawLines[prevLastIdx] + chunkText
            let tailSplit = Self.splitLines(stitchedSlice)
            guard !tailSplit.lines.isEmpty else { return rawLines.count }

            rawLines[prevLastIdx] = tailSplit.lines[0]
            let lastPage = prevLastIdx / Self.highlightPageLines
            highlightedPages.remove(lastPage)
            inFlightPages.remove(lastPage)
            highlightedByIndex.removeValue(forKey: prevLastIdx)
            dirtyChunkIndices.insert(prevLastIdx / OrbitCodeTableView.Coordinator.chunkSize)

            if tailSplit.lines.count > 1 {
                rawLines.append(contentsOf: tailSplit.lines.dropFirst())
            }
            maxLineVisualCells = max(maxLineVisualCells, tailSplit.maxVisualCells)
            endedWithNewline = tailSplit.endedWithNewline
        } else {
            let tailSplit = Self.splitLines(chunkText)
            rawLines.append(contentsOf: tailSplit.lines)
            maxLineVisualCells = max(maxLineVisualCells, tailSplit.maxVisualCells)
            endedWithNewline = tailSplit.endedWithNewline
        }

        return rawLines.count
    }

    func uncoveredPages(firstLineIdx: Int, lastLineIdx: Int) -> [Int] {
        guard !rawLines.isEmpty else { return [] }
        let clampedStart = max(0, min(rawLines.count - 1, firstLineIdx))
        let clampedEnd = max(clampedStart, min(rawLines.count - 1, lastLineIdx))
        let firstPage = clampedStart / Self.highlightPageLines
        let lastPage = clampedEnd / Self.highlightPageLines
        var pages: [Int] = []
        for p in firstPage...lastPage {
            if !highlightedPages.contains(p) && !inFlightPages.contains(p) {
                pages.append(p)
            }
        }
        return pages
    }

    func markPageInFlight(_ pageIdx: Int) {
        inFlightPages.insert(pageIdx)
    }

    func markPageHighlighted(_ pageIdx: Int) {
        inFlightPages.remove(pageIdx)
        highlightedPages.insert(pageIdx)
    }

    func buildPageCodeSlice(pageIdx: Int) -> String {
        let start = pageIdx * Self.highlightPageLines
        guard start >= 0 && start < rawLines.count else { return "" }
        let end = min(rawLines.count, start + Self.highlightPageLines)
        var parts: [String] = []
        parts.reserveCapacity(end - start)
        for idx in start..<end {
            let raw = rawLines[idx]
            if raw.count > Self.maxHighlightLineChars {
                parts.append(String(raw.prefix(Self.maxDisplayLineChars)) + "…")
            } else {
                parts.append(raw)
            }
        }
        return parts.joined(separator: "\n")
    }

    func applyHighlightedPage(pageIndex: Int, lines: [FfiHighlightedLine]) {
        inFlightPages.remove(pageIndex)
        highlightedPages.insert(pageIndex)
        let start = pageIndex * Self.highlightPageLines
        let chunkSize = OrbitCodeTableView.Coordinator.chunkSize
        for hl in lines {
            let idx0 = start + (Int(hl.lineNumber) - 1)
            guard idx0 >= 0 && idx0 < rawLines.count else { continue }
            highlightedByIndex[idx0] = hl.tokens
            dirtyChunkIndices.insert(idx0 / chunkSize)
        }
    }

    func consumeDirtyChunks() -> Set<Int> {
        let copy = dirtyChunkIndices
        dirtyChunkIndices.removeAll(keepingCapacity: true)
        return copy
    }

    private struct SplitMetrics {
        let lines: [String]
        let maxVisualCells: Int
        let endedWithNewline: Bool
    }

    static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x1100 && v <= 0x115F)
            || v == 0x2329 || v == 0x232A
            || (v >= 0x2E80 && v <= 0xA4CF && v != 0x303F)
            || (v >= 0xAC00 && v <= 0xD7A3)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0xFE10 && v <= 0xFE19)
            || (v >= 0xFE30 && v <= 0xFE6F)
            || (v >= 0xFF00 && v <= 0xFF60)
            || (v >= 0xFFE0 && v <= 0xFFE6)
            || (v >= 0x1F300 && v <= 0x1FAFF)
            || (v >= 0x20000 && v <= 0x3FFFD)
    }

    static func estimatedVisualCells(_ slice: Substring) -> Int {
        var cells = 0
        var scalarCount = 0
        let maxScalars = maxDisplayLineChars
        for scalar in slice.unicodeScalars {
            if scalarCount >= maxScalars {
                cells += 1 // ellipsis
                break
            }
            scalarCount += 1
            if scalar.value == 0x09 {
                let step = 4 - (cells % 4)
                cells += step
            } else if scalar.value < 0x80 {
                cells += 1
            } else if isWideScalar(scalar) {
                cells += 2
            } else {
                cells += 1
            }
        }
        return cells
    }

    private static func splitLines(_ content: String) -> SplitMetrics {
        guard !content.isEmpty else {
            return SplitMetrics(lines: [], maxVisualCells: 40, endedWithNewline: false)
        }
        var lines: [String] = []
        var maxCells = 40
        var lineStart = content.startIndex
        var idx = content.startIndex
        var endedWithLF = false

        while idx < content.endIndex {
            if content[idx] == "\n" {
                var lineEnd = idx
                if lineEnd > lineStart {
                    let prev = content.index(before: lineEnd)
                    if content[prev] == "\r" {
                        lineEnd = prev
                    }
                }
                let sub = content[lineStart..<lineEnd]
                let cells = estimatedVisualCells(sub)
                if cells > maxCells {
                    maxCells = cells
                }
                lines.append(String(sub))
                lineStart = content.index(after: idx)
                endedWithLF = (lineStart == content.endIndex)
            }
            idx = content.index(after: idx)
        }

        if lineStart < content.endIndex {
            let sub = content[lineStart..<content.endIndex]
            let cells = estimatedVisualCells(sub)
            if cells > maxCells {
                maxCells = cells
            }
            lines.append(String(sub))
            endedWithLF = false
        }

        return SplitMetrics(lines: lines, maxVisualCells: maxCells, endedWithNewline: endedWithLF)
    }
}

// MARK: - Horizontal-Aware Scroll Container Preventing Sheet Top-Edge Dismiss Trap (H-35, H-39, I21-05)

final class OrbitHorizontalCodeScrollView: UIScrollView {
    let tableView: UITableView
    var onHorizontalOffsetChanged: ((CGFloat) -> Void)?
    private var desiredContentWidth: CGFloat = 340
    private var lastReportedOffsetX: CGFloat = .nan

    override init(frame: CGRect) {
        self.tableView = UITableView(frame: .zero, style: .plain)
        super.init(frame: frame)

        backgroundColor = .clear
        showsHorizontalScrollIndicator = true
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        isDirectionalLockEnabled = true
        contentInsetAdjustmentBehavior = .never

        tableView.separatorStyle = .none
        tableView.backgroundColor = .clear
        tableView.showsVerticalScrollIndicator = true
        tableView.showsHorizontalScrollIndicator = false
        tableView.keyboardDismissMode = .interactive
        tableView.isDirectionalLockEnabled = true
        tableView.contentInset = UIEdgeInsets(top: 6, left: 0, bottom: 24, right: 0)

        addSubview(tableView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateDesiredContentWidth(_ width: CGFloat) {
        let clamped = max(bounds.width, width)
        if abs(desiredContentWidth - clamped) >= 4 || abs(contentSize.width - clamped) >= 4 {
            desiredContentWidth = clamped
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let viewportW = max(1, bounds.width)
        let viewportH = max(1, bounds.height)
        let targetW = max(viewportW, desiredContentWidth)
        if abs(contentSize.width - targetW) >= 0.5 || abs(contentSize.height - viewportH) >= 0.5 {
            contentSize = CGSize(width: targetW, height: viewportH)
        }
        // Keep `tableView` sized strictly to viewport width and anchored to `bounds.origin.x` so:
        // (1) the vertical scrollbar stays pinned to the visible viewport right edge, and
        // (2) CoreGraphics cell layers stay O(viewportW) even for 2048-char wide CJK lines.
        let desiredTableFrame = CGRect(x: bounds.origin.x, y: 0, width: viewportW, height: viewportH)
        if abs(tableView.frame.origin.x - desiredTableFrame.origin.x) >= 0.25
            || abs(tableView.frame.width - desiredTableFrame.width) >= 0.5
            || abs(tableView.frame.height - desiredTableFrame.height) >= 0.5 {
            tableView.frame = desiredTableFrame
        }
        if !lastReportedOffsetX.isFinite || abs(lastReportedOffsetX - bounds.origin.x) >= 0.25 {
            lastReportedOffsetX = bounds.origin.x
            onHorizontalOffsetChanged?(bounds.origin.x)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Allow UISheetPresentationController to hand off top-edge downward drags smoothly (H-35)
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController, let sheet = vc.sheetPresentationController {
                sheet.prefersScrollingExpandsWhenScrolledToEdge = false
                break
            }
            responder = current.next
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let velocity = pan.velocity(in: self)
            // Reject predominantly vertical drags so UITableView & presenting sheet handle them exclusively (H-35)
            if abs(velocity.y) >= abs(velocity.x) {
                return false
            }
            // Skip horizontal pan if content fits entirely inside viewport width
            if contentSize.width <= bounds.width + 1 {
                return false
            }
            // Release forward swipes at the exact leading edge so parent drawer/back gestures engage cleanly (Parity-2)
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let maxOffsetX = max(0, contentSize.width - bounds.width)
            let leadingOffset = Double(isRTL ? max(0, maxOffsetX - contentOffset.x) : max(0, contentOffset.x))
            let forwardVx = isRTL ? -velocity.x : velocity.x
            if leadingOffset <= OrbitDrawerGestureArbitration.leftEdgeEpsilon && forwardVx > 0 {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

// MARK: - Virtualized Full-File Code UITableView (Zero "Load Full", Monospaced Gutter, On-Demand Syntect)

struct OrbitCodeTableView: UIViewRepresentable {
    let model: OrbitVirtualCodeModel
    let modelVersion: UInt64
    let path: String
    let language: String
    let targetStartLine: Int?
    let targetEndLine: Int?
    let isLoadingNextChunk: Bool
    let canLoadNextChunk: Bool
    let hasTerminalPreview: Bool
    let palette: OrbitPalette
    let dynamicTypeSize: DynamicTypeSize
    let onRequestHighlightPage: (Int, String, UInt64) -> Void
    let onRequestNextChunk: () -> Void
    let highlightGeneration: UInt64

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> OrbitHorizontalCodeScrollView {
        let container = OrbitHorizontalCodeScrollView(frame: .zero)
        let table = container.tableView
        let metrics = Coordinator.makeFontMetrics(for: dynamicTypeSize)
        table.estimatedRowHeight = CGFloat(Coordinator.chunkSize) * metrics.lineHeight
        table.rowHeight = UITableView.automaticDimension
        table.register(CodeChunkCell.self, forCellReuseIdentifier: CodeChunkCell.reuseId)
        table.register(ChunkLoadingSpinnerCell.self, forCellReuseIdentifier: ChunkLoadingSpinnerCell.reuseId)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        container.onHorizontalOffsetChanged = { [weak coordinator = context.coordinator, weak table] offsetX in
            coordinator?.currentHorizontalOffset = offsetX
            guard let table else { return }
            for cell in table.visibleCells {
                if let codeCell = cell as? CodeChunkCell {
                    codeCell.setHorizontalOffset(offsetX)
                }
            }
        }

        context.coordinator.attachedContainer = container
        context.coordinator.syncIfNeeded(container: container, parent: self)
        return container
    }

    func updateUIView(_ uiView: OrbitHorizontalCodeScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncIfNeeded(container: uiView, parent: self)
    }

    static func dismantleUIView(_ uiView: OrbitHorizontalCodeScrollView, coordinator: Coordinator) {
        uiView.onHorizontalOffsetChanged = nil
        uiView.tableView.dataSource = nil
        uiView.tableView.delegate = nil
        coordinator.tearDown()
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        static let chunkSize = 50
        static let leadingPadding: CGFloat = 10.0
        static let gutterToCodeGap: CGFloat = 12.0
        static let trailingPadding: CGFloat = 32.0
        static let maxReachableContentWidth: CGFloat = 36_000.0

        struct CodeFontMetrics: Equatable {
            let codePointSize: CGFloat
            let gutterPointSize: CGFloat
            let codeGlyphAdvance: CGFloat
            let gutterDigitAdvance: CGFloat
            let lineHeight: CGFloat
            let baselineOffset: CGFloat
            let codeRegularFont: UIFont
            let codeBoldFont: UIFont
            let codeItalicFont: UIFont
            let codeBoldItalicFont: UIFont
            let gutterFont: UIFont

            static func == (lhs: CodeFontMetrics, rhs: CodeFontMetrics) -> Bool {
                lhs.codePointSize == rhs.codePointSize && lhs.gutterPointSize == rhs.gutterPointSize
            }
        }

        var parent: OrbitCodeTableView
        weak var attachedContainer: OrbitHorizontalCodeScrollView?
        var currentHorizontalOffset: CGFloat = 0

        private var lastPath: String = ""
        private var lastStructureRevision: UInt64 = 0
        private var lastRenderedLineCount: Int = 0
        private var lastRenderedChunkCount: Int = 0
        private var lastPalette: OrbitPalette? = nil
        private var lastFontMetrics: CodeFontMetrics
        private var lastTargetStart: Int? = nil
        private var lastTargetEnd: Int? = nil
        private var lastLoadingSpinnerVisible: Bool = false
        private var lastGutterDigits: Int = 4
        private var measuredMaxCodeWidth: CGFloat = 0
        private var pendingWidthSyncScheduled = false
        private var highlightDebounceWorkItem: DispatchWorkItem? = nil
        private var inkColorCache: [String: UIColor] = [:]

        private let unwrappedChunkCache = NSCache<NSNumber, UnwrappedChunkData>()

        init(parent: OrbitCodeTableView) {
            self.parent = parent
            self.lastFontMetrics = Self.makeFontMetrics(for: parent.dynamicTypeSize)
            super.init()
            unwrappedChunkCache.countLimit = 96
        }

        deinit {
            highlightDebounceWorkItem?.cancel()
        }

        func tearDown() {
            highlightDebounceWorkItem?.cancel()
            highlightDebounceWorkItem = nil
            unwrappedChunkCache.removeAllObjects()
            inkColorCache.removeAll()
        }

        static func makeFontMetrics(for dynamicTypeSize: DynamicTypeSize) -> CodeFontMetrics {
            let category: UIContentSizeCategory = {
                switch dynamicTypeSize {
                case .xSmall: return .extraSmall
                case .small: return .small
                case .medium: return .medium
                case .large: return .large
                case .xLarge: return .extraLarge
                case .xxLarge: return .extraExtraLarge
                case .xxxLarge: return .extraExtraExtraLarge
                case .accessibility1: return .accessibilityMedium
                case .accessibility2: return .accessibilityLarge
                case .accessibility3: return .accessibilityExtraLarge
                case .accessibility4: return .accessibilityExtraExtraLarge
                case .accessibility5: return .accessibilityExtraExtraExtraLarge
                @unknown default: return .large
                }
            }()
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let uiMetrics = UIFontMetrics(forTextStyle: .footnote)
            let rawCode = uiMetrics.scaledValue(for: 12.0, compatibleWith: traits)
            let codePointSize = max(10.0, min(19.0, (rawCode * 2.0).rounded() / 2.0))
            let gutterPointSize = max(10.0, min(18.0, codePointSize))

            let codeRegular = UIFont.monospacedSystemFont(ofSize: codePointSize, weight: .regular)
            let codeBold = UIFont.monospacedSystemFont(ofSize: codePointSize, weight: .semibold)
            let codeItalic: UIFont = {
                if let desc = codeRegular.fontDescriptor.withSymbolicTraits(.traitItalic) {
                    return UIFont(descriptor: desc, size: codePointSize)
                }
                return codeRegular
            }()
            let codeBoldItalic: UIFont = {
                if let desc = codeBold.fontDescriptor.withSymbolicTraits([.traitItalic, .traitBold]) {
                    return UIFont(descriptor: desc, size: codePointSize)
                }
                return codeBold
            }()
            let gutterFont = UIFont.monospacedSystemFont(ofSize: gutterPointSize, weight: .regular)

            let codeAdvance = max(6.0, ("M" as NSString).size(withAttributes: [.font: codeRegular]).width)
            let gutterAdvance = max(6.0, ("8" as NSString).size(withAttributes: [.font: gutterFont]).width)
            let glyphSpan = codeRegular.ascender - codeRegular.descender
            let lineHeight = max(18.0, ceil(glyphSpan + codeRegular.leading) + 4.0)
            let baselineOffset = floor((lineHeight - glyphSpan) * 0.5 + codeRegular.ascender)

            return CodeFontMetrics(
                codePointSize: codePointSize,
                gutterPointSize: gutterPointSize,
                codeGlyphAdvance: codeAdvance,
                gutterDigitAdvance: gutterAdvance,
                lineHeight: lineHeight,
                baselineOffset: baselineOffset,
                codeRegularFont: codeRegular,
                codeBoldFont: codeBold,
                codeItalicFont: codeItalic,
                codeBoldItalicFont: codeBoldItalic,
                gutterFont: gutterFont
            )
        }

        private var totalCodeRows: Int {
            parent.model.lineCount
        }

        private var totalChunks: Int {
            let count = totalCodeRows
            return count == 0 ? 0 : (count + Self.chunkSize - 1) / Self.chunkSize
        }

        private var gutterDigits: Int {
            max(4, String(max(1, totalCodeRows)).count)
        }

        private var gutterColumnWidth: CGFloat {
            ceil(CGFloat(gutterDigits) * lastFontMetrics.gutterDigitAdvance)
        }

        private var computedContentWidth: CGFloat {
            let estimatedCodeWidth = CGFloat(parent.model.maxLineVisualCells) * lastFontMetrics.codeGlyphAdvance
            let codeWidth = max(estimatedCodeWidth, measuredMaxCodeWidth)
            let total = Self.leadingPadding + gutterColumnWidth + Self.gutterToCodeGap + codeWidth + Self.trailingPadding
            return min(Self.maxReachableContentWidth, total)
        }

        private func scheduleWidthSyncIfNeeded() {
            guard !pendingWidthSyncScheduled else { return }
            pendingWidthSyncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingWidthSyncScheduled = false
                self.attachedContainer?.updateDesiredContentWidth(self.computedContentWidth)
            }
        }

        func syncIfNeeded(container: OrbitHorizontalCodeScrollView, parent: OrbitCodeTableView) {
            let tableView = container.tableView
            let nextMetrics = Self.makeFontMetrics(for: parent.dynamicTypeSize)
            let metricsChanged = nextMetrics != lastFontMetrics
            let paletteChanged = lastPalette != parent.palette
            let pathChanged = lastPath != parent.path
            let revisionChanged = lastStructureRevision != parent.model.structureRevision
            let currentGutterDigits = gutterDigits
            let structureChanged = pathChanged
                || revisionChanged
                || paletteChanged
                || metricsChanged
                || lastGutterDigits != currentGutterDigits

            if metricsChanged {
                lastFontMetrics = nextMetrics
                tableView.estimatedRowHeight = CGFloat(Self.chunkSize) * nextMetrics.lineHeight
            }
            if pathChanged || revisionChanged || metricsChanged {
                measuredMaxCodeWidth = 0
            }
            if paletteChanged {
                inkColorCache.removeAll(keepingCapacity: true)
            }

            container.updateDesiredContentWidth(computedContentWidth)

            let targetChanged = lastTargetStart != parent.targetStartLine
                || lastTargetEnd != parent.targetEndLine

            let currentLineCount = totalCodeRows
            let currentChunkCount = totalChunks
            let spinnerVisible = parent.isLoadingNextChunk

            if structureChanged {
                unwrappedChunkCache.removeAllObjects()
                _ = parent.model.consumeDirtyChunks()
                lastPath = parent.path
                lastStructureRevision = parent.model.structureRevision
                lastPalette = parent.palette
                lastGutterDigits = currentGutterDigits
                lastRenderedLineCount = currentLineCount
                lastRenderedChunkCount = currentChunkCount
                lastLoadingSpinnerVisible = spinnerVisible
                if pathChanged || revisionChanged {
                    lastTargetStart = nil
                    lastTargetEnd = nil
                    currentHorizontalOffset = 0
                    if abs(container.contentOffset.x) > 0.5 {
                        container.setContentOffset(CGPoint(x: 0, y: container.contentOffset.y), animated: false)
                    }
                }
                tableView.reloadData()

                if currentLineCount > 0 {
                    scheduleHighlightForRange(
                        firstLineIdx: 0,
                        lastLineIdx: min(currentLineCount - 1, OrbitVirtualCodeModel.highlightPageLines - 1),
                        immediate: true
                    )
                }
            } else {
                let dirtyChunks = parent.model.consumeDirtyChunks()
                for cIdx in dirtyChunks {
                    unwrappedChunkCache.removeObject(forKey: NSNumber(value: cIdx))
                }

                if currentChunkCount > lastRenderedChunkCount || spinnerVisible != lastLoadingSpinnerVisible {
                    if lastRenderedChunkCount > 0 {
                        unwrappedChunkCache.removeObject(forKey: NSNumber(value: lastRenderedChunkCount - 1))
                    }
                    let savedOffset = tableView.contentOffset
                    UIView.performWithoutAnimation {
                        tableView.reloadData()
                        tableView.layoutIfNeeded()
                        tableView.setContentOffset(savedOffset, animated: false)
                    }
                    lastRenderedLineCount = currentLineCount
                    lastRenderedChunkCount = currentChunkCount
                    lastLoadingSpinnerVisible = spinnerVisible
                } else if targetChanged {
                    unwrappedChunkCache.removeAllObjects()
                    reconfigureVisibleCells(in: tableView)
                } else if !dirtyChunks.isEmpty {
                    reconfigureVisibleCells(in: tableView, onlyChunks: dirtyChunks)
                }
            }

            if let target = parent.targetStartLine, target >= 1 {
                if totalChunks > 0 && totalCodeRows > 0
                    && (target <= totalCodeRows || parent.hasTerminalPreview)
                    && (target != lastTargetStart || parent.targetEndLine != lastTargetEnd) {
                    let lineIndex = min(max(0, target - 1), max(0, totalCodeRows - 1))
                    let chunkIdx = lineIndex / Self.chunkSize
                    if chunkIdx >= 0 && chunkIdx < totalChunks {
                        scheduleHighlightForRange(
                            firstLineIdx: max(0, lineIndex - 40),
                            lastLineIdx: min(max(0, totalCodeRows - 1), lineIndex + 80),
                            immediate: true
                        )
                        let expectedPath = parent.path
                        let expectedStructureRev = parent.model.structureRevision
                        let expectedEnd = parent.targetEndLine
                        let targetLineY = CGFloat(lineIndex) * lastFontMetrics.lineHeight
                        lastTargetStart = target
                        lastTargetEnd = parent.targetEndLine
                        DispatchQueue.main.async { [weak self, weak tableView] in
                            guard let self,
                                  let tableView,
                                  self.lastPath == expectedPath,
                                  self.lastStructureRevision == expectedStructureRev,
                                  self.lastTargetStart == target, self.lastTargetEnd == expectedEnd,
                                  tableView.numberOfSections > 0,
                                  chunkIdx >= 0,
                                  chunkIdx < tableView.numberOfRows(inSection: 0) else { return }
                            tableView.scrollToRow(at: IndexPath(row: chunkIdx, section: 0), at: .middle, animated: false)
                            tableView.layoutIfNeeded()
                            let viewportHeight = tableView.bounds.height
                            let maxOffsetY = max(0, tableView.contentSize.height - viewportHeight)
                            if viewportHeight > 0 && tableView.contentSize.height > 0 {
                                let desiredY = min(max(0, targetLineY - viewportHeight * 0.35), maxOffsetY)
                                tableView.setContentOffset(
                                    CGPoint(x: tableView.contentOffset.x, y: desiredY),
                                    animated: false
                                )
                            }
                        }
                    }
                }
            } else {
                lastTargetStart = nil
                lastTargetEnd = nil
            }
        }

        private func reconfigureVisibleCells(in tableView: UITableView, onlyChunks: Set<Int>? = nil) {
            for indexPath in tableView.indexPathsForVisibleRows ?? [] {
                guard indexPath.row < totalChunks else { continue }
                if let onlyChunks, !onlyChunks.contains(indexPath.row) {
                    continue
                }
                if let cell = tableView.cellForRow(at: indexPath) as? CodeChunkCell {
                    let data = unwrappedChunk(chunkIndex: indexPath.row)
                    cell.configure(data: data, horizontalOffset: currentHorizontalOffset)
                }
            }
        }

        // MARK: - UITableViewDataSource / Delegate

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            totalChunks + (parent.isLoadingNextChunk ? 1 : 0)
        }

        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            if indexPath.row >= totalChunks {
                return 36
            }
            let startIdx = indexPath.row * Self.chunkSize
            let endIdx = min(totalCodeRows, startIdx + Self.chunkSize)
            let linesInChunk = max(1, endIdx - startIdx)
            return CGFloat(linesInChunk) * lastFontMetrics.lineHeight
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            if indexPath.row >= totalChunks {
                guard let spinnerCell = tableView.dequeueReusableCell(
                    withIdentifier: ChunkLoadingSpinnerCell.reuseId,
                    for: indexPath
                ) as? ChunkLoadingSpinnerCell else {
                    return UITableViewCell()
                }
                spinnerCell.configure(tintColor: UIColor(parent.palette.fgMuted))
                return spinnerCell
            }
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: CodeChunkCell.reuseId,
                for: indexPath
            ) as? CodeChunkCell else {
                return UITableViewCell()
            }
            let data = unwrappedChunk(chunkIndex: indexPath.row)
            cell.configure(data: data, horizontalOffset: currentHorizontalOffset)
            return cell
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard indexPath.row < totalChunks else { return }
            let startLineIdx = indexPath.row * Self.chunkSize
            let endLineIdx = min(max(0, totalCodeRows - 1), startLineIdx + Self.chunkSize - 1)
            scheduleHighlightForRange(
                firstLineIdx: max(0, startLineIdx - 40),
                lastLineIdx: min(max(0, totalCodeRows - 1), endLineIdx + 80),
                immediate: false
            )
            if parent.canLoadNextChunk && endLineIdx >= max(0, totalCodeRows - 80) {
                parent.onRequestNextChunk()
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let tableView = scrollView as? UITableView,
                  let visible = tableView.indexPathsForVisibleRows,
                  let firstRow = visible.first?.row,
                  let lastRow = visible.last?.row,
                  totalCodeRows > 0 else {
                return
            }
            let firstLineIdx = min(totalCodeRows - 1, firstRow * Self.chunkSize)
            let lastLineIdx = min(totalCodeRows - 1, (lastRow + 1) * Self.chunkSize - 1)
            scheduleHighlightForRange(
                firstLineIdx: max(0, firstLineIdx - 40),
                lastLineIdx: min(totalCodeRows - 1, lastLineIdx + 80),
                immediate: false
            )
            if parent.canLoadNextChunk && lastLineIdx >= max(0, totalCodeRows - 80) {
                parent.onRequestNextChunk()
            }
        }

        private func scheduleHighlightForRange(firstLineIdx: Int, lastLineIdx: Int, immediate: Bool) {
            let lowerLang = parent.language.lowercased()
            guard lowerLang != "text", lowerLang != "plaintext", totalCodeRows > 0 else { return }

            let uncovered = parent.model.uncoveredPages(firstLineIdx: firstLineIdx, lastLineIdx: lastLineIdx)
            guard !uncovered.isEmpty else { return }

            highlightDebounceWorkItem?.cancel()
            let generation = parent.highlightGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.parent.highlightGeneration == generation else { return }
                let stillUncovered = self.parent.model.uncoveredPages(
                    firstLineIdx: firstLineIdx,
                    lastLineIdx: lastLineIdx
                )
                for pageIdx in stillUncovered.prefix(2) {
                    let slice = self.parent.model.buildPageCodeSlice(pageIdx: pageIdx)
                    if slice.isEmpty {
                        self.parent.model.markPageHighlighted(pageIdx)
                        continue
                    }
                    self.parent.model.markPageInFlight(pageIdx)
                    self.parent.onRequestHighlightPage(pageIdx, slice, generation)
                }
            }
            highlightDebounceWorkItem = work
            if immediate {
                DispatchQueue.main.async(execute: work)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)
            }
        }

        // MARK: - Chunk Rendering (Fixed-Width Monospaced Gutter + Cached CTLine + WCAG Contrast)

        private func unwrappedChunk(chunkIndex: Int) -> UnwrappedChunkData {
            let key = NSNumber(value: chunkIndex)
            if let hit = unwrappedChunkCache.object(forKey: key) {
                return hit
            }

            let startIdx = chunkIndex * Self.chunkSize
            let endIdx = min(totalCodeRows, startIdx + Self.chunkSize)
            let metrics = lastFontMetrics
            let primaryInk = UIColor(parent.palette.fgPrimary)
            let secondaryInk = UIColor(parent.palette.fgSecondary)
            let mutedInk = UIColor(parent.palette.fgMuted)
            let primaryAccentInk = UIColor(parent.palette.primary)
            let hairlineColor = UIColor(parent.palette.hairline)
            let targetBgColor = UIColor(parent.palette.primary.opacity(0.14))
            let isDark = parent.palette.isDark
            let gutterColW = gutterColumnWidth

            var lines: [UnwrappedCodeLine] = []
            lines.reserveCapacity(max(0, endIdx - startIdx))
            var firstLineNo = 0
            var lastLineNo = 0
            var chunkMaxCodeW: CGFloat = 0

            for row in startIdx..<endIdx {
                let lineNo = row + 1
                if row == startIdx { firstLineNo = lineNo }
                lastLineNo = lineNo

                let isTarget: Bool = {
                    guard let start = parent.targetStartLine, start >= 1 else { return false }
                    let end = max(start, parent.targetEndLine ?? start)
                    return lineNo >= start && lineNo <= end
                }()
                let rowBgColor: UIColor? = isTarget ? targetBgColor : nil

                let gutterAttr = NSAttributedString(
                    string: String(lineNo),
                    attributes: [
                        .font: metrics.gutterFont,
                        .foregroundColor: isTarget ? primaryAccentInk : mutedInk
                    ]
                )
                let gutterCTLine = CTLineCreateWithAttributedString(gutterAttr)
                let gutterTextW = CGFloat(CTLineGetTypographicBounds(gutterCTLine, nil, nil, nil))

                let codeAttr = NSMutableAttributedString()
                if let tokens = parent.model.highlightedByIndex[row], !tokens.isEmpty {
                    var remainingChars = OrbitVirtualCodeModel.maxDisplayLineChars
                    var truncated = false
                    for tok in tokens {
                        guard remainingChars > 0 else {
                            truncated = true
                            break
                        }
                        let preferredHex: String
                        if !isDark, let lightHex = tok.lightFgHex, !lightHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            preferredHex = lightHex
                        } else {
                            preferredHex = tok.fgHex
                        }
                        let color = cachedReadableInkColor(
                            hex: preferredHex,
                            isDark: isDark,
                            primaryFallback: primaryInk,
                            secondaryFallback: secondaryInk
                        )
                        let font: UIFont
                        if tok.bold && tok.italic {
                            font = metrics.codeBoldItalicFont
                        } else if tok.bold {
                            font = metrics.codeBoldFont
                        } else if tok.italic {
                            font = metrics.codeItalicFont
                        } else {
                            font = metrics.codeRegularFont
                        }
                        let tokCount = tok.text.count
                        if tokCount <= remainingChars {
                            codeAttr.append(NSAttributedString(string: tok.text, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                            remainingChars -= tokCount
                        } else {
                            let clipped = String(tok.text.prefix(remainingChars))
                            codeAttr.append(NSAttributedString(string: clipped, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                            remainingChars = 0
                            truncated = true
                            break
                        }
                    }
                    if truncated {
                        codeAttr.append(NSAttributedString(string: "…", attributes: [
                            .font: metrics.codeRegularFont,
                            .foregroundColor: mutedInk
                        ]))
                    }
                    if codeAttr.length == 0 {
                        codeAttr.append(NSAttributedString(string: " ", attributes: [
                            .font: metrics.codeRegularFont,
                            .foregroundColor: primaryInk
                        ]))
                    }
                } else {
                    let raw = parent.model.rawLines[row]
                    let display = raw.count > OrbitVirtualCodeModel.maxDisplayLineChars
                        ? String(raw.prefix(OrbitVirtualCodeModel.maxDisplayLineChars)) + "…"
                        : raw
                    codeAttr.append(NSAttributedString(string: display.isEmpty ? " " : display, attributes: [
                        .font: metrics.codeRegularFont,
                        .foregroundColor: primaryInk
                    ]))
                }

                let codeCTLine = CTLineCreateWithAttributedString(codeAttr)
                let codeTextW = CGFloat(CTLineGetTypographicBounds(codeCTLine, nil, nil, nil))
                if codeTextW > chunkMaxCodeW {
                    chunkMaxCodeW = codeTextW
                }

                lines.append(
                    UnwrappedCodeLine(
                        gutterLine: gutterCTLine,
                        gutterTextWidth: gutterTextW,
                        codeLine: codeCTLine,
                        backgroundColor: rowBgColor
                    )
                )
            }

            if chunkMaxCodeW > measuredMaxCodeWidth + 2 {
                measuredMaxCodeWidth = chunkMaxCodeW
                scheduleWidthSyncIfNeeded()
            }

            let data = UnwrappedChunkData(
                lines: lines,
                lineHeight: metrics.lineHeight,
                baselineOffset: metrics.baselineOffset,
                leadingPadding: Self.leadingPadding,
                gutterColumnWidth: gutterColW,
                gutterToCodeGap: Self.gutterToCodeGap,
                gutterHairlineColor: hairlineColor,
                accessibilityLabel: OrbitL10n.fmt("Lines %d to %d", firstLineNo, lastLineNo)
            )
            unwrappedChunkCache.setObject(data, forKey: key)
            return data
        }

        private func cachedReadableInkColor(
            hex: String,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            if let hit = inkColorCache[hex] {
                return hit
            }
            let resolved = Self.readableInkColor(
                hex: hex,
                isDark: isDark,
                primaryFallback: primaryFallback,
                secondaryFallback: secondaryFallback
            )
            if inkColorCache.count >= 256 {
                inkColorCache.removeAll(keepingCapacity: true)
            }
            inkColorCache[hex] = resolved
            return resolved
        }

        private static func linearizeSRGB(_ channel: CGFloat) -> CGFloat {
            if channel <= 0.04045 {
                return channel / 12.92
            }
            let base = Double((channel + 0.055) / 1.055)
            return CGFloat(pow(base, 2.4))
        }

        private static func relativeLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
            0.2126 * linearizeSRGB(r) + 0.7152 * linearizeSRGB(g) + 0.0722 * linearizeSRGB(b)
        }

        /// Enforces WCAG AA >=4.5:1 syntax contrast on both `#F5F6F8` light and `#121318`/`#0A0B0F` dark canvases (I21-08).
        private static func readableInkColor(
            hex: String,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard clean.count == 6, let rgb = UInt64(clean, radix: 16) else {
                return primaryFallback
            }
            let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
            let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
            let b = CGFloat(rgb & 0xFF) / 255.0
            let lum = relativeLuminance(r: r, g: g, b: b)

            if isDark {
                let minDarkLum: CGFloat = 0.24
                if lum >= minDarkLum {
                    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
                }
                if lum < 0.015 {
                    return secondaryFallback
                }
                var lo: CGFloat = 0.0
                var hi: CGFloat = 1.0
                for _ in 0..<12 {
                    let mid = (lo + hi) * 0.5
                    let nr = r + (1.0 - r) * mid
                    let ng = g + (1.0 - g) * mid
                    let nb = b + (1.0 - b) * mid
                    if relativeLuminance(r: nr, g: ng, b: nb) < minDarkLum {
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                return UIColor(
                    red: r + (1.0 - r) * hi,
                    green: g + (1.0 - g) * hi,
                    blue: b + (1.0 - b) * hi,
                    alpha: 1.0
                )
            } else {
                let maxLightLum: CGFloat = 0.165
                if lum > 0.72 {
                    return primaryFallback
                }
                if lum <= maxLightLum {
                    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
                }
                var lo: CGFloat = 0.0
                var hi: CGFloat = 1.0
                for _ in 0..<12 {
                    let mid = (lo + hi) * 0.5
                    if relativeLuminance(r: r * mid, g: g * mid, b: b * mid) > maxLightLum {
                        hi = mid
                    } else {
                        lo = mid
                    }
                }
                return UIColor(red: r * lo, green: g * lo, blue: b * lo, alpha: 1.0)
            }
        }
    }

    private final class UnwrappedCodeLine {
        let gutterLine: CTLine
        let gutterTextWidth: CGFloat
        let codeLine: CTLine
        let backgroundColor: UIColor?

        init(
            gutterLine: CTLine,
            gutterTextWidth: CGFloat,
            codeLine: CTLine,
            backgroundColor: UIColor?
        ) {
            self.gutterLine = gutterLine
            self.gutterTextWidth = gutterTextWidth
            self.codeLine = codeLine
            self.backgroundColor = backgroundColor
        }
    }

    private final class UnwrappedChunkData {
        let lines: [UnwrappedCodeLine]
        let lineHeight: CGFloat
        let baselineOffset: CGFloat
        let leadingPadding: CGFloat
        let gutterColumnWidth: CGFloat
        let gutterToCodeGap: CGFloat
        let gutterHairlineColor: UIColor
        let accessibilityLabel: String

        init(
            lines: [UnwrappedCodeLine],
            lineHeight: CGFloat,
            baselineOffset: CGFloat,
            leadingPadding: CGFloat,
            gutterColumnWidth: CGFloat,
            gutterToCodeGap: CGFloat,
            gutterHairlineColor: UIColor,
            accessibilityLabel: String
        ) {
            self.lines = lines
            self.lineHeight = lineHeight
            self.baselineOffset = baselineOffset
            self.leadingPadding = leadingPadding
            self.gutterColumnWidth = gutterColumnWidth
            self.gutterToCodeGap = gutterToCodeGap
            self.gutterHairlineColor = gutterHairlineColor
            self.accessibilityLabel = accessibilityLabel
        }
    }

    private final class UnwrappedChunkView: UIView {
        private var data: UnwrappedChunkData? = nil
        private var horizontalOffset: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(data: UnwrappedChunkData, horizontalOffset: CGFloat) {
            self.data = data
            self.horizontalOffset = horizontalOffset
            self.accessibilityLabel = data.accessibilityLabel
            setNeedsDisplay()
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            guard abs(horizontalOffset - offset) >= 0.25 else { return }
            horizontalOffset = offset
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let data, !data.lines.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
            let lineHeight = data.lineHeight
            let minRow = max(0, Int(floor(rect.minY / lineHeight)))
            let maxRow = min(data.lines.count - 1, Int(ceil(rect.maxY / lineHeight)))
            guard minRow <= maxRow else { return }

            let gutterRightX = data.leadingPadding + data.gutterColumnWidth - horizontalOffset
            let separatorX = gutterRightX + data.gutterToCodeGap * 0.5
            let codeOriginX = gutterRightX + data.gutterToCodeGap
            let drawGutter = gutterRightX > rect.minX - 4

            for idx in minRow...maxRow {
                let item = data.lines[idx]
                let rowY = CGFloat(idx) * lineHeight
                if let bg = item.backgroundColor {
                    bg.setFill()
                    UIRectFill(CGRect(x: 0, y: rowY, width: bounds.width, height: lineHeight))
                }
                let baselineY = rowY + data.baselineOffset

                if drawGutter {
                    ctx.saveGState()
                    ctx.translateBy(x: gutterRightX - item.gutterTextWidth, y: baselineY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.textPosition = .zero
                    CTLineDraw(item.gutterLine, ctx)
                    ctx.restoreGState()
                }

                ctx.saveGState()
                ctx.translateBy(x: codeOriginX, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(item.codeLine, ctx)
                ctx.restoreGState()
            }

            if separatorX >= rect.minX - 1 && separatorX <= rect.maxX + 1 {
                let pixel = 1.0 / max(contentScaleFactor, 1.0)
                data.gutterHairlineColor.setFill()
                UIRectFill(CGRect(x: separatorX, y: rect.minY, width: pixel, height: rect.height))
            }
        }
    }

    private final class CodeChunkCell: UITableViewCell {
        static let reuseId = "OrbitCodeChunkCell"
        private let unwrappedView = UnwrappedChunkView()

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear

            unwrappedView.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(unwrappedView)

            NSLayoutConstraint.activate([
                unwrappedView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                unwrappedView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                unwrappedView.topAnchor.constraint(equalTo: contentView.topAnchor),
                unwrappedView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(data: UnwrappedChunkData, horizontalOffset: CGFloat) {
            unwrappedView.configure(data: data, horizontalOffset: horizontalOffset)
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            unwrappedView.setHorizontalOffset(offset)
        }
    }

    private final class ChunkLoadingSpinnerCell: UITableViewCell {
        static let reuseId = "OrbitChunkLoadingSpinnerCell"
        private let spinner = UIActivityIndicatorView(style: .medium)

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear

            spinner.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(tintColor: UIColor) {
            spinner.color = tintColor
            spinner.startAnimating()
        }
    }
}

// MARK: - 2D Virtualized Diff Table View for Large (>250-line) Expanded Files

struct OrbitVirtualizedDiffTableView: UIViewRepresentable {
    let path: String
    let lines: [FfiDiffLine]
    let gutterDigits: Int
    let jumpToRow: Int?
    let jumpNonce: UInt64
    let palette: OrbitPalette
    let dynamicTypeSize: DynamicTypeSize
    let onQuoteLine: (FfiDiffLine) -> Void

    static let virtualizationThreshold = 250

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> OrbitHorizontalCodeScrollView {
        let container = OrbitHorizontalCodeScrollView(frame: .zero)
        let table = container.tableView
        let metrics = OrbitCodeTableView.Coordinator.makeFontMetrics(for: dynamicTypeSize)
        table.contentInset = UIEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
        table.estimatedRowHeight = metrics.lineHeight
        table.rowHeight = metrics.lineHeight
        table.register(DiffRowCell.self, forCellReuseIdentifier: DiffRowCell.reuseId)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        container.onHorizontalOffsetChanged = { [weak coordinator = context.coordinator, weak table] offsetX in
            coordinator?.currentHorizontalOffset = offsetX
            guard let table else { return }
            for cell in table.visibleCells {
                if let diffCell = cell as? DiffRowCell {
                    diffCell.setHorizontalOffset(offsetX)
                }
            }
        }
        context.coordinator.syncIfNeeded(container: container, parent: self)
        return container
    }

    func updateUIView(_ uiView: OrbitHorizontalCodeScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncIfNeeded(container: uiView, parent: self)
    }

    static func dismantleUIView(_ uiView: OrbitHorizontalCodeScrollView, coordinator: Coordinator) {
        uiView.onHorizontalOffsetChanged = nil
        uiView.tableView.dataSource = nil
        uiView.tableView.delegate = nil
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var parent: OrbitVirtualizedDiffTableView
        var currentHorizontalOffset: CGFloat = 0

        private var lastPath: String = ""
        private var lastLineCount: Int = -1
        private var lastFirstContent: String = ""
        private var lastPalette: OrbitPalette? = nil
        private var lastMetrics: OrbitCodeTableView.Coordinator.CodeFontMetrics
        private var lastJumpNonce: UInt64 = 0
        private var maxVisualCells: Int = 40

        init(parent: OrbitVirtualizedDiffTableView) {
            self.parent = parent
            self.lastMetrics = OrbitCodeTableView.Coordinator.makeFontMetrics(for: parent.dynamicTypeSize)
            super.init()
        }

        private var gutterColumnWidth: CGFloat {
            ceil(CGFloat(max(2, parent.gutterDigits)) * lastMetrics.gutterDigitAdvance) + 4
        }

        private var desiredContentWidth: CGFloat {
            let gutterTotal = 10 + gutterColumnWidth * 2 + 24
            let codeW = CGFloat(maxVisualCells) * lastMetrics.codeGlyphAdvance
            return min(36_000, gutterTotal + codeW + 36)
        }

        func syncIfNeeded(container: OrbitHorizontalCodeScrollView, parent: OrbitVirtualizedDiffTableView) {
            let nextMetrics = OrbitCodeTableView.Coordinator.makeFontMetrics(for: parent.dynamicTypeSize)
            let metricsChanged = nextMetrics != lastMetrics
            let firstContent = parent.lines.first?.content ?? ""
            let dataChanged = parent.path != lastPath
                || parent.lines.count != lastLineCount
                || firstContent != lastFirstContent
                || lastPalette != parent.palette
                || metricsChanged

            if metricsChanged {
                lastMetrics = nextMetrics
                container.tableView.estimatedRowHeight = nextMetrics.lineHeight
                container.tableView.rowHeight = nextMetrics.lineHeight
            }

            if dataChanged {
                lastPath = parent.path
                lastLineCount = parent.lines.count
                lastFirstContent = firstContent
                lastPalette = parent.palette
                var maxCells = 40
                for line in parent.lines {
                    let c = OrbitVirtualCodeModel.estimatedVisualCells(line.content[...])
                    if c > maxCells { maxCells = c }
                }
                maxVisualCells = maxCells
                container.updateDesiredContentWidth(desiredContentWidth)
                container.tableView.reloadData()
            }

            if parent.jumpNonce != lastJumpNonce {
                lastJumpNonce = parent.jumpNonce
                if let row = parent.jumpToRow, row >= 0, row < parent.lines.count {
                    DispatchQueue.main.async { [weak table = container.tableView] in
                        guard let table,
                              table.numberOfSections > 0,
                              row < table.numberOfRows(inSection: 0) else { return }
                        table.scrollToRow(at: IndexPath(row: row, section: 0), at: .top, animated: true)
                    }
                }
            }
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            parent.lines.count
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: DiffRowCell.reuseId,
                for: indexPath
            ) as? DiffRowCell else {
                return UITableViewCell()
            }
            let line = parent.lines[indexPath.row]
            cell.configure(
                line: line,
                metrics: lastMetrics,
                gutterWidth: gutterColumnWidth,
                palette: parent.palette,
                horizontalOffset: currentHorizontalOffset
            )
            return cell
        }

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: false)
            guard indexPath.row >= 0, indexPath.row < parent.lines.count else { return }
            let line = parent.lines[indexPath.row]
            let canQuote = (line.kind == .added || line.kind == .removed || line.kind == .context)
            if canQuote {
                parent.onQuoteLine(line)
            }
        }
    }

    private final class DiffRowCanvas: UIView {
        private var line: FfiDiffLine? = nil
        private var metrics: OrbitCodeTableView.Coordinator.CodeFontMetrics? = nil
        private var gutterWidth: CGFloat = 28
        private var palette: OrbitPalette? = nil
        private var horizontalOffset: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(
            line: FfiDiffLine,
            metrics: OrbitCodeTableView.Coordinator.CodeFontMetrics,
            gutterWidth: CGFloat,
            palette: OrbitPalette,
            horizontalOffset: CGFloat
        ) {
            self.line = line
            self.metrics = metrics
            self.gutterWidth = gutterWidth
            self.palette = palette
            self.horizontalOffset = horizontalOffset
            let num = (line.newLine ?? line.oldLine).map { " \($0)" } ?? ""
            switch line.kind {
            case .added: self.accessibilityLabel = "+\(num): \(line.content)"
            case .removed: self.accessibilityLabel = "-\(num): \(line.content)"
            case .context: self.accessibilityLabel = "\(num): \(line.content)"
            case .hunkHeader, .meta: self.accessibilityLabel = line.content
            }
            setNeedsDisplay()
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            guard abs(horizontalOffset - offset) >= 0.25 else { return }
            horizontalOffset = offset
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let line, let metrics, let palette, let ctx = UIGraphicsGetCurrentContext() else { return }

            let bgColor: UIColor? = {
                switch line.kind {
                case .added: return UIColor(palette.added.opacity(palette.isDark ? 0.16 : 0.10))
                case .removed: return UIColor(palette.removed.opacity(palette.isDark ? 0.16 : 0.09))
                case .hunkHeader: return UIColor(palette.accentSky.opacity(palette.isDark ? 0.14 : 0.08))
                case .meta: return UIColor(palette.subtleFill.opacity(0.5))
                case .context: return nil
                }
            }()
            if let bgColor {
                bgColor.setFill()
                UIRectFill(bounds)
            }

            let stripeColor: UIColor? = {
                switch line.kind {
                case .added: return UIColor(palette.added.opacity(palette.isDark ? 0.65 : 0.70))
                case .removed: return UIColor(palette.removed.opacity(palette.isDark ? 0.65 : 0.70))
                case .hunkHeader: return UIColor(palette.accentSky.opacity(palette.isDark ? 0.72 : 0.65))
                case .meta, .context: return nil
                }
            }()
            if let stripeColor {
                stripeColor.setFill()
                UIRectFill(CGRect(x: 0, y: 0, width: 2, height: bounds.height))
            }

            let baselineY = metrics.baselineOffset
            if line.kind == .hunkHeader {
                let attr = NSAttributedString(
                    string: line.content,
                    attributes: [
                        .font: metrics.codeBoldFont,
                        .foregroundColor: UIColor(palette.accentSky)
                    ]
                )
                let ct = CTLineCreateWithAttributedString(attr)
                ctx.saveGState()
                ctx.translateBy(x: 12 - horizontalOffset, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(ct, ctx)
                ctx.restoreGState()
                return
            }

            let mutedColor = UIColor(palette.fgMuted)
            let oldRightX = 8 + gutterWidth - horizontalOffset
            let newRightX = oldRightX + 6 + gutterWidth
            if let oldNum = line.oldLine {
                let attr = NSAttributedString(
                    string: String(oldNum),
                    attributes: [.font: metrics.gutterFont, .foregroundColor: mutedColor]
                )
                let ct = CTLineCreateWithAttributedString(attr)
                let w = CGFloat(CTLineGetTypographicBounds(ct, nil, nil, nil))
                ctx.saveGState()
                ctx.translateBy(x: oldRightX - w, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(ct, ctx)
                ctx.restoreGState()
            }
            if let newNum = line.newLine {
                let attr = NSAttributedString(
                    string: String(newNum),
                    attributes: [.font: metrics.gutterFont, .foregroundColor: mutedColor]
                )
                let ct = CTLineCreateWithAttributedString(attr)
                let w = CGFloat(CTLineGetTypographicBounds(ct, nil, nil, nil))
                ctx.saveGState()
                ctx.translateBy(x: newRightX - w, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(ct, ctx)
                ctx.restoreGState()
            }

            let prefix: String
            let prefixColor: UIColor
            switch line.kind {
            case .added:
                prefix = "+"
                prefixColor = UIColor(palette.isDark ? palette.added : Color(hex: "#0B5D40"))
            case .removed:
                prefix = "-"
                prefixColor = UIColor(palette.isDark ? palette.removed : Color(hex: "#9E1F2E"))
            case .context:
                prefix = " "
                prefixColor = mutedColor
            case .hunkHeader, .meta:
                prefix = ""
                prefixColor = mutedColor
            }
            let prefixX = newRightX + 8
            if !prefix.isEmpty {
                let pAttr = NSAttributedString(
                    string: prefix,
                    attributes: [.font: metrics.codeBoldFont, .foregroundColor: prefixColor]
                )
                let ct = CTLineCreateWithAttributedString(pAttr)
                ctx.saveGState()
                ctx.translateBy(x: prefixX, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(ct, ctx)
                ctx.restoreGState()
            }

            let rawText = line.content.count > OrbitVirtualCodeModel.maxDisplayLineChars
                ? String(line.content.prefix(OrbitVirtualCodeModel.maxDisplayLineChars)) + "…"
                : line.content
            let textColor = line.kind == .meta ? mutedColor : UIColor(palette.fgPrimary)
            let cAttr = NSAttributedString(
                string: rawText.isEmpty ? " " : rawText,
                attributes: [.font: metrics.codeRegularFont, .foregroundColor: textColor]
            )
            let ct = CTLineCreateWithAttributedString(cAttr)
            ctx.saveGState()
            ctx.translateBy(x: prefixX + 12, y: baselineY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.textPosition = .zero
            CTLineDraw(ct, ctx)
            ctx.restoreGState()
        }
    }

    private final class DiffRowCell: UITableViewCell {
        static let reuseId = "OrbitVirtualizedDiffRowCell"
        private let canvas = DiffRowCanvas()

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear
            canvas.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(canvas)
            NSLayoutConstraint.activate([
                canvas.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                canvas.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                canvas.topAnchor.constraint(equalTo: contentView.topAnchor),
                canvas.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(
            line: FfiDiffLine,
            metrics: OrbitCodeTableView.Coordinator.CodeFontMetrics,
            gutterWidth: CGFloat,
            palette: OrbitPalette,
            horizontalOffset: CGFloat
        ) {
            canvas.configure(
                line: line,
                metrics: metrics,
                gutterWidth: gutterWidth,
                palette: palette,
                horizontalOffset: horizontalOffset
            )
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            canvas.setHorizontalOffset(offset)
        }
    }
}
