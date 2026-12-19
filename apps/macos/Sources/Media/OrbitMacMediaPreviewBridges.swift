import AppKit
import AVFoundation
import AVKit
import Foundation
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
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            installMonitorIfNeeded()
        } else {
            removeMonitor()
        }
    }

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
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

    private func removeMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    deinit {
        if let monitor {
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

// MARK: - Filmstrip Thumbnail, PDFKit & AVKit Bridges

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
                let data: Data
                if let inlineBytes = item.inMemoryImageData, !inlineBytes.isEmpty {
                    data = inlineBytes
                } else {
                    let targetURL = item.previewURL
                        ?? OrbitMacMediaURLHelper.imagePreviewURL(from: item.resolvedURL, maxEdge: 160, quality: 75)
                        ?? item.resolvedURL
                    if targetURL.isFileURL {
                        data = try await OrbitMacMediaPreviewSheetView.runCancellableDetached(priority: .utility) {
                            try Data(contentsOf: targetURL, options: [.mappedIfSafe])
                        }
                    } else {
                        data = try await OrbitBoundedHTTPDataFetcher.fetch(url: targetURL, maxBytes: 8 * 1024 * 1024)
                    }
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

struct OrbitPDFPageNavCommand: Equatable {
    enum Direction: Equatable {
        case previous
        case next
    }
    let id: UUID = UUID()
    let direction: Direction
}

struct OrbitPDFKitView: NSViewRepresentable {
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
