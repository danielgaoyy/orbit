import AppKit
import SwiftUI

// MARK: - MainWorkspaceWindowController: NSToolbarDelegate, NSMenuDelegate & NSWindowDelegate

extension MainWorkspaceWindowController {
    // MARK: - NSToolbarDelegate (Serene Native Unified Toolbar — macOS 26 Tahoe Liquid Glass)

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.defaultToolbarItemIdentifiers + [
            ToolbarID.conversationActions,
            ToolbarID.inspectorTabStrip,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.defaultToolbarItemIdentifiers
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.titleBreadcrumb:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let hosting = NSHostingView(
                rootView: OrbitMacToolbarBreadcrumbView(
                    store: store,
                    preferences: preferences,
                    sheetHostState: sheetHostState,
                    onRequestTitlebarZoom: { [weak self] in
                        self?.performTitlebarMaximizeToggle()
                    }
                )
            )
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.translatesAutoresizingMaskIntoConstraints = false
            hosting.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let maxWidthConstraint = hosting.widthAnchor.constraint(
                lessThanOrEqualToConstant: resolvedTitleBreadcrumbMaxWidth()
            )
            NSLayoutConstraint.activate([
                hosting.heightAnchor.constraint(equalToConstant: 28),
                maxWidthConstraint,
            ])
            titleBreadcrumbMaxWidthConstraint = maxWidthConstraint
            item.visibilityPriority = .high
            item.view = hosting
            return item

        case ToolbarID.commandPalette:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let searchTitle = OrbitL10n.tr("Search")
            let searchChord = store.shortcuts.effectiveChord(for: .commandPalette).macDisplayString
            item.label = searchTitle
            item.toolTip = searchChord.isEmpty ? searchTitle : "\(searchTitle) (\(searchChord))"
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: searchTitle)
            item.target = self
            item.action = #selector(handleCommandPaletteToolbar(_:))
            commandPaletteToolbarItem = item
            return item

        case ToolbarID.toggleOverview:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Overview")
            item.toolTip = OrbitL10n.tr("Toggle Overview (⌘⌥O)")
            item.isBordered = true
            item.image = NSImage(
                systemSymbolName: "list.bullet",
                accessibilityDescription: OrbitL10n.tr("Overview")
            )
            item.target = self
            item.action = #selector(handleToggleOverviewToolbar(_:))
            overviewToolbarItem = item
            refreshNativeToolbarToggleAppearance()
            return item

        case ToolbarID.workbenchTrackingSeparator:
            // Use a custom identifier (NOT system-reserved `.inspectorTrackingSeparator`) so AppKit
            // tracks split divider 1 cleanly for our non-glass `NSSplitViewItem(viewController:)`
            // right side panel — keeping Overview & Actions right-aligned both when collapsed and open.
            return NSTrackingSeparatorToolbarItem(
                identifier: ToolbarID.workbenchTrackingSeparator,
                splitView: splitViewController.splitView,
                dividerIndex: 1
            )

        case ToolbarID.inspectorTabStrip:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let hosting = NSHostingView(
                rootView: OrbitMacInspectorToolbarTabStripView(
                    store: store,
                    preferences: preferences,
                    bridge: inspectorToolbarBridge,
                    onRequestTitlebarZoom: { [weak self] in
                        self?.performTitlebarMaximizeToggle()
                    }
                )
            )
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.translatesAutoresizingMaskIntoConstraints = false
            hosting.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            hosting.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let maxWidthConstraint = hosting.widthAnchor.constraint(
                lessThanOrEqualToConstant: resolvedInspectorTabStripMaxWidth()
            )
            NSLayoutConstraint.activate([
                hosting.heightAnchor.constraint(equalToConstant: 28),
                maxWidthConstraint,
            ])
            inspectorTabStripMaxWidthConstraint = maxWidthConstraint
            item.visibilityPriority = .high
            item.view = hosting
            inspectorTabStripToolbarItem = item
            return item

        case ToolbarID.toggleInspector:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Inspector")
            item.toolTip = OrbitL10n.tr("Toggle Inspector (⌘\\)")
            item.isBordered = true
            item.image = NSImage(
                systemSymbolName: "sidebar.right",
                accessibilityDescription: OrbitL10n.tr("Inspector")
            )
            item.target = self
            item.action = #selector(handleToggleInspectorToolbar(_:))
            inspectorToolbarItem = item
            refreshNativeToolbarToggleAppearance()
            return item

