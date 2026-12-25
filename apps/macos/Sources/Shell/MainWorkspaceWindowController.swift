import AppKit
import Observation
import os
import SwiftUI

// MARK: - Raycast Agents + Apple HIG Native AppKit Window & Automatic Liquid Glass Split Shell

/// Lightweight `NSSplitViewController` subclass that routes AppKit's built-in `.toggleSidebar`
/// toolbar action through `MainWorkspaceWindowController`'s coordinated zero-reflow transition.
@MainActor
final class OrbitMainSplitViewController: NSSplitViewController {
    var onToggleSidebarOverride: ((Any?) -> Void)?

    override func toggleSidebar(_ sender: Any?) {
        if let onToggleSidebarOverride {
            onToggleSidebarOverride(sender)
            return
        }
        super.toggleSidebar(sender)
    }
}

/// Plain clipping container (zero `NSGlassEffectView`) wrapping `OrbitMacInspectorView` so
/// animated expand/collapse slides the Right Side Panel cleanly at its full target width
/// without squishing tabs, Diff views, Code Editor, or Subagent panes across 0→480pt.
@MainActor
final class OrbitInspectorSlideContainerViewController: NSViewController {
    let hostingController: NSHostingController<OrbitMacInspectorView>
    private var trailingConstraint: NSLayoutConstraint?
    private var lockedWidthConstraint: NSLayoutConstraint?
    private(set) var isWidthLockedForSlide: Bool = false

    init(hostingController: NSHostingController<OrbitMacInspectorView>) {
        self.hostingController = hostingController
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let container = NSView(frame: .zero)
        container.wantsLayer = true
        container.clipsToBounds = true
        self.view = container

        addChild(hostingController)
        let hostView = hostingController.view
        hostView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(hostView)

        let trailing = hostView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        let lockedWidth = hostView.widthAnchor.constraint(
            equalToConstant: CGFloat(OrbitSidePanelScopeModel.defaultWidth)
        )
        lockedWidth.isActive = false
        NSLayoutConstraint.activate([
            hostView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            trailing,
            hostView.topAnchor.constraint(equalTo: container.topAnchor),
            hostView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        trailingConstraint = trailing
        lockedWidthConstraint = lockedWidth
    }

    func lockWidthForSlide(_ targetWidth: CGFloat) {
        loadViewIfNeeded()
        let clamped = max(CGFloat(OrbitSidePanelScopeModel.minWidth), targetWidth)
        isWidthLockedForSlide = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        trailingConstraint?.isActive = false
        lockedWidthConstraint?.constant = clamped
        lockedWidthConstraint?.isActive = true
        view.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    func unlockWidthAfterSlide() {
        guard isWidthLockedForSlide else { return }
        isWidthLockedForSlide = false
        let lockedWidth = lockedWidthConstraint?.constant ?? 0
        let skipLayout = view.isHidden || abs(view.bounds.width - lockedWidth) <= 0.5
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        lockedWidthConstraint?.isActive = false
        trailingConstraint?.isActive = true
        if !skipLayout {
            view.layoutSubtreeIfNeeded()
        }
        CATransaction.commit()
    }
}

@MainActor
private final class OrbitMainWorkspaceWindow: NSWindow {
    private static let isRunningUnderXCTest: Bool =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        if Self.isRunningUnderXCTest {
            return frameRect
        }
        return super.constrainFrameRect(frameRect, to: screen)
    }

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
        static let toggleOverview = NSToolbarItem.Identifier("orbit.toggleOverview")
        static let workbenchTrackingSeparator = NSToolbarItem.Identifier("orbit.workbenchTrackingSeparator")
        static let inspectorTabStrip = NSToolbarItem.Identifier("orbit.inspectorTabStrip")
        static let toggleInspector = NSToolbarItem.Identifier("orbit.toggleInspector")
        static let conversationActions = NSToolbarItem.Identifier("orbit.conversationActions")
    }

    static let defaultWindowSize = NSSize(width: 1440, height: 880)
    static let minWindowSize = NSSize(width: 680, height: 560)
    nonisolated static let windowAutosaveName = NSWindow.FrameAutosaveName("OrbitMainWindow")
    nonisolated static let splitViewAutosaveName = NSSplitView.AutosaveName("OrbitMacMainSplitView")
    nonisolated static let defaultSidebarWidthMigrationKey = "orbit.macos.migratedDefaultSidebarWidth280.v1"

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
        ToolbarID.conversationActions,
        ToolbarID.workbenchTrackingSeparator,
        .flexibleSpace,
        ToolbarID.toggleInspector,
    ]

