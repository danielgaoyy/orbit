import AppKit
import Network
import Observation
import SwiftUI

@MainActor
final class OrbitMacAppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    let preferences = OrbitMacWindowPreferences()
    let appStore = OrbitMacAppStore()
    let hotkeyController = OrbitMacGlobalHotkeyController()
    let notificationController = OrbitMacNotificationController()

    private var mainWindowControllers: [MainWorkspaceWindowController] = []
    private var settingsWindowController: OrbitMacSettingsWindowController?
    private var mediaPreviewWindowController: OrbitMacMediaPreviewWindowController?
    private var commandPalettePanel: OrbitMacCommandPalettePanel?
    private var quickOpenPanel: OrbitMacQuickOpenPanel?
    private var quickPromptPanel: OrbitMacQuickPromptPanel?
    private var menuBarController: OrbitMacMenuBarController?
    private var shortcutController: OrbitMacShortcutController?

    private var appearanceObservation: NSKeyValueObservation?
    private var networkMonitor: NWPathMonitor?
    private let networkMonitorQueue = DispatchQueue(label: "dev.orbit.macos.network-monitor", qos: .utility)
    private var lastNetworkOffline: Bool?
    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceWakeObserver: NSObjectProtocol?
    private var isObservingShortcuts = false
    private var activeApprovalShortcutIndex: Int = 0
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

        // Wire store -> shell, updater SSH fallback & interactive safety-gated notifications.
        appStore.updater.desktopCoreProvider = { [weak self] in
            self?.appStore.desktopBridge
        }
        appStore.onPresentMediaPreview = { [weak self] item in
            self?.presentMediaPreview(item: item)
        }
        appStore.onOpenSettingsRequested = { [weak self] section in
            self?.openSettingsWindow(section: section)
        }
        OrbitBrowserPopoutWindowController.shared.onDockBack = { [weak self] urlString, title, _ in
            guard let self else { return }
            self.appStore.openInspectorTab(.browser, title: title, targetId: urlString)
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
            guard let appStore = self?.appStore,
                  appStore.workspacePanel == .conversation,
                  !appStore.isDraftNewSession,
                  let scope = appStore.activeScope else {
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
            self.notificationController.deliver(
                payload,
                preferences: self.appStore.notifications.preferences
            )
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
        shortcutController?.uninstall()
        shortcutController = nil
        appStore.updater.stopAmbientUpdatePolling()
        networkMonitor?.cancel()
        networkMonitor = nil
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
        if let wakeObserver = workspaceWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            workspaceWakeObserver = nil
        }
        hotkeyController.unregister()
        menuBarController?.teardown()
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
        let observer = NotificationCenter.default.addObserver(
            forName: OrbitLocalizationState.didChangeNotification,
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
        notificationObservers.append(observer)
    }

    private func installLifecycleAndNetworkObservers() {
        let center = NotificationCenter.default
        let didBecomeActive = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appStore.handleAppForeground()
            }
        }
        let didResignActive = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appStore.handleAppBackground()
            }
        }
        notificationObservers.append(contentsOf: [didBecomeActive, didResignActive])

        workspaceWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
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

    private func installShortcutControllers() {
        let controller = OrbitMacShortcutController(store: appStore) { [weak self] dispatch in
            self?.handleShortcutDispatch(dispatch) ?? false
        }
        controller.install()
        shortcutController = controller
    }

    private func observeShortcutRevision() {
        guard isObservingShortcuts else { return }
        withObservationTracking {
            _ = appStore.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingShortcuts else { return }
                OrbitMacMainMenu.install(delegate: self)
                OrbitMacMainMenu.syncQuickDispatchShortcut(
                    in: NSApp.mainMenu,
                    preset: self.preferences.globalHotkeyPreset
                )
                self.observeShortcutRevision()
            }
        }
    }

    private func runPostBootTasksIfNeeded() {
        guard !isRunningUnitTests, !hasRunPostBootTasks, appStore.bootState == .ready else { return }
        hasRunPostBootTasks = true

        if !preferences.hasCompletedOnboarding {
            appStore.ui.isOnboardingPresented = true
        }
        appStore.updater.checkForUpdatesQuietly()
        appStore.updater.startAmbientUpdatePolling()
    }

    // MARK: - 26-Action Shortcut Dispatch, `⌘1–⌘9`, `⌘Z` Archive Undo, Zoom & Double-Esc Interrupt

    private func handleShortcutDispatch(_ dispatch: OrbitMacShortcutDispatch) -> Bool {
        switch dispatch {
        case let .action(actionId):
            return handleShortcutAction(actionId)
        case let .selectSidebarThread(index):
            return appStore.selectVisibleSidebarThread(at: index)
        case .undoArchive:
            return appStore.undoLastArchive()
        case .zoomIn:
            zoomInAction(nil)
            return true
        case .zoomOut:
            zoomOutAction(nil)
            return true
        case .resetZoom:
            resetZoomAction(nil)
            return true
        case .doubleEscapeInterrupt:
            guard appStore.activeScope != nil else { return false }
            appStore.stopActiveAgent()
            appStore.showToast(OrbitL10n.tr("Interrupting active agent…"), style: .info, durationSeconds: 2.0)
            return true
        case .closeActiveInspectorTab:
            closeActiveSideTabAction(nil)
            return true
        case .prevInspectorTab:
            prevSideTabAction(nil)
            return true
        case .nextInspectorTab:
            nextSideTabAction(nil)
            return true
        case .focusInspectorFind:
            appStore.workbench.inspectorFindFocusNonce &+= 1
            return true
        case .reloadInspectorBrowser:
            appStore.workbench.browserReloadNonce &+= 1
            return true
        case .saveActiveEditorFile:
            saveActiveEditorFileAction(nil)
            return true
        }
    }

    private func handleShortcutAction(_ actionId: OrbitShortcutActionId) -> Bool {
        switch actionId {
        // Global / Navigation (10)
        case .commandPalette:
            toggleCommandPalette(nil)
            return true
        case .openWorkspaceDirectory:
            openWorkspaceDirectoryAction(nil)
            return true
        case .prevWorkspaceSession:
            return appStore.stepWorkspaceSession(delta: -1)
        case .nextWorkspaceSession:
            return appStore.stepWorkspaceSession(delta: 1)
        case .find:
            focusStageFindAction(nil)
            return true
        case .sidebarFilter:
            toggleSidebarFilterAction(nil)
            return true
        case .openSettings:
            openSettingsWindow(nil)
            return true
        case .newConversation:
            startNewSessionAction(nil)
            return true
        case .openGlobalOverview:
            openPersonalAgentAction(nil)
            return true
        case .nextAttention:
            return appStore.jumpToNextAttentionItem()

        // Panels (10)
        case .toggleSidebar:
            toggleSidebarAction(nil)
            return true
        case .toggleSidePanel:
            toggleInspectorAction(nil)
            return true
        case .newSideTab:
            newSideTabAction(nil)
            return true
        case .reopenClosedSideTab:
            reopenClosedSideTabAction(nil)
            return true
        case .toggleOverviewHud:
            toggleOverviewAction(nil)
            return true
        case .quickOpenFile:
            openQuickOpenAction(nil)
            return true
        case .toggleDiff:
            toggleDiffTabAction(nil)
            return true
        case .toggleTerminal:
            toggleTerminalTabAction(nil)
            return true
        case .toggleSideQuestion:
            toggleSideQuestionAction(nil)
            return true
        case .openExternalEditor:
            openExternalEditorAction(nil)
            return true

        // Composer (1)
        case .cycleMode:
            return cycleActiveSessionMode()

        // Approvals (5) — strictly enforces OrbitNotificationSafetyPolicy!
        case .approveAllow:
            return resolveActiveApprovalShortcut(kind: .allowOnce)
        case .approveAlways:
            return resolveActiveApprovalShortcut(kind: .allowAlways)
        case .approveDeny:
            return resolveActiveApprovalShortcut(kind: .deny)
        case .approvalPrev:
            return stepPendingApprovalShortcut(delta: -1)
        case .approvalNext:
            return stepPendingApprovalShortcut(delta: 1)
        }
    }

    private func cycleActiveSessionMode() -> Bool {
        guard appStore.workspacePanel == .conversation, !appStore.isActiveConversationPersonalAgent else {
            return false
        }
        let modes = OrbitMacComposerLogic.standardPermissionModes
        guard !modes.isEmpty else { return false }
        let current = appStore.effectiveComposerMode
        let nextIndex = modes.firstIndex(of: current).map { ($0 + 1) % modes.count } ?? 0
        let nextMode = modes[nextIndex]
        appStore.selectComposerMode(nextMode)
        appStore.showToast(
            OrbitL10n.fmt("Mode: %@", OrbitMacComposerLogic.permissionModeLabel(nextMode)),
            style: .info,
            durationSeconds: 1.8
        )
        return true
    }

    private enum ApprovalShortcutDecisionKind {
        case allowOnce
        case allowAlways
        case deny
    }

    private struct ActivePendingApprovalSnapshot {
        let requestId: String
        let title: String
        let commandOrPath: String
        let detail: FfiToolCallDetail
        let allowedDecisions: [String]
        let guardianAssessment: FfiGuardianAssessment?
        let planApproval: FfiPlanApprovalPayload?
    }

    private func activePendingApprovals() -> [ActivePendingApprovalSnapshot] {
        guard let stage = appStore.activeStageStore else { return [] }
        return stage.pendingPermissions.compactMap { item in
            guard case let .permissionRequest(
                _,
                requestId,
                title,
                commandOrPath,
                detail,
                allowedDecisions,
                resolvedDecision,
                guardianAssessment,
                planApproval,
                _,
                _
            ) = item,
            resolvedDecision == nil,
            !requestId.isEmpty else {
                return nil
            }
            return ActivePendingApprovalSnapshot(
                requestId: requestId,
                title: title,
                commandOrPath: commandOrPath,
                detail: detail,
                allowedDecisions: allowedDecisions,
                guardianAssessment: guardianAssessment,
                planApproval: planApproval
            )
        }
    }

    private func stepPendingApprovalShortcut(delta: Int) -> Bool {
        let pending = activePendingApprovals()
        if pending.count >= 2 {
            let count = pending.count
            activeApprovalShortcutIndex = ((activeApprovalShortcutIndex + delta) % count + count) % count
            let current = pending[activeApprovalShortcutIndex]
            appStore.showToast(
                OrbitL10n.fmt("Approval %d/%d: %@", activeApprovalShortcutIndex + 1, count, current.title),
                style: .info,
                durationSeconds: 1.8
            )
            return true
        }
        return appStore.jumpToNextAttentionItem()
    }

    private func resolveActiveApprovalShortcut(kind: ApprovalShortcutDecisionKind) -> Bool {
        let pending = activePendingApprovals()
        guard !pending.isEmpty else { return false }
        let idx = min(max(0, activeApprovalShortcutIndex), pending.count - 1)
        let entry = pending[idx]
        let toolName = OrbitMacAppStore.extractToolName(from: entry.detail)
        let argumentsJson = OrbitMacAppStore.extractToolArgumentsJson(from: entry.detail)
        let isPlan = entry.planApproval != nil
            || OrbitPlanApprovalLogic.isPlanApprovalPermission(
                title: entry.title,
                commandOrPath: entry.commandOrPath,
                toolName: toolName,
                argumentsJson: argumentsJson
            )
        let risk = OrbitMacAppStore.resolveEffectivePermissionRisk(
            guardianAssessment: entry.guardianAssessment,
            title: entry.title,
            commandOrPath: entry.commandOrPath,
            toolName: toolName
        )
        let humanOnly = entry.guardianAssessment?.decision == .requireHuman
        let allowToken = OrbitMacAppStore.resolveWireAllowDecision(from: entry.allowedDecisions)
        let denyToken = OrbitMacAppStore.resolveWireDenyDecision(from: entry.allowedDecisions)
        let policy = OrbitNotificationSafetyPolicy.resolveActionPolicy(
            permissionRequestId: entry.requestId,
            isPlanApproval: isPlan,
            humanOnly: humanOnly,
            riskLevel: risk,
            allowDecision: allowToken,
            denyDecision: denyToken
        )

        switch kind {
        case .allowOnce:
            guard case let .inlineApproveDeny(resolvedAllow, _) = policy else {
                appStore.showToast(
                    OrbitL10n.tr("Review required — approve directly in conversation"),
                    style: .warning
                )
                return true
            }
            appStore.resolvePermission(requestId: entry.requestId, decision: resolvedAllow)
            return true

        case .allowAlways:
            guard case let .inlineApproveDeny(resolvedAllow, _) = policy else {
                appStore.showToast(
                    OrbitL10n.tr("Review required — approve directly in conversation"),
                    style: .warning
                )
                return true
            }
            let sessionAllow = entry.allowedDecisions.first { raw in
                let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return norm == "allow_always"
                    || norm == "always_allow"
                    || norm == "allow_session"
                    || norm == "allow_for_session"
                    || norm == "accept_for_session"
            } ?? resolvedAllow
            appStore.resolvePermission(requestId: entry.requestId, decision: sessionAllow)
            return true

        case .deny:
            guard case let .inlineApproveDeny(_, resolvedDeny) = policy else {
                appStore.showToast(
                    OrbitL10n.tr("Review required — decide directly in conversation"),
                    style: .warning
                )
                return true
            }
            appStore.resolvePermission(requestId: entry.requestId, decision: resolvedDeny)
            return true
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
            if let settingsWindow = self.settingsWindowController?.window,
               settingsWindow.sheetParent === controller.window {
                self.settingsWindowController?.dismissSheet()
            }
            self.mainWindowControllers.removeAll { $0 === controller }
        }
        controller.showWindow(self)
        controller.window?.makeKeyAndOrderFront(self)
        NSApp.activate(ignoringOtherApps: true)
    }

    func openSettingsWindow(section: OrbitMacSettingsSection?) {
        if let section {
            appStore.requestedSettingsSection = section
        }
        openSettingsWindow(nil)
    }

    @objc func openSettingsWindow(_ sender: Any?) {
        let controller: OrbitMacSettingsWindowController
        if let existing = settingsWindowController {
            controller = existing
        } else {
            let created = OrbitMacSettingsWindowController(
                store: appStore,
                preferences: preferences,
                hotkeyController: hotkeyController,
                onHotkeyPresetChanged: { [weak self] preset in
                    self?.applyGlobalHotkeyPreset(preset)
                },
                onMenuBarVisibilityChanged: { [weak self] visible in
                    if visible {
                        self?.installMenuBarHUD()
                    } else {
                        self?.menuBarController?.teardown()
                    }
                }
            )
            settingsWindowController = created
            controller = created
        }

        if activeWorkspaceController == nil {
            openNewWorkspaceWindow(nil)
        }
        if let parentWindow = activeWorkspaceController?.window {
            NSApp.activate(ignoringOtherApps: true)
            parentWindow.makeKeyAndOrderFront(self)
            controller.presentAsSheet(in: parentWindow)
        } else {
            controller.showWindow(self)
            controller.window?.makeKeyAndOrderFront(self)
        }
    }

    @objc func toggleQuickPromptPanel(_ sender: Any?) {
        let panel = quickPromptPanel ?? OrbitMacQuickPromptPanel(
            store: appStore,
            preferences: preferences,
            onOpenMainWindow: { [weak self] in
                self?.bringWorkspaceToFront()
            }
        )
        quickPromptPanel = panel
        panel.toggleCentered()
    }

    private func applyGlobalHotkeyPreset(_ preset: OrbitGlobalHotkeyPreset) {
        OrbitMacMainMenu.syncQuickDispatchShortcut(in: NSApp.mainMenu, preset: preset)
        hotkeyController.register(preset: preset) { [weak self] in
            self?.toggleQuickPromptPanel(nil)
        }
    }

    private func installMenuBarHUD() {
        let controller = menuBarController ?? OrbitMacMenuBarController(
            store: appStore,
            preferences: preferences,
            onOpenWorkspace: { [weak self] in self?.bringWorkspaceToFront() },
            onOpenQuickPrompt: { [weak self] in self?.toggleQuickPromptPanel(nil) },
            onOpenCommandPalette: { [weak self] in self?.toggleCommandPalette(nil) },
            onOpenSettings: { [weak self] in self?.openSettingsWindow(nil) },
            onCheckForUpdates: { [weak self] in self?.checkForUpdatesAction(nil) },
            onNewConversation: { [weak self] in
                self?.bringWorkspaceToFront()
                self?.startNewSessionAction(nil)
            },
            onRestartLocalDaemon: { [weak self] in
                self?.restartLocalDaemonAction(nil)
            },
            onSelectSession: { [weak self] hostId, agentId in
                self?.appStore.selectSession(hostId: hostId, agentId: agentId)
                self?.bringWorkspaceToFront()
            }
        )
        menuBarController = controller
        controller.install()
    }

    private func bringWorkspaceToFront() {
        if let existing = activeWorkspaceController {
            existing.showWindow(self)
            existing.window?.makeKeyAndOrderFront(self)
        } else {
            openNewWorkspaceWindow(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func checkForUpdatesAction(_ sender: Any?) {
        appStore.updater.checkForUpdates()
        if case let .unavailable(detail) = appStore.updater.status {
            appStore.showToast(detail)
        }
    }

    private func presentMediaPreview(item: OrbitMacMediaPreviewItem) {
        if let workspace = activeWorkspaceController {
            workspace.presentMediaLightbox(item: item)
            return
        }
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
        panel.present(in: activeWorkspaceController?.window)
    }

    @objc func openQuickOpenAction(_ sender: Any?) {
        let panel = quickOpenPanel ?? OrbitMacQuickOpenPanel(
            store: appStore,
            onOpenFile: { [weak self] path, line in
                self?.openQuickOpenFile(path: path, line: line)
            }
        )
        quickOpenPanel = panel
        appStore.ensureWorkspaceFilesLoaded()
        panel.present(in: activeWorkspaceController?.window)
    }

    private func openQuickOpenFile(path: String, line: Int?) {
        quickOpenPanel?.dismiss()
        if let scope = appStore.activeScope {
            let fileName = (path as NSString).lastPathComponent
            let tab = OrbitSidePanelTab(
                id: "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(path)",
                kind: .fileViewer,
                title: fileName.isEmpty ? path : fileName,
                targetId: path,
                focusLine: line,
                focusNonce: UInt64(Date().timeIntervalSince1970 * 1000)
            )
            appStore.sidePanel.openTab(tab, in: scope)
            Task { @MainActor [weak self] in
                await self?.appStore.loadFilePreview(path: path)
            }
        } else {
            let resolvedPath = resolveAbsoluteWorkspacePath(relativeOrAbsolute: path)
            let preferred = preferences.preferredExternalEditor.isEmpty ? nil : preferences.preferredExternalEditor
            if !OrbitExternalEditorService.open(path: resolvedPath, line: line, preferredEditorId: preferred) {
                appStore.showToast(OrbitL10n.tr("No external editor found"), style: .warning)
            }
        }
    }

    // MARK: - Navigation, Sidebar & Workbench Actions

    @objc func startNewSessionAction(_ sender: Any?) {
        appStore.startNewSessionDraft()
        activeWorkspaceController?.focusComposer()
    }

    @objc func openPersonalAgentAction(_ sender: Any?) {
        appStore.openPersonalAgent()
        bringWorkspaceToFront()
    }

    @objc func toggleSidebarAction(_ sender: Any?) {
        activeWorkspaceController?.toggleSidebar()
    }

    @objc func toggleSidebarFilterAction(_ sender: Any?) {
        activeWorkspaceController?.toggleSidebarFilter()
    }

    @objc func openWorkspaceDirectoryAction(_ sender: Any?) {
        if appStore.sidePanel.isActiveScopeOpen,
           appStore.sidePanel.activeTab?.kind == .fileViewer,
           let controller = activeWorkspaceController,
           controller.isResponderInsideInspector(controller.window?.firstResponder) {
            appStore.workbench.editorToggleEditNonce &+= 1
            return
        }
        bringWorkspaceToFront()
        appStore.ui.workspaceDirectoryFocusNonce &+= 1
        appStore.ui.isWorkspaceDirectoryOpen.toggle()
    }

    @objc func prevWorkspaceSessionAction(_ sender: Any?) {
        _ = appStore.stepWorkspaceSession(delta: -1)
    }

    @objc func nextWorkspaceSessionAction(_ sender: Any?) {
        _ = appStore.stepWorkspaceSession(delta: 1)
    }

    @objc func jumpNextAttentionAction(_ sender: Any?) {
        _ = appStore.jumpToNextAttentionItem()
    }

    @objc func toggleOverviewAction(_ sender: Any?) {
        activeWorkspaceController?.toggleOverviewPanel()
    }

    @objc func toggleInspectorAction(_ sender: Any?) {
        activeWorkspaceController?.toggleInspector()
    }

    @objc func newSideTabAction(_ sender: Any?) {
        guard appStore.activeInspectorScope != nil else { return }
        appStore.openNewSideTabLaunchpad()
    }

    @objc func closeActiveSideTabAction(_ sender: Any?) {
        guard appStore.sidePanel.isActiveScopeOpen, appStore.sidePanel.activeTab != nil else { return }
        appStore.workbench.inspectorCloseActiveTabNonce &+= 1
    }

    @objc func prevSideTabAction(_ sender: Any?) {
        guard let scope = appStore.activeInspectorScope, appStore.sidePanel.tabs.count > 1 else { return }
        appStore.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        _ = appStore.sidePanel.stepActiveTab(delta: -1, in: scope)
    }

    @objc func nextSideTabAction(_ sender: Any?) {
        guard let scope = appStore.activeInspectorScope, appStore.sidePanel.tabs.count > 1 else { return }
        appStore.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
        _ = appStore.sidePanel.stepActiveTab(delta: 1, in: scope)
    }

    @objc func saveActiveEditorFileAction(_ sender: Any?) {
        guard appStore.sidePanel.isActiveScopeOpen, appStore.sidePanel.activeTab?.kind == .fileViewer else { return }
        appStore.workbench.editorSaveFileNonce &+= 1
    }

    @objc func openTerminalTabAction(_ sender: Any?) {
        guard appStore.activeInspectorScope != nil else { return }
        appStore.openInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
    }

    @objc func toggleTerminalTabAction(_ sender: Any?) {
        guard appStore.activeInspectorScope != nil else { return }
        appStore.toggleOrOpenInspectorTab(.terminal, title: OrbitL10n.tr("Terminal"))
    }

    @objc func toggleDiffTabAction(_ sender: Any?) {
        guard appStore.activeInspectorScope != nil else { return }
        appStore.toggleOrOpenInspectorTab(.review, title: OrbitL10n.tr("Review"))
    }

    @objc func toggleSideQuestionAction(_ sender: Any?) {
        guard appStore.activeInspectorScope != nil else { return }
        appStore.toggleOrOpenInspectorTab(.sideQuestion, title: OrbitL10n.tr("Side Question"))
    }

    @objc func reopenClosedSideTabAction(_ sender: Any?) {
        _ = appStore.reopenLastClosedSideTab()
    }

    @objc func reopenClosedSidePanelTabAction(_ sender: Any?) {
        reopenClosedSideTabAction(sender)
    }

    @objc func openExternalEditorAction(_ sender: Any?) {
        let targetPath: String = {
            if let tab = appStore.sidePanel.activeTab,
               tab.kind == .fileViewer,
               let filePath = tab.targetId,
               !filePath.isEmpty {
                return resolveAbsoluteWorkspacePath(relativeOrAbsolute: filePath)
            }
            return resolveAbsoluteWorkspacePath(relativeOrAbsolute: appStore.activeCwd)
        }()
        guard !targetPath.isEmpty else {
            appStore.showToast(OrbitL10n.tr("No active workspace directory"), style: .info)
            return
        }
        let preferred = preferences.preferredExternalEditor.isEmpty ? nil : preferences.preferredExternalEditor
        let opened = OrbitExternalEditorService.open(
            path: targetPath,
            line: nil,
            preferredEditorId: preferred
        )
        if !opened {
            appStore.showToast(OrbitL10n.tr("No external editor found"), style: .warning)
        }
    }

    @objc func revealWorkspaceInFinderAction(_ sender: Any?) {
        let path = resolveAbsoluteWorkspacePath(relativeOrAbsolute: appStore.activeCwd)
        guard !path.isEmpty else { return }
        _ = OrbitExternalEditorService.revealInFinder(path)
    }

    // MARK: - Conversation Lifecycle, Modals & Diagnostics Actions

    @objc func renameConversationAction(_ sender: Any?) {
        guard appStore.activeScope != nil else { return }
        appStore.ui.isBreadcrumbRenameRequested = true
    }

    @objc func togglePinConversationAction(_ sender: Any?) {
        guard let scope = appStore.activeScope else { return }
        let currentlyPinned = appStore.activeAgent?.isPinned ?? false
        appStore.setConversationPinned(hostId: scope.hostId, agentId: scope.agentId, pinned: !currentlyPinned)
    }

    @objc func forkConversationAction(_ sender: Any?) {
        guard appStore.activeScope != nil else { return }
        appStore.forkActiveSession(upToSeq: nil, worktree: false)
    }

    @objc func forkConversationInWorktreeAction(_ sender: Any?) {
        guard appStore.activeScope != nil else { return }
        appStore.forkActiveSession(upToSeq: nil, worktree: true)
    }

    @objc func openWorktreeHandoffAction(_ sender: Any?) {
        guard let scope = appStore.activeScope else { return }
        let direction: FfiWorktreeHandoffDirection =
            (appStore.activeAgent?.worktreeBranch?.isEmpty == false)
            ? .worktreeToLocal
            : .localToWorktree
        appStore.openWorktreeHandoffSheet(
            hostId: scope.hostId,
            agentId: scope.agentId,
            direction: direction
        )
    }

    @objc func exportTranscriptAction(_ sender: Any?) {
        appStore.openExportTranscriptSheet()
    }

    @objc func copyCodeBlocksAction(_ sender: Any?) {
        appStore.openCopyCodeBlocksSheet()
    }

    @objc func openPairingQrAction(_ sender: Any?) {
        appStore.openPairingQrSheet()
    }

    @objc func archiveConversationAction(_ sender: Any?) {
        guard let scope = appStore.activeScope else { return }
        appStore.archiveConversation(hostId: scope.hostId, agentId: scope.agentId)
    }

    @objc func undoArchiveAction(_ sender: Any?) {
        _ = appStore.undoLastArchive()
    }

    @objc func reclaimConversationAction(_ sender: Any?) {
        guard let scope = appStore.activeScope else { return }
        appStore.reclaimConversation(hostId: scope.hostId, agentId: scope.agentId)
    }

    @objc func openArchivedConversationsAction(_ sender: Any?) {
        bringWorkspaceToFront()
        appStore.ui.isArchivedSheetPresented = true
    }

    @objc func openOnboardingGuideAction(_ sender: Any?) {
        bringWorkspaceToFront()
        appStore.ui.isOnboardingPresented = true
    }

    @objc func restartLocalDaemonAction(_ sender: Any?) {
        Task { @MainActor [weak self] in
            await self?.appStore.restartLocalDaemon()
        }
    }

    @objc func revealLogsAction(_ sender: Any?) {
        OrbitMacLogger.shared.revealLogsInFinder()
    }

    @objc func focusStageFindAction(_ sender: Any?) {
        // Respect focused Code Editor / File Viewer native Find Bar before falling back to Stage Find.
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
           textView.usesFindBar,
           !(textView is OrbitMacComposerTextView) {
            let findItem = NSMenuItem()
            findItem.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
            textView.performFindPanelAction(findItem)
            return
        }
        activeWorkspaceController?.performStageFind()
    }

    @objc func findNextInStageAction(_ sender: Any?) {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
           textView.usesFindBar,
           !(textView is OrbitMacComposerTextView) {
            let findItem = NSMenuItem()
            findItem.tag = Int(NSTextFinder.Action.nextMatch.rawValue)
            textView.performFindPanelAction(findItem)
            return
        }
        activeWorkspaceController?.performStageFindNext()
    }

    @objc func findPreviousInStageAction(_ sender: Any?) {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
           textView.usesFindBar,
           !(textView is OrbitMacComposerTextView) {
            let findItem = NSMenuItem()
            findItem.tag = Int(NSTextFinder.Action.previousMatch.rawValue)
            textView.performFindPanelAction(findItem)
            return
        }
        activeWorkspaceController?.performStageFindPrevious()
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
        if appStore.sidePanel.isActiveScopeOpen,
           appStore.sidePanel.activeTab?.kind == .browser,
           let controller = activeWorkspaceController,
           controller.isResponderInsideInspector(controller.window?.firstResponder) {
            appStore.workbench.browserReloadNonce &+= 1
            return
        }
        Task { @MainActor [weak self] in
            await self?.appStore.refreshFleetAndActiveStage()
        }
    }

    // MARK: - NSMenuItemValidation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let action = menuItem.action else { return true }
        let hasActiveConversation = appStore.workspacePanel == .conversation && appStore.activeScope != nil

        switch action {
        case #selector(zoomInAction(_:)):
            return preferences.canZoomIn
        case #selector(zoomOutAction(_:)):
            return preferences.canZoomOut
        case #selector(resetZoomAction(_:)):
            return !preferences.isDefaultZoom
        case #selector(undoArchiveAction(_:)):
            return appStore.ui.lastArchivedUndo != nil
        case #selector(togglePinConversationAction(_:)):
            let pinned = appStore.activeAgent?.isPinned ?? false
            menuItem.title = pinned ? OrbitL10n.tr("Unpin Conversation") : OrbitL10n.tr("Pin Conversation")
            return hasActiveConversation
        case #selector(renameConversationAction(_:)),
             #selector(forkConversationAction(_:)),
             #selector(forkConversationInWorktreeAction(_:)),
             #selector(exportTranscriptAction(_:)),
             #selector(copyCodeBlocksAction(_:)),
             #selector(archiveConversationAction(_:)),
             #selector(reclaimConversationAction(_:)):
            return hasActiveConversation
        case #selector(newSideTabAction(_:)),
             #selector(reopenClosedSideTabAction(_:)),
             #selector(reopenClosedSidePanelTabAction(_:)),
             #selector(toggleDiffTabAction(_:)),
             #selector(toggleTerminalTabAction(_:)),
             #selector(openTerminalTabAction(_:)),
             #selector(toggleSideQuestionAction(_:)):
            return appStore.activeInspectorScope != nil
        case #selector(closeActiveSideTabAction(_:)):
            return appStore.sidePanel.isActiveScopeOpen && appStore.sidePanel.activeTab != nil
        case #selector(prevSideTabAction(_:)),
             #selector(nextSideTabAction(_:)):
            return appStore.sidePanel.isActiveScopeOpen && appStore.sidePanel.tabs.count > 1
        case #selector(saveActiveEditorFileAction(_:)):
            return appStore.sidePanel.isActiveScopeOpen && appStore.sidePanel.activeTab?.kind == .fileViewer
        case #selector(openWorktreeHandoffAction(_:)):
            return hasActiveConversation
                && ((appStore.activeAgent?.worktreeBranch?.isEmpty == false) || appStore.activeRepoIsGit)
        case #selector(prevWorkspaceSessionAction(_:)),
             #selector(nextWorkspaceSessionAction(_:)):
            return appStore.activeWorkspacePeerConversations().count >= 2
        case #selector(jumpNextAttentionAction(_:)):
            return !(appStore.fleet.sidebar?.needsAttention.isEmpty ?? true)
        case #selector(openPairingQrAction(_:)):
            return !appStore.fleet.hosts.isEmpty
        case #selector(openExternalEditorAction(_:)),
             #selector(revealWorkspaceInFinderAction(_:)):
            return !resolveAbsoluteWorkspacePath(relativeOrAbsolute: appStore.activeCwd).isEmpty
        case #selector(openQuickOpenAction(_:)):
            return hasActiveConversation || !appStore.activeCwd.isEmpty
        case #selector(checkForUpdatesAction(_:)):
            return appStore.updater.canCheckForUpdates
        case #selector(restartLocalDaemonAction(_:)):
            return appStore.bootState == .ready
        default:
            return true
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

    private func resolveAbsoluteWorkspacePath(relativeOrAbsolute raw: String) -> String {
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

    private var activeWorkspaceController: MainWorkspaceWindowController? {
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
