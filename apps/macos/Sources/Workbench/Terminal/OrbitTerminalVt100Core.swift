import Foundation
import OrbitAppleLogic

// MARK: - Pure Testable VT100 Virtual Screen Core (`\r`, EL, ED, CUP, Alt-Screen, DECSTBM, ?1, ?25, ?2004, CJK Width)

struct OrbitTerminalSavedCursor: Equatable, Sendable {
    var row: Int
    var col: Int
}

struct OrbitTerminalPrimarySnapshot<Snapshot> {
    var backingSnapshot: Snapshot
    var lineIndex: OrbitTerminalLineIndex
    var cursorRow: Int
    var cursorCol: Int
    var isCursorAtLineEnd: Bool
    var savedCursor: OrbitTerminalSavedCursor?
    var trimmedLineOffset: Int
}

extension OrbitTerminalPrimarySnapshot: Sendable where Snapshot: Sendable {}

public struct OrbitTerminalVt100Core<Snapshot> {
    public internal(set) var lineIndex = OrbitTerminalLineIndex()
    public internal(set) var cursorRow: Int = 0
    public internal(set) var cursorCol: Int = 0
    public internal(set) var isAlternateScreen: Bool = false
    public internal(set) var isApplicationCursorKeys: Bool = false
    public internal(set) var isBracketedPasteEnabled: Bool = false
    public internal(set) var isCursorVisible: Bool = true
    public internal(set) var trimmedLineOffset: Int = 0
    /// 0-based inclusive scroll region margins relative to `viewportOriginRow` (`nil` = full screen).
    public internal(set) var scrollRegionTop: Int? = nil
    public internal(set) var scrollRegionBottom: Int? = nil

    public var viewportCols: Int
    public var viewportRows: Int {
        didSet {
            if let top = scrollRegionTop, let bottom = scrollRegionBottom {
                if top < 0 || bottom >= viewportRows || top >= bottom {
                    scrollRegionTop = nil
                    scrollRegionBottom = nil
                }
            }
        }
    }
    public let maxUtf16Length: Int
    public let trimmedUtf16Length: Int

    var isCursorAtLineEnd: Bool = true
    var savedCursor: OrbitTerminalSavedCursor? = nil
    var primarySnapshot: OrbitTerminalPrimarySnapshot<Snapshot>? = nil

    public init(
        cols: Int = 100,
        rows: Int = 30,
        maxUtf16Length: Int = 240_000,
        trimmedUtf16Length: Int = 180_000
    ) {
        self.viewportCols = max(1, cols)
        self.viewportRows = max(1, rows)
        self.maxUtf16Length = max(128, maxUtf16Length)
        self.trimmedUtf16Length = min(self.maxUtf16Length, max(64, trimmedUtf16Length))
    }

    public var trackedLineCount: Int {
        lineIndex.trackedLineCount
    }

    var viewportOriginRow: Int {
        isAlternateScreen ? 0 : max(0, lineIndex.trackedLineCount - viewportRows)
    }

    var viewportBottomRow: Int {
        viewportOriginRow + max(0, viewportRows - 1)
    }

    var hasCustomScrollRegion: Bool {
        guard let top = scrollRegionTop, let bottom = scrollRegionBottom else { return false }
        return top >= 0 && bottom > top && (top > 0 || bottom < viewportRows - 1)
    }

    var effectiveScrollTopOffset: Int {
        scrollRegionTop ?? 0
    }

    var effectiveScrollBottomOffset: Int {
        min(max(0, viewportRows - 1), scrollRegionBottom ?? max(0, viewportRows - 1))
    }

    public mutating func resetAll<B: OrbitTerminalTextBacking>(backing: inout B) where B.Snapshot == Snapshot {
        isAlternateScreen = false
        isApplicationCursorKeys = false
        isBracketedPasteEnabled = false
        isCursorVisible = true
        scrollRegionTop = nil
        scrollRegionBottom = nil
        primarySnapshot = nil
        savedCursor = nil
        backing.clearAll()
        lineIndex.reset()
        cursorRow = 0
        cursorCol = 0
        isCursorAtLineEnd = true
        trimmedLineOffset = 0
    }

    public func readLine<B: OrbitTerminalTextBacking>(at bufferRow: Int, in backing: B) -> String? where B.Snapshot == Snapshot {
        guard let range = lineIndex.lineRange(at: bufferRow) else { return nil }
        return backing.substring(in: range)
    }