    static weak var activeSheetHost: MainWorkspaceWindowController?
    static let liveControllers = NSHashTable<MainWorkspaceWindowController>.weakObjects()
    private static let parkedInspectorPurgeRegistration: Void = {
        OrbitDesignCacheManager.registerPurgeHook("MainWorkspaceWindowController.parkedInspectors") {
            Task { @MainActor in
                for controller in MainWorkspaceWindowController.liveControllers.allObjects {
                    controller.teardownParkedInspectorIfHidden()
                }
            }
        }
    }()

    let store: OrbitMacAppStore
    let preferences: OrbitMacWindowPreferences
    let isPrimaryWindow: Bool
    let windowAutosaveName: NSWindow.FrameAutosaveName
    let splitViewAutosaveName: NSSplitView.AutosaveName
    let sidebarMigrationDefaultsKey: String
    let onOpenCommandPalette: () -> Void
    let onOpenSettings: () -> Void

    var onWindowWillClose: (() -> Void)?

    let splitViewController = OrbitMainSplitViewController()
    let inspectorHostState = OrbitMacInspectorHostState()
    let inspectorToolbarBridge = OrbitMacInspectorToolbarBridge()
    let sheetHostState = OrbitMacWindowSheetHostState()
    let sidebarHostController: NSHostingController<OrbitMacSidebarView>
    let stageController: OrbitStageContainerViewController
    let inspectorHostController: NSHostingController<OrbitMacInspectorView>
    let inspectorContainerController: OrbitInspectorSlideContainerViewController
    let sidebarSplitItem: NSSplitViewItem
    let stageSplitItem: NSSplitViewItem
    let inspectorSplitItem: NSSplitViewItem

    final class WindowActionBox {
        var onNewSession: ((String?, String?) -> Void)?
        var onCloseInspector: (() -> Void)?
    }

    let actionBox = WindowActionBox()
    var isObservingWindowState = false
    var isSyncingInspectorCollapse = false
    var isInspectorCollapseAnimating = false
    var isInspectorTransitionAnimating = false
    var inspectorTransitionGeneration: UInt64 = 0
    var isSidebarTransitionAnimating = false
    var sidebarTransitionGeneration: UInt64 = 0
    var inspectorSlideDriver: OrbitSplitSlideDisplayLinkDriver?
    var isApplyingStoredInspectorWidth = false
    var inspectorCollapsedObservation: NSKeyValueObservation?
    let splitResizeObserver = OrbitNotificationObserverHolder()
    let stageContextObserver = OrbitNotificationObserverHolder()
    var hasAppliedInitialSidebarWidth = false
    var lastNonCollapsedSidebarWidth: CGFloat = MainWorkspaceWindowController.defaultSidebarWidth
    var sidebarAutoCollapsedForNarrowWidth = false
    var inspectorAutoCollapsedForNarrowWidth = false
    var isUpdatingResponsiveSidebar = false
    let windowDoubleClickMonitor = OrbitEventMonitorHolder()
    var suppressNextTitlebarDoubleClickUp = false
    var isZoomHudVisible = false
    weak var commandPaletteToolbarItem: NSToolbarItem?
    weak var titleBreadcrumbMaxWidthConstraint: NSLayoutConstraint?
    weak var overviewToolbarItem: NSToolbarItem?
    weak var overviewDotBadgeView: OrbitToolbarToggleDotView?
    weak var inspectorTabStripToolbarItem: NSToolbarItem?
    weak var inspectorTabStripMaxWidthConstraint: NSLayoutConstraint?
    weak var inspectorToolbarItem: NSToolbarItem?
    weak var inspectorDotBadgeView: OrbitToolbarToggleDotView?
    weak var conversationActionsToolbarItem: NSToolbarItem?
    var hasScheduledToolbarDotRetry = false

    // Per-window Inspector focus isolation (`⌘⇧N` multi-window safe)
    var isInspectorFocused: Bool = false
    var isSyncingWindowInspectorFocus: Bool = false

    func clearWindowInspectorFocusOnClose() {
        isInspectorFocused = false
    }

    // Buffered live-resize Inspector width (eliminates 120Hz @Observable `panelWidth` thrash mid-drag)
    var pendingLiveResizeInspectorWidth: (width: Double, viewportWidth: Double)?
    var hasPendingDefaultModeWidthFlush: Bool = false
    var pendingInspectorRefreshTask: Task<Void, Never>?
    var pendingInspectorTeardownTask: Task<Void, Never>?

