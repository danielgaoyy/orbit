import AppKit
import ImageIO
import SwiftUI

// MARK: - Preview Support Models

struct OrbitComposerPendingClipboardUpload: Identifiable, Equatable {
    let id: String
    let displayName: String
    var localPreviewImage: NSImage?

    static func == (lhs: OrbitComposerPendingClipboardUpload, rhs: OrbitComposerPendingClipboardUpload) -> Bool {
        lhs.id == rhs.id
            && lhs.displayName == rhs.displayName
            && lhs.localPreviewImage === rhs.localPreviewImage
    }
}

struct OrbitComposerTextPreviewTarget: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    let content: String
}

// MARK: - Bounded Image Thumbnail Cache (`NSCache` + Off-Main-Thread ImageIO Downsampling)

final class OrbitMacComposerThumbnailCache: @unchecked Sendable {
    static let shared = OrbitMacComposerThumbnailCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 64
        return c
    }()
    private var memoryClearObserver: NSObjectProtocol?

    init() {
        memoryClearObserver = NotificationCenter.default.addObserver(
            forName: OrbitMacAppStore.didRequestClearComposerThumbnailCacheNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clearAll()
        }
    }

    deinit {
        if let memoryClearObserver {
            NotificationCenter.default.removeObserver(memoryClearObserver)
        }
    }

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, forKey key: String) {
        cache.setObject(image, forKey: key as NSString)
    }

    func clearAll() {
        cache.removeAllObjects()
    }

    static func downsampleThumbnail(from data: Data, maxPixelSize: CGFloat = 96) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(data: data)
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(
                width: max(1, CGFloat(cgImage.width) * 0.5),
                height: max(1, CGFloat(cgImage.height) * 0.5)
            )
        )
    }

    static func downsampleThumbnail(fromFileURL url: URL, maxPixelSize: CGFloat = 96) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(
            cgImage: cgImage,
            size: NSSize(
                width: max(1, CGFloat(cgImage.width) * 0.5),
                height: max(1, CGFloat(cgImage.height) * 0.5)
            )
        )
    }

    /// Resolves local filesystem image paths against `baseCwd` instead of `FileManager.default`'s
    /// process working directory (`/`), preserving trailing spaces in valid POSIX paths.
    static func resolveLocalFilePath(_ rawPath: String, baseCwd: String) -> String? {
        guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let lower = rawPath.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return nil
        }
        if lower.hasPrefix("file://"),
           let fileUrl = URL(string: rawPath),
           fileUrl.isFileURL {
            return fileUrl.path
        }
        if rawPath.hasPrefix("~") {
            return (rawPath as NSString).expandingTildeInPath
        }
        if rawPath.hasPrefix("/") {
            return rawPath
        }
        guard !baseCwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let expandedBase = baseCwd.hasPrefix("~")
            ? (baseCwd as NSString).expandingTildeInPath
            : baseCwd
        guard expandedBase.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: expandedBase, isDirectory: true)
            .appendingPathComponent(rawPath)
            .standardizedFileURL
            .path
    }
}

// MARK: - Context / Attachment Tray (`OrbitMacRichAttachment` + Atomic Inline Mentions)

