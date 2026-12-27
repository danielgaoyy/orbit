import AppKit
import Foundation
import OrbitAppleDesign
import OrbitAppleLogic

// MARK: - Sendable Async Close Box (Swift 6 `deinit` & Background Close Safety)

struct OrbitTerminalAsyncCloseBox: @unchecked Sendable {
    let stream: FfiTerminalByteStream?
    let desktop: OrbitDesktopCore?
    let relayId: String?

    init(
        stream: FfiTerminalByteStream?,
        desktop: OrbitDesktopCore? = nil,
        relayId: String? = nil
    ) {
        self.stream = stream
        self.desktop = desktop
        self.relayId = relayId
    }

    func closeAll() {
        stream?.close()
        if let relayId, let desktop {
            desktop.closeTermRelay(relayId: relayId)
        }
    }
}

// MARK: - Persistent Terminal Surface Registry (Zero-Duplicate-Replay Reparenting & Placeholder Upgrade)

@MainActor
public final class OrbitTerminalSurfaceRegistry {
    public static let shared = OrbitTerminalSurfaceRegistry()
    public static let maxCachedSurfaces: Int = 12

    private var surfaces: [String: OrbitTerminalHostNSView] = [:]
    private var lastAccessSeqByKey: [String: UInt64] = [:]
    private var accessSequence: UInt64 = 0
    private var detachedWindows: [String: OrbitDetachedTerminalWindowController] = [:]

    private init() {
        OrbitDesignCacheManager.registerPurgeHook("OrbitTerminalSurfaceRegistry") { [weak self] in
            Task { @MainActor [weak self] in
                self?.purgeUnmountedIdleSurfaces()
            }
        }
    }

    public func purgeUnmountedIdleSurfaces() {
        let idleKeys = surfaces.keys.filter { key in
            detachedWindows[key] == nil && surfaces[key]?.window == nil
        }
        for key in idleKeys {
            lastAccessSeqByKey.removeValue(forKey: key)
            surfaces.removeValue(forKey: key)?.teardown()
        }
    }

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
    private weak var mountedSurface: OrbitTerminalHostNSView?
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
        if mountedSurface !== surfaceView {
            mountedSurface?.removeFromSuperview()
        }
        mountedSurface = surfaceView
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
        mountedSurface?.removeFromSuperview()
        mountedSurface = nil
        suppressCloseCallback = true
        close()
    }

    func windowDidResize(_ notification: Notification) {
        persistCurrentWindowSize()
    }

    func windowWillClose(_ notification: Notification) {
        persistCurrentWindowSize()
        mountedSurface?.removeFromSuperview()
        mountedSurface = nil
        guard !suppressCloseCallback else { return }
        onWillClose?()
    }

    private func persistCurrentWindowSize() {
        guard let frameSize = window?.frame.size else { return }
        onSizeChanged?(frameSize)
    }
}

// MARK: - Nonisolated Lifecycle Handle (Occlusion-Aware Condition Gate)

final class OrbitTerminalLifecycleHandle: @unchecked Sendable {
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

    func prepareForReconnect() -> (generation: UInt64, previousCloseBox: OrbitTerminalAsyncCloseBox?) {
        condition.lock()
        defer { condition.unlock() }
        state.stopped = false
        state.generation &+= 1
        let prev = state.byteStream.map { OrbitTerminalAsyncCloseBox(stream: $0) }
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

    func stopAndExtractCloseBox(
        desktop: OrbitDesktopCore? = nil,
        relayId: String? = nil
    ) -> OrbitTerminalAsyncCloseBox? {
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
        if stream == nil && (relayId == nil || desktop == nil) {
            return nil
        }
        return OrbitTerminalAsyncCloseBox(stream: stream, desktop: desktop, relayId: relayId)
    }
}

// MARK: - Theme Context & NSTextStorage VT100 Backing

final class OrbitTerminalStyleAttributeCache {
    private static let maxEntries = 512
    private var entries: [OrbitTerminalRichStyle: [NSAttributedString.Key: Any]] = [:]

    func lookup(_ style: OrbitTerminalRichStyle) -> [NSAttributedString.Key: Any]? {
        entries[style]
    }

    func store(_ attrs: [NSAttributedString.Key: Any], for style: OrbitTerminalRichStyle) {
        if entries.count >= Self.maxEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[style] = attrs
    }
}

struct OrbitTerminalThemeStyleContext {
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
    let attributeCache: OrbitTerminalStyleAttributeCache

    func attributes(for style: OrbitTerminalRichStyle) -> [NSAttributedString.Key: Any] {
        if style.isDefault {
            return defaultTextAttributes
        }
        if let cached = attributeCache.lookup(style) {
            return cached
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
        attributeCache.store(attrs, for: style)
        return attrs
    }
}

struct OrbitTerminalTextStorageBacking: OrbitTerminalTextBacking {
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
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: snapshot)
    }
}
