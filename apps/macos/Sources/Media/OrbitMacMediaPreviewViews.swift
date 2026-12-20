import AppKit
import AVFoundation
import AVKit
import Foundation
import ImageIO
import Observation
import PDFKit
import SwiftUI

// MARK: - Native Image / Animated GIF / PDFKit / AVKit Content Views

enum OrbitMacMediaPresentationStyle {
    case window
    case inWindowLightbox
}

// MARK: - Pure Zoomed Image Geometry & Hit-Testing Helper

enum OrbitMacMediaPreviewGeometry {
    static func fittedSize(imageSize: NSSize, in viewport: CGSize, padding: CGFloat) -> CGSize {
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

    /// Computes the live screen-space transformed rect of the zoomed & panned image inside `viewportSize`,
    /// accounting for `fitSize * zoom`, `pan`, and `verticalBias` (`(topClearance - bottomClearance) * 0.35`).
    static func transformedImageRect(
        viewportSize: CGSize,
        fitSize: CGSize,
        zoom: CGFloat,
        pan: CGSize,
        verticalBias: CGFloat = 0
    ) -> CGRect {
        let scaledWidth = max(1, fitSize.width * zoom)
        let scaledHeight = max(1, fitSize.height * zoom)
        let centerX = viewportSize.width * 0.5 + pan.width
        let centerY = viewportSize.height * 0.5 + verticalBias + pan.height
        return CGRect(
            x: centerX - scaledWidth * 0.5,
            y: centerY - scaledHeight * 0.5,
            width: scaledWidth,
            height: scaledHeight
        )
    }

    static func clampedPan(
        _ proposed: CGSize,
        zoom: CGFloat,
        viewportSize: CGSize,
        fitSize: CGSize
    ) -> CGSize {
        guard zoom > 1.01, viewportSize.width > 0, viewportSize.height > 0 else {
            return .zero
        }
        let maxX = max(0, (fitSize.width * zoom - viewportSize.width) * 0.5 + 80)
        let maxY = max(0, (fitSize.height * zoom - viewportSize.height) * 0.5 + 80)
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height))
        )
    }
}

// MARK: - Leaf Visibility-Gated Playback Timestamp Clock (Zero Parent Body Wakeups at 4Hz)

@MainActor
@Observable
final class OrbitMediaPlaybackClock {
    private(set) var displayedWholeSeconds: Int = 0

    @ObservationIgnored private(set) var latestExactSeconds: Double = 0
    @ObservationIgnored private weak var observedPlayer: AVPlayer?
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var isListeningVisibility: Bool = false

    func reset() {
        detach()
        latestExactSeconds = 0
        if displayedWholeSeconds != 0 {
            displayedWholeSeconds = 0
        }
    }

    func attach(to player: AVPlayer) {
        detach()
        observedPlayer = player
        syncFromPlayer(player)
        if !isListeningVisibility {
            isListeningVisibility = true
            OrbitMacAppVisibilityState.shared.addListener(self) { [weak self] _ in
                self?.syncPeriodicObserverVisibility()
            }
        }
        syncPeriodicObserverVisibility()
    }

    func detach() {
        removePeriodicToken()
        observedPlayer = nil
        if isListeningVisibility {
            OrbitMacAppVisibilityState.shared.removeListener(self)
            isListeningVisibility = false
        }
    }

    func currentExactSeconds(fallbackPlayer: AVPlayer?) -> Double {
        if let player = fallbackPlayer ?? observedPlayer {
            let live = CMTimeGetSeconds(player.currentTime())
            if live.isFinite && live >= 0 {
                return live
            }
        }
        return latestExactSeconds
    }

    private func syncPeriodicObserverVisibility() {
        guard let player = observedPlayer else {
            removePeriodicToken()
            return
        }
        if OrbitMacAppVisibilityState.shared.isVisible {
            syncFromPlayer(player)
            installPeriodicTokenIfNeeded(on: player)
        } else {
            removePeriodicToken()
        }
    }

