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
    private let notificationObservers = OrbitNotificationObserverHolder()
    private var isObservingShortcuts = false
    private var activeApprovalShortcutIndex: Int = 0
    private var lastApprovalShortcutScope: OrbitSessionScopeKey?
    private var lastApprovalShortcutCount: Int = 0
    private var lastAppliedDockBadgeCount: Int = -1
    private var nextWindowCascadePoint: NSPoint = .zero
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
        notificationObservers.observe(
            name: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appStore.handleAppBackground()
            }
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

    /// Independently maintains Dock approval badge (`NSApp.dockTile.badgeLabel`), resets
    /// `activeApprovalShortcutIndex` on scope changes or shrinking approval counts, and clears
    /// delivered macOS Notification Center banners as soon as approvals resolve.
    private func observeApprovalsAndDockBadge() {
        guard isObservingShortcuts else { return }
        let shouldTrackSidebarForDelivered = notificationController.hasDeliveredApprovals
        let snapshot = withObservationTracking {
            let totalPending = Int(appStore.fleet.totalPendingApprovals)
            let scope = appStore.activeScope
            let stagePerms = appStore.activeStageStore?.pendingPermissions ?? []
            if shouldTrackSidebarForDelivered {
                _ = appStore.fleet.sidebarSnapshotVersion
            }
            return (totalPending: totalPending, scope: scope, stagePerms: stagePerms)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingShortcuts else { return }
                self.observeApprovalsAndDockBadge()
            }
        }

        if snapshot.totalPending != lastAppliedDockBadgeCount {
            lastAppliedDockBadgeCount = snapshot.totalPending
            NSApp.dockTile.badgeLabel = snapshot.totalPending > 0 ? "\(snapshot.totalPending)" : nil
        }

        var unresolvedStageIds: Set<String> = []
        for item in snapshot.stagePerms {
            if case let .permissionRequest(_, requestId, _, _, _, _, resolvedDecision, _, _, _, _) = item,
               resolvedDecision == nil,
               !requestId.isEmpty {
                unresolvedStageIds.insert(requestId)
            }
        }

        if snapshot.scope != lastApprovalShortcutScope || unresolvedStageIds.count < lastApprovalShortcutCount {
            activeApprovalShortcutIndex = 0
        }
        lastApprovalShortcutScope = snapshot.scope
        lastApprovalShortcutCount = unresolvedStageIds.count

        // O(1) short-circuit: skip scanning `sidebar.needsAttention` and `hostDetailsById` on background
        // ticks whenever Notification Center holds zero delivered approval banners.
        guard notificationController.hasDeliveredApprovals else {
            return
        }

        var awaitingScopes: Set<String> = []
        if let sidebar = appStore.fleet.sidebar {
            for item in sidebar.needsAttention where item.agent.isAwaitingPermission {
                awaitingScopes.insert("\(item.hostId)::\(item.agent.agentId)")
            }
        }
        for (hostId, detail) in appStore.fleet.hostDetailsById {
            for agent in detail.agents where agent.isAwaitingPermission {
                awaitingScopes.insert("\(hostId)::\(agent.agentId)")
            }
        }
        let activeScopeKey = snapshot.scope.map { "\($0.hostId)::\($0.agentId)" }
        let activeStageIdsOrNil: Set<String>? = (appStore.activeStageStore?.hasLoadedStage == true)
            ? unresolvedStageIds
            : nil
        notificationController.reconcileDeliveredApprovals(
            awaitingScopes: awaitingScopes,
            activeStageScope: activeScopeKey,
            activeStagePendingRequestIds: activeStageIdsOrNil
        )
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
        let currentScope = appStore.activeScope
        guard let stage = appStore.activeStageStore else {
            if currentScope != lastApprovalShortcutScope || lastApprovalShortcutCount > 0 {
                activeApprovalShortcutIndex = 0
            }
            lastApprovalShortcutScope = currentScope
            lastApprovalShortcutCount = 0
            return []
        }
        let resolved: [ActivePendingApprovalSnapshot] = stage.pendingPermissions.compactMap { item in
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
        if currentScope != lastApprovalShortcutScope || resolved.count < lastApprovalShortcutCount {
            activeApprovalShortcutIndex = 0
        }
        lastApprovalShortcutScope = currentScope
        lastApprovalShortcutCount = resolved.count
        return resolved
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
            notificationController.removeDeliveredApprovalNotification(requestId: entry.requestId)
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
            notificationController.removeDeliveredApprovalNotification(requestId: entry.requestId)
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
            notificationController.removeDeliveredApprovalNotification(requestId: entry.requestId)
            appStore.resolvePermission(requestId: entry.requestId, decision: resolvedDeny)
            return true
        }
    }

    // MARK: - Window & Panel Actions

    @objc func openNewWorkspaceWindow(_ sender: Any?) {
        let isPrimary = mainWindowControllers.isEmpty
        let anchorWindow = activeWorkspaceController?.window ?? mainWindowControllers.last?.window
        let controller = MainWorkspaceWindowController(
            store: appStore,
            preferences: preferences,
            isPrimaryWindow: isPrimary,
            onOpenCommandPalette: { [weak self] in self?.toggleCommandPalette(nil) },
            onOpenSettings: { [weak self] in self?.openSettingsWindow(nil) }
        )
        if !isPrimary, let newWindow = controller.window, let anchorWindow {
            if nextWindowCascadePoint == .zero {
                nextWindowCascadePoint = anchorWindow.cascadeTopLeft(from: .zero)
            }
            nextWindowCascadePoint = newWindow.cascadeTopLeft(from: nextWindowCascadePoint)
        }
        mainWindowControllers.append(controller)
        controller.onWindowWillClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            if let settingsWindow = self.settingsWindowController?.window,
               settingsWindow.sheetParent === controller.window {
                self.settingsWindowController?.dismissSheet()
            }
            self.mainWindowControllers.removeAll { $0 === controller }
            if self.mainWindowControllers.count <= 1 {
                self.nextWindowCascadePoint = .zero
            }
        }
        if self.mainWindowControllers.count > 1 && appStore.workbench.isInspectorFocused {
            appStore.workbench.isInspectorFocused = false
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
        if let qPanel = quickOpenPanel, qPanel.isVisible {
            qPanel.dismiss()
        }
        let panel = commandPalettePanel ?? OrbitMacCommandPalettePanel(
            store: appStore,
            preferences: preferences,
            onAction: { [weak self] action in
                self?.handlePaletteAction(action)
            },
            onOpenQuickOpen: { [weak self] in
                self?.openQuickOpenAction(nil)
            },
            onEnsureWorkspaceWindow: { [weak self] in
                self?.bringWorkspaceToFront()
            }
        )
        commandPalettePanel = panel
        panel.present(in: activeWorkspaceController?.window)
    }

    @objc func openQuickOpenAction(_ sender: Any?) {
        if let panel = quickOpenPanel, panel.isVisible {
            panel.dismiss()
            return
        }
        if let cPanel = commandPalettePanel, cPanel.isVisible {
            cPanel.orderOut(nil)
        }
        let panel = quickOpenPanel ?? OrbitMacQuickOpenPanel(
            store: appStore,
            onOpenFile: { [weak self] path, line in
                self?.openQuickOpenFile(path: path, line: line)
            },
            onSwitchToCommandPalette: { [weak self] in
                self?.toggleCommandPalette(nil)
            }
        )
        quickOpenPanel = panel
        let hostId = appStore.activeInspectorScope?.hostId ?? appStore.activeComposerHostId
        appStore.requestWorkspaceFiles(hostId: hostId, cwd: appStore.activeCwd)
        panel.present(in: activeWorkspaceController?.window)
    }

    private func openQuickOpenFile(path: String, line: Int?) {
        quickOpenPanel?.dismiss()
        bringWorkspaceToFront()
        OrbitMacPaletteHelpers.openFileInInspector(
            store: appStore,
            preferences: preferences,
            path: path,
            line: line
        )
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

    private var keyWorkspaceController: MainWorkspaceWindowController? {
        guard let keyWin = NSApp.keyWindow else { return nil }
        return mainWindowControllers.first(where: { $0.window === keyWin })
    }

    private var isInspectorCurrentlyFocused: Bool {
        guard let controller = keyWorkspaceController else { return false }
        return controller.isEffectiveInspectorFocused
    }

    private var focusedInspectorTab: OrbitSidePanelTab? {
        if appStore.workbench.focusedInspectorSlot == 1 {
            return appStore.sidePanel.splitSecondaryTab ?? appStore.sidePanel.activeTab
        }
        return appStore.sidePanel.activeTab
    }

    private var focusedInspectorTabKind: OrbitSidePanelTabKind? {
        focusedInspectorTab?.kind
    }

    @objc func openWorkspaceDirectoryAction(_ sender: Any?) {
        if isInspectorCurrentlyFocused, focusedInspectorTabKind == .fileViewer {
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
        guard keyWorkspaceController != nil, appStore.sidePanel.isActiveScopeOpen else { return }
        if let scope = appStore.activeInspectorScope,
           (appStore.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false),
           !appStore.sidePanel.tabs.isEmpty {
            appStore.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
            return
        }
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
        guard appStore.sidePanel.isActiveScopeOpen, focusedInspectorTab?.kind == .fileViewer else { return }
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
            if appStore.sidePanel.isActiveScopeOpen,
               let tab = focusedInspectorTab,
               tab.kind == .fileViewer,
               let filePath = tab.targetId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !filePath.isEmpty {
                return filePath
            }
            return appStore.activeCwd
        }()
        OrbitExternalEditorService.openWorkspaceOrFile(
            store: appStore,
            preferences: preferences,
            pathOrCwd: targetPath
        )
    }

    @objc func revealWorkspaceInFinderAction(_ sender: Any?) {
        guard appStore.isActiveHostLocal else { return }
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
        appStore.openWorktreeHandoffSheet(
            hostId: scope.hostId,
            agentId: scope.agentId,
            direction: nil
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
        // Respect focused Code Editor / File Viewer native Find Bar before falling back.
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
           textView.usesFindBar,
           !(textView is OrbitMacComposerTextView) {
            let findItem = NSMenuItem()
            findItem.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
            textView.performFindPanelAction(findItem)
            return
        }
        if isInspectorCurrentlyFocused,
           let kind = focusedInspectorTabKind,
           (kind == .review || kind == .files || kind == .fileViewer || kind == .terminal) {
            appStore.workbench.inspectorFindFocusNonce &+= 1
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
        if isInspectorCurrentlyFocused, focusedInspectorTabKind == .browser {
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
        let keyWin = NSApp.keyWindow
        let isModalSheetActive = (keyWin?.attachedSheet != nil) || (keyWin?.sheetParent != nil) || (keyWin is NSSavePanel)
        let isUnobstructedWorkspaceKey: Bool = {
            guard let win = keyWin,
                  !(win is NSPanel),
                  win.attachedSheet == nil,
                  win.sheetParent == nil,
                  let controller = win.windowController as? MainWorkspaceWindowController,
                  !controller.isMediaLightboxPresented else {
                return false
            }
            return true
        }()
        let isTrayNoWindow = keyWin == nil
        let hasActiveConversation = appStore.workspacePanel == .conversation && appStore.activeScope != nil

        switch action {
        // App-level / Window-creation / Tray-safe actions
        case #selector(openNewWorkspaceWindow(_:)):
            return !isModalSheetActive
        case #selector(openSettingsWindow(_:)):
            return isUnobstructedWorkspaceKey || isTrayNoWindow
        case #selector(checkForUpdatesAction(_:)):
            return (isUnobstructedWorkspaceKey || isTrayNoWindow) && appStore.updater.canCheckForUpdates
        case #selector(restartLocalDaemonAction(_:)):
            return (isUnobstructedWorkspaceKey || isTrayNoWindow) && appStore.bootState == .ready
        case #selector(revealLogsAction(_:)):
            return true
        case #selector(openOnboardingGuideAction(_:)):
            return isUnobstructedWorkspaceKey || isTrayNoWindow

        // Floating quick-search / dispatch panels (permit repeated chord to toggle closed & tray activation)
        case #selector(toggleCommandPalette(_:)):
            return isUnobstructedWorkspaceKey || isTrayNoWindow || (commandPalettePanel != nil && keyWin === commandPalettePanel)
        case #selector(openQuickOpenAction(_:)):
            let canToggleOrOpen = isUnobstructedWorkspaceKey || isTrayNoWindow || (quickOpenPanel != nil && keyWin === quickOpenPanel)
            return canToggleOrOpen && (hasActiveConversation || !appStore.activeCwd.isEmpty)
        case #selector(toggleQuickPromptPanel(_:)):
            return isUnobstructedWorkspaceKey || isTrayNoWindow || (quickPromptPanel != nil && keyWin === quickPromptPanel)

        // Workspace-scoped & workspace-mutating actions — strictly disabled behind sheets, panels, lightbox, and tray-only mode!
        case #selector(zoomInAction(_:)):
            return isUnobstructedWorkspaceKey && preferences.canZoomIn
        case #selector(zoomOutAction(_:)):
            return isUnobstructedWorkspaceKey && preferences.canZoomOut
        case #selector(resetZoomAction(_:)):
            return isUnobstructedWorkspaceKey && !preferences.isDefaultZoom
        case #selector(undoArchiveAction(_:)):
            return isUnobstructedWorkspaceKey && appStore.ui.lastArchivedUndo != nil
        case #selector(togglePinConversationAction(_:)):
            let pinned = appStore.activeAgent?.isPinned ?? false
            menuItem.title = pinned ? OrbitL10n.tr("Unpin Conversation") : OrbitL10n.tr("Pin Conversation")
            return isUnobstructedWorkspaceKey && hasActiveConversation
        case #selector(renameConversationAction(_:)),
             #selector(forkConversationAction(_:)),
             #selector(forkConversationInWorktreeAction(_:)),
             #selector(exportTranscriptAction(_:)),
             #selector(copyCodeBlocksAction(_:)),
             #selector(archiveConversationAction(_:)),
             #selector(reclaimConversationAction(_:)):
            return isUnobstructedWorkspaceKey && hasActiveConversation
        case #selector(startNewSessionAction(_:)),
             #selector(openArchivedConversationsAction(_:)),
             #selector(openWorkspaceDirectoryAction(_:)),
             #selector(openPersonalAgentAction(_:)),
             #selector(refreshFleetAction(_:)),
             #selector(toggleSidebarAction(_:)),
             #selector(toggleSidebarFilterAction(_:)),
             #selector(toggleOverviewAction(_:)),
             #selector(toggleInspectorAction(_:)),
             #selector(focusStageFindAction(_:)),
             #selector(findNextInStageAction(_:)),
             #selector(findPreviousInStageAction(_:)),
             #selector(focusSidebarSearchAction(_:)):
            return isUnobstructedWorkspaceKey
        case #selector(newSideTabAction(_:)),
             #selector(reopenClosedSideTabAction(_:)),
             #selector(reopenClosedSidePanelTabAction(_:)),
             #selector(toggleDiffTabAction(_:)),
             #selector(toggleTerminalTabAction(_:)),
             #selector(openTerminalTabAction(_:)),
             #selector(toggleSideQuestionAction(_:)):
            return isUnobstructedWorkspaceKey && appStore.activeInspectorScope != nil
        case #selector(closeActiveSideTabAction(_:)):
            return isUnobstructedWorkspaceKey && appStore.sidePanel.isActiveScopeOpen
        case #selector(prevSideTabAction(_:)),
             #selector(nextSideTabAction(_:)):
            return isUnobstructedWorkspaceKey && appStore.sidePanel.isActiveScopeOpen && appStore.sidePanel.tabs.count > 1
        case #selector(saveActiveEditorFileAction(_:)):
            return isUnobstructedWorkspaceKey && appStore.sidePanel.isActiveScopeOpen && focusedInspectorTab?.kind == .fileViewer
        case #selector(openWorktreeHandoffAction(_:)):
            return isUnobstructedWorkspaceKey
                && hasActiveConversation
                && ((appStore.activeAgent?.worktreeBranch?.isEmpty == false) || appStore.activeRepoIsGit)
        case #selector(prevWorkspaceSessionAction(_:)),
             #selector(nextWorkspaceSessionAction(_:)):
            return isUnobstructedWorkspaceKey && appStore.activeWorkspacePeerConversations().count >= 2
        case #selector(jumpNextAttentionAction(_:)):
            return isUnobstructedWorkspaceKey && !(appStore.fleet.sidebar?.needsAttention.isEmpty ?? true)
        case #selector(openPairingQrAction(_:)):
            return isUnobstructedWorkspaceKey && !appStore.fleet.hosts.isEmpty
        case #selector(openExternalEditorAction(_:)):
            return isUnobstructedWorkspaceKey
                && !appStore.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case #selector(revealWorkspaceInFinderAction(_:)):
            return isUnobstructedWorkspaceKey
                && appStore.isActiveHostLocal
                && !resolveAbsoluteWorkspacePath(relativeOrAbsolute: appStore.activeCwd).isEmpty
        default:
            return isUnobstructedWorkspaceKey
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
