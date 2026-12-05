import CryptoKit
import SwiftUI
import UIKit
import WebKit

// MARK: - Diagram Renderer Environment Key

private struct OrbitDiagramRendererKey: EnvironmentKey {
    static let defaultValue: (@Sendable (FfiDiagramKind, String, Bool) async -> FfiRenderDiagramView?)? = nil
}

extension EnvironmentValues {
    var orbitDiagramRenderer: (@Sendable (FfiDiagramKind, String, Bool) async -> FfiRenderDiagramView?)? {
        get { self[OrbitDiagramRendererKey.self] }
        set { self[OrbitDiagramRendererKey.self] = newValue }
    }
}

// MARK: - Bounded Disk + Memory Diagram Cache (H-18: <= 48 items, <= 8 on memory warning)

struct OrbitCachedDiagramMetadata: Codable, Equatable {
    var width: Float
    var height: Float
    var diagramTypeLabel: String?
    var lastAccessMs: Int64
}

@MainActor
final class OrbitDiagramDiskCache {
    static let shared = OrbitDiagramDiskCache()

    static let maxEntries: Int = 48
    static let memoryWarningRetainEntries: Int = 8

    private final class RenderedBox: NSObject {
        let value: FfiRenderDiagramView
        init(_ value: FfiRenderDiagramView) { self.value = value }
    }

    private let renderedMemoryCache: NSCache<NSString, RenderedBox> = {
        let cache = NSCache<NSString, RenderedBox>()
        cache.countLimit = OrbitDiagramDiskCache.maxEntries
        return cache
    }()