    private var toastBannerHost: OrbitAutoPassThroughHostingView<OrbitMacShellToastBannerHost>?
    private var zoomHudHost: OrbitAutoPassThroughHostingView<OrbitMacShellZoomHUDHost>?
    private var sheetBridgeHost: OrbitNonInteractiveOverlayHostingView<OrbitMacWindowSheetsBridgeView>?
    let mediaLightboxController: OrbitMacInWindowMediaLightboxController
    private var mediaLightboxHost: OrbitAutoPassThroughHostingView<OrbitMacInWindowMediaLightboxOverlayView>?
    private weak var savedResponderBeforeLightbox: NSResponder?

    var isMediaLightboxPresented: Bool {
        mediaLightboxController.isPresented
    }

    var isEffectiveInspectorFocused: Bool {
        guard store.sidePanel.isActiveScopeOpen, !inspectorSplitItem.isCollapsed else {
            return false
        }
        if isResponderInsideInspector(window?.firstResponder) {
            return true
        }
        return isInspectorFocused
    }

    func setWindowInspectorFocused(_ focused: Bool) {
        isInspectorFocused = focused
        if focused {
            for other in Self.liveControllers.allObjects where other !== self {
                other.isInspectorFocused = false
            }
        }
        let isKeyOrSoleWindow = (window?.isKeyWindow == true) || (Self.liveControllers.allObjects.count <= 1)
        if isKeyOrSoleWindow && store.workbench.isInspectorFocused != focused {
            isSyncingWindowInspectorFocus = true
            store.workbench.isInspectorFocused = focused
            isSyncingWindowInspectorFocus = false
        }
    }

    func syncGlobalInspectorFocusFromThisKeyWindow() {
        let effective = isEffectiveInspectorFocused
        if store.workbench.isInspectorFocused != effective {
            isSyncingWindowInspectorFocus = true
            store.workbench.isInspectorFocused = effective
            isSyncingWindowInspectorFocus = false
        }
    }

    var shouldCloseActiveInspectorTabOnPerformClose: Bool {
        guard window?.isKeyWindow == true,
              isEffectiveInspectorFocused else {
            return false
        }
        if !store.sidePanel.tabs.isEmpty {
            return true
        }
        if let scope = store.activeInspectorScope {
            return store.workbench.isLaunchpadActiveByScopeKey[scope.storageKey] ?? false
        }
        return false
    }

    func closeActiveInspectorTabFromWindowClose() {
        guard window?.isKeyWindow == true,
              store.sidePanel.isActiveScopeOpen else {
            return
        }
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

    lazy var conversationActionsMenu: NSMenu = {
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
        let initialInspectorOpen = (store.workspacePanel == .conversation) && store.sidePanel.isActiveScopeOpen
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
                toolbarBridge: self.inspectorToolbarBridge,
                onClose: { box.onCloseInspector?() }
            )
        )
        self.inspectorHostController.sizingOptions = []
        self.inspectorContainerController = OrbitInspectorSlideContainerViewController(
            hostingController: self.inspectorHostController
        )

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

        // 3. Trailing On-Demand Right Workbench Side Panel (starts collapsed for calm 2-column resting layout).
        // Use `NSSplitViewItem(viewController:)` instead of `inspectorWithViewController:` so macOS 26/27 Tahoe
        // never wraps code editors, diffs, terminals, or subagent transcripts in an opaque/frosted `NSGlassEffectView`
        // that washes out the top tab strip and overlays SwiftUI/NSTextView content.
        let inspectorItem = NSSplitViewItem(viewController: inspectorContainerController)
        inspectorItem.minimumThickness = CGFloat(OrbitSidePanelScopeModel.minWidth)
        inspectorItem.maximumThickness = Self.maxInspectorWidth
        inspectorItem.holdingPriority = NSLayoutConstraint.Priority(260)
        inspectorItem.canCollapse = true
        inspectorItem.titlebarSeparatorStyle = .none
        inspectorItem.isCollapsed = !initialInspectorOpen
        self.inspectorContainerController.view.isHidden = !initialInspectorOpen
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
        _ = Self.parkedInspectorPurgeRegistration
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
        inspectorToolbarBridge.onFocusInspector = { [weak self] in
            self?.setWindowInspectorFocused(true)
        }
        splitViewController.onToggleSidebarOverride = { [weak self] _ in
            self?.toggleSidebar()
        }

        splitViewController.addSplitViewItem(sidebarSplitItem)
        splitViewController.addSplitViewItem(stageSplitItem)
        splitViewController.addSplitViewItem(inspectorSplitItem)

