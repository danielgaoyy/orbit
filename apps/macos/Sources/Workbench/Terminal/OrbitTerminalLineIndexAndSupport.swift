import AppKit
import Foundation
import Observation
import OrbitAppleLogic

// MARK: - O(1) Incremental Terminal Line Index (With Batched Region Shift Operations)

public struct OrbitTerminalLineIndex: Equatable, Sendable {
    public private(set) var baseOffset: Int = 0
    private var lineStarts: [Int] = [0]
    private var lineLengths: [Int] = [0]

    public init() {}

    public var trackedLineCount: Int {
        lineLengths.count
    }

    public var totalUtf16Length: Int {
        guard let lastStart = lineStarts.last, let lastLen = lineLengths.last else { return 0 }
        return max(0, (lastStart - baseOffset) + lastLen)
    }

    public func lineRange(at row: Int) -> NSRange? {
        guard row >= 0, row < lineStarts.count else { return nil }
        return NSRange(location: max(0, lineStarts[row] - baseOffset), length: lineLengths[row])
    }

    public func lineIndex(forUtf16Offset offset: Int) -> Int {
        guard !lineStarts.isEmpty else { return 0 }
        let target = baseOffset + max(0, offset)
        var lo = 0
        var hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if lineStarts[mid] <= target {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return lo
    }

    public mutating func reset() {
        baseOffset = 0
        lineStarts = [0]
        lineLengths = [0]
    }

    public mutating func didAppendSingleLine(utf16Length: Int) {
        guard utf16Length > 0 else { return }
        lineLengths[lineLengths.count - 1] += utf16Length
    }

    public mutating func didAppendNewLine() {
        let lastIdx = lineStarts.count - 1
        let nextVirtualStart = lineStarts[lastIdx] + lineLengths[lastIdx] + 1
        lineStarts.append(nextVirtualStart)
        lineLengths.append(0)
    }

    public mutating func didAppendText(_ text: String) {
        guard !text.isEmpty else { return }
        var segLen = 0
        for unit in text.utf16 {
            if unit == 0x000A {
                if segLen > 0 {
                    lineLengths[lineLengths.count - 1] += segLen
                    segLen = 0
                }
                didAppendNewLine()
            } else {
                segLen += 1
            }
        }
        if segLen > 0 {
            lineLengths[lineLengths.count - 1] += segLen
        }
    }

    public mutating func didReplaceInSingleLine(row: Int, oldUtf16Length: Int, newUtf16Length: Int) {
        guard row >= 0, row < lineLengths.count else { return }
        let delta = newUtf16Length - oldUtf16Length
        lineLengths[row] = max(0, lineLengths[row] + delta)
        if delta != 0 && row + 1 < lineStarts.count {
            for idx in (row + 1)..<lineStarts.count {
                lineStarts[idx] += delta
            }
        }
    }

    public mutating func didTruncate(atRow row: Int, keepingUtf16LengthInRow newLen: Int) {
        guard row >= 0, row < lineLengths.count else { return }
        lineLengths[row] = max(0, newLen)
        if row + 1 < lineStarts.count {
            lineStarts.removeSubrange((row + 1)...)
            lineLengths.removeSubrange((row + 1)...)
        }
    }

    /// Resets lines from `fromRow` onward to `lineCount` blank lines while keeping scrollback `0..<fromRow` intact.
    public mutating func didResetTailToBlankLines(fromRow row: Int, lineCount: Int) {
        guard row >= 0, row < lineStarts.count else { return }
        let targetCount = max(1, lineCount)
        let originStart = lineStarts[row]
        if row + 1 < lineStarts.count {
            lineStarts.removeSubrange((row + 1)...)
            lineLengths.removeSubrange((row + 1)...)
        }
        lineLengths[row] = 0
        if targetCount > 1 {
            lineStarts.reserveCapacity(row + targetCount)
            lineLengths.reserveCapacity(row + targetCount)
            for offset in 1..<targetCount {
                lineStarts.append(originStart + offset)
                lineLengths.append(0)
            }
        }
    }

    /// Clears all lines in `topRow...bottomRow` to length 0 in a single pass.
    public mutating func didClearLines(in range: ClosedRange<Int>) {
        guard range.lowerBound >= 0, range.upperBound < lineStarts.count else { return }
        let oldRegionEnd = lineStarts[range.upperBound] + lineLengths[range.upperBound]
        let regionStart = lineStarts[range.lowerBound]
        let blankLineSeparators = range.upperBound - range.lowerBound
        let newRegionEnd = regionStart + blankLineSeparators
        let delta = newRegionEnd - oldRegionEnd

        for row in range {
            lineStarts[row] = regionStart + (row - range.lowerBound)
            lineLengths[row] = 0
        }
        if delta != 0 && range.upperBound + 1 < lineStarts.count {
            for idx in (range.upperBound + 1)..<lineStarts.count {
                lineStarts[idx] += delta
            }
        }
    }

    /// Batched index update for scrolling `topRow...bottomRow` up by `steps` lines (`1 <= steps < bottomRow - topRow + 1`).
    public mutating func didScrollRegionUp(topRow: Int, bottomRow: Int, steps: Int) {
        guard topRow >= 0, bottomRow < lineStarts.count, steps > 0, steps < (bottomRow - topRow + 1) else {
            return
        }
        let deletedUtf16 = lineStarts[topRow + steps] - lineStarts[topRow]
        let netDelta = steps - deletedUtf16

        let keepCount = (bottomRow - topRow + 1) - steps
        for i in 0..<keepCount {
            lineLengths[topRow + i] = lineLengths[topRow + steps + i]
        }
        for i in 0..<steps {
            lineLengths[bottomRow - steps + 1 + i] = 0
        }

        var cursorStart = lineStarts[topRow]
        for row in topRow...bottomRow {
            lineStarts[row] = cursorStart
            cursorStart += lineLengths[row] + 1
        }
        if netDelta != 0 && bottomRow + 1 < lineStarts.count {
            for idx in (bottomRow + 1)..<lineStarts.count {
                lineStarts[idx] += netDelta
            }
        }
    }

    /// Batched index update for scrolling `topRow...bottomRow` down by `steps` lines (`1 <= steps < bottomRow - topRow + 1`).
    public mutating func didScrollRegionDown(topRow: Int, bottomRow: Int, steps: Int) {
        guard topRow >= 0, bottomRow < lineStarts.count, steps > 0, steps < (bottomRow - topRow + 1) else {
            return
        }
        let firstRemovedRow = bottomRow - steps + 1
        let deletedUtf16 = (lineStarts[bottomRow] + lineLengths[bottomRow]) - (lineStarts[firstRemovedRow] - 1)
        let netDelta = steps - deletedUtf16

        let keepCount = (bottomRow - topRow + 1) - steps
        for i in stride(from: keepCount - 1, through: 0, by: -1) {
            lineLengths[topRow + steps + i] = lineLengths[topRow + i]
        }
        for i in 0..<steps {
            lineLengths[topRow + i] = 0
        }

        var cursorStart = lineStarts[topRow]
        for row in topRow...bottomRow {
            lineStarts[row] = cursorStart
            cursorStart += lineLengths[row] + 1
        }
        if netDelta != 0 && bottomRow + 1 < lineStarts.count {
            for idx in (bottomRow + 1)..<lineStarts.count {
                lineStarts[idx] += netDelta
            }
        }
    }

    public mutating func didPopFirstLine() -> Int {
        guard lineStarts.count > 1 else {
            let removed = lineLengths[0]
            lineLengths[0] = 0
            return removed
        }
        let removedUtf16 = lineLengths[0] + 1
        baseOffset += removedUtf16
        lineStarts.removeFirst()
        lineLengths.removeFirst()
        return removedUtf16
    }

    public mutating func didInsertEmptyLineAtTop() {
        baseOffset -= 1
        lineStarts.insert(baseOffset, at: 0)
        lineLengths.insert(0, at: 0)
    }

    /// Inserts an empty line (`"\n"`) immediately before `row` (`0 <= row < trackedLineCount`).
    public mutating func didInsertEmptyLine(atRow row: Int) {
        guard row > 0 else {
            didInsertEmptyLineAtTop()
            return
        }
        guard row < lineStarts.count else {
            didAppendNewLine()
            return
        }
        let insertVirtualStart = lineStarts[row]
        lineStarts.insert(insertVirtualStart, at: row)
        lineLengths.insert(0, at: row)
        for idx in (row + 1)..<lineStarts.count {
            lineStarts[idx] += 1
        }
    }

    /// Deletes the entire line at `row` (including its trailing or preceding newline separator).
    public mutating func didRemoveLine(atRow row: Int) {
        guard row >= 0, row < lineStarts.count else { return }
        if lineStarts.count == 1 {
            lineLengths[0] = 0
            return
        }
        if row == 0 {
            _ = didPopFirstLine()
            return
        }
        let removedDelta = lineLengths[row] + 1
        lineStarts.remove(at: row)
        lineLengths.remove(at: row)
        if row < lineStarts.count {
            for idx in row..<lineStarts.count {
                lineStarts[idx] -= removedDelta
            }
        }
    }

    @discardableResult
    public mutating func didTrimFront(utf16Length: Int) -> Int {
        guard utf16Length > 0 else { return 0 }
        let cutVirtual = baseOffset + utf16Length
        var dropCount = 0
        while dropCount + 1 < lineStarts.count && lineStarts[dropCount + 1] <= cutVirtual {
            dropCount += 1
        }
        if dropCount > 0 {
            lineStarts.removeFirst(dropCount)
            lineLengths.removeFirst(dropCount)
        }
        let oldStart = lineStarts[0]
        let trimmedInFirst = max(0, cutVirtual - oldStart)
        lineStarts[0] = cutVirtual
        lineLengths[0] = max(0, lineLengths[0] - trimmedInFirst)
        baseOffset = cutVirtual
        return dropCount
    }
}

// MARK: - Terminal Backing Abstraction & Apply Effect

public protocol OrbitTerminalTextBacking {
    associatedtype Snapshot
    var utf16Length: Int { get }
    func substring(in range: NSRange) -> String
    mutating func append(_ text: String, style: OrbitTerminalRichStyle)
    mutating func insert(_ text: String, atUtf16Location location: Int, style: OrbitTerminalRichStyle)
    mutating func replaceCharacters(in range: NSRange, with text: String, style: OrbitTerminalRichStyle)
    mutating func deleteCharacters(in range: NSRange)
    mutating func clearAll()
    func safeComposedCutEnd(atUtf16Index index: Int) -> Int
    func makeSnapshot() -> Snapshot
    mutating func restoreSnapshot(_ snapshot: Snapshot)
}

public struct OrbitTerminalPlainBacking: OrbitTerminalTextBacking, Equatable, Sendable {
    public var text: String = ""