    private let imageMemoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = OrbitDiagramDiskCache.maxEntries
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    private let cacheDirectory: URL
    private let indexUrl: URL
    private let ioQueue = DispatchQueue(label: "orbit.ios.diagram-disk-cache", qos: .utility)
    private var indexByHash: [String: OrbitCachedDiagramMetadata] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDirectory = baseDir.appendingPathComponent("orbit-diagrams", isDirectory: true)
        self.indexUrl = cacheDirectory.appendingPathComponent("index.json", isDirectory: false)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        self.indexByHash = Self.loadIndexSync(from: indexUrl)
        reconcileAndTrimSync(limit: Self.maxEntries)

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }
    }

    static func hashKey(kind: FfiDiagramKind, isDark: Bool, rawCode: String) -> String {
        let material = "\(kind)::\(isDark ? "dark" : "light")::\(rawCode)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func cachedRenderInMemory(hashKey: String) -> FfiRenderDiagramView? {
        renderedMemoryCache.object(forKey: hashKey as NSString)?.value
    }

    func cachedImageInMemory(hashKey: String) -> UIImage? {
        imageMemoryCache.object(forKey: hashKey as NSString)
    }

    func loadCachedRender(hashKey: String, kind: FfiDiagramKind, isDark: Bool) async -> (FfiRenderDiagramView?, UIImage?) {
        let memRender = renderedMemoryCache.object(forKey: hashKey as NSString)?.value
        let memImg = imageMemoryCache.object(forKey: hashKey as NSString)
        if let memRender, let memImg {
            touchEntry(hashKey: hashKey, width: memRender.width, height: memRender.height, label: memRender.diagramTypeLabel)
            return (memRender, memImg)
        }

        guard let meta = indexByHash[hashKey] else {
            return (memRender, memImg)
        }

        let svgPath = svgFileUrl(for: hashKey)
        let pngPath = pngFileUrl(for: hashKey)
        let screenScale = UIScreen.main.scale
        let (diskSvg, diskImage): (String?, UIImage?) = await withCheckedContinuation { continuation in
            ioQueue.async {
                let svgStr = (try? Data(contentsOf: svgPath)).flatMap { String(data: $0, encoding: .utf8) }
                let img = (try? Data(contentsOf: pngPath)).flatMap { UIImage(data: $0, scale: screenScale) }
                continuation.resume(returning: (svgStr, img))
            }
        }

        var resolvedRender = memRender
        if resolvedRender == nil, let diskSvg, !diskSvg.isEmpty {
            let rebuilt = FfiRenderDiagramView(
                kind: kind,
                theme: isDark ? .dark : .light,
                svg: diskSvg,
                width: meta.width,
                height: meta.height,
                error: nil,
                diagramTypeLabel: meta.diagramTypeLabel
            )
            renderedMemoryCache.setObject(RenderedBox(rebuilt), forKey: hashKey as NSString)
            resolvedRender = rebuilt
        }

        var resolvedImg = memImg
        if resolvedImg == nil, let diskImage {
            imageMemoryCache.setObject(diskImage, forKey: hashKey as NSString, cost: Self.estimatedCost(diskImage))
            resolvedImg = diskImage
        }

        if resolvedRender != nil || resolvedImg != nil {
            touchEntry(hashKey: hashKey, width: meta.width, height: meta.height, label: meta.diagramTypeLabel)
        }
        return (resolvedRender, resolvedImg)
    }

    func storeRender(_ view: FfiRenderDiagramView, hashKey: String) {
        renderedMemoryCache.setObject(RenderedBox(view), forKey: hashKey as NSString)
        guard view.error == nil, let svg = view.svg, !svg.isEmpty else { return }

        touchEntry(hashKey: hashKey, width: view.width, height: view.height, label: view.diagramTypeLabel)
        let svgPath = svgFileUrl(for: hashKey)
        let svgData = Data(svg.utf8)
        let snapshotIndex = indexByHash
        let indexFile = indexUrl
        ioQueue.async {
            try? svgData.write(to: svgPath, options: .atomic)
            Self.persistIndex(snapshotIndex, to: indexFile)
        }
        trimDiskIfNeeded(limit: Self.maxEntries)
    }

    func storeRasterizedImage(_ image: UIImage, hashKey: String, width: Float, height: Float, label: String?) {
        imageMemoryCache.setObject(image, forKey: hashKey as NSString, cost: Self.estimatedCost(image))
        touchEntry(hashKey: hashKey, width: width, height: height, label: label)
        let pngPath = pngFileUrl(for: hashKey)
        let snapshotIndex = indexByHash
        let indexFile = indexUrl
        ioQueue.async {
            if let data = image.pngData() {
                try? data.write(to: pngPath, options: .atomic)
            }
            Self.persistIndex(snapshotIndex, to: indexFile)
        }
        trimDiskIfNeeded(limit: Self.maxEntries)
    }

    func handleMemoryWarning() {
        renderedMemoryCache.removeAllObjects()
        imageMemoryCache.removeAllObjects()
        trimDiskIfNeeded(limit: Self.memoryWarningRetainEntries)
        OrbitDiagramOffscreenRasterizer.shared.teardownOnMemoryWarning()
    }

    private func touchEntry(hashKey: String, width: Float, height: Float, label: String?) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        indexByHash[hashKey] = OrbitCachedDiagramMetadata(
            width: width,
            height: height,
            diagramTypeLabel: label,
            lastAccessMs: nowMs
        )
    }

    private func trimDiskIfNeeded(limit: Int) {
        guard indexByHash.count > limit else { return }
        let sorted = indexByHash.sorted { $0.value.lastAccessMs > $1.value.lastAccessMs }
        let kept = Dictionary(uniqueKeysWithValues: sorted.prefix(limit).map { ($0.key, $0.value) })
        let evictedKeys = sorted.dropFirst(limit).map(\.key)
        indexByHash = kept

        let dir = cacheDirectory
        let indexFile = indexUrl
        ioQueue.async {
            let fm = FileManager.default
            for key in evictedKeys {
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).svg"))
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).png"))
            }
            Self.persistIndex(kept, to: indexFile)
        }
    }

    private func reconcileAndTrimSync(limit: Int) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
        let knownHashes = Set(indexByHash.keys)
        for url in files {
            let name = url.lastPathComponent
            if name == "index.json" { continue }
            let base = url.deletingPathExtension().lastPathComponent
            if !knownHashes.contains(base) {
                try? fm.removeItem(at: url)
            }
        }
        trimDiskIfNeeded(limit: limit)
    }

    private func svgFileUrl(for hashKey: String) -> URL {
        cacheDirectory.appendingPathComponent("\(hashKey).svg", isDirectory: false)
    }

    private func pngFileUrl(for hashKey: String) -> URL {
        cacheDirectory.appendingPathComponent("\(hashKey).png", isDirectory: false)
    }

    private nonisolated static func loadIndexSync(from url: URL) -> [String: OrbitCachedDiagramMetadata] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: OrbitCachedDiagramMetadata].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private nonisolated static func persistIndex(_ map: [String: OrbitCachedDiagramMetadata], to url: URL) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func estimatedCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }
}

