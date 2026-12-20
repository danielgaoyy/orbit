import AppKit
import AVFoundation
import Foundation
import ImageIO
import PDFKit
import SwiftUI

// MARK: - Media Preview: Full-Viewport Zoom/Pan Gestures, AVPlayer Stream Quality & Bounded Off-Main Asset Decoding

extension OrbitMacMediaPreviewSheetView {
    // MARK: - Clamped Zoom, Drag Pan, Trackpad Scroll Pan & Key Commands

    func liveTransformedImageRect(
        viewportSize: CGSize,
        fitSize: CGSize,
        verticalBias: CGFloat
    ) -> CGRect {
        OrbitMacMediaPreviewGeometry.transformedImageRect(
            viewportSize: viewportSize,
            fitSize: fitSize,
            zoom: effectiveZoom,
            pan: effectivePan,
            verticalBias: verticalBias
        )
    }

    func copyActiveImageToPasteboard() {
        guard let copySource = loadedImage ?? progressivePreviewImage else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([copySource])
        copiedImage = true
        scheduleFeedbackReset { copiedImage = false }
    }

    func updateCachedGeometry(viewportSize: CGSize, fitSize: CGSize) {
        if lastViewportSize != viewportSize {
            lastViewportSize = viewportSize
        }
        if lastFitSize != fitSize {
            lastFitSize = fitSize
        }
        if imageZoom > 1.01 {
            let reclamped = OrbitMacMediaPreviewGeometry.clampedPan(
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

    func applyScrollWheelPan(delta: CGSize, viewportSize: CGSize, fitSize: CGSize) {
        guard effectiveZoom > 1.01 else { return }
        let proposed = CGSize(
            width: panOffset.width + delta.width,
            height: panOffset.height + delta.height
        )
        panOffset = OrbitMacMediaPreviewGeometry.clampedPan(
            proposed,
            zoom: effectiveZoom,
            viewportSize: viewportSize,
            fitSize: fitSize
        )
    }

    func imageMagnificationGesture(viewportSize: CGSize, fitSize: CGSize) -> some Gesture {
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
                    let reclamped = OrbitMacMediaPreviewGeometry.clampedPan(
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

    func imagePanGesture(
        viewportSize: CGSize,
        fitSize: CGSize,
        verticalBias: CGFloat
    ) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                if isPanDragInsideImage == nil {
                    let startRect = OrbitMacMediaPreviewGeometry.transformedImageRect(
                        viewportSize: viewportSize,
                        fitSize: fitSize,
                        zoom: effectiveZoom,
                        pan: panOffset,
                        verticalBias: verticalBias
                    )
                    isPanDragInsideImage = (effectiveZoom > 1.01) && startRect.contains(value.startLocation)
                }
                guard isPanDragInsideImage == true, effectiveZoom > 1.01 else {
                    dragDelta = .zero
                    return
                }
                let clampedTotal = OrbitMacMediaPreviewGeometry.clampedPan(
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
                let wasPanningImage = (isPanDragInsideImage == true)
                isPanDragInsideImage = nil
                guard wasPanningImage, effectiveZoom > 1.01 else {
                    dragDelta = .zero
                    return
                }
                panOffset = OrbitMacMediaPreviewGeometry.clampedPan(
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

    func adjustZoom(by delta: CGFloat) {
        setZoom(imageZoom + delta)
    }

    func setZoom(_ target: CGFloat) {
        let previousZoom = imageZoom
        let clamped = min(Self.maxZoom, max(Self.minZoom, target))
        let reclampedPan: CGSize = {
            if clamped <= 1.01 {
                return .zero
            }
            if clamped < previousZoom {
                return OrbitMacMediaPreviewGeometry.clampedPan(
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
            isPanDragInsideImage = nil
        }
    }

    func toggleDoubleClickZoom() {
        if abs(imageZoom - 1.0) > 0.05 || panOffset != .zero {
            resetImageTransform(animated: true)
        } else {
            setZoom(2.0)
        }
    }

    func resetImageTransform(animated: Bool) {
        let reset = {
            imageZoom = 1.0
            gestureMagnification = 1.0
            panOffset = .zero
            dragDelta = .zero
            isPanDragInsideImage = nil
        }
        if animated {
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                reset()
            }
        } else {
            reset()
        }
    }

    func stepGallery(by delta: Int) {
        let count = state.gallery.count
        guard count > 1 else { return }
        let next = min(max(0, state.currentIndex + delta), count - 1)
        guard next != state.currentIndex else { return }
        state.currentIndex = next
    }

    func handleKeyCommand(_ command: OrbitMacMediaPreviewControllerState.KeyCommand) {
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

    // MARK: - AVPlayer Stream Quality & Visibility-Gated Leaf Clock

    func reconfigureMediaPlayerIfNeeded(for item: OrbitMacMediaPreviewItem) {
        detachPlayerObservers()
        playbackClock.reset()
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

    func toggleStreamQuality(fast: Bool, item: OrbitMacMediaPreviewItem) {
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

    func attachPlayerObservers(to player: AVPlayer) {
        statusObservation?.invalidate()
        statusObservation = nil
        playbackClock.attach(to: player)
    }

    func detachPlayerObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        playbackClock.detach()
    }

    func scheduleFeedbackReset(_ reset: @escaping @MainActor () -> Void) {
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

    // MARK: - Progressive Off-Main Asset Loading (Bounded 8192px Bitmap Cap + Zero-Copy Local URLs)

    private struct DecodedImagePayload: @unchecked Sendable {
        let image: NSImage
        let isAnimated: Bool
    }

    func loadMediaAsset(for item: OrbitMacMediaPreviewItem) async {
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
                if let previewPayload = try? await Self.fetchAndDecodeImagePayload(
                    url: fastPreviewURL,
                    maxBytes: 16 * 1024 * 1024,
                    maxPixelDimension: 1_920
                ),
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

    private static func fetchAndDecodeImagePayload(
        url: URL,
        maxBytes: Int,
        maxPixelDimension: Int = OrbitMacMediaPreviewSheetView.maxDecodedImagePixelDimension
    ) async throws -> DecodedImagePayload? {
        if url.isFileURL {
            return try await runCancellableDetached(priority: .userInitiated) {
                try Task.checkCancellation()
                let values = try? url.resourceValues(forKeys: [.fileSizeKey])
                if let fileSize = values?.fileSize, fileSize > maxBytes {
                    throw OrbitMediaPreviewLimitError.exceedsLimit
                }
                if let source = CGImageSourceCreateWithURL(
                    url as CFURL,
                    [kCGImageSourceShouldCache: false] as CFDictionary
                ) {
                    if CGImageSourceGetCount(source) > 1 {
                        let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
                        guard bytes.count <= maxBytes else {
                            throw OrbitMediaPreviewLimitError.exceedsLimit
                        }
                        if let animated = NSImage(data: bytes) {
                            return DecodedImagePayload(image: animated, isAnimated: true)
                        }
                    }
                    if let decodedCG = decodeCGImage(from: source, maxThumbnailPixels: maxPixelDimension) {
                        let staticImage = NSImage(
                            cgImage: decodedCG,
                            size: NSSize(width: decodedCG.width, height: decodedCG.height)
                        )
                        return DecodedImagePayload(image: staticImage, isAnimated: false)
                    }
                }
                let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
                guard bytes.count <= maxBytes else {
                    throw OrbitMediaPreviewLimitError.exceedsLimit
                }
                return decodeFullImagePayload(from: bytes, maxPixelDimension: maxPixelDimension)
            }
        }

        let data = try await fetchData(url: url, maxBytes: maxBytes)
        try Task.checkCancellation()
        return try await runCancellableDetached(priority: .userInitiated) {
            try Task.checkCancellation()
            return decodeFullImagePayload(from: data, maxPixelDimension: maxPixelDimension)
        }
    }

    /// Preserves multi-frame `NSImage(data:)` for animated GIFs/WebPs/APNGs (`CGImageSourceGetCount > 1`)
    /// while eagerly decoding single-frame images with EXIF orientation applied and dimensions capped at
    /// `maxDecodedImagePixelDimension` (8192px) so huge `12000×8000` PNGs never allocate 384 MB RGBA buffers.
    private nonisolated static func decodeFullImagePayload(
        from data: Data,
        maxPixelDimension: Int = OrbitMacMediaPreviewSheetView.maxDecodedImagePixelDimension
    ) -> DecodedImagePayload? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            return NSImage(data: data).map { DecodedImagePayload(image: $0, isAnimated: false) }
        }
        if CGImageSourceGetCount(source) > 1,
           let animatedImage = NSImage(data: data) {
            return DecodedImagePayload(image: animatedImage, isAnimated: true)
        }
        if let decodedCG = decodeCGImage(from: source, maxThumbnailPixels: maxPixelDimension) {
            let staticImage = NSImage(
                cgImage: decodedCG,
                size: NSSize(width: decodedCG.width, height: decodedCG.height)
            )
            return DecodedImagePayload(image: staticImage, isAnimated: false)
        }
        // Fallback to AppKit NSImage(data:) strictly for formats ImageIO couldn't rasterize (e.g. vector SVG)
        // when pixel dimensions do not exceed the safety cap.
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let ph = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        if max(pw, ph) <= maxPixelDimension, let fallbackImage = NSImage(data: data) {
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

    nonisolated static func eagerlyDecodeCGImage(
        from data: Data,
        maxThumbnailPixels: Int? = OrbitMacMediaPreviewSheetView.maxDecodedImagePixelDimension
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            return nil
        }
        return decodeCGImage(from: source, maxThumbnailPixels: maxThumbnailPixels)
    }

    nonisolated static func eagerlyDecodeCGImage(
        at fileURL: URL,
        maxThumbnailPixels: Int? = OrbitMacMediaPreviewSheetView.maxDecodedImagePixelDimension
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(
            fileURL as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            return nil
        }
        return decodeCGImage(from: source, maxThumbnailPixels: maxThumbnailPixels)
    }

    private nonisolated static func decodeCGImage(
        from source: CGImageSource,
        maxThumbnailPixels: Int?
    ) -> CGImage? {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        let pw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let ph = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let nativeMaxDim = max(pw, ph)

        if let maxThumb = maxThumbnailPixels, maxThumb > 0 {
            if nativeMaxDim == 0 || nativeMaxDim > maxThumb || orientation != 1 {
                let targetMax = nativeMaxDim > 0 ? min(maxThumb, nativeMaxDim) : maxThumb
                let thumbOpts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: targetMax,
                    kCGImageSourceShouldCache: true,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) {
                    return thumb
                }
            }
        } else if orientation != 1 && nativeMaxDim > 0 {
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: nativeMaxDim,
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) {
                return oriented
            }
        }

        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
    }
}
