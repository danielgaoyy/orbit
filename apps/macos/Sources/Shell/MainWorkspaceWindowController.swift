import AppKit
import Observation
import os
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native AppKit Window & Automatic Liquid Glass Split Shell

@MainActor
@Observable
final class OrbitMacWindowSheetHostState {
    var isActiveHost: Bool = false
}

private final class OrbitNonInteractiveOverlayHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class OrbitAutoPassThroughHostingView<Content: View>: NSHostingView<Content> {
    var isInteractive: () -> Bool = { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive(), bounds.height > 1, bounds.width > 1 else {
            return nil
        }
        return super.hitTest(point)
    }
}

private final class OrbitEventMonitorHolder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Any?>(initialState: nil)

    func store(_ monitor: Any?) {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = monitor
            return old
        }
        Self.removeIfNeeded(previous)
    }

    func invalidate() {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = nil
            return old
        }
        Self.removeIfNeeded(previous)
    }

    deinit {
        invalidate()
    }

    private struct MonitorBox: @unchecked Sendable {
        let token: Any
    }

    private static func removeIfNeeded(_ monitor: Any?) {
        guard let monitor else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(monitor)
        } else {
            let box = MonitorBox(token: monitor)
            DispatchQueue.main.async {
                NSEvent.removeMonitor(box.token)
            }
        }
    }
}

@MainActor
private final class OrbitMainWorkspaceWindow: NSWindow {
    override func performClose(_ sender: Any?) {
        if attachedSheet == nil,
           let controller = windowController as? MainWorkspaceWindowController {
            if controller.isMediaLightboxPresented {
                controller.dismissMediaLightbox()
                return
            }
            if controller.shouldCloseActiveInspectorTabOnPerformClose {
                controller.closeActiveInspectorTabFromWindowClose()
                return
            }
        }
        super.performClose(sender)
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(NSWindow.performClose(_:)),
           attachedSheet == nil,
           let controller = windowController as? MainWorkspaceWindowController {
            if controller.isMediaLightboxPresented {
                menuItem.title = OrbitL10n.tr("Close Preview")
                return true
            }
            if controller.shouldCloseActiveInspectorTabOnPerformClose {
                menuItem.title = OrbitL10n.tr("Close Tab")
                return true
            }
            menuItem.title = OrbitL10n.tr("Close Window")
        }
        return super.validateMenuItem(menuItem)
    }
}