// MARK: - Single Shared Offscreen SVG Rasterizer (Zero WKWebView Inside List Cells)

/// Lazily hosts a single shared offscreen `WKWebView` solely for rasterizing SVGs into
/// cached `UIImage` snapshots, guaranteeing zero `WKWebView` instances inside Stage list cells.
@MainActor
final class OrbitDiagramOffscreenRasterizer: NSObject, WKNavigationDelegate {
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

    private var hostContainerView: UIView?
    private var webView: WKWebView?
    private var activeNavigation: WKNavigation?
    private var queue: [PendingJob] = []
    private var activeJob: PendingJob?
    private var activeTimeoutTask: Task<Void, Never>?

    private override init() {
        super.init()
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
                    pumpNextIfIdle()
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
                finishActiveJob(image: nil)
            }
        } else if let index = queue.firstIndex(where: { $0.hashKey == hashKey }) {
            queue[index].continuations.removeValue(forKey: id)?.resume(returning: nil)
            if queue[index].continuations.isEmpty { queue.remove(at: index) }
        }
    }

    func teardownOnMemoryWarning() {
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeNavigation = nil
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
        if let wv = webView {
            wv.navigationDelegate = nil
            wv.stopLoading()
            wv.loadHTMLString("", baseURL: nil)
            wv.removeFromSuperview()
            webView = nil
        }
        hostContainerView?.removeFromSuperview()
        hostContainerView = nil
    }

    private func activeKeyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        return activeScene?.windows.first(where: { $0.isKeyWindow })
            ?? activeScene?.windows.first
    }

    private func attachWebViewContainer(for wv: WKWebView, size: CGSize) {
        let container: UIView
        if let existing = hostContainerView {
            container = existing
        } else {
            let v = UIView(frame: CGRect(origin: .zero, size: size))
            v.backgroundColor = .clear
            v.alpha = 0.01
            v.isUserInteractionEnabled = false
            v.isAccessibilityElement = false
            v.accessibilityElementsHidden = true
            v.clipsToBounds = true
            hostContainerView = v
            container = v
        }

        container.frame = CGRect(origin: .zero, size: size)
        if wv.superview !== container {
            wv.removeFromSuperview()
            container.addSubview(wv)
        }
        wv.frame = CGRect(origin: .zero, size: size)

        if let window = activeKeyWindow() {
            if container.superview !== window {
                container.removeFromSuperview()
                window.insertSubview(container, at: 0)
            }
        }
        container.layoutIfNeeded()
        wv.layoutIfNeeded()
    }

    private func detachHostContainerIfIdle() {
        guard activeJob == nil, queue.isEmpty else { return }
        hostContainerView?.removeFromSuperview()
    }

    private func ensureWebView(size: CGSize) -> WKWebView {
        if let existing = webView {
            attachWebViewContainer(for: existing, size: size)
            return existing
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let wv = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        wv.scrollView.isScrollEnabled = false
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        self.webView = wv
        attachWebViewContainer(for: wv, size: size)
        return wv
    }

    private func pumpNextIfIdle() {
        guard activeJob == nil, !queue.isEmpty else {
            detachHostContainerIfIdle()
            return
        }
        let job = queue.removeFirst()
        activeJob = job

        let safeW = max(160, min(900, job.width))
        let safeH = max(90, min(680, job.height))
        let renderSize = CGSize(width: ceil(safeW), height: ceil(safeH))
        let wv = ensureWebView(size: renderSize)

        let html = OrbitLightboxHtml.buildSvgHtml(
            svg: job.svg,
            isDark: job.isDark,
            allowZoomScroll: false
        )
        activeNavigation = wv.loadHTMLString(html, baseURL: nil)

        activeTimeoutTask?.cancel()
        activeTimeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.activeJob?.hashKey == job.hashKey else { return }
            self.finishActiveJob(image: nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation, let job = activeJob else { return }
        let targetHash = job.hashKey
        let targetNavigation = navigation
        // Wait one layout frame so WebKit paints vector geometry before snapshotting.
        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 45_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  let self,
                  self.activeNavigation === targetNavigation,
                  self.activeJob?.hashKey == targetHash else { return }
            let snapshotConfig = WKSnapshotConfiguration()
            snapshotConfig.rect = CGRect(origin: .zero, size: webView.bounds.size)
            snapshotConfig.afterScreenUpdates = true
            webView.takeSnapshot(with: snapshotConfig) { [weak self] image, _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          self.activeNavigation === targetNavigation,
                          self.activeJob?.hashKey == targetHash else { return }
                    self.finishActiveJob(image: image)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        finishActiveJob(image: nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard navigation === activeNavigation else { return }
        finishActiveJob(image: nil)
    }

    private func finishActiveJob(image: UIImage?) {
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeNavigation = nil
        if image == nil {
            webView?.stopLoading()
        }
        guard let job = activeJob else {
            detachHostContainerIfIdle()
            return
        }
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
        for continuation in job.continuations.values {
            continuation.resume(returning: image)
        }
        pumpNextIfIdle()
    }
}

// MARK: - Unified Lightbox HTML & Fullscreen View (Diagrams & Complex LaTeX, H-18)

enum OrbitLightboxContent: Identifiable, Equatable {
    case diagram(title: String, svg: String, rawCode: String)
    case math(title: String, tex: String, mathMl: String?)

    var id: String {
        switch self {
        case let .diagram(title, _, rawCode):
            return "diagram:\(title):\(rawCode.hashValue)"
        case let .math(title, tex, _):
            return "math:\(title):\(tex.hashValue)"
        }
    }

    var title: String {
        switch self {
        case let .diagram(title, _, _): return title
        case let .math(title, _, _): return title
        }
    }

    var copyableSource: String {
        switch self {
        case let .diagram(_, _, rawCode): return rawCode
        case let .math(_, tex, _): return tex
        }
    }
}

enum OrbitLightboxHtml {
    static func buildSvgHtml(svg: String, isDark: Bool, allowZoomScroll: Bool) -> String {
        let fgHex = isDark ? "#F4F4F5" : "#18181B"
        let viewportMeta = allowZoomScroll
            ? "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes\">"
            : "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no\">"
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        \(viewportMeta)
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            color: \(fgHex);
            overflow: \(allowZoomScroll ? "auto" : "hidden");
            -webkit-text-size-adjust: 100%;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
          }
          .wrap {
            width: 100%;
            min-height: 100%;
            display: flex;
            align-items: center;
            justify-content: center;
            box-sizing: border-box;
            padding: \(allowZoomScroll ? "18px" : "8px");
          }
          svg {
            display: block;
            max-width: 100%;
            max-height: 100%;
            width: auto;
            height: auto;
          }
        </style>
        </head>
        <body><div class="wrap">\(svg)</div></body>
        </html>
        """
    }

    static func buildMathHtml(tex: String, mathMl: String?, isDark: Bool) -> String {
        let fgHex = isDark ? "#F4F4F5" : "#18181B"
        let mutedHex = isDark ? "#9CA3AF" : "#52525B"
        let borderHex = isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.08)"
        let cardBg = isDark ? "rgba(255,255,255,0.04)" : "rgba(0,0,0,0.025)"
        let escapedTex = escapeHtml(tex)
        let formattedUnicode = escapeHtml(OrbitMathFormatter.format(tex))

        let bodyFragment: String
        if let ml = mathMl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ml.isEmpty,
           ml.contains("<math") {
            bodyFragment = """
            <div class="formula-mathml">\(ml)</div>
            <pre class="tex-source">\(escapedTex)</pre>
            """
        } else {
            bodyFragment = """
            <div class="formula-unicode">\(formattedUnicode)</div>
            <pre class="tex-source">\(escapedTex)</pre>
            """
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            min-height: 100%;
            background: transparent;
            color: \(fgHex);
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
          }
          .wrap {
            box-sizing: border-box;
            min-height: 100vh;
            padding: 24px 20px;
            display: flex;
            flex-direction: column;
            align-items: center;
            justify-content: center;
            gap: 20px;
          }
          .formula-mathml {
            font-size: 24px;
            line-height: 1.5;
            max-width: 100%;
            overflow-x: auto;
            padding: 16px;
          }
          .formula-unicode {
            font-family: Georgia, "Times New Roman", serif;
            font-style: italic;
            font-size: 22px;
            line-height: 1.6;
            text-align: center;
            max-width: 100%;
            overflow-x: auto;
            white-space: pre-wrap;
            word-break: break-word;
            padding: 14px 18px;
          }
          .tex-source {
            margin: 0;
            width: 100%;
            max-width: 640px;
            box-sizing: border-box;
            padding: 12px 14px;
            border-radius: 10px;
            border: 0.5px solid \(borderHex);
            background: \(cardBg);
            color: \(mutedHex);
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 12.5px;
            line-height: 1.55;
            white-space: pre-wrap;
            word-break: break-word;
          }
        </style>
        </head>
        <body><div class="wrap">\(bodyFragment)</div></body>
        </html>
        """
    }

    private static func escapeHtml(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Interactive pinch-to-zoom WKWebView used ONLY inside fullscreen `OrbitMediaLightboxView`
/// (NEVER embedded inside Stage list cells).
private struct OrbitLightboxWebCanvas: UIViewRepresentable {
    private static let sharedConfiguration: WKWebViewConfiguration = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        return config
    }()

    let html: String
    let isDark: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: Self.sharedConfiguration)
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = true
        web.scrollView.bouncesZoom = true
        web.scrollView.minimumZoomScale = 1.0
        web.scrollView.maximumZoomScale = 5.0
        web.scrollView.showsVerticalScrollIndicator = false
        web.scrollView.showsHorizontalScrollIndicator = true
        syncHtml(web: web, coordinator: context.coordinator)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        syncHtml(web: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.loadHTMLString("", baseURL: nil)
    }

    private func syncHtml(web: WKWebView, coordinator: Coordinator) {
        guard coordinator.lastHtml != html || coordinator.lastIsDark != isDark else { return }
        coordinator.lastHtml = html
        coordinator.lastIsDark = isDark
        web.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator {
        var lastHtml: String?
        var lastIsDark: Bool?
    }
}

/// Unified fullscreen lightbox shared by Mermaid/Graphviz/SVG diagrams and complex LaTeX formulas.
struct OrbitMediaLightboxView: View {
    let content: OrbitLightboxContent
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var copied: Bool = false

    private var renderedHtml: String {
        switch content {
        case let .diagram(_, svg, _):
            return OrbitLightboxHtml.buildSvgHtml(svg: svg, isDark: palette.isDark, allowZoomScroll: true)
        case let .math(_, tex, mathMl):
            return OrbitLightboxHtml.buildMathHtml(tex: tex, mathMl: mathMl, isDark: palette.isDark)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                OrbitLightboxWebCanvas(html: renderedHtml, isDark: palette.isDark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.canvas.ignoresSafeArea())

                if copied {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.direct)
                        Text(OrbitL10n.tr("Copied source"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.xs + 2)
                    .background(palette.elevated, in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                    .padding(.top, OrbitSpacing.md)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .navigationTitle(content.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(OrbitL10n.tr("Done")) {
                        onDismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        copySource()
                    } label: {
                        Label(
                            copied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy Source"),
                            systemImage: copied ? "checkmark" : "square.on.square"
                        )
                    }
                }
            }
        }
    }

    private func copySource() {
        UIPasteboard.general.string = content.copyableSource
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeOut(duration: 0.15)) {
            copied = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(.easeIn(duration: 0.2)) {
                copied = false
            }
        }
    }
}

// MARK: - Inline Diagram Block View (Zero WKWebView Inside Cells, Native Image Preview + Lightbox)

struct DiagramBlockView: View {
    let kind: FfiDiagramKind
    let language: String
    let rawCode: String
    let lines: [FfiHighlightedLine]
    var isStreaming: Bool = false

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitDiagramRenderer) private var diagramRenderer

    @State private var rendered: FfiRenderDiagramView?
    @State private var rasterizedImage: UIImage?
    @State private var rasterizeFailed: Bool = false
    @State private var rasterizeRetryNonce: Int = 0
    @State private var isLoading: Bool = true
    @State private var showCode: Bool = false
    @State private var lightboxContent: OrbitLightboxContent? = nil
    @State private var copied: Bool = false

    private var kindTitle: String {
        switch kind {
        case .mermaid: return "Mermaid"
        case .graphviz: return "Graphviz"
        case .svg: return "SVG"
        }
    }

    private var headerTitle: String {
        if let label = rendered?.diagramTypeLabel, !label.isEmpty, label != kindTitle {
            return "\(kindTitle) · \(label)"
        }
        return kindTitle
    }

    private var hasValidSvg: Bool {
        guard let rendered else { return false }
        return rendered.error == nil && rendered.svg != nil
    }

    private static let svgOpeningTag = try? NSRegularExpression(pattern: #"<svg\b[^>]*>"#, options: .caseInsensitive)
    private static let svgDimensions = try? NSRegularExpression(
        pattern: #"\s(viewBox|width|height)\s*=\s*["']([^"']+)["']"#,
        options: .caseInsensitive
    )

    private static func svgSize(_ source: String) -> CGSize? {
        let header = String(source.prefix(4096))
        guard let tag = svgOpeningTag?.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)),
              let attributes = svgDimensions?.matches(in: header, range: tag.range) else { return nil }

        var viewBox: CGSize?
        var width: CGFloat?
        var height: CGFloat?
        for attribute in attributes {
            guard let name = Range(attribute.range(at: 1), in: header),
                  let value = Range(attribute.range(at: 2), in: header) else { continue }
            let field = header[name].lowercased()
            let raw = header[value].trimmingCharacters(in: .whitespacesAndNewlines)
            if field == "viewbox" {
                let parts = raw.split { $0.isWhitespace || $0 == "," }
                if parts.count == 4, let w = Double(parts[2]), let h = Double(parts[3]),
                   w.isFinite, h.isFinite, w > 0, h > 0 {
                    viewBox = CGSize(width: w, height: h)
                }
            } else {
                let number = raw.hasSuffix("px") ? String(raw.dropLast(2)) : raw
                guard let size = Double(number), size.isFinite, size > 0 else { continue }
                if field == "width" { width = CGFloat(size) }
                else { height = CGFloat(size) }
            }
        }
        if let viewBox { return viewBox }
        guard let width, let height else { return nil }
        return CGSize(width: width, height: height)
    }

    private var previewSize: CGSize? {
        let source = kind == .svg ? rawCode : rendered?.svg
        if let source, let size = Self.svgSize(source) { return size }
        guard let rendered, rendered.width > 0, rendered.height > 0 else { return nil }
        return CGSize(width: CGFloat(rendered.width), height: CGFloat(rendered.height))
    }

    private func previewSurface<Content: View>(size: CGSize, @ViewBuilder content: () -> Content) -> some View {
        let ratio = max(0.35, min(3, size.width / size.height))
        let heightLimit = min(max(size.height * 1.15, 140), 420)
        return RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(palette.subtleFill.opacity(0.45))
            .aspectRatio(ratio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: heightLimit)
            .overlay { content() }
            .clipped()
            .padding(OrbitSpacing.xs)
    }

    var body: some View {
        let hashKey = OrbitDiagramDiskCache.hashKey(kind: kind, isDark: palette.isDark, rawCode: rawCode)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: OrbitSpacing.xs) {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.fgMuted)

                    Text(headerTitle)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)

                    if let err = rendered?.error, !err.isEmpty {
                        Text(OrbitL10n.tr("Code view"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.warning)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.warning.opacity(0.14)))
                    }
                }

                Spacer()

                if hasValidSvg {
                    HStack(spacing: 2) {
                        modeChip(title: OrbitL10n.tr("Diagram"), active: !showCode) {
                            showCode = false
                        }
                        modeChip(title: OrbitL10n.tr("Code"), active: showCode) {
                            showCode = true
                        }
                    }
                    .padding(2)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.subtleFill)
                    )

                    Button {
                        openDiagramLightbox()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Expand Diagram"))
                }

                Button {
                    copySource()
                } label: {
                    Image(systemName: copied ? "checkmark" : "square.on.square")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                        .orbitSymbolReplaceTransition()
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copied ? OrbitL10n.tr("Copied Diagram Source") : OrbitL10n.tr("Copy Diagram Source"))
            }
            .padding(.leading, OrbitSpacing.md)
            .padding(.trailing, OrbitSpacing.xs)
            .frame(height: 36)
            .background(palette.isDark ? Color.white.opacity(0.025) : Color.black.opacity(0.022))

            OrbitHairline()

            if isStreaming {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(OrbitL10n.fmt("Streaming %@ source…", kindTitle))
                            .font(OrbitTypography.meta(.regular))
                            .foregroundStyle(palette.fgMuted)
                    }
                    rawDiagramSourceBody
                }
                .padding(OrbitSpacing.sm)
            } else if !showCode, let rendered, rendered.error == nil, rendered.svg != nil {
                let size = previewSize ?? CGSize(width: 140, height: 140)
                if let rasterizedImage {
                    previewSurface(size: size) {
                        Image(uiImage: rasterizedImage)
                            .resizable()
                            .scaledToFit()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openDiagramLightbox() }
                } else if rasterizeFailed {
                    VStack(spacing: OrbitSpacing.sm) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.warning)
                            Text(OrbitL10n.tr("Preview unavailable"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        HStack(spacing: OrbitSpacing.xs) {
                            Button {
                                rasterizeFailed = false
                                rasterizeRetryNonce += 1
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(OrbitL10n.tr("Retry"))
                                        .font(OrbitTypography.meta(.semibold))
                                }
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(palette.elevated, in: Capsule())
                                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)

                            Button {
                                openDiagramLightbox()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(OrbitL10n.tr("Open"))
                                        .font(OrbitTypography.meta(.semibold))
                                }
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .background(palette.subtleFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(palette.hairline, lineWidth: 0.5))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 112)
                    .padding(OrbitSpacing.md)
                    .background(palette.subtleFill.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(OrbitSpacing.xs)
                } else {
                    previewSurface(size: size) {
                        renderingStatus(OrbitL10n.fmt("%@ diagram", kindTitle))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openDiagramLightbox() }
                }
            } else if isLoading && !showCode {
                if let size = previewSize {
                    previewSurface(size: size) {
                        renderingStatus(OrbitL10n.fmt("Rendering %@…", kindTitle))
                    }
                } else {
                    renderingStatus(OrbitL10n.fmt("Rendering %@…", kindTitle))
                        .frame(maxWidth: .infinity, minHeight: 96)
                }
            } else {
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    if let err = rendered?.error, !err.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.warning)
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.warning)
                                .lineLimit(3)
                        }
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    rawDiagramSourceBody
                }
                .padding(OrbitSpacing.sm)
            }
        }
        .background(palette.code)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .task(id: "\(hashKey)::\(isStreaming)::\(rasterizeRetryNonce)") {
            rasterizedImage = nil
            rendered = OrbitDiagramDiskCache.shared.cachedRenderInMemory(hashKey: hashKey)
            guard !isStreaming else {
                isLoading = false
                rasterizeFailed = false
                return
            }

            isLoading = true
            rasterizeFailed = false

            // 1. Instant in-memory hit (zero flicker on virtualized row reuse)
            if let memRender = OrbitDiagramDiskCache.shared.cachedRenderInMemory(hashKey: hashKey),
               let memImage = OrbitDiagramDiskCache.shared.cachedImageInMemory(hashKey: hashKey) {
                rendered = memRender
                rasterizedImage = memImage
                isLoading = false
                rasterizeFailed = false
                return
            }

            // 2. Bounded disk cache hit (<= 48 items LRU)
            let (diskRender, diskImage) = await OrbitDiagramDiskCache.shared.loadCachedRender(
                hashKey: hashKey,
                kind: kind,
                isDark: palette.isDark
            )
            guard !Task.isCancelled else { return }

            var resolvedRender = diskRender
            if resolvedRender == nil {
                isLoading = true
                resolvedRender = await diagramRenderer?(kind, rawCode, palette.isDark)
                guard !Task.isCancelled else { return }
                if let resolvedRender {
                    OrbitDiagramDiskCache.shared.storeRender(resolvedRender, hashKey: hashKey)
                }
            }
            rendered = resolvedRender
            isLoading = false

            if let diskImage {
                rasterizedImage = diskImage
                rasterizeFailed = false
                return
            }

            // 3. Offscreen single-WebView rasterization -> native UIImage cached to disk & RAM
            if let resolvedRender, resolvedRender.error == nil, let svg = resolvedRender.svg, !svg.isEmpty {
                let targetW = max(240, min(680, CGFloat(resolvedRender.width) * 1.15))
                let targetH = max(140, min(420, CGFloat(resolvedRender.height) * 1.15))
                let snapshot = await OrbitDiagramOffscreenRasterizer.shared.rasterize(
                    hashKey: hashKey,
                    render: resolvedRender,
                    width: targetW,
                    height: targetH,
                    isDark: palette.isDark
                )
                guard !Task.isCancelled else { return }
                if let snapshot {
                    rasterizedImage = snapshot
                    rasterizeFailed = false
                } else {
                    rasterizeFailed = true
                }
            }
        }
        .fullScreenCover(item: $lightboxContent) { content in
            OrbitMediaLightboxView(content: content) {
                lightboxContent = nil
            }
            .environment(\.orbitPalette, palette)
        }
    }

    private func renderingStatus(_ title: String) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            ProgressView().controlSize(.small)
            Text(title)
                .font(OrbitTypography.meta(.regular))
                .foregroundStyle(palette.fgMuted)
        }
    }

    private func openDiagramLightbox() {
        guard let svg = rendered?.svg, !svg.isEmpty else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        lightboxContent = .diagram(title: headerTitle, svg: svg, rawCode: rawCode)
    }

    private var rawDiagramSourceBody: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(rawCode)
                .font(OrbitTypography.code(.regular))
                .foregroundStyle(palette.fgSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var iconName: String {
        switch kind {
        case .mermaid: return "point.3.connected.trianglepath.dotted"
        case .graphviz: return "arrow.triangle.branch"
        case .svg: return "photo"
        }
    }

    @ViewBuilder
    private func modeChip(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(OrbitTypography.meta(active ? .semibold : .medium))
                .foregroundStyle(active ? palette.fgPrimary : palette.fgMuted)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? palette.elevated : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func copySource() {
        UIPasteboard.general.string = rawCode
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeOut(duration: 0.15)) {
            copied = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            withAnimation(.easeIn(duration: 0.2)) {
                copied = false
            }
        }
    }
}
