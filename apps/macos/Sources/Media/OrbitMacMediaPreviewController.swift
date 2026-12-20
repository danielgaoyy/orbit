import AppKit
import AVFoundation
import AVKit
import Foundation
import PDFKit
import SwiftUI

// MARK: - Unified Media Preview Key Router (Shared by Window & In-Window Lightbox Controllers)

@MainActor
enum OrbitMacMediaPreviewKeyRouter {
    static func handleKeyDown(
        _ event: NSEvent,
        state: OrbitMacMediaPreviewControllerState,
        activeItem: OrbitMacMediaPreviewItem?,
        window: NSWindow,
        onClose: () -> Void
    ) -> NSEvent? {
        // Never intercept keys while an attached sheet (e.g. Save-As NSSavePanel) is open.
        guard window.attachedSheet == nil, window.sheetParent == nil else {
            return event
        }
        // Yield to active CJK IME composition or editable text inputs inside the window.
        if let inputClient = window.firstResponder as? NSTextInputClient, inputClient.hasMarkedText() {
            return event
        }
        if isEditableTextInput(window.firstResponder) {
            return event
        }

        let modality = activeItem?.modality
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .intersection([.command, .control, .option, .shift])
        let modsWithoutShift = mods.subtracting([.shift])

        // 1. Command-modified shortcuts (`⌘C` Copy Image, `⌘S` Save, `⌘+`/`⌘-`/`⌘0` Zoom)
        if modsWithoutShift == [.command], let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "c" where mods == [.command] && modality == .image:
                state.send(.copyImage)
                return nil
            case "s" where mods == [.command]:
                state.send(.saveAs)
                return nil
            case "+", "=":
                if modality == .image {
                    state.send(.zoomIn)
                    return nil
                }
                return event
            case "-", "_":
                if modality == .image {
                    state.send(.zoomOut)
                    return nil
                }
                return event
            case "0" where mods == [.command] && modality == .image:
                state.send(.resetZoom)
                return nil
            default:
                return event
            }
        }

        // 2. Unmodified navigation & playback keys (`Esc`, `Space`, `←`, `→`)
        if mods.isEmpty {
            switch event.keyCode {
            case 53: // Escape
                onClose()
                return nil

            case 49: // Space: let PDFView scroll; toggle video/audio play/pause; Quick Look close on image/unknown
                if modality == .pdf {
                    return event
                }
                if modality == .video || modality == .audio {
                    state.send(.togglePlayPause)
                    return nil
                }
                onClose()
                return nil

            case 123: // Left arrow
                if shouldYieldHorizontalArrows(in: window, modality: modality) {
                    return event
                }
                if state.gallery.count > 1 {
                    state.send(.previousItem)
                    return nil
                }

            case 124: // Right arrow
                if shouldYieldHorizontalArrows(in: window, modality: modality) {
                    return event
                }
                if state.gallery.count > 1 {
                    state.send(.nextItem)
                    return nil
                }

            default:
                break
            }
        }

        // 3. Bare zoom keys (`+`/`=`/`-`/`_`/`0`) on image previews
        if modality == .image, modsWithoutShift.isEmpty, let chars = event.charactersIgnoringModifiers {
            switch chars {
            case "+", "=":
                state.send(.zoomIn)
                return nil
            case "-", "_":
                state.send(.zoomOut)
                return nil
            case "0" where mods.isEmpty:
                state.send(.resetZoom)
                return nil
            default:
                break
            }
        }

        return event
    }

    private static func isEditableTextInput(_ responder: NSResponder?) -> Bool {
        if let tv = responder as? NSTextView {
            return tv.isEditable
        }
        if let tf = responder as? NSTextField {
            return tf.isEditable
        }
        if let text = responder as? NSText {
            return text.isEditable
        }
        return false
    }

    /// Yields `←` / `→` to `AVPlayerView` (scrubbing / inline playback controls) or `PDFView`
    /// whenever the user has an active text selection inside the PDF document.
    private static func shouldYieldHorizontalArrows(
        in window: NSWindow,
        modality: OrbitMacMediaModality?
    ) -> Bool {
        var cursor: NSResponder? = window.firstResponder
        while let node = cursor {
            if node is AVPlayerView {
                return true
            }
            if let pdfView = node as? PDFView,
               let selected = pdfView.currentSelection?.string,
               !selected.isEmpty {
                return true
            }
            if NSStringFromClass(type(of: node)).contains("AVPlayer") {
                return true
            }
            if let view = node as? NSView {
                cursor = view.superview
            } else {
                break
            }
        }

        if modality == .pdf,
           let root = window.contentView,
           let pdfView = findDescendant(ofType: PDFView.self, in: root),
           let selected = pdfView.currentSelection?.string,
           !selected.isEmpty {
            return true
        }
        return false
    }

    private static func findDescendant<T: NSView>(ofType type: T.Type, in view: NSView) -> T? {
        if let matched = view as? T {
            return matched
        }
        for subview in view.subviews {
            if let found = findDescendant(ofType: type, in: subview) {
                return found
            }
        }
        return nil
    }
}

