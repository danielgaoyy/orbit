import AppKit
import AVFoundation
import Foundation
import SwiftUI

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
    nonisolated(unsafe) private var keyEventMonitor: Any?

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
        if let monitor = keyEventMonitor {
            let box = OrbitMediaSendableTransferBox(value: monitor)
            if Thread.isMainThread {
                NSEvent.removeMonitor(box.value)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(box.value)
                }
            }
        }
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
        removeKeyMonitor()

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
                    store.openInspectorTab(.fileViewer, title: title, targetId: path)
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
        removeKeyMonitor()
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
        removeKeyMonitor()
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let win = self.window, win.isKeyWindow else { return event }
            let mods = event.modifierFlags.intersection([.command, .control, .option])

            if mods == [.command], let chars = event.charactersIgnoringModifiers?.lowercased() {
                switch chars {
                case "c" where self.currentItem?.modality == .image:
                    self.previewState.send(.copyImage)
                    return nil
                case "s":
                    self.previewState.send(.saveAs)
                    return nil
                case "+", "=":
                    if self.currentItem?.modality == .image {
                        self.previewState.send(.zoomIn)
                        return nil
                    }
                    return event
                case "-", "_":
                    if self.currentItem?.modality == .image {
                        self.previewState.send(.zoomOut)
                        return nil
                    }
                    return event
                case "0" where self.currentItem?.modality == .image:
                    self.previewState.send(.resetZoom)
                    return nil
                default:
                    return event
                }
            }

            guard mods.isEmpty else { return event }

            switch event.keyCode {
            case 123: // Left arrow
                if self.previewState.gallery.count > 1 {
                    self.previewState.send(.previousItem)
                    return nil
                }
            case 124: // Right arrow
                if self.previewState.gallery.count > 1 {
                    self.previewState.send(.nextItem)
                    return nil
                }
            case 49: // Space
                if let modality = self.currentItem?.modality, modality == .video || modality == .audio {
                    self.previewState.send(.togglePlayPause)
                    return nil
                }
            case 53: // Escape
                self.close()
                return nil
            default:
                break
            }

            if self.currentItem?.modality == .image, let chars = event.charactersIgnoringModifiers {
                switch chars {
                case "+", "=":
                    self.previewState.send(.zoomIn)
                    return nil
                case "-", "_":
                    self.previewState.send(.zoomOut)
                    return nil
                case "0":
                    self.previewState.send(.resetZoom)
                    return nil
                default:
                    break
                }
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
            self.keyEventMonitor = nil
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
                        try inMemory.write(to: destURL, options: .atomic)
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.showToast(
                            OrbitL10n.fmt("Saved %@", destURL.lastPathComponent),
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
    @ObservationIgnored nonisolated(unsafe) private var keyEventMonitor: Any?

    init(
        hostWindow: NSWindow? = nil,
        onSaveItem: @escaping (OrbitMacMediaPreviewItem, URL) -> Void
    ) {
        self.hostWindow = hostWindow
        self.onSaveItem = onSaveItem
    }

    deinit {
        if let monitor = keyEventMonitor {
            let box = OrbitMediaSendableTransferBox(value: monitor)
            if Thread.isMainThread {
                NSEvent.removeMonitor(box.value)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(box.value)
                }
            }
        }
    }

    var currentInitialPlayer: AVPlayer? { activePlayer }

    func present(item: OrbitMacMediaPreviewItem) {
        teardownActiveMedia()
        removeKeyMonitor()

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
        removeKeyMonitor()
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
                        try inMemory.write(to: destURL, options: .atomic)
                        (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore.showToast(
                            OrbitL10n.fmt("Saved %@", destURL.lastPathComponent),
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
        removeKeyMonitor()
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isPresented else { return event }
            if let hostWindow = self.hostWindow, event.window != nil, event.window !== hostWindow {
                return event
            }
            let mods = event.modifierFlags.intersection([.command, .control, .option])

            // Command-modified shortcuts (`⌘C` Copy Image, `⌘S` Save, `⌘+`/`⌘-`/`⌘0` Zoom)
            if mods == [.command], let chars = event.charactersIgnoringModifiers?.lowercased() {
                switch chars {
                case "c" where self.currentItem?.modality == .image:
                    self.previewState.send(.copyImage)
                    return nil
                case "s":
                    self.previewState.send(.saveAs)
                    return nil
                case "+", "=":
                    if self.currentItem?.modality == .image {
                        self.previewState.send(.zoomIn)
                        return nil
                    }
                    return event
                case "-", "_":
                    if self.currentItem?.modality == .image {
                        self.previewState.send(.zoomOut)
                        return nil
                    }
                    return event
                case "0" where self.currentItem?.modality == .image:
                    self.previewState.send(.resetZoom)
                    return nil
                default:
                    return event
                }
            }

            guard mods.isEmpty else { return event }
            switch event.keyCode {
            case 53: // Escape
                self.dismiss()
                return nil
            case 49: // Space: let PDFView scroll; toggle video/audio play/pause; dismiss image Quick Look
                if let modality = self.currentItem?.modality {
                    if modality == .pdf {
                        return event
                    }
                    if modality == .video || modality == .audio {
                        self.previewState.send(.togglePlayPause)
                        return nil
                    }
                }
                self.dismiss()
                return nil
            case 123: // Left arrow
                if self.previewState.gallery.count > 1 {
                    self.previewState.send(.previousItem)
                    return nil
                }
            case 124: // Right arrow
                if self.previewState.gallery.count > 1 {
                    self.previewState.send(.nextItem)
                    return nil
                }
            default:
                break
            }

            if self.currentItem?.modality == .image, let chars = event.charactersIgnoringModifiers {
                switch chars {
                case "+", "=":
                    self.previewState.send(.zoomIn)
                    return nil
                case "-", "_":
                    self.previewState.send(.zoomOut)
                    return nil
                case "0":
                    self.previewState.send(.resetZoom)
                    return nil
                default:
                    break
                }
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
            self.keyEventMonitor = nil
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
                            store.openInspectorTab(.fileViewer, title: title, targetId: path)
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
