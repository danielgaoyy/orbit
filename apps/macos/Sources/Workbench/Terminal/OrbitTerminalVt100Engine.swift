import AppKit
import Foundation
import Observation
import OrbitAppleLogic

// MARK: - Stateful UTF-8 & ANSI Stream Decoder (Chunk-Boundary Safe, Public Test Contract)

/// Decodes arbitrary raw PTY byte chunks without corrupting split multi-byte UTF-8 characters
/// (CJK, emoji, TUI box-drawing) or leaking split CSI/OSC ANSI escape sequences across boundaries.
public struct OrbitTerminalStreamDecoder: Sendable {
    private enum AnsiState: Sendable {
        case normal
        case esc
        case csi
        case osc
        case oscEsc
    }

    private var utf8Carry: [UInt8] = []
    private var ansiState: AnsiState = .normal

    public init() {}

    public mutating func reset() {
        utf8Carry.removeAll(keepingCapacity: true)
        ansiState = .normal
    }

    public mutating func decodeAndStrip(_ bytes: Data) -> String {
        guard !bytes.isEmpty else { return "" }
        let combined: [UInt8]
        if utf8Carry.isEmpty {
            combined = Array(bytes)
        } else {
            var merged = utf8Carry
            merged.reserveCapacity(utf8Carry.count + bytes.count)
            merged.append(contentsOf: bytes)
            utf8Carry.removeAll(keepingCapacity: true)
            combined = merged
        }

        let completeEnd = Self.completeUtf8PrefixCount(in: combined)
        if completeEnd < combined.count {
            utf8Carry.append(contentsOf: combined[completeEnd...])
        }
        guard completeEnd > 0 else { return "" }
        let decoded = String(decoding: combined[0..<completeEnd], as: UTF8.self)
        return stripAnsiStateful(decoded)
    }

    /// Strips ANSI CSI/OSC escape sequences while preserving parser state across chunk boundaries.
    public mutating func stripAnsiStateful(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.utf8.count)
        for s in raw.unicodeScalars {
            let v = s.value
            switch ansiState {
            case .normal:
                if v == 0x1B {
                    ansiState = .esc
                } else if v == 0x0D {
                    continue
                } else {
                    out.unicodeScalars.append(s)
                }
            case .esc:
                if v == 0x5B {
                    ansiState = .csi
                } else if v == 0x5D {
                    ansiState = .osc
                } else {
                    ansiState = .normal
                }
            case .csi:
                if v >= 0x40 && v <= 0x7E {
                    ansiState = .normal
                }
            case .osc:
                if v == 0x07 {
                    ansiState = .normal
                } else if v == 0x1B {
                    ansiState = .oscEsc
                }
            case .oscEsc:
                if v == 0x5C {
                    ansiState = .normal
                } else if v == 0x1B {
                    ansiState = .oscEsc
                } else {
                    ansiState = .osc
                }
            }
        }
        return out
    }

    static func completeUtf8PrefixCount(in bytes: [UInt8]) -> Int {
        let count = bytes.count
        guard count > 0 else { return 0 }
        let last = bytes[count - 1]
        if last < 0x80 {
            return count
        }
        let minIdx = max(0, count - 3)
        var idx = count - 1
        while idx >= minIdx {
            let b = bytes[idx]
            if (b & 0xC0) != 0x80 {
                let expectedLen: Int
                if b >= 0xF0 && b <= 0xF7 {
                    expectedLen = 4
                } else if b >= 0xE0 && b <= 0xEF {
                    expectedLen = 3
                } else if b >= 0xC2 && b <= 0xDF {
                    expectedLen = 2
                } else {
                    return count
                }
                let available = count - idx
                return available < expectedLen ? idx : count
            }
            if idx == minIdx { break }
            idx -= 1
        }
        return count
    }
}

// MARK: - Rich Stateful ANSI SGR + VT100 + DEC Private Modes + OSC 133 Stream Parser

public struct OrbitTerminalRichStyle: Equatable, Hashable, Sendable {
    public var span: OrbitAnsiSpanStyle
    public var reverseVideo: Bool

    public init(span: OrbitAnsiSpanStyle = OrbitAnsiSpanStyle(), reverseVideo: Bool = false) {
        self.span = span
        self.reverseVideo = reverseVideo
    }

    public var isDefault: Bool {
        span.isEmpty && !reverseVideo
    }
}

public enum OrbitTerminalOutputOp: Equatable, Sendable {
    case text(String, OrbitTerminalRichStyle)
    case horizontalTab
    case carriageReturn
    case backspace
    case indexDown
    case eraseInDisplay(Int)
    case eraseInLine(Int)
    case cursorUp(Int)
    case cursorDown(Int)
    case cursorForward(Int)
    case cursorBack(Int)
    case cursorNextLine(Int)
    case cursorPrevLine(Int)
    case cursorHorizontalAbsolute(Int)
    case cursorVerticalAbsolute(Int)
    case cursorPosition(row: Int, col: Int)
    case deleteCharacters(Int)
    case insertCharacters(Int)
    case eraseCharacters(Int)
    case insertLines(Int)
    case deleteLines(Int)
    case scrollUp(Int)
    case scrollDown(Int)
    case setScrollRegion(top: Int?, bottom: Int?)
    case setApplicationCursorKeys(Bool)
    case setBracketedPasteMode(Bool)
    case setCursorVisible(Bool)
    case saveCursor
    case restoreCursor
    case reverseIndex
    case enterAlternateScreen
    case exitAlternateScreen
    case resetTerminal
    case osc133(String)
    case windowTitle(String)
}

