import AVKit
import ImageIO
import PDFKit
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

    private static let maxFailedKeys = 256
    private var failedKeys: Set<String> = []
    private var failedKeyOrder: [String] = []
    private var inflightTasks: [String: Task<UIImage?, Never>] = [:]
    private var memoryWarningObserver: NSObjectProtocol?
    private var mediaUrlResolver: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) -> URL?)?
    private var fallbackFileReader: (@Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?)?
    var activeHostId: String = ""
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

    func isFailed(hostId: String, cwd: String, path: String, resolution: Resolution) -> Bool {
        failedKeys.contains(Self.cacheKey(hostId: hostId, cwd: cwd, path: path, resolution: resolution))
    }

    func evictAll() {
        memoryCache.removeAllObjects()
        failedKeys.removeAll()
        failedKeyOrder.removeAll()
    }

    private func recordFailedKey(_ key: String) {
        guard failedKeys.insert(key).inserted else { return }
        failedKeyOrder.append(key)
        if failedKeyOrder.count > Self.maxFailedKeys {
            let overflow = failedKeyOrder.count - Self.maxFailedKeys
            for evicted in failedKeyOrder.prefix(overflow) {
                failedKeys.remove(evicted)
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
            failedKeys.remove(key)
        } else if failedKeys.contains(key) {
            return nil
        }

        if let existingTask = inflightTasks[key] {
            return await existingTask.value
        }

        let resolvedDirectUrl = resolvedMediaUrl(hostId: hostId, cwd: cwd, path: trimmedPath)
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
            failedKeys.remove(key)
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

// MARK: - Prompt Image Thumbnail (56x56pt Rounded-12, Zero-Flicker Sync Hit)

struct OrbitPromptImageThumbnailView: View {
    let hostId: String
    let cwd: String
    let path: String
    let label: String
    let reader: @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?
    let onTap: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var loadedImage: UIImage?
    @State private var didFail: Bool

    init(
        hostId: String,
        cwd: String,
        path: String,
        label: String,
        reader: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?,
        onTap: @escaping () -> Void
    ) {
        self.hostId = hostId
        self.cwd = cwd
        self.path = path
        self.label = label
        self.reader = reader
        self.onTap = onTap
        let cached = OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: path, resolution: .thumbnail)
        self._loadedImage = State(initialValue: cached)
        self._didFail = State(initialValue: cached == nil && OrbitPromptImageCache.shared.isFailed(hostId: hostId, cwd: cwd, path: path, resolution: .thumbnail))
    }

    private var accessibilityStatusValue: String {
        if loadedImage != nil { return "" }
        if didFail { return OrbitL10n.tr("Unable to load image") }
        return OrbitL10n.tr("Loading…")
    }

    var body: some View {
        Button {
            OrbitHaptics.trigger(.light)
            onTap()
        } label: {
            Group {
                if let image = loadedImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                        )
                } else if didFail {
                    VStack(spacing: 3) {
                        Image(systemName: "photo")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(label)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 4)
                    }
                    .frame(width: 56, height: 56)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.subtleFill)
                        ProgressView()
                            .controlSize(.mini)
                    }
                    .frame(width: 56, height: 56)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.95, pressedOpacity: 0.85))
        .accessibilityLabel(OrbitL10n.fmt("Preview image %@", label))
        .accessibilityValue(accessibilityStatusValue)
        .task(id: "\(hostId)::\(cwd)::\(path)") {
            if let hit = OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: path, resolution: .thumbnail) {
                loadedImage = hit
                didFail = false
                return
            }
            loadedImage = nil
            didFail = false
            // Dwell briefly on cache miss so image thumbnails swept past during fast scrollbar scrubbing
            // cancel before firing workspace file RPC reads.
            do {
                try await Task.sleep(nanoseconds: OrbitScrollScrubLogic.rowAsyncMissDebounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            let fetched = await OrbitPromptImageCache.shared.loadImage(
                hostId: hostId,
                cwd: cwd,
                path: path,
                resolution: .thumbnail,
                reader: reader
            )
            guard !Task.isCancelled else { return }
            if let fetched {
                loadedImage = fetched
                didFail = false
            } else {
                didFail = true
            }
        }
    }
}

