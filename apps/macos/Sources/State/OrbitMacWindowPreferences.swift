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
        static let isOverviewPanelOpen = "orbit.macos.overviewPanelOpen"
        static let collapsedOverviewSections = "orbit.macos.collapsedOverviewSections"
        static let uiFontFamily = "orbit.macos.uiFontFamily"
        static let contentFontFamily = "orbit.macos.contentFontFamily"
        static let codeFontFamily = "orbit.macos.codeFontFamily"
        static let diffLayoutMode = "orbit.macos.diffLayoutMode"
        static let stepDisplayMode = "orbit.macos.stepDisplayMode"
        static let defaultUseWorktree = "orbit.macos.defaultUseWorktree"
        static let worktreeBranchPrefix = "orbit.macos.worktreeBranchPrefix"
        static let preferredExternalEditor = "orbit.macos.preferredExternalEditor"
        static let hasCompletedOnboarding = "orbit.macos.hasCompletedOnboarding"
        static let detachedTerminalSize = "orbit.macos.detachedTerminalSize"
        static let terminalFontSizeDelta = "orbit.macos.terminalFontSizeDelta"
        static let editorWordWrap = "orbit.macos.editorWordWrap"
        static let showHiddenWorkspaceFiles = "orbit.macos.showHiddenWorkspaceFiles"
        static let composerFooterMetrics = "orbit.macos.composerFooterMetrics"
        static let lastSelectedHostId = "orbit.macos.lastSelectedHostId"
        static let lastSelectedAgentId = "orbit.macos.lastSelectedAgentId"
    }

    public enum DiffLayoutMode: String, CaseIterable, Equatable, Sendable {
        case unified
        case split
    }

    public enum StepDisplayMode: String, CaseIterable, Equatable, Sendable {
        case alwaysCollapsed = "always_collapsed"
        case expandActive = "expand_active"
        case alwaysExpanded = "always_expanded"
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

    public var isOverviewPanelOpen: Bool {
        didSet { defaults.set(isOverviewPanelOpen, forKey: Keys.isOverviewPanelOpen) }
    }

    public var collapsedOverviewSections: Set<String> {
        didSet {
            defaults.set(Array(collapsedOverviewSections).sorted(), forKey: Keys.collapsedOverviewSections)
        }
    }

    public var fontFamilies: OrbitFontFamilySettings {
        didSet {
            defaults.set(fontFamilies.uiFontFamily, forKey: Keys.uiFontFamily)
            defaults.set(fontFamilies.contentFontFamily, forKey: Keys.contentFontFamily)
            defaults.set(fontFamilies.codeFontFamily, forKey: Keys.codeFontFamily)
        }
    }

    public var diffLayoutMode: DiffLayoutMode {
        didSet { defaults.set(diffLayoutMode.rawValue, forKey: Keys.diffLayoutMode) }
    }

    public var stepDisplayMode: StepDisplayMode {
        didSet { defaults.set(stepDisplayMode.rawValue, forKey: Keys.stepDisplayMode) }
    }

    public var defaultUseWorktree: Bool {
        didSet { defaults.set(defaultUseWorktree, forKey: Keys.defaultUseWorktree) }
    }

    public var worktreeBranchPrefix: String {
        didSet { defaults.set(worktreeBranchPrefix, forKey: Keys.worktreeBranchPrefix) }
    }

    public var preferredExternalEditor: String {
        didSet { defaults.set(preferredExternalEditor, forKey: Keys.preferredExternalEditor) }
    }

    public var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Keys.hasCompletedOnboarding) }
    }

    public var detachedTerminalSize: CGSize {
        didSet {
            let clamped = Self.clampDetachedTerminalSize(detachedTerminalSize)
            if clamped != detachedTerminalSize {
                detachedTerminalSize = clamped
                return
            }
            defaults.set("\(Int(clamped.width))x\(Int(clamped.height))", forKey: Keys.detachedTerminalSize)
        }
    }

    public var terminalFontSizeDelta: CGFloat {
        didSet {
            let clamped = min(max(terminalFontSizeDelta.isFinite ? terminalFontSizeDelta : 0, -4), 10)
            if clamped != terminalFontSizeDelta {
                terminalFontSizeDelta = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Keys.terminalFontSizeDelta)
        }
    }

    public var editorWordWrap: Bool {
        didSet { defaults.set(editorWordWrap, forKey: Keys.editorWordWrap) }
    }

    public var showHiddenWorkspaceFiles: Bool {
        didSet { defaults.set(showHiddenWorkspaceFiles, forKey: Keys.showHiddenWorkspaceFiles) }
    }

    public var composerFooterMetrics: OrbitComposerFooterMetricsPrefs {
        didSet {
            if let data = try? JSONEncoder().encode(composerFooterMetrics) {
                defaults.set(data, forKey: Keys.composerFooterMetrics)
            }
        }
    }

    public func resetComposerFooterMetrics() {
        composerFooterMetrics = .defaults
    }

    private static func clampDetachedTerminalSize(_ size: CGSize) -> CGSize {
        let width = size.width.isFinite ? size.width : 860
        let height = size.height.isFinite ? size.height : 540
        return CGSize(
            width: min(max(width, 460), 2000),
            height: min(max(height, 300), 1400)
        )
    }

    /// Monotonic signal incremented on every explicit zoom shortcut/menu action (including boundary hits).
    public private(set) var zoomHudNonce: UInt64 = 0
    public private(set) var zoomHudBoundaryHit: Int = 0 // -1 min, 0 normal, +1 max

    public func isOverviewSectionCollapsed(_ section: OrbitOverviewSectionID) -> Bool {
        isOverviewSectionCollapsed(key: section.rawValue)
    }

    public func toggleOverviewSection(_ section: OrbitOverviewSectionID) {
        toggleOverviewSection(key: section.rawValue)
    }

    public func isOverviewSectionCollapsed(key: String) -> Bool {
        collapsedOverviewSections.contains(key)
    }

    /// Last real (non-optimistic) conversation selected by the user, restored on relaunch.
    /// Intentionally `@ObservationIgnored` so switching conversations never invalidates preference observers.
    public var lastSelectedSession: OrbitSessionScopeKey? {
        guard let hostId = defaults.string(forKey: Keys.lastSelectedHostId)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let agentId = defaults.string(forKey: Keys.lastSelectedAgentId)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !hostId.isEmpty,
              !agentId.isEmpty,
              !agentId.hasPrefix("opt_") else {
            return nil
        }
        return OrbitSessionScopeKey(hostId: hostId, agentId: agentId)
    }

    public func saveLastSelectedSession(hostId: String, agentId: String) {
        let h = hostId.trimmingCharacters(in: .whitespacesAndNewlines)
        let a = agentId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, !a.isEmpty, !a.hasPrefix("opt_") else { return }
        if defaults.string(forKey: Keys.lastSelectedHostId) != h {
            defaults.set(h, forKey: Keys.lastSelectedHostId)
        }
        if defaults.string(forKey: Keys.lastSelectedAgentId) != a {
            defaults.set(a, forKey: Keys.lastSelectedAgentId)
        }
    }

    public func clearLastSelectedSession() {
        defaults.removeObject(forKey: Keys.lastSelectedHostId)
        defaults.removeObject(forKey: Keys.lastSelectedAgentId)
    }

    public func toggleOverviewSection(key: String) {
        if collapsedOverviewSections.contains(key) {
            collapsedOverviewSections.remove(key)
        } else {
            collapsedOverviewSections.insert(key)
        }
    }

    /// Bumped whenever `NSApp.effectiveAppearance` changes so `.system` Dark/Light toggles
    /// immediately trigger `@Observable` CoreText redraws in `OrbitStageDocumentView`.
    public private(set) var systemAppearanceEpoch: UInt64 = 0

    public func notifySystemAppearanceChanged() {
        guard appearanceMode == .system else { return }
        systemAppearanceEpoch &+= 1
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let storedMode = defaults.string(forKey: Keys.appearanceMode) ?? OrbitAppearanceMode.system.rawValue
        self.appearanceMode = OrbitAppearanceMode.fromStorage(storedMode)

        let storedReading = defaults.double(forKey: Keys.readingFontSize)
        self.readingFontSize = (storedReading > 0 && storedReading.isFinite)
            ? min(max(CGFloat(storedReading), OrbitPlatformDensity.minReadingFontSize), OrbitPlatformDensity.maxReadingFontSize)
            : OrbitPlatformDensity.macOSPointerDefault.readingFontSize

        let storedCode = defaults.double(forKey: Keys.codeFontSize)
        self.codeFontSize = (storedCode > 0 && storedCode.isFinite)
            ? min(max(CGFloat(storedCode), OrbitPlatformDensity.minCodeFontSize), OrbitPlatformDensity.maxCodeFontSize)
            : OrbitPlatformDensity.macOSPointerDefault.codeFontSize

        let storedScale = defaults.double(forKey: Keys.uiScale)
        self.uiScale = (storedScale > 0 && storedScale.isFinite)
            ? min(max(CGFloat(storedScale), OrbitPlatformDensity.minUIScale), OrbitPlatformDensity.maxUIScale)
            : OrbitPlatformDensity.macOSPointerDefault.uiScale

        self.closeToTray = defaults.object(forKey: Keys.closeToTray) as? Bool ?? true
        self.sendOnEnter = defaults.object(forKey: Keys.sendOnEnter) as? Bool ?? true
        let storedHotkey = defaults.string(forKey: Keys.globalHotkeyPreset) ?? OrbitGlobalHotkeyPreset.controlOptionSpace.rawValue
        self.globalHotkeyPreset = OrbitGlobalHotkeyPreset(rawValue: storedHotkey) ?? .controlOptionSpace
        self.showMenuBarItem = defaults.object(forKey: Keys.showMenuBarItem) as? Bool ?? true
        self.isOverviewPanelOpen = defaults.object(forKey: Keys.isOverviewPanelOpen) as? Bool ?? true
        if let storedCollapsed = defaults.stringArray(forKey: Keys.collapsedOverviewSections) {
            self.collapsedOverviewSections = Set(storedCollapsed)
        } else {
            self.collapsedOverviewSections = Set(OrbitOverviewSectionID.defaultCollapsed.map(\.rawValue))
        }
        self.fontFamilies = OrbitFontFamilySettings(
            uiFontFamily: defaults.string(forKey: Keys.uiFontFamily),
            contentFontFamily: defaults.string(forKey: Keys.contentFontFamily),
            codeFontFamily: defaults.string(forKey: Keys.codeFontFamily)
        )
        self.diffLayoutMode = DiffLayoutMode(rawValue: defaults.string(forKey: Keys.diffLayoutMode) ?? "") ?? .unified
        self.stepDisplayMode = StepDisplayMode(rawValue: defaults.string(forKey: Keys.stepDisplayMode) ?? "") ?? .expandActive
        self.defaultUseWorktree = defaults.object(forKey: Keys.defaultUseWorktree) as? Bool ?? false
        self.worktreeBranchPrefix = defaults.string(forKey: Keys.worktreeBranchPrefix) ?? "auto"
        self.preferredExternalEditor = defaults.string(forKey: Keys.preferredExternalEditor) ?? ""
        self.hasCompletedOnboarding = defaults.object(forKey: Keys.hasCompletedOnboarding) as? Bool ?? false
        if let rawSize = defaults.string(forKey: Keys.detachedTerminalSize) {
            let parts = rawSize.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 {
                self.detachedTerminalSize = Self.clampDetachedTerminalSize(
                    CGSize(width: parts[0], height: parts[1])
                )
            } else {
                self.detachedTerminalSize = CGSize(width: 860, height: 540)
            }
        } else {
            self.detachedTerminalSize = CGSize(width: 860, height: 540)
        }
        let storedTermDelta = defaults.object(forKey: Keys.terminalFontSizeDelta) as? Double ?? 0
        self.terminalFontSizeDelta = min(max(CGFloat(storedTermDelta.isFinite ? storedTermDelta : 0), -4), 10)
        self.editorWordWrap = defaults.object(forKey: Keys.editorWordWrap) as? Bool ?? false
        self.showHiddenWorkspaceFiles = defaults.object(forKey: Keys.showHiddenWorkspaceFiles) as? Bool ?? false
        if let rawMetrics = defaults.data(forKey: Keys.composerFooterMetrics),
           let decoded = try? JSONDecoder().decode(OrbitComposerFooterMetricsPrefs.self, from: rawMetrics) {
            self.composerFooterMetrics = decoded
        } else {
            self.composerFooterMetrics = .defaults
        }
    }

    public var density: OrbitPlatformDensity {
        OrbitPlatformDensity.macOSPointerDefault.withOverrides(
            readingFontSize: readingFontSize,
            codeFontSize: codeFontSize,
            uiScale: uiScale,
            fontFamilies: fontFamilies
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
            _ = systemAppearanceEpoch
            let match = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            return match == .darkAqua
        }
    }

    public var effectivePalette: OrbitPalette {
        effectiveIsDark ? .raycastObsidian : .light
    }

    public var canZoomIn: Bool {
        uiScale < OrbitPlatformDensity.maxUIScale - 0.001
    }

    public var canZoomOut: Bool {
        uiScale > OrbitPlatformDensity.minUIScale + 0.001
    }

    public var isDefaultZoom: Bool {
        abs(uiScale - 1.0) < 0.001
    }

    public func adjustZoom(by delta: CGFloat) {
        let target = ((uiScale + delta) * 10).rounded() / 10
        if delta > 0 && target > OrbitPlatformDensity.maxUIScale {
            zoomHudBoundaryHit = 1
        } else if delta < 0 && target < OrbitPlatformDensity.minUIScale {
            zoomHudBoundaryHit = -1
        } else {
            zoomHudBoundaryHit = 0
        }
        uiScale = target
        zoomHudNonce &+= 1
    }

    public func resetZoom() {
        zoomHudBoundaryHit = 0
        uiScale = 1.0
        zoomHudNonce &+= 1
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
