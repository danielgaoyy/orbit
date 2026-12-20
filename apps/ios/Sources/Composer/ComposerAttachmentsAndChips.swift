import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Attachment Pickers Processing & Removable Context Chips Tray

extension OmniComposerView {
    private enum FileImportError: Error {
        case tooLarge
    }

    func cancelAllAttachmentImports(notifyScopeChange: Bool) {
        let hadPending = !pendingAttachmentImports.isEmpty || !attachmentImportTasks.isEmpty
        for task in attachmentImportTasks.values {
            task.cancel()
        }
        attachmentImportTasks.removeAll()
        pendingAttachmentImports.removeAll()
        if notifyScopeChange && hadPending {
            showAttachmentScopeWarning()
        }
    }

    func beginAttachmentImport(in scope: DraftScope) -> UUID? {
        guard scope == currentDraftScope else {
            showAttachmentScopeWarning()
            return nil
        }
        let id = UUID()
        pendingAttachmentImports.insert(id)
        return id
    }

    func finishAttachmentImport(_ id: UUID) {
        pendingAttachmentImports.remove(id)
        attachmentImportTasks.removeValue(forKey: id)
    }

    func isCurrentAttachmentImport(_ id: UUID, in scope: DraftScope) -> Bool {
        guard !Task.isCancelled, pendingAttachmentImports.contains(id) else { return false }
        guard scope == currentDraftScope else {
            finishAttachmentImport(id)
            showAttachmentScopeWarning()
            return false
        }
        return true
    }

    func showAttachmentScopeWarning() {
        store.showToast(OrbitL10n.tr("Conversation changed before attachments could be imported."), isWarning: true)
    }

    func handlePickedPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        let scope = photoPickerScope ?? currentDraftScope
        selectedPhotoItems = []
        guard let id = beginAttachmentImport(in: scope) else { return }