        case ToolbarID.conversationActions:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Actions")
            item.toolTip = OrbitL10n.tr("Conversation Actions")
            item.image = NSImage(
                systemSymbolName: "ellipsis.circle",
                accessibilityDescription: OrbitL10n.tr("Conversation Actions")
            )
            item.showsIndicator = false
            item.menu = conversationActionsMenu
            conversationActionsToolbarItem = item
            return item

        default:
            return nil
        }
    }

    // MARK: - NSMenuDelegate (Trailing `···` Conversation Actions Menu with Remote Guards)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === conversationActionsMenu else { return }
        menu.removeAllItems()

        let hasConversation = store.workspacePanel == .conversation && store.activeScope != nil
        let isPinned = store.activeAgent?.isPinned ?? false
        let hasWorktreeOrGit = hasConversation
            && ((store.activeAgent?.worktreeBranch?.isEmpty == false) || store.activeRepoIsGit)
        let hasHosts = !store.fleet.hosts.isEmpty
        let hasCwd = !resolvedActiveCwdPath().isEmpty
        let isLocalHost = store.isActiveHostLocal

        func addActionItem(
            title: String,
            symbolName: String,
            action: Selector,
            enabled: Bool
        ) {
            let item = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
            item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
            menu.addItem(item)
        }

        addActionItem(
            title: OrbitL10n.tr("Rename Conversation"),
            symbolName: "pencil",
            action: #selector(handleToolbarRenameConversation(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: isPinned ? OrbitL10n.tr("Unpin Conversation") : OrbitL10n.tr("Pin Conversation"),
            symbolName: isPinned ? "pin.slash" : "pin",
            action: #selector(handleToolbarTogglePinConversation(_:)),
            enabled: hasConversation
        )
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Export Transcript…"),
            symbolName: "square.and.arrow.up",
            action: #selector(handleToolbarExportTranscript(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: OrbitL10n.tr("Copy Code Blocks…"),
            symbolName: "chevron.left.forwardslash.chevron.right",
            action: #selector(handleToolbarCopyCodeBlocks(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: OrbitL10n.tr("Worktree Handoff…"),
            symbolName: "arrow.triangle.branch",
            action: #selector(handleToolbarWorktreeHandoff(_:)),
            enabled: hasWorktreeOrGit
        )
        addActionItem(
            title: OrbitL10n.tr("Pair Mobile / QR Code…"),
            symbolName: "qrcode",
            action: #selector(handleToolbarPairingQr(_:)),
            enabled: hasHosts
        )
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Open Host Terminal"),
            symbolName: "terminal",
            action: #selector(handleToolbarOpenHostTerminal(_:)),
            enabled: hasConversation || hasCwd
        )
        addActionItem(
            title: OrbitL10n.tr("Restart Session Runtime"),
            symbolName: "arrow.clockwise.circle",
            action: #selector(handleToolbarRestartSessionRuntime(_:)),
            enabled: hasConversation
        )
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Open in External Editor"),
            symbolName: "arrow.up.forward.app",
            action: #selector(handleToolbarOpenExternalEditor(_:)),
            enabled: hasCwd
        )
        if isLocalHost {
            addActionItem(
                title: OrbitL10n.tr("Reveal in Finder"),
                symbolName: "folder",
                action: #selector(handleToolbarRevealInFinder(_:)),
                enabled: hasCwd
            )
        }
        menu.addItem(.separator())

        addActionItem(
            title: OrbitL10n.tr("Fork Conversation"),
            symbolName: "tuningfork",
            action: #selector(handleToolbarForkConversation(_:)),
            enabled: hasConversation
        )
        addActionItem(
            title: OrbitL10n.tr("Archive Conversation"),
            symbolName: "archivebox",
            action: #selector(handleToolbarArchiveConversation(_:)),
            enabled: hasConversation
        )
    }

    private func resolvedActiveCwdPath() -> String {
        let trimmed = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if store.isActiveHostLocal && trimmed.hasPrefix("~") {
            return (trimmed as NSString).expandingTildeInPath
        }
        return trimmed
    }

    @objc private func handleCommandPaletteToolbar(_ sender: Any?) {
        onOpenCommandPalette()
    }

    @objc func handleToggleOverviewToolbar(_ sender: Any?) {
        toggleOverviewPanel()
    }

    @objc func handleToggleInspectorToolbar(_ sender: Any?) {
        toggleInspector()
    }

    @objc private func handleToolbarRenameConversation(_ sender: Any?) {
        guard store.activeScope != nil else { return }
        store.ui.isBreadcrumbRenameRequested = true
    }

    @objc private func handleToolbarTogglePinConversation(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        let isPinned = store.activeAgent?.isPinned ?? false
        store.setConversationPinned(hostId: scope.hostId, agentId: scope.agentId, pinned: !isPinned)
    }

    @objc private func handleToolbarExportTranscript(_ sender: Any?) {
        store.openExportTranscriptSheet()
    }

    @objc private func handleToolbarCopyCodeBlocks(_ sender: Any?) {
        store.openCopyCodeBlocksSheet()
    }

    @objc private func handleToolbarWorktreeHandoff(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        store.openWorktreeHandoffSheet(
            hostId: scope.hostId,
            agentId: scope.agentId,
            direction: nil
        )
    }

    @objc private func handleToolbarPairingQr(_ sender: Any?) {
        store.openPairingQrSheet()
    }

    @objc private func handleToolbarOpenHostTerminal(_ sender: Any?) {
        store.openHostTerminal(hostId: store.activeScope?.hostId, cwd: store.activeCwd)
    }

    @objc private func handleToolbarRestartSessionRuntime(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        Task { @MainActor [weak self] in
            await self?.store.restartAgentRuntime(hostId: scope.hostId, agentId: scope.agentId)
        }
    }

    @objc private func handleToolbarOpenExternalEditor(_ sender: Any?) {
        let rawCwd = store.activeCwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawCwd.isEmpty else { return }
        OrbitExternalEditorService.openWorkspaceOrFile(
            store: store,
            preferences: preferences,
            pathOrCwd: rawCwd
        )
    }

    @objc private func handleToolbarRevealInFinder(_ sender: Any?) {
        guard store.isActiveHostLocal else { return }
        let path = resolvedActiveCwdPath()
        guard !path.isEmpty else { return }
        _ = OrbitExternalEditorService.revealInFinder(path)
    }

    @objc private func handleToolbarForkConversation(_ sender: Any?) {
        guard store.activeScope != nil else { return }
        store.forkActiveSession(upToSeq: nil, worktree: false)
    }

    @objc private func handleToolbarArchiveConversation(_ sender: Any?) {
        guard let scope = store.activeScope else { return }
        store.archiveConversation(hostId: scope.hostId, agentId: scope.agentId)
    }

    // MARK: - NSWindowDelegate

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    func windowDidBecomeKey(_ notification: Notification) {
        claimActiveSheetHost()
        syncGlobalInspectorFocusFromThisKeyWindow()
    }

    func windowDidResize(_ notification: Notification) {
        updateResponsiveSidebarCollapseIfNeeded()
        updateTitleBreadcrumbMaxWidth()
        updateInspectorTabStripMaxWidth()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        flushBufferedInspectorWidthIfNeeded(persistImmediately: true)
        updateResponsiveSidebarCollapseIfNeeded()
        updateTitleBreadcrumbMaxWidth()
        updateInspectorTabStripMaxWidth()
        stageController.finishLiveSplitDividerDrag()
    }

    func windowWillClose(_ notification: Notification) {
        cancelInspectorSlideDriverIfNeeded()
        pendingInspectorRefreshTask?.cancel()
        pendingInspectorRefreshTask = nil
        pendingInspectorTeardownTask?.cancel()
        pendingInspectorTeardownTask = nil
        stageController.endSplitTransition()
        inspectorContainerController.unlockWidthAfterSlide()
        OrbitMacResizePerformanceState.shared.isDraggingSplitDivider = false
        flushBufferedInspectorWidthIfNeeded(persistImmediately: true)
        isObservingWindowState = false
        splitResizeObserver.invalidate()
        inspectorCollapsedObservation?.invalidate()
        inspectorCollapsedObservation = nil
        windowDoubleClickMonitor.invalidate()
        mediaLightboxController.dismiss()
        clearWindowInspectorFocusOnClose()
        inspectorHostState.isVisible = false
        sheetHostState.isActiveHost = false
        sheetHostState.releaseAllSlots()
        Self.liveControllers.remove(self)
        if Self.activeSheetHost === self {
            Self.activeSheetHost = nil
            let liveOthers = Self.liveControllers.allObjects.filter { $0 !== self }
            let visibleOthers = liveOthers.filter { $0.window?.isVisible == true }
            if let nextHost = visibleOthers.first(where: { $0.window?.isKeyWindow == true })
                ?? visibleOthers.first(where: { $0.window?.isMainWindow == true })
                ?? visibleOthers.first
                ?? liveOthers.first {
                nextHost.claimActiveSheetHost()
                nextHost.syncGlobalInspectorFocusFromThisKeyWindow()
            } else if store.workbench.isInspectorFocused {
                store.workbench.isInspectorFocused = false
            }
        }
        onWindowWillClose?()
    }
}