// MARK: - Floating Native Lightbox Window Controller (`isReleasedWhenClosed = false`)

@MainActor
final class OrbitMacMediaPreviewWindowController: NSWindowController, NSWindowDelegate {
    private let preferences: OrbitMacWindowPreferences
    private let onSaveItem: (OrbitMacMediaPreviewItem, URL) -> Void
    private let onCiteTimestamp: ((String, Double) -> Void)?
    private let onCitePdfPage: ((String, Int) -> Void)?
    private let onOpenInSidePanel: ((OrbitMacMediaPreviewItem) -> Void)?

    private var activePlayer: AVPlayer?
    private var currentItem: OrbitMacMediaPreviewItem?
    private var previewState = OrbitMacMediaPreviewControllerState()
    private let keyEventMonitor = OrbitEventMonitorHolder()

    init(
        preferences: OrbitMacWindowPreferences,
        onSaveItem: @escaping (OrbitMacMediaPreviewItem, URL) -> Void,
        onCiteTimestamp: ((String, Double) -> Void)? = nil,
        onCitePdfPage: ((String, Int) -> Void)? = nil,
        onOpenInSidePanel: ((OrbitMacMediaPreviewItem) -> Void)? = nil
    ) {
        self.preferences = preferences
        self.onSaveItem = onSaveItem
        self.onCiteTimestamp = onCiteTimestamp
        self.onCitePdfPage = onCitePdfPage
        self.onOpenInSidePanel = onOpenInSidePanel

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = OrbitL10n.tr("Media Preview")
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 540, height: 440)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        keyEventMonitor.invalidate()
    }

    func present(items: [OrbitMacMediaPreviewItem], initialIndex: Int = 0) {
        guard !items.isEmpty else { return }
        let clamped = min(max(0, initialIndex), items.count - 1)
        let primary = items[clamped]
        let combined = OrbitMacMediaPreviewItem(
            id: primary.id,
            sourcePathOrUrl: primary.sourcePathOrUrl,
            resolvedURL: primary.resolvedURL,
            displayTitle: primary.displayTitle,
            modality: primary.modality,
            mimeType: primary.mimeType,
            hostId: primary.hostId,
            cwd: primary.cwd,
            previewURL: primary.previewURL,
            inMemoryImageData: primary.inMemoryImageData,
            galleryItems: items,
            initialIndex: clamped
        )
        present(item: combined)
    }

    func present(item: OrbitMacMediaPreviewItem) {
        teardownActiveMedia()
        keyEventMonitor.invalidate()

        let gallery = item.effectiveGalleryItems
        let initialIdx = item.clampedInitialIndex
        let active = gallery[initialIdx]

        previewState = OrbitMacMediaPreviewControllerState()
        previewState.gallery = gallery
        previewState.currentIndex = initialIdx
        currentItem = active
        window?.title = active.displayTitle

        let player: AVPlayer?
        if active.modality == .video || active.modality == .audio {
            let avPlayer = AVPlayer(url: active.resolvedURL)
            activePlayer = avPlayer
            player = avPlayer
        } else {
            player = nil
        }

        let rootView = OrbitMacMediaPreviewSheetView(
            state: previewState,
            initialPlayer: player,
            preferences: preferences,
            onActiveItemChanged: { [weak self] nextItem in
                guard let self else { return }
                self.currentItem = nextItem
                self.window?.title = nextItem.displayTitle
            },
            onPlayerReplaced: { [weak self] nextPlayer in
                self?.activePlayer = nextPlayer
            },
            onCiteTimestamp: { [weak self] path, seconds in
                guard let self else { return }
                if let custom = self.onCiteTimestamp {
                    custom(path, seconds)
                } else if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                    store.citeMediaTimestampInComposer(path: path, timestampSeconds: seconds)
                }
            },
            onCitePdfPage: { [weak self] path, pageNumber in
                guard let self else { return }
                if let custom = self.onCitePdfPage {
                    custom(path, pageNumber)
                } else if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                    store.citePdfPageInComposer(path: path, pageNumber: pageNumber)
                }
            },
            onOpenInSidePanel: { [weak self] targetItem in
                guard let self else { return }
                if let custom = self.onOpenInSidePanel {
                    custom(targetItem)
                } else if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                    let path = targetItem.sourcePathOrUrl
                    let title = targetItem.displayTitle.isEmpty ? OrbitPathLogic.basename(path) : targetItem.displayTitle
                    store.openInspectorTab(
                        .fileViewer,
                        title: title,
                        targetId: path,
                        explicitHostId: targetItem.hostId,
                        explicitCwd: targetItem.cwd
                    )
                }
            },
            onSaveAs: { [weak self] in self?.promptSaveAs() },
            onOpenExternal: { [weak self] in
                guard let target = self?.currentItem else { return }
                OrbitMacMediaURLHelper.openItemExternally(target)
            },
            onClose: { [weak self] in self?.close() }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = []
        window?.contentViewController = hostingController
        installKeyMonitor()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        player?.play()
    }

    func windowWillClose(_ notification: Notification) {
        keyEventMonitor.invalidate()
        teardownActiveMedia()
        currentItem = nil
        // Release NSHostingController & decoded NSImage/PDFDocument RAM immediately on close.
        window?.contentViewController = nil
    }

    private func teardownActiveMedia() {
        activePlayer?.pause()
        activePlayer?.replaceCurrentItem(with: nil)
        activePlayer = nil
    }

    private func installKeyMonitor() {
        keyEventMonitor.installLocal(matching: .keyDown) { [weak self] event in
            guard let self,
                  let win = self.window,
                  win.isKeyWindow,
                  (event.window == nil || event.window === win) else {
                return event
            }
            return OrbitMacMediaPreviewKeyRouter.handleKeyDown(
                event,
                state: self.previewState,
                activeItem: self.currentItem,
                window: win,
                onClose: { [weak self] in self?.close() }
            )
        }
    }

    private func promptSaveAs() {
        guard let item = currentItem, let hostWindow = window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.displayTitle
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        panel.beginSheetModal(for: hostWindow) { [weak self] response in
            guard response == .OK, let destURL = panel.url else { return }
            Task { @MainActor [weak self] in
                if let inMemory = item.inMemoryImageData {
                    do {
                        try await Task.detached(priority: .userInitiated) {
                            try inMemory.write(to: destURL, options: .atomic)
                        }.value
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.showToast(
                            OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", destURL.lastPathComponent),
                            style: .success
                        )
                    } catch {
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.showToast(
                            error.localizedDescription,
                            style: .error
                        )
                    }
                } else {
                    self?.onSaveItem(item, destURL)
                }
            }
        }
    }
}

