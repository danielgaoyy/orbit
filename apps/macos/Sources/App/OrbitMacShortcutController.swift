import AppKit
import Carbon
import Foundation

// MARK: - Local Keyboard Shortcut Router (`KEY-02..11`, `SHL-11`, `ZOM-02`)

public enum OrbitMacShortcutDispatch: Equatable, Sendable {
    case action(OrbitShortcutActionId)
    case selectSidebarThread(index: Int)
    case undoArchive
    case zoomIn
    case zoomOut
    case resetZoom
    case doubleEscapeInterrupt
    case closeActiveInspectorTab
    case prevInspectorTab
    case nextInspectorTab
    case focusInspectorFind
    case reloadInspectorBrowser
    case saveActiveEditorFile
}

/// Centralized `@MainActor` AppKit `NSEvent` keyboard shortcut controller supporting all 26
/// canonical `OrbitShortcutActionId` bindings (customizable & synced), `⌘1`–`⌘9`, `⌘Z` archive undo,
/// `⌘=`/`⌘-`/`⌘0` zoom, and `<420ms` Double-Escape interrupt — with strict IME, text input,
/// Ghostty terminal, code editor, and modal sheet suppression guards.
@MainActor
public final class OrbitMacShortcutController {
    public static let doubleEscapeWindowSeconds: TimeInterval = 0.42

    private weak var store: OrbitMacAppStore?
    private let onDispatch: (OrbitMacShortcutDispatch) -> Bool
    private let monitorHolder = OrbitEventMonitorHolder()
    private var lastEscapeTimestamp: TimeInterval = 0

    /// Set to `true` while Settings -> Shortcuts is actively capturing a new user key chord.
    public var isRecordingShortcut: Bool = false

    public init(
        store: OrbitMacAppStore,
        onDispatch: @escaping (OrbitMacShortcutDispatch) -> Bool
    ) {
        self.store = store
        self.onDispatch = onDispatch
    }

