import AppKit
import AVFoundation
import AVKit
import Foundation
import ImageIO
import os
import PDFKit
import SwiftUI

// MARK: - Native Media Classification & URL Variant Helpers (`AVKit` / `PDFKit` / Image)

public enum OrbitMacMediaModality: String, Equatable, Sendable {
    case image
    case pdf
    case video
    case audio
    case unknown

    public static func classify(mediaKind: String, mimeType: String, pathOrUrl: String) -> OrbitMacMediaModality {
        let kind = mediaKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedPath: String = {
            let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
            if let qIdx = trimmed.firstIndex(of: "?") {
                return String(trimmed[..<qIdx])
            }
            if let hIdx = trimmed.firstIndex(of: "#") {
                return String(trimmed[..<hIdx])
            }
            return trimmed
        }()
        let ext = URL(string: cleanedPath)?.pathExtension.lowercased()
            ?? URL(fileURLWithPath: cleanedPath).pathExtension.lowercased()

        if kind == "pdf" || mime == "application/pdf" || ext == "pdf" {
            return .pdf
        }
        if kind == "image" || mime.hasPrefix("image/")
            || ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "tif", "bmp", "svg", "avif"].contains(ext) {
            return .image
        }
        if kind == "video" || mime.hasPrefix("video/")
            || ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext) {
            return .video
        }
        if kind == "audio" || mime.hasPrefix("audio/")
            || ["mp3", "wav", "m4a", "aac", "flac", "ogg", "opus"].contains(ext) {
            return .audio
        }
        return .unknown
    }

    public var badgeLabel: String {
        switch self {
        case .image: return "IMG"
        case .pdf: return "PDF"
        case .video: return "VIDEO"
        case .audio: return "AUDIO"
        case .unknown: return "MEDIA"
        }
    }

    public var symbolName: String {
        switch self {
        case .image: return "photo"
        case .pdf: return "doc.richtext"
        case .video: return "film"
        case .audio: return "waveform"
        case .unknown: return "paperclip"
        }
    }
}

