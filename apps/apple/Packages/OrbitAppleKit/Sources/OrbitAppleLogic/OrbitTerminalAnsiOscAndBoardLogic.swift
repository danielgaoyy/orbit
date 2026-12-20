import Foundation

// MARK: - ANSI SGR Parser (`apps/desktop/src/lib/ansi.ts`)

public enum OrbitAnsiColor: Equatable, Hashable, Sendable {
    /// Standard ANSI 0-15 palette index (0-7 normal, 8-15 bright).
    case standard16(Int)
    /// Truecolor or xterm-256 resolved RGB value.
    case rgb(r: UInt8, g: UInt8, b: UInt8)
}

public struct OrbitAnsiSpanStyle: Equatable, Hashable, Sendable {
    public var fg: OrbitAnsiColor?
    public var bg: OrbitAnsiColor?
    public var bold: Bool
    public var dim: Bool
    public var italic: Bool
    public var underline: Bool
    public var strike: Bool

    public init(
        fg: OrbitAnsiColor? = nil,
        bg: OrbitAnsiColor? = nil,
        bold: Bool = false,
        dim: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        strike: Bool = false
    ) {
        self.fg = fg
        self.bg = bg
        self.bold = bold
        self.dim = dim
        self.italic = italic
        self.underline = underline
        self.strike = strike
    }

    public var isEmpty: Bool {
        fg == nil && bg == nil && !bold && !dim && !italic && !underline && !strike
    }
}

public struct OrbitAnsiSpan: Equatable, Hashable, Sendable {
    public let text: String
    public let style: OrbitAnsiSpanStyle?

    public init(text: String, style: OrbitAnsiSpanStyle?) {
        self.text = text
        self.style = style
    }
}

public struct OrbitParsedAnsiLogLine: Equatable, Hashable, Sendable {
    public let plain: String
    /// `nil` when the entire line has no ANSI styling (fast path renders plain text directly).
    public let spans: [OrbitAnsiSpan]?

    public init(plain: String, spans: [OrbitAnsiSpan]?) {
        self.plain = plain
        self.spans = spans
    }
}

public enum OrbitAnsiParser {
    private static let ansi16Light: [String] = [
        "#27272a", "#dc2626", "#15803d", "#a16207",
        "#2563eb", "#9333ea", "#0e7490", "#52525b",
        "#71717a", "#ef4444", "#16a34a", "#ca8a04",
        "#3b82f6", "#a855f7", "#0891b2", "#18181b",
    ]
    private static let ansi16Dark: [String] = [
        "#52525b", "#f87171", "#4ade80", "#facc15",
        "#60a5fa", "#c084fc", "#22d3ee", "#d4d4d8",
        "#71717a", "#fca5a5", "#86efac", "#fde047",
        "#93c5fd", "#d8b4fe", "#67e8f9", "#fafafa",
    ]
    private static let xtermCube: [UInt8] = [0, 95, 135, 175, 215, 255]

    public static func resolveColorHex(_ color: OrbitAnsiColor, isDark: Bool) -> String {
        switch color {
        case let .standard16(idx):
            let palette = isDark ? ansi16Dark : ansi16Light
            guard idx >= 0, idx < palette.count else { return isDark ? "#fafafa" : "#18181b" }
            return palette[idx]
        case let .rgb(r, g, b):
            return String(format: "#%02x%02x%02x", r, g, b)
        }
    }

    private static func xterm256ToColor(_ code: Int) -> OrbitAnsiColor? {
        guard (0...255).contains(code) else { return nil }
        if code < 16 { return .standard16(code) }
        if code < 232 {
            let idx = code - 16
            let r = xtermCube[idx / 36]
            let g = xtermCube[(idx % 36) / 6]
            let b = xtermCube[idx % 6]
            return .rgb(r: r, g: g, b: b)
        }
        let gray = UInt8(clamping: 8 + (code - 232) * 10)
        return .rgb(r: gray, g: gray, b: gray)
    }

