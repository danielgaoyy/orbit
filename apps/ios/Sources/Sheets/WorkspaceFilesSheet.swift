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
        .onChange(of: workspacePaths) { _, paths in
            inventoryDidChange(paths)
            syncSearchCacheIfNeeded()
        }
        .onChange(of: directoryCacheKey) { _, key in
            cacheDirectoryEntries(workspacePaths, key: key)
        }
        .onChange(of: searchKey) {
            syncSearchCacheIfNeeded()
        }
        .onChange(of: dirtyKey) {
            syncDirtyPathsCacheIfNeeded()
        }
        .onChange(of: store.workspaceFileOpenNonce) { _, newNonce in
            guard !usesScopedPreview, newNonce != lastObservedStoreOpenNonce else { return }
            lastObservedStoreOpenNonce = newNonce
            activeFocusStartLine = store.activeWorkspaceFileLine
            activeFocusEndLine = store.activeWorkspaceFileEndLine ?? store.activeWorkspaceFileLine
            if let path = activePreviewPath {
                triggerFreshOpen(path: path, preferSourceForLineTarget: activeFocusStartLine != nil)
            }
        }
        .onChange(of: store.activeWorkspaceFilePath) { _, newPath in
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
        .onChange(of: store.activeWorkspaceFileLine) { _, newLine in
            guard !usesScopedPreview else { return }
            activeFocusStartLine = newLine
            activeFocusEndLine = store.activeWorkspaceFileEndLine ?? newLine
            if newLine != nil {
                showMarkdownPreview = false
            }
        }
        .onChange(of: store.activeWorkspaceFileEndLine) { _, newEndLine in
            guard !usesScopedPreview else { return }
            activeFocusEndLine = newEndLine ?? activeFocusStartLine
        }
        .onChange(of: pendingLineChunkKey) { _, key in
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
                    guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
                          let raw = UIImage(data: data) else {
                        return nil
                    }
                    return await raw.byPreparingForDisplay() ?? raw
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
            .onChange(of: trailingSegmentId) { _, targetId in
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
