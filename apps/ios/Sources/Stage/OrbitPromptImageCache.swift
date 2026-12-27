import ImageIO
import SwiftUI
import UIKit

// MARK: - Prompt Image LRU Cache (H-16)

/// Thread-safe main-actor LRU cache for prompt image attachments.
/// Synchronously serves already-decoded `UIImage` thumbnails so virtualized Stage
/// cell reuse never flickers, while coalescing concurrent remote file reads and
/// bounding decoded bitmap dimensions via ImageIO to avoid memory spikes.
@MainActor
final class OrbitPromptImageCache {
    static let shared = OrbitPromptImageCache()

    enum Resolution: String, Sendable {
        case thumbnail
        case preview
        case full
    }

    private nonisolated static let thumbnailMaxPixelSize: Int = 56 * 3
    private nonisolated static let previewMaxPixelSize: Int = 1280
    private nonisolated static let fullMaxPixelSize: Int = 2560
    private nonisolated static let maxBase64ByteCount: Int = 40 * 1024 * 1024
    private static let maxFailedKeys = 256
    private static let failedKeyTtlSeconds: TimeInterval = 30.0

    nonisolated static func loopbackMediaVariantUrl(_ url: URL, queryItems: [URLQueryItem]) -> URL {
        guard url.scheme?.lowercased() == "http",
              url.host == "127.0.0.1",
              url.path.hasPrefix("/m/"),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        let replacedNames = Set(queryItems.map(\.name))
        var merged = (components.queryItems ?? []).filter { !replacedNames.contains($0.name) }
        merged.append(contentsOf: queryItems)
        components.queryItems = merged
        return components.url ?? url
    }

    private let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()

