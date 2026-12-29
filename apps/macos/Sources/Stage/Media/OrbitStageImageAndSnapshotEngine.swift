import AppKit
import Foundation
import ImageIO
import OrbitAppleCore
import OrbitAppleDesign
import SwiftUI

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

// MARK: - Zero-WebView Native CoreGraphics + OVDL Vector Snapshotter (RFC §4.1)

/// Pure CoreGraphics + CoreText + `OVDL` v1 vector diagram/math rasterizer.
/// Retains the `OrbitOffscreenWebKitSnapshotter` type name for caller & `OrbitSVGSanitizer`
/// extension compatibility while spawning **zero `WKWebView` processes** (saving 80–150 MB RSS).
@MainActor
final class OrbitOffscreenWebKitSnapshotter: NSObject {
    static let shared = OrbitOffscreenWebKitSnapshotter()

    private static let fixedBackingWidth: CGFloat = 1600
    private static let fixedBackingHeight: CGFloat = 1200

    struct SnapshotResult {
        let image: NSImage
        let logicalSize: CGSize
    }

    private struct SendableRasterPayload: Sendable {
        let cgImage: CGImage
        let logicalSize: CGSize
    }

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
    /// vector shapes), avoiding multiprocess cold-start overhead.
    nonisolated static func tryRenderSimpleSVGBitmapNatively(
        _ sanitizedSVG: String,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        scaleBoost: CGFloat = 1.0
    ) -> (cgImage: CGImage, logicalSize: CGSize)? {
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

        guard let cgImage = rep.cgImage else { return nil }
        return (cgImage, CGSize(width: logicalW, height: logicalH))
    }

    @MainActor
    static func tryRenderSimpleSVGNatively(
        _ sanitizedSVG: String,
        maxWidth: CGFloat,
        maxHeight: CGFloat,
        scaleBoost: CGFloat = 1.0
    ) -> SnapshotResult? {
        guard let bmp = tryRenderSimpleSVGBitmapNatively(
            sanitizedSVG,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            scaleBoost: scaleBoost
        ) else {
            return nil
        }
        let out = NSImage(cgImage: bmp.cgImage, size: NSSize(width: bmp.logicalSize.width, height: bmp.logicalSize.height))
        return SnapshotResult(image: out, logicalSize: bmp.logicalSize)
    }

    func snapshotSVG(
        _ rawSVG: String,
        maxWidth: CGFloat = 1200,
        maxHeight: CGFloat = 960,
        isDark: Bool,
        scaleBoost: CGFloat = 1.0
    ) async -> SnapshotResult? {
        let clampedW = min(Self.fixedBackingWidth, max(160, maxWidth))
        let clampedH = min(Self.fixedBackingHeight, max(120, maxHeight))
        let scale = min(4.0, max(2.0, 2.0 * max(1.0, scaleBoost)))
        let renderTask = Task.detached(priority: .userInitiated) { () -> SendableRasterPayload? in
            guard !Task.isCancelled, let safeSVG = Self.sanitizeSVG(rawSVG) else {
                return nil
            }
            if Self.canRenderSimpleSVGNatively(safeSVG),
               let simple = Self.tryRenderSimpleSVGBitmapNatively(
                   safeSVG,
                   maxWidth: clampedW,
                   maxHeight: clampedH,
                   scaleBoost: scaleBoost
               ) {
                return SendableRasterPayload(cgImage: simple.cgImage, logicalSize: simple.logicalSize)
            }
            guard !Task.isCancelled,
                  let ovdl = OrbitVectorDisplayListRenderer.renderSVGToBitmap(
                      safeSVG,
                      isDark: isDark,
                      maxLogicalSize: CGSize(width: clampedW, height: clampedH),
                      scale: scale
                  ) else {
                return nil
            }
            return SendableRasterPayload(cgImage: ovdl.cgImage, logicalSize: ovdl.logicalSize)
        }
        let payload = await withTaskCancellationHandler {
            await renderTask.value
        } onCancel: {
            renderTask.cancel()
        }
        guard let payload else { return nil }
        let img = NSImage(cgImage: payload.cgImage, size: NSSize(width: payload.logicalSize.width, height: payload.logicalSize.height))
        return SnapshotResult(image: img, logicalSize: payload.logicalSize)
    }

    func snapshotMathML(
        _ sanitizedMathML: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool
    ) async -> SnapshotResult? {
        guard !Task.isCancelled else { return nil }
        let plainFormula = sanitizedMathML
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plainFormula.isEmpty else { return nil }
        let renderTask = Task.detached(priority: .userInitiated) { () -> SendableRasterPayload? in
            guard let rendered = OrbitVectorDisplayListRenderer.renderMathToBitmap(
                latex: plainFormula,
                isDisplay: isDisplay,
                fontSize: fontSize,
                isDark: isDark,
                scale: 2.0
            ) else {
                return nil
            }
            return SendableRasterPayload(cgImage: rendered.cgImage, logicalSize: rendered.logicalSize)
        }
        let payload = await withTaskCancellationHandler {
            await renderTask.value
        } onCancel: {
            renderTask.cancel()
        }
        guard let payload else { return nil }
        let img = NSImage(cgImage: payload.cgImage, size: NSSize(width: payload.logicalSize.width, height: payload.logicalSize.height))
        return SnapshotResult(image: img, logicalSize: payload.logicalSize)
    }

    func reclaimResources() {
        // Zero persistent WebView or offscreen NSWindow allocations to tear down in Native v3 OVDL mode.
    }
}
