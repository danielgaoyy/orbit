import CryptoKit
import SwiftUI
import UIKit

// MARK: - Diagram Renderer Environment Key & Pure-Swift Classifier

/// Pure-Swift zero-FFI diagram classifier + bounded `NSCache` memoization so scrolling Markdown
/// code blocks NEVER cross UniFFI synchronously on `@MainActor`.
enum OrbitDiagramClassifier {
    private final class KindBox: NSObject {
        let language: String
        let source: String
        let kind: FfiDiagramKind?

        init(language: String, source: String, kind: FfiDiagramKind?) {
            self.language = language
            self.source = source
            self.kind = kind
        }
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

    private static let mermaidDirectKeywords: [String] = [
        "flowchart", "sequencediagram", "classdiagram", "statediagram",
        "erdiagram", "gantt", "pie", "gitgraph", "mindmap", "timeline",
        "journey", "quadrantchart", "xychart", "sankey", "block-beta",
        "packet-beta", "architecture-beta", "kanban", "c4context",
        "c4container", "c4component", "c4dynamic", "c4deployment",
        "zenuml", "requirementdiagram"
    ]

    private static let mermaidGraphDirections: Set<String> = [
        "td", "tb", "bt", "rl", "lr"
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

        let memoKey = "\(lowerLang)::\(source.utf8.count)::\(source.hashValue)" as NSString
        if let hit = memoCache.object(forKey: memoKey),
           hit.language == lowerLang,
           hit.source == source {
            return hit.kind
        }
        let detected = classifyPureSwift(trimmed: trimmed)
        memoCache.setObject(KindBox(language: lowerLang, source: source, kind: detected), forKey: memoKey)
        return detected
    }

    private static func classifyPureSwift(trimmed: Substring) -> FfiDiagramKind? {
        let sample = String(trimmed.prefix(2048))
        let lowerSample = sample.lowercased()

        // 1. SVG detection (`<svg ...>` directly or after XML/comment prolog)
        if lowerSample.hasPrefix("<svg")
            || ((lowerSample.hasPrefix("<?xml") || lowerSample.hasPrefix("<!--"))
                && lowerSample.contains("<svg")) {
            if lowerSample.contains("</svg>")
                || lowerSample.contains("xmlns")
                || lowerSample.contains("viewbox")
                || lowerSample.contains("<path")
                || lowerSample.contains("<rect")
                || lowerSample.contains("<circle")
                || lowerSample.contains("<g") {
                return .svg
            }
        }

        // 2. Skip leading YAML frontmatter (`--- ... ---`), Mermaid comments (`%%`), C/DOT comments (`/*`, `//`, `#`)
        let firstMeaningfulLine = extractFirstMeaningfulLine(from: sample)
        guard !firstMeaningfulLine.isEmpty else { return nil }
        let lineLower = firstMeaningfulLine.lowercased()

        // 3. Mermaid explicit keywords
        for keyword in mermaidDirectKeywords {
            if matchesLeadingToken(lineLower, token: keyword) {
                return .mermaid
            }
        }
        if matchesLeadingToken(lineLower, token: "graph") {
            let tokens = lineLower.split(whereSeparator: { $0.isWhitespace || $0 == ";" })
            if tokens.count >= 2 && mermaidGraphDirections.contains(String(tokens[1])) {
                return .mermaid
            }
        }

        // 4. Graphviz (`[strict] (di)?graph [name] {`)
        let graphvizHead: Substring = {
            if matchesLeadingToken(lineLower, token: "strict") {
                return lineLower.dropFirst("strict".count).drop(while: { $0.isWhitespace })
            }
            return Substring(lineLower)
        }()
        if matchesLeadingToken(String(graphvizHead), token: "digraph")
            || matchesLeadingToken(String(graphvizHead), token: "graph") {
            if sample.contains("{") {
                return .graphviz
            }
        }

        return nil
    }

    private static func matchesLeadingToken(_ line: String, token: String) -> Bool {
        guard line.hasPrefix(token) else { return false }
        let nextIdx = line.index(line.startIndex, offsetBy: token.count)
        if nextIdx == line.endIndex { return true }
        let ch = line[nextIdx]
        return ch.isWhitespace || ch == "-" || ch == ":" || ch == "{" || ch == ";"
    }

    private static func extractFirstMeaningfulLine(from sample: String) -> String {
        let lines = sample.split(separator: "\n", omittingEmptySubsequences: false)
        var idx = 0
        if idx < lines.count && lines[idx].trimmingCharacters(in: .whitespacesAndNewlines) == "---" {
            idx += 1
            while idx < lines.count && lines[idx].trimmingCharacters(in: .whitespacesAndNewlines) != "---" {
                idx += 1
            }
            if idx < lines.count { idx += 1 }
        }
        var inBlockComment = false
        while idx < lines.count {
            let line = lines[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            idx += 1
            if line.isEmpty { continue }
            if inBlockComment {
                if line.contains("*/") { inBlockComment = false }
                continue
            }
            if line.hasPrefix("/*") {
                if !line.contains("*/") { inBlockComment = true }
                continue
            }
            if line.hasPrefix("%%") || line.hasPrefix("//") || line.hasPrefix("#") {
                continue
            }
            return line
        }
        return ""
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
