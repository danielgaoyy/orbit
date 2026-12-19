import AppKit

/// Authentic native macOS menu bar with standard HIG shortcuts, live custom keybinding
/// synchronization, trilingual live localization rebuilds, and `NSApp.helpMenu` Menu Search.
@MainActor
enum OrbitMacMainMenu {
    private static let quickDispatchMenuItemTag = 4041

    static func install(delegate: OrbitMacAppDelegate) {
        NSApp.mainMenu = build(delegate: delegate)
    }

    static func syncQuickDispatchShortcut(in mainMenu: NSMenu?, preset: OrbitGlobalHotkeyPreset) {
        guard let mainMenu else { return }
        for item in mainMenu.items {
            if let found = item.submenu?.item(withTag: quickDispatchMenuItemTag) {
                found.keyEquivalent = preset.menuKeyEquivalent
                found.keyEquivalentModifierMask = preset.menuModifierMask
                return
            }
        }
    }

    static func build(delegate: OrbitMacAppDelegate) -> NSMenu {
        let mainMenu = NSMenu()
        let shortcuts = delegate.appStore.shortcuts

        // 1. Orbit App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Orbit")
        appMenu.addItem(
            withTitle: OrbitL10n.tr("About Orbit"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Check for Updates…"),
                action: #selector(OrbitMacAppDelegate.checkForUpdatesAction(_:)),
                target: delegate
            )
        )
        appMenu.addItem(.separator())

        appMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Settings…"),
                action: #selector(OrbitMacAppDelegate.openSettingsWindow(_:)),
                shortcutId: .openSettings,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        appMenu.addItem(.separator())

        let servicesItem = NSMenuItem(title: OrbitL10n.tr("Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: OrbitL10n.tr("Services"))
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())

        appMenu.addItem(
            withTitle: OrbitL10n.tr("Hide Orbit"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = appMenu.addItem(
            withTitle: OrbitL10n.tr("Hide Others"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: OrbitL10n.tr("Show All"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: OrbitL10n.tr("Quit Orbit"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. File Menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: OrbitL10n.tr("File"))
        fileMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("New Window"),
                action: #selector(OrbitMacAppDelegate.openNewWorkspaceWindow(_:)),
                keyEquivalent: "n",
                modifiers: [.command, .shift],
                target: delegate
            )
        )
        fileMenu.addItem(.separator())

        fileMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Command Palette…"),
                action: #selector(OrbitMacAppDelegate.toggleCommandPalette(_:)),
                shortcutId: .commandPalette,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        fileMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Quick Open File…"),
                action: #selector(OrbitMacAppDelegate.openQuickOpenAction(_:)),
                shortcutId: .quickOpenFile,
                shortcuts: shortcuts,
                target: delegate
            )
        )

        let quickDispatchItem = makeItem(
            title: OrbitL10n.tr("Quick Dispatch…"),
            action: #selector(OrbitMacAppDelegate.toggleQuickPromptPanel(_:)),
            keyEquivalent: delegate.preferences.globalHotkeyPreset.menuKeyEquivalent,
            modifiers: delegate.preferences.globalHotkeyPreset.menuModifierMask,
            target: delegate
        )
        quickDispatchItem.tag = quickDispatchMenuItemTag
        fileMenu.addItem(quickDispatchItem)
        fileMenu.addItem(.separator())

        fileMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Open in External Editor"),
                action: #selector(OrbitMacAppDelegate.openExternalEditorAction(_:)),
                shortcutId: .openExternalEditor,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        fileMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Reveal Workspace in Finder"),
                action: #selector(OrbitMacAppDelegate.revealWorkspaceInFinderAction(_:)),
                target: delegate
            )
        )
        fileMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Save File"),
                action: #selector(OrbitMacAppDelegate.saveActiveEditorFileAction(_:)),
                keyEquivalent: "s",
                modifiers: [.command],
                target: delegate
            )
        )
        fileMenu.addItem(.separator())
        fileMenu.addItem(
            withTitle: OrbitL10n.tr("Close Window"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // 3. Edit Menu (Standard Responder Chain + Context-Aware Find `⌘F` + Sidebar Filter `⌘⇧F`)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: OrbitL10n.tr("Edit"))
        editMenu.addItem(withTitle: OrbitL10n.tr("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = editMenu.addItem(withTitle: OrbitL10n.tr("Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: OrbitL10n.tr("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: OrbitL10n.tr("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: OrbitL10n.tr("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: OrbitL10n.tr("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())

        editMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Find in Conversation…"),
                action: #selector(OrbitMacAppDelegate.focusStageFindAction(_:)),
                shortcutId: .find,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        editMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Find Next"),
                action: #selector(OrbitMacAppDelegate.findNextInStageAction(_:)),
                keyEquivalent: "g",
                modifiers: [.command],
                target: delegate
            )
        )
        editMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Find Previous"),
                action: #selector(OrbitMacAppDelegate.findPreviousInStageAction(_:)),
                keyEquivalent: "g",
                modifiers: [.command, .shift],
                target: delegate
            )
        )
        editMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Filter Sidebar…"),
                action: #selector(OrbitMacAppDelegate.toggleSidebarFilterAction(_:)),
                shortcutId: .sidebarFilter,
                shortcuts: shortcuts,
                target: delegate
            )
        )

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 4. Conversation Menu (Full Active-Conversation Lifecycle & Export Actions)
        let conversationMenuItem = NSMenuItem()
        let conversationMenu = NSMenu(title: OrbitL10n.tr("Conversation"))
        conversationMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("New Conversation"),
                action: #selector(OrbitMacAppDelegate.startNewSessionAction(_:)),
                shortcutId: .newConversation,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Rename Conversation"),
                action: #selector(OrbitMacAppDelegate.renameConversationAction(_:)),
                keyEquivalent: "r",
                modifiers: [.command, .shift],
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Pin Conversation"),
                action: #selector(OrbitMacAppDelegate.togglePinConversationAction(_:)),
                keyEquivalent: "p",
                modifiers: [.command, .option],
                target: delegate
            )
        )
        conversationMenu.addItem(.separator())

        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Fork Conversation"),
                action: #selector(OrbitMacAppDelegate.forkConversationAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Fork in Worktree"),
                action: #selector(OrbitMacAppDelegate.forkConversationInWorktreeAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Worktree Handoff…"),
                action: #selector(OrbitMacAppDelegate.openWorktreeHandoffAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(.separator())

        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Export Transcript…"),
                action: #selector(OrbitMacAppDelegate.exportTranscriptAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Copy Code Blocks…"),
                action: #selector(OrbitMacAppDelegate.copyCodeBlocksAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Pair Mobile / QR Code…"),
                action: #selector(OrbitMacAppDelegate.openPairingQrAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(.separator())

        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Archive Conversation"),
                action: #selector(OrbitMacAppDelegate.archiveConversationAction(_:)),
                keyEquivalent: "e",
                modifiers: [.command, .shift],
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Undo Archive"),
                action: #selector(OrbitMacAppDelegate.undoArchiveAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Reclaim Conversation"),
                action: #selector(OrbitMacAppDelegate.reclaimConversationAction(_:)),
                target: delegate
            )
        )
        conversationMenu.addItem(.separator())

        conversationMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Show Archived Conversations…"),
                action: #selector(OrbitMacAppDelegate.openArchivedConversationsAction(_:)),
                target: delegate
            )
        )
        conversationMenuItem.submenu = conversationMenu
        mainMenu.addItem(conversationMenuItem)

        // 5. Navigate Menu (Workspace Sessions, Directory & Attention Triage)
        let navigateMenuItem = NSMenuItem()
        let navigateMenu = NSMenu(title: OrbitL10n.tr("Navigate"))
        navigateMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Workspace Directory…"),
                action: #selector(OrbitMacAppDelegate.openWorkspaceDirectoryAction(_:)),
                shortcutId: .openWorkspaceDirectory,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        navigateMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Previous Workspace Session"),
                action: #selector(OrbitMacAppDelegate.prevWorkspaceSessionAction(_:)),
                shortcutId: .prevWorkspaceSession,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        navigateMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Next Workspace Session"),
                action: #selector(OrbitMacAppDelegate.nextWorkspaceSessionAction(_:)),
                shortcutId: .nextWorkspaceSession,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        navigateMenu.addItem(.separator())

        navigateMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Next Approval"),
                action: #selector(OrbitMacAppDelegate.jumpNextAttentionAction(_:)),
                shortcutId: .nextAttention,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        navigateMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Personal Agent"),
                action: #selector(OrbitMacAppDelegate.openPersonalAgentAction(_:)),
                shortcutId: .openGlobalOverview,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        navigateMenu.addItem(.separator())

        navigateMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Refresh Fleet"),
                action: #selector(OrbitMacAppDelegate.refreshFleetAction(_:)),
                keyEquivalent: "r",
                modifiers: [.command],
                target: delegate
            )
        )
        navigateMenuItem.submenu = navigateMenu
        mainMenu.addItem(navigateMenuItem)

        // 6. View Menu (Panes, Inspector Tabs & Native Zoom `⌘=` / `⌘-` / `⌘0`)
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: OrbitL10n.tr("View"))
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Toggle Sidebar"),
                action: #selector(OrbitMacAppDelegate.toggleSidebarAction(_:)),
                shortcutId: .toggleSidebar,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Toggle Overview"),
                action: #selector(OrbitMacAppDelegate.toggleOverviewAction(_:)),
                shortcutId: .toggleOverviewHud,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Toggle Inspector"),
                action: #selector(OrbitMacAppDelegate.toggleInspectorAction(_:)),
                shortcutId: .toggleSidePanel,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(.separator())

        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("New Side Tab"),
                action: #selector(OrbitMacAppDelegate.newSideTabAction(_:)),
                shortcutId: .newSideTab,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Reopen Closed Side Tab"),
                action: #selector(OrbitMacAppDelegate.reopenClosedSideTabAction(_:)),
                shortcutId: .reopenClosedSideTab,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Close Active Side Tab"),
                action: #selector(OrbitMacAppDelegate.closeActiveSideTabAction(_:)),
                keyEquivalent: "w",
                modifiers: [.command, .control],
                target: delegate
            )
        )
        viewMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Previous Side Tab"),
                action: #selector(OrbitMacAppDelegate.prevSideTabAction(_:)),
                keyEquivalent: "[",
                modifiers: [.command, .shift],
                target: delegate
            )
        )
        viewMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Next Side Tab"),
                action: #selector(OrbitMacAppDelegate.nextSideTabAction(_:)),
                keyEquivalent: "]",
                modifiers: [.command, .shift],
                target: delegate
            )
        )
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Toggle Diff Review"),
                action: #selector(OrbitMacAppDelegate.toggleDiffTabAction(_:)),
                shortcutId: .toggleDiff,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Toggle Terminal"),
                action: #selector(OrbitMacAppDelegate.toggleTerminalTabAction(_:)),
                shortcutId: .toggleTerminal,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(
            makeShortcutItem(
                title: OrbitL10n.tr("Side Question"),
                action: #selector(OrbitMacAppDelegate.toggleSideQuestionAction(_:)),
                shortcutId: .toggleSideQuestion,
                shortcuts: shortcuts,
                target: delegate
            )
        )
        viewMenu.addItem(.separator())

        // Native macOS Zoom In uses `⌘=` (no Shift required on US keyboards).
        viewMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Zoom In"),
                action: #selector(OrbitMacAppDelegate.zoomInAction(_:)),
                keyEquivalent: "=",
                modifiers: [.command],
                target: delegate
            )
        )
        viewMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Zoom Out"),
                action: #selector(OrbitMacAppDelegate.zoomOutAction(_:)),
                keyEquivalent: "-",
                modifiers: [.command],
                target: delegate
            )
        )
        viewMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Actual Size"),
                action: #selector(OrbitMacAppDelegate.resetZoomAction(_:)),
                keyEquivalent: "0",
                modifiers: [.command],
                target: delegate
            )
        )
        viewMenu.addItem(.separator())

        let fullScreenItem = viewMenu.addItem(
            withTitle: OrbitL10n.tr("Enter Full Screen"),
            action: #selector(NSWindow.toggleFullScreen(_:)),
            keyEquivalent: "f"
        )
        fullScreenItem.keyEquivalentModifierMask = [.command, .control]
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // 7. Window Menu (Native macOS Tabbing)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: OrbitL10n.tr("Window"))
        windowMenu.addItem(
            withTitle: OrbitL10n.tr("Minimize"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: OrbitL10n.tr("Zoom"),
            action: #selector(NSWindow.performZoom(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        let nextTab = windowMenu.addItem(
            withTitle: OrbitL10n.tr("Show Next Tab"),
            action: #selector(NSWindow.selectNextTab(_:)),
            keyEquivalent: "\t"
        )
        nextTab.keyEquivalentModifierMask = [.control]
        let prevTab = windowMenu.addItem(
            withTitle: OrbitL10n.tr("Show Previous Tab"),
            action: #selector(NSWindow.selectPreviousTab(_:)),
            keyEquivalent: "\t"
        )
        prevTab.keyEquivalentModifierMask = [.control, .shift]
        windowMenu.addItem(
            withTitle: OrbitL10n.tr("Merge All Windows"),
            action: #selector(NSWindow.mergeAllWindows(_:)),
            keyEquivalent: ""
        )
        windowMenu.addItem(.separator())
        windowMenu.addItem(
            withTitle: OrbitL10n.tr("Bring All to Front"),
            action: #selector(NSApplication.arrangeInFront(_:)),
            keyEquivalent: ""
        )
        NSApp.windowsMenu = windowMenu
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        // 8. Help Menu (`NSApp.helpMenu` enables native macOS Menu Search `⌘⇧/`)
        let helpMenuItem = NSMenuItem()
        let helpMenu = NSMenu(title: OrbitL10n.tr("Help"))
        helpMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Setup Guide"),
                action: #selector(OrbitMacAppDelegate.openOnboardingGuideAction(_:)),
                target: delegate
            )
        )
        helpMenu.addItem(.separator())
        helpMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("View Logs in Finder"),
                action: #selector(OrbitMacAppDelegate.revealLogsAction(_:)),
                target: delegate
            )
        )
        helpMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Restart Local Daemon"),
                action: #selector(OrbitMacAppDelegate.restartLocalDaemonAction(_:)),
                target: delegate
            )
        )
        helpMenu.addItem(.separator())
        helpMenu.addItem(
            makeItem(
                title: OrbitL10n.tr("Check for Updates…"),
                action: #selector(OrbitMacAppDelegate.checkForUpdatesAction(_:)),
                target: delegate
            )
        )
        NSApp.helpMenu = helpMenu
        helpMenuItem.submenu = helpMenu
        mainMenu.addItem(helpMenuItem)

        return mainMenu
    }

    // MARK: - Menu Item & Chord Helpers

    private static func makeItem(
        title: String,
        action: Selector,
        keyEquivalent: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        target: AnyObject
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        if !keyEquivalent.isEmpty {
            item.keyEquivalentModifierMask = modifiers
        }
        item.target = target
        return item
    }

    private static func makeShortcutItem(
        title: String,
        action: Selector,
        shortcutId: OrbitShortcutActionId,
        shortcuts: OrbitMacShortcutStore,
        target: AnyObject
    ) -> NSMenuItem {
        let chord = shortcuts.effectiveChord(for: shortcutId)
        let mapped = menuKeyBinding(for: chord)
        return makeItem(
            title: title,
            action: action,
            keyEquivalent: mapped.keyEquivalent,
            modifiers: mapped.modifiers,
            target: target
        )
    }

    static func menuKeyBinding(for chord: OrbitKeyChord) -> (keyEquivalent: String, modifiers: NSEvent.ModifierFlags) {
        var mask: NSEvent.ModifierFlags = []
        if chord.modifiers.contains(.mod) { mask.insert(.command) }
        if chord.modifiers.contains(.control) { mask.insert(.control) }
        if chord.modifiers.contains(.option) { mask.insert(.option) }
        if chord.modifiers.contains(.shift) { mask.insert(.shift) }

        let keyEquivalent: String
        switch chord.key {
        case "ArrowLeft":
            keyEquivalent = UnicodeScalar(NSLeftArrowFunctionKey).map(String.init) ?? ""
        case "ArrowRight":
            keyEquivalent = UnicodeScalar(NSRightArrowFunctionKey).map(String.init) ?? ""
        case "ArrowUp":
            keyEquivalent = UnicodeScalar(NSUpArrowFunctionKey).map(String.init) ?? ""
        case "ArrowDown":
            keyEquivalent = UnicodeScalar(NSDownArrowFunctionKey).map(String.init) ?? ""
        case "Backspace":
            keyEquivalent = UnicodeScalar(NSBackspaceCharacter).map(String.init) ?? ""
        case "Delete":
            keyEquivalent = UnicodeScalar(NSDeleteFunctionKey).map(String.init) ?? ""
        case "Tab":
            keyEquivalent = "\t"
        case "Space":
            keyEquivalent = " "
        case "Enter":
            keyEquivalent = "\r"
        case "Escape":
            keyEquivalent = "\u{1B}"
        default:
            if chord.key.hasPrefix("F"),
               let fnNum = Int(chord.key.dropFirst()),
               (1...12).contains(fnNum),
               let mappedFunctionKey = UnicodeScalar(NSF1FunctionKey + (fnNum - 1)).map(String.init) {
                keyEquivalent = mappedFunctionKey
            } else if chord.key.count == 1, let ch = chord.key.first, ch.isASCII && ch.isLetter {
                keyEquivalent = String(ch).lowercased()
            } else {
                keyEquivalent = chord.key
            }
        }
        return (keyEquivalent, mask)
    }
}
