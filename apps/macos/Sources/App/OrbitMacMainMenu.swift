import AppKit

/// Authentic native macOS menu bar with standard HIG shortcuts and zero WebView overrides.
@MainActor
enum OrbitMacMainMenu {
    private static let quickDispatchMenuItemTag = 4041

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

        // 1. Orbit App Menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "Orbit")
        appMenu.addItem(withTitle: OrbitL10n.tr("About Orbit"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        let updatesItem = NSMenuItem(
            title: OrbitL10n.tr("Check for Updates…"),
            action: #selector(OrbitMacAppDelegate.checkForUpdatesAction(_:)),
            keyEquivalent: ""
        )
        updatesItem.target = delegate
        appMenu.addItem(updatesItem)
        appMenu.addItem(.separator())

        let settingsItem = NSMenuItem(
            title: OrbitL10n.tr("Settings…"),
            action: #selector(OrbitMacAppDelegate.openSettingsWindow(_:)),
            keyEquivalent: ","
        )
        settingsItem.target = delegate
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())

        let servicesItem = NSMenuItem(title: OrbitL10n.tr("Services"), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(.separator())

        appMenu.addItem(withTitle: OrbitL10n.tr("Hide Orbit"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: OrbitL10n.tr("Hide Others"), action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: OrbitL10n.tr("Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: OrbitL10n.tr("Quit Orbit"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // 2. File Menu
        let fileMenuItem = NSMenuItem()
        let fileMenu = NSMenu(title: OrbitL10n.tr("File"))
        let newSessionItem = NSMenuItem(
            title: OrbitL10n.tr("New Session"),
            action: #selector(OrbitMacAppDelegate.startNewSessionAction(_:)),
            keyEquivalent: "n"
        )
        newSessionItem.target = delegate
        fileMenu.addItem(newSessionItem)

        let newWindowItem = NSMenuItem(
            title: OrbitL10n.tr("New Window"),
            action: #selector(OrbitMacAppDelegate.openNewWorkspaceWindow(_:)),
            keyEquivalent: "n"
        )
        newWindowItem.keyEquivalentModifierMask = [.command, .shift]
        newWindowItem.target = delegate
        fileMenu.addItem(newWindowItem)

        fileMenu.addItem(.separator())
        let paletteItem = NSMenuItem(
            title: OrbitL10n.tr("Command Palette…"),
            action: #selector(OrbitMacAppDelegate.toggleCommandPalette(_:)),
            keyEquivalent: "k"
        )
        paletteItem.target = delegate
        fileMenu.addItem(paletteItem)

        let quickDispatchItem = NSMenuItem(
            title: OrbitL10n.tr("Quick Dispatch…"),
            action: #selector(OrbitMacAppDelegate.toggleQuickPromptPanel(_:)),
            keyEquivalent: delegate.preferences.globalHotkeyPreset.menuKeyEquivalent
        )
        quickDispatchItem.keyEquivalentModifierMask = delegate.preferences.globalHotkeyPreset.menuModifierMask
        quickDispatchItem.tag = quickDispatchMenuItemTag
        quickDispatchItem.target = delegate
        fileMenu.addItem(quickDispatchItem)

        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: OrbitL10n.tr("Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu
        mainMenu.addItem(fileMenuItem)

        // 3. Edit Menu (Standard Responder Chain + Stage Find `⌘F`)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: OrbitL10n.tr("Edit"))
        editMenu.addItem(withTitle: OrbitL10n.tr("Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: OrbitL10n.tr("Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: OrbitL10n.tr("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: OrbitL10n.tr("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: OrbitL10n.tr("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: OrbitL10n.tr("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())

        let findItem = NSMenuItem(
            title: OrbitL10n.tr("Find in Conversation…"),
            action: #selector(OrbitMacAppDelegate.focusStageFindAction(_:)),
            keyEquivalent: "f"
        )
        findItem.target = delegate
        editMenu.addItem(findItem)

        let searchSidebarItem = NSMenuItem(
            title: OrbitL10n.tr("Filter Sidebar…"),
            action: #selector(OrbitMacAppDelegate.focusSidebarSearchAction(_:)),
            keyEquivalent: "f"
        )
        searchSidebarItem.keyEquivalentModifierMask = [.command, .shift]
        searchSidebarItem.target = delegate
        editMenu.addItem(searchSidebarItem)

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        // 4. View Menu
        let viewMenuItem = NSMenuItem()
        let viewMenu = NSMenu(title: OrbitL10n.tr("View"))
        let toggleSidebar = NSMenuItem(
            title: OrbitL10n.tr("Toggle Sidebar"),
            action: #selector(OrbitMacAppDelegate.toggleSidebarAction(_:)),
            keyEquivalent: "s"
        )
        toggleSidebar.keyEquivalentModifierMask = [.command, .option]
        toggleSidebar.target = delegate
        viewMenu.addItem(toggleSidebar)

        let toggleInspector = NSMenuItem(
            title: OrbitL10n.tr("Toggle Inspector"),
            action: #selector(OrbitMacAppDelegate.toggleInspectorAction(_:)),
            keyEquivalent: "\\"
        )
        toggleInspector.target = delegate
        viewMenu.addItem(toggleInspector)

        let openTerminalTab = NSMenuItem(
            title: OrbitL10n.tr("New Terminal Tab"),
            action: #selector(OrbitMacAppDelegate.openTerminalTabAction(_:)),
            keyEquivalent: "t"
        )
        openTerminalTab.target = delegate
        viewMenu.addItem(openTerminalTab)

        let reopenTab = NSMenuItem(
            title: OrbitL10n.tr("Reopen Closed Tab"),
            action: #selector(OrbitMacAppDelegate.reopenClosedSidePanelTabAction(_:)),
            keyEquivalent: "T"
        )
        reopenTab.target = delegate
        viewMenu.addItem(reopenTab)

        viewMenu.addItem(.separator())

        let refreshItem = NSMenuItem(
            title: OrbitL10n.tr("Refresh Fleet"),
            action: #selector(OrbitMacAppDelegate.refreshFleetAction(_:)),
            keyEquivalent: "r"
        )
        refreshItem.target = delegate
        viewMenu.addItem(refreshItem)

        viewMenu.addItem(.separator())
        let zoomIn = NSMenuItem(title: OrbitL10n.tr("Zoom In"), action: #selector(OrbitMacAppDelegate.zoomInAction(_:)), keyEquivalent: "+")
        zoomIn.target = delegate
        viewMenu.addItem(zoomIn)

        let zoomOut = NSMenuItem(title: OrbitL10n.tr("Zoom Out"), action: #selector(OrbitMacAppDelegate.zoomOutAction(_:)), keyEquivalent: "-")
        zoomOut.target = delegate
        viewMenu.addItem(zoomOut)

        let zoomReset = NSMenuItem(title: OrbitL10n.tr("Actual Size"), action: #selector(OrbitMacAppDelegate.resetZoomAction(_:)), keyEquivalent: "0")
        zoomReset.target = delegate
        viewMenu.addItem(zoomReset)

        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: OrbitL10n.tr("Enter Full Screen"), action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]
        viewMenuItem.submenu = viewMenu
        mainMenu.addItem(viewMenuItem)

        // 5. Window Menu (Native macOS Tabbing!)
        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: OrbitL10n.tr("Window"))
        windowMenu.addItem(withTitle: OrbitL10n.tr("Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: OrbitL10n.tr("Zoom"), action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: OrbitL10n.tr("Show Next Tab"), action: #selector(NSWindow.selectNextTab(_:)), keyEquivalent: "\t").keyEquivalentModifierMask = [.control]
        windowMenu.addItem(withTitle: OrbitL10n.tr("Show Previous Tab"), action: #selector(NSWindow.selectPreviousTab(_:)), keyEquivalent: "\t").keyEquivalentModifierMask = [.control, .shift]
        windowMenu.addItem(withTitle: OrbitL10n.tr("Merge All Windows"), action: #selector(NSWindow.mergeAllWindows(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: OrbitL10n.tr("Bring All to Front"), action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        return mainMenu
    }
}
