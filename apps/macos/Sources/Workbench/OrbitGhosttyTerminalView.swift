import AppKit
import Foundation
import Observation
import OrbitAppleLogic
import os
import SwiftUI

#if canImport(GhosttyKit)
import GhosttyKit
#endif

// MARK: - Persistent Terminal Surface Registry (Zero-Duplicate-Replay Reparenting, RFC §5.3)

/// Owns live terminal `NSView` surfaces keyed by `(hostId, terminalId)` so moving a terminal
/// between the Right Side Panel, split terminal panes, and detached floating `NSWindow`s reparents
/// the **exact same view and underlying `FfiTerminalByteStream`** with zero history replay!
@MainActor
public final class OrbitTerminalSurfaceRegistry {
    public static let shared = OrbitTerminalSurfaceRegistry()
    public static let maxCachedSurfaces: Int = 12

    private var surfaces: [String: OrbitTerminalHostNSView] = [:]
    private var lastAccessSeqByKey: [String: UInt64] = [:]
    private var accessSequence: UInt64 = 0
    private var detachedWindows: [String: OrbitDetachedTerminalWindowController] = [:]

    private init() {}

    public var activeSurfaceCount: Int {
        surfaces.count
    }

    public func surfaceKey(hostId: String, terminalId: String) -> String {
        "\(hostId)::\(terminalId)"
    }

    public func existingSurface(hostId: String, terminalId: String) -> OrbitTerminalHostNSView? {
        surfaces[surfaceKey(hostId: hostId, terminalId: terminalId)]
    }

    public func surface(
        hostId: String,
        terminalId: String,
        slotFallback: UInt8?,
        desktop: OrbitDesktopCore?,
        isDark: Bool,
        fontSize: CGFloat,
        palette: OrbitPalette? = nil
    ) -> OrbitTerminalHostNSView {
        let resolvedPalette = palette ?? (isDark ? .raycastObsidian : .light)
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        accessSequence &+= 1
        lastAccessSeqByKey[key] = accessSequence
        if let existing = surfaces[key] {
            existing.attachDesktopIfNeeded(desktop)
            existing.applyTheme(palette: resolvedPalette, fontSize: fontSize)
            return existing
        }
        let created = OrbitTerminalHostNSView(
            hostId: hostId,
            terminalId: terminalId,
            slotFallback: slotFallback,
            desktop: desktop,
            isDark: resolvedPalette.isDark,
            fontSize: fontSize,
            palette: resolvedPalette
        )
        surfaces[key] = created
        evictIdleSurfacesIfNeeded(protecting: key)
        return created
    }

    public func isDetached(hostId: String, terminalId: String) -> Bool {
        detachedWindows[surfaceKey(hostId: hostId, terminalId: terminalId)] != nil
    }

    public func updateDetachedWindowTitle(hostId: String, terminalId: String, title: String) {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        detachedWindows[key]?.updateTitle(title)
    }

    /// Reparents the live terminal surface into an independent floating `NSWindow` without
    /// restarting `orbit term-relay` or duplicating PTY scrollback.
    public func detachToFloatingWindow(
        hostId: String,
        terminalId: String,
        title: String,
        slotFallback: UInt8?,
        desktop: OrbitDesktopCore?,
        isDark: Bool,
        fontSize: CGFloat,
        palette: OrbitPalette? = nil,
        preferredSize: CGSize? = nil,
        onSizeChanged: (@MainActor (CGSize) -> Void)? = nil,
        onReattachRequested: @escaping @MainActor () -> Void
    ) {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        let hostView = surface(
            hostId: hostId,
            terminalId: terminalId,
            slotFallback: slotFallback,
            desktop: desktop,
            isDark: isDark,
            fontSize: fontSize,
            palette: palette
        )

        if let existingWin = detachedWindows[key] {
            existingWin.updateTitle(title)
            existingWin.mount(surfaceView: hostView)
            existingWin.showWindow(nil)
            existingWin.window?.makeKeyAndOrderFront(nil)
            return
        }

        let initialSize = preferredSize ?? CGSize(width: 860, height: 540)
        let controller = OrbitDetachedTerminalWindowController(
            title: title,
            initialSize: initialSize,
            surfaceView: hostView,
            onSizeChanged: onSizeChanged,
            onWillClose: { [weak self] in
                self?.detachedWindows.removeValue(forKey: key)
                onReattachRequested()
            }
        )
        detachedWindows[key] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    public func dockBackFromFloatingWindow(hostId: String, terminalId: String) {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        guard let controller = detachedWindows.removeValue(forKey: key) else { return }
        controller.closeWithoutCallback()
    }

    /// Permanently tears down the local surface & byte stream (NEVER kills `orbit shim`!).
    public func closeSurface(hostId: String, terminalId: String) {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        detachedWindows.removeValue(forKey: key)?.closeWithoutCallback()
        lastAccessSeqByKey.removeValue(forKey: key)
        surfaces.removeValue(forKey: key)?.teardown()
    }

    public func closeAll() {
        for (_, win) in detachedWindows {
            win.closeWithoutCallback()
        }
        detachedWindows.removeAll()
        for (_, surface) in surfaces {
            surface.teardown()
        }
        surfaces.removeAll()
        lastAccessSeqByKey.removeAll()
    }

    private func evictIdleSurfacesIfNeeded(protecting protectedKey: String) {
        guard surfaces.count > Self.maxCachedSurfaces else { return }
        let candidates = surfaces.keys
            .filter { key in
                key != protectedKey
                    && detachedWindows[key] == nil
                    && surfaces[key]?.window == nil
            }
            .sorted { (lastAccessSeqByKey[$0] ?? 0) < (lastAccessSeqByKey[$1] ?? 0) }

        var overage = surfaces.count - Self.maxCachedSurfaces
        for key in candidates where overage > 0 {
            lastAccessSeqByKey.removeValue(forKey: key)
            surfaces.removeValue(forKey: key)?.teardown()
            overage -= 1
        }
    }
}

// MARK: - Detached Floating Terminal Window Controller

@MainActor
final class OrbitDetachedTerminalWindowController: NSWindowController, NSWindowDelegate {
    private var onWillClose: (@MainActor () -> Void)?
    private var onSizeChanged: (@MainActor (CGSize) -> Void)?
    private var suppressCloseCallback = false

