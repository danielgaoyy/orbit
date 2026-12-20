import Foundation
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
        guard completeEnd > 0 else { return [] }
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