@MainActor
final class MainWorkspaceWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    enum ToolbarID {
        static let toolbar = NSToolbar.Identifier("OrbitMacMainToolbar")
        static let titleBreadcrumb = NSToolbarItem.Identifier("orbit.titleBreadcrumb")
        static let commandPalette = NSToolbarItem.Identifier("orbit.commandPalette")
        static let updateAvailable = NSToolbarItem.Identifier("orbit.updateAvailable")
        static let toggleOverview = NSToolbarItem.Identifier("orbit.toggleOverview")
        static let toggleInspector = NSToolbarItem.Identifier("orbit.toggleInspector")
        static let conversationActions = NSToolbarItem.Identifier("orbit.conversationActions")
    }

    static let defaultWindowSize = NSSize(width: 1440, height: 880)
    static let minWindowSize = NSSize(width: 680, height: 560)
    static let windowAutosaveName = NSWindow.FrameAutosaveName("OrbitMainWindow")
    static let splitViewAutosaveName = NSSplitView.AutosaveName("OrbitMacMainSplitView")
    static let defaultSidebarWidthMigrationKey = "orbit.macos.migratedDefaultSidebarWidth280.v1"

    static let defaultSidebarWidth: CGFloat = 280
    static let minSidebarWidth: CGFloat = 240
    static let maxSidebarWidth: CGFloat = 420
    private static let legacyDefaultSidebarWidths: [CGFloat] = [240, 248, 256, 260, 276]
    static let minStageWidth: CGFloat = 360
    static let maxInspectorWidth: CGFloat = 1400
    static let sidebarAutoCollapseWidth: CGFloat = 800
    static let sidebarAutoRestoreWidth: CGFloat = 824

    static func savedSidebarWidth(fromAutosavedFrames frames: [String]) -> CGFloat? {
        guard let first = frames.first else { return nil }
        let parts = first.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 3, let width = Double(parts[2]), width.isFinite else { return nil }
        return CGFloat(width)
    }

    static func shouldApplyDefaultSidebarWidth(
        autosavedFrames: [String]?,
        hasMigratedDefaultWidth: Bool
    ) -> Bool {
        guard let autosavedFrames, !autosavedFrames.isEmpty else {
            return true
        }
        guard !hasMigratedDefaultWidth else {
            return false
        }
        guard let savedWidth = savedSidebarWidth(fromAutosavedFrames: autosavedFrames) else {
            return true
        }
        return legacyDefaultSidebarWidths.contains { abs(savedWidth - $0) <= 1.0 }
    }

    static func resolveInitialWindowSize(visibleScreenSize: NSSize?) -> NSSize {
        guard let screen = visibleScreenSize, screen.width > 0, screen.height > 0 else {
            return defaultWindowSize
        }
        let margin: CGFloat = 48
        let maxWidth = max(minWindowSize.width, screen.width - margin)
        let maxHeight = max(minWindowSize.height, screen.height - margin)
        let width = min(defaultWindowSize.width, maxWidth)
        var height = min(defaultWindowSize.height, maxHeight)
        let targetRatio = defaultWindowSize.width / defaultWindowSize.height
        if width / height < 1.45 {
            height = max(minWindowSize.height, floor(width / targetRatio))
        }
        return NSSize(width: width, height: height)
    }

    static let defaultToolbarItemIdentifiers: [NSToolbarItem.Identifier] = [
        .toggleSidebar,
        .flexibleSpace,
        ToolbarID.commandPalette,
        .sidebarTrackingSeparator,
        ToolbarID.titleBreadcrumb,
        .flexibleSpace,
        ToolbarID.toggleOverview,
        ToolbarID.toggleInspector,
    ]

    private static weak var activeSheetHost: MainWorkspaceWindowController?
    private static let liveControllers = NSHashTable<MainWorkspaceWindowController>.weakObjects()

    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let isPrimaryWindow: Bool
    private let windowAutosaveName: NSWindow.FrameAutosaveName
    private let splitViewAutosaveName: NSSplitView.AutosaveName
    private let sidebarMigrationDefaultsKey: String
    private let onOpenCommandPalette: () -> Void
    private let onOpenSettings: () -> Void

    var onWindowWillClose: (() -> Void)?

    private let splitViewController = NSSplitViewController()
    private let inspectorHostState = OrbitMacInspectorHostState()
    private let sheetHostState = OrbitMacWindowSheetHostState()
    private let sidebarHostController: NSHostingController<OrbitMacSidebarView>
    private let stageController: OrbitStageContainerViewController
    private let inspectorHostController: NSHostingController<OrbitMacInspectorView>
    private let sidebarSplitItem: NSSplitViewItem
    private let stageSplitItem: NSSplitViewItem
    private let inspectorSplitItem: NSSplitViewItem

    private final class WindowActionBox {
        var onNewSession: ((String?, String?) -> Void)?
        var onCloseInspector: (() -> Void)?
    }

    private let actionBox = WindowActionBox()
    private var isObservingWindowState = false
    private var isSyncingInspectorCollapse = false
    private var isInspectorCollapseAnimating = false
    private var isApplyingStoredInspectorWidth = false
    private var inspectorCollapsedObservation: NSKeyValueObservation?
    nonisolated(unsafe) private var splitResizeObserver: NSObjectProtocol?
    private var hasAppliedInitialSidebarWidth = false
    private var sidebarAutoCollapsedForNarrowWidth = false
    private var inspectorAutoCollapsedForNarrowWidth = false
    private var isUpdatingResponsiveSidebar = false
    private let windowDoubleClickMonitor = OrbitEventMonitorHolder()
    private var suppressNextTitlebarDoubleClickUp = false
    private var isZoomHudVisible = false
    private weak var overviewToolbarItem: NSToolbarItem?
    private weak var inspectorToolbarItem: NSToolbarItem?

    private var connectionBannerHost: OrbitAutoPassThroughHostingView<OrbitMacShellConnectionBannerHost>?
    private var toastBannerHost: OrbitAutoPassThroughHostingView<OrbitMacShellToastBannerHost>?
    private var zoomHudHost: OrbitAutoPassThroughHostingView<OrbitMacShellZoomHUDHost>?
    private var sheetBridgeHost: OrbitNonInteractiveOverlayHostingView<OrbitMacWindowSheetsBridgeView>?
    private let mediaLightboxController: OrbitMacInWindowMediaLightboxController
    private var mediaLightboxHost: OrbitAutoPassThroughHostingView<OrbitMacInWindowMediaLightboxOverlayView>?
    private weak var savedResponderBeforeLightbox: NSResponder?

    var isMediaLightboxPresented: Bool {
        mediaLightboxController.isPresented
    }

    var shouldCloseActiveInspectorTabOnPerformClose: Bool {
        guard store.sidePanel.isActiveScopeOpen, !inspectorSplitItem.isCollapsed else {
            return false
        }
        let isFocused = store.workbench.isInspectorFocused || isResponderInsideInspector(window?.firstResponder)
        guard isFocused else { return false }
        if !store.sidePanel.tabs.isEmpty {
            return true
        }
        if let scope = store.activeInspectorScope {
            return store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false
        }
        return false
    }

    func closeActiveInspectorTabFromWindowClose() {
        guard store.sidePanel.isActiveScopeOpen else { return }
        if let scope = store.activeInspectorScope,
           (store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false),
           !store.sidePanel.tabs.isEmpty {
            store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = false
            return
        }
        store.workbench.inspectorCloseActiveTabNonce &+= 1
    }

    func presentMediaLightbox(item: OrbitMacMediaPreviewItem) {
        if !mediaLightboxController.isPresented {
            if let currentResponder = window?.firstResponder, currentResponder !== window {
                savedResponderBeforeLightbox = currentResponder
            } else {
                savedResponderBeforeLightbox = nil
            }
            window?.makeFirstResponder(nil)
        }
        mediaLightboxController.hostWindow = window
        mediaLightboxController.present(item: item)
    }

    func dismissMediaLightbox() {
        mediaLightboxController.dismiss()
        restoreResponderAfterLightboxIfNeeded()
    }

    private func restoreResponderAfterLightboxIfNeeded() {
        guard let window, let saved = savedResponderBeforeLightbox else { return }
        savedResponderBeforeLightbox = nil
        guard window.firstResponder === window || window.firstResponder == nil else { return }
        if let view = saved as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor {
            window.makeFirstResponder(view)
        }
    }

    private lazy var conversationActionsMenu: NSMenu = {
        let menu = NSMenu(title: OrbitL10n.tr("Conversation Actions"))
        menu.delegate = self
        return menu
    }()

    var sidebarThicknessLimits: (min: CGFloat, max: CGFloat) {
        (sidebarSplitItem.minimumThickness, sidebarSplitItem.maximumThickness)
    }

    var currentSidebarWidth: CGFloat {
        splitViewController.splitView.arrangedSubviews.first?.frame.width
            ?? sidebarHostController.view.frame.width
    }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        isPrimaryWindow: Bool = true,
        windowAutosaveName: NSWindow.FrameAutosaveName = MainWorkspaceWindowController.windowAutosaveName,
        splitViewAutosaveName: NSSplitView.AutosaveName = MainWorkspaceWindowController.splitViewAutosaveName,
        sidebarMigrationDefaultsKey: String = MainWorkspaceWindowController.defaultSidebarWidthMigrationKey,
        onOpenCommandPalette: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.isPrimaryWindow = isPrimaryWindow
        self.windowAutosaveName = windowAutosaveName
        self.splitViewAutosaveName = splitViewAutosaveName
        self.sidebarMigrationDefaultsKey = sidebarMigrationDefaultsKey
        self.onOpenCommandPalette = onOpenCommandPalette
        self.onOpenSettings = onOpenSettings
        self.mediaLightboxController = OrbitMacInWindowMediaLightboxController(
            onSaveItem: { [weak store] mediaItem, destURL in
                store?.saveMediaItem(mediaItem, to: destURL)
            }
        )

        let initialWindowSize = Self.resolveInitialWindowSize(
            visibleScreenSize: (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size
        )

        // Construct all 3 panes ONCE via `actionBox` (zero duplicate `.rootView =` SwiftUI graph rebuilds!).
        let box = self.actionBox
        let initialInspectorOpen = store.sidePanel.isActiveScopeOpen
        self.inspectorHostState.isVisible = initialInspectorOpen

        self.sidebarHostController = NSHostingController(
            rootView: OrbitMacSidebarView(
                store: store,
                preferences: preferences,
                sheetHostState: self.sheetHostState,
                onNewSession: { hostId, cwd in box.onNewSession?(hostId, cwd) },
                onOpenSettings: onOpenSettings
            )
        )
        self.sidebarHostController.sizingOptions = []
        self.stageController = OrbitStageContainerViewController(
            store: store,
            preferences: preferences,
            onOpenSettings: onOpenSettings
        )

        self.inspectorHostController = NSHostingController(
            rootView: OrbitMacInspectorView(
                store: store,
                preferences: preferences,
                hostState: self.inspectorHostState,
                onClose: { box.onCloseInspector?() }
            )
        )
        self.inspectorHostController.sizingOptions = []

        // 1. Leading Translucent Sidebar — automatic macOS 14/15 vibrancy & macOS 26/27 Liquid Glass!
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarHostController)
        sidebarItem.minimumThickness = Self.minSidebarWidth
        sidebarItem.maximumThickness = Self.maxSidebarWidth
        sidebarItem.canCollapse = true
        sidebarItem.allowsFullHeightLayout = true
        self.sidebarSplitItem = sidebarItem

        // 2. Center Focused 120Hz StreamStage
        let stageItem = NSSplitViewItem(viewController: stageController)
        stageItem.minimumThickness = Self.minStageWidth
        stageItem.holdingPriority = .defaultLow
        stageItem.titlebarSeparatorStyle = .none
        self.stageSplitItem = stageItem

        // 3. Trailing On-Demand Right Inspector (starts collapsed for calm 2-column resting layout!)
        let inspectorItem = NSSplitViewItem(inspectorWithViewController: inspectorHostController)
        inspectorItem.minimumThickness = CGFloat(OrbitSidePanelScopeModel.minWidth)
        inspectorItem.maximumThickness = Self.maxInspectorWidth
        inspectorItem.canCollapse = true
        inspectorItem.isCollapsed = !initialInspectorOpen
        self.inspectorSplitItem = inspectorItem

        let window = OrbitMainWorkspaceWindow(
            contentRect: NSRect(origin: .zero, size: initialWindowSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Orbit"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        window.tabbingMode = .preferred
        window.minSize = Self.minWindowSize
        window.backgroundColor = NSColor(preferences.effectivePalette.canvas)

        super.init(window: window)
        mediaLightboxController.hostWindow = window
        mediaLightboxController.onDismissed = { [weak self] in
            self?.restoreResponderAfterLightboxIfNeeded()
        }
        window.delegate = self
        Self.liveControllers.add(self)

        if Self.activeSheetHost == nil || isPrimaryWindow {
            claimActiveSheetHost()
        }

        actionBox.onNewSession = { [weak self] hostId, cwd in
            self?.startNewSession(hostId: hostId, cwd: cwd)
        }
        actionBox.onCloseInspector = { [weak self] in
            self?.setInspectorCollapsed(true)
        }

        splitViewController.addSplitViewItem(sidebarSplitItem)
        splitViewController.addSplitViewItem(stageSplitItem)
        splitViewController.addSplitViewItem(inspectorSplitItem)

        // Install contentViewController & toolbar BEFORE restoring or applying initial window size
        // so AppKit's split-view fitting pass never overwrites our first-launch widescreen frame,
        // without setting `preferredContentSize` (which installs priority-501 constraints that lock NSWindow resizing!).
        window.contentViewController = splitViewController
        configureToolbar(on: window)
        installShellOverlaysAndSheets()

        var restoredAutosavedFrame = false
        if isPrimaryWindow {
            restoredAutosavedFrame = window.setFrameUsingName(windowAutosaveName)
            if restoredAutosavedFrame && window.frame.width < Self.minWindowSize.width {
                restoredAutosavedFrame = false
            }
            window.setFrameAutosaveName(windowAutosaveName)
        }
        if !restoredAutosavedFrame {
            window.setContentSize(initialWindowSize)
            window.center()
        }

        configureInitialSidebarWidthAndAutosave(initialInspectorOpen: initialInspectorOpen)
        installWindowDoubleClickMonitor()

        isObservingWindowState = true
        splitResizeObserver = NotificationCenter.default.addObserver(
            forName: NSSplitView.didResizeSubviewsNotification,
            object: splitViewController.splitView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSplitViewDidResizeSubviews()
            }
        }
        inspectorCollapsedObservation = inspectorSplitItem.observe(\.isCollapsed, options: [.new]) { [weak self] item, _ in
            let collapsed = item.isCollapsed
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleInspectorSplitCollapsedChanged(collapsed)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleInspectorSplitCollapsedChanged(collapsed)
                }
            }
        }
        observeInspectorOpenState()
        observeUpdaterAvailability()
        observeToolbarToggleBadges()
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        applyDefaultSidebarWidthIfNeeded()
        if !inspectorSplitItem.isCollapsed {
            applyStoredInspectorWidth(animated: false)
        }
        updateResponsiveSidebarCollapseIfNeeded()
        refreshNativeToolbarToggleAppearance()
    }

    private func claimActiveSheetHost() {
        Self.activeSheetHost?.sheetHostState.isActiveHost = false
        Self.activeSheetHost = self
        sheetHostState.isActiveHost = true
    }

    private func configureInitialSidebarWidthAndAutosave(initialInspectorOpen: Bool) {
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()

        guard isPrimaryWindow else {
            applyDefaultSidebarWidthIfNeeded()
            return
        }

        let savedSplitKey = "NSSplitView Subview Frames \(splitViewAutosaveName)"
        let defaults = UserDefaults.standard
        let savedFrames = defaults.stringArray(forKey: savedSplitKey)
        let hasMigrated = defaults.bool(forKey: sidebarMigrationDefaultsKey)
        let shouldResetToDefault = Self.shouldApplyDefaultSidebarWidth(
            autosavedFrames: savedFrames,
            hasMigratedDefaultWidth: hasMigrated
        )

        if shouldResetToDefault {
            // Clear stale/legacy default widths (e.g. 240pt) BEFORE attaching `autosaveName`
            // so AppKit never restores a pre-280pt sidebar width or locks in minimumThickness.
            defaults.removeObject(forKey: savedSplitKey)
            defaults.set(true, forKey: sidebarMigrationDefaultsKey)
            if !sidebarSplitItem.isCollapsed {
                splitView.setPosition(Self.defaultSidebarWidth, ofDividerAt: 0)
                splitView.layoutSubtreeIfNeeded()
            }
            splitView.autosaveName = splitViewAutosaveName
            if !sidebarSplitItem.isCollapsed {
                splitView.setPosition(Self.defaultSidebarWidth, ofDividerAt: 0)
                splitView.layoutSubtreeIfNeeded()
            }
            inspectorSplitItem.isCollapsed = !initialInspectorOpen
            if currentSidebarWidth >= Self.minSidebarWidth {
                hasAppliedInitialSidebarWidth = true
            }
            return
        }

        if !hasMigrated {
            defaults.set(true, forKey: sidebarMigrationDefaultsKey)
        }
        splitView.autosaveName = splitViewAutosaveName
        splitView.layoutSubtreeIfNeeded()
        inspectorSplitItem.isCollapsed = !initialInspectorOpen
        if currentSidebarWidth >= Self.minSidebarWidth {
            hasAppliedInitialSidebarWidth = true
        }
    }

    private func applyDefaultSidebarWidthIfNeeded() {
        guard !hasAppliedInitialSidebarWidth, !sidebarSplitItem.isCollapsed else { return }
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()
        splitView.setPosition(Self.defaultSidebarWidth, ofDividerAt: 0)
        splitView.layoutSubtreeIfNeeded()
        if currentSidebarWidth >= Self.minSidebarWidth {
            hasAppliedInitialSidebarWidth = true
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let token = splitResizeObserver {
            NotificationCenter.default.removeObserver(token)
        }
        windowDoubleClickMonitor.invalidate()
    }

    // MARK: - Shell Overlays & Native SwiftUI Sheet Host

    private func installShellOverlaysAndSheets() {
        stageController.loadViewIfNeeded()
        let stageView = stageController.view
        let splitView = splitViewController.view

        // 1. Top 6-Priority Connection Status Banner (pinned cleanly below unified toolbar over Stage).
        let bannerHost = OrbitAutoPassThroughHostingView(
            rootView: OrbitMacShellConnectionBannerHost(store: store, preferences: preferences)
        )
        bannerHost.sizingOptions = [.intrinsicContentSize]
        bannerHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bannerHost.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        bannerHost.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bannerHost.setContentHuggingPriority(.defaultLow, for: .vertical)
        bannerHost.translatesAutoresizingMaskIntoConstraints = false
        stageView.addSubview(bannerHost)
        NSLayoutConstraint.activate([
            bannerHost.leadingAnchor.constraint(equalTo: stageView.leadingAnchor),
            bannerHost.trailingAnchor.constraint(equalTo: stageView.trailingAnchor),
            bannerHost.topAnchor.constraint(equalTo: stageView.safeAreaLayoutGuide.topAnchor),
        ])
        connectionBannerHost = bannerHost

        // 2. Bottom-Center Interactive Toast Banner (strictly hit-tested only when a toast is active).
        let toastHost = OrbitAutoPassThroughHostingView(
            rootView: OrbitMacShellToastBannerHost(store: store, preferences: preferences)
        )
        toastHost.isInteractive = { [weak store] in
            store?.ui.activeToast != nil
        }
        toastHost.sizingOptions = [.intrinsicContentSize]
        toastHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toastHost.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        toastHost.setContentHuggingPriority(.defaultLow, for: .horizontal)
        toastHost.setContentHuggingPriority(.defaultLow, for: .vertical)
        toastHost.translatesAutoresizingMaskIntoConstraints = false
        stageView.addSubview(toastHost)
        NSLayoutConstraint.activate([
            toastHost.centerXAnchor.constraint(equalTo: stageView.centerXAnchor),
            toastHost.bottomAnchor.constraint(equalTo: stageView.bottomAnchor, constant: -22),
            toastHost.widthAnchor.constraint(lessThanOrEqualTo: stageView.widthAnchor, constant: -32),
        ])
        toastBannerHost = toastHost

        // 3. Center Ephemeral Zoom HUD (interactive when visible so -, +, Reset & hover work;
        // passes through all pointer/scroll events cleanly when hidden).
        let zoomHost = OrbitAutoPassThroughHostingView(
            rootView: OrbitMacShellZoomHUDHost(
                preferences: preferences,
                onVisibilityChanged: { [weak self] visible in
                    self?.isZoomHudVisible = visible
                }
            )
        )
        zoomHost.isInteractive = { [weak self] in
            self?.isZoomHudVisible ?? false
        }
        zoomHost.sizingOptions = [.intrinsicContentSize]
        zoomHost.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        zoomHost.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        zoomHost.translatesAutoresizingMaskIntoConstraints = false
        splitView.addSubview(zoomHost)
        NSLayoutConstraint.activate([
            zoomHost.centerXAnchor.constraint(equalTo: splitView.centerXAnchor),
            zoomHost.centerYAnchor.constraint(equalTo: splitView.centerYAnchor),
        ])
        zoomHudHost = zoomHost

        // 4. Zero-Footprint Native Sheet Presentation Anchor (strictly active on frontmost workspace window).
        let sheetHost = OrbitNonInteractiveOverlayHostingView(
            rootView: OrbitMacWindowSheetsBridgeView(
                store: store,
                preferences: preferences,
                hostState: sheetHostState
            )
        )
        sheetHost.sizingOptions = []
        sheetHost.translatesAutoresizingMaskIntoConstraints = false
        splitView.addSubview(sheetHost)
        NSLayoutConstraint.activate([
            sheetHost.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            sheetHost.topAnchor.constraint(equalTo: splitView.topAnchor),
            sheetHost.widthAnchor.constraint(equalToConstant: 1),
            sheetHost.heightAnchor.constraint(equalToConstant: 1),
        ])
        sheetBridgeHost = sheetHost

        // 5. Full-Window In-Window Media Lightbox Overlay (zero separate NSWindow; completely
        // pass-through with zero SwiftUI subtree when dismissed).
        let lightboxHost = OrbitAutoPassThroughHostingView(
            rootView: OrbitMacInWindowMediaLightboxOverlayView(
                controller: mediaLightboxController,
                preferences: preferences
            )
        )
        lightboxHost.isInteractive = { [weak self] in
            self?.mediaLightboxController.isPresented ?? false
        }
        lightboxHost.sizingOptions = []
        lightboxHost.translatesAutoresizingMaskIntoConstraints = false
        splitView.addSubview(lightboxHost)
        NSLayoutConstraint.activate([
            lightboxHost.leadingAnchor.constraint(equalTo: splitView.leadingAnchor),
            lightboxHost.trailingAnchor.constraint(equalTo: splitView.trailingAnchor),
            lightboxHost.topAnchor.constraint(equalTo: splitView.topAnchor),
            lightboxHost.bottomAnchor.constraint(equalTo: splitView.bottomAnchor),
        ])
        mediaLightboxHost = lightboxHost
    }

    // MARK: - Titlebar Double-Click Maximize & Split Divider Double-Click Reset / Equalize

    private func installWindowDoubleClickMonitor() {
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self,
                  event.window === self.window else {
                return event
            }
            if event.type == .leftMouseUp {
                if self.suppressNextTitlebarDoubleClickUp {
                    self.suppressNextTitlebarDoubleClickUp = false
                    return nil
                }
                return event
            }
            self.updateInspectorFocusStateForMouseDown(event)
            guard event.type == .leftMouseDown else {
                return event
            }
            self.suppressNextTitlebarDoubleClickUp = false
            guard event.clickCount == 2,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
                return event
            }
            if self.handleDoubleClickInTitlebarIfHit(event) {
                self.suppressNextTitlebarDoubleClickUp = true
                return nil
            }
            if self.handleDoubleClickOnSplitDividerIfHit(event) {
                return nil
            }
            return event
        }
        windowDoubleClickMonitor.store(monitor)
    }

    private func updateInspectorFocusStateForMouseDown(_ event: NSEvent) {
        guard let window,
              window.attachedSheet == nil,
              !isMediaLightboxPresented else {
            return
        }
        let loc = event.locationInWindow
        // Ignore clicks inside the unified toolbar / titlebar band.
        guard loc.y <= window.contentLayoutRect.maxY else { return }

        if !inspectorSplitItem.isCollapsed {
            let inspectorView = inspectorHostController.view
            if inspectorView.window === window {
                let ptInInspector = inspectorView.convert(loc, from: nil)
                if inspectorView.bounds.contains(ptInInspector) {
                    if !store.workbench.isInspectorFocused {
                        store.workbench.isInspectorFocused = true
                    }
                    // Resign non-Inspector firstResponder (e.g., Composer text view) so clicking a
                    // SwiftUI tab/button in Inspector doesn't leave Composer swallowing shortcuts/typing.
                    if let fr = window.firstResponder,
                       fr !== window,
                       !isResponderInsideInspector(fr) {
                        window.makeFirstResponder(nil)
                    }
                    return
                }
            }
        }

        let stageView = stageController.view
        let sidebarView = sidebarHostController.view
        let hitStage = stageView.window === window && stageView.bounds.contains(stageView.convert(loc, from: nil))
        let hitSidebar = !sidebarSplitItem.isCollapsed
            && sidebarView.window === window
            && sidebarView.bounds.contains(sidebarView.convert(loc, from: nil))
        if (hitStage || hitSidebar) && store.workbench.isInspectorFocused {
            store.workbench.isInspectorFocused = false
        }
    }

    func performTitlebarMaximizeToggle() {
        guard let window,
              window.attachedSheet == nil,
              !window.styleMask.contains(.fullScreen),
              window.styleMask.contains(.resizable) else {
            return
        }
        window.performZoom(nil)
    }

    func isNonInteractiveTitlebarHit(at windowPoint: NSPoint) -> Bool {
        guard let window,
              window.attachedSheet == nil,
              !window.styleMask.contains(.fullScreen),
              window.styleMask.contains(.resizable) else {
            return false
        }
        let contentLayoutTop = window.contentLayoutRect.maxY
        guard windowPoint.y > contentLayoutTop,
              windowPoint.y <= window.frame.height,
              windowPoint.x >= 0,
              windowPoint.x <= window.frame.width else {
            return false
        }
        guard let themeFrame = window.contentView?.superview,
              let hitView = themeFrame.hitTest(windowPoint) else {
            return false
        }

        // Custom interactive toolbar item views (e.g. `titleBreadcrumb` handles its own rename vs
        // zoom subregions; `updateAvailable` is an action button pill) are never intercepted here.
        if let toolbarItems = window.toolbar?.items {
            for item in toolbarItems {
                guard let itemView = item.view else { continue }
                if hitView === itemView || hitView.isDescendant(of: itemView) {
                    return false
                }
            }
        }

        // Never intercept AppKit controls (traffic lights, sidebar toggle, pull-down menu, text fields).
        var cursor: NSView? = hitView
        while let view = cursor {
            if view is NSControl || view is NSTextView {
                return false
            }
            if view === themeFrame {
                break
            }
            cursor = view.superview
        }

        // On macOS 26/27 Liquid Glass, native image toolbar buttons (Search, Overview, Inspector)
        // hit `NSToolbarItemViewer` with `AXButton` role and an `NSControl` child, whereas empty
        // `.flexibleSpace` items hit `NSToolbarItemViewer` with `AXGroup` role and movable subviews.
        if let role = hitView.accessibilityRole(),
           role == .button
            || role == .menuButton
            || role == .popUpButton
            || role == .textField
            || role == .checkBox
            || role == .radioButton {
            return false
        }
        if !hitView.mouseDownCanMoveWindow {
            return false
        }
        if NSStringFromClass(type(of: hitView)).contains("ToolbarItemViewer"),
           hitView.subviews.contains(where: { $0 is NSControl || !$0.mouseDownCanMoveWindow }) {
            return false
        }

        return true
    }

    @discardableResult
    func handleDoubleClickInTitlebarIfHit(_ event: NSEvent) -> Bool {
        guard isNonInteractiveTitlebarHit(at: event.locationInWindow) else {
            return false
        }
        performTitlebarMaximizeToggle()
        return true
    }

    private func setSplitDividerPosition(_ position: CGFloat, ofDividerAt index: Int, animated: Bool, duration: TimeInterval = 0.2) {
        let splitView = splitViewController.splitView
        let shouldAnimate = animated
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.allowsImplicitAnimation = true
                context.duration = duration
                splitView.setPosition(position, ofDividerAt: index)
                splitView.layoutSubtreeIfNeeded()
            }
        } else {
            splitView.setPosition(position, ofDividerAt: index)
            splitView.layoutSubtreeIfNeeded()
        }
    }

    @discardableResult
    func handleDoubleClickOnSplitDividerIfHit(_ event: NSEvent) -> Bool {
        let splitView = splitViewController.splitView
        let point = splitView.convert(event.locationInWindow, from: nil)
        guard splitView.bounds.contains(point) else { return false }
        // Never hijack double-clicks inside the unified toolbar / titlebar band.
        if let contentLayoutTop = window?.contentLayoutRect.maxY,
           event.locationInWindow.y > contentLayoutTop {
            return false
        }

        let tolerance: CGFloat = 6
        let panes = splitView.arrangedSubviews
        guard panes.count >= 2 else { return false }

        // Divider 0: Sidebar | Stage -> reset sidebar back to default 280pt.
        if !sidebarSplitItem.isCollapsed,
           !splitView.isSubviewCollapsed(panes[0]),
           !splitView.isSubviewCollapsed(panes[1]) {
            let divider0X = panes[0].frame.maxX
            if abs(point.x - divider0X) <= tolerance {
                setSplitDividerPosition(Self.defaultSidebarWidth, ofDividerAt: 0, animated: true, duration: 0.2)
                return true
            }
        }

        // Divider 1: Stage | Inspector -> equalize Stage and Inspector 50/50 within safety bounds.
        if panes.count >= 3,
           !inspectorSplitItem.isCollapsed,
           !splitView.isSubviewCollapsed(panes[1]),
           !splitView.isSubviewCollapsed(panes[2]) {
            let divider1X = panes[1].frame.maxX
            if abs(point.x - divider1X) <= tolerance {
                let combinedWidth = panes[1].frame.width + panes[2].frame.width
                let minInspector = CGFloat(OrbitSidePanelScopeModel.minWidth)
                let maxAllowedInspector = max(minInspector, min(Self.maxInspectorWidth, combinedWidth - Self.minStageWidth))
                let equalizedInspector = min(maxAllowedInspector, max(minInspector, floor(combinedWidth * 0.5)))
                let divider1TargetX = splitView.bounds.width - equalizedInspector - splitView.dividerThickness
                setSplitDividerPosition(divider1TargetX, ofDividerAt: 1, animated: true, duration: 0.2)
                store.sidePanel.setWidth(
                    Double(equalizedInspector),
                    viewportWidth: Double(combinedWidth),
                    persistImmediately: true
                )
                return true
            }
        }

        return false
    }

    // MARK: - Toolbar Setup & Dynamic Ambient Update / Actions Items

    private func configureToolbar(on window: NSWindow) {
        let toolbar = NSToolbar(identifier: ToolbarID.toolbar)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        if #available(macOS 15.0, *) {
            toolbar.allowsDisplayModeCustomization = false
        }
        window.toolbar = toolbar
        syncDynamicToolbarItems()
    }

    private func syncDynamicToolbarItems() {
        guard let toolbar = window?.toolbar else { return }

        // 1. Ensure trailing `···` Conversation Actions menu item is present at the trailing edge.
        if !toolbar.items.contains(where: { $0.itemIdentifier == ToolbarID.conversationActions }) {
            toolbar.insertItem(withItemIdentifier: ToolbarID.conversationActions, at: toolbar.items.count)
        }

        // 2. Show Ambient Update pill strictly when `availableUpdateVersion != nil`.
        let hasUpdate = store.updater.availableUpdateVersion != nil
        let existingUpdateIdx = toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.updateAvailable }
        if hasUpdate && existingUpdateIdx == nil {
            let insertIndex = toolbar.items.firstIndex { $0.itemIdentifier == ToolbarID.toggleOverview }
                ?? toolbar.items.count
            toolbar.insertItem(withItemIdentifier: ToolbarID.updateAvailable, at: insertIndex)
        } else if !hasUpdate, let removeIndex = existingUpdateIdx {
            toolbar.removeItem(at: removeIndex)
        }
    }

    private func observeUpdaterAvailability() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.updater.availableUpdateVersion
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                self.syncDynamicToolbarItems()
                self.observeUpdaterAvailability()
            }
        }
    }

    private func installAvailableUpdate() async {
        guard let core = store.session?.core else {
            store.showToast(OrbitL10n.tr("Orbit Core is not ready yet"), style: .warning)
            return
        }
        let errors = await store.updater.installAvailableUpdateWithRemoteGate(
            core: core,
            hosts: store.fleet.hosts
        )
        if !errors.isEmpty {
            store.showToast(errors.joined(separator: " · "), style: .warning)
        }
    }

    // MARK: - Responsive Narrow-Window Sidebar & Inspector Auto-Collapse (`docs/design/side-panel.md` §4-5)

    private var isWindowInLiveResize: Bool {
        (window?.inLiveResize == true) || splitViewController.splitView.inLiveResize
    }

    private func setSidebarItemCollapsed(_ collapsed: Bool, animated: Bool) {
        let shouldAnimate = animated
            && !isWindowInLiveResize
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            sidebarSplitItem.animator().isCollapsed = collapsed
        } else {
            sidebarSplitItem.isCollapsed = collapsed
        }
    }

    private func updateResponsiveSidebarCollapseIfNeeded() {
        guard !isUpdatingResponsiveSidebar, let width = window?.frame.width else { return }
        isUpdatingResponsiveSidebar = true
        defer { isUpdatingResponsiveSidebar = false }
        let animateSidebar = !isWindowInLiveResize

        if width < Self.sidebarAutoCollapseWidth {
            if !sidebarSplitItem.isCollapsed {
                sidebarAutoCollapsedForNarrowWidth = true
                setSidebarItemCollapsed(true, animated: animateSidebar)
            }
            if !inspectorSplitItem.isCollapsed && !inspectorAutoCollapsedForNarrowWidth {
                inspectorAutoCollapsedForNarrowWidth = true
                applyInspectorCollapsed(true, animated: false, persistModelState: false)
            }
        } else if width >= Self.sidebarAutoRestoreWidth {
            if inspectorAutoCollapsedForNarrowWidth && inspectorSplitItem.isCollapsed {
                inspectorAutoCollapsedForNarrowWidth = false
                if store.sidePanel.isActiveScopeOpen {
                    applyInspectorCollapsed(false, animated: false, persistModelState: false)
                }
            }
            if sidebarAutoCollapsedForNarrowWidth && sidebarSplitItem.isCollapsed {
                let inspectorWidth = inspectorSplitItem.isCollapsed ? 0 : inspectorHostController.view.frame.width
                let canRestoreSidebar = (width - inspectorWidth - Self.minSidebarWidth) >= Self.minStageWidth
                if canRestoreSidebar {
                    sidebarAutoCollapsedForNarrowWidth = false
                    setSidebarItemCollapsed(false, animated: animateSidebar)
                }
            }
        }
    }

    private func handleSplitViewDidResizeSubviews() {
        guard isObservingWindowState,
              !isSyncingInspectorCollapse,
              !isInspectorCollapseAnimating,
              !isApplyingStoredInspectorWidth,
              !isUpdatingResponsiveSidebar,
              !inspectorSplitItem.isCollapsed else {
            return
        }
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3,
              !splitView.isSubviewCollapsed(panes[2]) else {
            return
        }
        let currentWidth = panes[2].frame.width
        guard currentWidth >= CGFloat(OrbitSidePanelScopeModel.minWidth) - 1 else { return }
        let combinedWidth = panes[1].frame.width + currentWidth
        let stored = CGFloat(store.sidePanel.panelWidth)
        if abs(currentWidth - stored) >= 2 {
            store.sidePanel.setWidth(
                Double(currentWidth),
                viewportWidth: Double(max(combinedWidth, currentWidth + Self.minStageWidth)),
                persistImmediately: false
            )
        }
    }

    private func computeTargetInspectorWidth() -> CGFloat? {
        let splitView = splitViewController.splitView
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3, splitView.bounds.width > 0 else { return nil }
        let sidebarWidth: CGFloat = sidebarSplitItem.isCollapsed ? 0 : panes[0].frame.width
        let dividerBudget = splitView.dividerThickness * (sidebarSplitItem.isCollapsed ? 1 : 2)
        let available = max(0, splitView.bounds.width - sidebarWidth - dividerBudget)
        guard available > CGFloat(OrbitSidePanelScopeModel.minWidth) else { return nil }
        let maxAllowed = max(CGFloat(OrbitSidePanelScopeModel.minWidth), available - Self.minStageWidth)
        let clamped = CGFloat(
            OrbitSidePanelScopeModel.clampWidth(
                store.sidePanel.panelWidth,
                viewportWidth: Double(available)
            )
        )
        return min(clamped, maxAllowed)
    }

    /// Pre-sizes the collapsed Inspector pane to the stored target width BEFORE AppKit starts its
    /// uncollapse animation so Divider 1 slides smoothly straight to `targetWidth` with zero post-animation snap!
    private func preApplyStoredInspectorWidthBeforeExpand() {
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3, let targetWidth = computeTargetInspectorWidth() else { return }
        let targetHeight = max(1, splitView.bounds.height)
        isApplyingStoredInspectorWidth = true
        defer { isApplyingStoredInspectorWidth = false }
        if abs(panes[2].frame.width - targetWidth) >= 1 {
            panes[2].setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
        if abs(inspectorHostController.view.frame.width - targetWidth) >= 1 {
            inspectorHostController.view.setFrameSize(NSSize(width: targetWidth, height: targetHeight))
        }
    }

    private func applyStoredInspectorWidth(animated: Bool) {
        let splitView = splitViewController.splitView
        splitView.layoutSubtreeIfNeeded()
        let panes = splitView.arrangedSubviews
        guard panes.count >= 3,
              !inspectorSplitItem.isCollapsed,
              let targetWidth = computeTargetInspectorWidth() else {
            return
        }
        if abs(panes[2].frame.width - targetWidth) < 2 {
            return
        }
        let sidebarWidth: CGFloat = sidebarSplitItem.isCollapsed ? 0 : panes[0].frame.width
        let targetDividerX = max(
            sidebarWidth + Self.minStageWidth,
            splitView.bounds.width - targetWidth - splitView.dividerThickness
        )
        isApplyingStoredInspectorWidth = true
        defer { isApplyingStoredInspectorWidth = false }
        setSplitDividerPosition(targetDividerX, ofDividerAt: 1, animated: animated, duration: 0.18)
    }

    private func yieldLeadingSidebarForInspectorIfNeeded(animated: Bool = true) {
        guard !sidebarSplitItem.isCollapsed else { return }
        let splitView = splitViewController.splitView
        let totalWidth = splitView.bounds.width
        guard totalWidth > 0 else { return }
        let sidebarWidth = max(Self.minSidebarWidth, currentSidebarWidth)
        let desiredInspector = CGFloat(OrbitSidePanelScopeModel.clampWidth(store.sidePanel.panelWidth))
        let remainingStage = totalWidth - sidebarWidth - min(desiredInspector, CGFloat(OrbitSidePanelScopeModel.defaultWidth))
        if remainingStage < Self.minStageWidth {
            sidebarAutoCollapsedForNarrowWidth = true
            isUpdatingResponsiveSidebar = true
            setSidebarItemCollapsed(true, animated: animated)
            isUpdatingResponsiveSidebar = false
        }
    }

    // MARK: - Public Window Actions

    func toggleSidebar() {
        sidebarAutoCollapsedForNarrowWidth = false
        splitViewController.toggleSidebar(nil)
    }

    @objc func toggleSidebar(_ sender: Any?) {
        sidebarAutoCollapsedForNarrowWidth = false
        splitViewController.toggleSidebar(sender)
    }

    func toggleSidebarFilter() {
        if sidebarSplitItem.isCollapsed {
            sidebarAutoCollapsedForNarrowWidth = false
            splitViewController.toggleSidebar(nil)
        }
        if store.ui.isSidebarFilterOpen && !store.ui.sidebarFilterQuery.isEmpty {
            store.ui.sidebarFilterFocusNonce &+= 1
        } else {
            store.ui.isSidebarFilterOpen = true
            store.ui.sidebarFilterFocusNonce &+= 1
        }
    }

    func startNewSession(hostId: String? = nil, cwd: String? = nil) {
        store.startNewSessionDraft(hostId: hostId, cwd: cwd)
        focusComposer()
    }

    func toggleOverviewPanel() {
        store.toggleOverviewPanel(preferences: preferences)
    }

    func toggleInspector() {
        if let scope = store.activeInspectorScope {
            // Inspect actual visual collapse state so if `inspectorAutoCollapsedForNarrowWidth`
            // collapsed the pane while `store.sidePanel.isOpen` stayed true, `⌘\` opens on the FIRST press!
            let isVisuallyCollapsed = inspectorSplitItem.isCollapsed
            inspectorAutoCollapsedForNarrowWidth = false
            if isVisuallyCollapsed {
                if store.sidePanel.tabs.isEmpty {
                    store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] = true
                }
                if !store.sidePanel.isOpen {
                    store.sidePanel.setOpen(true, in: scope)
                }
                setInspectorCollapsed(false)
            } else {
                store.sidePanel.setOpen(false, in: scope)
                setInspectorCollapsed(true)
            }
        } else {
            setInspectorCollapsed(!inspectorSplitItem.isCollapsed)
        }
    }

    func focusComposer() {
        if store.workbench.isInspectorFocused {
            store.workbench.isInspectorFocused = false
        }
        stageController.focusComposer()
    }

    func isResponderInsideInspector(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return view === inspectorHostController.view || view.isDescendant(of: inspectorHostController.view)
    }

    func performStageFind() {
        stageController.performFindBarAction()
    }

    func performStageFindNext() {
        stageController.performFindNextAction()
    }

    func performStageFindPrevious() {
        stageController.performFindPreviousAction()
    }

    func focusSidebarSearch() {
        onOpenCommandPalette()
    }

    private func setInspectorCollapsed(_ collapsed: Bool) {
        inspectorAutoCollapsedForNarrowWidth = false
        if let scope = store.activeInspectorScope, store.sidePanel.isOpen == collapsed {
            isSyncingInspectorCollapse = true
            store.sidePanel.setOpen(!collapsed, in: scope)
            isSyncingInspectorCollapse = false
        }
        applyInspectorCollapsed(collapsed, animated: true)
    }

    /// Coordinates `inspectorHostState.isVisible` and `inspectorSplitItem.isCollapsed` so expanding
    /// mounts SwiftUI content before animation begins while collapsing waits for the slide animation
    /// to finish before unmounting (eliminating frame-1 blank-pane flashes when `observeInspectorOpenState`
    /// fires immediately after `animator().isCollapsed = true` flips the property synchronously).
    private func applyInspectorCollapsed(_ collapsed: Bool, animated: Bool, persistModelState: Bool = true) {
        let wasHidden = !inspectorHostState.isVisible || inspectorSplitItem.isCollapsed
        let shouldAnimate = animated
            && !isWindowInLiveResize
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if collapsed && store.workbench.isInspectorFocused {
            store.workbench.isInspectorFocused = false
        }

        if !collapsed {
            yieldLeadingSidebarForInspectorIfNeeded(animated: shouldAnimate)
            isInspectorCollapseAnimating = false
            if !inspectorHostState.isVisible {
                inspectorHostState.isVisible = true
            }
            if inspectorSplitItem.isCollapsed {
                preApplyStoredInspectorWidthBeforeExpand()
            }
        }
        if inspectorSplitItem.isCollapsed != collapsed {
            isSyncingInspectorCollapse = true
            if shouldAnimate {
                isInspectorCollapseAnimating = collapsed
                NSAnimationContext.runAnimationGroup({ context in
                    context.allowsImplicitAnimation = true
                    inspectorSplitItem.animator().isCollapsed = collapsed
                }, completionHandler: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isObservingWindowState else { return }
                        self.isInspectorCollapseAnimating = false
                        if self.inspectorSplitItem.isCollapsed && self.inspectorHostState.isVisible {
                            self.inspectorHostState.isVisible = false
                        }
                    }
                })
            } else {
                isInspectorCollapseAnimating = false
                inspectorSplitItem.isCollapsed = collapsed
                if collapsed && inspectorHostState.isVisible {
                    inspectorHostState.isVisible = false
                } else if !collapsed && wasHidden {
                    applyStoredInspectorWidth(animated: false)
                }
            }
            isSyncingInspectorCollapse = false
        } else if inspectorHostState.isVisible == collapsed && !isInspectorCollapseAnimating {
            inspectorHostState.isVisible = !collapsed
        }
        if !collapsed && wasHidden && persistModelState {
            Task { @MainActor [weak self] in
                await self?.store.refreshActiveInspectorContent()
            }
        }
    }

    /// Keeps `inspectorHostState` and `store.sidePanel.isOpen` synchronized when AppKit collapses or
    /// expands the Inspector directly (e.g. user dragging the split divider or narrow-window auto-collapse).
    private func handleInspectorSplitCollapsedChanged(_ collapsed: Bool) {
        guard isObservingWindowState, !isSyncingInspectorCollapse else { return }
        if collapsed && store.workbench.isInspectorFocused {
            store.workbench.isInspectorFocused = false
        }
        if inspectorHostState.isVisible == collapsed {
            inspectorHostState.isVisible = !collapsed
        }
        if !inspectorAutoCollapsedForNarrowWidth,
           let scope = store.activeInspectorScope,
           store.sidePanel.isOpen == collapsed {
            isSyncingInspectorCollapse = true
            store.sidePanel.setOpen(!collapsed, in: scope)
            isSyncingInspectorCollapse = false
        }
        if !collapsed {
            applyStoredInspectorWidth(animated: false)
            Task { @MainActor [weak self] in
                await self?.store.refreshActiveInspectorContent()
            }
        }
    }

    private func observeInspectorOpenState() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            // Observe strictly scalar `isActiveScopeOpen` (zero wakeup on tab switches or width drags!).
            _ = store.sidePanel.isActiveScopeOpen
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                let desiredCollapsed = !self.store.sidePanel.isActiveScopeOpen
                // Zero-flash snap when switching sessions (`docs/design/side-panel.md` §5);
                // animate smoothly only on explicit user toggle or tab open/close inside the same scope.
                let shouldAnimate = !self.store.sidePanel.lastOpenTransitionWasScopeSwitch
                if !desiredCollapsed {
                    self.inspectorAutoCollapsedForNarrowWidth = false
                }
                self.applyInspectorCollapsed(desiredCollapsed, animated: shouldAnimate)
                self.observeInspectorOpenState()
            }
        }
    }

    private func observeToolbarToggleBadges() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.sidePanel.isActiveScopeOpen
            _ = store.sidePanel.unseenTabIDs
            _ = store.workspacePanel
            _ = store.activeScope
            _ = store.stageCanDockOverview
            _ = store.isOverviewPopoverOpen
            _ = store.cachedHiddenOverviewIndicatorTone
            _ = preferences.isOverviewPanelOpen
            _ = preferences.appearanceMode
            _ = preferences.systemAppearanceEpoch
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                self.refreshNativeToolbarToggleAppearance()
                self.observeToolbarToggleBadges()
            }
        }
    }

    private func refreshNativeToolbarToggleAppearance() {
        let isDark = window?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let palette = preferences.resolvedPalette(for: isDark ? .dark : .light)
        window?.backgroundColor = NSColor(palette.canvas)

        if let overviewItem = overviewToolbarItem {
            let isVisible = store.workspacePanel == .conversation
                && store.activeScope != nil
                && (store.stageCanDockOverview ? preferences.isOverviewPanelOpen : store.isOverviewPopoverOpen)
            let tone: OrbitOverviewIndicatorTone = isVisible ? .none : store.cachedHiddenOverviewIndicatorTone
            let dotNSColor: NSColor? = {
                switch tone {
                case .none: return nil
                case .approval: return NSColor(palette.warning)
                case .running: return NSColor(palette.direct)
                case .goal: return NSColor(palette.accentSky)
                }
            }()
            overviewItem.image = Self.makeNativeToolbarSymbolImage(
                systemName: "list.bullet",
                accessibilityDescription: OrbitL10n.tr("Overview"),
                dotColor: dotNSColor,
                activeTint: isVisible ? NSColor.labelColor : nil
            )
            switch tone {
            case .none:
                overviewItem.toolTip = OrbitL10n.tr("Toggle Overview (⌘⌥O)")
            case .approval:
                overviewItem.toolTip = "\(OrbitL10n.tr("Toggle Overview (⌘⌥O)")) — \(OrbitL10n.tr("Pending approval"))"
            case .running:
                overviewItem.toolTip = "\(OrbitL10n.tr("Toggle Overview (⌘⌥O)")) — \(OrbitL10n.tr("Active background work"))"
            case .goal:
                overviewItem.toolTip = "\(OrbitL10n.tr("Toggle Overview (⌘⌥O)")) — \(OrbitL10n.tr("Goal or timer active"))"
            }
        }

        if let inspectorItem = inspectorToolbarItem {
            let isOpen = store.sidePanel.isActiveScopeOpen
            let hasUnseen = !isOpen && !store.sidePanel.unseenTabIDs.isEmpty
            inspectorItem.image = Self.makeNativeToolbarSymbolImage(
                systemName: "sidebar.right",
                accessibilityDescription: OrbitL10n.tr("Inspector"),
                dotColor: hasUnseen ? NSColor(palette.accentSky) : nil,
                activeTint: isOpen ? NSColor.labelColor : nil
            )
            inspectorItem.toolTip = hasUnseen
                ? "\(OrbitL10n.tr("Toggle Inspector (⌘\\)")) — \(OrbitL10n.tr("Unseen updates"))"
                : OrbitL10n.tr("Toggle Inspector (⌘\\)")
        }
    }

    private static func makeNativeToolbarSymbolImage(
        systemName: String,
        accessibilityDescription: String,
        dotColor: NSColor?,
        activeTint: NSColor?
    ) -> NSImage? {
        guard let base = NSImage(systemSymbolName: systemName, accessibilityDescription: accessibilityDescription) else {
            return nil
        }
        guard let dotColor else {
            base.isTemplate = true
            return base
        }
        let canvasSize = NSSize(width: 22, height: 18)
        let composed = NSImage(size: canvasSize, flipped: false) { rect in
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
            let styled = base.withSymbolConfiguration(symbolConfig) ?? base
            let drawTint = activeTint ?? NSColor.secondaryLabelColor
            let symbolSize = styled.size
            let drawRect = NSRect(
                x: floor((rect.width - symbolSize.width) * 0.5),
                y: floor((rect.height - symbolSize.height) * 0.5),
                width: symbolSize.width,
                height: symbolSize.height
            )
            if let tinted = styled.copy() as? NSImage {
                tinted.isTemplate = false
                tinted.lockFocus()
                drawTint.set()
                NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop)
                tinted.unlockFocus()
                tinted.draw(in: drawRect)
            } else {
                styled.draw(in: drawRect)
            }
            let dotRect = NSRect(x: rect.width - 6.5, y: rect.height - 6.5, width: 6, height: 6)
            dotColor.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
        composed.isTemplate = false
        composed.accessibilityDescription = accessibilityDescription
        return composed
    }

    // MARK: - NSWindowDelegate

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        window.screen?.visibleFrame ?? newFrame
    }

    func windowDidBecomeKey(_ notification: Notification) {
        claimActiveSheetHost()
    }

    func windowDidResize(_ notification: Notification) {
        updateResponsiveSidebarCollapseIfNeeded()
    }

    func windowWillClose(_ notification: Notification) {
        isObservingWindowState = false
        if let token = splitResizeObserver {
            NotificationCenter.default.removeObserver(token)
            splitResizeObserver = nil
        }
        inspectorCollapsedObservation?.invalidate()
        inspectorCollapsedObservation = nil
        windowDoubleClickMonitor.invalidate()
        mediaLightboxController.dismiss()
        inspectorHostState.isVisible = false
        sheetHostState.isActiveHost = false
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
            }
        }
        onWindowWillClose?()
    }

    // MARK: - NSToolbarDelegate (Serene Native Unified Toolbar — macOS 26 Tahoe Liquid Glass)

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Self.defaultToolbarItemIdentifiers + [
            ToolbarID.updateAvailable,
            ToolbarID.conversationActions,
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
            NSLayoutConstraint.activate([
                hosting.heightAnchor.constraint(equalToConstant: 28),
                hosting.widthAnchor.constraint(
                    lessThanOrEqualToConstant: OrbitMacToolbarBreadcrumbView.maxPreferredWidth
                ),
            ])
            item.visibilityPriority = .high
            item.view = hosting
            return item

        case ToolbarID.commandPalette:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Search")
            item.toolTip = "\(OrbitL10n.tr("Search")) (⌘K)"
            item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: OrbitL10n.tr("Search"))
            item.target = self
            item.action = #selector(handleCommandPaletteToolbar(_:))
            return item

        case ToolbarID.updateAvailable:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = OrbitL10n.tr("Update")
            let hosting = NSHostingView(
                rootView: OrbitMacAmbientUpdateToolbarPill(
                    store: store,
                    preferences: preferences,
                    onInstall: { [weak self] in
                        Task { @MainActor [weak self] in
                            await self?.installAvailableUpdate()
                        }
                    }
                )
            )
            hosting.sizingOptions = [.intrinsicContentSize]
            hosting.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                hosting.heightAnchor.constraint(equalToConstant: 26),
            ])
            item.view = hosting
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
            return item

        default:
            return nil
        }
    }

    // MARK: - NSMenuDelegate (Trailing `···` Conversation Actions Menu)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === conversationActionsMenu else { return }
        menu.removeAllItems()

        let hasConversation = store.workspacePanel == .conversation && store.activeScope != nil
        let isPinned = store.activeAgent?.isPinned ?? false
        let hasWorktreeOrGit = hasConversation
            && ((store.activeAgent?.worktreeBranch?.isEmpty == false) || store.activeRepoIsGit)
        let hasHosts = !store.fleet.hosts.isEmpty
        let hasCwd = !resolvedActiveCwdPath().isEmpty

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
            title: OrbitL10n.tr("Open in External Editor"),
            symbolName: "arrow.up.forward.app",
            action: #selector(handleToolbarOpenExternalEditor(_:)),
            enabled: hasCwd
        )
        addActionItem(
            title: OrbitL10n.tr("Reveal in Finder"),
            symbolName: "folder",
            action: #selector(handleToolbarRevealInFinder(_:)),
            enabled: hasCwd
        )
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
        if trimmed.hasPrefix("~") {
            return (trimmed as NSString).expandingTildeInPath
        }
        return trimmed
    }

    @objc private func handleCommandPaletteToolbar(_ sender: Any?) {
        onOpenCommandPalette()
    }

    @objc private func handleToggleOverviewToolbar(_ sender: Any?) {
        toggleOverviewPanel()
    }

    @objc private func handleToggleInspectorToolbar(_ sender: Any?) {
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
        let direction: FfiWorktreeHandoffDirection =
            (store.activeAgent?.worktreeBranch?.isEmpty == false)
            ? .worktreeToLocal
            : .localToWorktree
        store.openWorktreeHandoffSheet(
            hostId: scope.hostId,
            agentId: scope.agentId,
            direction: direction
        )
    }

    @objc private func handleToolbarPairingQr(_ sender: Any?) {
        store.openPairingQrSheet()
    }

    @objc private func handleToolbarOpenExternalEditor(_ sender: Any?) {
        let path = resolvedActiveCwdPath()
        guard !path.isEmpty else { return }
        let preferred = preferences.preferredExternalEditor.isEmpty ? nil : preferences.preferredExternalEditor
        let opened = OrbitExternalEditorService.open(
            path: path,
            line: nil,
            preferredEditorId: preferred
        )
        if !opened {
            store.showToast(OrbitL10n.tr("No external editor found"), style: .warning)
        }
    }

    @objc private func handleToolbarRevealInFinder(_ sender: Any?) {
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
}