    private func installPeriodicTokenIfNeeded(on player: AVPlayer) {
        guard timeObserverToken == nil else { return }
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let secs = CMTimeGetSeconds(time)
            guard secs.isFinite && secs >= 0 else { return }
            MainActor.assumeIsolated {
                guard let self, OrbitMacAppVisibilityState.shared.isVisible else { return }
                self.updateSeconds(secs)
            }
        }
    }

    private func removePeriodicToken() {
        if let token = timeObserverToken, let owner = observedPlayer {
            owner.removeTimeObserver(token)
        }
        timeObserverToken = nil
    }

    private func syncFromPlayer(_ player: AVPlayer) {
        let secs = CMTimeGetSeconds(player.currentTime())
        if secs.isFinite && secs >= 0 {
            updateSeconds(secs)
        }
    }

    private func updateSeconds(_ secs: Double) {
        latestExactSeconds = secs
        let whole = Int(secs.rounded(.down))
        if whole != displayedWholeSeconds {
            displayedWholeSeconds = whole
        }
    }
}

// MARK: - Media Preview Sheet & In-Window Lightbox View

struct OrbitMacMediaPreviewSheetView: View {
    static let minZoom: CGFloat = 0.25
    static let maxZoom: CGFloat = 4.0
    static let maxDecodedImagePixelDimension: Int = 8_192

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

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    // Image state (progressive preview -> full resolution + animated GIF/WebP + interactive pinch/pan/scroll zoom)
    @State var progressivePreviewImage: NSImage?
    @State var loadedImage: NSImage?
    @State var isLoadedImageAnimated: Bool = false
    @State var isUpgradingFullRes: Bool = false
    @State var imageZoom: CGFloat = 1.0
    @State var gestureMagnification: CGFloat = 1.0
    @State var panOffset: CGSize = .zero
    @State var dragDelta: CGSize = .zero
    @State var isPanDragInsideImage: Bool? = nil
    @State var lastViewportSize: CGSize = .zero
    @State var lastFitSize: CGSize = .zero
    @State var copiedImage: Bool = false

    // PDF state (monotonic page nonces — zero async state mutation inside updateNSView)
    @State var loadedPDF: PDFDocument?
    @State var currentPdfPage: Int = 1
    @State var pdfPageCount: Int = 0
    @State var prevPdfPageNonce: UInt64 = 0
    @State var nextPdfPageNonce: UInt64 = 0

    // Audio / Video state
    @State var activePlayer: AVPlayer?
    @State var playbackClock = OrbitMediaPlaybackClock()
    @State var useFastStream: Bool = false
    @State var statusObservation: NSKeyValueObservation?

    // Shared load / feedback state
    @State var loadError: String?
    @State var isLoading: Bool = true
    @State var reloadNonce: UInt64 = 0
    @State var justCited: Bool = false
    @State var feedbackResetTask: Task<Void, Never>?

