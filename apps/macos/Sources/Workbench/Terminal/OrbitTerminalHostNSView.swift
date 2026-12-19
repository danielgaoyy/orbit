import AppKit
import Foundation
import OrbitAppleLogic

#if canImport(GhosttyKit)
import GhosttyKit
#endif

// MARK: - Persistent Terminal Surface Registry (Zero-Duplicate-Replay Reparenting & Placeholder Upgrade)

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

    /// Seamlessly upgrades a cached `"slot-N"` placeholder surface to its reconciled daemon `"term_..."` ID
    /// without tearing down the live byte stream or creating duplicate terminal surfaces.
    @discardableResult
    public func migrateSurface(
        hostId: String,
        from oldTerminalId: String,
        to newTerminalId: String
    ) -> OrbitTerminalHostNSView? {
        guard !hostId.isEmpty,
              !oldTerminalId.isEmpty,
              !newTerminalId.isEmpty,
              oldTerminalId != newTerminalId,
              !newTerminalId.hasPrefix("slot-") else {
            return existingSurface(hostId: hostId, terminalId: newTerminalId)
        }
        let oldKey = surfaceKey(hostId: hostId, terminalId: oldTerminalId)
        let newKey = surfaceKey(hostId: hostId, terminalId: newTerminalId)

        guard let liveSurface = surfaces.removeValue(forKey: oldKey) else {
            return surfaces[newKey]
        }
        let oldSeq = lastAccessSeqByKey.removeValue(forKey: oldKey) ?? accessSequence
        if let staleTarget = surfaces.removeValue(forKey: newKey), staleTarget !== liveSurface {
            staleTarget.teardown()
        }

        liveSurface.upgradeTerminalIdentifier(newTerminalId)
        surfaces[newKey] = liveSurface
        accessSequence &+= 1
        lastAccessSeqByKey[newKey] = max(oldSeq, accessSequence)

        if let detached = detachedWindows.removeValue(forKey: oldKey) {
            detachedWindows[newKey] = detached
        }
        return liveSurface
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
            onWillClose: { [weak self, weak hostView] in
                let liveKey = hostView.map { self?.surfaceKey(hostId: $0.hostId, terminalId: $0.terminalId) ?? key } ?? key
                self?.detachedWindows.removeValue(forKey: liveKey)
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

// MARK: - Theme Context & NSTextStorage VT100 Backing

private struct OrbitTerminalThemeStyleContext {
    let isDark: Bool
    let themeBgColor: NSColor
    let themeFgColor: NSColor
    let monoRegular: NSFont
    let monoBold: NSFont
    let monoItalic: NSFont
    let monoBoldItalic: NSFont
    let paragraphStyle: NSParagraphStyle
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
            .paragraphStyle: paragraphStyle,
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

// MARK: - Cursor Overlay Snapshot

struct OrbitTerminalCursorOverlaySnapshot {
    let row: Int
    let col: Int
    let isVisible: Bool
    let lineRange: NSRange?
    let charAdvance: CGFloat
    let lineHeight: CGFloat
    let cursorColor: NSColor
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
    public private(set) var terminalId: String
    public let slotFallback: UInt8?
    public private(set) var engineKind: EngineKind
    public let surfaceState = OrbitTerminalSurfaceState()
    public var autoFocusWhenMounted: Bool = false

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
    private var cachedCharAdvance: CGFloat = 7.75
    private var cachedLineHeight: CGFloat = 17.0
    private var cachedParagraphStyle: NSParagraphStyle = .default
    private var cachedTextAttributes: [NSAttributedString.Key: Any] = [:]

    // Debounced off-main-thread link scanning state
    private var linkScanGeneration: UInt64 = 0
    private var pendingLinkScanVirtualRange: Range<Int>? = nil
    private var linkScanPendingSinceNs: UInt64? = nil
    private var linkScanDebounceTask: Task<Void, Never>? = nil
    private var windowVisibilityObservers: [NSObjectProtocol] = []

    // In-terminal search state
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

    public var trackedLineCount: Int {
        vt100.trackedLineCount
    }

    public var isAlternateScreenActive: Bool {
        vt100.isAlternateScreen
    }

    public var isBracketedPasteEnabled: Bool {
        vt100.isBracketedPasteEnabled
    }

    public var isApplicationCursorKeysEnabled: Bool {
        vt100.isApplicationCursorKeys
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

    /// Upgrades a placeholder `"slot-N"` identifier to its real daemon `"term_..."` ID in-place,
    /// switching input writes to the real ID while preserving the live byte stream & scrollback.
    public func upgradeTerminalIdentifier(_ nextTerminalId: String) {
        let trimmed = nextTerminalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != terminalId, !trimmed.hasPrefix("slot-") else { return }
        terminalId = trimmed
        if hasStartedBridge, !isTornDown {
            startInputPipeline()
        }
    }

    public func focusTerminal() {
        if let win = window {
            if win.firstResponder !== textView {
                win.makeFirstResponder(textView)
            }
            textView.needsDisplay = true
        } else {
            autoFocusWhenMounted = true
        }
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

    private static func buildEightColumnParagraphStyle(charAdvance: CGFloat) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        let tabSpan = max(24.0, charAdvance * 8.0)
        paragraph.defaultTabInterval = tabSpan
        paragraph.tabStops = (1...64).map { idx in
            NSTextTab(textAlignment: .left, location: CGFloat(idx) * tabSpan)
        }
        return paragraph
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
        textView.onQueryBracketedPasteMode = { [weak self] in
            self?.vt100.isBracketedPasteEnabled ?? false
        }
        textView.onQueryApplicationCursorKeys = { [weak self] in
            self?.vt100.isApplicationCursorKeys ?? false
        }
        textView.onQueryCursorOverlay = { [weak self] in
            self?.currentCursorOverlaySnapshot()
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

    private func currentCursorOverlaySnapshot() -> OrbitTerminalCursorOverlaySnapshot {
        OrbitTerminalCursorOverlaySnapshot(
            row: vt100.cursorRow,
            col: vt100.cursorCol,
            isVisible: vt100.isCursorVisible,
            lineRange: vt100.lineIndex.lineRange(at: vt100.cursorRow),
            charAdvance: cachedCharAdvance,
            lineHeight: cachedLineHeight,
            cursorColor: themeFgColor
        )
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

        let measuredW = ("M" as NSString).size(withAttributes: [.font: monoFont]).width
        cachedCharAdvance = max(6.0, measuredW > 0 ? measuredW : fontSize * 0.62)
        let measuredH = textView.layoutManager?.defaultLineHeight(for: monoFont) ?? 0
        cachedLineHeight = max(12.0, measuredH > 0 ? measuredH : fontSize * 1.35)
        cachedParagraphStyle = Self.buildEightColumnParagraphStyle(charAdvance: cachedCharAdvance)

        cachedTextAttributes = [
            .font: monoFont,
            .foregroundColor: fg,
            .paragraphStyle: cachedParagraphStyle,
            Self.defaultFgAttrKey: true,
        ]
        scrollView.backgroundColor = bg
        textView.backgroundColor = bg
        textView.textColor = fg
        textView.font = monoFont
        textView.defaultParagraphStyle = cachedParagraphStyle
        textView.insertionPointColor = fg
        textView.linkTextAttributes = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]

        if let storage = textView.textStorage, storage.length > 0 {
            let hadMarked = textView.hasMarkedText()
            if hadMarked {
                textView.detachMarkedTextOverlayFromStorage()
            }
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            if fontChanged {
                storage.addAttribute(.paragraphStyle, value: cachedParagraphStyle, range: fullRange)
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

        textView.needsDisplay = true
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
            paragraphStyle: cachedParagraphStyle,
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
        if window != nil && autoFocusWhenMounted {
            autoFocusWhenMounted = false
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isTornDown, let win = self.window else { return }
                win.makeFirstResponder(self.textView)
                self.textView.needsDisplay = true
            }
        }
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
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
        ]
        for name in names {
            let token = center.addObserver(forName: name, object: win, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncVisibilityState(appVisible: OrbitMacAppVisibilityState.shared.isVisible)
                    self?.textView.needsDisplay = true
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
        textView.needsDisplay = true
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

    // MARK: - NSTextViewDelegate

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
            let visibleFlushIntervalNs: UInt64 = 16_000_000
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

    // MARK: - Debounced Background Link Scanning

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
        textView.needsDisplay = true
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
        textView.needsDisplay = true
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

        let charWidth = cachedCharAdvance
        let lineHeight = cachedLineHeight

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
            let remoteTerminalId = Self.effectiveRemoteTerminalId(self.terminalId)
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

    public nonisolated static func stripAnsiControlSequences(_ raw: String) -> String {
        var decoder = OrbitTerminalStreamDecoder()
        return decoder.stripAnsiStateful(raw)
    }
}

// MARK: - Interactive PTY NSTextView (Visible Cursor `P1-INSP-07`, DECCKM `?1h`, Bracketed Paste `?2004h`, CJK IME)

@MainActor
final class OrbitPtyFallbackTextView: NSTextView {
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
    var onQueryBracketedPasteMode: (() -> Bool)?
    var onQueryApplicationCursorKeys: (() -> Bool)?
    var onQueryCursorOverlay: (() -> OrbitTerminalCursorOverlaySnapshot?)?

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
            needsDisplay = true
            onDidFocus?()
        }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok {
            needsDisplay = true
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        onDidFocus?()
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        needsDisplay = true
        super.mouseDown(with: event)
    }

    // MARK: - Crisp Visible Block / Hollow Terminal Cursor (`P1-INSP-07`)

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !hasMarkedText(),
              let cursor = onQueryCursorOverlay?(),
              cursor.isVisible,
              let cellRect = computeCursorCellRect(for: cursor) else {
            return
        }
        guard cellRect.intersects(dirtyRect) else { return }

        let isFocused = (window?.firstResponder === self) && (window?.isKeyWindow == true)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }

        if isFocused {
            let blockPath = NSBezierPath(roundedRect: cellRect, xRadius: 1.5, yRadius: 1.5)
            cursor.cursorColor.withAlphaComponent(0.28).setFill()
            blockPath.fill()

            let beamRect = NSRect(
                x: cellRect.minX,
                y: cellRect.minY,
                width: min(2.0, cellRect.width),
                height: cellRect.height
            )
            cursor.cursorColor.withAlphaComponent(0.92).setFill()
            NSBezierPath(roundedRect: beamRect, xRadius: 1.0, yRadius: 1.0).fill()
        } else {
            let insetRect = cellRect.insetBy(dx: 0.5, dy: 0.5)
            let outlinePath = NSBezierPath(roundedRect: insetRect, xRadius: 1.5, yRadius: 1.5)
            outlinePath.lineWidth = 1.0
            cursor.cursorColor.withAlphaComponent(0.55).setStroke()
            outlinePath.stroke()
        }
    }

    private func computeCursorCellRect(for cursor: OrbitTerminalCursorOverlaySnapshot) -> NSRect? {
        guard let lm = layoutManager, let tc = textContainer else { return nil }
        let origin = textContainerOrigin
        let pad = tc.lineFragmentPadding
        let cellW = max(6.0, cursor.charAdvance)
        let cellH = max(12.0, cursor.lineHeight)
        let storageLen = textStorage?.length ?? 0

        if storageLen == 0 {
            return NSRect(
                x: origin.x + pad + CGFloat(max(0, cursor.col)) * cellW,
                y: origin.y,
                width: cellW,
                height: cellH
            )
        }

        guard let lineRange = cursor.lineRange, lineRange.location <= storageLen else {
            return NSRect(
                x: origin.x + pad + CGFloat(max(0, cursor.col)) * cellW,
                y: origin.y + CGFloat(max(0, cursor.row)) * cellH,
                width: cellW,
                height: cellH
            )
        }

        let nsStr = (textStorage?.string ?? "") as NSString
        let safeLen = min(lineRange.length, max(0, nsStr.length - lineRange.location))
        let lineStr = safeLen > 0 ? nsStr.substring(with: NSRange(location: lineRange.location, length: safeLen)) : ""
        let lineCharCount = lineStr.count

        if cursor.col < lineCharCount && safeLen > 0 {
            let localUtf16 = OrbitTerminalVt100Core<NSAttributedString>.utf16Offset(
                ofCharColumn: max(0, cursor.col),
                in: lineStr
            )
            let charIdx = min(storageLen - 1, lineRange.location + localUtf16)
            let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: charIdx, length: 1), actualCharacterRange: nil)
            let glyphRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            return NSRect(
                x: origin.x + glyphRect.minX,
                y: origin.y + glyphRect.minY,
                width: max(cellW, glyphRect.width),
                height: max(cellH, glyphRect.height)
            )
        }

        let extraCols = CGFloat(max(0, cursor.col - lineCharCount))
        if safeLen > 0 {
            let lastCharIdx = min(storageLen - 1, lineRange.location + safeLen - 1)
            let glyphRange = lm.glyphRange(forCharacterRange: NSRange(location: lastCharIdx, length: 1), actualCharacterRange: nil)
            let lastRect = lm.boundingRect(forGlyphRange: glyphRange, in: tc)
            return NSRect(
                x: origin.x + lastRect.maxX + extraCols * cellW,
                y: origin.y + lastRect.minY,
                width: cellW,
                height: max(cellH, lastRect.height)
            )
        }

        // Empty line (`safeLen == 0`)
        if lineRange.location < storageLen {
            let nlGlyphIdx = lm.glyphIndexForCharacter(at: lineRange.location)
            let frag = lm.lineFragmentRect(forGlyphAt: nlGlyphIdx, effectiveRange: nil)
            return NSRect(
                x: origin.x + frag.minX + pad + CGFloat(max(0, cursor.col)) * cellW,
                y: origin.y + frag.minY,
                width: cellW,
                height: max(cellH, frag.height)
            )
        }

        let extraFrag = lm.extraLineFragmentRect
        if extraFrag.height > 0 {
            return NSRect(
                x: origin.x + extraFrag.minX + pad + CGFloat(max(0, cursor.col)) * cellW,
                y: origin.y + extraFrag.minY,
                width: cellW,
                height: max(cellH, extraFrag.height)
            )
        }

        let fallbackGlyphIdx = lm.glyphIndexForCharacter(at: storageLen - 1)
        let lastFrag = lm.lineFragmentRect(forGlyphAt: fallbackGlyphIdx, effectiveRange: nil)
        return NSRect(
            x: origin.x + lastFrag.minX + pad + CGFloat(max(0, cursor.col)) * cellW,
            y: origin.y + lastFrag.maxY,
            width: cellW,
            height: cellH
        )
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
            needsDisplay = true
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
        needsDisplay = true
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
            onRawInputBytes?(Data(repeating: 0x7F, count: replacementRange.length))
        }

        if !committed.isEmpty, let data = committed.data(using: .utf8) {
            onRawInputBytes?(data)
        }
        needsDisplay = true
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
        guard let win = window else {
            return super.firstRect(forCharacterRange: aRange, actualRange: actualRange)
        }
        if let cursor = onQueryCursorOverlay?(),
           let cellRect = computeCursorCellRect(for: cursor) {
            let rectInWindow = convert(cellRect, to: nil)
            if let actualRange {
                let cursorLoc = onRequestCursorUtf16Offset?() ?? 0
                actualRange.pointee = NSRange(location: cursorLoc, length: 0)
            }
            return win.convertToScreen(rectInWindow)
        }
        return super.firstRect(forCharacterRange: aRange, actualRange: actualRange)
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

        if hasMarkedText() {
            handledInputClientEvent = false
            interpretKeyEvents([event])
            return
        }

        if flags.contains(.control), let raw = event.charactersIgnoringModifiers?.lowercased(), let scalar = raw.unicodeScalars.first {
            let val = scalar.value
            if val >= 97 && val <= 122 {
                onRawInputBytes?(Data([UInt8(val - 96)]))
                return
            }
            switch val {
            case 0x20: onRawInputBytes?(Data([0x00])); return
            case 0x5B: onRawInputBytes?(Data([0x1B])); return
            case 0x5C: onRawInputBytes?(Data([0x1C])); return
            case 0x5D: onRawInputBytes?(Data([0x1D])); return
            case 0x5E, 0x36: onRawInputBytes?(Data([0x1E])); return
            case 0x5F, 0x2D: onRawInputBytes?(Data([0x1F])); return
            default: break
            }
        }

        let appCursor = onQueryApplicationCursorKeys?() ?? false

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
        case 126: // Up (`DECCKM` `?1h`: `\x1bOA` vs `\x1b[A`)
            onRawInputBytes?(Data((appCursor ? "\u{1B}OA" : "\u{1B}[A").utf8))
            return
        case 125: // Down (`DECCKM` `?1h`: `\x1bOB` vs `\x1b[B`)
            onRawInputBytes?(Data((appCursor ? "\u{1B}OB" : "\u{1B}[B").utf8))
            return
        case 124: // Right (`DECCKM` `?1h`: `\x1bOC` vs `\x1b[C`)
            if flags.contains(.option) {
                onRawInputBytes?(Data("\u{1B}f".utf8))
            } else {
                onRawInputBytes?(Data((appCursor ? "\u{1B}OC" : "\u{1B}[C").utf8))
            }
            return
        case 123: // Left (`DECCKM` `?1h`: `\x1bOD` vs `\x1b[D`)
            if flags.contains(.option) {
                onRawInputBytes?(Data("\u{1B}b".utf8))
            } else {
                onRawInputBytes?(Data((appCursor ? "\u{1B}OD" : "\u{1B}[D").utf8))
            }
            return
        case 115: // Home (`DECCKM` `?1h`: `\x1bOH` vs `\x1b[H`)
            onRawInputBytes?(Data((appCursor ? "\u{1B}OH" : "\u{1B}[H").utf8))
            return
        case 119: // End (`DECCKM` `?1h`: `\x1bOF` vs `\x1b[F`)
            onRawInputBytes?(Data((appCursor ? "\u{1B}OF" : "\u{1B}[F").utf8))
            return
        case 116: // Page Up
            onRawInputBytes?(Data("\u{1B}[5~".utf8))
            return
        case 121: // Page Down
            onRawInputBytes?(Data("\u{1B}[6~".utf8))
            return
        case 122: onRawInputBytes?(Data("\u{1B}OP".utf8)); return
        case 120: onRawInputBytes?(Data("\u{1B}OQ".utf8)); return
        case 99: onRawInputBytes?(Data("\u{1B}OR".utf8)); return
        case 118: onRawInputBytes?(Data("\u{1B}OS".utf8)); return
        case 96: onRawInputBytes?(Data("\u{1B}[15~".utf8)); return
        case 97: onRawInputBytes?(Data("\u{1B}[17~".utf8)); return
        case 98: onRawInputBytes?(Data("\u{1B}[18~".utf8)); return
        case 100: onRawInputBytes?(Data("\u{1B}[19~".utf8)); return
        case 101: onRawInputBytes?(Data("\u{1B}[20~".utf8)); return
        case 109: onRawInputBytes?(Data("\u{1B}[21~".utf8)); return
        case 103: onRawInputBytes?(Data("\u{1B}[23~".utf8)); return
        case 111: onRawInputBytes?(Data("\u{1B}[24~".utf8)); return
        default:
            break
        }

        if flags.contains(.option), !flags.contains(.control),
           let chars = event.characters, !chars.isEmpty,
           let unmod = event.charactersIgnoringModifiers, !unmod.isEmpty,
           unmod.allSatisfy({ $0.isASCII }) {
            var metaBytes = Data([0x1B])
            metaBytes.append(contentsOf: unmod.utf8)
            onRawInputBytes?(metaBytes)
            return
        }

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

    private func deliverNormalizedPaste(_ normalized: String) {
        let sanitized = Self.stripBracketedPasteSequences(normalized)
        let bracketedEnabled = onQueryBracketedPasteMode?() ?? false
        if bracketedEnabled {
            let payload = "\u{1B}[200~\(sanitized)\u{1B}[201~"
            if let data = payload.data(using: .utf8) {
                onRawInputBytes?(data)
            }
        } else {
            // Standard non-bracketed PTY paste: translate LF -> CR and NEVER emit `\x1b[200~` garbage!
            let ptyReady = sanitized.replacingOccurrences(of: "\n", with: "\r")
            if let data = ptyReady.data(using: .utf8) {
                onRawInputBytes?(data)
            }
        }
    }

    override func paste(_ sender: Any?) {
        guard let str = NSPasteboard.general.string(forType: .string), !str.isEmpty else { return }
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
                        self?.deliverNormalizedPaste(normalized)
                    }
                }
            }
            return
        }

        deliverNormalizedPaste(normalized)
    }
}