    private static func applySgrParams(_ paramsRaw: String, to style: OrbitAnsiSpanStyle) -> OrbitAnsiSpanStyle {
        if paramsRaw.isEmpty { return OrbitAnsiSpanStyle() }
        let parts = paramsRaw.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        var next = style
        var i = 0
        while i < parts.count {
            let part = parts[i]
            if part.contains(":") {
                let sub = part.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                if let lead = sub.first.flatMap(Int.init) {
                    if lead == 38 || lead == 48 {
                        let isFg = lead == 38
                        if sub.count >= 3, let mode = Int(sub[1]) {
                            if mode == 5, let idx = Int(sub[2]), let resolved = xterm256ToColor(idx) {
                                if isFg { next.fg = resolved } else { next.bg = resolved }
                            } else if mode == 2 {
                                // ISO-8613-3 canonical form: `38:2:<colorspace>:R:G:B` (count >= 6),
                                // or short form `38:2:R:G:B` (count == 5).
                                let rgbStart: Int? = sub.count >= 6 ? 3 : (sub.count == 5 ? 2 : nil)
                                if let s = rgbStart {
                                    let r = UInt8(clamping: max(0, min(255, Int(sub[s]) ?? 0)))
                                    let g = UInt8(clamping: max(0, min(255, Int(sub[s + 1]) ?? 0)))
                                    let b = UInt8(clamping: max(0, min(255, Int(sub[s + 2]) ?? 0)))
                                    let rgb = OrbitAnsiColor.rgb(r: r, g: g, b: b)
                                    if isFg { next.fg = rgb } else { next.bg = rgb }
                                }
                            }
                        }
                    } else if lead == 4 {
                        if sub.count >= 2, let uMode = Int(sub[1]) {
                            next.underline = uMode != 0
                        } else {
                            next.underline = true
                        }
                    }
                }
                i += 1
                continue
            }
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
                next = OrbitAnsiSpanStyle()
            case 1:
                next.bold = true
            case 2:
                next.dim = true
            case 3:
                next.italic = true
            case 4:
                next.underline = true
            case 9:
                next.strike = true
            case 22:
                next.bold = false
                next.dim = false
            case 23:
                next.italic = false
            case 24:
                next.underline = false
            case 29:
                next.strike = false
            case 30...37:
                next.fg = .standard16(code - 30)
            case 39:
                next.fg = nil
            case 40...47:
                next.bg = .standard16(code - 40)
            case 49:
                next.bg = nil
            case 90...97:
                next.fg = .standard16(code - 90 + 8)
            case 100...107:
                next.bg = .standard16(code - 100 + 8)
            case 38, 48:
                let isFg = code == 38
                if i + 1 < parts.count, let mode = Int(parts[i + 1]) {
                    if mode == 5, i + 2 < parts.count, let idx = Int(parts[i + 2]) {
                        if let resolved = xterm256ToColor(idx) {
                            if isFg { next.fg = resolved } else { next.bg = resolved }
                        }
                        i += 2
                    } else if mode == 2, i + 4 < parts.count {
                        let r = UInt8(clamping: max(0, min(255, Int(parts[i + 2]) ?? 0)))
                        let g = UInt8(clamping: max(0, min(255, Int(parts[i + 3]) ?? 0)))
                        let b = UInt8(clamping: max(0, min(255, Int(parts[i + 4]) ?? 0)))
                        let rgb = OrbitAnsiColor.rgb(r: r, g: g, b: b)
                        if isFg { next.fg = rgb } else { next.bg = rgb }
                        i += 4
                    }
                }
            default:
                break
            }
            i += 1
        }
        return next
    }

    private static func collapseCarriageReturn(_ line: String) -> String {
        guard line.contains("\r") else { return line }
        let parts = line.split(separator: "\r", omittingEmptySubsequences: true)
        return parts.last.map(String.init) ?? ""
    }

    private static func parseSingleLine(
        _ line: String,
        style: inout OrbitAnsiSpanStyle
    ) -> OrbitParsedAnsiLogLine {
        let hasEsc = line.contains("\u{001B}")
        let hasCr = line.contains("\r")
        if !hasEsc && !hasCr {
            if style.isEmpty {
                return OrbitParsedAnsiLogLine(plain: line, spans: nil)
            }
            return OrbitParsedAnsiLogLine(
                plain: line,
                spans: line.isEmpty ? nil : [OrbitAnsiSpan(text: line, style: style)]
            )
        }
        if !hasEsc {
            let frame = collapseCarriageReturn(line)
            if style.isEmpty || frame.isEmpty {
                return OrbitParsedAnsiLogLine(plain: frame, spans: nil)
            }
            return OrbitParsedAnsiLogLine(
                plain: frame,
                spans: [OrbitAnsiSpan(text: frame, style: style)]
            )
        }

        let units = Array(line.utf16)
        let len = units.count
        var spans: [OrbitAnsiSpan] = []
        var plain = ""
        var hasStyledSpan = false
        var lastNonEmptyFrame: (plain: String, spans: [OrbitAnsiSpan], hasStyledSpan: Bool)?
        var i = 0

        func slice(_ s: Int, _ e: Int) -> String {
            String(decoding: units[s..<e], as: UTF16.self)
        }

        func pushText(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            plain += chunk
            let styled = !style.isEmpty
            if styled { hasStyledSpan = true }
            if !styled, let last = spans.last, last.style == nil {
                spans[spans.count - 1] = OrbitAnsiSpan(text: last.text + chunk, style: nil)
            } else {
                spans.append(OrbitAnsiSpan(text: chunk, style: styled ? style : nil))
            }
        }

        func handleCarriageReturn() {
            if !plain.isEmpty {
                lastNonEmptyFrame = (plain, spans, hasStyledSpan)
            }
            plain = ""
            spans.removeAll(keepingCapacity: true)
            hasStyledSpan = false
        }

        while i < len {
            var specialIdx = -1
            for scan in i..<len {
                let u = units[scan]
                if u == 0x1B || u == 0x0D {
                    specialIdx = scan
                    break
                }
            }
            if specialIdx == -1 {
                pushText(slice(i, len))
                break
            }
            if specialIdx > i {
                pushText(slice(i, specialIdx))
            }
            if units[specialIdx] == 0x0D /* '\r' */ {
                handleCarriageReturn()
                i = specialIdx + 1
                continue
            }

            let escIdx = specialIdx
            guard escIdx + 1 < len else { break }
            let nextCh = units[escIdx + 1]
            if nextCh == 0x5B /* '[' CSI */ {
                var j = escIdx + 2
                while j < len {
                    let c = units[j]
                    if c >= 0x40 && c <= 0x7E { break }
                    j += 1
                }
                if j < len {
                    if units[j] == 0x6D /* 'm' SGR */ {
                        style = applySgrParams(slice(escIdx + 2, j), to: style)
                    }
                    i = j + 1
                    continue
                }
                break
            }
            if nextCh == 0x5D /* ']' OSC */ {
                var j = escIdx + 2
                while j < len {
                    let c = units[j]
                    if c == 0x07 /* BEL */ || c == 0x9C /* C1 ST */ {
                        j += 1
                        break
                    }
                    if c == 0x1B && j + 1 < len && units[j + 1] == 0x5C /* ST */ {
                        j += 2
                        break
                    }
                    j += 1
                }
                i = j
                continue
            }
            if nextCh == 0x50 /* 'P' DCS */
                || nextCh == 0x58 /* 'X' SOS */
                || nextCh == 0x5E /* '^' PM */
                || nextCh == 0x5F /* '_' APC */ {
                var j = escIdx + 2
                while j < len {
                    let c = units[j]
                    if c == 0x9C /* C1 ST */ {
                        j += 1
                        break
                    }
                    if c == 0x1B && j + 1 < len && units[j + 1] == 0x5C /* ESC \ ST */ {
                        j += 2
                        break
                    }
                    j += 1
                }
                i = j
                continue
            }
            if nextCh >= 0x20 && nextCh <= 0x2F {
                // ECMA-48 nF escape sequences (e.g. `ESC ( B`, `ESC ) 0` from `tput sgr0`):
                // intermediate bytes 0x20...0x2F followed by a final byte 0x30...0x7E.
                var j = escIdx + 2
                while j < len && units[j] >= 0x20 && units[j] <= 0x2F {
                    j += 1
                }
                if j < len && units[j] >= 0x30 && units[j] <= 0x7E {
                    i = j + 1
                } else {
                    i = j
                }
                continue
            }
            i = escIdx + 2
        }

        if plain.isEmpty, let preserved = lastNonEmptyFrame {
            return OrbitParsedAnsiLogLine(
                plain: preserved.plain,
                spans: preserved.hasStyledSpan ? preserved.spans : nil
            )
        }
        return OrbitParsedAnsiLogLine(plain: plain, spans: hasStyledSpan ? spans : nil)
    }

    public static func parseLogLines(_ raw: String) -> [OrbitParsedAnsiLogLine] {
        // Normalize CRLF -> LF before splitting because Swift treats `"\r\n"` as a single
        // extended grapheme cluster that `split(separator: "\n")` will NOT split on; preserve
        // standalone `"\r"` so `parseSingleLine` processes SGR state across `\r` segments while
        // resetting only the visible text buffer.
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let hasAnyEsc = raw.contains("\u{001B}")
        var style = OrbitAnsiSpanStyle()

        var parsed: [OrbitParsedAnsiLogLine] = []
        parsed.reserveCapacity(rawLines.count)
        for rawLine in rawLines {
            if hasAnyEsc {
                parsed.append(parseSingleLine(rawLine, style: &style))
            } else {
                let frame = collapseCarriageReturn(rawLine)
                parsed.append(OrbitParsedAnsiLogLine(plain: frame, spans: nil))
            }
        }

        var start = 0
        while start < parsed.count && parsed[start].plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            start += 1
        }
        var end = parsed.count
        while end > start && parsed[end - 1].plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            end -= 1
        }

        var out: [OrbitParsedAnsiLogLine] = []
        var prevBlank = false
        for idx in start..<end {
            let isBlank = parsed[idx].plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if isBlank && prevBlank { continue }
            out.append(isBlank ? OrbitParsedAnsiLogLine(plain: "", spans: nil) : parsed[idx])
            prevBlank = isBlank
        }
        return out
    }
}

