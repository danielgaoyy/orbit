import AppKit
import SwiftUI

// MARK: - Unified On-Demand AppKit NSMenu Builder & Presenter (`⋯` + Right-Click)

/// Single source of truth for all sidebar row menus (Conversation / Project / Workspace).
/// Serves BOTH the hover `⋯` button and native right-click / Control-click so the two triggers
/// can never drift out of sync while keeping zero idle `NSMenu`s on unhovered rows.
@MainActor
final class OrbitMacSidebarNativeMenuController: NSObject {
    static let shared = OrbitMacSidebarNativeMenuController()

    private final class MenuActionBox: NSObject {
        let handler: @MainActor () -> Void
        init(_ handler: @escaping @MainActor () -> Void) {
            self.handler = handler
        }
    }

    func presentProjectMenu(model: OrbitSidebarProjectHeaderModel, router: OrbitMacSidebarActionRouter) {
        popUpAtCurrentEvent(buildProjectMenu(model: model, router: router))
    }

    func presentWorkspaceMenu(model: OrbitSidebarWorkspaceHeaderModel, router: OrbitMacSidebarActionRouter) {
        popUpAtCurrentEvent(buildWorkspaceMenu(model: model, router: router))
    }

    func presentConversationMenu(model: OrbitSidebarConversationRowModel, router: OrbitMacSidebarActionRouter) {
        popUpAtCurrentEvent(buildConversationMenu(model: model, router: router))
    }

    func buildProjectMenu(model: OrbitSidebarProjectHeaderModel, router: OrbitMacSidebarActionRouter) -> NSMenu {
        let menu = NSMenu(title: model.name)
        menu.autoenablesItems = false

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Conversation"),
                symbol: "plus",
                action: { router.startNewSession(hostId: model.hostId, cwd: model.primaryCwd) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Mission Workspace…"),
                symbol: "square.stack.3d.up",
                action: {
                    router.beginInlineCreateGroup(
                        projectId: model.projectId,
                        hostId: model.hostId,
                        projectRoot: model.primaryCwd
                    )
                }
            )
        )
        let organizeItem = makeItem(
            title: model.isOrganizing ? OrbitL10n.tr("Organizing…") : OrbitL10n.tr("AI Organize Workspaces"),
            symbol: "wand.and.stars",
            action: { router.organizeProjectWorkspaces(model: model) }
        )
        organizeItem.isEnabled = !model.isOrganizing && model.unclassifiedAgentIds.count >= 2
        menu.addItem(organizeItem)

        menu.addItem(.separator())

