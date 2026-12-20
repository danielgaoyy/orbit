import CryptoKit
import SwiftUI
import UIKit
import WebKit

// MARK: - Diagram Renderer Environment Key

/// Pure-Swift fast prefix pre-filter + bounded `NSCache` memoization in front of UniFFI `detectDiagramKind`
/// so streaming Markdown code blocks (`swift`, `rust`, `ts`, `json`, `bash`, etc.) never cross the FFI
/// boundary on `@MainActor`, and unlabeled/diagram fences classify once in O(1).
enum OrbitDiagramClassifier {
    private final class KindBox: NSObject {
        let kind: FfiDiagramKind?
        init(_ kind: FfiDiagramKind?) { self.kind = kind }
    }

    private static let memoCache: NSCache<NSString, KindBox> = {
        let cache = NSCache<NSString, KindBox>()
        cache.countLimit = 256
        return cache
    }()

    private static let nonDiagramLanguages: Set<String> = [
        "swift", "rust", "rs", "python", "py", "typescript", "ts", "tsx",
        "javascript", "js", "jsx", "json", "jsonc", "json5", "yaml", "yml",
        "toml", "ini", "bash", "sh", "zsh", "shell", "console", "fish",
        "c", "h", "cpp", "cxx", "cc", "hpp", "objc", "objective-c",
        "java", "kotlin", "kt", "kts", "go", "sql", "sqlite",
        "css", "scss", "less", "diff", "patch", "markdown", "md", "mdx",
        "ets", "arkts", "ruby", "rb", "php", "csharp", "cs", "fsharp",
        "lua", "zig", "elixir", "erlang", "haskell", "ocaml", "scala",
        "r", "dart", "dockerfile", "makefile", "cmake", "protobuf", "proto",
        "graphql", "gql", "hcl", "terraform", "tf", "nix", "powershell",
        "ps1", "bat", "cmd", "text", "txt", "plaintext", "log", "csv"
    ]

    private static let candidateLeadingTokens: [String] = [
        "<svg", "<?xml", "<!--",
        "graph", "digraph", "strict",
        "flowchart", "sequencediagram", "classdiagram", "statediagram",
        "erdiagram", "gantt", "pie", "gitgraph", "mindmap", "timeline",
        "journey", "quadrantchart", "xychart", "sankey", "block",
        "packet", "architecture", "kanban", "c4context", "c4container",
        "c4component", "c4dynamic", "c4deployment", "zenuml", "requirementdiagram",
        "%%", "---", "/*", "//", "#"
    ]