// MARK: - OSC 133 Stateful Shell Integration Tracker (`apps/desktop/src/lib/xterm-osc133.ts`)

public enum OrbitOsc133MarkerKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case promptStart = "A"
    case commandStart = "B"
    case commandExecuted = "C"
    case commandFinished = "D"
    case property = "P"
}

public struct OrbitOsc133Event: Equatable, Hashable, Sendable {
    public let kind: OrbitOsc133MarkerKind
    public let exitCode: Int?

    public init(kind: OrbitOsc133MarkerKind, exitCode: Int? = nil) {
        self.kind = kind
        self.exitCode = exitCode
    }
}

public struct OrbitOsc133CommandBlock: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: Int
    public let commandLine: String
    public let promptRow: Int
    public let commandStartRow: Int?
    public let commandStartCol: Int?
    public let outputStartRow: Int?
    public let endRow: Int?
    public let exitCode: Int?
    public let startedAtMs: Int64
    public let finishedAtMs: Int64?

    public init(
        id: Int,
        commandLine: String,
        promptRow: Int,
        commandStartRow: Int?,
        commandStartCol: Int?,
        outputStartRow: Int?,
        endRow: Int?,
        exitCode: Int?,
        startedAtMs: Int64,
        finishedAtMs: Int64?
    ) {
        self.id = id
        self.commandLine = commandLine
        self.promptRow = promptRow
        self.commandStartRow = commandStartRow
        self.commandStartCol = commandStartCol
        self.outputStartRow = outputStartRow
        self.endRow = endRow
        self.exitCode = exitCode
        self.startedAtMs = startedAtMs
        self.finishedAtMs = finishedAtMs
    }
}

