import AppKit
import Observation
import SwiftUI

// MARK: - Warm Settings Presentation State

@MainActor
@Observable
final class OrbitMacSettingsPresentationState {
    var isVisible: Bool = false
    var requestedSection: OrbitMacSettingsSection? = nil
    var lastSelectedSection: OrbitMacSettingsSection = .general
    var openNonce: UInt64 = 0
}

// MARK: - Settings Modal Sheet Window & Window Controller

@MainActor
final class OrbitMacSettingsSheetWindow: NSWindow {
    var isPresentedAsSheet: Bool = false
    var onDismissSheet: (() -> Void)?

    override var toolbar: NSToolbar? {
        didSet {
            lockToolbarCustomization()
        }
    }

    func lockToolbarCustomization() {
        toolbar?.allowsUserCustomization = false
        if #available(macOS 15.0, *) {
            toolbar?.allowsDisplayModeCustomization = false
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if isPresentedAsSheet {
            onDismissSheet?()
            return
        }
        super.cancelOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        if isPresentedAsSheet,
           event.keyCode == 53,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty {
            cancelOperation(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func performClose(_ sender: Any?) {
        if isPresentedAsSheet {
            onDismissSheet?()
            return
        }
        super.performClose(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if isPresentedAsSheet, item.action == #selector(NSWindow.performClose(_:)) {
            return true
        }
        return super.validateUserInterfaceItem(item)
    }
}

@MainActor
final class OrbitMacSettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Canonical Settings modal geometry aligned with Tauri Desktop (`min(1180, 92vw) × min(820, 88vh)`).
    static let defaultSheetSize = NSSize(width: 1180, height: 820)
    static let minSheetSize = NSSize(width: 640, height: 460)
    static let maxSheetSize = NSSize(width: 1180, height: 820)
    /// Users can drag-resize the Settings sheet freely up to 1360×920 for wide Usage/Instructions panes.
    static let maxUserResizableSheetSize = NSSize(width: 1360, height: 920)
    static let sheetWidthRatio: CGFloat = 0.92
    static let sheetHeightRatio: CGFloat = 0.88
    /// Left sidebar column width aligned with Tauri Desktop's `240px` Settings rail.
    static let sidebarMinWidth: CGFloat = 240
    static let sidebarIdealWidth: CGFloat = 240
    static let sidebarMaxWidth: CGFloat = 272

    static func resolveSheetSize(forParentSize parentSize: NSSize?) -> NSSize {
        guard let parent = parentSize, parent.width > 0, parent.height > 0 else {
            return defaultSheetSize
        }
        let horizontalMargin: CGFloat = 40
        let verticalMargin: CGFloat = 64
        let maxAvailableWidth = max(520, (parent.width - horizontalMargin).rounded())
        let maxAvailableHeight = max(380, (parent.height - verticalMargin).rounded())
        let proportionalWidth = (parent.width * sheetWidthRatio).rounded()
        let proportionalHeight = (parent.height * sheetHeightRatio).rounded()
        let width = min(maxSheetSize.width, min(maxAvailableWidth, max(minSheetSize.width, proportionalWidth)))
        let height = min(maxSheetSize.height, min(maxAvailableHeight, max(minSheetSize.height, proportionalHeight)))
        return NSSize(width: width, height: height)
    }

    private let store: OrbitMacAppStore
    private let preferences: OrbitMacWindowPreferences
    private let hotkeyController: OrbitMacGlobalHotkeyController
    private let onHotkeyPresetChanged: (OrbitGlobalHotkeyPreset) -> Void
    private let onMenuBarVisibilityChanged: (Bool) -> Void
    private let presentationState = OrbitMacSettingsPresentationState()
    private weak var presentingParentWindow: NSWindow?
    private weak var pendingParentWindow: NSWindow?
    private var presentationGeneration: UInt64 = 0
    private var hasConfiguredSidebarThickness: Bool = false

    var isPresentedAsSheet: Bool {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow else { return false }
        return sheetWindow.isPresentedAsSheet || sheetWindow.sheetParent != nil || presentingParentWindow != nil
    }

    var isSettingsContentVisible: Bool {
        presentationState.isVisible
    }

    init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        hotkeyController: OrbitMacGlobalHotkeyController,
        onHotkeyPresetChanged: @escaping (OrbitGlobalHotkeyPreset) -> Void,
        onMenuBarVisibilityChanged: @escaping (Bool) -> Void
    ) {
        self.store = store
        self.preferences = preferences
        self.hotkeyController = hotkeyController
        self.onHotkeyPresetChanged = onHotkeyPresetChanged
        self.onMenuBarVisibilityChanged = onMenuBarVisibilityChanged

        let window = OrbitMacSettingsSheetWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSheetSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = OrbitL10n.tr("Orbit Settings")
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.minSize = Self.minSheetSize
        window.maxSize = Self.maxUserResizableSheetSize
        window.center()

        super.init(window: window)
        window.delegate = self
        window.onDismissSheet = { [weak self] in
            self?.dismissSheet()
        }
        window.lockToolbarCustomization()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Mounts `NSHostingController` lazily on open and unmounts when dismissed so hidden Settings
    /// retains zero AppKit/SwiftUI view tree memory and triggers zero `@Observable` invalidations.
    private func mountOrWakeContent(on sheetWindow: OrbitMacSettingsSheetWindow) {
        let requested = store.requestedSettingsSection
        store.requestedSettingsSection = nil
        if let requested {
            presentationState.lastSelectedSection = requested
        }

        if sheetWindow.contentViewController == nil {
            hasConfiguredSidebarThickness = false
            presentationState.isVisible = true
            presentationState.requestedSection = nil
            presentationState.openNonce &+= 1
            let hostingController = NSHostingController(
                rootView: OrbitMacSettingsRootView(
                    store: store,
                    preferences: preferences,
                    hotkeyController: hotkeyController,
                    presentationState: presentationState,
                    initialSection: requested ?? presentationState.lastSelectedSection,
                    onHotkeyPresetChanged: onHotkeyPresetChanged,
                    onMenuBarVisibilityChanged: onMenuBarVisibilityChanged,
                    onDismiss: { [weak self] in self?.dismissSheet() }
                )
            )
            hostingController.sizingOptions = []
            sheetWindow.contentViewController = hostingController
            sheetWindow.lockToolbarCustomization()
            applySidebarColumnWidth(on: sheetWindow, isInitialMount: true)
        } else {
            if let requested {
                presentationState.requestedSection = requested
            }
            presentationState.isVisible = true
            presentationState.openNonce &+= 1
            sheetWindow.lockToolbarCustomization()
            applySidebarColumnWidth(on: sheetWindow, isInitialMount: false)
        }
    }

    private func applySidebarColumnWidth(on sheetWindow: OrbitMacSettingsSheetWindow, isInitialMount: Bool) {
        let enforceWidth: @MainActor () -> Void = { [weak self, weak sheetWindow] in
            guard let self, let sheetWindow, let rootView = sheetWindow.contentView else { return }
            if !self.hasConfiguredSidebarThickness,
               let splitVC = Self.findSplitViewController(from: sheetWindow.contentViewController),
               let sidebarItem = splitVC.splitViewItems.first {
                sidebarItem.minimumThickness = Self.sidebarMinWidth
                sidebarItem.maximumThickness = Self.sidebarMaxWidth
                self.hasConfiguredSidebarThickness = true
            }
            if let splitView = Self.findSplitView(in: rootView),
               let sidebarPane = splitView.arrangedSubviews.first {
                let currentWidth = sidebarPane.frame.width
                if currentWidth < Self.sidebarMinWidth - 1.0 || currentWidth > Self.sidebarMaxWidth + 1.0 {
                    rootView.layoutSubtreeIfNeeded()
                    let postLayoutWidth = sidebarPane.frame.width
                    if postLayoutWidth < Self.sidebarMinWidth - 1.0 || postLayoutWidth > Self.sidebarMaxWidth + 1.0 {
                        splitView.setPosition(Self.sidebarIdealWidth, ofDividerAt: 0)
                        splitView.layoutSubtreeIfNeeded()
                    }
                }
            } else if isInitialMount {
                rootView.layoutSubtreeIfNeeded()
            }
        }
        enforceWidth()
        if isInitialMount {
            DispatchQueue.main.async {
                enforceWidth()
            }
        }
    }

    private static func findSplitViewController(from controller: NSViewController?) -> NSSplitViewController? {
        guard let controller else { return nil }
        if let splitVC = controller as? NSSplitViewController {
            return splitVC
        }
        for child in controller.children {
            if let found = findSplitViewController(from: child) {
                return found
            }
        }
        return nil
    }

    private static func findSplitView(in view: NSView) -> NSSplitView? {
        if let sv = view as? NSSplitView {
            return sv
        }
        for subview in view.subviews {
            if let found = findSplitView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func pauseContentIfHidden() {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow,
              !isPresentedAsSheet,
              !sheetWindow.isVisible else { return }
        store.shortcuts.isRecordingShortcut = false
        presentationState.isVisible = false
        hasConfiguredSidebarThickness = false
        sheetWindow.contentViewController = nil
    }

    func presentAsSheet(on parentWindow: NSWindow, initialSection: OrbitMacSettingsSection? = nil) {
        if let initialSection {
            store.requestedSettingsSection = initialSection
        }
        presentAsSheet(in: parentWindow)
    }

    func presentAsSheet(in parentWindow: NSWindow) {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow else { return }
        if (presentingParentWindow === parentWindow || sheetWindow.sheetParent === parentWindow)
            && sheetWindow.isPresentedAsSheet {
            if let requested = store.requestedSettingsSection {
                store.requestedSettingsSection = nil
                presentationState.requestedSection = requested
            }
            presentationState.isVisible = true
            sheetWindow.makeKey()
            return
        }

        presentationGeneration &+= 1
        let gen = presentationGeneration

        if let existingParent = sheetWindow.sheetParent {
            store.shortcuts.isRecordingShortcut = false
            pendingParentWindow = parentWindow
            presentingParentWindow = nil
            sheetWindow.isPresentedAsSheet = false
            existingParent.endSheet(sheetWindow)
            return
        }

        pendingParentWindow = nil
        if sheetWindow.isVisible {
            sheetWindow.orderOut(nil)
        }
        beginSheetPresentation(on: parentWindow, sheetWindow: sheetWindow, generation: gen)
    }

    private func beginSheetPresentation(
        on parentWindow: NSWindow,
        sheetWindow: OrbitMacSettingsSheetWindow,
        generation gen: UInt64
    ) {
        let targetSize = Self.resolveSheetSize(forParentSize: parentWindow.frame.size)
        sheetWindow.minSize = NSSize(
            width: min(Self.minSheetSize.width, targetSize.width),
            height: min(Self.minSheetSize.height, targetSize.height)
        )
        sheetWindow.maxSize = Self.maxUserResizableSheetSize
        if sheetWindow.frame.size != targetSize {
            sheetWindow.setContentSize(targetSize)
        }
        mountOrWakeContent(on: sheetWindow)
        if abs(sheetWindow.frame.width - targetSize.width) > 1 || abs(sheetWindow.frame.height - targetSize.height) > 1 {
            sheetWindow.setContentSize(targetSize)
        }
        sheetWindow.isPresentedAsSheet = true
        sheetWindow.isMovable = false
        presentingParentWindow = parentWindow

        parentWindow.beginSheet(sheetWindow) { [weak self, weak sheetWindow] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let nextParent = self.pendingParentWindow, let sheetWindow {
                    self.pendingParentWindow = nil
                    if nextParent.isVisible {
                        self.beginSheetPresentation(
                            on: nextParent,
                            sheetWindow: sheetWindow,
                            generation: self.presentationGeneration
                        )
                        return
                    }
                }
                guard self.presentationGeneration == gen else {
                    if self.pendingParentWindow == nil && !self.isPresentedAsSheet {
                        sheetWindow?.orderOut(nil)
                        self.pauseContentIfHidden()
                    }
                    return
                }
                self.presentingParentWindow = nil
                sheetWindow?.isPresentedAsSheet = false
                sheetWindow?.orderOut(nil)
                self.store.shortcuts.isRecordingShortcut = false
                self.pauseContentIfHidden()
            }
        }
    }

    func dismissSheet() {
        guard let sheetWindow = window as? OrbitMacSettingsSheetWindow else { return }
        store.shortcuts.isRecordingShortcut = false
        presentationState.isVisible = false
        pendingParentWindow = nil
        if let parent = sheetWindow.sheetParent ?? presentingParentWindow {
            presentingParentWindow = nil
            sheetWindow.isPresentedAsSheet = false
            parent.endSheet(sheetWindow)
        } else {
            sheetWindow.isPresentedAsSheet = false
            sheetWindow.orderOut(nil)
            pauseContentIfHidden()
        }
    }

    func windowWillClose(_ notification: Notification) {
        store.shortcuts.isRecordingShortcut = false
        presentationState.isVisible = false
        presentationGeneration &+= 1
        pendingParentWindow = nil
        presentingParentWindow = nil
        hasConfiguredSidebarThickness = false
        if let sheetWindow = window as? OrbitMacSettingsSheetWindow {
            sheetWindow.isPresentedAsSheet = false
            sheetWindow.contentViewController = nil
        }
    }

    override func showWindow(_ sender: Any?) {
        if let sheetWindow = window as? OrbitMacSettingsSheetWindow, isPresentedAsSheet {
            presentationState.isVisible = true
            sheetWindow.makeKey()
            return
        }
        presentationGeneration &+= 1
        pendingParentWindow = nil
        if let sheetWindow = window as? OrbitMacSettingsSheetWindow {
            mountOrWakeContent(on: sheetWindow)
            sheetWindow.isPresentedAsSheet = false
            sheetWindow.isMovable = true
            sheetWindow.maxSize = Self.maxUserResizableSheetSize
        }
        super.showWindow(sender)
    }
}
