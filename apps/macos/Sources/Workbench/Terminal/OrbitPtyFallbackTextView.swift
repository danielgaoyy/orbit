import AppKit
import Foundation
import OrbitAppleLogic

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
    /// Defaults to `false` so European macOS Option combinations (`@|[]{}~\`) compose natively via IME/keymaps.
    var optionAsMetaEnabled: Bool = false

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
        // Never steal `⌘K`, `⌘↑`/`⌘↓`, or `⌘⌥←/→/↑/↓` from OmniComposer or CodeEditor when
        // this background Terminal surface is NOT the active firstResponder.
        guard window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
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
        let xtermModParam: Int = {
            var code = 1
            if flags.contains(.shift) { code += 1 }
            if flags.contains(.option) { code += 2 }
            if flags.contains(.control) { code += 4 }
            return code
        }()

        func modifiedCursorSequence(letter: String) -> Data {
            if xtermModParam > 1 {
                return Data("\u{1B}[1;\(xtermModParam)\(letter)".utf8)
            }
            return Data((appCursor ? "\u{1B}O\(letter)" : "\u{1B}[\(letter)").utf8)
        }

        switch event.keyCode {
        case 36, 76:
            onRawInputBytes?(Data([0x0D]))
            return
        case 51:
            if flags.contains(.option) {
                onRawInputBytes?(Data([0x1B, 0x7F]))
            } else {
                onRawInputBytes?(Data([0x7F]))
            }
            return
        case 117:
            if xtermModParam > 1 {
                onRawInputBytes?(Data("\u{1B}[3;\(xtermModParam)~".utf8))
            } else {
                onRawInputBytes?(Data("\u{1B}[3~".utf8))
            }
            return
        case 48:
            if flags.contains(.shift) {
                onRawInputBytes?(Data("\u{1B}[Z".utf8))
            } else {
                onRawInputBytes?(Data([0x09]))
            }
            return
        case 53:
            onRawInputBytes?(Data([0x1B]))
            return
        case 126: // Arrow Up
            onRawInputBytes?(modifiedCursorSequence(letter: "A"))
            return
        case 125: // Arrow Down
            onRawInputBytes?(modifiedCursorSequence(letter: "B"))
            return
        case 124: // Arrow Right
            onRawInputBytes?(modifiedCursorSequence(letter: "C"))
            return
        case 123: // Arrow Left
            onRawInputBytes?(modifiedCursorSequence(letter: "D"))
            return
        case 115: // Home
            onRawInputBytes?(modifiedCursorSequence(letter: "H"))
            return
        case 119: // End
            onRawInputBytes?(modifiedCursorSequence(letter: "F"))
            return
        case 116:
            if xtermModParam > 1 {
                onRawInputBytes?(Data("\u{1B}[5;\(xtermModParam)~".utf8))
            } else {
                onRawInputBytes?(Data("\u{1B}[5~".utf8))
            }
            return
        case 121:
            if xtermModParam > 1 {
                onRawInputBytes?(Data("\u{1B}[6;\(xtermModParam)~".utf8))
            } else {
                onRawInputBytes?(Data("\u{1B}[6~".utf8))
            }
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

        if optionAsMetaEnabled,
           flags.contains(.option), !flags.contains(.control),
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
