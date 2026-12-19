import AppKit
import AVFoundation
import Foundation
import ImageIO
import QuartzCore
import SwiftUI
import WebKit

// MARK: - Diagram Language Classification

public enum OrbitMacDiagramLanguage: String, Equatable, Hashable, Sendable {
    case mermaid
    case d2
    case graphviz
    case plantuml
    case svg

    public static func detect(language: String, source: String) -> OrbitMacDiagramLanguage? {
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
        case "xml", "html":
            return looksLikeStandaloneSVG(source) ? .svg : nil
        default:
            return nil
        }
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

    private static func looksLikeStandaloneSVG(_ source: String) -> Bool {
        var rest = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if rest.hasPrefix("\u{FEFF}") {
            rest.removeFirst()
            rest = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while true {
            if rest.hasPrefix("<?"), let end = rest.range(of: "?>") {
                rest = String(rest[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if rest.hasPrefix("<!--"), let end = rest.range(of: "-->") {
                rest = String(rest[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if rest.lowercased().hasPrefix("<!doctype"), let end = rest.firstIndex(of: ">") {
                rest = String(rest[rest.index(after: end)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        guard rest.lowercased().hasPrefix("<svg") else { return false }
        let idx = rest.index(rest.startIndex, offsetBy: min(4, rest.count))
        guard idx < rest.endIndex else { return false }
        let next = rest[idx]
        return next == ">" || next.isWhitespace
    }
}

// MARK: - Bounded ImageIO-Downsampled Stage Image Cache (48MB Cap, Zero AsyncImage Flicker)

/// Decodes and caches Stage inline images and prompt thumbnails off `@MainActor` using `ImageIO`
/// (`CGImageSourceCreateThumbnailAtIndex`) so 4K screenshots never allocate 32MB RGBA bitmaps
/// for a 280pt inline preview or 56pt prompt thumbnail, and scrolling back hits memory in O(1).
@MainActor
final class OrbitStageImageCache {
    static let shared = OrbitStageImageCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 96
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private var inFlight: [String: Task<NSImage?, Never>] = [:]
    private var inFlightWaiters: [String: Int] = [:]

    private init() {}

    func cachedImage(for url: URL, maxPixelDimension: Int) -> NSImage? {
        let key = Self.cacheKey(url: url, maxPixelDimension: maxPixelDimension)
        return cache.object(forKey: key as NSString)
    }

    func loadImage(url: URL, maxPixelDimension: Int) async -> NSImage? {
        let key = Self.cacheKey(url: url, maxPixelDimension: maxPixelDimension)
        if let hit = cache.object(forKey: key as NSString) {
            return hit
        }

        let task: Task<NSImage?, Never>
        if let existing = inFlight[key] {
            task = existing
        } else {
            let maxPx = max(64, maxPixelDimension)
            let created = Task.detached(priority: .userInitiated) { () -> (CGImage, Int)? in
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
                let decoded = await created.value
                let image: NSImage? = decoded.map { cgImage, _ in
                    let logicalSize = NSSize(
                        width: Double(cgImage.width) / 2.0,
                        height: Double(cgImage.height) / 2.0
                    )
                    return NSImage(cgImage: cgImage, size: logicalSize)
                }
                guard let self else { return image }
                if let image, let cost = decoded?.1 {
                    self.cache.setObject(image, forKey: key as NSString, cost: max(1, cost))
                }
                self.inFlight.removeValue(forKey: key)
                self.inFlightWaiters.removeValue(forKey: key)
                return image
            }
            inFlight[key] = wrapped
            task = wrapped
        }

        inFlightWaiters[key, default: 0] += 1
        return await withTaskCancellationHandler {
            let result = await task.value
            if let waiters = inFlightWaiters[key] {
                if waiters <= 1 {
                    inFlightWaiters.removeValue(forKey: key)
                } else {
                    inFlightWaiters[key] = waiters - 1
                }
            }
            return result
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let remaining = (self.inFlightWaiters[key] ?? 1) - 1
                if remaining <= 0 {
                    self.inFlightWaiters.removeValue(forKey: key)
                    self.inFlight.removeValue(forKey: key)?.cancel()
                } else {
                    self.inFlightWaiters[key] = remaining
                }
            }
        }
    }

    func clear() {
        cache.removeAllObjects()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        inFlightWaiters.removeAll()
    }

    private static func cacheKey(url: URL, maxPixelDimension: Int) -> String {
        "\(url.absoluteString)#px\(maxPixelDimension)"
    }

    private nonisolated static func downsampleImage(data: Data, maxPixelDimension: Int) -> (CGImage, Int)? {
        let sourceOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOpts as CFDictionary) else {
            return nil
        }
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
        return (cgImage, cost)
    }
}

// MARK: - Pooled Sandboxed Offscreen WebKit Snapshotter (Zero Live WebViews in Scroll Views)

/// Serialized, strictly sandboxed offscreen `WKWebView` snapshotter used to rasterize
/// vector SVGs (Mermaid/Graphviz/SVG) and native WebKit MathML into crisp Retina `NSImage`s
/// cached in LRU memory. Scrolling runs at a pure 120Hz with zero live WebViews mounted in cells.
/// Supports task cancellation for queued jobs, fixed backing-store dimensions (zero WindowServer
/// resize thrash), and automatic 45s idle reclamation of the WebContent process.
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
    private var idleReclaimTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    func snapshotSVG(
        _ rawSVG: String,
        maxWidth: CGFloat = 1200,
        maxHeight: CGFloat = 960,
        isDark: Bool,
        scaleBoost: CGFloat = 1.0
    ) async -> SnapshotResult? {
        // Run XMLParser allowlist sanitization off @MainActor so large 100KB–4MB SVGs never drop frames.
        let safeSVG: String? = await Task.detached(priority: .userInitiated) {
            Self.sanitizeSVG(rawSVG)
        }.value
        guard !Task.isCancelled, let safeSVG else {
            return nil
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

    /// Reclaims the offscreen `WKWebView` and its backing `com.apple.WebKit.WebContent` process
    /// (60–150MB) when idle or under system memory pressure. Safe to call at any time.
    func reclaimResources() {
        idleReclaimTask?.cancel()
        idleReclaimTask = nil
        guard !isProcessing && queue.isEmpty && activeJob == nil else { return }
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

        // Allocate ONCE at fixed maximum backing dimensions so alternating small math formulas
        // and large diagrams never reallocate WindowServer backing stores.
        let frame = NSRect(x: 0, y: 0, width: Self.fixedBackingWidth, height: Self.fixedBackingHeight)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.navigationDelegate = self
        wv.allowsBackForwardNavigationGestures = false
        wv.allowsMagnification = false
        wv.underPageBackgroundColor = .clear

        // Host inside an invisible, non-interactive offscreen window so WebKit always has a real
        // Retina backing store & CALayer tree without stealing focus or appearing on screen.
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

        // Allow one layout frame for WebKit MathML/SVG metrics to settle.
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

    private func measureBoundingBox(webView: WKWebView) async -> CGSize {
        let script = """
        (() => {
          const el = document.getElementById('orbit-measure');
          if (!el) return [0, 0];
          const r = el.getBoundingClientRect();
          return [Math.ceil(r.width), Math.ceil(r.height)];
        })()
        """
        do {
            let value = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
            if let pair = value as? [NSNumber], pair.count >= 2 {
                return CGSize(width: pair[0].doubleValue, height: pair[1].doubleValue)
            }
        } catch {
            return .zero
        }
        return .zero
    }

    // MARK: - WKNavigationDelegate (Strict Zero-Network / Zero-Navigation Sandbox)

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

    // MARK: - Strict XMLParser-Based SVG Sanitizer Allowlist (Fail-Closed)

    /// Parses and re-serializes `raw` using `XMLParser` against a strict SVG allowlist:
    /// - Requires a single `<svg>` root element (fails closed to `nil` on XML errors or non-`<svg>` roots).
    /// - Drops `<script>`, `<foreignObject>`, `<iframe>`, `<object>`, `<embed>`, `<meta>`, `<link>`,
    ///   `<base>`, `<a>`, `<image>`, animation/event tags, and their entire subtrees.
    /// - Strips ALL `on*` event attributes, external/script/file/html-data `href`/`xlink:href`,
    ///   and dangerous CSS / external `url(...)` loads inside `<style>` or `style="..."`.
    nonisolated static func sanitizeSVG(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("\u{FEFF}") {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4_194_304,
              trimmed.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              trimmed.range(of: "<!ENTITY", options: .caseInsensitive) == nil,
              let data = trimmed.data(using: .utf8) else {
            return nil
        }

        let delegate = SVGSanitizerDelegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(),
              !delegate.failed,
              delegate.rootCount == 1,
              delegate.didCloseRootSVG,
              !delegate.output.isEmpty else {
            return nil
        }
        return delegate.output
    }

    private final class SVGSanitizerDelegate: NSObject, XMLParserDelegate {
        private static let maxDepth = 64
        private static let maxNodes = 16_384

        var output: String = ""
        var rootCount: Int = 0
        var didCloseRootSVG: Bool = false
        var failed: Bool = false

        private var depth: Int = 0
        private var nodeCount: Int = 0
        private var skippedDepth: Int = 0
        private var openStack: [String] = []
        private var insideStyle: Bool = false
        private var styleBuffer: String = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            guard !failed else { return }

            if skippedDepth > 0 {
                skippedDepth += 1
                return
            }

            if insideStyle {
                skippedDepth = 1
                return
            }

            let localName = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()

            if depth == 0 {
                rootCount += 1
                guard rootCount == 1, localName == "svg" else {
                    failed = true
                    parser.abortParsing()
                    return
                }
            }

            if depth + 1 > Self.maxDepth {
                failed = true
                parser.abortParsing()
                return
            }

            if localName == "style" {
                nodeCount += 1
                if nodeCount > Self.maxNodes {
                    failed = true
                    parser.abortParsing()
                    return
                }
                depth += 1
                insideStyle = true
                styleBuffer = ""
                openStack.append("style")
                return
            }

            guard let canonicalTag = Self.canonicalAllowedSVGTag(localName) else {
                // Disallowed element (`script`, `foreignObject`, `iframe`, `object`, `embed`,
                // `meta`, `link`, `base`, `a`, `image`, etc.): drop the entire subtree without
                // disturbing `depth` / `openStack`.
                skippedDepth = 1
                return
            }

            nodeCount += 1
            if nodeCount > Self.maxNodes {
                failed = true
                parser.abortParsing()
                return
            }

            depth += 1
            openStack.append(canonicalTag)
            output.append("<")
            output.append(canonicalTag)

            var hasXmlns = false
            var emittedAttrNames: Set<String> = []
            for rawKey in attributeDict.keys.sorted() {
                guard let rawVal = attributeDict[rawKey],
                      let (canonAttr, safeVal) = Self.sanitizeSVGAttribute(
                        tag: canonicalTag,
                        rawName: rawKey,
                        rawValue: rawVal
                      ) else {
                    continue
                }
                guard emittedAttrNames.insert(canonAttr).inserted else { continue }
                if canonAttr == "xmlns" {
                    hasXmlns = true
                }
                output.append(" ")
                output.append(canonAttr)
                output.append(#"=""#)
                output.append(OrbitMathLatexRenderer.escapeXML(safeVal))
                output.append(#"""#)
            }

            if canonicalTag == "svg" && !hasXmlns {
                output.append(#" xmlns="http://www.w3.org/2000/svg""#)
            }
            output.append(">")
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !failed, skippedDepth == 0 else { return }
            if insideStyle {
                styleBuffer.append(string)
                return
            }
            guard !openStack.isEmpty else { return }
            output.append(OrbitMathLatexRenderer.escapeXML(string))
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard !failed, skippedDepth == 0 else { return }
            guard let text = String(data: CDATABlock, encoding: .utf8) else { return }
            if insideStyle {
                styleBuffer.append(text)
                return
            }
            guard !openStack.isEmpty else { return }
            output.append(OrbitMathLatexRenderer.escapeXML(text))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard !failed else { return }

            if skippedDepth > 0 {
                skippedDepth -= 1
                return
            }

            depth = max(0, depth - 1)
            guard let tag = openStack.popLast() else { return }
            if tag == "style" {
                insideStyle = false
                let safeCSS = Self.sanitizeSVGStyleSheet(styleBuffer)
                styleBuffer = ""
                if !safeCSS.isEmpty {
                    output.append("<style>")
                    output.append(safeCSS)
                    output.append("</style>")
                }
                return
            }

            output.append("</")
            output.append(tag)
            output.append(">")
            if depth == 0 && tag == "svg" {
                didCloseRootSVG = true
            }
        }

        func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
            failed = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            failed = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) {
            failed = true
            parser.abortParsing()
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private static func canonicalAllowedSVGTag(_ lowerLocal: String) -> String? {
            switch lowerLocal {
            case "svg": return "svg"
            case "g": return "g"
            case "defs": return "defs"
            case "symbol": return "symbol"
            case "use": return "use"
            case "title": return "title"
            case "desc": return "desc"
            case "path": return "path"
            case "rect": return "rect"
            case "circle": return "circle"
            case "ellipse": return "ellipse"
            case "line": return "line"
            case "polyline": return "polyline"
            case "polygon": return "polygon"
            case "text": return "text"
            case "tspan": return "tspan"
            case "lineargradient": return "linearGradient"
            case "radialgradient": return "radialGradient"
            case "stop": return "stop"
            case "clippath": return "clipPath"
            case "mask": return "mask"
            case "pattern": return "pattern"
            case "marker": return "marker"
            case "filter": return "filter"
            case "feblend": return "feBlend"
            case "fecolormatrix": return "feColorMatrix"
            case "fecomponenttransfer": return "feComponentTransfer"
            case "fecomposite": return "feComposite"
            case "feconvolvematrix": return "feConvolveMatrix"
            case "fediffuselighting": return "feDiffuseLighting"
            case "fedisplacementmap": return "feDisplacementMap"
            case "fedropshadow": return "feDropShadow"
            case "feflood": return "feFlood"
            case "fefunca": return "feFuncA"
            case "fefuncb": return "feFuncB"
            case "fefuncg": return "feFuncG"
            case "fefuncr": return "feFuncR"
            case "fegaussianblur": return "feGaussianBlur"
            case "femerge": return "feMerge"
            case "femergenode": return "feMergeNode"
            case "femorphology": return "feMorphology"
            case "feoffset": return "feOffset"
            case "fespecularlighting": return "feSpecularLighting"
            case "fetile": return "feTile"
            case "feturbulence": return "feTurbulence"
            default: return nil
            }
        }

        private static func canonicalAllowedSVGAttr(_ rawName: String) -> String? {
            let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let localLower = lower.split(separator: ":").last.map(String.init) ?? lower
            if lower.hasPrefix("on") || localLower.hasPrefix("on") {
                return nil
            }
            switch lower {
            case "xmlns": return "xmlns"
            case "xmlns:xlink": return "xmlns:xlink"
            case "id": return "id"
            case "class": return "class"
            case "style": return "style"
            case "viewbox": return "viewBox"
            case "width": return "width"
            case "height": return "height"
            case "x": return "x"
            case "y": return "y"
            case "x1": return "x1"
            case "y1": return "y1"
            case "x2": return "x2"
            case "y2": return "y2"
            case "cx": return "cx"
            case "cy": return "cy"
            case "r": return "r"
            case "rx": return "rx"
            case "ry": return "ry"
            case "d": return "d"
            case "points": return "points"
            case "dx": return "dx"
            case "dy": return "dy"
            case "rotate": return "rotate"
            case "textlength": return "textLength"
            case "lengthadjust": return "lengthAdjust"
            case "preserveaspectratio": return "preserveAspectRatio"
            case "transform": return "transform"
            case "gradienttransform": return "gradientTransform"
            case "patterntransform": return "patternTransform"
            case "gradientunits": return "gradientUnits"
            case "patternunits": return "patternUnits"
            case "patterncontentunits": return "patternContentUnits"
            case "clippathunits": return "clipPathUnits"
            case "maskunits": return "maskUnits"
            case "maskcontentunits": return "maskContentUnits"
            case "filterunits": return "filterUnits"
            case "primitiveunits": return "primitiveUnits"
            case "markerwidth": return "markerWidth"
            case "markerheight": return "markerHeight"
            case "markerunits": return "markerUnits"
            case "refx": return "refX"
            case "refy": return "refY"
            case "orient": return "orient"
            case "offset": return "offset"
            case "fx": return "fx"
            case "fy": return "fy"
            case "fr": return "fr"
            case "spreadmethod": return "spreadMethod"
            case "fill": return "fill"
            case "fill-opacity": return "fill-opacity"
            case "fill-rule": return "fill-rule"
            case "stroke": return "stroke"
            case "stroke-width": return "stroke-width"
            case "stroke-opacity": return "stroke-opacity"
            case "stroke-linecap": return "stroke-linecap"
            case "stroke-linejoin": return "stroke-linejoin"
            case "stroke-miterlimit": return "stroke-miterlimit"
            case "stroke-dasharray": return "stroke-dasharray"
            case "stroke-dashoffset": return "stroke-dashoffset"
            case "opacity": return "opacity"
            case "stop-color": return "stop-color"
            case "stop-opacity": return "stop-opacity"
            case "color": return "color"
            case "visibility": return "visibility"
            case "display": return "display"
            case "overflow": return "overflow"
            case "vector-effect": return "vector-effect"
            case "shape-rendering": return "shape-rendering"
            case "text-rendering": return "text-rendering"
            case "image-rendering": return "image-rendering"
            case "color-interpolation": return "color-interpolation"
            case "color-interpolation-filters": return "color-interpolation-filters"
            case "mix-blend-mode": return "mix-blend-mode"
            case "isolation": return "isolation"
            case "paint-order": return "paint-order"
            case "font-family": return "font-family"
            case "font-size": return "font-size"
            case "font-weight": return "font-weight"
            case "font-style": return "font-style"
            case "font-variant": return "font-variant"
            case "letter-spacing": return "letter-spacing"
            case "word-spacing": return "word-spacing"
            case "text-anchor": return "text-anchor"
            case "dominant-baseline": return "dominant-baseline"
            case "alignment-baseline": return "alignment-baseline"
            case "baseline-shift": return "baseline-shift"
            case "text-decoration": return "text-decoration"
            case "writing-mode": return "writing-mode"
            case "direction": return "direction"
            case "unicode-bidi": return "unicode-bidi"
            case "xml:space": return "xml:space"
            case "clip-path": return "clip-path"
            case "mask": return "mask"
            case "filter": return "filter"
            case "marker-start": return "marker-start"
            case "marker-mid": return "marker-mid"
            case "marker-end": return "marker-end"
            case "href": return "href"
            case "xlink:href": return "xlink:href"
            case "in": return "in"
            case "in2": return "in2"
            case "result": return "result"
            case "stddeviation": return "stdDeviation"
            case "mode": return "mode"
            case "type": return "type"
            case "values": return "values"
            case "slope": return "slope"
            case "intercept": return "intercept"
            case "amplitude": return "amplitude"
            case "exponent": return "exponent"
            case "tablevalues": return "tableValues"
            case "operator": return "operator"
            case "k1": return "k1"
            case "k2": return "k2"
            case "k3": return "k3"
            case "k4": return "k4"
            case "order": return "order"
            case "kernelmatrix": return "kernelMatrix"
            case "divisor": return "divisor"
            case "bias": return "bias"
            case "targetx": return "targetX"
            case "targety": return "targetY"
            case "edgemode": return "edgeMode"
            case "surfacescale": return "surfaceScale"
            case "diffuseconstant": return "diffuseConstant"
            case "specularconstant": return "specularConstant"
            case "specularexponent": return "specularExponent"
            case "scale": return "scale"
            case "xchannelselector": return "xChannelSelector"
            case "ychannelselector": return "yChannelSelector"
            case "flood-color": return "flood-color"
            case "flood-opacity": return "flood-opacity"
            case "radius": return "radius"
            case "basefrequency": return "baseFrequency"
            case "numoctaves": return "numOctaves"
            case "seed": return "seed"
            case "stitchtiles": return "stitchTiles"
            case "role": return "role"
            case "aria-label": return "aria-label"
            case "aria-labelledby": return "aria-labelledby"
            case "aria-describedby": return "aria-describedby"
            case "aria-hidden": return "aria-hidden"
            case "focusable": return "focusable"
            default: return nil
            }
        }

        private static func isSafeLocalFragmentId(_ id: String) -> Bool {
            guard !id.isEmpty, id.count <= 128 else { return false }
            return id.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39)
                    || (v >= 0x41 && v <= 0x5A)
                    || (v >= 0x61 && v <= 0x7A)
                    || v == 0x5F || v == 0x2D || v == 0x2E
            }
        }

        private static func compactLowercased(_ raw: String) -> String {
            var out = ""
            out.reserveCapacity(raw.count)
            for scalar in raw.unicodeScalars {
                let v = scalar.value
                if v <= 0x20 || (v >= 0x7F && v <= 0x9F) {
                    continue
                }
                if v >= 0x41 && v <= 0x5A, let lower = UnicodeScalar(v + 32) {
                    out.unicodeScalars.append(lower)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
            return out
        }

        private static func canonicalLocalFragmentURL(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let compact = compactLowercased(trimmed)
            guard compact.hasPrefix("url("), compact.hasSuffix(")") else { return nil }
            guard let openRange = trimmed.range(of: "url(", options: [.caseInsensitive]),
                  let closeIdx = trimmed.lastIndex(of: ")"),
                  closeIdx > openRange.upperBound else {
                return nil
            }
            var inner = String(trimmed[openRange.upperBound..<closeIdx])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if (inner.hasPrefix("\"") && inner.hasSuffix("\""))
                || (inner.hasPrefix("'") && inner.hasSuffix("'")) {
                guard inner.count >= 2 else { return nil }
                inner = String(inner.dropFirst().dropLast())
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard inner.hasPrefix("#") else { return nil }
            let fragment = String(inner.dropFirst())
            guard isSafeLocalFragmentId(fragment) else { return nil }
            return "url(#\(fragment))"
        }

        private static func sanitizeSVGAttribute(
            tag: String,
            rawName: String,
            rawValue: String
        ) -> (String, String)? {
            guard let canon = canonicalAllowedSVGAttr(rawName) else { return nil }
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)

            switch canon {
            case "xmlns":
                guard tag == "svg", trimmed == "http://www.w3.org/2000/svg" else { return nil }
                return (canon, trimmed)

            case "xmlns:xlink":
                guard tag == "svg", trimmed == "http://www.w3.org/1999/xlink" else { return nil }
                return (canon, trimmed)

            case "id":
                guard isSafeLocalFragmentId(trimmed) else { return nil }
                return (canon, trimmed)

            case "href", "xlink:href":
                guard tag == "use" || tag == "linearGradient" || tag == "radialGradient" || tag == "pattern" else {
                    return nil
                }
                guard trimmed.hasPrefix("#") else { return nil }
                let frag = String(trimmed.dropFirst())
                guard isSafeLocalFragmentId(frag) else { return nil }
                return (canon, "#\(frag)")

            case "style":
                let safeDecls = sanitizeCSSDeclarations(trimmed)
                guard !safeDecls.isEmpty else { return nil }
                return (canon, safeDecls)

            case "fill", "stroke", "clip-path", "mask", "filter", "marker-start", "marker-mid", "marker-end":
                let compact = compactLowercased(trimmed)
                if compact.contains("\\")
                    || compact.contains("javascript:")
                    || compact.contains("vbscript:")
                    || compact.contains("file:")
                    || compact.contains("data:")
                    || compact.contains("expression(")
                    || compact.contains("-moz-binding") {
                    return nil
                }
                if compact.contains("url(") {
                    guard let safeURL = canonicalLocalFragmentURL(trimmed) else { return nil }
                    return (canon, safeURL)
                }
                return (canon, trimmed)

            default:
                let compact = compactLowercased(trimmed)
                if compact.contains("javascript:")
                    || compact.contains("vbscript:")
                    || compact.contains("file:")
                    || compact.contains("data:text/html")
                    || compact.contains("data:image/svg")
                    || compact.contains("expression(")
                    || compact.contains("-moz-binding")
                    || compact.contains("url(") {
                    return nil
                }
                return (canon, trimmed)
            }
        }

        private static func stripCSSComments(from css: String) -> String {
            var out = ""
            out.reserveCapacity(css.count)
            var idx = css.startIndex
            while idx < css.endIndex {
                if let start = css[idx...].range(of: "/*") {
                    out.append(contentsOf: css[idx..<start.lowerBound])
                    if let end = css[start.upperBound...].range(of: "*/") {
                        idx = end.upperBound
                    } else {
                        break
                    }
                } else {
                    out.append(contentsOf: css[idx...])
                    break
                }
            }
            return out
        }

        private static func sanitizeCSSDeclarations(_ rawDecls: String) -> String {
            let uncommented = stripCSSComments(from: rawDecls)
            var safe: [String] = []
            for part in uncommented.split(separator: ";") {
                let piece = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty, let colonIdx = piece.firstIndex(of: ":") else { continue }
                let prop = String(piece[..<colonIdx])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                let val = String(piece[piece.index(after: colonIdx)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !prop.isEmpty, !val.isEmpty else { continue }
                guard prop.unicodeScalars.allSatisfy({ scalar in
                    let v = scalar.value
                    return (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2D
                }) else {
                    continue
                }
                if prop == "behavior" || prop == "-moz-binding" {
                    continue
                }

                let compactVal = compactLowercased(val)
                if compactVal.contains("\\")
                    || compactVal.contains("<")
                    || compactVal.contains("javascript:")
                    || compactVal.contains("vbscript:")
                    || compactVal.contains("file:")
                    || compactVal.contains("data:")
                    || compactVal.contains("expression(")
                    || compactVal.contains("-moz-binding")
                    || compactVal.contains("@import") {
                    continue
                }
                if compactVal.contains("url(") {
                    guard let safeURL = canonicalLocalFragmentURL(val) else { continue }
                    safe.append("\(prop):\(safeURL)")
                    continue
                }
                safe.append("\(prop):\(val)")
            }
            return safe.joined(separator: ";")
        }

        private static func sanitizeSVGStyleSheet(_ rawCSS: String) -> String {
            let cleaned = stripCSSComments(from: rawCSS)
            guard !cleaned.isEmpty else { return "" }

            var sanitizedRules: [String] = []
            var cursor = cleaned.startIndex

            while cursor < cleaned.endIndex {
                guard let openBrace = cleaned[cursor...].firstIndex(of: "{") else {
                    break
                }
                let rawSelector = String(cleaned[cursor..<openBrace])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let afterOpen = cleaned.index(after: openBrace)
                guard let closeBrace = cleaned[afterOpen...].firstIndex(of: "}") else {
                    break
                }
                let rawBody = String(cleaned[afterOpen..<closeBrace])
                cursor = cleaned.index(after: closeBrace)

                // Strip any preceding at-rules separated by `;` (e.g. `@import url(...); #id { ... }`).
                let selectorCandidate: String = {
                    if let lastSemi = rawSelector.lastIndex(of: ";") {
                        return String(rawSelector[rawSelector.index(after: lastSemi)...])
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    return rawSelector
                }()
                guard !selectorCandidate.isEmpty else { continue }
                let compactSelector = compactLowercased(selectorCandidate)
                if compactSelector.contains("@")
                    || compactSelector.contains("<")
                    || compactSelector.contains("\\")
                    || compactSelector.contains("javascript:")
                    || compactSelector.contains("vbscript:")
                    || compactSelector.contains("expression(")
                    || compactSelector.contains("url(") {
                    continue
                }

                let safeBody = sanitizeCSSDeclarations(rawBody)
                if !safeBody.isEmpty {
                    sanitizedRules.append("\(selectorCandidate){\(safeBody)}")
                }
            }

            return sanitizedRules.joined(separator: "\n")
        }
    }
}

// MARK: - 128-Entry LRU Diagram Cache

@MainActor
public final class OrbitMacDiagramCache {
    public static let shared = OrbitMacDiagramCache(capacity: 128)

    public struct Key: Hashable, Sendable {
        public let language: String
        public let source: String
        public let isDark: Bool

        public init(language: String, source: String, isDark: Bool) {
            self.language = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            self.source = source
            self.isDark = isDark
        }
    }

    public struct Entry {
        public let view: FfiRenderDiagramView
        public let image: NSImage?
        public let logicalSize: CGSize

        public init(view: FfiRenderDiagramView, image: NSImage?, logicalSize: CGSize) {
            self.view = view
            self.image = image
            self.logicalSize = logicalSize
        }
    }

    public let capacity: Int
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []

    public init(capacity: Int = 128) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    /// Side-effect-free O(1) cache lookup safe inside SwiftUI `body` / computed properties.
    public func peek(_ key: Key) -> Entry? {
        entries[key]
    }

    public func get(_ key: Key) -> Entry? {
        guard let hit = entries[key] else { return nil }
        if let idx = order.firstIndex(of: key), idx + 1 < order.count {
            order.remove(at: idx)
            order.append(key)
        }
        return hit
    }

    public func set(_ entry: Entry, for key: Key) {
        if entries[key] != nil {
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
        } else if entries.count >= capacity, !order.isEmpty {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        order.append(key)
        entries[key] = entry
    }

    public func clear() {
        entries.removeAll()
        order.removeAll()
    }
}

// MARK: - Native Diagram Block View (Mermaid / D2 / Graphviz / PlantUML / SVG)

struct OrbitMacDiagramBlockView: View {
    private let store: OrbitMacAppStore?
    let language: String
    let source: String
    let palette: OrbitPalette
    let lines: [FfiHighlightedLine]
    let contentHash: String
    let codeFontSize: CGFloat
    let highlightQuery: String
    let isStreaming: Bool
    let onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSource: Bool = false
    @State private var renderedEntry: OrbitMacDiagramCache.Entry?
    @State private var isRendering: Bool = false
    @State private var errorMessage: String?
    @State private var copiedKind: CopiedKind = .none
    @State private var copyResetTask: Task<Void, Never>?

    private enum CopiedKind {
        case none
        case svg
        case source
    }

    init(
        store: OrbitMacAppStore,
        language: String,
        source: String,
        palette: OrbitPalette
    ) {
        self.store = store
        self.language = language
        self.source = source
        self.palette = palette
        self.lines = []
        self.contentHash = ""
        self.codeFontSize = 12.5
        self.highlightQuery = ""
        self.isStreaming = false
        self.onRenderDiagram = nil
    }

    init(
        optionalStore: OrbitMacAppStore?,
        language: String,
        source: String,
        palette: OrbitPalette,
        lines: [FfiHighlightedLine] = [],
        contentHash: String = "",
        codeFontSize: CGFloat = 12.5,
        highlightQuery: String = "",
        isStreaming: Bool = false,
        onRenderDiagram: ((FfiRenderDiagramRequest) async -> FfiRenderDiagramView?)? = nil
    ) {
        self.store = optionalStore
        self.language = language
        self.source = source
        self.palette = palette
        self.lines = lines
        self.contentHash = contentHash
        self.codeFontSize = codeFontSize
        self.highlightQuery = highlightQuery
        self.isStreaming = isStreaming
        self.onRenderDiagram = onRenderDiagram
    }

    private var diagramLanguage: OrbitMacDiagramLanguage {
        OrbitMacDiagramLanguage.detect(language: language, source: source) ?? .mermaid
    }

    private var cacheKey: OrbitMacDiagramCache.Key {
        OrbitMacDiagramCache.Key(language: diagramLanguage.rawValue, source: source, isDark: palette.isDark)
    }

    private var resolvedEntry: OrbitMacDiagramCache.Entry? {
        OrbitMacDiagramCache.shared.peek(cacheKey) ?? renderedEntry
    }

    private var readySVG: String? {
        guard let entry = resolvedEntry, entry.view.error == nil,
              let svg = entry.view.svg, !svg.isEmpty else {
            return nil
        }
        return svg
    }

    private var headerTitle: String {
        let base = diagramLanguage.displayName
        if let label = resolvedEntry?.view.diagramTypeLabel, !label.isEmpty, label != base {
            return "\(base) · \(label)"
        }
        return base
    }

    var body: some View {
        let entry = resolvedEntry
        let hasVisualPreview = !showSource && readySVG != nil && entry?.image != nil

        VStack(alignment: .leading, spacing: 0) {
            diagramHeaderBar(hasSVG: readySVG != nil)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)

            if hasVisualPreview, let image = entry?.image, let svg = readySVG {
                ScrollView(.horizontal, showsIndicators: true) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(
                            maxWidth: max(260, entry?.logicalSize.width ?? image.size.width),
                            maxHeight: 420
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .frame(minWidth: 260, alignment: .center)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            openLightbox(svg: svg, previewImage: image, naturalSize: entry?.logicalSize ?? image.size)
                        }
                }
                .frame(maxWidth: .infinity)
                .background(palette.elevated)
                .help(OrbitL10n.tr("Double-click to expand diagram"))
            } else if !showSource && isRendering {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(OrbitL10n.fmt("Rendering %@ diagram…", diagramLanguage.displayName))
                        .font(.system(size: 12))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, minHeight: 96)
                .background(palette.elevated)
            } else {
                sourceFallbackView(errorText: errorMessage ?? entry?.view.error)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
        }
        .task(id: "\(cacheKey.hashValue):\(isStreaming ? 1 : 0)") {
            await loadDiagramIfNeeded()
        }
    }

    @ViewBuilder
    private func diagramHeaderBar(hasSVG: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: diagramLanguage.symbolName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            Text(headerTitle)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .lineLimit(1)

            if let err = errorMessage ?? resolvedEntry?.view.error, !err.isEmpty {
                Text(OrbitL10n.tr("Source fallback"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(palette.warning.opacity(0.12), in: Capsule())
                    .help(err)
            }

            Spacer(minLength: 6)

            // Preview | Source toggle
            if hasSVG {
                HStack(spacing: 2) {
                    modeToggleButton(title: OrbitL10n.tr("Preview"), active: !showSource) {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            showSource = false
                        }
                    }
                    modeToggleButton(title: OrbitL10n.tr("Source"), active: showSource) {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            showSource = true
                        }
                    }
                }
                .padding(2)
                .background(palette.subtleFill, in: Capsule())
            }

            if let svg = readySVG {
                Button {
                    copyToPasteboard(svg, kind: .svg)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedKind == .svg ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(copiedKind == .svg ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy SVG"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(copiedKind == .svg ? palette.added : palette.fgSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Copy SVG markup"))

                Button {
                    saveSVGWithPanel(svg: svg, language: diagramLanguage.rawValue)
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Download SVG…"))

                Button {
                    openLightbox(
                        svg: svg,
                        previewImage: resolvedEntry?.image,
                        naturalSize: resolvedEntry?.logicalSize ?? CGSize(width: 720, height: 420)
                    )
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 22, height: 20)
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Expand Lightbox"))
            } else {
                Button {
                    copyToPasteboard(source, kind: .source)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copiedKind == .source ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(copiedKind == .source ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"))
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(copiedKind == .source ? palette.added : palette.fgSecondary)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.subtleFill)
    }

    private func modeToggleButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(active ? palette.elevated : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func sourceFallbackView(errorText: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorText, !errorText.isEmpty, !showSource {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.warning)
                    Text(errorText)
                        .font(.system(size: 11))
                        .foregroundStyle(palette.fgSecondary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.warning.opacity(0.08))
            }

            ScrollView(.horizontal, showsIndicators: true) {
                Text(buildFormattedSourceAttributedString())
                    .lineSpacing(5.0)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .textSelection(.enabled)
            }
        }
    }

    private func buildFormattedSourceAttributedString() -> AttributedString {
        OrbitStageMarkdownCache.cachedCode(
            contentHash: contentHash,
            rawCode: source,
            lines: lines,
            lineCount: lines.count,
            codeFontSize: codeFontSize,
            isDark: palette.isDark,
            highlightQuery: highlightQuery
        ) {
            if lines.isEmpty {
                var plain = AttributedString(source)
                plain.font = .system(size: codeFontSize, design: .monospaced)
                plain.foregroundColor = palette.fgPrimary
                OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &plain)
                return plain
            }
            let mutable = NSMutableAttributedString()
            let baseFont = OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: false, italic: false)
            let newlineAttr = NSAttributedString(string: "\n", attributes: [.font: baseFont])
            mutable.beginEditing()
            for (idx, line) in lines.enumerated() {
                if idx > 0 { mutable.append(newlineAttr) }
                for token in line.tokens {
                    let font = (token.bold || token.italic)
                        ? OrbitStageMarkdownCache.monospacedFont(size: codeFontSize, bold: token.bold, italic: token.italic)
                        : baseFont
                    let hex = palette.isDark ? token.fgHex : (token.lightFgHex ?? token.fgHex)
                    mutable.append(NSAttributedString(
                        string: token.text,
                        attributes: [.font: font, .foregroundColor: NSColor.orbitHex(hex)]
                    ))
                }
            }
            mutable.endEditing()
            var out = AttributedString(mutable)
            OrbitMacStageMarkdownView.applySearchHighlight(query: highlightQuery, to: &out)
            return out
        }
    }

    private func loadDiagramIfNeeded() async {
        let key = cacheKey
        if let hit = OrbitMacDiagramCache.shared.get(key) {
            renderedEntry = hit
            errorMessage = hit.view.error
            isRendering = false
            return
        }

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = OrbitL10n.tr("Empty diagram source")
            return
        }

        guard let ffiKind = diagramLanguage.ffiKind else {
            errorMessage = OrbitL10n.fmt("%@ diagram preview is unavailable; showing formatted source.", diagramLanguage.displayName)
            return
        }

        // Debounce streaming diagram updates (350ms) while preserving the last valid rendered
        // preview in `renderedEntry` so 30Hz streaming tokens never flash "Rendering…" or flood WebKit.
        if isStreaming {
            do {
                try await Task.sleep(nanoseconds: 350_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
        }

        let hadValidPreview = renderedEntry?.image != nil
        if !hadValidPreview {
            isRendering = true
        }
        errorMessage = nil
        defer { isRendering = false }

        let theme: FfiDiagramTheme = palette.isDark ? .dark : .light
        let request = FfiRenderDiagramRequest(kind: ffiKind, source: source, theme: theme)

        let view: FfiRenderDiagramView?
        if let customRenderer = onRenderDiagram {
            view = await customRenderer(request)
        } else if let core = (store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore)?.session?.core {
            view = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
                core.renderDiagram(req: request)
            }
        } else {
            view = nil
        }

        guard !Task.isCancelled else { return }
        guard let view else {
            errorMessage = OrbitL10n.tr("Diagram renderer unavailable; showing source.")
            return
        }

        var snapshotImage: NSImage?
        var logicalSize = CGSize(width: CGFloat(max(240, view.width)), height: CGFloat(max(120, view.height)))

        if view.error == nil, let svg = view.svg, !svg.isEmpty {
            if let snap = await OrbitOffscreenWebKitSnapshotter.shared.snapshotSVG(
                svg,
                maxWidth: 1120,
                maxHeight: 820,
                isDark: palette.isDark,
                scaleBoost: 1.0
            ) {
                snapshotImage = snap.image
                logicalSize = snap.logicalSize
            }
        }

        guard !Task.isCancelled else { return }
        let entry = OrbitMacDiagramCache.Entry(view: view, image: snapshotImage, logicalSize: logicalSize)
        OrbitMacDiagramCache.shared.set(entry, for: key)
        renderedEntry = entry
        errorMessage = view.error
    }

    private func copyToPasteboard(_ content: String, kind: CopiedKind) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(content, forType: .string)
        copiedKind = kind
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                copiedKind = .none
            }
        }
    }

    private func saveSVGWithPanel(svg: String, language: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-\(language)-diagram.svg"
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        let targetStore = store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
        let completion: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    guard let data = svg.data(using: .utf8) else {
                        targetStore?.showToast(OrbitL10n.tr("Failed to encode SVG as UTF-8"), style: .error)
                        return
                    }
                    try await Task.detached(priority: .utility) {
                        try data.write(to: url, options: .atomic)
                    }.value
                    targetStore?.showToast("\(OrbitL10n.tr("Saved")) \(url.lastPathComponent)")
                } catch {
                    targetStore?.showToast(error.localizedDescription, style: .error)
                }
            }
        }
        if let keyWindow = NSApp?.keyWindow {
            panel.beginSheetModal(for: keyWindow, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func openLightbox(svg: String, previewImage: NSImage?, naturalSize: CGSize) {
        let targetStore = store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
        if let previewImage,
           let onPresent = targetStore?.onPresentMediaPreview,
           let tiffData = previewImage.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            let safeTitle = headerTitle.hasSuffix(".png") ? headerTitle : "\(headerTitle).png"
            onPresent(
                OrbitMacMediaPreviewItem(
                    sourcePathOrUrl: "",
                    resolvedURL: URL(fileURLWithPath: "/\(safeTitle)"),
                    displayTitle: safeTitle,
                    modality: .image,
                    mimeType: "image/png",
                    hostId: targetStore?.fleet.selectedHostId,
                    cwd: targetStore?.activeCwd,
                    inMemoryImageData: pngData
                )
            )
            return
        }
        OrbitMacDiagramLightboxWindow.present(
            title: headerTitle,
            language: diagramLanguage.rawValue,
            svg: svg,
            rawSource: source,
            previewImage: previewImage,
            naturalSize: naturalSize,
            palette: palette,
            onToast: { msg, isError in
                targetStore?.showToast(msg, style: isError ? .error : .info)
            }
        )
    }
}

// MARK: - Native Diagram Lightbox NSWindow (`25%–400%` Pinch/Scroll Zoom + Drag Pan)

@MainActor
@Observable
private final class OrbitDiagramLightboxInteractionState {
    var zoom: CGFloat = 1.0
    var pan: CGSize = .zero
    var highResImage: NSImage?
    var logicalSize: CGSize = CGSize(width: 720, height: 420)
}

@MainActor
public final class OrbitMacDiagramLightboxWindow: NSWindow, NSWindowDelegate {
    private static var activeWindow: OrbitMacDiagramLightboxWindow?

    private let interactionState = OrbitDiagramLightboxInteractionState()
    private let svgMarkup: String
    private let diagramLanguage: String
    private let onToast: ((String, Bool) -> Void)?
    private var highResSnapshotTask: Task<Void, Never>?
    nonisolated(unsafe) private var eventMonitor: Any?

    public static func present(
        title: String,
        language: String,
        svg: String,
        rawSource: String,
        previewImage: NSImage?,
        naturalSize: CGSize,
        palette: OrbitPalette,
        onToast: ((String, Bool) -> Void)? = nil
    ) {
        activeWindow?.close()
        let window = OrbitMacDiagramLightboxWindow(
            title: title,
            language: language,
            svg: svg,
            rawSource: rawSource,
            previewImage: previewImage,
            naturalSize: naturalSize,
            palette: palette,
            onToast: onToast
        )
        activeWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    private init(
        title: String,
        language: String,
        svg: String,
        rawSource: String,
        previewImage: NSImage?,
        naturalSize: CGSize,
        palette: OrbitPalette,
        onToast: ((String, Bool) -> Void)?
    ) {
        self.svgMarkup = svg
        self.diagramLanguage = language
        self.onToast = onToast
        self.interactionState.highResImage = previewImage
        self.interactionState.logicalSize = naturalSize

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        self.title = title
        self.titlebarAppearsTransparent = true
        self.minSize = NSSize(width: 560, height: 420)
        self.isReleasedWhenClosed = false
        self.center()
        self.delegate = self

        let rootView = OrbitMacDiagramLightboxContentView(
            title: title,
            svg: svg,
            rawSource: rawSource,
            palette: palette,
            state: interactionState,
            onSaveSVG: { [weak self] in self?.promptSaveSVG() },
            onClose: { [weak self] in self?.close() }
        )
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        self.contentViewController = hosting

        installMonitors()

        // Upgrade to a 2x high-resolution Retina snapshot so 400% zoom remains razor-sharp.
        highResSnapshotTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let snap = await OrbitOffscreenWebKitSnapshotter.shared.snapshotSVG(
                svg,
                maxWidth: 1600,
                maxHeight: 1200,
                isDark: palette.isDark,
                scaleBoost: 2.0
            ) {
                guard !Task.isCancelled else { return }
                self.interactionState.highResImage = snap.image
                self.interactionState.logicalSize = snap.logicalSize
            }
        }
    }

    deinit {
        if let monitor = eventMonitor {
            let box = OrbitDiagramCleanupBox(value: monitor)
            if Thread.isMainThread {
                NSEvent.removeMonitor(box.value)
            } else {
                DispatchQueue.main.async {
                    NSEvent.removeMonitor(box.value)
                }
            }
        }
    }

    public func windowWillClose(_ notification: Notification) {
        highResSnapshotTask?.cancel()
        highResSnapshotTask = nil
        removeMonitors()
        contentViewController = nil
        if OrbitMacDiagramLightboxWindow.activeWindow === self {
            OrbitMacDiagramLightboxWindow.activeWindow = nil
        }
    }

    private func installMonitors() {
        removeMonitors()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown]) { [weak self] event in
            guard let self, self.isKeyWindow else { return event }
            if event.type == .scrollWheel {
                // Smooth scroll-wheel zoom (25%–400%)
                let delta = event.scrollingDeltaY
                if abs(delta) > 0.01 {
                    let factor: CGFloat = event.hasPreciseScrollingDeltas ? (1.0 + delta * 0.008) : (1.0 + delta * 0.08)
                    let clamped = min(4.0, max(0.25, self.interactionState.zoom * factor))
                    self.interactionState.zoom = clamped
                    return nil
                }
            } else if event.type == .keyDown {
                let mods = event.modifierFlags.intersection([.command, .control, .option])
                guard mods.isEmpty else { return event }
                if event.keyCode == 53 { // Esc
                    self.close()
                    return nil
                }
                if let chars = event.charactersIgnoringModifiers {
                    switch chars {
                    case "+", "=":
                        self.interactionState.zoom = min(4.0, self.interactionState.zoom + 0.25)
                        return nil
                    case "-", "_":
                        self.interactionState.zoom = max(0.25, self.interactionState.zoom - 0.25)
                        return nil
                    case "0":
                        self.interactionState.zoom = 1.0
                        self.interactionState.pan = .zero
                        return nil
                    default:
                        break
                    }
                }
            }
            return event
        }
    }

    private func removeMonitors() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    private func promptSaveSVG() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "orbit-\(diagramLanguage)-diagram.svg"
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        let svgToSave = svgMarkup
        panel.beginSheetModal(for: self) { [weak self] response in
            guard response == .OK, let destURL = panel.url else { return }
            Task { @MainActor [weak self] in
                do {
                    guard let data = svgToSave.data(using: .utf8) else {
                        self?.onToast?(OrbitL10n.tr("Failed to encode SVG as UTF-8"), true)
                        return
                    }
                    try await Task.detached(priority: .utility) {
                        try data.write(to: destURL, options: .atomic)
                    }.value
                    self?.onToast?("\(OrbitL10n.tr("Saved")) \(destURL.lastPathComponent)", false)
                } catch {
                    self?.onToast?(error.localizedDescription, true)
                }
            }
        }
    }
}

private struct OrbitDiagramCleanupBox<T>: @unchecked Sendable {
    let value: T
}

private struct OrbitMacDiagramLightboxContentView: View {
    let title: String
    let svg: String
    let rawSource: String
    let palette: OrbitPalette
    @Bindable var state: OrbitDiagramLightboxInteractionState
    let onSaveSVG: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var gestureMagnification: CGFloat = 1.0
    @State private var dragDelta: CGSize = .zero
    @State private var copiedMode: String?
    @State private var resetCopyTask: Task<Void, Never>?

    private var effectiveZoom: CGFloat {
        min(4.0, max(0.25, state.zoom * gestureMagnification))
    }

    private var effectivePan: CGSize {
        CGSize(width: state.pan.width + dragDelta.width, height: state.pan.height + dragDelta.height)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)

                Spacer()

                HStack(spacing: 4) {
                    Button {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            state.zoom = max(0.25, state.zoom - 0.25)
                        }
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .help(OrbitL10n.tr("Zoom Out (-)"))

                    Button {
                        fitToWindow()
                    } label: {
                        Text("\(Int((effectiveZoom * 100).rounded()))%")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgSecondary)
                            .frame(minWidth: 44)
                    }
                    .buttonStyle(.borderless)
                    .help(OrbitL10n.tr("Reset Zoom (0)"))

                    Button {
                        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                            state.zoom = min(4.0, state.zoom + 0.25)
                        }
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .buttonStyle(.borderless)
                    .help(OrbitL10n.tr("Zoom In (+)"))

                    Button(OrbitL10n.tr("Fit")) {
                        fitToWindow()
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .medium))
                }

                Rectangle()
                    .fill(palette.hairline)
                    .frame(width: 0.5, height: 14)
                    .padding(.horizontal, 4)

                Button {
                    copyText(svg, tag: "svg")
                } label: {
                    Label(
                        copiedMode == "svg" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy SVG"),
                        systemImage: copiedMode == "svg" ? "checkmark" : "doc.on.doc"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(copiedMode == "svg" ? palette.added : palette.fgSecondary)
                }
                .buttonStyle(.borderless)

                Button(action: onSaveSVG) {
                    Label(OrbitL10n.tr("Save SVG…"), systemImage: "square.and.arrow.down")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.borderless)

                Button {
                    copyText(rawSource, tag: "source")
                } label: {
                    Label(
                        copiedMode == "source" ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Source"),
                        systemImage: copiedMode == "source" ? "checkmark" : "chevron.left.forwardslash.chevron.right"
                    )
                    .font(.system(size: 11.5))
                    .foregroundStyle(copiedMode == "source" ? palette.added : palette.fgSecondary)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(palette.drawer)

            Rectangle()
                .fill(palette.hairline)
                .frame(height: 0.5)

            GeometryReader { proxy in
                ZStack {
                    palette.canvas

                    if let image = state.highResImage {
                        let baseSize = fittedSize(contentSize: state.logicalSize, in: proxy.size, padding: 48)
                        Image(nsImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: baseSize.width, height: baseSize.height)
                            .padding(24)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(palette.elevated)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                            .scaleEffect(effectiveZoom)
                            .offset(effectivePan)
                            .frame(width: proxy.size.width, height: proxy.size.height)
                    } else {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            gestureMagnification = value
                        }
                        .onEnded { value in
                            state.zoom = min(4.0, max(0.25, state.zoom * value))
                            gestureMagnification = 1.0
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 2)
                        .onChanged { value in
                            dragDelta = value.translation
                        }
                        .onEnded { value in
                            state.pan = CGSize(
                                width: state.pan.width + value.translation.width,
                                height: state.pan.height + value.translation.height
                            )
                            dragDelta = .zero
                        }
                )
                .onTapGesture(count: 2) {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                        if abs(state.zoom - 1.0) > 0.05 || state.pan != .zero {
                            state.zoom = 1.0
                            state.pan = .zero
                        } else {
                            state.zoom = 1.85
                        }
                    }
                }
                .clipped()
            }
        }
        .environment(\.orbitPalette, palette)
        .onExitCommand { onClose() }
        .onDisappear {
            resetCopyTask?.cancel()
        }
    }

    private func fitToWindow() {
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            state.zoom = 1.0
            gestureMagnification = 1.0
            state.pan = .zero
            dragDelta = .zero
        }
    }

    private func copyText(_ text: String, tag: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copiedMode = tag
        resetCopyTask?.cancel()
        resetCopyTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                copiedMode = nil
            }
        }
    }

    private func fittedSize(contentSize: CGSize, in viewport: CGSize, padding: CGFloat) -> CGSize {
        let availW = max(180, viewport.width - padding * 2)
        let availH = max(140, viewport.height - padding * 2)
        guard contentSize.width > 0, contentSize.height > 0 else {
            return CGSize(width: min(720, availW), height: min(440, availH))
        }
        let scale = min(availW / contentSize.width, availH / contentSize.height, 1.5)
        return CGSize(width: contentSize.width * scale, height: contentSize.height * scale)
    }
}

// MARK: - Real LaTeX / MathML Renderer (256-Entry LRU + Native WebKit MathML Snapshotter)

@MainActor
public final class OrbitMathLatexRenderer {
    public static let shared = OrbitMathLatexRenderer(capacity: 256)

    public struct CacheKey: Hashable, Sendable {
        public let latex: String
        public let isDisplay: Bool
        public let isDark: Bool
        public let fontSizeTenths: Int

        public init(latex: String, isDisplay: Bool, isDark: Bool, fontSize: CGFloat) {
            self.latex = latex
            self.isDisplay = isDisplay
            self.isDark = isDark
            self.fontSizeTenths = Int((fontSize * 10).rounded())
        }
    }

    public struct RenderedMath {
        public let image: NSImage
        public let logicalSize: CGSize
    }

    public let capacity: Int
    private var entries: [CacheKey: RenderedMath] = [:]
    private var order: [CacheKey] = []
    private var inFlight: [CacheKey: Task<RenderedMath?, Never>] = [:]
    private var inFlightWaiters: [CacheKey: Int] = [:]

    public init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    /// Side-effect-free O(1) cache lookup safe inside SwiftUI `body` / computed properties.
    public func peekCached(latex: String, isDisplay: Bool, isDark: Bool, fontSize: CGFloat) -> RenderedMath? {
        let key = CacheKey(latex: latex, isDisplay: isDisplay, isDark: isDark, fontSize: fontSize)
        return entries[key]
    }

    public func cached(latex: String, isDisplay: Bool, isDark: Bool, fontSize: CGFloat) -> RenderedMath? {
        let key = CacheKey(latex: latex, isDisplay: isDisplay, isDark: isDark, fontSize: fontSize)
        guard let hit = entries[key] else { return nil }
        if let idx = order.firstIndex(of: key), idx + 1 < order.count {
            order.remove(at: idx)
            order.append(key)
        }
        return hit
    }

    public func clearCache() {
        entries.removeAll()
        order.removeAll()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        inFlightWaiters.removeAll()
    }

    public func render(
        latex: String,
        mathMl: String? = nil,
        isDisplay: Bool,
        isDark: Bool,
        fontSize: CGFloat
    ) async -> RenderedMath? {
        let trimmed = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !Task.isCancelled else { return nil }
        let key = CacheKey(latex: trimmed, isDisplay: isDisplay, isDark: isDark, fontSize: fontSize)
        if let hit = cached(latex: trimmed, isDisplay: isDisplay, isDark: isDark, fontSize: fontSize) {
            return hit
        }

        let task: Task<RenderedMath?, Never>
        if let existing = inFlight[key] {
            task = existing
        } else {
            let created = Task<RenderedMath?, Never> { @MainActor [weak self] in
                guard let self else { return nil }
                let resolvedMathML = await Self.resolveSanitizedMathML(
                    latex: trimmed,
                    providedMathML: mathMl,
                    isDisplay: isDisplay
                )
                guard !Task.isCancelled, let resolvedMathML else {
                    self.inFlight.removeValue(forKey: key)
                    self.inFlightWaiters.removeValue(forKey: key)
                    return nil
                }

                let snap = await OrbitOffscreenWebKitSnapshotter.shared.snapshotMathML(
                    resolvedMathML,
                    isDisplay: isDisplay,
                    fontSize: fontSize,
                    isDark: isDark
                )
                self.inFlight.removeValue(forKey: key)
                self.inFlightWaiters.removeValue(forKey: key)
                guard !Task.isCancelled, let snap else { return nil }
                let rendered = RenderedMath(image: snap.image, logicalSize: snap.logicalSize)
                self.store(rendered, for: key)
                return rendered
            }
            inFlight[key] = created
            task = created
        }

        inFlightWaiters[key, default: 0] += 1
        return await withTaskCancellationHandler {
            let result = await task.value
            if let waiters = inFlightWaiters[key] {
                if waiters <= 1 {
                    inFlightWaiters.removeValue(forKey: key)
                } else {
                    inFlightWaiters[key] = waiters - 1
                }
            }
            return result
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let remaining = (self.inFlightWaiters[key] ?? 1) - 1
                if remaining <= 0 {
                    self.inFlightWaiters.removeValue(forKey: key)
                    self.inFlight.removeValue(forKey: key)?.cancel()
                } else {
                    self.inFlightWaiters[key] = remaining
                }
            }
        }
    }

    private func store(_ value: RenderedMath, for key: CacheKey) {
        if entries[key] != nil {
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
        } else if entries.count >= capacity, !order.isEmpty {
            let oldest = order.removeFirst()
            entries.removeValue(forKey: oldest)
        }
        order.append(key)
        entries[key] = value
    }

    private static func resolveSanitizedMathML(
        latex: String,
        providedMathML: String?,
        isDisplay: Bool
    ) async -> String? {
        if let provided = providedMathML?.trimmingCharacters(in: .whitespacesAndNewlines),
           !provided.isEmpty {
            let clean: String? = await Task.detached(priority: .userInitiated) {
                sanitizeMathML(provided, isDisplay: isDisplay)
            }.value
            if let clean {
                return clean
            }
        }
        guard !Task.isCancelled else { return nil }

        // Try Rust's full LaTeX-to-MathML compiler off-main via OrbitCoreExecutor when available.
        let ffiMathML: String? = await OrbitCoreExecutor.shared.runCancellable(lane: .utility) {
            let wrapped = isDisplay ? "$$\n\(latex)\n$$" : "$\(latex)$"
            let blocks = parseMarkdownPreview(markdown: wrapped, streaming: false)
            for block in blocks {
                switch block {
                case let .mathBlock(_, mml, _, _):
                    if !mml.isEmpty { return mml }
                case let .paragraph(spans):
                    for span in spans {
                        if let mml = span.mathMl, !mml.isEmpty {
                            return mml
                        }
                    }
                default:
                    continue
                }
            }
            return ""
        }
        guard !Task.isCancelled else { return nil }

        return await Task.detached(priority: .userInitiated) {
            if let ffiMathML, !ffiMathML.isEmpty, let clean = sanitizeMathML(ffiMathML, isDisplay: isDisplay) {
                return clean
            }
            // Pure-Swift LaTeX -> MathML compiler fallback (zero external dependencies; strictly fail-closed).
            let compiled = latexToMathML(latex, isDisplay: isDisplay)
            return sanitizeMathML(compiled, isDisplay: isDisplay)
        }.value
    }

    // MARK: - Strict MathML XML Sanitizer (Allowlist matching `apps/desktop/src/components/math-block.tsx`)

    private static let allowedMathMLTags: Set<String> = [
        "math", "mrow", "mi", "mn", "mo", "mtext", "mspace",
        "mfrac", "msqrt", "mroot", "msub", "msup", "msubsup",
        "munder", "mover", "munderover", "mtable", "mtr", "mtd",
        "mstyle", "mphantom", "mpadded", "menclose", "mfenced",
    ]

    private static let allowedMathMLAttrs: Set<String> = [
        "display", "mathvariant", "stretchy", "fence", "form",
        "lspace", "rspace", "movablelimits", "largeop", "linethickness",
        "accent", "accentunder", "width", "displaystyle", "scriptlevel",
        "columnalign", "rowalign", "open", "close", "separators", "notation",
    ]

    public nonisolated static func sanitizeMathML(_ raw: String, isDisplay: Bool = true) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        let delegate = MathMLSanitizerDelegate(isDisplay: isDisplay)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), delegate.didSeeRootMath, !delegate.failed else {
            return nil
        }
        return delegate.output
    }

    private final class MathMLSanitizerDelegate: NSObject, XMLParserDelegate {
        let isDisplay: Bool
        var output: String = ""
        var didSeeRootMath: Bool = false
        var failed: Bool = false
        private var depth: Int = 0
        private var openStack: [String?] = []

        init(isDisplay: Bool) {
            self.isDisplay = isDisplay
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            depth += 1
            if depth > 80 {
                failed = true
                parser.abortParsing()
                return
            }
            let local = (elementName.split(separator: ":").last.map(String.init) ?? elementName).lowercased()
            guard OrbitMathLatexRenderer.allowedMathMLTags.contains(local) else {
                openStack.append(nil)
                return
            }
            if local == "math" {
                didSeeRootMath = true
            }
            openStack.append(local)
            output.append("<")
            output.append(local)
            if local == "math" {
                output.append(#" xmlns="http://www.w3.org/1998/Math/MathML""#)
                if attributeDict["display"] == nil {
                    output.append(isDisplay ? #" display="block""# : #" display="inline""#)
                }
            }
            for (rawKey, rawVal) in attributeDict {
                let key = rawKey.lowercased()
                if key == "style" {
                    if let safeStyle = Self.sanitizeStyle(rawVal) {
                        output.append(#" style=""#)
                        output.append(OrbitMathLatexRenderer.escapeXML(safeStyle))
                        output.append(#"""#)
                    }
                    continue
                }
                guard OrbitMathLatexRenderer.allowedMathMLAttrs.contains(key) else { continue }
                output.append(" ")
                output.append(key)
                output.append(#"=""#)
                output.append(OrbitMathLatexRenderer.escapeXML(rawVal))
                output.append(#"""#)
            }
            output.append(">")
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard openStack.last.flatMap({ $0 }) != nil else { return }
            output.append(OrbitMathLatexRenderer.escapeXML(string))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            depth = max(0, depth - 1)
            guard let popped = openStack.popLast(), let tag = popped else { return }
            output.append("</")
            output.append(tag)
            output.append(">")
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        private static func sanitizeStyle(_ raw: String) -> String? {
            var safe: [String] = []
            for decl in raw.split(separator: ";") {
                let parts = decl.split(separator: ":", maxSplits: 1).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
                guard parts.count == 2 else { continue }
                switch (parts[0], parts[1]) {
                case ("font-weight", "700"), ("font-weight", "bold"):
                    safe.append("font-weight:700")
                case ("font-style", "italic"):
                    safe.append("font-style:italic")
                case ("text-align", "left"), ("text-align", "right"), ("text-align", "center"):
                    safe.append("text-align:\(parts[1])")
                default:
                    continue
                }
            }
            return safe.isEmpty ? nil : safe.joined(separator: ";")
        }
    }

    // MARK: - Typographic Unicode Math Fallback (Instant Synchronous Preview)

    public nonisolated static func latexToUnicodeFallback(_ latex: String) -> String {
        var text = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // Strip display delimiters if passed directly
        if text.hasPrefix("$$") && text.hasSuffix("$$") && text.count >= 4 {
            text = String(text.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if text.hasPrefix("$") && text.hasSuffix("$") && text.count >= 2 {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Clean `\frac{a}{b}` and `\sqrt{x}` before symbol replacement
        text = replaceBinaryMacro(in: text, names: ["frac", "dfrac", "tfrac"]) { num, den in
            let a = num.count <= 2 ? num : "(\(num))"
            let b = den.count <= 2 ? den : "(\(den))"
            return "\(a)/\(b)"
        }
        text = replaceBinaryMacro(in: text, names: ["binom"]) { n, k in
            "C(\(n), \(k))"
        }
        text = replaceUnaryMacro(in: text, names: ["sqrt"]) { inner in
            inner.count <= 1 ? "√\(inner)" : "√(\(inner))"
        }
        text = replaceUnaryMacro(in: text, names: ["mathbb"]) { inner in
            switch inner {
            case "R": return "ℝ"
            case "N": return "ℕ"
            case "Z": return "ℤ"
            case "Q": return "ℚ"
            case "C": return "ℂ"
            case "E": return "𝔼"
            case "P": return "ℙ"
            default: return inner
            }
        }
        text = replaceUnaryMacro(in: text, names: ["text", "textrm", "mathrm", "mathbf", "boldsymbol", "mathit", "mathsf", "mathtt", "operatorname"]) { $0 }
        text = replaceUnaryMacro(in: text, names: ["bar", "overline"]) { "\($0)̄" }
        text = replaceUnaryMacro(in: text, names: ["hat"]) { "\($0)̂" }
        text = replaceUnaryMacro(in: text, names: ["vec"]) { "\($0)⃗" }
        text = replaceUnaryMacro(in: text, names: ["tilde"]) { "\($0)̃" }

        // Replace LaTeX control words (longest first)
        for (cmd, sym) in sortedSymbolReplacements {
            text = replaceCommand(cmd, with: sym, in: text)
        }

        // Remove sizing / spacing directives
        for noise in ["\\left", "\\right", "\\big", "\\Big", "\\bigg", "\\Bigg", "\\displaystyle", "\\textstyle"] {
            text = text.replacingOccurrences(of: noise, with: "")
        }
        text = text
            .replacingOccurrences(of: "\\quad", with: "  ")
            .replacingOccurrences(of: "\\qquad", with: "    ")
            .replacingOccurrences(of: "\\,", with: " ")
            .replacingOccurrences(of: "\\;", with: " ")
            .replacingOccurrences(of: "\\:", with: " ")
            .replacingOccurrences(of: "\\!", with: "")
            .replacingOccurrences(of: "\\{", with: "{")
            .replacingOccurrences(of: "\\}", with: "}")
            .replacingOccurrences(of: "\\\\", with: "\n")

        text = convertScriptsToUnicode(text)
        text = text.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Pure-Swift LaTeX -> MathML Compiler

    public nonisolated static func latexToMathML(_ latex: String, isDisplay: Bool) -> String {
        var source = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.hasPrefix("$$") && source.hasSuffix("$$") && source.count >= 4 {
            source = String(source.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if source.hasPrefix("$") && source.hasSuffix("$") && source.count >= 2 {
            source = String(source.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var parser = LatexMathMLParser(source: source, isDisplay: isDisplay)
        let inner = parser.parseExpression(stopAt: nil)
        let displayAttr = isDisplay ? "block" : "inline"
        return #"<math xmlns="http://www.w3.org/1998/Math/MathML" display="\#(displayAttr)"><mrow>\#(inner)</mrow></math>"#
    }

    private struct LatexMathMLParser {
        let chars: [Character]
        let isDisplay: Bool
        var index: Int = 0

        init(source: String, isDisplay: Bool) {
            self.chars = Array(source)
            self.isDisplay = isDisplay
        }

        private var isAtEnd: Bool { index >= chars.count }

        private mutating func skipSpaces() {
            while index < chars.count && (chars[index] == " " || chars[index] == "\t" || chars[index] == "\n" || chars[index] == "\r") {
                index += 1
            }
        }

        private func peekCommandName(from start: Int) -> String? {
            guard start < chars.count && chars[start] == "\\" else { return nil }
            var i = start + 1
            guard i < chars.count else { return nil }
            if !chars[i].isLetter {
                return String(chars[i])
            }
            while i < chars.count && chars[i].isLetter {
                i += 1
            }
            return String(chars[(start + 1)..<i])
        }

        mutating func parseExpression(stopAt: Set<String>?) -> String {
            var out = ""
            while !isAtEnd {
                skipSpaces()
                guard !isAtEnd else { break }

                if let stopAt {
                    if stopAt.contains("}") && chars[index] == "}" { break }
                    if stopAt.contains("&") && chars[index] == "&" { break }
                    if stopAt.contains("\\\\") && chars[index] == "\\" && index + 1 < chars.count && chars[index + 1] == "\\" {
                        break
                    }
                    if let cmd = peekCommandName(from: index), stopAt.contains("\\\(cmd)") {
                        break
                    }
                }

                let atom = parseAtomWithScripts()
                out.append(atom)
            }
            return out
        }

        private mutating func parseAtomWithScripts() -> String {
            let (base, isLargeOp) = parseAtom()
            var subExpr: String?
            var supExpr: String?

            while true {
                skipSpaces()
                guard !isAtEnd else { break }
                if chars[index] == "_" && subExpr == nil {
                    index += 1
                    subExpr = parseRequiredGroupOrAtom()
                } else if chars[index] == "^" && supExpr == nil {
                    index += 1
                    supExpr = parseRequiredGroupOrAtom()
                } else {
                    break
                }
            }

            let useUnderOver = isLargeOp && isDisplay
            if let subExpr, let supExpr {
                return useUnderOver
                    ? "<munderover>\(base)\(subExpr)\(supExpr)</munderover>"
                    : "<msubsup>\(base)\(subExpr)\(supExpr)</msubsup>"
            } else if let subExpr {
                return useUnderOver
                    ? "<munder>\(base)\(subExpr)</munder>"
                    : "<msub>\(base)\(subExpr)</msub>"
            } else if let supExpr {
                return useUnderOver
                    ? "<mover>\(base)\(supExpr)</mover>"
                    : "<msup>\(base)\(supExpr)</msup>"
            }
            return base
        }

        private mutating func parseRequiredGroupOrAtom() -> String {
            skipSpaces()
            guard !isAtEnd else { return "<mrow></mrow>" }
            if chars[index] == "{" {
                index += 1
                let inner = parseExpression(stopAt: ["}"])
                if !isAtEnd && chars[index] == "}" { index += 1 }
                return "<mrow>\(inner)</mrow>"
            }
            return parseAtom().0
        }

        private mutating func parseOptionalBracketGroup() -> String? {
            skipSpaces()
            guard !isAtEnd && chars[index] == "[" else { return nil }
            index += 1
            var buf = ""
            var depth = 0
            while !isAtEnd {
                let c = chars[index]
                if c == "]" && depth == 0 {
                    index += 1
                    break
                }
                if c == "[" { depth += 1 }
                else if c == "]" { depth -= 1 }
                buf.append(c)
                index += 1
            }
            var sub = LatexMathMLParser(source: buf, isDisplay: false)
            return "<mrow>\(sub.parseExpression(stopAt: nil))</mrow>"
        }

        private mutating func parseRawBracedText() -> String {
            skipSpaces()
            guard !isAtEnd && chars[index] == "{" else { return "" }
            index += 1
            var buf = ""
            var depth = 0
            while !isAtEnd {
                let c = chars[index]
                if c == "}" && depth == 0 {
                    index += 1
                    break
                }
                if c == "{" { depth += 1 }
                else if c == "}" { depth -= 1 }
                buf.append(c)
                index += 1
            }
            return buf
        }

        private mutating func parseAtom() -> (String, Bool) {
            skipSpaces()
            guard !isAtEnd else { return ("", false) }
            let ch = chars[index]

            if ch == "{" {
                index += 1
                let inner = parseExpression(stopAt: ["}"])
                if !isAtEnd && chars[index] == "}" { index += 1 }
                return ("<mrow>\(inner)</mrow>", false)
            }

            if ch == "}" {
                index += 1
                return ("", false)
            }

            if ch == "\\" {
                return parseCommand()
            }

            if ch.isNumber {
                var num = ""
                while !isAtEnd && (chars[index].isNumber || chars[index] == ".") {
                    num.append(chars[index])
                    index += 1
                }
                return ("<mn>\(OrbitMathLatexRenderer.escapeXML(num))</mn>", false)
            }

            if ch.isLetter {
                index += 1
                return ("<mi>\(OrbitMathLatexRenderer.escapeXML(String(ch)))</mi>", false)
            }

            index += 1
            let escaped = OrbitMathLatexRenderer.escapeXML(String(ch))
            if ch == "'" {
                return ("<mo>′</mo>", false)
            }
            return ("<mo>\(escaped)</mo>", false)
        }

        private mutating func parseCommand() -> (String, Bool) {
            index += 1 // skip '\'
            guard !isAtEnd else { return ("", false) }

            let first = chars[index]
            if !first.isLetter {
                index += 1
                switch first {
                case ",", ";", ":", " ":
                    return (#"<mspace width="0.18em"></mspace>"#, false)
                case "!":
                    return ("", false)
                case "{", "}":
                    return ("<mo>\(first)</mo>", false)
                case "|":
                    return ("<mo>‖</mo>", false)
                case "\\":
                    return ("<mspace width=\"0.4em\"></mspace>", false)
                default:
                    return ("<mo>\(OrbitMathLatexRenderer.escapeXML(String(first)))</mo>", false)
                }
            }

            var name = ""
            while !isAtEnd && chars[index].isLetter {
                name.append(chars[index])
                index += 1
            }

            switch name {
            case "frac", "dfrac", "tfrac":
                let num = parseRequiredGroupOrAtom()
                let den = parseRequiredGroupOrAtom()
                return ("<mfrac>\(num)\(den)</mfrac>", false)

            case "binom":
                let top = parseRequiredGroupOrAtom()
                let bot = parseRequiredGroupOrAtom()
                return (#"<mrow><mo stretchy="true">(</mo><mfrac linethickness="0">\#(top)\#(bot)</mfrac><mo stretchy="true">)</mo></mrow>"#, false)

            case "sqrt":
                if let degree = parseOptionalBracketGroup() {
                    let body = parseRequiredGroupOrAtom()
                    return ("<mroot>\(body)\(degree)</mroot>", false)
                } else {
                    let body = parseRequiredGroupOrAtom()
                    return ("<msqrt>\(body)</msqrt>", false)
                }

            case "text", "textrm", "mbox":
                let text = parseRawBracedText()
                return ("<mtext>\(OrbitMathLatexRenderer.escapeXML(text))</mtext>", false)

            case "mathrm", "operatorname":
                let text = parseRawBracedText()
                return (#"<mi mathvariant="normal">\#(OrbitMathLatexRenderer.escapeXML(text))</mi>"#, false)

            case "mathbf", "boldsymbol":
                let inner = parseRequiredGroupOrAtom()
                return (#"<mstyle mathvariant="bold">\#(inner)</mstyle>"#, false)

            case "mathit":
                let inner = parseRequiredGroupOrAtom()
                return (#"<mstyle mathvariant="italic">\#(inner)</mstyle>"#, false)

            case "mathbb":
                let text = parseRawBracedText()
                let mapped: String = switch text {
                case "R": "ℝ"
                case "N": "ℕ"
                case "Z": "ℤ"
                case "Q": "ℚ"
                case "C": "ℂ"
                case "E": "𝔼"
                case "P": "ℙ"
                default: text
                }
                return (#"<mi mathvariant="double-struck">\#(OrbitMathLatexRenderer.escapeXML(mapped))</mi>"#, false)

            case "hat":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>^</mo></mover>"#, false)

            case "bar", "overline":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>¯</mo></mover>"#, false)

            case "underline":
                let body = parseRequiredGroupOrAtom()
                return (#"<munder accentunder="true">\#(body)<mo>_</mo></munder>"#, false)

            case "vec":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>→</mo></mover>"#, false)

            case "tilde":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>~</mo></mover>"#, false)

            case "dot":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>˙</mo></mover>"#, false)

            case "ddot":
                let body = parseRequiredGroupOrAtom()
                return (#"<mover accent="true">\#(body)<mo>¨</mo></mover>"#, false)

            case "left":
                let openDelim = parseDelimiter()
                let body = parseExpression(stopAt: ["\\right"])
                if peekCommandName(from: index) == "right" {
                    index += 6 // "\right"
                }
                let closeDelim = parseDelimiter()
                let openTag = openDelim.isEmpty ? "" : #"<mo stretchy="true">\#(OrbitMathLatexRenderer.escapeXML(openDelim))</mo>"#
                let closeTag = closeDelim.isEmpty ? "" : #"<mo stretchy="true">\#(OrbitMathLatexRenderer.escapeXML(closeDelim))</mo>"#
                return ("<mrow>\(openTag)\(body)\(closeTag)</mrow>", false)

            case "right":
                _ = parseDelimiter()
                return ("", false)

            case "begin":
                let envName = parseRawBracedText()
                return (parseEnvironment(named: envName), false)

            case "quad":
                return (#"<mspace width="1em"></mspace>"#, false)

            case "qquad":
                return (#"<mspace width="2em"></mspace>"#, false)

            case "displaystyle", "textstyle", "scriptstyle", "limits", "nolimits":
                return ("", false)

            case "sum", "prod", "coprod", "bigcup", "bigcap", "bigoplus", "bigotimes", "lim", "limsup", "liminf", "sup", "inf", "max", "min", "argmax", "argmin":
                let sym = OrbitMathLatexRenderer.symbolMap[name] ?? name
                let isWord = ["lim", "limsup", "liminf", "sup", "inf", "max", "min", "argmax", "argmin"].contains(name)
                if isWord {
                    return (#"<mo movablelimits="true">\#(OrbitMathLatexRenderer.escapeXML(sym))</mo>"#, true)
                }
                return (#"<mo largeop="true" movablelimits="true">\#(OrbitMathLatexRenderer.escapeXML(sym))</mo>"#, true)

            case "int", "iint", "iiint", "oint":
                let sym = OrbitMathLatexRenderer.symbolMap[name] ?? "∫"
                return (#"<mo largeop="true">\#(OrbitMathLatexRenderer.escapeXML(sym))</mo>"#, false)

            case "sin", "cos", "tan", "cot", "sec", "csc", "arcsin", "arccos", "arctan", "sinh", "cosh", "tanh", "log", "ln", "exp", "det", "gcd", "deg", "dim", "hom", "ker", "Pr":
                return (#"<mi mathvariant="normal">\#(name)</mi>"#, false)

            default:
                if let sym = OrbitMathLatexRenderer.symbolMap[name] {
                    let isGreekOrIdent = OrbitMathLatexRenderer.greekCommands.contains(name)
                    let tag = isGreekOrIdent ? "mi" : "mo"
                    return ("<\(tag)>\(OrbitMathLatexRenderer.escapeXML(sym))</\(tag)>", false)
                }
                return (#"<mi mathvariant="normal">\#(OrbitMathLatexRenderer.escapeXML(name))</mi>"#, false)
            }
        }

        private mutating func parseDelimiter() -> String {
            skipSpaces()
            guard !isAtEnd else { return "" }
            let c = chars[index]
            if c == "." {
                index += 1
                return ""
            }
            if c == "\\" {
                index += 1
                guard !isAtEnd else { return "" }
                if !chars[index].isLetter {
                    let sym = String(chars[index])
                    index += 1
                    return sym == "|" ? "‖" : sym
                }
                var name = ""
                while !isAtEnd && chars[index].isLetter {
                    name.append(chars[index])
                    index += 1
                }
                return OrbitMathLatexRenderer.symbolMap[name] ?? name
            }
            index += 1
            return String(c)
        }

        private mutating func parseEnvironment(named envName: String) -> String {
            var rows: [[String]] = []
            var currentRow: [String] = []
            let stopTokens: Set<String> = ["&", "\\\\", "\\end"]

            while !isAtEnd {
                let cell = parseExpression(stopAt: stopTokens)
                currentRow.append(cell)
                skipSpaces()
                guard !isAtEnd else { break }

                if chars[index] == "&" {
                    index += 1
                    continue
                }
                if chars[index] == "\\" && index + 1 < chars.count && chars[index + 1] == "\\" {
                    index += 2
                    rows.append(currentRow)
                    currentRow = []
                    continue
                }
                if peekCommandName(from: index) == "end" {
                    index += 4 // "\end"
                    _ = parseRawBracedText()
                    break
                }
                break
            }
            if !currentRow.isEmpty {
                rows.append(currentRow)
            }

            let tableBody = rows.map { cols in
                let tds = cols.map { "<mtd>\($0)</mtd>" }.joined()
                return "<mtr>\(tds)</mtr>"
            }.joined()
            let table = "<mtable>\(tableBody)</mtable>"

            switch envName {
            case "pmatrix":
                return #"<mrow><mo stretchy="true">(</mo>\#(table)<mo stretchy="true">)</mo></mrow>"#
            case "bmatrix":
                return #"<mrow><mo stretchy="true">[</mo>\#(table)<mo stretchy="true">]</mo></mrow>"#
            case "Bmatrix":
                return #"<mrow><mo stretchy="true">{</mo>\#(table)<mo stretchy="true">}</mo></mrow>"#
            case "vmatrix":
                return #"<mrow><mo stretchy="true">|</mo>\#(table)<mo stretchy="true">|</mo></mrow>"#
            case "Vmatrix":
                return #"<mrow><mo stretchy="true">‖</mo>\#(table)<mo stretchy="true">‖</mo></mrow>"#
            case "cases":
                return #"<mrow><mo stretchy="true">{</mo>\#(table)</mrow>"#
            default:
                return table
            }
        }
    }

    // MARK: - Symbol Tables & Macro Helpers

    private nonisolated static let greekCommands: Set<String> = [
        "alpha", "beta", "gamma", "delta", "epsilon", "varepsilon", "zeta", "eta",
        "theta", "vartheta", "iota", "kappa", "lambda", "mu", "nu", "xi",
        "pi", "varpi", "rho", "varrho", "sigma", "varsigma", "tau", "upsilon",
        "phi", "varphi", "chi", "psi", "omega",
        "Gamma", "Delta", "Theta", "Lambda", "Xi", "Pi", "Sigma", "Upsilon", "Phi", "Psi", "Omega",
        "hbar", "ell", "infty", "emptyset", "varnothing",
    ]

    private nonisolated static let symbolMap: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ",
        "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
        "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ",
        "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ",
        "phi": "ϕ", "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ",
        "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
        "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "sum": "∑", "prod": "∏", "coprod": "∐",
        "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮",
        "infty": "∞", "partial": "∂", "nabla": "∇", "hbar": "ℏ", "ell": "ℓ",
        "pm": "±", "mp": "∓", "times": "×", "div": "÷", "cdot": "·", "ast": "∗", "star": "⋆",
        "circ": "∘", "bullet": "•", "oplus": "⊕", "otimes": "⊗", "odot": "⊙",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
        "approx": "≈", "equiv": "≡", "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝",
        "ll": "≪", "gg": "≫", "doteq": "≐",
        "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "supset": "⊃",
        "subseteq": "⊆", "supseteq": "⊇", "cup": "∪", "cap": "∩",
        "bigcup": "⋃", "bigcap": "⋂", "setminus": "∖", "emptyset": "∅", "varnothing": "∅",
        "forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "lnot": "¬",
        "land": "∧", "wedge": "∧", "lor": "∨", "vee": "∨", "top": "⊤", "bot": "⊥",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "leftrightarrow": "↔",
        "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔", "iff": "⇔",
        "implies": "⇒", "mapsto": "↦", "uparrow": "↑", "downarrow": "↓",
        "cdots": "⋯", "ldots": "…", "dots": "…", "vdots": "⋮", "ddots": "⋱",
        "langle": "⟨", "rangle": "⟩", "lceil": "⌈", "rceil": "⌉", "lfloor": "⌊", "rfloor": "⌋",
        "angle": "∠", "perp": "⊥", "parallel": "∥", "therefore": "∴", "because": "∵",
        "degree": "°", "prime": "′", "mid": "∣",
    ]

    private nonisolated static let sortedSymbolReplacements: [(String, String)] = {
        symbolMap.sorted { $0.key.count > $1.key.count }
    }()

    fileprivate nonisolated static func escapeXML(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.append(ch)
            }
        }
        return out
    }

    private nonisolated static func replaceCommand(_ name: String, with replacement: String, in input: String) -> String {
        let needle = "\\\(name)"
        guard input.contains(needle) else { return input }
        let chars = Array(input)
        let needleChars = Array(needle)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var i = 0
        while i < chars.count {
            if i + needleChars.count <= chars.count {
                var matched = true
                for j in 0..<needleChars.count {
                    if chars[i + j] != needleChars[j] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let nextIdx = i + needleChars.count
                    let boundaryOk = nextIdx >= chars.count || !chars[nextIdx].isLetter
                    if boundaryOk {
                        out.append(contentsOf: replacement)
                        i = nextIdx
                        continue
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return String(out)
    }

    private nonisolated static func extractBracedGroup(from chars: [Character], startingAt start: Int) -> (content: String, nextIndex: Int)? {
        var i = start
        while i < chars.count && chars[i].isWhitespace { i += 1 }
        guard i < chars.count else { return nil }
        if chars[i] != "{" {
            return (String(chars[i]), i + 1)
        }
        i += 1
        let contentStart = i
        var depth = 0
        while i < chars.count {
            if chars[i] == "{" { depth += 1 }
            else if chars[i] == "}" {
                if depth == 0 {
                    return (String(chars[contentStart..<i]), i + 1)
                }
                depth -= 1
            }
            i += 1
        }
        return nil
    }

    private nonisolated static func replaceUnaryMacro(
        in input: String,
        names: [String],
        transform: (String) -> String
    ) -> String {
        var current = input
        for name in names {
            let needle = "\\\(name)"
            while let range = current.range(of: needle) {
                let chars = Array(current)
                let startOffset = current.distance(from: current.startIndex, to: range.lowerBound)
                let afterNeedle = startOffset + needle.count
                guard afterNeedle < chars.count, !chars[afterNeedle].isLetter,
                      let group = extractBracedGroup(from: chars, startingAt: afterNeedle) else {
                    break
                }
                let prefix = String(chars[0..<startOffset])
                let suffix = String(chars[group.nextIndex...])
                current = prefix + transform(group.content) + suffix
            }
        }
        return current
    }

    private nonisolated static func replaceBinaryMacro(
        in input: String,
        names: [String],
        transform: (String, String) -> String
    ) -> String {
        var current = input
        for name in names {
            let needle = "\\\(name)"
            while let range = current.range(of: needle) {
                let chars = Array(current)
                let startOffset = current.distance(from: current.startIndex, to: range.lowerBound)
                let afterNeedle = startOffset + needle.count
                guard afterNeedle < chars.count, !chars[afterNeedle].isLetter,
                      let first = extractBracedGroup(from: chars, startingAt: afterNeedle),
                      let second = extractBracedGroup(from: chars, startingAt: first.nextIndex) else {
                    break
                }
                let prefix = String(chars[0..<startOffset])
                let suffix = String(chars[second.nextIndex...])
                current = prefix + transform(first.content, second.content) + suffix
            }
        }
        return current
    }

    private nonisolated static func convertScriptsToUnicode(_ input: String) -> String {
        let superMap: [Character: Character] = [
            "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
            "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾", "n": "ⁿ", "i": "ⁱ", "x": "ˣ", "T": "ᵀ",
        ]
        let subMap: [Character: Character] = [
            "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
            "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
            "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ",
            "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
        ]
        let chars = Array(input)
        var out = ""
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if (ch == "^" || ch == "_"), let group = extractBracedGroup(from: chars, startingAt: i + 1) {
                let table = ch == "^" ? superMap : subMap
                if !group.content.isEmpty, group.content.allSatisfy({ table[$0] != nil }) {
                    for c in group.content {
                        if let mapped = table[c] { out.append(mapped) }
                    }
                    i = group.nextIndex
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }
}

// MARK: - Native Math Block View (Display & Inline)

struct OrbitMacMathBlockView: View {
    let latex: String
    let isDisplay: Bool
    let fontSize: CGFloat
    let palette: OrbitPalette
    let mathMl: String?
    let unicodeFallback: String?
    let isStreaming: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rendered: OrbitMathLatexRenderer.RenderedMath?
    @State private var isHovered: Bool = false

    init(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        palette: OrbitPalette,
        mathMl: String? = nil,
        unicodeFallback: String? = nil,
        isStreaming: Bool = false
    ) {
        self.latex = latex
        self.isDisplay = isDisplay
        self.fontSize = fontSize
        self.palette = palette
        self.mathMl = mathMl
        self.unicodeFallback = unicodeFallback
        self.isStreaming = isStreaming
    }

    private var cachedHit: OrbitMathLatexRenderer.RenderedMath? {
        OrbitMathLatexRenderer.shared.peekCached(
            latex: latex,
            isDisplay: isDisplay,
            isDark: palette.isDark,
            fontSize: isDisplay ? fontSize * 1.15 : fontSize
        ) ?? rendered
    }

    private var instantFallbackText: String {
        if let fallback = unicodeFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            return fallback
        }
        let converted = OrbitMathLatexRenderer.latexToUnicodeFallback(latex)
        return converted.isEmpty ? latex : converted
    }

    private var taskKey: String {
        "\(latex.hashValue):\(latex.utf8.count):\(isDisplay ? 1 : 0):\(palette.isDark ? 1 : 0):\(Int((fontSize * 10).rounded())):\(isStreaming ? 1 : 0)"
    }

    var body: some View {
        Group {
            if isDisplay {
                displayCard
            } else {
                inlineView
            }
        }
        .task(id: taskKey) {
            let targetSize = isDisplay ? fontSize * 1.15 : fontSize
            if let hit = OrbitMathLatexRenderer.shared.cached(
                latex: latex,
                isDisplay: isDisplay,
                isDark: palette.isDark,
                fontSize: targetSize
            ) {
                rendered = hit
                return
            }
            if isStreaming {
                do {
                    try await Task.sleep(nanoseconds: 280_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
            }
            let result = await OrbitMathLatexRenderer.shared.render(
                latex: latex,
                mathMl: mathMl,
                isDisplay: isDisplay,
                isDark: palette.isDark,
                fontSize: targetSize
            )
            if !Task.isCancelled, let result {
                OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                    rendered = result
                }
            }
        }
    }

    private var displayCard: some View {
        ZStack(alignment: .topTrailing) {
            ScrollView(.horizontal, showsIndicators: false) {
                Group {
                    if let hit = cachedHit {
                        Image(nsImage: hit.image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: hit.logicalSize.width, height: hit.logicalSize.height)
                    } else {
                        Text(instantFallbackText)
                            .font(.system(size: fontSize * 1.12, design: .serif).italic())
                            .foregroundStyle(palette.fgPrimary)
                            .textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(minWidth: 120, maxWidth: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity)

            OrbitMacStageCopyButton(text: latex, label: OrbitL10n.tr("Copy LaTeX"), showTextLabel: true)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(palette.elevated.opacity(0.92), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )
                .padding(7)
                .opacity(isHovered ? 1.0 : 0.0)
                .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.code)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .onHover { hovering in
            isHovered = hovering
        }
        .help(latex)
    }

    private var inlineView: some View {
        Group {
            if let hit = cachedHit {
                Image(nsImage: hit.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: hit.logicalSize.width, height: hit.logicalSize.height)
            } else {
                Text(instantFallbackText)
                    .font(.system(size: fontSize, design: .serif).italic())
                    .foregroundStyle(palette.fgPrimary)
            }
        }
        .help(latex)
    }
}

// MARK: - Native Liquid Glass Inline Artifact Card (`<orbit-artifact ... />`)

struct OrbitMacInlineArtifactCard: View {
    private let store: OrbitMacAppStore?
    let directive: OrbitParsedInlineArtifactDirective
    let palette: OrbitPalette
    let onOpen: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false

    init(
        store: OrbitMacAppStore,
        directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette
    ) {
        self.store = store
        self.directive = directive
        self.palette = palette
        self.onOpen = nil
    }

    init(
        optionalStore: OrbitMacAppStore?,
        directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette,
        onOpen: (() -> Void)? = nil
    ) {
        self.store = optionalStore
        self.directive = directive
        self.palette = palette
        self.onOpen = onOpen
    }

    private var resolvedStore: OrbitMacAppStore? {
        store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
    }

    private var matchedSummary: FfiArtifactSummary? {
        guard let artifacts = resolvedStore?.activeArtifacts, !artifacts.isEmpty else { return nil }
        if let id = directive.id, !id.isEmpty,
           let byId = artifacts.first(where: { $0.artifactId == id }) {
            return byId
        }
        if let title = directive.title, !title.isEmpty,
           let byTitle = artifacts.first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
            return byTitle
        }
        return nil
    }

    private var displayTitle: String {
        if let title = directive.title, !title.isEmpty { return title }
        if let summary = matchedSummary, !summary.title.isEmpty { return summary.title }
        if let id = directive.id, !id.isEmpty { return id }
        return OrbitL10n.tr("Artifact")
    }

    private var subtitleText: String {
        if let summary = matchedSummary {
            if let lang = summary.language, !lang.isEmpty {
                return "\(OrbitL10n.tr("Artifact")) · \(lang)"
            }
            if let mime = summary.mimeType, !mime.isEmpty {
                return "\(OrbitL10n.tr("Artifact")) · \(mime)"
            }
        }
        if let uri = directive.resourceUri, !uri.isEmpty {
            return uri
        }
        if let id = directive.id, !id.isEmpty {
            return "\(OrbitL10n.tr("Artifact")) · \(id)"
        }
        return OrbitL10n.tr("Open in Artifacts")
    }

    private var iconName: String {
        let lowerUri = (directive.resourceUri ?? matchedSummary?.mimeType ?? "").lowercased()
        if lowerUri.contains("html") || lowerUri.contains("ui://") {
            return "macwindow"
        }
        if lowerUri.contains("svg") || lowerUri.contains("image") || lowerUri.contains("chart") {
            return "chart.xyaxis.line"
        }
        if lowerUri.contains("markdown") || lowerUri.contains("doc") {
            return "doc.richtext"
        }
        return "sparkles.rectangle.stack"
    }

    var body: some View {
        Button {
            if let onOpen {
                onOpen()
            } else {
                openArtifactInInspector()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 30, height: 30)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("Open"))
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: 440, alignment: .leading)
            .orbitLiquidGlassSurface(cornerRadius: 11, interactive: true)
            .scaleEffect(isHovered ? 1.005 : 1.0)
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(OrbitL10n.fmt("Open artifact %@", displayTitle))
    }

    private func openArtifactInInspector() {
        guard let targetStore = resolvedStore else { return }
        let targetId = directive.id ?? matchedSummary?.artifactId ?? directive.resourceUri
        targetStore.openInspectorTab(.artifacts, title: displayTitle, targetId: targetId)
        if let artifactId = directive.id ?? matchedSummary?.artifactId, !artifactId.isEmpty {
            Task { @MainActor in
                await targetStore.loadArtifactDetail(artifactId: artifactId)
            }
        }
    }
}

// MARK: - Inline Audio / Video Player Card (Play/Pause, Scrubbing, Cite [MM:SS], Expand)

struct OrbitMacInlineMediaPlayerView: View {
    private let store: OrbitMacAppStore?
    let pathOrUrl: String
    let alt: String
    let modality: OrbitMacMediaModality
    let palette: OrbitPalette
    private let onResolveURL: ((String) async -> URL?)?
    private let onExpandOverride: (() -> Void)?
    private let onCiteOverride: ((String, Double) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var resolvedURL: URL?
    @State private var posterURL: URL?
    @State private var didResolve: Bool = false
    @State private var isPlayerActivated: Bool = false
    @State private var player: AVPlayer?
    @State private var isPlaying: Bool = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing: Bool = false
    @State private var scrubPosition: Double = 0
    @State private var timeObserverToken: Any?
    @State private var observedPlayer: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    @State private var durationLoadTask: Task<Void, Never>?
    @State private var justCited: Bool = false
    @State private var citeResetTask: Task<Void, Never>?
    @State private var loadError: String?

    init(
        store: OrbitMacAppStore,
        pathOrUrl: String,
        alt: String,
        modality: OrbitMacMediaModality,
        palette: OrbitPalette
    ) {
        self.store = store
        self.pathOrUrl = pathOrUrl
        self.alt = alt
        self.modality = modality
        self.palette = palette
        self.onResolveURL = nil
        self.onExpandOverride = nil
        self.onCiteOverride = nil
    }

    init(
        optionalStore: OrbitMacAppStore?,
        pathOrUrl: String,
        alt: String,
        modality: OrbitMacMediaModality,
        palette: OrbitPalette,
        onResolveURL: ((String) async -> URL?)? = nil,
        onExpandOverride: (() -> Void)? = nil,
        onCiteOverride: ((String, Double) -> Void)? = nil
    ) {
        self.store = optionalStore
        self.pathOrUrl = pathOrUrl
        self.alt = alt
        self.modality = modality
        self.palette = palette
        self.onResolveURL = onResolveURL
        self.onExpandOverride = onExpandOverride
        self.onCiteOverride = onCiteOverride
    }

    private var resolvedStore: OrbitMacAppStore? {
        store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
    }

    private var displayTitle: String {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty { return trimmedAlt }
        let base = OrbitPathLogic.basename(pathOrUrl)
        return base.isEmpty ? pathOrUrl : base
    }

    private var displayedSeconds: Double {
        isScrubbing ? scrubPosition : currentTime
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if modality == .video {
                videoStageArea
            }
            controlBar
        }
        .frame(maxWidth: modality == .video ? 480 : 440, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onDisappear {
            teardownPlayer()
            citeResetTask?.cancel()
            citeResetTask = nil
        }
        .task(id: pathOrUrl) {
            await resolveMediaAsset()
        }
    }

    @ViewBuilder
    private var videoStageArea: some View {
        ZStack {
            Color.black.opacity(0.92)
            if isPlayerActivated, let player {
                OrbitInlineVideoLayerView(player: player)
            } else if let posterURL {
                AsyncImage(url: posterURL) { phase in
                    switch phase {
                    case let .success(image):
                        image
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    default:
                        videoPosterPlaceholder
                    }
                }
            } else {
                videoPosterPlaceholder
            }

            if !isPlayerActivated {
                Button {
                    activateAndTogglePlay()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 48, height: 48)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.32), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Play video"))
            }
        }
        .frame(height: 240)
        .frame(maxWidth: .infinity)
        .clipped()
    }

    private var videoPosterPlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "film")
                .font(.system(size: 26))
                .foregroundStyle(Color.white.opacity(0.45))
            Text(displayTitle)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.white.opacity(0.65))
                .lineLimit(1)
        }
    }

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    activateAndTogglePlay()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(width: 26, height: 26)
                        .background(palette.primary, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(resolvedURL == nil && didResolve)
                .help(isPlaying ? OrbitL10n.tr("Pause") : OrbitL10n.tr("Play"))

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Image(systemName: modality.symbolName)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.fgMuted)
                        Text(displayTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let loadError {
                        Text(loadError)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)
                    } else {
                        let cur = OrbitMacMediaURLHelper.formatDuration(displayedSeconds)
                        let tot = duration > 0 ? OrbitMacMediaURLHelper.formatDuration(duration) : "--:--"
                        Text("\(cur) / \(tot)")
                            .font(.system(size: 10.5, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                    }
                }

                Spacer(minLength: 6)

                // Cite [MM:SS]
                Button {
                    citeCurrentTimestamp()
                } label: {
                    let stamp = OrbitMacMediaURLHelper.formatDuration(displayedSeconds)
                    HStack(spacing: 4) {
                        Image(systemName: justCited ? "checkmark" : "quote.opening")
                            .font(.system(size: 10, weight: .semibold))
                        Text(justCited ? OrbitL10n.tr("Cited") : "Cite [\(stamp)]")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced).monospacedDigit())
                    }
                    .foregroundStyle(justCited ? palette.added : palette.fgPrimary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Cite current timestamp in Composer"))

                // Expand in Media Preview Lightbox
                Button {
                    expandInPreview()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Expand"))
            }

            // Interactive scrubbing bar
            let maxDuration = max(duration, 0.1)
            Slider(
                value: Binding(
                    get: { min(max(0, displayedSeconds), maxDuration) },
                    set: { next in
                        scrubPosition = next
                        if !isScrubbing {
                            seek(to: next)
                        }
                    }
                ),
                in: 0...maxDuration,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing {
                        seek(to: scrubPosition)
                    }
                }
            )
            .controlSize(.mini)
            .disabled(player == nil && resolvedURL == nil)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(palette.drawer)
    }

    private func resolveMediaAsset() async {
        teardownPlayer()
        isPlayerActivated = false
        currentTime = 0
        duration = 0
        scrubPosition = 0
        resolvedURL = nil
        posterURL = nil
        didResolve = false
        loadError = nil
        let url: URL?
        if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pathOrUrl) {
            url = direct
        } else if let onResolveURL {
            url = await onResolveURL(pathOrUrl)
        } else if let targetStore = resolvedStore {
            url = await targetStore.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
        } else {
            url = nil
        }
        guard !Task.isCancelled else { return }
        resolvedURL = url
        if let url, modality == .video {
            posterURL = OrbitMacMediaURLHelper.videoPosterURL(from: url, maxEdge: 960)
        }
        didResolve = true
        if url == nil {
            loadError = OrbitL10n.tr("Media unavailable")
        }
    }

    private func ensurePlayerPrepared() -> AVPlayer? {
        if let player { return player }
        guard let resolvedURL else { return nil }
        let streamURL = modality == .video
            ? OrbitMacMediaURLHelper.videoStreamURL(from: resolvedURL, fast: true)
            : resolvedURL
        let item = AVPlayerItem(url: streamURL)
        let newPlayer = AVPlayer(playerItem: item)
        player = newPlayer
        isPlayerActivated = true
        observedPlayer = newPlayer

        durationLoadTask?.cancel()
        durationLoadTask = Task { @MainActor in
            do {
                let loadedDuration = try await item.asset.load(.duration)
                guard !Task.isCancelled, player === newPlayer else { return }
                let secs = CMTimeGetSeconds(loadedDuration)
                if secs.isFinite && secs > 0 {
                    duration = secs
                }
            } catch {
                // Duration will also update via periodic observer once stream metadata is ready.
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let secs = CMTimeGetSeconds(time)
            guard secs.isFinite && secs >= 0 else { return }
            Task { @MainActor in
                if !isScrubbing {
                    currentTime = secs
                }
                if duration <= 0, let curItem = player?.currentItem {
                    let dur = CMTimeGetSeconds(curItem.duration)
                    if dur.isFinite && dur > 0 {
                        duration = dur
                    }
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                isPlaying = false
                player?.seek(to: .zero)
                currentTime = 0
            }
        }
        return newPlayer
    }

    private func activateAndTogglePlay() {
        guard let active = ensurePlayerPrepared() else { return }
        if isPlaying {
            active.pause()
            isPlaying = false
        } else {
            active.play()
            isPlaying = true
        }
    }

    private func seek(to seconds: Double) {
        guard let active = ensurePlayerPrepared() else { return }
        let cmTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        active.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    private func citeCurrentTimestamp() {
        let secs = displayedSeconds
        if let onCiteOverride {
            onCiteOverride(pathOrUrl, secs)
        } else {
            resolvedStore?.citeMediaTimestampInComposer(path: pathOrUrl, timestampSeconds: secs)
        }
        justCited = true
        citeResetTask?.cancel()
        citeResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                justCited = false
            }
        }
    }

    private func expandInPreview() {
        player?.pause()
        isPlaying = false
        if let onExpandOverride {
            onExpandOverride()
        } else {
            resolvedStore?.openMediaPreview(pathOrUrl: pathOrUrl, alt: displayTitle, mediaKind: modality.rawValue)
        }
    }

    private func teardownPlayer() {
        durationLoadTask?.cancel()
        durationLoadTask = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let token = timeObserverToken, let owner = observedPlayer {
            owner.removeTimeObserver(token)
        }
        timeObserverToken = nil
        observedPlayer = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
    }
}

private struct OrbitInlineVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> OrbitPlayerLayerHostView {
        let view = OrbitPlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: OrbitPlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class OrbitPlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