// MARK: - Unified Toolbar Breadcrumb, Inline Rename, Workspace Session Switcher & Directory Popover

struct OrbitMacToolbarBreadcrumbView: View {
    static let horizontalPadding: CGFloat = 12
    static let maxPreferredWidth: CGFloat = 640

    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var sheetHostState: OrbitMacWindowSheetHostState? = nil
    var onRequestTitlebarZoom: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @State private var isEditingTitle = false
    @State private var draftTitle = ""
    @FocusState private var isRenameFieldFocused: Bool

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let title = resolvedTitle
        let directoryPopoverBinding = Binding<Bool>(
            get: { (sheetHostState?.isActiveHost ?? true) && store.ui.isWorkspaceDirectoryOpen },
            set: { next in
                if sheetHostState?.isActiveHost ?? true {
                    store.ui.isWorkspaceDirectoryOpen = next
                }
            }
        )

        HStack(spacing: 7) {
            leadingIcon(palette: palette)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isEditingTitle {
                        onRequestTitlebarZoom()
                    }
                }

            if isEditingTitle {
                TextField(OrbitL10n.tr("Conversation title"), text: $draftTitle)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .focused($isRenameFieldFocused)
                    .frame(minWidth: 110, maxWidth: 240)
                    .padding(.horizontal, 6)
                    .frame(height: 22)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderStrong, lineWidth: 0.75)
                    )
                    .onSubmit { commitInlineRename() }
                    .onExitCommand { cancelInlineRename() }
            } else {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(2)
                    .onTapGesture(count: 2) {
                        if canInlineRename {
                            beginInlineRename(initialTitle: title)
                        } else {
                            onRequestTitlebarZoom()
                        }
                    }
                    .help(canInlineRename ? OrbitL10n.tr("Double-click to rename") : "")
            }

            if store.workspacePanel == .conversation,
               let branch = store.activeBranch,
               !branch.isEmpty {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9.5, weight: .medium))
                    Text(branch)
                        .font(.system(size: 11, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 140)
                }
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
                .layoutPriority(0.5)
                .onTapGesture(count: 2) {
                    if !isEditingTitle {
                        onRequestTitlebarZoom()
                    }
                }
            }

            if store.workspacePanel == .conversation && store.activeAgentBusy {
                Circle()
                    .fill(palette.direct)
                    .frame(width: 6, height: 6)
                    .onTapGesture(count: 2) {
                        if !isEditingTitle {
                            onRequestTitlebarZoom()
                        }
                    }
            }

            if store.workspacePanel == .conversation && !store.isDraftNewSession {
                OrbitMacToolbarWorkspaceSwitcherContainer(
                    store: store,
                    palette: palette
                )
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .frame(height: 28)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if !isEditingTitle {
                        onRequestTitlebarZoom()
                    }
                }
        }
        .popover(isPresented: directoryPopoverBinding, arrowEdge: .bottom) {
            OrbitMacWorkspaceDirectoryPopover(store: store) {
                store.ui.isWorkspaceDirectoryOpen = false
            }
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
        }
        .onChange(of: store.ui.isBreadcrumbRenameRequested) { _, requested in
            guard requested, (sheetHostState?.isActiveHost ?? true) else { return }
            store.ui.isBreadcrumbRenameRequested = false
            beginInlineRename(initialTitle: resolvedTitle)
        }
        .onChange(of: store.activeScope) { _, _ in
            if isEditingTitle {
                cancelInlineRename()
            }
        }
        .onChange(of: isRenameFieldFocused) { _, focused in
            if !focused && isEditingTitle {
                commitInlineRename()
            }
        }
        .environment(\.orbitPalette, palette)
    }

    private var canInlineRename: Bool {
        store.workspacePanel == .conversation
            && !store.isDraftNewSession
            && store.activeScope != nil
            && !store.isPersonalAgentSelected
    }

    private var resolvedTitle: String {
        switch store.workspacePanel {
        case .automations:
            return OrbitL10n.tr("Automations")
        case .personalAgentOverview:
            return OrbitL10n.tr("Personal Agent")
        case .conversation:
            return store.isDraftNewSession
                ? OrbitL10n.tr("New Conversation")
                : (store.activeAgent?.title.isEmpty == false ? store.activeAgent?.title ?? "Orbit" : "Orbit")
        }
    }

    private func beginInlineRename(initialTitle: String) {
        guard canInlineRename else { return }
        draftTitle = initialTitle
        isEditingTitle = true
        DispatchQueue.main.async {
            isRenameFieldFocused = true
        }
    }

    private func commitInlineRename() {
        guard isEditingTitle else { return }
        isEditingTitle = false
        isRenameFieldFocused = false
        let trimmed = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != resolvedTitle,
              let scope = store.activeScope else {
            return
        }
        store.renameConversation(hostId: scope.hostId, agentId: scope.agentId, newTitle: trimmed)
    }

    private func cancelInlineRename() {
        isEditingTitle = false
        isRenameFieldFocused = false
        draftTitle = ""
    }

    @ViewBuilder
    private func leadingIcon(palette: OrbitPalette) -> some View {
        switch store.workspacePanel {
        case .automations:
            Image(systemName: OrbitMacSidebarNavIcon.automations)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 16, height: 16)
        case .personalAgentOverview:
            Image(systemName: OrbitMacSidebarNavIcon.personalAgent)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(palette.fgMuted)
                .frame(width: 16, height: 16)
        case .conversation:
            if let agent = store.activeAgent {
                OrbitProviderIcon(provider: agent.provider, size: 15)
            } else if store.isDraftNewSession {
                Image(systemName: OrbitMacSidebarNavIcon.newConversation)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 16, height: 16)
            }
        }
    }
}