// MARK: - Fullscreen Swipeable Pinch-to-Zoom Gallery Lightbox (H-16)

struct PromptImageGalleryView: View {
    let presentation: PromptImageGalleryPresentation
    let reader: @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?
    var onOpenFile: ((String) -> Void)? = nil
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentIndex: Int
    @State private var isChromeVisible: Bool = true
    @State private var dismissDragY: CGFloat = 0
    @State private var loadedImageRevision: Int = 0

    init(
        presentation: PromptImageGalleryPresentation,
        reader: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?,
        onOpenFile: ((String) -> Void)? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.presentation = presentation
        self.reader = reader
        self.onOpenFile = onOpenFile
        self.onDismiss = onDismiss
        self._currentIndex = State(initialValue: presentation.initialIndex)
    }

    private var safeIndex: Int {
        guard !presentation.items.isEmpty else { return 0 }
        return min(max(0, currentIndex), presentation.items.count - 1)
    }

    private var currentItem: OrbitPromptImageGalleryItem? {
        guard !presentation.items.isEmpty else { return nil }
        return presentation.items[safeIndex]
    }

    private var currentShareableImage: UIImage? {
        _ = loadedImageRevision
        guard let item = currentItem else { return nil }
        return OrbitPromptImageCache.shared.cachedImage(
            hostId: item.hostId,
            cwd: item.cwd,
            path: item.path,
            resolution: .full
        )
    }

    private var backdropOpacity: Double {
        let drag = abs(Double(dismissDragY))
        return max(0.22, 1.0 - drag / 360.0)
    }

    private var dismissScale: CGFloat {
        guard !reduceMotion else { return 1.0 }
        return max(0.86, 1.0 - max(0, dismissDragY) / 1400.0)
    }

    private var shouldShowChrome: Bool {
        if UIAccessibility.isVoiceOverRunning { return true }
        return isChromeVisible && abs(dismissDragY) < 8
    }

