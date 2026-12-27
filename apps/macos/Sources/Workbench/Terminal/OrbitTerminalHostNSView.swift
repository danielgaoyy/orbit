import AppKit
import Foundation
import OrbitAppleLogic

#if canImport(GhosttyKit)
import GhosttyKit
#endif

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

    static let maxDisplayedUtf16Length: Int = 240_000
    static let trimmedDisplayedUtf16Length: Int = 180_000
    nonisolated static let maxHiddenOpsCount: Int = 8_000
    static let maxLinkScanWindowUtf16: Int = 32_768
    static let linkScanDebounceNs: UInt64 = 90_000_000
    static let linkScanMaxDelayNs: UInt64 = 250_000_000
    static let liveSearchDebounceNs: UInt64 = 120_000_000
    static let resizeDebounceNs: UInt64 = 100_000_000
    static let defaultFgAttrKey = NSAttributedString.Key("orbitDefaultFg")
    static let defaultDimFgAttrKey = NSAttributedString.Key("orbitDefaultDimFg")
    nonisolated static let linkScanQueue = DispatchQueue(label: "dev.orbit.terminal.link-scan", qos: .utility)
    nonisolated static let searchQueue = DispatchQueue(label: "dev.orbit.terminal.search", qos: .utility)

    public let hostId: String
    public private(set) var terminalId: String
    public let slotFallback: UInt8?
    public var engineKind: EngineKind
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

    weak var desktop: OrbitDesktopCore?
    var relaySession: FfiTermRelaySession?
    let lifecycle = OrbitTerminalLifecycleHandle()
    var hasStartedBridge = false
    var isTornDown = false

    let scrollView = NSScrollView()
    let textView = OrbitPtyFallbackTextView()
    var pendingHiddenOps: [OrbitTerminalOutputOp] = []
    var pendingHiddenResync = false
    var needsCleanDaemonResyncOnVisible = false
    var osc133Tracker = OrbitOsc133Tracker()
    var vt100 = OrbitTerminalVt100Core<NSAttributedString>(
        cols: 100,
        rows: 30,
        maxUtf16Length: OrbitTerminalHostNSView.maxDisplayedUtf16Length,
        trimmedUtf16Length: OrbitTerminalHostNSView.trimmedDisplayedUtf16Length
    )
    var lastCols: UInt16 = 100
    var lastRows: UInt16 = 30
    var fontSize: CGFloat
    var lastAppliedPalette: OrbitPalette? = nil
    var lastAppliedFontSize: CGFloat = 0

    // Semantic theme colors & font variants derived exclusively from `OrbitPalette`
    var activePalette: OrbitPalette = .raycastObsidian
    var themeBgColor: NSColor = NSColor(OrbitPalette.raycastObsidian.code)
    var themeFgColor: NSColor = NSColor(OrbitPalette.raycastObsidian.fgPrimary)
    var cachedMonoRegular: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var cachedMonoBold: NSFont = .monospacedSystemFont(ofSize: 13, weight: .bold)
    var cachedMonoItalic: NSFont = .monospacedSystemFont(ofSize: 13, weight: .regular)
    var cachedMonoBoldItalic: NSFont = .monospacedSystemFont(ofSize: 13, weight: .bold)
    var cachedCharAdvance: CGFloat = 7.8
    var cachedLineHeight: CGFloat = 17.0
    var cachedParagraphStyle: NSParagraphStyle = .default
    var cachedTextAttributes: [NSAttributedString.Key: Any] = [:]
    var cachedStyleAttributeCache = OrbitTerminalStyleAttributeCache()

    // Debounced off-main-thread link scanning state
    var linkScanGeneration: UInt64 = 0
    var pendingLinkScanVirtualRange: Range<Int>? = nil
    var pendingLinkScanHadExistingMutation: Bool = false
    var linkScanPendingSinceNs: UInt64? = nil
    var linkScanDebounceTask: Task<Void, Never>? = nil
    var windowVisibilityObservers: [NSObjectProtocol] = []

    // In-terminal search state (with 120ms live-PTY debounce + off-main regex worker)
    var searchQuery: String = ""
    var searchCaseSensitive: Bool = false
    var searchRegex: Bool = false
    var searchMatchRanges: [NSRange] = []
    var searchActiveMatchIdx: Int = 0
    var searchGeneration: UInt64 = 0
    var liveOutputSearchDebounceTask: Task<Void, Never>? = nil

    #if canImport(GhosttyKit)
    var ghosttyApp: ghostty_app_t?
    var ghosttySurface: ghostty_surface_t?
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
        if let closeBox = lifecycle.stopAndExtractCloseBox() {
            DispatchQueue.global(qos: .utility).async {
                closeBox.closeAll()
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
        if let closeBox = prep.previousCloseBox {
            DispatchQueue.global(qos: .utility).async {
                closeBox.closeAll()
            }
        }
        startReaderThread(generation: prep.generation)
    }

    func startPipelinesIfNeeded() {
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
        textView.textContainerInset = NSSize(width: 12, height: 12)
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
        cachedStyleAttributeCache = OrbitTerminalStyleAttributeCache()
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

    func makeThemeStyleContext() -> OrbitTerminalThemeStyleContext {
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
            defaultDimFgAttrKey: Self.defaultDimFgAttrKey,
            attributeCache: cachedStyleAttributeCache
        )
    }

    func currentCursorUtf16OffsetWithoutOverlay() -> Int {
        guard let storage = textView.textStorage else { return 0 }
        let backing = OrbitTerminalTextStorageBacking(storage: storage, theme: makeThemeStyleContext())
        return vt100.cursorUtf16Offset(in: backing)
    }

    func reattachImeOverlayIfNeeded() {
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

    var isSurfaceVisiblyMounted: Bool {
        guard let win = window, !isHiddenOrHasHiddenAncestor else { return false }
        if win.isMiniaturized { return false }
        return win.occlusionState.contains(.visible)
    }

    func syncVisibilityState(appVisible: Bool) {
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
        needsCleanDaemonResyncOnVisible = false
        cancelPendingLinkScan()
        liveOutputSearchDebounceTask?.cancel()
        liveOutputSearchDebounceTask = nil
        searchGeneration &+= 1
        linkScanGeneration &+= 1
        pendingLinkScanVirtualRange = nil
        pendingLinkScanHadExistingMutation = false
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

    public static func effectiveRemoteTerminalId(_ rawId: String) -> String {
        let trimmed = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("slot-") {
            return ""
        }
        return trimmed
    }

    func sendInputBytes(_ data: Data) {
        guard !data.isEmpty, !isTornDown else { return }
        if let onWriteSessionBytes {
            onWriteSessionBytes(data)
        } else {
            lifecycle.yieldInput(data)
        }
    }

    func propagateResizeIfNeeded() {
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
        liveOutputSearchDebounceTask?.cancel()
        liveOutputSearchDebounceTask = nil
        searchGeneration &+= 1
        textView.discardInlineMarkedText()
        pendingHiddenOps.removeAll(keepingCapacity: false)
        cachedStyleAttributeCache = OrbitTerminalStyleAttributeCache()
        if let storage = textView.textStorage, storage.length > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: storage.length))
        }
        let relayIdToClose = relaySession?.relayId
        relaySession = nil
        if let closeBox = lifecycle.stopAndExtractCloseBox(desktop: desktop, relayId: relayIdToClose) {
            DispatchQueue.global(qos: .utility).async {
                closeBox.closeAll()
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