private struct OrbitMacToolbarWorkspaceSwitcherContainer: View {
    @Bindable var store: OrbitMacAppStore
    let palette: OrbitPalette

    var body: some View {
        let peers = store.activeWorkspacePeerConversations()
        if peers.count >= 2 {
            OrbitMacToolbarWorkspaceSwitcherStrip(
                store: store,
                peers: peers,
                palette: palette
            )
        }
    }
}

private struct OrbitMacToolbarWorkspaceSwitcherStrip: View {
    @Bindable var store: OrbitMacAppStore
    let peers: [FfiSidebarConversation]
    let palette: OrbitPalette

    var body: some View {
        HStack(spacing: 4) {
            Rectangle()
                .fill(palette.hairline)
                .frame(width: 0.5, height: 14)
                .padding(.horizontal, 2)

            Button {
                store.ui.workspaceDirectoryFocusNonce &+= 1
                store.ui.isWorkspaceDirectoryOpen.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 9.5, weight: .semibold))
                    Text("\(peers.count)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(hasAttentionPeer ? palette.warning : palette.fgSecondary)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1.5)
            .help("\(OrbitL10n.tr("Workspace Directory")) (⌘E)")

            ViewThatFits(in: .horizontal) {
                inlinePeerRow(maxPeers: 3, maxPillWidth: 84)
                inlinePeerRow(maxPeers: 1, maxPillWidth: 72)
                EmptyView()
            }
            .layoutPriority(0)
        }
    }