    static func detect(language: String, source: String) -> FfiDiagramKind? {
        let lowerLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowerLang {
        case "mermaid", "mmd":
            return .mermaid
        case "graphviz", "dot", "gv":
            return .graphviz
        case "svg":
            return .svg
        default:
            break
        }
        if !lowerLang.isEmpty && nonDiagramLanguages.contains(lowerLang) {
            return nil
        }

        let trimmed = source.drop(while: { $0.isWhitespace })
        guard !trimmed.isEmpty else { return nil }
        let headLower = String(trimmed.prefix(48)).lowercased()
        guard candidateLeadingTokens.contains(where: { headLower.hasPrefix($0) }) else {
            return nil
        }

        let prefixSample = String(trimmed.prefix(256))
        let memoKey = "\(lowerLang)::\(source.utf8.count)::\(source.hashValue)::\(prefixSample)" as NSString
        if let hit = memoCache.object(forKey: memoKey) {
            return hit.kind
        }
        let detected = detectDiagramKind(language: language, source: source)
        memoCache.setObject(KindBox(detected), forKey: memoKey)
        return detected
    }
}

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
    /// Version prefix bumped to `v2` so legacy letterboxed PNGs are automatically invalidated.
    private nonisolated static let cacheKeyVersion = "v2"

    private final class RenderedBox: NSObject {
        let value: FfiRenderDiagramView
        init(_ value: FfiRenderDiagramView) { self.value = value }
    }

    private final class HashKeyBox: NSObject {
        let digest: String
        let source: String
        init(digest: String, source: String) {
            self.digest = digest
            self.source = source
        }
    }

    private static let hashKeyCache: NSCache<NSString, HashKeyBox> = {
        let cache = NSCache<NSString, HashKeyBox>()
        cache.countLimit = 256
        return cache
    }()

    private static let svgSizeCache: NSCache<NSString, NSValue> = {
        let cache = NSCache<NSString, NSValue>()
        cache.countLimit = 256
        return cache
    }()

    private static let noSvgSizeSentinel = CGSize(width: -1, height: -1)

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
    private var readyTask: Task<Void, Never>?
    private var persistIndexTask: Task<Void, Never>?
    private var indexDirty: Bool = false
    private var memoryWarningObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    private init() {
        let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.cacheDirectory = baseDir.appendingPathComponent("orbit-diagrams", isDirectory: true)
        self.indexUrl = cacheDirectory.appendingPathComponent("index.json", isDirectory: false)

        let dir = cacheDirectory
        let idxUrl = indexUrl
        let queue = ioQueue
        self.readyTask = Task { @MainActor [weak self] in
            let loaded = await Self.prepareCacheAndLoadIndex(
                cacheDirectory: dir,
                indexUrl: idxUrl,
                ioQueue: queue
            )
            guard let self else { return }
            for (k, v) in loaded {
                if let existing = self.indexByHash[k], existing.lastAccessMs >= v.lastAccessMs {
                    continue
                }
                self.indexByHash[k] = v
            }
            let evicted = self.trimIndexInMemory(limit: Self.maxEntries)
            if !evicted.isEmpty {
                self.removeFilesAsync(forKeys: evicted, persistSnapshot: self.indexByHash)
            }
        }

        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryWarning()
            }
        }

        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.flushPendingIndexWrite()
                OrbitDiagramOffscreenRasterizer.shared.teardownIfIdle()
            }
        }
    }

    private static func kindTag(_ kind: FfiDiagramKind) -> String {
        switch kind {
        case .mermaid: return "m"
        case .graphviz: return "g"
        case .svg: return "s"
        }
    }

    static func hashKey(
        kind: FfiDiagramKind,
        isDark: Bool,
        rawCode: String,
        contentHash: String = ""
    ) -> String {
        let themeTag = isDark ? "dark" : "light"
        let trimmedHash = contentHash.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHash.isEmpty {
            if trimmedHash.count <= 64 && trimmedHash.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                return "\(cacheKeyVersion)_\(kindTag(kind))_\(isDark ? "d" : "l")_\(trimmedHash.lowercased())"
            }
            let lookupKey = "\(cacheKeyVersion)::\(kindTag(kind))::\(themeTag)::h::\(trimmedHash)" as NSString
            if let hit = hashKeyCache.object(forKey: lookupKey), hit.source == trimmedHash {
                return hit.digest
            }
            let digest = sha256Hex("\(cacheKeyVersion)::\(kind)::\(themeTag)::h::\(trimmedHash)")
            let prefixed = "\(cacheKeyVersion)_\(digest)"
            hashKeyCache.setObject(HashKeyBox(digest: prefixed, source: trimmedHash), forKey: lookupKey)
            return prefixed
        }

        let lookupKey = "\(cacheKeyVersion)::\(kindTag(kind))::\(themeTag)::\(rawCode.utf8.count)::\(rawCode.hashValue)" as NSString
        if let hit = hashKeyCache.object(forKey: lookupKey), hit.source == rawCode {
            return hit.digest
        }
        let digest = sha256Hex("\(cacheKeyVersion)::\(kind)::\(themeTag)::\(rawCode)")
        let prefixed = "\(cacheKeyVersion)_\(digest)"
        hashKeyCache.setObject(HashKeyBox(digest: prefixed, source: rawCode), forKey: lookupKey)
        return prefixed
    }

    private static func sha256Hex(_ material: String) -> String {
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func cachedSvgSize(forKey key: String, compute: () -> CGSize?) -> CGSize? {
        let nsKey = key as NSString
        if let hit = svgSizeCache.object(forKey: nsKey) {
            let size = hit.cgSizeValue
            return size.width > 0 && size.height > 0 ? size : nil
        }
        let parsed = compute()
        let stored = (parsed.map { $0.width > 0 && $0.height > 0 ? $0 : noSvgSizeSentinel }) ?? noSvgSizeSentinel
        svgSizeCache.setObject(NSValue(cgSize: stored), forKey: nsKey)
        return parsed
    }

    private static func fallbackDisplayScale() -> CGFloat {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        return max(activeScene?.screen.scale ?? 2.0, 1.0)
    }

    func cachedRenderInMemory(hashKey: String) -> FfiRenderDiagramView? {
        renderedMemoryCache.object(forKey: hashKey as NSString)?.value
    }

    func cachedImageInMemory(hashKey: String) -> UIImage? {
        imageMemoryCache.object(forKey: hashKey as NSString)
    }

    func loadCachedRender(
        hashKey: String,
        kind: FfiDiagramKind,
        isDark: Bool,
        displayScale: CGFloat = 0
    ) async -> (FfiRenderDiagramView?, UIImage?) {
        let memRender = renderedMemoryCache.object(forKey: hashKey as NSString)?.value
        let memImg = imageMemoryCache.object(forKey: hashKey as NSString)
        if let memRender, let memImg {
            touchEntry(hashKey: hashKey, width: memRender.width, height: memRender.height, label: memRender.diagramTypeLabel)
            return (memRender, memImg)
        }

        if let readyTask {
            await readyTask.value
        }

        guard let meta = indexByHash[hashKey] else {
            return (memRender, memImg)
        }

        let svgPath = svgFileUrl(for: hashKey)
        let pngPath = pngFileUrl(for: hashKey)
        let screenScale = displayScale > 0 ? displayScale : Self.fallbackDisplayScale()
        let (diskSvg, diskImage): (String?, UIImage?) = await withCheckedContinuation { continuation in
            ioQueue.async {
                let svgStr = (try? Data(contentsOf: svgPath)).flatMap { String(data: $0, encoding: .utf8) }
                let img = (try? Data(contentsOf: pngPath))
                    .flatMap { UIImage(data: $0, scale: screenScale) }
                    .map { $0.preparingForDisplay() ?? $0 }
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
            schedulePersistIndex()
        }
        return (resolvedRender, resolvedImg)
    }

    func storeRender(_ view: FfiRenderDiagramView, hashKey: String) {
        renderedMemoryCache.setObject(RenderedBox(view), forKey: hashKey as NSString)
        guard view.error == nil, let svg = view.svg, !svg.isEmpty else { return }

        touchEntry(hashKey: hashKey, width: view.width, height: view.height, label: view.diagramTypeLabel)
        let evicted = trimIndexInMemory(limit: Self.maxEntries)
        let dir = cacheDirectory
        let svgPath = svgFileUrl(for: hashKey)
        let svgData = Data(svg.utf8)
        ioQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? svgData.write(to: svgPath, options: .atomic)
            for key in evicted {
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).svg"))
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).png"))
            }
        }
        schedulePersistIndex()
    }

    func storeRasterizedImage(_ image: UIImage, hashKey: String, width: Float, height: Float, label: String?) {
        imageMemoryCache.setObject(image, forKey: hashKey as NSString, cost: Self.estimatedCost(image))
        touchEntry(hashKey: hashKey, width: width, height: height, label: label)
        let evicted = trimIndexInMemory(limit: Self.maxEntries)
        let dir = cacheDirectory
        let pngPath = pngFileUrl(for: hashKey)
        ioQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = image.pngData() {
                try? data.write(to: pngPath, options: .atomic)
            }
            for key in evicted {
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).svg"))
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).png"))
            }
        }
        schedulePersistIndex()
    }

    func handleMemoryWarning() {
        renderedMemoryCache.removeAllObjects()
        imageMemoryCache.removeAllObjects()
        Self.hashKeyCache.removeAllObjects()
        Self.svgSizeCache.removeAllObjects()
        let evicted = trimIndexInMemory(limit: Self.memoryWarningRetainEntries)
        if !evicted.isEmpty || indexDirty {
            persistIndexTask?.cancel()
            persistIndexTask = nil
            indexDirty = false
            removeFilesAsync(forKeys: evicted, persistSnapshot: indexByHash)
        }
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
        indexDirty = true
    }

    private func trimIndexInMemory(limit: Int) -> [String] {
        guard indexByHash.count > limit else { return [] }
        let sorted = indexByHash.sorted { $0.value.lastAccessMs > $1.value.lastAccessMs }
        let kept = Dictionary(uniqueKeysWithValues: sorted.prefix(limit).map { ($0.key, $0.value) })
        let evictedKeys = sorted.dropFirst(limit).map(\.key)
        indexByHash = kept
        indexDirty = true
        return evictedKeys
    }

    private func schedulePersistIndex() {
        indexDirty = true
        persistIndexTask?.cancel()
        persistIndexTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.flushPendingIndexWrite()
        }
    }

    private func flushPendingIndexWrite() {
        persistIndexTask?.cancel()
        persistIndexTask = nil
        guard indexDirty else { return }
        indexDirty = false
        let snapshot = indexByHash
        let dir = cacheDirectory
        let indexFile = indexUrl
        ioQueue.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            Self.persistIndex(snapshot, to: indexFile)
        }
    }

    private func removeFilesAsync(forKeys keys: [String], persistSnapshot: [String: OrbitCachedDiagramMetadata]) {
        let dir = cacheDirectory
        let indexFile = indexUrl
        ioQueue.async {
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for key in keys {
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).svg"))
                try? fm.removeItem(at: dir.appendingPathComponent("\(key).png"))
            }
            Self.persistIndex(persistSnapshot, to: indexFile)
        }
    }

    private nonisolated static func prepareCacheAndLoadIndex(
        cacheDirectory: URL,
        indexUrl: URL,
        ioQueue: DispatchQueue
    ) async -> [String: OrbitCachedDiagramMetadata] {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let fm = FileManager.default
                try? fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
                var loaded = loadIndexSync(from: indexUrl)
                // Drop legacy pre-v2 index entries so stale aspect-distorted PNGs are removed during orphan cleanup.
                let prefix = "\(cacheKeyVersion)_"
                let staleCount = loaded.count
                loaded = loaded.filter { $0.key.hasPrefix(prefix) }
                let knownHashes = Set(loaded.keys)
                let files = (try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)) ?? []
                for url in files {
                    let name = url.lastPathComponent
                    if name == "index.json" { continue }
                    let base = url.deletingPathExtension().lastPathComponent
                    if !knownHashes.contains(base) {
                        try? fm.removeItem(at: url)
                    }
                }
                if loaded.count != staleCount {
                    persistIndex(loaded, to: indexUrl)
                }
                continuation.resume(returning: loaded)
            }
        }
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

    private static let idleTeardownDelayNs: UInt64 = 20_000_000_000

    private struct PendingJob {
        let hashKey: String
        let render: FfiRenderDiagramView
        let svg: String
        let width: CGFloat
        let height: CGFloat
        let isDark: Bool
        var retriedAfterTermination: Bool = false
        var continuations: [UUID: CheckedContinuation<UIImage?, Never>]
    }

    private var hostContainerView: UIView?
    private var webView: WKWebView?
    private var activeNavigation: WKNavigation?
    private var queue: [PendingJob] = []
    private var activeJob: PendingJob?
    private var activeTimeoutTask: Task<Void, Never>?
    private var activeSnapshotTask: Task<Void, Never>?
    private var idleTeardownTask: Task<Void, Never>?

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

    func teardownIfIdle() {
        guard activeJob == nil, queue.isEmpty else { return }
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        releaseWebView()
    }

    func teardownOnMemoryWarning() {
        idleTeardownTask?.cancel()
        idleTeardownTask = nil
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil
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
        releaseWebView()
    }

    private func releaseWebView() {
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
        scheduleIdleTeardown()
    }

    private func scheduleIdleTeardown() {
        guard webView != nil else { return }
        idleTeardownTask?.cancel()
        idleTeardownTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: Self.idleTeardownDelayNs)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.teardownIfIdle()
        }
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
        idleTeardownTask?.cancel()
        idleTeardownTask = nil

        let job = queue.removeFirst()
        activeJob = job

        let safeW = max(120, min(900, job.width))
        let safeH = max(72, min(680, job.height))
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

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url
        let isLocalBlank = (url == nil || url?.absoluteString == "about:blank")
            && navigationAction.navigationType == .other
            && (navigationAction.targetFrame?.isMainFrame ?? true)
        decisionHandler(isLocalBlank ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation, let job = activeJob else { return }
        let targetHash = job.hashKey
        let targetNavigation = navigation
        // Wait one layout frame so WebKit paints vector geometry before snapshotting.
        activeSnapshotTask?.cancel()
        activeSnapshotTask = Task { @MainActor [weak self] in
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

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil
        activeNavigation = nil
        releaseWebView()

        if var current = activeJob, !current.retriedAfterTermination, !current.continuations.isEmpty {
            activeJob = nil
            current.retriedAfterTermination = true
            queue.insert(current, at: 0)
            pumpNextIfIdle()
        } else {
            finishActiveJob(image: nil)
        }
    }

    private func finishActiveJob(image: UIImage?) {
        activeTimeoutTask?.cancel()
        activeTimeoutTask = nil
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil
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
    private static let strictCspMeta =
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:;\">"

    private static let unsafeMathMlPattern = try? NSRegularExpression(
        pattern: #"(?:<\s*(?:script|iframe|object|embed|foreignobject|link|meta|base|form|style|svg)\b|\s+on[a-z]+\s*=|\b(?:javascript|vbscript)\s*:|\bdata\s*:\s*text/html|\b(?:xlink:)?href\s*=\s*["']\s*(?!#))"#,
        options: .caseInsensitive
    )

    static func sanitizedMathMl(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let openRange = trimmed.range(of: "<math", options: .caseInsensitive),
              let closeRange = trimmed.range(of: "</math>", options: [.caseInsensitive, .backwards]),
              openRange.lowerBound < closeRange.lowerBound else {
            return nil
        }
        let candidate = String(trimmed[openRange.lowerBound..<closeRange.upperBound])
        let fullRange = NSRange(candidate.startIndex..., in: candidate)
        if let pattern = unsafeMathMlPattern, pattern.firstMatch(in: candidate, range: fullRange) != nil {
            return nil
        }
        return candidate
    }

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
        \(strictCspMeta)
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
        if let safeMathMl = sanitizedMathMl(mathMl) {
            bodyFragment = """
            <div class="formula-mathml">\(safeMathMl)</div>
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
        \(strictCspMeta)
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
        web.navigationDelegate = context.coordinator
        syncHtml(web: web, coordinator: context.coordinator)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        syncHtml(web: uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.navigationDelegate = nil
        uiView.stopLoading()
        uiView.loadHTMLString("", baseURL: nil)
    }

    private func syncHtml(web: WKWebView, coordinator: Coordinator) {
        guard coordinator.lastHtml != html || coordinator.lastIsDark != isDark else { return }
        coordinator.lastHtml = html
        coordinator.lastIsDark = isDark
        coordinator.didReloadAfterTermination = false
        web.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHtml: String?
        var lastIsDark: Bool?
        var didReloadAfterTermination = false

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            let url = navigationAction.request.url
            let isLocalBlank = (url == nil || url?.absoluteString == "about:blank")
                && navigationAction.navigationType == .other
                && (navigationAction.targetFrame?.isMainFrame ?? true)
            decisionHandler(isLocalBlank ? .allow : .cancel)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !didReloadAfterTermination, let html = lastHtml else { return }
            didReloadAfterTermination = true
            webView.loadHTMLString(html, baseURL: nil)
        }
    }
}

/// Unified fullscreen lightbox shared by Mermaid/Graphviz/SVG diagrams and complex LaTeX formulas.
struct OrbitMediaLightboxView: View {
    let content: OrbitLightboxContent
    let onDismiss: () -> Void

    @Environment(\.orbitPalette) private var palette
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied: Bool = false
    @State private var copyResetTask: Task<Void, Never>? = nil

    private var renderedHtml: String {
        switch content {
        case let .diagram(_, svg, _):
            return OrbitLightboxHtml.buildSvgHtml(svg: svg, isDark: palette.isDark, allowZoomScroll: true)
        case let .math(_, tex, mathMl):
            return OrbitLightboxHtml.buildMathHtml(tex: tex, mathMl: mathMl, isDark: palette.isDark)
        }
    }

    var body: some View {
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        NavigationStack {
            ZStack(alignment: .top) {
                OrbitLightboxWebCanvas(html: renderedHtml, isDark: palette.isDark)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.canvas.ignoresSafeArea())

                if copied {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.direct)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Copied source"))
                            .font(OrbitTypography.meta(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                    }
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.xs + 2)
                    .background(palette.elevated, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            palette.isDark ? palette.borderDefault : palette.hairline,
                            lineWidth: strokeWidth
                        )
                    )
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
                        .orbitSymbolReplaceTransition()
                    }
                }
            }
        }
    }

    private func copySource() {
        UIPasteboard.general.string = content.copyableSource
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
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
    var contentHash: String = ""
    var onExpandLightbox: ((OrbitLightboxContent) -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.orbitDiagramRenderer) private var diagramRenderer
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.orbitManualDisclosureHandler) private var manualDisclosureHandler

    @State private var rendered: FfiRenderDiagramView?
    @State private var rasterizedImage: UIImage?
    @State private var rasterizeFailed: Bool = false
    @State private var rasterizeRetryNonce: Int = 0
    @State private var isLoading: Bool = true
    @State private var showCode: Bool = false
    @State private var lightboxContent: OrbitLightboxContent? = nil
    @State private var copied: Bool = false
    @State private var copyResetTask: Task<Void, Never>? = nil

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

    private func resolvedPreviewSize(for render: FfiRenderDiagramView?, hashKey: String) -> CGSize? {
        let isRawSvg = kind == .svg
        let source = isRawSvg ? rawCode : render?.svg
        if let source, !source.isEmpty {
            let sizeKey = "\(hashKey)::\(isRawSvg ? "raw" : "out")::\(source.utf8.count)"
            if let cached = OrbitDiagramDiskCache.cachedSvgSize(forKey: sizeKey, compute: { Self.svgSize(source) }) {
                return cached
            }
        }
        guard let render, render.width > 0, render.height > 0 else { return nil }
        return CGSize(width: CGFloat(render.width), height: CGFloat(render.height))
    }

    /// Computes proportional raster snapshot dimensions preserving the diagram's natural aspect ratio
    /// (avoiding empty transparent letterboxing on wide/tall diagrams).
    private static func rasterTargetSize(for sourceSize: CGSize?) -> CGSize {
        let fallback = CGSize(width: 360, height: 220)
        guard let sourceSize,
              sourceSize.width.isFinite, sourceSize.height.isFinite,
              sourceSize.width > 0, sourceSize.height > 0 else {
            return fallback
        }
        let maxW: CGFloat = 680
        let maxH: CGFloat = 420
        let preferredScale: CGFloat = 1.15
        let minLongEdge: CGFloat = 280

        let w = sourceSize.width
        let h = sourceSize.height
        let longEdge = max(w, h)
        let floorScale = longEdge < minLongEdge ? (minLongEdge / longEdge) : preferredScale
        let desiredScale = max(preferredScale, floorScale)
        let boundedScale = min(desiredScale, maxW / w, maxH / h)
        let targetW = max(120, min(maxW, (w * boundedScale).rounded(.up)))
        let targetH = max(72, min(maxH, (h * boundedScale).rounded(.up)))
        return CGSize(width: targetW, height: targetH)
    }

    private func previewSurface<Content: View>(size: CGSize, @ViewBuilder content: () -> Content) -> some View {
        let ratio = max(0.35, min(3.0, size.width / max(size.height, 1)))
        let heightLimit = min(max(size.height * 1.15, 112), 420)
        // Outer card is 12pt radius; 4pt (OrbitSpacing.xs) inset -> 8pt concentric inner radius.
        return RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(palette.subtleFill.opacity(palette.isDark ? 0.55 : 0.45))
            .aspectRatio(ratio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: heightLimit)
            .overlay { content() }
            .clipped()
            .padding(OrbitSpacing.xs)
    }

    var body: some View {
        let hashKey = OrbitDiagramDiskCache.hashKey(
            kind: kind,
            isDark: palette.isDark,
            rawCode: rawCode,
            contentHash: contentHash
        )
        let currentPreviewSize = resolvedPreviewSize(for: rendered, hashKey: hashKey)
        let strokeWidth = 1.0 / max(displayScale, 1.0)
        let borderColor = palette.isDark ? palette.borderDefault : palette.hairline
        let needsLocalLightbox = onExpandLightbox == nil && hasValidSvg

        VStack(alignment: .leading, spacing: 0) {
            OrbitBlockHeaderBar {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(OrbitTypography.iconSmall)
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)

                    Text(headerTitle)
                        .font(OrbitTypography.code(.medium))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if let err = rendered?.error, !err.isEmpty {
                        Text(OrbitL10n.tr("Code view"))
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.warning.opacity(palette.isDark ? 0.16 : 0.12)))
                    }
                }
            } trailing: {
                HStack(spacing: 0) {
                    if hasValidSvg {
                        if dynamicTypeSize.isAccessibilitySize {
                            Button {
                                OrbitHaptics.trigger(.selection)
                                let nextShowCode = !showCode
                                manualDisclosureHandler.notify(expanding: nextShowCode)
                                OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                    showCode = nextShowCode
                                }
                            } label: {
                                Text(showCode ? OrbitL10n.tr("Diagram") : OrbitL10n.tr("Code"))
                                    .font(OrbitTypography.meta(.medium))
                                    .foregroundStyle(palette.fgPrimary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 8)
                                    .frame(minHeight: 26)
                                    .background(palette.subtleFill, in: Capsule())
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(showCode ? .isSelected : [])
                        } else {
                            HStack(spacing: 2) {
                                modeChip(title: OrbitL10n.tr("Diagram"), active: !showCode) {
                                    OrbitHaptics.trigger(.selection)
                                    manualDisclosureHandler.notify(expanding: false)
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                        showCode = false
                                    }
                                }
                                modeChip(title: OrbitL10n.tr("Code"), active: showCode) {
                                    OrbitHaptics.trigger(.selection)
                                    manualDisclosureHandler.notify(expanding: true)
                                    OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                                        showCode = true
                                    }
                                }
                            }
                            .padding(.horizontal, 2)
                            .background {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(palette.subtleFill)
                                    .frame(height: 28)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.trailing, 2)
                        }

                        Button {
                            openDiagramLightbox()
                        } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.fgMuted)
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Expand Diagram"))
                    }

                    Button {
                        copySource()
                    } label: {
                        Image(systemName: copied ? "checkmark" : "square.on.square")
                            .font(OrbitTypography.iconSmall)
                            .foregroundStyle(copied ? palette.direct : palette.fgMuted)
                            .orbitSymbolReplaceTransition()
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copied ? OrbitL10n.tr("Copied Diagram Source") : OrbitL10n.tr("Copy Diagram Source"))
                }
            }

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
                let size = currentPreviewSize ?? CGSize(width: 320, height: 180)
                if let rasterizedImage {
                    previewSurface(size: size) {
                        Image(uiImage: rasterizedImage)
                            .resizable()
                            .scaledToFit()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openDiagramLightbox() }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(OrbitL10n.fmt("%@ diagram", headerTitle))
                    .accessibilityHint(OrbitL10n.tr("Double tap to expand"))
                    .accessibilityAddTraits(.isButton)
                } else if rasterizeFailed {
                    VStack(spacing: OrbitSpacing.xs) {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(OrbitTypography.iconSmall)
                                .foregroundStyle(palette.warning)
                                .accessibilityHidden(true)
                            Text(OrbitL10n.tr("Preview unavailable"))
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgSecondary)
                        }
                        HStack(spacing: OrbitSpacing.xs) {
                            Button {
                                OrbitHaptics.trigger(.light)
                                rasterizeFailed = false
                                rasterizeRetryNonce += 1
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Retry"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(palette.fgPrimary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 30)
                                .background(palette.elevated, in: Capsule())
                                .overlay(Capsule().strokeBorder(borderColor, lineWidth: strokeWidth))
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                openDiagramLightbox()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(OrbitTypography.iconMicro)
                                        .accessibilityHidden(true)
                                    Text(OrbitL10n.tr("Open"))
                                        .font(OrbitTypography.meta(.semibold))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(palette.fgSecondary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 30)
                                .background(palette.subtleFill, in: Capsule())
                                .overlay(Capsule().strokeBorder(borderColor, lineWidth: strokeWidth))
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 108)
                    .padding(.horizontal, OrbitSpacing.md)
                    .padding(.vertical, OrbitSpacing.sm)
                    .background(
                        palette.subtleFill.opacity(palette.isDark ? 0.55 : 0.45),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .padding(OrbitSpacing.xs)
                } else {
                    previewSurface(size: size) {
                        renderingStatus(OrbitL10n.fmt("%@ diagram", kindTitle))
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openDiagramLightbox() }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(OrbitL10n.fmt("Rendering %@…", kindTitle))
                    .accessibilityHint(OrbitL10n.tr("Double tap to expand"))
                    .accessibilityAddTraits(.isButton)
                }
            } else if isLoading && !showCode {
                if let size = currentPreviewSize {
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
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(OrbitTypography.iconMicro)
                                .foregroundStyle(palette.warning)
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(err)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgSecondary)
                                .lineLimit(3)
                        }
                        .padding(.horizontal, OrbitSpacing.sm)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            palette.warning.opacity(palette.isDark ? 0.14 : 0.10),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.warning.opacity(palette.isDark ? 0.28 : 0.22), lineWidth: strokeWidth)
                        )
                    }
                    rawDiagramSourceBody
                }
                .padding(OrbitSpacing.sm)
            }
        }
        .orbitBlockCard(cornerRadius: 12)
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

            // Dwell briefly on RAM-cache miss so diagrams swept past during fast scrollbar scrubbing
            // cancel cleanly before touching disk I/O or the shared offscreen WKWebView rasterizer.
            do {
                try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }

            // 2. Bounded disk cache hit (<= 48 items LRU, async off-main-thread init)
            let (diskRender, diskImage) = await OrbitDiagramDiskCache.shared.loadCachedRender(
                hashKey: hashKey,
                kind: kind,
                isDark: palette.isDark,
                displayScale: displayScale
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

            // 3. Offscreen single-WebView rasterization -> aspect-preserving UIImage cached to disk & RAM
            if let resolvedRender, resolvedRender.error == nil, let svg = resolvedRender.svg, !svg.isEmpty {
                let targetSize = Self.rasterTargetSize(
                    for: resolvedPreviewSize(for: resolvedRender, hashKey: hashKey)
                )
                let snapshot = await OrbitDiagramOffscreenRasterizer.shared.rasterize(
                    hashKey: hashKey,
                    render: resolvedRender,
                    width: targetSize.width,
                    height: targetSize.height,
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
        .background {
            if needsLocalLightbox {
                Color.clear
                    .frame(width: 0, height: 0)
                    .fullScreenCover(item: $lightboxContent) { content in
                        OrbitMediaLightboxView(content: content) {
                            lightboxContent = nil
                        }
                        .environment(\.orbitPalette, palette)
                    }
            }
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
        OrbitHaptics.trigger(.light)
        let content = OrbitLightboxContent.diagram(title: headerTitle, svg: svg, rawCode: rawCode)
        if let onExpandLightbox {
            onExpandLightbox(content)
        } else {
            lightboxContent = content
        }
    }

    private var rawDiagramSourceBody: some View {
        let codeSize = OrbitDynamicType.scaledValue(12, textStyle: .footnote, dynamicTypeSize: dynamicTypeSize, maximum: 20)
        return OrbitHorizontalScrollFadeContainer(showsIndicators: true) {
            Text(rawCode)
                .font(.system(size: codeSize, weight: .regular, design: .monospaced))
                .foregroundStyle(palette.fgSecondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, OrbitSpacing.xs)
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
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: 24, maxHeight: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(active ? palette.elevated : Color.clear)
                )
                .frame(minHeight: OrbitSpacing.hitTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func copySource() {
        UIPasteboard.general.string = rawCode
        OrbitHaptics.trigger(.light)
        OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
            copied = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            OrbitMotion.withResolvedAnimation(OrbitMotion.ui, reduceMotion: reduceMotion) {
                copied = false
            }
            copyResetTask = nil
        }
    }
}