    init(
        title: String,
        initialSize: CGSize = CGSize(width: 860, height: 540),
        surfaceView: OrbitTerminalHostNSView,
        onSizeChanged: (@MainActor (CGSize) -> Void)? = nil,
        onWillClose: @escaping @MainActor () -> Void
    ) {
        self.onWillClose = onWillClose
        self.onSizeChanged = onSizeChanged
        let clampedW = min(max(initialSize.width.isFinite ? initialSize.width : 860, 460), 2000)
        let clampedH = min(max(initialSize.height.isFinite ? initialSize.height : 540, 300), 1400)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: clampedW, height: clampedH),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.minSize = NSSize(width: 460, height: 300)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
        mount(surfaceView: surfaceView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateTitle(_ title: String) {
        window?.title = title
    }

    func mount(surfaceView: OrbitTerminalHostNSView) {
        guard let content = window?.contentView else { return }
        surfaceView.removeFromSuperview()
        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(surfaceView)
        NSLayoutConstraint.activate([
            surfaceView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            surfaceView.topAnchor.constraint(equalTo: content.topAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        surfaceView.focusTerminal()
    }

    func closeWithoutCallback() {
        persistCurrentWindowSize()
        suppressCloseCallback = true
        close()
    }

    func windowDidResize(_ notification: Notification) {
        persistCurrentWindowSize()
    }

    func windowWillClose(_ notification: Notification) {
        persistCurrentWindowSize()
        guard !suppressCloseCallback else { return }
        onWillClose?()
    }

    private func persistCurrentWindowSize() {
        guard let frameSize = window?.frame.size else { return }
        onSizeChanged?(frameSize)
    }
}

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
                if v == 0x1B { // ESC
                    ansiState = .esc
                } else if v == 0x0D { // Normalize CRLF -> LF
                    continue
                } else {
                    out.unicodeScalars.append(s)
                }
            case .esc:
                if v == 0x5B { // '[' -> CSI
                    ansiState = .csi
                } else if v == 0x5D { // ']' -> OSC
                    ansiState = .osc
                } else {
                    ansiState = .normal
                }
            case .csi:
                if v >= 0x40 && v <= 0x7E {
                    ansiState = .normal
                }
            case .osc:
                if v == 0x07 { // BEL terminates OSC
                    ansiState = .normal
                } else if v == 0x1B { // Potential ST (ESC \)
                    ansiState = .oscEsc
                }
            case .oscEsc:
                if v == 0x5C { // '\' completes ST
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

// MARK: - Rich Stateful ANSI SGR + VT100 + OSC 133 Stream Parser

/// Extended ANSI style including reverse-video (`SGR 7`/`27`) on top of `OrbitAnsiSpanStyle`.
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

/// Incremental structured terminal output operations produced from raw PTY byte chunks.
public enum OrbitTerminalOutputOp: Equatable, Sendable {
    case text(String, OrbitTerminalRichStyle)
    case carriageReturn
    case backspace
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
    case saveCursor
    case restoreCursor
    case reverseIndex
    case enterAlternateScreen
    case exitAlternateScreen
    case resetTerminal
    case osc133(String)
    case windowTitle(String)
}

/// Stateful UTF-8 + SGR (16 / 256 / 24-bit RGB, bold, dim, italic, underline, reverse, strike) +
/// complete VT100 CSI / Alt-Screen + OSC 133 decoder that never drops ANSI colors or corrupts chunk boundaries.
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
                case 0x0D: // CR: move cursor to col 0 immediately (never delete line!)
                    flushText()
                    ops.append(.carriageReturn)
                case 0x08: // BS: move cursor back 1 column
                    flushText()
                    ops.append(.backspace)
                case 0x07: // BEL (ignore bell audio noise)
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
                case 0x50, 0x58, 0x5E, 0x5F: // DCS (P), SOS (X), PM (^), APC (_)
                    state = .dcsString
                case 0x28, 0x29, 0x2A, 0x2B: // Charset designate ESC ( B etc.
                    state = .charsetDesignate
                case 0x37: // ESC 7 -> DECSC save cursor
                    ops.append(.saveCursor)
                    state = .normal
                case 0x38: // ESC 8 -> DECRC restore cursor
                    ops.append(.restoreCursor)
                    state = .normal
                case 0x4D: // ESC M -> RI reverse index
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
                if v == 0x07 { // BEL terminates OSC
                    handleOsc(oscBuf, ops: &ops)
                    oscBuf.removeAll(keepingCapacity: true)
                    state = .normal
                } else if v == 0x1B {
                    state = .oscEsc
                } else if oscBuf.utf8.count < 4096 {
                    oscBuf.unicodeScalars.append(scalar)
                }

            case .oscEsc:
                if v == 0x5C { // ST (ESC \)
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
                    case 1049, 1047, 47:
                        ops.append(isSet ? .enterAlternateScreen : .exitAlternateScreen)
                    case 1048:
                        ops.append(isSet ? .saveCursor : .restoreCursor)
                    default:
                        break
                    }
                }
            }
            return
        }

        // Ignore private/secondary/kitty prefix sequences (`>`, `<`, `=`, `!`) so they never
        // collide with SGR (`m`) or restore-cursor (`u`).
        if let first = trimmed.unicodeScalars.first,
           first == ">" || first == "<" || first == "=" || first == "!" {
            return
        }

        switch finalByte {
        case 0x6D: // 'm' SGR
            applySgr(trimmed)
        case 0x4A: // 'J' ED (Erase in Display: 0=to end, 1=to start, 2=entire screen, 3=scrollback)
            let mode = parseSingleCsiInt(trimmed, defaultValue: 0)
            ops.append(.eraseInDisplay(mode))
        case 0x4B: // 'K' EL (Erase in Line: 0=to EOL, 1=to SOL, 2=entire line)
            let mode = parseSingleCsiInt(trimmed, defaultValue: 0)
            ops.append(.eraseInLine(mode))
        case 0x48, 0x66: // 'H' / 'f' CUP / HVP (1-based row;col)
            let parts = trimmed.split(separator: ";", omittingEmptySubsequences: false)
            let row = max(1, parts.first.flatMap { Int($0) } ?? 1)
            let col = max(1, (parts.count > 1 ? Int(parts[1]) : nil) ?? 1)
            ops.append(.cursorPosition(row: row, col: col))
        case 0x41: // 'A' CUU (Cursor Up)
            ops.append(.cursorUp(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x42: // 'B' CUD (Cursor Down)
            ops.append(.cursorDown(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x43: // 'C' CUF (Cursor Forward)
            ops.append(.cursorForward(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x44: // 'D' CUB (Cursor Back)
            ops.append(.cursorBack(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x45: // 'E' CNL (Cursor Next Line)
            ops.append(.cursorNextLine(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x46: // 'F' CPL (Cursor Previous Line)
            ops.append(.cursorPrevLine(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x47: // 'G' CHA (Cursor Horizontal Absolute, 1-based)
            ops.append(.cursorHorizontalAbsolute(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x64: // 'd' VPA (Vertical Position Absolute, 1-based)
            ops.append(.cursorVerticalAbsolute(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x50: // 'P' DCH (Delete Characters)
            ops.append(.deleteCharacters(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x40: // '@' ICH (Insert Blank Characters)
            ops.append(.insertCharacters(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x58: // 'X' ECH (Erase Characters)
            ops.append(.eraseCharacters(max(1, parseSingleCsiInt(trimmed, defaultValue: 1))))
        case 0x73: // 's' SCOSC (Save Cursor)
            if trimmed.isEmpty {
                ops.append(.saveCursor)
            }
        case 0x75: // 'u' SCORC (Restore Cursor)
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
        // Support both semicolon (`38;2;r;g;b`) and ISO colon (`38:2::r:g:b`) separators.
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
                        // Handle both `38;2;r;g;b` and ISO `38:2:colorspace:r:g:b` (when parts[i+2] is empty)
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

// MARK: - O(1) Incremental Terminal Line Index (Eliminates Full-Buffer `\n` Splits)

/// Tracks UTF-16 line start offsets and line lengths incrementally in O(1) per append/trim/clear,
/// replacing O(240KB) `storage.string.split("\n")` scans for OSC 133, viewport scroll, and VT100 edits.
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

    /// Updates offsets in O(removed lines) after deleting `utf16Length` code units from the front.
    /// Returns the number of `"\n"` separators removed.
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

// MARK: - Pure Testable VT100 Virtual Screen Engine (`\r` Overwrite, EL, ED, CUP, Alt-Screen)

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
    public private(set) var trimmedLineOffset: Int = 0
    public var viewportCols: Int
    public var viewportRows: Int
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

    public mutating func resetAll<B: OrbitTerminalTextBacking>(backing: inout B) where B.Snapshot == Snapshot {
        isAlternateScreen = false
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

        case let .eraseInLine(mode):
            applyEraseInLine(mode: mode, backing: &backing, effect: &effect)

        case let .eraseInDisplay(mode):
            applyEraseInDisplay(mode: mode, backing: &backing, effect: &effect)

        case let .cursorUp(n):
            cursorRow = max(viewportOriginRow, cursorRow - max(1, n))
            isCursorAtLineEnd = false

        case let .cursorDown(n):
            cursorRow = min(viewportBottomRow, cursorRow + max(1, n))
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

        case .saveCursor:
            savedCursor = OrbitTerminalSavedCursor(row: max(0, cursorRow - viewportOriginRow), col: cursorCol)

        case .restoreCursor:
            if let saved = savedCursor {
                cursorRow = viewportOriginRow + min(max(0, viewportRows - 1), saved.row)
                cursorCol = max(0, saved.col)
                isCursorAtLineEnd = false
            }

        case .reverseIndex:
            if cursorRow > viewportOriginRow {
                cursorRow -= 1
                isCursorAtLineEnd = false
            } else if isAlternateScreen {
                backing.insert("\n", atUtf16Location: 0, style: OrbitTerminalRichStyle())
                lineIndex.didInsertEmptyLineAtTop()
                while lineIndex.trackedLineCount > viewportRows,
                      let lastRange = lineIndex.lineRange(at: lineIndex.trackedLineCount - 1) {
                    let deleteStart = max(0, lastRange.location - 1)
                    let deleteLen = backing.utf16Length - deleteStart
                    if deleteLen > 0 {
                        backing.deleteCharacters(in: NSRange(location: deleteStart, length: deleteLen))
                    }
                    let prevRow = lineIndex.trackedLineCount - 2
                    let prevLen = lineIndex.lineRange(at: prevRow)?.length ?? 0
                    lineIndex.didTruncate(atRow: prevRow, keepingUtf16LengthInRow: prevLen)
                }
                isCursorAtLineEnd = false
                effect.didMutateExistingRange = true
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

        // O(chunk) fast path when streaming sequentially at the end of the primary buffer.
        if !isAlternateScreen && isCursorAtLineEnd && cursorRow == lineIndex.trackedLineCount - 1 {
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

    private mutating func applyNewline<B: OrbitTerminalTextBacking>(
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        if cursorRow + 1 < lineIndex.trackedLineCount {
            cursorRow += 1
            cursorCol = 0
            isCursorAtLineEnd = false
            return
        }
        if isAlternateScreen && lineIndex.trackedLineCount >= viewportRows {
            if let firstRange = lineIndex.lineRange(at: 0) {
                let deleteLen = min(backing.utf16Length, firstRange.length + 1)
                if deleteLen > 0 {
                    backing.deleteCharacters(in: NSRange(location: 0, length: deleteLen))
                }
                _ = lineIndex.didPopFirstLine()
            }
            backing.append("\n", style: OrbitTerminalRichStyle())
            lineIndex.didAppendNewLine()
            cursorRow = lineIndex.trackedLineCount - 1
            cursorCol = 0
            isCursorAtLineEnd = true
            effect.didMutateExistingRange = true
            return
        }
        ensureLineExists(cursorRow, backing: &backing)
        backing.append("\n", style: OrbitTerminalRichStyle())
        lineIndex.didAppendNewLine()
        cursorRow = lineIndex.trackedLineCount - 1
        cursorCol = 0
        isCursorAtLineEnd = true
    }

    private mutating func writeSingleLineSegment<B: OrbitTerminalTextBacking>(
        _ segment: String,
        style: OrbitTerminalRichStyle,
        backing: inout B,
        effect: inout OrbitTerminalVt100ApplyEffect
    ) where B.Snapshot == Snapshot {
        ensureLineExists(cursorRow, backing: &backing)
        guard let lineRange = lineIndex.lineRange(at: cursorRow) else { return }

        // Fast path if writing at end of an empty line at the bottom of the buffer.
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
        case 0: // Cursor to end of line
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

        case 1: // Start of line through cursor (inclusive), preserving alignment with spaces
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

        case 2: // Entire line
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
        case 0: // Cursor to end of screen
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

        case 1: // Start of viewport through cursor (inclusive)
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

        case 2: // Entire visible screen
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

        case 3: // Entire screen + scrollback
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

    private static func utf16Offset(ofCharColumn targetCol: Int, in lineStr: String) -> Int {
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

/// Pure, AppKit-free VT100 terminal screen facade for deterministic unit testing of `\r` overwrite,
/// `CSI K` (`EL`), `CSI J` (`ED`), `CSI H`/`f` (`CUP`), `CSI A/B/C/D/G`, `CSI ?1049h`/`l` Alt-Screen,
/// and O(1) incremental `trackedLineCount`.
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
    case horizontal // side-by-side (`⌘⇧D`)
    case vertical   // top-bottom (`⌘⌥D`)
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
        default: // 4 panes: [0 | 1] over [2 | 3]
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

// MARK: - Observable Terminal Surface Snapshot (OSC 133, Search, Stream Health, Title)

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

// MARK: - Nonisolated Lifecycle Handle (Occlusion-Aware Condition Gate)

private final class OrbitTerminalLifecycleHandle: @unchecked Sendable {
    private struct State {
        var stopped: Bool = false
        var generation: UInt64 = 0
        var isSurfaceVisible: Bool = false
        var isAppVisible: Bool = true
        var byteStream: FfiTerminalByteStream?
        var inputContinuation: AsyncStream<Data>.Continuation?
        var inputWriterTask: Task<Void, Never>?
        var resizeDebounceTask: Task<Void, Never>?
    }

    private let condition = NSCondition()
    private var state = State()

    var isStopped: Bool {
        condition.lock()
        defer { condition.unlock() }
        return state.stopped
    }

    var isEffectivelyVisible: Bool {
        condition.lock()
        defer { condition.unlock() }
        return state.isSurfaceVisible && state.isAppVisible
    }

    func setVisibility(surfaceVisible: Bool, appVisible: Bool) {
        condition.lock()
        let wasVisible = state.isSurfaceVisible && state.isAppVisible
        state.isSurfaceVisible = surfaceVisible
        state.isAppVisible = appVisible
        let nowVisible = state.isSurfaceVisible && state.isAppVisible
        if !wasVisible && nowVisible {
            condition.broadcast()
        }
        condition.unlock()
    }

    func waitWhileHidden(generation: UInt64, maxSeconds: TimeInterval) {
        let deadline = Date(timeIntervalSinceNow: max(0.05, maxSeconds))
        condition.lock()
        defer { condition.unlock() }
        while !state.stopped
            && state.generation == generation
            && !(state.isSurfaceVisible && state.isAppVisible) {
            if !condition.wait(until: deadline) {
                break
            }
        }
    }

    func currentGeneration() -> UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return state.generation
    }

    func prepareForReconnect() -> (generation: UInt64, previousStream: FfiTerminalByteStream?) {
        condition.lock()
        defer { condition.unlock() }
        state.stopped = false
        state.generation &+= 1
        let prev = state.byteStream
        state.byteStream = nil
        condition.broadcast()
        return (state.generation, prev)
    }

    func isValid(generation: UInt64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return !state.stopped && state.generation == generation
    }

    func setStream(_ stream: FfiTerminalByteStream, expectedGeneration: UInt64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !state.stopped, state.generation == expectedGeneration else { return false }
        state.byteStream = stream
        return true
    }

    func setInputPipeline(
        continuation: AsyncStream<Data>.Continuation,
        writerTask: Task<Void, Never>
    ) {
        condition.lock()
        let old: (AsyncStream<Data>.Continuation?, Task<Void, Never>?)
        if state.stopped {
            old = (continuation, writerTask)
        } else {
            old = (state.inputContinuation, state.inputWriterTask)
            state.inputContinuation = continuation
            state.inputWriterTask = writerTask
        }
        condition.unlock()
        old.0?.finish()
        old.1?.cancel()
    }

    func setResizeTask(_ task: Task<Void, Never>?) {
        condition.lock()
        let old = state.resizeDebounceTask
        state.resizeDebounceTask = state.stopped ? nil : task
        condition.unlock()
        old?.cancel()
    }

    func yieldInput(_ data: Data) {
        condition.lock()
        let cont = state.stopped ? nil : state.inputContinuation
        condition.unlock()
        cont?.yield(data)
    }

    func stopAndExtractStream() -> FfiTerminalByteStream? {
        condition.lock()
        state.stopped = true
        state.generation &+= 1
        let stream = state.byteStream
        let cont = state.inputContinuation
        let writer = state.inputWriterTask
        let resize = state.resizeDebounceTask
        state.byteStream = nil
        state.inputContinuation = nil
        state.inputWriterTask = nil
        state.resizeDebounceTask = nil
        condition.broadcast()
        condition.unlock()
        resize?.cancel()
        cont?.finish()
        writer?.cancel()
        return stream
    }
}

// MARK: - Nonisolated Theme Context & NSTextStorage VT100 Backing

private struct OrbitTerminalThemeStyleContext {
    let isDark: Bool
    let themeBgColor: NSColor
    let themeFgColor: NSColor
    let monoRegular: NSFont
    let monoBold: NSFont
    let monoItalic: NSFont
    let monoBoldItalic: NSFont
    let defaultTextAttributes: [NSAttributedString.Key: Any]
    let defaultFgAttrKey: NSAttributedString.Key
    let defaultDimFgAttrKey: NSAttributedString.Key

    func attributes(for style: OrbitTerminalRichStyle) -> [NSAttributedString.Key: Any] {
        if style.isDefault {
            return defaultTextAttributes
        }
        let baseFg: NSColor
        if let fgColor = style.span.fg {
            baseFg = NSColor.orbitHex(OrbitAnsiParser.resolveColorHex(fgColor, isDark: isDark))
        } else {
            baseFg = themeFgColor
        }
        let baseBg: NSColor?
        if let bgColor = style.span.bg {
            baseBg = NSColor.orbitHex(OrbitAnsiParser.resolveColorHex(bgColor, isDark: isDark))
        } else {
            baseBg = nil
        }

        let resolvedFg: NSColor
        let resolvedBg: NSColor?
        if style.reverseVideo {
            resolvedFg = baseBg ?? themeBgColor
            resolvedBg = baseFg
        } else {
            resolvedFg = style.span.dim ? baseFg.withAlphaComponent(0.62) : baseFg
            resolvedBg = baseBg
        }

        let font: NSFont
        switch (style.span.bold, style.span.italic) {
        case (true, true): font = monoBoldItalic
        case (true, false): font = monoBold
        case (false, true): font = monoItalic
        case (false, false): font = monoRegular
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: resolvedFg,
        ]
        if style.span.fg == nil && !style.reverseVideo {
            if style.span.dim {
                attrs[defaultDimFgAttrKey] = true
            } else {
                attrs[defaultFgAttrKey] = true
            }
        }
        if let resolvedBg {
            attrs[.backgroundColor] = resolvedBg
        }
        if style.span.underline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if style.span.strike {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        return attrs
    }
}

private struct OrbitTerminalTextStorageBacking: OrbitTerminalTextBacking {
    let storage: NSTextStorage
    let theme: OrbitTerminalThemeStyleContext

    var utf16Length: Int {
        storage.length
    }

    func substring(in range: NSRange) -> String {
        let ns = storage.string as NSString
        guard range.location >= 0, NSMaxRange(range) <= ns.length else { return "" }
        return ns.substring(with: range)
    }

    mutating func append(_ text: String, style: OrbitTerminalRichStyle) {
        guard !text.isEmpty else { return }
        storage.append(NSAttributedString(string: text, attributes: theme.attributes(for: style)))
    }

    mutating func insert(_ text: String, atUtf16Location location: Int, style: OrbitTerminalRichStyle) {
        guard !text.isEmpty else { return }
        let clamped = min(max(0, location), storage.length)
        storage.insert(NSAttributedString(string: text, attributes: theme.attributes(for: style)), at: clamped)
    }

    mutating func replaceCharacters(in range: NSRange, with text: String, style: OrbitTerminalRichStyle) {
        guard range.location >= 0, NSMaxRange(range) <= storage.length else { return }
        storage.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: theme.attributes(for: style)))
    }

    mutating func deleteCharacters(in range: NSRange) {
        guard range.location >= 0, NSMaxRange(range) <= storage.length, range.length > 0 else { return }
        storage.deleteCharacters(in: range)
    }

    mutating func clearAll() {
        if storage.length > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
        }
    }

    func safeComposedCutEnd(atUtf16Index index: Int) -> Int {
        let ns = storage.string as NSString
        guard ns.length > 0 else { return 0 }
        let clamped = min(max(0, index), ns.length - 1)
        return min(ns.length, NSMaxRange(ns.rangeOfComposedCharacterSequence(at: clamped)))
    }

    func makeSnapshot() -> NSAttributedString {
        NSAttributedString(attributedString: storage)
    }

    mutating func restoreSnapshot(_ snapshot: NSAttributedString) {
        storage.setAttributedString(snapshot)
    }
}

// MARK: - Native Terminal Host NSView (`GhosttyKit` Metal Hook + Styled ANSI/VT100 PTY Engine)

@MainActor
public final class OrbitTerminalHostNSView: NSView, NSTextViewDelegate {
    public enum EngineKind: String, Sendable {
        case ghosttyMetal = "libghostty"
        case nativePtyFallback = "Orbit PTY"
    }

    private static let maxDisplayedUtf16Length: Int = 240_000
    private static let trimmedDisplayedUtf16Length: Int = 180_000
    private nonisolated static let maxHiddenOpsCount: Int = 8_000
    private static let maxLinkScanWindowUtf16: Int = 32_768
    private static let linkScanDebounceNs: UInt64 = 90_000_000
    private static let linkScanMaxDelayNs: UInt64 = 250_000_000
    private static let resizeDebounceNs: UInt64 = 100_000_000
    private static let defaultFgAttrKey = NSAttributedString.Key("orbitDefaultFg")
    private static let defaultDimFgAttrKey = NSAttributedString.Key("orbitDefaultDimFg")
    private nonisolated static let linkScanQueue = DispatchQueue(label: "dev.orbit.terminal.link-scan", qos: .utility)

    public let hostId: String
    public let terminalId: String
    public let slotFallback: UInt8?
    public private(set) var engineKind: EngineKind
    public let surfaceState = OrbitTerminalSurfaceState()

    // Workbench callbacks wired by `OrbitMacTerminalWorkbenchView`
    public var onResizeSession: ((UInt16, UInt16) -> Void)?
    public var onWriteSessionBytes: ((Data) -> Void)?
    public var onOpenURL: ((URL) -> Void)?
    public var onOpenWorkspaceFile: ((String, Int?, Int?) -> Void)?
    public var onSendSelectionToComposer: ((String) -> Void)?
    public var onSearchShortcut: (() -> Void)?
    public var onZoomDeltaShortcut: ((CGFloat) -> Void)?
    public var onResetZoomShortcut: (() -> Void)?
    public var onSplitHorizontalShortcut: (() -> Void)?
    public var onSplitVerticalShortcut: (() -> Void)?
    public var onJumpOscBlockShortcut: ((OrbitOsc133NavigationDirection) -> Void)?
    public var onSwitchPaneFocusShortcut: ((OrbitTerminalPaneFocusDirection) -> Void)?
    public var onDidFocusTerminal: (() -> Void)?

    private weak var desktop: OrbitDesktopCore?
    private var relaySession: FfiTermRelaySession?
    private let lifecycle = OrbitTerminalLifecycleHandle()
    private var hasStartedBridge = false
    private var isTornDown = false

    private let scrollView = NSScrollView()
    private let textView = OrbitPtyFallbackTextView()
    private var pendingHiddenOps: [OrbitTerminalOutputOp] = []
    private var pendingHiddenResync = false
    private var osc133Tracker = OrbitOsc133Tracker()
    private var vt100 = OrbitTerminalVt100Core<NSAttributedString>(
        cols: 100,
        rows: 30,
        maxUtf16Length: OrbitTerminalHostNSView.maxDisplayedUtf16Length,
        trimmedUtf16Length: OrbitTerminalHostNSView.trimmedDisplayedUtf16Length
    )
    private var lastCols: UInt16 = 100
    private var lastRows: UInt16 = 30
    private var fontSize: CGFloat
    private var lastAppliedPalette: OrbitPalette? = nil
    private var lastAppliedFontSize: CGFloat = 0

    // Semantic theme colors & font variants derived exclusively from `OrbitPalette`
    private var activePalette: OrbitPalette = .raycastObsidian
    private var themeBgColor: NSColor = NSColor(OrbitPalette.raycastObsidian.code)
    private var themeFgColor: NSColor = NSColor(OrbitPalette.raycastObsidian.fgPrimary)
    private var cachedMonoRegular: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private var cachedMonoBold: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .bold)
    private var cachedMonoItalic: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private var cachedMonoBoldItalic: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .bold)
    private var cachedTextAttributes: [NSAttributedString.Key: Any] = [:]

    // Debounced off-main-thread link scanning state
    private var linkScanGeneration: UInt64 = 0
    private var pendingLinkScanVirtualRange: Range<Int>? = nil
    private var linkScanPendingSinceNs: UInt64? = nil
    private var linkScanDebounceTask: Task<Void, Never>? = nil
    private var windowVisibilityObservers: [NSObjectProtocol] = []

    // In-terminal search state (non-destructive layoutManager temporary highlights)
    private var searchQuery: String = ""
    private var searchCaseSensitive: Bool = false
    private var searchRegex: Bool = false
    private var searchMatchRanges: [NSRange] = []
    private var searchActiveMatchIdx: Int = 0

    #if canImport(GhosttyKit)
    private var ghosttyApp: ghostty_app_t?
    private var ghosttySurface: ghostty_surface_t?
    #endif

    public override var acceptsFirstResponder: Bool { true }

    /// O(1) incremental line count maintained across appends, overwrites, trims, clears, and alt-screen switches.
    public var trackedLineCount: Int {
        vt100.trackedLineCount
    }

    public var isAlternateScreenActive: Bool {
        vt100.isAlternateScreen
    }

    init(
        hostId: String,
        terminalId: String,
        slotFallback: UInt8?,
        desktop: OrbitDesktopCore?,
        isDark: Bool,
        fontSize: CGFloat,
        palette: OrbitPalette? = nil
    ) {
        self.hostId = hostId
        self.terminalId = terminalId
        self.slotFallback = slotFallback
        self.desktop = desktop
        self.fontSize = fontSize
        self.engineKind = .nativePtyFallback
        let resolvedPalette = palette ?? (isDark ? .raycastObsidian : .light)
        self.activePalette = resolvedPalette
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 380))
        wantsLayer = true
        setupSurface(palette: resolvedPalette)
        OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] appVisible in
            self?.syncVisibilityState(appVisible: appVisible)
        }
        syncVisibilityState(appVisible: OrbitMacAppVisibilityState.shared.isVisible)
        startPipelinesIfNeeded()
    }

    deinit {
        if let streamToClose = lifecycle.stopAndExtractStream() {
            DispatchQueue.global(qos: .utility).async {
                streamToClose.close()
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func attachDesktopIfNeeded(_ nextDesktop: OrbitDesktopCore?) {
        guard !isTornDown, desktop == nil, let nextDesktop else { return }
        desktop = nextDesktop
        startPipelinesIfNeeded()
    }

    public func focusTerminal() {
        window?.makeFirstResponder(textView)
    }

    public func sendRawInputBytes(_ data: Data) {
        sendInputBytes(data)
    }

    public func runCommandLine(_ command: String) {
        let trimmed = command.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, let data = "\(trimmed)\r".data(using: .utf8) else { return }
        sendInputBytes(data)
    }

    public func reconnectStream() {
        guard !isTornDown, desktop != nil else { return }
        surfaceState.streamStatus = .connecting
        let prep = lifecycle.prepareForReconnect()
        if let prev = prep.previousStream {
            DispatchQueue.global(qos: .utility).async {
                prev.close()
            }
        }
        startReaderThread(generation: prep.generation)
    }

    private func startPipelinesIfNeeded() {
        guard !isTornDown, !hasStartedBridge, desktop != nil else { return }
        hasStartedBridge = true
        startInputPipeline()
        startBridge()
    }

    private func setupSurface(palette: OrbitPalette) {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.delegate = self
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.linkTextAttributes = [
            .foregroundColor: NSColor(palette.accentSky),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        textView.onRawInputBytes = { [weak self] data in
            self?.sendInputBytes(data)
        }
        textView.onClearRequested = { [weak self] in
            self?.clearDisplay()
        }
        textView.onSearchRequested = { [weak self] in
            self?.onSearchShortcut?()
        }
        textView.onZoomDeltaRequested = { [weak self] delta in
            self?.onZoomDeltaShortcut?(delta)
        }
        textView.onResetZoomRequested = { [weak self] in
            self?.onResetZoomShortcut?()
        }
        textView.onSplitVerticalRequested = { [weak self] in
            self?.onSplitVerticalShortcut?()
        }
        textView.onSplitHorizontalRequested = { [weak self] in
            self?.onSplitHorizontalShortcut?()
        }
        textView.onJumpOscBlockRequested = { [weak self] dir in
            self?.onJumpOscBlockShortcut?(dir)
        }
        textView.onSwitchPaneFocusRequested = { [weak self] dir in
            self?.onSwitchPaneFocusShortcut?(dir)
        }
        textView.onSendSelectionToComposer = { [weak self] selection in
            self?.onSendSelectionToComposer?(selection)
        }
        textView.onDidFocus = { [weak self] in
            self?.onDidFocusTerminal?()
        }
        textView.onRequestCursorUtf16Offset = { [weak self] in
            self?.currentCursorUtf16OffsetWithoutOverlay() ?? 0
        }
        scrollView.documentView = textView

        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyTheme(palette: palette, fontSize: fontSize)
    }

    public func applyTheme(isDark: Bool, fontSize: CGFloat) {
        applyTheme(palette: isDark ? .raycastObsidian : .light, fontSize: fontSize)
    }

    public func applyTheme(palette: OrbitPalette, fontSize: CGFloat) {
        let paletteChanged = lastAppliedPalette != palette
        let fontChanged = abs(lastAppliedFontSize - fontSize) > 0.01
        guard paletteChanged || fontChanged else { return }
        lastAppliedPalette = palette
        lastAppliedFontSize = fontSize
        self.activePalette = palette
        self.fontSize = fontSize

        let bg = NSColor(palette.code)
        let fg = NSColor(palette.fgPrimary)
        let linkColor = NSColor(palette.accentSky)
        themeBgColor = bg
        themeFgColor = fg

        let monoFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let boldFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
        let fontManager = NSFontManager.shared
        cachedMonoRegular = monoFont
        cachedMonoBold = boldFont
        cachedMonoItalic = fontManager.convert(monoFont, toHaveTrait: .italicFontMask)
        cachedMonoBoldItalic = fontManager.convert(boldFont, toHaveTrait: .italicFontMask)

        cachedTextAttributes = [
            .font: monoFont,
            .foregroundColor: fg,
            Self.defaultFgAttrKey: true,
        ]
        scrollView.backgroundColor = bg
        textView.backgroundColor = bg
        textView.textColor = fg
        textView.font = monoFont
        textView.insertionPointColor = fg
        textView.linkTextAttributes = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]

        // Retint existing unstyled runs when font/theme changes
        if let storage = textView.textStorage, storage.length > 0 {
            let hadMarked = textView.hasMarkedText()
            if hadMarked {
                textView.detachMarkedTextOverlayFromStorage()
            }
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            if fontChanged {
                storage.enumerateAttribute(.font, in: fullRange, options: []) { val, range, _ in
                    let oldFont = val as? NSFont
                    let traits = oldFont.map { fontManager.traits(of: $0) } ?? []
                    let isBold = traits.contains(.boldFontMask)
                    let isItalic = traits.contains(.italicFontMask)
                    let replacement: NSFont
                    switch (isBold, isItalic) {
                    case (true, true): replacement = cachedMonoBoldItalic
                    case (true, false): replacement = cachedMonoBold
                    case (false, true): replacement = cachedMonoItalic
                    case (false, false): replacement = cachedMonoRegular
                    }
                    storage.addAttribute(.font, value: replacement, range: range)
                }
            }
            if paletteChanged {
                let dimFg = fg.withAlphaComponent(0.62)
                storage.enumerateAttribute(Self.defaultFgAttrKey, in: fullRange, options: []) { val, range, _ in
                    if (val as? Bool) == true {
                        storage.addAttribute(.foregroundColor, value: fg, range: range)
                    }
                }
                storage.enumerateAttribute(Self.defaultDimFgAttrKey, in: fullRange, options: []) { val, range, _ in
                    if (val as? Bool) == true {
                        storage.addAttribute(.foregroundColor, value: dimFg, range: range)
                    }
                }
                storage.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { val, range, _ in
                    if val == nil {
                        storage.addAttribute(.foregroundColor, value: fg, range: range)
                    }
                }
            }
            storage.endEditing()
            if hadMarked {
                reattachImeOverlayIfNeeded()
            }
        }

        if fontChanged {
            propagateResizeIfNeeded()
        }
    }

    private func makeThemeStyleContext() -> OrbitTerminalThemeStyleContext {
        OrbitTerminalThemeStyleContext(
            isDark: activePalette.isDark,
            themeBgColor: themeBgColor,
            themeFgColor: themeFgColor,
            monoRegular: cachedMonoRegular,
            monoBold: cachedMonoBold,
            monoItalic: cachedMonoItalic,
            monoBoldItalic: cachedMonoBoldItalic,
            defaultTextAttributes: cachedTextAttributes,
            defaultFgAttrKey: Self.defaultFgAttrKey,
            defaultDimFgAttrKey: Self.defaultDimFgAttrKey
        )
    }

    private func currentCursorUtf16OffsetWithoutOverlay() -> Int {
        guard let storage = textView.textStorage else { return 0 }
        let backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())
        return vt100.cursorUtf16Offset(in: backing)
    }

    private func reattachImeOverlayIfNeeded() {
        guard textView.hasMarkedText() else { return }
        let cursorOffset = currentCursorUtf16OffsetWithoutOverlay()
        textView.reattachMarkedTextOverlayToStorage(at: cursorOffset, baseAttributes: cachedTextAttributes)
    }

    public override func layout() {
        super.layout()
        propagateResizeIfNeeded()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installWindowVisibilityObservers()
        syncVisibilityState(appVisible: OrbitMacAppVisibilityState.shared.isVisible)
        propagateResizeIfNeeded()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        syncVisibilityState(appVisible: OrbitMacAppVisibilityState.shared.isVisible)
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        syncVisibilityState(appVisible: OrbitMacAppVisibilityState.shared.isVisible)
    }

    private func removeWindowVisibilityObservers() {
        guard !windowVisibilityObservers.isEmpty else { return }
        let center = NotificationCenter.default
        for token in windowVisibilityObservers {
            center.removeObserver(token)
        }
        windowVisibilityObservers.removeAll(keepingCapacity: false)
    }

    private func installWindowVisibilityObservers() {
        removeWindowVisibilityObservers()
        guard let win = window else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncVisibilityState(appVisible: OrbitMacAppVisibilityState.shared.isVisible)
                }
            }
            windowVisibilityObservers.append(token)
        }
    }

    private var isSurfaceVisiblyMounted: Bool {
        guard let win = window, !isHiddenOrHasHiddenAncestor else { return false }
        if win.isMiniaturized { return false }
        return win.occlusionState.contains(.visible)
    }

    private func syncVisibilityState(appVisible: Bool) {
        let surfaceVisible = isSurfaceVisiblyMounted
        lifecycle.setVisibility(surfaceVisible: surfaceVisible, appVisible: appVisible)
        if surfaceVisible && appVisible {
            flushPendingHiddenOutputIfVisible()
            if pendingLinkScanVirtualRange != nil {
                scheduleDebouncedLinkScan()
            }
        }
    }

    public var displayedText: String {
        textView.plainTextExcludingMarkedOverlay()
    }

    /// Returns the last `maxLines` lines of plain text in O(tail length) without splitting the entire 240KB buffer.
    public func recentPlainTail(maxLines: Int = 80) -> String {
        guard maxLines > 0, let storage = textView.textStorage, storage.length > 0 else { return "" }
        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }
        defer {
            if hadMarked {
                reattachImeOverlayIfNeeded()
            }
        }
        let total = vt100.trackedLineCount
        if total <= maxLines {
            return storage.string
        }
        let startRow = max(0, total - maxLines)
        guard let startRange = vt100.lineIndex.lineRange(at: startRow) else {
            return storage.string
        }
        let ns = storage.string as NSString
        guard startRange.location < ns.length else { return "" }
        return ns.substring(from: startRange.location)
    }

    public func clearDisplay() {
        pendingHiddenOps.removeAll(keepingCapacity: true)
        pendingHiddenResync = false
        cancelPendingLinkScan()
        linkScanGeneration &+= 1
        pendingLinkScanVirtualRange = nil
        osc133Tracker.reset()
        surfaceState.oscBlocks = []
        surfaceState.selectedOscBlockId = nil
        clearSearchHighlights()
        textView.discardInlineMarkedText()
        if let storage = textView.textStorage {
            storage.beginEditing()
            var backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())
            vt100.resetAll(backing: &backing)
            storage.endEditing()
        } else {
            textView.string = ""
        }
    }

    // MARK: - OSC 133 Navigation & Block Extraction (O(1) Indexed Line Access)

    public func jumpToOscBlock(direction: OrbitOsc133NavigationDirection) {
        let blocks = surfaceState.oscBlocks
        guard !blocks.isEmpty else { return }
        let currentRow = currentViewportTopLine()
        guard let target = OrbitOsc133Tracker.findAdjacentBlock(
            blocks: blocks,
            currentViewportRow: currentRow,
            direction: direction,
            selectedBlockId: surfaceState.selectedOscBlockId
        ) else {
            return
        }
        surfaceState.selectedOscBlockId = target.id
        scrollToLine(target.promptRow)
    }

    public func selectAndScrollToOscBlock(_ block: OrbitOsc133CommandBlock) {
        surfaceState.selectedOscBlockId = block.id
        scrollToLine(block.promptRow)
    }

    public func extractOutput(for block: OrbitOsc133CommandBlock, maxLines: Int = 200) -> String {
        guard let storage = textView.textStorage else { return "" }
        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }
        defer {
            if hadMarked {
                reattachImeOverlayIfNeeded()
            }
        }
        let backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())
        let total = vt100.trackedLineCount
        return OrbitOsc133Tracker.extractBlockOutput(
            block: block,
            readLine: { idx in
                vt100.readLine(at: idx, in: backing)
            },
            bufferLength: total,
            maxLines: maxLines
        )
    }

    public func scrollToLine(_ targetLine: Int) {
        guard let storage = textView.textStorage, storage.length > 0 else { return }
        let clampedLine = min(max(0, targetLine), max(0, vt100.trackedLineCount - 1))
        let offset = vt100.lineIndex.lineRange(at: clampedLine)?.location ?? 0
        let targetRange = NSRange(location: min(offset, max(0, storage.length - 1)), length: 0)
        textView.scrollRangeToVisible(targetRange)
    }

    private func currentViewportTopLine() -> Int {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return 0 }
        let visibleRect = scrollView.documentVisibleRect
        let topPoint = NSPoint(x: 4, y: max(0, visibleRect.minY + 4))
        let glyphIdx = lm.glyphIndex(for: topPoint, in: tc)
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        return vt100.lineIndex.lineIndex(forUtf16Offset: charIdx)
    }

    // MARK: - In-Terminal Search (`⌘F`, `⌘G` / `⌘⇧G`, Case, Regex)

    public func updateSearch(query: String, caseSensitive: Bool, isRegex: Bool) {
        searchQuery = query
        searchCaseSensitive = caseSensitive
        searchRegex = isRegex
        recomputeSearchMatches(scrollToActive: true)
    }

    public func stepSearchMatch(delta: Int) {
        guard !searchMatchRanges.isEmpty else { return }
        let count = searchMatchRanges.count
        searchActiveMatchIdx = ((searchActiveMatchIdx + delta) % count + count) % count
        surfaceState.searchActiveIndex = searchActiveMatchIdx + 1
        applySearchHighlights(scrollToActive: true)
    }

    public func clearSearch() {
        searchQuery = ""
        searchMatchRanges = []
        searchActiveMatchIdx = 0
        surfaceState.searchMatchCount = 0
        surfaceState.searchActiveIndex = 0
        surfaceState.searchRegexError = nil
        clearSearchHighlights()
    }

    private func recomputeSearchMatches(scrollToActive: Bool) {
        clearSearchHighlights()
        searchMatchRanges = []
        surfaceState.searchRegexError = nil

        guard !searchQuery.isEmpty else {
            surfaceState.searchMatchCount = 0
            surfaceState.searchActiveIndex = 0
            return
        }

        let nsText = textView.string as NSString
        guard nsText.length > 0 else {
            surfaceState.searchMatchCount = 0
            surfaceState.searchActiveIndex = 0
            return
        }

        let maxMatches = 1_500
        if searchRegex {
            var options: NSRegularExpression.Options = []
            if !searchCaseSensitive { options.insert(.caseInsensitive) }
            do {
                let regex = try NSRegularExpression(pattern: searchQuery, options: options)
                let fullRange = NSRange(location: 0, length: nsText.length)
                regex.enumerateMatches(in: textView.string, options: [], range: fullRange) { match, _, stop in
                    guard let match, match.range.length > 0 else { return }
                    searchMatchRanges.append(match.range)
                    if searchMatchRanges.count >= maxMatches {
                        stop.pointee = true
                    }
                }
            } catch {
                surfaceState.searchRegexError = error.localizedDescription
                surfaceState.searchMatchCount = 0
                surfaceState.searchActiveIndex = 0
                return
            }
        } else {
            var options: NSString.CompareOptions = []
            if !searchCaseSensitive { options.insert(.caseInsensitive) }
            var searchStart = 0
            while searchStart < nsText.length && searchMatchRanges.count < maxMatches {
                let remaining = NSRange(location: searchStart, length: nsText.length - searchStart)
                let found = nsText.range(of: searchQuery, options: options, range: remaining)
                if found.location == NSNotFound || found.length == 0 {
                    break
                }
                searchMatchRanges.append(found)
                searchStart = NSMaxRange(found)
            }
        }

        surfaceState.searchMatchCount = searchMatchRanges.count
        if searchMatchRanges.isEmpty {
            searchActiveMatchIdx = 0
            surfaceState.searchActiveIndex = 0
        } else {
            searchActiveMatchIdx = min(searchActiveMatchIdx, searchMatchRanges.count - 1)
            surfaceState.searchActiveIndex = searchActiveMatchIdx + 1
            applySearchHighlights(scrollToActive: scrollToActive)
        }
    }

    private func clearSearchHighlights() {
        guard let lm = textView.layoutManager, let storage = textView.textStorage, storage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: storage.length)
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
    }

    private func applySearchHighlights(scrollToActive: Bool) {
        guard let lm = textView.layoutManager, let storage = textView.textStorage, storage.length > 0 else { return }
        let fullLen = storage.length
        lm.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: fullLen))
        let inactiveHighlight = NSColor(activePalette.warning).withAlphaComponent(0.28)
        let activeHighlight = NSColor(activePalette.warning).withAlphaComponent(0.58)
        for (idx, range) in searchMatchRanges.enumerated() {
            guard range.location >= 0, NSMaxRange(range) <= fullLen else { continue }
            lm.addTemporaryAttribute(
                .backgroundColor,
                value: idx == searchActiveMatchIdx ? activeHighlight : inactiveHighlight,
                forCharacterRange: range
            )
        }
        if scrollToActive, searchActiveMatchIdx < searchMatchRanges.count {
            let target = searchMatchRanges[searchActiveMatchIdx]
            if NSMaxRange(target) <= fullLen {
                textView.scrollRangeToVisible(target)
            }
        }
    }

    // MARK: - NSTextViewDelegate (Clickable URLs & Workspace File Paths)

    public func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let url: URL?
        if let direct = link as? URL {
            url = direct
        } else if let str = link as? String {
            url = URL(string: str)
        } else {
            url = nil
        }
        guard let url else { return false }

        if url.scheme == "orbit-file" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let path = comps?.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
            let line = comps?.queryItems?.first(where: { $0.name == "line" })?.value.flatMap(Int.init)
            let col = comps?.queryItems?.first(where: { $0.name == "col" })?.value.flatMap(Int.init)
            if !path.isEmpty {
                onOpenWorkspaceFile?(path, line, col)
                return true
            }
            return false
        }

        if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            if let onOpenURL {
                onOpenURL(url)
            } else if url.user == nil,
                      url.password == nil,
                      let host = url.host, !host.isEmpty,
                      let safeUrl = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(url.absoluteString) {
                NSWorkspace.shared.open(safeUrl)
            }
            return true
        }
        return false
    }

    // MARK: - Input & Output Pipelines (Occlusion-Aware Reader Loop)

    private func startInputPipeline() {
        guard let desktop else { return }
        let hostId = self.hostId
        let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
        let slotFallback = self.slotFallback
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        let writerTask = Task(priority: .userInitiated) {
            for await data in stream {
                if Task.isCancelled { break }
                await OrbitCoreExecutor.shared.run(lane: .userInteractive) {
                    var delivered = false
                    if !remoteTerminalId.isEmpty {
                        delivered = (try? desktop.writeTerminalInputByIdBytes(
                            hostId: hostId,
                            terminalId: remoteTerminalId,
                            bytes: data
                        )) != nil
                    }
                    if !delivered, let slot = slotFallback {
                        try? desktop.writeTerminalInputBytes(hostId: hostId, slot: slot, bytes: data)
                    }
                }
            }
        }
        lifecycle.setInputPipeline(continuation: continuation, writerTask: writerTask)
    }

    private func startBridge() {
        guard let desktop else { return }

        #if canImport(GhosttyKit)
        if startGhosttyMetalSurface(desktop: desktop) {
            engineKind = .ghosttyMetal
            return
        }
        #endif

        engineKind = .nativePtyFallback
        startReaderThread(generation: lifecycle.currentGeneration())
    }

    private func startReaderThread(generation: UInt64) {
        guard let desktop else { return }
        let hostId = self.hostId
        let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
        let slotFallback = self.slotFallback
        let handle = self.lifecycle

        let readerThread = Thread { [weak self] in
            guard handle.isValid(generation: generation) else { return }
            let stream: FfiTerminalByteStream
            do {
                stream = try desktop.openTerminalByteStream(
                    hostId: hostId,
                    terminalId: remoteTerminalId,
                    slotFallback: slotFallback
                )
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { [weak self] in
                    self?.surfaceState.streamStatus = .disconnected(message)
                }
                return
            }

            guard handle.setStream(stream, expectedGeneration: generation) else {
                stream.close()
                return
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown else { return }
                self.surfaceState.streamStatus = .live
            }

            var decoder = OrbitTerminalRichStreamDecoder()
            var pendingOps: [OrbitTerminalOutputOp] = []
            var pendingBytesCount = 0
            var pendingResync = false
            var lastFlushNs = DispatchTime.now().uptimeNanoseconds
            let visibleFlushIntervalNs: UInt64 = 16_000_000 // ~60–120Hz frame-coalesced flush
            let hiddenFlushIntervalNs: UInt64 = 250_000_000
            let maxBatchBytes = 16_384

            func flushIfNeeded() -> Bool {
                guard !pendingOps.isEmpty || pendingResync else {
                    return handle.isValid(generation: generation)
                }
                let batch = pendingOps
                let resync = pendingResync
                pendingOps = []
                pendingBytesCount = 0
                pendingResync = false
                lastFlushNs = DispatchTime.now().uptimeNanoseconds
                if !handle.isValid(generation: generation) { return false }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isTornDown else {
                        _ = handle.stopAndExtractStream()
                        return
                    }
                    self.appendRichOps(batch, isResync: resync)
                }
                return handle.isValid(generation: generation)
            }

            var disconnectReason: String? = nil

            while handle.isValid(generation: generation) {
                let isVisible = handle.isEffectivelyVisible
                let hasBuffered = !pendingOps.isEmpty || pendingResync
                let pollTimeoutMs = OrbitTerminalPollingPolicy.pollTimeoutMs(
                    isVisible: isVisible,
                    hasBufferedOutput: hasBuffered
                )
                let maybeChunk: FfiTerminalByteChunk?
                do {
                    maybeChunk = try stream.nextChunk(timeoutMs: pollTimeoutMs)
                } catch {
                    disconnectReason = error.localizedDescription
                    break
                }
                guard handle.isValid(generation: generation) else { break }
                guard let chunk = maybeChunk else {
                    if hasBuffered && (isVisible || pendingBytesCount >= maxBatchBytes) {
                        if !flushIfNeeded() {
                            break
                        }
                    }
                    // When hidden or occluded, sleep cleanly on the condition variable until either
                    // the view becomes visible again, tears down, or the idle wakeup expires.
                    if !handle.isEffectivelyVisible {
                        handle.waitWhileHidden(
                            generation: generation,
                            maxSeconds: OrbitTerminalPollingPolicy.hiddenIdleSleepSeconds
                        )
                    }
                    continue
                }
                if chunk.closed {
                    _ = flushIfNeeded()
                    disconnectReason = OrbitL10n.tr("Terminal session ended")
                    break
                }
                if chunk.isResync {
                    decoder.reset()
                    pendingOps.removeAll(keepingCapacity: true)
                    pendingBytesCount = 0
                    pendingResync = true
                }
                if !chunk.bytes.isEmpty {
                    let decodedOps = decoder.decode(chunk.bytes)
                    if !decodedOps.isEmpty {
                        pendingOps.append(contentsOf: decodedOps)
                        pendingBytesCount += chunk.bytes.count
                        if pendingOps.count > OrbitTerminalHostNSView.maxHiddenOpsCount {
                            pendingOps.removeFirst(pendingOps.count - (OrbitTerminalHostNSView.maxHiddenOpsCount / 2))
                            pendingResync = true
                        }
                    }
                }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let intervalNs = handle.isEffectivelyVisible ? visibleFlushIntervalNs : hiddenFlushIntervalNs
                if nowNs &- lastFlushNs >= intervalNs || pendingBytesCount >= maxBatchBytes {
                    if !flushIfNeeded() { break }
                }
            }
            stream.close()
            if handle.isValid(generation: generation) {
                let reason = disconnectReason
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.surfaceState.streamStatus = .disconnected(reason)
                }
            }
        }
        readerThread.name = "orbit.terminal.reader.\(terminalId)"
        readerThread.qualityOfService = .userInitiated
        readerThread.start()
    }

    #if canImport(GhosttyKit)
    private func startGhosttyMetalSurface(desktop: OrbitDesktopCore) -> Bool {
        _ = desktop
        return false
    }
    #endif

    /// Synthetic local slot identifiers (`"slot-1"`, etc.) address wire slots via `slotFallback`,
    /// whereas real daemon terminal UUIDs address by ID with automatic fallback to `slotFallback`.
    public static func effectiveRemoteTerminalId(_ rawId: String) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("slot-") {
            return ""
        }
        return trimmed
    }

    private func flushPendingHiddenOutputIfVisible() {
        guard !isTornDown, isSurfaceVisiblyMounted else { return }
        guard !pendingHiddenOps.isEmpty || pendingHiddenResync else { return }
        let ops = pendingHiddenOps
        let resync = pendingHiddenResync
        pendingHiddenOps.removeAll(keepingCapacity: true)
        pendingHiddenResync = false
        applyRichOpsToStorage(ops, isResync: resync)
    }

    private func appendRichOps(_ ops: [OrbitTerminalOutputOp], isResync: Bool) {
        guard !isTornDown else { return }
        if !isSurfaceVisiblyMounted || !OrbitMacAppVisibilityState.shared.isVisible {
            if isResync {
                pendingHiddenOps.removeAll(keepingCapacity: true)
                pendingHiddenResync = true
            }
            if !ops.isEmpty {
                pendingHiddenOps.append(contentsOf: ops)
                if pendingHiddenOps.count > Self.maxHiddenOpsCount {
                    pendingHiddenOps.removeFirst(pendingHiddenOps.count - (Self.maxHiddenOpsCount / 2))
                    pendingHiddenResync = true
                }
            }
            return
        }
        applyRichOpsToStorage(ops, isResync: isResync)
    }

    // MARK: - Debounced Background Link Scanning (Zero Main-Thread Regex Overhead)

    private func recordLinkScanDirty(virtualRange: Range<Int>?, mutatedExisting: Bool) {
        if vt100.isAlternateScreen {
            cancelPendingLinkScan()
            pendingLinkScanVirtualRange = nil
            if mutatedExisting {
                linkScanGeneration &+= 1
            }
            return
        }
        if mutatedExisting {
            linkScanGeneration &+= 1
        }
        if let virtualRange, virtualRange.upperBound > virtualRange.lowerBound {
            if let existing = pendingLinkScanVirtualRange {
                pendingLinkScanVirtualRange = min(existing.lowerBound, virtualRange.lowerBound)..<max(existing.upperBound, virtualRange.upperBound)
            } else {
                pendingLinkScanVirtualRange = virtualRange
            }
            scheduleDebouncedLinkScan()
        } else if mutatedExisting, let storage = textView.textStorage, storage.length > 0 {
            let base = vt100.lineIndex.baseOffset
            let start = max(0, storage.length - Self.maxLinkScanWindowUtf16)
            pendingLinkScanVirtualRange = (base + start)..<(base + storage.length)
            scheduleDebouncedLinkScan()
        }
    }

    private func cancelPendingLinkScan() {
        linkScanDebounceTask?.cancel()
        linkScanDebounceTask = nil
        linkScanPendingSinceNs = nil
    }

    private func scheduleDebouncedLinkScan() {
        guard !isTornDown, !vt100.isAlternateScreen else { return }
        guard isSurfaceVisiblyMounted && OrbitMacAppVisibilityState.shared.isVisible else { return }
        let nowNs = DispatchTime.now().uptimeNanoseconds
        if linkScanPendingSinceNs == nil {
            linkScanPendingSinceNs = nowNs
        }
        if let since = linkScanPendingSinceNs, nowNs &- since >= Self.linkScanMaxDelayNs {
            cancelPendingLinkScan()
            dispatchBackgroundLinkScan()
            return
        }
        linkScanDebounceTask?.cancel()
        linkScanDebounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.linkScanDebounceNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.linkScanDebounceTask = nil
            self.linkScanPendingSinceNs = nil
            self.dispatchBackgroundLinkScan()
        }
    }

    private func dispatchBackgroundLinkScan() {
        guard !isTornDown,
              !vt100.isAlternateScreen,
              let storage = textView.textStorage,
              storage.length >= 4,
              let dirtyVirtual = pendingLinkScanVirtualRange else {
            pendingLinkScanVirtualRange = nil
            return
        }
        pendingLinkScanVirtualRange = nil

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }
        let baseOffset = vt100.lineIndex.baseOffset
        let validLower = baseOffset
        let validUpper = baseOffset + storage.length
        let clampedLower = max(validLower, dirtyVirtual.lowerBound)
        let clampedUpper = min(validUpper, dirtyVirtual.upperBound)
        let finalLower: Int
        let finalUpper: Int
        if clampedUpper > clampedLower {
            if clampedUpper - clampedLower > Self.maxLinkScanWindowUtf16 {
                finalLower = clampedUpper - Self.maxLinkScanWindowUtf16
            } else {
                finalLower = clampedLower
            }
            finalUpper = clampedUpper
        } else {
            if hadMarked { reattachImeOverlayIfNeeded() }
            return
        }

        // Expand slightly to whole-line boundaries so links spanning adjacent chunks are always caught.
        let localStartRaw = max(0, finalLower - baseOffset)
        let localEndRaw = min(storage.length, finalUpper - baseOffset)
        let startRow = vt100.lineIndex.lineIndex(forUtf16Offset: localStartRaw)
        let endRow = vt100.lineIndex.lineIndex(forUtf16Offset: max(localStartRaw, localEndRaw - 1))
        let alignedStart = vt100.lineIndex.lineRange(at: startRow)?.location ?? localStartRaw
        let alignedEnd: Int
        if let endLineRange = vt100.lineIndex.lineRange(at: endRow) {
            alignedEnd = min(storage.length, NSMaxRange(endLineRange))
        } else {
            alignedEnd = localEndRaw
        }
        guard alignedEnd > alignedStart else {
            if hadMarked { reattachImeOverlayIfNeeded() }
            return
        }
        let scanLen = min(alignedEnd - alignedStart, Self.maxLinkScanWindowUtf16)
        let scanStart = alignedEnd - scanLen
        let nsStorage = storage.string as NSString
        let sliceText = nsStorage.substring(with: NSRange(location: scanStart, length: scanLen))
        if hadMarked {
            reattachImeOverlayIfNeeded()
        }

        // Fast pre-check before scheduling background queue work
        guard sliceText.contains("://") || (sliceText.contains("/") && sliceText.contains(".")) else {
            return
        }

        let expectedGeneration = linkScanGeneration
        let sliceVirtualStart = baseOffset + scanStart

        Self.linkScanQueue.async { [weak self] in
            let matches = OrbitTerminalLinkScanner.scan(text: sliceText)
            Task { @MainActor [weak self] in
                self?.applyScannedLinks(
                    matches,
                    sliceVirtualStart: sliceVirtualStart,
                    sliceUtf16Length: scanLen,
                    expectedGeneration: expectedGeneration
                )
            }
        }
    }

    private func applyScannedLinks(
        _ matches: [OrbitTerminalLinkMatch],
        sliceVirtualStart: Int,
        sliceUtf16Length: Int,
        expectedGeneration: UInt64
    ) {
        guard !isTornDown,
              !vt100.isAlternateScreen,
              linkScanGeneration == expectedGeneration,
              let storage = textView.textStorage,
              storage.length > 0 else {
            return
        }

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }
        defer {
            if hadMarked {
                reattachImeOverlayIfNeeded()
            }
        }

        let localBase = sliceVirtualStart - vt100.lineIndex.baseOffset
        let clearStart = max(0, localBase)
        let clearEnd = min(storage.length, localBase + sliceUtf16Length)
        guard clearEnd > clearStart else { return }

        storage.beginEditing()
        storage.removeAttribute(.link, range: NSRange(location: clearStart, length: clearEnd - clearStart))
        for match in matches {
            let loc = localBase + match.range.location
            let end = loc + match.range.length
            guard loc >= 0, end <= storage.length, match.range.length > 0 else { continue }
            storage.addAttribute(.link, value: match.url, range: NSRange(location: loc, length: match.range.length))
        }
        storage.endEditing()
    }

    // MARK: - VT100 Storage Pipeline

    private func applyRichOpsToStorage(_ ops: [OrbitTerminalOutputOp], isResync: Bool) {
        guard !isTornDown, let storage = textView.textStorage else { return }
        guard isResync || !ops.isEmpty else { return }

        let clipBounds = scrollView.contentView.bounds
        let docHeight = textView.bounds.height
        let wasNearBottom = docHeight <= clipBounds.height + 24
            || clipBounds.maxY >= docHeight - 36

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }

        var oscBlocksUpdated: [OrbitOsc133CommandBlock]? = nil
        var updatedTitle: String? = nil
        var effect = OrbitTerminalVt100ApplyEffect()
        var backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())