        if let store = router.store,
           let accountMenu = makeProjectDefaultAccountSubmenu(
               hostId: model.hostId,
               projectCwd: model.primaryCwd,
               store: store
           ) {
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Default Account"),
                    symbol: "person.crop.circle",
                    submenu: accountMenu
                )
            )
            menu.addItem(.separator())
        }

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename Project"),
                symbol: "pencil",
                action: { router.beginInlineRenameProject(model: model) }
            )
        )
        menu.addItem(
            makeSubmenuItem(
                title: OrbitL10n.tr("Open in External Editor"),
                symbol: "macwindow",
                submenu: makeExternalEditorSubmenu(
                    cwd: model.primaryCwd,
                    isLocalHost: model.isLocalHost,
                    sshAlias: model.sshAlias,
                    router: router
                )
            )
        )
        if model.isLocalHost {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Reveal in Finder"),
                    symbol: "folder",
                    action: { router.revealInFinder(path: model.primaryCwd) }
                )
            )
        }
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Path"),
                symbol: "doc.on.doc",
                action: { router.copyText(model.primaryCwd, toastMessage: OrbitL10n.tr("Copied project path")) }
            )
        )
        if model.isHostDisconnected {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Reconnect"),
                    symbol: "arrow.clockwise",
                    action: { router.reconnectHost(model.hostId) }
                )
            )
        }

        menu.addItem(.separator())
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Remove / Hide Project…"),
                symbol: "trash",
                action: { router.confirmRemoveOrHideProject(model: model) }
            )
        )

        return menu
    }

    func buildWorkspaceMenu(model: OrbitSidebarWorkspaceHeaderModel, router: OrbitMacSidebarActionRouter) -> NSMenu {
        let menu = NSMenu(title: model.title)
        menu.autoenablesItems = false

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Peer Conversation"),
                symbol: "plus",
                action: { router.spawnWorkspacePeer(model: model) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Open Mission Board"),
                symbol: "rectangle.3.group",
                action: { router.openWorkspaceMissionBoard(model) }
            )
        )
        menu.addItem(
            makeItem(
                title: model.isCollapsed
                    ? OrbitL10n.tr("Expand in Sidebar")
                    : OrbitL10n.tr("Collapse in Sidebar"),
                symbol: model.isCollapsed ? "chevron.down" : "chevron.right",
                action: { router.toggleWorkspaceExpanded(model) }
            )
        )

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename Workspace"),
                symbol: "pencil",
                action: { router.beginInlineRenameWorkspace(model: model) }
            )
        )

        let siblings = router.siblingCuratedWorkspaces(for: model)
        if !siblings.isEmpty {
            let mergeSub = NSMenu(title: OrbitL10n.tr("Merge Into…"))
            mergeSub.autoenablesItems = false
            for target in siblings {
                mergeSub.addItem(
                    makeItem(
                        title: target.title,
                        symbol: "square.stack.3d.up",
                        action: { router.confirmMergeWorkspace(source: model, target: target) }
                    )
                )
            }
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Merge Into…"),
                    symbol: "arrow.merge",
                    submenu: mergeSub
                )
            )
        }

        if model.hasConflict {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Resolve Conflict"),
                    symbol: "checkmark.shield",
                    action: { router.resolveWorkspaceConflict(model: model) }
                )
            )
        }

        if let primaryAgentId = model.primaryAgentId, (model.isWorktree || model.isProjectGitRepo) {
            let direction: FfiWorktreeHandoffDirection = model.isWorktree ? .worktreeToLocal : .localToWorktree
            menu.addItem(
                makeItem(
                    title: model.isWorktree
                        ? OrbitL10n.tr("Apply to Local…")
                        : OrbitL10n.tr("Move to Worktree…"),
                    symbol: "arrow.left.arrow.right",
                    action: {
                        router.openWorktreeHandoff(
                            hostId: model.hostId,
                            agentId: primaryAgentId,
                            direction: direction
                        )
                    }
                )
            )
        }

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Worktree Path"),
                symbol: "doc.on.doc",
                action: { router.copyText(model.cwd, toastMessage: OrbitL10n.tr("Copied workspace path")) }
            )
        )
        menu.addItem(
            makeSubmenuItem(
                title: OrbitL10n.tr("Open in External Editor"),
                symbol: "macwindow",
                submenu: makeExternalEditorSubmenu(
                    cwd: model.cwd,
                    isLocalHost: model.isLocalHost,
                    sshAlias: model.sshAlias,
                    router: router
                )
            )
        )
        if model.isLocalHost {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Reveal in Finder"),
                    symbol: "folder",
                    action: { router.revealInFinder(path: model.cwd) }
                )
            )
        }

        menu.addItem(.separator())

        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Ungroup Conversations"),
                symbol: "folder.badge.minus",
                action: { router.ungroupWorkspace(model: model) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Archive Workspace…"),
                symbol: "archivebox",
                action: { router.confirmArchiveWorkspace(model: model) }
            )
        )

        return menu
    }

    /// Builds the Tauri-aligned sidebar conversation menu (`Rename`, `Pin`, `Mark Read/Unread`,
    /// `Open in Peer Split`, `Fork`, worktree-only `Apply to Local…`, project `Move to Workspace ▸`,
    /// `More ▸ [Export, Copy Transcript, Copy ID]`, subagent-only `Detach`, PA-routed-only `Reclaim Conversation`,
    /// `Archive`, `Delete`).
    func buildConversationMenu(model: OrbitSidebarConversationRowModel, router: OrbitMacSidebarActionRouter) -> NSMenu {
        let menu = NSMenu(title: model.title)
        menu.autoenablesItems = false

        // Group 1: Rename, Pin / Unpin, Mark Read / Unread
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename"),
                symbol: "pencil",
                keyEquivalent: "r",
                modifiers: [.command, .shift],
                action: { router.beginInlineRenameConversation(model: model) }
            )
        )
        menu.addItem(
            makeItem(
                title: model.isPinned ? OrbitL10n.tr("Unpin") : OrbitL10n.tr("Pin"),
                symbol: model.isPinned ? "pin.slash" : "pin",
                keyEquivalent: "p",
                modifiers: [.command, .option],
                action: { router.setPinned(hostId: model.hostId, agentId: model.agentId, pinned: !model.isPinned) }
            )
        )
        if !model.isForegroundRunning {
            menu.addItem(
                makeItem(
                    title: model.isUnread ? OrbitL10n.tr("Mark Read") : OrbitL10n.tr("Mark Unread"),
                    symbol: model.isUnread ? "checkmark.circle" : "circle",
                    action: { router.setUnread(hostId: model.hostId, agentId: model.agentId, unread: !model.isUnread) }
                )
            )
        }

        menu.addItem(.separator())

        // Group 2: Open in Split, Fork, Apply to Local (worktree-only), Move to Workspace, More submenu
        if router.canOpenInPeerSplit(hostId: model.hostId, agentId: model.agentId) {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Open in Peer Split"),
                    symbol: "rectangle.split.2x1",
                    action: { router.openInPeerSplit(hostId: model.hostId, agentId: model.agentId, title: model.title) }
                )
            )
        }

        if model.isProjectGitRepo {
            let forkSub = NSMenu(title: OrbitL10n.tr("Fork"))
            forkSub.autoenablesItems = false
            forkSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("Fork Here"),
                    symbol: "arrow.triangle.branch",
                    action: { router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: false) }
                )
            )
            forkSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("Fork in New Worktree"),
                    symbol: "plus.square.on.square",
                    action: { router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: true) }
                )
            )
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Fork"),
                    symbol: "arrow.triangle.branch",
                    submenu: forkSub
                )
            )
        } else {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Fork"),
                    symbol: "arrow.triangle.branch",
                    action: { router.forkConversation(hostId: model.hostId, agentId: model.agentId, worktree: false) }
                )
            )
        }

        if model.isWorktree {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Apply to Local…"),
                    symbol: "arrow.left.arrow.right",
                    action: {
                        router.openWorktreeHandoff(
                            hostId: model.hostId,
                            agentId: model.agentId,
                            direction: .worktreeToLocal
                        )
                    }
                )
            )
        }

        if let project = router.project(forId: model.projectId) {
            let moveSub = NSMenu(title: OrbitL10n.tr("Move to Workspace"))
            moveSub.autoenablesItems = false
            let workspaces = project.workspaces.filter { $0.isCurated && $0.workspaceId != model.workspaceId }
            for ws in workspaces {
                moveSub.addItem(
                    makeItem(
                        title: ws.title,
                        symbol: ws.isWorktree ? "arrow.triangle.branch" : "square.stack.3d.up",
                        action: {
                            router.moveConversationToWorkspace(
                                hostId: model.hostId,
                                agentId: model.agentId,
                                targetWorkspaceId: ws.workspaceId,
                                makeUnclassified: false
                            )
                        }
                    )
                )
            }
            if !workspaces.isEmpty {
                moveSub.addItem(.separator())
            }
            moveSub.addItem(
                makeItem(
                    title: OrbitL10n.tr("New Mission Workspace…"),
                    symbol: "plus.square.on.square",
                    action: {
                        router.beginInlineCreateGroup(
                            projectId: project.id,
                            hostId: project.hostId,
                            projectRoot: project.primaryCwd,
                            moveAgentId: model.agentId
                        )
                    }
                )
            )
            if let currentWorkspaceId = model.workspaceId,
               project.workspaces.contains(where: { $0.isCurated && $0.workspaceId == currentWorkspaceId }) {
                moveSub.addItem(.separator())
                moveSub.addItem(
                    makeItem(
                        title: OrbitL10n.tr("Remove from Workspace"),
                        symbol: "folder.badge.minus",
                        action: {
                            router.moveConversationToWorkspace(
                                hostId: model.hostId,
                                agentId: model.agentId,
                                targetWorkspaceId: nil,
                                makeUnclassified: true
                            )
                        }
                    )
                )
            }
            menu.addItem(
                makeSubmenuItem(
                    title: OrbitL10n.tr("Move to Workspace"),
                    symbol: "square.stack.3d.up",
                    submenu: moveSub
                )
            )
        }

        let moreSub = NSMenu(title: OrbitL10n.tr("More"))
        moreSub.autoenablesItems = false
        moreSub.addItem(
            makeItem(
                title: OrbitL10n.tr("Export Transcript"),
                symbol: "square.and.arrow.up",
                action: { router.openExportTranscript(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        moreSub.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Transcript"),
                symbol: "doc.on.doc",
                action: { router.copyConversationTranscript(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        moreSub.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Session ID"),
                symbol: "number",
                action: { router.copyText(model.agentId, toastMessage: OrbitL10n.tr("Copied session ID")) }
            )
        )
        menu.addItem(
            makeSubmenuItem(
                title: OrbitL10n.tr("More"),
                symbol: "ellipsis",
                submenu: moreSub
            )
        )

        menu.addItem(.separator())

        // Group 3: Detach (subagent-only), Reclaim (PA-routed & settled only), Archive, Delete
        if model.isSubagent {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Detach"),
                    symbol: "bolt.slash",
                    action: { router.detachConversation(hostId: model.hostId, agentId: model.agentId) }
                )
            )
        }
        if model.isRoutedConversation && !model.isForegroundRunning {
            menu.addItem(
                makeItem(
                    title: OrbitL10n.tr("Reclaim Conversation"),
                    symbol: "tray.and.arrow.down",
                    action: { router.reclaimConversation(hostId: model.hostId, agentId: model.agentId) }
                )
            )
        }
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Archive"),
                symbol: "archivebox",
                keyEquivalent: "e",
                modifiers: [.command, .shift],
                action: { router.archiveConversation(hostId: model.hostId, agentId: model.agentId) }
            )
        )
        menu.addItem(
            makeItem(
                title: OrbitL10n.tr("Delete"),
                symbol: "trash",
                action: { router.confirmDeleteConversation(model: model) }
            )
        )

        return menu
    }

    private func makeProjectDefaultAccountSubmenu(
        hostId: String,
        projectCwd: String,
        store: OrbitMacAppStore
    ) -> NSMenu? {
        let providers = store.multiAccountProvidersWithMultipleSlots(hostId: hostId)
        guard !providers.isEmpty else { return nil }

        let quotas = store.domainQuotas(forHostId: hostId)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let defaultLabel = OrbitL10n.tr("Default")

        func populateProviderItems(into menu: NSMenu, provider: FfiProviderKind) {
            let slots = OrbitAccountsQuotaLogic.sortAccountSlots(
                store.providerAccountSlots(hostId: hostId, provider: provider)
                    .filter { $0.authState != .unauthenticated && $0.authState != .authRequired },
                quotas: quotas,
                nowMs: nowMs
            )
            let pinnedSlotId = store.exactProjectAccountSlotId(hostId: hostId, cwd: projectCwd, provider: provider)
            let providerName = OrbitMacComposerLogic.providerDisplayName(provider)

            let autoItem = makeItem(
                title: OrbitL10n.tr("Use Host Policy (Auto)"),
                symbol: "sparkles",
                action: {
                    store.setProjectAccountSlot(hostId: hostId, cwd: projectCwd, provider: provider, slotId: nil)
                    store.showToast(
                        OrbitL10n.fmt("Reset %@ project account to host policy", providerName),
                        style: .info
                    )
                }
            )
            autoItem.state = (pinnedSlotId == nil) ? .on : .off
            menu.addItem(autoItem)
            menu.addItem(.separator())

            for slot in slots {
                let displayName = OrbitAccountsQuotaLogic.formatAccountDisplayName(slot, defaultLabel: defaultLabel)
                let rem = OrbitAccountsQuotaLogic.getSlotRemainingPercent(slot: slot, quotas: quotas, preferWeekly: true)
                let title = rem.map { "\(displayName) · \($0)%" } ?? displayName
                let item = makeItem(
                    title: title,
                    symbol: "person.crop.circle",
                    action: {
                        store.setProjectAccountSlot(
                            hostId: hostId,
                            cwd: projectCwd,
                            provider: provider,
                            slotId: slot.slotId
                        )
                        store.showToast(
                            OrbitL10n.fmt("Pinned %@ to %@ for this project", providerName, displayName),
                            style: .success
                        )
                    }
                )
                item.state = (pinnedSlotId == slot.slotId) ? .on : .off
                menu.addItem(item)
            }
        }

        let root = NSMenu(title: OrbitL10n.tr("Default Account"))
        root.autoenablesItems = false
        if providers.count == 1, let single = providers.first {
            populateProviderItems(into: root, provider: single)
        } else {
            for provider in providers {
                let sub = NSMenu(title: OrbitMacComposerLogic.providerDisplayName(provider))
                sub.autoenablesItems = false
                populateProviderItems(into: sub, provider: provider)
                let pinned = store.exactProjectAccountSlotId(hostId: hostId, cwd: projectCwd, provider: provider)
                let providerLabel = OrbitMacComposerLogic.providerDisplayName(provider)
                let title: String = {
                    guard let pinned,
                          let slot = store.providerAccountSlots(hostId: hostId, provider: provider)
                              .first(where: { $0.slotId == pinned }) else {
                        return providerLabel
                    }
                    let short = OrbitAccountsQuotaLogic.formatAccountShortLabel(slot, defaultLabel: defaultLabel)
                    return "\(providerLabel) (\(short))"
                }()
                root.addItem(makeSubmenuItem(title: title, symbol: "person.crop.circle", submenu: sub))
            }
        }
        return root
    }

    private func makeExternalEditorSubmenu(
        cwd: String,
        isLocalHost: Bool,
        sshAlias: String?,
        router: OrbitMacSidebarActionRouter
    ) -> NSMenu {
        let sub = NSMenu(title: OrbitL10n.tr("Open in External Editor"))
        sub.autoenablesItems = false

        if isLocalHost {
            let installed = OrbitExternalEditorService.detectInstalledEditors().filter { $0.id != "finder" }
            let editors = installed.filter { !$0.isTerminal }
            let terminals = installed.filter(\.isTerminal)
            for editor in editors {
                sub.addItem(
                    makeItem(
                        title: editor.name,
                        symbol: editor.systemSymbolName,
                        action: {
                            router.openInExternalEditor(
                                editorId: editor.id,
                                cwd: cwd,
                                isLocalHost: true,
                                sshAlias: nil
                            )
                        }
                    )
                )
            }
            if !editors.isEmpty && !terminals.isEmpty {
                sub.addItem(.separator())
            }
            for terminal in terminals {
                sub.addItem(
                    makeItem(
                        title: terminal.name,
                        symbol: terminal.systemSymbolName,
                        action: {
                            router.openInExternalEditor(
                                editorId: terminal.id,
                                cwd: cwd,
                                isLocalHost: true,
                                sshAlias: nil
                            )
                        }
                    )
                )
            }
            if sub.items.isEmpty {
                sub.addItem(
                    makeItem(
                        title: OrbitL10n.tr("Terminal"),
                        symbol: "terminal",
                        action: {
                            router.openInExternalEditor(
                                editorId: "terminal",
                                cwd: cwd,
                                isLocalHost: true,
                                sshAlias: nil
                            )
                        }
                    )
                )
            }
            return sub
        }

        let installedIds = Set(OrbitExternalEditorService.detectInstalledEditors().map(\.id))
        let remoteCandidates: [(label: String, id: String, kind: FfiExternalEditorKind, symbol: String)] = [
            ("Cursor", "cursor", .cursor, "macwindow"),
            ("VS Code", "vscode", .vsCode, "chevron.left.forwardslash.chevron.right"),
            ("Zed", "zed", .zed, "bolt"),
            (OrbitL10n.tr("Terminal"), "terminal", .terminal, "terminal"),
        ]
        let filtered = remoteCandidates.filter { entry in
            if entry.kind == .terminal {
                return installedIds.contains("terminal")
                    || installedIds.contains("ghostty")
                    || installedIds.contains("iterm2")
                    || installedIds.contains("warp")
                    || installedIds.isEmpty
            }
            return installedIds.contains(entry.id) || installedIds.isEmpty
        }
        for entry in (filtered.isEmpty ? remoteCandidates : filtered) {
            sub.addItem(
                makeItem(
                    title: entry.label,
                    symbol: entry.symbol,
                    action: {
                        router.openInExternalEditor(
                            editor: entry.kind,
                            cwd: cwd,
                            isLocalHost: false,
                            sshAlias: sshAlias
                        )
                    }
                )
            )
        }
        return sub
    }

    private func makeItem(
        title: String,
        symbol: String,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [.command],
        action: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: keyEquivalent)
        if !keyEquivalent.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.representedObject = MenuActionBox(action)
        return item
    }

    private func makeSubmenuItem(title: String, symbol: String, submenu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.submenu = submenu
        return item
    }

    private func popUpAtCurrentEvent(_ menu: NSMenu) {
        if let event = NSApp.currentEvent,
           [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp].contains(event.type),
           let window = event.window,
           let contentView = window.contentView {
            let pt = contentView.convert(event.locationInWindow, from: nil)
            let yOffset: CGFloat = contentView.isFlipped ? 10 : -10
            menu.popUp(positioning: nil, at: NSPoint(x: pt.x - 4, y: pt.y + yOffset), in: contentView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuActionBox else { return }
        box.handler()
    }
}

// MARK: - Unified AppKit Right-Click / Control-Click Bridge for SwiftUI Sidebar Rows

@MainActor
private final class OrbitMacSidebarContextMenuRegistry {
    static let shared = OrbitMacSidebarContextMenuRegistry()

    private struct WeakProbe {
        weak var view: OrbitMacSidebarContextProbeView?
    }

    private var probes: [WeakProbe] = []
    private var monitor: Any?

    func register(_ view: OrbitMacSidebarContextProbeView) {
        pruneDeallocated()
        if !probes.contains(where: { $0.view === view }) {
            probes.append(WeakProbe(view: view))
        }
        if monitor == nil {
            installMonitor()
        }
    }

    func unregister(_ view: OrbitMacSidebarContextProbeView) {
        probes.removeAll { $0.view == nil || $0.view === view }
        teardownMonitorIfEmpty()
    }

    private func pruneDeallocated() {
        probes.removeAll { $0.view == nil }
    }

    private func teardownMonitorIfEmpty() {
        if probes.isEmpty, let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func installMonitor() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self else { return event }
            self.pruneDeallocated()
            if self.probes.isEmpty {
                self.teardownMonitorIfEmpty()
                return event
            }
            if event.type == .leftMouseDown {
                let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                guard flags == [.control] else { return event }
            }
            guard let window = event.window,
                  window.attachedSheet == nil,
                  (window.windowController as? MainWorkspaceWindowController)?.isMediaLightboxPresented != true else {
                return event
            }
            let loc = event.locationInWindow
            let hitView = window.contentView?.hitTest(loc)
            let activeProbes = self.probes.compactMap(\.view).filter { probe in
                guard probe.window === window,
                      !probe.isHiddenOrHasHiddenAncestor,
                      probe.alphaValue > 0.01 else {
                    return false
                }
                if let hitView, !probe.isDescendant(of: hitView) && hitView !== probe {
                    return false
                }
                let local = probe.convert(loc, from: nil)
                return probe.bounds.contains(local) && probe.visibleRect.contains(local)
            }
            if activeProbes.contains(where: \.isBlocker) {
                return event
            }
            guard let target = activeProbes.last,
                  let buildMenu = target.buildMenu else {
                return event
            }
            let menu = buildMenu()
            NSMenu.popUpContextMenu(menu, with: event, for: target)
            return nil
        }
    }
}