public enum OrbitOsc133NavigationDirection: String, Equatable, Hashable, Sendable {
    case prev
    case next
}

/// Stateful OSC 133 (`A`/`B`/`C`/`D`) command-block tracker with bounded 200-block ring buffer.
public struct OrbitOsc133Tracker: Equatable, Sendable {
    public static let defaultMaxBlocks = 200

    public let maxBlocks: Int
    public private(set) var blocks: [OrbitOsc133CommandBlock] = []

    private var pendingPromptRow: Int?
    private var pendingCmdRow: Int?
    private var pendingCmdCol: Int?
    private var activeBlockId: Int?
    private var nextId: Int = 1

    public init(maxBlocks: Int = OrbitOsc133Tracker.defaultMaxBlocks) {
        self.maxBlocks = max(1, maxBlocks)
    }

    public static func parsePayload(_ rawData: String) -> OrbitOsc133Event? {
        guard !rawData.isEmpty else { return nil }
        let parts = rawData.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let rawCode = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              let kind = OrbitOsc133MarkerKind(rawValue: rawCode)
        else {
            return nil
        }
        if kind != .commandFinished {
            return OrbitOsc133Event(kind: kind, exitCode: nil)
        }
        if parts.count > 1 {
            let rawExit = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(rawExit) {
                return OrbitOsc133Event(kind: .commandFinished, exitCode: parsed)
            }
        }
        return OrbitOsc133Event(kind: .commandFinished, exitCode: nil)
    }

