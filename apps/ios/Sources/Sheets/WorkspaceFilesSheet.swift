import CoreText
import Combine
import SwiftUI
import UIKit
import WebKit

// MARK: - Workspace Files Sheet & Panel (H-35, H-37, H-38, H-39, H-40, H-47)

struct WorkspaceFilesSheet: View {
    @ObservedObject var store: OrbitIosStore
    var initialPath: String? = nil
    var targetHostId: String? = nil
    var targetRootCwd: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    var body: some View {
        WorkspaceFilesPanel(
            store: store,
            initialPath: initialPath,
            targetHostId: targetHostId,
            targetRootCwd: targetRootCwd,
            onOpenDiff: { path, hostId, cwd in
                dismiss()
                store.inspectGitDiff(inCwd: cwd, hostId: hostId)
                store.jumpToDiffFilePath = path
            },
            onClose: { dismiss() }
        )
        .background(palette.canvas.ignoresSafeArea())
    }
}

struct WorkspaceFilesPanel: View {
    @ObservedObject var store: OrbitIosStore
    var initialPath: String? = nil
    var targetHostId: String? = nil
    var targetRootCwd: String? = nil
    var onOpenDiff: ((String, String, String) -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @Environment(\.orbitPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    // Explorer state
    @State private var searchQuery = ""
    @State private var currentDir = ""
    @State private var showHiddenFiles = false
    @State private var openedFromExplorer = false
    @State private var inventoryRevision: UInt64 = 0
    @State private var directoryCache: [DirectoryCacheKey: [ExplorerEntry]] = [:]
    @State private var cachedSearchKey: SearchCacheKey? = nil
    @State private var cachedSearchMatches: [String] = []
    @State private var cachedDirtyKey: DirtyPathsCacheKey? = nil
    @State private var cachedDirtyPaths: Set<String> = []
    @State private var hiddenFileCount = 0
    @State private var scopedInventory: (scopeKey: String, paths: [String])? = nil
    @State private var scopedPreviewPath: String?

    // Read-only file preview state (strictly scoped + auto-fresh via monotonic `openNonce`)
    @State private var openNonce: UInt64 = 0
    @State private var lastObservedStoreOpenNonce: UInt64 = 0
    @State private var loadGeneration: UInt64 = 0
    @State private var activeFile: FfiWorkspaceFile? = nil
    @State private var loadedTarget: FileTargetIdentity? = nil
    @State private var requestedTarget: FileTargetIdentity? = nil
    @State private var decodedPreviewImage: UIImage? = nil
    @State private var isDecodingPreviewImage = false
    @State private var cachedMarkdownBlocks: [FfiRichBlock] = []
    @State private var cachedMarkdownKey: MarkdownParseKey? = nil
    @State private var initialMarkdownByteOffset: UInt64 = 0
    @State private var isParsingMarkdown = false
    @State private var isLoadingFile = false
    @State private var fileErrorMessage: String? = nil
    @State private var isLoadingNextChunk = false
    @State private var chunkErrorMessage: String?
    @State private var loadedByteOffset: UInt64 = 0
    @State private var chunkBinaryTailLocked = false
    @State private var chunkSequenceLocked = false
    @State private var etagAutoRetried = false
    @State private var activeFocusStartLine: Int? = nil
    @State private var activeFocusEndLine: Int? = nil
    @State private var showMarkdownPreview = true
    @State private var showSvgPreview = true
    @State private var codeModel = OrbitVirtualCodeModel()
    @State private var codeModelVersion: UInt64 = 0
    @State private var activeHighlightGeneration: UInt64 = 0
    @State private var activeScope: OrbitHostRequestScope? = nil
    @State private var pendingLineChunkTask: Task<Void, Never>? = nil
    @State private var nativeMediaPreview: OrbitNativeMediaPresentation? = nil
    @State private var imageGalleryPreview: PromptImageGalleryPresentation? = nil

    private struct SearchCacheKey: Equatable {
        let workspaceScopeKey: String
        let inventoryRevision: UInt64
        let trimmedLowerQuery: String
        let showHiddenFiles: Bool
    }

    private struct DirtyPathsCacheKey: Equatable {
        let hostId: String
        let cwd: String
        let reviewHostId: String?
        let reviewCwd: String?
        let statusRevision: UInt64
        let revision: UInt64
        let changedFileCount: Int
    }

    private struct MarkdownParseKey: Equatable {
        let generation: UInt64
        let loadedByteOffset: UInt64
        let needsParse: Bool
    }

    private struct FileTargetIdentity: Equatable {
        let hostId: String
        let hostEpoch: UInt64
        let cwd: String
        let path: String
    }

    private struct ExplorerEntry: Identifiable, Equatable {
        let id: String
        let name: String
        let fullPath: String
        let isDir: Bool
        let childFileCount: Int
    }

    private enum PreviewContentMode: String, CaseIterable, Identifiable {
        case preview
        case source

        var id: String { rawValue }
    }

    private static func isNoiseDir(_ segment: Substring) -> Bool {
        switch segment {
        case ".sqlx",
             ".git",
             "node_modules",
             "target",
             ".next",
             ".cache",
             "dist",
             "build",
             "__pycache__",
             ".venv",
             ".idea",
             ".hvigor",
             "oh_modules",
             ".gradle",
             ".cargo",
             ".pytest_cache",
             ".mypy_cache":
            return true
        default:
            return false
        }
    }

    private static let chunkSizeBytes: UInt64 = 2 * 1024 * 1024
    private static let maxChunkedCapBytes: UInt64 = 16 * 1024 * 1024

    private var effectiveHostId: String {
        if let targetHostId, !targetHostId.isEmpty { return targetHostId }
        return store.selectedHostId ?? ""
    }

    private var effectiveCwd: String {
        if let targetRootCwd, !targetRootCwd.isEmpty { return targetRootCwd }
        return effectiveHostId == store.selectedHostId ? store.activeCwd : "~"
    }

    private var usesScopedPreview: Bool {
        targetHostId?.isEmpty == false || targetRootCwd?.isEmpty == false
    }

    private var matchesStoreTarget: Bool {
        effectiveHostId == store.selectedHostId
            && OrbitPathLogic.areCanonicalPathsEqual(effectiveCwd, store.activeCwd)
    }

    private var workspaceScopeKey: String {
        OrbitPathLogic.workspaceScopeKey(hostId: effectiveHostId, cwd: effectiveCwd)
    }

    private var workspacePaths: [String] {
        if matchesStoreTarget {
            return store.workspaceFilesScopeKey == workspaceScopeKey ? store.workspaceFilesList : []
        }
        return scopedInventory?.scopeKey == workspaceScopeKey ? scopedInventory?.paths ?? [] : []
    }

    private var activePreviewPath: String? {
        let path = usesScopedPreview ? scopedPreviewPath : store.activeWorkspaceFilePath
        guard let path, !path.isEmpty else { return nil }
        return path
    }

    private func setPreviewPath(_ path: String?, line: Int? = nil, endLine: Int? = nil) {
        activeFocusStartLine = line
        activeFocusEndLine = endLine ?? line
        if usesScopedPreview {
            scopedPreviewPath = path
        } else {
            store.activeWorkspaceFileLine = line
            store.activeWorkspaceFileEndLine = endLine ?? line
            store.activeWorkspaceFilePath = path
        }
        if path == nil { resetPreviewState() }
    }

    private var targetHost: FfiHostCard? {
        guard !effectiveHostId.isEmpty else { return nil }
        return store.hosts.first(where: { $0.hostId == effectiveHostId })
    }

    private var compactTargetHostLabel: String? {
        guard store.hosts.count > 1, !effectiveHostId.isEmpty else { return nil }
        if let host = targetHost {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: effectiveHostId, displayName: "", in: store.hosts)
    }

    private var rootFolderName: String {
        let cwd = effectiveCwd
        guard !cwd.isEmpty else { return OrbitL10n.tr("Files") }
        let name = OrbitFormatters.shortPath(cwd)
        return name.isEmpty ? cwd : name
    }

    private var trimmedLowerSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var isSearching: Bool {
        !trimmedLowerSearchQuery.isEmpty
    }

    private var currentSearchCacheKey: SearchCacheKey {
        SearchCacheKey(
            workspaceScopeKey: workspaceScopeKey,
            inventoryRevision: inventoryRevision,
            trimmedLowerQuery: trimmedLowerSearchQuery,
            showHiddenFiles: showHiddenFiles
        )
    }

    private func computeSearchMatches(for key: SearchCacheKey) -> [String] {
        guard !key.trimmedLowerQuery.isEmpty else { return [] }
        let includeHidden = key.showHiddenFiles || key.trimmedLowerQuery.hasPrefix(".")
        let q = key.trimmedLowerQuery
        return workspacePaths.filter { path in
            if !includeHidden && Self.isHiddenOrNoisePath(path) {
                return false
            }
            return path.lowercased().contains(q)
        }
    }

    private var resolvedSearchMatches: [String] {
        let key = currentSearchCacheKey
        if cachedSearchKey == key {
            return cachedSearchMatches
        }
        return computeSearchMatches(for: key)
    }

    private func syncSearchCacheIfNeeded() {
        let key = currentSearchCacheKey
        guard cachedSearchKey != key else { return }
        cachedSearchMatches = computeSearchMatches(for: key)
        cachedSearchKey = key
    }

    private struct DirectoryCacheKey: Hashable {
        let workspaceScopeKey: String
        let inventoryRevision: UInt64
        let directory: String
        let showHiddenFiles: Bool
    }

    private var directoryCacheKey: DirectoryCacheKey {
        DirectoryCacheKey(
            workspaceScopeKey: workspaceScopeKey,
            inventoryRevision: inventoryRevision,
            directory: currentDir,
            showHiddenFiles: showHiddenFiles
        )
    }

    private var directoryEntries: [ExplorerEntry] {
        directoryCache[directoryCacheKey] ?? []
    }

    private func inventoryDidChange(_ paths: [String]) {
        inventoryRevision &+= 1
        directoryCache.removeAll()
        hiddenFileCount = paths.reduce(into: 0) { count, path in
            if Self.isHiddenOrNoisePath(path) { count += 1 }
        }
        cacheDirectoryEntries(paths, key: directoryCacheKey)
    }

    private func cacheDirectoryEntries(_ paths: [String], key: DirectoryCacheKey) {
        guard directoryCache[key] == nil else { return }
        // Bound the number of cached directories for very large inventories.
        if directoryCache.count >= 16 { directoryCache.removeAll() }
        directoryCache[key] = buildDirectoryEntries(paths, key: key)
    }

    private func buildDirectoryEntries(_ paths: [String], key: DirectoryCacheKey) -> [ExplorerEntry] {
        let prefix = key.directory.isEmpty ? "" : "\(key.directory)/"
        var dirCounts: [String: Int] = [:]
        var directFiles: [ExplorerEntry] = []

        for raw in paths {
            if !key.showHiddenFiles && Self.isHiddenOrNoisePath(raw) {
                continue
            }
            if !prefix.isEmpty && !raw.hasPrefix(prefix) {
                continue
            }
            let rest = prefix.isEmpty ? raw : String(raw.dropFirst(prefix.count))
            guard !rest.isEmpty else { continue }
            if let slashIdx = rest.firstIndex(of: "/") {
                let dirName = String(rest[..<slashIdx])
                guard !dirName.isEmpty else { continue }
                dirCounts[dirName, default: 0] += 1
            } else {
                directFiles.append(
                    ExplorerEntry(
                        id: "file:\(raw)",
                        name: rest,
                        fullPath: raw,
                        isDir: false,
                        childFileCount: 0
                    )
                )
            }
        }

        let dirs = dirCounts.map { dirName, count -> ExplorerEntry in
            let fullDir = prefix.isEmpty ? dirName : "\(prefix)\(dirName)"
            return ExplorerEntry(
                id: "dir:\(fullDir)",
                name: dirName,
                fullPath: fullDir,
                isDir: true,
                childFileCount: count
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let sortedFiles = directFiles.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        return dirs + sortedFiles
    }

    private var canLoadNextChunk: Bool {
        guard let file = activeFile,
              file.truncated,
              file.contentKind == "text",
              !isLoadingNextChunk,
              !chunkBinaryTailLocked,
              !chunkSequenceLocked else {
            return false
        }
        let etag = (file.etag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !etag.isEmpty
            && loadedByteOffset > 0
            && loadedByteOffset < Self.maxChunkedCapBytes
            && loadedByteOffset < file.sizeBytes
    }

    private struct PendingLineChunkKey: Equatable {
        let generation: UInt64
        let offset: UInt64
    }

    private var pendingLineChunkKey: PendingLineChunkKey? {
        guard let line = activeFocusStartLine, line > codeModel.lineCount,
              chunkErrorMessage == nil, canLoadNextChunk else { return nil }
        return PendingLineChunkKey(generation: loadGeneration, offset: loadedByteOffset)
    }

    private var hasTerminalPreview: Bool {
        guard let file = activeFile else { return false }
        let etag = (file.etag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !file.truncated || loadedByteOffset >= Self.maxChunkedCapBytes
            || loadedByteOffset >= file.sizeBytes || loadedByteOffset == 0 || etag.isEmpty
            || chunkBinaryTailLocked || chunkSequenceLocked
    }

    private var currentDirtyPathsCacheKey: DirtyPathsCacheKey {
        let review = store.gitReview
        return DirtyPathsCacheKey(
            hostId: effectiveHostId,
            cwd: effectiveCwd,
            reviewHostId: review?.hostId,
            reviewCwd: review?.cwd,
            statusRevision: review?.statusRevision ?? 0,
            revision: review?.revision ?? 0,
            changedFileCount: review?.changedFiles.count ?? 0
        )
    }

    private func computeDirtyPaths() -> Set<String> {
        guard let review = store.gitReview,
              review.hostId == effectiveHostId,
              OrbitPathLogic.areCanonicalPathsEqual(review.cwd, effectiveCwd) else {
            return []
        }
        return Set(review.changedFiles.map(\.path))
    }

    private var resolvedDirtyPaths: Set<String> {
        let key = currentDirtyPathsCacheKey
        if cachedDirtyKey == key {
            return cachedDirtyPaths
        }
        return computeDirtyPaths()
    }

    private func syncDirtyPathsCacheIfNeeded() {
        let key = currentDirtyPathsCacheKey
        guard cachedDirtyKey != key else { return }
        cachedDirtyPaths = computeDirtyPaths()
        cachedDirtyKey = key
    }

    private var activeMarkdownParseKey: MarkdownParseKey? {
        guard let file = activeFile,
              file.contentKind == "text",
              showMarkdownPreview,
              let path = activePreviewPath else {
            return nil
        }
        let isSvg = path.lowercased().hasSuffix(".svg") && file.content.contains("<svg")
        let isMarkdown = !isSvg
            && !OrbitPathLogic.isPreviewableImagePath(path)
            && (file.language.lowercased() == "markdown" || OrbitPathLogic.isMarkdownPath(path))
        guard isMarkdown else { return nil }
        let needsParse = file.markdownBlocks.isEmpty
            || (initialMarkdownByteOffset > 0 && loadedByteOffset > initialMarkdownByteOffset)
        return MarkdownParseKey(
            generation: loadGeneration,
            loadedByteOffset: loadedByteOffset,
            needsParse: needsParse
        )
    }

    private var breadcrumbSegments: [OrbitBreadcrumbSegment] {
        OrbitWorkspaceBreadcrumbTrail.buildSegments(
            workspaceCwd: effectiveCwd,
            relativeDir: currentDir
        )
    }

    private func currentTargetIdentity(for path: String) -> FileTargetIdentity {
        FileTargetIdentity(
            hostId: effectiveHostId,
            hostEpoch: store.hostSelectionEpoch,
            cwd: effectiveCwd,
            path: path
        )
    }

    var body: some View {
        let searchKey = currentSearchCacheKey
        let dirtyKey = currentDirtyPathsCacheKey

        Group {
            if let path = activePreviewPath {
                readOnlyFilePreviewView(path: path)
            } else {
                fileExplorerView
            }
        }
        .background(palette.canvas.ignoresSafeArea())
        .onAppear {
            lastObservedStoreOpenNonce = store.workspaceFileOpenNonce
            cacheDirectoryEntries(workspacePaths, key: directoryCacheKey)
            syncSearchCacheIfNeeded()
            syncDirtyPathsCacheIfNeeded()
            if let path = initialPath, !path.isEmpty {
                openedFromExplorer = false
                let matchesStoreFile = matchesStoreTarget && path == store.activeWorkspaceFilePath
                setPreviewPath(
                    path,
                    line: matchesStoreFile ? store.activeWorkspaceFileLine : nil,
                    endLine: matchesStoreFile ? store.activeWorkspaceFileEndLine : nil
                )
                triggerFreshOpen(path: path, preferSourceForLineTarget: activeFocusStartLine != nil)
            } else if let path = activePreviewPath {
                if !usesScopedPreview {
                    activeFocusStartLine = store.activeWorkspaceFileLine
                    activeFocusEndLine = store.activeWorkspaceFileEndLine ?? activeFocusStartLine
                }
                triggerFreshOpen(path: path, preferSourceForLineTarget: activeFocusStartLine != nil)
            }
        }
        .onDisappear {
            pendingLineChunkTask?.cancel()
            pendingLineChunkTask = nil
            loadGeneration &+= 1
            activeHighlightGeneration &+= 1
            activeScope = nil
            isParsingMarkdown = false
            cachedMarkdownKey = nil
            cachedSearchKey = nil
            cachedSearchMatches = []
            directoryCache.removeAll()
        }
        .task(id: currentTargetIdentity(for: "")) {
            currentDir = ""
            searchQuery = ""
            scopedInventory = nil
            inventoryDidChange(workspacePaths)
            syncSearchCacheIfNeeded()
            syncDirtyPathsCacheIfNeeded()
            if let path = activePreviewPath, requestedTarget != currentTargetIdentity(for: path) {
                triggerFreshOpen(path: path, preferSourceForLineTarget: activeFocusStartLine != nil)
            }
            if workspacePaths.isEmpty { await refreshExplorerInventory() }
        }
        .task(id: activeMarkdownParseKey) {
            guard let key = activeMarkdownParseKey else {
                isParsingMarkdown = false
                return
            }
            guard let file = activeFile, key.generation == loadGeneration else {
                isParsingMarkdown = false
                return
            }
            if !key.needsParse {
                if cachedMarkdownKey != key {
                    cachedMarkdownBlocks = file.markdownBlocks
                    cachedMarkdownKey = key
                }
                isParsingMarkdown = false
                return
            }
            if cachedMarkdownKey == key {
                isParsingMarkdown = false
                return
            }
            let markdown = file.content
            if markdown.isEmpty {
                cachedMarkdownBlocks = []
                cachedMarkdownKey = key
                isParsingMarkdown = false
                return
            }
            let expectedGen = key.generation
            let expectedOffset = key.loadedByteOffset
            let expectedTarget = loadedTarget
            let expectedScope = activeScope
            isParsingMarkdown = true
            let parsed: [FfiRichBlock] = await Task.detached(priority: .userInitiated) {
                parseMarkdownPreview(markdown: markdown, streaming: false)
            }.value
            guard !Task.isCancelled,
                  loadGeneration == expectedGen,
                  loadedByteOffset == expectedOffset,
                  loadedTarget == expectedTarget,
                  expectedScope.map({ store.isScopeCurrent($0) }) ?? true else {
                if loadGeneration == expectedGen && loadedByteOffset == expectedOffset {
                    isParsingMarkdown = false
                }
                return
            }
            cachedMarkdownBlocks = parsed
            cachedMarkdownKey = key
            isParsingMarkdown = false
        }
        .onChange(of: workspacePaths) { paths in
            inventoryDidChange(paths)
            syncSearchCacheIfNeeded()
        }
        .onChange(of: directoryCacheKey) { key in
            cacheDirectoryEntries(workspacePaths, key: key)
        }
        .onChange(of: searchKey) { _ in
            syncSearchCacheIfNeeded()
        }
        .onChange(of: dirtyKey) { _ in
            syncDirtyPathsCacheIfNeeded()
        }
        .onChange(of: store.workspaceFileOpenNonce) { newNonce in
            guard !usesScopedPreview, newNonce != lastObservedStoreOpenNonce else { return }
            lastObservedStoreOpenNonce = newNonce
            activeFocusStartLine = store.activeWorkspaceFileLine
            activeFocusEndLine = store.activeWorkspaceFileEndLine ?? store.activeWorkspaceFileLine
            if let path = activePreviewPath {
                triggerFreshOpen(path: path, preferSourceForLineTarget: activeFocusStartLine != nil)
            }
        }
        .onChange(of: store.activeWorkspaceFilePath) { newPath in
            guard !usesScopedPreview else { return }
            guard let clean = newPath?.trimmingCharacters(in: .whitespacesAndNewlines), !clean.isEmpty else {
                resetPreviewState()
                return
            }
            activeFocusStartLine = store.activeWorkspaceFileLine
            activeFocusEndLine = store.activeWorkspaceFileEndLine ?? store.activeWorkspaceFileLine
            let expected = currentTargetIdentity(for: clean)
            if requestedTarget != expected && loadedTarget != expected {
                triggerFreshOpen(path: clean, preferSourceForLineTarget: activeFocusStartLine != nil)
            }
        }
        .onChange(of: store.activeWorkspaceFileLine) { newLine in
            guard !usesScopedPreview else { return }
            activeFocusStartLine = newLine
            activeFocusEndLine = store.activeWorkspaceFileEndLine ?? newLine
            if newLine != nil {
                showMarkdownPreview = false
            }
        }
        .onChange(of: store.activeWorkspaceFileEndLine) { newEndLine in
            guard !usesScopedPreview else { return }
            activeFocusEndLine = newEndLine ?? activeFocusStartLine
        }
        .onChange(of: pendingLineChunkKey) { key in
            guard let key else { return }
            pendingLineChunkTask?.cancel()
            pendingLineChunkTask = Task { @MainActor in
                guard !Task.isCancelled, key == pendingLineChunkKey else { return }
                await loadNextFileChunk()
            }
        }
        .task(id: openNonce) {
            guard openNonce > 0, let path = activePreviewPath else { return }
            await fetchFreshFile(path: path)
        }
        .fullScreenCover(item: $nativeMediaPreview) { presentation in
            OrbitNativeMediaPlayerSheet(presentation: presentation) {
                nativeMediaPreview = nil
            }
            .environment(\.orbitPalette, palette)
        }
        .background(
            Color.clear
                .fullScreenCover(item: $imageGalleryPreview) { presentation in
                    PromptImageGalleryView(
                        presentation: presentation,
                        reader: { h, c, p in
                            let outcome = await store.readWorkspaceFileChunk(hostId: h, cwd: c, path: p)
                            return outcome.value
                        },
                        onDismiss: {
                            imageGalleryPreview = nil
                        }
                    )
                    .environment(\.orbitPalette, palette)
                }
        )
    }

    // MARK: - File Explorer Tree (H-40)

    private var fileExplorerView: some View {
        let showBreadcrumbs = !isSearching && (!currentDir.isEmpty || !workspacePaths.isEmpty)
        let visibleCount = max(0, workspacePaths.count - (showHiddenFiles ? 0 : hiddenFileCount))
        let countLabel = OrbitL10n.fmt("%d files", visibleCount)
        let subtitleTail = showBreadcrumbs ? countLabel : "\(rootFolderName) · \(countLabel)"
        let dirty = resolvedDirtyPaths

        return VStack(spacing: 0) {
            // Single minimalist header
            HStack(spacing: OrbitSpacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(OrbitL10n.tr("Files"))
                        .font(OrbitTypography.title)
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        if let hostLabel = compactTargetHostLabel {
                            if let state = targetHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            Text("\(hostLabel) · \(subtitleTail)")
                                .font(OrbitTypography.meta(.regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text(subtitleTail)
                                .font(OrbitTypography.meta(.regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }

                Spacer(minLength: OrbitSpacing.xs)

                if let onClose {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        onClose()
                    } label: {
                        Text(OrbitL10n.tr("Done"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .orbitGlassSurface(
                                in: Capsule(),
                                interactive: true,
                                fallbackFill: palette.elevated,
                                fallbackBorder: palette.hairline,
                                fallbackShadowOpacity: palette.isDark ? 0.16 : 0.05
                            )
                            .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(OrbitL10n.tr("Close"))
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, onClose != nil ? OrbitSpacing.md : OrbitSpacing.sm)
            .padding(.bottom, OrbitSpacing.xs)

            // Search bar + optional Show Hidden toggle (36pt visual capsule inside unclipped 44pt hit height)
            HStack(spacing: OrbitSpacing.xs) {
                HStack(spacing: 0) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.fgMuted)
                        .padding(.leading, 10)
                        .padding(.trailing, 6)
                        .accessibilityHidden(true)

                    TextField(OrbitL10n.tr("Filter files…"), text: $searchQuery)
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .padding(.trailing, searchQuery.isEmpty ? 10 : 0)

                    if !searchQuery.isEmpty {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(palette.fgMuted)
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Clear filter"))
                    }
                }
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.recessed)
                        .padding(.vertical, 4)
                }

                if hiddenFileCount > 0 {
                    Button {
                        OrbitHaptics.trigger(.selection)
                        showHiddenFiles.toggle()
                    } label: {
                        Text(
                            showHiddenFiles
                                ? OrbitL10n.tr("Hide hidden")
                                : OrbitL10n.fmt("+%d hidden", hiddenFileCount)
                        )
                        .font(OrbitTypography.meta(.medium))
                        .monospacedDigit()
                        .foregroundStyle(showHiddenFiles ? palette.primary : palette.fgSecondary)
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .background(
                            showHiddenFiles ? palette.activeRowFill : palette.subtleFill,
                            in: Capsule()
                        )
                        .frame(minWidth: OrbitSpacing.hitTarget, minHeight: OrbitSpacing.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityAddTraits(showHiddenFiles ? .isSelected : [])
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)

            // Minimalist inline `~ / Code / orbit` breadcrumb trail (parity with DirectoryBrowserSheet, H-40)
            if showBreadcrumbs {
                OrbitWorkspaceBreadcrumbTrail(
                    segments: breadcrumbSegments,
                    onSelectDir: { targetDir in
                        OrbitHaptics.trigger(.selection)
                        currentDir = targetDir
                    }
                )
            }

            OrbitHairline()

            if isSearching {
                explorerSearchResultsList(matches: resolvedSearchMatches, dirty: dirty)
            } else {
                explorerDirectoryList(dirty: dirty)
            }
        }
    }

    private func explorerSearchResultsList(matches: [String], dirty: Set<String>) -> some View {
        Group {
            if matches.isEmpty {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.fgMuted)
                        .accessibilityHidden(true)
                    Text(OrbitL10n.tr("No matching files"))
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text(OrbitL10n.fmt("%d matches", matches.count))
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, OrbitSpacing.xs)

                        ForEach(matches, id: \.self) { path in
                            let base = OrbitPathLogic.basename(path)
                            let isDirty = dirty.contains(path)
                            Button {
                                openFileFromExplorer(path: path)
                            } label: {
                                HStack(spacing: OrbitSpacing.sm) {
                                    Image(systemName: OrbitFormatters.semanticFileIcon(for: base))
                                        .font(.system(size: 13.5, weight: .medium))
                                        .foregroundStyle(palette.fgMuted)
                                        .frame(width: 20)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(base)
                                            .font(OrbitTypography.subhead(.medium))
                                            .foregroundStyle(palette.fgPrimary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if path.contains("/") {
                                            Text(Self.parentDirectoryPath(path))
                                                .font(OrbitTypography.code(.regular))
                                                .foregroundStyle(palette.fgMuted)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                    }

                                    Spacer(minLength: OrbitSpacing.xs)

                                    if isDirty {
                                        Circle()
                                            .fill(palette.warning)
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 8)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(
                                isDirty ? "\(path), \(OrbitL10n.tr("Modified"))" : path
                            )

                            OrbitHairline()
                                .padding(.leading, 44)
                        }
                    }
                    .padding(.vertical, OrbitSpacing.xs)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
    }

    private func explorerDirectoryList(dirty: Set<String>) -> some View {
        Group {
            if directoryEntries.isEmpty {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: OrbitSpacing.sm) {
                        Spacer(minLength: 80)
                        Image(systemName: "folder")
                            .font(.system(size: 26))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(
                            workspacePaths.isEmpty
                                ? OrbitL10n.tr("Loading workspace files…")
                                : OrbitL10n.tr("No files in this directory")
                        )
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity)
                }
                .refreshable {
                    await pullRefreshExplorer()
                }
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(directoryEntries) { entry in
                            let isDirty = !entry.isDir && dirty.contains(entry.fullPath)
                            Button {
                                OrbitHaptics.trigger(.selection)
                                if entry.isDir {
                                    currentDir = entry.fullPath
                                } else {
                                    openFileFromExplorer(path: entry.fullPath)
                                }
                            } label: {
                                HStack(spacing: OrbitSpacing.sm + 2) {
                                    Image(
                                        systemName: entry.isDir
                                            ? "folder"
                                            : OrbitFormatters.semanticFileIcon(for: entry.name)
                                    )
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(entry.isDir ? palette.primary : palette.fgSecondary)
                                    .frame(width: 20, alignment: .center)
                                    .accessibilityHidden(true)

                                    Text(entry.name)
                                        .font(entry.isDir ? OrbitTypography.subhead(.medium) : OrbitTypography.subhead(.regular))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    if isDirty {
                                        Circle()
                                            .fill(palette.warning)
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                    }

                                    Spacer(minLength: OrbitSpacing.xs)

                                    if entry.isDir {
                                        Text("\(entry.childFileCount)")
                                            .font(OrbitTypography.code(.regular).monospacedDigit())
                                            .foregroundStyle(palette.fgMuted)
                                            .layoutPriority(1)
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.fgMuted)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, OrbitSpacing.lg)
                                .padding(.vertical, 8)
                                .frame(minHeight: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(
                                entry.isDir
                                    ? "\(entry.name), \(OrbitL10n.tr("Directory")), \(OrbitL10n.fmt("%d files", entry.childFileCount))"
                                    : (isDirty ? "\(entry.name), \(OrbitL10n.tr("Modified"))" : entry.name)
                            )
                            .contextMenu {
                                if isDirty, let onOpenDiff {
                                    Button {
                                        onOpenDiff(entry.fullPath, effectiveHostId, effectiveCwd)
                                    } label: {
                                        Label(OrbitL10n.tr("Open Diff"), systemImage: "arrow.left.arrow.right")
                                    }
                                }
                            }

                            OrbitHairline()
                                .padding(.leading, 46)
                        }
                    }
                    .padding(.vertical, OrbitSpacing.xs)
                }
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await pullRefreshExplorer()
                }
            }
        }
    }

    // MARK: - Pure Read-Only Mobile File Preview (H-38, H-39)

    @ViewBuilder
    private func readOnlyFilePreviewView(path: String) -> some View {
        let file = activeFile
        let isImage = file?.contentKind == "image" || OrbitPathLogic.isPreviewableImagePath(path)
        let isSvg = path.lowercased().hasSuffix(".svg") && (file?.content.contains("<svg") ?? false)
        let isBinary = file?.contentKind == "binary"
        let isMarkdown = !isImage && !isSvg && !isBinary && (
            file?.language.lowercased() == "markdown" || OrbitPathLogic.isMarkdownPath(path)
        )
        let basename = OrbitPathLogic.basename(path)
        let hasParentDir = path.contains("/")
        let isReady = !isLoadingFile && file != nil

        VStack(spacing: 0) {
            // Minimalist read-only file identity header:
            // optional `<` ONLY when drilled down from Files explorer, filename, metadata + deduplicated
            // relative directory subtitle, and Close `×`. Zero edit/copy/wrap/follow/quote/refresh clutter!
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: OrbitSpacing.sm) {
                    if openedFromExplorer {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            openedFromExplorer = false
                            setPreviewPath(nil)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(palette.fgPrimary)
                                .frame(width: 32, height: 32)
                                .background(palette.subtleFill, in: Circle())
                                .frame(width: OrbitSpacing.hitTarget, height: OrbitSpacing.hitTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Back to Files"))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(basename.isEmpty ? path : basename)
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        if isReady, let file {
                            Text(headerMetaBadge(for: file))
                                .font(OrbitTypography.code(.regular).monospacedDigit())
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        } else if hasParentDir || compactTargetHostLabel != nil {
                            let parentDir = Self.parentDirectoryPath(path)
                            HStack(spacing: 5) {
                                if let hostLabel = compactTargetHostLabel {
                                    if let state = targetHost?.connectionState {
                                        Circle()
                                            .fill(palette.connectionColor(state))
                                            .frame(width: 6, height: 6)
                                            .accessibilityHidden(true)
                                    }
                                    Text(hasParentDir ? "\(hostLabel) · \(parentDir)" : hostLabel)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else if hasParentDir {
                                    Text(parentDir)
                                        .font(OrbitTypography.code(.regular))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                    }

                    Spacer(minLength: OrbitSpacing.xs)

                    if let onClose {
                        Button {
                            OrbitHaptics.trigger(.selection)
                            onClose()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.fgSecondary)
                                .frame(width: 32, height: 32)
                                .background(palette.subtleFill, in: Circle())
                                .orbitHitTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(OrbitL10n.tr("Close"))
                    }
                }

                // Deduplicated relative directory & multi-host subtitle shown only alongside metadata badge
                if isReady && (hasParentDir || compactTargetHostLabel != nil) {
                    let parentDir = Self.parentDirectoryPath(path)
                    HStack(spacing: 5) {
                        if let hostLabel = compactTargetHostLabel {
                            if let state = targetHost?.connectionState {
                                Circle()
                                    .fill(palette.connectionColor(state))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }
                            Text(hasParentDir ? "\(hostLabel) · \(parentDir)" : hostLabel)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if hasParentDir {
                            Text(parentDir)
                                .font(OrbitTypography.code(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .padding(.leading, openedFromExplorer ? (OrbitSpacing.hitTarget + OrbitSpacing.sm) : 0)
                }

                // Optional Preview / Source segmented toggle SOLELY for Markdown and SVG (H-38)
                if isReady && (isMarkdown || isSvg) {
                    Picker(
                        OrbitL10n.tr("View Mode"),
                        selection: Binding<PreviewContentMode>(
                            get: {
                                let previewOn = isMarkdown ? showMarkdownPreview : showSvgPreview
                                return previewOn ? .preview : .source
                            },
                            set: { next in
                                OrbitHaptics.trigger(.selection)
                                if isMarkdown {
                                    showMarkdownPreview = (next == .preview)
                                } else {
                                    showSvgPreview = (next == .preview)
                                }
                            }
                        )
                    ) {
                        Text(OrbitL10n.tr("Preview")).tag(PreviewContentMode.preview)
                        Text(OrbitL10n.tr("Source")).tag(PreviewContentMode.source)
                    }
                    .pickerStyle(.segmented)
                    .padding(.top, OrbitSpacing.xs)
                }
            }
            .padding(.horizontal, OrbitSpacing.lg)
            .padding(.top, OrbitSpacing.sm)
            .padding(.bottom, OrbitSpacing.sm)
            .background(palette.canvas)

            OrbitHairline()

            if let file, file.contentKind == "text", file.truncated {
                let reachedCap = loadedByteOffset >= Self.maxChunkedCapBytes
                VStack(alignment: .leading, spacing: OrbitSpacing.xs) {
                    Text(OrbitL10n.fmt(
                        "Loaded bytes 0–%@ of %@",
                        (max(1, loadedByteOffset) - 1).formatted(), file.sizeBytes.formatted()
                    ))
                    .monospacedDigit()
                    .foregroundStyle(palette.fgMuted)
                    if reachedCap {
                        Label(OrbitL10n.tr("Preview limit reached (16 MiB)."), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(palette.warning)
                    }
                    if let error = chunkErrorMessage {
                        HStack {
                            Text(error).foregroundStyle(palette.danger)
                            Spacer()
                            Button {
                                OrbitHaptics.trigger(.selection)
                                Task { await loadNextFileChunk() }
                            } label: {
                                Text(OrbitL10n.tr("Retry"))
                                    .font(OrbitTypography.meta(.semibold))
                                    .foregroundStyle(palette.primary)
                                    .padding(.horizontal, OrbitSpacing.sm)
                                    .orbitHitTarget()
                            }
                            .buttonStyle(.plain)
                            .disabled(isLoadingNextChunk)
                        }
                    }
                    if hasTerminalPreview, let target = activeFocusStartLine, target > codeModel.lineCount {
                        Text(OrbitL10n.fmt("Line %d is outside the loaded preview.", target))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgSecondary)
                    }
                }
                .font(OrbitTypography.meta(.regular))
                .padding(.horizontal, OrbitSpacing.lg)
                .padding(.vertical, OrbitSpacing.xs)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.subtleFill)
            }

            // Main content surface
            if isLoadingFile && file == nil {
                VStack(spacing: OrbitSpacing.sm) {
                    OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                    Text(OrbitL10n.fmt("Loading %@…", basename.isEmpty ? path : basename))
                        .font(OrbitTypography.meta(.regular))
                        .foregroundStyle(palette.fgMuted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let err = fileErrorMessage, file == nil {
                VStack(spacing: OrbitSpacing.sm) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 22))
                        .foregroundStyle(palette.danger)
                    Text(err)
                        .font(OrbitTypography.subhead(.regular))
                        .foregroundStyle(palette.fgSecondary)
                        .multilineTextAlignment(.center)
                    Button {
                        OrbitHaptics.trigger(.selection)
                        triggerFreshOpen(path: path)
                    } label: {
                        Text(OrbitL10n.tr("Retry"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.primary)
                            .padding(.horizontal, OrbitSpacing.md)
                            .orbitHitTarget()
                    }
                    .buttonStyle(.plain)
                }
                .padding(OrbitSpacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let file {
                if file.contentKind == "image" {
                    if let uiImage = decodedPreviewImage {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(spacing: OrbitSpacing.md) {
                                Button {
                                    OrbitHaptics.trigger(.light)
                                    let item = OrbitPromptImageGalleryItem(
                                        index: 0,
                                        path: file.path,
                                        label: basename.isEmpty ? path : basename,
                                        hostId: effectiveHostId,
                                        cwd: effectiveCwd
                                    )
                                    imageGalleryPreview = PromptImageGalleryPresentation(items: [item], initialIndex: 0)
                                } label: {
                                    Image(uiImage: uiImage)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(maxWidth: .infinity)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(palette.hairline, lineWidth: 0.5)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(basename.isEmpty ? path : basename)
                            }
                            .padding(OrbitSpacing.lg)
                        }
                    } else if isDecodingPreviewImage {
                        VStack(spacing: OrbitSpacing.sm) {
                            OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                            Text(OrbitL10n.fmt("Loading %@…", basename.isEmpty ? path : basename))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: OrbitSpacing.sm) {
                            Image(systemName: "photo")
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(palette.fgMuted)
                            Text(OrbitL10n.tr("Image preview unavailable"))
                                .font(OrbitTypography.subhead(.semibold))
                                .foregroundStyle(palette.fgPrimary)
                            Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                                .font(OrbitTypography.meta(.regular))
                                .monospacedDigit()
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(OrbitSpacing.xl)
                    }
                } else if isSvg && showSvgPreview {
                    OrbitFileSvgPreviewCanvas(
                        svg: file.content,
                        isDark: palette.isDark,
                        foregroundHex: Self.resolvedHexString(
                            for: palette.fgPrimary,
                            isDark: palette.isDark,
                            fallback: palette.isDark ? "#F1F2F7" : "#14161D"
                        )
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if file.contentKind == "video" || file.contentKind == "audio" || file.contentKind == "pdf" {
                    let mediaKind: OrbitNativeMediaKind = file.contentKind == "video"
                        ? .video
                        : (file.contentKind == "audio" ? .audio : .pdf)
                    VStack(spacing: OrbitSpacing.md) {
                        Image(systemName: mediaKind == .video ? "play.rectangle.fill" : (mediaKind == .audio ? "waveform" : "doc.richtext"))
                            .font(.system(size: 32, weight: .medium))
                            .foregroundStyle(palette.primary)
                            .accessibilityHidden(true)
                        Text(OrbitPathLogic.basename(file.path))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                        Text(Self.formatBytes(file.sizeBytes))
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                        if let rawStreamUrl = OrbitPromptImageCache.shared.resolvedMediaUrl(hostId: effectiveHostId, cwd: effectiveCwd, path: file.path) {
                            let streamUrl = mediaKind == .video
                                ? OrbitPromptImageCache.loopbackMediaVariantUrl(
                                    rawStreamUrl,
                                    queryItems: [URLQueryItem(name: "stream", value: "preview")]
                                )
                                : rawStreamUrl
                            Button {
                                OrbitHaptics.trigger(.light)
                                nativeMediaPreview = OrbitNativeMediaPresentation(
                                    kind: mediaKind,
                                    hostId: effectiveHostId,
                                    cwd: effectiveCwd,
                                    path: file.path,
                                    title: OrbitPathLogic.basename(file.path),
                                    streamUrl: streamUrl
                                )
                            } label: {
                                Text(mediaKind == .pdf ? OrbitL10n.tr("Open PDF") : OrbitL10n.tr("Play"))
                                    .font(OrbitTypography.subhead(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 20)
                                    .frame(height: 38)
                                    .background(palette.primary, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(OrbitSpacing.xl)
                } else if file.contentKind == "binary" || file.contentKind != "text" {
                    VStack(spacing: OrbitSpacing.sm) {
                        Image(systemName: "doc.zipper")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .accessibilityHidden(true)
                        Text(OrbitL10n.tr("Binary file preview unavailable"))
                            .font(OrbitTypography.subhead(.semibold))
                            .foregroundStyle(palette.fgPrimary)
                        Text("\(OrbitPathLogic.basename(file.path)) · \(Self.formatBytes(file.sizeBytes))")
                            .font(OrbitTypography.meta(.regular))
                            .monospacedDigit()
                            .foregroundStyle(palette.fgMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(OrbitSpacing.xl)
                } else if isMarkdown && showMarkdownPreview {
                    let hasCachedForCurrentGen = cachedMarkdownKey?.generation == loadGeneration
                    let resolvedBlocks: [FfiRichBlock] = (hasCachedForCurrentGen && !cachedMarkdownBlocks.isEmpty)
                        ? cachedMarkdownBlocks
                        : file.markdownBlocks
                    let waitingInitialParse = resolvedBlocks.isEmpty
                        && !file.content.isEmpty
                        && cachedMarkdownKey != activeMarkdownParseKey
                        && (isParsingMarkdown || activeMarkdownParseKey?.needsParse == true)

                    if waitingInitialParse {
                        VStack(spacing: OrbitSpacing.sm) {
                            OrbitSpinnerRingView(color: palette.fgSecondary, size: 18)
                            Text(OrbitL10n.fmt("Loading %@…", basename.isEmpty ? path : basename))
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            VStack(alignment: .leading, spacing: OrbitSpacing.md) {
                                RichMarkdownView(
                                    blocks: resolvedBlocks,
                                    fallbackText: file.content,
                                    workspaceCwd: file.cwd,
                                    rowKey: "\(file.hostId)|\(file.cwd)|\(file.path)",
                                    blockVersion: "\(loadGeneration):\(loadedByteOffset):\(resolvedBlocks.count)",
                                    onOpenFileLink: { target in
                                        let resolved = OrbitPathLogic.resolveWorkspaceFilePath(target.path, rootCwd: file.cwd)
                                        setPreviewPath(resolved, line: target.line, endLine: target.endLine)
                                        triggerFreshOpen(path: resolved, preferSourceForLineTarget: target.line != nil)
                                    }
                                )
                                if canLoadNextChunk && chunkErrorMessage == nil {
                                    Color.clear
                                        .frame(height: 1)
                                        .onAppear {
                                            Task { await loadNextFileChunk() }
                                        }
                                }
                                if isLoadingNextChunk || isParsingMarkdown {
                                    HStack {
                                        Spacer()
                                        OrbitSpinnerRingView(color: palette.fgSecondary, size: 14)
                                        Spacer()
                                    }
                                    .padding(.vertical, OrbitSpacing.sm)
                                }
                            }
                            .padding(.horizontal, OrbitSpacing.lg)
                            .padding(.vertical, OrbitSpacing.md)
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                } else {
                    // Virtualized full-file code viewer: ZERO "Load Full" / "Truncated" buttons!
                    OrbitCodeTableView(
                        model: codeModel,
                        modelVersion: codeModelVersion,
                        path: file.path,
                        language: file.language,
                        targetStartLine: activeFocusStartLine,
                        targetEndLine: activeFocusEndLine ?? activeFocusStartLine,
                        isLoadingNextChunk: isLoadingNextChunk,
                        canLoadNextChunk: canLoadNextChunk && chunkErrorMessage == nil,
                        hasTerminalPreview: hasTerminalPreview,
                        palette: palette,
                        dynamicTypeSize: dynamicTypeSize,
                        onRequestHighlightPage: { pageIdx, codeSlice, generation in
                            Task {
                                await highlightPageOnDemand(
                                    pageIndex: pageIdx,
                                    language: file.language,
                                    codeSlice: codeSlice,
                                    expectedGeneration: generation
                                )
                            }
                        },
                        onRequestNextChunk: {
                            Task {
                                await loadNextFileChunk()
                            }
                        },
                        highlightGeneration: activeHighlightGeneration
                    )
                    .background(palette.code)
                }
            }
        }
    }

    // MARK: - Actions & Scoped Streaming Fetch (H-38, H-39, H-47)

    private func openFileFromExplorer(path: String) {
        OrbitHaptics.trigger(.selection)
        openedFromExplorer = true
        setPreviewPath(path)
        triggerFreshOpen(path: path)
    }

    private func triggerFreshOpen(path: String, preferSourceForLineTarget: Bool = false) {
        requestedTarget = currentTargetIdentity(for: path)
        showMarkdownPreview = !preferSourceForLineTarget
        showSvgPreview = !preferSourceForLineTarget
        openNonce &+= 1
    }

    private func resetPreviewState() {
        pendingLineChunkTask?.cancel()
        pendingLineChunkTask = nil
        loadGeneration &+= 1
        activeHighlightGeneration &+= 1
        activeFile = nil
        loadedTarget = nil
        requestedTarget = nil
        decodedPreviewImage = nil
        isDecodingPreviewImage = false
        cachedMarkdownBlocks = []
        cachedMarkdownKey = nil
        initialMarkdownByteOffset = 0
        isParsingMarkdown = false
        isLoadingFile = false
        fileErrorMessage = nil
        isLoadingNextChunk = false
        loadedByteOffset = 0
        chunkErrorMessage = nil
        chunkBinaryTailLocked = false
        chunkSequenceLocked = false
        etagAutoRetried = false
        codeModel = OrbitVirtualCodeModel()
        codeModelVersion &+= 1
    }

    private func pullRefreshExplorer() async {
        OrbitHaptics.trigger(.selection)
        await refreshExplorerInventory()
    }

    private func refreshExplorerInventory() async {
        if matchesStoreTarget {
            store.refreshWorkspaceFiles()
            return
        }
        guard let scope = store.captureHostScope(hostId: effectiveHostId) else { return }
        let target = currentTargetIdentity(for: "")
        let outcome = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
            core.fetchWorkspaceFiles(hostId: hid, cwd: target.cwd)
            return core.workspaceFiles(hostId: hid, cwd: target.cwd)
        }
        guard !Task.isCancelled, store.isScopeCurrent(scope),
              target == currentTargetIdentity(for: ""), !matchesStoreTarget else { return }
        if case let .success(paths) = outcome {
            scopedInventory = (workspaceScopeKey, paths)
        }
        // The inventory fetch is queued. Read the same host/repo cache again as its reply arrives.
        for _ in 0..<8 {
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            let snapshot = await store.runScopedCoreRpc(hostId: scope.hostId) { core, hid in
                core.workspaceFiles(hostId: hid, cwd: target.cwd)
            }
            guard !Task.isCancelled, store.isScopeCurrent(scope),
                  target == currentTargetIdentity(for: ""), !matchesStoreTarget else { return }
            if case let .success(paths) = snapshot, paths != scopedInventory?.paths {
                scopedInventory = (workspaceScopeKey, paths)
                return
            }
        }
    }

    private func fetchFreshFile(path: String) async {
        guard let scope = store.captureHostScope(hostId: effectiveHostId) else {
            fileErrorMessage = OrbitL10n.tr("No host connected")
            return
        }
        let target = currentTargetIdentity(for: path)

        pendingLineChunkTask?.cancel()
        pendingLineChunkTask = nil
        loadGeneration &+= 1
        activeHighlightGeneration &+= 1
        let expectedGen = loadGeneration

        activeScope = scope
        isLoadingFile = true
        fileErrorMessage = nil
        activeFile = nil
        loadedTarget = nil
        requestedTarget = target
        decodedPreviewImage = nil
        isDecodingPreviewImage = false
        cachedMarkdownBlocks = []
        cachedMarkdownKey = nil
        initialMarkdownByteOffset = 0
        isParsingMarkdown = false
        isLoadingNextChunk = false
        loadedByteOffset = 0
        chunkErrorMessage = nil
        chunkBinaryTailLocked = false
        chunkSequenceLocked = false
        etagAutoRetried = false
        codeModel = OrbitVirtualCodeModel()
        codeModelVersion &+= 1

        let outcome = await store.readWorkspaceFileChunk(
            hostId: scope.hostId,
            cwd: target.cwd,
            path: path,
            offsetBytes: 0,
            maxBytes: Self.chunkSizeBytes,
            expectedEtag: nil
        )

        guard !Task.isCancelled, expectedGen == loadGeneration, store.isScopeCurrent(scope),
              target == currentTargetIdentity(for: path) else {
            return
        }
        isLoadingFile = false

        switch outcome {
        case .stale:
            return
        case let .failure(err):
            fileErrorMessage = err
            return
        case let .success(fetched):
            activeFile = fetched
            loadedTarget = target
            loadedByteOffset = fetched.nextOffsetBytes > 0
                ? fetched.nextOffsetBytes
                : UInt64(fetched.content.utf8.count)
            initialMarkdownByteOffset = loadedByteOffset
            if !fetched.markdownBlocks.isEmpty {
                cachedMarkdownBlocks = fetched.markdownBlocks
                cachedMarkdownKey = MarkdownParseKey(
                    generation: expectedGen,
                    loadedByteOffset: loadedByteOffset,
                    needsParse: false
                )
            }
            if fetched.contentKind == "text" {
                let freshModel = OrbitVirtualCodeModel()
                freshModel.reset(
                    content: fetched.content,
                    initialHighlighted: fetched.highlightedLines
                )
                codeModel = freshModel
                codeModelVersion &+= 1
            } else if fetched.contentKind == "image" {
                isDecodingPreviewImage = true
                let base64 = fetched.content
                let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                    guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else {
                        return nil
                    }
                    return UIImage(data: data)
                }.value
                guard expectedGen == loadGeneration, store.isScopeCurrent(scope) else {
                    return
                }
                decodedPreviewImage = decoded
                isDecodingPreviewImage = false
            }
        }
    }

    private func loadNextFileChunk() async {
        guard canLoadNextChunk,
              let current = activeFile,
              let target = loadedTarget,
              let scope = activeScope,
              store.isScopeCurrent(scope) else {
            return
        }
        let expectedGen = loadGeneration
        let expectedEtag = (current.etag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = loadedByteOffset

        isLoadingNextChunk = true
        defer {
            if expectedGen == loadGeneration {
                isLoadingNextChunk = false
            }
        }

        let outcome = await store.readWorkspaceFileChunk(
            hostId: target.hostId,
            cwd: target.cwd,
            path: target.path,
            offsetBytes: offset,
            maxBytes: min(Self.chunkSizeBytes, Self.maxChunkedCapBytes - offset),
            expectedEtag: expectedEtag
        )

        guard !Task.isCancelled, expectedGen == loadGeneration,
              store.isScopeCurrent(scope),
              target == currentTargetIdentity(for: target.path),
              let latest = activeFile else {
            return
        }

        switch outcome {
        case .stale:
            return
        case let .failure(error):
            chunkErrorMessage = error
        case let .success(chunk):
            chunkErrorMessage = nil
            let merged = OrbitWorkspaceFileChunkMerge.merge(
                current: latest,
                currentLoadedRawBytes: offset,
                chunk: chunk,
                expectedHostId: target.hostId,
                expectedCwd: target.cwd,
                expectedPath: target.path,
                expectedEtag: expectedEtag
            )
            activeFile = merged.mergedView
            loadedByteOffset = merged.nextLoadedRawBytes

            if !merged.ok {
                if merged.etagMismatch && !etagAutoRetried {
                    etagAutoRetried = true
                    triggerFreshOpen(path: target.path)
                } else if merged.binaryTail {
                    chunkBinaryTailLocked = true
                } else {
                    chunkSequenceLocked = true
                }
                return
            }

            if merged.mergedView.contentKind == "text" {
                _ = codeModel.appendChunkContent(chunk.content)
                codeModelVersion &+= 1
            }
        }
    }

    private func highlightPageOnDemand(
        pageIndex: Int,
        language: String,
        codeSlice: String,
        expectedGeneration: UInt64
    ) async {
        let lowerLang = language.lowercased()
        guard lowerLang != "text", lowerLang != "plaintext", !codeSlice.isEmpty else {
            codeModel.markPageHighlighted(pageIndex)
            return
        }
        guard expectedGeneration == activeHighlightGeneration else { return }

        let result = await store.highlightWorkspaceCode(
            language: language,
            code: codeSlice,
            maxLines: UInt32(OrbitVirtualCodeModel.highlightPageLines),
            plainLineNumbers: []
        )

        guard expectedGeneration == activeHighlightGeneration else { return }
        if let result, !result.lines.isEmpty {
            codeModel.applyHighlightedPage(pageIndex: pageIndex, lines: result.lines)
        } else {
            codeModel.markPageHighlighted(pageIndex)
        }
        codeModelVersion &+= 1
    }

    // MARK: - Formatting & Path Helpers

    private func headerMetaBadge(for file: FfiWorkspaceFile) -> String {
        let sizeStr = Self.formatBytes(file.sizeBytes)
        if file.contentKind == "image" {
            let ext = OrbitPathLogic.pathExtension(file.path).uppercased()
            let label = ext.isEmpty ? "IMAGE" : ext
            return "\(label) · \(sizeStr)"
        }
        if file.contentKind != "text" {
            let label = (file.mimeType ?? file.contentKind).uppercased()
            return "\(label) · \(sizeStr)"
        }
        let linesCount = codeModel.lineCount
        if linesCount > 0 {
            return "\(file.language) · \(sizeStr) · \(OrbitL10n.fmt("%d lines", linesCount))"
        }
        return "\(file.language) · \(sizeStr)"
    }

    private static func formatBytes(_ bytes: UInt64) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        }
        if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private static func isHiddenOrNoisePath(_ relPath: String) -> Bool {
        var idx = relPath.startIndex
        let end = relPath.endIndex
        while idx < end {
            while idx < end && relPath[idx] == "/" {
                idx = relPath.index(after: idx)
            }
            guard idx < end else { break }
            let segEnd = relPath[idx...].firstIndex(of: "/") ?? end
            let seg = relPath[idx..<segEnd]

            if isNoiseDir(seg) || seg == ".DS_Store" {
                return true
            }

            // Check whether another non-empty path segment follows (matching `split(separator: "/")`).
            var nextNonSlash = segEnd
            while nextNonSlash < end && relPath[nextNonSlash] == "/" {
                nextNonSlash = relPath.index(after: nextNonSlash)
            }
            // Hide dot-directories (`.git`, `.sqlx`, `.github`), while keeping root dotfiles (`.gitignore`, `.env`) visible
            if nextNonSlash < end && seg.first == "." {
                return true
            }
            idx = nextNonSlash
        }
        return false
    }

    private static func parentDirectoryPath(_ path: String) -> String {
        guard let slashIdx = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slashIdx])
    }

    private static func resolvedHexString(for color: Color, isDark: Bool, fallback: String) -> String {
        let traits = UITraitCollection(userInterfaceStyle: isDark ? .dark : .light)
        let uiColor = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard uiColor.getRed(&r, green: &g, blue: &b, alpha: &a) else {
            return fallback
        }
        let ri = Int((min(max(r, 0), 1) * 255).rounded())
        let gi = Int((min(max(g, 0), 1) * 255).rounded())
        let bi = Int((min(max(b, 0), 1) * 255).rounded())
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}

// MARK: - Reusable Inline Breadcrumb Trail (`~ / Code / orbit`, H-40, I21-10)

struct OrbitBreadcrumbSegment: Identifiable, Equatable {
    let id: String
    let label: String
    /// Relative directory target for interactive segments (`""` = workspace root); `nil` for non-interactive prefix/ellipsis.
    let targetDir: String?
    let isEllipsis: Bool
    let isMutedAncestor: Bool
}

private struct OrbitBreadcrumbViewportWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct OrbitBreadcrumbContentWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct OrbitWorkspaceBreadcrumbTrail: View {
    let segments: [OrbitBreadcrumbSegment]
    let onSelectDir: (String) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var viewportWidth: CGFloat = 0
    @State private var contentWidth: CGFloat = 0

    private var hasHorizontalOverflow: Bool {
        viewportWidth > 0 && contentWidth > viewportWidth + 2
    }

    private var trailingSegmentId: String? {
        segments.last?.id
    }

    static func buildSegments(workspaceCwd: String, relativeDir: String) -> [OrbitBreadcrumbSegment] {
        let compact = OrbitFormatters.compactPath(workspaceCwd)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let relParts = relativeDir
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)

        var prefixSegments: [OrbitBreadcrumbSegment] = []
        let rootSegment: OrbitBreadcrumbSegment

        if compact.isEmpty || compact == "~" {
            rootSegment = OrbitBreadcrumbSegment(
                id: "root:~",
                label: "~",
                targetDir: "",
                isEllipsis: false,
                isMutedAncestor: false
            )
        } else if compact == "/" {
            rootSegment = OrbitBreadcrumbSegment(
                id: "root:/",
                label: "/",
                targetDir: "",
                isEllipsis: false,
                isMutedAncestor: false
            )
        } else if compact.hasPrefix("~/") {
            let subParts = compact.dropFirst(2)
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if let last = subParts.last {
                prefixSegments.append(
                    OrbitBreadcrumbSegment(
                        id: "prefix:~",
                        label: "~",
                        targetDir: nil,
                        isEllipsis: false,
                        isMutedAncestor: true
                    )
                )
                var running = "~"
                for part in subParts.dropLast() {
                    running += "/\(part)"
                    prefixSegments.append(
                        OrbitBreadcrumbSegment(
                            id: "prefix:\(running)",
                            label: part,
                            targetDir: nil,
                            isEllipsis: false,
                            isMutedAncestor: true
                        )
                    )
                }
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(running)/\(last)",
                    label: last,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            } else {
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:~",
                    label: "~",
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            }
        } else if compact.hasPrefix("/") {
            let subParts = compact
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if let last = subParts.last {
                prefixSegments.append(
                    OrbitBreadcrumbSegment(
                        id: "prefix:/",
                        label: "/",
                        targetDir: nil,
                        isEllipsis: false,
                        isMutedAncestor: true
                    )
                )
                var running = ""
                for part in subParts.dropLast() {
                    running += "/\(part)"
                    prefixSegments.append(
                        OrbitBreadcrumbSegment(
                            id: "prefix:\(running)",
                            label: part,
                            targetDir: nil,
                            isEllipsis: false,
                            isMutedAncestor: true
                        )
                    )
                }
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(running)/\(last)",
                    label: last,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            } else {
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:/",
                    label: "/",
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            }
        } else {
            let subParts = compact
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            if let last = subParts.last {
                var running = ""
                for part in subParts.dropLast() {
                    running = running.isEmpty ? part : "\(running)/\(part)"
                    prefixSegments.append(
                        OrbitBreadcrumbSegment(
                            id: "prefix:\(running)",
                            label: part,
                            targetDir: nil,
                            isEllipsis: false,
                            isMutedAncestor: true
                        )
                    )
                }
                let rootKey = running.isEmpty ? last : "\(running)/\(last)"
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(rootKey)",
                    label: last,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            } else {
                rootSegment = OrbitBreadcrumbSegment(
                    id: "root:\(compact)",
                    label: compact,
                    targetDir: "",
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            }
        }

        var relSegments: [OrbitBreadcrumbSegment] = []
        relSegments.reserveCapacity(relParts.count)
        var relRunning = ""
        for part in relParts {
            relRunning = relRunning.isEmpty ? part : "\(relRunning)/\(part)"
            relSegments.append(
                OrbitBreadcrumbSegment(
                    id: "rel:\(relRunning)",
                    label: part,
                    targetDir: relRunning,
                    isEllipsis: false,
                    isMutedAncestor: false
                )
            )
        }

        if relSegments.isEmpty {
            let base = prefixSegments + [rootSegment]
            if base.count > 4, let first = base.first, let secondLast = base.dropLast().last {
                return [
                    first,
                    OrbitBreadcrumbSegment(
                        id: "ellipsis:prefix",
                        label: "…",
                        targetDir: nil,
                        isEllipsis: true,
                        isMutedAncestor: true
                    ),
                    secondLast,
                    rootSegment
                ]
            }
            return base
        }

        let full = prefixSegments + [rootSegment] + relSegments
        if full.count <= 5 {
            return full
        }

        if relSegments.count <= 2 {
            let collapsedPrefix: [OrbitBreadcrumbSegment]
            if prefixSegments.count > 1, let first = prefixSegments.first {
                collapsedPrefix = [
                    first,
                    OrbitBreadcrumbSegment(
                        id: "ellipsis:prefix",
                        label: "…",
                        targetDir: nil,
                        isEllipsis: true,
                        isMutedAncestor: true
                    )
                ]
            } else {
                collapsedPrefix = prefixSegments
            }
            return collapsedPrefix + [rootSegment] + relSegments
        }

        let tail = Array(relSegments.suffix(2))
        return [
            rootSegment,
            OrbitBreadcrumbSegment(
                id: "ellipsis:rel",
                label: "…",
                targetDir: nil,
                isEllipsis: true,
                isMutedAncestor: true
            )
        ] + tail
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(Array(segments.enumerated()), id: \.element.id) { idx, seg in
                        let isLast = idx == segments.count - 1
                        if idx > 0 && segments[idx - 1].label != "/" {
                            Text("/")
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted.opacity(0.55))
                                .accessibilityHidden(true)
                        }

                        if seg.isEllipsis {
                            Text(seg.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .id(seg.id)
                                .accessibilityHidden(true)
                        } else if isLast {
                            Text(seg.label)
                                .font(OrbitTypography.meta(.medium))
                                .foregroundStyle(palette.fgPrimary)
                                .lineLimit(1)
                                .id(seg.id)
                        } else if let targetDir = seg.targetDir {
                            Button {
                                onSelectDir(targetDir)
                            } label: {
                                Text(seg.label)
                                    .font(OrbitTypography.meta(.regular))
                                    .foregroundStyle(palette.fgSecondary)
                                    .lineLimit(1)
                                    .padding(.leading, idx == 0 ? 0 : 2)
                                    .padding(.trailing, 2)
                                    .frame(minHeight: OrbitSpacing.hitTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(seg.id)
                        } else {
                            Text(seg.label)
                                .font(OrbitTypography.meta(.regular))
                                .foregroundStyle(palette.fgMuted)
                                .lineLimit(1)
                                .id(seg.id)
                        }
                    }
                }
                .padding(.horizontal, OrbitSpacing.lg)
                .frame(minHeight: OrbitSpacing.hitTarget)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(key: OrbitBreadcrumbContentWidthKey.self, value: geo.size.width)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onAppear {
                if let targetId = trailingSegmentId {
                    proxy.scrollTo(targetId, anchor: .trailing)
                }
            }
            .onChange(of: trailingSegmentId) { targetId in
                guard let targetId else { return }
                OrbitMotion.withResolvedAnimation(OrbitMotion.ui) {
                    proxy.scrollTo(targetId, anchor: .trailing)
                }
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear.preference(key: OrbitBreadcrumbViewportWidthKey.self, value: geo.size.width)
            }
        }
        .onPreferenceChange(OrbitBreadcrumbViewportWidthKey.self) { next in
            if abs(next - viewportWidth) > 0.5 {
                viewportWidth = next
            }
        }
        .onPreferenceChange(OrbitBreadcrumbContentWidthKey.self) { next in
            if abs(next - contentWidth) > 0.5 {
                contentWidth = next
            }
        }
        .transformPreference(OrbitBreadcrumbViewportWidthKey.self) { $0 = 0 }
        .transformPreference(OrbitBreadcrumbContentWidthKey.self) { $0 = 0 }
        .mask {
            if hasHorizontalOverflow {
                HStack(spacing: 0) {
                    LinearGradient(
                        colors: [Color.black.opacity(0.08), Color.black],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 14)
                    Color.black
                    LinearGradient(
                        colors: [Color.black, Color.black.opacity(0.08)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 16)
                }
            } else {
                Color.black
            }
        }
    }
}

// MARK: - Chunk Merge Validator (Strict Parity with HarmonyOS `mergeWorkspaceFileChunk`)

private enum OrbitWorkspaceFileChunkMerge {
    struct Outcome {
        let ok: Bool
        let etagMismatch: Bool
        let binaryTail: Bool
        let mergedView: FfiWorkspaceFile
        let nextLoadedRawBytes: UInt64
    }

    static func merge(
        current: FfiWorkspaceFile,
        currentLoadedRawBytes: UInt64,
        chunk: FfiWorkspaceFile,
        expectedHostId: String,
        expectedCwd: String,
        expectedPath: String,
        expectedEtag: String
    ) -> Outcome {
        let cleanExpectedEtag = expectedEtag.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanChunkEtag = (chunk.etag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if chunk.etagMismatch {
            return Outcome(
                ok: false,
                etagMismatch: true,
                binaryTail: false,
                mergedView: lockedView(current, loadedRawBytes: currentLoadedRawBytes),
                nextLoadedRawBytes: currentLoadedRawBytes
            )
        }

        let sameTarget = chunk.hostId == expectedHostId
            && chunk.cwd == expectedCwd
            && chunk.path == expectedPath
        let sameEtag = !cleanExpectedEtag.isEmpty && cleanChunkEtag == cleanExpectedEtag
        let isText = chunk.contentKind == "text"
        let totalSourceBytes = chunk.sizeBytes > 0 ? chunk.sizeBytes : current.sizeBytes
        let strictForwardProgress = chunk.offsetBytes == currentLoadedRawBytes
            && chunk.nextOffsetBytes > currentLoadedRawBytes
            && chunk.nextOffsetBytes <= totalSourceBytes

        guard sameTarget && sameEtag && isText && strictForwardProgress else {
            return Outcome(
                ok: false,
                etagMismatch: !sameEtag && !cleanExpectedEtag.isEmpty && !cleanChunkEtag.isEmpty,
                binaryTail: !isText,
                mergedView: lockedView(current, loadedRawBytes: currentLoadedRawBytes),
                nextLoadedRawBytes: currentLoadedRawBytes
            )
        }

        let nextLoadedRawBytes = chunk.nextOffsetBytes
        let isCompleteText = !chunk.truncated && nextLoadedRawBytes == totalSourceBytes
        let merged = FfiWorkspaceFile(
            hostId: current.hostId,
            cwd: current.cwd,
            path: current.path,
            resolvedPath: current.resolvedPath,
            language: current.language,
            contentKind: "text",
            mimeType: current.mimeType,
            content: current.content + chunk.content,
            sizeBytes: totalSourceBytes,
            truncated: !isCompleteText,
            etag: chunk.etag ?? current.etag,
            mtimeUnixMs: chunk.mtimeUnixMs ?? current.mtimeUnixMs,
            writable: false,
            lineEnding: current.lineEnding,
            highlightedLines: current.highlightedLines,
            markdownBlocks: current.markdownBlocks,
            offsetBytes: 0,
            nextOffsetBytes: nextLoadedRawBytes,
            etagMismatch: false,
            highlightTruncated: current.highlightTruncated
        )
        return Outcome(
            ok: true,
            etagMismatch: false,
            binaryTail: false,
            mergedView: merged,
            nextLoadedRawBytes: nextLoadedRawBytes
        )
    }

    private static func lockedView(_ view: FfiWorkspaceFile, loadedRawBytes: UInt64) -> FfiWorkspaceFile {
        FfiWorkspaceFile(
            hostId: view.hostId,
            cwd: view.cwd,
            path: view.path,
            resolvedPath: view.resolvedPath,
            language: view.language,
            contentKind: view.contentKind,
            mimeType: view.mimeType,
            content: view.content,
            sizeBytes: view.sizeBytes,
            truncated: true,
            etag: view.etag,
            mtimeUnixMs: view.mtimeUnixMs,
            writable: false,
            lineEnding: view.lineEnding,
            highlightedLines: view.highlightedLines,
            markdownBlocks: view.markdownBlocks,
            offsetBytes: 0,
            nextOffsetBytes: loadedRawBytes,
            etagMismatch: view.etagMismatch,
            highlightTruncated: view.highlightTruncated
        )
    }
}

// MARK: - Virtual Full-File Code Model (O(newChunk) Appends + 160-Line Highlight Paging, H-39)

private final class OrbitVirtualCodeModel {
    static let highlightPageLines: Int = 160
    static let maxDisplayLineChars: Int = 2048
    static let maxHighlightLineChars: Int = 4096

    private(set) var rawLines: [String] = []
    private(set) var maxLineVisualCells: Int = 40
    private(set) var endedWithNewline: Bool = false
    private(set) var highlightedByIndex: [Int: [FfiHighlightedToken]] = [:]
    private(set) var highlightedPages: Set<Int> = []
    private(set) var inFlightPages: Set<Int> = []
    private(set) var dirtyChunkIndices: Set<Int> = []
    private(set) var structureRevision: UInt64 = 0

    var lineCount: Int { rawLines.count }

    func reset(content: String, initialHighlighted: [FfiHighlightedLine]) {
        let split = Self.splitLines(content)
        rawLines = split.lines
        maxLineVisualCells = split.maxVisualCells
        endedWithNewline = split.endedWithNewline
        highlightedByIndex.removeAll(keepingCapacity: true)
        highlightedPages.removeAll(keepingCapacity: true)
        inFlightPages.removeAll(keepingCapacity: true)
        dirtyChunkIndices.removeAll(keepingCapacity: true)

        if !initialHighlighted.isEmpty && !rawLines.isEmpty {
            var coveredCountsByPage: [Int: Int] = [:]
            for hl in initialHighlighted {
                let idx0 = Int(hl.lineNumber) - 1
                if idx0 >= 0 && idx0 < rawLines.count {
                    highlightedByIndex[idx0] = hl.tokens
                    let pageIdx = idx0 / Self.highlightPageLines
                    coveredCountsByPage[pageIdx, default: 0] += 1
                }
            }
            for (pageIdx, count) in coveredCountsByPage {
                let expected = min(Self.highlightPageLines, rawLines.count - pageIdx * Self.highlightPageLines)
                if expected > 0 && count >= expected {
                    highlightedPages.insert(pageIdx)
                }
            }
        }
        structureRevision &+= 1
    }

    /// Incrementally appends newly streamed chunk bytes in O(newChunk), stitching any split
    /// final line (including CRLF split across chunk boundaries) without re-splitting prior lines.
    @discardableResult
    func appendChunkContent(_ chunkText: String) -> Int {
        guard !chunkText.isEmpty else { return rawLines.count }
        if rawLines.isEmpty {
            reset(content: chunkText, initialHighlighted: [])
            return rawLines.count
        }

        if !endedWithNewline {
            let prevLastIdx = rawLines.count - 1
            let stitchedSlice = rawLines[prevLastIdx] + chunkText
            let tailSplit = Self.splitLines(stitchedSlice)
            guard !tailSplit.lines.isEmpty else { return rawLines.count }

            rawLines[prevLastIdx] = tailSplit.lines[0]
            let lastPage = prevLastIdx / Self.highlightPageLines
            highlightedPages.remove(lastPage)
            inFlightPages.remove(lastPage)
            highlightedByIndex.removeValue(forKey: prevLastIdx)
            dirtyChunkIndices.insert(prevLastIdx / OrbitCodeTableView.Coordinator.chunkSize)

            if tailSplit.lines.count > 1 {
                rawLines.append(contentsOf: tailSplit.lines.dropFirst())
            }
            maxLineVisualCells = max(maxLineVisualCells, tailSplit.maxVisualCells)
            endedWithNewline = tailSplit.endedWithNewline
        } else {
            let tailSplit = Self.splitLines(chunkText)
            rawLines.append(contentsOf: tailSplit.lines)
            maxLineVisualCells = max(maxLineVisualCells, tailSplit.maxVisualCells)
            endedWithNewline = tailSplit.endedWithNewline
        }

        return rawLines.count
    }

    func uncoveredPages(firstLineIdx: Int, lastLineIdx: Int) -> [Int] {
        guard !rawLines.isEmpty else { return [] }
        let clampedStart = max(0, min(rawLines.count - 1, firstLineIdx))
        let clampedEnd = max(clampedStart, min(rawLines.count - 1, lastLineIdx))
        let firstPage = clampedStart / Self.highlightPageLines
        let lastPage = clampedEnd / Self.highlightPageLines
        var pages: [Int] = []
        for p in firstPage...lastPage {
            if !highlightedPages.contains(p) && !inFlightPages.contains(p) {
                pages.append(p)
            }
        }
        return pages
    }

    func markPageInFlight(_ pageIdx: Int) {
        inFlightPages.insert(pageIdx)
    }

    func markPageHighlighted(_ pageIdx: Int) {
        inFlightPages.remove(pageIdx)
        highlightedPages.insert(pageIdx)
    }

    func buildPageCodeSlice(pageIdx: Int) -> String {
        let start = pageIdx * Self.highlightPageLines
        guard start >= 0 && start < rawLines.count else { return "" }
        let end = min(rawLines.count, start + Self.highlightPageLines)
        var parts: [String] = []
        parts.reserveCapacity(end - start)
        for idx in start..<end {
            let raw = rawLines[idx]
            if raw.count > Self.maxHighlightLineChars {
                parts.append(String(raw.prefix(Self.maxDisplayLineChars)) + "…")
            } else {
                parts.append(raw)
            }
        }
        return parts.joined(separator: "\n")
    }

    func applyHighlightedPage(pageIndex: Int, lines: [FfiHighlightedLine]) {
        inFlightPages.remove(pageIndex)
        highlightedPages.insert(pageIndex)
        let start = pageIndex * Self.highlightPageLines
        let chunkSize = OrbitCodeTableView.Coordinator.chunkSize
        for hl in lines {
            let idx0 = start + (Int(hl.lineNumber) - 1)
            guard idx0 >= 0 && idx0 < rawLines.count else { continue }
            highlightedByIndex[idx0] = hl.tokens
            dirtyChunkIndices.insert(idx0 / chunkSize)
        }
    }

    func consumeDirtyChunks() -> Set<Int> {
        let copy = dirtyChunkIndices
        dirtyChunkIndices.removeAll(keepingCapacity: true)
        return copy
    }

    private struct SplitMetrics {
        let lines: [String]
        let maxVisualCells: Int
        let endedWithNewline: Bool
    }

    private static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x1100 && v <= 0x115F)
            || v == 0x2329 || v == 0x232A
            || (v >= 0x2E80 && v <= 0xA4CF && v != 0x303F)
            || (v >= 0xAC00 && v <= 0xD7A3)
            || (v >= 0xF900 && v <= 0xFAFF)
            || (v >= 0xFE10 && v <= 0xFE19)
            || (v >= 0xFE30 && v <= 0xFE6F)
            || (v >= 0xFF00 && v <= 0xFF60)
            || (v >= 0xFFE0 && v <= 0xFFE6)
            || (v >= 0x1F300 && v <= 0x1FAFF)
            || (v >= 0x20000 && v <= 0x3FFFD)
    }

    private static func estimatedVisualCells(_ slice: Substring) -> Int {
        var cells = 0
        var scalarCount = 0
        let maxScalars = maxDisplayLineChars
        for scalar in slice.unicodeScalars {
            if scalarCount >= maxScalars {
                cells += 1 // ellipsis
                break
            }
            scalarCount += 1
            if scalar.value == 0x09 {
                let step = 4 - (cells % 4)
                cells += step
            } else if scalar.value < 0x80 {
                cells += 1
            } else if isWideScalar(scalar) {
                cells += 2
            } else {
                cells += 1
            }
        }
        return cells
    }

    private static func splitLines(_ content: String) -> SplitMetrics {
        guard !content.isEmpty else {
            return SplitMetrics(lines: [], maxVisualCells: 40, endedWithNewline: false)
        }
        var lines: [String] = []
        var maxCells = 40
        var lineStart = content.startIndex
        var idx = content.startIndex
        var endedWithLF = false

        while idx < content.endIndex {
            if content[idx] == "\n" {
                var lineEnd = idx
                if lineEnd > lineStart {
                    let prev = content.index(before: lineEnd)
                    if content[prev] == "\r" {
                        lineEnd = prev
                    }
                }
                let sub = content[lineStart..<lineEnd]
                let cells = estimatedVisualCells(sub)
                if cells > maxCells {
                    maxCells = cells
                }
                lines.append(String(sub))
                lineStart = content.index(after: idx)
                endedWithLF = (lineStart == content.endIndex)
            }
            idx = content.index(after: idx)
        }

        if lineStart < content.endIndex {
            let sub = content[lineStart..<content.endIndex]
            let cells = estimatedVisualCells(sub)
            if cells > maxCells {
                maxCells = cells
            }
            lines.append(String(sub))
            endedWithLF = false
        }

        return SplitMetrics(lines: lines, maxVisualCells: maxCells, endedWithNewline: endedWithLF)
    }
}

// MARK: - Horizontal-Aware Scroll Container Preventing Sheet Top-Edge Dismiss Trap (H-35, H-39, I21-05)

private final class OrbitHorizontalCodeScrollView: UIScrollView {
    let tableView: UITableView
    var onHorizontalOffsetChanged: ((CGFloat) -> Void)?
    private var desiredContentWidth: CGFloat = 340
    private var lastReportedOffsetX: CGFloat = .nan

    override init(frame: CGRect) {
        self.tableView = UITableView(frame: .zero, style: .plain)
        super.init(frame: frame)

        backgroundColor = .clear
        showsHorizontalScrollIndicator = true
        showsVerticalScrollIndicator = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        isDirectionalLockEnabled = true
        contentInsetAdjustmentBehavior = .never

        tableView.separatorStyle = .none
        tableView.backgroundColor = .clear
        tableView.showsVerticalScrollIndicator = true
        tableView.showsHorizontalScrollIndicator = false
        tableView.keyboardDismissMode = .interactive
        tableView.isDirectionalLockEnabled = true
        tableView.contentInset = UIEdgeInsets(top: 6, left: 0, bottom: 24, right: 0)

        addSubview(tableView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateDesiredContentWidth(_ width: CGFloat) {
        let clamped = max(bounds.width, width)
        if abs(desiredContentWidth - clamped) >= 4 || abs(contentSize.width - clamped) >= 4 {
            desiredContentWidth = clamped
            setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let viewportW = max(1, bounds.width)
        let viewportH = max(1, bounds.height)
        let targetW = max(viewportW, desiredContentWidth)
        if abs(contentSize.width - targetW) >= 0.5 || abs(contentSize.height - viewportH) >= 0.5 {
            contentSize = CGSize(width: targetW, height: viewportH)
        }
        // Keep `tableView` sized strictly to viewport width and anchored to `bounds.origin.x` so:
        // (1) the vertical scrollbar stays pinned to the visible viewport right edge, and
        // (2) CoreGraphics cell layers stay O(viewportW) even for 2048-char wide CJK lines.
        let desiredTableFrame = CGRect(x: bounds.origin.x, y: 0, width: viewportW, height: viewportH)
        if abs(tableView.frame.origin.x - desiredTableFrame.origin.x) >= 0.25
            || abs(tableView.frame.width - desiredTableFrame.width) >= 0.5
            || abs(tableView.frame.height - desiredTableFrame.height) >= 0.5 {
            tableView.frame = desiredTableFrame
        }
        if !lastReportedOffsetX.isFinite || abs(lastReportedOffsetX - bounds.origin.x) >= 0.25 {
            lastReportedOffsetX = bounds.origin.x
            onHorizontalOffsetChanged?(bounds.origin.x)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Allow UISheetPresentationController to hand off top-edge downward drags smoothly (H-35)
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController, let sheet = vc.sheetPresentationController {
                sheet.prefersScrollingExpandsWhenScrolledToEdge = false
                break
            }
            responder = current.next
        }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === panGestureRecognizer, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let velocity = pan.velocity(in: self)
            // Reject predominantly vertical drags so UITableView & presenting sheet handle them exclusively (H-35)
            if abs(velocity.y) >= abs(velocity.x) {
                return false
            }
            // Skip horizontal pan if content fits entirely inside viewport width
            if contentSize.width <= bounds.width + 1 {
                return false
            }
            // Release forward swipes at the exact leading edge so parent drawer/back gestures engage cleanly (Parity-2)
            let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
            let maxOffsetX = max(0, contentSize.width - bounds.width)
            let leadingOffset = Double(isRTL ? max(0, maxOffsetX - contentOffset.x) : max(0, contentOffset.x))
            let forwardVx = isRTL ? -velocity.x : velocity.x
            if leadingOffset <= OrbitDrawerGestureArbitration.leftEdgeEpsilon && forwardVx > 0 {
                return false
            }
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

// MARK: - Virtualized Full-File Code UITableView (Zero "Load Full", Monospaced Gutter, On-Demand Syntect)

private struct OrbitCodeTableView: UIViewRepresentable {
    let model: OrbitVirtualCodeModel
    let modelVersion: UInt64
    let path: String
    let language: String
    let targetStartLine: Int?
    let targetEndLine: Int?
    let isLoadingNextChunk: Bool
    let canLoadNextChunk: Bool
    let hasTerminalPreview: Bool
    let palette: OrbitPalette
    let dynamicTypeSize: DynamicTypeSize
    let onRequestHighlightPage: (Int, String, UInt64) -> Void
    let onRequestNextChunk: () -> Void
    let highlightGeneration: UInt64

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> OrbitHorizontalCodeScrollView {
        let container = OrbitHorizontalCodeScrollView(frame: .zero)
        let table = container.tableView
        let metrics = Coordinator.makeFontMetrics(for: dynamicTypeSize)
        table.estimatedRowHeight = CGFloat(Coordinator.chunkSize) * metrics.lineHeight
        table.rowHeight = UITableView.automaticDimension
        table.register(CodeChunkCell.self, forCellReuseIdentifier: CodeChunkCell.reuseId)
        table.register(ChunkLoadingSpinnerCell.self, forCellReuseIdentifier: ChunkLoadingSpinnerCell.reuseId)
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        container.onHorizontalOffsetChanged = { [weak coordinator = context.coordinator, weak table] offsetX in
            coordinator?.currentHorizontalOffset = offsetX
            guard let table else { return }
            for cell in table.visibleCells {
                if let codeCell = cell as? CodeChunkCell {
                    codeCell.setHorizontalOffset(offsetX)
                }
            }
        }

        context.coordinator.attachedContainer = container
        context.coordinator.syncIfNeeded(container: container, parent: self)
        return container
    }

    func updateUIView(_ uiView: OrbitHorizontalCodeScrollView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.syncIfNeeded(container: uiView, parent: self)
    }

    static func dismantleUIView(_ uiView: OrbitHorizontalCodeScrollView, coordinator: Coordinator) {
        uiView.onHorizontalOffsetChanged = nil
        uiView.tableView.dataSource = nil
        uiView.tableView.delegate = nil
        coordinator.tearDown()
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        static let chunkSize = 50
        static let leadingPadding: CGFloat = 10.0
        static let gutterToCodeGap: CGFloat = 12.0
        static let trailingPadding: CGFloat = 32.0
        static let maxReachableContentWidth: CGFloat = 36_000.0

        struct CodeFontMetrics: Equatable {
            let codePointSize: CGFloat
            let gutterPointSize: CGFloat
            let codeGlyphAdvance: CGFloat
            let gutterDigitAdvance: CGFloat
            let lineHeight: CGFloat
            let baselineOffset: CGFloat
            let codeRegularFont: UIFont
            let codeBoldFont: UIFont
            let codeItalicFont: UIFont
            let codeBoldItalicFont: UIFont
            let gutterFont: UIFont

            static func == (lhs: CodeFontMetrics, rhs: CodeFontMetrics) -> Bool {
                lhs.codePointSize == rhs.codePointSize && lhs.gutterPointSize == rhs.gutterPointSize
            }
        }

        var parent: OrbitCodeTableView
        weak var attachedContainer: OrbitHorizontalCodeScrollView?
        var currentHorizontalOffset: CGFloat = 0

        private var lastPath: String = ""
        private var lastStructureRevision: UInt64 = 0
        private var lastRenderedLineCount: Int = 0
        private var lastRenderedChunkCount: Int = 0
        private var lastPalette: OrbitPalette? = nil
        private var lastFontMetrics: CodeFontMetrics
        private var lastTargetStart: Int? = nil
        private var lastTargetEnd: Int? = nil
        private var lastLoadingSpinnerVisible: Bool = false
        private var lastGutterDigits: Int = 4
        private var measuredMaxCodeWidth: CGFloat = 0
        private var pendingWidthSyncScheduled = false
        private var highlightDebounceWorkItem: DispatchWorkItem? = nil
        private var inkColorCache: [String: UIColor] = [:]

        private let unwrappedChunkCache = NSCache<NSNumber, UnwrappedChunkData>()

        init(parent: OrbitCodeTableView) {
            self.parent = parent
            self.lastFontMetrics = Self.makeFontMetrics(for: parent.dynamicTypeSize)
            super.init()
            unwrappedChunkCache.countLimit = 96
        }

        deinit {
            highlightDebounceWorkItem?.cancel()
        }

        func tearDown() {
            highlightDebounceWorkItem?.cancel()
            highlightDebounceWorkItem = nil
            unwrappedChunkCache.removeAllObjects()
            inkColorCache.removeAll()
        }

        static func makeFontMetrics(for dynamicTypeSize: DynamicTypeSize) -> CodeFontMetrics {
            let category: UIContentSizeCategory = {
                switch dynamicTypeSize {
                case .xSmall: return .extraSmall
                case .small: return .small
                case .medium: return .medium
                case .large: return .large
                case .xLarge: return .extraLarge
                case .xxLarge: return .extraExtraLarge
                case .xxxLarge: return .extraExtraExtraLarge
                case .accessibility1: return .accessibilityMedium
                case .accessibility2: return .accessibilityLarge
                case .accessibility3: return .accessibilityExtraLarge
                case .accessibility4: return .accessibilityExtraExtraLarge
                case .accessibility5: return .accessibilityExtraExtraExtraLarge
                @unknown default: return .large
                }
            }()
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let uiMetrics = UIFontMetrics(forTextStyle: .footnote)
            let rawCode = uiMetrics.scaledValue(for: 12.0, compatibleWith: traits)
            let codePointSize = max(10.0, min(19.0, (rawCode * 2.0).rounded() / 2.0))
            let gutterPointSize = max(10.0, min(18.0, codePointSize))

            let codeRegular = UIFont.monospacedSystemFont(ofSize: codePointSize, weight: .regular)
            let codeBold = UIFont.monospacedSystemFont(ofSize: codePointSize, weight: .semibold)
            let codeItalic: UIFont = {
                if let desc = codeRegular.fontDescriptor.withSymbolicTraits(.traitItalic) {
                    return UIFont(descriptor: desc, size: codePointSize)
                }
                return codeRegular
            }()
            let codeBoldItalic: UIFont = {
                if let desc = codeBold.fontDescriptor.withSymbolicTraits([.traitItalic, .traitBold]) {
                    return UIFont(descriptor: desc, size: codePointSize)
                }
                return codeBold
            }()
            // Strict monospaced font for line-number gutter so right-aligned column never drifts (I21-04)
            let gutterFont = UIFont.monospacedSystemFont(ofSize: gutterPointSize, weight: .regular)

            let codeAdvance = max(6.0, ("M" as NSString).size(withAttributes: [.font: codeRegular]).width)
            let gutterAdvance = max(6.0, ("8" as NSString).size(withAttributes: [.font: gutterFont]).width)
            let glyphSpan = codeRegular.ascender - codeRegular.descender
            let lineHeight = max(18.0, ceil(glyphSpan + codeRegular.leading) + 4.0)
            let baselineOffset = floor((lineHeight - glyphSpan) * 0.5 + codeRegular.ascender)

            return CodeFontMetrics(
                codePointSize: codePointSize,
                gutterPointSize: gutterPointSize,
                codeGlyphAdvance: codeAdvance,
                gutterDigitAdvance: gutterAdvance,
                lineHeight: lineHeight,
                baselineOffset: baselineOffset,
                codeRegularFont: codeRegular,
                codeBoldFont: codeBold,
                codeItalicFont: codeItalic,
                codeBoldItalicFont: codeBoldItalic,
                gutterFont: gutterFont
            )
        }

        private var totalCodeRows: Int {
            parent.model.lineCount
        }

        private var totalChunks: Int {
            let count = totalCodeRows
            return count == 0 ? 0 : (count + Self.chunkSize - 1) / Self.chunkSize
        }

        private var gutterDigits: Int {
            max(4, String(max(1, totalCodeRows)).count)
        }

        private var gutterColumnWidth: CGFloat {
            ceil(CGFloat(gutterDigits) * lastFontMetrics.gutterDigitAdvance)
        }

        private var computedContentWidth: CGFloat {
            let estimatedCodeWidth = CGFloat(parent.model.maxLineVisualCells) * lastFontMetrics.codeGlyphAdvance
            let codeWidth = max(estimatedCodeWidth, measuredMaxCodeWidth)
            let total = Self.leadingPadding + gutterColumnWidth + Self.gutterToCodeGap + codeWidth + Self.trailingPadding
            return min(Self.maxReachableContentWidth, total)
        }

        private func scheduleWidthSyncIfNeeded() {
            guard !pendingWidthSyncScheduled else { return }
            pendingWidthSyncScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingWidthSyncScheduled = false
                self.attachedContainer?.updateDesiredContentWidth(self.computedContentWidth)
            }
        }

        func syncIfNeeded(container: OrbitHorizontalCodeScrollView, parent: OrbitCodeTableView) {
            let tableView = container.tableView
            let nextMetrics = Self.makeFontMetrics(for: parent.dynamicTypeSize)
            let metricsChanged = nextMetrics != lastFontMetrics
            let paletteChanged = lastPalette != parent.palette
            let pathChanged = lastPath != parent.path
            let revisionChanged = lastStructureRevision != parent.model.structureRevision
            let currentGutterDigits = gutterDigits
            let structureChanged = pathChanged
                || revisionChanged
                || paletteChanged
                || metricsChanged
                || lastGutterDigits != currentGutterDigits

            if metricsChanged {
                lastFontMetrics = nextMetrics
                tableView.estimatedRowHeight = CGFloat(Self.chunkSize) * nextMetrics.lineHeight
            }
            if pathChanged || revisionChanged || metricsChanged {
                measuredMaxCodeWidth = 0
            }
            if paletteChanged {
                inkColorCache.removeAll(keepingCapacity: true)
            }

            container.updateDesiredContentWidth(computedContentWidth)

            let targetChanged = lastTargetStart != parent.targetStartLine
                || lastTargetEnd != parent.targetEndLine

            let currentLineCount = totalCodeRows
            let currentChunkCount = totalChunks
            let spinnerVisible = parent.isLoadingNextChunk

            if structureChanged {
                unwrappedChunkCache.removeAllObjects()
                _ = parent.model.consumeDirtyChunks()
                lastPath = parent.path
                lastStructureRevision = parent.model.structureRevision
                lastPalette = parent.palette
                lastGutterDigits = currentGutterDigits
                lastRenderedLineCount = currentLineCount
                lastRenderedChunkCount = currentChunkCount
                lastLoadingSpinnerVisible = spinnerVisible
                // Always reset tracked jump target on fresh load/revision so same-path re-opens scroll to `#L`.
                if pathChanged || revisionChanged {
                    lastTargetStart = nil
                    lastTargetEnd = nil
                    currentHorizontalOffset = 0
                    if abs(container.contentOffset.x) > 0.5 {
                        container.setContentOffset(CGPoint(x: 0, y: container.contentOffset.y), animated: false)
                    }
                }
                tableView.reloadData()

                // Highlight initial visible window immediately if daemon didn't cover it
                if currentLineCount > 0 {
                    scheduleHighlightForRange(
                        firstLineIdx: 0,
                        lastLineIdx: min(currentLineCount - 1, OrbitVirtualCodeModel.highlightPageLines - 1),
                        immediate: true
                    )
                }
            } else {
                // Handle incremental >2 MiB chunk append WITHOUT resetting scroll position!
                let dirtyChunks = parent.model.consumeDirtyChunks()
                for cIdx in dirtyChunks {
                    unwrappedChunkCache.removeObject(forKey: NSNumber(value: cIdx))
                }

                if currentChunkCount > lastRenderedChunkCount || spinnerVisible != lastLoadingSpinnerVisible {
                    // Refresh modified tail chunk + insert appended rows smoothly without jumping
                    if lastRenderedChunkCount > 0 {
                        unwrappedChunkCache.removeObject(forKey: NSNumber(value: lastRenderedChunkCount - 1))
                    }
                    let savedOffset = tableView.contentOffset
                    UIView.performWithoutAnimation {
                        tableView.reloadData()
                        tableView.layoutIfNeeded()
                        tableView.setContentOffset(savedOffset, animated: false)
                    }
                    lastRenderedLineCount = currentLineCount
                    lastRenderedChunkCount = currentChunkCount
                    lastLoadingSpinnerVisible = spinnerVisible
                } else if targetChanged {
                    unwrappedChunkCache.removeAllObjects()
                    reconfigureVisibleCells(in: tableView)
                } else if !dirtyChunks.isEmpty {
                    // In-place syntax highlight upgrade with ZERO reloadData and ZERO scroll jump!
                    reconfigureVisibleCells(in: tableView, onlyChunks: dirtyChunks)
                }
            }

            if let target = parent.targetStartLine, target >= 1 {
                if totalChunks > 0 && totalCodeRows > 0
                    && (target <= totalCodeRows || parent.hasTerminalPreview)
                    && (target != lastTargetStart || parent.targetEndLine != lastTargetEnd) {
                    let lineIndex = min(max(0, target - 1), max(0, totalCodeRows - 1))
                    let chunkIdx = lineIndex / Self.chunkSize
                    if chunkIdx >= 0 && chunkIdx < totalChunks {
                        // Highlight landing window around `#L` immediately so jumped lines render colored right away
                        scheduleHighlightForRange(
                            firstLineIdx: max(0, lineIndex - 40),
                            lastLineIdx: min(max(0, totalCodeRows - 1), lineIndex + 80),
                            immediate: true
                        )
                        let expectedPath = parent.path
                        let expectedStructureRev = parent.model.structureRevision
                        let expectedEnd = parent.targetEndLine
                        let targetLineY = CGFloat(lineIndex) * lastFontMetrics.lineHeight
                        lastTargetStart = target
                        lastTargetEnd = parent.targetEndLine
                        DispatchQueue.main.async { [weak self, weak tableView] in
                            guard let self,
                                  let tableView,
                                  self.lastPath == expectedPath,
                                  self.lastStructureRevision == expectedStructureRev,
                                  self.lastTargetStart == target, self.lastTargetEnd == expectedEnd,
                                  tableView.numberOfSections > 0,
                                  chunkIdx >= 0,
                                  chunkIdx < tableView.numberOfRows(inSection: 0) else { return }
                            tableView.scrollToRow(at: IndexPath(row: chunkIdx, section: 0), at: .middle, animated: false)
                            tableView.layoutIfNeeded()
                            let viewportHeight = tableView.bounds.height
                            let maxOffsetY = max(0, tableView.contentSize.height - viewportHeight)
                            if viewportHeight > 0 && tableView.contentSize.height > 0 {
                                let desiredY = min(max(0, targetLineY - viewportHeight * 0.35), maxOffsetY)
                                tableView.setContentOffset(
                                    CGPoint(x: tableView.contentOffset.x, y: desiredY),
                                    animated: false
                                )
                            }
                        }
                    }
                }
            } else {
                lastTargetStart = nil
                lastTargetEnd = nil
            }
        }

        private func reconfigureVisibleCells(in tableView: UITableView, onlyChunks: Set<Int>? = nil) {
            for indexPath in tableView.indexPathsForVisibleRows ?? [] {
                guard indexPath.row < totalChunks else { continue }
                if let onlyChunks, !onlyChunks.contains(indexPath.row) {
                    continue
                }
                if let cell = tableView.cellForRow(at: indexPath) as? CodeChunkCell {
                    let data = unwrappedChunk(chunkIndex: indexPath.row)
                    cell.configure(data: data, horizontalOffset: currentHorizontalOffset)
                }
            }
        }

        // MARK: - UITableViewDataSource / Delegate

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            totalChunks + (parent.isLoadingNextChunk ? 1 : 0)
        }

        func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
            if indexPath.row >= totalChunks {
                return 36
            }
            let startIdx = indexPath.row * Self.chunkSize
            let endIdx = min(totalCodeRows, startIdx + Self.chunkSize)
            let linesInChunk = max(1, endIdx - startIdx)
            return CGFloat(linesInChunk) * lastFontMetrics.lineHeight
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            if indexPath.row >= totalChunks {
                guard let spinnerCell = tableView.dequeueReusableCell(
                    withIdentifier: ChunkLoadingSpinnerCell.reuseId,
                    for: indexPath
                ) as? ChunkLoadingSpinnerCell else {
                    return UITableViewCell()
                }
                spinnerCell.configure(tintColor: UIColor(parent.palette.fgMuted))
                return spinnerCell
            }
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: CodeChunkCell.reuseId,
                for: indexPath
            ) as? CodeChunkCell else {
                return UITableViewCell()
            }
            let data = unwrappedChunk(chunkIndex: indexPath.row)
            cell.configure(data: data, horizontalOffset: currentHorizontalOffset)
            return cell
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            guard indexPath.row < totalChunks else { return }
            let startLineIdx = indexPath.row * Self.chunkSize
            let endLineIdx = min(max(0, totalCodeRows - 1), startLineIdx + Self.chunkSize - 1)
            scheduleHighlightForRange(
                firstLineIdx: max(0, startLineIdx - 40),
                lastLineIdx: min(max(0, totalCodeRows - 1), endLineIdx + 80),
                immediate: false
            )
            if parent.canLoadNextChunk && endLineIdx >= max(0, totalCodeRows - 80) {
                parent.onRequestNextChunk()
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let tableView = scrollView as? UITableView,
                  let visible = tableView.indexPathsForVisibleRows,
                  let firstRow = visible.first?.row,
                  let lastRow = visible.last?.row,
                  totalCodeRows > 0 else {
                return
            }
            let firstLineIdx = min(totalCodeRows - 1, firstRow * Self.chunkSize)
            let lastLineIdx = min(totalCodeRows - 1, (lastRow + 1) * Self.chunkSize - 1)
            scheduleHighlightForRange(
                firstLineIdx: max(0, firstLineIdx - 40),
                lastLineIdx: min(totalCodeRows - 1, lastLineIdx + 80),
                immediate: false
            )
            if parent.canLoadNextChunk && lastLineIdx >= max(0, totalCodeRows - 80) {
                parent.onRequestNextChunk()
            }
        }

        private func scheduleHighlightForRange(firstLineIdx: Int, lastLineIdx: Int, immediate: Bool) {
            let lowerLang = parent.language.lowercased()
            guard lowerLang != "text", lowerLang != "plaintext", totalCodeRows > 0 else { return }

            let uncovered = parent.model.uncoveredPages(firstLineIdx: firstLineIdx, lastLineIdx: lastLineIdx)
            guard !uncovered.isEmpty else { return }

            highlightDebounceWorkItem?.cancel()
            let generation = parent.highlightGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.parent.highlightGeneration == generation else { return }
                let stillUncovered = self.parent.model.uncoveredPages(
                    firstLineIdx: firstLineIdx,
                    lastLineIdx: lastLineIdx
                )
                for pageIdx in stillUncovered.prefix(2) {
                    let slice = self.parent.model.buildPageCodeSlice(pageIdx: pageIdx)
                    if slice.isEmpty {
                        self.parent.model.markPageHighlighted(pageIdx)
                        continue
                    }
                    self.parent.model.markPageInFlight(pageIdx)
                    self.parent.onRequestHighlightPage(pageIdx, slice, generation)
                }
            }
            highlightDebounceWorkItem = work
            if immediate {
                DispatchQueue.main.async(execute: work)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)
            }
        }

        // MARK: - Chunk Rendering (Fixed-Width Monospaced Gutter + Cached CTLine + WCAG Contrast)

        private func unwrappedChunk(chunkIndex: Int) -> UnwrappedChunkData {
            let key = NSNumber(value: chunkIndex)
            if let hit = unwrappedChunkCache.object(forKey: key) {
                return hit
            }

            let startIdx = chunkIndex * Self.chunkSize
            let endIdx = min(totalCodeRows, startIdx + Self.chunkSize)
            let metrics = lastFontMetrics
            let primaryInk = UIColor(parent.palette.fgPrimary)
            let secondaryInk = UIColor(parent.palette.fgSecondary)
            let mutedInk = UIColor(parent.palette.fgMuted)
            let primaryAccentInk = UIColor(parent.palette.primary)
            let hairlineColor = UIColor(parent.palette.hairline)
            let targetBgColor = UIColor(parent.palette.primary.opacity(0.14))
            let isDark = parent.palette.isDark
            let gutterColW = gutterColumnWidth

            var lines: [UnwrappedCodeLine] = []
            lines.reserveCapacity(max(0, endIdx - startIdx))
            var firstLineNo = 0
            var lastLineNo = 0
            var chunkMaxCodeW: CGFloat = 0

            for row in startIdx..<endIdx {
                let lineNo = row + 1
                if row == startIdx { firstLineNo = lineNo }
                lastLineNo = lineNo

                let isTarget: Bool = {
                    guard let start = parent.targetStartLine, start >= 1 else { return false }
                    let end = max(start, parent.targetEndLine ?? start)
                    return lineNo >= start && lineNo <= end
                }()
                let rowBgColor: UIColor? = isTarget ? targetBgColor : nil

                let gutterAttr = NSAttributedString(
                    string: String(lineNo),
                    attributes: [
                        .font: metrics.gutterFont,
                        .foregroundColor: isTarget ? primaryAccentInk : mutedInk
                    ]
                )
                let gutterCTLine = CTLineCreateWithAttributedString(gutterAttr)
                let gutterTextW = CGFloat(CTLineGetTypographicBounds(gutterCTLine, nil, nil, nil))

                let codeAttr = NSMutableAttributedString()
                if let tokens = parent.model.highlightedByIndex[row], !tokens.isEmpty {
                    var remainingChars = OrbitVirtualCodeModel.maxDisplayLineChars
                    var truncated = false
                    for tok in tokens {
                        guard remainingChars > 0 else {
                            truncated = true
                            break
                        }
                        let preferredHex: String
                        if !isDark, let lightHex = tok.lightFgHex, !lightHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            preferredHex = lightHex
                        } else {
                            preferredHex = tok.fgHex
                        }
                        let color = cachedReadableInkColor(
                            hex: preferredHex,
                            isDark: isDark,
                            primaryFallback: primaryInk,
                            secondaryFallback: secondaryInk
                        )
                        let font: UIFont
                        if tok.bold && tok.italic {
                            font = metrics.codeBoldItalicFont
                        } else if tok.bold {
                            font = metrics.codeBoldFont
                        } else if tok.italic {
                            font = metrics.codeItalicFont
                        } else {
                            font = metrics.codeRegularFont
                        }
                        let tokCount = tok.text.count
                        if tokCount <= remainingChars {
                            codeAttr.append(NSAttributedString(string: tok.text, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                            remainingChars -= tokCount
                        } else {
                            let clipped = String(tok.text.prefix(remainingChars))
                            codeAttr.append(NSAttributedString(string: clipped, attributes: [
                                .font: font,
                                .foregroundColor: color
                            ]))
                            remainingChars = 0
                            truncated = true
                            break
                        }
                    }
                    if truncated {
                        codeAttr.append(NSAttributedString(string: "…", attributes: [
                            .font: metrics.codeRegularFont,
                            .foregroundColor: mutedInk
                        ]))
                    }
                    if codeAttr.length == 0 {
                        codeAttr.append(NSAttributedString(string: " ", attributes: [
                            .font: metrics.codeRegularFont,
                            .foregroundColor: primaryInk
                        ]))
                    }
                } else {
                    let raw = parent.model.rawLines[row]
                    let display = raw.count > OrbitVirtualCodeModel.maxDisplayLineChars
                        ? String(raw.prefix(OrbitVirtualCodeModel.maxDisplayLineChars)) + "…"
                        : raw
                    codeAttr.append(NSAttributedString(string: display.isEmpty ? " " : display, attributes: [
                        .font: metrics.codeRegularFont,
                        .foregroundColor: primaryInk
                    ]))
                }

                let codeCTLine = CTLineCreateWithAttributedString(codeAttr)
                let codeTextW = CGFloat(CTLineGetTypographicBounds(codeCTLine, nil, nil, nil))
                if codeTextW > chunkMaxCodeW {
                    chunkMaxCodeW = codeTextW
                }

                lines.append(
                    UnwrappedCodeLine(
                        gutterLine: gutterCTLine,
                        gutterTextWidth: gutterTextW,
                        codeLine: codeCTLine,
                        backgroundColor: rowBgColor
                    )
                )
            }

            if chunkMaxCodeW > measuredMaxCodeWidth + 2 {
                measuredMaxCodeWidth = chunkMaxCodeW
                scheduleWidthSyncIfNeeded()
            }

            let data = UnwrappedChunkData(
                lines: lines,
                lineHeight: metrics.lineHeight,
                baselineOffset: metrics.baselineOffset,
                leadingPadding: Self.leadingPadding,
                gutterColumnWidth: gutterColW,
                gutterToCodeGap: Self.gutterToCodeGap,
                gutterHairlineColor: hairlineColor,
                accessibilityLabel: OrbitL10n.fmt("Lines %d to %d", firstLineNo, lastLineNo)
            )
            unwrappedChunkCache.setObject(data, forKey: key)
            return data
        }

        private func cachedReadableInkColor(
            hex: String,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            if let hit = inkColorCache[hex] {
                return hit
            }
            let resolved = Self.readableInkColor(
                hex: hex,
                isDark: isDark,
                primaryFallback: primaryFallback,
                secondaryFallback: secondaryFallback
            )
            if inkColorCache.count >= 256 {
                inkColorCache.removeAll(keepingCapacity: true)
            }
            inkColorCache[hex] = resolved
            return resolved
        }

        private static func linearizeSRGB(_ channel: CGFloat) -> CGFloat {
            if channel <= 0.04045 {
                return channel / 12.92
            }
            let base = Double((channel + 0.055) / 1.055)
            return CGFloat(pow(base, 2.4))
        }

        private static func relativeLuminance(r: CGFloat, g: CGFloat, b: CGFloat) -> CGFloat {
            0.2126 * linearizeSRGB(r) + 0.7152 * linearizeSRGB(g) + 0.0722 * linearizeSRGB(b)
        }

        /// Enforces WCAG AA >=4.5:1 syntax contrast on both `#F5F6F8` light and `#121318`/`#0A0B0F` dark canvases (I21-08).
        private static func readableInkColor(
            hex: String,
            isDark: Bool,
            primaryFallback: UIColor,
            secondaryFallback: UIColor
        ) -> UIColor {
            let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard clean.count == 6, let rgb = UInt64(clean, radix: 16) else {
                return primaryFallback
            }
            let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
            let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
            let b = CGFloat(rgb & 0xFF) / 255.0
            let lum = relativeLuminance(r: r, g: g, b: b)

            if isDark {
                let minDarkLum: CGFloat = 0.24
                if lum >= minDarkLum {
                    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
                }
                if lum < 0.015 {
                    return secondaryFallback
                }
                var lo: CGFloat = 0.0
                var hi: CGFloat = 1.0
                for _ in 0..<12 {
                    let mid = (lo + hi) * 0.5
                    let nr = r + (1.0 - r) * mid
                    let ng = g + (1.0 - g) * mid
                    let nb = b + (1.0 - b) * mid
                    if relativeLuminance(r: nr, g: ng, b: nb) < minDarkLum {
                        lo = mid
                    } else {
                        hi = mid
                    }
                }
                return UIColor(
                    red: r + (1.0 - r) * hi,
                    green: g + (1.0 - g) * hi,
                    blue: b + (1.0 - b) * hi,
                    alpha: 1.0
                )
            } else {
                let maxLightLum: CGFloat = 0.165
                if lum > 0.72 {
                    return primaryFallback
                }
                if lum <= maxLightLum {
                    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
                }
                var lo: CGFloat = 0.0
                var hi: CGFloat = 1.0
                for _ in 0..<12 {
                    let mid = (lo + hi) * 0.5
                    if relativeLuminance(r: r * mid, g: g * mid, b: b * mid) > maxLightLum {
                        hi = mid
                    } else {
                        lo = mid
                    }
                }
                return UIColor(red: r * lo, green: g * lo, blue: b * lo, alpha: 1.0)
            }
        }
    }

    private final class UnwrappedCodeLine {
        let gutterLine: CTLine
        let gutterTextWidth: CGFloat
        let codeLine: CTLine
        let backgroundColor: UIColor?

        init(
            gutterLine: CTLine,
            gutterTextWidth: CGFloat,
            codeLine: CTLine,
            backgroundColor: UIColor?
        ) {
            self.gutterLine = gutterLine
            self.gutterTextWidth = gutterTextWidth
            self.codeLine = codeLine
            self.backgroundColor = backgroundColor
        }
    }

    private final class UnwrappedChunkData {
        let lines: [UnwrappedCodeLine]
        let lineHeight: CGFloat
        let baselineOffset: CGFloat
        let leadingPadding: CGFloat
        let gutterColumnWidth: CGFloat
        let gutterToCodeGap: CGFloat
        let gutterHairlineColor: UIColor
        let accessibilityLabel: String

        init(
            lines: [UnwrappedCodeLine],
            lineHeight: CGFloat,
            baselineOffset: CGFloat,
            leadingPadding: CGFloat,
            gutterColumnWidth: CGFloat,
            gutterToCodeGap: CGFloat,
            gutterHairlineColor: UIColor,
            accessibilityLabel: String
        ) {
            self.lines = lines
            self.lineHeight = lineHeight
            self.baselineOffset = baselineOffset
            self.leadingPadding = leadingPadding
            self.gutterColumnWidth = gutterColumnWidth
            self.gutterToCodeGap = gutterToCodeGap
            self.gutterHairlineColor = gutterHairlineColor
            self.accessibilityLabel = accessibilityLabel
        }
    }

    private final class UnwrappedChunkView: UIView {
        private var data: UnwrappedChunkData? = nil
        private var horizontalOffset: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            backgroundColor = .clear
            contentMode = .redraw
            isAccessibilityElement = true
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(data: UnwrappedChunkData, horizontalOffset: CGFloat) {
            self.data = data
            self.horizontalOffset = horizontalOffset
            self.accessibilityLabel = data.accessibilityLabel
            setNeedsDisplay()
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            guard abs(horizontalOffset - offset) >= 0.25 else { return }
            horizontalOffset = offset
            setNeedsDisplay()
        }

        override func draw(_ rect: CGRect) {
            guard let data, !data.lines.isEmpty, let ctx = UIGraphicsGetCurrentContext() else { return }
            let lineHeight = data.lineHeight
            let minRow = max(0, Int(floor(rect.minY / lineHeight)))
            let maxRow = min(data.lines.count - 1, Int(ceil(rect.maxY / lineHeight)))
            guard minRow <= maxRow else { return }

            let gutterRightX = data.leadingPadding + data.gutterColumnWidth - horizontalOffset
            let separatorX = gutterRightX + data.gutterToCodeGap * 0.5
            let codeOriginX = gutterRightX + data.gutterToCodeGap
            let drawGutter = gutterRightX > rect.minX - 4

            for idx in minRow...maxRow {
                let item = data.lines[idx]
                let rowY = CGFloat(idx) * lineHeight
                if let bg = item.backgroundColor {
                    bg.setFill()
                    UIRectFill(CGRect(x: 0, y: rowY, width: bounds.width, height: lineHeight))
                }
                let baselineY = rowY + data.baselineOffset

                if drawGutter {
                    ctx.saveGState()
                    ctx.translateBy(x: gutterRightX - item.gutterTextWidth, y: baselineY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.textPosition = .zero
                    CTLineDraw(item.gutterLine, ctx)
                    ctx.restoreGState()
                }

                ctx.saveGState()
                ctx.translateBy(x: codeOriginX, y: baselineY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(item.codeLine, ctx)
                ctx.restoreGState()
            }

            if separatorX >= rect.minX - 1 && separatorX <= rect.maxX + 1 {
                let pixel = 1.0 / max(contentScaleFactor, 1.0)
                data.gutterHairlineColor.setFill()
                UIRectFill(CGRect(x: separatorX, y: rect.minY, width: pixel, height: rect.height))
            }
        }
    }

    private final class CodeChunkCell: UITableViewCell {
        static let reuseId = "OrbitCodeChunkCell"
        private let unwrappedView = UnwrappedChunkView()

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear

            unwrappedView.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(unwrappedView)

            NSLayoutConstraint.activate([
                unwrappedView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
                unwrappedView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
                unwrappedView.topAnchor.constraint(equalTo: contentView.topAnchor),
                unwrappedView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(data: UnwrappedChunkData, horizontalOffset: CGFloat) {
            unwrappedView.configure(data: data, horizontalOffset: horizontalOffset)
        }

        func setHorizontalOffset(_ offset: CGFloat) {
            unwrappedView.setHorizontalOffset(offset)
        }
    }

    private final class ChunkLoadingSpinnerCell: UITableViewCell {
        static let reuseId = "OrbitChunkLoadingSpinnerCell"
        private let spinner = UIActivityIndicatorView(style: .medium)

        override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
            super.init(style: style, reuseIdentifier: reuseIdentifier)
            selectionStyle = .none
            backgroundColor = .clear
            contentView.backgroundColor = .clear

            spinner.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func configure(tintColor: UIColor) {
            spinner.color = tintColor
            spinner.startAnimating()
        }
    }
}

private struct OrbitFileSvgPreviewCanvas: UIViewRepresentable {
    let svg: String
    let isDark: Bool
    var foregroundHex: String? = nil
    var backgroundHex: String = "transparent"

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastLoadedHtml: String?

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .other,
               navigationAction.request.url == nil || navigationAction.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.bouncesZoom = true
        web.scrollView.minimumZoomScale = 0.5
        web.scrollView.maximumZoomScale = 5.0
        loadIfNeeded(web, coordinator: context.coordinator)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        loadIfNeeded(uiView, coordinator: context.coordinator)
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.loadHTMLString("", baseURL: nil)
        coordinator.lastLoadedHtml = nil
    }

    private func loadIfNeeded(_ web: WKWebView, coordinator: Coordinator) {
        let fgHex = foregroundHex ?? (isDark ? "#F1F2F7" : "#14161D")
        let colorScheme = isDark ? "dark" : "light"
        let html = """
        <!doctype html>
        <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=5.0, user-scalable=yes">
        <style>:root{color-scheme:\(colorScheme);}html,body{margin:0;padding:12px;background:\(backgroundHex);color:\(fgHex);display:flex;align-items:center;justify-content:center;}svg{max-width:100%;height:auto;}</style>
        </head><body>\(svg)</body></html>
        """
        guard coordinator.lastLoadedHtml != html else { return }
        coordinator.lastLoadedHtml = html
        web.loadHTMLString(html, baseURL: nil)
    }
}
