import AppKit
import Foundation
import Observation
import SwiftUI

/// Native macOS window, theme, and orthogonal typography preferences (`OrbitPlatformDensity`).
/// Dark mode defaults to `OrbitPalette.raycastObsidian` (`#0B0C10` / `#121318` / `#17181E`) with
/// crisp retina specular hairlines; light mode uses Alabaster Paper (`#FCFCFE`).
@MainActor
@Observable
public final class OrbitMacWindowPreferences {
    private enum Keys {
        static let appearanceMode = "orbit.macos.appearanceMode"
        static let readingFontSize = "orbit.macos.readingFontSize"
        static let codeFontSize = "orbit.macos.codeFontSize"
        static let uiScale = "orbit.macos.uiScale"
        static let closeToTray = "orbit.macos.closeToTray"
        static let sendOnEnter = "orbit.macos.sendOnEnter"
        static let globalHotkeyPreset = "orbit.macos.globalHotkeyPreset"
        static let showMenuBarItem = "orbit.macos.showMenuBarItem"
    }

    @ObservationIgnored
    private let defaults: UserDefaults

    public var appearanceMode: OrbitAppearanceMode {
        didSet {
            defaults.set(appearanceMode.rawValue, forKey: Keys.appearanceMode)
            applyToApp()
        }
    }

    public var readingFontSize: CGFloat {
        didSet {
            let clamped = min(max(readingFontSize, OrbitPlatformDensity.minReadingFontSize), OrbitPlatformDensity.maxReadingFontSize)
            if clamped != readingFontSize {
                readingFontSize = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Keys.readingFontSize)
        }
    }

    public var codeFontSize: CGFloat {
        didSet {
            let clamped = min(max(codeFontSize, OrbitPlatformDensity.minCodeFontSize), OrbitPlatformDensity.maxCodeFontSize)
            if clamped != codeFontSize {
                codeFontSize = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Keys.codeFontSize)
        }
    }

    public var uiScale: CGFloat {
        didSet {
            let clamped = min(max(uiScale, OrbitPlatformDensity.minUIScale), OrbitPlatformDensity.maxUIScale)
            if clamped != uiScale {
                uiScale = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Keys.uiScale)
        }
    }

    public var closeToTray: Bool {
        didSet { defaults.set(closeToTray, forKey: Keys.closeToTray) }
    }

    public var sendOnEnter: Bool {
        didSet { defaults.set(sendOnEnter, forKey: Keys.sendOnEnter) }
    }

    public var globalHotkeyPreset: OrbitGlobalHotkeyPreset {
        didSet { defaults.set(globalHotkeyPreset.rawValue, forKey: Keys.globalHotkeyPreset) }
    }

    public var showMenuBarItem: Bool {
        didSet { defaults.set(showMenuBarItem, forKey: Keys.showMenuBarItem) }
    }

    /// Bumped whenever `NSApp.effectiveAppearance` changes so `.system` Dark/Light toggles
    /// immediately trigger `@Observable` CoreText redraws in `OrbitStageDocumentView`.
    public private(set) var systemAppearanceEpoch: UInt64 = 0

    public func notifySystemAppearanceChanged() {
        systemAppearanceEpoch &+= 1
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedMode = defaults.string(forKey: Keys.appearanceMode) ?? OrbitAppearanceMode.system.rawValue
        self.appearanceMode = OrbitAppearanceMode.fromStorage(storedMode)

        let storedReading = defaults.double(forKey: Keys.readingFontSize)
        self.readingFontSize = storedReading > 0
            ? CGFloat(storedReading)
            : OrbitPlatformDensity.macOSPointerDefault.readingFontSize

        let storedCode = defaults.double(forKey: Keys.codeFontSize)
        self.codeFontSize = storedCode > 0
            ? CGFloat(storedCode)
            : OrbitPlatformDensity.macOSPointerDefault.codeFontSize

        let storedScale = defaults.double(forKey: Keys.uiScale)
        self.uiScale = storedScale > 0
            ? CGFloat(storedScale)
            : OrbitPlatformDensity.macOSPointerDefault.uiScale

        self.closeToTray = defaults.object(forKey: Keys.closeToTray) as? Bool ?? true
        self.sendOnEnter = defaults.object(forKey: Keys.sendOnEnter) as? Bool ?? true
        let storedHotkey = defaults.string(forKey: Keys.globalHotkeyPreset) ?? OrbitGlobalHotkeyPreset.controlOptionSpace.rawValue
        self.globalHotkeyPreset = OrbitGlobalHotkeyPreset(rawValue: storedHotkey) ?? .controlOptionSpace
        self.showMenuBarItem = defaults.object(forKey: Keys.showMenuBarItem) as? Bool ?? true
    }

    public var density: OrbitPlatformDensity {
        OrbitPlatformDensity.macOSPointerDefault.withOverrides(
            readingFontSize: readingFontSize,
            codeFontSize: codeFontSize,
            uiScale: uiScale
        )
    }

    public func resolvedPalette(for colorScheme: ColorScheme) -> OrbitPalette {
        switch appearanceMode {
        case .light:
            return .light
        case .dark:
            return .raycastObsidian
        case .system:
            return colorScheme == .dark ? .raycastObsidian : .light
        }
    }

    public var effectiveIsDark: Bool {
        switch appearanceMode {
        case .light:
            return false
        case .dark:
            return true
        case .system:
            let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua
        }
    }

    public var effectivePalette: OrbitPalette {
        effectiveIsDark ? .raycastObsidian : .light
    }

    public func adjustZoom(by delta: CGFloat) {
        uiScale = ((uiScale + delta) * 10).rounded() / 10
    }

    public func resetZoom() {
        uiScale = 1.0
    }

    private func applyToApp() {
        guard let app = NSApp else { return }
        switch appearanceMode {
        case .system:
            app.appearance = nil
        case .light:
            app.appearance = NSAppearance(named: .aqua)
        case .dark:
            app.appearance = NSAppearance(named: .darkAqua)
        }
    }
}
