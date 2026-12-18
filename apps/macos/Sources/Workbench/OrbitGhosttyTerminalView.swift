import AppKit
import Foundation
import SwiftUI

#if canImport(GhosttyKit)
import GhosttyKit
#endif

// MARK: - Persistent Terminal Surface Registry (Zero-Duplicate-Replay Reparenting, RFC §5.3)

/// Owns live terminal `NSView` surfaces keyed by `(hostId, terminalId)` so moving a terminal
/// between the Right Side Panel and a detached floating `NSWindow` reparents the **exact same
/// view and underlying `FfiTermRelaySession` / `FfiTerminalByteStream`** with zero history replay!
@MainActor
public final class OrbitTerminalSurfaceRegistry {
    public static let shared = OrbitTerminalSurfaceRegistry()

    private var surfaces: [String: OrbitTerminalHostNSView] = [:]
    private var detachedWindows: [String: OrbitDetachedTerminalWindowController] = [:]

    private init() {}

    public func surfaceKey(hostId: String, terminalId: String) -> String {
        "\(hostId)::\(terminalId)"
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
        if let existing = surfaces[key] {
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

        let controller = OrbitDetachedTerminalWindowController(
            title: title,
            surfaceView: hostView,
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

    /// Permanently tears down the local surface & `orbit term-relay` socket (NEVER kills `orbit shim`!).
    public func closeSurface(hostId: String, terminalId: String) {
        let key = surfaceKey(hostId: hostId, terminalId: terminalId)
        detachedWindows.removeValue(forKey: key)?.closeWithoutCallback()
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
    }
}

// MARK: - Detached Floating Terminal Window Controller

@MainActor
final class OrbitDetachedTerminalWindowController: NSWindowController, NSWindowDelegate {
    private var onWillClose: (() -> Void)?
    private var suppressCloseCallback = false

    init(
        title: String,
        surfaceView: OrbitTerminalHostNSView,
        onWillClose: @escaping () -> Void
    ) {
        self.onWillClose = onWillClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.minSize = NSSize(width: 420, height: 280)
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
        suppressCloseCallback = true
        close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !suppressCloseCallback else { return }
        onWillClose?()
    }
}

// MARK: - Native Terminal Host NSView (`GhosttyKit` Metal Surface + Pull-Stream PTY Fallback)

@MainActor
public final class OrbitTerminalHostNSView: NSView {
    public enum EngineKind: String, Sendable {
        case ghosttyMetal = "libghostty"
        case nativePtyFallback = "Orbit PTY"
    }

    public let hostId: String
    public let terminalId: String
    public let slotFallback: UInt8?
    public private(set) var engineKind: EngineKind

    private weak var desktop: OrbitDesktopCore?
    private var relaySession: FfiTermRelaySession?
    private var byteStream: FfiTerminalByteStream?
    private var streamReaderTask: Task<Void, Never>?
    private var isTornDown = false

    private let scrollView = NSScrollView()
    private let textView = OrbitPtyFallbackTextView()
    private var outputBuffer = ""
    private var lastCols: UInt16 = 100
    private var lastRows: UInt16 = 30
    private var fontSize: CGFloat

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
        #if canImport(GhosttyKit)
        self.engineKind = .ghosttyMetal
        #else
        self.engineKind = .nativePtyFallback
        #endif
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 380))
        wantsLayer = true
        setupSurface(isDark: isDark)
        startBridge()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupSurface(isDark: Bool) {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.onRawInputBytes = { [weak self] data in
            self?.sendInputBytes(data)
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
        self.fontSize = fontSize
        let bg = isDark ? NSColor.orbitHex("#0B0C10") : NSColor.orbitHex("#F5F6F8")
        let fg = isDark ? NSColor.orbitHex("#E6E8F0") : NSColor.orbitHex("#14161D")
        scrollView.backgroundColor = bg
        textView.backgroundColor = bg
        textView.textColor = fg
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    public override func layout() {
        super.layout()
        propagateResizeIfNeeded()
    }

    public func clearDisplay() {
        outputBuffer = ""
        textView.string = ""
    }

    /// Starts either the `GhosttyKit` Option A (`orbit term-relay`) Metal surface or the direct
    /// pull-based `FfiTerminalByteStream` reader when `GhosttyKit.xcframework` is not linked yet.
    private func startBridge() {
        guard let desktop else { return }

        #if canImport(GhosttyKit)
        if startGhosttyMetalSurface(desktop: desktop) {
            return
        }
        #endif

        // Pull-based binary PTY stream drained off the main thread (`FfiTerminalByteStream`).
        engineKind = .nativePtyFallback
        let hostId = self.hostId
        let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
        let slotFallback = self.slotFallback
        streamReaderTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let stream = try? desktop.openTerminalByteStream(
                hostId: hostId,
                terminalId: remoteTerminalId,
                slotFallback: slotFallback
            ) else {
                return
            }
            await MainActor.run { [weak self] in
                guard let self, !self.isTornDown else {
                    stream.close()
                    return
                }
                self.byteStream = stream
            }

            while !Task.isCancelled {
                let maybeChunk: FfiTerminalByteChunk?
                do {
                    maybeChunk = try stream.nextChunk(timeoutMs: 250)
                } catch {
                    break
                }
                guard let chunk = maybeChunk else { continue }
                if chunk.closed { break }
                let bytes = chunk.bytes
                let isResync = chunk.isResync
                await MainActor.run { [weak self] in
                    self?.appendIncomingBytes(bytes, isResync: isResync)
                }
            }
            stream.close()
        }
    }

    #if canImport(GhosttyKit)
    private func startGhosttyMetalSurface(desktop: OrbitDesktopCore) -> Bool {
        // Option A (`apple-native-client-rfc.md` §5.3): `orbit term-relay` bridge is wired via
        // `desktop.openTermRelay`; return `false` to keep the live PTY fallback active until
        // `ghostty_app_new` / `ghostty_surface_new` is linked against a built `GhosttyKit.xcframework`.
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

    private func appendIncomingBytes(_ data: Data, isResync: Bool) {
        guard !isTornDown else { return }
        if isResync {
            outputBuffer = ""
        }
        let decoded = Self.stripAnsiControlSequences(String(decoding: data, as: UTF8.self))
        guard !decoded.isEmpty else { return }
        outputBuffer.append(decoded)
        // Cap displayed scrollback buffer cleanly to keep AppKit text storage ultra-fast.
        if outputBuffer.count > 200_000 {
            outputBuffer = String(outputBuffer.suffix(160_000))
        }
        textView.string = outputBuffer
        textView.scrollToEndOfDocument(nil)
    }

    private func sendInputBytes(_ data: Data) {
        guard !data.isEmpty, let desktop else { return }
        let hostId = self.hostId
        let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
        let slotFallback = self.slotFallback
        Task.detached(priority: .userInitiated) {
            var delivered = false
            if !remoteTerminalId.isEmpty {
                delivered = (try? desktop.writeTerminalInputByIdBytes(hostId: hostId, terminalId: remoteTerminalId, bytes: data)) != nil
            }
            if !delivered, let slot = slotFallback {
                try? desktop.writeTerminalInputBytes(hostId: hostId, slot: slot, bytes: data)
            }
        }
    }

    private func propagateResizeIfNeeded() {
        let charWidth = max(6.0, fontSize * 0.62)
        let lineHeight = max(12.0, fontSize * 1.35)
        let nextCols = UInt16(max(20, min(500, Int((bounds.width - 20) / charWidth))))
        let nextRows = UInt16(max(4, min(200, Int((bounds.height - 20) / lineHeight))))
        guard nextCols != lastCols || nextRows != lastRows else { return }
        lastCols = nextCols
        lastRows = nextRows
        guard let desktop, let slot = slotFallback else { return }
        let hostId = self.hostId
        Task.detached(priority: .utility) {
            try? desktop.resizeTerminalSlotChecked(hostId: hostId, slot: slot, cols: nextCols, rows: nextRows)
        }
    }

    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        streamReaderTask?.cancel()
        streamReaderTask = nil
        byteStream?.close()
        byteStream = nil
        if let relay = relaySession, let desktop {
            desktop.closeTermRelay(relayId: relay.relayId)
        }
        relaySession = nil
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

    /// Lightweight CSI/OSC ANSI escape stripper for the non-Ghostty fallback PTY view.
    public static func stripAnsiControlSequences(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        let scalars = Array(raw.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s.value == 0x1B { // ESC
                i += 1
                if i < scalars.count {
                    let next = scalars[i].value
                    if next == 0x5B { // CSI '['
                        i += 1
                        while i < scalars.count {
                            let c = scalars[i].value
                            i += 1
                            if c >= 0x40 && c <= 0x7E { break }
                        }
                        continue
                    } else if next == 0x5D { // OSC ']'
                        i += 1
                        while i < scalars.count {
                            let c = scalars[i].value
                            i += 1
                            if c == 0x07 { break }
                            if c == 0x1B && i < scalars.count && scalars[i].value == 0x5C {
                                i += 1
                                break
                            }
                        }
                        continue
                    } else {
                        i += 1
                        continue
                    }
                }
                continue
            }
            if s.value == 0x0D { // Normalize CRLF -> LF
                i += 1
                continue
            }
            out.unicodeScalars.append(s)
            i += 1
        }
        return out
    }
}

@MainActor
private final class OrbitPtyFallbackTextView: NSTextView {
    var onRawInputBytes: ((Data) -> Void)?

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

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            super.keyDown(with: event)
            return
        }
        if flags.contains(.control), let chars = event.charactersIgnoringModifiers?.lowercased(), let scalar = chars.unicodeScalars.first {
            let val = scalar.value
            if val >= 97 && val <= 122 { // Ctrl+A..Z
                onRawInputBytes?(Data([UInt8(val - 96)]))
                return
            }
        }
        switch event.keyCode {
        case 36, 76: onRawInputBytes?(Data([0x0D]))
        case 51: onRawInputBytes?(Data([0x7F]))
        case 48: onRawInputBytes?(Data([0x09]))
        case 53: onRawInputBytes?(Data([0x1B]))
        case 126: onRawInputBytes?(Data([0x1B, 0x5B, 0x41])) // Up
        case 125: onRawInputBytes?(Data([0x1B, 0x5B, 0x42])) // Down
        case 124: onRawInputBytes?(Data([0x1B, 0x5B, 0x43])) // Right
        case 123: onRawInputBytes?(Data([0x1B, 0x5B, 0x44])) // Left
        default:
            if let text = event.characters, !text.isEmpty, let data = text.data(using: .utf8) {
                onRawInputBytes?(data)
            }
        }
    }

    override func paste(_ sender: Any?) {
        if let str = NSPasteboard.general.string(forType: .string), let data = str.data(using: .utf8) {
            onRawInputBytes?(data)
        }
    }
}

// MARK: - SwiftUI Reparenting Bridge & Terminal Workbench Pane

private struct OrbitTerminalSurfaceContainerBridge: NSViewRepresentable {
    let surfaceView: OrbitTerminalHostNSView

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        mountSurface(in: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if surfaceView.superview !== container {
            mountSurface(in: container)
        }
    }