struct OrbitMacComposerContextTrayView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let richAttachments: [OrbitMacRichAttachment]
    let pendingClipboardUploads: [OrbitComposerPendingClipboardUpload]
    let inlineMentions: [OrbitComposerInlineMentionRecord]
    let onRemoveRichAttachment: (String) -> Void
    let onRetryRichAttachment: (String) -> Void
    let onRemoveInlineMention: (String) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var activePreviewTarget: OrbitComposerTextPreviewTarget? = nil

    private var effectiveHostId: String? {
        hostId ?? store.activeComposerHostId
    }

    private var effectiveCwd: String {
        store.isDraftNewSession ? store.draftCwd : store.activeCwd
    }

    var body: some View {
        let resolvedHostId = effectiveHostId
        let resolvedCwd = effectiveCwd
        let imageItems = richAttachments.filter(\.isImage)
        let nonImageItems = richAttachments.filter { !$0.isImage }
        let previewableImageEntries: [(id: String, pathOrUrl: String, alt: String, mediaKind: String)] = imageItems.compactMap { item in
            guard let path = item.referencePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty else {
                return nil
            }
            return (id: item.id, pathOrUrl: path, alt: item.displayName, mediaKind: "image")
        }

        VStack(alignment: .leading, spacing: 6) {
            // 1. 48×48 Image Thumbnail Row (with live upload spinner, retry on error & Lightbox on click)
            if !imageItems.isEmpty || !pendingClipboardUploads.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(imageItems) { item in
                            OrbitMacComposerImageThumbView(
                                store: store,
                                hostId: resolvedHostId,
                                cwd: resolvedCwd,
                                item: item,
                                onOpenPreview: {
                                    openScopedImageGallery(
                                        forItemId: item.id,
                                        entries: previewableImageEntries,
                                        scopedHostId: resolvedHostId,
                                        scopedCwd: resolvedCwd
                                    )
                                },
                                onRetry: {
                                    onRetryRichAttachment(item.id)
                                },
                                onRemove: {
                                    onRemoveRichAttachment(item.id)
                                }
                            )
                        }
                        ForEach(pendingClipboardUploads) { pending in
                            OrbitMacComposerPendingImageThumbView(pending: pending)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 2. Semantic Chips (Files, Large Pastes, Diff Quotes, PDF Citations, Media Timestamps, Skills, DOM, Symbols & Inline `@` Mentions)
            if !nonImageItems.isEmpty || !inlineMentions.isEmpty {
                OrbitMacContextChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                    ForEach(nonImageItems) { item in
                        OrbitMacComposerRichAttachmentChip(
                            item: item,
                            onOpenMedia: { path, mediaKind in
                                openScopedMediaPreview(
                                    pathOrUrl: path,
                                    alt: item.displayName,
                                    mediaKind: mediaKind,
                                    scopedHostId: resolvedHostId,
                                    scopedCwd: resolvedCwd
                                )
                            },
                            onPreviewText: { title, subtitle, content in
                                activePreviewTarget = OrbitComposerTextPreviewTarget(
                                    id: item.id,
                                    title: title,
                                    subtitle: subtitle,
                                    content: content
                                )
                            },
                            onRetry: {
                                onRetryRichAttachment(item.id)
                            },
                            onRemove: {
                                onRemoveRichAttachment(item.id)
                            }
                        )
                    }

                    ForEach(inlineMentions) { mention in
                        OrbitMacComposerInlineMentionChip(
                            mention: mention,
                            onRemove: {
                                onRemoveInlineMention(mention.token)
                            }
                        )
                    }
                }
            }
        }
        .popover(item: $activePreviewTarget, arrowEdge: .top) { target in
            OrbitMacComposerTextPreviewPopover(target: target)
                .environment(\.orbitPalette, palette)
        }
    }

    private func openScopedImageGallery(
        forItemId itemId: String,
        entries: [(id: String, pathOrUrl: String, alt: String, mediaKind: String)],
        scopedHostId: String?,
        scopedCwd: String
    ) {
        guard let initialIdx = entries.firstIndex(where: { $0.id == itemId }) else { return }
        let targetHostId = scopedHostId ?? store.activeComposerHostId
        let galleryEntries = entries.map { (pathOrUrl: $0.pathOrUrl, alt: $0.alt, mediaKind: $0.mediaKind) }
        store.openMediaGallery(
            entries: galleryEntries,
            initialIndex: initialIdx,
            hostId: targetHostId,
            cwd: scopedCwd
        )
    }

    private func openScopedMediaPreview(
        pathOrUrl: String,
        alt: String,
        mediaKind: String,
        scopedHostId: String?,
        scopedCwd: String
    ) {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.openMediaPreview(
            pathOrUrl: trimmed,
            alt: alt,
            mediaKind: mediaKind,
            hostId: scopedHostId ?? store.activeComposerHostId,
            cwd: scopedCwd
        )
    }
}

// MARK: - 48×48 Image Thumbnail View (Pre-Decoded Data + Host-Scoped Local/Remote Cache + Upload Spinner + Retry)

