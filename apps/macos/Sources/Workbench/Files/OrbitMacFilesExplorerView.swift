import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Inline Entry Editor Mode (New File / New Folder / Rename)

private enum OrbitExplorerInlineAction: Equatable {
    case createFile(parentDir: String)
    case createFolder(parentDir: String)
    case rename(oldPath: String, isDirectory: Bool)

    var title: String {
        switch self {
        case .createFile: return OrbitL10n.tr("New File")
        case .createFolder: return OrbitL10n.tr("New Folder")
        case .rename: return OrbitL10n.tr("Rename")
        }
    }

    var placeholder: String {
        switch self {
        case .createFile: return OrbitL10n.tr("path/to/file.swift")
        case .createFolder: return OrbitL10n.tr("folder-name")
        case .rename: return OrbitL10n.tr("New path or name")
        }
    }

    var systemImage: String {
        switch self {
        case .createFile: return "doc.badge.plus"
        case .createFolder: return "folder.badge.plus"
        case .rename: return "pencil"
        }
    }
}

// MARK: - Equatable Leaf Row View (Zero Parent Re-renders at 120Hz)

private struct OrbitMacFileExplorerRowView: View, Equatable {
    let row: OrbitFileExplorerRow
    let isKeyboardSelected: Bool
    let isSelectedDirectory: Bool
    let isActiveOpenFile: Bool
    let isDropTarget: Bool
    let isSearchMode: Bool
    let isLocalHost: Bool
    let palette: OrbitPalette
    let onTap: () -> Void
    let onHoverChanged: (Bool) -> Void
    let onOpenInEditor: () -> Void
    let onInsertMention: () -> Void
    let onStartRename: () -> Void
    let onStartCreateChild: (Bool) -> Void
    let onCopyRelativePath: () -> Void
    let onCopyAbsolutePath: () -> Void
    let onOpenExternal: () -> Void
    let onRevealInFinder: () -> Void
    let onRequestDelete: () -> Void

    @State private var isHovered = false

    static func == (lhs: OrbitMacFileExplorerRowView, rhs: OrbitMacFileExplorerRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.isKeyboardSelected == rhs.isKeyboardSelected
            && lhs.isSelectedDirectory == rhs.isSelectedDirectory
            && lhs.isActiveOpenFile == rhs.isActiveOpenFile
            && lhs.isDropTarget == rhs.isDropTarget
            && lhs.isSearchMode == rhs.isSearchMode
            && lhs.isLocalHost == rhs.isLocalHost
            && lhs.palette.isDark == rhs.palette.isDark
    }

    var body: some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(
            forPath: row.path,
            isDirectory: row.isDirectory,
            isExpanded: row.isExpanded
        )
        let gitBadge = OrbitMacFilesExplorerTreeLogic.gitStatusBadge(for: row.gitStatus)
        let iconTint = (isActiveOpenFile || isKeyboardSelected) ? palette.fgPrimary : iconInfo.tone.color(in: palette)

