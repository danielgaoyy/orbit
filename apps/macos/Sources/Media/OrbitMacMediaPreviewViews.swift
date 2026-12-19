import AppKit
import AVFoundation
import AVKit
import Foundation
import ImageIO
import PDFKit
import SwiftUI

// MARK: - Native Image / Animated GIF / PDFKit / AVKit Content Views

enum OrbitMacMediaPresentationStyle {
    case window
    case inWindowLightbox
}

struct OrbitMacMediaPreviewSheetView: View {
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

    // Image state (progressive preview -> full resolution + animated GIF/WebP + interactive pinch/pan/scroll zoom)
    @State private var progressivePreviewImage: NSImage?
    @State private var loadedImage: NSImage?
    @State private var isLoadedImageAnimated: Bool = false
    @State private var isUpgradingFullRes: Bool = false
    @State private var imageZoom: CGFloat = 1.0
    @State private var gestureMagnification: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragDelta: CGSize = .zero
    @State private var lastViewportSize: CGSize = .zero
    @State private var lastFitSize: CGSize = .zero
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
                // Absorb interior taps so clicking padding inside the Audio/Video/PDF card never triggers backdrop close!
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
    private func renderedImageSurface(image: NSImage, fitSize: CGSize) -> some View {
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

        ZStack {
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

                        renderedImageSurface(image: displayImage, fitSize: fitSize)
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
                            .gesture(imageMagnificationGesture(viewportSize: proxy.size, fitSize: fitSize))
                            .simultaneousGesture(imagePanGesture(viewportSize: proxy.size, fitSize: fitSize))
                            .onTapGesture(count: 2) {
                                toggleDoubleClickZoom()
                            }
                            .onTapGesture {
                                // Swallow single tap directly on image so only backdrop taps dismiss.
                            }

                        OrbitMediaScrollPanCaptureView(isZoomed: effectiveZoom > 1.01) { delta in
                            applyScrollWheelPan(delta: delta, viewportSize: proxy.size, fitSize: fitSize)
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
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

            if item.inMemoryImageData == nil {
                Button(action: onOpenExternal) {
                    Image(systemName: "arrow.up.right.square")
                }
                .buttonStyle(.borderless)
                .help(OrbitL10n.tr("Open Externally"))
            }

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

        if (loadedImage ?? progressivePreviewImage) != nil {
            Button {
                copyActiveImageToPasteboard()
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
                        renderedImageSurface(image: displayImage, fitSize: fitSize)
                            .scaleEffect(effectiveZoom)
                            .offset(effectivePan)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .contentShape(Rectangle())
                            .gesture(imageMagnificationGesture(viewportSize: proxy.size, fitSize: fitSize))
                            .simultaneousGesture(imagePanGesture(viewportSize: proxy.size, fitSize: fitSize))
                            .onTapGesture(count: 2) {
                                toggleDoubleClickZoom()
                            }

                        OrbitMediaScrollPanCaptureView(isZoomed: effectiveZoom > 1.01) { delta in
                            applyScrollWheelPan(delta: delta, viewportSize: proxy.size, fitSize: fitSize)
                        }
                        .allowsHitTesting(false)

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
                if activeItem.inMemoryImageData == nil {
                    Button(OrbitL10n.tr("Open Externally"), action: onOpenExternal)
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
    }

    // MARK: - Clamped Zoom, Drag Pan, Trackpad Scroll Pan & Key Commands

    private static func clampedPan(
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

    private func updateCachedGeometry(viewportSize: CGSize, fitSize: CGSize) {
        if lastViewportSize != viewportSize {
            lastViewportSize = viewportSize
        }
        if lastFitSize != fitSize {
            lastFitSize = fitSize
        }
        if imageZoom > 1.01 {
            let reclamped = Self.clampedPan(
                panOffset,
                zoom: imageZoom,
                viewportSize: viewportSize,
                fitSize: fitSize
            )
            if reclamped != panOffset {
                panOffset = reclamped
            }
        }
    }

    private func applyScrollWheelPan(delta: CGSize, viewportSize: CGSize, fitSize: CGSize) {
        guard effectiveZoom > 1.01 else { return }
        let proposed = CGSize(
            width: panOffset.width + delta.width,
            height: panOffset.height + delta.height
        )
        panOffset = Self.clampedPan(
            proposed,
            zoom: effectiveZoom,
            viewportSize: viewportSize,
            fitSize: fitSize
        )
    }

    private func imageMagnificationGesture(viewportSize: CGSize, fitSize: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                gestureMagnification = value
            }
            .onEnded { value in
                let previousZoom = imageZoom
                let next = min(Self.maxZoom, max(Self.minZoom, imageZoom * value))
                imageZoom = next
                gestureMagnification = 1.0
                if next <= 1.01 {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        panOffset = .zero
                        dragDelta = .zero
                    }
                } else if next < previousZoom {
                    let reclamped = Self.clampedPan(
                        panOffset,
                        zoom: next,
                        viewportSize: viewportSize,
                        fitSize: fitSize
                    )
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        panOffset = reclamped
                        dragDelta = .zero
                    }
                }
            }
    }

    private func imagePanGesture(viewportSize: CGSize, fitSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard effectiveZoom > 1.01 else {
                    dragDelta = .zero
                    return
                }
                let clampedTotal = Self.clampedPan(
                    CGSize(
                        width: panOffset.width + value.translation.width,
                        height: panOffset.height + value.translation.height
                    ),
                    zoom: effectiveZoom,
                    viewportSize: viewportSize,
                    fitSize: fitSize
                )
                dragDelta = CGSize(
                    width: clampedTotal.width - panOffset.width,
                    height: clampedTotal.height - panOffset.height
                )
            }
            .onEnded { value in
                guard effectiveZoom > 1.01 else {
                    panOffset = .zero
                    dragDelta = .zero
                    return
                }
                panOffset = Self.clampedPan(
                    CGSize(
                        width: panOffset.width + value.translation.width,
                        height: panOffset.height + value.translation.height
                    ),
                    zoom: imageZoom,
                    viewportSize: viewportSize,
                    fitSize: fitSize
                )
                dragDelta = .zero
            }
    }

    private func adjustZoom(by delta: CGFloat) {
        setZoom(imageZoom + delta)
    }

    private func setZoom(_ target: CGFloat) {
        let previousZoom = imageZoom
        let clamped = min(Self.maxZoom, max(Self.minZoom, target))
        let reclampedPan: CGSize = {
            if clamped <= 1.01 {
                return .zero
            }
            if clamped < previousZoom {
                return Self.clampedPan(
                    panOffset,
                    zoom: clamped,
                    viewportSize: lastViewportSize,
                    fitSize: lastFitSize
                )
            }
            return panOffset
        }()
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            imageZoom = clamped
            gestureMagnification = 1.0
            panOffset = reclampedPan
            dragDelta = .zero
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

    // MARK: - Progressive Off-Main Asset Loading (Animated GIF/WebP + Zero-Copy Local PDFs)

    private struct DecodedImagePayload: @unchecked Sendable {
        let image: NSImage
        let isAnimated: Bool
    }

    private func loadMediaAsset(for item: OrbitMacMediaPreviewItem) async {
        loadError = nil
        progressivePreviewImage = nil
        loadedImage = nil
        isLoadedImageAnimated = false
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
                let decodedPayload: DecodedImagePayload? = try? await Self.runCancellableDetached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return Self.decodeFullImagePayload(from: inlineBytes)
                }
                guard !Task.isCancelled else { return }
                if let decodedPayload {
                    loadedImage = decodedPayload.image
                    isLoadedImageAnimated = decodedPayload.isAnimated
                } else {
                    loadError = OrbitL10n.tr("Invalid image data")
                }
                return
            }

            let fastPreviewURL = item.previewURL ?? OrbitMacMediaURLHelper.imagePreviewURL(from: resolvedURL, maxEdge: 1280, quality: 82)
            if let fastPreviewURL, fastPreviewURL != resolvedURL {
                async let fullTask: DecodedImagePayload? = Self.fetchAndDecodeImagePayload(url: resolvedURL, maxBytes: maxBytes)
                if let previewPayload = try? await Self.fetchAndDecodeImagePayload(url: fastPreviewURL, maxBytes: 16 * 1024 * 1024),
                   !Task.isCancelled {
                    progressivePreviewImage = previewPayload.image
                    isLoading = false
                    isUpgradingFullRes = true
                }
                do {
                    if let fullPayload = try await fullTask, !Task.isCancelled {
                        loadedImage = fullPayload.image
                        isLoadedImageAnimated = fullPayload.isAnimated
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
                let decodedPayload = try await Self.fetchAndDecodeImagePayload(url: resolvedURL, maxBytes: maxBytes)
                guard !Task.isCancelled else { return }
                if let decodedPayload {
                    loadedImage = decodedPayload.image
                    isLoadedImageAnimated = decodedPayload.isAnimated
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

        // PDF load: open local `file://` (or local-host workspace) PDFs directly via `PDFDocument(url:)`
        // so CoreGraphics memory-maps pages on demand without copying 50 MB of Data into heap RAM!
        let isLocalHost: Bool = {
            if resolvedURL.isFileURL { return true }
            if let store = (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore {
                if let hostId = item.hostId, !hostId.isEmpty {
                    return store.isHostLocal(hostId)
                }
                return store.isActiveHostLocal
            }
            return item.hostId == nil
        }()

        do {
            let decodedBox: OrbitMediaSendableTransferBox<PDFDocument?>
            if resolvedURL.isFileURL {
                decodedBox = try await Self.runCancellableDetached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return OrbitMediaSendableTransferBox(value: PDFDocument(url: resolvedURL))
                }
            } else if let directLocalURL = await Self.resolveLocalPDFURLOffMain(for: item, isLocalHost: isLocalHost) {
                decodedBox = try await Self.runCancellableDetached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return OrbitMediaSendableTransferBox(value: PDFDocument(url: directLocalURL))
                }
            } else {
                let data = try await Self.fetchData(url: resolvedURL, maxBytes: maxBytes)
                guard !Task.isCancelled else { return }
                decodedBox = try await Self.runCancellableDetached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return OrbitMediaSendableTransferBox(value: PDFDocument(data: data))
                }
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

    private static func resolveLocalPDFURLOffMain(
        for item: OrbitMacMediaPreviewItem,
        isLocalHost: Bool
    ) async -> URL? {
        guard isLocalHost else { return nil }
        return try? await runCancellableDetached(priority: .userInitiated) {
            OrbitMacMediaURLHelper.resolveLocalWorkspaceFileURL(for: item, isLocalHost: true)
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

    private static func fetchAndDecodeImagePayload(url: URL, maxBytes: Int) async throws -> DecodedImagePayload? {
        let data = try await fetchData(url: url, maxBytes: maxBytes)
        try Task.checkCancellation()
        return try await runCancellableDetached(priority: .userInitiated) {
            try Task.checkCancellation()
            return decodeFullImagePayload(from: data)
        }
    }

    /// Preserves multi-frame `NSImage(data:)` for animated GIFs/WebPs/APNGs (`CGImageSourceGetCount > 1`)
    /// while eagerly decoding single-frame images with EXIF orientation applied off-main.
    private nonisolated static func decodeFullImagePayload(from data: Data) -> DecodedImagePayload? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           CGImageSourceGetCount(source) > 1,
           let animatedImage = NSImage(data: data) {
            return DecodedImagePayload(image: animatedImage, isAnimated: true)
        }
        if let decodedCG = eagerlyDecodeCGImage(from: data) {
            let staticImage = NSImage(
                cgImage: decodedCG,
                size: NSSize(width: decodedCG.width, height: decodedCG.height)
            )
            return DecodedImagePayload(image: staticImage, isAnimated: false)
        }
        if let fallbackImage = NSImage(data: data) {
            return DecodedImagePayload(image: fallbackImage, isAnimated: false)
        }
        return nil
    }

    static func runCancellableDetached<T: Sendable>(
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

    nonisolated static func eagerlyDecodeCGImage(from data: Data, maxThumbnailPixels: Int? = nil) -> CGImage? {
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
