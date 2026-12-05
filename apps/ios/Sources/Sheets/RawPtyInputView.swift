import SwiftUI
import UIKit

/// True hardware & software keyboard raw PTY input bridge (`UIKeyInput` + `pressesBegan`)
/// streaming raw UTF-8 / VT100 escape sequences directly to `sendTerminalBytes(...)`.
public struct RawPtyInputView: UIViewRepresentable {
    @Binding public var isFirstResponder: Bool
    @Binding public var isCtrlArmed: Bool
    @Binding public var isAltArmed: Bool
    public var isDark: Bool
    public let onSendBytes: (Data) -> Void

    public init(
        isFirstResponder: Binding<Bool>,
        isCtrlArmed: Binding<Bool>,
        isAltArmed: Binding<Bool>,
        isDark: Bool = true,
        onSendBytes: @escaping (Data) -> Void
    ) {
        self._isFirstResponder = isFirstResponder
        self._isCtrlArmed = isCtrlArmed
        self._isAltArmed = isAltArmed
        self.isDark = isDark
        self.onSendBytes = onSendBytes
    }

    /// Shared VT100 / xterm special-key encoder used by both hardware presses and the software PTY keybar.
    static func encodeSpecialKey(
        _ key: OrbitPtySpecialKey,
        ctrl: Bool = false,
        alt: Bool = false,
        shift: Bool = false
    ) -> Data {
        if key == .escape {
            return OrbitPtyInputLogic.encodeSpecialKey(.escape)
        }
        if ctrl {
            let modParam = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + 4
            switch key {
            case .arrowUp:    return Data("\u{001B}[1;\(modParam)A".utf8)
            case .arrowDown:  return Data("\u{001B}[1;\(modParam)B".utf8)
            case .arrowRight: return Data("\u{001B}[1;\(modParam)C".utf8)
            case .arrowLeft:  return Data("\u{001B}[1;\(modParam)D".utf8)
            case .home:       return Data("\u{001B}[1;\(modParam)H".utf8)
            case .end:        return Data("\u{001B}[1;\(modParam)F".utf8)
            default:
                break
            }
        }
        var bytes = OrbitPtyInputLogic.encodeSpecialKey(key)
        if alt {
            var prefixed = Data([0x1B])
            prefixed.append(bytes)
            bytes = prefixed
        }
        return bytes
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    public func makeUIView(context: Context) -> OrbitRawPtyUIKeyInputView {
        let view = OrbitRawPtyUIKeyInputView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        view.keyboardAppearance = isDark ? .dark : .light
        view.wantsFirstResponder = isFirstResponder
        view.coordinator = context.coordinator
        return view
    }

    public func updateUIView(_ uiView: OrbitRawPtyUIKeyInputView, context: Context) {
        context.coordinator.parent = self
        uiView.coordinator = context.coordinator
        uiView.wantsFirstResponder = isFirstResponder

        let targetAppearance: UIKeyboardAppearance = isDark ? .dark : .light
        if uiView.keyboardAppearance != targetAppearance {
            uiView.keyboardAppearance = targetAppearance
            if uiView.isFirstResponder {
                uiView.reloadInputViews()
            }
        }

        if isFirstResponder && !uiView.isFirstResponder {
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak uiView, weak coordinator] in
                guard let uiView, let coordinator else { return }
                guard coordinator.parent.isFirstResponder else { return }
                guard uiView.window != nil, !uiView.isFirstResponder else { return }
                if !uiView.becomeFirstResponder() {
                    coordinator.updateFocusState(false)
                }
            }
        } else if !isFirstResponder && uiView.isFirstResponder {
            let coordinator = context.coordinator
            DispatchQueue.main.async { [weak uiView, weak coordinator] in
                guard let uiView, let coordinator else { return }
                guard !coordinator.parent.isFirstResponder else { return }
                if uiView.isFirstResponder {
                    _ = uiView.resignFirstResponder()
                }
            }
        }
    }

    public final class Coordinator {
        var parent: RawPtyInputView

        init(parent: RawPtyInputView) {
            self.parent = parent
        }

        func handleRawText(_ text: String, hardwareCtrl: Bool = false, hardwareAlt: Bool = false) {
            guard !text.isEmpty else { return }
            let useCtrl = hardwareCtrl || parent.isCtrlArmed
            let useAlt = hardwareAlt || parent.isAltArmed
            if parent.isCtrlArmed { parent.isCtrlArmed = false }
            if parent.isAltArmed { parent.isAltArmed = false }

            let payload: String
            if !useCtrl && !useAlt && text.contains("\n") {
                payload = text
                    .replacingOccurrences(of: "\r\n", with: "\r")
                    .replacingOccurrences(of: "\n", with: "\r")
            } else {
                payload = text
            }
            let bytes = OrbitPtyInputLogic.encodeText(payload, ctrl: useCtrl, alt: useAlt)
            if !bytes.isEmpty {
                parent.onSendBytes(bytes)
            }
        }

        func handlePastedText(_ text: String) {
            guard !text.isEmpty else { return }
            if parent.isCtrlArmed { parent.isCtrlArmed = false }
            if parent.isAltArmed { parent.isAltArmed = false }
            let normalized = text
                .replacingOccurrences(of: "\r\n", with: "\r")
                .replacingOccurrences(of: "\n", with: "\r")
            let bytes = Data(normalized.utf8)
            if !bytes.isEmpty {
                parent.onSendBytes(bytes)
            }
        }

        func handleSpecialKey(
            _ key: OrbitPtySpecialKey,
            hardwareCtrl: Bool = false,
            hardwareAlt: Bool = false,
            hardwareShift: Bool = false
        ) {
            let useCtrl = hardwareCtrl || parent.isCtrlArmed
            let useAlt = hardwareAlt || parent.isAltArmed
            if parent.isCtrlArmed { parent.isCtrlArmed = false }
            if parent.isAltArmed { parent.isAltArmed = false }
            let bytes = RawPtyInputView.encodeSpecialKey(
                key,
                ctrl: useCtrl,
                alt: useAlt,
                shift: hardwareShift
            )
            if !bytes.isEmpty {
                parent.onSendBytes(bytes)
            }
        }

        func updateFocusState(_ focused: Bool) {
            if parent.isFirstResponder != focused {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if self.parent.isFirstResponder != focused {
                        self.parent.isFirstResponder = focused
                    }
                }
            }
        }
    }
}