        storage.beginEditing()
        if isResync {
            vt100.resetAll(backing: &backing)
            osc133Tracker.reset()
            oscBlocksUpdated = []
            effect.didMutateExistingRange = true
        }

        for op in ops {
            switch op {
            case let .osc133(payload):
                guard !vt100.isAlternateScreen else { continue }
                let lineOffset = vt100.trimmedLineOffset
                let currentRow = vt100.cursorRow + lineOffset
                let currentCol = vt100.cursorCol
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                if let nextBlocks = osc133Tracker.handleOsc(
                    data: payload,
                    row: currentRow,
                    col: currentCol,
                    nowMs: nowMs,
                    readLine: { absIdx in
                        self.vt100.readLine(at: absIdx - lineOffset, in: backing)
                    }
                ) {
                    oscBlocksUpdated = shiftedOscBlocks(from: nextBlocks)
                }

            case let .windowTitle(title):
                updatedTitle = title

            default:
                effect.didResetPrimary = false
                vt100.apply(op, backing: &backing, effect: &effect)
                if effect.didResetPrimary {
                    osc133Tracker.reset()
                    oscBlocksUpdated = []
                    effect.didResetPrimary = false
                }
            }
        }

        vt100.trimFrontIfNeeded(backing: &backing, effect: &effect)
        if effect.trimmedNewlines > 0 && !osc133Tracker.blocks.isEmpty {
            oscBlocksUpdated = shiftedOscBlocks(from: osc133Tracker.blocks)
        }
        storage.endEditing()