    public init(text: String = "") {
        self.text = text
    }

    public var utf16Length: Int {
        (text as NSString).length
    }

    public func substring(in range: NSRange) -> String {
        let ns = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= ns.length else { return "" }
        return ns.substring(with: range)
    }

    public mutating func append(_ chunk: String, style: OrbitTerminalRichStyle) {
        _ = style
        text.append(chunk)
    }

    public mutating func insert(_ chunk: String, atUtf16Location location: Int, style: OrbitTerminalRichStyle) {
        _ = style
        let mutable = NSMutableString(string: text)
        let clamped = min(max(0, location), mutable.length)
        mutable.insert(chunk, at: clamped)
        text = mutable as String
    }

    public mutating func replaceCharacters(in range: NSRange, with chunk: String, style: OrbitTerminalRichStyle) {
        _ = style
        let mutable = NSMutableString(string: text)
        guard range.location >= 0, NSMaxRange(range) <= mutable.length else { return }
        mutable.replaceCharacters(in: range, with: chunk)
        text = mutable as String
    }

    public mutating func deleteCharacters(in range: NSRange) {
        let mutable = NSMutableString(string: text)
        guard range.location >= 0, NSMaxRange(range) <= mutable.length else { return }
        mutable.deleteCharacters(in: range)
        text = mutable as String
    }

