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
        fontSize: CGFloat
    ) -> OrbitTerminalHostNSView {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        accessSequence &+= 1
        lastAccessSeqByKey[key] = accessSequence
        if let existing = surfaces[key] {
            existing.attachDesktopIfNeeded(desktop)
            existing.applyTheme(isDark: isDark, fontSize: fontSize)
            return existing
        }
        let created = OrbitTerminalHostNSView(
            hostId: hostId,
            terminalId: terminalId,
            slotFallback: slotFallback,
            desktop: desktop,
            isDark: isDark,
            fontSize: fontSize
        )
        surfaces[key] = created
        evictIdleSurfacesIfNeeded(protecting: key)
        return created
    }

    public func isDetached(hostId: String, terminalId: String) -> Bool {
        detachedWindows[surfaceKey(hostId: hostId, terminalId: terminalId)] != nil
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
        preferredSize: CGSize? = nil,
        onSizeChanged: ((CGSize) -> Void)? = nil,
        onReattachRequested: @escaping () -> Void
    ) {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        let hostView = surface(
            hostId: hostId,
            terminalId: terminalId,
            slotFallback: slotFallback,
            desktop: desktop,
            isDark: isDark,
            fontSize: fontSize
        )

        if let existingWin = detachedWindows[key] {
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
    private var onWillClose: (() -> Void)?
    private var onSizeChanged: ((CGSize) -> Void)?
    private var suppressCloseCallback = false

    init(
        title: String,
        initialSize: CGSize = CGSize(width: 860, height: 540),
        surfaceView: OrbitTerminalHostNSView,
        onSizeChanged: ((CGSize) -> Void)? = nil,
        onWillClose: @escaping () -> Void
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
        window?.makeFirstResponder(surfaceView)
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
enum OrbitTerminalOutputOp: Sendable {
    case text(String, OrbitTerminalRichStyle)
    case carriageReturn
    case backspace
    case clearScreen
    case eraseToLineEnd
    case osc133(String)
    case windowTitle(String)
}

/// Stateful UTF-8 + SGR (16 / 256 / 24-bit RGB, bold, dim, italic, underline, reverse, strike) +
/// VT100 control + OSC 133 decoder that never drops ANSI colors or corrupts chunk boundaries.
struct OrbitTerminalRichStreamDecoder: Sendable {
    private enum ParseState: Sendable {
        case normal
        case esc
        case csi
        case osc
        case oscEsc
        case charsetDesignate
    }

    private static let xtermCube: [UInt8] = [0, 95, 135, 175, 215, 255]

    private var utf8Carry: [UInt8] = []
    private var state: ParseState = .normal
    private var paramBuf: String = ""
    private var oscBuf: String = ""
    private var pendingCR: Bool = false
    private var currentStyle = OrbitTerminalRichStyle()

    mutating func reset() {
        utf8Carry.removeAll(keepingCapacity: true)
        state = .normal
        paramBuf.removeAll(keepingCapacity: true)
        oscBuf.removeAll(keepingCapacity: true)
        pendingCR = false
        currentStyle = OrbitTerminalRichStyle()
    }

    mutating func decode(_ bytes: Data) -> [OrbitTerminalOutputOp] {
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
            if pendingCR && state == .normal {
                pendingCR = false
                if v == 0x0A { // CRLF -> simple newline
                    textAccum.unicodeScalars.append(scalar)
                    continue
                } else {
                    flushText()
                    ops.append(.carriageReturn)
                }
            }

            switch state {
            case .normal:
                switch v {
                case 0x1B: // ESC
                    flushText()
                    state = .esc
                case 0x0D: // CR (defer until next scalar to distinguish CRLF vs progress overwrite)
                    flushText()
                    pendingCR = true
                case 0x08: // BS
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
                if v == 0x5B { // '[' CSI
                    paramBuf.removeAll(keepingCapacity: true)
                    state = .csi
                } else if v == 0x5D { // ']' OSC
                    oscBuf.removeAll(keepingCapacity: true)
                    state = .osc
                } else if v == 0x28 || v == 0x29 || v == 0x2A || v == 0x2B { // Charset designate ESC ( B etc.
                    state = .charsetDesignate
                } else if v == 0x63 { // ESC c -> RIS full terminal reset
                    currentStyle = OrbitTerminalRichStyle()
                    ops.append(.clearScreen)
                    state = .normal
                } else {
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
            }
        }

        flushText()
        return ops
    }

    private mutating func handleCsi(finalByte: UInt32, params: String, ops: inout [OrbitTerminalOutputOp]) {
        switch finalByte {
        case 0x6D: // 'm' SGR
            applySgr(params)
        case 0x4A: // 'J' Erase in Display
            let clean = params.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean == "2" || clean == "3" {
                ops.append(.clearScreen)
            }
        case 0x4B: // 'K' Erase in Line
            let clean = params.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.isEmpty || clean == "0" {
                ops.append(.eraseToLineEnd)
            } else if clean == "2" {
                ops.append(.carriageReturn)
                ops.append(.eraseToLineEnd)
            }
        default:
            break
        }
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

// MARK: - Nonisolated Lifecycle Handle

private final class OrbitTerminalLifecycleHandle: @unchecked Sendable {
    private struct State {
        var stopped: Bool = false
        var generation: UInt64 = 0
        var byteStream: FfiTerminalByteStream?
        var inputContinuation: AsyncStream<Data>.Continuation?
        var inputWriterTask: Task<Void, Never>?
        var resizeDebounceTask: Task<Void, Never>?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    var isStopped: Bool {
        lock.withLock { $0.stopped }
    }

    func currentGeneration() -> UInt64 {
        lock.withLock { $0.generation }
    }

    func prepareForReconnect() -> (generation: UInt64, previousStream: FfiTerminalByteStream?) {
        lock.withLock { state in
            state.stopped = false
            state.generation &+= 1
            let prev = state.byteStream
            state.byteStream = nil
            return (state.generation, prev)
        }
    }

    func isValid(generation: UInt64) -> Bool {
        lock.withLock { !$0.stopped && $0.generation == generation }
    }

    func setStream(_ stream: FfiTerminalByteStream, expectedGeneration: UInt64) -> Bool {
        lock.withLock { state in
            guard !state.stopped, state.generation == expectedGeneration else { return false }
            state.byteStream = stream
            return true
        }
    }

    func setInputPipeline(
        continuation: AsyncStream<Data>.Continuation,
        writerTask: Task<Void, Never>
    ) {
        let old = lock.withLock { state -> (AsyncStream<Data>.Continuation?, Task<Void, Never>?) in
            guard !state.stopped else { return (continuation, writerTask) }
            let prev = (state.inputContinuation, state.inputWriterTask)
            state.inputContinuation = continuation
            state.inputWriterTask = writerTask
            return prev
        }
        old.0?.finish()
        old.1?.cancel()
    }

    func setResizeTask(_ task: Task<Void, Never>?) {
        let prev = lock.withLock { state -> Task<Void, Never>? in
            let old = state.resizeDebounceTask
            state.resizeDebounceTask = state.stopped ? nil : task
            return old
        }
        prev?.cancel()
    }

    func yieldInput(_ data: Data) {
        let cont = lock.withLock { $0.stopped ? nil : $0.inputContinuation }
        cont?.yield(data)
    }

    func stopAndExtractStream() -> FfiTerminalByteStream? {
        let extracted = lock.withLock { state -> (FfiTerminalByteStream?, AsyncStream<Data>.Continuation?, Task<Void, Never>?, Task<Void, Never>?) in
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
            return (stream, cont, writer, resize)
        }
        extracted.3?.cancel()
        extracted.1?.finish()
        extracted.2?.cancel()
        return extracted.0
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
    private static let maxHiddenOpsCount: Int = 8_000
    private static let resizeDebounceNs: UInt64 = 100_000_000
    private static let defaultFgAttrKey = NSAttributedString.Key("orbitDefaultFg")
    private static let defaultDimFgAttrKey = NSAttributedString.Key("orbitDefaultDimFg")

    private static let urlLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"https?://[^\s<>"'`\)\]]+"#,
        options: [.caseInsensitive]
    )
    private static let filePathLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:^|[\s(\['"])((?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,10})(?::(\d+)(?::(\d+))?)?"#
    )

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
    private var trimmedLineOffset: Int = 0
    private var lastCols: UInt16 = 100
    private var lastRows: UInt16 = 30
    private var fontSize: CGFloat
    private var lastAppliedIsDark: Bool? = nil
    private var lastAppliedFontSize: CGFloat = 0

    // Cached theme colors & font variants for zero-allocation ANSI span rendering
    private var themeBgColor: NSColor = NSColor.orbitHex("#0B0C10")
    private var themeFgColor: NSColor = NSColor.orbitHex("#E6E8F0")
    private var cachedMonoRegular: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private var cachedMonoBold: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .bold)
    private var cachedMonoItalic: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    private var cachedMonoBoldItalic: NSFont = .monospacedSystemFont(ofSize: 12.5, weight: .bold)
    private var cachedTextAttributes: [NSAttributedString.Key: Any] = [:]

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

    init(
        hostId: String,
        terminalId: String,
        slotFallback: UInt8?,
        desktop: OrbitDesktopCore?,
        isDark: Bool,
        fontSize: CGFloat
    ) {
        self.hostId = hostId
        self.terminalId = terminalId
        self.slotFallback = slotFallback
        self.desktop = desktop
        self.fontSize = fontSize
        self.engineKind = .nativePtyFallback
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 380))
        wantsLayer = true
        setupSurface(isDark: isDark)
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

    private func setupSurface(isDark: Bool) {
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
        textView.onSendSelectionToComposer = { [weak self] selection in
            self?.onSendSelectionToComposer?(selection)
        }
        scrollView.documentView = textView

        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyTheme(isDark: isDark, fontSize: fontSize)
    }

    public func applyTheme(isDark: Bool, fontSize: CGFloat) {
        let darkChanged = lastAppliedIsDark != isDark
        let fontChanged = abs(lastAppliedFontSize - fontSize) > 0.01
        guard darkChanged || fontChanged else { return }
        lastAppliedIsDark = isDark
        lastAppliedFontSize = fontSize
        self.fontSize = fontSize

        let bg = isDark ? NSColor.orbitHex("#0B0C10") : NSColor.orbitHex("#F7F8FA")
        let fg = isDark ? NSColor.orbitHex("#E6E8F0") : NSColor.orbitHex("#14161D")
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
            .foregroundColor: isDark ? NSColor.orbitHex("#60A5FA") : NSColor.orbitHex("#2563EB"),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]

        // Retint existing unstyled runs when font/theme changes
        if let storage = textView.textStorage, storage.length > 0 {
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
            if darkChanged {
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
        }

        if fontChanged {
            propagateResizeIfNeeded()
        }
    }

    public override func layout() {
        super.layout()
        propagateResizeIfNeeded()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        flushPendingHiddenOutputIfVisible()
        propagateResizeIfNeeded()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        flushPendingHiddenOutputIfVisible()
    }

    public var displayedText: String {
        textView.string
    }

    /// Returns the last `maxLines` lines of plain text for `@terminal` mentions or live Script log tails.
    public func recentPlainTail(maxLines: Int = 80) -> String {
        let all = textView.string
        guard !all.isEmpty, maxLines > 0 else { return "" }
        let lines = all.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count <= maxLines {
            return all
        }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    public func clearDisplay() {
        pendingHiddenOps.removeAll(keepingCapacity: true)
        pendingHiddenResync = false
        osc133Tracker.reset()
        trimmedLineOffset = 0
        surfaceState.oscBlocks = []
        surfaceState.selectedOscBlockId = nil
        clearSearchHighlights()
        if let storage = textView.textStorage, storage.length > 0 {
            storage.beginEditing()
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
            storage.endEditing()
        } else {
            textView.string = ""
        }
    }

    // MARK: - OSC 133 Navigation & Block Extraction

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
        let lines = currentBufferLines()
        return OrbitOsc133Tracker.extractBlockOutput(
            block: block,
            readLine: { idx in
                guard idx >= 0, idx < lines.count else { return nil }
                return lines[idx]
            },
            bufferLength: lines.count,
            maxLines: maxLines
        )
    }

    public func scrollToLine(_ targetLine: Int) {
        let text = textView.string as NSString
        guard text.length > 0 else { return }
        let clampedLine = max(0, targetLine)
        var currentLine = 0
        var offset = 0
        while currentLine < clampedLine && offset < text.length {
            let lineRange = text.lineRange(for: NSRange(location: offset, length: 0))
            offset = NSMaxRange(lineRange)
            currentLine += 1
        }
        let targetRange = NSRange(location: min(offset, max(0, text.length - 1)), length: 0)
        textView.scrollRangeToVisible(targetRange)
    }

    private func currentBufferLines() -> [String] {
        textView.string.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private func currentViewportTopLine() -> Int {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return 0 }
        let visibleRect = scrollView.documentVisibleRect
        let topPoint = NSPoint(x: 4, y: max(0, visibleRect.minY + 4))
        let glyphIdx = lm.glyphIndex(for: topPoint, in: tc)
        let charIdx = lm.characterIndexForGlyph(at: glyphIdx)
        let prefix = (textView.string as NSString).substring(to: min(charIdx, (textView.string as NSString).length))
        return prefix.reduce(into: 0) { count, ch in
            if ch == "\n" { count += 1 }
        }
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
        let inactiveHighlight = NSColor.systemYellow.withAlphaComponent(0.28)
        let activeHighlight = NSColor.systemOrange.withAlphaComponent(0.55)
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

    // MARK: - Input & Output Pipelines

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
            let flushIntervalNs: UInt64 = 16_000_000 // ~60–120Hz frame-coalesced flush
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
                let hasBuffered = !pendingOps.isEmpty || pendingResync
                let pollTimeoutMs: UInt32 = hasBuffered ? 16 : 250
                let maybeChunk: FfiTerminalByteChunk?
                do {
                    maybeChunk = try stream.nextChunk(timeoutMs: pollTimeoutMs)
                } catch {
                    disconnectReason = error.localizedDescription
                    break
                }
                guard handle.isValid(generation: generation) else { break }
                guard let chunk = maybeChunk else {
                    if hasBuffered, !flushIfNeeded() {
                        break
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
                if nowNs &- lastFlushNs >= flushIntervalNs || pendingBytesCount >= maxBatchBytes {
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

    private var isSurfaceVisiblyMounted: Bool {
        window != nil && !isHiddenOrHasHiddenAncestor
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
        if !isSurfaceVisiblyMounted {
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

    private func attributes(for style: OrbitTerminalRichStyle) -> [NSAttributedString.Key: Any] {
        if style.isDefault {
            return cachedTextAttributes
        }
        let isDark = lastAppliedIsDark ?? true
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
        case (true, true): font = cachedMonoBoldItalic
        case (true, false): font = cachedMonoBold
        case (false, true): font = cachedMonoItalic
        case (false, false): font = cachedMonoRegular
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: resolvedFg,
        ]
        if style.span.fg == nil && !style.reverseVideo {
            if style.span.dim {
                attrs[Self.defaultDimFgAttrKey] = true
            } else {
                attrs[Self.defaultFgAttrKey] = true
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

    private func buildLinkedAttributedString(_ text: String, style: OrbitTerminalRichStyle) -> NSAttributedString {
        let baseAttrs = attributes(for: style)
        let attributed = NSMutableAttributedString(string: text, attributes: baseAttrs)
        let nsText = text as NSString
        guard nsText.length >= 4 else { return attributed }

        // Fast pre-check before running regexes
        if text.contains("http://") || text.contains("https://"), let urlRegex = Self.urlLinkRegex {
            let full = NSRange(location: 0, length: nsText.length)
            for match in urlRegex.matches(in: text, options: [], range: full) {
                let raw = nsText.substring(with: match.range)
                if let url = URL(string: raw) {
                    attributed.addAttribute(.link, value: url, range: match.range)
                }
            }
        }

        if text.contains("/") && text.contains("."), let pathRegex = Self.filePathLinkRegex {
            let full = NSRange(location: 0, length: nsText.length)
            for match in pathRegex.matches(in: text, options: [], range: full) {
                let pathRange = match.range(at: 1)
                guard pathRange.location != NSNotFound, pathRange.length > 0 else { continue }
                // Skip if already linked as an http(s) URL
                if attributed.attribute(.link, at: pathRange.location, effectiveRange: nil) != nil {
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
                    attributed.addAttribute(.link, value: fileUrl, range: highlightRange)
                }
            }
        }

        return attributed
    }

    private func applyRichOpsToStorage(_ ops: [OrbitTerminalOutputOp], isResync: Bool) {
        guard !isTornDown, let storage = textView.textStorage else { return }
        guard isResync || !ops.isEmpty else { return }

        let clipBounds = scrollView.contentView.bounds
        let docHeight = textView.bounds.height
        let wasNearBottom = docHeight <= clipBounds.height + 24
            || clipBounds.maxY >= docHeight - 36

        var oscBlocksUpdated: [OrbitOsc133CommandBlock]? = nil
        var updatedTitle: String? = nil

        storage.beginEditing()
        if isResync && storage.length > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
            osc133Tracker.reset()
            trimmedLineOffset = 0
            oscBlocksUpdated = []
        }

        for op in ops {
            switch op {
            case let .text(chunk, style):
                guard !chunk.isEmpty else { continue }
                storage.append(buildLinkedAttributedString(chunk, style: style))

            case .carriageReturn:
                let ns = storage.string as NSString
                if ns.length > 0 {
                    let lastLine = ns.lineRange(for: NSRange(location: ns.length, length: 0))
                    if lastLine.length > 0 {
                        storage.deleteCharacters(in: lastLine)
                    }
                }

            case .backspace:
                if storage.length > 0 {
                    let ns = storage.string as NSString
                    let lastCharRange = ns.rangeOfComposedCharacterSequence(at: storage.length - 1)
                    let lastChar = ns.substring(with: lastCharRange)
                    if lastChar != "\n" {
                        storage.deleteCharacters(in: lastCharRange)
                    }
                }

            case .clearScreen:
                if storage.length > 0 {
                    storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
                }
                osc133Tracker.reset()
                trimmedLineOffset = 0
                oscBlocksUpdated = []

            case .eraseToLineEnd:
                break

            case let .osc133(payload):
                let currentStr = storage.string
                let lines = currentStr.split(separator: "\n", omittingEmptySubsequences: false)
                let currentRow = max(0, lines.count - 1) + trimmedLineOffset
                let currentCol = lines.last?.count ?? 0
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let lineOffset = trimmedLineOffset
                if let nextBlocks = osc133Tracker.handleOsc(
                    data: payload,
                    row: currentRow,
                    col: currentCol,
                    nowMs: nowMs,
                    readLine: { absIdx in
                        let bufferIdx = absIdx - lineOffset
                        guard bufferIdx >= 0, bufferIdx < lines.count else { return nil }
                        return String(lines[bufferIdx])
                    }
                ) {
                    oscBlocksUpdated = shiftedOscBlocks(from: nextBlocks)
                }

            case let .windowTitle(title):
                updatedTitle = title
            }
        }

        if storage.length > Self.maxDisplayedUtf16Length {
            let rawCut = storage.length - Self.trimmedDisplayedUtf16Length
            let nsStorage = storage.string as NSString
            let safeRange = nsStorage.rangeOfComposedCharacterSequence(at: rawCut)
            let trimLength = min(storage.length, NSMaxRange(safeRange))
            if trimLength > 0 {
                let removedNewlines = countNewlines(in: nsStorage, prefixLength: trimLength)
                storage.deleteCharacters(in: NSRange(location: 0, length: trimLength))
                if removedNewlines > 0 {
                    trimmedLineOffset += removedNewlines
                    if !osc133Tracker.blocks.isEmpty {
                        oscBlocksUpdated = shiftedOscBlocks(from: osc133Tracker.blocks)
                    }
                }
            }
        }
        storage.endEditing()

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
        if wasNearBottom {
            textView.scrollToEndOfDocument(nil)
        }
    }

    private func countNewlines(in ns: NSString, prefixLength: Int) -> Int {
        guard prefixLength > 0 else { return 0 }
        let safeLen = min(prefixLength, ns.length)
        var count = 0
        for idx in 0..<safeLen where ns.character(at: idx) == 0x000A {
            count += 1
        }
        return count
    }

    private func shiftedOscBlocks(from rawBlocks: [OrbitOsc133CommandBlock]) -> [OrbitOsc133CommandBlock] {
        let offset = trimmedLineOffset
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

        var removedNewlines = 0
        storage.beginEditing()
        if isResync && storage.length > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
            osc133Tracker.reset()
            trimmedLineOffset = 0
            surfaceState.oscBlocks = []
            surfaceState.selectedOscBlockId = nil
        }
        if !cleaned.isEmpty {
            storage.append(NSAttributedString(string: cleaned, attributes: cachedTextAttributes))
        }
        if storage.length > Self.maxDisplayedUtf16Length {
            let rawCut = storage.length - Self.trimmedDisplayedUtf16Length
            let nsStorage = storage.string as NSString
            let safeRange = nsStorage.rangeOfComposedCharacterSequence(at: rawCut)
            let trimLength = min(storage.length, NSMaxRange(safeRange))
            if trimLength > 0 {
                removedNewlines = countNewlines(in: nsStorage, prefixLength: trimLength)
                storage.deleteCharacters(in: NSRange(location: 0, length: trimLength))
            }
        }
        storage.endEditing()

        if removedNewlines > 0 {
            trimmedLineOffset += removedNewlines
            if !osc133Tracker.blocks.isEmpty {
                let shifted = shiftedOscBlocks(from: osc133Tracker.blocks)
                if surfaceState.oscBlocks != shifted {
                    surfaceState.oscBlocks = shifted
                }
                if let selectedId = surfaceState.selectedOscBlockId,
                   !shifted.contains(where: { $0.id == selectedId }) {
                    surfaceState.selectedOscBlockId = nil
                }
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

// MARK: - Interactive PTY NSTextView (Full xterm Keyboard Encoding, Safe Multiline Paste, Context Menu)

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
    var onSendSelectionToComposer: ((String) -> Void)?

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

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "Terminal")
        let hasSelection = selectedRange().length > 0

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
        let range = selectedRange()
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

        // Control key combinations (`Ctrl+A..Z`, `Ctrl+[`, `\`, `]`, `^`, `_`, `Ctrl+Space`)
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

        // Special xterm / VT100 keys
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

        // Option-as-Meta (e.g., Option+B / Option+F / Option+D in readline/zsh)
        if flags.contains(.option), !flags.contains(.control),
           let unmod = event.charactersIgnoringModifiers, !unmod.isEmpty,
           unmod.allSatisfy({ $0.isASCII }) {
            var metaBytes = Data([0x1B])
            metaBytes.append(contentsOf: unmod.utf8)
            onRawInputBytes?(metaBytes)
            return
        }

        if let text = event.characters, !text.isEmpty, let data = text.data(using: .utf8) {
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

        if lines.count >= 4 || hasDangerousControl {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = OrbitL10n.fmt("Paste %d lines into terminal?", lines.count)
            let previewLines = lines.prefix(4).map { String($0.prefix(88)) }.joined(separator: "\n")
            let suffix = lines.count > 4 ? "\n… (+\(lines.count - 4) more lines)" : ""
            let ctrlWarning = hasDangerousControl
                ? "\n\n\(OrbitL10n.tr("Contains control characters that may execute commands immediately."))"
                : ""
            alert.informativeText = "\(previewLines)\(suffix)\(ctrlWarning)"
            alert.addButton(withTitle: OrbitL10n.tr("Paste"))
            alert.addButton(withTitle: OrbitL10n.tr("Cancel"))
            let response = alert.runModal()
            guard response == .alertFirstButtonReturn else { return }
        }

        // Iteratively strip 7-bit & 8-bit C1 bracketed-paste markers to defeat nested reconstruction.
        let sanitized = Self.stripBracketedPasteSequences(normalized)
        // Wrap multiline pastes in xterm bracketed paste markers so shells don't execute line-by-line.
        if lines.count > 1 {
            let payload = "\u{1B}[200~\(sanitized)\u{1B}[201~"
            if let data = payload.data(using: .utf8) {
                onRawInputBytes?(data)
            }
        } else if let data = sanitized.data(using: .utf8) {
            onRawInputBytes?(data)
        }
    }
}

// MARK: - SwiftUI Reparenting Bridge

private struct OrbitTerminalSurfaceContainerBridge: NSViewRepresentable {
    let hostId: String
    let terminalId: String
    let slotFallback: UInt8
    let desktop: OrbitDesktopCore?
    let isDark: Bool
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
            isDark: isDark,
            fontSize: fontSize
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

// MARK: - Split Pane Layout Model (Up to 4 Independent Terminal Panes)

private enum OrbitTerminalSplitOrientation: String, Equatable, Sendable {
    case horizontal // side-by-side (`⌘⇧D`)
    case vertical   // top-bottom (`⌘⌥D`)
}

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
    @State private var detachedRefreshNonce: Int = 0
    @State private var isAttachPopoverOpen: Bool = false
    @State private var pendingCloseTab: OrbitMacTerminalTabItem? = nil
    @State private var isStartingSlot: Bool = false

    // In-terminal search state (`⌘F`)
    @State private var isSearchOpen: Bool = false
    @State private var searchQuery: String = ""
    @State private var searchCaseSensitive: Bool = false
    @State private var searchRegex: Bool = false
    @FocusState private var searchFieldFocused: Bool

    // Per-workbench terminal font zoom delta (`-4...+10`)
    @State private var fontSizeDelta: CGFloat = 0
    @State private var mountedSurfacesByKey: [String: OrbitTerminalHostNSView] = [:]

    private static let maxSlots: Int = 8
    private static let maxSplitPanes: Int = 4

    private var effectiveHostId: String {
        store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
    }

    private var effectiveFontSize: CGFloat {
        min(max(preferences.density.codeFontSize + fontSizeDelta, 9.0), 24.0)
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
            OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: $0.terminalId)
        } ?? false

        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(hostTabs) { tab in
                        let isSelected = tab.id == (focusedTab?.id ?? activeTab?.id)
                        let isPopped = OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId)
                        HStack(spacing: 5) {
                            Button {
                                selectTab(tab)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isPopped ? "macwindow" : "terminal")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(isPopped ? palette.accentSky : (isSelected ? palette.fgPrimary : palette.fgMuted))
                                    Text(tab.title)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
                                        .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                                        .lineLimit(1)
                                }
                            }
                            .buttonStyle(.plain)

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
                                .strokeBorder(isSelected ? palette.borderDefault : Color.clear, lineWidth: 0.5)
                        )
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

                // Font Zoom (`-` / `Reset` / `+`)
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
                    toggleDetachWindow(hostId: hostId, tab: tab, isDark: palette.isDark)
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

    // MARK: - Split Panes Grid (1–4 Panes)

    @ViewBuilder
    private func splitPanesGrid(palette: OrbitPalette, hostId: String) -> some View {
        let validPanes: [OrbitTerminalPaneEntry] = {
            let filtered = splitPanes.filter { entry in
                hostTabs.contains(where: { $0.id == entry.tabId })
            }
            if !filtered.isEmpty { return filtered }
            if let active = activeTab {
                return [OrbitTerminalPaneEntry(id: "pane-\(active.id)", tabId: active.id)]
            }
            return []
        }()

        switch validPanes.count {
        case 0:
            emptyTerminalLauncher(palette: palette, hostId: hostId)
        case 1:
            if let tab = hostTabs.first(where: { $0.id == validPanes[0].tabId }) {
                terminalPaneCard(palette: palette, hostId: hostId, pane: validPanes[0], tab: tab, showSplitChrome: false)
            }
        case 2:
            if splitOrientation == .horizontal {
                HStack(spacing: 0) {
                    paneByEntry(validPanes[0], palette: palette, hostId: hostId, showSplitChrome: true)
                    OrbitMacHairline(axis: .vertical)
                    paneByEntry(validPanes[1], palette: palette, hostId: hostId, showSplitChrome: true)
                }
            } else {
                VStack(spacing: 0) {
                    paneByEntry(validPanes[0], palette: palette, hostId: hostId, showSplitChrome: true)
                    OrbitMacHairline()
                    paneByEntry(validPanes[1], palette: palette, hostId: hostId, showSplitChrome: true)
                }
            }
        case 3:
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    paneByEntry(validPanes[0], palette: palette, hostId: hostId, showSplitChrome: true)
                    OrbitMacHairline(axis: .vertical)
                    paneByEntry(validPanes[1], palette: palette, hostId: hostId, showSplitChrome: true)
                }
                OrbitMacHairline()
                paneByEntry(validPanes[2], palette: palette, hostId: hostId, showSplitChrome: true)
            }
        default:
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    paneByEntry(validPanes[0], palette: palette, hostId: hostId, showSplitChrome: true)
                    OrbitMacHairline(axis: .vertical)
                    paneByEntry(validPanes[1], palette: palette, hostId: hostId, showSplitChrome: true)
                }
                OrbitMacHairline()
                HStack(spacing: 0) {
                    paneByEntry(validPanes[2], palette: palette, hostId: hostId, showSplitChrome: true)
                    OrbitMacHairline(axis: .vertical)
                    paneByEntry(validPanes[3], palette: palette, hostId: hostId, showSplitChrome: true)
                }
            }
        }
    }

    @ViewBuilder
    private func paneByEntry(
        _ entry: OrbitTerminalPaneEntry,
        palette: OrbitPalette,
        hostId: String,
        showSplitChrome: Bool
    ) -> some View {
        if let tab = hostTabs.first(where: { $0.id == entry.tabId }) {
            terminalPaneCard(palette: palette, hostId: hostId, pane: entry, tab: tab, showSplitChrome: showSplitChrome)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func terminalPaneCard(
        palette: OrbitPalette,
        hostId: String,
        pane: OrbitTerminalPaneEntry,
        tab: OrbitMacTerminalTabItem,
        showSplitChrome: Bool
    ) -> some View {
        let isFocused = (focusedPaneId == pane.id) || (focusedPaneId == nil && activeTabId == tab.id)
        let isDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId)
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
                .background(palette.drawer)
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
                        OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(
                            hostId: hostId,
                            terminalId: tab.terminalId
                        )
                        detachedRefreshNonce &+= 1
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
                    isDark: palette.isDark,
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
                    focusedPaneId = pane.id
                    activeTabId = tab.id
                })
            }
        }
        .overlay {
            if showSplitChrome && isFocused {
                Rectangle()
                    .strokeBorder(palette.accentSky.opacity(0.45), lineWidth: 1)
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

    // MARK: - Slot & Split Lifecycle Actions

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
                cwd: store.activeCwd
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
            cwd: cwd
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
            cwd: summary.cwd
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

    private func toggleDetachWindow(hostId: String, tab: OrbitMacTerminalTabItem, isDark: Bool) {
        let isDetached = OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: tab.terminalId)
        if isDetached {
            OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(hostId: hostId, terminalId: tab.terminalId)
            detachedRefreshNonce &+= 1
        } else {
            OrbitTerminalSurfaceRegistry.shared.detachToFloatingWindow(
                hostId: hostId,
                terminalId: tab.terminalId,
                title: "Orbit Terminal — \(tab.title)",
                slotFallback: tab.slot,
                desktop: store.desktopBridge,
                isDark: isDark,
                fontSize: effectiveFontSize,
                preferredSize: preferences.detachedTerminalSize,
                onSizeChanged: { nextSize in
                    preferences.detachedTerminalSize = nextSize
                },
                onReattachRequested: {
                    detachedRefreshNonce &+= 1
                }
            )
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