        if hadMarked {
            reattachImeOverlayIfNeeded()
        }

        recordLinkScanDirty(
            virtualRange: effect.dirtyVirtualRange,
            mutatedExisting: effect.didMutateExistingRange
        )

        if let oscBlocksUpdated, surfaceState.oscBlocks != oscBlocksUpdated {
            surfaceState.oscBlocks = oscBlocksUpdated
            if let selectedId = surfaceState.selectedOscBlockId,
               !oscBlocksUpdated.contains(where: { $0.id == selectedId }) {
                surfaceState.selectedOscBlockId = nil
            }
        }
        if let updatedTitle, surfaceState.windowTitle != updatedTitle {
            surfaceState.windowTitle = updatedTitle
        }
        if !searchQuery.isEmpty {
            recomputeSearchMatches(scrollToActive: false)
        }
        if wasNearBottom && !vt100.isAlternateScreen {
            textView.scrollToEndOfDocument(nil)
        }
    }

    private func shiftedOscBlocks(from rawBlocks: [OrbitOsc133CommandBlock]) -> [OrbitOsc133CommandBlock] {
        let offset = vt100.trimmedLineOffset
        guard offset > 0 else { return rawBlocks }
        return rawBlocks.compactMap { block in
            if let endRow = block.endRow, endRow < offset {
                return nil
            }
            if block.finishedAtMs != nil && block.promptRow < offset && (block.endRow ?? block.promptRow) < offset {
                return nil
            }
            return OrbitOsc133CommandBlock(
                id: block.id,
                commandLine: block.commandLine,
                promptRow: max(0, block.promptRow - offset),
                commandStartRow: block.commandStartRow.map { max(0, $0 - offset) },
                commandStartCol: block.commandStartCol,
                outputStartRow: block.outputStartRow.map { max(0, $0 - offset) },
                endRow: block.endRow.map { max(0, $0 - offset) },
                exitCode: block.exitCode,
                startedAtMs: block.startedAtMs,
                finishedAtMs: block.finishedAtMs
            )
        }
    }

    /// Incremental `NSTextStorage` append + UTF-16-safe front-trim (preserved public API for tests).
    public func appendCleanedTextToStorage(_ cleaned: String, isResync: Bool) {
        guard !isTornDown, let storage = textView.textStorage else { return }
        guard isResync || !cleaned.isEmpty else { return }

        let clipBounds = scrollView.contentView.bounds
        let docHeight = textView.bounds.height
        let wasNearBottom = docHeight <= clipBounds.height + 24
            || clipBounds.maxY >= docHeight - 36

        let hadMarked = textView.hasMarkedText()
        if hadMarked {
            textView.detachMarkedTextOverlayFromStorage()
        }

        var effect = OrbitTerminalVt100ApplyEffect()
        var backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())

        storage.beginEditing()
        if isResync {
            vt100.resetAll(backing: &backing)
            osc133Tracker.reset()
            surfaceState.oscBlocks = []
            surfaceState.selectedOscBlockId = nil
            effect.didMutateExistingRange = true
        }
        if !cleaned.isEmpty {
            vt100.apply(.text(cleaned, OrbitTerminalRichStyle()), backing: &backing, effect: &effect)
        }
        vt100.trimFrontIfNeeded(backing: &backing, effect: &effect)
        storage.endEditing()

        if hadMarked {
            reattachImeOverlayIfNeeded()
        }

        if effect.trimmedNewlines > 0 && !osc133Tracker.blocks.isEmpty {
            let shifted = shiftedOscBlocks(from: osc133Tracker.blocks)
            if surfaceState.oscBlocks != shifted {
                surfaceState.oscBlocks = shifted
            }
            if let selectedId = surfaceState.selectedOscBlockId,
               !shifted.contains(where: { $0.id == selectedId }) {
                surfaceState.selectedOscBlockId = nil
            }
        }

        if wasNearBottom {
            textView.scrollToEndOfDocument(nil)
        }
    }

    private func sendInputBytes(_ data: Data) {
        guard !data.isEmpty, !isTornDown else { return }
        if let onWriteSessionBytes {
            onWriteSessionBytes(data)
        } else {
            lifecycle.yieldInput(data)
        }
    }

    private func propagateResizeIfNeeded() {
        let contentSize = scrollView.contentSize
        let width = contentSize.width > 0 ? contentSize.width : bounds.width
        let height = contentSize.height > 0 ? contentSize.height : bounds.height
        guard width > 20, height > 20 else { return }

        let measuredCharWidth = ("M" as NSString).size(withAttributes: [.font: cachedMonoRegular]).width
        let charWidth = max(6.0, measuredCharWidth > 0 ? measuredCharWidth : fontSize * 0.62)
        let measuredLineHeight = textView.layoutManager?.defaultLineHeight(for: cachedMonoRegular) ?? 0
        let lineHeight = max(12.0, measuredLineHeight > 0 ? measuredLineHeight : fontSize * 1.35)

        let inset = textView.textContainerInset
        let usableWidth = max(40, width - (inset.width * 2) - 8)
        let usableHeight = max(24, height - (inset.height * 2))

        let nextCols = UInt16(max(20, min(500, Int(floor(usableWidth / charWidth)))))
        let nextRows = UInt16(max(4, min(200, Int(floor(usableHeight / lineHeight)))))
        guard nextCols != lastCols || nextRows != lastRows else { return }
        lastCols = nextCols
        lastRows = nextRows
        vt100.viewportCols = Int(nextCols)
        vt100.viewportRows = Int(nextRows)
        surfaceState.cols = nextCols
        surfaceState.rows = nextRows

        let hostId = self.hostId
        let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
        let slot = self.slotFallback
        let desktopRef = self.desktop
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.resizeDebounceNs)
            } catch {
                return
            }
            guard let self, !self.isTornDown, !Task.isCancelled else { return }
            let cols = self.lastCols
            let rows = self.lastRows
            if let onResizeSession = self.onResizeSession {
                onResizeSession(cols, rows)
                return
            }
            guard let desktopRef else { return }
            await OrbitCoreExecutor.shared.run(lane: .utility) {
                var resized = false
                if !remoteTerminalId.isEmpty {
                    resized = (try? desktopRef.resizeTerminalById(
                        hostId: hostId,
                        terminalId: remoteTerminalId,
                        cols: cols,
                        rows: rows
                    )) != nil
                }
                if !resized, let slot {
                    try? desktopRef.resizeTerminalSlotChecked(hostId: hostId, slot: slot, cols: cols, rows: rows)
                }
            }
        }
        lifecycle.setResizeTask(task)
    }

    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        removeWindowVisibilityObservers()
        OrbitMacAppVisibilityState.shared.removeListener(self)
        cancelPendingLinkScan()
        textView.discardInlineMarkedText()
        let streamToClose = lifecycle.stopAndExtractStream()
        let relayIdToClose = relaySession?.relayId
        relaySession = nil
        let desktopToClose = desktop
        if streamToClose != nil || (relayIdToClose != nil && desktopToClose != nil) {
            DispatchQueue.global(qos: .utility).async {
                streamToClose?.close()
                if let relayId = relayIdToClose, let desktop = desktopToClose {
                    desktop.closeTermRelay(relayId: relayId)
                }
            }
        }

        #if canImport(GhosttyKit)
        if let surface = ghosttySurface {
            ghostty_surface_free(surface)
            ghosttySurface = nil
        }
        if let app = ghosttyApp {
            ghostty_app_free(app)
            ghosttyApp = nil
        }
        #endif
    }

    /// Lightweight CSI/OSC ANSI escape stripper preserved as public SSOT & unit-test contract.
    public nonisolated static func stripAnsiControlSequences(_ raw: String) -> String {
        var decoder = OrbitTerminalStreamDecoder()
        return decoder.stripAnsiStateful(raw)
    }
}

