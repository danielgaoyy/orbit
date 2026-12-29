import AppKit
import Foundation

// MARK: - Window, Panel, Menu Actions & NSMenuItemValidation

extension OrbitMacAppDelegate: NSMenuItemValidation {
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

    func applyGlobalHotkeyPreset(_ preset: OrbitGlobalHotkeyPreset) {
        let hasExplicitStoredPreset = UserDefaults.standard.string(forKey: "orbit.macos.globalHotkeyPreset") != nil
        let effectivePreset = hotkeyController.registerWithInputMethodFallback(
            preset: preset,
            hasUserCustomizedPreset: hasExplicitStoredPreset
        ) { [weak self] in
            self?.toggleQuickPromptPanel(nil)
        }
        if effectivePreset != preset && !hasExplicitStoredPreset {
            preferences.globalHotkeyPreset = effectivePreset
        }
        OrbitMacMainMenu.syncQuickDispatchShortcut(in: NSApp.mainMenu, preset: effectivePreset)
    }

    func installMenuBarHUD() {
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

    func bringWorkspaceToFront() {
        if let existing = activeWorkspaceController {
            existing.showWindow(self)
            existing.window?.makeKeyAndOrderFront(self)
        } else {
            openNewWorkspaceWindow(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func checkForUpdatesAction(_ sender: Any?) {
        appStore.checkForUpdatesWithFeedback()
    }

    func presentMediaPreview(item: OrbitMacMediaPreviewItem) {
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
        if NSApp.currentEvent?.type == .keyDown,
           isInspectorCurrentlyFocused,
           focusedInspectorTabKind == .fileViewer {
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
        appStore.toggleOrOpenInspectorTab(.review, title: OrbitL10n.tr("sidePanel.actionReview", defaultValue: "Review"))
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

        // Yield conflicting `keyDown` menu equivalents back to focused Terminal / CodeEditor responders
        // while keeping menu bar mouse clicks enabled.
        if NSApp.currentEvent?.type == .keyDown, let responder = keyWin?.firstResponder {
            if OrbitMacShortcutController.isResponderInsideTerminal(responder) {
                switch action {
                case #selector(toggleCommandPalette(_:)),
                     #selector(zoomInAction(_:)),
                     #selector(zoomOutAction(_:)),
                     #selector(resetZoomAction(_:)),
                     #selector(focusStageFindAction(_:)),
                     #selector(findNextInStageAction(_:)),
                     #selector(findPreviousInStageAction(_:)):
                    return false
                default:
                    break
                }
            }
            if OrbitMacShortcutController.isResponderInsideCodeEditor(responder) {
                switch action {
                case #selector(archiveConversationAction(_:)),
                     #selector(toggleCommandPalette(_:)),
                     #selector(focusStageFindAction(_:)),
                     #selector(findNextInStageAction(_:)),
                     #selector(findPreviousInStageAction(_:)),
                     #selector(openWorkspaceDirectoryAction(_:)):
                    return false
                default:
                    break
                }
            }
        }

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
}
