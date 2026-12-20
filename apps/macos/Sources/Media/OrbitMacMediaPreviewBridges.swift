import AppKit
import AVFoundation
import AVKit
import Foundation
import ImageIO
import PDFKit
import SwiftUI

// MARK: - Animated Multi-Frame NSImageView & Two-Finger Trackpad Scroll-Pan Bridge

struct OrbitAnimatedNSImageView: NSViewRepresentable {
    let image: NSImage
    let animates: Bool

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.imageAlignment = .alignCenter
        view.animates = animates
        view.isEditable = false
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.image = image
        return view
    }

    func updateNSView(_ nsView: NSImageView, context: Context) {
        if nsView.image !== image {
            nsView.image = image
        }
        if nsView.animates != animates {
            nsView.animates = animates
        }
    }
}

final class OrbitScrollPanMonitorNSView: NSView {
    var isZoomed: Bool = false
    var onScrollPan: ((CGSize) -> Void)?
    private let monitorHolder = OrbitEventMonitorHolder()

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            monitorHolder.invalidate()
        }
    }

    private func installMonitorIfNeeded() {
        guard !monitorHolder.isActive else { return }
        monitorHolder.installLocal(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  self.isZoomed,
                  let win = self.window,
                  event.window === win else {
                return event
            }
            let localPt = self.convert(event.locationInWindow, from: nil)
            guard self.bounds.contains(localPt) else { return event }
            // Leave Command/Option/Control-scroll untouched.
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            guard mods.isEmpty else { return event }

            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 10.0
            let dx = event.scrollingDeltaX * scale
            let dy = event.scrollingDeltaY * scale
            if abs(dx) > 0.01 || abs(dy) > 0.01 {
                self.onScrollPan?(CGSize(width: dx, height: dy))
            }
            return nil
        }
    }
}

struct OrbitMediaScrollPanCaptureView: NSViewRepresentable {
    let isZoomed: Bool
    let onScrollPan: (CGSize) -> Void

    func makeNSView(context: Context) -> OrbitScrollPanMonitorNSView {
        let view = OrbitScrollPanMonitorNSView()
        view.isZoomed = isZoomed
        view.onScrollPan = onScrollPan
        return view
    }

    func updateNSView(_ nsView: OrbitScrollPanMonitorNSView, context: Context) {
        nsView.isZoomed = isZoomed
        nsView.onScrollPan = onScrollPan
    }
}

// MARK: - Filmstrip Thumbnail (Zero-Copy `CGImageSourceCreateWithURL` for Local `file://`), PDFKit & AVKit Bridges

struct OrbitGalleryFilmstripThumb: View {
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
            let cacheKey = "\(item.id)::\(item.resolvedURL.absoluteString)"
            if let hit = OrbitMediaThumbnailCache.shared.image(for: cacheKey) {
                thumbImage = hit
                return
            }

            do {
                if let inlineBytes = item.inMemoryImageData, !inlineBytes.isEmpty {
                    let cg = try await OrbitMacMediaPreviewSheetView.runCancellableDetached(priority: .utility) {
                        OrbitMacMediaPreviewSheetView.eagerlyDecodeCGImage(from: inlineBytes, maxThumbnailPixels: 160)
                    }
                    guard !Task.isCancelled else { return }
                    if let cg {
                        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        OrbitMediaThumbnailCache.shared.store(img, for: cacheKey)
                        thumbImage = img
                    }
                    return
                }

                let targetURL = item.previewURL
                    ?? OrbitMacMediaURLHelper.imagePreviewURL(from: item.resolvedURL, maxEdge: 160, quality: 75)
                    ?? item.resolvedURL

                if targetURL.isFileURL {
                    // Zero-copy ImageIO URL source decode (reads header + embedded/downsampled scanlines only).
                    let cg = try await OrbitMacMediaPreviewSheetView.runCancellableDetached(priority: .utility) {
                        try Task.checkCancellation()
                        return OrbitMacMediaPreviewSheetView.eagerlyDecodeCGImage(at: targetURL, maxThumbnailPixels: 160)
                    }
                    guard !Task.isCancelled else { return }
                    if let cg {
                        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                        OrbitMediaThumbnailCache.shared.store(img, for: cacheKey)
                        thumbImage = img
                    }
                    return
                }

                let data = try await OrbitBoundedHTTPDataFetcher.fetch(url: targetURL, maxBytes: 8 * 1024 * 1024)
                guard !Task.isCancelled else { return }
                let cg: CGImage? = try await OrbitMacMediaPreviewSheetView.runCancellableDetached(priority: .utility) {
                    OrbitMacMediaPreviewSheetView.eagerlyDecodeCGImage(from: data, maxThumbnailPixels: 160)
                }
                guard !Task.isCancelled else { return }
                if let cg {
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    OrbitMediaThumbnailCache.shared.store(img, for: cacheKey)
                    thumbImage = img
                } else if let direct = NSImage(data: data) {
                    OrbitMediaThumbnailCache.shared.store(direct, for: cacheKey)
                    thumbImage = direct
                }
            } catch {
                // Fall back cleanly to modality icon placeholder.
            }
        }
    }
}

struct OrbitPDFKitView: NSViewRepresentable {
    let document: PDFDocument
    @Binding var currentPage: Int
    @Binding var pageCount: Int
    let prevPageNonce: UInt64
    let nextPageNonce: UInt64

    func makeCoordinator() -> Coordinator {
        Coordinator(
            parent: self,
            initialPrevNonce: prevPageNonce,
            initialNextNonce: nextPageNonce
        )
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
        if context.coordinator.lastPrevPageNonce != prevPageNonce {
            context.coordinator.lastPrevPageNonce = prevPageNonce
            nsView.goToPreviousPage(nil)
            context.coordinator.syncPageState(from: nsView)
        }
        if context.coordinator.lastNextPageNonce != nextPageNonce {
            context.coordinator.lastNextPageNonce = nextPageNonce
            nsView.goToNextPage(nil)
            context.coordinator.syncPageState(from: nsView)
        }
    }

    static func dismantleNSView(_ nsView: PDFView, coordinator: Coordinator) {
        coordinator.stopObserving()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: OrbitPDFKitView
        var lastPrevPageNonce: UInt64
        var lastNextPageNonce: UInt64
        private let observerHolder = OrbitNotificationObserverHolder()

        init(
            parent: OrbitPDFKitView,
            initialPrevNonce: UInt64,
            initialNextNonce: UInt64
        ) {
            self.parent = parent
            self.lastPrevPageNonce = initialPrevNonce
            self.lastNextPageNonce = initialNextNonce
        }

        func observe(pdfView: PDFView) {
            syncPageState(from: pdfView)
            observerHolder.replaceSingle(
                name: Notification.Name.PDFViewPageChanged,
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
            observerHolder.invalidate()
        }
    }
}

struct OrbitAVPlayerView: NSViewRepresentable {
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