    var activeItem: OrbitMacMediaPreviewItem {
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

    var effectiveZoom: CGFloat {
        min(Self.maxZoom, max(Self.minZoom, imageZoom * gestureMagnification))
    }

    var effectivePan: CGSize {
        CGSize(
            width: panOffset.width + dragDelta.width,
            height: panOffset.height + dragDelta.height
        )
    }

    var canOpenInSidePanel: Bool {
        let raw = activeItem.sourcePathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        return !lower.hasPrefix("http://") && !lower.hasPrefix("https://")
    }

    var supportsStreamQualityToggle: Bool {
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
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .onTapGesture {
                    // Swallow interior card clicks so padding around audio/video/PDF never closes the Lightbox.
                }
                .shadow(color: Color.black.opacity(0.45), radius: 32, y: 12)
                .padding(36)
            }
        }
    }

    @ViewBuilder
    func renderedImageSurface(image: NSImage, fitSize: CGSize) -> some View {
        let shouldAnimateFrames = isLoadedImageAnimated
            && loadedImage != nil
            && !reduceMotion
            && OrbitMacAppVisibilityState.shared.isVisible
        if isLoadedImageAnimated && loadedImage != nil {
            OrbitAnimatedNSImageView(image: image, animates: shouldAnimateFrames)
                .frame(width: fitSize.width, height: fitSize.height)
        } else {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: fitSize.width, height: fitSize.height)
        }
    }

    @ViewBuilder
    private func inWindowImageLightboxStage(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        let displayImage = loadedImage ?? progressivePreviewImage
        let topClearance: CGFloat = 56
        let bottomClearance: CGFloat = state.gallery.count > 1 ? 148 : 84
        let verticalBias: CGFloat = (topClearance - bottomClearance) * 0.35

        ZStack {
            if let displayImage {
                GeometryReader { proxy in
                    let avail = CGSize(
                        width: max(160, proxy.size.width - 72),
                        height: max(140, proxy.size.height - topClearance - bottomClearance)
                    )
                    let fitSize = OrbitMacMediaPreviewGeometry.fittedSize(
                        imageSize: displayImage.size,
                        in: avail,
                        padding: 0
                    )

                    ZStack {
                        renderedImageSurface(image: displayImage, fitSize: fitSize)
                            .clipShape(RoundedRectangle(cornerRadius: effectiveZoom > 1.02 ? 2 : 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: effectiveZoom > 1.02 ? 2 : 10, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                            )
                            .shadow(color: Color.black.opacity(0.55), radius: 28, y: 12)
                            .scaleEffect(effectiveZoom)
                            .offset(effectivePan)
                            .offset(y: verticalBias)
                            .allowsHitTesting(false)

                        OrbitMediaScrollPanCaptureView(isZoomed: effectiveZoom > 1.01) { delta in
                            applyScrollWheelPan(delta: delta, viewportSize: proxy.size, fitSize: fitSize)
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .contentShape(Rectangle())
                    .clipped()
                    .gesture(imageMagnificationGesture(viewportSize: proxy.size, fitSize: fitSize))
                    .simultaneousGesture(
                        imagePanGesture(
                            viewportSize: proxy.size,
                            fitSize: fitSize,
                            verticalBias: verticalBias
                        )
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2).onEnded { value in
                            let imageRect = liveTransformedImageRect(
                                viewportSize: proxy.size,
                                fitSize: fitSize,
                                verticalBias: verticalBias
                            )
                            if imageRect.contains(value.location) {
                                toggleDoubleClickZoom()
                            }
                        }
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 1).onEnded { value in
                            let imageRect = liveTransformedImageRect(
                                viewportSize: proxy.size,
                                fitSize: fitSize,
                                verticalBias: verticalBias
                            )
                            if !imageRect.contains(value.location) {
                                onClose()
                            }
                        }
                    )
                    .onAppear {
                        updateCachedGeometry(viewportSize: proxy.size, fitSize: fitSize)
                    }
                    .onChange(of: proxy.size) { _, nextViewport in
                        updateCachedGeometry(viewportSize: nextViewport, fitSize: fitSize)
                    }
                    .onChange(of: fitSize) { _, nextFit in
                        updateCachedGeometry(viewportSize: proxy.size, fitSize: nextFit)
                    }
                }
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text(OrbitL10n.tr("Loading image…"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
            } else {
                errorPlaceholder(palette: palette)
                    .padding(20)
                    .orbitLiquidGlassSurface(cornerRadius: 16)
                    .onTapGesture {}
            }

            if state.gallery.count > 1 {
                galleryEdgeArrows(palette: palette)
            }

            // Top floating HUD: Centered filename pill + Close circle (top-right)
            VStack(spacing: 0) {
                ZStack {
                    HStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgMuted)

                        Text(item.displayTitle)
                            .font(.system(size: 13, weight: .medium))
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
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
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
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Zoom Out"), shortcut: "-")

                OrbitMacGhostActionButton(horizontalPadding: 6, minSize: CGSize(width: 44, height: 26)) {
                    resetImageTransform(animated: true)
                } label: { isHovered in
                    Text("\(Int((effectiveZoom * 100).rounded()))%")
                        .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
                        .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
                }
                .orbitKbdTooltip(OrbitL10n.tr("Fit to Window"), shortcut: "0")

                OrbitMacGhostActionButton(horizontalPadding: 5, minSize: CGSize(width: 26, height: 26)) {
                    adjustZoom(by: 0.25)
                } label: { isHovered in
                    Image(systemName: "plus.magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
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
                            OrbitLucideIcon(copiedImage ? .check : .copy, size: 12)
                            Text(copiedImage ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"))
                                .font(.system(size: 12, weight: .medium))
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
                            .font(.system(size: 12, weight: .medium))
                        Text(OrbitL10n.tr("Save…"))
                            .font(.system(size: 12, weight: .medium))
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
}