    private static func readCommandLine(
        startRow: Int,
        startCol: Int,
        endRow: Int,
        readLine: ((Int) -> String?)?
    ) -> String {
        guard let readLine else { return "" }
        let start = max(0, startRow)
        let end = min(max(start, endRow), start + 8)
        var parts: [String] = []
        for r in start...end {
            guard var text = readLine(r) else { continue }
            if r == start && startCol > 0 {
                let colOffset = min(startCol, text.count)
                text = String(text.dropFirst(colOffset))
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { parts.append(trimmed) }
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private mutating func pushBlock(_ block: OrbitOsc133CommandBlock) -> [OrbitOsc133CommandBlock] {
        blocks.append(block)
        if blocks.count > maxBlocks {
            blocks.removeFirst(blocks.count - maxBlocks)
        }
        return blocks
    }

    private mutating func replaceBlock(_ updated: OrbitOsc133CommandBlock) -> [OrbitOsc133CommandBlock] {
        if let idx = blocks.firstIndex(where: { $0.id == updated.id }) {
            blocks[idx] = updated
        } else {
            _ = pushBlock(updated)
        }
        return blocks
    }

    private mutating func resetPending() {
        pendingPromptRow = nil
        pendingCmdRow = nil
        pendingCmdCol = nil
    }

    /// Processes an OSC 133 payload (the string after `\x1b]133;`).
    /// Returns the updated immutable blocks snapshot when blocks changed, or `nil` otherwise.
    @discardableResult
    public mutating func handleOsc(
        data: String,
        row rawRow: Int,
        col rawCol: Int,
        nowMs: Int64 = 0,
        readLine: ((Int) -> String?)? = nil
    ) -> [OrbitOsc133CommandBlock]? {
        guard let ev = Self.parsePayload(data), ev.kind != .property else {
            return nil
        }
        let row = max(0, rawRow)
        let col = max(0, rawCol)

        switch ev.kind {
        case .promptStart:
            var changed = false
            if let activeId = activeBlockId,
               let active = blocks.first(where: { $0.id == activeId }),
               active.finishedAtMs == nil
            {
                let closed = OrbitOsc133CommandBlock(
                    id: active.id,
                    commandLine: active.commandLine,
                    promptRow: active.promptRow,
                    commandStartRow: active.commandStartRow,
                    commandStartCol: active.commandStartCol,
                    outputStartRow: active.outputStartRow,
                    endRow: max(active.outputStartRow ?? active.promptRow, row - 1),
                    exitCode: active.exitCode,
                    startedAtMs: active.startedAtMs,
                    finishedAtMs: nowMs
                )
                _ = replaceBlock(closed)
                activeBlockId = nil
                changed = true
            }
            resetPending()
            pendingPromptRow = row
            return changed ? blocks : nil

        case .commandStart:
            if pendingPromptRow == nil {
                pendingPromptRow = row
            }
            pendingCmdRow = row
            pendingCmdCol = col
            return nil

        case .commandExecuted:
            let promptRow = pendingPromptRow ?? row
            let cmdStartRow = pendingCmdRow ?? promptRow
            let cmdStartCol = pendingCmdCol ?? 0
            let cmdEndRow = row > cmdStartRow ? row - 1 : row
            let commandLine = Self.readCommandLine(
                startRow: cmdStartRow,
                startCol: cmdStartCol,
                endRow: cmdEndRow,
                readLine: readLine
            )
            let created = OrbitOsc133CommandBlock(
                id: nextId,
                commandLine: commandLine,
                promptRow: promptRow,
                commandStartRow: cmdStartRow,
                commandStartCol: cmdStartCol,
                outputStartRow: row,
                endRow: nil,
                exitCode: nil,
                startedAtMs: nowMs,
                finishedAtMs: nil
            )
            nextId += 1
            activeBlockId = created.id
            resetPending()
            return pushBlock(created)

        case .commandFinished:
            if let activeId = activeBlockId,
               let active = blocks.first(where: { $0.id == activeId })
            {
                let finished = OrbitOsc133CommandBlock(
                    id: active.id,
                    commandLine: active.commandLine,
                    promptRow: active.promptRow,
                    commandStartRow: active.commandStartRow,
                    commandStartCol: active.commandStartCol,
                    outputStartRow: active.outputStartRow,
                    endRow: max(active.outputStartRow ?? active.promptRow, row),
                    exitCode: ev.exitCode,
                    startedAtMs: active.startedAtMs,
                    finishedAtMs: nowMs
                )
                activeBlockId = nil
                return replaceBlock(finished)
            }

            if let promptRow = pendingPromptRow, let code = ev.exitCode, code != 0 {
                let synthetic = OrbitOsc133CommandBlock(
                    id: nextId,
                    commandLine: Self.readCommandLine(
                        startRow: pendingCmdRow ?? promptRow,
                        startCol: pendingCmdCol ?? 0,
                        endRow: row,
                        readLine: readLine
                    ),
                    promptRow: promptRow,
                    commandStartRow: pendingCmdRow,
                    commandStartCol: pendingCmdCol,
                    outputStartRow: row,
                    endRow: row,
                    exitCode: code,
                    startedAtMs: nowMs,
                    finishedAtMs: nowMs
                )
                nextId += 1
                resetPending()
                return pushBlock(synthetic)
            }

            resetPending()
            return nil

        case .property:
            return nil
        }
    }

    public mutating func reset() {
        blocks.removeAll()
        resetPending()
        activeBlockId = nil
    }

    public static func findAdjacentBlock(
        blocks: [OrbitOsc133CommandBlock],
        currentViewportRow: Int,
        direction: OrbitOsc133NavigationDirection,
        selectedBlockId: Int? = nil
    ) -> OrbitOsc133CommandBlock? {
        guard !blocks.isEmpty else { return nil }
        if let selectedBlockId, let curIdx = blocks.firstIndex(where: { $0.id == selectedBlockId }) {
            let nextIdx = direction == .prev ? curIdx - 1 : curIdx + 1
            if nextIdx >= 0 && nextIdx < blocks.count {
                return blocks[nextIdx]
            }
            return blocks[curIdx]
        }

        switch direction {
        case .prev:
            for block in blocks.reversed() {
                if block.promptRow < currentViewportRow { return block }
            }
            return blocks.first
        case .next:
            for block in blocks {
                if block.promptRow > currentViewportRow { return block }
            }
            return blocks.last
        }
    }

    public static func extractBlockOutput(
        block: OrbitOsc133CommandBlock,
        readLine: (Int) -> String?,
        bufferLength: Int,
        maxLines: Int = 200
    ) -> String {
        guard bufferLength > 0 else { return "" }
        let start = max(0, block.outputStartRow ?? block.promptRow)
        let rawEnd = block.endRow.map { min($0, bufferLength - 1) } ?? (bufferLength - 1)
        guard start <= rawEnd else { return "" }

        var lines: [String] = []
        for r in start...rawEnd {
            var line = readLine(r) ?? ""
            while line.last == " " || line.last == "\t" { line.removeLast() }
            lines.append(line)
        }
        while let first = lines.first, first.isEmpty { lines.removeFirst() }
        while let last = lines.last, last.isEmpty { lines.removeLast() }
        if lines.count > 1,
           !block.commandLine.isEmpty,
           let first = lines.first,
           first.trimmingCharacters(in: .whitespacesAndNewlines) == block.commandLine.trimmingCharacters(in: .whitespacesAndNewlines)
        {
            lines.removeFirst()
        }
        if lines.count > maxLines {
            return lines.suffix(maxLines).joined(separator: "\n")
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Shared Blackboard `BOARD.md` Parser (`workspace-board-tab.tsx:70-165`)

public enum OrbitBoardSectionKind: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case decisions
    case tasks
    case findings
    case custom
}

public struct OrbitBoardSection: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let rawHeading: String
    public let displayTitle: String
    public let kind: OrbitBoardSectionKind
    public let markdown: String

    public init(
        id: String,
        rawHeading: String,
        displayTitle: String,
        kind: OrbitBoardSectionKind,
        markdown: String
    ) {
        self.id = id
        self.rawHeading = rawHeading
        self.displayTitle = displayTitle
        self.kind = kind
        self.markdown = markdown
    }
}

public struct OrbitParsedBoardDocument: Equatable, Hashable, Sendable {
    public let extractedGoal: String?
    public let sections: [OrbitBoardSection]

    public init(extractedGoal: String?, sections: [OrbitBoardSection]) {
        self.extractedGoal = extractedGoal
        self.sections = sections
    }
}

public enum OrbitBoardParser {
    private static let bulletLeadRegex = try? NSRegularExpression(pattern: #"^[-*•]\s+"#)

    private static func stripBulletPrefix(_ text: String) -> String {
        guard let regex = bulletLeadRegex else { return text }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return regex.stringByReplacingMatches(in: trimmed, options: [], range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBoilerplateLine(_ line: String) -> Bool {
        let cleaned = stripBulletPrefix(line).lowercased()
        guard !cleaned.isEmpty else { return false }
        return cleaned.hasPrefix("(record shared apis")
            || cleaned.hasPrefix("(track peer ownership")
            || cleaned.hasPrefix("(record review findings")
            || cleaned == "coordinate peers in this mission workspace"
            || cleaned == "coordinate peers in this mission workspace."
    }

    private static func classifySectionHeading(_ heading: String) -> (kind: OrbitBoardSectionKind, displayTitle: String) {
        let lower = heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("decision") || lower.contains("contract") || lower.contains("决策") || lower.contains("约定") {
            return (.decisions, "Decisions & Contracts")
        }
        if lower.contains("task") || lower.contains("todo") || lower.contains("任务") || lower.contains("分工") {
            return (.tasks, "Tasks")
        }
        if lower.contains("finding") || lower.contains("result") || lower.contains("progress") || lower.contains("结论") || lower.contains("进展") {
            return (.findings, "Findings & Progress")
        }
        return (.custom, heading.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    public static func parse(_ rawMarkdown: String) -> OrbitParsedBoardDocument {
        let lines = rawMarkdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)

        struct SectionLine {
            let text: String
            let insideCodeFence: Bool
        }

        var extractedGoal: String?
        var rawSections: [(heading: String, lines: [SectionLine])] = []
        var current: (heading: String, lines: [SectionLine])?
        var activeFenceChar: Character?
        var activeFenceLen = 0

        for line in lines {
            let leadingStripped = line.drop { $0 == " " || $0 == "\t" }
            if let fenceCh = activeFenceChar {
                let run = leadingStripped.prefix { $0 == fenceCh }.count
                let afterFence = leadingStripped.dropFirst(run)
                if run >= activeFenceLen && afterFence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    activeFenceChar = nil
                    activeFenceLen = 0
                }
                if current == nil {
                    current = (heading: "Notes", lines: [SectionLine(text: line, insideCodeFence: true)])
                } else {
                    current?.lines.append(SectionLine(text: line, insideCodeFence: true))
                }
                continue
            }

            if let first = leadingStripped.first, first == "`" || first == "~" {
                let run = leadingStripped.prefix { $0 == first }.count
                let info = leadingStripped.dropFirst(run)
                if run >= 3 && !(first == "`" && info.contains("`")) {
                    activeFenceChar = first
                    activeFenceLen = run
                    if current == nil {
                        current = (heading: "Notes", lines: [SectionLine(text: line, insideCodeFence: true)])
                    } else {
                        current?.lines.append(SectionLine(text: line, insideCodeFence: true))
                    }
                    continue
                }
            }

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("# ") && !trimmed.hasPrefix("## ") {
                continue
            }
            if trimmed.hasPrefix("## ") {
                if let cur = current { rawSections.append(cur) }
                let heading = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                current = (heading: heading, lines: [])
                continue
            }
            if current == nil {
                if !trimmed.isEmpty {
                    current = (heading: "Notes", lines: [SectionLine(text: line, insideCodeFence: false)])
                }
            } else {
                current?.lines.append(SectionLine(text: line, insideCodeFence: false))
            }
        }
        if let cur = current { rawSections.append(cur) }

        var sections: [OrbitBoardSection] = []
        for sec in rawSections {
            let kept = sec.lines
                .filter { $0.insideCodeFence || !isBoilerplateLine($0.text) }
                .map(\.text)
            let body = kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }

            let lowerHeading = sec.heading.lowercased()
            if lowerHeading == "goal" || lowerHeading == "目标" || lowerHeading == "mission goal" {
                extractedGoal = stripBulletPrefix(body)
                continue
            }

            let classified = classifySectionHeading(sec.heading)
            sections.append(
                OrbitBoardSection(
                    id: "\(sec.heading)-\(sections.count)",
                    rawHeading: sec.heading,
                    displayTitle: classified.displayTitle,
                    kind: classified.kind,
                    markdown: body
                )
            )
        }

        return OrbitParsedBoardDocument(extractedGoal: extractedGoal, sections: sections)
    }
}

// MARK: - Plugin UI Safety (`apps/desktop/src/components/plugins/plugin-ui-safety.ts`)

public enum OrbitSafeMarkdownInlineToken: Equatable, Hashable, Sendable {
    case text(String)
    case code(String)
    case strong(String)
    case link(label: String, href: String)
}

public enum OrbitPluginUiSafety {
    private static func isInlineWhitespace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// Strictly validates URLs inside plugin UI blocks: only `http`, `https`, and `mailto`
    /// schemes are permitted; rejects control characters and >2048 char inputs.
    public static func isSafePluginUrl(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048 else { return false }
        if trimmed.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            return false
        }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased()
        else {
            return false
        }
        switch scheme {
        case "https", "http":
            guard let host = comps.host, !host.isEmpty else { return false }
            return true
        case "mailto":
            return !comps.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return false
        }
    }

    /// Pure, zero-HTML, guaranteed linear O(N) inline Markdown tokenizer (`plugin-ui-safety.ts:25-54`)
    /// immune to catastrophic regex backtracking on unclosed links or repeated delimiters.
    public static func tokenizeSafeMarkdownLine(_ line: String) -> [OrbitSafeMarkdownInlineToken] {
        guard !line.isEmpty else { return [] }
        let units = Array(line.utf16)
        let count = units.count
        var tokens: [OrbitSafeMarkdownInlineToken] = []
        var textStart = 0
        var i = 0
        var noMoreBacktick = false
        var noMoreDoubleStar = false
        var noMoreCloseBracket = false
        var lastFailedCloseBracket = -1

        func slice(_ start: Int, _ end: Int) -> String {
            String(decoding: units[start..<end], as: UTF16.self)
        }

        func flushText(upTo end: Int) {
            if end > textStart {
                tokens.append(.text(slice(textStart, end)))
            }
        }

        while i < count {
            let u = units[i]

            // 1. Inline code: `[^`]+`
            if u == 0x60 /* '`' */, !noMoreBacktick {
                var j = i + 1
                while j < count && units[j] != 0x60 {
                    j += 1
                }
                if j < count {
                    if j > i + 1 {
                        flushText(upTo: i)
                        tokens.append(.code(slice(i + 1, j)))
                        i = j + 1
                        textStart = i
                        continue
                    }
                } else {
                    noMoreBacktick = true
                }
            }

            // 2. Strong: **[^*]+**
            if u == 0x2A /* '*' */, i + 1 < count, units[i + 1] == 0x2A, !noMoreDoubleStar {
                var j = i + 2
                while j < count && units[j] != 0x2A {
                    j += 1
                }
                if j + 1 < count && units[j] == 0x2A && units[j + 1] == 0x2A {
                    if j > i + 2 {
                        flushText(upTo: i)
                        tokens.append(.strong(slice(i + 2, j)))
                        i = j + 2
                        textStart = i
                        continue
                    }
                } else if j >= count {
                    noMoreDoubleStar = true
                }
            }

            // 3. Markdown link: [label](url) with single-level balanced parens, strict O(N)
            if u == 0x5B /* '[' */, !noMoreCloseBracket, i >= lastFailedCloseBracket {
                var closeBracket = i + 1
                while closeBracket < count && units[closeBracket] != 0x5D /* ']' */ {
                    closeBracket += 1
                }
                if closeBracket >= count {
                    noMoreCloseBracket = true
                } else if closeBracket > i + 1,
                          closeBracket + 1 < count,
                          units[closeBracket + 1] == 0x28 /* '(' */ {
                    let urlStart = closeBracket + 2
                    var p = urlStart
                    var validUrlBody = true
                    while p < count {
                        let ch = units[p]
                        if ch == 0x29 /* ')' */ {
                            break
                        }
                        if isInlineWhitespace(ch) {
                            validUrlBody = false
                            break
                        }
                        if ch == 0x28 /* '(' */ {
                            p += 1
                            var closedInner = false
                            while p < count {
                                let innerCh = units[p]
                                if innerCh == 0x29 /* ')' */ {
                                    p += 1
                                    closedInner = true
                                    break
                                }
                                if innerCh == 0x28 || isInlineWhitespace(innerCh) {
                                    break
                                }
                                p += 1
                            }
                            if !closedInner {
                                validUrlBody = false
                                break
                            }
                        } else {
                            p += 1
                        }
                    }

                    if validUrlBody && p < count && units[p] == 0x29 && p > urlStart {
                        let label = slice(i + 1, closeBracket)
                        let url = slice(urlStart, p)
                        flushText(upTo: i)
                        if isSafePluginUrl(url) {
                            tokens.append(.link(label: label, href: url))
                        } else {
                            tokens.append(.text(label))
                        }
                        i = p + 1
                        textStart = i
                        continue
                    } else {
                        lastFailedCloseBracket = closeBracket + 1
                    }
                } else {
                    lastFailedCloseBracket = closeBracket + 1
                }
            }

            i += 1
        }

        flushText(upTo: count)
        return tokens
    }
}
