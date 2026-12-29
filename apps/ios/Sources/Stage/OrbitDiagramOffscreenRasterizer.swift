import OrbitAppleCore
import OrbitAppleDesign
import SwiftUI
import UIKit

// MARK: - Zero-WebView Native CoreGraphics + OVDL Vector SVG Rasterizer (RFC §4.3)

/// Pure CoreGraphics + CoreText + `OVDL` v1 vector SVG rasterizer for iOS / iPadOS / iPhone Duo.
/// Eliminates offscreen `WKWebView` instantiation completely (saving 60–120 MB RSS and preventing
/// CA scroll-commit hitches during 120Hz ProMotion scrolling) while deferring disk-cache commits
/// until `UIScrollView` leaves `.tracking` mode.
@MainActor
final class OrbitDiagramOffscreenRasterizer {
    static let shared = OrbitDiagramOffscreenRasterizer()

    private struct PendingJob {
        let hashKey: String
        let render: FfiRenderDiagramView
        let svg: String
        let width: CGFloat
        let height: CGFloat
        let isDark: Bool
        var continuations: [UUID: CheckedContinuation<UIImage?, Never>]
    }

    private var queue: [PendingJob] = []
    private var activeJob: PendingJob?
    private var activeRenderTask: Task<Void, Never>?
    private var isStageScrolling: Bool = false
    private var hasDeferredPump: Bool = false

    private init() {}

    func setStageScrolling(_ scrolling: Bool) {
        guard isStageScrolling != scrolling else { return }
        isStageScrolling = scrolling
        if !scrolling {
            schedulePumpWhenIdle()
        }
    }

    private var shouldDeferForScroll: Bool {
        isStageScrolling || RunLoop.current.currentMode == .tracking
    }

    private func schedulePumpWhenIdle() {
        guard activeJob == nil, !queue.isEmpty else { return }
        guard !hasDeferredPump else { return }
        hasDeferredPump = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hasDeferredPump = false
                guard !self.isStageScrolling else { return }
                self.pumpNextIfIdle()
            }
        }
    }

    func rasterize(
        hashKey: String,
        render: FfiRenderDiagramView,
        width: CGFloat,
        height: CGFloat,
        isDark: Bool
    ) async -> UIImage? {
        if let cached = OrbitDiagramDiskCache.shared.cachedImageInMemory(hashKey: hashKey) {
            return cached
        }
        guard let svg = render.svg, !svg.isEmpty else { return nil }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                if activeJob?.hashKey == hashKey {
                    activeJob?.continuations[id] = continuation
                } else if let index = queue.firstIndex(where: { $0.hashKey == hashKey }) {
                    queue[index].continuations[id] = continuation
                } else {
                    queue.append(PendingJob(
                        hashKey: hashKey,
                        render: render,
                        svg: svg,
                        width: width,
                        height: height,
                        isDark: isDark,
                        continuations: [id: continuation]
                    ))
                    if shouldDeferForScroll {
                        schedulePumpWhenIdle()
                    } else {
                        pumpNextIfIdle()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(id, hashKey: hashKey) }
        }
    }

    private func cancelWaiter(_ id: UUID, hashKey: String) {
        if activeJob?.hashKey == hashKey {
            activeJob?.continuations.removeValue(forKey: id)?.resume(returning: nil)
            if activeJob?.continuations.isEmpty == true {
                activeRenderTask?.cancel()
                finishActiveJob(image: nil)
            }
        } else if let index = queue.firstIndex(where: { $0.hashKey == hashKey }) {
            queue[index].continuations.removeValue(forKey: id)?.resume(returning: nil)
            if queue[index].continuations.isEmpty { queue.remove(at: index) }
        }
    }

    func teardownIfIdle() {
        // Zero persistent WebView instances exist in Native v3 OVDL mode.
    }

    func teardownOnMemoryWarning() {
        activeRenderTask?.cancel()
        activeRenderTask = nil
        if let current = activeJob {
            activeJob = nil
            for cont in current.continuations.values {
                cont.resume(returning: nil)
            }
        }
        let dropped = queue
        queue.removeAll()
        for job in dropped {
            for cont in job.continuations.values {
                cont.resume(returning: nil)
            }
        }
    }

    private func pumpNextIfIdle() {
        guard activeJob == nil, !queue.isEmpty else { return }
        if shouldDeferForScroll {
            schedulePumpWhenIdle()
            return
        }

        let job = queue.removeFirst()
        activeJob = job
        let safeW = max(120, min(1400, ceil(job.width)))
        let safeH = max(72, min(1200, ceil(job.height)))
        let targetHash = job.hashKey
        let rawSvg = job.svg
        let dark = job.isDark

        activeRenderTask?.cancel()
        activeRenderTask = Task { @MainActor [weak self] in
            let renderedBmp = await Task.detached(priority: .userInitiated) { () -> OrbitVectorDisplayListRenderer.RenderedVectorBitmap? in
                guard !Task.isCancelled else { return nil }
                return OrbitVectorDisplayListRenderer.renderSVGToBitmap(
                    rawSvg,
                    isDark: dark,
                    maxLogicalSize: CGSize(width: safeW, height: safeH),
                    scale: 3.0
                )
            }.value
            guard !Task.isCancelled, let self, self.activeJob?.hashKey == targetHash else { return }
            let renderedImage = renderedBmp.map {
                UIImage(cgImage: $0.cgImage, scale: $0.backingScale, orientation: .up)
            }
            self.finishActiveJob(image: renderedImage)
        }
    }

    private func finishActiveJob(image: UIImage?) {
        activeRenderTask = nil
        guard let job = activeJob else { return }
        activeJob = nil
        if let image {
            OrbitDiagramDiskCache.shared.storeRasterizedImage(
                image,
                hashKey: job.hashKey,
                width: job.render.width,
                height: job.render.height,
                label: job.render.diagramTypeLabel
            )
        }
        if shouldDeferForScroll {
            schedulePumpWhenIdle()
        } else {
            pumpNextIfIdle()
        }
        for continuation in job.continuations.values {
            continuation.resume(returning: image)
        }
    }
}