    var body: some View {
        let chromeVisible = shouldShowChrome
        let shareImage = currentShareableImage

        ZStack {
            Color.black
                .opacity(backdropOpacity)
                .ignoresSafeArea()

            if !presentation.items.isEmpty {
                TabView(selection: $currentIndex) {
                    ForEach(Array(presentation.items.enumerated()), id: \.element.id) { idx, item in
                        ZoomablePromptImagePage(
                            item: item,
                            isActivePage: idx == currentIndex,
                            keepDecodedImage: abs(idx - currentIndex) <= 1,
                            reduceMotion: reduceMotion,
                            reader: reader,
                            onToggleChrome: {
                                withAnimation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion)) {
                                    isChromeVisible.toggle()
                                }
                            },
                            onDismissDragChanged: { translationY in
                                dismissDragY = max(0, translationY)
                            },
                            onDismissDragEnded: { translationY, predictedEndY in
                                if translationY > 110 || predictedEndY > 220 {
                                    OrbitHaptics.trigger(.light)
                                    onDismiss()
                                } else {
                                    withAnimation(OrbitMotion.resolve(OrbitMotion.panel, reduceMotion: reduceMotion)) {
                                        dismissDragY = 0
                                    }
                                }
                            },
                            onImageAvailabilityChanged: {
                                loadedImageRevision &+= 1
                            }
                        )
                        .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .scaleEffect(dismissScale)
                .offset(y: max(0, dismissDragY))
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                // Top floating HUD: 1 / N pill counter + Share + Close (>= 44x44pt hit targets)
                HStack(spacing: OrbitSpacing.sm) {
                    if !presentation.items.isEmpty {
                        let displayedPosition = safeIndex + 1
                        Text("\(displayedPosition) / \(presentation.items.count)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.94))
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: false,
                                fallbackFill: Color.white.opacity(0.14),
                                fallbackBorder: Color.white.opacity(0.20)
                            )
                            .accessibilityLabel(
                                OrbitL10n.fmt("Image %d of %d", displayedPosition, presentation.items.count)
                            )
                    }

                    Spacer(minLength: 0)

                    OrbitGlassContainer(spacing: OrbitSpacing.xs) {
                        HStack(spacing: 2) {
                            if let item = currentItem, let shareImage {
                                ShareLink(
                                    item: Image(uiImage: shareImage),
                                    preview: SharePreview(item.label, image: Image(uiImage: shareImage))
                                ) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 36, height: 36)
                                        .orbitGlassSurface(
                                            in: Circle(),
                                            interactive: true,
                                            fallbackFill: Color.white.opacity(0.16),
                                            fallbackBorder: Color.white.opacity(0.22)
                                        )
                                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                                .accessibilityLabel(OrbitL10n.tr("Share image"))
                            }

                            Button {
                                OrbitHaptics.trigger(.light)
                                onDismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, height: 36)
                                    .orbitGlassSurface(
                                        in: Circle(),
                                        interactive: true,
                                        fallbackFill: Color.white.opacity(0.16),
                                        fallbackBorder: Color.white.opacity(0.22)
                                    )
                                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                            .accessibilityLabel(OrbitL10n.tr("Close image gallery"))
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.sm)
                .padding(.bottom, OrbitSpacing.md)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0.62), Color.black.opacity(0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
                )
                .opacity(chromeVisible ? 1 : 0)
                .allowsHitTesting(chromeVisible)

                Spacer(minLength: 0)

                // Bottom caption bar
                if let item = currentItem {
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(item.label)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(Color.white.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let onOpenFile, !item.path.isEmpty {
                            Spacer(minLength: 8)
                            Button {
                                OrbitHaptics.trigger(.light)
                                onDismiss()
                                onOpenFile(item.path)
                            } label: {
                                Text(OrbitL10n.tr("Open File"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 30)
                                    .orbitGlassSurface(
                                        in: Capsule(),
                                        interactive: true,
                                        fallbackFill: Color.white.opacity(0.16),
                                        fallbackBorder: Color.white.opacity(0.22)
                                    )
                                    .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                            .accessibilityLabel(OrbitL10n.tr("Open File"))
                            .accessibilityValue(item.label)
                        }
                    }
                    .padding(.horizontal, OrbitSpacing.lg)
                    .padding(.vertical, OrbitSpacing.sm)
                    .background(
                        LinearGradient(
                            colors: [Color.black.opacity(0), Color.black.opacity(0.68)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .bottom)
                        .allowsHitTesting(false)
                    )
                    .opacity(chromeVisible ? 1 : 0)
                    .allowsHitTesting(chromeVisible)
                }
            }
            .animation(OrbitMotion.resolve(OrbitMotion.ui, reduceMotion: reduceMotion), value: chromeVisible)
        }
        .accessibilityAction(.escape) {
            onDismiss()
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Pinch-to-Zoom Single Page

private struct ZoomablePromptImagePage: View {
    let item: OrbitPromptImageGalleryItem
    let isActivePage: Bool
    let keepDecodedImage: Bool
    let reduceMotion: Bool
    let reader: @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?
    let onToggleChrome: () -> Void
    let onDismissDragChanged: (CGFloat) -> Void
    let onDismissDragEnded: (CGFloat, CGFloat) -> Void
    let onImageAvailabilityChanged: () -> Void

    @State private var image: UIImage?
    @State private var previewThumbnail: UIImage?
    @State private var isLoading: Bool
    @State private var loadFailed: Bool
    @State private var retryNonce: Int = 0

    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragTranslation: CGSize = .zero
    @State private var dismissAxisLock: Axis? = nil

    private let minScale: CGFloat = 1.0
    private let maxScale: CGFloat = 4.5

    init(
        item: OrbitPromptImageGalleryItem,
        isActivePage: Bool,
        keepDecodedImage: Bool,
        reduceMotion: Bool,
        reader: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?,
        onToggleChrome: @escaping () -> Void,
        onDismissDragChanged: @escaping (CGFloat) -> Void,
        onDismissDragEnded: @escaping (CGFloat, CGFloat) -> Void,
        onImageAvailabilityChanged: @escaping () -> Void
    ) {
        self.item = item
        self.isActivePage = isActivePage
        self.keepDecodedImage = keepDecodedImage
        self.reduceMotion = reduceMotion
        self.reader = reader
        self.onToggleChrome = onToggleChrome
        self.onDismissDragChanged = onDismissDragChanged
        self.onDismissDragEnded = onDismissDragEnded
        self.onImageAvailabilityChanged = onImageAvailabilityChanged
        let cachedFull = keepDecodedImage
            ? OrbitPromptImageCache.shared.cachedImage(hostId: item.hostId, cwd: item.cwd, path: item.path, resolution: .full)
            : nil
        let cachedThumb = cachedFull == nil
            ? OrbitPromptImageCache.shared.cachedImage(hostId: item.hostId, cwd: item.cwd, path: item.path, resolution: .thumbnail)
            : nil
        self._image = State(initialValue: cachedFull)
        self._previewThumbnail = State(initialValue: cachedThumb)
        self._isLoading = State(initialValue: cachedFull == nil)
        self._loadFailed = State(initialValue: false)
    }

    private var effectiveScale: CGFloat {
        min(maxScale, max(minScale * 0.85, zoomScale * gestureScale))
    }

    private var effectiveOffset: CGSize {
        CGSize(
            width: panOffset.width + dragTranslation.width,
            height: panOffset.height + dragTranslation.height
        )
    }

    private var isZoomed: Bool {
        zoomScale > 1.01
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(effectiveScale)
                        .offset(effectiveOffset)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            toggleDoubleTapZoom()
                        }
                        .onTapGesture(count: 1) {
                            onToggleChrome()
                        }
                        .highPriorityGesture(
                            panGesture(imageSize: image.size, in: geo.size),
                            including: isZoomed ? .all : .subviews
                        )
                        .simultaneousGesture(magnificationGesture(imageSize: image.size, in: geo.size))
                        .simultaneousGesture(dismissDragGesture, including: isZoomed ? .subviews : .all)
                        .accessibilityLabel(item.label)
                        .accessibilityAddTraits(.isImage)
                        .accessibilityHint(
                            zoomScale > 1.25
                                ? OrbitL10n.tr("Double-tap to zoom out")
                                : OrbitL10n.tr("Double-tap to zoom in")
                        )
                        .accessibilityAction(
                            named: zoomScale > 1.25 ? OrbitL10n.tr("Reset zoom") : OrbitL10n.tr("Zoom in")
                        ) {
                            toggleDoubleTapZoom()
                        }
                } else if loadFailed {
                    VStack(spacing: OrbitSpacing.md) {
                        Image(systemName: "photo")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.65))
                            .accessibilityHidden(true)

                        Text(OrbitL10n.tr("Unable to load image"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(Color.white.opacity(0.88))

                        Button {
                            OrbitHaptics.trigger(.light)
                            retryNonce += 1
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(height: 36)
                                .background(Color.white.opacity(0.18), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5)
                                )
                                .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(OrbitDockPressableButtonStyle())
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .simultaneousGesture(dismissDragGesture)
                } else {
                    ZStack {
                        if let previewThumbnail {
                            Image(uiImage: previewThumbnail)
                                .resizable()
                                .scaledToFit()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .opacity(isLoading ? 0.65 : 1.0)
                        }
                        if isLoading {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.1)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 1) {
                        onToggleChrome()
                    }
                    .simultaneousGesture(dismissDragGesture)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(isLoading ? OrbitL10n.tr("Loading…") : item.label)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onChange(of: isActivePage) { _, active in
            if !active {
                if zoomScale != 1.0 || panOffset != .zero || dragTranslation != .zero {
                    zoomScale = 1.0
                    gestureScale = 1.0
                    panOffset = .zero
                    dragTranslation = .zero
                }
                if dismissAxisLock != nil {
                    dismissAxisLock = nil
                    onDismissDragChanged(0)
                }
            }
        }
        .onChange(of: keepDecodedImage) { _, shouldKeep in
            if !shouldKeep && image != nil {
                // Release strong reference on distant pages (>1 away) so NSCache can evict under memory pressure.
                if previewThumbnail == nil {
                    previewThumbnail = OrbitPromptImageCache.shared.cachedImage(
                        hostId: item.hostId,
                        cwd: item.cwd,
                        path: item.path,
                        resolution: .thumbnail
                    )
                }
                image = nil
            } else if shouldKeep && image == nil,
                      let hit = OrbitPromptImageCache.shared.cachedImage(
                        hostId: item.hostId,
                        cwd: item.cwd,
                        path: item.path,
                        resolution: .full
                      ) {
                image = hit
                previewThumbnail = nil
                isLoading = false
                loadFailed = false
            }
        }
        .task(id: "\(item.id)::\(isActivePage)::\(retryNonce)") {
            guard isActivePage else { return }
            let forceRetry = retryNonce > 0
            if !forceRetry,
               let hit = OrbitPromptImageCache.shared.cachedImage(hostId: item.hostId, cwd: item.cwd, path: item.path, resolution: .full) {
                image = hit
                previewThumbnail = nil
                isLoading = false
                loadFailed = false
                onImageAvailabilityChanged()
                return
            }
            if previewThumbnail == nil {
                previewThumbnail = OrbitPromptImageCache.shared.cachedImage(
                    hostId: item.hostId,
                    cwd: item.cwd,
                    path: item.path,
                    resolution: .thumbnail
                )
            }
            isLoading = true
            loadFailed = false
            let fetched = await OrbitPromptImageCache.shared.loadImage(
                hostId: item.hostId,
                cwd: item.cwd,
                path: item.path,
                resolution: .full,
                forceRetry: forceRetry,
                reader: reader
            )
            guard !Task.isCancelled else { return }
            image = fetched
            if fetched != nil {
                previewThumbnail = nil
            }
            isLoading = false
            loadFailed = (fetched == nil)
            onImageAvailabilityChanged()
        }
    }

    private func toggleDoubleTapZoom() {
        OrbitHaptics.trigger(.light)
        let targetScale: CGFloat = zoomScale > 1.25 ? 1.0 : 2.5
        let anim: Animation? = reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.85)
        withAnimation(anim) {
            zoomScale = targetScale
            gestureScale = 1.0
            if targetScale <= 1.01 {
                panOffset = .zero
                dragTranslation = .zero
            }
        }
    }

    private var dismissDragGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                guard !isZoomed, abs(gestureScale - 1.0) < 0.02 else {
                    if dismissAxisLock == .vertical {
                        dismissAxisLock = nil
                        onDismissDragChanged(0)
                    }
                    return
                }
                let dx = value.translation.width
                let dy = value.translation.height
                if dismissAxisLock == nil {
                    guard hypot(dx, dy) >= 12 else { return }
                    if dy > 0 && abs(dy) > abs(dx) * 1.4 {
                        dismissAxisLock = .vertical
                    } else {
                        dismissAxisLock = .horizontal
                    }
                }
                guard dismissAxisLock == .vertical else { return }
                onDismissDragChanged(max(0, dy))
            }
            .onEnded { value in
                let lockedVertical = (dismissAxisLock == .vertical)
                dismissAxisLock = nil
                guard lockedVertical else { return }
                onDismissDragEnded(value.translation.height, value.predictedEndTranslation.height)
            }
    }

    private func magnificationGesture(imageSize: CGSize, in viewportSize: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
                if dismissAxisLock == .vertical {
                    dismissAxisLock = nil
                    onDismissDragChanged(0)
                }
                gestureScale = value
            }
            .onEnded { value in
                let clamped = min(maxScale, max(minScale, zoomScale * value))
                let anim: Animation? = reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.86)
                withAnimation(anim) {
                    zoomScale = clamped
                    gestureScale = 1.0
                    if clamped <= 1.01 {
                        panOffset = .zero
                        dragTranslation = .zero
                    } else {
                        panOffset = clampedOffset(panOffset, scale: clamped, imageSize: imageSize, viewportSize: viewportSize)
                    }
                }
            }
    }

    private func panGesture(imageSize: CGSize, in viewportSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard isZoomed else { return }
                dragTranslation = value.translation
            }
            .onEnded { value in
                guard isZoomed else {
                    dragTranslation = .zero
                    return
                }
                let proposed = CGSize(
                    width: panOffset.width + value.translation.width,
                    height: panOffset.height + value.translation.height
                )
                let anim: Animation? = reduceMotion ? nil : .easeOut(duration: 0.16)
                withAnimation(anim) {
                    panOffset = clampedOffset(proposed, scale: zoomScale, imageSize: imageSize, viewportSize: viewportSize)
                    dragTranslation = .zero
                }
            }
    }

