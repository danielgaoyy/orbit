import AppKit
import Carbon
import Foundation
import Observation

// MARK: - Global Hotkey Controller (`⌃⌥Space` default, Carbon RegisterEventHotKey, `-9868` conflict detection)

public enum OrbitGlobalHotkeyPreset: String, CaseIterable, Identifiable, Sendable {
    case controlOptionSpace
    case optionSpace
    case commandShiftSpace
    case controlShiftSpace
    case disabled

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .controlOptionSpace: return "⌃⌥Space"
        case .optionSpace: return "⌥Space"
        case .commandShiftSpace: return "⌘⇧Space"
        case .controlShiftSpace: return "⌃⇧Space"
        case .disabled: return OrbitL10n.tr("Disabled")
        }
    }

    public var keyCode: UInt32 {
        UInt32(kVK_Space)
    }

    public var carbonModifiers: UInt32 {
        switch self {
        case .controlOptionSpace:
            return UInt32(controlKey | optionKey)
        case .optionSpace:
            return UInt32(optionKey)
        case .commandShiftSpace:
            return UInt32(cmdKey | shiftKey)
        case .controlShiftSpace:
            return UInt32(controlKey | shiftKey)
        case .disabled:
            return 0
        }
    }

    public var menuKeyEquivalent: String {
        switch self {
        case .disabled, .optionSpace:
            // Never bind plain `⌥Space` as an NSMenu keyEquivalent where it hijacks non-breaking space typing.
            return ""
        case .controlOptionSpace, .commandShiftSpace, .controlShiftSpace:
            return " "
        }
    }

    public var menuModifierMask: NSEvent.ModifierFlags {
        switch self {
        case .controlOptionSpace:
            return [.control, .option]
        case .commandShiftSpace:
            return [.command, .shift]
        case .controlShiftSpace:
            return [.control, .shift]
        case .optionSpace, .disabled:
            return []
        }
    }
}

public enum OrbitGlobalHotkeyStatus: Equatable, Sendable {
    case disabled
    case registered(String)
    case conflict(osStatus: Int32)
    case failed(osStatus: Int32)

    public var summaryText: String {
        switch self {
        case .disabled:
            return OrbitL10n.tr("Disabled")
        case let .registered(label):
            return "\(OrbitL10n.tr("Active")) (\(label))"
        case .conflict:
            return OrbitL10n.tr("Shortcut conflict (-9868) — choose another hotkey")
        case let .failed(code):
            return "\(OrbitL10n.tr("Registration failed")) (\(code))"
        }
    }
}

/// Manages macOS-wide global shortcut registration via Carbon `RegisterEventHotKey` without
/// requiring Accessibility permissions. Detects `-9868` (`eventHotKeyExistsErr`) conflicts cleanly.
@MainActor
@Observable
public final class OrbitMacGlobalHotkeyController {
    private static let hotkeySignature: OSType = 0x4F524254 // 'ORBT'
    private static let hotkeyIDValue: UInt32 = 1
    fileprivate static weak var activeController: OrbitMacGlobalHotkeyController?

    public private(set) var status: OrbitGlobalHotkeyStatus = .disabled
    public private(set) var activePreset: OrbitGlobalHotkeyPreset = .disabled

    @ObservationIgnored
    private var hotKeyRef: EventHotKeyRef?
    @ObservationIgnored
    private var eventHandlerRef: EventHandlerRef?
    @ObservationIgnored
    private var onTrigger: (() -> Void)?

    public init() {}

    private struct CarbonCleanupRefs: @unchecked Sendable {
        let hotKey: EventHotKeyRef?
        let handler: EventHandlerRef?

        func releaseOnMain() {
            if let hotKey {
                UnregisterEventHotKey(hotKey)
            }
            if let handler {
                RemoveEventHandler(handler)
            }
        }
    }

    deinit {
        let refs = CarbonCleanupRefs(hotKey: hotKeyRef, handler: eventHandlerRef)
        guard refs.hotKey != nil || refs.handler != nil else { return }
        if Thread.isMainThread {
            refs.releaseOnMain()
        } else {
            DispatchQueue.main.async {
                refs.releaseOnMain()
            }
        }
    }

