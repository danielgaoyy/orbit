import AppKit
import SwiftUI

@MainActor
final class OrbitMacAppDelegate: NSObject, NSApplicationDelegate {
    let preferences = OrbitMacWindowPreferences()
    let appStore = OrbitMacAppStore()

    private var mainWindowControllers: [MainWorkspaceWindowController] = []
    private var settingsWindowController: OrbitMacSettingsWindowController?
    private var mediaPreviewWindowController: OrbitMacMediaPreviewWindowController?
    private var commandPalettePanel: OrbitMacCommandPalettePanel?
    private var appearanceObservation: NSKeyValueObservation?

    private var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        applyConfiguredAppearance()
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.preferences.notifySystemAppearanceChanged()
            }
        }
        NSApp.mainMenu = OrbitMacMainMenu.build(delegate: self)

        if isRunningUnitTests {
            return
        }

        appStore.onPresentMediaPreview = { [weak self] item in
            self?.presentMediaPreview(item: item)
        }

        // Open primary window immediately (0ms blank-screen wait) while Rust core hydrates off-main.
        openNewWorkspaceWindow(nil)

        Task { @MainActor [weak self] in
            await self?.appStore.bootstrap()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let existing = mainWindowControllers.first {
                existing.showWindow(self)
                existing.window?.makeKeyAndOrderFront(self)
            } else {
                openNewWorkspaceWindow(nil)
            }
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !preferences.closeToTray
    }

    func applicationWillTerminate(_ notification: Notification) {
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        appStore.shutdown()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "orbit" {
            appStore.handleDeepLink(url)
        }
    }

    // MARK: - Window & Panel Actions

    @objc func openNewWorkspaceWindow(_ sender: Any?) {
        let isPrimary = mainWindowControllers.isEmpty
        let controller = MainWorkspaceWindowController(
            store: appStore,
            preferences: preferences,
            isPrimaryWindow: isPrimary,
            onOpenCommandPalette: { [weak self] in self?.toggleCommandPalette(nil) },
            onOpenSettings: { [weak self] in self?.openSettingsWindow(nil) }
        )
        mainWindowControllers.append(controller)
        controller.onWindowWillClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.mainWindowControllers.removeAll { $0 === controller }
        }
        controller.showWindow(self)
        controller.window?.makeKeyAndOrderFront(self)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openSettingsWindow(_ sender: Any?) {
        if let existing = settingsWindowController {
            existing.showWindow(self)
            existing.window?.makeKeyAndOrderFront(self)
            return
        }
        let controller = OrbitMacSettingsWindowController(store: appStore, preferences: preferences)
        settingsWindowController = controller
        controller.showWindow(self)
        controller.window?.makeKeyAndOrderFront(self)
    }

    @objc func checkForUpdatesAction(_ sender: Any?) {
        appStore.updater.checkForUpdates()
        if case let .unavailable(detail) = appStore.updater.status {
            appStore.showToast(detail)
        }
    }

    private func presentMediaPreview(item: OrbitMacMediaPreviewItem) {
        let controller = mediaPreviewWindowController ?? OrbitMacMediaPreviewWindowController(
            preferences: preferences,
            onSaveItem: { [weak self] mediaItem, destURL in
                self?.appStore.saveMediaItem(mediaItem, to: destURL)
            }
        )
        mediaPreviewWindowController = controller
        controller.present(item: item)
    }

    @objc func toggleCommandPalette(_ sender: Any?) {
        if let panel = commandPalettePanel, panel.isVisible {
            panel.orderOut(nil)
            return
        }
        let panel = commandPalettePanel ?? OrbitMacCommandPalettePanel(
            store: appStore,
            preferences: preferences,
            onAction: { [weak self] action in
                self?.handlePaletteAction(action)
            }
        )
        commandPalettePanel = panel
        panel.presentCentered()
    }

    @objc func startNewSessionAction(_ sender: Any?) {
        appStore.startNewSessionDraft()
        activeWorkspaceController?.focusComposer()
    }

    @objc func toggleSidebarAction(_ sender: Any?) {
        activeWorkspaceController?.toggleSidebar()
    }

    @objc func toggleInspectorAction(_ sender: Any?) {
        activeWorkspaceController?.toggleInspector()
    }

    @objc func openTerminalTabAction(_ sender: Any?) {
        appStore.openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
    }

    @objc func reopenClosedSidePanelTabAction(_ sender: Any?) {
        if appStore.sidePanel.reopenLastClosedTab() != nil {
            if !appStore.sidePanel.isOpen, let scope = appStore.activeScope {
                appStore.sidePanel.setOpen(true, in: scope)
            }
        }
    }

    @objc func focusStageFindAction(_ sender: Any?) {
        activeWorkspaceController?.performStageFind()
    }

    @objc func focusSidebarSearchAction(_ sender: Any?) {
        activeWorkspaceController?.focusSidebarSearch()
    }

    @objc func zoomInAction(_ sender: Any?) {
        preferences.adjustZoom(by: 0.1)
    }

    @objc func zoomOutAction(_ sender: Any?) {
        preferences.adjustZoom(by: -0.1)
    }

    @objc func resetZoomAction(_ sender: Any?) {
        preferences.resetZoom()
    }

    @objc func refreshFleetAction(_ sender: Any?) {
        Task { @MainActor in
            await appStore.refreshFleetAndActiveStage()
        }
    }

    func applyConfiguredAppearance() {
        switch preferences.appearanceMode {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private var activeWorkspaceController: MainWorkspaceWindowController? {
        // Check `keyWindow` first, then `mainWindow` (so floating Command Palette targets the active window!).
        if let keyWindow = NSApp.keyWindow,
           let matched = mainWindowControllers.first(where: { $0.window === keyWindow }) {
            return matched
        }
        if let mainWindow = NSApp.mainWindow,
           let matched = mainWindowControllers.first(where: { $0.window === mainWindow }) {
            return matched
        }
        return mainWindowControllers.first
    }

    private func handlePaletteAction(_ action: OrbitMacPaletteAction) {
        commandPalettePanel?.orderOut(nil)
        switch action {
        case .newSession:
            startNewSessionAction(nil)
        case .toggleSidebar:
            toggleSidebarAction(nil)
        case .toggleInspector:
            toggleInspectorAction(nil)
        case .openSettings:
            openSettingsWindow(nil)
        case .refreshFleet:
            refreshFleetAction(nil)
        case let .selectSession(hostId, agentId):
            appStore.selectSession(hostId: hostId, agentId: agentId)
        case let .selectHost(hostId):
            appStore.selectHost(hostId)
        }
    }
}