    private func fittedImageSize(for imageSize: CGSize, in viewportSize: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, viewportSize.width > 0, viewportSize.height > 0 else {
            return viewportSize
        }
        let widthRatio = viewportSize.width / imageSize.width
        let heightRatio = viewportSize.height / imageSize.height
        let fitScale = min(widthRatio, heightRatio)
        return CGSize(width: imageSize.width * fitScale, height: imageSize.height * fitScale)
    }

    private func clampedOffset(
        _ raw: CGSize,
        scale: CGFloat,
        imageSize: CGSize,
        viewportSize: CGSize
    ) -> CGSize {
        let fitted = fittedImageSize(for: imageSize, in: viewportSize)
        let maxX = max(0, (fitted.width * scale - viewportSize.width) / 2.0)
        let maxY = max(0, (fitted.height * scale - viewportSize.height) / 2.0)
        return CGSize(
            width: min(maxX, max(-maxX, raw.width)),
            height: min(maxY, max(-maxY, raw.height))
        )
    }
}

// MARK: - Native Multimodal Video / Audio / PDF Fullscreen Viewer (HTTP 206 Range Streaming)

enum OrbitNativeMediaKind: String, Equatable, Hashable {
    case image
    case video
    case audio
    case pdf

    static func infer(fromPath rawPath: String) -> OrbitNativeMediaKind? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let clean = trimmed.split(separator: "#").first.map(String.init) ?? trimmed
        let withoutQuery = clean.split(separator: "?").first.map(String.init) ?? clean
        let ext = (withoutQuery as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico":
            return .image
        case "mp4", "m4v", "mov", "webm", "mkv":
            return .video
        case "mp3", "wav", "m4a", "aac", "ogg", "flac", "opus":
            return .audio
        case "pdf":
            return .pdf
        default:
            return nil
        }
    }
}