        // Register synchronous scope-switch Inspector sync BEFORE `installShellOverlaysAndSheets()`
        // loads `stageController`'s view so `MainWorkspaceWindowController.handleStageContextDidChange()`
        // ALWAYS snaps Inspector collapse/expand & lays out `splitView` BEFORE `stageController.syncStageState()`
        // computes Overview docking on Frame 0 (zero 1-frame Inspector flash or Overview width crush!).
        stageContextObserver.observe(
            name: OrbitMacAppStore.stageContextDidChangeNotification,
            object: store,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleStageContextDidChange()
            }
        }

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
        splitResizeObserver.replaceSingle(
            name: NSSplitView.didResizeSubviewsNotification,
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
        observeGlobalInspectorFocusState()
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

    func claimActiveSheetHost() {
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
        inspectorSlideDriver = nil
        splitResizeObserver.invalidate()
        stageContextObserver.invalidate()
        windowDoubleClickMonitor.invalidate()
    }

    // MARK: - Shell Overlays & Native SwiftUI Sheet Host

    private func installShellOverlaysAndSheets() {
        stageController.loadViewIfNeeded()
        let stageLaneView = stageController.conversationLaneView
        let splitView = splitViewController.view

        // 1. Bottom-Center Interactive Toast Banner (strictly hit-tested only when a toast is active).
        //    (Top-of-stage floating banner intentionally removed across all states; upgrade alerts live
        //    above the left sidebar footer pill matching Raycast Agents.)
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
        stageLaneView.addSubview(toastHost)
        NSLayoutConstraint.activate([
            toastHost.centerXAnchor.constraint(equalTo: stageLaneView.centerXAnchor),
            toastHost.bottomAnchor.constraint(equalTo: stageLaneView.bottomAnchor, constant: -22),
            toastHost.widthAnchor.constraint(lessThanOrEqualTo: stageLaneView.widthAnchor, constant: -32),
        ])
        toastBannerHost = toastHost

        // 3. Center Ephemeral Zoom HUD (interactive when visible; passes through cleanly when hidden).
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

        // 5. Full-Window In-Window Media Lightbox Overlay (zero separate NSWindow; pass-through when dismissed).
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
        windowDoubleClickMonitor.installLocal(matching: [.leftMouseDown, .rightMouseDown, .leftMouseUp]) { [weak self] event in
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
            let inspectorView = inspectorContainerController.view
            if inspectorView.window === window {
                let ptInInspector = inspectorView.convert(loc, from: nil)
                if inspectorView.bounds.contains(ptInInspector) {
                    setWindowInspectorFocused(true)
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
        if hitStage || hitSidebar {
            setWindowInspectorFocused(false)
        }
    }

    func observeGlobalInspectorFocusState() {
        guard isObservingWindowState else { return }
        withObservationTracking {
            _ = store.workbench.isInspectorFocused
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingWindowState else { return }
                if !self.isSyncingWindowInspectorFocus, self.window?.isKeyWindow == true {
                    let next = self.store.workbench.isInspectorFocused
                        && self.store.sidePanel.isActiveScopeOpen
                        && !self.inspectorSplitItem.isCollapsed
                    if self.isInspectorFocused != next {
                        self.isInspectorFocused = next
                        if next {
                            for other in Self.liveControllers.allObjects where other !== self {
                                other.isInspectorFocused = false
                            }
                        }
                    }
                }
                self.observeGlobalInspectorFocusState()
            }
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

        if let toolbarItems = window.toolbar?.items {
            for item in toolbarItems {
                guard let itemView = item.view else { continue }
                if hitView === itemView || hitView.isDescendant(of: itemView) {
                    return false
                }
            }
        }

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

    func setSplitDividerPosition(_ position: CGFloat, ofDividerAt index: Int, animated: Bool, duration: TimeInterval = 0.2) {
        let splitView = splitViewController.splitView
        let shouldAnimate = animated
            && (window?.isVisible == true)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            // Avoid `allowsImplicitAnimation = true` so Core Animation never leaks implicit frame
            // animations into nested SwiftUI Markdown / TextKit sublayers during divider snaps.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            splitView.setPosition(position, ofDividerAt: index)
            splitView.layoutSubtreeIfNeeded()
            CATransaction.commit()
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
        if let contentLayoutTop = window?.contentLayoutRect.maxY,
           event.locationInWindow.y > contentLayoutTop {
            return false
        }

        let tolerance: CGFloat = 6
        let panes = splitView.arrangedSubviews
        guard panes.count >= 2 else { return false }

        if !sidebarSplitItem.isCollapsed,
           !splitView.isSubviewCollapsed(panes[0]),
           !splitView.isSubviewCollapsed(panes[1]) {
            let divider0X = panes[0].frame.maxX
            if abs(point.x - divider0X) <= tolerance {
                setSplitDividerPosition(Self.defaultSidebarWidth, ofDividerAt: 0, animated: true, duration: 0.2)
                return true
            }
        }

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
                pendingLiveResizeInspectorWidth = nil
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
}
