import AppKit
import Observation
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native AppKit Window & Automatic Liquid Glass Split Shell

@MainActor
final class MainWorkspaceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private enum ToolbarID {
        static let toolbar = NSToolbar.Identifier("OrbitMacMainToolbar")
        static let toggleSidebar = NSToolbarItem.Identifier("orbit.toggleSidebar")
        static let titleBreadcrumb = NSToolbarItem.Identifier("orbit.titleBreadcrumb")
        static let commandPalette = NSToolbarItem.Identifier("orbit.commandPalette")
        static let newSession = NSToolbarItem.Identifier("orbit.newSession")
        static let toggleInspector = NSToolbarItem.Identifier("orbit.toggleInspector")
    }

    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let onOpenCommandPalette: () -> Void
    private let onOpenSettings: () -> Void

    var onWindowWillClose: (() -> Void)?

    private let splitViewController = NSSplitViewController()
    private let sidebarHostController: NSHostingController<OrbitMacSidebarHostView>
    private let stageController: OrbitStageContainerViewController
    private let inspectorHostController: NSHostingController<OrbitMacInspectorView>
    private let sidebarSplitItem: NSSplitViewItem
    private let stageSplitItem: NSSplitViewItem
    private let inspectorSplitItem: NSSplitViewItem

    private var focusSidebarSearchNonce: Int = 0
    private var isObservingInspector = false

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        isPrimaryWindow: Bool = true,
        onOpenCommandPalette: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.onOpenCommandPalette = onOpenCommandPalette
        self.onOpenSettings = onOpenSettings

        // Construct all 3 panes cleanly with zero implicitly unwrapped optionals (`!`).
        self.sidebarHostController = NSHostingController(
            rootView: OrbitMacSidebarHostView(
                store: store,
                preferences: preferences,
                focusSearchNonce: 0,
                onOpenSettings: onOpenSettings
            )
        )
        self.stageController = OrbitStageContainerViewController(store: store, preferences: preferences)

        var closeInspectorHandler: (() -> Void)?
        self.inspectorHostController = NSHostingController(
            rootView: OrbitMacInspectorView(
                store: store,
                preferences: preferences,
                onClose: { closeInspectorHandler?() }
            )
        )

        // 1. Leading Translucent Sidebar — automatic macOS 14/15 vibrancy & macOS 26/27 Liquid Glass!
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHostController)
        sidebarItem.minimumThickness = 220
        sidebarItem.maximumThickness = 340
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        self.sidebarSplitItem = sidebarItem

        // 2. Center Focused 120Hz StreamStage
        let stageItem = NSSplitViewItem(viewController: stageController)
        stageItem.minimumThickness = 420
        stageItem.holdingPriority = .defaultLow
        self.stageSplitItem = stageItem

        // 3. Trailing On-Demand Right Inspector (starts collapsed for calm 2-column resting layout!)
        let inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHostController)
        inspectorItem.minimumThickness = CGFloat(OrbitSidePanelScopeModel.minWidth)
        inspectorItem.maximumThickness = 680
        inspectorItem.canCollapse = true
        inspectorItem.isCollapsed = !store.sidePanel.isOpen
        self.inspectorSplitItem = inspectorItem

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Orbit"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.tabbingMode = .preferred
        window.minSize = NSSize(width: 900, height: 600)
        window.center()
        if isPrimaryWindow {
            window.setFrameAutosaveName("OrbitMainWindow")
        }

        super.init(window: window)
        window.delegate = self

        closeInspectorHandler = { [weak self] in
            self?.setInspectorCollapsed(true)
        }
        inspectorHostController.rootView = OrbitMacInspectorView(
            store: store,
            preferences: preferences,
            onClose: { [weak self] in self?.setInspectorCollapsed(true) }
        )

        splitViewController.addSplitViewItem(sidebarSplitItem)
        splitViewController.addSplitViewItem(stageSplitItem)
        splitViewController.addSplitViewItem(inspectorSplitItem)

        configureToolbar(on: window)
        window.contentViewController = splitViewController

        isObservingInspector = true
        observeInspectorOpenState()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configureToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: ToolbarID.toolbar)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
    }

    // MARK: - Public Window Actions

    func toggleSidebar() {
        splitViewController.toggleSidebar(nil)
    }

    func toggleInspector() {
        if store.activeScope != nil {
            if !store.sidePanel.isOpen && store.sidePanel.tabs.isEmpty {
                store.openInspectorTab(.overview)
            } else {
                store.sidePanel.toggleOpen()
            }
            setInspectorCollapsed(!store.sidePanel.isOpen)
        } else {
            setInspectorCollapsed(!inspectorSplitItem.isCollapsed)
        }
    }

    func focusComposer() {
        stageController.focusComposer()
    }

    func performStageFind() {
        stageController.performFindBarAction()
    }

    func focusSidebarSearch() {
        if sidebarSplitItem.isCollapsed {
            splitViewController.toggleSidebar(nil)
        }
        focusSidebarSearchNonce &+= 1
        sidebarHostController.rootView = OrbitMacSidebarHostView(
            store: store,
            preferences: preferences,
            focusSearchNonce: focusSidebarSearchNonce,
            onOpenSettings: onOpenSettings
        )
    }

    private func setInspectorCollapsed(_ collapsed: Bool) {
        if let scope = store.activeScope, store.sidePanel.isOpen == collapsed {
            store.sidePanel.setOpen(!collapsed, in: scope)
        }
        if inspectorSplitItem.isCollapsed != collapsed {
            inspectorSplitItem.animator().isCollapsed = collapsed
        }
        if !collapsed {
            Task { @MainActor [weak self] in
                await self?.store.refreshActiveInspectorContent()
            }
        }
    }

    private func observeInspectorOpenState() {
        guard isObservingInspector else { return }
        withObservationTracking {
            _ = store.sidePanel.isOpen
            _ = store.sidePanel.activeScope
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingInspector else { return }
                let desiredCollapsed = !self.store.sidePanel.isOpen
                if self.inspectorSplitItem.isCollapsed != desiredCollapsed {
                    self.inspectorSplitItem.animator().isCollapsed = desiredCollapsed
                }
                self.observeInspectorOpenState()
            }
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        isObservingInspector = false
        onWindowWillClose?()
    }

    // MARK: - NSToolbarDelegate (Serene Raycast-Inspired Unified Toolbar)

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ToolbarID.toggleSidebar,
            .sidebarTrackingSeparator,
            ToolbarID.titleBreadcrumb,
            .flexibleSpace,
            ToolbarID.commandPalette,
            ToolbarID.newSession,
            ToolbarID.toggleInspector,
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            ToolbarID.toggleSidebar,
            .sidebarTrackingSeparator,
            ToolbarID.titleBreadcrumb,
            .flexibleSpace,
            ToolbarID.commandPalette,
            ToolbarID.newSession,
            ToolbarID.toggleInspector,
        ]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.toggleSidebar:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Sidebar")
            item.toolTip = OrbitL10n.tr("Toggle Sidebar (⌥⌘S)")
            item.image = NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: OrbitL10n.tr("Sidebar"))
            item.target = self
            item.action = #selector(handleToggleSidebarToolbar(_:))
            return item

        case ToolbarID.titleBreadcrumb:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let hosting = NSHostingView(
                rootView: OrbitMacToolbarBreadcrumbView(store: store, preferences: preferences)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 28)
            item.view = hosting
            return item

        case ToolbarID.commandPalette:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Search")
            item.toolTip = OrbitL10n.tr("Command Palette (⌘K)")
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: OrbitL10n.tr("Search"))
            item.target = self
            item.action = #selector(handleCommandPaletteToolbar(_:))
            return item

        case ToolbarID.newSession:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("New Session")
            item.toolTip = OrbitL10n.tr("New Session (⌘N)")
            item.image = NSImage(systemSymbolName: "square.and.pencil", accessibilityDescription: OrbitL10n.tr("New Session"))
            item.target = self
            item.action = #selector(handleNewSessionToolbar(_:))
            return item

        case ToolbarID.toggleInspector:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Inspector")
            item.toolTip = OrbitL10n.tr("Toggle Inspector (⌘\\)")
            item.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: OrbitL10n.tr("Inspector"))
            item.target = self
            item.action = #selector(handleToggleInspectorToolbar(_:))
            return item

        default:
            return nil
        }
    }

    @objc private func handleToggleSidebarToolbar(_ sender: Any?) {
        toggleSidebar()
    }

    @objc private func handleCommandPaletteToolbar(_ sender: Any?) {
        onOpenCommandPalette()
    }

    @objc private func handleNewSessionToolbar(_ sender: Any?) {
        store.startNewSessionDraft()
        focusComposer()
    }

    @objc private func handleToggleInspectorToolbar(_ sender: Any?) {
        toggleInspector()
    }
}

private struct OrbitMacToolbarBreadcrumbView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let title = store.isDraftNewSession
            ? OrbitL10n.tr("New Session")
            : (store.activeAgent?.title.isEmpty == false ? store.activeAgent?.title ?? "Orbit" : "Orbit")

        HStack(spacing: 8) {
            if let agent = store.activeAgent {
                OrbitProviderIcon(provider: agent.provider, size: 15)
            }
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)

            if let branch = store.activeBranch, !branch.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9.5, weight: .medium))
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(palette.subtleFill, in: Capsule())
            }

            if store.isActiveAgentBusy {
                Circle()
                    .fill(palette.direct)
                    .frame(width: 6, height: 6)
            }
            Spacer(minLength: 0)
        }
        .environment(\.orbitPalette, palette)
    }
}