private struct OrbitMacComposerImageThumbView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let cwd: String
    let item: OrbitMacRichAttachment
    let onOpenPreview: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var loadedThumbnail: NSImage? = nil
    @State private var loadFailed: Bool = false
    @State private var isHovered: Bool = false

    private var hasError: Bool {
        item.errorMessage != nil
    }

    private var effectiveHostId: String? {
        hostId ?? store.activeComposerHostId
    }

    var body: some View {
        let resolvedHostId = effectiveHostId
        ZStack(alignment: .topTrailing) {
            Button {
                if hasError {
                    onRetry()
                } else if !item.isUploading {
                    onOpenPreview()
                }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.subtleFill)

                    if let image = resolvedImage(forHostId: resolvedHostId) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipped()
                    } else if loadFailed {
                        Image(systemName: "photo")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(palette.fgSecondary)
                    } else if !item.isUploading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                    }

                    if item.isUploading {
                        Color.black.opacity(0.42)
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.72)
                    } else if hasError {
                        Color.black.opacity(0.52)
                        Image(systemName: "arrow.clockwise.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.danger)
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hasError
                                ? palette.danger.opacity(0.7)
                                : palette.borderDefault.opacity(0.65),
                            lineWidth: hasError ? 1 : 0.5
                        )
                )
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor(!item.isUploading)
            .help(tooltipText)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(palette.fgPrimary, palette.elevated)
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .offset(x: 4, y: -4)
            .opacity(isHovered || hasError ? 1 : 0.001)
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", item.displayName))
        }
        .frame(width: 48, height: 48)
        .onHover { hovering in
            isHovered = hovering
        }
        .task(id: "\(resolvedHostId ?? "local")::\(cwd)::\(item.id)::\(item.referencePath ?? "")::\(item.thumbnailData?.count ?? 0)") {
            await loadThumbnailIfNeeded(scopedHostId: resolvedHostId)
        }
    }

    private func resolvedImage(forHostId resolvedHostId: String?) -> NSImage? {
        if let loadedThumbnail { return loadedThumbnail }
        if item.thumbnailData != nil,
           let cachedInline = OrbitMacComposerThumbnailCache.shared.image(forKey: "inline::\(item.id)") {
            return cachedInline
        }
        if let rawPath = item.referencePath,
           !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let isLocalHost = resolvedHostId.map { store.isHostLocal($0) } ?? store.isActiveHostLocal
            let canonicalPath = isLocalHost
                ? (OrbitMacComposerThumbnailCache.resolveLocalFilePath(rawPath, baseCwd: cwd) ?? rawPath)
                : rawPath
            let cacheKey = "\(resolvedHostId ?? "local")::\(canonicalPath)"
            return OrbitMacComposerThumbnailCache.shared.image(forKey: cacheKey)
        }
        return nil
    }

    private var tooltipText: String {
        if let err = item.errorMessage {
            return "\(item.displayName) — \(err) (\(OrbitL10n.tr("Click to retry")))"
        }
        if item.isUploading {
            return OrbitL10n.fmt("Uploading %@…", item.displayName)
        }
        if let size = item.sizeBytes, size > 0 {
            let kb = max(1, Int((Double(size) / 1024.0).rounded()))
            return "\(item.displayName) (\(kb) KB)"
        }
        return item.displayName
    }

    private func loadThumbnailIfNeeded(scopedHostId: String?) async {
        if let inlineData = item.thumbnailData {
            let inlineKey = "inline::\(item.id)"
            if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: inlineKey) {
                loadedThumbnail = cached
                loadFailed = false
                return
            }
            let decoded: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: inlineData)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded {
                OrbitMacComposerThumbnailCache.shared.store(decoded, forKey: inlineKey)
                loadedThumbnail = decoded
                loadFailed = false
                return
            }
        }

        guard let rawPath = item.referencePath,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }

        let targetHostId = scopedHostId ?? store.activeComposerHostId
        let isLocalHost = targetHostId.map { store.isHostLocal($0) } ?? store.isActiveHostLocal
        let resolvedLocalPath = isLocalHost
            ? OrbitMacComposerThumbnailCache.resolveLocalFilePath(rawPath, baseCwd: cwd)
            : nil
        let cacheKey = "\(targetHostId ?? "local")::\(resolvedLocalPath ?? rawPath)"
        if let cached = OrbitMacComposerThumbnailCache.shared.image(forKey: cacheKey) {
            loadedThumbnail = cached
            loadFailed = false
            return
        }

        if isLocalHost,
           let resolvedLocalPath,
           FileManager.default.fileExists(atPath: resolvedLocalPath) {
            let localImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(
                    fromFileURL: URL(fileURLWithPath: resolvedLocalPath)
                )
            }.value
            guard !Task.isCancelled else { return }
            if let localImg {
                OrbitMacComposerThumbnailCache.shared.store(localImg, forKey: cacheKey)
                loadedThumbnail = localImg
                loadFailed = false
                return
            }
        }

        guard let core = store.session?.core,
              let resolvedHostId = targetHostId,
              !resolvedHostId.isEmpty else {
            loadFailed = true
            return
        }
        let targetCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "~" : cwd
        let mediaPath = rawPath
        do {
            let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resolveMediaUrl(hostId: resolvedHostId, cwd: targetCwd, path: mediaPath)
            }
            guard !Task.isCancelled, let url = URL(string: resolved.url) else {
                loadFailed = true
                return
            }
            let (data, _) = try await URLSession.shared.data(from: url)
            let remoteImg: NSImage? = await Task.detached(priority: .utility) {
                OrbitMacComposerThumbnailCache.downsampleThumbnail(from: data)
            }.value
            guard !Task.isCancelled else { return }
            if let remoteImg {
                OrbitMacComposerThumbnailCache.shared.store(remoteImg, forKey: cacheKey)
                loadedThumbnail = remoteImg
                loadFailed = false
            } else {
                loadFailed = true
            }
        } catch {
            if !Task.isCancelled {
                loadFailed = true
            }
        }
    }
}

private struct OrbitMacComposerPendingImageThumbView: View {
    let pending: OrbitComposerPendingClipboardUpload

    @Environment(\.orbitPalette) private var palette

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.subtleFill)
            if let image = pending.localPreviewImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipped()
            }
            Color.black.opacity(0.42)
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.72)
        }
        .frame(width: 48, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderDefault.opacity(0.6), lineWidth: 0.5)
        )
        .help(OrbitL10n.fmt("Uploading %@…", pending.displayName))
    }
}