// MARK: - Native In-Window Lightbox Controller (Zero Separate NSWindow — Apple Photos / Linear Craft)

@MainActor
@Observable
final class OrbitMacInWindowMediaLightboxController {
    private(set) var isPresented: Bool = false
    private(set) var presentationNonce: UInt64 = 0
    let previewState = OrbitMacMediaPreviewControllerState()

    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored var onDismissed: (() -> Void)?
    @ObservationIgnored private let onSaveItem: (OrbitMacMediaPreviewItem, URL) -> Void
    @ObservationIgnored private var activePlayer: AVPlayer?
    @ObservationIgnored private var currentItem: OrbitMacMediaPreviewItem?
    @ObservationIgnored private let keyEventMonitor = OrbitEventMonitorHolder()

    init(
        hostWindow: NSWindow? = nil,
        onSaveItem: @escaping (OrbitMacMediaPreviewItem, URL) -> Void
    ) {
        self.hostWindow = hostWindow
        self.onSaveItem = onSaveItem
    }

    deinit {
        keyEventMonitor.invalidate()
    }

    var currentInitialPlayer: AVPlayer? { activePlayer }

    func present(item: OrbitMacMediaPreviewItem) {
        teardownActiveMedia()
        keyEventMonitor.invalidate()

        let gallery = item.effectiveGalleryItems
        let initialIdx = item.clampedInitialIndex
        let active = gallery[initialIdx]

        previewState.gallery = gallery
        previewState.currentIndex = initialIdx
        currentItem = active

        if active.modality == .video || active.modality == .audio {
            let avPlayer = AVPlayer(url: active.resolvedURL)
            activePlayer = avPlayer
            avPlayer.play()
        } else {
            activePlayer = nil
        }

        presentationNonce &+= 1
        isPresented = true
        installKeyMonitor()
    }