    @ViewBuilder
    private func inlinePeerRow(maxPeers: Int, maxPillWidth: CGFloat) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(peers.prefix(maxPeers)), id: \.id) { peer in
                let isSelected = store.activeScope?.hostId == peer.hostId
                    && store.activeScope?.agentId == peer.agent.agentId
                let label = OrbitMacSidebarPresentation.effectiveTitle(for: peer.agent)
                Button {
                    if NSEvent.modifierFlags.contains(.command), !isSelected {
                        store.openInspectorTab(
                            .peerSplit,
                            title: label,
                            targetId: "\(peer.hostId)::\(peer.agent.agentId)"
                        )
                    } else {
                        store.selectSession(hostId: peer.hostId, agentId: peer.agent.agentId)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if let dotColor = peerSignalDotColor(for: peer, isSelected: isSelected) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 5, height: 5)
                        }
                        Text(label)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: maxPillWidth)
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 20)
                    .background(
                        Capsule().fill(isSelected ? palette.activeRowFill : Color.clear)
                    )
                    .overlay(
                        Capsule().strokeBorder(isSelected ? palette.borderDefault : Color.clear, lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .help("\(label) · ⌘-Click to split")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var hasAttentionPeer: Bool {
        peers.contains { $0.agent.isAwaitingPermission }
    }

    private func peerSignalDotColor(for peer: FfiSidebarConversation, isSelected: Bool) -> Color? {
        if peer.agent.isAwaitingPermission { return palette.warning }
        if peer.agent.statusLabel.localizedCaseInsensitiveContains("error") { return palette.danger }
        if peer.agent.isRunningOrAsync { return palette.direct }
        if !isSelected && (peer.isUnread || peer.agent.isUnread) { return palette.accentSky }
        return nil
    }
}

// MARK: - Ambient Update Available Toolbar Pill

private struct OrbitMacAmbientUpdateToolbarPill: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    let onInstall: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let version = store.updater.availableUpdateVersion ?? ""
        let isUpgrading: Bool = {
            if case .upgradingRemoteFleet = store.updater.status { return true }
            return false
        }()

        if !version.isEmpty {
            Button(action: onInstall) {
                HStack(spacing: 5) {
                    if isUpgrading {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.direct)
                    }
                    Text(
                        isUpgrading
                            ? OrbitL10n.tr("Updating…")
                            : OrbitL10n.fmt("Update %@", version)
                    )
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    Capsule().fill(isHovered ? palette.activeRowFill : palette.subtleFill)
                )
                .overlay(
                    Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
            .disabled(isUpgrading)
            .onHover { isHovered = $0 }
            .help(OrbitL10n.tr("Upgrade remote fleet hosts and install Orbit update"))
            .environment(\.orbitPalette, palette)
        }
    }
}