    public mutating func clearAll() {
        text.removeAll(keepingCapacity: true)
    }

    public func safeComposedCutEnd(atUtf16Index index: Int) -> Int {
        let ns = text as NSString
        guard ns.length > 0 else { return 0 }
        let clamped = min(max(0, index), ns.length - 1)
        return min(ns.length, NSMaxRange(ns.rangeOfComposedCharacterSequence(at: clamped)))
    }

    public func makeSnapshot() -> String {
        text
    }

    public mutating func restoreSnapshot(_ snapshot: String) {
        text = snapshot
    }
}

public struct OrbitTerminalVt100ApplyEffect: Equatable, Sendable {
    public var didMutateExistingRange: Bool = false
    public var dirtyVirtualRange: Range<Int>? = nil
    public var didResetPrimary: Bool = false
    public var trimmedNewlines: Int = 0

    public init() {}

    mutating func recordDirtyVirtualRange(_ range: Range<Int>) {
        guard range.upperBound > range.lowerBound else { return }
        if let existing = dirtyVirtualRange {
            dirtyVirtualRange = min(existing.lowerBound, range.lowerBound)..<max(existing.upperBound, range.upperBound)
        } else {
            dirtyVirtualRange = range
        }
    }
}

// MARK: - Off-Main-Thread Link Scanner (URLs & Workspace File Paths)

public struct OrbitTerminalLinkMatch: Equatable, Sendable {
    public let range: NSRange
    public let url: URL