    func dismiss() {
        guard isPresented else { return }
        keyEventMonitor.invalidate()
        teardownActiveMedia()
        isPresented = false
        currentItem = nil
        previewState.gallery = []
        previewState.currentIndex = 0
        onDismissed?()
    }

    func handleActiveItemChanged(_ nextItem: OrbitMacMediaPreviewItem) {
        currentItem = nextItem
    }

    func handlePlayerReplaced(_ nextPlayer: AVPlayer?) {
        activePlayer = nextPlayer
    }

    func promptSaveAs() {
        guard let item = currentItem else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.displayTitle
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let destURL = panel.url else { return }
            Task { @MainActor [weak self] in
                if let inMemory = item.inMemoryImageData {
                    do {
                        try await Task.detached(priority: .userInitiated) {
                            try inMemory.write(to: destURL, options: .atomic)
                        }.value
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.showToast(
                            OrbitL10n.fmtKey("media.savedTo", defaultValue: "Saved %@", destURL.lastPathComponent),
                            style: .success
                        )
                    } catch {
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.showToast(
                            error.localizedDescription,
                            style: .error
                        )
                    }
                } else {
                    self?.onSaveItem(item, destURL)
                }
            }
        }
        if let targetWindow = hostWindow ?? NSApp.keyWindow {
            panel.beginSheetModal(for: targetWindow, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    func openCurrentExternally() {
        guard let target = currentItem else { return }
        OrbitMacMediaURLHelper.openItemExternally(target)
    }

    private func teardownActiveMedia() {
        activePlayer?.pause()
        activePlayer?.replaceCurrentItem(with: nil)
        activePlayer = nil
    }

    private func installKeyMonitor() {
        keyEventMonitor.installLocal(matching: .keyDown) { [weak self] event in
            guard let self, self.isPresented else { return event }
            guard let targetWindow = self.hostWindow ?? event.window ?? NSApp.keyWindow else {
                return event
            }
            if let hostWindow = self.hostWindow {
                guard hostWindow.isKeyWindow else { return event }
                if let eventWindow = event.window, eventWindow !== hostWindow {
                    return event
                }
            }
            return OrbitMacMediaPreviewKeyRouter.handleKeyDown(
                event,
                state: self.previewState,
                activeItem: self.currentItem,
                window: targetWindow,
                onClose: { [weak self] in self?.dismiss() }
            )
        }
    }
}

struct OrbitMacInWindowMediaLightboxOverlayView: View {
    @Bindable var controller: OrbitMacInWindowMediaLightboxController
    @Bindable var preferences: OrbitMacWindowPreferences

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        ZStack {
            if controller.isPresented {
                OrbitMacMediaPreviewSheetView(
                    state: controller.previewState,
                    initialPlayer: controller.currentInitialPlayer,
                    preferences: preferences,
                    presentationStyle: .inWindowLightbox,
                    onActiveItemChanged: { controller.handleActiveItemChanged($0) },
                    onPlayerReplaced: { controller.handlePlayerReplaced($0) },
                    onCiteTimestamp: { path, seconds in
                        if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                            store.citeMediaTimestampInComposer(path: path, timestampSeconds: seconds)
                        }
                    },
                    onCitePdfPage: { path, pageNumber in
                        if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                            store.citePdfPageInComposer(path: path, pageNumber: pageNumber)
                        }
                    },
                    onOpenInSidePanel: { targetItem in
                        if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                            let path = targetItem.sourcePathOrUrl
                            let title = targetItem.displayTitle.isEmpty ? OrbitPathLogic.basename(path) : targetItem.displayTitle
                            store.openInspectorTab(
                                .fileViewer,
                                title: title,
                                targetId: path,
                                explicitHostId: targetItem.hostId,
                                explicitCwd: targetItem.cwd
                            )
                        }
                        controller.dismiss()
                    },
                    onSaveAs: { controller.promptSaveAs() },
                    onOpenExternal: { controller.openCurrentExternally() },
                    onClose: { controller.dismiss() }
                )
                .id(controller.presentationNonce)
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1.0 : 0.97)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(OrbitMotion.resolve(OrbitMotion.overlay, reduceMotion: reduceMotion), value: controller.isPresented)
        .environment(\.orbitPalette, palette)
    }
}