    public func cursorUtf16Offset<B: OrbitTerminalTextBacking>(in backing: B) -> Int where B.Snapshot == Snapshot {
        if isCursorAtLineEnd {
            return backing.utf16Length
        }
        guard let lineRange = lineIndex.lineRange(at: cursorRow) else {
            return backing.utf16Length
        }
        if cursorCol <= 0 {
            return lineRange.location
        }
        let lineStr = backing.substring(in: lineRange)
        let localUtf16 = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
        return min(backing.utf16Length, lineRange.location + localUtf16)
    }

    public mutating func apply<B: OrbitTerminalTextBacking>(
        _ op: OrbitTerminalOutputOp,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        switch op {
        case let .text(chunk, style):
            applyText(chunk, style: style, backing: &backing, effect: &effect)

        case .horizontalTab:
            applyHorizontalTab(backing: &backing, effect: &effect)

        case .carriageReturn:
            if cursorCol != 0 {
                cursorCol = 0
                isCursorAtLineEnd = false
            }

        case .backspace:
            if cursorCol > 0 {
                cursorCol -= 1
                isCursorAtLineEnd = false
            }

        case .indexDown:
            applyIndexDown(preserveColumn: true, backing: &backing, effect: &effect)

        case let .eraseInLine(mode):
            applyEraseInLine(mode: mode, backing: &backing, effect: &effect)

        case let .eraseInDisplay(mode):
            applyEraseInDisplay(mode: mode, backing: &backing, effect: &effect)

        case let .cursorUp(n):
            let minRow = viewportOriginRow + (cursorRow >= viewportOriginRow + effectiveScrollTopOffset ? effectiveScrollTopOffset : 0)
            cursorRow = max(minRow, cursorRow - max(1, n))
            isCursorAtLineEnd = false

        case let .cursorDown(n):
            let maxRow = viewportOriginRow + (cursorRow <= viewportOriginRow + effectiveScrollBottomOffset ? effectiveScrollBottomOffset : max(0, viewportRows - 1))
            cursorRow = min(maxRow, cursorRow + max(1, n))
            isCursorAtLineEnd = false

        case let .cursorForward(n):
            cursorCol = min(max(0, viewportCols - 1), cursorCol + max(1, n))
            isCursorAtLineEnd = false

        case let .cursorBack(n):
            cursorCol = max(0, cursorCol - max(1, n))
            isCursorAtLineEnd = false

        case let .cursorNextLine(n):
            cursorRow = min(viewportBottomRow, cursorRow + max(1, n))
            cursorCol = 0
            isCursorAtLineEnd = false

        case let .cursorPrevLine(n):
            cursorRow = max(viewportOriginRow, cursorRow - max(1, n))
            cursorCol = 0
            isCursorAtLineEnd = false

        case let .cursorHorizontalAbsolute(col1Based):
            cursorCol = min(max(0, viewportCols - 1), max(0, col1Based - 1))
            isCursorAtLineEnd = false

        case let .cursorVerticalAbsolute(row1Based):
            let relRow = min(max(0, viewportRows - 1), max(0, row1Based - 1))
            cursorRow = viewportOriginRow + relRow
            isCursorAtLineEnd = false

        case let .cursorPosition(row1Based, col1Based):
            let relRow = min(max(0, viewportRows - 1), max(0, row1Based - 1))
            cursorRow = viewportOriginRow + relRow
            cursorCol = min(max(0, viewportCols - 1), max(0, col1Based - 1))
            isCursorAtLineEnd = false

        case let .deleteCharacters(count):
            applyDeleteCharacters(count: max(1, count), backing: &backing, effect: &effect)

        case let .insertCharacters(count):
            applyInsertCharacters(count: max(1, count), backing: &backing, effect: &effect)

        case let .eraseCharacters(count):
            applyEraseCharacters(count: max(1, count), backing: &backing, effect: &effect)

        case let .insertLines(count):
            applyInsertLines(count: max(1, count), backing: &backing, effect: &effect)

        case let .deleteLines(count):
            applyDeleteLines(count: max(1, count), backing: &backing, effect: &effect)

        case let .scrollUp(count):
            scrollRegionUp(
                topRow: viewportOriginRow + effectiveScrollTopOffset,
                bottomRow: viewportOriginRow + effectiveScrollBottomOffset,
                lines: max(1, count),
                backing: &backing,
                effect: &effect
            )

        case let .scrollDown(count):
            scrollRegionDown(
                topRow: viewportOriginRow + effectiveScrollTopOffset,
                bottomRow: viewportOriginRow + effectiveScrollBottomOffset,
                lines: max(1, count),
                backing: &backing,
                effect: &effect
            )

        case let .setScrollRegion(top1Based, bottom1Based):
            let resolvedTop = max(0, (top1Based ?? 1) - 1)
            let resolvedBottom = min(max(0, viewportRows - 1), (bottom1Based ?? viewportRows) - 1)
            if resolvedTop == 0 && resolvedBottom == max(0, viewportRows - 1) {
                scrollRegionTop = nil
                scrollRegionBottom = nil
            } else if resolvedTop < resolvedBottom && resolvedBottom < viewportRows {
                scrollRegionTop = resolvedTop
                scrollRegionBottom = resolvedBottom
            } else {
                scrollRegionTop = nil
                scrollRegionBottom = nil
            }
            // DECSTBM homes the cursor to (1, 1)
            cursorRow = viewportOriginRow
            cursorCol = 0
            isCursorAtLineEnd = false

        case let .setApplicationCursorKeys(enabled):
            isApplicationCursorKeys = enabled

        case let .setBracketedPasteMode(enabled):
            isBracketedPasteEnabled = enabled

        case let .setCursorVisible(visible):
            isCursorVisible = visible

        case .saveCursor:
            savedCursor = OrbitTerminalSavedCursor(row: max(0, cursorRow - viewportOriginRow), col: cursorCol)

        case .restoreCursor:
            if let saved = savedCursor {
                cursorRow = viewportOriginRow + min(max(0, viewportRows - 1), saved.row)
                cursorCol = max(0, saved.col)
                isCursorAtLineEnd = false
            }

        case .reverseIndex:
            let regionTop = viewportOriginRow + effectiveScrollTopOffset
            let regionBottom = viewportOriginRow + effectiveScrollBottomOffset
            if cursorRow == regionTop && (isAlternateScreen || hasCustomScrollRegion) {
                scrollRegionDown(
                    topRow: regionTop,
                    bottomRow: regionBottom,
                    lines: 1,
                    backing: &backing,
                    effect: &effect
                )
            } else if cursorRow > viewportOriginRow {
                cursorRow -= 1
                isCursorAtLineEnd = false
            }

        case .enterAlternateScreen:
            guard !isAlternateScreen else { return }
            primarySnapshot = OrbitTerminalPrimarySnapshot(
                backingSnapshot: backing.makeSnapshot(),
                lineIndex: lineIndex,
                cursorRow: cursorRow,
                cursorCol: cursorCol,
                isCursorAtLineEnd: isCursorAtLineEnd,
                savedCursor: savedCursor,
                trimmedLineOffset: trimmedLineOffset
            )
            isAlternateScreen = true
            scrollRegionTop = nil
            scrollRegionBottom = nil
            backing.clearAll()
            lineIndex.reset()
            cursorRow = 0
            cursorCol = 0
            isCursorAtLineEnd = true
            savedCursor = nil
            effect.didMutateExistingRange = true

        case .exitAlternateScreen:
            guard isAlternateScreen else { return }
            isAlternateScreen = false
            scrollRegionTop = nil
            scrollRegionBottom = nil
            if let saved = primarySnapshot {
                backing.restoreSnapshot(saved.backingSnapshot)
                lineIndex = saved.lineIndex
                cursorRow = saved.cursorRow
                cursorCol = saved.cursorCol
                isCursorAtLineEnd = saved.isCursorAtLineEnd
                savedCursor = saved.savedCursor
                trimmedLineOffset = saved.trimmedLineOffset
                primarySnapshot = nil
            } else {
                backing.clearAll()
                lineIndex.reset()
                cursorRow = 0
                cursorCol = 0
                isCursorAtLineEnd = true
            }
            effect.didMutateExistingRange = true

        case .resetTerminal:
            resetAll(backing: &backing)
            effect.didMutateExistingRange = true
            effect.didResetPrimary = true

        case .osc133, .windowTitle:
            break
        }
    }