/// Shared URL variant & formatting helpers for Orbit's zero-Base64 loopback `/m/` HTTP Range server.
public enum OrbitMacMediaURLHelper {
    public static func isLoopbackMediaURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http",
              let host = url.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost",
              url.port != nil else {
            return false
        }
        return url.path.hasPrefix("/m/")
    }

    /// Derives a fast server-side resized image preview URL (`?preview=1&w=...&q=...`) for Orbit loopback media.
    /// Returns `nil` for non-loopback URLs so external images aren't fetched twice.
    public static func imagePreviewURL(from url: URL, maxEdge: Int = 1280, quality: Int = 82) -> URL? {
        guard isLoopbackMediaURL(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let stripped = (comps.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return name != "preview" && name != "poster" && name != "stream"
                && name != "w" && name != "max_edge" && name != "q" && name != "quality" && name != "download"
        }
        comps.queryItems = stripped + [
            URLQueryItem(name: "preview", value: "1"),
            URLQueryItem(name: "w", value: String(max(128, min(2560, maxEdge)))),
            URLQueryItem(name: "q", value: String(max(50, min(92, quality)))),
        ]
        return comps.url
    }

    /// Derives a video poster frame URL (`?poster=1&w=...`) for Orbit loopback media.
    public static func videoPosterURL(from url: URL, maxEdge: Int = 960) -> URL? {
        guard isLoopbackMediaURL(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let stripped = (comps.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return name != "preview" && name != "poster" && name != "stream"
                && name != "w" && name != "max_edge" && name != "q" && name != "quality" && name != "download"
        }
        comps.queryItems = stripped + [
            URLQueryItem(name: "poster", value: "1"),
            URLQueryItem(name: "w", value: String(max(160, min(1600, maxEdge)))),
        ]
        return comps.url
    }

    /// Toggles Orbit loopback video stream quality (`Fast` -> `?stream=preview` vs `Original` -> raw stream).
    public static func videoStreamURL(from url: URL, fast: Bool) -> URL {
        guard isLoopbackMediaURL(url),
              var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        var items = (comps.queryItems ?? []).filter { item in
            let name = item.name.lowercased()
            return name != "stream" && name != "quality" && name != "preview"
                && name != "poster" && name != "download"
        }
        if fast {
            items.append(URLQueryItem(name: "stream", value: "preview"))
        }
        comps.queryItems = items.isEmpty ? nil : items
        return comps.url ?? url
    }

    public static func formatDuration(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let hrs = total / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    public static func formatTimestampCitation(path: String, seconds: Double) -> String {
        let base = OrbitPathLogic.basename(path)
        let name = base.isEmpty ? path : base
        return "\(name) @ \(formatDuration(seconds))"
    }
}

public struct OrbitMacMediaPreviewItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let sourcePathOrUrl: String
    public let resolvedURL: URL
    public let displayTitle: String
    public let modality: OrbitMacMediaModality
    public let mimeType: String
    public let hostId: String?
    public let cwd: String?
    public let previewURL: URL?
    public let inMemoryImageData: Data?
    public let galleryItems: [OrbitMacMediaPreviewItem]
    public let initialIndex: Int

    public init(
        id: String = UUID().uuidString,
        sourcePathOrUrl: String,
        resolvedURL: URL,
        displayTitle: String,
        modality: OrbitMacMediaModality,
        mimeType: String,
        hostId: String?,
        cwd: String?,
        previewURL: URL? = nil,
        inMemoryImageData: Data? = nil,
        galleryItems: [OrbitMacMediaPreviewItem] = [],
        initialIndex: Int = 0
    ) {
        self.id = id
        self.sourcePathOrUrl = sourcePathOrUrl
        self.resolvedURL = resolvedURL
        self.displayTitle = displayTitle
        self.modality = modality
        self.mimeType = mimeType
        self.hostId = hostId
        self.cwd = cwd
        self.previewURL = previewURL
        self.inMemoryImageData = inMemoryImageData
        self.galleryItems = galleryItems
        self.initialIndex = initialIndex
    }

    public var effectiveGalleryItems: [OrbitMacMediaPreviewItem] {
        galleryItems.isEmpty ? [self] : galleryItems
    }

    public var clampedInitialIndex: Int {
        let items = effectiveGalleryItems
        guard !items.isEmpty else { return 0 }
        return min(max(0, initialIndex), items.count - 1)
    }
}

// MARK: - Preview Key Command Bus & Shared Controller State

@MainActor
@Observable
final class OrbitMacMediaPreviewControllerState {
    var gallery: [OrbitMacMediaPreviewItem] = []
    var currentIndex: Int = 0
    var keyCommandNonce: UInt64 = 0
    var lastKeyCommand: KeyCommand? = nil

    enum KeyCommand: Equatable {
        case previousItem
        case nextItem
        case zoomIn
        case zoomOut
        case resetZoom
        case togglePlayPause
        case copyImage
        case saveAs
    }

    var activeItem: OrbitMacMediaPreviewItem? {
        guard !gallery.isEmpty else { return nil }
        let idx = min(max(0, currentIndex), gallery.count - 1)
        return gallery[idx]
    }

    func send(_ command: KeyCommand) {
        lastKeyCommand = command
        keyCommandNonce &+= 1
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
                let scheme = target.resolvedURL.scheme?.lowercased()
                if scheme == "http" || scheme == "https" {
                    NSWorkspace.shared.open(target.resolvedURL)
                } else if target.resolvedURL.isFileURL {
                    // Never execute local `.app`/`.command`/`.sh` files directly — reveal in Finder safely.
                    NSWorkspace.shared.activateFileViewerSelecting([target.resolvedURL])
                }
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
                self?.onSaveItem(item, destURL)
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
        let scheme = target.resolvedURL.scheme?.lowercased()
        if scheme == "http" || scheme == "https" {
            NSWorkspace.shared.open(target.resolvedURL)
        } else if target.resolvedURL.isFileURL {
            NSWorkspace.shared.activateFileViewerSelecting([target.resolvedURL])
        }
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
            case 49: // Space: Quick Look convention — dismisses image lightbox or toggles video/audio play/pause
                if let modality = self.currentItem?.modality, modality == .video || modality == .audio {
                    self.previewState.send(.togglePlayPause)
                } else {
                    self.dismiss()
                }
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

// MARK: - Bounded Filmstrip Thumbnail Cache

@MainActor
private final class OrbitMediaThumbnailCache {
    static let shared = OrbitMediaThumbnailCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()

    func image(for key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, for key: String) {
        cache.setObject(image, forKey: key as NSString)
    }
}

// MARK: - Native Image / PDFKit / AVKit Content Views

private enum OrbitMacMediaPresentationStyle {
    case window
    case inWindowLightbox
}

private struct OrbitMacMediaPreviewSheetView: View {
    @Bindable var state: OrbitMacMediaPreviewControllerState
    let initialPlayer: AVPlayer?
    @Bindable var preferences: OrbitMacWindowPreferences
    var presentationStyle: OrbitMacMediaPresentationStyle = .window
    let onActiveItemChanged: (OrbitMacMediaPreviewItem) -> Void
    let onPlayerReplaced: (AVPlayer?) -> Void
    let onCiteTimestamp: (String, Double) -> Void
    let onCitePdfPage: (String, Int) -> Void
    let onOpenInSidePanel: (OrbitMacMediaPreviewItem) -> Void
    let onSaveAs: () -> Void
    let onOpenExternal: () -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Image state (progressive preview -> full resolution + interactive pinch/pan zoom)
    @State private var progressivePreviewImage: NSImage?
    @State private var loadedImage: NSImage?
    @State private var isUpgradingFullRes: Bool = false
    @State private var imageZoom: CGFloat = 1.0
    @State private var gestureMagnification: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragDelta: CGSize = .zero
    @State private var copiedImage: Bool = false

    // PDF state
    @State private var loadedPDF: PDFDocument?
    @State private var currentPdfPage: Int = 1
    @State private var pdfPageCount: Int = 0
    @State private var pdfNavCommand: OrbitPDFPageNavCommand?

    // Audio / Video state
    @State private var activePlayer: AVPlayer?
    @State private var currentPlaybackSeconds: Double = 0
    @State private var useFastStream: Bool = false
    @State private var timeObserverToken: Any?
    @State private var observedPlayer: AVPlayer?
    @State private var statusObservation: NSKeyValueObservation?

    // Shared load / feedback state
    @State private var loadError: String?
    @State private var isLoading: Bool = true
    @State private var reloadNonce: UInt64 = 0
    @State private var justCited: Bool = false
    @State private var feedbackResetTask: Task<Void, Never>?

    private static let minZoom: CGFloat = 0.25
    private static let maxZoom: CGFloat = 4.0

    private var activeItem: OrbitMacMediaPreviewItem {
        state.activeItem ?? OrbitMacMediaPreviewItem(
            sourcePathOrUrl: "",
            resolvedURL: URL(fileURLWithPath: "/"),
            displayTitle: OrbitL10n.tr("Media Preview"),
            modality: .unknown,
            mimeType: "",
            hostId: nil,
            cwd: nil
        )
    }

    private var effectiveZoom: CGFloat {
        min(Self.maxZoom, max(Self.minZoom, imageZoom * gestureMagnification))
    }

    private var effectivePan: CGSize {
        CGSize(
            width: panOffset.width + dragDelta.width,
            height: panOffset.height + dragDelta.height
        )
    }

    private var canOpenInSidePanel: Bool {
        let raw = activeItem.sourcePathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        return !lower.hasPrefix("http://") && !lower.hasPrefix("https://")
    }

    private var supportsStreamQualityToggle: Bool {
        (activeItem.modality == .video || activeItem.modality == .audio)
            && OrbitMacMediaURLHelper.isLoopbackMediaURL(activeItem.resolvedURL)
    }

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let item = activeItem

        Group {
            if presentationStyle == .inWindowLightbox {
                inWindowLightboxBody(item: item, palette: palette)
            } else {
                VStack(spacing: 0) {
                    toolbarHeader(item: item, palette: palette)

                    Rectangle()
                        .fill(palette.hairline)
                        .frame(height: 0.5)

                    ZStack {
                        palette.canvas.ignoresSafeArea()
                        mediaBody(item: item, palette: palette)

                        if state.gallery.count > 1 && item.modality == .image {
                            galleryEdgeArrows(palette: palette)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if state.gallery.count > 1 {
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(height: 0.5)
                        galleryFilmstrip(palette: palette)
                    }
                }
            }
        }
        .environment(\.orbitPalette, palette)
        .onExitCommand { onClose() }
        .onAppear {
            if activePlayer == nil, let initialPlayer {
                activePlayer = initialPlayer
                attachPlayerObservers(to: initialPlayer)
            }
        }
        .onDisappear {
            detachPlayerObservers()
            feedbackResetTask?.cancel()
            feedbackResetTask = nil
        }
        .onChange(of: state.currentIndex) { _, _ in
            resetImageTransform(animated: false)
            useFastStream = false
            onActiveItemChanged(activeItem)
            reconfigureMediaPlayerIfNeeded(for: activeItem)
        }
        .onChange(of: state.keyCommandNonce) { _, _ in
            guard let command = state.lastKeyCommand else { return }
            handleKeyCommand(command)
        }
        .task(id: "\(activeItem.id)::\(state.currentIndex)::\(reloadNonce)") {
            await loadMediaAsset(for: activeItem)
        }
    }

    // MARK: - In-Window Full-Stage Native Lightbox Layout (Linear / Apple Photos Craft)

    @ViewBuilder
    private func inWindowLightboxBody(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        ZStack {
            // Frosted dimmed backdrop — single click anywhere outside image / card dismisses smoothly.
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(palette.isDark ? 0.68 : 0.56))
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    onClose()
                }

            if item.modality == .image {
                inWindowImageLightboxStage(item: item, palette: palette)
            } else {
                // Non-image media (PDF, Video, Audio): crisp framed in-window card over dimmed backdrop.
                VStack(spacing: 0) {
                    toolbarHeader(item: item, palette: palette, showCloseButton: true)

                    Rectangle()
                        .fill(palette.hairline)
                        .frame(height: 0.5)

                    ZStack {
                        palette.canvas
                        mediaBody(item: item, palette: palette)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if state.gallery.count > 1 {
                        Rectangle()
                            .fill(palette.hairline)
                            .frame(height: 0.5)
                        galleryFilmstrip(palette: palette)
                    }
                }
                .frame(maxWidth: 1080, maxHeight: 820)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(palette.borderDefault, lineWidth: 0.5)
                )
                .shadow(color: Color.black.opacity(0.45), radius: 32, y: 12)
                .padding(36)
            }
        }
    }

    @ViewBuilder
    private func inWindowImageLightboxStage(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        let displayImage = loadedImage ?? progressivePreviewImage
        let topClearance: CGFloat = 56
        let bottomClearance: CGFloat = state.gallery.count > 1 ? 148 : 84

        ZStack {
            // Centered interactive image canvas; backdrop taps around image dismiss cleanly.
            if let displayImage {
                GeometryReader { proxy in
                    let avail = CGSize(
                        width: max(160, proxy.size.width - 72),
                        height: max(140, proxy.size.height - topClearance - bottomClearance)
                    )
                    let fitSize = Self.fittedSize(imageSize: displayImage.size, in: avail, padding: 0)

                    ZStack {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onClose()
                            }

                        Image(nsImage: displayImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: fitSize.width, height: fitSize.height)
                            .clipShape(RoundedRectangle(cornerRadius: effectiveZoom > 1.02 ? 2 : 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: effectiveZoom > 1.02 ? 2 : 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                            )
                            .shadow(color: Color.black.opacity(0.55), radius: 28, y: 12)
                            .scaleEffect(effectiveZoom)
                            .offset(effectivePan)
                            .offset(y: (topClearance - bottomClearance) * 0.35)
                            .contentShape(Rectangle())
                            .gesture(imageMagnificationGesture)
                            .simultaneousGesture(imagePanGesture(viewportSize: proxy.size, fitSize: fitSize))
                            .onTapGesture(count: 2) {
                                toggleDoubleClickZoom()
                            }
                            .onTapGesture {
                                // Swallow single tap directly on image so only backdrop taps dismiss.
                            }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                }
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(OrbitL10n.tr("Loading image…"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
            } else {
                errorPlaceholder(palette: palette)
                    .padding(20)
                    .orbitLiquidGlassSurface(cornerRadius: 16)
            }

            // Multi-image left/right floating Liquid Glass arrows
            if state.gallery.count > 1 {
                galleryEdgeArrows(palette: palette)
            }

            // Top floating HUD: Centered filename pill (clears macOS traffic lights) + Close circle (top-right)
            VStack(spacing: 0) {
                ZStack {
                    HStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.fgMuted)

                        Text(item.displayTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if state.gallery.count > 1 {
                            Text("\(state.currentIndex + 1) / \(state.gallery.count)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                                .foregroundStyle(palette.fgMuted)
                        }

                        if isUpgradingFullRes {
                            HStack(spacing: 4) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(OrbitL10n.tr("HD…"))
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.fgMuted)
                            }
                        }
                    }
                    .padding(.horizontal, 13)
                    .frame(height: 32)
                    .frame(maxWidth: 440)
                    .orbitLiquidGlassCapsule(interactive: false)

                    HStack {
                        Spacer(minLength: 0)
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: 32, height: 32)
                                .orbitLiquidGlassCapsule(interactive: true)
                        }
                        .buttonStyle(OrbitMacTactilePlainButtonStyle())
                        .orbitPointingHandCursor()
                        .orbitKbdTooltip(OrbitL10n.tr("Close"), shortcut: "Esc")
                        .accessibilityLabel(OrbitL10n.tr("Close preview"))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer(minLength: 0)

                // Bottom floating Liquid Glass Action Dock + Optional Filmstrip
                VStack(spacing: 10) {
                    inWindowImageActionDock(item: item, palette: palette)

                    if state.gallery.count > 1 {
                        galleryFilmstrip(palette: palette, isFloatingLightbox: true)
                    }
                }
                .padding(.bottom, 18)
            }
        }
    }

    @ViewBuilder
    private func inWindowImageActionDock(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        let canCopy = (loadedImage ?? progressivePreviewImage) != nil
        let canOpenExt = item.inMemoryImageData == nil

        OrbitLiquidGlassGroup(spacing: 8) {
            HStack(spacing: 4) {
                OrbitMacGhostActionButton(horizontalPadding: 5, minSize: CGSize(width: 26, height: 26)) {
                    adjustZoom(by: -0.25)
                } label: { isHovered in
                    Image(systemName: "minus.magnifyingglass")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Zoom Out"), shortcut: "-")

                OrbitMacGhostActionButton(horizontalPadding: 6, minSize: CGSize(width: 44, height: 26)) {
                    resetImageTransform(animated: true)
                } label: { isHovered in
                    Text("\(Int((effectiveZoom * 100).rounded()))%")
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Fit to Window"), shortcut: "0")

                OrbitMacGhostActionButton(horizontalPadding: 5, minSize: CGSize(width: 26, height: 26)) {
                    adjustZoom(by: 0.25)
                } label: { isHovered in
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Zoom In"), shortcut: "+")

                OrbitMacHairline(axis: .vertical)
                    .frame(height: 14)
                    .padding(.horizontal, 4)

                if canCopy {
                    OrbitMacGhostActionButton(horizontalPadding: 8, minSize: CGSize(width: 26, height: 26)) {
                        copyActiveImageToPasteboard()
                    } label: { isHovered in
                        HStack(spacing: 5) {
                            OrbitLucideIcon(copiedImage ? .check : .copy, size: 12.5)
                            Text(copiedImage ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(copiedImage ? palette.added : (isHovered ? palette.fgPrimary : palette.fgSecondary))
                    }
                    .orbitKbdTooltip(OrbitL10n.tr("Copy Image"), shortcut: "⌘C")
                }

                OrbitMacGhostActionButton(horizontalPadding: 8, minSize: CGSize(width: 26, height: 26)) {
                    onSaveAs()
                } label: { isHovered in
                    HStack(spacing: 5) {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 11.5, weight: .medium))
                        Text(OrbitL10n.tr("Save…"))
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Save Image…"), shortcut: "⌘S")

                if canOpenInSidePanel {
                    OrbitMacGhostActionButton(horizontalPadding: 6, minSize: CGSize(width: 26, height: 26)) {
                        onOpenInSidePanel(item)
                    } label: { isHovered in
                        Image(systemName: "sidebar.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                    }
                    .help(OrbitL10n.tr("Open in Side Panel"))
                }

                if canOpenExt {
                    OrbitMacGhostActionButton(horizontalPadding: 6, minSize: CGSize(width: 26, height: 26)) {
                        onOpenExternal()
                    } label: { isHovered in
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                    }
                    .help(OrbitL10n.tr("Open Externally"))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .orbitLiquidGlassCapsule(interactive: true)
        }
    }

    private func copyActiveImageToPasteboard() {
        guard let copySource = loadedImage ?? progressivePreviewImage else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([copySource])
        copiedImage = true
        scheduleFeedbackReset { copiedImage = false }
    }

    // MARK: - Header Toolbar

    @ViewBuilder
    private func toolbarHeader(
        item: OrbitMacMediaPreviewItem,
        palette: OrbitPalette,
        showCloseButton: Bool = false
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: item.modality.symbolName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.accentSky)

            Text(item.displayTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text(item.modality.badgeLabel)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgMuted)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.subtleFill, in: Capsule())

            if state.gallery.count > 1 {
                HStack(spacing: 3) {
                    Button { stepGallery(by: -1) } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .disabled(state.currentIndex <= 0)
                    .help(OrbitL10n.tr("Previous (←)"))

                    Text("\(state.currentIndex + 1) / \(state.gallery.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(palette.fgSecondary)
                        .padding(.horizontal, 5)

                    Button { stepGallery(by: 1) } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .disabled(state.currentIndex >= state.gallery.count - 1)
                    .help(OrbitL10n.tr("Next (→)"))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(palette.subtleFill, in: Capsule())
            }

            Spacer(minLength: 8)

            // Modality-specific controls
            if item.modality == .image {
                imageToolbarControls(palette: palette)
            } else if item.modality == .pdf, loadedPDF != nil {
                pdfToolbarControls(item: item, palette: palette)
            } else if item.modality == .video || item.modality == .audio {
                avToolbarControls(item: item, palette: palette)
            }

            if canOpenInSidePanel {
                Button {
                    onOpenInSidePanel(item)
                } label: {
                    Label(OrbitL10n.tr("Open in Side Panel"), systemImage: "sidebar.right")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.borderless)
                .help(OrbitL10n.tr("Open in Side Panel"))
            }

            Button(action: onSaveAs) {
                Label(OrbitL10n.tr("Save…"), systemImage: "square.and.arrow.down")
                    .font(.system(size: 11.5))
            }
            .buttonStyle(.borderless)

            Button(action: onOpenExternal) {
                Image(systemName: "arrow.up.right.square")
            }
            .buttonStyle(.borderless)
            .help(OrbitL10n.tr("Open Externally"))

            if showCloseButton {
                OrbitMacGhostActionButton(horizontalPadding: 4, minSize: CGSize(width: 24, height: 24)) {
                    onClose()
                } label: { isHovered in
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgMuted)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Close"), shortcut: "Esc")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.drawer)
    }

    @ViewBuilder
    private func imageToolbarControls(palette: OrbitPalette) -> some View {
        HStack(spacing: 4) {
            Button {
                adjustZoom(by: -0.25)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help(OrbitL10n.tr("Zoom Out (-)"))

            Button {
                setZoom(1.0)
            } label: {
                Text("\(Int((effectiveZoom * 100).rounded()))%")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)
                    .frame(minWidth: 42)
            }
            .buttonStyle(.borderless)
            .help(OrbitL10n.tr("Reset to 100% (0)"))

            Button {
                adjustZoom(by: 0.25)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help(OrbitL10n.tr("Zoom In (+)"))

            Button(OrbitL10n.tr("Fit")) {
                resetImageTransform(animated: true)
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11, weight: .medium))
            .help(OrbitL10n.tr("Fit to Window (0)"))
        }

        if let copySource = loadedImage ?? progressivePreviewImage {
            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([copySource])
                copiedImage = true
                scheduleFeedbackReset { copiedImage = false }
            } label: {
                Label(
                    copiedImage ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"),
                    systemImage: copiedImage ? "checkmark" : "doc.on.doc"
                )
                .font(.system(size: 11.5))
                .foregroundStyle(copiedImage ? palette.added : palette.fgSecondary)
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func pdfToolbarControls(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        HStack(spacing: 4) {
            Button {
                pdfNavCommand = OrbitPDFPageNavCommand(direction: .previous)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(currentPdfPage <= 1)
            .help(OrbitL10n.tr("Previous Page"))

            Text(OrbitL10n.fmt("Page %d of %d", currentPdfPage, max(1, pdfPageCount)))
                .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                .foregroundStyle(palette.fgSecondary)
                .padding(.horizontal, 6)

            Button {
                pdfNavCommand = OrbitPDFPageNavCommand(direction: .next)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .disabled(currentPdfPage >= max(1, pdfPageCount))
            .help(OrbitL10n.tr("Next Page"))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(palette.subtleFill, in: Capsule())

        Button {
            onCitePdfPage(item.sourcePathOrUrl, currentPdfPage)
            justCited = true
            scheduleFeedbackReset { justCited = false }
        } label: {
            Label(
                justCited
                    ? OrbitL10n.tr("Cited")
                    : OrbitL10n.fmt("Cite page %d", currentPdfPage),
                systemImage: justCited ? "checkmark" : "quote.opening"
            )
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(justCited ? palette.added : palette.fgPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(palette.subtleFill, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.fmt("Cite page %d in Composer", currentPdfPage))
    }

    @ViewBuilder
    private func avToolbarControls(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        if supportsStreamQualityToggle {
            HStack(spacing: 2) {
                streamQualityPill(title: OrbitL10n.tr("Fast"), isSelected: useFastStream, palette: palette) {
                    toggleStreamQuality(fast: true, item: item)
                }
                streamQualityPill(title: OrbitL10n.tr("Original"), isSelected: !useFastStream, palette: palette) {
                    toggleStreamQuality(fast: false, item: item)
                }
            }
            .padding(2)
            .background(palette.subtleFill, in: Capsule())
        }

        Button {
            onCiteTimestamp(item.sourcePathOrUrl, currentPlaybackSeconds)
            justCited = true
            scheduleFeedbackReset { justCited = false }
        } label: {
            let stamp = OrbitMacMediaURLHelper.formatDuration(currentPlaybackSeconds)
            Label(
                justCited ? OrbitL10n.tr("Cited") : "Cite [\(stamp)]",
                systemImage: justCited ? "checkmark" : "quote.opening"
            )
            .font(.system(size: 11.5, weight: .medium, design: .monospaced).monospacedDigit())
            .foregroundStyle(justCited ? palette.added : palette.fgPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(palette.subtleFill, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(OrbitL10n.tr("Cite current timestamp in Composer"))
    }

    private func streamQualityPill(
        title: String,
        isSelected: Bool,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(isSelected ? palette.elevated : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Media Body

    @ViewBuilder
    private func mediaBody(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        switch item.modality {
        case .image:
            let displayImage = loadedImage ?? progressivePreviewImage
            if let displayImage {
                GeometryReader { proxy in
                    let fitSize = Self.fittedSize(imageSize: displayImage.size, in: proxy.size, padding: 28)
                    ZStack(alignment: .topTrailing) {
                        Image(nsImage: displayImage)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: fitSize.width, height: fitSize.height)
                            .scaleEffect(effectiveZoom)
                            .offset(effectivePan)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .contentShape(Rectangle())
                            .gesture(imageMagnificationGesture)
                            .simultaneousGesture(imagePanGesture(viewportSize: proxy.size, fitSize: fitSize))
                            .onTapGesture(count: 2) {
                                toggleDoubleClickZoom()
                            }

                        if isUpgradingFullRes {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(OrbitL10n.tr("HD…"))
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .orbitLiquidGlassSurface(cornerRadius: 10)
                            .padding(14)
                        }
                    }
                    .clipped()
                }
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(OrbitL10n.tr("Loading image…"))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
            } else {
                errorPlaceholder(palette: palette)
            }

        case .pdf:
            if isLoading {
                ProgressView()
                    .controlSize(.regular)
            } else if let loadedPDF {
                OrbitPDFKitView(
                    document: loadedPDF,
                    currentPage: $currentPdfPage,
                    pageCount: $pdfPageCount,
                    navCommand: $pdfNavCommand
                )
            } else {
                errorPlaceholder(palette: palette)
            }

        case .video, .audio:
            if let activePlayer {
                OrbitAVPlayerView(player: activePlayer)
                    .padding(item.modality == .audio ? 48 : 0)
            } else {
                errorPlaceholder(palette: palette)
            }

        case .unknown:
            VStack(spacing: 12) {
                Image(systemName: "doc")
                    .font(.system(size: 32))
                    .foregroundStyle(palette.fgMuted)
                Text(item.displayTitle)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Text(item.resolvedURL.absoluteString)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Button(OrbitL10n.tr("Open Externally"), action: onOpenExternal)
                    .buttonStyle(.borderedProminent)
            }
            .padding(24)
        }
    }

    // MARK: - Multi-Image Gallery Edge Arrows & Filmstrip

    @ViewBuilder
    private func galleryEdgeArrows(palette: OrbitPalette) -> some View {
        HStack {
            if state.currentIndex > 0 {
                Button { stepGallery(by: -1) } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 36, height: 36)
                        .orbitLiquidGlassCapsule(interactive: true)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .padding(.leading, 18)
            }
            Spacer()
            if state.currentIndex < state.gallery.count - 1 {
                Button { stepGallery(by: 1) } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .frame(width: 36, height: 36)
                        .orbitLiquidGlassCapsule(interactive: true)
                }
                .buttonStyle(OrbitMacTactilePlainButtonStyle())
                .orbitPointingHandCursor()
                .padding(.trailing, 18)
            }
        }
    }

    @ViewBuilder
    private func galleryFilmstrip(palette: OrbitPalette, isFloatingLightbox: Bool = false) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(state.gallery.enumerated()), id: \.offset) { idx, thumbItem in
                        let isSelected = idx == state.currentIndex
                        Button {
                            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                                state.currentIndex = idx
                            }
                        } label: {
                            OrbitGalleryFilmstripThumb(item: thumbItem, palette: palette)
                                .frame(width: isFloatingLightbox ? 46 : 52, height: isFloatingLightbox ? 46 : 52)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? Color.white.opacity(0.92) : palette.hairline,
                                            lineWidth: isSelected ? 2 : 0.5
                                        )
                                )
                                .opacity(isSelected ? 1.0 : 0.62)
                        }
                        .buttonStyle(OrbitMacTactilePlainButtonStyle())
                        .orbitPointingHandCursor()
                        .id(idx)
                        .help(thumbItem.displayTitle)
                    }
                }
                .padding(.horizontal, isFloatingLightbox ? 10 : 14)
                .padding(.vertical, isFloatingLightbox ? 7 : 8)
            }
            .frame(maxWidth: isFloatingLightbox ? 520 : .infinity)
            .background {
                if isFloatingLightbox {
                    Color.clear.orbitLiquidGlassSurface(cornerRadius: 13)
                } else {
                    palette.drawer
                }
            }
            .onChange(of: state.currentIndex) { _, nextIdx in
                withAnimation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(nextIdx, anchor: .center)
                }
            }
        }
    }

    private func errorPlaceholder(palette: OrbitPalette) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 26))
                .foregroundStyle(palette.warning)
            Text(loadError ?? OrbitL10n.tr("Unable to preview media"))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgSecondary)
            HStack(spacing: 8) {
                Button(OrbitL10n.tr("Retry")) {
                    reloadNonce &+= 1
                }
                .buttonStyle(.borderedProminent)
                Button(OrbitL10n.tr("Open Externally"), action: onOpenExternal)
                    .buttonStyle(.bordered)
            }
        }
        .padding(24)
    }

    // MARK: - Zoom, Pan & Key Commands

    private var imageMagnificationGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                gestureMagnification = value
            }
            .onEnded { value in
                let next = min(Self.maxZoom, max(Self.minZoom, imageZoom * value))
                imageZoom = next
                gestureMagnification = 1.0
                if next <= 1.0 {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        panOffset = .zero
                        dragDelta = .zero
                    }
                }
            }
    }

    private func imagePanGesture(viewportSize: CGSize, fitSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard effectiveZoom > 1.01 else { return }
                dragDelta = value.translation
            }
            .onEnded { value in
                guard effectiveZoom > 1.01 else {
                    dragDelta = .zero
                    return
                }
                let maxX = max(0, (fitSize.width * imageZoom - viewportSize.width) * 0.5 + 80)
                let maxY = max(0, (fitSize.height * imageZoom - viewportSize.height) * 0.5 + 80)
                let clampedX = min(maxX, max(-maxX, panOffset.width + value.translation.width))
                let clampedY = min(maxY, max(-maxY, panOffset.height + value.translation.height))
                panOffset = CGSize(width: clampedX, height: clampedY)
                dragDelta = .zero
            }
    }

    private func adjustZoom(by delta: CGFloat) {
        setZoom(imageZoom + delta)
    }

    private func setZoom(_ target: CGFloat) {
        let clamped = min(Self.maxZoom, max(Self.minZoom, target))
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            imageZoom = clamped
            gestureMagnification = 1.0
            if clamped <= 1.0 {
                panOffset = .zero
                dragDelta = .zero
            }
        }
    }

    private func toggleDoubleClickZoom() {
        if abs(imageZoom - 1.0) > 0.05 || panOffset != .zero {
            resetImageTransform(animated: true)
        } else {
            setZoom(2.0)
        }
    }

    private func resetImageTransform(animated: Bool) {
        let reset = {
            imageZoom = 1.0
            gestureMagnification = 1.0
            panOffset = .zero
            dragDelta = .zero
        }
        if animated {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                reset()
            }
        } else {
            reset()
        }
    }

    private func stepGallery(by delta: Int) {
        let count = state.gallery.count
        guard count > 1 else { return }
        let next = min(max(0, state.currentIndex + delta), count - 1)
        guard next != state.currentIndex else { return }
        state.currentIndex = next
    }

    private func handleKeyCommand(_ command: OrbitMacMediaPreviewControllerState.KeyCommand) {
        switch command {
        case .previousItem:
            stepGallery(by: -1)
        case .nextItem:
            stepGallery(by: 1)
        case .zoomIn:
            adjustZoom(by: 0.25)
        case .zoomOut:
            adjustZoom(by: -0.25)
        case .resetZoom:
            resetImageTransform(animated: true)
        case .togglePlayPause:
            guard let player = activePlayer else { return }
            if player.rate > 0 {
                player.pause()
            } else {
                player.play()
            }
        case .copyImage:
            copyActiveImageToPasteboard()
        case .saveAs:
            onSaveAs()
        }
    }

    // MARK: - AVPlayer Stream Quality & Time Observer

    private func reconfigureMediaPlayerIfNeeded(for item: OrbitMacMediaPreviewItem) {
        detachPlayerObservers()
        currentPlaybackSeconds = 0
        if item.modality == .video || item.modality == .audio {
            let streamURL = OrbitMacMediaURLHelper.videoStreamURL(from: item.resolvedURL, fast: useFastStream)
            let nextPlayer = AVPlayer(url: streamURL)
            activePlayer = nextPlayer
            onPlayerReplaced(nextPlayer)
            attachPlayerObservers(to: nextPlayer)
            nextPlayer.play()
        } else {
            activePlayer?.pause()
            activePlayer?.replaceCurrentItem(with: nil)
            activePlayer = nil
            onPlayerReplaced(nil)
        }
    }

    private func toggleStreamQuality(fast: Bool, item: OrbitMacMediaPreviewItem) {
        guard useFastStream != fast, let player = activePlayer else { return }
        let savedTime = player.currentTime()
        let wasPlaying = player.rate > 0
        useFastStream = fast

        let nextURL = OrbitMacMediaURLHelper.videoStreamURL(from: item.resolvedURL, fast: fast)
        let nextItem = AVPlayerItem(url: nextURL)
        statusObservation?.invalidate()
        statusObservation = nextItem.observe(\.status, options: [.new]) { observedItem, _ in
            let nextStatus = observedItem.status
            guard nextStatus == .failed && fast else { return }
            Task { @MainActor in
                // Graceful fallback to Original if fast transcode stream fails.
                useFastStream = false
                let fallbackItem = AVPlayerItem(url: OrbitMacMediaURLHelper.videoStreamURL(from: item.resolvedURL, fast: false))
                player.replaceCurrentItem(with: fallbackItem)
                if savedTime.isValid && savedTime.isNumeric {
                    await player.seek(to: savedTime, toleranceBefore: .zero, toleranceAfter: .zero)
                }
                if wasPlaying { player.play() }
            }
        }
        player.replaceCurrentItem(with: nextItem)
        Task { @MainActor in
            if savedTime.isValid && savedTime.isNumeric {
                await player.seek(to: savedTime, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if wasPlaying {
                player.play()
            }
        }
    }

    private func attachPlayerObservers(to player: AVPlayer) {
        detachPlayerObservers()
        observedPlayer = player
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let secs = CMTimeGetSeconds(time)
            if secs.isFinite && secs >= 0 {
                Task { @MainActor in
                    currentPlaybackSeconds = secs
                }
            }
        }
    }

    private func detachPlayerObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let token = timeObserverToken, let owner = observedPlayer {
            owner.removeTimeObserver(token)
        }
        timeObserverToken = nil
        observedPlayer = nil
    }

    private func scheduleFeedbackReset(_ reset: @escaping @MainActor () -> Void) {
        feedbackResetTask?.cancel()
        feedbackResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                reset()
            }
        }
    }

    private static func fittedSize(imageSize: NSSize, in viewport: CGSize, padding: CGFloat) -> CGSize {
        let availW = max(120, viewport.width - padding * 2)
        let availH = max(120, viewport.height - padding * 2)
        guard imageSize.width > 0, imageSize.height > 0 else {
            return CGSize(width: availW, height: availH)
        }
        let scale = min(availW / imageSize.width, availH / imageSize.height, 1.0)
        return CGSize(
            width: max(80, imageSize.width * scale),
            height: max(80, imageSize.height * scale)
        )
    }

    // MARK: - Progressive Off-Main Asset Loading

    private func loadMediaAsset(for item: OrbitMacMediaPreviewItem) async {
        loadError = nil
        progressivePreviewImage = nil
        loadedImage = nil
        loadedPDF = nil
        isUpgradingFullRes = false
        currentPdfPage = 1
        pdfPageCount = 0

        guard item.modality == .image || item.modality == .pdf else {
            isLoading = false
            return
        }
        isLoading = true
        defer {
            isLoading = false
            isUpgradingFullRes = false
        }

        let maxBytes = 50 * 1024 * 1024
        let resolvedURL = item.resolvedURL
        let modality = item.modality

        if modality == .image {
            if let inlineBytes = item.inMemoryImageData, !inlineBytes.isEmpty {
                let decodedCG: CGImage? = try? await Self.runCancellableDetached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return Self.eagerlyDecodeCGImage(from: inlineBytes)
                }
                guard !Task.isCancelled else { return }
                if let decodedCG {
                    loadedImage = NSImage(
                        cgImage: decodedCG,
                        size: NSSize(width: decodedCG.width, height: decodedCG.height)
                    )
                } else if let directImg = NSImage(data: inlineBytes) {
                    loadedImage = directImg
                } else {
                    loadError = OrbitL10n.tr("Invalid image data")
                }
                return
            }

            let fastPreviewURL = item.previewURL ?? OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 1280, quality: 82)
            if let fastPreviewURL, fastPreviewURL != resolvedURL {
                // Progressive load: show fast preview quickly while full-resolution decodes concurrently.
                async let fullTask: NSImage? = Self.fetchAndDecodeImage(url: resolvedURL, maxBytes: maxBytes)
                if let previewImg = try? await Self.fetchAndDecodeImage(url: fastPreviewURL, maxBytes: 16 * 1024 * 1024),
                   !Task.isCancelled {
                    progressivePreviewImage = previewImg
                    isLoading = false
                    isUpgradingFullRes = true
                }
                do {
                    if let fullImg = try await fullTask, !Task.isCancelled {
                        loadedImage = fullImg
                        progressivePreviewImage = nil
                        return
                    }
                } catch {
                    if progressivePreviewImage == nil && !Task.isCancelled {
                        loadError = error.localizedDescription
                    }
                    return
                }
                if progressivePreviewImage == nil && loadedImage == nil && !Task.isCancelled {
                    loadError = OrbitL10n.tr("Invalid image data")
                }
                return
            }

            do {
                let decoded = try await Self.fetchAndDecodeImage(url: resolvedURL, maxBytes: maxBytes)
                guard !Task.isCancelled else { return }
                if let decoded {
                    loadedImage = decoded
                } else {
                    loadError = OrbitL10n.tr("Invalid image data")
                }
            } catch {
                if !Task.isCancelled {
                    loadError = error.localizedDescription
                }
            }
            return
        }

        // PDF load
        do {
            let data = try await Self.fetchData(url: resolvedURL, maxBytes: maxBytes)
            guard !Task.isCancelled else { return }
            let decodedBox: OrbitMediaSendableTransferBox<PDFDocument?> = try await Self.runCancellableDetached(priority: .userInitiated) {
                try Task.checkCancellation()
                return OrbitMediaSendableTransferBox(value: PDFDocument(data: data))
            }
            guard !Task.isCancelled else { return }
            if let decoded = decodedBox.value {
                loadedPDF = decoded
                pdfPageCount = decoded.pageCount
                currentPdfPage = decoded.pageCount > 0 ? 1 : 0
            } else {
                loadError = OrbitL10n.tr("Invalid PDF document")
            }
        } catch {
            if !Task.isCancelled {
                loadError = error.localizedDescription
            }
        }
    }

    private static func fetchData(url: URL, maxBytes: Int) async throws -> Data {
        if url.isFileURL {
            return try await runCancellableDetached(priority: .userInitiated) {
                try Task.checkCancellation()
                let values = try? url.resourceValues(forKeys: [.fileSizeKey])
                if let fileSize = values?.fileSize, fileSize > maxBytes {
                    throw OrbitMediaPreviewLimitError.exceedsLimit
                }
                let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
                try Task.checkCancellation()
                guard bytes.count <= maxBytes else {
                    throw OrbitMediaPreviewLimitError.exceedsLimit
                }
                return bytes
            }
        }
        return try await OrbitBoundedHTTPDataFetcher.fetch(url: url, maxBytes: maxBytes)
    }

    private static func fetchAndDecodeImage(url: URL, maxBytes: Int) async throws -> NSImage? {
        let data = try await fetchData(url: url, maxBytes: maxBytes)
        try Task.checkCancellation()
        let decodedCG: CGImage? = try await runCancellableDetached(priority: .userInitiated) {
            try Task.checkCancellation()
            return eagerlyDecodeCGImage(from: data)
        }
        try Task.checkCancellation()
        if let decodedCG {
            return NSImage(
                cgImage: decodedCG,
                size: NSSize(width: decodedCG.width, height: decodedCG.height)
            )
        }
        return NSImage(data: data)
    }

    /// Runs off-main work while propagating parent Swift `.task` cancellation into the detached worker
    /// so closing the Media Preview window mid-load aborts decoding immediately and frees buffers.
    fileprivate static func runCancellableDetached<T: Sendable>(
        priority: TaskPriority,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: priority, operation: operation)
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    fileprivate nonisolated static func eagerlyDecodeCGImage(from data: Data, maxThumbnailPixels: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1

        if let maxThumb = maxThumbnailPixels, maxThumb > 0 {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxThumb,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) {
                return thumb
            }
        }

        if orientation != 1 {
            let pw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
            let ph = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
            let maxDim = max(pw, ph)
            if maxDim > 0 {
                // Apply EXIF orientation transform at full resolution so portrait iPhone JPEGs/HEICs display upright.
                let thumbOpts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxDim,
                    kCGImageSourceShouldCache: true,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) {
                    return oriented
                }
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }
}

