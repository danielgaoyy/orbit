import AppKit
import Foundation
import ImageIO
import OrbitAppleDesign
import SwiftUI
import WebKit

// MARK: - Diagram Language Classification

public enum OrbitMacDiagramLanguage: String, Equatable, Hashable, Sendable {
    case mermaid
    case d2
    case graphviz
    case plantuml
    case svg

    /// Pure-Swift zero-FFI resolver for `@MainActor` layout/scroll/pacing paths.
    /// Trusts Rust's precomputed `FfiRichBlock.codeBlock.diagramKind` for all Rust-detected
    /// diagrams (including standalone `xml`/`html` SVGs), and falls back only to explicit
    /// language tags (including macOS-only `d2` / `plantuml`) without crossing UniFFI on `@MainActor`.
    public static func resolve(
        rustDiagramKind: String?,
        language: String
    ) -> OrbitMacDiagramLanguage? {
        if let rustKind = rustDiagramKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rustKind.isEmpty {
            switch rustKind {
            case "mermaid": return .mermaid
            case "graphviz": return .graphviz
            case "svg": return .svg
            default: break
            }
        }
        return detectByExplicitLanguageTag(language)
    }

    public static func detectByExplicitLanguageTag(_ language: String) -> OrbitMacDiagramLanguage? {
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lang {
        case "mermaid", "mmd":
            return .mermaid
        case "d2":
            return .d2
        case "dot", "graphviz":
            return .graphviz
        case "plantuml", "puml":
            return .plantuml
        case "svg":
            return .svg
        default:
            return nil
        }
    }

    public static func detect(language: String, source: String) -> OrbitMacDiagramLanguage? {
        if let direct = detectByExplicitLanguageTag(language) {
            return direct
        }
        let lang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lang == "xml" || lang == "html" {
            return detectDiagramKind(language: lang, source: source) == .svg ? .svg : nil
        }
        return nil
    }

    public var ffiKind: FfiDiagramKind? {
        switch self {
        case .mermaid: return .mermaid
        case .graphviz: return .graphviz
        case .svg: return .svg
        case .d2, .plantuml: return nil
        }
    }

    public var displayName: String {
        switch self {
        case .mermaid: return "Mermaid"
        case .d2: return "D2"
        case .graphviz: return "Graphviz"
        case .plantuml: return "PlantUML"
        case .svg: return "SVG"
        }
    }

    public var symbolName: String {
        switch self {
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .d2: return "square.grid.2x2"
        case .graphviz: return "arrow.triangle.branch"
        case .plantuml: return "rectangle.3.group"
        case .svg: return "scribble.variable"
        }
    }
}

// MARK: - Bounded ImageIO-Downsampled Stage Image Cache (48MB Cap + Memory-Pressure Purge)

/// Thread-safe single-release gate so a cancelled cache waiter decrements/cancels an in-flight
/// task at most once even if cancellation races with normal task completion.
final class OrbitCacheWaiterReleaseGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func tryAcquireRelease() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return false }
        released = true
        return true
    }
}

/// Decodes and caches Stage inline images, video posters, and prompt thumbnails off `@MainActor`
/// using `ImageIO` (`CGImageSourceCreateThumbnailAtIndex`) so 4K screenshots never allocate 32MB
/// RGBA bitmaps for a 280pt inline preview or 56pt prompt thumbnail, and scrolling back hits memory in O(1).
@MainActor
final class OrbitStageImageCache {
    static let shared = OrbitStageImageCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 96
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private var inFlight: [String: (token: UUID, task: Task<NSImage?, Never>)] = [:]
    private var inFlightWaiters: [String: Int] = [:]

    private init() {
        OrbitDesignCacheManager.registerPurgeHook("OrbitStageImageCache") {
            Task { @MainActor in
                OrbitStageImageCache.shared.clear()
                OrbitOffscreenWebKitSnapshotter.shared.reclaimResources()
            }
        }
    }

    func cachedImage(for url: URL, maxPixelDimension: Int) -> NSImage? {
        let key = Self.cacheKey(url: url, maxPixelDimension: maxPixelDimension)
        return cache.object(forKey: key as NSString)
    }

