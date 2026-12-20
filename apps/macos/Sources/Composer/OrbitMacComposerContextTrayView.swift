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

private struct OrbitComposerTextPreviewTarget: Identifiable, Equatable {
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

    var body: some View {
        let resolvedHostId = effectiveHostId
        let imageItems = richAttachments.filter(\.isImage)
        let nonImageItems = richAttachments.filter { !$0.isImage }

        VStack(alignment: .leading, spacing: 6) {
            // 1. 48×48 Image Thumbnail Row (with live upload spinner, retry on error & Lightbox on click)
            if !imageItems.isEmpty || !pendingClipboardUploads.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(imageItems) { item in
                            OrbitMacComposerImageThumbView(
                                store: store,
                                hostId: resolvedHostId,
                                item: item,
                                onOpenPreview: {
                                    if let path = item.referencePath, !path.isEmpty {
                                        openScopedMediaPreview(
                                            pathOrUrl: path,
                                            alt: item.displayName,
                                            mediaKind: "image",
                                            scopedHostId: resolvedHostId
                                        )
                                    }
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
                                    scopedHostId: resolvedHostId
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

    private func openScopedMediaPreview(
        pathOrUrl: String,
        alt: String,
        mediaKind: String,
        scopedHostId: String?
    ) {
        let trimmed = pathOrUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        guard let targetHostId = scopedHostId ?? store.activeComposerHostId,
              !targetHostId.isEmpty,
              targetHostId != store.fleet.selectedHostId,
              !trimmed.lowercased().hasPrefix("http://"),
              !trimmed.lowercased().hasPrefix("https://"),
              !trimmed.lowercased().hasPrefix("file:") else {
            store.openMediaPreview(pathOrUrl: trimmed, alt: alt, mediaKind: mediaKind)
            return
        }

        guard let core = store.session?.core else {
            store.showToast(OrbitL10n.tr("Connect a host to preview remote media"))
            return
        }
        let cwd = store.activeCwd
        Task { @MainActor in
            do {
                let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try core.resolveMediaUrl(hostId: targetHostId, cwd: cwd, path: trimmed)
                }
                guard let url = URL(string: resolved.url) else { return }
                let modality = OrbitMacMediaModality.classify(
                    mediaKind: resolved.modality.isEmpty ? mediaKind : resolved.modality,
                    mimeType: resolved.mimeType,
                    pathOrUrl: resolved.filename.isEmpty ? trimmed : resolved.filename
                )
                let title = !alt.isEmpty
                    ? alt
                    : (!resolved.filename.isEmpty ? resolved.filename : (trimmed as NSString).lastPathComponent)
                store.onPresentMediaPreview?(
                    OrbitMacMediaPreviewItem(
                        sourcePathOrUrl: trimmed,
                        resolvedURL: url,
                        displayTitle: title,
                        modality: modality,
                        mimeType: resolved.mimeType,
                        hostId: targetHostId,
                        cwd: cwd
                    )
                )
            } catch {
                store.lastActionError = error.localizedDescription
                store.showToast(error.localizedDescription)
            }
        }
    }
}

// MARK: - 48×48 Image Thumbnail View (Pre-Decoded Data + Host-Scoped Local/Remote Cache + Upload Spinner + Retry)

private struct OrbitMacComposerImageThumbView: View {
    @Bindable var store: OrbitMacAppStore
    let hostId: String?
    let item: OrbitMacRichAttachment
    let onOpenPreview: () -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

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
                        .fill(Color(nsColor: .quaternarySystemFill))

                    if let image = resolvedImage(forHostId: resolvedHostId) {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 48, height: 48)
                            .clipped()
                    } else if loadFailed {
                        Image(systemName: "photo")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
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
                            .foregroundStyle(Color(nsColor: .systemRed))
                    }
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(
                            hasError
                                ? Color(nsColor: .systemRed).opacity(0.7)
                                : Color(nsColor: .separatorColor).opacity(0.55),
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
                    .foregroundStyle(Color(nsColor: .labelColor), Color(nsColor: .windowBackgroundColor))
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
        .task(id: "\(resolvedHostId ?? "local")::\(item.id)::\(item.referencePath ?? "")::\(item.thumbnailData?.count ?? 0)") {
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
                ? (OrbitMacComposerThumbnailCache.resolveLocalFilePath(rawPath, baseCwd: store.activeCwd) ?? rawPath)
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
            ? OrbitMacComposerThumbnailCache.resolveLocalFilePath(rawPath, baseCwd: store.activeCwd)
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
        let cwd = store.activeCwd.isEmpty ? "~" : store.activeCwd
        let mediaPath = rawPath
        do {
            let resolved: FfiMediaUrl = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.resolveMediaUrl(hostId: resolvedHostId, cwd: cwd, path: mediaPath)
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

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .quaternarySystemFill))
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
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.5), lineWidth: 0.5)
        )
        .help(OrbitL10n.fmt("Uploading %@…", pending.displayName))
    }
}