public final class OrbitRawPtyUIKeyInputView: UIView, UIKeyInput, UITextInputTraits {
    weak var coordinator: RawPtyInputView.Coordinator?
    var wantsFirstResponder: Bool = false

    public override var canBecomeFirstResponder: Bool { true }

    public var hasText: Bool { true }

    // Disable all iOS text transformations so terminal bytes arrive verbatim.
    public var autocorrectionType: UITextAutocorrectionType = .no
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var keyboardType: UIKeyboardType = .asciiCapable
    public var keyboardAppearance: UIKeyboardAppearance = .dark
    public var returnKeyType: UIReturnKeyType = .default

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, wantsFirstResponder, !isFirstResponder else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.window != nil,
                  self.wantsFirstResponder,
                  self.coordinator?.parent.isFirstResponder == true,
                  !self.isFirstResponder else { return }
            if !self.becomeFirstResponder() {
                self.coordinator?.updateFocusState(false)
            }
        }
    }

    public override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) {
            return UIPasteboard.general.hasStrings
        }
        return super.canPerformAction(action, withSender: sender)
    }

    public override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        coordinator?.handlePastedText(text)
    }

    @discardableResult
    public override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { coordinator?.updateFocusState(true) }
        return ok
    }

    @discardableResult
    public override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { coordinator?.updateFocusState(false) }
        return ok
    }

    public func insertText(_ text: String) {
        coordinator?.handleRawText(text)
    }

    public func deleteBackward() {
        coordinator?.handleSpecialKey(.backspace)
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            guard let key = press.key else { continue }
            let mods = key.modifierFlags
            let isCtrl = mods.contains(.control)
            let isAlt = mods.contains(.alternate)
            let isShift = mods.contains(.shift)

            // Route Cmd+V paste directly when on hardware keyboard; let other system Command shortcuts pass through.
            if mods.contains(.command) {
                if !isCtrl && !isAlt && key.keyCode == .keyboardV,
                   let text = UIPasteboard.general.string, !text.isEmpty {
                    coordinator?.handlePastedText(text)
                    handled = true
                }
                continue
            }

            switch key.keyCode {
            case .keyboardEscape:
                coordinator?.handleSpecialKey(.escape)
                handled = true
            case .keyboardTab:
                coordinator?.handleSpecialKey(
                    isShift ? .backTab : .tab,
                    hardwareCtrl: isCtrl,
                    hardwareAlt: isAlt
                )
                handled = true
            case .keyboardUpArrow:
                coordinator?.handleSpecialKey(.arrowUp, hardwareCtrl: isCtrl, hardwareAlt: isAlt, hardwareShift: isShift)
                handled = true
            case .keyboardDownArrow:
                coordinator?.handleSpecialKey(.arrowDown, hardwareCtrl: isCtrl, hardwareAlt: isAlt, hardwareShift: isShift)
                handled = true
            case .keyboardLeftArrow:
                coordinator?.handleSpecialKey(.arrowLeft, hardwareCtrl: isCtrl, hardwareAlt: isAlt, hardwareShift: isShift)
                handled = true
            case .keyboardRightArrow:
                coordinator?.handleSpecialKey(.arrowRight, hardwareCtrl: isCtrl, hardwareAlt: isAlt, hardwareShift: isShift)
                handled = true
            case .keyboardHome:
                coordinator?.handleSpecialKey(.home, hardwareCtrl: isCtrl, hardwareAlt: isAlt, hardwareShift: isShift)
                handled = true
            case .keyboardEnd:
                coordinator?.handleSpecialKey(.end, hardwareCtrl: isCtrl, hardwareAlt: isAlt, hardwareShift: isShift)
                handled = true
            case .keyboardPageUp:
                coordinator?.handleSpecialKey(.pageUp, hardwareCtrl: isCtrl, hardwareAlt: isAlt)
                handled = true
            case .keyboardPageDown:
                coordinator?.handleSpecialKey(.pageDown, hardwareCtrl: isCtrl, hardwareAlt: isAlt)
                handled = true
            case .keyboardDeleteForward:
                coordinator?.handleSpecialKey(.deleteForward, hardwareCtrl: isCtrl, hardwareAlt: isAlt)
                handled = true
            case .keyboardDeleteOrBackspace:
                coordinator?.handleSpecialKey(.backspace, hardwareCtrl: isCtrl, hardwareAlt: isAlt)
                handled = true
            case .keyboardReturnOrEnter, .keyboardReturn:
                coordinator?.handleSpecialKey(.enter, hardwareCtrl: isCtrl, hardwareAlt: isAlt)
                handled = true
            default:
                if isCtrl || isAlt {
                    let chars = key.charactersIgnoringModifiers
                    if !chars.isEmpty {
                        coordinator?.handleRawText(chars, hardwareCtrl: isCtrl, hardwareAlt: isAlt)
                        handled = true
                    }
                }
            }
        }

        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }
}