    public init(range: NSRange, url: URL) {
        self.range = range
        self.url = url
    }
}

public enum OrbitTerminalLinkScanner {
    private static let urlLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"https?://[^\s<>"'`\)\]]+"#,
        options: [.caseInsensitive]
    )
    private static let filePathLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|[\s(\['"])((?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,10})(?::(\d+)(?::(\d+))?)?"#
    )

    public static func scan(text: String) -> [OrbitTerminalLinkMatch] {
        let nsText = text as NSString
        guard nsText.length >= 4 else { return [] }

        var matches: [OrbitTerminalLinkMatch] = []
        var urlRanges: [NSRange] = []

        if text.contains("://"), let urlRegex = urlLinkRegex {
            let full = NSRange(location: 0, length: nsText.length)
            for match in urlRegex.matches(in: text, options: [], range: full) {
                let raw = nsText.substring(with: match.range)
                if let url = URL(string: raw) {
                    matches.append(OrbitTerminalLinkMatch(range: match.range, url: url))
                    urlRanges.append(match.range)
                }
            }
        }

        if text.contains("/") && text.contains("."), let pathRegex = filePathLinkRegex {
            let full = NSRange(location: 0, length: nsText.length)
            for match in pathRegex.matches(in: text, options: [], range: full) {
                let pathRange = match.range(at: 1)
                guard pathRange.location != NSNotFound, pathRange.length > 0 else { continue }
                if urlRanges.contains(where: { NSIntersectionRange($0, pathRange).length > 0 }) {
                    continue
                }
                let filePath = nsText.substring(with: pathRange)
                var highlightRange = pathRange
                var items = [URLQueryItem(name: "path", value: filePath)]
                if match.range(at: 2).location != NSNotFound {
                    let lineRange = match.range(at: 2)
                    items.append(URLQueryItem(name: "line", value: nsText.substring(with: lineRange)))
                    highlightRange = NSUnionRange(highlightRange, lineRange)
                }
                if match.range(at: 3).location != NSNotFound {
                    let colRange = match.range(at: 3)
                    items.append(URLQueryItem(name: "col", value: nsText.substring(with: colRange)))
                    highlightRange = NSUnionRange(highlightRange, colRange)
                }
                var comps = URLComponents()
                comps.scheme = "orbit-file"
                comps.host = "open"
                comps.queryItems = items
                if let fileUrl = comps.url {
                    matches.append(OrbitTerminalLinkMatch(range: highlightRange, url: fileUrl))
                }
            }
        }

        return matches
    }
}

// MARK: - Visibility-Aware Polling Policy & Split Pane Focus/Ratio Logic

public enum OrbitTerminalPollingPolicy {
    public static let visibleBufferedTimeoutMs: UInt32 = 16
    public static let visibleIdleTimeoutMs: UInt32 = 250
    public static let hiddenBufferedTimeoutMs: UInt32 = 250
    public static let hiddenIdleTimeoutMs: UInt32 = 2_000
    public static let hiddenIdleSleepSeconds: TimeInterval = 1.5

    public static func pollTimeoutMs(isVisible: Bool, hasBufferedOutput: Bool) -> UInt32 {
        if isVisible {
            return hasBufferedOutput ? visibleBufferedTimeoutMs : visibleIdleTimeoutMs
        }
        return hasBufferedOutput ? hiddenBufferedTimeoutMs : hiddenIdleTimeoutMs
    }
}

public enum OrbitTerminalPaneFocusDirection: String, Equatable, Sendable {
    case left
    case right
    case up
    case down
}

public enum OrbitTerminalSplitOrientation: String, Equatable, Sendable {
    case horizontal
    case vertical
}

public enum OrbitTerminalSplitLayoutLogic {
    public static let minRatio: Double = 0.2
    public static let maxRatio: Double = 0.8
    public static let defaultRatio: Double = 0.5

    public static func clampRatio(_ value: Double) -> Double {
        guard value.isFinite else { return defaultRatio }
        return min(max(value, minRatio), maxRatio)
    }

    public static func nextPaneIndex(
        paneCount: Int,
        currentIndex: Int,
        orientation: OrbitTerminalSplitOrientation,
        direction: OrbitTerminalPaneFocusDirection,
        preferredTopIndex: Int = 0
    ) -> Int? {
        guard paneCount > 1, currentIndex >= 0, currentIndex < paneCount else { return nil }
        switch paneCount {
        case 2:
            switch orientation {
            case .horizontal:
                if direction == .right && currentIndex == 0 { return 1 }
                if direction == .left && currentIndex == 1 { return 0 }
                return nil
            case .vertical:
                if direction == .down && currentIndex == 0 { return 1 }
                if direction == .up && currentIndex == 1 { return 0 }
                return nil
            }
        case 3:
            switch (currentIndex, direction) {
            case (0, .right): return 1
            case (1, .left): return 0
            case (0, .down), (1, .down): return 2
            case (2, .up): return (preferredTopIndex == 1) ? 1 : 0
            default: return nil
            }
        default:
            switch (currentIndex, direction) {
            case (0, .right): return 1
            case (0, .down): return 2
            case (1, .left): return 0
            case (1, .down): return 3
            case (2, .right): return 3
            case (2, .up): return 0
            case (3, .left): return 2
            case (3, .up): return 1
            default: return nil
            }
        }
    }
}

// MARK: - Observable Terminal Surface Snapshot

public enum OrbitTerminalStreamStatus: Equatable, Sendable {
    case connecting
    case live
    case disconnected(String?)
}

@MainActor
@Observable
public final class OrbitTerminalSurfaceState {
    public var windowTitle: String = ""
    public var streamStatus: OrbitTerminalStreamStatus = .connecting
    public var oscBlocks: [OrbitOsc133CommandBlock] = []
    public var selectedOscBlockId: Int? = nil
    public var searchMatchCount: Int = 0
    public var searchActiveIndex: Int = 0
    public var searchRegexError: String? = nil
    public var cols: UInt16 = 100
    public var rows: UInt16 = 30
}
