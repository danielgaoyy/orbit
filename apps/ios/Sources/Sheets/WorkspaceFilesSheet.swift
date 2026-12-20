import SwiftUI
import UIKit

// MARK: - Workspace Files Sheet & Panel (H-35, H-37, H-38, H-39, H-40, H-47)

struct WorkspaceFilesSheet: View {
    @ObservedObject var store: OrbitIosStore
    var initialPath: String? = nil
    var targetHostId: String? = nil
    var targetRootCwd: String? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.orbitPalette) private var palette

    static func makeCodeTable(
        model: OrbitVirtualCodeModel,
        modelVersion: UInt64,
        path: String,
        language: String,
        targetStartLine: Int?,
        targetEndLine: Int?,
        isLoadingNextChunk: Bool,
        canLoadNextChunk: Bool,
        hasTerminalPreview: Bool,
        palette: OrbitPalette,
        dynamicTypeSize: DynamicTypeSize,
        onRequestHighlightPage: @escaping (Int, String, UInt64) -> Void,
        onRequestNextChunk: @escaping () -> Void,
        highlightGeneration: UInt64
    ) -> OrbitCodeTableView {
        OrbitCodeTableView(
            model: model,
            modelVersion: modelVersion,
            path: path,
            language: language,
            targetStartLine: targetStartLine,
            targetEndLine: targetEndLine,
            isLoadingNextChunk: isLoadingNextChunk,
            canLoadNextChunk: canLoadNextChunk,
            hasTerminalPreview: hasTerminalPreview,
            palette: palette,
            dynamicTypeSize: dynamicTypeSize,
            onRequestHighlightPage: onRequestHighlightPage,
            onRequestNextChunk: onRequestNextChunk,
            highlightGeneration: highlightGeneration
        )
    }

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

    @Environment(\.orbitPalette) var palette
    @Environment(\.dynamicTypeSize) var dynamicTypeSize

    // Explorer state
    @State var searchQuery = ""
    @State var currentDir = ""
    @State var showHiddenFiles = false
    @State var openedFromExplorer = false
    @State var inventoryRevision: UInt64 = 0
    @State var directoryCache: [DirectoryCacheKey: [ExplorerEntry]] = [:]
    @State var cachedSearchKey: SearchCacheKey? = nil
    @State var cachedSearchMatches: [String] = []
    @State var cachedDirtyKey: DirtyPathsCacheKey? = nil
    @State var cachedDirtyPaths: Set<String> = []
    @State var hiddenFileCount = 0
    @State var scopedInventory: (scopeKey: String, paths: [String])? = nil
    @State var scopedPreviewPath: String?

    // Read-only file preview state (strictly scoped + auto-fresh via monotonic `openNonce`)
    @State var openNonce: UInt64 = 0
    @State var pendingPreserveEtagRetryBudget = false
    @State var lastObservedStoreOpenNonce: UInt64 = 0
    @State var loadGeneration: UInt64 = 0
    @State var activeFile: FfiWorkspaceFile? = nil
    @State var loadedTarget: FileTargetIdentity? = nil
    @State var requestedTarget: FileTargetIdentity? = nil
    @State var decodedPreviewImage: UIImage? = nil
    @State var isDecodingPreviewImage = false
    @State var cachedMarkdownBlocks: [FfiRichBlock] = []
    @State var cachedMarkdownKey: MarkdownParseKey? = nil
    @State var initialMarkdownByteOffset: UInt64 = 0
    @State var isParsingMarkdown = false
    @State var isLoadingFile = false
    @State var fileErrorMessage: String? = nil
    @State var isLoadingNextChunk = false
    @State var chunkErrorMessage: String?
    @State var loadedByteOffset: UInt64 = 0
    @State var chunkBinaryTailLocked = false
    @State var chunkSequenceLocked = false
    @State var etagAutoRetried = false
    @State var activeFocusStartLine: Int? = nil
    @State var activeFocusEndLine: Int? = nil
    @State var showMarkdownPreview = true
    @State var showSvgPreview = true
    @State var codeModel = OrbitVirtualCodeModel()
    @State var codeModelVersion: UInt64 = 0
    @State var activeHighlightGeneration: UInt64 = 0
    @State var activeScope: OrbitHostRequestScope? = nil
    @State var pendingLineChunkTask: Task<Void, Never>? = nil
    @State var nativeMediaPreview: OrbitNativeMediaPresentation? = nil
    @State var imageGalleryPreview: PromptImageGalleryPresentation? = nil

    struct SearchCacheKey: Equatable {
        let workspaceScopeKey: String
        let inventoryRevision: UInt64
        let trimmedLowerQuery: String
        let showHiddenFiles: Bool
    }

    struct DirtyPathsCacheKey: Equatable {
        let hostId: String
        let cwd: String
        let reviewHostId: String?
        let reviewCwd: String?
        let statusRevision: UInt64
        let revision: UInt64
        let changedFileCount: Int
    }

    struct MarkdownParseKey: Equatable {
        let generation: UInt64
        let loadedByteOffset: UInt64
        let needsParse: Bool
    }

    struct FileTargetIdentity: Equatable {
        let hostId: String
        let hostEpoch: UInt64
        let cwd: String
        let path: String
    }

    struct DirectoryCacheKey: Hashable {
        let workspaceScopeKey: String
        let inventoryRevision: UInt64
        let directory: String
        let showHiddenFiles: Bool
    }

    struct ExplorerEntry: Identifiable, Equatable {
        let id: String
        let name: String
        let fullPath: String
        let isDir: Bool
        let childFileCount: Int
    }

    enum PreviewContentMode: String, CaseIterable, Identifiable {
        case preview
        case source

        var id: String { rawValue }
    }

    static let chunkSizeBytes: UInt64 = 2 * 1024 * 1024
    static let maxChunkedCapBytes: UInt64 = 16 * 1024 * 1024

    var effectiveHostId: String {
        if let targetHostId, !targetHostId.isEmpty { return targetHostId }
        return store.selectedHostId ?? ""
    }

    var effectiveCwd: String {
        if let targetRootCwd, !targetRootCwd.isEmpty { return targetRootCwd }
        return effectiveHostId == store.selectedHostId ? store.activeCwd : "~"
    }

    var usesScopedPreview: Bool {
        targetHostId?.isEmpty == false || targetRootCwd?.isEmpty == false
    }

    var matchesStoreTarget: Bool {
        effectiveHostId == store.selectedHostId
            && OrbitPathLogic.areCanonicalPathsEqual(effectiveCwd, store.activeCwd)
    }

    var workspaceScopeKey: String {
        OrbitPathLogic.workspaceScopeKey(hostId: effectiveHostId, cwd: effectiveCwd)
    }

    var workspacePaths: [String] {
        if matchesStoreTarget {
            return store.workspaceFilesScopeKey == workspaceScopeKey ? store.workspaceFilesList : []
        }
        return scopedInventory?.scopeKey == workspaceScopeKey ? scopedInventory?.paths ?? [] : []
    }

    var activePreviewPath: String? {
        let path = usesScopedPreview ? scopedPreviewPath : store.activeWorkspaceFilePath
        guard let path, !path.isEmpty else { return nil }
        return path
    }

    func setPreviewPath(_ path: String?, line: Int? = nil, endLine: Int? = nil) {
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

    var targetHost: FfiHostCard? {
        guard !effectiveHostId.isEmpty else { return nil }
        return store.hosts.first(where: { $0.hostId == effectiveHostId })
    }

    var compactTargetHostLabel: String? {
        guard store.hosts.count > 1, !effectiveHostId.isEmpty else { return nil }
        if let host = targetHost {
            return OrbitFormatters.compactHostLabel(for: host, in: store.hosts)
        }
        return OrbitFormatters.compactHostLabel(hostId: effectiveHostId, displayName: "", in: store.hosts)
    }

    var rootFolderName: String {
        let cwd = effectiveCwd
        guard !cwd.isEmpty else { return OrbitL10n.tr("Files") }
        let name = OrbitFormatters.shortPath(cwd)
        return name.isEmpty ? cwd : name
    }

    var trimmedLowerSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var isSearching: Bool {
        !trimmedLowerSearchQuery.isEmpty
    }

    var currentSearchCacheKey: SearchCacheKey {
        SearchCacheKey(
            workspaceScopeKey: workspaceScopeKey,
            inventoryRevision: inventoryRevision,
            trimmedLowerQuery: trimmedLowerSearchQuery,
            showHiddenFiles: showHiddenFiles
        )
    }

    var directoryCacheKey: DirectoryCacheKey {
        DirectoryCacheKey(
            workspaceScopeKey: workspaceScopeKey,
            inventoryRevision: inventoryRevision,
            directory: currentDir,
            showHiddenFiles: showHiddenFiles
        )
    }

    var directoryEntries: [ExplorerEntry] {
        directoryCache[directoryCacheKey] ?? []
    }

    var canLoadNextChunk: Bool {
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

    var hasTerminalPreview: Bool {
        guard let file = activeFile else { return false }
        let etag = (file.etag ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !file.truncated || loadedByteOffset >= Self.maxChunkedCapBytes
            || loadedByteOffset >= file.sizeBytes || loadedByteOffset == 0 || etag.isEmpty
            || chunkBinaryTailLocked || chunkSequenceLocked
    }

    var currentDirtyPathsCacheKey: DirtyPathsCacheKey {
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

    var resolvedDirtyPaths: Set<String> {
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

    var activeMarkdownParseKey: MarkdownParseKey? {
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

    var breadcrumbSegments: [OrbitBreadcrumbSegment] {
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
            let preserveBudget = pendingPreserveEtagRetryBudget
            pendingPreserveEtagRetryBudget = false
            await fetchFreshFile(path: path, preserveEtagRetryBudget: preserveBudget)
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

    // MARK: - Actions & Scoped Streaming Fetch (H-38, H-39, H-47)

    func openFileFromExplorer(path: String) {
        OrbitHaptics.trigger(.selection)
        openedFromExplorer = true
        setPreviewPath(path)
        triggerFreshOpen(path: path)
    }

    func triggerFreshOpen(
        path: String,
        preferSourceForLineTarget: Bool = false,
        preserveEtagRetryBudget: Bool = false
    ) {
        requestedTarget = currentTargetIdentity(for: path)
        showMarkdownPreview = !preferSourceForLineTarget
        showSvgPreview = !preferSourceForLineTarget
        pendingPreserveEtagRetryBudget = preserveEtagRetryBudget
        openNonce &+= 1
    }

    func resetPreviewState() {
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
        pendingPreserveEtagRetryBudget = false
        codeModel = OrbitVirtualCodeModel()
        codeModelVersion &+= 1
    }

    func pullRefreshExplorer() async {
        OrbitHaptics.trigger(.selection)
        await refreshExplorerInventory()
    }

    func refreshExplorerInventory() async {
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

    private func fetchFreshFile(path: String, preserveEtagRetryBudget: Bool = false) async {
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
        if !preserveEtagRetryBudget {
            etagAutoRetried = false
        }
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

    func loadNextFileChunk() async {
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
            let isSvg = target.path.lowercased().hasSuffix(".svg") && latest.content.contains("<svg")
            let isMarkdown = !isSvg
                && !OrbitPathLogic.isPreviewableImagePath(target.path)
                && (latest.language.lowercased() == "markdown" || OrbitPathLogic.isMarkdownPath(target.path))
            let merged = OrbitWorkspaceFileChunkMerge.merge(
                current: latest,
                currentLoadedRawBytes: offset,
                chunk: chunk,
                expectedHostId: target.hostId,
                expectedCwd: target.cwd,
                expectedPath: target.path,
                expectedEtag: expectedEtag,
                appendContent: isMarkdown || isSvg
            )
            activeFile = merged.mergedView
            loadedByteOffset = merged.nextLoadedRawBytes

            if !merged.ok {
                if merged.etagMismatch {
                    if !etagAutoRetried {
                        etagAutoRetried = true
                        triggerFreshOpen(path: target.path, preserveEtagRetryBudget: true)
                    } else {
                        chunkSequenceLocked = true
                        chunkErrorMessage = OrbitL10n.tr("File changed on disk while loading.")
                    }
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

    func highlightPageOnDemand(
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
}