    private var failedKeys: [String: TimeInterval] = [:]
    private var failedKeyOrder: [String] = []
    private var inflightTasks: [String: Task<UIImage?, Never>] = [:]
    private var memoryWarningObserver: NSObjectProtocol?
    private var mediaUrlResolver: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) -> URL?)?
    private var fallbackFileReader: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?)?

    var activeHostId: String = "" {
        didSet {
            if !activeHostId.isEmpty {
                clearFailedKeys(forHostId: activeHostId)
            }
        }
    }

    var localHostIds: Set<String> = []

    nonisolated static func isPathInsideAppSandboxContainer(
        _ path: String,
        sandboxRoots: [String]? = nil
    ) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        let normalizedTarget = URL(fileURLWithPath: trimmed).standardizedFileURL.resolvingSymlinksInPath().path
        let roots: [String] = sandboxRoots ?? {
            var collected: [String] = [NSTemporaryDirectory()]
            let fm = FileManager.default
            if let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first?.path {
                collected.append(caches)
            }
            if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path {
                collected.append(appSupport)
            }
            return collected
        }()
        for rawRoot in roots where !rawRoot.isEmpty {
            let normRoot = URL(fileURLWithPath: rawRoot).standardizedFileURL.resolvingSymlinksInPath().path
            guard !normRoot.isEmpty, normRoot != "/" else { continue }
            if normalizedTarget == normRoot || normalizedTarget.hasPrefix(normRoot + "/") {
                return true
            }
        }
        return false
    }

    nonisolated static func canReadLocalFilesystemPath(
        _ path: String,
        hostId: String,
        localHostIds: Set<String>,
        sandboxRoots: [String]? = nil
    ) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        if !hostId.isEmpty && localHostIds.contains(hostId) {
            return true
        }
        return isPathInsideAppSandboxContainer(trimmed, sandboxRoots: sandboxRoots)
    }

    func configureMediaUrlResolver(
        _ resolver: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) -> URL?
    ) {
        mediaUrlResolver = resolver
        clearFailedKeys()
    }

    func configureFallbackFileReader(
        _ reader: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?
    ) {
        fallbackFileReader = reader
    }

    func fallbackReadWorkspaceFile(hostId: String, cwd: String, path: String) async -> FfiWorkspaceFile? {
        guard let fallbackFileReader else { return nil }
        return await fallbackFileReader(hostId, cwd, path)
    }

    func resolvedMediaUrl(hostId: String, cwd: String, path: String) -> URL? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("https://") || trimmed.lowercased().hasPrefix("http://") {
            return URL(string: trimmed)
        }
        return mediaUrlResolver?(hostId, cwd, trimmed)
    }

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evictAll()
            }
        }
    }

    private static func cacheKey(hostId: String, cwd: String, path: String, resolution: Resolution) -> String {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = path.hasPrefix("/") ? "" : cwd
        return "\(resolution.rawValue)::\(hostId)::\(base.utf8.count):\(base)\(path)"
    }

    func cachedImage(hostId: String, cwd: String, path: String, resolution: Resolution = .full) -> UIImage? {
        let key = Self.cacheKey(hostId: hostId, cwd: cwd, path: path, resolution: resolution)
        return memoryCache.object(forKey: key as NSString)
    }

    private func isKeyCurrentlyFailed(_ key: String) -> Bool {
        guard let failedAt = failedKeys[key] else { return false }
        if ProcessInfo.processInfo.systemUptime - failedAt >= Self.failedKeyTtlSeconds {
            failedKeys.removeValue(forKey: key)
            return false
        }
        return true
    }

    func isFailed(hostId: String, cwd: String, path: String, resolution: Resolution) -> Bool {
        isKeyCurrentlyFailed(Self.cacheKey(hostId: hostId, cwd: cwd, path: path, resolution: resolution))
    }

    func clearFailedKeys(forHostId hostId: String? = nil) {
        guard let hostId, !hostId.isEmpty else {
            failedKeys.removeAll()
            failedKeyOrder.removeAll()
            return
        }
        let needle = "::\(hostId)::"
        failedKeys = failedKeys.filter { !$0.key.contains(needle) }
        failedKeyOrder.removeAll { $0.contains(needle) }
    }

    func evictAll() {
        memoryCache.removeAllObjects()
        failedKeys.removeAll()
        failedKeyOrder.removeAll()
    }

    private func recordFailedKey(_ key: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let wasPresent = failedKeys[key] != nil
        failedKeys[key] = now
        if !wasPresent {
            failedKeyOrder.append(key)
        }
        if failedKeyOrder.count > Self.maxFailedKeys {
            let overflow = failedKeyOrder.count - Self.maxFailedKeys
            for evicted in failedKeyOrder.prefix(overflow) {
                if let recordedAt = failedKeys[evicted],
                   now - recordedAt >= Self.failedKeyTtlSeconds || failedKeys.count > Self.maxFailedKeys {
                    failedKeys.removeValue(forKey: evicted)
                }
            }
            failedKeyOrder.removeFirst(overflow)
        }
    }

    func loadImage(
        hostId: String,
        cwd: String,
        path: String,
        resolution: Resolution = .full,
        forceRetry: Bool = false,
        reader: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?
    ) async -> UIImage? {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else { return nil }

        let key = Self.cacheKey(hostId: hostId, cwd: cwd, path: trimmedPath, resolution: resolution)
        let nsKey = key as NSString

        if let hit = memoryCache.object(forKey: nsKey) {
            return hit
        }

        if forceRetry {
            failedKeys.removeValue(forKey: key)
        } else if isKeyCurrentlyFailed(key) {
            return nil
        }

        if let existingTask = inflightTasks[key] {
            return await existingTask.value
        }

        let lowerPath = trimmedPath.lowercased()
        let inlineHttpUrl: URL? =
            (lowerPath.hasPrefix("https://") || lowerPath.hasPrefix("http://"))
            ? URL(string: trimmedPath)
            : nil
        let capturedResolver = inlineHttpUrl == nil ? mediaUrlResolver : nil
        let allowDirectLocalRead = Self.canReadLocalFilesystemPath(
            trimmedPath,
            hostId: hostId,
            localHostIds: localHostIds
        )

        let task = Task<UIImage?, Never> {
            // Fast local-path check via streaming ImageIO URL source (restricted strictly to the iOS
            // app's own sandbox container or a genuinely local host so remote `/tmp/...` paths never
            // collide with unrelated files on the local device).
            if allowDirectLocalRead {
                let localDecoded: UIImage? = await Task.detached(priority: .userInitiated) {
                    let url = URL(fileURLWithPath: trimmedPath)
                    guard FileManager.default.isReadableFile(atPath: trimmedPath) else {
                        return nil
                    }
                    let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
                    guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
                        return nil
                    }
                    return Self.decode(from: source, resolution: resolution)
                }.value
                if let localDecoded {
                    return localDecoded
                }
            }

            // Resolve UniFFI loopback media URL off `@MainActor` so 120Hz Stage scrolling never blocks on FFI.
            let resolvedDirectUrl: URL?
            if let inlineHttpUrl {
                resolvedDirectUrl = inlineHttpUrl
            } else if let capturedResolver {
                resolvedDirectUrl = await Task.detached(priority: .userInitiated) {
                    capturedResolver(hostId, cwd, trimmedPath)
                }.value
            } else {
                resolvedDirectUrl = nil
            }

            // Ultra-fast zero-Base64 loopback HTTP Range URL (backed by Rust disk cache -> zero double-fetch).
            if let directUrl = resolvedDirectUrl {
                let requestUrl: URL
                switch resolution {
                case .thumbnail:
                    requestUrl = Self.loopbackMediaVariantUrl(
                        directUrl,
                        queryItems: [
                            URLQueryItem(name: "preview", value: "1"),
                            URLQueryItem(name: "w", value: "320"),
                            URLQueryItem(name: "q", value: "78")
                        ]
                    )
                case .preview:
                    requestUrl = Self.loopbackMediaVariantUrl(
                        directUrl,
                        queryItems: [
                            URLQueryItem(name: "preview", value: "1"),
                            URLQueryItem(name: "w", value: "1280"),
                            URLQueryItem(name: "q", value: "82")
                        ]
                    )
                case .full:
                    requestUrl = directUrl
                }
                let httpDecoded: UIImage? = await Task.detached(priority: .userInitiated) {
                    var req = URLRequest(url: requestUrl)
                    req.timeoutInterval = 25
                    guard let (data, resp) = try? await URLSession.shared.data(for: req),
                          let http = resp as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          !data.isEmpty else {
                        return nil
                    }
                    return Self.decode(data, resolution: resolution)
                }.value
                if let httpDecoded {
                    return httpDecoded
                }
            }

            guard !hostId.isEmpty else { return nil }
            guard let file = await reader(hostId, cwd, trimmedPath) else {
                return nil
            }
            return await Self.decodeWorkspaceImage(file, resolution: resolution)
        }

        inflightTasks[key] = task
        let decoded = await task.value
        inflightTasks.removeValue(forKey: key)

        if let image = decoded {
            failedKeys.removeValue(forKey: key)
            memoryCache.setObject(image, forKey: nsKey, cost: Self.estimatedMemoryCost(for: image))
            return image
        } else {
            recordFailedKey(key)
            return nil
        }
    }

    private nonisolated static func decodeWorkspaceImage(_ file: FfiWorkspaceFile, resolution: Resolution) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let kind = file.contentKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let raw = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty, raw.utf8.count <= maxBase64ByteCount else { return nil }

            let base64Body: String
            if raw.hasPrefix("data:"), let commaIdx = raw.firstIndex(of: ",") {
                base64Body = String(raw[raw.index(after: commaIdx)...])
            } else {
                base64Body = raw
            }

            if kind == "image" || kind == "image_base64" || kind == "binary" || OrbitPathLogic.isPreviewableImagePath(file.path) {
                if let data = Data(base64Encoded: base64Body, options: .ignoreUnknownCharacters) {
                    return decode(data, resolution: resolution)
                }
            }
            return nil
        }.value
    }

    private nonisolated static func decode(_ data: Data, resolution: Resolution) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
            return nil
        }
        return decode(from: source, resolution: resolution)
    }

    /// Downsamples both thumbnail and full-resolution images off the main thread with EXIF
    /// orientation applied and eager bitmap decoding, bounding worst-case RGBA footprint.
    private nonisolated static func decode(from source: CGImageSource, resolution: Resolution) -> UIImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let pixelHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let maxSourceDimension = max(pixelWidth, pixelHeight)

        let cap: Int
        switch resolution {
        case .thumbnail:
            cap = thumbnailMaxPixelSize
        case .preview:
            cap = previewMaxPixelSize
        case .full:
            cap = fullMaxPixelSize
        }
        let targetMaxDimension = maxSourceDimension > 0 ? min(maxSourceDimension, cap) : cap

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, targetMaxDimension)
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }

        // Safe fallback for exotic containers only when the raw bitmap stays within our pixel budget.
        let maxPixels = Int64(fullMaxPixelSize) * Int64(fullMaxPixelSize)
        if resolution == .full, pixelWidth > 0, pixelHeight > 0 {
            let (pixelCount, overflow) = Int64(pixelWidth).multipliedReportingOverflow(by: Int64(pixelHeight))
            if !overflow && pixelCount <= maxPixels {
                let decodeOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
                if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, decodeOptions as CFDictionary) {
                    return UIImage(cgImage: cgImage)
                }
            }
        }
        return nil
    }

    private nonisolated static func estimatedMemoryCost(for image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        let pixels = Int(image.size.width * image.scale) * Int(image.size.height * image.scale)
        return max(1, pixels * 4)
    }
}

// MARK: - Gallery Presentation Models

struct OrbitPromptImageGalleryItem: Identifiable, Equatable, Hashable {
    let id: String
    let path: String
    let label: String
    let hostId: String
    let cwd: String

    init(index: Int, path: String, label: String, hostId: String, cwd: String) {
        self.id = "\(index)::\(hostId)::\(path)"
        self.path = path
        self.label = label
        self.hostId = hostId
        self.cwd = cwd
    }
}

struct PromptImageGalleryPresentation: Identifiable, Equatable {
    let id: String
    let items: [OrbitPromptImageGalleryItem]
    let initialIndex: Int

    init(items: [OrbitPromptImageGalleryItem], initialIndex: Int) {
        self.items = items
        self.initialIndex = min(max(0, initialIndex), max(0, items.count - 1))
        let firstKey = items.first?.id ?? "empty"
        self.id = "\(firstKey)#\(self.initialIndex)#\(items.count)"
    }
}