private struct OrbitGalleryFilmstripThumb: View {
    let item: OrbitMacMediaPreviewItem
    let palette: OrbitPalette

    @State private var thumbImage: NSImage?

    var body: some View {
        ZStack {
            palette.subtleFill
            if let thumbImage {
                Image(nsImage: thumbImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: item.modality.symbolName)
                    .font(.system(size: 16))
                    .foregroundStyle(palette.fgMuted)
            }
        }
        .task(id: item.id) {
            guard item.modality == .image else { return }
            let cacheKey = item.resolvedURL.absoluteString
            if let hit = OrbitMediaThumbnailCache.shared.image(for: cacheKey) {
                thumbImage = hit
                return
            }
            let targetURL = item.previewURL
                ?? OrbitMacMediaURLHelper.imagePreviewURL(from: item.resolvedURL, maxEdge: 160, quality: 75)
                ?? item.resolvedURL
            do {
                let data: Data
                if targetURL.isFileURL {
                    data = try await OrbitMacMediaPreviewSheetView.runCancellableDetached(priority: .utility) {
                        try Data(contentsOf: targetURL, options: [.mappedIfSafe])
                    }
                } else {
                    data = try await OrbitBoundedHTTPDataFetcher.fetch(url: targetURL, maxBytes: 8 * 1024 * 1024)
                }
                guard !Task.isCancelled else { return }
                let cg: CGImage? = try await OrbitMacMediaPreviewSheetView.runCancellableDetached(priority: .utility) {
                    OrbitMacMediaPreviewSheetView.eagerlyDecodeCGImage(from: data, maxThumbnailPixels: 160)
                }
                guard !Task.isCancelled else { return }
                if let cg {
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    OrbitMediaThumbnailCache.shared.store(img, for: cacheKey)
                    thumbImage = img
                }
            } catch {
                // Fall back cleanly to modality icon placeholder.
            }
        }
    }
}