    func loadImage(url: URL, maxPixelDimension: Int) async -> NSImage? {
        let key = Self.cacheKey(url: url, maxPixelDimension: maxPixelDimension)
        if let hit = cache.object(forKey: key as NSString) {
            return hit
        }

        let entry: (token: UUID, task: Task<NSImage?, Never>)
        if let existing = inFlight[key] {
            entry = existing
        } else {
            let token = UUID()
            let maxPx = max(64, maxPixelDimension)
            let created = Task.detached(priority: .userInitiated) { () -> (CGImage, Int, CGFloat)? in
                guard !Task.isCancelled else { return nil }
                let data: Data
                if url.isFileURL {
                    guard let fileData = try? Data(contentsOf: url, options: [.mappedIfSafe]) else {
                        return nil
                    }
                    data = fileData
                } else {
                    var req = URLRequest(url: url)
                    req.cachePolicy = .returnCacheDataElseLoad
                    req.timeoutInterval = 20
                    guard let (fetched, response) = try? await URLSession.shared.data(for: req) else {
                        return nil
                    }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        return nil
                    }
                    data = fetched
                }
                guard !Task.isCancelled, !data.isEmpty else { return nil }
                return Self.downsampleImage(data: data, maxPixelDimension: maxPx)
            }
            let wrapped = Task<NSImage?, Never> { @MainActor [weak self] in
                let decoded = await withTaskCancellationHandler {
                    await created.value
                } onCancel: {
                    created.cancel()
                }
                let image: NSImage? = decoded.map { cgImage, _, scaleFactor in
                    let scale = max(1.0, scaleFactor)
                    let logicalSize = NSSize(
                        width: CGFloat(cgImage.width) / scale,
                        height: CGFloat(cgImage.height) / scale
                    )
                    return NSImage(cgImage: cgImage, size: logicalSize)
                }
                guard let self else { return image }
                if !Task.isCancelled, let image, let cost = decoded?.1 {
                    self.cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
                }
                if self.inFlight[key]?.token == token {
                    self.inFlight.removeValue(forKey: key)
                    self.inFlightWaiters.removeValue(forKey: key)
                }
                return image
            }
            let createdEntry = (token: token, task: wrapped)
            inFlight[key] = createdEntry
            entry = createdEntry
        }

        let waiterGuard = OrbitCacheWaiterReleaseGuard()
        inFlightWaiters[key, default: 0] += 1
        return await withTaskCancellationHandler {
            let result = await entry.task.value
            if waiterGuard.tryAcquireRelease(), inFlight[key]?.token == entry.token {
                let remaining = (inFlightWaiters[key] ?? 1) - 1
                if remaining <= 0 {
                    inFlightWaiters.removeValue(forKey: key)
                } else {
                    inFlightWaiters[key] = remaining
                }
            }
            return result
        } onCancel: {
            guard waiterGuard.tryAcquireRelease() else { return }
            Task { @MainActor [weak self] in
                guard let self, self.inFlight[key]?.token == entry.token else { return }
                let remaining = (self.inFlightWaiters[key] ?? 1) - 1
                if remaining <= 0 {
                    self.inFlightWaiters.removeValue(forKey: key)
                    self.inFlight.removeValue(forKey: key)?.task.cancel()
                } else {
                    self.inFlightWaiters[key] = remaining
                }
            }
        }
    }

    func clear() {
        cache.removeAllObjects()
        for entry in inFlight.values {
            entry.task.cancel()
        }
        inFlight.removeAll()
        inFlightWaiters.removeAll()
    }

    private static func cacheKey(url: URL, maxPixelDimension: Int) -> String {
        "\(url.absoluteString)#px\(maxPixelDimension)"
    }

    private nonisolated static func downsampleImage(
        data: Data,
        maxPixelDimension: Int
    ) -> (CGImage, Int, CGFloat)? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpiWidth = (props?[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 0
        let dpiHeight = (props?[kCGImagePropertyDPIHeight] as? NSNumber)?.doubleValue ?? 0
        let scaleFactor: CGFloat = (dpiWidth >= 140.0 || dpiHeight >= 140.0) ? 2.0 : 1.0

        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        let cost = max(1, cgImage.width * cgImage.height * 4)
        return (cgImage, cost, scaleFactor)
    }
}