    public mutating func trimFrontIfNeeded<B: OrbitTerminalTextBacking>(
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard !isAlternateScreen, backing.utf16Length > maxUtf16Length else { return }
        let rawCut = backing.utf16Length - trimmedUtf16Length
        let trimLength = backing.safeComposedCutEnd(atUtf16Index: rawCut)
        guard trimLength > 0 else { return }
        backing.deleteCharacters(in: NSRange(location: 0, length: trimLength))
        let removedNewlines = lineIndex.didTrimFront(utf16Length: trimLength)
        if removedNewlines > 0 {
            trimmedLineOffset += removedNewlines
            cursorRow = max(0, cursorRow - removedNewlines)
            effect.trimmedNewlines += removedNewlines
        } else if cursorRow == 0 {
            isCursorAtLineEnd = false
        }
    }

    // MARK: - Unicode East Asian / Emoji Display Cell Widths

    public static func cellWidth(of character: Character) -> Int {
        let scalars = character.unicodeScalars
        if scalars.count == 1, let only = scalars.first {
            let v = only.value
            if v < 0x80 {
                return (v < 0x20 || v == 0x7F) ? 0 : 1
            }
            if only.properties.isEmojiPresentation || isEastAsianWideScalar(v) {
                return 2
            }
            let cat = only.properties.generalCategory
            if cat == .nonspacingMark || cat == .enclosingMark || cat == .format {
                return 0
            }
            return 1
        }

        var hasWideOrEmoji = false
        var hasVisibleNonZero = false
        for scalar in scalars {
            let v = scalar.value
            if scalar.properties.isEmojiPresentation
                || v == 0xFE0F
                || v == 0x20E3
                || (v >= 0x1F1E6 && v <= 0x1F1FF)
                || isEastAsianWideScalar(v) {
                hasWideOrEmoji = true
                break
            }
            let cat = scalar.properties.generalCategory
            if cat != .nonspacingMark && cat != .enclosingMark && cat != .format {
                hasVisibleNonZero = true
            }
        }
        if hasWideOrEmoji { return 2 }
        return hasVisibleNonZero ? 1 : 0
    }