private enum OrbitMediaPreviewLimitError: LocalizedError {
    case exceedsLimit
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .exceedsLimit:
            return "Preview exceeds 50 MB safety limit"
        case let .httpStatus(code):
            return "HTTP \(code)"
        }
    }
}

private struct OrbitMediaSendableTransferBox<T>: @unchecked Sendable {
    let value: T
}

/// Chunked off-main `URLSessionDataDelegate` downloader with hard pre-flight and mid-flight byte cap
/// and immediate Swift Task cancellation support (replaces byte-by-byte `AsyncBytes` iteration on `@MainActor`).
private final class OrbitBoundedHTTPDataFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private var buffer = Data()
    private var customError: Error?

    private struct LockState {
        var continuation: CheckedContinuation<Data, Error>?
        var session: URLSession?
        var task: URLSessionDataTask?
        var cancelled: Bool = false
    }

    private let lock = OSAllocatedUnfairLock<LockState>(initialState: LockState())

    private init(maxBytes: Int) {
        self.maxBytes = maxBytes
        super.init()
    }

    static func fetch(url: URL, maxBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        let fetcher = OrbitBoundedHTTPDataFetcher(maxBytes: maxBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                queue.qualityOfService = .userInitiated

                let config = URLSessionConfiguration.default
                let session = URLSession(configuration: config, delegate: fetcher, delegateQueue: queue)
                let task = session.dataTask(with: url)

                let alreadyCancelled = fetcher.lock.withLock { state -> Bool in
                    if state.cancelled {
                        return true
                    }
                    state.continuation = continuation
                    state.session = session
                    state.task = task
                    return false
                }
                if alreadyCancelled {
                    session.invalidateAndCancel()
                    continuation.resume(throwing: CancellationError())
                } else {
                    task.resume()
                }
            }
        } onCancel: {
            fetcher.cancel()
        }
    }

    private func cancel() {
        let (cont, session, task) = lock.withLock { state -> (CheckedContinuation<Data, Error>?, URLSession?, URLSessionDataTask?) in
            state.cancelled = true
            let c = state.continuation
            let s = state.session
            let t = state.task
            state.continuation = nil
            state.session = nil
            state.task = nil
            return (c, s, t)
        }
        task?.cancel()
        session?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finish(with result: Result<Data, Error>) {
        let (cont, session) = lock.withLock { state -> (CheckedContinuation<Data, Error>?, URLSession?) in
            let c = state.continuation
            let s = state.session
            state.continuation = nil
            state.session = nil
            state.task = nil
            return (c, s)
        }
        session?.finishTasksAndInvalidate()
        switch result {
        case let .success(data):
            cont?.resume(returning: data)
        case let .failure(error):
            cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            customError = OrbitMediaPreviewLimitError.httpStatus(http.statusCode)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(maxBytes) {
            customError = OrbitMediaPreviewLimitError.exceedsLimit
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0 {
            buffer.reserveCapacity(min(Int(response.expectedContentLength), maxBytes))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if buffer.count + data.count > maxBytes {
            customError = OrbitMediaPreviewLimitError.exceedsLimit
            dataTask.cancel()
            return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let customError {
            finish(with: .failure(customError))
            return
        }
        if let error {
            finish(with: .failure(error))
            return
        }
        finish(with: .success(buffer))
    }
}

private struct OrbitPDFPageNavCommand: Equatable {
    enum Direction: Equatable {
        case previous
        case next
    }
    let id: UUID = UUID()
    let direction: Direction
}

private struct OrbitPDFKitView: NSViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int
    @Binding var pageCount: Int
    @Binding var navCommand: OrbitPDFPageNavCommand?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displaysPageBreaks = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .clear
        view.document = document
        context.coordinator.observe(pdfView: view)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        context.coordinator.parent = self
        if nsView.document !== document {
            nsView.document = document
            context.coordinator.syncPageState(from: nsView)
        }
        if let cmd = navCommand, context.coordinator.lastHandledCommandId != cmd.id {
            context.coordinator.lastHandledCommandId = cmd.id
            switch cmd.direction {
            case .previous:
                nsView.goToPreviousPage(nil)
            case .next:
                nsView.goToNextPage(nil)
            }
            context.coordinator.syncPageState(from: nsView)
            DispatchQueue.main.async {
                navCommand = nil
            }
        }
    }

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: OrbitPDFKitView
        var lastHandledCommandId: UUID?
        nonisolated(unsafe) private var observer: NSObjectProtocol?

        init(parent: OrbitPDFKitView) {
            self.parent = parent
        }

        func observe(pdfView: PDFView) {
            stopObserving()
            syncPageState(from: pdfView)
            observer = NotificationCenter.default.addObserver(
                forName: Notification.Name.PDFViewPageChanged,
                object: pdfView,
                queue: .main
            ) { [weak self, weak pdfView] _ in
                Task { @MainActor [weak self, weak pdfView] in
                    guard let self, let pdfView else { return }
                    self.syncPageState(from: pdfView)
                }
            }
        }

        func syncPageState(from pdfView: PDFView) {
            guard let doc = pdfView.document else { return }
            let count = doc.pageCount
            let pageIndex: Int
            if let page = pdfView.currentPage {
                pageIndex = doc.index(for: page) + 1
            } else {
                pageIndex = count > 0 ? 1 : 0
            }
            if parent.pageCount != count {
                parent.pageCount = count
            }
            if parent.currentPage != pageIndex {
                parent.currentPage = pageIndex
            }
        }

        func stopObserving() {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}

private struct OrbitAVPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }
}
