import AVFoundation
import AVKit
import PDFKit
import SwiftUI
import UIKit

// MARK: - Native Multimodal Video / Audio / PDF Fullscreen Viewer (HTTP 206 Range Streaming)

enum OrbitNativeMediaKind: String, Equatable, Hashable {
    case image
    case video
    case audio
    case pdf

    static func infer(fromPath rawPath: String) -> OrbitNativeMediaKind? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clean = trimmed.split(separator: "#").first.map(String.init) ?? trimmed
        let withoutQuery = clean.split(separator: "?").first.map(String.init) ?? clean
        let ext = (withoutQuery as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico":
            return .image
        case "mp4", "m4v", "mov", "webm", "mkv":
            return .video
        case "mp3", "wav", "m4a", "aac", "ogg", "flac", "opus":
            return .audio
        case "pdf":
            return .pdf
        default:
            return nil
        }
    }
}

struct OrbitNativeMediaPresentation: Identifiable, Equatable {
    let id: String
    let kind: OrbitNativeMediaKind
    let hostId: String
    let cwd: String
    let path: String
    let title: String
    let streamUrl: URL

    init(
        kind: OrbitNativeMediaKind,
        hostId: String,
        cwd: String,
        path: String,
        title: String,
        streamUrl: URL
    ) {
        self.id = "\(kind.rawValue)::\(hostId)::\(path)::\(streamUrl.absoluteString)"
        self.kind = kind
        self.hostId = hostId
        self.cwd = cwd
        self.path = path
        self.title = title
        self.streamUrl = streamUrl
    }
}

/// Fullscreen native AVPlayer (video/audio with HTTP 206 Range streaming) and PDFKit viewer.
struct OrbitNativeMediaPlayerSheet: View {
    let presentation: OrbitNativeMediaPresentation
    let onDismiss: () -> Void

    @State private var player: AVPlayer? = nil
    @State private var boundPlayerPresentationId: String? = nil
    @State private var pdfDocument: PDFDocument? = nil
    @State private var isLoadingPdf: Bool = false
    @State private var loadError: String? = nil

    private func syncAvPlayerIfNeeded() {
        guard presentation.kind == .video || presentation.kind == .audio else {
            player?.pause()
            player = nil
            boundPlayerPresentationId = nil
            return
        }
        guard boundPlayerPresentationId != presentation.id || player == nil else { return }
        player?.pause()
        let avPlayer = AVPlayer(url: presentation.streamUrl)
        avPlayer.automaticallyWaitsToMinimizeStalling = true
        player = avPlayer
        boundPlayerPresentationId = presentation.id
        avPlayer.play()
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            switch presentation.kind {
            case .video, .audio:
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ProgressView()
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .pdf:
                if let pdfDocument {
                    OrbitPdfKitRepresentable(document: pdfDocument)
                        .ignoresSafeArea(edges: .bottom)
                        .padding(.top, 56)
                } else if let loadError {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.65))
                        Text(loadError)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .image:
                EmptyView()
            }

            // Floating translucent top bar with filename and close button
            HStack(spacing: OrbitSpacing.sm) {
                Text(presentation.title)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .orbitGlassSurface(
                        in: Capsule(),
                        interactive: false,
                        fallbackFill: Color.white.opacity(0.14),
                        fallbackBorder: Color.white.opacity(0.20)
                    )

                Spacer(minLength: 0)

                Button {
                    OrbitHaptics.trigger(.light)
                    player?.pause()
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .orbitGlassSurface(
                            in: Circle(),
                            interactive: true,
                            fallbackFill: Color.white.opacity(0.16),
                            fallbackBorder: Color.white.opacity(0.22)
                        )
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                .accessibilityLabel(OrbitL10n.tr("Close"))
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.sm)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            syncAvPlayerIfNeeded()
        }
        .onChange(of: presentation.id) {
            syncAvPlayerIfNeeded()
        }
        .onDisappear {
            player?.pause()
            player = nil
            boundPlayerPresentationId = nil
        }
        .task(id: presentation.id) {
            guard presentation.kind == .pdf else {
                pdfDocument = nil
                isLoadingPdf = false
                loadError = nil
                return
            }
            pdfDocument = nil
            isLoadingPdf = true
            loadError = nil
            let url = presentation.streamUrl
            let doc: PDFDocument? = await Task.detached(priority: .userInitiated) {
                var req = URLRequest(url: url)
                req.timeoutInterval = 25
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    return nil
                }
                return PDFDocument(data: data)
            }.value
            guard !Task.isCancelled else { return }
            isLoadingPdf = false
            if let doc {
                pdfDocument = doc
            } else {
                loadError = OrbitL10n.tr("Unable to load PDF")
            }
        }
    }
}

private struct OrbitPdfKitRepresentable: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .black
        view.document = document
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document !== document {
            uiView.document = document
        }
    }
}

/// Inline conversation media card (`FfiRichBlock.media`) supporting instant zero-Base64 images,
/// videos, and audio with 1-tap fullscreen lightbox / native AVPlayer streaming.
struct OrbitInlineMediaBlockView: View {
    let url: String
    let alt: String
    let mediaKind: String
    let hostId: String
    let cwd: String