    private static func isEastAsianWideScalar(_ v: UInt32) -> Bool {
        switch v {
        case 0x1100...0x115F,
             0x2329...0x232A,
             0x2E80...0x303E,
             0x3041...0x33FF,
             0x3400...0x4DBF,
             0x4E00...0xA4CF,
             0xA960...0xA97C,
             0xAC00...0xD7A3,
             0xF900...0xFAFF,
             0xFE10...0xFE19,
             0xFE30...0xFE6F,
             0xFF00...0xFF60,
             0xFFE0...0xFFE6,
             0x1B000...0x1B2FF,
             0x1F200...0x1F2FF,
             0x20000...0x3FFFD:
            return true
        default:
            return false
        }
    }

    public static func displayWidth(of string: String) -> Int {
        guard !string.isEmpty else { return 0 }
        var isPrintableAscii = true
        for b in string.utf8 {
            if b < 0x20 || b >= 0x7F {
                isPrintableAscii = false
                break
            }
        }
        if isPrintableAscii {
            return string.utf8.count
        }
        var width = 0
        for ch in string {
            width += cellWidth(of: ch)
        }
        return width
    }

    static func utf16Offset(ofCharColumn targetCol: Int, in lineStr: String) -> Int {
        guard targetCol > 0 else { return 0 }
        var col = 0
        var idx = lineStr.startIndex
        while idx < lineStr.endIndex && col < targetCol {
            col += cellWidth(of: lineStr[idx])
            idx = lineStr.index(after: idx)
        }
        return lineStr.utf16.distance(from: lineStr.startIndex, to: idx)
    }
}

extension OrbitTerminalVt100Core: Sendable where Snapshot: Sendable {}

/// Pure, AppKit-free VT100 terminal screen facade for deterministic unit testing.
public struct OrbitTerminalVt100Screen: Sendable {
    private var decoder = OrbitTerminalRichStreamDecoder()
    private var backing = OrbitTerminalPlainBacking()
    private var core: OrbitTerminalVt100Core<String>

    public init(
        cols: Int = 80,
        rows: Int = 24,
        maxUtf16Length: Int = 240_000,
        trimmedUtf16Length: Int = 180_000
    ) {
        self.core = OrbitTerminalVt100Core<String>(
            cols: cols,
            rows: rows,
            maxUtf16Length: maxUtf16Length,
            trimmedUtf16Length: trimmedUtf16Length
        )
    }

    public var text: String { backing.text }
    public var trackedLineCount: Int { core.trackedLineCount }
    public var cursorRow: Int { core.cursorRow }
    public var cursorCol: Int { core.cursorCol }
    public var isAlternateScreen: Bool { core.isAlternateScreen }
    public var isApplicationCursorKeys: Bool { core.isApplicationCursorKeys }
    public var isBracketedPasteEnabled: Bool { core.isBracketedPasteEnabled }
    public var isCursorVisible: Bool { core.isCursorVisible }
    public var trimmedLineOffset: Int { core.trimmedLineOffset }

    public func line(at index: Int) -> String? {
        core.readLine(at: index, in: backing)
    }

    public mutating func feed(_ raw: String) {
        feed(Data(raw.utf8))
    }

    public mutating func feed(_ bytes: Data) {
        let ops = decoder.decode(bytes)
        var effect = OrbitTerminalVt100ApplyEffect()
        for op in ops {
            core.apply(op, backing: &backing, effect: &effect)
        }
        core.trimFrontIfNeeded(backing: &backing, effect: &effect)
    }

    public mutating func reset() {
        decoder.reset()
        core.resetAll(backing: &backing)
    }
}