// MARK: - Shell Overlay & Native SwiftUI Sheet Hosts

private struct OrbitMacShellConnectionBannerHost: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacConnectionStatusBanner(store: store)
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
    }
}

private struct OrbitMacShellToastBannerHost: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacToastBannerView(store: store)
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
    }
}

private struct OrbitMacShellZoomHUDHost: View {
    @Bindable var preferences: OrbitMacWindowPreferences
    let onVisibilityChanged: (Bool) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        OrbitMacZoomHUD(preferences: preferences, onVisibilityChanged: onVisibilityChanged)
            .environment(\.orbitPalette, palette)
            .environment(\.orbitDensity, preferences.density)
    }
}

private struct OrbitPairingQrSheetItem: Identifiable, Equatable {
    let id: String
}

private struct OrbitMacWindowSheetsBridgeView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    @Bindable var hostState: OrbitMacWindowSheetHostState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let isActive = hostState.isActiveHost

        let onboardingBinding = Binding<Bool>(
            get: { isActive && store.ui.isOnboardingPresented },
            set: { next in
                if isActive { store.ui.isOnboardingPresented = next }
            }
        )
        let archivedBinding = Binding<Bool>(
            get: { isActive && store.ui.isArchivedSheetPresented },
            set: { next in
                if isActive { store.ui.isArchivedSheetPresented = next }
            }
        )
        let worktreeHandoffBinding = Binding<OrbitMacWorktreeHandoffRequest?>(
            get: { isActive ? store.ui.worktreeHandoffRequest : nil },
            set: { next in
                if isActive { store.ui.worktreeHandoffRequest = next }
            }
        )
        let exportTranscriptBinding = Binding<OrbitMacScopedSessionSheetRequest?>(
            get: { isActive ? store.ui.exportTranscriptRequest : nil },
            set: { next in
                if isActive { store.ui.exportTranscriptRequest = next }
            }
        )
        let copyCodeBlocksBinding = Binding<OrbitMacScopedSessionSheetRequest?>(
            get: { isActive ? store.ui.copyCodeBlocksRequest : nil },
            set: { next in
                if isActive { store.ui.copyCodeBlocksRequest = next }
            }
        )
        let pairingQrBinding = Binding<OrbitPairingQrSheetItem?>(
            get: {
                guard isActive, let hostId = store.ui.pairingQrHostId else { return nil }
                return OrbitPairingQrSheetItem(id: hostId)
            },
            set: { next in
                if isActive { store.ui.pairingQrHostId = next?.id }
            }
        )

        Color.clear
            .frame(width: 1, height: 1)
            .sheet(isPresented: onboardingBinding) {
                OrbitMacOnboardingSheet(
                    store: store,
                    preferences: preferences,
                    onDismiss: { store.ui.isOnboardingPresented = false }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: worktreeHandoffBinding) { request in
                OrbitMacWorktreeHandoffSheet(
                    store: store,
                    request: request,
                    onDismiss: { store.ui.worktreeHandoffRequest = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: exportTranscriptBinding) { request in
                OrbitMacExportTranscriptSheet(
                    store: store,
                    request: request,
                    onDismiss: { store.ui.exportTranscriptRequest = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: copyCodeBlocksBinding) { request in
                OrbitMacCopyCodeBlocksSheet(
                    store: store,
                    request: request,
                    onDismiss: { store.ui.copyCodeBlocksRequest = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(item: pairingQrBinding) { item in
                OrbitMacPairingQrSheet(
                    store: store,
                    hostId: item.id,
                    onDismiss: { store.ui.pairingQrHostId = nil }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
            .sheet(isPresented: archivedBinding) {
                OrbitMacArchivedConversationsSheet(
                    store: store,
                    onDismiss: { store.ui.isArchivedSheetPresented = false }
                )
                .environment(\.orbitPalette, palette)
                .environment(\.orbitDensity, preferences.density)
            }
    }
}