// MARK: - Rich Semantic Context Chips (`OrbitMacRichAttachment` + Atomic Inline Mentions)

private enum OrbitMacComposerSemanticIcon {
    static func sfSymbol(forFilePath path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "pdf": return "doc.richtext"
        case "mp3", "wav", "m4a", "aac", "flac", "ogg": return "waveform"
        case "mp4", "mov", "webm", "mkv", "avi": return "film"
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg": return "photo"
        case "swift": return "swift"
        case "rs", "ts", "tsx", "js", "jsx", "py", "go", "rb", "c", "cc", "cpp", "h", "hpp", "java", "kt":
            return "chevron.left.forwardslash.chevron.right"
        case "json", "yaml", "yml", "toml", "xml", "plist":
            return "curlybraces"
        case "sh", "zsh", "bash", "fish":
            return "apple.terminal"
        case "md", "mdx", "txt", "rst":
            return "doc.text"
        case "html", "css", "scss":
            return "globe"
        default:
            return "doc"
        }
    }

    static func mediaKind(forFilePath path: String) -> String? {
        let cleanPath = path.split(separator: "#").first.map(String.init) ?? path
        let ext = URL(fileURLWithPath: cleanPath).pathExtension.lowercased()
        if ext == "pdf" { return "pdf" }
        if ["mp3", "wav", "m4a", "aac", "flac", "ogg"].contains(ext) { return "audio" }
        if ["mp4", "mov", "webm", "mkv", "avi"].contains(ext) { return "video" }
        return nil
    }
}

private struct OrbitMacComposerRichAttachmentChip: View {
    let item: OrbitMacRichAttachment
    let onOpenMedia: (String, String) -> Void
    let onPreviewText: (String, String, String) -> Void
    let onRetry: () -> Void
    let onRemove: () -> Void

    @State private var isRemoveHovered: Bool = false