struct OrbitNativeMediaPresentation: Identifiable, Equatable {
    let id: String
    let kind: OrbitNativeMediaKind
    let hostId: String
    let cwd: String
    let path: String
    let title: String
    let streamUrl: URL

    init(
        kind: OrbitNativeMediaKind,
        hostId: String,
        cwd: String,
        path: String,
        title: String,
        streamUrl: URL
    ) {
        self.id = "\(kind.rawValue)::\(hostId)::\(path)::\(streamUrl.absoluteString)"
        self.kind = kind
        self.hostId = hostId
        self.cwd = cwd
        self.path = path
        self.title = title
        self.streamUrl = streamUrl
    }
}

/// Fullscreen native AVPlayer (video/audio with HTTP 206 Range streaming) and PDFKit viewer.
struct OrbitNativeMediaPlayerSheet: View {
    let presentation: OrbitNativeMediaPresentation
    let onDismiss: () -> Void

    @State private var player: AVPlayer? = nil
    @State private var pdfDocument: PDFDocument? = nil
    @State private var isLoadingPdf: Bool = false
    @State private var loadError: String? = nil

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            switch presentation.kind {
            case .video, .audio:
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                } else {
                    ProgressView()
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .pdf:
                if let pdfDocument {
                    OrbitPdfKitRepresentable(document: pdfDocument)
                        .ignoresSafeArea(edges: .bottom)
                        .padding(.top, 56)
                } else if let loadError {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "doc.richtext")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.65))
                        Text(loadError)
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, OrbitSpacing.xl)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .tint(.white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .image:
                EmptyView()
            }

            // Floating translucent top bar with filename and close button
            HStack(spacing: OrbitSpacing.sm) {
                Text(presentation.title)
                    .font(OrbitTypography.subhead(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .orbitGlassSurface(
                        in: Capsule(),
                        interactive: false,
                        fallbackFill: Color.white.opacity(0.14),
                        fallbackBorder: Color.white.opacity(0.20)
                    )

                Spacer(minLength: 0)

                Button {
                    OrbitHaptics.trigger(.light)
                    player?.pause()
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .orbitGlassSurface(
                            in: Circle(),
                            interactive: true,
                            fallbackFill: Color.white.opacity(0.16),
                            fallbackBorder: Color.white.opacity(0.22)
                        )
                        .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(OrbitDockPressableButtonStyle(usesNativeGlass: true))
                .accessibilityLabel(OrbitL10n.tr("Close"))
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.sm)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            if presentation.kind == .video || presentation.kind == .audio {
                let avPlayer = AVPlayer(url: presentation.streamUrl)
                avPlayer.automaticallyWaitsToMinimizeStalling = true
                player = avPlayer
                avPlayer.play()
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
        .task(id: presentation.id) {
            guard presentation.kind == .pdf else { return }
            isLoadingPdf = true
            loadError = nil
            let url = presentation.streamUrl
            let doc: PDFDocument? = await Task.detached(priority: .userInitiated) {
                var req = URLRequest(url: url)
                req.timeoutInterval = 25
                guard let (data, resp) = try? await URLSession.shared.data(for: req),
                      let http = resp as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    return nil
                }
                return PDFDocument(data: data)
            }.value
            isLoadingPdf = false
            if let doc {
                pdfDocument = doc
            } else {
                loadError = OrbitL10n.tr("Unable to load PDF")
            }
        }
    }
}

private struct OrbitPdfKitRepresentable: UIViewRepresentable {
    let document: PDFDocument

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = .black
        view.document = document
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document !== document {
            uiView.document = document
        }
    }
}