    private func mountSurface(in container: NSView) {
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
}

struct OrbitMacTerminalWorkbenchView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let terminalId: String?

    @Environment(\.colorScheme) private var colorScheme
    @State private var detachedRefreshNonce: Int = 0

    private static var compiledEngineLabel: String {
        #if canImport(GhosttyKit)
        return OrbitTerminalHostNSView.EngineKind.ghosttyMetal.rawValue
        #else
        return OrbitTerminalHostNSView.EngineKind.nativePtyFallback.rawValue
        #endif
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let hostId = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
        let resolvedTermId = (terminalId?.isEmpty == false ? terminalId : nil) ?? store.activeTerminalId ?? "slot-1"
        let slotFallback: UInt8 = 1
        let isDetached = !hostId.isEmpty && OrbitTerminalSurfaceRegistry.shared.isDetached(hostId: hostId, terminalId: resolvedTermId)

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(resolvedTermId)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(Self.compiledEngineLabel)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())

                Spacer(minLength: 4)

                OrbitMacPillButton(title: OrbitL10n.tr("Start Shell"), systemImage: "play.fill") {
                    store.startTerminalInActiveWorkspace(slot: slotFallback)
                }

                if !hostId.isEmpty {
                    OrbitMacPillButton(
                        title: isDetached ? OrbitL10n.tr("Dock Back") : OrbitL10n.tr("Pop Out"),
                        systemImage: isDetached ? "rectangle.inset.bottomright.filled" : "macwindow.badge.plus"
                    ) {
                        if isDetached {
                            OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(hostId: hostId, terminalId: resolvedTermId)
                            detachedRefreshNonce &+= 1
                        } else {
                            OrbitTerminalSurfaceRegistry.shared.detachToFloatingWindow(
                                hostId: hostId,
                                terminalId: resolvedTermId,
                                title: "Orbit Terminal — \(resolvedTermId)",
                                slotFallback: slotFallback,
                                desktop: store.desktopBridge,
                                isDark: palette.isDark,
                                fontSize: preferences.density.codeFontSize,
                                onReattachRequested: {
                                    detachedRefreshNonce &+= 1
                                }
                            )
                            detachedRefreshNonce &+= 1
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.drawer)

            OrbitMacHairline()

            if hostId.isEmpty {
                VStack(spacing: 8) {
                    Text(OrbitL10n.tr("Connect a host to open a detached terminal"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isDetached {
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
                        OrbitTerminalSurfaceRegistry.shared.dockBackFromFloatingWindow(hostId: hostId, terminalId: resolvedTermId)
                        detachedRefreshNonce &+= 1
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let liveSurface = OrbitTerminalSurfaceRegistry.shared.surface(
                    hostId: hostId,
                    terminalId: resolvedTermId,
                    slotFallback: slotFallback,
                    desktop: store.desktopBridge,
                    isDark: palette.isDark,
                    fontSize: preferences.density.codeFontSize
                )
                OrbitTerminalSurfaceContainerBridge(surfaceView: liveSurface)
                    .id("\(hostId)::\(resolvedTermId)::\(detachedRefreshNonce)")
            }
        }
    }
}