        HStack(spacing: 5) {
            if !isSearchMode && row.depth > 0 {
                Spacer()
                    .frame(width: CGFloat(row.depth) * 13)
            }

            if !isSearchMode {
                if row.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.fgFaint)
                        .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                        .frame(width: 12, height: 12)
                } else {
                    Spacer().frame(width: 12)
                }
            }

            Image(systemName: iconInfo.symbol)
                .font(.system(size: 11, weight: row.isDirectory ? .medium : .regular))
                .foregroundStyle(iconTint)
                .frame(width: 15)

            if isSearchMode {
                highlightedPathLabel
            } else {
                Text(row.name)
                    .font(.system(size: 13, weight: (row.isDirectory || isActiveOpenFile) ? .medium : .regular))
                    .foregroundStyle((isActiveOpenFile || isKeyboardSelected) ? palette.fgPrimary : palette.fgSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if row.isDirtyDraft {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Unsaved changes"))
            } else if row.isDirectory && !row.isExpanded && row.hasDirtyDescendants {
                Circle()
                    .fill(palette.warning.opacity(0.85))
                    .frame(width: 5, height: 5)
                    .help(OrbitL10n.tr("Contains modified files"))
            }

            Spacer(minLength: 4)

            if isHovered {
                HStack(spacing: 2) {
                    Button(action: onInsertMention) {
                        Image(systemName: "at")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Mention in Composer (@)"))

                    Button(action: onCopyRelativePath) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.fgMuted)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help(OrbitL10n.tr("Copy Relative Path"))
                }
            }

            if let gitBadge {
                Text(gitBadge.label)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(gitBadge.tone.color(in: palette))
                    .frame(minWidth: 14, alignment: .trailing)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.borderStrong, lineWidth: 1.0)
            } else if isKeyboardSelected && !isActiveOpenFile {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.borderDefault, lineWidth: 0.75)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hovering in
            if isHovered != hovering {
                isHovered = hovering
            }
            onHoverChanged(hovering)
        }
        .contextMenu {
            if row.isDirectory {
                Button {
                    onStartCreateChild(false)
                } label: {
                    Label(OrbitL10n.tr("New File Here…"), systemImage: "doc.badge.plus")
                }
                Button {
                    onStartCreateChild(true)
                } label: {
                    Label(OrbitL10n.tr("New Folder Here…"), systemImage: "folder.badge.plus")
                }
                Button(action: onInsertMention) {
                    Label(OrbitL10n.tr("Mention in Composer (@)"), systemImage: "at")
                }
            } else {
                Button(action: onOpenInEditor) {
                    Label(OrbitL10n.tr("Open File"), systemImage: "doc.text")
                }
                Button(action: onInsertMention) {
                    Label(OrbitL10n.tr("Mention in Composer (@)"), systemImage: "at")
                }
            }

            Divider()

            Button(action: onStartRename) {
                Label(OrbitL10n.tr("Rename…"), systemImage: "pencil")
            }
            Button(action: onCopyRelativePath) {
                Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
            }
            Button(action: onCopyAbsolutePath) {
                Label(OrbitL10n.tr("Copy Absolute Path"), systemImage: "folder")
            }

            Divider()

            if !row.isDirectory {
                Button(action: onOpenExternal) {
                    Label(OrbitL10n.tr("Open in External Editor"), systemImage: "arrow.up.right.square")
                }
            }
            if isLocalHost {
                Button(action: onRevealInFinder) {
                    Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "magnifyingglass.circle")
                }
            }

            Divider()

            Button(role: .destructive, action: onRequestDelete) {
                Label(OrbitL10n.tr("Delete…"), systemImage: "trash")
            }
        }
    }

    private var rowBackground: Color {
        if isDropTarget || isActiveOpenFile {
            return palette.activeRowFill
        }
        if isKeyboardSelected {
            return palette.subtleFill.opacity(0.95)
        }
        if isSelectedDirectory {
            return palette.subtleFill.opacity(0.75)
        }
        if isHovered {
            return palette.subtleFill.opacity(0.6)
        }
        return Color.clear
    }

    private var highlightedPathLabel: some View {
        let segments = OrbitFuzzyMatcher.splitHighlightSegments(row.path, indices: row.matchedIndices)
        var out = AttributedString()
        for seg in segments where !seg.text.isEmpty {
            var piece = AttributedString(seg.text)
            if seg.matched {
                piece.swiftUI.foregroundColor = palette.fgPrimary
                piece.swiftUI.font = .system(size: 13, weight: .semibold, design: .monospaced)
                piece.swiftUI.backgroundColor = palette.activeRowFill
            } else {
                piece.swiftUI.foregroundColor = palette.fgMuted
                piece.swiftUI.font = .system(size: 13, design: .monospaced)
            }
            out.append(piece)
        }
        return Text(out)
            .lineLimit(1)
            .truncationMode(.head)
    }
}

// MARK: - Main Hierarchical Files Explorer View (`P1-INSP-02`, Quiet Precision Overhaul)

