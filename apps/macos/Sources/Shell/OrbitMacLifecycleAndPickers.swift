import AppKit
import Foundation
import os
import SwiftUI

// MARK: - Thread-Safe RAII NSEvent Monitor & NotificationCenter Observer Holders

/// Thread-safe RAII holder for a local or global `NSEvent` monitor token.
/// Automatically removes any active monitor when replaced, explicitly invalidated, or deallocated,
/// eliminating `nonisolated(unsafe)` monitor properties across controllers and SwiftUI bridges.
final class OrbitEventMonitorHolder: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Any?>(initialState: nil)

    init() {}

    @MainActor
    func installLocal(
        matching mask: NSEvent.EventTypeMask,
        handler: @escaping (NSEvent) -> NSEvent?
    ) {
        let token = NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
        store(token)
    }

    func store(_ monitor: Any?) {
        let previous = lock.withLock { state -> Any? in
            let old = state
            state = monitor
            return old
        }
        Self.removeIfNeeded(previous)
    }

    var isActive: Bool {
        lock.withLock { $0 != nil }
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

/// Thread-safe RAII holder for one or more `NotificationCenter` block observer tokens.
/// Automatically unregisters all stored observers on `invalidate()` or `deinit`,
/// eliminating `nonisolated(unsafe)` observer properties.
final class OrbitNotificationObserverHolder: @unchecked Sendable {
    private struct Entry: @unchecked Sendable {
        let center: NotificationCenter
        let token: NSObjectProtocol
    }

    private let lock = OSAllocatedUnfairLock<[Entry]>(initialState: [])

    init() {}

    @discardableResult
    func observe(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: Any? = nil,
        queue: OperationQueue? = .main,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> NSObjectProtocol {
        let token = center.addObserver(forName: name, object: object, queue: queue, using: block)
        lock.withLock { entries in
            entries.append(Entry(center: center, token: token))
        }
        return token
    }

    func replaceSingle(
        center: NotificationCenter = .default,
        name: Notification.Name,
        object: Any? = nil,
        queue: OperationQueue? = .main,
        using block: @escaping @Sendable (Notification) -> Void
    ) {
        invalidate()
        _ = observe(center: center, name: name, object: object, queue: queue, using: block)
    }

    func invalidate() {
        let removed = lock.withLock { entries -> [Entry] in
            let current = entries
            entries.removeAll()
            return current
        }
        for entry in removed {
            entry.center.removeObserver(entry.token)
        }
    }

    deinit {
        invalidate()
    }
}

// MARK: - Zero-Footprint NSWindow Reader for Scoped Modal Sheet Monitors

/// Captures the enclosing `NSWindow` (such as an attached modal sheet window) without participating
/// in pointer hit-testing or layout sizing.
struct OrbitWindowReaderView: NSViewRepresentable {
    let onWindowChanged: @MainActor (NSWindow?) -> Void

    final class ProbeNSView: NSView {
        var onWindowChanged: (@MainActor (NSWindow?) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    func makeNSView(context: Context) -> ProbeNSView {
        let view = ProbeNSView(frame: .zero)
        view.onWindowChanged = onWindowChanged
        return view
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        nsView.onWindowChanged = onWindowChanged
    }
}

// MARK: - Shared Local & Remote Project Folder Picker (`NSOpenPanel` + Remote Sheet Routing)

/// Unified project folder picker shared across Sidebar (`+`), Command Palette (`Add Project Folder…`),
/// and Onboarding (`Choose Folder…`), providing single-flight `NSOpenPanel` presentation, off-main
/// starting directory resolution, window-anchored sheet presentation, and remote-host sheet routing.
@MainActor
enum OrbitProjectFolderPicker {
    private static var isPresentingLocalPanel: Bool = false

    struct AddProjectOutcome: Sendable, Equatable {
        let didSelect: Bool
        let added: Bool
        let selectedPath: String?
    }

    static func presentForHost(
        store: OrbitMacAppStore,
        hostId: String,
        candidateCwd: String? = nil,
        preferredWindow: NSWindow? = nil,
        onEnsureWorkspaceWindow: (() -> Void)? = nil
    ) {
        if !store.isHostLocal(hostId) {
            onEnsureWorkspaceWindow?()
            store.remoteFolderPickerHostId = hostId
            return
        }
        Task { @MainActor in
            _ = await chooseLocalDirectoryAndAdd(
                store: store,
                hostId: hostId,
                candidateCwd: candidateCwd ?? store.activeCwd,
                preferredWindow: preferredWindow
            )
        }
    }

    @discardableResult
    static func chooseLocalDirectoryAndAdd(
        store: OrbitMacAppStore,
        hostId: String,
        candidateCwd: String? = nil,
        preferredWindow: NSWindow? = nil
    ) async -> AddProjectOutcome {
        guard !isPresentingLocalPanel, store.session != nil else {
            return AddProjectOutcome(didSelect: false, added: false, selectedPath: nil)
        }
        isPresentingLocalPanel = true
        defer { isPresentingLocalPanel = false }

        let rawCwd = (candidateCwd ?? store.activeCwd).trimmingCharacters(in: .whitespacesAndNewlines)
        let directoryURL: URL? = await Task.detached(priority: .userInitiated) {
            guard !rawCwd.isEmpty, rawCwd != "~" else { return nil }
            let expanded = (rawCwd as NSString).expandingTildeInPath
            guard !OrbitInspectorTabScopeContext.isUnsafeLocalFilesystemProbePath(expanded) else {
                return nil
            }
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
                ? url
                : nil
        }.value

        guard store.session != nil else {
            return AddProjectOutcome(didSelect: false, added: false, selectedPath: nil)
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = directoryURL
        panel.prompt = OrbitL10n.tr("Add Project")
        panel.message = OrbitL10n.tr("Choose a project folder to add to Orbit")

        let response: NSApplication.ModalResponse
        if let anchorWindow = resolveSheetAnchorWindow(preferredWindow: preferredWindow) {
            response = await panel.beginSheetModal(for: anchorWindow)
        } else {
            response = panel.runModal()
        }

        guard response == .OK, let selectedURL = panel.url, store.session != nil else {
            return AddProjectOutcome(didSelect: false, added: false, selectedPath: nil)
        }

        let path = selectedURL.path
        let ok = await store.addProjectDirectory(hostId: hostId, directory: path)
        return AddProjectOutcome(didSelect: true, added: ok, selectedPath: path)
    }

    static func resolveSheetAnchorWindow(preferredWindow: NSWindow? = nil) -> NSWindow? {
        if let preferredWindow, !(preferredWindow is NSPanel), preferredWindow.isVisible {
            return preferredWindow
        }
        if let keyWin = NSApp?.keyWindow, !(keyWin is NSPanel), keyWin.isVisible {
            return keyWin
        }
        if let mainWin = NSApp?.mainWindow, !(mainWin is NSPanel), mainWin.isVisible {
            return mainWin
        }
        return NSApp?.windows.first(where: {
            !($0 is NSPanel) && ($0.windowController is MainWorkspaceWindowController) && $0.isVisible
        })
    }
}
