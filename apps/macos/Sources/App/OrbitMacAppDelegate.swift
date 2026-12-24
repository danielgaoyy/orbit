import AppKit
import Network
import Observation
import SwiftUI

@MainActor
final class OrbitMacAppDelegate: NSObject, NSApplicationDelegate {
    let preferences = OrbitMacWindowPreferences()
    let appStore = OrbitMacAppStore()
    let hotkeyController = OrbitMacGlobalHotkeyController()
    let notificationController = OrbitMacNotificationController()

    var mainWindowControllers: [MainWorkspaceWindowController] = []
    var settingsWindowController: OrbitMacSettingsWindowController?
    var mediaPreviewWindowController: OrbitMacMediaPreviewWindowController?
    var commandPalettePanel: OrbitMacCommandPalettePanel?
    var quickOpenPanel: OrbitMacQuickOpenPanel?
    var quickPromptPanel: OrbitMacQuickPromptPanel?
    var menuBarController: OrbitMacMenuBarController?
    var shortcutController: OrbitMacShortcutController?

    private var appearanceObservation: NSKeyValueObservation?
    private var networkMonitor: NWPathMonitor?
    private let networkMonitorQueue = DispatchQueue(label: "dev.orbit.macos.network-monitor", qos: .utility)
    private var lastNetworkOffline: Bool?
    private let notificationObservers = OrbitNotificationObserverHolder()
    var isObservingShortcuts = false
    var activeApprovalShortcutIndex: Int = 0
    var lastApprovalShortcutScope: OrbitSessionScopeKey?
    var lastApprovalShortcutCount: Int = 0
    var lastAppliedDockBadgeCount: Int = -1
    var nextWindowCascadePoint: NSPoint = .zero
    private var hasRunPostBootTasks = false