public struct OrbitMacFilesExplorerView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var searchQuery: String = ""
    @State private var expandedDirs: Set<String> = []
    @State private var selectedDirectoryPath: String? = nil
    @State private var selectedRowPath: String? = nil
    @State private var scrollTargetPath: String? = nil
    @State private var scrollToNonce: UInt64 = 0
    @State private var dropTargetedFolderPath: String? = nil
    @State private var isRootDropTargeted: Bool = false
    @State private var createdEmptyDirs: Set<String> = []
    @State private var cachedTreeNodes: [OrbitFileTreeNode] = []
    @State private var visibleRows: [OrbitFileExplorerRow] = []
    @State private var inlineAction: OrbitExplorerInlineAction? = nil
    @State private var inlineDraftText: String = ""
    @State private var inlineErrorText: String? = nil
    @State private var pendingDeleteRow: OrbitFileExplorerRow? = nil
    @State private var isMutatingEntry: Bool = false
    @State private var prefetcher = OrbitMacFilePrefetcher()

    @FocusState private var filterFieldFocused: Bool
    @FocusState private var inlineFieldFocused: Bool
    @FocusState private var treeFocused: Bool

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

    private var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var scopedWorkspaceKey: String {
        let sc = scope
        return store.workspaceStorageKey(hostId: sc.hostId, cwd: sc.effectiveCwd)
    }

    private var scopedRawFiles: [String] {
        let sc = scope
        return store.workspaceFiles(hostId: sc.hostId, cwd: sc.validCwd)
    }

    private var scopedFilesPhase: OrbitLoadPhase {
        let sc = scope
        return store.workspaceFilesPhase(hostId: sc.hostId, cwd: sc.validCwd)
    }

    private var filteredWorkspaceFiles: [String] {
        OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
            scopedRawFiles,
            showHidden: preferences.showHiddenWorkspaceFiles
        )
    }

    private var dirtyDraftPaths: Set<String> {
        let sc = scope
        let prefix = "\(sc.hostId)::\(sc.effectiveCwd)::"
        var out: Set<String> = []
        for key in store.ui.dirtyFileDraftsByKey.keys where key.hasPrefix(prefix) {
            let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
                String(key.dropFirst(prefix.count)),
                cwd: sc.validCwd
            )
            if !rel.isEmpty {
                out.insert(rel)
            }
        }
        return out
    }

    private var scopedGitReview: FfiGitReview? {
        let sc = scope
        return store.gitReview(hostId: sc.hostId, cwd: sc.validCwd, staged: false)
    }

    private var gitStatusByPath: [String: String] {
        OrbitMacFilesExplorerTreeLogic.gitStatusMap(from: scopedGitReview)
    }

    private var activeOpenFilePath: String? {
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
        return OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(rawPath, cwd: sc.validCwd)
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let isSearchMode = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let phase = scopedFilesPhase
        let filesSignature = "\(sc.hostId)::\(sc.validCwd ?? "")::\(scopedRawFiles.count)::\(scopedRawFiles.first ?? "")::\(scopedRawFiles.last ?? "")"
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
        .onChange(of: store.ui.dirtyFileDraftsVersion) { _, _ in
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

    private func requestScopedData(scope: OrbitInspectorTabScopeContext) {
        guard !scope.hostId.isEmpty, let validCwd = scope.validCwd else { return }
        store.requestWorkspaceFiles(hostId: scope.hostId, cwd: validCwd)
        store.requestGitReview(hostId: scope.hostId, cwd: validCwd, staged: false)
    }

    private func reloadScopedFiles(scope: OrbitInspectorTabScopeContext) {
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
                    .font(.system(size: 11, weight: .medium))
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
                    iconSize: 9,
                    tooltip: OrbitL10n.tr("Cancel")
                ) {
                    cancelInlineAction()
                }
            }

            HStack(spacing: 6) {
                TextField(action.placeholder, text: $inlineDraftText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(palette.code, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.hairline, lineWidth: 0.5)
                    )
                    .focused($inlineFieldFocused)
                    .onSubmit { commitInlineAction(scope: scope) }
                    .onExitCommand { cancelInlineAction() }
                    .disabled(isMutatingEntry)

                Button(action.title) {
                    commitInlineAction(scope: scope)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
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

    // MARK: - Persistence, Keyboard Navigation & Directory Reveal

    private func restoreExpandedDirsAndRebuild() {
        let wsKey = scopedWorkspaceKey
        if let persisted = store.workbench.expandedDirsByWorkspaceKey[wsKey] {
            expandedDirs = persisted
            rebuildTreeAndRows(autoExpandTopLevel: false)
        } else {
            expandedDirs.removeAll()
            rebuildTreeAndRows(autoExpandTopLevel: true)
        }
    }

    private func persistExpandedDirs() {
        let wsKey = scopedWorkspaceKey
        guard !wsKey.isEmpty else { return }
        if store.workbench.expandedDirsByWorkspaceKey[wsKey] != expandedDirs {
            store.workbench.expandedDirsByWorkspaceKey[wsKey] = expandedDirs
        }
    }

    private func applyPendingDirectoryRevealIfNeeded() {
        guard let rawTarget = store.workbench.filesRevealDirectoryPath else { return }
        let normalized = OrbitMacFilesExplorerTreeLogic.normalizeRelativeDirectoryPath(rawTarget)
        store.workbench.filesRevealDirectoryPath = nil

        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        guard !normalized.isEmpty else {
            selectedDirectoryPath = nil
            selectedRowPath = visibleRows.first?.path
            recomputeVisibleRowsOnly()
            return
        }

        if OrbitMacFilesExplorerTreeLogic.isHiddenWorkspacePath(normalized) && !preferences.showHiddenWorkspaceFiles {
            preferences.showHiddenWorkspaceFiles = true
        }
        expandAncestors(of: normalized)
        expandedDirs.insert(normalized)
        persistExpandedDirs()
        selectedDirectoryPath = normalized
        selectedRowPath = normalized
        rebuildTreeAndRows(autoExpandTopLevel: false)
        scrollTargetPath = normalized
        scrollToNonce &+= 1
        treeFocused = true
    }

    private func handleTreeKey(_ command: OrbitMacFilesExplorerTreeLogic.KeyboardCommand) -> KeyPress.Result {
        guard inlineAction == nil, !visibleRows.isEmpty else { return .ignored }
        let effect = OrbitMacFilesExplorerTreeLogic.resolveKeyboardNavigation(
            command: command,
            rows: visibleRows,
            selectedPath: selectedRowPath ?? activeOpenFilePath
        )

        switch effect {
        case .none:
            return .ignored

        case let .select(path):
            selectedRowPath = path
            if let row = visibleRows.first(where: { $0.path == path }) {
                if row.isDirectory {
                    selectedDirectoryPath = row.path
                } else {
                    let parent = OrbitMacFilesExplorerTreeLogic.parentDirectory(of: row.path)
                    selectedDirectoryPath = parent.isEmpty ? nil : parent
                }
            }
            scrollTargetPath = path
            scrollToNonce &+= 1
            return .handled

        case let .expandDirectory(path):
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                expandedDirs.insert(path)
                persistExpandedDirs()
                recomputeVisibleRowsOnly()
            }
            selectedRowPath = path
            selectedDirectoryPath = path
            return .handled

        case let .collapseDirectory(path):
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                expandedDirs.remove(path)
                persistExpandedDirs()
                recomputeVisibleRowsOnly()
            }
            selectedRowPath = path
            selectedDirectoryPath = path
            return .handled

        case let .toggleDirectory(path):
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                if expandedDirs.contains(path) {
                    expandedDirs.remove(path)
                } else {
                    expandedDirs.insert(path)
                }
                persistExpandedDirs()
                recomputeVisibleRowsOnly()
            }
            selectedRowPath = path
            selectedDirectoryPath = path
            return .handled

        case let .openFile(path):
            selectedRowPath = path
            let parent = OrbitMacFilesExplorerTreeLogic.parentDirectory(of: path)
            selectedDirectoryPath = parent.isEmpty ? nil : parent
            openFileInEditor(path)
            return .handled
        }
    }

    // MARK: - Drag-and-Drop Reparent & External Finder Drop

    private func handleDrop(
        providers: [NSItemProvider],
        ontoFolder targetFolderPath: String,
        scope: OrbitInspectorTabScopeContext
    ) -> Bool {
        let fileURLProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if !fileURLProviders.isEmpty {
            importDroppedFinderFiles(providers: fileURLProviders, ontoFolder: targetFolderPath, scope: scope)
            return true
        }

        let textProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) }
        guard !textProviders.isEmpty else { return false }
        reparentDroppedTreeItems(providers: textProviders, ontoFolder: targetFolderPath, scope: scope)
        return true
    }

    private func reparentDroppedTreeItems(
        providers: [NSItemProvider],
        ontoFolder targetFolderPath: String,
        scope: OrbitInspectorTabScopeContext
    ) {
        Task { @MainActor in
            var sourcePaths: [String] = []
            for provider in providers {
                let rawString: String? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                        if let str = item as? String {
                            continuation.resume(returning: str)
                        } else if let nsStr = item as? NSString {
                            continuation.resume(returning: nsStr as String)
                        } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                            continuation.resume(returning: str)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let rawString, let decoded = OrbitMacFilesExplorerTreeLogic.decodeDragPayload(rawString) {
                    sourcePaths.append(decoded)
                }
            }
            guard !sourcePaths.isEmpty else { return }
            let cleanTarget = OrbitMacFilesExplorerTreeLogic.normalizeRelativeDirectoryPath(targetFolderPath)
            var movedAny = false
            for sourcePath in sourcePaths {
                guard let destinationPath = OrbitMacFilesExplorerTreeLogic.reparentDestination(
                    sourcePath: sourcePath,
                    targetFolderPath: cleanTarget
                ) else {
                    continue
                }
                let isDir = isPathKnownDirectory(sourcePath)
                let ok = await renameEntryScoped(oldPath: sourcePath, newPath: destinationPath, scope: scope)
                if ok {
                    remapLocalTreeStateAfterRename(oldPath: sourcePath, newPath: destinationPath, isDirectory: isDir)
                    movedAny = true
                }
            }
            if movedAny {
                if !cleanTarget.isEmpty {
                    expandAncestors(of: cleanTarget)
                    expandedDirs.insert(cleanTarget)
                    persistExpandedDirs()
                }
                reloadScopedFiles(scope: scope)
                rebuildTreeAndRows(autoExpandTopLevel: false)
            }
        }
    }

    private func importDroppedFinderFiles(
        providers: [NSItemProvider],
        ontoFolder targetFolderPath: String,
        scope: OrbitInspectorTabScopeContext
    ) {
        guard scope.isLocalHost, let validCwd = scope.validCwd else {
            store.showToast(OrbitL10n.tr("Finder file drop is only supported on local workspaces"), style: .warning)
            return
        }
        let workspaceRootAbs = OrbitMacFilesExplorerTreeLogic.absolutePath(
            for: "",
            cwd: validCwd,
            expandTilde: true
        )
        let targetDirAbs = OrbitMacFilesExplorerTreeLogic.absolutePath(
            for: targetFolderPath,
            cwd: validCwd,
            expandTilde: true
        )
        guard !workspaceRootAbs.isEmpty, !targetDirAbs.isEmpty else { return }

        let cleanTarget = OrbitMacFilesExplorerTreeLogic.normalizeRelativeDirectoryPath(targetFolderPath)
        Task { @MainActor in
            var droppedURLs: [URL] = []
            for provider in providers {
                let resolved: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data,
                           let url = URL(dataRepresentation: data, relativeTo: nil) {
                            continuation.resume(returning: url)
                        } else if let url = item as? URL {
                            continuation.resume(returning: url)
                        } else if let nsurl = item as? NSURL {
                            continuation.resume(returning: nsurl as URL)
                        } else {
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let resolved, resolved.isFileURL {
                    droppedURLs.append(resolved)
                }
            }
            guard !droppedURLs.isEmpty else { return }

            let rootURL = URL(fileURLWithPath: workspaceRootAbs).standardizedFileURL
            let destDirURL = URL(fileURLWithPath: targetDirAbs, isDirectory: true).standardizedFileURL
            let outcome: (copiedCount: Int, errorMessage: String?) = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                guard destDirURL.path == rootURL.path || destDirURL.path.hasPrefix(rootURL.path + "/") else {
                    return (0, "Target folder is outside the active workspace")
                }
                do {
                    try fm.createDirectory(at: destDirURL, withIntermediateDirectories: true)
                } catch {
                    return (0, error.localizedDescription)
                }

                var existingNames = Set((try? fm.contentsOfDirectory(atPath: destDirURL.path)) ?? [])
                var copied = 0
                var lastError: String?

                for sourceURL in droppedURLs {
                    let stdSource = sourceURL.standardizedFileURL
                    guard fm.fileExists(atPath: stdSource.path) else { continue }
                    if destDirURL.path == stdSource.path || destDirURL.path.hasPrefix(stdSource.path + "/") {
                        lastError = "Cannot copy a folder into itself"
                        continue
                    }
                    let baseName = stdSource.lastPathComponent
                    guard !baseName.isEmpty, baseName != ".git" else { continue }
                    if stdSource.deletingLastPathComponent().path == destDirURL.path {
                        continue
                    }
                    let uniqueName = OrbitMacFilesExplorerTreeLogic.uniqueDestinationFilename(
                        desiredName: baseName,
                        existingNames: existingNames
                    )
                    let destURL = destDirURL.appendingPathComponent(uniqueName)
                    do {
                        try fm.copyItem(at: stdSource, to: destURL)
                        existingNames.insert(uniqueName)
                        copied += 1
                    } catch {
                        lastError = error.localizedDescription
                    }
                }
                return (copied, lastError)
            }.value

            if outcome.copiedCount > 0 {
                if !cleanTarget.isEmpty {
                    expandAncestors(of: cleanTarget)
                    expandedDirs.insert(cleanTarget)
                    persistExpandedDirs()
                }
                reloadScopedFiles(scope: scope)
                store.showToast(
                    outcome.copiedCount == 1
                        ? OrbitL10n.tr("Copied 1 item into workspace")
                        : OrbitL10n.fmt("Copied %d items into workspace", outcome.copiedCount),
                    style: .success
                )
            } else if let err = outcome.errorMessage {
                store.showToast(err, style: .error)
            }
        }
    }

    private func isPathKnownDirectory(_ path: String) -> Bool {
        if let row = visibleRows.first(where: { $0.path == path }) {
            return row.isDirectory
        }
        if createdEmptyDirs.contains(path) || expandedDirs.contains(path) {
            return true
        }
        let prefix = "\(path)/"
        return scopedRawFiles.contains(where: { $0.hasPrefix(prefix) })
    }

    // MARK: - Tree Construction & Scoped File Mutations

    private func rebuildTreeAndRows(autoExpandTopLevel: Bool) {
        let filteredFiles = filteredWorkspaceFiles
        let filteredEmptyDirs = OrbitMacFilesExplorerTreeLogic.filterHiddenPaths(
            Array(createdEmptyDirs),
            showHidden: preferences.showHiddenWorkspaceFiles
        )
        let nodes = OrbitFileTreeModel.buildFileTree(
            paths: filteredFiles,
            emptyDirs: filteredEmptyDirs,
            gitStatusByPath: gitStatusByPath
        )
        cachedTreeNodes = nodes
        if autoExpandTopLevel && nodes.count <= 6 {
            for node in nodes where node.isDirectory {
                expandedDirs.insert(node.path)
            }
            persistExpandedDirs()
        }
        recomputeVisibleRowsOnly()
    }

    private func recomputeVisibleRowsOnly() {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let next: [OrbitFileExplorerRow]
        if trimmed.isEmpty {
            next = OrbitMacFilesExplorerTreeLogic.flattenVisibleTree(
                nodes: cachedTreeNodes,
                expandedDirs: expandedDirs,
                dirtyDraftPaths: dirtyDraftPaths
            )
        } else {
            next = OrbitMacFilesExplorerTreeLogic.fuzzyFilterFiles(
                filteredWorkspaceFiles,
                query: trimmed,
                gitStatusByPath: gitStatusByPath,
                dirtyDraftPaths: dirtyDraftPaths,
                limit: 250
            )
        }
        if visibleRows != next {
            visibleRows = next
        }
    }

    private func handleRowTap(_ row: OrbitFileExplorerRow) {
        selectedRowPath = row.path
        treeFocused = true
        if row.isDirectory {
            selectedDirectoryPath = row.path
            OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                if expandedDirs.contains(row.path) {
                    expandedDirs.remove(row.path)
                } else {
                    expandedDirs.insert(row.path)
                }
                persistExpandedDirs()
                recomputeVisibleRowsOnly()
            }
        } else {
            let parent = OrbitMacFilesExplorerTreeLogic.parentDirectory(of: row.path)
            selectedDirectoryPath = parent.isEmpty ? nil : parent
            openFileInEditor(row.path)
        }
    }

    private func openFileInEditor(_ path: String) {
        let title = OrbitPathLogic.basename(path)
        store.openInspectorTab(
            .fileViewer,
            title: title.isEmpty ? path : title,
            targetId: path
        )
    }

    /// Adds a structured `OrbitMacRichAttachment` file chip AND inserts a properly quoted `@mention` token.
    private func insertMentionInComposer(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let base = OrbitPathLogic.basename(trimmed)

        if !store.activeRichAttachments.contains(where: { $0.referencePath == trimmed }) {
            store.addRichAttachment(
                OrbitMacRichAttachment(
                    kind: .file,
                    displayName: base.isEmpty ? trimmed : base,
                    referencePath: trimmed,
                    subtitle: trimmed
                )
            )
        }

        let token = OrbitMacFilesExplorerTreeLogic.formatQuotedFileMention(trimmed)
        let existing = store.composer.text
        if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.composer.text = "\(token) "
        } else if !existing.contains(token) {
            if existing.last?.isWhitespace == true {
                store.composer.text = "\(existing)\(token) "
            } else {
                store.composer.text = "\(existing) \(token) "
            }
        }
        store.scheduleComposerDraftPersist()
        store.showToast(OrbitL10n.fmt("Attached %@ to Composer", base.isEmpty ? trimmed : base), style: .info)
    }

    private func copyToPasteboard(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        store.showToast(label, style: .info)
    }

    private func openInExternalEditor(relativePath: String, scope: OrbitInspectorTabScopeContext) {
        if scope.isLocalHost, let validCwd = scope.validCwd {
            let absPath = OrbitMacFilesExplorerTreeLogic.absolutePath(
                for: relativePath,
                cwd: validCwd,
                expandTilde: true
            )
            let preferred = preferences.preferredExternalEditor
            if OrbitExternalEditorService.open(path: absPath, preferredEditorId: preferred.isEmpty ? nil : preferred) {
                return
            }
            if OrbitExternalEditorService.openLocalFileExternally(absPath) {
                return
            }
        }
        guard let desktop = store.desktopBridge,
              !scope.hostId.isEmpty,
              let validCwd = scope.validCwd else {
            store.showToast(OrbitL10n.tr("Unable to open file in external editor"), style: .warning)
            return
        }
        Task { @MainActor in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openLocalFileExternally(hostId: scope.hostId, cwd: validCwd, rawPath: relativePath)
                }
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func revealInFinder(relativePath: String, scope: OrbitInspectorTabScopeContext) {
        guard scope.isLocalHost, let validCwd = scope.validCwd else { return }
        let absPath = OrbitMacFilesExplorerTreeLogic.absolutePath(
            for: relativePath,
            cwd: validCwd,
            expandTilde: true
        )
        if !OrbitExternalEditorService.revealInFinder(absPath) {
            store.showToast(OrbitL10n.tr("File not found on local disk"), style: .warning)
        }
    }

    private func beginInlineAction(_ action: OrbitExplorerInlineAction) {
        inlineErrorText = nil
        inlineAction = action
        switch action {
        case let .createFile(parentDir):
            inlineDraftText = parentDir.isEmpty ? "" : "\(parentDir)/"
        case let .createFolder(parentDir):
            inlineDraftText = parentDir.isEmpty ? "" : "\(parentDir)/"
        case let .rename(oldPath, _):
            inlineDraftText = oldPath
        }
        inlineFieldFocused = true
    }

    private func cancelInlineAction() {
        inlineAction = nil
        inlineDraftText = ""
        inlineErrorText = nil
    }

    private func matchesActiveStoreScope(_ scope: OrbitInspectorTabScopeContext) -> Bool {
        let activeHost = store.fleet.selectedHostId ?? store.fleet.hosts.first?.hostId ?? ""
        return scope.hostId == activeHost
            && OrbitPathLogic.areCanonicalPathsEqual(scope.effectiveCwd, store.activeCwd)
    }

    private func createEntryScoped(
        relativePath: String,
        isDirectory: Bool,
        scope: OrbitInspectorTabScopeContext
    ) async -> Bool {
        if matchesActiveStoreScope(scope) {
            let ok = await store.createWorkspaceFileOrFolder(relativePath: relativePath, isDirectory: isDirectory)
            if ok { reloadScopedFiles(scope: scope) }
            return ok
        }
        guard let core = store.session?.core, !scope.hostId.isEmpty, let validCwd = scope.validCwd else {
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.createWorkspaceEntry(
                    req: FfiCreateWorkspaceEntryRequest(
                        hostId: scope.hostId,
                        cwd: validCwd,
                        path: relativePath,
                        isDir: isDirectory,
                        initialContent: isDirectory ? nil : ""
                    )
                )
            }
            reloadScopedFiles(scope: scope)
            return true
        } catch {
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private func renameEntryScoped(
        oldPath: String,
        newPath: String,
        scope: OrbitInspectorTabScopeContext
    ) async -> Bool {
        if matchesActiveStoreScope(scope) {
            let ok = await store.renameWorkspaceEntry(oldPath: oldPath, newPath: newPath)
            if ok { reloadScopedFiles(scope: scope) }
            return ok
        }
        guard let core = store.session?.core, !scope.hostId.isEmpty, let validCwd = scope.validCwd else {
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.renameWorkspaceEntry(
                    req: FfiRenameWorkspaceEntryRequest(
                        hostId: scope.hostId,
                        cwd: validCwd,
                        oldPath: oldPath,
                        newPath: newPath
                    )
                )
            }
            reloadScopedFiles(scope: scope)
            return true
        } catch {
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private func deleteEntryScoped(
        relativePath: String,
        scope: OrbitInspectorTabScopeContext
    ) async -> Bool {
        if matchesActiveStoreScope(scope) {
            let ok = await store.deleteWorkspaceEntry(relativePath: relativePath)
            if ok { reloadScopedFiles(scope: scope) }
            return ok
        }
        guard let core = store.session?.core, !scope.hostId.isEmpty, let validCwd = scope.validCwd else {
            return false
        }
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteWorkspaceEntry(
                    req: FfiDeleteWorkspaceEntryRequest(
                        hostId: scope.hostId,
                        cwd: validCwd,
                        path: relativePath
                    )
                )
            }
            reloadScopedFiles(scope: scope)
            return true
        } catch {
            store.showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private func commitInlineAction(scope: OrbitInspectorTabScopeContext) {
        guard let action = inlineAction, !isMutatingEntry else { return }
        guard let validated = OrbitMacFilesExplorerTreeLogic.validateRelativeEntryPath(inlineDraftText) else {
            inlineErrorText = OrbitL10n.tr("Invalid relative path (cannot be empty, absolute, or contain .. / .git)")
            return
        }
        isMutatingEntry = true
        inlineErrorText = nil

        Task { @MainActor in
            defer { isMutatingEntry = false }
            switch action {
            case .createFile:
                let ok = await createEntryScoped(relativePath: validated, isDirectory: false, scope: scope)
                if ok {
                    expandAncestors(of: validated)
                    persistExpandedDirs()
                    selectedRowPath = validated
                    cancelInlineAction()
                    openFileInEditor(validated)
                } else {
                    inlineErrorText = OrbitL10n.tr("Could not create file")
                }

            case .createFolder:
                let ok = await createEntryScoped(relativePath: validated, isDirectory: true, scope: scope)
                if ok {
                    createdEmptyDirs.insert(validated)
                    expandAncestors(of: validated)
                    expandedDirs.insert(validated)
                    persistExpandedDirs()
                    selectedDirectoryPath = validated
                    selectedRowPath = validated
                    rebuildTreeAndRows(autoExpandTopLevel: false)
                    cancelInlineAction()
                } else {
                    inlineErrorText = OrbitL10n.tr("Could not create folder")
                }

            case let .rename(oldPath, isDirectory):
                guard validated != oldPath else {
                    cancelInlineAction()
                    return
                }
                let ok = await renameEntryScoped(oldPath: oldPath, newPath: validated, scope: scope)
                if ok {
                    remapLocalTreeStateAfterRename(oldPath: oldPath, newPath: validated, isDirectory: isDirectory)
                    rebuildTreeAndRows(autoExpandTopLevel: false)
                    cancelInlineAction()
                } else {
                    inlineErrorText = OrbitL10n.tr("Could not rename entry")
                }
            }
        }
    }

    private func expandAncestors(of path: String) {
        for ancestor in OrbitMacFilesExplorerTreeLogic.ancestorDirectories(of: path) {
            expandedDirs.insert(ancestor)
        }
    }

    private func remapLocalTreeStateAfterRename(oldPath: String, newPath: String, isDirectory: Bool) {
        if isDirectory {
            createdEmptyDirs = Set(createdEmptyDirs.map {
                OrbitMacFilesExplorerTreeLogic.remapPathAfterRename($0, oldPath: oldPath, newPath: newPath, isDirectory: true) ?? $0
            })
            expandedDirs = Set(expandedDirs.map {
                OrbitMacFilesExplorerTreeLogic.remapPathAfterRename($0, oldPath: oldPath, newPath: newPath, isDirectory: true) ?? $0
            })
        }
        expandAncestors(of: newPath)
        persistExpandedDirs()
        if let sel = selectedDirectoryPath,
           let mappedSel = OrbitMacFilesExplorerTreeLogic.remapPathAfterRename(sel, oldPath: oldPath, newPath: newPath, isDirectory: isDirectory) {
            selectedDirectoryPath = mappedSel
        }
        if let rowSel = selectedRowPath,
           let mappedRow = OrbitMacFilesExplorerTreeLogic.remapPathAfterRename(rowSel, oldPath: oldPath, newPath: newPath, isDirectory: isDirectory) {
            selectedRowPath = mappedRow
        }
    }

    private func performDelete(_ row: OrbitFileExplorerRow, scope: OrbitInspectorTabScopeContext) async {
        let ok = await deleteEntryScoped(relativePath: row.path, scope: scope)
        guard ok else { return }

        if row.isDirectory {
            let deletedDirPrefix = "\(row.path)/"
            createdEmptyDirs = createdEmptyDirs.filter { $0 != row.path && !$0.hasPrefix(deletedDirPrefix) }
            expandedDirs = expandedDirs.filter { $0 != row.path && !$0.hasPrefix(deletedDirPrefix) }
            persistExpandedDirs()
            if let sel = selectedDirectoryPath, sel == row.path || sel.hasPrefix(deletedDirPrefix) {
                selectedDirectoryPath = nil
            }
            if let rowSel = selectedRowPath, rowSel == row.path || rowSel.hasPrefix(deletedDirPrefix) {
                selectedRowPath = nil
            }
            for openTab in store.sidePanel.tabs where openTab.kind == .fileViewer {
                if let target = openTab.targetId {
                    let normTarget = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(target, cwd: scope.validCwd)
                    if normTarget == row.path || normTarget.hasPrefix(deletedDirPrefix) {
                        store.sidePanel.closeTab(id: openTab.id)
                    }
                }
            }
        } else {
            if selectedRowPath == row.path {
                selectedRowPath = nil
            }
            for openTab in store.sidePanel.tabs where openTab.kind == .fileViewer {
                if let target = openTab.targetId,
                   OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                       requestedPath: target,
                       candidatePath: row.path,
                       cwd: scope.validCwd
                   ) {
                    store.sidePanel.closeTab(id: openTab.id)
                }
            }
        }

        reloadScopedFiles(scope: scope)
        rebuildTreeAndRows(autoExpandTopLevel: false)
    }
}