        let task = Task { @MainActor in
            defer { finishAttachmentImport(id) }
            let timestamp = Int(Date().timeIntervalSince1970)
            for (index, item) in items.enumerated() {
                guard isCurrentAttachmentImport(id, in: scope) else { return }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self), !data.isEmpty else {
                        if isCurrentAttachmentImport(id, in: scope) {
                            store.showToast(OrbitL10n.tr("Could not load the selected photo."), isWarning: true)
                        }
                        continue
                    }
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    let normalized = await Task.detached(priority: .userInitiated) {
                        OrbitAttachmentNormalizer.normalizeImageDataTyped(data)
                    }.value
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    guard let normalized else {
                        store.showToast(OrbitL10n.tr("Unsupported image format"), isWarning: true)
                        continue
                    }
                    let suffix = items.count > 1 ? "-\(index + 1)" : ""
                    store.attachImage(
                        filename: "photo-\(timestamp)\(suffix).\(normalized.fileExtension)",
                        uploadData: normalized.uploadData,
                        previewData: normalized.previewData,
                        expectedHostId: scope.hostId,
                        expectedDraftScopeKey: scope.draftScopeKey
                    )
                } catch is CancellationError {
                    return
                } catch {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("Could not load photo: %@", error.localizedDescription), isWarning: true)
                }
            }
        }
        attachmentImportTasks[id] = task
    }

    func handleCapturedPhoto(_ image: UIImage, scope pickerScope: DraftScope? = nil) {
        let scope = pickerScope ?? currentDraftScope
        guard let id = beginAttachmentImport(in: scope) else { return }
        let timestamp = Int(Date().timeIntervalSince1970)
        let task = Task { @MainActor in
            defer { finishAttachmentImport(id) }
            let normalized = await Task.detached(priority: .userInitiated) {
                OrbitAttachmentNormalizer.normalizeImageTyped(image)
            }.value
            guard isCurrentAttachmentImport(id, in: scope) else { return }
            guard let normalized else {
                store.showToast(OrbitL10n.tr("Failed to process photo"), isWarning: true)
                return
            }
            store.attachImage(
                filename: "camera-\(timestamp).\(normalized.fileExtension)",
                uploadData: normalized.uploadData,
                previewData: normalized.previewData,
                expectedHostId: scope.hostId,
                expectedDraftScopeKey: scope.draftScopeKey
            )
        }
        attachmentImportTasks[id] = task
    }

    func handleImportedFiles(_ result: Result<[URL], Error>) {
        let urls: [URL]
        switch result {
        case let .failure(error):
            store.showToast(OrbitL10n.fmt("File import failed: %@", error.localizedDescription), isWarning: true)
            return
        case let .success(files):
            urls = files
        }
        let scope = fileImporterScope ?? currentDraftScope
        guard !urls.isEmpty, let id = beginAttachmentImport(in: scope) else { return }
        let task = Task { @MainActor in
            defer { finishAttachmentImport(id) }
            for url in urls {
                guard isCurrentAttachmentImport(id, in: scope) else { return }
                let filename = url.lastPathComponent.isEmpty ? "file.bin" : url.lastPathComponent
                let utType = UTType(filenameExtension: url.pathExtension)
                let isImage = utType?.conforms(to: .image) ?? false
                do {
                    let file = try await Task.detached(priority: .userInitiated) {
                        let data = try Self.readBoundedAttachment(at: url)
                        let image = isImage ? OrbitAttachmentNormalizer.normalizeImageDataTyped(data) : nil
                        return (data: data, image: image)
                    }.value
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    if let image = file.image {
                        let base = (filename as NSString).deletingPathExtension
                        store.attachImage(
                            filename: base.isEmpty ? "image.\(image.fileExtension)" : "\(base).\(image.fileExtension)",
                            uploadData: image.uploadData,
                            previewData: image.previewData,
                            expectedHostId: scope.hostId,
                            expectedDraftScopeKey: scope.draftScopeKey
                        )
                    } else {
                        store.attachFile(
                            filename: filename,
                            mimeType: utType?.preferredMIMEType,
                            data: file.data,
                            isImageHint: false,
                            expectedHostId: scope.hostId,
                            expectedDraftScopeKey: scope.draftScopeKey
                        )
                    }
                } catch is CancellationError {
                    return
                } catch FileImportError.tooLarge {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("%@ exceeds the 25 MiB limit", filename), isWarning: true)
                } catch {
                    guard isCurrentAttachmentImport(id, in: scope) else { return }
                    store.showToast(OrbitL10n.fmt("Could not read %@: %@", filename, error.localizedDescription), isWarning: true)
                }
            }
        }
        attachmentImportTasks[id] = task
    }

    private nonisolated static func readBoundedAttachment(at url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        let maxBytes = OrbitComposerLogic.maxAttachmentBytes
        let fileSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        if let fileSize, fileSize > maxBytes { throw FileImportError.tooLarge }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        // The file can grow after the metadata check. Read at most one byte beyond the limit.
        while let chunk = try handle.read(upToCount: min(1024 * 1024, maxBytes - data.count + 1)),
              !chunk.isEmpty {
            guard chunk.count <= maxBytes - data.count else { throw FileImportError.tooLarge }
            data.append(chunk)
        }
        return data
    }

    // Backed by native `UIScrollView` (`ScrollView(.horizontal)`) so `DrawerEdgePanBridge`
    // in `AdaptiveWorkspaceShell` arbitrates horizontal scroll vs drawer swipes via
    // `OrbitDrawerGestureArbitration` (locking when scrolled past 0.5pt or on mid-gesture reversal).
    var attachmentsTray: some View {
        let hasStagedImage = composer.attachedContexts.contains { ctx in
            if case .stagedImage = ctx { return true }
            return false
        }
        let trayRowHeight: CGFloat = hasStagedImage ? 72 : OrbitSpacing.hitTarget

        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: OrbitSpacing.xs) {
                ForEach(composer.attachedContexts) { ctx in
                    let uploadState = store.composerUploadStates[ctx.id]
                    let failedMsg: String? = {
                        if case let .failed(msg)? = uploadState { return msg }
                        return nil
                    }()
                    switch ctx {
                    case let .stagedImage(imageId, filename, _, previewData, _, isUploading):
                        imageThumbnailChip(
                            cacheKey: "att::\(imageId)::\(previewData.count)",
                            filename: filename,
                            previewData: previewData,
                            isUploading: isUploading,
                            failedError: failedMsg,
                            onRetry: {
                                store.retryAttachmentUpload(contextId: ctx.id)
                            },
                            onRemove: {
                                store.removeContextItem(ctx)
                            }
                        )
                    case let .stagedFile(_, filename, _, sizeBytes, isUploading):
                        let isFailed = failedMsg != nil
                        removableChip(
                            icon: isFailed ? "exclamationmark.triangle" : ctx.icon,
                            label: filename,
                            detail: isFailed ? OrbitL10n.tr("Retry") : OrbitAttachmentNormalizer.formatByteCount(sizeBytes),
                            trailingIcon: isFailed ? "arrow.clockwise" : "xmark",
                            accessibilityLabelText: isFailed
                                ? OrbitL10n.fmt("Retry uploading %@", filename)
                                : OrbitL10n.fmt("Remove %@", filename),
                            isAccent: isFailed,
                            isLoading: isUploading
                        ) {
                            if isFailed {
                                store.retryAttachmentUpload(contextId: ctx.id)
                            } else {
                                store.removeContextItem(ctx)
                            }
                        }
                        .accessibilityAction(named: OrbitL10n.tr("Remove")) {
                            store.removeContextItem(ctx)
                        }
                        .contextMenu {
                            if isFailed {
                                Button(OrbitL10n.tr("Retry Upload")) {
                                    store.retryAttachmentUpload(contextId: ctx.id)
                                }
                            }
                            Button(OrbitL10n.tr("Remove"), role: .destructive) {
                                store.removeContextItem(ctx)
                            }
                        }
                    case let .inlineFile(_, filename, _, lineCount, _):
                        removableChip(
                            icon: ctx.icon,
                            label: filename,
                            detail: "\(lineCount)L",
                            isAccent: false
                        ) {
                            store.removeContextItem(ctx)
                        }
                    default:
                        removableChip(
                            icon: ctx.icon,
                            label: ctx.chipLabel,
                            isAccent: false
                        ) {
                            store.removeContextItem(ctx)
                        }
                    }
                }

                ForEach(composer.quotedDiffSnippets) { snippet in
                    removableChip(
                        icon: "text.quote",
                        label: snippet.chipLabel,
                        isAccent: false
                    ) {
                        store.removeQuotedSnippet(snippet)
                    }
                }
            }
            .frame(height: trayRowHeight)
            .padding(.horizontal, OrbitSpacing.md)
            .padding(.vertical, 4)
        }
        .orbitSoftScrollEdgeEffect()
    }

    func imageThumbnailChip(
        cacheKey: String,
        filename: String,
        previewData: Data,
        isUploading: Bool,
        failedError: String? = nil,
        onRetry: (() -> Void)? = nil,
        onRemove: @escaping () -> Void
    ) -> some View {
        ZStack(alignment: .bottomLeading) {
            ComposerDataImageThumbnailView(
                cacheKey: cacheKey,
                data: previewData,
                placeholderIconSize: 16,
                placeholderFill: palette.subtleFill
            )
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                if isUploading {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.36))
                        ProgressView()
                            .tint(.white)
                            .controlSize(.small)
                    }
                } else if failedError != nil {
                    Button {
                        onRetry?()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(palette.danger.opacity(0.55))
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.fmt("Retry uploading %@", filename))
                    .accessibilityAction(named: OrbitL10n.tr("Remove"), onRemove)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.hairline, lineWidth: 0.5)
            )
        }
        .frame(width: 70, height: 70, alignment: .bottomLeading)
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.black.opacity(0.72))
                    .frame(width: 20, height: 20)
                    // Full 44x44pt HIG hit target anchored to the outer top-right corner so it stays
                    // clear of the thumbnail's center retry icon on failed uploads.
                    .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget, alignment: .center)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 8, y: -8)
            .accessibilityLabel(OrbitL10n.fmt("Remove %@", filename))
        }
        .contextMenu {
            if failedError != nil, let onRetry {
                Button(OrbitL10n.tr("Retry Upload"), action: onRetry)
            }
            Button(OrbitL10n.tr("Remove"), role: .destructive, action: onRemove)
        }
    }

    func removableChip(
        icon: String,
        label: String,
        detail: String? = nil,
        trailingIcon: String = "xmark",
        accessibilityLabelText: String? = nil,
        isAccent: Bool,
        isLoading: Bool = false,
        onRemove: @escaping () -> Void
    ) -> some View {
        Button(action: onRemove) {
            HStack(spacing: OrbitSpacing.xs) {
                if isLoading {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: icon)
                        .font(OrbitTypography.iconMicro)
                        .accessibilityHidden(true)
                }
                Text(label)
                    .font(OrbitTypography.code(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail)
                        .font(OrbitTypography.meta(.regular))
                        .monospacedDigit()
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                }
                Image(systemName: trailingIcon)
                    .font(OrbitTypography.iconMicro)
                    .opacity(0.75)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(isAccent ? palette.primary : palette.fgSecondary)
            .padding(.horizontal, OrbitSpacing.sm + 2)
            .padding(.vertical, 6)
            .background(isAccent ? palette.primary.opacity(0.12) : palette.subtleFill)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isAccent ? palette.primary.opacity(0.3) : palette.hairline, lineWidth: 0.5)
            )
            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabelText ?? OrbitL10n.fmt("Remove %@", label))
    }
}