// MARK: - Pooled Sandboxed Offscreen WebKit Snapshotter (Zero Live WebViews in Scroll Views)

@MainActor
final class OrbitOffscreenWebKitSnapshotter: NSObject, WKNavigationDelegate {
    static let shared = OrbitOffscreenWebKitSnapshotter()

    private static let fixedBackingWidth: CGFloat = 1600
    private static let fixedBackingHeight: CGFloat = 1200
    private static let idleReclaimDelayNs: UInt64 = 45_000_000_000

    struct SnapshotResult {
        let image: NSImage
        let logicalSize: CGSize
    }

    private final class Job {
        let id: UUID
        let html: String
        let maxWidth: CGFloat
        let maxHeight: CGFloat
        let scaleBoost: CGFloat
        var isCancelled: Bool = false
        var continuation: CheckedContinuation<SnapshotResult?, Never>?

        init(
            id: UUID,
            html: String,
            maxWidth: CGFloat,
            maxHeight: CGFloat,
            scaleBoost: CGFloat,
            continuation: CheckedContinuation<SnapshotResult?, Never>
        ) {
            self.id = id
            self.html = html
            self.maxWidth = maxWidth
            self.maxHeight = maxHeight
            self.scaleBoost = scaleBoost
            self.continuation = continuation
        }

        func finish(_ result: SnapshotResult?) {
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(returning: result)
        }
    }

    private var hostWindow: NSWindow?
    private var webView: WKWebView?
    private var queue: [Job] = []
    private var activeJob: Job?
    private var isProcessing: Bool = false
    private var activeLoadContinuation: CheckedContinuation<Bool, Never>?
    private var isInitialLoadInFlight: Bool = false
    private var loadGeneration: UInt64 = 0
    private var activeNavigation: WKNavigation?
    private var activeTimeoutTask: Task<Void, Never>?
    private var activeMeasureAbort: (() -> Void)?
    private var idleReclaimTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    /// Returns `true` when sanitized SVG uses pure geometric/gradient primitives safely supported
    /// by macOS CoreSVG (`NSImage(data:)`) without CSS stylesheets, markers, filters, or rich text layout.
    nonisolated static func canRenderSimpleSVGNatively(_ sanitizedSVG: String) -> Bool {
        let lower = sanitizedSVG.lowercased()
        let disallowedSubstrings = [
            "<style", "class=", "currentcolor", "<filter", "<mask",
            "<marker", "<pattern", "<use", "<text", "<tspan", "<image",
            "<foreignobject", "<switch",
        ]
        for needle in disallowedSubstrings {
            if lower.contains(needle) {
                return false
            }
        }
        return true
    }