final class OrbitMacSidebarContextProbeView: NSView {
    var isBlocker: Bool = false
    var buildMenu: (@MainActor () -> NSMenu)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            OrbitMacSidebarContextMenuRegistry.shared.register(self)
        } else {
            OrbitMacSidebarContextMenuRegistry.shared.unregister(self)
        }
    }
}

struct OrbitMacNativeContextMenuBridge: NSViewRepresentable {
    let isBlocker: Bool
    let buildMenu: (@MainActor () -> NSMenu)?

    func makeNSView(context: Context) -> OrbitMacSidebarContextProbeView {
        let view = OrbitMacSidebarContextProbeView()
        view.isBlocker = isBlocker
        view.buildMenu = buildMenu
        return view
    }

    func updateNSView(_ nsView: OrbitMacSidebarContextProbeView, context: Context) {
        nsView.isBlocker = isBlocker
        nsView.buildMenu = buildMenu
    }

    static func dismantleNSView(_ nsView: OrbitMacSidebarContextProbeView, coordinator: ()) {
        OrbitMacSidebarContextMenuRegistry.shared.unregister(nsView)
    }
}

extension View {
    func orbitNativeContextMenu(
        isEnabled: Bool = true,
        _ buildMenu: @escaping @MainActor () -> NSMenu
    ) -> some View {
        background {
            if isEnabled {
                OrbitMacNativeContextMenuBridge(isBlocker: false, buildMenu: buildMenu)
            }
        }
    }

    func orbitContextMenuBlocker() -> some View {
        background {
            OrbitMacNativeContextMenuBridge(isBlocker: true, buildMenu: nil)
        }
    }
}