// MARK: - Interactive PTY NSTextView (CJK/Dead-Key IME, Full xterm Keys, Non-Blocking Paste Sheet)

@MainActor
private final class OrbitPtyFallbackTextView: NSTextView {
    var onRawInputBytes: ((Data) -> Void)?
    var onClearRequested: (() -> Void)?
    var onSearchRequested: (() -> Void)?
    var onZoomDeltaRequested: ((CGFloat) -> Void)?
    var onResetZoomRequested: (() -> Void)?
    var onSplitVerticalRequested: (() -> Void)?
    var onSplitHorizontalRequested: (() -> Void)?
    var onJumpOscBlockRequested: ((OrbitOsc133NavigationDirection) -> Void)?
    var onSwitchPaneFocusRequested: ((OrbitTerminalPaneFocusDirection) -> Void)?
    var onSendSelectionToComposer: ((String) -> Void)?
    var onDidFocus: (() -> Void)?
    var onRequestCursorUtf16Offset: (() -> Int)?

    // Dedicated `NSTextInputContext` so CJK & dead-key IME work cleanly while `isEditable == false`
    // protects historical scrollback from accidental mutation.
    private lazy var terminalInputContext: NSTextInputContext = NSTextInputContext(client: self)
    private var imeMarkedText: String = ""
    private var imeMarkedStorageRange = NSRange(location: NSNotFound, length: 0)
    private var imeSelectedSubrange = NSRange(location: 0, length: 0)
    private var isImeOverlayMountedInStorage: Bool = false
    private var handledInputClientEvent: Bool = false

    convenience init() {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        let tc = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        tc.widthTracksTextView = true
        lm.addTextContainer(tc)
        storage.addLayoutManager(lm)
        self.init(frame: .zero, textContainer: tc)
    }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override var acceptsFirstResponder: Bool { true }

    override var inputContext: NSTextInputContext? {
        terminalInputContext
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            onDidFocus?()
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        onDidFocus?()
        super.mouseDown(with: event)
    }

    // MARK: - Inline CJK / Dead-Key IME Overlay Coordination

    func plainTextExcludingMarkedOverlay() -> String {
        guard isImeOverlayMountedInStorage,
              imeMarkedStorageRange.location != NSNotFound,
              imeMarkedStorageRange.length > 0,
              let storage = textStorage,
              NSMaxRange(imeMarkedStorageRange) <= storage.length else {
            return string
        }
        let mutable = NSMutableString(string: storage.string)
        mutable.deleteCharacters(in: imeMarkedStorageRange)
        return mutable as String
    }

    func detachMarkedTextOverlayFromStorage() {
        guard isImeOverlayMountedInStorage,
              imeMarkedStorageRange.location != NSNotFound,
              imeMarkedStorageRange.length > 0,
              let storage = textStorage,
              NSMaxRange(imeMarkedStorageRange) <= storage.length else {
            isImeOverlayMountedInStorage = false
            return
        }
        storage.beginEditing()
        storage.deleteCharacters(in: imeMarkedStorageRange)
        storage.endEditing()
        isImeOverlayMountedInStorage = false
    }

    func reattachMarkedTextOverlayToStorage(at cursorUtf16Offset: Int, baseAttributes: [NSAttributedString.Key: Any]) {
        guard !imeMarkedText.isEmpty, let storage = textStorage else {
            isImeOverlayMountedInStorage = false
            imeMarkedStorageRange = NSRange(location: NSNotFound, length: 0)
            return
        }
        if isImeOverlayMountedInStorage {
            detachMarkedTextOverlayFromStorage()
        }
        let clampedOffset = min(max(0, cursorUtf16Offset), storage.length)
        var markedAttrs = baseAttributes
        markedAttrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        markedAttrs[.underlineColor] = textColor ?? NSColor.labelColor
        markedAttrs[.backgroundColor] = (textColor ?? NSColor.labelColor).withAlphaComponent(0.12)
        let attr = NSAttributedString(string: imeMarkedText, attributes: markedAttrs)
        storage.beginEditing()
        storage.insert(attr, at: clampedOffset)
        storage.endEditing()
        imeMarkedStorageRange = NSRange(location: clampedOffset, length: attr.length)
        isImeOverlayMountedInStorage = true
        scrollRangeToVisible(imeMarkedStorageRange)
    }

    func discardInlineMarkedText() {
        detachMarkedTextOverlayFromStorage()
        imeMarkedText = ""
        imeMarkedStorageRange = NSRange(location: NSNotFound, length: 0)
        imeSelectedSubrange = NSRange(location: 0, length: 0)
        terminalInputContext.discardMarkedText()
    }

    private func clearInlineMarkedTextState() {
        detachMarkedTextOverlayFromStorage()
        imeMarkedText = ""
        imeMarkedStorageRange = NSRange(location: NSNotFound, length: 0)
        imeSelectedSubrange = NSRange(location: 0, length: 0)
    }

    // MARK: - NSTextInputClient Overrides

    override func hasMarkedText() -> Bool {
        !imeMarkedText.isEmpty
    }

    override func markedRange() -> NSRange {
        guard !imeMarkedText.isEmpty, isImeOverlayMountedInStorage else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return imeMarkedStorageRange
    }

    override func selectedRange() -> NSRange {
        if !imeMarkedText.isEmpty,
           isImeOverlayMountedInStorage,
           imeMarkedStorageRange.location != NSNotFound {
            return NSRange(
                location: imeMarkedStorageRange.location + imeSelectedSubrange.location,
                length: imeSelectedSubrange.length
            )
        }
        return super.selectedRange()
    }

    override func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .underlineColor, .backgroundColor, .foregroundColor]
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        _ = replacementRange
        handledInputClientEvent = true
        let raw: String
        if let direct = string as? String {
            raw = direct
        } else if let attributed = string as? NSAttributedString {
            raw = attributed.string
        } else {
            raw = ""
        }

        detachMarkedTextOverlayFromStorage()
        if raw.isEmpty {
            imeMarkedText = ""
            imeMarkedStorageRange = NSRange(location: NSNotFound, length: 0)
            imeSelectedSubrange = NSRange(location: 0, length: 0)
            return
        }

        imeMarkedText = raw
        let utf16Len = (raw as NSString).length
        let selLoc = min(max(0, selectedRange.location), utf16Len)
        let selLen = min(max(0, selectedRange.length), max(0, utf16Len - selLoc))
        imeSelectedSubrange = NSRange(location: selLoc, length: selLen)

        let cursorLoc = onRequestCursorUtf16Offset?() ?? (textStorage?.length ?? 0)
        var baseAttrs: [NSAttributedString.Key: Any] = [:]
        if let font { baseAttrs[.font] = font }
        if let textColor { baseAttrs[.foregroundColor] = textColor }
        reattachMarkedTextOverlayToStorage(at: cursorLoc, baseAttributes: baseAttrs)
    }

    override func unmarkText() {
        handledInputClientEvent = true
        clearInlineMarkedTextState()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        handledInputClientEvent = true
        let committed: String
        if let direct = string as? String {
            committed = direct
        } else if let attributed = string as? NSAttributedString {
            committed = attributed.string
        } else {
            committed = ""
        }

        let hadMarked = !imeMarkedText.isEmpty
        clearInlineMarkedTextState()

        if !hadMarked,
           replacementRange.location != NSNotFound,
           replacementRange.length > 0,
           replacementRange.length <= 8 {
            // macOS press-and-hold accent replacement replaces previously sent ASCII character(s).
            onRawInputBytes?(Data(repeating: 0x7F, count: replacementRange.length))
        }

        if !committed.isEmpty, let data = committed.data(using: .utf8) {
            onRawInputBytes?(data)
        }
    }

    override func doCommand(by selector: Selector) {
        _ = selector
        handledInputClientEvent = true
    }

    override func firstRect(forCharacterRange aRange: NSRange, actualRange: NSRangePointer?) -> NSRect {
        if !imeMarkedText.isEmpty,
           isImeOverlayMountedInStorage,
           imeMarkedStorageRange.location != NSNotFound,
           let storage = textStorage,
           aRange.location != NSNotFound,
           NSMaxRange(aRange) <= storage.length {
            return super.firstRect(forCharacterRange: aRange, actualRange: actualRange)
        }
        guard let lm = layoutManager, let tc = textContainer, let win = window else {
            return super.firstRect(forCharacterRange: aRange, actualRange: actualRange)
        }
        let storageLen = textStorage?.length ?? 0
        let cursorLoc = min(max(0, onRequestCursorUtf16Offset?() ?? storageLen), storageLen)
        var rectInView: NSRect
        if storageLen > 0, cursorLoc < storageLen {
            let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: cursorLoc, length: 1), actualCharacterRange: nil)
            rectInView = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
        } else if storageLen > 0 {
            let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: storageLen - 1, length: 1), actualCharacterRange: nil)
            let lastRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            let extra = lm.extraLineFragmentRect
            if extra.height > 0 && (textStorage?.string.hasSuffix("\n") ?? false) {
                rectInView = NSRect(x: extra.minX, y: extra.minY, width: 1, height: extra.height)
            } else {
                rectInView = NSRect(x: lastRect.maxX, y: lastRect.minY, width: 1, height: max(14, lastRect.height))
            }
        } else {
            let lineH = font.map { lm.defaultLineHeight(for: $0) } ?? 16
            rectInView = NSRect(x: 0, y: 0, width: 1, height: lineH)
        }
        let origin = textContainerOrigin
        rectInView.origin.x += origin.x
        rectInView.origin.y += origin.y
        let rectInWindow = convert(rectInView, to: nil)
        if let actualRange {
            actualRange.pointee = NSRange(location: cursorLoc, length: 0)
        }
        return win.convertToScreen(rectInWindow)
    }

    // MARK: - Context Menu & Keyboard Shortcuts

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Terminal")
        let hasSelection = !hasMarkedText() && super.selectedRange().length > 0

        let copyItem = NSMenuItem(title: OrbitL10n.tr("Copy"), action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.isEnabled = hasSelection
        menu.addItem(copyItem)

        let pasteItem = NSMenuItem(title: OrbitL10n.tr("Paste"), action: #selector(paste(_:)), keyEquivalent: "v")
        menu.addItem(pasteItem)

        if hasSelection {
            let sendItem = NSMenuItem(
                title: OrbitL10n.tr("Send Selection to Composer"),
                action: #selector(sendSelectionToComposerAction(_:)),
                keyEquivalent: ""
            )
            sendItem.target = self
            menu.addItem(sendItem)
        }

        menu.addItem(.separator())

        let findItem = NSMenuItem(title: OrbitL10n.tr("Find in Terminal…"), action: #selector(findInTerminalAction(_:)), keyEquivalent: "f")
        findItem.target = self
        menu.addItem(findItem)

        let clearItem = NSMenuItem(title: OrbitL10n.tr("Clear Buffer"), action: #selector(clearBufferAction(_:)), keyEquivalent: "k")
        clearItem.target = self
        menu.addItem(clearItem)

        return menu
    }

    @objc private func clearBufferAction(_ sender: Any?) {
        onClearRequested?()
    }

    @objc private func findInTerminalAction(_ sender: Any?) {
        onSearchRequested?()
    }

    @objc private func sendSelectionToComposerAction(_ sender: Any?) {
        let range = super.selectedRange()
        guard range.length > 0 else { return }
        let selected = (string as NSString).substring(with: range)
        if !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            onSendSelectionToComposer?(selected)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        // Split-pane directional keyboard focus switching (`⌘⌥←`, `⌘⌥→`, `⌘⌥↑`, `⌘⌥↓`)
        if flags.contains(.option) && !flags.contains(.shift) && !flags.contains(.control) {
            switch event.keyCode {
            case 123:
                onSwitchPaneFocusRequested?(.left)
                return true
            case 124:
                onSwitchPaneFocusRequested?(.right)
                return true
            case 126:
                onSwitchPaneFocusRequested?(.up)
                return true
            case 125:
                onSwitchPaneFocusRequested?(.down)
                return true
            default:
                break
            }
        }
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if chars == "k" && !flags.contains(.shift) && !flags.contains(.option) {
            onClearRequested?()
            return true
        }
        if chars == "f" && !flags.contains(.shift) && !flags.contains(.option) {
            onSearchRequested?()
            return true
        }
        if chars == "d" && flags.contains(.shift) && !flags.contains(.option) {
            onSplitVerticalRequested?()
            return true
        }
        if chars == "d" && flags.contains(.option) && !flags.contains(.shift) {
            onSplitHorizontalRequested?()
            return true
        }
        if (chars == "=" || chars == "+") && !flags.contains(.option) {
            onZoomDeltaRequested?(1.0)
            return true
        }
        if chars == "-" && !flags.contains(.option) {
            onZoomDeltaRequested?(-1.0)
            return true
        }
        if chars == "0" && !flags.contains(.option) && !flags.contains(.shift) {
            onResetZoomRequested?()
            return true
        }
        if event.keyCode == 126 && !flags.contains(.shift) && !flags.contains(.option) {
            onJumpOscBlockRequested?(.prev)
            return true
        }
        if event.keyCode == 125 && !flags.contains(.shift) && !flags.contains(.option) {
            onJumpOscBlockRequested?(.next)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }

        // 1. Active CJK / dead-key IME composition: NEVER intercept raw characters, Enter,
        // Backspace, Esc, Tab, or arrow keys — let AppKit IMK drive inline composition cleanly!
        if hasMarkedText() {
            handledInputClientEvent = false
            interpretKeyEvents([event])
            return
        }

        // 2. Instant Control key combinations (`Ctrl+A..Z`, `Ctrl+[`, `\`, `]`, `^`, `_`, `Ctrl+Space`)
        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            let val = scalar.value
            if val >= 97 && val <= 122 { // Ctrl+A..Z
                onRawInputBytes?(Data([UInt8(val - 96)]))
                return
            }
            switch val {
            case 0x20: onRawInputBytes?(Data([0x00])); return // Ctrl+Space
            case 0x5B: onRawInputBytes?(Data([0x1B])); return // Ctrl+[
            case 0x5C: onRawInputBytes?(Data([0x1C])); return // Ctrl+\
            case 0x5D: onRawInputBytes?(Data([0x1D])); return // Ctrl+]
            case 0x5E, 0x36: onRawInputBytes?(Data([0x1E])); return // Ctrl+^
            case 0x5F, 0x2D: onRawInputBytes?(Data([0x1F])); return // Ctrl+_
            default: break
            }
        }

        // 3. Instant special xterm / VT100 control & navigation keys
        switch event.keyCode {
        case 36, 76: // Return / Enter
            onRawInputBytes?(Data([0x0D]))
            return
        case 51: // Backspace
            if flags.contains(.option) {
                onRawInputBytes?(Data([0x1B, 0x7F]))
            } else {
                onRawInputBytes?(Data([0x7F]))
            }
            return
        case 117: // Forward Delete
            onRawInputBytes?(Data("\u{1B}[3~".utf8))
            return
        case 48: // Tab / Shift+Tab
            if flags.contains(.shift) {
                onRawInputBytes?(Data("\u{1B}[Z".utf8))
            } else {
                onRawInputBytes?(Data([0x09]))
            }
            return
        case 53: // Escape
            onRawInputBytes?(Data([0x1B]))
            return
        case 126: // Up
            onRawInputBytes?(Data("\u{1B}[A".utf8))
            return
        case 125: // Down
            onRawInputBytes?(Data("\u{1B}[B".utf8))
            return
        case 124: // Right
            onRawInputBytes?(flags.contains(.option) ? Data("\u{1B}f".utf8) : Data("\u{1B}[C".utf8))
            return
        case 123: // Left
            onRawInputBytes?(flags.contains(.option) ? Data("\u{1B}b".utf8) : Data("\u{1B}[D".utf8))
            return
        case 115: // Home
            onRawInputBytes?(Data("\u{1B}[H".utf8))
            return
        case 119: // End
            onRawInputBytes?(Data("\u{1B}[F".utf8))
            return
        case 116: // Page Up
            onRawInputBytes?(Data("\u{1B}[5~".utf8))
            return
        case 121: // Page Down
            onRawInputBytes?(Data("\u{1B}[6~".utf8))
            return
        case 122: onRawInputBytes?(Data("\u{1B}OP".utf8)); return // F1
        case 120: onRawInputBytes?(Data("\u{1B}OQ".utf8)); return // F2
        case 99: onRawInputBytes?(Data("\u{1B}OR".utf8)); return  // F3
        case 118: onRawInputBytes?(Data("\u{1B}OS".utf8)); return // F4
        case 96: onRawInputBytes?(Data("\u{1B}[15~".utf8)); return // F5
        case 97: onRawInputBytes?(Data("\u{1B}[17~".utf8)); return // F6
        case 98: onRawInputBytes?(Data("\u{1B}[18~".utf8)); return // F7
        case 100: onRawInputBytes?(Data("\u{1B}[19~".utf8)); return // F8
        case 101: onRawInputBytes?(Data("\u{1B}[20~".utf8)); return // F9
        case 109: onRawInputBytes?(Data("\u{1B}[21~".utf8)); return // F10
        case 103: onRawInputBytes?(Data("\u{1B}[23~".utf8)); return // F11
        case 111: onRawInputBytes?(Data("\u{1B}[24~".utf8)); return // F12
        default:
            break
        }

        // 4. Option-as-Meta (e.g., Option+B / Option+F / Option+D in readline/zsh), while letting
        // macOS dead keys (`event.characters` empty with `.option`) flow into `interpretKeyEvents`.
        if flags.contains(.option), !flags.contains(.control),
           let chars = event.characters, !chars.isEmpty,
           let unmod = event.charactersIgnoringModifiers, !unmod.isEmpty,
           unmod.allSatisfy({ $0.isASCII }) {
            var metaBytes = Data([0x1B])
            metaBytes.append(contentsOf: unmod.utf8)
            onRawInputBytes?(metaBytes)
            return
        }

        // 5. Route printable / CJK / dead-key events through AppKit's input manager so inline IME
        // composition renders natively and finalized text commits via `insertText(_:replacementRange:)`.
        handledInputClientEvent = false
        interpretKeyEvents([event])
        if !handledInputClientEvent,
           !hasMarkedText(),
           let text = event.characters,
           !text.isEmpty,
           let data = text.data(using: .utf8) {
            onRawInputBytes?(data)
        }
    }

    private static func stripBracketedPasteSequences(_ input: String) -> String {
        let forbiddenMarkers = ["\u{1B}[201~", "\u{1B}[200~", "\u{009B}201~", "\u{009B}200~"]
        var sanitized = input
        var previous: String
        repeat {
            previous = sanitized
            for marker in forbiddenMarkers {
                sanitized = sanitized.replacingOccurrences(of: marker, with: "")
            }
        } while sanitized != previous
        return sanitized
    }

    private func deliverNormalizedPaste(_ normalized: String, lineCount: Int) {
        // Iteratively strip 7-bit & 8-bit C1 bracketed-paste markers to defeat nested reconstruction.
        let sanitized = Self.stripBracketedPasteSequences(normalized)
        // Wrap multiline pastes in xterm bracketed paste markers so shells don't execute line-by-line.
        if lineCount > 1 {
            let payload = "\u{1B}[200~\(sanitized)\u{1B}[201~"
            if let data = payload.data(using: .utf8) {
                onRawInputBytes?(data)
            }
        } else if let data = sanitized.data(using: .utf8) {
            onRawInputBytes?(data)
        }
    }

    override func paste(_ sender: Any?) {
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else { return }
        // Normalize CRLF first so bare CR (0x0D) is still flagged as a dangerous control
        // character before normalizing standalone CR -> LF for accurate line counting.
        let crlfNormalized = str.replacingOccurrences(of: "\r\n", with: "\n")
        let hasDangerousControl = crlfNormalized.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (v < 0x20 && v != 0x0A && v != 0x09) || v == 0x7F || (v >= 0x80 && v <= 0x9F)
        }
        let normalized = crlfNormalized.replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let lineCount = lines.count

        if lineCount >= 4 || hasDangerousControl {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = OrbitL10n.fmt("Paste %d lines into terminal?", lineCount)
            let previewLines = lines.prefix(4).map { String($0.prefix(88)) }.joined(separator: "\n")
            let suffix = lineCount > 4 ? "\n… (+\(lineCount - 4) more lines)" : ""
            let ctrlWarning = hasDangerousControl
                ? "\n\n\(OrbitL10n.tr("Contains control characters that may execute commands immediately."))"
                : ""
            alert.informativeText = "\(previewLines)\(suffix)\(ctrlWarning)"
            alert.addButton(withTitle: OrbitL10n.tr("Paste"))
            alert.addButton(withTitle: OrbitL10n.tr("Cancel"))

            if let hostWindow = self.window ?? NSApp.keyWindow ?? NSApp.mainWindow {
                alert.beginSheetModal(for: hostWindow) { [weak self] response in
                    guard response == .alertFirstButtonReturn else { return }
                    Task { @MainActor [weak self] in
                        self?.deliverNormalizedPaste(normalized, lineCount: lineCount)
                    }
                }
            }
            return
        }

        deliverNormalizedPaste(normalized, lineCount: lineCount)
    }
}

