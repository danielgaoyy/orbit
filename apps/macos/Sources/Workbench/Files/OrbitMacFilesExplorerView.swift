import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Main Hierarchical Files Explorer View (`P1-INSP-02`, Quiet Precision Overhaul)

public struct OrbitMacFilesExplorerView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    @State var searchQuery: String = ""
    @State var expandedDirs: Set<String> = []
    @State var selectedDirectoryPath: String? = nil
    @State var selectedRowPath: String? = nil
    @State var scrollTargetPath: String? = nil
    @State var scrollToNonce: UInt64 = 0
    @State var dropTargetedFolderPath: String? = nil
    @State var isRootDropTargeted: Bool = false
    @State var createdEmptyDirs: Set<String> = []
    @State var cachedTreeNodes: [OrbitFileTreeNode] = []
    @State var visibleRows: [OrbitFileExplorerRow] = []
    @State var inlineAction: OrbitExplorerInlineAction? = nil
    @State var inlineDraftText: String = ""
    @State var inlineErrorText: String? = nil
    @State var pendingDeleteRow: OrbitFileExplorerRow? = nil
    @State var isMutatingEntry: Bool = false
    @State var prefetcher = OrbitMacFilePrefetcher()
    @State var treeBuildTask: Task<Void, Never>? = nil
    @State var treeBuildGeneration: UInt64 = 0
    @State var searchFilterTask: Task<Void, Never>? = nil
    @State var searchFilterGeneration: UInt64 = 0

    @FocusState var filterFieldFocused: Bool
    @FocusState var inlineFieldFocused: Bool
    @FocusState var treeFocused: Bool

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.tab = tab
        self.paneSlot = paneSlot
    }

    var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var scopedWorkspaceKey: String {
        let sc = scope
        return store.workspaceStorageKey(hostId: sc.hostId, cwd: sc.effectiveCwd)
    }

    var scopedFilesCacheKey: String {
        let sc = scope
        guard !sc.hostId.isEmpty, let validCwd = sc.validCwd else { return "" }
        return OrbitMacWorkbenchDomainStore.workspaceCacheKey(hostId: sc.hostId, cwd: validCwd)
    }

    var scopedRawFiles: [String] {
        let sc = scope
        return store.workspaceFiles(hostId: sc.hostId, cwd: sc.validCwd)
    }

    var scopedFilesPhase: OrbitLoadPhase {
        let sc = scope
        return store.workspaceFilesPhase(hostId: sc.hostId, cwd: sc.validCwd)
    }

    var filteredWorkspaceFiles: [String] {
        OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
            scopedRawFiles,
            showHidden: preferences.showHiddenWorkspaceFiles
        )
    }

    var dirtyDraftPaths: Set<String> {
        let sc = scope
        let prefix = "\(sc.hostId)::\(sc.effectiveCwd)::"
        var out: Set<String> = []
        for key in store.ui.dirtyFileKeys where key.hasPrefix(prefix) {
            let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
                String(key.dropFirst(prefix.count)),
                cwd: sc.validCwd,
                allowLocalSymlinkResolution: sc.isLocalHost
            )
            if !rel.isEmpty {
                out.insert(rel)
            }
        }
        return out
    }

    var scopedGitReview: FfiGitReview? {
        let sc = scope
        return store.gitReview(hostId: sc.hostId, cwd: sc.validCwd, staged: false)
    }

    var gitStatusByPath: [String: String] {
        OrbitMacFilesExplorerTreeLogic.gitStatusMap(from: scopedGitReview)
    }

    var activeOpenFilePath: String? {
        let sc = scope
        let candidateTab: OrbitSidePanelTab? = {
            if let primary = store.sidePanel.activeTab, primary.kind == .fileViewer {
                return primary
            }
            if let secondary = store.sidePanel.splitSecondaryTab, secondary.kind == .fileViewer {
                return secondary
            }
            return nil
        }()
        guard let rawPath = candidateTab?.targetId, !rawPath.isEmpty else { return nil }
        return OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            rawPath,
            cwd: sc.validCwd,
            allowLocalSymlinkResolution: sc.isLocalHost
        )
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let isSearchMode = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let phase = scopedFilesPhase
        let wsKey = scopedFilesCacheKey
        let filesRevision = wsKey.isEmpty ? 0 : (store.workbench.workspaceFilesRevisionByKey[wsKey] ?? 0)
        let filesSignature = "\(sc.hostId)::\(sc.validCwd ?? "")::r\(filesRevision)::\(scopedRawFiles.count)"
        let gitRevision = scopedGitReview?.revision ?? 0

        VStack(spacing: 0) {
            toolbarHeader(palette: palette, scope: sc)

            if let pendingDelete = pendingDeleteRow {
                let deleteLabel = pendingDelete.isDirectory
                    ? OrbitL10n.fmt("Delete folder \"%@\" permanently?", pendingDelete.name)
                    : (pendingDelete.isDirtyDraft
                        ? OrbitL10n.fmt("Delete \"%@\" and discard unsaved edits?", pendingDelete.name)
                        : OrbitL10n.fmt("Delete \"%@\" permanently?", pendingDelete.name))
                OrbitInspectorInlineConfirmBar(
                    message: deleteLabel,
                    confirmTitle: OrbitL10n.tr("Delete"),
                    isDestructive: true,
                    palette: palette,
                    onConfirm: {
                        let target = pendingDelete
                        pendingDeleteRow = nil
                        Task { @MainActor in
                            await performDelete(target, scope: sc)
                        }
                    },
                    onCancel: {
                        pendingDeleteRow = nil
                    }
                )
            }

            if let inlineAction {
                inlineEntryEditor(action: inlineAction, palette: palette, scope: sc)
                OrbitMacHairline()
            }

            if sc.isHomeOrInvalidCwd {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: "folder"),
                    title: OrbitL10n.tr("No workspace directory selected"),
                    detail: OrbitL10n.tr("Open or start a session inside a project folder to browse its files."),
                    palette: palette
                )
            } else if sc.hostId.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: "server.rack"),
                    title: OrbitL10n.tr("No host connected"),
                    detail: OrbitL10n.tr("Connect a local or remote Orbit host to inspect workspace files."),
                    palette: palette
                )
            } else if visibleRows.isEmpty && (phase == .loading || phase == .idle) && !isSearchMode && scopedRawFiles.isEmpty {
                OrbitInspectorStateView(
                    kind: .loading,
                    title: OrbitL10n.tr("Loading workspace files…"),
                    palette: palette
                )
            } else if visibleRows.isEmpty {
                OrbitInspectorStateView(
                    kind: .empty(systemImage: isSearchMode ? "magnifyingglass" : "folder"),
                    title: isSearchMode
                        ? OrbitL10n.tr("No matching files")
                        : OrbitL10n.tr("Workspace folder is empty"),
                    detail: isSearchMode ? nil : OrbitPathLogic.shortPath(sc.rawCwd),
                    retryTitle: isSearchMode ? OrbitL10n.tr("Clear Filter") : OrbitL10n.tr("Reload"),
                    palette: palette,
                    onRetry: {
                        if isSearchMode {
                            searchQuery = ""
                        } else {
                            reloadScopedFiles(scope: sc)
                        }
                    }
                )
                .onDrop(of: [UTType.fileURL, UTType.plainText], isTargeted: $isRootDropTargeted) { providers in
                    handleDrop(providers: providers, ontoFolder: "", scope: sc)
                }
            } else {
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(visibleRows) { row in
                                rowContainer(row: row, isSearchMode: isSearchMode, scope: sc, palette: palette)
                                    .id(row.path)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
                    }
                    .background(palette.canvas)
                    .focusable()
                    .focused($treeFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.upArrow) { handleTreeKey(.moveUp) }
                    .onKeyPress(.downArrow) { handleTreeKey(.moveDown) }
                    .onKeyPress(.rightArrow) { handleTreeKey(.expandOrEnter) }
                    .onKeyPress(.leftArrow) { handleTreeKey(.collapseOrParent) }
                    .onKeyPress(.return) { handleTreeKey(.activate) }
                    .onKeyPress(.space) { handleTreeKey(.quickOpen) }
                    .onChange(of: scrollToNonce) { _, _ in
                        guard let target = scrollTargetPath else { return }
                        if reduceMotion {
                            scrollProxy.scrollTo(target, anchor: .center)
                        } else {
                            withAnimation(.easeOut(duration: 0.14)) {
                                scrollProxy.scrollTo(target, anchor: .center)
                            }
                        }
                    }
                    .overlay {
                        if isRootDropTargeted && dropTargetedFolderPath == nil {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.borderStrong, lineWidth: 1.25)
                                .padding(4)
                                .allowsHitTesting(false)
                        }
                    }
                    .onDrop(of: [UTType.fileURL, UTType.plainText], isTargeted: $isRootDropTargeted) { providers in
                        handleDrop(providers: providers, ontoFolder: "", scope: sc)
                    }
                }
            }
        }
        .background(palette.canvas)
        .onAppear {
            requestScopedData(scope: sc)
            restoreExpandedDirsAndRebuild()
            applyPendingDirectoryRevealIfNeeded()
        }
        .onDisappear {
            treeBuildTask?.cancel()
            treeBuildTask = nil
            searchFilterTask?.cancel()
            searchFilterTask = nil
            persistExpandedDirs()
            prefetcher.cancelPendingDwell()
        }
        .onChange(of: "\(sc.hostId)::\(sc.validCwd ?? "")") { _, _ in
            selectedDirectoryPath = nil
            selectedRowPath = nil
            pendingDeleteRow = nil
            createdEmptyDirs.removeAll()
            requestScopedData(scope: scope)
            restoreExpandedDirsAndRebuild()
            applyPendingDirectoryRevealIfNeeded()
        }
        .onChange(of: filesSignature) { _, _ in
            let hasPersisted = store.workbench.expandedDirsByWorkspaceKey[scopedWorkspaceKey] != nil
            rebuildTreeAndRows(autoExpandTopLevel: !hasPersisted && expandedDirs.isEmpty)
            applyPendingDirectoryRevealIfNeeded()
            if let target = scrollTargetPath, visibleRows.contains(where: { $0.path == target }) {
                scrollToNonce &+= 1
            }
        }
        .onChange(of: gitRevision) { _, _ in
            rebuildTreeAndRows(autoExpandTopLevel: false)
        }
        .onChange(of: store.ui.dirtyFileKeys) { _, _ in
            recomputeVisibleRowsOnly()
        }
        .onChange(of: preferences.showHiddenWorkspaceFiles) { _, _ in
            rebuildTreeAndRows(autoExpandTopLevel: false)
        }
        .onChange(of: searchQuery) { _, _ in
            recomputeVisibleRowsOnly()
        }
        .onChange(of: store.workbench.filesRevealDirectoryPath) { _, _ in
            applyPendingDirectoryRevealIfNeeded()
        }
        .onChange(of: store.workbench.inspectorFindFocusNonce) { _, _ in
            guard OrbitInspectorTabScopeContext.isSlotFocused(paneSlot: paneSlot, store: store) else { return }
            filterFieldFocused = true
        }
    }

    func requestScopedData(scope: OrbitInspectorTabScopeContext) {
        guard !scope.hostId.isEmpty, let validCwd = scope.validCwd else { return }
        store.requestWorkspaceFiles(hostId: scope.hostId, cwd: validCwd)
        store.requestGitReview(hostId: scope.hostId, cwd: validCwd, staged: false)
    }

    func reloadScopedFiles(scope: OrbitInspectorTabScopeContext) {
        guard !scope.hostId.isEmpty, let validCwd = scope.validCwd else { return }
        store.requestWorkspaceFiles(hostId: scope.hostId, cwd: validCwd, force: true)
        store.requestGitReview(hostId: scope.hostId, cwd: validCwd, staged: false)
    }

    // MARK: - Single Quiet 36pt Pane Header

    @ViewBuilder
    private func toolbarHeader(palette: OrbitPalette, scope: OrbitInspectorTabScopeContext) -> some View {
        OrbitInspectorPaneHeader(palette: palette) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter files…"),
                text: $searchQuery,
                palette: palette,
                isFocused: $filterFieldFocused,
                onSubmit: {
                    if let target = visibleRows.first(where: { $0.path == selectedRowPath }) ?? visibleRows.first {
                        handleRowTap(target)
                    }
                },
                onEscape: {
                    treeFocused = true
                }
            )
            .onKeyPress(.downArrow) {
                if selectedRowPath == nil, let first = visibleRows.first {
                    selectedRowPath = first.path
                }
                treeFocused = true
                return .handled
            }

            OrbitInspectorIconButton(
                systemName: "doc.badge.plus",
                palette: palette,
                isDisabled: scope.isHomeOrInvalidCwd,
                tooltip: OrbitL10n.tr("New File")
            ) {
                beginInlineAction(.createFile(parentDir: selectedDirectoryPath ?? ""))
            }

            OrbitInspectorIconButton(
                systemName: "folder.badge.plus",
                palette: palette,
                isDisabled: scope.isHomeOrInvalidCwd,
                tooltip: OrbitL10n.tr("New Folder")
            ) {
                beginInlineAction(.createFolder(parentDir: selectedDirectoryPath ?? ""))
            }

            Menu {
                Button {
                    preferences.showHiddenWorkspaceFiles.toggle()
                } label: {
                    Label(
                        preferences.showHiddenWorkspaceFiles
                            ? OrbitL10n.tr("Hide Dotfiles")
                            : OrbitL10n.tr("Show Dotfiles"),
                        systemImage: preferences.showHiddenWorkspaceFiles ? "eye.slash" : "eye"
                    )
                }

                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        expandedDirs.removeAll()
                        persistExpandedDirs()
                        recomputeVisibleRowsOnly()
                    }
                } label: {
                    Label(OrbitL10n.tr("Collapse All Folders"), systemImage: "rectangle.compress.vertical")
                }
                .disabled(expandedDirs.isEmpty)

                Divider()

                Button {
                    reloadScopedFiles(scope: scope)
                } label: {
                    Label(OrbitL10n.tr("Reload File Tree"), systemImage: "arrow.clockwise")
                }
                .disabled(scope.isHomeOrInvalidCwd)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.fgMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(OrbitL10n.tr("Explorer Options"))
        }
    }

    @ViewBuilder
    private func inlineEntryEditor(
        action: OrbitExplorerInlineAction,
        palette: OrbitPalette,
        scope: OrbitInspectorTabScopeContext
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: action.systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(action.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(
                    systemName: "xmark",
                    palette: palette,
                    size: 18,
                    iconSize: 11,
                    tooltip: OrbitL10n.tr("Cancel")
                ) {
                    cancelInlineAction()
                }
            }

            HStack(spacing: 6) {
                TextField(action.placeholder, text: $inlineDraftText)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .focused($inlineFieldFocused)
                    .orbitQuietFieldChrome(
                        palette: palette,
                        height: 26,
                        cornerRadius: 6,
                        isFocused: inlineFieldFocused
                    )
                    .onSubmit { commitInlineAction(scope: scope) }
                    .onExitCommand { cancelInlineAction() }
                    .disabled(isMutatingEntry)

                Button(action.title) {
                    commitInlineAction(scope: scope)
                }
                .buttonStyle(OrbitMacProminentCapsuleButtonStyle())
                .disabled(isMutatingEntry || inlineDraftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let inlineErrorText {
                Text(inlineErrorText)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.danger)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.drawer)
        .onAppear {
            inlineFieldFocused = true
        }
    }

    @ViewBuilder
    private func rowContainer(
        row: OrbitFileExplorerRow,
        isSearchMode: Bool,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let rowView = OrbitMacFileExplorerRowView(
            row: row,
            isKeyboardSelected: selectedRowPath == row.path,
            isSelectedDirectory: row.isDirectory && selectedDirectoryPath == row.path,
            isActiveOpenFile: !row.isDirectory && activeOpenFilePath == row.path,
            isDropTarget: row.isDirectory && dropTargetedFolderPath == row.path,
            isSearchMode: isSearchMode,
            isLocalHost: scope.isLocalHost,
            palette: palette,
            onTap: { handleRowTap(row) },
            onHoverChanged: { hovering in
                if hovering && !row.isDirectory {
                    prefetcher.scheduleHover(
                        path: row.path,
                        hostId: scope.hostId,
                        cwd: scope.validCwd,
                        store: store
                    )
                } else if !hovering {
                    prefetcher.cancelPendingDwell()
                }
            },
            onOpenInEditor: { openFileInEditor(row.path) },
            onInsertMention: { insertMentionInComposer(row.path) },
            onStartRename: {
                pendingDeleteRow = nil
                beginInlineAction(.rename(oldPath: row.path, isDirectory: row.isDirectory))
            },
            onStartCreateChild: { isDir in
                pendingDeleteRow = nil
                beginInlineAction(isDir ? .createFolder(parentDir: row.path) : .createFile(parentDir: row.path))
            },
            onCopyRelativePath: { copyToPasteboard(row.path, label: OrbitL10n.tr("Copied relative path")) },
            onCopyAbsolutePath: {
                let abs = OrbitMacFilesExplorerTreeLogic.absolutePath(
                    for: row.path,
                    cwd: scope.effectiveCwd,
                    expandTilde: scope.isLocalHost
                )
                copyToPasteboard(abs, label: OrbitL10n.tr("Copied absolute path"))
            },
            onOpenExternal: { openInExternalEditor(relativePath: row.path, scope: scope) },
            onRevealInFinder: { revealInFinder(relativePath: row.path, scope: scope) },
            onRequestDelete: {
                cancelInlineAction()
                pendingDeleteRow = row
            }
        )
        .equatable()
        .onDrag {
            NSItemProvider(object: OrbitMacFilesExplorerTreeLogic.encodeDragPayload(path: row.path) as NSString)
        }

        if row.isDirectory {
            rowView.onDrop(
                of: [UTType.fileURL, UTType.plainText],
                isTargeted: Binding(
                    get: { dropTargetedFolderPath == row.path },
                    set: { targeted in
                        if targeted {
                            dropTargetedFolderPath = row.path
                        } else if dropTargetedFolderPath == row.path {
                            dropTargetedFolderPath = nil
                        }
                    }
                )
            ) { providers in
                handleDrop(providers: providers, ontoFolder: row.path, scope: scope)
            }
        } else {
            rowView
        }
    }

    // MARK: - Tree Construction & Off-Main Debounced Fuzzy Search (`> 400` Files)

    func rebuildTreeAndRows(autoExpandTopLevel: Bool) {
        treeBuildTask?.cancel()
        treeBuildTask = nil
        treeBuildGeneration &+= 1
        let gen = treeBuildGeneration

        let rawFilesSnapshot = scopedRawFiles
        let emptyDirsSnapshot = Array(createdEmptyDirs)
        let showHidden = preferences.showHiddenWorkspaceFiles
        let gitStatusSnapshot = gitStatusByPath

        if rawFilesSnapshot.count <= 400 {
            let filteredFiles = OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
                rawFilesSnapshot,
                showHidden: showHidden
            )
            let filteredEmptyDirs = OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
                emptyDirsSnapshot,
                showHidden: showHidden
            )
            let nodes = OrbitFileTreeModel.buildFileTree(
                paths: filteredFiles,
                emptyDirs: filteredEmptyDirs,
                gitStatusByPath: gitStatusSnapshot
            )
            applyBuiltTreeNodes(nodes, autoExpandTopLevel: autoExpandTopLevel)
        } else {
            treeBuildTask = Task { @MainActor in
                let nodes = await Task.detached(priority: .userInitiated) {
                    let filteredFiles = OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
                        rawFilesSnapshot,
                        showHidden: showHidden
                    )
                    let filteredEmptyDirs = OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
                        emptyDirsSnapshot,
                        showHidden: showHidden
                    )
                    return OrbitFileTreeModel.buildFileTree(
                        paths: filteredFiles,
                        emptyDirs: filteredEmptyDirs,
                        gitStatusByPath: gitStatusSnapshot
                    )
                }.value
                guard !Task.isCancelled, gen == treeBuildGeneration else { return }
                applyBuiltTreeNodes(nodes, autoExpandTopLevel: autoExpandTopLevel)
            }
        }
    }

    func applyBuiltTreeNodes(_ nodes: [OrbitFileTreeNode], autoExpandTopLevel: Bool) {
        cachedTreeNodes = nodes
        if autoExpandTopLevel && nodes.count <= 6 {
            for node in nodes where node.isDirectory {
                expandedDirs.insert(node.path)
            }
            persistExpandedDirs()
        }
        recomputeVisibleRowsOnly()
    }

    func recomputeVisibleRowsOnly() {
        searchFilterTask?.cancel()
        searchFilterTask = nil
        searchFilterGeneration &+= 1
        let gen = searchFilterGeneration

        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let next = OrbitMacFilesExplorerTreeLogic.flattenVisibleTree(
                nodes: cachedTreeNodes,
                expandedDirs: expandedDirs,
                dirtyDraftPaths: dirtyDraftPaths
            )
            if visibleRows != next {
                visibleRows = next
            }
            return
        }

        let filesSnapshot = filteredWorkspaceFiles
        let gitSnapshot = gitStatusByPath
        let dirtySnapshot = dirtyDraftPaths

        if filesSnapshot.count <= 400 {
            let next = OrbitMacFilesExplorerTreeLogic.fuzzyFilterFiles(
                filesSnapshot,
                query: trimmed,
                gitStatusByPath: gitSnapshot,
                dirtyDraftPaths: dirtySnapshot,
                limit: 250
            )
            if visibleRows != next {
                visibleRows = next
            }
        } else {
            searchFilterTask = Task { @MainActor in
                do {
                    try await Task.sleep(nanoseconds: 70_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, gen == searchFilterGeneration else { return }
                let worker = Task.detached(priority: .userInitiated) {
                    OrbitMacFilesExplorerTreeLogic.fuzzyFilterFiles(
                        filesSnapshot,
                        query: trimmed,
                        gitStatusByPath: gitSnapshot,
                        dirtyDraftPaths: dirtySnapshot,
                        limit: 250
                    )
                }
                let next = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard !Task.isCancelled, gen == searchFilterGeneration else { return }
                if visibleRows != next {
                    visibleRows = next
                }
            }
        }
    }
}