public struct OrbitTerminalRichStreamDecoder: Sendable {
    private enum ParseState: Sendable {
        case normal
        case esc
        case csi
        case osc
        case oscEsc
        case dcsString
        case dcsStringEsc
        case charsetDesignate
    }

    private static let xtermCube: [UInt8] = [0, 95, 135, 175, 215, 255]

    private var utf8Carry: [UInt8] = []
    private var state: ParseState = .normal
    private var paramBuf: String = ""
    private var oscBuf: String = ""
    private var currentStyle = OrbitTerminalRichStyle()

    public init() {}

    public mutating func reset() {
        utf8Carry.removeAll(keepingCapacity: true)
        state = .normal
        paramBuf.removeAll(keepingCapacity: true)
        oscBuf.removeAll(keepingCapacity: true)
        currentStyle = OrbitTerminalRichStyle()
    }

    public mutating func decode(_ bytes: Data) -> [OrbitTerminalOutputOp] {
        guard !bytes.isEmpty else { return [] }
        let combined: [UInt8]
        if utf8Carry.isEmpty {
            combined = Array(bytes)
        } else {
            var merged = utf8Carry
            merged.reserveCapacity(utf8Carry.count + bytes.count)
            merged.append(contentsOf: bytes)
            utf8Carry.removeAll(keepingCapacity: true)
            combined = merged
        }

        let completeEnd = OrbitTerminalStreamDecoder.completeUtf8PrefixCount(in: combined)
        if completeEnd < combined.count {
            utf8Carry.append(contentsOf: combined[completeEnd...])
        }
        guard completeEnd > 0 else { return "" .isEmpty ? [] : [] }
        let decoded = String(decoding: combined[0..<completeEnd], as: UTF8.self)
        return parseString(decoded)
    }

    public mutating func decode(_ string: String) -> [OrbitTerminalOutputOp] {
        guard !string.isEmpty else { return [] }
        return decode(Data(string.utf8))
    }

    private mutating func parseString(_ raw: String) -> [OrbitTerminalOutputOp] {
        var ops: [OrbitTerminalOutputOp] = []
        var textAccum = ""
        textAccum.reserveCapacity(min(raw.utf8.count, 4096))

        func flushText() {
            guard !textAccum.isEmpty else { return }
            ops.append(.text(textAccum, currentStyle))
            textAccum.removeAll(keepingCapacity: true)
        }

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            switch state {
            case .normal:
                switch v {
                case 0x1B: // ESC
                    flushText()
                    state = .esc
                case 0x09: // HT: 8-column horizontal tab stop
                    flushText()
                    ops.append(.horizontalTab)
                case 0x0D: // CR: move cursor to col 0
                    flushText()
                    ops.append(.carriageReturn)
                case 0x08: // BS: move cursor back 1 column
                    flushText()
                    ops.append(.backspace)
                case 0x07: // BEL
                    continue
                case 0x00...0x06, 0x0B, 0x0C, 0x0E...0x1A, 0x1C...0x1F:
                    continue
                default:
                    textAccum.unicodeScalars.append(scalar)
                }

            case .esc:
                switch v {
                case 0x5B: // '[' CSI
                    paramBuf.removeAll(keepingCapacity: true)
                    state = .csi
                case 0x5D: // ']' OSC
                    oscBuf.removeAll(keepingCapacity: true)
                    state = .osc
                case 0x50, 0x58, 0x5E, 0x5F: // DCS, SOS, PM, APC
                    state = .dcsString
                case 0x28, 0x29, 0x2A, 0x2B: // Charset designate
                    state = .charsetDesignate
                case 0x37: // ESC 7 -> DECSC save cursor
                    ops.append(.saveCursor)
                    state = .normal
                case 0x38: // ESC 8 -> DECRC restore cursor
                    ops.append(.restoreCursor)
                    state = .normal
                case 0x44: // ESC D -> IND index down (respects DECSTBM scroll region)
                    ops.append(.indexDown)
                    state = .normal
                case 0x45: // ESC E -> NEL next line
                    ops.append(.carriageReturn)
                    ops.append(.indexDown)
                    state = .normal
                case 0x4D: // ESC M -> RI reverse index (respects DECSTBM scroll region)
                    ops.append(.reverseIndex)
                    state = .normal
                case 0x63: // ESC c -> RIS full terminal reset
                    currentStyle = OrbitTerminalRichStyle()
                    ops.append(.resetTerminal)
                    state = .normal
                default:
                    state = .normal
                }

            case .charsetDesignate:
                state = .normal

            case .csi:
                if v >= 0x40 && v <= 0x7E {
                    handleCsi(finalByte: v, params: paramBuf, ops: &ops)
                    paramBuf.removeAll(keepingCapacity: true)
                    state = .normal
                } else if paramBuf.utf8.count < 256 {
                    paramBuf.unicodeScalars.append(scalar)
                }

            case .osc:
                if v == 0x07 {
                    handleOsc(oscBuf, ops: &ops)
                    oscBuf.removeAll(keepingCapacity: true)
                    state = .normal
                } else if v == 0x1B {
                    state = .oscEsc
                } else if oscBuf.utf8.count < 4096 {
                    oscBuf.unicodeScalars.append(scalar)
                }

            case .oscEsc:
                if v == 0x5C {
                    handleOsc(oscBuf, ops: &ops)
                    oscBuf.removeAll(keepingCapacity: true)
                    state = .normal
                } else if v == 0x1B {
                    state = .oscEsc
                } else {
                    if oscBuf.utf8.count < 4096 {
                        oscBuf.unicodeScalars.append(scalar)
                    }
                    state = .osc
                }

            case .dcsString:
                if v == 0x07 {
                    state = .normal
                } else if v == 0x1B {
                    state = .dcsStringEsc
                }

            case .dcsStringEsc:
                if v == 0x5C {
                    state = .normal
                } else if v == 0x1B {
                    state = .dcsStringEsc
                } else {
                    state = .dcsString
                }
            }
        }

