import Foundation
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

        let prevCount = rawLines.count
        let chunkSize = OrbitCodeTableView.Coordinator.chunkSize

        if !endedWithNewline {
            let prevLastIdx = prevCount - 1
            let stitchedSlice = rawLines[prevLastIdx] + chunkText
            let tailSplit = Self.splitLines(stitchedSlice)
            guard !tailSplit.lines.isEmpty else { return rawLines.count }

            rawLines[prevLastIdx] = tailSplit.lines[0]
            let lastPage = prevLastIdx / Self.highlightPageLines
            highlightedPages.remove(lastPage)
            inFlightPages.remove(lastPage)
            highlightedByIndex.removeValue(forKey: prevLastIdx)
            dirtyChunkIndices.insert(prevLastIdx / chunkSize)

            if tailSplit.lines.count > 1 {
                rawLines.append(contentsOf: tailSplit.lines.dropFirst())
            }
            maxLineVisualCells = max(maxLineVisualCells, tailSplit.maxVisualCells)
            endedWithNewline = tailSplit.endedWithNewline
        } else {
            let tailSplit = Self.splitLines(chunkText)
            if !tailSplit.lines.isEmpty {
                rawLines.append(contentsOf: tailSplit.lines)
                dirtyChunkIndices.insert((prevCount - 1) / chunkSize)
                let newLastChunk = (rawLines.count - 1) / chunkSize
                dirtyChunkIndices.insert(newLastChunk)
            }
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
            if raw.utf8.count > Self.maxHighlightLineChars && raw.count > Self.maxHighlightLineChars {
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