    private var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        appStore.windowPreferences = preferences
        applyConfiguredAppearance()

        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.preferences.notifySystemAppearanceChanged()
            }
        }

        OrbitMacMainMenu.install(delegate: self)
        installLocalizationObserver()

        if isRunningUnitTests {
            return
        }

        // Calibrate NSScrollView line-scroll steps (40pt matching WebKit/Tauri) and eliminate
        // nested horizontal ScrollView axis-lock stalls across all Orbit windows.
        OrbitMacScrollPhysicsController.shared.start()
        // Dismiss Settings & business modal sheets cleanly when clicking the dimmed parent backdrop.
        OrbitSheetBackdropDismissMonitor.shared.start()

        // Wire store -> shell, updater SSH fallback, self-update termination & interactive safety-gated notifications.
        appStore.updater.desktopCoreProvider = { [weak self] in
            self?.appStore.desktopBridge
        }
        appStore.updater.terminateForUpdateHandler = { [weak self] in
            self?.terminateForSelfUpdate()
        }
        appStore.onPresentMediaPreview = { [weak self] item in
            self?.presentMediaPreview(item: item)
        }
        appStore.onOpenSettingsRequested = { [weak self] section in
            self?.openSettingsWindow(section: section)
        }
        OrbitBrowserPopoutWindowController.shared.onDockBack = { [weak self] urlString, title, hostId in
            guard let self else { return }
            self.appStore.openInspectorTab(
                .browser,
                title: title,
                targetId: urlString,
                explicitHostId: hostId
            )
            self.bringWorkspaceToFront()
        }
        notificationController.onResolvePermissionWithDecision = { [weak self] hostId, agentId, requestId, decision in
            self?.appStore.resolveApproval(
                hostId: hostId,
                agentId: agentId,
                requestId: requestId,
                decision: decision
            )
        }
        notificationController.onOpenSessionRequested = { [weak self] hostId, agentId in
            self?.appStore.selectSession(hostId: hostId, agentId: agentId)
            self?.bringWorkspaceToFront()
        }
        notificationController.activeVisibleSessionProvider = { [weak self] in
            guard let self,
                  self.appStore.workspacePanel == .conversation,
                  !self.appStore.isDraftNewSession,
                  let scope = self.appStore.activeScope,
                  let keyWin = NSApp.keyWindow,
                  !(keyWin is NSPanel),
                  keyWin.isVisible,
                  !keyWin.isMiniaturized,
                  keyWin.occlusionState.contains(.visible),
                  keyWin.attachedSheet == nil,
                  keyWin.sheetParent == nil,
                  let controller = self.mainWindowControllers.first(where: { $0.window === keyWin }),
                  !controller.isMediaLightboxPresented else {
                return nil
            }
            return (scope.hostId, scope.agentId)
        }
        notificationController.configure(
            onApprovalDecision: { [weak self] hostId, agentId, requestId, decision in
                self?.appStore.resolveApproval(
                    hostId: hostId,
                    agentId: agentId,
                    requestId: requestId,
                    decision: decision
                )
            },
            onOpenSession: { [weak self] hostId, agentId in
                self?.appStore.selectSession(hostId: hostId, agentId: agentId)
                self?.bringWorkspaceToFront()
            }
        )
        appStore.onNotificationEvent = { [weak self] payload in
            guard let self else { return }
            let wasTrackingDelivered = self.notificationController.hasDeliveredApprovals
            self.notificationController.deliver(
                payload,
                preferences: self.appStore.notifications.preferences
            )
            if !wasTrackingDelivered,
               self.notificationController.hasDeliveredApprovals,
               self.isObservingShortcuts {
                self.observeApprovalsAndDockBadge()
            }
        }

        // Phase 4/5: Migrate any legacy Tauri LaunchAgent plist cleanly to SMAppService.mainApp
        // strictly on signed GA (`dev.orbit.desktop`) builds—never disturb Tauri during Beta or Debug previews.
        #if !DEBUG
        if Bundle.main.bundleIdentifier == "dev.orbit.desktop" {
            Task.detached(priority: .utility) {
                _ = OrbitMacLaunchAtLoginService.migrateLegacyTauriAutostartIfNeeded()
            }
        }
        #endif

        // Lifecycle & connectivity hooks (SHL-03): sleep/wake, foreground/background, NWPathMonitor.
        installLifecycleAndNetworkObservers()

        // 26-action customizable shortcut router + ⌘1–⌘9 thread jump + ⌘Z archive undo fallback.
        installShortcutControllers()
        isObservingShortcuts = true
        observeShortcutRevision()
        observeApprovalsAndDockBadge()

        applyGlobalHotkeyPreset(preferences.globalHotkeyPreset)
        if preferences.showMenuBarItem {
            installMenuBarHUD()
        }

        // Open primary window immediately (0ms blank-screen wait) while Rust core hydrates off-main.
        openNewWorkspaceWindow(nil)

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.appStore.bootstrap()
            self.runPostBootTasksIfNeeded()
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
        isObservingShortcuts = false
        OrbitMacAppVisibilityState.shared.removeListener(self)
        OrbitMacScrollPhysicsController.shared.stop()
        shortcutController?.uninstall()
        shortcutController = nil
        appStore.updater.stopAmbientUpdatePolling()
        networkMonitor?.cancel()
        networkMonitor = nil
        notificationObservers.invalidate()
        hotkeyController.unregister()
        menuBarController?.teardown()
        NSApp.dockTile.badgeLabel = nil
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        OrbitMacLogger.shared.flush()
        appStore.shutdown()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "orbit" {
            appStore.handleDeepLink(url)
        }
    }

    // MARK: - Lifecycle, Connectivity & Live Menu Rebuild

    private func installLocalizationObserver() {
        notificationObservers.observe(
            name: OrbitLocalizationState.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                OrbitMacMainMenu.install(delegate: self)
                OrbitMacMainMenu.syncQuickDispatchShortcut(
                    in: NSApp.mainMenu,
                    preset: self.preferences.globalHotkeyPreset
                )
            }
        }
    }

    private func installLifecycleAndNetworkObservers() {
        notificationObservers.observe(
            name: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appStore.handleAppForeground()
            }
        }
        // Only enter Rust background mode when Orbit is truly hidden, minimized, closed to tray,
        // or completely occluded (never on `didResignActive` while still visible side-by-side or
        // on a second monitor, matching Tauri Desktop's `document.visibilityState` contract).
        OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] isVisible in
            self?.appStore.handleAppVisibilityChanged(isVisible: isVisible)
        }
        notificationObservers.observe(
            center: NSWorkspace.shared.notificationCenter,
            name: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appStore.handleAppForeground()
            }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isOffline = path.status != .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.lastNetworkOffline != isOffline {
                    self.lastNetworkOffline = isOffline
                    self.appStore.handleNetworkChanged(isOffline: isOffline)
                }
            }
        }
        monitor.start(queue: networkMonitorQueue)
        networkMonitor = monitor
    }

    private func runPostBootTasksIfNeeded() {
        guard !isRunningUnitTests, !hasRunPostBootTasks, appStore.bootState == .ready else { return }
        hasRunPostBootTasks = true

        if !preferences.hasCompletedOnboarding {
            appStore.ui.isOnboardingPresented = true
        }
        reconcilePreviousSelfUpdateIfNeeded()
        appStore.updater.checkForUpdatesQuietly()
        appStore.updater.startAmbientUpdatePolling()
    }

    private func reconcilePreviousSelfUpdateIfNeeded() {
        let currentVersion = appStore.updater.currentVersion
        let bundleId = Bundle.main.bundleIdentifier
        Task.detached(priority: .utility) {
            let outcome = OrbitMacSelfUpdateInstaller.reconcileStartupUpdateState(
                currentVersion: currentVersion,
                stateFileURL: OrbitMacSelfUpdateInstaller.defaultStateFileURL(bundleIdentifier: bundleId)
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                switch outcome {
                case .none:
                    break
                case let .completed(version):
                    OrbitMacLogger.shared.log(
                        category: "updater",
                        level: .info,
                        message: "Completed self-update to Orbit v\(version)"
                    )
                    self.appStore.showToast(
                        OrbitL10n.fmt("Updated Orbit to v%@", version),
                        style: .success
                    )
                case let .failed(message):
                    OrbitMacLogger.shared.log(
                        category: "updater",
                        level: .warning,
                        message: "Previous self-update attempt failed: \(message)"
                    )
                    self.appStore.showToast(
                        OrbitL10n.fmt("Update failed: %@", message),
                        style: .error,
                        durationSeconds: 6.0
                    )
                }
            }
        }
    }

    func terminateForSelfUpdate() {
        OrbitMacLogger.shared.log(
            category: "updater",
            level: .info,
            message: "Terminating Orbit to complete staged macOS app update"
        )
        for window in NSApp.windows {
            for sheet in window.sheets {
                window.endSheet(sheet)
            }
        }
        NSApp.terminate(nil)
        // Safety fallback in case AppKit defers termination (e.g. active modal runloop) so
        // the detached atomic-swap script never times out waiting for our PID.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            OrbitMacLogger.shared.flush()
            self?.appStore.shutdown()
            Darwin.exit(0)
        }
    }

    // MARK: - Helpers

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

    func resolveAbsoluteWorkspacePath(relativeOrAbsolute raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("~") {
            return (trimmed as NSString).expandingTildeInPath
        }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        let base = appStore.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return "" }
        let expandedBase = base.hasPrefix("~") ? (base as NSString).expandingTildeInPath : base
        return (expandedBase as NSString).appendingPathComponent(trimmed)
    }

    var activeWorkspaceController: MainWorkspaceWindowController? {
        // Check `keyWindow` and its `sheetParent` first, then `mainWindow`
        // (so floating Command Palette or an attached Settings sheet targets the active workspace window!).
        if let keyWindow = NSApp.keyWindow {
            if let matched = mainWindowControllers.first(where: { $0.window === keyWindow }) {
                return matched
            }
            if let parent = keyWindow.sheetParent,
               let matched = mainWindowControllers.first(where: { $0.window === parent }) {
                return matched
            }
        }
        if let mainWindow = NSApp.mainWindow,
           let matched = mainWindowControllers.first(where: { $0.window === mainWindow }) {
            return matched
        }
        return mainWindowControllers.first
    }

    func handlePaletteAction(_ action: OrbitMacPaletteAction) {
        commandPalettePanel?.orderOut(nil)
        switch action {
        case .newSession:
            bringWorkspaceToFront()
            startNewSessionAction(nil)
        case .toggleSidebar:
            bringWorkspaceToFront()
            toggleSidebarAction(nil)
        case .toggleInspector:
            bringWorkspaceToFront()
            toggleInspectorAction(nil)
        case .openSettings:
            openSettingsWindow(nil)
        case .refreshFleet:
            refreshFleetAction(nil)
        case let .selectSession(hostId, agentId):
            appStore.selectSession(hostId: hostId, agentId: agentId)
            bringWorkspaceToFront()
        case let .selectHost(hostId):
            appStore.selectHost(hostId)
            bringWorkspaceToFront()
        }
    }
}