        flushText()
        return ops
    }

    private mutating func handleCsi(finalByte: UInt32, params: String, ops: inout [OrbitTerminalOutputOp]) {
        let trimmed = params.trimmingCharacters(in: .whitespacesAndNewlines)

        // DEC Private Mode Set/Reset (`CSI ? ... h` / `CSI ? ... l`)
        if trimmed.hasPrefix("?") {
            let modeBody = String(trimmed.dropFirst())
            if finalByte == 0x68 || finalByte == 0x6C { // 'h' or 'l'
                let isSet = (finalByte == 0x68)
                for token in modeBody.split(separator: ";") {
                    guard let mode = Int(token) else { continue }
                    switch mode {
                    case 1: // DECCKM — Application Cursor Keys
                        ops.append(.setApplicationCursorKeys(isSet))
                    case 25: // DECTCEM — Text Cursor Enable Mode
                        ops.append(.setCursorVisible(isSet))
                    case 1049, 1047, 47:
                        ops.append(isSet ? .enterAlternateScreen : .exitAlternateScreen)
                    case 1048:
                        ops.append(isSet ? .saveCursor : .restoreCursor)
                    case 2004: // xterm Bracketed Paste Mode
                        ops.append(.setBracketedPasteMode(isSet))
                    default:
                        break
                    }
                }
            }
            return
        }

        if let first = trimmed.unicodeScalars.first,
           first == ">" || first == "<" || first == "=" || first == "!" {
            return
        }

        switch finalByte {
        case 0x6D: // 'm' SGR
            applySgr(trimmed)
        case 0x4A: // 'J' ED
            let mode = parseSingleCsiInt(trimmed, defaultValue: 0)
            ops.append(.eraseInDisplay(mode))
        case 0x4B: // 'K' EL
            let mode = parseSingleCsiInt(trimmed, defaultValue: 0)
            ops.append(.eraseInLine(mode))
        case 0x48, 0x66: // 'H' / 'f' CUP / HVP (1-based row;col)
            let parts = trimmed.split(separator: ";", omittingEmptySubsequences: false)
            let row = max(1, parts.first.flatMap { Int($0) } ?? 1)
            let col = max(1, (parts.count > 1 ? Int(parts[1]) : nil) ?? 1)
            ops.append(.cursorPosition(row: row, col: col))
        case 0x41: // 'A' CUU
            ops.append(.cursorUp(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x42: // 'B' CUD
            ops.append(.cursorDown(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x43: // 'C' CUF
            ops.append(.cursorForward(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x44: // 'D' CUB
            ops.append(.cursorBack(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x45: // 'E' CNL
            ops.append(.cursorNextLine(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x46: // 'F' CPL
            ops.append(.cursorPrevLine(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x47: // 'G' CHA
            ops.append(.cursorHorizontalAbsolute(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x64: // 'd' VPA
            ops.append(.cursorVerticalAbsolute(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x4C: // 'L' IL (Insert Lines)
            ops.append(.insertLines(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x4D: // 'M' DL (Delete Lines)
            ops.append(.deleteLines(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x50: // 'P' DCH (Delete Characters)
            ops.append(.deleteCharacters(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x40: // '@' ICH (Insert Blank Characters)
            ops.append(.insertCharacters(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x53: // 'S' SU (Scroll Up)
            ops.append(.scrollUp(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x54: // 'T' SD (Scroll Down)
            ops.append(.scrollDown(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x58: // 'X' ECH (Erase Characters)
            ops.append(.eraseCharacters(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x72: // 'r' DECSTBM (Set Top and Bottom Margins, 1-based)
            if trimmed.isEmpty {
                ops.append(.setScrollRegion(top: nil, bottom: nil))
            } else {
                let parts = trimmed.split(separator: ";", omittingEmptySubsequences: false)
                let top = parts.first.flatMap { Int($0) }
                let bottom = parts.count > 1 ? Int(parts[1]) : nil
                ops.append(.setScrollRegion(top: top, bottom: bottom))
            }
        case 0x73: // 's' SCOSC
            if trimmed.isEmpty {
                ops.append(.saveCursor)
            }
        case 0x75: // 'u' SCORC
            if trimmed.isEmpty {
                ops.append(.restoreCursor)
            }
        default:
            break
        }
    }

    private func parseSingleCsiInt(_ raw: String, defaultValue: Int) -> Int {
        guard !raw.isEmpty else { return defaultValue }
        let first = raw.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
        if let first, !first.isEmpty, let value = Int(first) {
            return value
        }
        return defaultValue
    }

    private mutating func handleOsc(_ raw: String, ops: inout [OrbitTerminalOutputOp]) {
        guard let semiIdx = raw.firstIndex(of: ";") else { return }
        let code = raw[..<semiIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = String(raw[raw.index(after: semiIdx)...])
        if code == "133" {
            ops.append(.osc133(payload))
        } else if code == "0" || code == "2" {
            let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                ops.append(.windowTitle(trimmed))
            }
        }
    }

    private mutating func applySgr(_ paramsRaw: String) {
        if paramsRaw.isEmpty {
            currentStyle = OrbitTerminalRichStyle()
            return
        }
        let normalized = paramsRaw.replacingOccurrences(of: ":", with: ";")
        let parts = normalized.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var i = 0
        while i < parts.count {
            let part = parts[i]
            let code: Int
            if part.isEmpty {
                code = 0
            } else if let parsed = Int(part) {
                code = parsed
            } else {
                i += 1
                continue
            }

            switch code {
            case 0:
                currentStyle = OrbitTerminalRichStyle()
            case 1:
                currentStyle.span.bold = true
            case 2:
                currentStyle.span.dim = true
            case 3:
                currentStyle.span.italic = true
            case 4:
                currentStyle.span.underline = true
            case 7:
                currentStyle.reverseVideo = true
            case 9:
                currentStyle.span.strike = true
            case 22:
                currentStyle.span.bold = false
                currentStyle.span.dim = false
            case 23:
                currentStyle.span.italic = false
            case 24:
                currentStyle.span.underline = false
            case 27:
                currentStyle.reverseVideo = false
            case 29:
                currentStyle.span.strike = false
            case 30...37:
                currentStyle.span.fg = .standard16(code - 30)
            case 39:
                currentStyle.span.fg = nil
            case 40...47:
                currentStyle.span.bg = .standard16(code - 40)
            case 49:
                currentStyle.span.bg = nil
            case 90...97:
                currentStyle.span.fg = .standard16(code - 90 + 8)
            case 100...107:
                currentStyle.span.bg = .standard16(code - 100 + 8)
            case 38, 48:
                let isFg = code == 38
                if i + 1 < parts.count, let mode = Int(parts[i + 1]) {
                    if mode == 5, i + 2 < parts.count, let idx = Int(parts[i + 2]) {
                        if let color = xterm256ToColor(idx) {
                            if isFg { currentStyle.span.fg = color } else { currentStyle.span.bg = color }
                        }
                        i += 2
                    } else if mode == 2 {
                        let offset = (i + 5 < parts.count && parts[i + 2].isEmpty) ? 1 : 0
                        if i + 4 + offset < parts.count {
                            let r = UInt8(clamping: max(0, min(255, Int(parts[i + 2 + offset]) ?? 0)))
                            let g = UInt8(clamping: max(0, min(255, Int(parts[i + 3 + offset]) ?? 0)))
                            let b = UInt8(clamping: max(0, min(255, Int(parts[i + 4 + offset]) ?? 0)))
                            let rgb = OrbitAnsiColor.rgb(r: r, g: g, b: b)
                            if isFg { currentStyle.span.fg = rgb } else { currentStyle.span.bg = rgb }
                            i += 4 + offset
                        }
                    }
                }
            default:
                break
            }
            i += 1
        }
    }

    private func xterm256ToColor(_ code: Int) -> OrbitAnsiColor? {
        guard (0...255).contains(code) else { return nil }
        if code < 16 { return .standard16(code) }
        if code < 232 {
            let idx = code - 16
            let r = Self.xtermCube[idx / 36]
            let g = Self.xtermCube[(idx % 36) / 6]
            let b = Self.xtermCube[idx % 6]
            return .rgb(r: r, g: g, b: b)
        }
        let gray = UInt8(clamping: 8 + (code - 232) * 10)
        return .rgb(r: gray, g: gray, b: gray)
    }
}

// MARK: - O(1) Incremental Terminal Line Index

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

// MARK: - Pure Testable VT100 Virtual Screen Engine (`\r`, EL, ED, CUP, Alt-Screen, DECSTBM, ?1, ?25, ?2004, 8-col Tabs)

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

private struct OrbitTerminalSavedCursor: Equatable, Sendable {
    var row: Int
    var col: Int
}

private struct OrbitTerminalPrimarySnapshot<Snapshot> {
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
    public private(set) var lineIndex = OrbitTerminalLineIndex()
    public private(set) var cursorRow: Int = 0
    public private(set) var cursorCol: Int = 0
    public private(set) var isAlternateScreen: Bool = false
    public private(set) var isApplicationCursorKeys: Bool = false
    public private(set) var isBracketedPasteEnabled: Bool = false
    public private(set) var isCursorVisible: Bool = true
    public private(set) var trimmedLineOffset: Int = 0
    /// 0-based inclusive scroll region margins relative to `viewportOriginRow` (`nil` = full screen).
    public private(set) var scrollRegionTop: Int? = nil
    public private(set) var scrollRegionBottom: Int? = nil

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

    private var isCursorAtLineEnd: Bool = true
    private var savedCursor: OrbitTerminalSavedCursor? = nil
    private var primarySnapshot: OrbitTerminalPrimarySnapshot<Snapshot>? = nil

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

    private var viewportOriginRow: Int {
        isAlternateScreen ? 0 : max(0, lineIndex.trackedLineCount - viewportRows)
    }

    private var viewportBottomRow: Int {
        viewportOriginRow + max(0, viewportRows - 1)
    }

    private var hasCustomScrollRegion: Bool {
        guard let top = scrollRegionTop, let bottom = scrollRegionBottom else { return false }
        return top >= 0 && bottom > top && (top > 0 || bottom < viewportRows - 1)
    }

    private var effectiveScrollTopOffset: Int {
        scrollRegionTop ?? 0
    }

    private var effectiveScrollBottomOffset: Int {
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
            let nextTabStop = min(max(0, viewportCols - 1), ((cursorCol / 8) + 1) * 8)
            cursorCol = nextTabStop
            isCursorAtLineEnd = false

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

    // MARK: - Private VT100 Helpers

    private mutating func applyText<B: OrbitTerminalTextBacking>(
        _ chunk: String,
        style: OrbitTerminalRichStyle,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard !chunk.isEmpty else { return }

        // O(chunk) fast path when streaming sequentially at the end of the primary buffer with no custom scroll region.
        if !isAlternateScreen
            && !hasCustomScrollRegion
            && isCursorAtLineEnd
            && cursorRow == lineIndex.trackedLineCount - 1
        {
            let startVirtual = lineIndex.baseOffset + backing.utf16Length
            backing.append(chunk, style: style)
            lineIndex.didAppendText(chunk)
            cursorRow = lineIndex.trackedLineCount - 1
            if let lastNl = chunk.lastIndex(of: "\n") {
                cursorCol = chunk[chunk.index(after: lastNl)...].count
            } else {
                cursorCol += chunk.count
            }
            let endVirtual = lineIndex.baseOffset + backing.utf16Length
            effect.recordDirtyVirtualRange(startVirtual..<endVirtual)
            return
        }

        let segments = chunk.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, sub) in segments.enumerated() {
            if !sub.isEmpty {
                writeSingleLineSegment(String(sub), style: style, backing: &backing, effect: &effect)
            }
            if idx + 1 < segments.count {
                applyNewline(backing: &backing, effect: &effect)
            }
        }
    }

    private mutating func ensureLineExists<B: OrbitTerminalTextBacking>(
        _ targetRow: Int,
        backing: inout B
    ) where B.Snapshot == Snapshot {
        while lineIndex.trackedLineCount <= targetRow {
            backing.append("\n", style: OrbitTerminalRichStyle())
            lineIndex.didAppendNewLine()
        }
    }

    private mutating func applyIndexDown<B: OrbitTerminalTextBacking>(
        preserveColumn: Bool,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let regionTop = viewportOriginRow + effectiveScrollTopOffset
        let regionBottom = viewportOriginRow + effectiveScrollBottomOffset

        if (isAlternateScreen || hasCustomScrollRegion) && cursorRow == regionBottom {
            scrollRegionUp(
                topRow: regionTop,
                bottomRow: regionBottom,
                lines: 1,
                backing: &backing,
                effect: &effect
            )
            if !preserveColumn {
                cursorCol = 0
            }
            isCursorAtLineEnd = false
            return
        }

        if cursorRow + 1 < lineIndex.trackedLineCount {
            cursorRow += 1
            if !preserveColumn {
                cursorCol = 0
            }
            isCursorAtLineEnd = false
            return
        }

        ensureLineExists(cursorRow, backing: &backing)
        backing.append("\n", style: OrbitTerminalRichStyle())
        lineIndex.didAppendNewLine()
        cursorRow = lineIndex.trackedLineCount - 1
        if !preserveColumn {
            cursorCol = 0
        }
        isCursorAtLineEnd = (cursorCol == 0)
    }

    private mutating func applyNewline<B: OrbitTerminalTextBacking>(
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        applyIndexDown(preserveColumn: false, backing: &backing, effect: &effect)
    }

    private mutating func insertBlankLineInBuffer<B: OrbitTerminalTextBacking>(
        atRow row: Int,
        backing: inout B
    ) where B.Snapshot == Snapshot {
        if row <= 0 {
            backing.insert("\n", atUtf16Location: 0, style: OrbitTerminalRichStyle())
            lineIndex.didInsertEmptyLineAtTop()
            return
        }
        ensureLineExists(row - 1, backing: &backing)
        if row >= lineIndex.trackedLineCount {
            backing.append("\n", style: OrbitTerminalRichStyle())
            lineIndex.didAppendNewLine()
            return
        }
        if let targetRange = lineIndex.lineRange(at: row) {
            backing.insert("\n", atUtf16Location: targetRange.location, style: OrbitTerminalRichStyle())
            lineIndex.didInsertEmptyLine(atRow: row)
        }
    }

    private mutating func removeLineFromBuffer<B: OrbitTerminalTextBacking>(
        atRow row: Int,
        backing: inout B
    ) where B.Snapshot == Snapshot {
        guard row >= 0, row < lineIndex.trackedLineCount,
              let range = lineIndex.lineRange(at: row) else {
            return
        }
        if lineIndex.trackedLineCount == 1 {
            if range.length > 0 {
                backing.deleteCharacters(in: range)
            }
            lineIndex.didRemoveLine(atRow: 0)
            return
        }
        if row == 0 {
            let deleteLen = min(backing.utf16Length, range.length + 1)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: 0, length: deleteLen))
            }
            lineIndex.didRemoveLine(atRow: 0)
        } else if row < lineIndex.trackedLineCount - 1 {
            let deleteLen = min(backing.utf16Length - range.location, range.length + 1)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: range.location, length: deleteLen))
            }
            lineIndex.didRemoveLine(atRow: row)
        } else {
            // Last line: also delete the preceding '\n'
            let deleteStart = max(0, range.location - 1)
            let deleteLen = min(backing.utf16Length - deleteStart, range.length + 1)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: deleteStart, length: deleteLen))
            }
            lineIndex.didRemoveLine(atRow: row)
        }
    }

    private mutating func scrollRegionUp<B: OrbitTerminalTextBacking>(
        topRow: Int,
        bottomRow: Int,
        lines: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard bottomRow >= topRow, topRow >= 0 else { return }
        ensureLineExists(bottomRow, backing: &backing)
        let steps = min(lines, bottomRow - topRow + 1)
        for _ in 0..<steps {
            removeLineFromBuffer(atRow: topRow, backing: &backing)
            insertBlankLineInBuffer(atRow: bottomRow, backing: &backing)
        }
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    private mutating func scrollRegionDown<B: OrbitTerminalTextBacking>(
        topRow: Int,
        bottomRow: Int,
        lines: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard bottomRow >= topRow, topRow >= 0 else { return }
        ensureLineExists(bottomRow, backing: &backing)
        let steps = min(lines, bottomRow - topRow + 1)
        for _ in 0..<steps {
            removeLineFromBuffer(atRow: bottomRow, backing: &backing)
            insertBlankLineInBuffer(atRow: topRow, backing: &backing)
        }
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    private mutating func applyInsertLines<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let regionTop = viewportOriginRow + effectiveScrollTopOffset
        let regionBottom = viewportOriginRow + effectiveScrollBottomOffset
        guard cursorRow >= regionTop, cursorRow <= regionBottom else { return }
        scrollRegionDown(
            topRow: cursorRow,
            bottomRow: regionBottom,
            lines: count,
            backing: &backing,
            effect: &effect
        )
    }

    private mutating func applyDeleteLines<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        let regionTop = viewportOriginRow + effectiveScrollTopOffset
        let regionBottom = viewportOriginRow + effectiveScrollBottomOffset
        guard cursorRow >= regionTop, cursorRow <= regionBottom else { return }
        scrollRegionUp(
            topRow: cursorRow,
            bottomRow: regionBottom,
            lines: count,
            backing: &backing,
            effect: &effect
        )
    }

    private mutating func writeSingleLineSegment<B: OrbitTerminalTextBacking>(
        _ segment: String,
        style: OrbitTerminalRichStyle,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        ensureLineExists(cursorRow, backing: &backing)
        guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }

        if lineRange.length == 0 && cursorCol == 0 && cursorRow == lineIndex.trackedLineCount - 1 {
            let startVirtual = lineIndex.baseOffset + backing.utf16Length
            backing.append(segment, style: style)
            lineIndex.didAppendSingleLine(utf16Length: segment.utf16.count)
            cursorCol = segment.count
            isCursorAtLineEnd = true
            effect.recordDirtyVirtualRange(startVirtual..<(lineIndex.baseOffset + backing.utf16Length))
            return
        }

        let lineStr = backing.substring(in: lineRange)
        let writeChars = segment.count
        let segmentUtf16 = segment.utf16.count
        let plan = Self.overwritePlan(in: lineStr, startCharCol: cursorCol, writeCharCount: writeChars)

        var currentLineEndLocation = lineRange.location + lineRange.length
        if plan.padSpaces > 0 {
            let spaces = String(repeating: " ", count: plan.padSpaces)
            backing.insert(spaces, atUtf16Location: currentLineEndLocation, style: OrbitTerminalRichStyle())
            lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: 0, newUtf16Length: plan.padSpaces)
            currentLineEndLocation += plan.padSpaces
        }

        let targetLoc = lineRange.location + plan.localReplaceRange.location + plan.padSpaces
        let replaceRange = NSRange(location: targetLoc, length: plan.localReplaceRange.length)
        if replaceRange.length > 0 {
            backing.replaceCharacters(in: replaceRange, with: segment, style: style)
            effect.didMutateExistingRange = true
        } else {
            backing.insert(segment, atUtf16Location: targetLoc, style: style)
            if cursorRow < lineIndex.trackedLineCount - 1 {
                effect.didMutateExistingRange = true
            }
        }
        lineIndex.didReplaceInSingleLine(
            row: cursorRow,
            oldUtf16Length: replaceRange.length,
            newUtf16Length: segmentUtf16
        )

        let virtualStart = lineIndex.baseOffset + targetLoc
        effect.recordDirtyVirtualRange(virtualStart..<(virtualStart + segmentUtf16))

        cursorCol += writeChars
        isCursorAtLineEnd = (cursorRow == lineIndex.trackedLineCount - 1) && (cursorCol >= plan.newLineCharCount)
    }

    private mutating func applyEraseInLine<B: OrbitTerminalTextBacking>(
        mode: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard let lineRange = lineIndex.lineRange(at: cursorRow), lineRange.length > 0 else { return }
        switch mode {
        case 0:
            let lineStr = backing.substring(in: lineRange)
            let localUtf16Start = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
            let deleteLen = max(0, lineRange.length - localUtf16Start)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: lineRange.location + localUtf16Start, length: deleteLen))
                lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: deleteLen, newUtf16Length: 0)
                effect.didMutateExistingRange = true
            }
            if cursorRow == lineIndex.trackedLineCount - 1 {
                let remainingChars = lineStr.count >= cursorCol ? cursorCol : lineStr.count
                isCursorAtLineEnd = (cursorCol == remainingChars)
            }

        case 1:
            let lineStr = backing.substring(in: lineRange)
            let eraseChars = min(lineStr.count, cursorCol + 1)
            guard eraseChars > 0 else { return }
            let localUtf16End = Self.utf16Offset(ofCharColumn: eraseChars, in: lineStr)
            let spaces = String(repeating: " ", count: eraseChars)
            backing.replaceCharacters(
                in: NSRange(location: lineRange.location, length: localUtf16End),
                with: spaces,
                style: OrbitTerminalRichStyle()
            )
            lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: localUtf16End, newUtf16Length: eraseChars)
            isCursorAtLineEnd = false
            effect.didMutateExistingRange = true

        case 2:
            backing.deleteCharacters(in: lineRange)
            lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: lineRange.length, newUtf16Length: 0)
            isCursorAtLineEnd = (cursorRow == lineIndex.trackedLineCount - 1 && cursorCol == 0)
            effect.didMutateExistingRange = true

        default:
            break
        }
    }

    private mutating func applyEraseInDisplay<B: OrbitTerminalTextBacking>(
        mode: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        switch mode {
        case 0:
            guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }
            let lineStr = backing.substring(in: lineRange)
            let localUtf16Start = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
            let deleteStart = lineRange.location + localUtf16Start
            let deleteLen = max(0, backing.utf16Length - deleteStart)
            if deleteLen > 0 {
                backing.deleteCharacters(in: NSRange(location: deleteStart, length: deleteLen))
                lineIndex.didTruncate(atRow: cursorRow, keepingUtf16LengthInRow: localUtf16Start)
                effect.didMutateExistingRange = true
            }
            isCursorAtLineEnd = (cursorCol <= lineStr.count)

        case 1:
            let origin = viewportOriginRow
            let upper = min(cursorRow, lineIndex.trackedLineCount)
            if origin < upper {
                for r in origin..<upper {
                    if let range = lineIndex.lineRange(at: r), range.length > 0 {
                        backing.deleteCharacters(in: range)
                        lineIndex.didReplaceInSingleLine(row: r, oldUtf16Length: range.length, newUtf16Length: 0)
                        effect.didMutateExistingRange = true
                    }
                }
            }
            if cursorRow < lineIndex.trackedLineCount {
                applyEraseInLine(mode: 1, backing: &backing, effect: &effect)
            }

        case 2:
            let origin = viewportOriginRow
            if origin == 0 {
                if backing.utf16Length > 0 {
                    backing.clearAll()
                    effect.didMutateExistingRange = true
                }
                lineIndex.reset()
                if !isAlternateScreen {
                    effect.didResetPrimary = true
                    trimmedLineOffset = 0
                }
            } else if let originRange = lineIndex.lineRange(at: origin) {
                let deleteLen = max(0, backing.utf16Length - originRange.location)
                if deleteLen > 0 {
                    backing.deleteCharacters(in: NSRange(location: originRange.location, length: deleteLen))
                    effect.didMutateExistingRange = true
                }
                lineIndex.didTruncate(atRow: origin, keepingUtf16LengthInRow: 0)
            }
            isCursorAtLineEnd = (cursorRow == lineIndex.trackedLineCount - 1 && cursorCol == 0)

        case 3:
            if backing.utf16Length > 0 || lineIndex.trackedLineCount > 1 {
                effect.didMutateExistingRange = true
            }
            backing.clearAll()
            lineIndex.reset()
            cursorRow = 0
            cursorCol = 0
            isCursorAtLineEnd = true
            if !isAlternateScreen {
                trimmedLineOffset = 0
                effect.didResetPrimary = true
            }

        default:
            break
        }
    }

    private mutating func applyDeleteCharacters<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard let lineRange = lineIndex.lineRange(at: cursorRow), lineRange.length > 0 else { return }
        let lineStr = backing.substring(in: lineRange)
        let charCount = lineStr.count
        guard cursorCol < charCount else { return }
        let startUtf16 = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
        let endCol = min(charCount, cursorCol + count)
        let endUtf16 = Self.utf16Offset(ofCharColumn: endCol, in: lineStr)
        let deleteLen = max(0, endUtf16 - startUtf16)
        guard deleteLen > 0 else { return }
        backing.deleteCharacters(in: NSRange(location: lineRange.location + startUtf16, length: deleteLen))
        lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: deleteLen, newUtf16Length: 0)
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    private mutating func applyInsertCharacters<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        ensureLineExists(cursorRow, backing: &backing)
        guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }
        let lineStr = backing.substring(in: lineRange)
        let clampedCount = min(count, max(1, viewportCols))
        let startUtf16 = Self.utf16Offset(ofCharColumn: min(cursorCol, lineStr.count), in: lineStr)
        let spaces = String(repeating: " ", count: clampedCount)
        backing.insert(spaces, atUtf16Location: lineRange.location + startUtf16, style: OrbitTerminalRichStyle())
        lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: 0, newUtf16Length: clampedCount)
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    private mutating func applyEraseCharacters<B: OrbitTerminalTextBacking>(
        count: Int,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        guard let lineRange = lineIndex.lineRange(at: cursorRow), lineRange.length > 0 else { return }
        let lineStr = backing.substring(in: lineRange)
        let charCount = lineStr.count
        guard cursorCol < charCount else { return }
        let eraseCount = min(count, charCount - cursorCol)
        let startUtf16 = Self.utf16Offset(ofCharColumn: cursorCol, in: lineStr)
        let endUtf16 = Self.utf16Offset(ofCharColumn: cursorCol + eraseCount, in: lineStr)
        let replaceLen = max(0, endUtf16 - startUtf16)
        guard replaceLen > 0 else { return }
        let spaces = String(repeating: " ", count: eraseCount)
        backing.replaceCharacters(
            in: NSRange(location: lineRange.location + startUtf16, length: replaceLen),
            with: spaces,
            style: OrbitTerminalRichStyle()
        )
        lineIndex.didReplaceInSingleLine(row: cursorRow, oldUtf16Length: replaceLen, newUtf16Length: eraseCount)
        isCursorAtLineEnd = false
        effect.didMutateExistingRange = true
    }

    private struct OverwritePlan {
        let padSpaces: Int
        let localReplaceRange: NSRange
        let newLineCharCount: Int
    }

    private static func overwritePlan(in lineStr: String, startCharCol: Int, writeCharCount: Int) -> OverwritePlan {
        var existingCharCount = 0
        var startIdx: String.Index? = nil
        var endIdx: String.Index? = nil
        let targetEndCol = startCharCol + writeCharCount

        var idx = lineStr.startIndex
        while idx < lineStr.endIndex {
            if existingCharCount == startCharCol {
                startIdx = idx
            }
            if existingCharCount == targetEndCol {
                endIdx = idx
            }
            existingCharCount += 1
            idx = lineStr.index(after: idx)
        }
        if startCharCol >= existingCharCount {
            return OverwritePlan(
                padSpaces: startCharCol - existingCharCount,
                localReplaceRange: NSRange(location: lineStr.utf16.count, length: 0),
                newLineCharCount: startCharCol + writeCharCount
            )
        }
        let resolvedStart = startIdx ?? lineStr.endIndex
        let resolvedEnd = endIdx ?? lineStr.endIndex
        let utf16Start = lineStr.utf16.distance(from: lineStr.startIndex, to: resolvedStart)
        let utf16End = lineStr.utf16.distance(from: lineStr.startIndex, to: resolvedEnd)
        return OverwritePlan(
            padSpaces: 0,
            localReplaceRange: NSRange(location: utf16Start, length: max(0, utf16End - utf16Start)),
            newLineCharCount: max(existingCharCount, targetEndCol)
        )
    }

    static func utf16Offset(ofCharColumn targetCol: Int, in lineStr: String) -> Int {
        guard targetCol > 0 else { return 0 }
        var col = 0
        var idx = lineStr.startIndex
        while idx < lineStr.endIndex && col < targetCol {
            idx = lineStr.index(after: idx)
            col += 1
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