    @Environment(\.orbitPalette) private var palette
    @State private var loadedImage: UIImage? = nil
    @State private var didFailImage: Bool = false
    @State private var presentedImageGallery: PromptImageGalleryPresentation? = nil
    @State private var presentedMediaPlayer: OrbitNativeMediaPresentation? = nil

    private var displayTitle: String {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty { return trimmedAlt }
        return OrbitPathLogic.basename(url)
    }

    private var normalizedKind: OrbitNativeMediaKind {
        switch mediaKind.lowercased() {
        case "video": return .video
        case "audio": return .audio
        case "pdf": return .pdf
        default:
            return OrbitNativeMediaKind.infer(fromPath: url) ?? .image
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch normalizedKind {
            case .image:
                Button {
                    OrbitHaptics.trigger(.light)
                    let item = OrbitPromptImageGalleryItem(
                        index: 0,
                        path: url,
                        label: displayTitle,
                        hostId: hostId,
                        cwd: cwd
                    )
                    presentedImageGallery = PromptImageGalleryPresentation(items: [item], initialIndex: 0)
                } label: {
                    Group {
                        if let img = loadedImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 300, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                        } else if didFailImage {
                            mediaCardPlaceholder(icon: "photo", subtitle: OrbitL10n.tr("Tap to preview"))
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.subtleFill)
                                    .frame(height: 140)
                                ProgressView()
                                    .controlSize(.small)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }
                    }
                }
                .buttonStyle(.plain)
                .task(id: "\(hostId)::\(cwd)::\(url)") {
                    if let cached = OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: url, resolution: .preview)
                        ?? OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: url, resolution: .full) {
                        loadedImage = cached
                        didFailImage = false
                        return
                    }
                    loadedImage = nil
                    didFailImage = false
                    // Dwell briefly on cache miss so inline images swept past during fast scrolling
                    // cancel cleanly before firing loopback/remote fetches.
                    do {
                        try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
                    } catch {
                        return
                    }
                    guard !Task.isCancelled else { return }
                    let fetched = await OrbitPromptImageCache.shared.loadImage(
                        hostId: hostId,
                        cwd: cwd,
                        path: url,
                        resolution: .preview,
                        reader: { h, c, p in
                            await OrbitPromptImageCache.shared.fallbackReadWorkspaceFile(hostId: h, cwd: c, path: p)
                        }
                    )
                    guard !Task.isCancelled else { return }
                    if let fetched {
                        loadedImage = fetched
                        didFailImage = false
                    } else {
                        didFailImage = true
                    }
                }

            case .video:
                Button {
                    openNativeMedia(.video)
                } label: {
                    HStack(spacing: OrbitSpacing.md) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.black.opacity(palette.isDark ? 0.55 : 0.85))
                                .frame(width: 52, height: 40)
                            Image(systemName: "play.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayTitle)
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(OrbitL10n.tr("Tap to play video"))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(OrbitSpacing.sm)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }
                .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.98, pressedOpacity: 0.9))

            case .audio, .pdf:
                Button {
                    openNativeMedia(normalizedKind)
                } label: {
                    mediaCardPlaceholder(
                        icon: normalizedKind == .audio ? "waveform" : "doc.richtext",
                        subtitle: normalizedKind == .audio ? OrbitL10n.tr("Tap to play audio") : OrbitL10n.tr("Tap to view PDF")
                    )
                }
                .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.98, pressedOpacity: 0.9))
            }

            if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && normalizedKind == .image {
                Text(alt.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)
            }
        }
        .fullScreenCover(item: $presentedImageGallery) { presentation in
            PromptImageGalleryView(
                presentation: presentation,
                reader: { h, c, p in
                    await OrbitPromptImageCache.shared.fallbackReadWorkspaceFile(hostId: h, cwd: c, path: p)
                },
                onDismiss: { presentedImageGallery = nil }
            )
            .environment(\.orbitPalette, palette)
        }
        .background(
            Color.clear
                .fullScreenCover(item: $presentedMediaPlayer) { presentation in
                    OrbitNativeMediaPlayerSheet(presentation: presentation) {
                        presentedMediaPlayer = nil
                    }
                    .environment(\.orbitPalette, palette)
                }
        )
    }

    private func openNativeMedia(_ kind: OrbitNativeMediaKind) {
        OrbitHaptics.trigger(.light)
        guard let rawStreamUrl = OrbitPromptImageCache.shared.resolvedMediaUrl(hostId: hostId, cwd: cwd, path: url) else {
            return
        }
        let streamUrl = kind == .video
            ? OrbitPromptImageCache.loopbackMediaVariantUrl(
                rawStreamUrl,
                queryItems: [URLQueryItem(name: "stream", value: "preview")]
            )
            : rawStreamUrl
        presentedMediaPlayer = OrbitNativeMediaPresentation(
            kind: kind,
            hostId: hostId,
            cwd: cwd,
            path: url,
            title: displayTitle,
            streamUrl: streamUrl
        )
    }

    private func mediaCardPlaceholder(icon: String, subtitle: String) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 32, height: 32)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(OrbitSpacing.sm)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}
