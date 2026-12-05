import ImageIO
import SwiftUI
import UIKit

// MARK: - Prompt Image LRU Cache (H-16)

/// Thread-safe main-actor LRU cache for prompt image attachments.
/// Synchronously serves already-decoded `UIImage` thumbnails so virtualized Stage
/// cell reuse never flickers, while coalescing concurrent remote file reads.
@MainActor
final class OrbitPromptImageCache {
    static let shared = OrbitPromptImageCache()

    enum Resolution: String, Sendable {
        case thumbnail
        case full
    }

    private let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private var failedKeys: Set<String> = []
    private var inflightTasks: [String: Task<UIImage?, Never>] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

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

        let task = Task<UIImage?, Never> {
            // Fast local-path check (e.g., simulator or local attachment path)
            if trimmedPath.hasPrefix("/") {
                let localDecoded: UIImage? = await Task.detached(priority: .userInitiated) {
                    guard let data = try? Data(contentsOf: URL(fileURLWithPath: trimmedPath)) else {
                        return nil
                    }
                    return Self.decode(data, resolution: resolution)
                }.value
                if let localDecoded {
                    return localDecoded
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
            failedKeys.insert(key)
            return nil
        }
    }

    private nonisolated static func decodeWorkspaceImage(_ file: FfiWorkspaceFile, resolution: Resolution) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let kind = file.contentKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let raw = file.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !raw.isEmpty else { return nil }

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
        guard resolution == .thumbnail else { return UIImage(data: data) }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 56 * 3
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: image)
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

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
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
                        Text(label)
                            .font(.system(size: 9.5, weight: .medium))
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
        .buttonStyle(.plain)
        .accessibilityLabel(OrbitL10n.fmt("Preview image %@", label))
        .task(id: "\(hostId)::\(cwd)::\(path)") {
            if let hit = OrbitPromptImageCache.shared.cachedImage(hostId: hostId, cwd: cwd, path: path, resolution: .thumbnail) {
                loadedImage = hit
                didFail = false
                return
            }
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

    private var currentItem: OrbitPromptImageGalleryItem? {
        guard !presentation.items.isEmpty else { return nil }
        let safeIdx = min(max(0, currentIndex), presentation.items.count - 1)
        return presentation.items[safeIdx]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if !presentation.items.isEmpty {
                TabView(selection: $currentIndex) {
                    ForEach(Array(presentation.items.enumerated()), id: \.element.id) { idx, item in
                        ZoomablePromptImagePage(
                            item: item,
                            isActivePage: idx == currentIndex,
                            reduceMotion: reduceMotion,
                            reader: reader
                        )
                        .tag(idx)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()
            }

            VStack(spacing: 0) {
                // Top floating HUD: 1 / N pill counter + 44x44 close button
                HStack(spacing: OrbitSpacing.md) {
                    if !presentation.items.isEmpty {
                        Text("\(min(currentIndex + 1, presentation.items.count)) / \(presentation.items.count)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.94))
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(Color.white.opacity(0.14), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                            )
                    }

                    Spacer(minLength: 0)

                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.white.opacity(0.16), in: Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                            )
                            .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Close image gallery"))
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.top, OrbitSpacing.sm)

                Spacer(minLength: 0)

                // Bottom caption bar
                if let item = currentItem {
                    HStack(spacing: OrbitSpacing.sm) {
                        Text(item.label)
                            .font(OrbitTypography.meta(.medium))
                            .foregroundStyle(Color.white.opacity(0.86))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if let onOpenFile, !item.path.isEmpty {
                            Spacer(minLength: 8)
                            Button {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                onDismiss()
                                onOpenFile(item.path)
                            } label: {
                                Text(OrbitL10n.tr("Open File"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(Color.white.opacity(0.16), in: Capsule())
                            }
                            .buttonStyle(.plain)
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
                    )
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

// MARK: - Pinch-to-Zoom Single Page

private struct ZoomablePromptImagePage: View {
    let item: OrbitPromptImageGalleryItem
    let isActivePage: Bool
    let reduceMotion: Bool
    let reader: @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?

    @State private var image: UIImage?
    @State private var isLoading: Bool
    @State private var loadFailed: Bool
    @State private var retryNonce: Int = 0

    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var dragTranslation: CGSize = .zero

    private let minScale: CGFloat = 1.0
    private let maxScale: CGFloat = 4.5

    init(
        item: OrbitPromptImageGalleryItem,
        isActivePage: Bool,
        reduceMotion: Bool,
        reader: @escaping @Sendable (_ hostId: String, _ cwd: String, _ path: String) async -> FfiWorkspaceFile?
    ) {
        self.item = item
        self.isActivePage = isActivePage
        self.reduceMotion = reduceMotion
        self.reader = reader
        let cached = OrbitPromptImageCache.shared.cachedImage(hostId: item.hostId, cwd: item.cwd, path: item.path)
        self._image = State(initialValue: cached)
        self._isLoading = State(initialValue: cached == nil)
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
                        .onTapGesture(count: 2) {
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
                        .highPriorityGesture(
                            panGesture(in: geo.size),
                            including: zoomScale > 1.01 ? .all : .subviews
                        )
                        .simultaneousGesture(magnificationGesture(in: geo.size))
                } else if isLoading {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.1)
                } else if loadFailed {
                    VStack(spacing: OrbitSpacing.md) {
                        Image(systemName: "photo")
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.65))
                        Text(OrbitL10n.tr("Unable to load image"))
                            .font(OrbitTypography.subhead(.medium))
                            .foregroundStyle(Color.white.opacity(0.85))
                        Button {
                            retryNonce += 1
                        } label: {
                            Text(OrbitL10n.tr("Retry"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .background(Color.white.opacity(0.18), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onChange(of: isActivePage) { active in
            if !active && (zoomScale != 1.0 || panOffset != .zero) {
                zoomScale = 1.0
                gestureScale = 1.0
                panOffset = .zero
                dragTranslation = .zero
            }
        }
        .task(id: "\(item.id)::\(isActivePage)::\(retryNonce)") {
            guard isActivePage else { return }
            let forceRetry = retryNonce > 0
            if !forceRetry, let hit = OrbitPromptImageCache.shared.cachedImage(hostId: item.hostId, cwd: item.cwd, path: item.path) {
                image = hit
                isLoading = false
                loadFailed = false
                return
            }
            isLoading = true
            loadFailed = false
            let fetched = await OrbitPromptImageCache.shared.loadImage(
                hostId: item.hostId,
                cwd: item.cwd,
                path: item.path,
                forceRetry: forceRetry,
                reader: reader
            )
            guard !Task.isCancelled else { return }
            image = fetched
            isLoading = false
            loadFailed = (fetched == nil)
        }
    }

    private func magnificationGesture(in size: CGSize) -> some Gesture {
        MagnificationGesture()
            .onChanged { value in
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
                        panOffset = clampedOffset(panOffset, scale: clamped, size: size)
                    }
                }
            }
    }

    private func panGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                guard zoomScale > 1.01 else { return }
                dragTranslation = value.translation
            }
            .onEnded { value in
                guard zoomScale > 1.01 else {
                    dragTranslation = .zero
                    return
                }
                let proposed = CGSize(
                    width: panOffset.width + value.translation.width,
                    height: panOffset.height + value.translation.height
                )
                let anim: Animation? = reduceMotion ? nil : .easeOut(duration: 0.16)
                withAnimation(anim) {
                    panOffset = clampedOffset(proposed, scale: zoomScale, size: size)
                    dragTranslation = .zero
                }
            }
    }

    private func clampedOffset(_ raw: CGSize, scale: CGFloat, size: CGSize) -> CGSize {
        let maxX = max(0, (size.width * (scale - 1.0)) / 2.0)
        let maxY = max(0, (size.height * (scale - 1.0)) / 2.0)
        return CGSize(
            width: min(maxX, max(-maxX, raw.width)),
            height: min(maxY, max(-maxY, raw.height))
        )
    }
}