    var body: some View {
        let hasError = item.errorMessage != nil
        let chipPresentation = resolvedPresentation()

        HStack(spacing: 5) {
            Button {
                if hasError {
                    onRetry()
                } else {
                    chipPresentation.onTap?()
                }
            } label: {
                HStack(spacing: 5) {
                    if item.isUploading {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.55)
                            .frame(width: 12, height: 12)
                    } else if hasError {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color(nsColor: .systemRed))
                    } else {
                        Image(systemName: chipPresentation.sfSymbol)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }

                    Text(chipPresentation.title)
                        .font(
                            .system(
                                size: 12,
                                weight: .medium,
                                design: chipPresentation.isMonospaced ? .monospaced : .default
                            )
                        )
                        .foregroundStyle(Color(nsColor: .labelColor))
                        .lineLimit(1)

                    if let meta = chipPresentation.meta, !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Color(nsColor: .tertiaryLabelColor))
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasError && chipPresentation.onTap == nil)
            .orbitPointingHandCursor(hasError || chipPresentation.onTap != nil)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(
                        isRemoveHovered ? Color(nsColor: .secondaryLabelColor) : Color(nsColor: .tertiaryLabelColor)
                    )
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .onHover { hovering in
                isRemoveHovered = hovering
            }
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", chipPresentation.title))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(Color(nsColor: .quaternarySystemFill), in: Capsule())
        .overlay(
            Capsule().strokeBorder(
                hasError
                    ? Color(nsColor: .systemRed).opacity(0.65)
                    : Color(nsColor: .separatorColor).opacity(0.45),
                lineWidth: hasError ? 0.8 : 0.5
            )
        )
        .help(chipPresentation.tooltip)
    }

    private struct Presentation {
        let sfSymbol: String
        let title: String
        let meta: String?
        let isMonospaced: Bool
        let tooltip: String
        let onTap: (() -> Void)?
    }

    private func resolvedPresentation() -> Presentation {
        switch item.kind {
        case let .largePaste(content, lineCount, charCount):
            let title = item.displayName.isEmpty
                ? OrbitL10n.fmt("Pasted Text (%d lines)", max(1, lineCount))
                : item.displayName
            let subtitle = OrbitL10n.fmt("%d lines · %d chars", max(1, lineCount), charCount)
            return Presentation(
                sfSymbol: "doc.plaintext",
                title: title,
                meta: nil,
                isMonospaced: false,
                tooltip: OrbitL10n.tr("Click to inspect pasted text"),
                onTap: {
                    onPreviewText(title, subtitle, content)
                }
            )

        case let .diffQuote(path, lineRange, snippet):
            let base = OrbitPathLogic.basename(path)
            let title = lineRange.isEmpty ? base : "\(base):\(lineRange)"
            return Presentation(
                sfSymbol: "text.quote",
                title: title,
                meta: nil,
                isMonospaced: true,
                tooltip: snippet.isEmpty ? path : snippet,
                onTap: {
                    onPreviewText(title, path, snippet)
                }
            )

        case let .pdfCitation(path, page):
            let base = OrbitPathLogic.basename(path)
            return Presentation(
                sfSymbol: "doc.richtext",
                title: base,
                meta: page > 0 ? "p. \(page)" : nil,
                isMonospaced: false,
                tooltip: "\(path) · p. \(page)",
                onTap: {
                    onOpenMedia(path, "pdf")
                }
            )

        case let .mediaTimestamp(path, timestamp):
            let base = OrbitPathLogic.basename(path)
            let mediaKind = OrbitMacComposerSemanticIcon.mediaKind(forFilePath: path) ?? "video"
            let icon = mediaKind == "audio" ? "waveform" : "film"
            return Presentation(
                sfSymbol: icon,
                title: base,
                meta: timestamp.isEmpty ? nil : timestamp,
                isMonospaced: false,
                tooltip: "\(path) @ \(timestamp)",
                onTap: {
                    onOpenMedia(path, mediaKind)
                }
            )

        case let .skill(name):
            let clean = OrbitSlashCommandLogic.normalizeDirectiveLabel(name)
            return Presentation(
                sfSymbol: "sparkles",
                title: "/\(clean)",
                meta: nil,
                isMonospaced: true,
                tooltip: item.subtitle ?? "/\(clean)",
                onTap: nil
            )

        case let .domElement(selector, summary):
            return Presentation(
                sfSymbol: "viewfinder",
                title: selector,
                meta: nil,
                isMonospaced: true,
                tooltip: summary.isEmpty ? selector : summary,
                onTap: {
                    onPreviewText("@element \(selector)", OrbitL10n.tr("Browser DOM Element"), summary)
                }
            )

        case let .symbolMention(token, path, line):
            let cleanToken = token.hasPrefix("@") ? String(token.dropFirst()) : token
            return Presentation(
                sfSymbol: "function",
                title: cleanToken,
                meta: line > 0 ? ":L\(line)" : nil,
                isMonospaced: true,
                tooltip: "\(cleanToken) (\(path):L\(line))",
                onTap: nil
            )

        case .file, .image:
            let path = item.referencePath ?? item.displayName
            let mediaKind = OrbitMacComposerSemanticIcon.mediaKind(forFilePath: path)
            let symbol = OrbitMacComposerSemanticIcon.sfSymbol(forFilePath: path)
            let meta: String? = {
                if let size = item.sizeBytes, size > 0 {
                    if size >= 1_048_576 {
                        return String(format: "%.1f MB", Double(size) / 1_048_576.0)
                    }
                    return "\(max(1, Int((Double(size) / 1024.0).rounded()))) KB"
                }
                return nil
            }()
            let tapHandler: (() -> Void)? = {
                guard !item.isUploading, let mediaKind, let refPath = item.referencePath, !refPath.isEmpty else {
                    return nil
                }
                return { onOpenMedia(refPath, mediaKind) }
            }()
            return Presentation(
                sfSymbol: symbol,
                title: item.displayName,
                meta: meta,
                isMonospaced: false,
                tooltip: item.errorMessage ?? item.referencePath ?? item.displayName,
                onTap: tapHandler
            )
        }
    }
}