    public func register(preset: OrbitGlobalHotkeyPreset, onTrigger: @escaping () -> Void) {
        unregister()
        self.onTrigger = onTrigger
        self.activePreset = preset

        guard preset != .disabled else {
            status = .disabled
            return
        }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        Self.activeController = self
        var handler: EventHandlerRef?
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            orbitCarbonHotKeyCallback,
            1,
            &eventSpec,
            nil,
            &handler
        )
        guard installStatus == noErr, let installedHandler = handler else {
            Self.activeController = nil
            status = .failed(osStatus: installStatus)
            return
        }
        eventHandlerRef = installedHandler

        let hotKeyID = EventHotKeyID(signature: Self.hotkeySignature, id: Self.hotkeyIDValue)
        var ref: EventHotKeyRef?
        let regStatus = RegisterEventHotKey(
            preset.keyCode,
            preset.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        if regStatus == noErr, let registeredRef = ref {
            hotKeyRef = registeredRef
            status = .registered(preset.label)
        } else {
            RemoveEventHandler(installedHandler)
            eventHandlerRef = nil
            Self.activeController = nil
            if regStatus == Int32(eventHotKeyExistsErr) {
                status = .conflict(osStatus: regStatus)
            } else {
                status = .failed(osStatus: regStatus)
            }
        }
    }

    public func unregister() {
        if Self.activeController === self {
            Self.activeController = nil
        }
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        status = .disabled
    }

    /// Returns `true` when the user has 2 or more keyboard / CJK IME input sources enabled in macOS.
    public static func hasMultipleEnabledKeyboardInputSources() -> Bool {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsEnabled: kCFBooleanTrue as Any,
            kTISPropertyInputSourceIsSelectCapable: kCFBooleanTrue as Any,
        ]
        guard let list = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
            return false
        }
        return list.count > 1
    }

    /// Returns `true` when macOS `com.apple.symbolichotkeys` enables input-source switching (`60` / `61`)
    /// alongside multiple active keyboard/IME input sources (`⌃Space` / `⌃⌥Space`).
    public static func systemCapturesControlSpaceInputSwitch() -> Bool {
        guard hasMultipleEnabledKeyboardInputSources() else { return false }
        guard let symDomain = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys"),
              let hotkeys = symDomain["AppleSymbolicHotKeys"] as? [String: Any] else {
            // macOS enables 60/61 by default once a second CJK input source is added.
            return true
        }
        for key in ["60", "61"] {
            if let entry = hotkeys[key] as? [String: Any],
               let enabled = entry["enabled"] as? Bool,
               enabled {
                return true
            }
        }
        return false
    }

    /// Registers `preset`, automatically guiding first-launch CJK multi-IME setups (or `-9868` Carbon
    /// conflicts on `.controlOptionSpace`) to conflict-free `.optionSpace` or `.commandShiftSpace`.
    @discardableResult
    public func registerWithInputMethodFallback(
        preset: OrbitGlobalHotkeyPreset,
        hasUserCustomizedPreset: Bool,
        onTrigger: @escaping () -> Void
    ) -> OrbitGlobalHotkeyPreset {
        if !hasUserCustomizedPreset,
           preset == .controlOptionSpace,
           Self.systemCapturesControlSpaceInputSwitch() {
            for candidate in [OrbitGlobalHotkeyPreset.optionSpace, .commandShiftSpace] {
                register(preset: candidate, onTrigger: onTrigger)
                if case .registered = status {
                    return candidate
                }
            }
        }

        register(preset: preset, onTrigger: onTrigger)
        if !hasUserCustomizedPreset,
           preset == .controlOptionSpace,
           case .conflict = status {
            for candidate in [OrbitGlobalHotkeyPreset.optionSpace, .commandShiftSpace] {
                register(preset: candidate, onTrigger: onTrigger)
                if case .registered = status {
                    return candidate
                }
            }
        }
        return activePreset
    }

    fileprivate func handleCarbonTrigger() {
        onTrigger?()
    }
}

private func orbitCarbonHotKeyCallback(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == 0x4F524254,
          hotKeyID.id == 1 else {
        return OSStatus(eventNotHandledErr)
    }
    Task { @MainActor in
        OrbitMacGlobalHotkeyController.activeController?.handleCarbonTrigger()
    }
    return noErr
}
