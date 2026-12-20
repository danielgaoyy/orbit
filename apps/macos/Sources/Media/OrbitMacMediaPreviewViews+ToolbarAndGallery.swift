import AppKit
import AVFoundation
import AVKit
import Foundation
import PDFKit
import SwiftUI

// MARK: - Leaf Cite Timestamp Button (Reads Only Leaf OrbitMediaPlaybackClock)

private struct OrbitMediaCiteTimestampButton: View {
    let clock: OrbitMediaPlaybackClock
    let activePlayer: AVPlayer?
    let justCited: Bool
    let palette: OrbitPalette
    let onCite: (Double) -> Void

    var body: some View {
        let stamp = OrbitMacMediaURLHelper.formatDuration(Double(clock.displayedWholeSeconds))
        Button {
            onCite(clock.currentExactSeconds(fallbackPlayer: activePlayer))
        } label: {
            Label(
                justCited ? OrbitL10n.tr("Cited") : "Cite [\(stamp)]",
                systemImage: justCited ? "checkmark" : "quote.opening"
            )
            .font(.system(size: 12, weight: .medium, design: .monospaced).monospacedDigit())
            .foregroundStyle(justCited ? palette.added : palette.fgPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(palette.subtleFill, in: Capsule())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .help(OrbitL10n.tr("Cite current timestamp in Composer"))
    }
}

// MARK: - Media Preview Toolbar, Window-Mode Body & Gallery Filmstrip

extension OrbitMacMediaPreviewSheetView {
    // MARK: - Header Toolbar

    @ViewBuilder
    func toolbarHeader(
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
                            .font(.system(size: 10, weight: .semibold))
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
                            .font(.system(size: 10, weight: .semibold))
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
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .help(OrbitL10n.tr("Open in Side Panel"))
            }

            Button(action: onSaveAs) {
                Label(OrbitL10n.tr("Save…"), systemImage: "square.and.arrow.down")
                    .font(.system(size: 12))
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
                .font(.system(size: 12))
                .foregroundStyle(copiedImage ? palette.added : palette.fgSecondary)
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func pdfToolbarControls(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        HStack(spacing: 4) {
            Button {
                prevPdfPageNonce &+= 1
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
                nextPdfPageNonce &+= 1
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
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(justCited ? palette.added : palette.fgPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(palette.subtleFill, in: Capsule())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
        .help(OrbitL10n.fmt("Cite page %d in Composer", currentPdfPage))
    }

    @ViewBuilder
    private func avToolbarControls(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        if supportsStreamQualityToggle {
            HStack(spacing: 2) {
                streamQualityPill(title: OrbitL10n.tr("media.streamFast", defaultValue: "Fast"), isSelected: useFastStream, palette: palette) {
                    toggleStreamQuality(fast: true, item: item)
                }
                streamQualityPill(title: OrbitL10n.tr("Original"), isSelected: !useFastStream, palette: palette) {
                    toggleStreamQuality(fast: false, item: item)
                }
            }
            .padding(2)
            .background(palette.subtleFill, in: Capsule())
        }

        OrbitMediaCiteTimestampButton(
            clock: playbackClock,
            activePlayer: activePlayer,
            justCited: justCited,
            palette: palette
        ) { citedSeconds in
            onCiteTimestamp(item.sourcePathOrUrl, citedSeconds)
            justCited = true
            scheduleFeedbackReset { justCited = false }
        }
    }

    private func streamQualityPill(
        title: String,
        isSelected: Bool,
        palette: OrbitPalette,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(isSelected ? palette.elevated : Color.clear, in: Capsule())
        }
        .buttonStyle(OrbitMacTactilePlainButtonStyle())
        .orbitPointingHandCursor()
    }

    // MARK: - Window-Mode Media Body & Gallery Chrome

    @ViewBuilder
    func mediaBody(item: OrbitMacMediaPreviewItem, palette: OrbitPalette) -> some View {
        switch item.modality {
        case .image:
            let displayImage = loadedImage ?? progressivePreviewImage
            if let displayImage {
                GeometryReader { proxy in
                    let fitSize = OrbitMacMediaPreviewGeometry.fittedSize(
                        imageSize: displayImage.size,
                        in: proxy.size,
                        padding: 28
                    )
                    ZStack(alignment: .topTrailing) {
                        renderedImageSurface(image: displayImage, fitSize: fitSize)
                            .scaleEffect(effectiveZoom)
                            .offset(effectivePan)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                            .allowsHitTesting(false)

                        OrbitMediaScrollPanCaptureView(isZoomed: effectiveZoom > 1.01) { delta in
                            applyScrollWheelPan(delta: delta, viewportSize: proxy.size, fitSize: fitSize)
                        }
                        .allowsHitTesting(false)

                        if isUpgradingFullRes {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text(OrbitL10n.tr("HD…"))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .orbitLiquidGlassSurface(cornerRadius: 10)
                            .padding(14)
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .contentShape(Rectangle())
                    .clipped()
                    .gesture(imageMagnificationGesture(viewportSize: proxy.size, fitSize: fitSize))
                    .simultaneousGesture(
                        imagePanGesture(
                            viewportSize: proxy.size,
                            fitSize: fitSize,
                            verticalBias: 0
                        )
                    )
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2).onEnded { value in
                            let imageRect = liveTransformedImageRect(
                                viewportSize: proxy.size,
                                fitSize: fitSize,
                                verticalBias: 0
                            )
                            if imageRect.contains(value.location) {
                                toggleDoubleClickZoom()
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
                    prevPageNonce: prevPdfPageNonce,
                    nextPageNonce: nextPdfPageNonce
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
                    .font(.system(size: 15, weight: .semibold))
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

    @ViewBuilder
    func galleryEdgeArrows(palette: OrbitPalette) -> some View {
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
    func galleryFilmstrip(palette: OrbitPalette, isFloatingLightbox: Bool = false) -> some View {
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
                                            isSelected ? (isFloatingLightbox ? Color.white.opacity(0.92) : palette.primary) : palette.hairline,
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

    func errorPlaceholder(palette: OrbitPalette) -> some View {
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
}