    /// Zero-WebKit native CoreSVG rasterizer for simple geometric SVGs (icons, sparklines, badges,
    /// vector shapes), avoiding the 80–150MB offscreen WebKit multiprocess cold-start.
    nonisolated static func tryRenderSimpleSVGNatively(
        _ sanitizedSVG: String,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        scaleBoost: CGFloat = 1.0
    ) -> SnapshotResult? {
        guard canRenderSimpleSVGNatively(sanitizedSVG),
              let data = sanitizedSVG.data(using: .utf8),
              let vectorImage = NSImage(data: data) else {
            return nil
        }
        let natural = vectorImage.size
        guard natural.width.isFinite, natural.height.isFinite,
              natural.width >= 4, natural.height >= 4 else {
            return nil
        }
        let clampedMaxW = min(Self.fixedBackingWidth, max(160, maxWidth))
        let clampedMaxH = min(Self.fixedBackingHeight, max(120, maxHeight))
        let fitScale = min(1.0, min(clampedMaxW / natural.width, clampedMaxH / natural.height))
        let logicalW = max(8, ceil(natural.width * fitScale))
        let logicalH = max(8, ceil(natural.height * fitScale))
        let backingScale = min(4.0, max(2.0, 2.0 * max(1.0, scaleBoost)))
        let pixelW = min(3200, max(1, Int((logicalW * backingScale).rounded())))
        let pixelH = min(3200, max(1, Int((logicalH * backingScale).rounded())))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }
        rep.size = NSSize(width: logicalW, height: logicalH)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            return nil
        }
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        vectorImage.draw(
            in: NSRect(x: 0, y: 0, width: logicalW, height: logicalH),
            from: .zero,
            operation: .copy,
            fraction: 1.0
        )
        ctx.flushGraphics()

        let out = NSImage(size: NSSize(width: logicalW, height: logicalH))
        out.addRepresentation(rep)
        return SnapshotResult(image: out, logicalSize: CGSize(width: logicalW, height: logicalH))
    }

    func snapshotSVG(
        _ rawSVG: String,
        maxWidth: CGFloat = 1200,
        maxHeight: CGFloat = 960,
        isDark: Bool,
        scaleBoost: CGFloat = 1.0
    ) async -> SnapshotResult? {
        let safeSVG: String? = await Task.detached(priority: .userInitiated) {
            Self.sanitizeSVG(rawSVG)
        }.value
        guard !Task.isCancelled, let safeSVG else {
            return nil
        }
        // Native CoreSVG fast path for pure geometric SVGs (zero WebKit process cold-start).
        if Self.canRenderSimpleSVGNatively(safeSVG) {
            let nativeSnap: SnapshotResult? = await Task.detached(priority: .userInitiated) {
                Self.tryRenderSimpleSVGNatively(
                    safeSVG,
                    maxWidth: maxWidth,
                    maxHeight: maxHeight,
                    scaleBoost: scaleBoost
                )
            }.value
            if !Task.isCancelled, let nativeSnap {
                return nativeSnap
            }
        }
        let fg = isDark ? "#F1F2F7" : "#14161D"
        let clampedW = min(Self.fixedBackingWidth, max(160, maxWidth))
        let clampedH = min(Self.fixedBackingHeight, max(120, maxHeight))
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:;">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            background: transparent;
            color: \(fg);
            overflow: hidden;
            -webkit-font-smoothing: antialiased;
          }
          #orbit-measure {
            display: inline-block;
            padding: 8px;
            line-height: 0;
            max-width: \(Int(clampedW))px;
            max-height: \(Int(clampedH))px;
          }
          #orbit-measure > svg {
            display: block;
            max-width: \(Int(clampedW - 16))px;
            height: auto;
          }
        </style>
        </head>
        <body><div id="orbit-measure">\(safeSVG)</div></body>
        </html>
        """
        return await enqueue(
            html: html,
            maxWidth: clampedW,
            maxHeight: clampedH,
            scaleBoost: scaleBoost
        )
    }

    func snapshotMathML(
        _ sanitizedMathML: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool
    ) async -> SnapshotResult? {
        guard !Task.isCancelled else { return nil }
        let fg = isDark ? "#F1F2F7" : "#14161D"
        let padV = isDisplay ? 8 : 2
        let padH = isDisplay ? 10 : 3
        let clampedFont = max(10, min(32, fontSize))
        let maxW: CGFloat = isDisplay ? 1200 : 720
        let maxH: CGFloat = isDisplay ? 480 : 120
        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline';">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            background: transparent;
            color: \(fg);
            overflow: hidden;
            -webkit-font-smoothing: antialiased;
          }
          #orbit-measure {
            display: inline-flex;
            align-items: center;
            justify-content: center;
            padding: \(padV)px \(padH)px;
            max-width: \(Int(maxW))px;
            max-height: \(Int(maxH))px;
            font-size: \(String(format: "%.1f", clampedFont))px;
            line-height: 1.35;
            font-family: "STIX Two Math", "Cambria Math", "Times New Roman", serif;
            color: \(fg);
            white-space: nowrap;
          }
          math {
            color: \(fg);
            font-size: \(String(format: "%.1f", clampedFont))px;
          }
        </style>
        </head>
        <body><div id="orbit-measure">\(sanitizedMathML)</div></body>
        </html>
        """
        return await enqueue(
            html: html,
            maxWidth: maxW,
            maxHeight: maxH,
            scaleBoost: 1.0
        )
    }

    func reclaimResources() {
        idleReclaimTask?.cancel()
        idleReclaimTask = nil
        guard !isProcessing && queue.isEmpty && activeJob == nil else { return }
        tearDownWebView()
    }

    private func tearDownWebView() {
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        hostWindow?.contentView = nil
        hostWindow?.orderOut(nil)
        hostWindow?.close()
        webView = nil
        hostWindow = nil
    }

    private func cancelJob(id: UUID) {
        if let idx = queue.firstIndex(where: { $0.id == id }) {
            let removed = queue.remove(at: idx)
            removed.isCancelled = true
            removed.finish(nil)
            return
        }
        if let active = activeJob, active.id == id {
            active.isCancelled = true
            if activeLoadContinuation != nil {
                webView?.stopLoading()
                finishActiveLoad(navigation: activeNavigation, succeeded: false)
            }
            if let abortMeasure = activeMeasureAbort {
                activeMeasureAbort = nil
                abortMeasure()
            }
        }
    }

    private func enqueue(
        html: String,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        scaleBoost: CGFloat
    ) async -> SnapshotResult? {
        guard !Task.isCancelled else { return nil }
        let jobId = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                idleReclaimTask?.cancel()
                idleReclaimTask = nil
                let job = Job(
                    id: jobId,
                    html: html,
                    maxWidth: maxWidth,
                    maxHeight: maxHeight,
                    scaleBoost: scaleBoost,
                    continuation: continuation
                )
                queue.append(job)
                if !isProcessing {
                    isProcessing = true
                    Task { @MainActor [weak self] in
                        await self?.drainQueue()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelJob(id: jobId)
            }
        }
    }

    private func drainQueue() async {
        while !queue.isEmpty {
            let job = queue.removeFirst()
            if job.isCancelled {
                job.finish(nil)
                continue
            }
            activeJob = job
            let result = await execute(job: job)
            activeJob = nil
            job.finish(job.isCancelled ? nil : result)
        }
        isProcessing = false
        scheduleIdleReclaim()
    }

    private func scheduleIdleReclaim() {
        idleReclaimTask?.cancel()
        idleReclaimTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.idleReclaimDelayNs)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.reclaimResources()
        }
    }

    private func ensureWebView() -> WKWebView {
        if let existing = webView {
            return existing
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.suppressesIncrementalRendering = true

        let frame = NSRect(x: 0, y: 0, width: Self.fixedBackingWidth, height: Self.fixedBackingHeight)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.navigationDelegate = self
        wv.allowsBackForwardNavigationGestures = false
        wv.allowsMagnification = false
        wv.underPageBackgroundColor = .clear
        // Disable macOS WKWebView's default opaque white backing fill so MathML / SVG / Mermaid
        // snapshots preserve true alpha transparency (no white boxes under blue text selection or dark surfaces).
        wv.setValue(false, forKey: "drawsBackground")

        let win = NSWindow(
            contentRect: NSRect(x: -16_000, y: -16_000, width: frame.width, height: frame.height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.alphaValue = 0.004
        win.ignoresMouseEvents = true
        win.canHide = false
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        win.contentView = wv
        win.orderBack(nil)

        hostWindow = win
        webView = wv
        return wv
    }

    private func execute(job: Job) async -> SnapshotResult? {
        guard !job.isCancelled else { return nil }
        let wv = ensureWebView()

        let loaded = await loadHTMLWithTimeout(webView: wv, html: job.html, timeoutSeconds: 4.5)
        guard loaded, !job.isCancelled else { return nil }

        do {
            try await Task.sleep(nanoseconds: 16_000_000)
        } catch {
            return nil
        }
        guard !job.isCancelled else { return nil }

        let measuredSize = await measureBoundingBox(webView: wv)
        guard !job.isCancelled else { return nil }
        let width = min(job.maxWidth, max(8, ceil(measuredSize.width)))
        let height = min(job.maxHeight, max(8, ceil(measuredSize.height)))
        guard width >= 8, height >= 8 else { return nil }

        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(x: 0, y: 0, width: width, height: height)
        snapConfig.afterScreenUpdates = true
        if job.scaleBoost > 1.01 {
            let boostedWidth = min(3200, width * job.scaleBoost)
            snapConfig.snapshotWidth = NSNumber(value: Double(boostedWidth))
        }

        do {
            let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                wv.takeSnapshot(with: snapConfig) { image, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let image {
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(
                            throwing: NSError(
                                domain: "OrbitOffscreenWebKitSnapshotter",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "Empty WebKit snapshot"]
                            )
                        )
                    }
                }
            }
            image.size = NSSize(width: width, height: height)
            return SnapshotResult(image: image, logicalSize: CGSize(width: width, height: height))
        } catch {
            return nil
        }
    }

    private func loadHTMLWithTimeout(
        webView: WKWebView,
        html: String,
        timeoutSeconds: Double
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            activeTimeoutTask?.cancel()
            activeTimeoutTask = nil
            loadGeneration &+= 1
            let generation = loadGeneration
            activeLoadContinuation = continuation
            isInitialLoadInFlight = true
            activeNavigation = webView.loadHTMLString(html, baseURL: nil)

            let nanos = UInt64(max(0.5, timeoutSeconds) * 1_000_000_000)
            activeTimeoutTask = Task { @MainActor [weak self, weak webView] in
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                guard let self,
                      self.loadGeneration == generation,
                      let pending = self.activeLoadContinuation else {
                    return
                }
                self.activeLoadContinuation = nil
                self.activeNavigation = nil
                self.activeTimeoutTask = nil
                self.isInitialLoadInFlight = false
                webView?.stopLoading()
                pending.resume(returning: false)
            }
        }
    }

    @MainActor
    private final class MeasureGate {
        private var continuation: CheckedContinuation<CGSize, Never>?
        var evalTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?

        init(continuation: CheckedContinuation<CGSize, Never>) {
            self.continuation = continuation
        }

        func finish(_ size: CGSize) {
            guard let cont = continuation else { return }
            continuation = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            evalTask?.cancel()
            evalTask = nil
            cont.resume(returning: size)
        }
    }

    private func measureBoundingBox(webView: WKWebView, timeoutSeconds: Double = 2.5) async -> CGSize {
        let script = """
        (() => {
          const el = document.getElementById('orbit-measure');
          if (!el) return [0, 0];
          const r = el.getBoundingClientRect();
          return [Math.ceil(r.width), Math.ceil(r.height)];
        })()
        """
        return await withCheckedContinuation { continuation in
            let gate = MeasureGate(continuation: continuation)
            activeMeasureAbort = { [weak self] in
                self?.activeMeasureAbort = nil
                gate.finish(.zero)
            }
            let nanos = UInt64(max(0.5, timeoutSeconds) * 1_000_000_000)
            gate.timeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: nanos)
                } catch {
                    return
                }
                self?.activeMeasureAbort = nil
                gate.finish(.zero)
            }
            gate.evalTask = Task { @MainActor [weak self] in
                do {
                    let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
                    self?.activeMeasureAbort = nil
                    if let pair = value as? [NSNumber], pair.count >= 2 {
                        gate.finish(CGSize(width: pair[0].doubleValue, height: pair[1].doubleValue))
                    } else {
                        gate.finish(.zero)
                    }
                } catch {
                    self?.activeMeasureAbort = nil
                    gate.finish(.zero)
                }
            }
        }
    }

    // MARK: - WKNavigationDelegate (Strict Zero-Network / Zero-Navigation Sandbox)

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeNavigation = nil
        isInitialLoadInFlight = false
        if let pending = activeLoadContinuation {
            activeLoadContinuation = nil
            pending.resume(returning: false)
        }
        if let abortMeasure = activeMeasureAbort {
            activeMeasureAbort = nil
            abortMeasure()
        }
        tearDownWebView()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if isInitialLoadInFlight,
           navigationAction.targetFrame?.isMainFrame == true,
           navigationAction.navigationType == .other,
           navigationAction.request.url?.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishActiveLoad(navigation: navigation, succeeded: true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishActiveLoad(navigation: navigation, succeeded: false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishActiveLoad(navigation: navigation, succeeded: false)
    }

    private func finishActiveLoad(navigation: WKNavigation?, succeeded: Bool) {
        guard let pending = activeLoadContinuation else { return }
        if let expected = activeNavigation {
            guard navigation === expected else { return }
        }
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeNavigation = nil
        activeLoadContinuation = nil
        isInitialLoadInFlight = false
        pending.resume(returning: succeeded)
    }
}
