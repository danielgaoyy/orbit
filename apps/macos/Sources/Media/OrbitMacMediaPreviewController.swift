import AppKit
import AVKit
import Foundation
import PDFKit
import SwiftUI

// MARK: - Native Media Classification & Lightbox Previewer (`AVKit` / `PDFKit` / Image)

public enum OrbitMacMediaModality: String, Equatable, Sendable {
    case image
    case pdf
    case video
    case audio
    case unknown

    public static func classify(mediaKind: String, mimeType: String, pathOrUrl: String) -> OrbitMacMediaModality {
        let kind = mediaKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = URL(string: pathOrUrl)?.pathExtension.lowercased()
            ?? URL(fileURLWithPath: pathOrUrl).pathExtension.lowercased()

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

public struct OrbitMacMediaPreviewItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let sourcePathOrUrl: String
    public let resolvedURL: URL
    public let displayTitle: String
    public let modality: OrbitMacMediaModality
    public let mimeType: String
    public let hostId: String?
    public let cwd: String?

    public init(
        id: String = UUID().uuidString,
        sourcePathOrUrl: String,
        resolvedURL: URL,
        displayTitle: String,
        modality: OrbitMacMediaModality,
        mimeType: String,
        hostId: String?,
        cwd: String?
    ) {
        self.id = id
        self.sourcePathOrUrl = sourcePathOrUrl
        self.resolvedURL = resolvedURL
        self.displayTitle = displayTitle
        self.modality = modality
        self.mimeType = mimeType
        self.hostId = hostId
        self.cwd = cwd
    }
}

// MARK: - Floating Native Lightbox Window Controller (`isReleasedWhenClosed = false`)

@MainActor
final class OrbitMacMediaPreviewWindowController: NSWindowController, NSWindowDelegate {
    private let preferences: OrbitMacWindowPreferences
    private let onSaveItem: (OrbitMacMediaPreviewItem, URL) -> Void
    private var activePlayer: AVPlayer?
    private var currentItem: OrbitMacMediaPreviewItem?

    init(
        preferences: OrbitMacWindowPreferences,
        onSaveItem: @escaping (OrbitMacMediaPreviewItem, URL) -> Void
    ) {
        self.preferences = preferences
        self.onSaveItem = onSaveItem

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = OrbitL10n.tr("Media Preview")
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 520, height: 420)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(item: OrbitMacMediaPreviewItem) {
        teardownActiveMedia()
        currentItem = item
        window?.title = item.displayTitle

        let player: AVPlayer?
        if item.modality == .video || item.modality == .audio {
            let avPlayer = AVPlayer(url: item.resolvedURL)
            activePlayer = avPlayer
            player = avPlayer
        } else {
            player = nil
        }

        let rootView = OrbitMacMediaPreviewSheetView(
            item: item,
            player: player,
            preferences: preferences,
            onSaveAs: { [weak self] in self?.promptSaveAs() },
            onOpenExternal: {
                let scheme = item.resolvedURL.scheme?.lowercased()
                if scheme == "http" || scheme == "https" {
                    NSWorkspace.shared.open(item.resolvedURL)
                } else if item.resolvedURL.isFileURL {
                    // Never execute local `.app`/`.command`/`.sh` files directly — reveal in Finder safely.
                    NSWorkspace.shared.activateFileViewerSelecting([item.resolvedURL])
                }
            },
            onClose: { [weak self] in self?.close() }
        )
        window?.contentViewController = NSHostingController(rootView: rootView)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        player?.play()
    }

    func windowWillClose(_ notification: Notification) {
        teardownActiveMedia()
    }

    private func teardownActiveMedia() {
        activePlayer?.pause()
        activePlayer?.replaceCurrentItem(with: nil)
        activePlayer = nil
    }

    private func promptSaveAs() {
        guard let item = currentItem, let hostWindow = window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = item.displayTitle
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: hostWindow) { [weak self] response in
            guard response == .OK, let destURL = panel.url else { return }
            Task { @MainActor [weak self] in
                self?.onSaveItem(item, destURL)
            }
        }
    }
}

// MARK: - Native Image / PDFKit / AVKit Content Views