    public func install() {
        guard !monitorHolder.isActive else { return }
        monitorHolder.installLocal(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event)
        }
        OrbitMacLogger.shared.log(category: "shortcuts", level: .debug, message: "Installed local keyDown shortcut monitor")
    }

    public func uninstall() {
        if monitorHolder.isActive {
            monitorHolder.invalidate()
            OrbitMacLogger.shared.log(category: "shortcuts", level: .debug, message: "Removed local keyDown shortcut monitor")
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        guard let store else { return event }
        guard !(isRecordingShortcut || store.shortcuts.isRecordingShortcut) else { return event }

        let firstResponder = event.window?.firstResponder
        if Self.shouldSuppressShortcut(for: event, firstResponder: firstResponder) {
            return event
        }

        // Handle Double-Escape (`< 420ms`) interrupt safely without consuming single Escape.
        if event.keyCode == UInt16(kVK_Escape),
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]).isEmpty,
           !event.isARepeat {
            if let window = event.window, (window.attachedSheet != nil || window.sheetParent != nil) {
                lastEscapeTimestamp = 0
                return event
            }
            let now = event.timestamp
            if lastEscapeTimestamp > 0, (now - lastEscapeTimestamp) < Self.doubleEscapeWindowSeconds {
                lastEscapeTimestamp = 0
                if store.activeAgentBusy || store.activeAgent?.isAwaitingPermission == true {
                    if onDispatch(.doubleEscapeInterrupt) {
                        return nil
                    }
                }
            } else {
                lastEscapeTimestamp = now
            }
            return event
        }

        let activeTabKind: OrbitSidePanelTabKind? = {
            if store.workbench.focusedInspectorSlot == 1,
               let splitTab = store.sidePanel.splitSecondaryTab {
                return splitTab.kind
            }
            return store.sidePanel.activeTab?.kind
        }()
        let isLaunchpadActive: Bool = {
            guard let scope = store.activeInspectorScope else { return false }
            return store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false
        }()

        let windowController = event.window?.windowController as? MainWorkspaceWindowController
        let windowInspectorFocused = windowController?.isEffectiveInspectorFocused ?? false

        guard let dispatch = Self.resolveDispatch(
            for: event,
            shortcuts: store.shortcuts,
            firstResponder: firstResponder,
            hasPendingArchiveUndo: store.ui.lastArchivedUndo != nil,
            isInspectorOpen: store.sidePanel.isActiveScopeOpen,
            activeInspectorTabKind: activeTabKind,
            openInspectorTabCount: store.sidePanel.tabs.count,
            isResponderInInspector: Self.isResponderInsideInspector(firstResponder, window: event.window),
            isInspectorFocused: windowInspectorFocused,
            isLaunchpadActive: isLaunchpadActive
        ) else {
            return event
        }

        if event.isARepeat && !Self.allowsAutoRepeat(dispatch) {
            return nil
        }

        return onDispatch(dispatch) ? nil : event
    }

    // MARK: - Strict Suppression Guards (Pure & Unit-Testable)

    /// Returns `true` when `event` MUST pass through untouched to non-workspace windows/panels,
    /// tray mode (`event.window == nil`), active Media Lightbox, IME, text editing, terminal PTY,
    /// code editor, or an attached modal sheet.
    public static func shouldSuppressShortcut(for event: NSEvent, firstResponder: NSResponder?) -> Bool {
        // 0. Tray mode (`event.window == nil`), non-workspace window / floating panel, or active in-window
        // Media Lightbox guard: never intercept shortcuts (including zoom, approvals, `⌘1–⌘9`, `⌘⇧E`,
        // or Double-Escape) unless an unobstructed `MainWorkspaceWindowController` window owns the event.
        guard let window = event.window,
              !(window is NSPanel),
              let workspaceController = window.windowController as? MainWorkspaceWindowController,
              !workspaceController.isMediaLightboxPresented else {
            return true
        }

        // 1. IME composition (`hasMarkedText()`): NEVER intercept while CJK / dead-key composition is active.
        if let inputClient = firstResponder as? NSTextInputClient, inputClient.hasMarkedText() {
            return true
        }

        let mods = relevantModifiers(from: event)
        let isEscape = event.keyCode == UInt16(kVK_Escape) && mods.isEmpty

        // 2. Modal sheet guard (`window.attachedSheet != nil` or focused inside an active sheet):
        // return `true` so events pass untouched to AppKit and sheets dismiss cleanly on `Esc` / `⌘W`.
        if window.attachedSheet != nil || window.sheetParent != nil {
            return true
        }

        // 3. Ghostty / PTY terminal guard: pass raw shell keys AND terminal-local chords
        // (`⌘K`, `⌘F`, `⌘=`/`⌘-`/`⌘0` font zoom, `⌘⇧D`/`⌘⌥D` splits, `⌘↑`/`⌘↓` OSC 133 jump,
        // `⌘G`/`⌘⇧G` find nav) straight through to the terminal view while permitting `⌃\`` & global nav.
        if isResponderInsideTerminal(firstResponder) {
            let isCtrlBacktick = mods == [.control] && event.keyCode == UInt16(kVK_ANSI_Grave)
            if isCtrlBacktick {
                return false
            }
            if !mods.contains(.command) {
                return true
            }
            let code = event.keyCode
            if mods == [.command] {
                if code == UInt16(kVK_ANSI_K)
                    || code == UInt16(kVK_ANSI_F)
                    || code == UInt16(kVK_ANSI_Equal)
                    || code == UInt16(kVK_ANSI_KeypadPlus)
                    || code == UInt16(kVK_ANSI_Minus)
                    || code == UInt16(kVK_ANSI_KeypadMinus)
                    || code == UInt16(kVK_ANSI_0)
                    || code == UInt16(kVK_ANSI_Keypad0)
                    || code == UInt16(kVK_UpArrow)
                    || code == UInt16(kVK_DownArrow)
                    || code == UInt16(kVK_ANSI_G) {
                    return true
                }
            } else if mods == [.command, .shift] {
                if code == UInt16(kVK_ANSI_D)
                    || code == UInt16(kVK_ANSI_G)
                    || code == UInt16(kVK_ANSI_Equal) {
                    return true
                }
            } else if mods == [.command, .option] {
                if code == UInt16(kVK_ANSI_D)
                    || code == UInt16(kVK_LeftArrow)
                    || code == UInt16(kVK_RightArrow)
                    || code == UInt16(kVK_UpArrow)
                    || code == UInt16(kVK_DownArrow) {
                    return true
                }
            }
            return false
        }

        // 4. Code editor guard: yield editor-local shortcuts (`⌘S` save, `⌘E` toggle view/edit,
        // `⌘⇧E` inline AI edit, `⌘I` hover, `⌘.` quick fix, `⌘/` toggle comment, `⌘K`/`⌘D`/`⌘F`,
        // `⌃G` go-to-line, `⌘⇧O` symbol outline, and non-Command keys) to `OrbitCodeEditorTextView`.
        if isResponderInsideCodeEditor(firstResponder) {
            if mods == [.control] && event.keyCode == UInt16(kVK_ANSI_G) {
                return true
            }
            if !mods.contains(.command) {
                return true
            }
            let code = event.keyCode
            if mods == [.command] {
                if code == UInt16(kVK_ANSI_K)
                    || code == UInt16(kVK_ANSI_D)
                    || code == UInt16(kVK_ANSI_F)
                    || code == UInt16(kVK_ANSI_S)
                    || code == UInt16(kVK_ANSI_E)
                    || code == UInt16(kVK_ANSI_I)
                    || code == UInt16(kVK_ANSI_Period)
                    || code == UInt16(kVK_ANSI_Slash) {
                    return true
                }
            } else if mods == [.command, .shift] {
                if code == UInt16(kVK_ANSI_E) || code == UInt16(kVK_ANSI_O) {
                    return true
                }
            }
        }

        // 5. Editable text input (`NSTextView` / `NSTextField`):
        // suppress bare typing & standard macOS text editing chords while allowing global `⌘`-chords
        // and composer `Shift+Tab` mode cycling.
        if isEditableTextResponder(firstResponder) {
            if event.keyCode == UInt16(kVK_Tab) && mods == [.shift] && isMainComposerResponder(firstResponder) {
                return false
            }
            if isEscape {
                return false
            }
            if !mods.contains(.command) {
                return true
            }
            if isStandardTextEditingCommand(event: event, mods: mods, firstResponder: firstResponder) {
                return true
            }
        }

        return false
    }

    // MARK: - Event -> OrbitKeyChord Conversion & Action Matching

    /// Converts an AppKit `NSEvent` into a canonical `OrbitKeyChord` (handling physical keyCodes,
    /// `Shift+Tab` backtab, Option-dead-key characters, and Keypad zoom keys cleanly).
    public static func chord(from event: NSEvent) -> OrbitKeyChord? {
        let flags = relevantModifiers(from: event)
        var orbitMods: OrbitKeyModifiers = []
        if flags.contains(.command) { orbitMods.insert(.mod) }
        if flags.contains(.control) { orbitMods.insert(.control) }
        if flags.contains(.option) { orbitMods.insert(.option) }
        if flags.contains(.shift) { orbitMods.insert(.shift) }

        guard let baseKey = normalizedBaseKey(from: event) else {
            return nil
        }
        return OrbitKeyChord(key: baseKey, modifiers: orbitMods)
    }

    public static func keyChord(from event: NSEvent) -> OrbitKeyChord? {
        chord(from: event)
    }

    /// Resolves a non-suppressed `NSEvent` into its semantic `OrbitMacShortcutDispatch`.
    public static func resolveDispatch(
        for event: NSEvent,
        shortcuts: OrbitMacShortcutStore,
        firstResponder: NSResponder?,
        hasPendingArchiveUndo: Bool,
        isInspectorOpen: Bool = false,
        activeInspectorTabKind: OrbitSidePanelTabKind? = nil,
        openInspectorTabCount: Int = 0,
        isResponderInInspector: Bool = false,
        isInspectorFocused: Bool = false,
        isLaunchpadActive: Bool = false
    ) -> OrbitMacShortcutDispatch? {
        let flags = relevantModifiers(from: event)
        let inspectorActive = isResponderInInspector || isInspectorFocused

        // 0. Context-aware Inspector shortcuts when Inspector is open (`⌘W`, `⌘⇧[`, `⌘⇧]`, `⌘F`, `⌘R`, `⌘S`).
        if isInspectorOpen {
            if flags == [.command, .shift] && openInspectorTabCount > 1 {
                if event.keyCode == UInt16(kVK_ANSI_LeftBracket) {
                    return .prevInspectorTab
                }
                if event.keyCode == UInt16(kVK_ANSI_RightBracket) {
                    return .nextInspectorTab
                }
            }
            if inspectorActive {
                if flags == [.command]
                    && event.keyCode == UInt16(kVK_ANSI_W)
                    && (openInspectorTabCount > 0 || isLaunchpadActive) {
                    return .closeActiveInspectorTab
                }
                if flags == [.command] && event.keyCode == UInt16(kVK_ANSI_R) && activeInspectorTabKind == .browser {
                    return .reloadInspectorBrowser
                }
                if flags == [.command] && event.keyCode == UInt16(kVK_ANSI_S) && activeInspectorTabKind == .fileViewer {
                    return .saveActiveEditorFile
                }
                if flags == [.command] && event.keyCode == UInt16(kVK_ANSI_F),
                   let kind = activeInspectorTabKind,
                   (kind == .review || kind == .files || kind == .fileViewer || kind == .terminal) {
                    return .focusInspectorFind
                }
            }
        }

        // 1. OS-reserved Window Zoom (`⌘=`, `⌘⇧=`, `⌘+`, `⌘-`, `⌘0` + Keypad equivalents)
        if flags == [.command] || flags == [.command, .shift] {
            if isZoomInEvent(event, flags: flags) {
                return .zoomIn
            }
        }
        if flags == [.command] {
            if isZoomOutEvent(event) {
                return .zoomOut
            }
            if isZoomResetEvent(event) {
                return .resetZoom
            }
        }

        // 2. Archive Undo (`⌘Z`) strictly outside editable text inputs when an undo record is active
        if flags == [.command],
           (event.keyCode == UInt16(kVK_ANSI_Z) || event.charactersIgnoringModifiers?.lowercased() == "z"),
           hasPendingArchiveUndo,
           !isEditableTextResponder(firstResponder) {
            return .undoArchive
        }

        // 3. Direct thread jump (`⌘1`–`⌘9`)
        if flags == [.command], let digitIndex = oneBasedDigitIndex(from: event) {
            return .selectSidebarThread(index: digitIndex)
        }

        // 4. Match all 26 canonical `OrbitShortcutActionId` bindings (custom override or default + altDefault)
        guard let pressedChord = chord(from: event) else { return nil }
        for def in OrbitShortcutRegistryLogic.actions {
            let effective = shortcuts.effectiveChord(for: def.id)
            if pressedChord == effective {
                return .action(def.id)
            }
            if shortcuts.customBindings[def.id.rawValue] == nil,
               let alt = def.altDefaultChord,
               pressedChord == alt {
                return .action(def.id)
            }
        }

        return nil
    }

    // MARK: - Private Classification Helpers

    private static func allowsAutoRepeat(_ dispatch: OrbitMacShortcutDispatch) -> Bool {
        switch dispatch {
        case .zoomIn, .zoomOut:
            return true
        case let .action(actionId):
            switch actionId {
            case .prevWorkspaceSession, .nextWorkspaceSession, .approvalPrev, .approvalNext:
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    private static func relevantModifiers(from event: NSEvent) -> NSEvent.ModifierFlags {
        event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option, .shift])
    }

    private static func isResponderInsideInspector(_ responder: NSResponder?, window: NSWindow?) -> Bool {
        if let controller = window?.windowController as? MainWorkspaceWindowController {
            return controller.isResponderInsideInspector(responder)
        }
        return false
    }

    private static func isResponderInsideTerminal(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let node = current {
            if node is OrbitTerminalHostNSView {
                return true
            }
            let className = NSStringFromClass(type(of: node))
            if className.contains("OrbitTerminalHostNSView")
                || className.contains("OrbitPtyFallbackTextView")
                || className.contains("Ghostty") {
                return true
            }
            if let view = node as? NSView {
                current = view.superview
            } else {
                break
            }
        }
        return false
    }

    private static func isResponderInsideCodeEditor(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let node = current {
            let className = NSStringFromClass(type(of: node))
            if className.contains("OrbitCodeEditor") {
                return true
            }
            if let view = node as? NSView {
                current = view.superview
            } else {
                break
            }
        }
        return false
    }

    private static func isMainComposerResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        if responder is OrbitMacComposerTextView {
            return true
        }
        return NSStringFromClass(type(of: responder)).contains("OrbitMacComposerTextView")
    }

    private static func isEditableTextResponder(_ responder: NSResponder?) -> Bool {
        if let textView = responder as? NSTextView {
            return textView.isEditable
        }
        if let textField = responder as? NSTextField {
            return textField.isEditable
        }
        if let text = responder as? NSText {
            return text.isEditable
        }
        return false
    }

    private static func isStandardTextEditingCommand(
        event: NSEvent,
        mods: NSEvent.ModifierFlags,
        firstResponder: NSResponder?
    ) -> Bool {
        let code = event.keyCode
        if mods == [.command] {
            switch code {
            case UInt16(kVK_ANSI_C), UInt16(kVK_ANSI_V), UInt16(kVK_ANSI_X),
                 UInt16(kVK_ANSI_A), UInt16(kVK_ANSI_Z),
                 UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow),
                 UInt16(kVK_UpArrow), UInt16(kVK_DownArrow):
                return true
            case UInt16(kVK_Delete):
                if let text = firstResponder as? NSText, !text.string.isEmpty {
                    return true
                }
                if let field = firstResponder as? NSTextField, !field.stringValue.isEmpty {
                    return true
                }
                return false
            default:
                return false
            }
        }
        if mods == [.command, .shift] {
            switch code {
            case UInt16(kVK_ANSI_Z),
                 UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow),
                 UInt16(kVK_UpArrow), UInt16(kVK_DownArrow):
                return true
            default:
                return false
            }
        }
        return false
    }

    private static func isZoomInEvent(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        if event.keyCode == UInt16(kVK_ANSI_Equal) || event.keyCode == UInt16(kVK_ANSI_KeypadPlus) {
            return true
        }
        let ch = event.charactersIgnoringModifiers ?? ""
        if flags == [.command] && (ch == "=" || ch == "+") {
            return true
        }
        if flags == [.command, .shift] && (ch == "+" || ch == "=") {
            return true
        }
        return false
    }

    private static func isZoomOutEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_ANSI_Minus) || event.keyCode == UInt16(kVK_ANSI_KeypadMinus) {
            return true
        }
        return event.charactersIgnoringModifiers == "-"
    }

    private static func isZoomResetEvent(_ event: NSEvent) -> Bool {
        if event.keyCode == UInt16(kVK_ANSI_0) || event.keyCode == UInt16(kVK_ANSI_Keypad0) {
            return true
        }
        return event.charactersIgnoringModifiers == "0"
    }

    private static func oneBasedDigitIndex(from event: NSEvent) -> Int? {
        switch event.keyCode {
        case UInt16(kVK_ANSI_1): return 1
        case UInt16(kVK_ANSI_2): return 2
        case UInt16(kVK_ANSI_3): return 3
        case UInt16(kVK_ANSI_4): return 4
        case UInt16(kVK_ANSI_5): return 5
        case UInt16(kVK_ANSI_6): return 6
        case UInt16(kVK_ANSI_7): return 7
        case UInt16(kVK_ANSI_8): return 8
        case UInt16(kVK_ANSI_9): return 9
        default:
            if let ch = event.charactersIgnoringModifiers, ch.count == 1,
               let num = Int(ch), (1...9).contains(num) {
                return num
            }
            return nil
        }
    }

    private static func normalizedBaseKey(from event: NSEvent) -> String? {
        switch event.keyCode {
        case UInt16(kVK_Escape): return "Escape"
        case UInt16(kVK_Tab): return "Tab"
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter): return "Enter"
        case UInt16(kVK_Delete): return "Backspace"
        case UInt16(kVK_ForwardDelete): return "Delete"
        case UInt16(kVK_Space): return "Space"
        case UInt16(kVK_LeftArrow): return "ArrowLeft"
        case UInt16(kVK_RightArrow): return "ArrowRight"
        case UInt16(kVK_DownArrow): return "ArrowDown"
        case UInt16(kVK_UpArrow): return "ArrowUp"
        case UInt16(kVK_F1): return "F1"
        case UInt16(kVK_F2): return "F2"
        case UInt16(kVK_F3): return "F3"
        case UInt16(kVK_F4): return "F4"
        case UInt16(kVK_F5): return "F5"
        case UInt16(kVK_F6): return "F6"
        case UInt16(kVK_F7): return "F7"
        case UInt16(kVK_F8): return "F8"
        case UInt16(kVK_F9): return "F9"
        case UInt16(kVK_F10): return "F10"
        case UInt16(kVK_F11): return "F11"
        case UInt16(kVK_F12): return "F12"
        default: break
        }

        if let raw = event.charactersIgnoringModifiers, raw.count == 1, let ch = raw.first {
            if ch.isASCII && ch.isLetter {
                return String(ch).uppercased()
            }
            if ch.isASCII && ch.isNumber {
                return String(ch)
            }
            let punctuation: Set<Character> = ["\\", "[", "]", ";", ",", ".", "/", "`", "-", "=", "'"]
            if punctuation.contains(ch) {
                return String(ch)
            }
        }

        switch event.keyCode {
        case UInt16(kVK_ANSI_Grave): return "`"
        case UInt16(kVK_ANSI_Minus): return "-"
        case UInt16(kVK_ANSI_Equal): return "="
        case UInt16(kVK_ANSI_LeftBracket): return "["
        case UInt16(kVK_ANSI_RightBracket): return "]"
        case UInt16(kVK_ANSI_Backslash): return "\\"
        case UInt16(kVK_ANSI_Semicolon): return ";"
        case UInt16(kVK_ANSI_Quote): return "'"
        case UInt16(kVK_ANSI_Comma): return ","
        case UInt16(kVK_ANSI_Period): return "."
        case UInt16(kVK_ANSI_Slash): return "/"
        case UInt16(kVK_ANSI_0): return "0"
        case UInt16(kVK_ANSI_1): return "1"
        case UInt16(kVK_ANSI_2): return "2"
        case UInt16(kVK_ANSI_3): return "3"
        case UInt16(kVK_ANSI_4): return "4"
        case UInt16(kVK_ANSI_5): return "5"
        case UInt16(kVK_ANSI_6): return "6"
        case UInt16(kVK_ANSI_7): return "7"
        case UInt16(kVK_ANSI_8): return "8"
        case UInt16(kVK_ANSI_9): return "9"
        case UInt16(kVK_ANSI_A): return "A"
        case UInt16(kVK_ANSI_B): return "B"
        case UInt16(kVK_ANSI_C): return "C"
        case UInt16(kVK_ANSI_D): return "D"
        case UInt16(kVK_ANSI_E): return "E"
        case UInt16(kVK_ANSI_F): return "F"
        case UInt16(kVK_ANSI_G): return "G"
        case UInt16(kVK_ANSI_H): return "H"
        case UInt16(kVK_ANSI_I): return "I"
        case UInt16(kVK_ANSI_J): return "J"
        case UInt16(kVK_ANSI_K): return "K"
        case UInt16(kVK_ANSI_L): return "L"
        case UInt16(kVK_ANSI_M): return "M"
        case UInt16(kVK_ANSI_N): return "N"
        case UInt16(kVK_ANSI_O): return "O"
        case UInt16(kVK_ANSI_P): return "P"
        case UInt16(kVK_ANSI_Q): return "Q"
        case UInt16(kVK_ANSI_R): return "R"
        case UInt16(kVK_ANSI_S): return "S"
        case UInt16(kVK_ANSI_T): return "T"
        case UInt16(kVK_ANSI_U): return "U"
        case UInt16(kVK_ANSI_V): return "V"
        case UInt16(kVK_ANSI_W): return "W"
        case UInt16(kVK_ANSI_X): return "X"
        case UInt16(kVK_ANSI_Y): return "Y"
        case UInt16(kVK_ANSI_Z): return "Z"
        default:
            return nil
        }
    }
}