// MARK: - Off-Main-Thread Cached Thumbnail Decoder for Composer & Queue Previews

@MainActor
final class OrbitComposerThumbnailCache {
    static let shared = OrbitComposerThumbnailCache()

    private let memoryCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 48
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    private var inflightTasks: [String: Task<UIImage?, Never>] = [:]
    private var memoryWarningObserver: NSObjectProtocol?

    private init() {
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.memoryCache.removeAllObjects()
            }
        }
    }

    func cachedImage(forKey key: String) -> UIImage? {
        memoryCache.object(forKey: key as NSString)
    }

    func decodeIfNeeded(key: String, data: Data) async -> UIImage? {
        let nsKey = key as NSString
        if let hit = memoryCache.object(forKey: nsKey) {
            return hit
        }
        if let existing = inflightTasks[key] {
            return await existing.value
        }
        let task = Task<UIImage?, Never> {
            await Task.detached(priority: .userInitiated) {
                guard let raw = UIImage(data: data) else { return nil }
                return await raw.byPreparingForDisplay() ?? raw
            }.value
        }
        inflightTasks[key] = task
        let decoded = await task.value
        inflightTasks.removeValue(forKey: key)
        if let decoded {
            let cost: Int = {
                if let cg = decoded.cgImage {
                    return max(1, cg.bytesPerRow * cg.height)
                }
                return max(1, Int(decoded.size.width * decoded.size.height * 4))
            }()
            memoryCache.setObject(decoded, forKey: nsKey, cost: cost)
        }
        return decoded
    }
}

struct ComposerDataImageThumbnailView: View {
    let cacheKey: String
    let data: Data
    let placeholderIconSize: CGFloat
    let placeholderFill: Color

    @Environment(\.orbitPalette) private var palette
    @State private var decodedImage: UIImage?

    @MainActor
    init(
        cacheKey: String,
        data: Data,
        placeholderIconSize: CGFloat,
        placeholderFill: Color
    ) {
        self.cacheKey = cacheKey
        self.data = data
        self.placeholderIconSize = placeholderIconSize
        self.placeholderFill = placeholderFill
        self._decodedImage = State(initialValue: OrbitComposerThumbnailCache.shared.cachedImage(forKey: cacheKey))
    }

    var body: some View {
        Group {
            if let decodedImage {
                Image(uiImage: decodedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: placeholderIconSize, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(placeholderFill)
            }
        }
        .task(id: cacheKey) {
            if let hit = OrbitComposerThumbnailCache.shared.cachedImage(forKey: cacheKey) {
                if decodedImage !== hit {
                    decodedImage = hit
                }
                return
            }
            let image = await OrbitComposerThumbnailCache.shared.decodeIfNeeded(key: cacheKey, data: data)
            guard !Task.isCancelled else { return }
            decodedImage = image
        }
    }
}