private struct OrbitMacMediaPreviewSheetView: View {
    let item: OrbitMacMediaPreviewItem
    let player: AVPlayer?
    @Bindable var preferences: OrbitMacWindowPreferences
    let onSaveAs: () -> Void
    let onOpenExternal: () -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var loadedImage: NSImage?
    @State private var loadedPDF: PDFDocument?
    @State private var loadError: String?
    @State private var isLoading: Bool = true
    @State private var imageZoom: CGFloat = 1.0

    var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: item.modality.symbolName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accentSky)
                Text(item.displayTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                Text(item.modality.badgeLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.subtleFill, in: Capsule())

                Spacer()

                if item.modality == .image {
                    HStack(spacing: 4) {
                        Button { imageZoom = max(0.25, imageZoom - 0.25) } label: {
                            Image(systemName: "minus.magnifyingglass")
                        }
                        .buttonStyle(.borderless)
                        Text("\(Int((imageZoom * 100).rounded()))%")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 40)
                        Button { imageZoom = min(4.0, imageZoom + 0.25) } label: {
                            Image(systemName: "plus.magnifyingglass")
                        }
                        .buttonStyle(.borderless)
                        Button(OrbitL10n.tr("Reset")) { imageZoom = 1.0 }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                    }
                    if let loadedImage {
                        Button {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.writeObjects([loadedImage])
                        } label: {
                            Label(OrbitL10n.tr("Copy"), systemImage: "doc.on.doc")
                                .font(.system(size: 11.5))
                        }
                        .buttonStyle(.borderless)
                    }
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
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(palette.drawer)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)

            ZStack {
                palette.canvas.ignoresSafeArea()
                mediaBody(palette: palette)
            }
        }
        .environment(\.orbitPalette, palette)
        .onExitCommand { onClose() }
        .task(id: item.id) {
            await loadMediaAsset()
        }
    }

    @ViewBuilder
    private func mediaBody(palette: OrbitPalette) -> some View {
        switch item.modality {
        case .image:
            if isLoading {
                ProgressView()
                    .controlSize(.regular)
            } else if let loadedImage {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: loadedImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            width: max(320, loadedImage.size.width * imageZoom),
                            height: max(240, loadedImage.size.height * imageZoom)
                        )
                        .padding(20)
                }
            } else {
                errorPlaceholder(palette: palette)
            }

        case .pdf:
            if isLoading {
                ProgressView()
                    .controlSize(.regular)
            } else if let loadedPDF {
                OrbitPDFKitView(document: loadedPDF)
            } else {
                errorPlaceholder(palette: palette)
            }

        case .video, .audio:
            if let player {
                OrbitAVPlayerView(player: player)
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

    private func errorPlaceholder(palette: OrbitPalette) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 26))
                .foregroundStyle(palette.warning)
            Text(loadError ?? OrbitL10n.tr("Unable to preview media"))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgSecondary)
            Button(OrbitL10n.tr("Open Externally"), action: onOpenExternal)
                .buttonStyle(.bordered)
        }
        .padding(24)
    }

    private func loadMediaAsset() async {
        loadError = nil
        loadedImage = nil
        loadedPDF = nil
        guard item.modality == .image || item.modality == .pdf else {
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }

        do {
            let data: Data
            if item.resolvedURL.isFileURL {
                data = try await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: item.resolvedURL)
                }.value
            } else {
                let maxBytes = 50 * 1024 * 1024
                let (fetched, response) = try await URLSession.shared.data(from: item.resolvedURL)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(
                        domain: "OrbitMediaPreview",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
                    )
                }
                guard fetched.count <= maxBytes else {
                    throw NSError(
                        domain: "OrbitMediaPreview",
                        code: 413,
                        userInfo: [NSLocalizedDescriptionKey: "Preview exceeds 50 MB safety limit"]
                    )
                }
                data = fetched
            }

            if item.modality == .image {
                if let img = NSImage(data: data) {
                    loadedImage = img
                } else {
                    loadError = OrbitL10n.tr("Invalid image data")
                }
            } else if item.modality == .pdf {
                if let doc = PDFDocument(data: data) {
                    loadedPDF = doc
                } else {
                    loadError = OrbitL10n.tr("Invalid PDF document")
                }
            }
        } catch {
            loadError = error.localizedDescription
        }
    }
}

private struct OrbitPDFKitView: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displaysPageBreaks = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .clear
        view.document = document
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document !== document {
            nsView.document = document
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