/// Inline conversation media card (`FfiRichBlock.media`) supporting instant zero-Base64 images,
/// videos, and audio with 1-tap fullscreen lightbox / native AVPlayer streaming.
struct OrbitInlineMediaBlockView: View {
    let url: String
    let alt: String
    let mediaKind: String
    let hostId: String
    let cwd: String

    @Environment(\.orbitPalette) private var palette
    @State private var loadedImage: UIImage? = nil
    @State private var didFailImage: Bool = false
    @State private var presentedImageGallery: PromptImageGalleryPresentation? = nil
    @State private var presentedMediaPlayer: OrbitNativeMediaPresentation? = nil

    private var displayTitle: String {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty { return trimmedAlt }
        return OrbitPathLogic.basename(url)
    }

    private var normalizedKind: OrbitNativeMediaKind {
        switch mediaKind.lowercased() {
        case "video": return .video
        case "audio": return .audio
        case "pdf": return .pdf
        default:
            return OrbitNativeMediaKind.infer(fromPath: url) ?? .image
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch normalizedKind {
            case .image:
                Button {
                    OrbitHaptics.trigger(.light)
                    let item = OrbitPromptImageGalleryItem(
                        index: 0,
                        path: url,
                        label: displayTitle,
                        hostId: hostId,
                        cwd: cwd
                    )
                    presentedImageGallery = PromptImageGalleryPresentation(items: [item], initialIndex: 0)
                } label: {
                    Group {
                        if let img = loadedImage {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 300, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                                )
                        } else if didFailImage {
                            mediaCardPlaceholder(icon: "photo", subtitle: OrbitL10n.tr("Tap to preview"))
                        } else {
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.subtleFill)
                                    .frame(height: 140)
                                ProgressView()
                                    .controlSize(.small)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(palette.hairline, lineWidth: 0.5)
                            )
                        }
                    }
                }
                .buttonStyle(.plain)
                .task(id: "\(hostId)::\(cwd)::\(url)") {
                    if let cached = OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: url, resolution: .preview)
                        ?? OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: url, resolution: .full) {
                        loadedImage = cached
                        didFailImage = false
                        return
                    }
                    let fetched = await OrbitPromptImageCache.shared.loadImage(
                        hostId: hostId,
                        cwd: cwd,
                        path: url,
                        resolution: .preview,
                        reader: { h, c, p in
                            await OrbitPromptImageCache.shared.fallbackReadWorkspaceFile(hostId: h, cwd: c, path: p)
                        }
                    )
                    guard !Task.isCancelled else { return }
                    if let fetched {
                        loadedImage = fetched
                        didFailImage = false
                    } else {
                        didFailImage = true
                    }
                }

            case .video:
                Button {
                    openNativeMedia(.video)
                } label: {
                    HStack(spacing: OrbitSpacing.md) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.black.opacity(palette.isDark ? 0.55 : 0.85))
                                .frame(width: 52, height: 40)
                            Image(systemName: "play.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .offset(x: 1)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(displayTitle)
                                .font(OrbitTypography.subhead(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(OrbitL10n.tr("Tap to play video"))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.fgMuted)
                    }
                    .padding(OrbitSpacing.sm)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                }
                .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.98, pressedOpacity: 0.9))

            case .audio, .pdf:
                Button {
                    openNativeMedia(normalizedKind)
                } label: {
                    mediaCardPlaceholder(
                        icon: normalizedKind == .audio ? "waveform" : "doc.richtext",
                        subtitle: normalizedKind == .audio ? OrbitL10n.tr("Tap to play audio") : OrbitL10n.tr("Tap to view PDF")
                    )
                }
                .buttonStyle(OrbitDockPressableButtonStyle(pressedScale: 0.98, pressedOpacity: 0.9))
            }

            if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && normalizedKind == .image {
                Text(alt.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
                    .lineLimit(2)
            }
        }
        .fullScreenCover(item: $presentedImageGallery) { presentation in
            PromptImageGalleryView(
                presentation: presentation,
                reader: { h, c, p in
                    await OrbitPromptImageCache.shared.fallbackReadWorkspaceFile(hostId: h, cwd: c, path: p)
                },
                onDismiss: { presentedImageGallery = nil }
            )
            .environment(\.orbitPalette, palette)
        }
        .background(
            Color.clear
                .fullScreenCover(item: $presentedMediaPlayer) { presentation in
                    OrbitNativeMediaPlayerSheet(presentation: presentation) {
                        presentedMediaPlayer = nil
                    }
                    .environment(\.orbitPalette, palette)
                }
        )
    }

    private func openNativeMedia(_ kind: OrbitNativeMediaKind) {
        OrbitHaptics.trigger(.light)
        guard let rawStreamUrl = OrbitPromptImageCache.shared.resolvedMediaUrl(hostId: hostId, cwd: cwd, path: url) else {
            return
        }
        let streamUrl = kind == .video
            ? OrbitPromptImageCache.loopbackMediaVariantUrl(
                rawStreamUrl,
                queryItems: [URLQueryItem(name: "stream", value: "preview")]
            )
            : rawStreamUrl
        presentedMediaPlayer = OrbitNativeMediaPresentation(
            kind: kind,
            hostId: hostId,
            cwd: cwd,
            path: url,
            title: displayTitle,
            streamUrl: streamUrl
        )
    }

    private func mediaCardPlaceholder(icon: String, subtitle: String) -> some View {
        HStack(spacing: OrbitSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(palette.fgSecondary)
                .frame(width: 32, height: 32)
                .background(palette.elevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(displayTitle)
                    .font(OrbitTypography.subhead(.medium))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(OrbitTypography.meta(.regular))
                    .foregroundStyle(palette.fgMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(OrbitSpacing.sm)
        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }
}