// MARK: - SwiftUI Reparenting Bridge

private struct OrbitTerminalSurfaceContainerBridge: NSViewRepresentable {
    let hostId: String
    let terminalId: String
    let slotFallback: UInt8
    let desktop: OrbitDesktopCore?
    let palette: OrbitPalette
    let fontSize: CGFloat
    let onResizeSession: (UInt16, UInt16) -> Void
    let onOpenURL: (URL) -> Void
    let onOpenWorkspaceFile: (String, Int?, Int?) -> Void
    let onSendSelectionToComposer: (String) -> Void
    let onSearchShortcut: () -> Void
    let onZoomDeltaShortcut: (CGFloat) -> Void
    let onResetZoomShortcut: () -> Void
    let onSplitVerticalShortcut: () -> Void
    let onSplitHorizontalShortcut: () -> Void
    let onJumpOscBlockShortcut: (OrbitOsc133NavigationDirection) -> Void
    let onSwitchPaneFocusShortcut: (OrbitTerminalPaneFocusDirection) -> Void
    let onDidFocusTerminal: () -> Void
    let onSurfaceReady: (OrbitTerminalHostNSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        mountSurface(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        mountSurface(in: container)
    }

    private func mountSurface(in container: NSView) {
        let surfaceView = OrbitTerminalSurfaceRegistry.shared.surface(
            hostId: hostId,
            terminalId: terminalId,
            slotFallback: slotFallback,
            desktop: desktop,
            isDark: palette.isDark,
            fontSize: fontSize,
            palette: palette
        )
        surfaceView.onResizeSession = onResizeSession
        surfaceView.onWriteSessionBytes = nil
        surfaceView.onOpenURL = onOpenURL
        surfaceView.onOpenWorkspaceFile = onOpenWorkspaceFile
        surfaceView.onSendSelectionToComposer = onSendSelectionToComposer
        surfaceView.onSearchShortcut = onSearchShortcut
        surfaceView.onZoomDeltaShortcut = onZoomDeltaShortcut
        surfaceView.onResetZoomShortcut = onResetZoomShortcut
        surfaceView.onSplitVerticalShortcut = onSplitVerticalShortcut
        surfaceView.onSplitHorizontalShortcut = onSplitHorizontalShortcut
        surfaceView.onJumpOscBlockShortcut = onJumpOscBlockShortcut
        surfaceView.onSwitchPaneFocusShortcut = onSwitchPaneFocusShortcut
        surfaceView.onDidFocusTerminal = onDidFocusTerminal

        if surfaceView.superview !== container {
            surfaceView.removeFromSuperview()
            surfaceView.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(surfaceView)
            NSLayoutConstraint.activate([
                surfaceView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                surfaceView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                surfaceView.topAnchor.constraint(equalTo: container.topAnchor),
                surfaceView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }
        onSurfaceReady(surfaceView)
    }
}

// MARK: - Draggable Terminal Split Sash (`0.2...0.8`, Double-Click Resets to `0.5`)

private struct OrbitTerminalSplitSash: View {
    static let hitThickness: CGFloat = 7

    let axis: Axis
    let palette: OrbitPalette
    let totalSpan: CGFloat
    let currentRatio: Double
    let reduceMotion: Bool
    let onChangeRatio: (Double) -> Void

    @State private var isHovered: Bool = false
    @State private var dragStartRatio: Double? = nil

    var body: some View {
        let active = isHovered || dragStartRatio != nil
        ZStack {
            Rectangle()
                .fill(palette.hairline)
                .frame(
                    width: axis == .vertical ? 0.5 : nil,
                    height: axis == .horizontal ? 0.5 : nil
                )
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(active ? palette.accentSky : palette.fgFaint.opacity(0.45))
                .frame(
                    width: axis == .vertical ? (active ? 3 : 2) : 28,
                    height: axis == .horizontal ? (active ? 3 : 2) : 28
                )
        }
        .frame(
            maxWidth: axis == .horizontal ? .infinity : Self.hitThickness,
            maxHeight: axis == .vertical ? .infinity : Self.hitThickness
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering && !isHovered {
                isHovered = true
                (axis == .vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else if !hovering && isHovered {
                isHovered = false
                NSCursor.pop()
            }
        }
        .onDisappear {
            if isHovered {
                isHovered = false
                NSCursor.pop()
            }
        }
        .onTapGesture(count: 2) {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                onChangeRatio(OrbitTerminalSplitLayoutLogic.defaultRatio)
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let base = dragStartRatio ?? currentRatio
                    if dragStartRatio == nil {
                        dragStartRatio = base
                    }
                    let translation = axis == .vertical ? value.translation.width : value.translation.height
                    let delta = Double(translation / max(1, totalSpan))
                    onChangeRatio(OrbitTerminalSplitLayoutLogic.clampRatio(base + delta))
                }
                .onEnded { value in
                    let base = dragStartRatio ?? currentRatio
                    dragStartRatio = nil
                    let translation = axis == .vertical ? value.translation.width : value.translation.height
                    let delta = Double(translation / max(1, totalSpan))
                    onChangeRatio(OrbitTerminalSplitLayoutLogic.clampRatio(base + delta))
                }
        )
    }
}

// MARK: - Split Pane Layout Model (Up to 4 Independent Terminal Panes)

private struct OrbitTerminalPaneEntry: Identifiable, Equatable, Sendable {
    let id: String
    var tabId: String
}

// MARK: - Multi-Slot Split Terminal Workbench View

struct OrbitMacTerminalWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let terminalId: String?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var activeTabId: String? = nil
    @State private var splitPanes: [OrbitTerminalPaneEntry] = []
    @State private var splitOrientation: OrbitTerminalSplitOrientation = .horizontal
    @State private var focusedPaneId: String? = nil
    @State private var lastFocusedTopPaneIndex: Int = 0
    @State private var detachedRefreshNonce: Int = 0
    @State private var isAttachPopoverOpen: Bool = false
    @State private var pendingCloseTab: OrbitMacTerminalTabItem? = nil
    @State private var isStartingSlot: Bool = false

    // Draggable split ratios (`0.2...0.8`, double-click resets to `0.5`)
    @State private var primarySplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State private var topRowSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State private var bottomRowSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio
    @State private var verticalGridSplitRatio: Double = OrbitTerminalSplitLayoutLogic.defaultRatio

    // Inline tab rename state (double-click title or context menu `Rename Tab…`)
    @State private var renamingTabId: String? = nil
    @State private var renameDraftTitle: String = ""
    @FocusState private var renameFieldFocused: Bool

    // In-terminal search state (`⌘F`)
    @State private var isSearchOpen: Bool = false
    @State private var searchQuery: String = ""
    @State private var searchCaseSensitive: Bool = false
    @State private var searchRegex: Bool = false
    @FocusState private var searchFieldFocused: Bool

    @State private var mountedSurfacesByKey: [String: OrbitTerminalHostNSView] = [:]

    private static let maxSlots: Int = 8
    private static let maxSplitPanes: Int = 4

    private var effectiveHostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    /// Bidirectionally persisted terminal font zoom delta (`-4...+10`) surviving tab switches & restarts.
    private var fontSizeDelta: CGFloat {
        get { preferences.terminalFontSizeDelta }
        nonmutating set { preferences.terminalFontSizeDelta = min(max(newValue, -4.0), 10.0) }
    }

    private var effectiveFontSize: CGFloat {
        min(max(preferences.density.codeFontSize + preferences.terminalFontSizeDelta, 9.0), 24.0)
    }

    private var hostTabs: [OrbitMacTerminalTabItem] {
        store.ui.terminalTabsByHost[effectiveHostId] ?? []
    }

    private var activeTab: OrbitMacTerminalTabItem? {
        if let activeTabId, let matched = hostTabs.first(where: { $0.id == activeTabId }) {
            return matched
        }
        return hostTabs.first
    }

    /// Surviving daemon terminals from `hostDetail.terminals` that are not currently mounted in a tab.
    private var attachableDaemonTerminals: [FfiTerminalSummary] {
        guard let detail = store.fleet.hostDetailsById[effectiveHostId] else { return [] }
        let mountedIds = Set(hostTabs.map(\.terminalId))
        return detail.terminals.filter { !mountedIds.contains($0.terminalId) }
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = effectiveHostId

        VStack(spacing: 0) {
            terminalTabStrip(palette: palette, hostId: hostId)
            OrbitMacHairline()

            if isSearchOpen, let focusedTab = resolvedFocusedTab() {
                searchOverlayBar(palette: palette, hostId: hostId, tab: focusedTab)
                OrbitMacHairline()
            }

            if hostId.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.fgMuted)
                    Text(OrbitL10n.tr("Connect a host to open a detached terminal"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if hostTabs.isEmpty {
                emptyTerminalLauncher(palette: palette, hostId: hostId)
            } else {
                splitPanesGrid(palette: palette, hostId: hostId)
            }
        }
        .task(id: "\(hostId)::\(terminalId ?? "")") {
            await bootstrapTabsIfNeeded(hostId: hostId)
        }
        .onChange(of: effectiveFontSize) { _, nextSize in
            syncDetachedSurfacesTheme(palette: palette, fontSize: nextSize, hostId: hostId)
        }
        .onChange(of: palette) { _, nextPalette in
            syncDetachedSurfacesTheme(palette: nextPalette, fontSize: effectiveFontSize, hostId: hostId)
        }
        .confirmationDialog(
            OrbitL10n.tr("Close Terminal Shell"),
            isPresented: Binding(
                get: { pendingCloseTab != nil },
                set: { if !$0 { pendingCloseTab = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let tab = pendingCloseTab {
                Button(OrbitL10n.tr("Detach (Keep Shell Running)")) {
                    detachTabOnly(tab)
                    pendingCloseTab = nil
                }
                Button(OrbitL10n.tr("Kill Shell"), role: .destructive) {
                    let target = tab
                    pendingCloseTab = nil
                    Task { @MainActor in
                        await killAndRemoveTab(target)
                    }
                }
                Button(OrbitL10n.tr("Cancel"), role: .cancel) {
                    pendingCloseTab = nil
                }
            }
        } message: {
            if let tab = pendingCloseTab {
                Text(
                    OrbitL10n.fmt(
                        "Detach leaves '%@' running in its orbit shim so you can reattach later. Kill Shell terminates the PTY process.",
                        tab.title
                    )
                )
            }
        }
    }

    // MARK: - Top Multi-Slot Tab Strip & Toolbar

    @ViewBuilder
    private func terminalTabStrip(palette: OrbitPalette, hostId: String) -> some View {
        let attachable = attachableDaemonTerminals
        let focusedTab = resolvedFocusedTab()
        let focusedIsDetached = focusedTab.map {
            $0.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: $0.terminalId)
        } ?? false

        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(hostTabs) { tab in
                        let isSelected = tab.id == (focusedTab?.id ?? activeTab?.id)
                        let isPopped = tab.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId)
                        let isRenaming = renamingTabId == tab.id

                        HStack(spacing: 5) {
                            Image(systemName: isPopped ? "macwindow" : "terminal")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isPopped ? palette.accentSky : (isSelected ? palette.fgPrimary : palette.fgMuted))

                            if isRenaming {
                                TextField("", text: $renameDraftTitle)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .frame(minWidth: 56, maxWidth: 140)
                                    .focused($renameFieldFocused)
                                    .onSubmit {
                                        commitTabRename(tabId: tab.id, hostId: hostId)
                                    }
                                    .onExitCommand {
                                        cancelTabRename()
                                    }
                                    .onChange(of: renameFieldFocused) { _, focused in
                                        if !focused && renamingTabId == tab.id {
                                            commitTabRename(tabId: tab.id, hostId: hostId)
                                        }
                                    }
                            } else {
                                Button {
                                    selectTab(tab)
                                } label: {
                                    Text(tab.title)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                                .simultaneousGesture(
                                    TapGesture(count: 2).onEnded {
                                        beginRenamingTab(tab)
                                    }
                                )
                            }

                            Button {
                                pendingCloseTab = tab
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(palette.fgFaint)
                                    .frame(width: 14, height: 14)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Detach or Kill Shell"))
                        }
                        .padding(.leading, 8)
                        .padding(.trailing, 5)
                        .frame(height: 24)
                        .background(
                            isSelected ? palette.activeRowFill : palette.subtleFill.opacity(0.45),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isRenaming ? palette.accentSky : (isSelected ? palette.borderDefault : Color.clear),
                                    lineWidth: isRenaming ? 1 : 0.5
                                )
                        )
                        .contextMenu {
                            Button {
                                beginRenamingTab(tab)
                            } label: {
                                Label(OrbitL10n.tr("Rename Tab…"), systemImage: "pencil")
                            }

                            Button {
                                toggleDetachWindow(hostId: hostId, tab: tab, palette: palette)
                            } label: {
                                Label(
                                    isPopped ? OrbitL10n.tr("Dock Back to Side Panel") : OrbitL10n.tr("Pop Out to Floating Window"),
                                    systemImage: isPopped ? "rectangle.inset.bottomright.filled" : "macwindow.badge.plus"
                                )
                            }

                            Divider()

                            Button {
                                detachTabOnly(tab)
                            } label: {
                                Label(OrbitL10n.tr("Detach (Keep Shell Running)"), systemImage: "eject")
                            }

                            Button(role: .destructive) {
                                pendingCloseTab = tab
                            } label: {
                                Label(OrbitL10n.tr("Kill Shell"), systemImage: "trash")
                            }
                        }
                    }

                    // `+` New Shell Slot (Dynamic slots 1–8)
                    Button {
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                        }
                    } label: {
                        if isStartingSlot {
                            ProgressView()
                                .controlSize(.mini)
                                .frame(width: 22, height: 22)
                        } else {
                            Image(systemName: "plus")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: 22, height: 22)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(hostId.isEmpty || isStartingSlot || hostTabs.count >= Self.maxSlots)
                    .help(OrbitL10n.tr("New Terminal Slot (1–8)"))
                }
            }

            Spacer(minLength: 4)

            // Attach surviving detached daemon terminals
            if !attachable.isEmpty {
                Button {
                    isAttachPopoverOpen.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "link.badge.plus")
                            .font(.system(size: 10, weight: .semibold))
                        Text(OrbitL10n.fmt("Attach (%d)", attachable.count))
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                    }
                    .foregroundStyle(palette.accentSky)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(palette.accentSky.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .popover(isPresented: $isAttachPopoverOpen, arrowEdge: .bottom) {
                    attachTerminalsPopover(palette: palette, hostId: hostId, terminals: attachable)
                }
            }

            // Split pane controls (`⌘⇧D` Split Right / `⌘⌥D` Split Down, up to 4 panes)
            if !hostTabs.isEmpty && splitPanes.count < Self.maxSplitPanes {
                Menu {
                    Button {
                        Task { @MainActor in
                            splitOrientation = .horizontal
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    } label: {
                        Label(OrbitL10n.tr("Split Right (⌘⇧D)"), systemImage: "rectangle.split.2x1")
                    }
                    Button {
                        Task { @MainActor in
                            splitOrientation = .vertical
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    } label: {
                        Label(OrbitL10n.tr("Split Down (⌘⌥D)"), systemImage: "rectangle.split.1x2")
                    }
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Split Terminal Pane (up to 4)"))
            }

            // Search (`⌘F`)
            if !hostTabs.isEmpty {
                Button {
                    toggleSearch()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(isSearchOpen ? palette.accentSky : palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Find in Terminal (⌘F)"))

                // Clear (`⌘K`)
                Button {
                    if let tab = focusedTab {
                        OrbitTerminalSurfaceRegistry.shared
                            .existingSurface(hostId: hostId, terminalId: tab.terminalId)?
                            .clearDisplay()
                    }
                } label: {
                    Image(systemName: "eraser")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Clear Terminal Buffer (⌘K)"))

                // Font Zoom (`-` / `Reset` / `+`, persisted via `preferences.terminalFontSizeDelta`)
                Menu {
                    Button(OrbitL10n.tr("Zoom In (⌘+)")) { adjustZoom(by: 1) }
                    Button(OrbitL10n.tr("Zoom Out (⌘-)")) { adjustZoom(by: -1) }
                    Divider()
                    Button(OrbitL10n.tr("Reset Zoom (⌘0)")) { fontSizeDelta = 0 }
                } label: {
                    Text("\(Int((effectiveFontSize / max(1, preferences.density.codeFontSize) * 100).rounded()))%")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(fontSizeDelta == 0 ? palette.fgMuted : palette.accentSky)
                        .padding(.horizontal, 5)
                        .frame(height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Terminal Font Zoom"))
            }

            // Detach / Dock Floating Window (persisting `preferences.detachedTerminalSize`)
            if let tab = focusedTab, !hostId.isEmpty {
                Button {
                    toggleDetachWindow(hostId: hostId, tab: tab, palette: palette)
                } label: {
                    Image(systemName: focusedIsDetached ? "rectangle.inset.bottomright.filled" : "macwindow.badge.plus")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(focusedIsDetached ? palette.accentSky : palette.fgMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help(focusedIsDetached ? OrbitL10n.tr("Dock Back to Side Panel") : OrbitL10n.tr("Pop Out to Floating Window"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(palette.drawer)
    }

    // MARK: - Attach Surviving Shims Popover

    @ViewBuilder
    private func attachTerminalsPopover(
        palette: OrbitPalette,
        hostId: String,
        terminals: [FfiTerminalSummary]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(OrbitL10n.tr("Surviving Detached Shells"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Text("\(terminals.count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
            }

            OrbitMacHairline()

            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(terminals, id: \.terminalId) { summary in
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(summary.title.isEmpty ? summary.terminalId : summary.title)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                Text(OrbitPathLogic.shortPath(summary.cwd))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button(OrbitL10n.tr("Attach")) {
                                attachExistingTerminal(hostId: hostId, summary: summary)
                                isAttachPopoverOpen = false
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)

                            Button {
                                Task { @MainActor in
                                    await store.killTerminalSession(hostId: hostId, terminalId: summary.terminalId)
                                }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.danger)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Kill Shell"))
                        }
                        .padding(8)
                        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            .frame(maxHeight: 240)
        }
        .padding(12)
        .frame(width: 310)
        .background(palette.drawer)
    }

    // MARK: - In-Terminal Search Overlay Bar

    @ViewBuilder
    private func searchOverlayBar(palette: OrbitPalette, hostId: String, tab: OrbitMacTerminalTabItem) -> some View {
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: tab.terminalId)
        let surface = mountedSurfacesByKey[surfaceKey]
            ?? OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: tab.terminalId)
        let matchCount = surface?.surfaceState.searchMatchCount ?? 0
        let activeIdx = surface?.surfaceState.searchActiveIndex ?? 0
        let regexError = surface?.surfaceState.searchRegexError

        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Search terminal output…"), text: $searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5, design: .monospaced))
                .focused($searchFieldFocused)
                .onSubmit {
                    surface?.stepSearchMatch(delta: 1)
                }
                .onChange(of: searchQuery) { _, next in
                    surface?.updateSearch(query: next, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
                }

            if let regexError {
                Text(regexError)
                    .font(.system(size: 10))
                    .foregroundStyle(palette.danger)
                    .lineLimit(1)
            } else if !searchQuery.isEmpty {
                Text(matchCount == 0 ? "0 / 0" : "\(activeIdx) / \(matchCount)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(matchCount == 0 ? palette.warning : palette.fgMuted)
            }

            Button {
                searchCaseSensitive.toggle()
                surface?.updateSearch(query: searchQuery, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
            } label: {
                Text("Aa")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(searchCaseSensitive ? palette.onPrimary : palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(searchCaseSensitive ? palette.accentSky : palette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Case Sensitive"))

            Button {
                searchRegex.toggle()
                surface?.updateSearch(query: searchQuery, caseSensitive: searchCaseSensitive, isRegex: searchRegex)
            } label: {
                Text(".*")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(searchRegex ? palette.onPrimary : palette.fgMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(searchRegex ? palette.accentSky : palette.subtleFill, in: RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
            .help(OrbitL10n.tr("Regular Expression"))

            Button {
                surface?.stepSearchMatch(delta: -1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)
            .keyboardShortcut("g", modifiers: [.command, .shift])

            Button {
                surface?.stepSearchMatch(delta: 1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .disabled(matchCount == 0)
            .keyboardShortcut("g", modifiers: [.command])

            Button {
                surface?.clearSearch()
                isSearchOpen = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.fgMuted)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(palette.elevated)
    }

    // MARK: - Resizable Split Panes Grid (1–4 Panes with Draggable Sashes)

    private func resolvedValidPanes() -> [OrbitTerminalPaneEntry] {
        let filtered = splitPanes.filter { entry in
            hostTabs.contains(where: { $0.id == entry.tabId })
        }
        if !filtered.isEmpty { return filtered }
        if let active = activeTab {
            return [OrbitTerminalPaneEntry(id: "pane-\(active.id)", tabId: active.id)]
        }
        return []
    }

    @ViewBuilder
    private func splitPanesGrid(palette: OrbitPalette, hostId: String) -> some View {
        let validPanes = resolvedValidPanes()
        let sashThickness = OrbitTerminalSplitSash.hitThickness

        switch validPanes.count {
        case 0:
            emptyTerminalLauncher(palette: palette, hostId: hostId)

        case 1:
            if let tab = hostTabs.first(where: { $0.id == validPanes[0].tabId }) {
                terminalPaneCard(
                    palette: palette,
                    hostId: hostId,
                    pane: validPanes[0],
                    paneIndex: 0,
                    tab: tab,
                    showSplitChrome: false
                )
            }

        case 2:
            GeometryReader { proxy in
                let ratio = OrbitTerminalSplitLayoutLogic.clampRatio(primarySplitRatio)
                if splitOrientation == .horizontal {
                    let usableW = max(120, proxy.size.width - sashThickness)
                    let firstW = max(60, usableW * CGFloat(ratio))
                    let secondW = max(60, usableW - firstW)
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: firstW, height: proxy.size.height)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: ratio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { primarySplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: proxy.size.height)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: secondW, height: proxy.size.height)
                    }
                } else {
                    let usableH = max(120, proxy.size.height - sashThickness)
                    let firstH = max(60, usableH * CGFloat(ratio))
                    let secondH = max(60, usableH - firstH)
                    VStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: proxy.size.width, height: firstH)
                        OrbitTerminalSplitSash(
                            axis: .horizontal,
                            palette: palette,
                            totalSpan: usableH,
                            currentRatio: ratio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { primarySplitRatio = $0 }
                        )
                        .frame(width: proxy.size.width, height: sashThickness)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: proxy.size.width, height: secondH)
                    }
                }
            }

        case 3:
            GeometryReader { proxy in
                let vRatio = OrbitTerminalSplitLayoutLogic.clampRatio(verticalGridSplitRatio)
                let topRatio = OrbitTerminalSplitLayoutLogic.clampRatio(topRowSplitRatio)
                let usableH = max(120, proxy.size.height - sashThickness)
                let topH = max(60, usableH * CGFloat(vRatio))
                let bottomH = max(60, usableH - topH)
                let usableW = max(120, proxy.size.width - sashThickness)
                let topLeftW = max(60, usableW * CGFloat(topRatio))
                let topRightW = max(60, usableW - topLeftW)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topLeftW, height: topH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: topRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { topRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: topH)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topRightW, height: topH)
                    }
                    .frame(width: proxy.size.width, height: topH)

                    OrbitTerminalSplitSash(
                        axis: .horizontal,
                        palette: palette,
                        totalSpan: usableH,
                        currentRatio: vRatio,
                        reduceMotion: reduceMotion,
                        onChangeRatio: { verticalGridSplitRatio = $0 }
                    )
                    .frame(width: proxy.size.width, height: sashThickness)

                    paneByEntry(validPanes[2], paneIndex: 2, palette: palette, hostId: hostId, showSplitChrome: true)
                        .frame(width: proxy.size.width, height: bottomH)
                }
            }

        default:
            GeometryReader { proxy in
                let vRatio = OrbitTerminalSplitLayoutLogic.clampRatio(verticalGridSplitRatio)
                let topRatio = OrbitTerminalSplitLayoutLogic.clampRatio(topRowSplitRatio)
                let bottomRatio = OrbitTerminalSplitLayoutLogic.clampRatio(bottomRowSplitRatio)
                let usableH = max(120, proxy.size.height - sashThickness)
                let topH = max(60, usableH * CGFloat(vRatio))
                let bottomH = max(60, usableH - topH)
                let usableW = max(120, proxy.size.width - sashThickness)
                let topLeftW = max(60, usableW * CGFloat(topRatio))
                let topRightW = max(60, usableW - topLeftW)
                let bottomLeftW = max(60, usableW * CGFloat(bottomRatio))
                let bottomRightW = max(60, usableW - bottomLeftW)

                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneByEntry(validPanes[0], paneIndex: 0, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topLeftW, height: topH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: topRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { topRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: topH)
                        paneByEntry(validPanes[1], paneIndex: 1, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: topRightW, height: topH)
                    }
                    .frame(width: proxy.size.width, height: topH)

                    OrbitTerminalSplitSash(
                        axis: .horizontal,
                        palette: palette,
                        totalSpan: usableH,
                        currentRatio: vRatio,
                        reduceMotion: reduceMotion,
                        onChangeRatio: { verticalGridSplitRatio = $0 }
                    )
                    .frame(width: proxy.size.width, height: sashThickness)

                    HStack(spacing: 0) {
                        paneByEntry(validPanes[2], paneIndex: 2, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: bottomLeftW, height: bottomH)
                        OrbitTerminalSplitSash(
                            axis: .vertical,
                            palette: palette,
                            totalSpan: usableW,
                            currentRatio: bottomRatio,
                            reduceMotion: reduceMotion,
                            onChangeRatio: { bottomRowSplitRatio = $0 }
                        )
                        .frame(width: sashThickness, height: bottomH)
                        paneByEntry(validPanes[3], paneIndex: 3, palette: palette, hostId: hostId, showSplitChrome: true)
                            .frame(width: bottomRightW, height: bottomH)
                    }
                    .frame(width: proxy.size.width, height: bottomH)
                }
            }
        }
    }

    @ViewBuilder
    private func paneByEntry(
        _ entry: OrbitTerminalPaneEntry,
        paneIndex: Int,
        palette: OrbitPalette,
        hostId: String,
        showSplitChrome: Bool
    ) -> some View {
        if let tab = hostTabs.first(where: { $0.id == entry.tabId }) {
            terminalPaneCard(
                palette: palette,
                hostId: hostId,
                pane: entry,
                paneIndex: paneIndex,
                tab: tab,
                showSplitChrome: showSplitChrome
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func terminalPaneCard(
        palette: OrbitPalette,
        hostId: String,
        pane: OrbitTerminalPaneEntry,
        paneIndex: Int,
        tab: OrbitMacTerminalTabItem,
        showSplitChrome: Bool
    ) -> some View {
        let isFocused = (focusedPaneId == pane.id) || (focusedPaneId == nil && activeTabId == tab.id)
        let isDetached = tab.isDetached || OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId)
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: hostId, terminalId: tab.terminalId)
        let existingSurface = mountedSurfacesByKey[surfaceKey]
            ?? OrbitTerminalSurfaceRegistry.shared.existingSurface(hostId: hostId, terminalId: tab.terminalId)

        VStack(spacing: 0) {
            if showSplitChrome {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isFocused ? palette.accentSky : palette.fgFaint)
                        .frame(width: 6, height: 6)
                    Text("\(tab.title) · slot \(tab.slot)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(isFocused ? palette.fgPrimary : palette.fgMuted)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        closeSplitPane(pane.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Close Split Pane"))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isFocused ? palette.accentSky.opacity(0.08) : palette.drawer)
                .contentShape(Rectangle())
                .onTapGesture {
                    markPaneFocused(pane: pane, paneIndex: paneIndex, tab: tab, focusResponder: true)
                }
                OrbitMacHairline()
            }

            if let existingSurface {
                OrbitTerminalSurfaceStatusStrip(
                    surface: existingSurface,
                    palette: palette,
                    onSendToComposer: { snippet in
                        appendSnippetToComposer(snippet)
                    },
                    onRerunCommand: { cmd in
                        existingSurface.runCommandLine(cmd)
                    }
                )
            }

            if isDetached {
                VStack(spacing: 10) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.accentSky)
                    Text(OrbitL10n.tr("Terminal is popped out in a floating window"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                    Text(OrbitL10n.tr("Reparenting preserves the live PTY without replaying history."))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgMuted)
                    Button(OrbitL10n.tr("Dock Back to Side Panel")) {
                        dockBackWindow(hostId: hostId, terminalId: tab.terminalId)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                OrbitTerminalSurfaceContainerBridge(
                    hostId: hostId,
                    terminalId: tab.terminalId,
                    slotFallback: tab.slot,
                    desktop: store.desktopBridge,
                    palette: palette,
                    fontSize: effectiveFontSize,
                    onResizeSession: { cols, rows in
                        store.resizeTerminalSession(hostId: hostId, terminalId: tab.terminalId, cols: cols, rows: rows)
                    },
                    onOpenURL: { url in
                        guard url.user == nil,
                              url.password == nil,
                              let scheme = url.scheme?.lowercased(),
                              scheme == "http" || scheme == "https",
                              let host = url.host, !host.isEmpty else {
                            store.showToast(
                                OrbitL10n.tr("Blocked untrusted terminal URL"),
                                style: .warning
                            )
                            return
                        }
                        if OrbitSandboxedWebPolicy.isAllowedNavigationURL(url, isInlineHtmlMode: false) {
                            store.openInspectorTab(.browser, title: host, targetId: url.absoluteString)
                        } else if let safeExternalURL = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(url.absoluteString),
                                  safeExternalURL.user == nil,
                                  safeExternalURL.password == nil {
                            NSWorkspace.shared.open(safeExternalURL)
                        } else {
                            store.showToast(
                                OrbitL10n.tr("Blocked untrusted terminal URL"),
                                style: .warning
                            )
                        }
                    },
                    onOpenWorkspaceFile: { path, line, col in
                        store.openFileAtLocation(path: path, line: line, column: col)
                    },
                    onSendSelectionToComposer: { snippet in
                        appendSnippetToComposer(snippet)
                    },
                    onSearchShortcut: {
                        toggleSearch()
                    },
                    onZoomDeltaShortcut: { delta in
                        adjustZoom(by: delta)
                    },
                    onResetZoomShortcut: {
                        fontSizeDelta = 0
                    },
                    onSplitVerticalShortcut: {
                        guard splitPanes.count < Self.maxSplitPanes else { return }
                        splitOrientation = .horizontal
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    },
                    onSplitHorizontalShortcut: {
                        guard splitPanes.count < Self.maxSplitPanes else { return }
                        splitOrientation = .vertical
                        Task { @MainActor in
                            await spawnNewSlotTab(hostId: hostId, addAsSplit: true)
                        }
                    },
                    onJumpOscBlockShortcut: { dir in
                        OrbitTerminalSurfaceRegistry.shared
                            .existingSurface(hostId: hostId, terminalId: tab.terminalId)?
                            .jumpToOscBlock(direction: dir)
                    },
                    onSwitchPaneFocusShortcut: { dir in
                        switchSplitPaneFocus(direction: dir, fromPaneId: pane.id, hostId: hostId)
                    },
                    onDidFocusTerminal: {
                        markPaneFocused(pane: pane, paneIndex: paneIndex, tab: tab, focusResponder: false)
                    },
                    onSurfaceReady: { ready in
                        if mountedSurfacesByKey[surfaceKey] !== ready {
                            DispatchQueue.main.async {
                                mountedSurfacesByKey[surfaceKey] = ready
                            }
                        }
                    }
                )
                .id("\(hostId)::\(tab.terminalId)::\(detachedRefreshNonce)")
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded {
                    markPaneFocused(pane: pane, paneIndex: paneIndex, tab: tab, focusResponder: false)
                })
            }
        }
        .overlay {
            if showSplitChrome && isFocused {
                Rectangle()
                    .strokeBorder(palette.accentSky.opacity(0.70), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func emptyTerminalLauncher(palette: OrbitPalette, hostId: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "apple.terminal")
                .font(.system(size: 26))
                .foregroundStyle(palette.fgMuted)
            Text(OrbitL10n.tr("No active terminal slots"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
            Text(OrbitL10n.tr("Launch a persistent detached shim shell (slots 1–8) with full ANSI colors and OSC 133 blocks."))
                .font(.system(size: 11.5))
                .foregroundStyle(palette.fgMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button {
                Task { @MainActor in
                    await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
                }
            } label: {
                Label(OrbitL10n.tr("New Shell"), systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isStartingSlot)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Slot, Rename, Split Focus & Detached Sync Lifecycle Actions

    private func markPaneFocused(
        pane: OrbitTerminalPaneEntry,
        paneIndex: Int,
        tab: OrbitMacTerminalTabItem,
        focusResponder: Bool
    ) {
        focusedPaneId = pane.id
        activeTabId = tab.id
        store.activeTerminalId = tab.terminalId
        if paneIndex == 0 || paneIndex == 1 {
            lastFocusedTopPaneIndex = paneIndex
        }
        if focusResponder {
            OrbitTerminalSurfaceRegistry.shared
                .existingSurface(hostId: tab.hostId, terminalId: tab.terminalId)?
                .focusTerminal()
        }
    }

    private func switchSplitPaneFocus(
        direction: OrbitTerminalPaneFocusDirection,
        fromPaneId: String,
        hostId: String
    ) {
        let validPanes = resolvedValidPanes()
        guard validPanes.count > 1 else { return }
        let currentIdx = validPanes.firstIndex(where: { $0.id == fromPaneId })
            ?? validPanes.firstIndex(where: { $0.id == focusedPaneId })
            ?? 0
        guard let nextIdx = OrbitTerminalSplitLayoutLogic.nextPaneIndex(
            paneCount: validPanes.count,
            currentIndex: currentIdx,
            orientation: splitOrientation,
            direction: direction,
            preferredTopIndex: lastFocusedTopPaneIndex
        ) else {
            return
        }
        let targetPane = validPanes[nextIdx]
        guard let targetTab = hostTabs.first(where: { $0.id == targetPane.tabId }) else { return }
        markPaneFocused(pane: targetPane, paneIndex: nextIdx, tab: targetTab, focusResponder: true)
    }

    private func beginRenamingTab(_ tab: OrbitMacTerminalTabItem) {
        selectTab(tab)
        renamingTabId = tab.id
        renameDraftTitle = tab.title
        DispatchQueue.main.async {
            renameFieldFocused = true
        }
    }

    private func commitTabRename(tabId: String, hostId: String) {
        guard renamingTabId == tabId else { return }
        let trimmed = renameDraftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingTabId = nil
        renameDraftTitle = ""
        guard !trimmed.isEmpty,
              var tabs = store.ui.terminalTabsByHost[hostId],
              let idx = tabs.firstIndex(where: { $0.id == tabId }) else {
            return
        }
        if tabs[idx].title != trimmed {
            tabs[idx].title = trimmed
            store.ui.terminalTabsByHost[hostId] = tabs
            OrbitTerminalSurfaceRegistry.shared.updateDetachedWindowTitle(
                hostId: hostId,
                terminalId: tabs[idx].terminalId,
                title: "Orbit Terminal — \(trimmed)"
            )
        }
    }

    private func cancelTabRename() {
        renamingTabId = nil
        renameDraftTitle = ""
    }

    private func syncTabDetachedFlag(hostId: String, terminalId: String, isDetached: Bool) {
        guard var tabs = store.ui.terminalTabsByHost[hostId],
              let idx = tabs.firstIndex(where: { $0.terminalId == terminalId }),
              tabs[idx].isDetached != isDetached else {
            return
        }
        tabs[idx].isDetached = isDetached
        store.ui.terminalTabsByHost[hostId] = tabs
    }

    private func reconcileDetachedFlags(hostId: String) {
        guard var tabs = store.ui.terminalTabsByHost[hostId], !tabs.isEmpty else { return }
        var changed = false
        for idx in tabs.indices {
            let liveDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(
                hostId: hostId,
                terminalId: tabs[idx].terminalId
            )
            if tabs[idx].isDetached != liveDetached {
                tabs[idx].isDetached = liveDetached
                changed = true
            }
        }
        if changed {
            store.ui.terminalTabsByHost[hostId] = tabs
        }
    }

    private func syncDetachedSurfacesTheme(palette: OrbitPalette, fontSize: CGFloat, hostId: String) {
        for tab in hostTabs {
            if OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId) {
                OrbitTerminalSurfaceRegistry.shared
                    .existingSurface(hostId: hostId, terminalId: tab.terminalId)?
                    .applyTheme(palette: palette, fontSize: fontSize)
            }
        }
    }

    private func resolvedFocusedTab() -> OrbitMacTerminalTabItem? {
        if let focusedPaneId,
           let entry = splitPanes.first(where: { $0.id == focusedPaneId }),
           let tab = hostTabs.first(where: { $0.id == entry.tabId }) {
            return tab
        }
        return activeTab
    }

    private func nextAvailableSlot(in tabs: [OrbitMacTerminalTabItem]) -> UInt8? {
        let used = Set(tabs.map(\.slot))
        for candidate in UInt8(1)...UInt8(Self.maxSlots) {
            if !used.contains(candidate) {
                return candidate
            }
        }
        return nil
    }

    private func bootstrapTabsIfNeeded(hostId: String) async {
        guard !hostId.isEmpty else { return }
        reconcileDetachedFlags(hostId: hostId)
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []

        // If a specific terminalId was requested (e.g. from Scripts Logs), ensure it has a tab and focus it
        if let requestedId = terminalId, !requestedId.isEmpty {
            if let existing = tabs.first(where: { $0.terminalId == requestedId }) {
                selectTab(existing)
                return
            }
            let slot = nextAvailableSlot(in: tabs) ?? 1
            let title = store.fleet.hostDetailsById[hostId]?.terminals
                .first(where: { $0.terminalId == requestedId })?.title
            let cleanTitle = (title?.isEmpty == false ? title : nil) ?? "Shell \(slot)"
            let created = OrbitMacTerminalTabItem(
                hostId: hostId,
                terminalId: requestedId,
                slot: slot,
                title: cleanTitle,
                cwd: store.activeCwd,
                isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: requestedId)
            )
            tabs.append(created)
            store.ui.terminalTabsByHost[hostId] = tabs
            selectTab(created)
            return
        }

        if tabs.isEmpty {
            await spawnNewSlotTab(hostId: hostId, addAsSplit: false)
        } else if activeTabId == nil || !tabs.contains(where: { $0.id == activeTabId }) {
            if let first = tabs.first {
                selectTab(first)
            }
        }
    }

    private func spawnNewSlotTab(hostId: String, addAsSplit: Bool) async {
        guard !hostId.isEmpty, !isStartingSlot else { return }
        let existingTabs = store.ui.terminalTabsByHost[hostId] ?? []
        guard let slot = nextAvailableSlot(in: existingTabs) else {
            store.showToast(OrbitL10n.tr("All 8 terminal slots are currently in use"), style: .warning)
            return
        }
        isStartingSlot = true
        defer { isStartingSlot = false }

        let cwd = store.activeCwd
        let ensuredId = await store.ensureTerminalForSlot(hostId: hostId, cwd: cwd, slot: slot)
        let resolvedTermId = (ensuredId?.isEmpty == false ? ensuredId : nil) ?? "slot-\(slot)"
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        if let already = tabs.first(where: { $0.terminalId == resolvedTermId }) {
            selectTab(already, addAsSplit: addAsSplit)
            return
        }
        let item = OrbitMacTerminalTabItem(
            hostId: hostId,
            terminalId: resolvedTermId,
            slot: slot,
            title: "Shell \(slot)",
            cwd: cwd,
            isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: resolvedTermId)
        )
        tabs.append(item)
        store.ui.terminalTabsByHost[hostId] = tabs
        store.activeTerminalId = resolvedTermId
        selectTab(item, addAsSplit: addAsSplit)
    }

    private func attachExistingTerminal(hostId: String, summary: FfiTerminalSummary) {
        var tabs = store.ui.terminalTabsByHost[hostId] ?? []
        if let existing = tabs.first(where: { $0.terminalId == summary.terminalId }) {
            selectTab(existing)
            return
        }
        guard let slot = nextAvailableSlot(in: tabs) else {
            store.showToast(OrbitL10n.tr("All 8 terminal slots are currently in use"), style: .warning)
            return
        }
        let cleanTitle = summary.title.isEmpty ? "Shell \(slot)" : summary.title
        let item = OrbitMacTerminalTabItem(
            hostId: hostId,
            terminalId: summary.terminalId,
            slot: slot,
            title: cleanTitle,
            cwd: summary.cwd,
            isDetached: OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: summary.terminalId)
        )
        tabs.append(item)
        store.ui.terminalTabsByHost[hostId] = tabs
        selectTab(item)

        // Bind surviving shim onto the chosen wire slot off-main
        if let core = store.session?.core {
            let termId = summary.terminalId
            Task {
                await OrbitCoreExecutor.shared.run(lane: .userInitiated) {
                    core.attachTerminal(hostId: hostId, terminalId: termId, slot: slot)
                }
            }
        }
    }

    private func selectTab(_ tab: OrbitMacTerminalTabItem, addAsSplit: Bool = false) {
        activeTabId = tab.id
        store.activeTerminalId = tab.terminalId
        if addAsSplit && splitPanes.count < Self.maxSplitPanes {
            if splitPanes.isEmpty, let previous = hostTabs.first(where: { $0.id != tab.id }) {
                splitPanes.append(OrbitTerminalPaneEntry(id: "pane-\(previous.id)", tabId: previous.id))
            }
            let newPane = OrbitTerminalPaneEntry(id: "pane-\(tab.id)-\(UUID().uuidString.prefix(4))", tabId: tab.id)
            splitPanes.append(newPane)
            focusedPaneId = newPane.id
        } else if let existingPane = splitPanes.first(where: { $0.tabId == tab.id }) {
            focusedPaneId = existingPane.id
        } else if splitPanes.count <= 1 {
            let single = OrbitTerminalPaneEntry(id: "pane-\(tab.id)", tabId: tab.id)
            splitPanes = [single]
            focusedPaneId = single.id
        } else if let focusedId = focusedPaneId,
                  let idx = splitPanes.firstIndex(where: { $0.id == focusedId }) {
            splitPanes[idx].tabId = tab.id
        } else {
            splitPanes[0].tabId = tab.id
            focusedPaneId = splitPanes[0].id
        }
    }

    private func closeSplitPane(_ paneId: String) {
        splitPanes.removeAll { $0.id == paneId }
        if focusedPaneId == paneId {
            focusedPaneId = splitPanes.first?.id
            if let firstTabId = splitPanes.first?.tabId {
                activeTabId = firstTabId
            }
        }
    }

    private func detachTabOnly(_ tab: OrbitMacTerminalTabItem) {
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: tab.hostId, terminalId: tab.terminalId)
        removeTabFromLists(tab)
        store.showToast(OrbitL10n.fmt("Detached %@ (still running in shim)", tab.title), style: .info)
    }

    private func killAndRemoveTab(_ tab: OrbitMacTerminalTabItem) async {
        OrbitTerminalSurfaceRegistry.shared.closeSurface(hostId: tab.hostId, terminalId: tab.terminalId)
        await store.killTerminalSession(hostId: tab.hostId, terminalId: tab.terminalId)
        removeTabFromLists(tab)
    }

    private func removeTabFromLists(_ tab: OrbitMacTerminalTabItem) {
        if renamingTabId == tab.id {
            cancelTabRename()
        }
        let surfaceKey = OrbitTerminalSurfaceRegistry.shared.surfaceKey(hostId: tab.hostId, terminalId: tab.terminalId)
        mountedSurfacesByKey.removeValue(forKey: surfaceKey)
        var tabs = store.ui.terminalTabsByHost[tab.hostId] ?? []
        tabs.removeAll { $0.id == tab.id }
        store.ui.terminalTabsByHost[tab.hostId] = tabs
        splitPanes.removeAll { $0.tabId == tab.id }
        if activeTabId == tab.id {
            activeTabId = tabs.first?.id
            store.activeTerminalId = tabs.first?.terminalId
        }
        if splitPanes.isEmpty, let next = tabs.first {
            let pane = OrbitTerminalPaneEntry(id: "pane-\(next.id)", tabId: next.id)
            splitPanes = [pane]
            focusedPaneId = pane.id
        }
    }

    private func dockBackWindow(hostId: String, terminalId: String) {
        OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(hostId: hostId, terminalId: terminalId)
        syncTabDetachedFlag(hostId: hostId, terminalId: terminalId, isDetached: false)
        detachedRefreshNonce &+= 1
    }

    private func toggleDetachWindow(hostId: String, tab: OrbitMacTerminalTabItem, palette: OrbitPalette) {
        let isDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId)
        if isDetached {
            dockBackWindow(hostId: hostId, terminalId: tab.terminalId)
        } else {
            let storeRef = store
            let termId = tab.terminalId
            OrbitTerminalSurfaceRegistry.shared.detachToFloatingWindow(
                hostId: hostId,
                terminalId: termId,
                title: "Orbit Terminal — \(tab.title)",
                slotFallback: tab.slot,
                desktop: store.desktopBridge,
                isDark: palette.isDark,
                fontSize: effectiveFontSize,
                palette: palette,
                preferredSize: preferences.detachedTerminalSize,
                onSizeChanged: { nextSize in
                    preferences.detachedTerminalSize = nextSize
                },
                onReattachRequested: {
                    if var tabs = storeRef.ui.terminalTabsByHost[hostId],
                       let idx = tabs.firstIndex(where: { $0.terminalId == termId }),
                       tabs[idx].isDetached {
                        tabs[idx].isDetached = false
                        storeRef.ui.terminalTabsByHost[hostId] = tabs
                    }
                    detachedRefreshNonce &+= 1
                }
            )
            syncTabDetachedFlag(hostId: hostId, terminalId: termId, isDetached: true)
            detachedRefreshNonce &+= 1
        }
    }

    private func toggleSearch() {
        isSearchOpen.toggle()
        if isSearchOpen {
            searchFieldFocused = true
        } else if let tab = resolvedFocusedTab() {
            OrbitTerminalSurfaceRegistry.shared
                .existingSurface(hostId: effectiveHostId, terminalId: tab.terminalId)?
                .clearSearch()
        }
    }

    private func adjustZoom(by delta: CGFloat) {
        fontSizeDelta = min(max(fontSizeDelta + delta, -4.0), 10.0)
    }

    private func appendSnippetToComposer(_ snippet: String) {
        let trimmed = snippet.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let fenced = "```\n\(trimmed)\n```"
        if store.composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.composer.text = fenced
        } else {
            store.composer.text = "\(store.composer.text)\n\n\(fenced)"
        }
        store.scheduleComposerDraftPersist()
        store.showToast(OrbitL10n.tr("Sent terminal output to Composer"), style: .success)
    }
}

// MARK: - Isolated OSC 133 Command Blocks & Stream Disconnect Strip

private struct OrbitTerminalSurfaceStatusStrip: View {
    let surface: OrbitTerminalHostNSView
    let palette: OrbitPalette
    let onSendToComposer: (String) -> Void
    let onRerunCommand: (String) -> Void

    var body: some View {
        let state = surface.surfaceState
        VStack(spacing: 0) {
            if case let .disconnected(reason) = state.streamStatus {
                HStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.warning)
                    Text(reason ?? OrbitL10n.tr("Terminal byte stream disconnected"))
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(1)
                    Spacer()
                    Button(OrbitL10n.tr("Reconnect")) {
                        surface.reconnectStream()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(palette.warning.opacity(0.10))
                OrbitMacHairline()
            }

            if !state.oscBlocks.isEmpty {
                let activeBlock = state.selectedOscBlockId.flatMap { id in
                    state.oscBlocks.first(where: { $0.id == id })
                } ?? state.oscBlocks.last
                if let block = activeBlock {
                    let activeIndex = (state.oscBlocks.firstIndex(where: { $0.id == block.id }) ?? 0) + 1
                    HStack(spacing: 6) {
                        // Exit code / running status pill
                        oscExitBadge(for: block)

                        Text(block.commandLine.isEmpty ? OrbitL10n.tr("Command") : block.commandLine)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("\(activeIndex)/\(state.oscBlocks.count)")
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)

                        Button {
                            surface.jumpToOscBlock(direction: .prev)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex <= 1)
                        .help(OrbitL10n.tr("Previous Command Block (⌘↑)"))

                        Button {
                            surface.jumpToOscBlock(direction: .next)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .disabled(activeIndex >= state.oscBlocks.count)
                        .help(OrbitL10n.tr("Next Command Block (⌘↓)"))

                        if !block.commandLine.isEmpty {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(block.commandLine, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Copy Command"))

                            Button {
                                onRerunCommand(block.commandLine)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.fgMuted)
                            }
                            .buttonStyle(.plain)
                            .help(OrbitL10n.tr("Rerun Command"))
                        }

                        Button {
                            let output = surface.extractOutput(for: block)
                            let text = output.isEmpty ? block.commandLine : output
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        } label: {
                            Image(systemName: "text.alignleft")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Copy Command Output"))

                        Button {
                            let output = surface.extractOutput(for: block)
                            let header = block.commandLine.isEmpty ? "" : "$ \(block.commandLine)\n"
                            onSendToComposer("\(header)\(output)")
                        } label: {
                            Image(systemName: "arrow.turn.up.left")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.accentSky)
                        }
                        .buttonStyle(.plain)
                        .help(OrbitL10n.tr("Send Output to Composer"))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(palette.elevated.opacity(0.85))
                    OrbitMacHairline()
                }
            }
        }
    }

    @ViewBuilder
    private func oscExitBadge(for block: OrbitOsc133CommandBlock) -> some View {
        if let code = block.exitCode {
            let ok = code == 0
            HStack(spacing: 3) {
                Image(systemName: ok ? "checkmark" : "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                if !ok {
                    Text("\(code)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                }
            }
            .foregroundStyle(ok ? palette.direct : palette.danger)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background((ok ? palette.direct : palette.danger).opacity(0.14), in: Capsule())
        } else if block.finishedAtMs == nil {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.65)
                Text(OrbitL10n.tr("Running"))
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .foregroundStyle(palette.accentSky)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(palette.accentSky.opacity(0.12), in: Capsule())
        } else {
            Image(systemName: "terminal")
                .font(.system(size: 9.5))
                .foregroundStyle(palette.fgMuted)
        }
    }
}