private struct OrbitMacComposerInlineMentionChip: View {
    let mention: OrbitComposerInlineMentionRecord
    let onRemove: () -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var isRemoveHovered: Bool = false

    private var normalizedKind: String {
        let raw = mention.kind.lowercased()
        if raw == "file" || raw == "mention" {
            let stripped = Self.stripDecorations(mention.token).lowercased()
            if stripped.hasPrefix("branch:") { return "git_branch" }
            if stripped.hasPrefix("commit:") { return "git_commit" }
            if stripped.hasPrefix("subagent:") { return "subagent" }
            if stripped.hasPrefix("artifact:") { return "artifact" }
            if stripped.hasPrefix("folder:") { return "folder" }
            if stripped.hasPrefix("skill:") { return "skill" }
            if stripped.hasPrefix("web:") { return "web" }
        }
        return raw
    }

    var body: some View {
        HStack(spacing: 5) {
            if normalizedKind == "code_symbol" {
                let glyphMeta = OrbitSymbolMentionsLogic.symbolKindGlyph(mention.symbolKind ?? "symbol")
                Text(glyphMeta.glyph)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(width: 15, height: 15)
                    .background(
                        palette.recessed,
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                Text(mention.symbolName ?? mention.label ?? mention.token)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
                if let startLine = mention.startLine, startLine > 0 {
                    Text(":L\(startLine)")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                }
            } else {
                Image(systemName: symbolForMentionKind)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(tintForMentionKind)
                Text(displayTitle)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .lineLimit(1)
            }

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(
                        isRemoveHovered ? palette.fgSecondary : palette.fgFaint
                    )
            }
            .buttonStyle(.plain)
            .orbitPointingHandCursor()
            .onHover { hovering in
                isRemoveHovered = hovering
            }
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", mention.token))
        }
        .padding(.leading, 8)
        .padding(.trailing, 5)
        .frame(height: 24)
        .background(palette.subtleFill, in: Capsule())
        .overlay(
            Capsule().strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .help(mention.title ?? mention.path ?? mention.url ?? mention.token)
    }

    private var symbolForMentionKind: String {
        switch normalizedKind {
        case "folder": return "folder"
        case "git_branch": return "arrow.triangle.branch"
        case "git_commit": return "point.3.connected.trianglepath.dotted"
        case "git_diff": return "arrow.left.arrow.right.square"
        case "git_staged_diff", "staged": return "doc.badge.plus"
        case "terminal_output", "terminal": return "apple.terminal"
        case "pr": return "arrow.triangle.pull"
        case "web": return "globe"
        case "subagent": return "cpu"
        case "workspace_peer":
            return Self.stripDecorations(mention.token).lowercased() == "all" ? "person.2" : "sparkles"
        case "artifact": return "square.stack.3d.up"
        case "skill": return "sparkles"
        case "path_rule": return "book.closed"
        default:
            return OrbitMacComposerSemanticIcon.sfSymbol(forFilePath: mention.path ?? mention.token)
        }
    }

    private var tintForMentionKind: Color {
        switch normalizedKind {
        case "subagent", "workspace_peer":
            return palette.accentSky
        case "git_branch", "git_commit", "git_diff", "git_staged_diff", "staged", "pr":
            return palette.fgSecondary
        default:
            return palette.fgSecondary
        }
    }

    private var displayTitle: String {
        switch normalizedKind {
        case "git_branch":
            let raw = (mention.path?.isEmpty == false ? mention.path : nil)
                ?? (mention.label?.isEmpty == false ? mention.label : nil)
                ?? mention.token
            let clean = Self.stripPrefix("branch:", from: Self.stripDecorations(raw ?? mention.token))
            return clean.isEmpty ? mention.token : clean
        case "git_commit":
            let raw = (mention.path?.isEmpty == false ? mention.path : nil)
                ?? (mention.label?.isEmpty == false ? mention.label : nil)
                ?? mention.token
            let clean = Self.stripPrefix("commit:", from: Self.stripDecorations(raw ?? mention.token))
            if clean.count >= 12, clean.allSatisfy(\.isHexDigit) {
                return String(clean.prefix(8))
            }
            return clean.isEmpty ? mention.token : clean
        case "subagent":
            if let label = mention.label, !label.isEmpty,
               !label.lowercased().hasPrefix("@subagent:") {
                return label
            }
            let raw = (mention.path?.isEmpty == false ? mention.path : nil) ?? mention.token
            let clean = Self.stripPrefix("subagent:", from: Self.stripDecorations(raw))
            return clean.isEmpty ? mention.token : clean
        case "artifact":
            if let label = mention.label, !label.isEmpty,
               !label.lowercased().hasPrefix("@artifact:") {
                return label
            }
            let clean = Self.stripPrefix("artifact:", from: Self.stripDecorations(mention.token))
            return clean.isEmpty ? mention.token : clean
        case "skill":
            let raw = (mention.label?.isEmpty == false ? mention.label : nil) ?? mention.token
            let clean = Self.stripPrefix("skill:", from: Self.stripDecorations(raw))
            return clean.isEmpty ? mention.token : "/\(clean)"
        case "pr":
            if let num = mention.number { return "#\(num)" }
            return mention.label ?? mention.token
        case "web":
            return mention.label ?? OrbitInlineMentionsLogic.shortWebUrlLabel(mention.url ?? mention.token)
        case "folder":
            let raw = (mention.path?.isEmpty == false ? mention.path : nil) ?? mention.token
            let clean = Self.stripPrefix("folder:", from: Self.stripDecorations(raw))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return clean.isEmpty ? mention.token : "\(clean)/"
        case "file":
            return OrbitPathLogic.basename(mention.path ?? mention.token)
        default:
            return mention.label ?? mention.token
        }
    }

    private static func stripDecorations(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("@") {
            value = String(value.dropFirst())
        }
        if value.count >= 2 && value.hasPrefix("\"") && value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripPrefix(_ prefix: String, from raw: String) -> String {
        if raw.lowercased().hasPrefix(prefix.lowercased()) {
            return String(raw.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw
    }
}

private struct OrbitMacComposerTextPreviewPopover: View {
    let target: OrbitComposerTextPreviewTarget

    @Environment(\.orbitPalette) private var palette
    @State private var copied: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.title)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    if !target.subtitle.isEmpty {
                        Text(target.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(target.content, forType: .string)
                    copied = true
                    Task { @MainActor in
                        do {
                            try await Task.sleep(nanoseconds: 1_400_000_000)
                        } catch {
                            return
                        }
                        copied = false
                    }
                } label: {
                    Label(
                        copied ? OrbitL10n.tr("Copied") : OrbitL10n.tr("Copy"),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                    .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .orbitPointingHandCursor()
            }

            ScrollView([.vertical, .horizontal]) {
                Text(target.content)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minWidth: 380, maxWidth: 540, minHeight: 160, maxHeight: 320)
            .background(
                palette.recessed,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.5)
            )
        }
        .padding(12)
    }
}

// MARK: - Native SwiftUI Wrapping Flow Layout for Context Chips

private struct OrbitMacContextChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var totalWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            totalWidth = max(totalWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(maxWidth, totalWidth), height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += lineHeight + verticalSpacing
                lineHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}
