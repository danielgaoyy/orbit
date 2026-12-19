import AppKit
import AVFoundation
import AVKit
import Foundation
import OrbitAppleLogic
import PDFKit
import SwiftUI

// MARK: - Markdown View Mode

private enum OrbitMarkdownViewMode: String, CaseIterable, Equatable {
    case preview
    case split
    case source
    case edit

    var label: String {
        switch self {
        case .preview: return OrbitL10n.tr("Preview")
        case .split: return OrbitL10n.tr("Split")
        case .source: return OrbitL10n.tr("Code")
        case .edit: return OrbitL10n.tr("Edit")
        }
    }
}

// MARK: - Main Rich Multi-Modality File Viewer & Code Editor (`P1-INSP-05`, Quiet Precision)

public struct OrbitMacCodeEditorView: View {
    @Bindable var store: OrbitMacAppStore
    @Bindable var preferences: OrbitMacWindowPreferences
    public let path: String
    public var focusLine: Int?
    public var focusEndLine: Int?
    public var focusColumn: Int?
    public var focusNonce: UInt64
    var tab: OrbitSidePanelTab? = nil
    var paneSlot: Int = 0

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Core buffer & editing state (Calm Read-Only View Mode by default!)
    @State private var loadedFile: FfiWorkspaceFile? = nil
    @State private var documentBox = OrbitCodeEditorDocumentBox()
    @State private var externalDocumentVersion: Int = 0
    @State private var cursorState = OrbitCodeEditorCursorState()
    @State private var loadedEtag: String?
    @State private var hydratedFileSignature: String = ""
    @State private var detectedLineEnding: OrbitLineEnding = .lf
    @State private var isDirty: Bool = false
    @State private var isSaving: Bool = false
    @State private var isEditingMode: Bool = false
    @State private var markdownViewMode: OrbitMarkdownViewMode = .preview
    @State private var conflictBanner: String?
    @State private var showReloadDiscardConfirm: Bool = false
    @State private var cursorRequest: OrbitCodeEditorCursorRequest?
    @State private var findBarRequestNonce: UInt64 = 0
    @State private var focusEditorNonce: UInt64 = 0
    @State private var activeFocusRange: ClosedRange<Int>? = nil
    @State private var lastHandledFocusSignature: String = ""

    // Progressive / Lazy 250-Line Chunk Syntax Highlighting State
    @State private var highlightedLines: [FfiHighlightedLine] = []
    @State private var highlightedByLineNumber: [Int: FfiHighlightedLine] = [:]
    @State private var completedHighlightChunks: Set<Int> = []
    @State private var inFlightHighlightChunks: Set<Int> = []
    @State private var highlightRevision: UInt64 = 0

    // Markdown preview cache + Find bar
    @State private var markdownBlocks: [FfiRichBlock] = []
    @State private var markdownRouter = OrbitMacStageActionRouter()
    @State private var isMarkdownFindBarOpen: Bool = false
    @State private var markdownFindQuery: String = ""
    @FocusState private var markdownFindFieldFocused: Bool

    // Go-to-Line (`⌃G`) & Document Symbol Outline (`⌘⇧O`)
    @State private var isGoToLineOpen: Bool = false
    @State private var goToLineDraft: String = ""
    @FocusState private var goToLineFieldFocused: Bool
    @State private var isSymbolOutlineOpen: Bool = false
    @State private var symbolOutlineQuery: String = ""
    @State private var symbolOutlineItems: [OrbitDocumentSymbolItem] = []
    @State private var symbolOutlineIsFromLsp: Bool = false
    @State private var isLoadingSymbols: Bool = false
    @FocusState private var symbolOutlineFieldFocused: Bool

    // Multi-modality asset state (Image / PDF / AVKit / ANSI Log)
    @State private var resolvedMediaURL: URL? = nil
    @State private var loadedImage: NSImage? = nil
    @State private var imageZoom: CGFloat = 1.0
    @State private var loadedPDF: PDFDocument? = nil
    @State private var pdfCurrentPage: Int = 1
    @State private var pdfPageCount: Int = 0
    @State private var pdfNavToken: Int = 0
    @State private var pdfNavDelta: Int = 0
    @State private var avPlayer: AVPlayer? = nil
    @State private var avPlaybackSeconds: Double = 0
    @State private var avTimeObserver: Any? = nil
    @State private var mediaLoadError: String? = nil
    @State private var isLoadingMedia: Bool = false
    @State private var isAnsiTailFollow: Bool = false
    @State private var ansiTailTask: Task<Void, Never>? = nil

    // Full Interactive LSP state
    @State private var diagnostics: [OrbitEditorDiagnostic] = []
    @State private var isDiagnosticsDrawerOpen: Bool = false
    @State private var diagnosticsSeverityFilter: String = "all"
    @State private var gutterDiagnosticPopover: (line: Int, items: [OrbitEditorDiagnostic])? = nil
    @State private var lspHoverResult: OrbitLspHoverResult? = nil
    @State private var lspDefinitions: [OrbitLspLocationResult] = []
    @State private var lspReferences: [OrbitLspLocationResult] = []
    @State private var isReferencesOverlayOpen: Bool = false
    @State private var lspCompletions: [OrbitLspCompletionResult] = []
    @State private var isCompletionsOverlayOpen: Bool = false
    @State private var lspCodeActions: [OrbitLspCodeActionItem] = []
    @State private var isCodeActionsOpen: Bool = false
    @State private var isApplyingCodeAction: Bool = false
    @State private var lspServers: [OrbitLspServerStatusItem] = []
    @State private var isLspServersPopoverPresented: Bool = false
    @State private var isLoadingLspServers: Bool = false
    @State private var restartingServerIds: Set<String> = []
    @State private var isRenameSheetPresented: Bool = false
    @State private var renameSymbolDraft: String = ""
    @State private var renameTargetLine: UInt32 = 1
    @State private var renameTargetCol: UInt32 = 1
    @State private var isLspBusy: Bool = false

    // Inline AI Edit state (`⌘⇧E`)
    @State private var isInlineAiEditOpen: Bool = false
    @State private var inlineAiInstruction: String = ""
    @State private var inlineAiStartLine: Int = 1
    @State private var inlineAiEndLine: Int = 1
    @State private var inlineAiOriginalCode: String = ""
    @State private var inlineAiProposedCode: String? = nil
    @State private var isInlineAiRunning: Bool = false
    @FocusState private var inlineAiInputFocused: Bool

    // FIM Ghost Text & Settings state
    @State private var fimSettings = OrbitFimSettingsModel()
    @State private var isFimSettingsPresented: Bool = false
    @State private var isSavingFimSettings: Bool = false
    @State private var fimGhostText: String? = nil
    @State private var fimGhostAnchorOffset: Int? = nil
    @State private var preserveFimGhostOnNextEdit: Bool = false
    @State private var lastFimTelemetry: OrbitFimTelemetry? = nil

    // Background Tasks
    @State private var diagnosticsTask: Task<Void, Never>? = nil
    @State private var fimTask: Task<Void, Never>? = nil
    @State private var saveTask: Task<Void, Never>? = nil
    @State private var highlightTask: Task<Void, Never>? = nil
    @State private var progressiveChunksTask: Task<Void, Never>? = nil
    @State private var draftSyncTask: Task<Void, Never>? = nil
    @State private var lspActionTask: Task<Void, Never>? = nil
    @State private var inlineAiTask: Task<Void, Never>? = nil
    @State private var focusClearTask: Task<Void, Never>? = nil
    @State private var symbolOutlineTask: Task<Void, Never>? = nil
    @State private var lspServersTask: Task<Void, Never>? = nil
    @State private var markdownPreviewRefreshTask: Task<Void, Never>? = nil

    public init(
        store: OrbitMacAppStore,
        preferences: OrbitMacWindowPreferences,
        path: String,
        focusLine: Int? = nil,
        focusEndLine: Int? = nil,
        focusColumn: Int? = nil,
        focusNonce: UInt64 = 0,
        tab: OrbitSidePanelTab? = nil,
        paneSlot: Int = 0
    ) {
        self.store = store
        self.preferences = preferences
        self.path = path
        self.focusLine = focusLine
        self.focusEndLine = focusEndLine
        self.focusColumn = focusColumn
        self.focusNonce = focusNonce
        self.tab = tab
        self.paneSlot = paneSlot
    }

    private var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    private var normalizedRelPath: String {
        let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(path, cwd: scope.effectiveCwd)
        return rel.isEmpty ? path : rel
    }

    private var isFocusedFilePane: Bool {
        OrbitInspectorTabScopeContext.isSlotFocused(paneSlot: paneSlot, store: store)
    }

    private var draftKey: String {
        let sc = scope
        return OrbitMacAppStore.filePreviewCacheKey(
            hostId: sc.hostId,
            cwd: sc.effectiveCwd,
            path: normalizedRelPath
        )
    }

    private var rawDraftKey: String {
        let sc = scope
        return OrbitMacAppStore.filePreviewCacheKey(
            hostId: sc.hostId,
            cwd: sc.effectiveCwd,
            path: path
        )
    }

    private var matchingTab: OrbitSidePanelTab? {
        if let tab { return tab }
        let sc = scope
        if let active = store.sidePanel.activeTab,
           active.kind == .fileViewer,
           let target = active.targetId,
           OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(requestedPath: path, candidatePath: target, cwd: sc.effectiveCwd) {
            return active
        }
        return store.sidePanel.tabs.first(where: {
            guard $0.kind == .fileViewer, let target = $0.targetId else { return false }
            return OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(requestedPath: path, candidatePath: target, cwd: sc.effectiveCwd)
        })
    }

    private var effectiveFocusTarget: (line: Int, endLine: Int, col: Int, nonce: UInt64)? {
        if let currentTab = matchingTab, let tabLine = currentTab.focusLine, tabLine > 0 {
            let nonce = max(focusNonce, currentTab.focusNonce)
            return (tabLine, max(tabLine, currentTab.focusEndLine ?? tabLine), max(1, currentTab.focusColumn ?? 1), nonce)
        }
        if let explicitLine = focusLine, explicitLine > 0 {
            return (explicitLine, max(explicitLine, focusEndLine ?? explicitLine), max(1, focusColumn ?? 1), focusNonce)
        }
        return nil
    }

    private func matchesCurrentPath(_ candidate: FfiWorkspaceFile) -> Bool {
        OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
            requestedPath: path,
            candidatePath: candidate.path,
            resolvedCandidatePath: candidate.resolvedPath,
            cwd: scope.effectiveCwd
        )
    }

    /// Normalized workspace-relative & suffix path matching (`P1-INSP-05`) — never spins forever
    /// when requested path is absolute (`/Users/x/repo/src/main.rs`) and daemon returns `src/main.rs`!
    private var activeFile: FfiWorkspaceFile? {
        if let loadedFile, matchesCurrentPath(loadedFile) {
            return loadedFile
        }
        if let cached = store.ui.filePreviewsByKey[draftKey], matchesCurrentPath(cached) {
            return cached
        }
        if rawDraftKey != draftKey,
           let cachedRaw = store.ui.filePreviewsByKey[rawDraftKey],
           matchesCurrentPath(cachedRaw) {
            return cachedRaw
        }
        let sc = scope
        let prefix = "\(sc.hostId)::\(sc.effectiveCwd)::"
        for (key, candidate) in store.ui.filePreviewsByKey where key.hasPrefix(prefix) {
            if matchesCurrentPath(candidate) {
                return candidate
            }
        }
        if let preview = store.activeFilePreview,
           preview.hostId == sc.hostId,
           matchesCurrentPath(preview) {
            return preview
        }
        return nil
    }

    private var activeFileLoadError: String? {
        let sc = scope
        if let err = store.filePreviewError(hostId: sc.hostId, cwd: sc.effectiveCwd, path: normalizedRelPath) {
            return err
        }
        if normalizedRelPath != path,
           let err = store.filePreviewError(hostId: sc.hostId, cwd: sc.effectiveCwd, path: path) {
            return err
        }
        return nil
    }

    private var modality: OrbitFileViewerModality {
        OrbitCodeEditorLogic.classifyModality(path: normalizedRelPath, file: activeFile)
    }

    private var isCodeCanvasVisible: Bool {
        switch modality {
        case .code:
            return true
        case .markdown:
            return markdownViewMode != .preview
        case .ansiLog:
            return isEditingMode
        default:
            return false
        }
    }

    private var isCurrentBufferEditable: Bool {
        guard activeFile?.writable == true else { return false }
        switch modality {
        case .markdown:
            return markdownViewMode == .edit || markdownViewMode == .split
        case .code, .ansiLog:
            return isEditingMode
        default:
            return false
        }
    }

    private var scopedGitReview: FfiGitReview? {
        let sc = scope
        return store.gitReview(hostId: sc.hostId, cwd: sc.validCwd, staged: false)
    }

    private var isFileInGitDiff: Bool {
        guard let review = scopedGitReview else { return false }
        let sc = scope
        return review.changedFiles.contains {
            OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: path,
                candidatePath: $0.path,
                cwd: sc.effectiveCwd
            )
        }
    }

    private var gitMarkersByLine: [Int: OrbitGutterGitMarker] {
        OrbitCodeEditorLogic.extractGitGutterMarkers(
            path: path,
            cwd: scope.effectiveCwd,
            review: scopedGitReview
        )
    }

    private var errorCount: Int {
        diagnostics.filter(\.isError).count
    }

    private var warningCount: Int {
        diagnostics.filter(\.isWarning).count
    }

    private var effectiveFimLatencyMs: Int? {
        store.workbench.lastFimLatencyMs ?? lastFimTelemetry?.latencyMs
    }

    private var effectiveFimSource: String? {
        store.workbench.lastFimSource ?? lastFimTelemetry?.source
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let file = activeFile
        let currentModality = modality

        VStack(spacing: 0) {
            editorHeader(file: file, modality: currentModality, scope: sc, palette: palette)

            if showReloadDiscardConfirm {
                OrbitInspectorInlineConfirmBar(
                    message: OrbitL10n.fmt("Discard unsaved changes to \"%@\" and reload from disk?", OrbitPathLogic.basename(path)),
                    confirmTitle: OrbitL10n.tr("Reload & Discard"),
                    isDestructive: true,
                    palette: palette,
                    onConfirm: {
                        showReloadDiscardConfirm = false
                        Task { @MainActor in
                            await performReloadFromDisk()
                        }
                    },
                    onCancel: {
                        showReloadDiscardConfirm = false
                    }
                )
            }

            if let conflictBanner {
                conflictBannerStrip(message: conflictBanner, palette: palette)
                OrbitMacHairline()
            }

            if isInlineAiEditOpen {
                inlineAiEditBar(palette: palette)
                OrbitMacHairline()
            }

            ZStack(alignment: .topTrailing) {
                mainViewport(file: file, modality: currentModality, palette: palette)

                VStack(alignment: .trailing, spacing: 8) {
                    if isGoToLineOpen {
                        goToLineFloatingBar(palette: palette)
                    }
                    if isSymbolOutlineOpen {
                        symbolOutlineOverlayCard(palette: palette)
                    }
                    if isCodeActionsOpen {
                        lspCodeActionsOverlayCard(palette: palette)
                    }
                    if let hover = lspHoverResult {
                        lspHoverOverlayCard(hover: hover, palette: palette)
                    }
                    if lspDefinitions.count > 1 {
                        lspDefinitionsPickerCard(locations: lspDefinitions, palette: palette)
                    }
                    if isCompletionsOverlayOpen && !lspCompletions.isEmpty {
                        lspCompletionsOverlayCard(items: lspCompletions, palette: palette)
                    }
                    if let gutterDiag = gutterDiagnosticPopover {
                        gutterDiagnosticOverlayCard(line: gutterDiag.line, items: gutterDiag.items, palette: palette)
                    }
                    if let ghost = fimGhostText, ghost.contains("\n") {
                        multilineFimHintCard(ghost: ghost, palette: palette)
                    }
                }
                .padding(10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isReferencesOverlayOpen {
                OrbitMacHairline()
                lspReferencesDrawer(palette: palette)
            }

            if isDiagnosticsDrawerOpen && !diagnostics.isEmpty {
                OrbitMacHairline()
                lspDiagnosticsDrawer(palette: palette)
            }
        }
        .background(palette.canvas)
        .sheet(isPresented: $isRenameSheetPresented) {
            renameSymbolSheet(palette: palette)
        }
        .popover(isPresented: $isFimSettingsPresented, arrowEdge: .bottom) {
            OrbitMacFimSettingsPopoverView(
                settings: $fimSettings,
                lastLatencyMs: effectiveFimLatencyMs,
                lastSource: effectiveFimSource,
                isSaving: isSavingFimSettings,
                palette: palette,
                onSave: { next in saveFimSettings(next) }
            )
        }
        .popover(isPresented: $isLspServersPopoverPresented, arrowEdge: .bottom) {
            OrbitMacLspServersPopoverView(
                servers: lspServers,
                isLoading: isLoadingLspServers,
                restartingServerIds: restartingServerIds,
                palette: palette,
                onRefresh: { refreshLspServers() },
                onRestart: { serverId in restartLspServer(serverId: serverId) }
            )
        }
        .task(id: "\(sc.hostId)::\(sc.effectiveCwd)::\(path)") {
            await initializeForCurrentPath()
        }
        .onChange(of: store.ui.filePreviewsByKey[draftKey]) { _, updated in
            if let updated, matchesCurrentPath(updated) {
                loadedFile = updated
                hydrateFromLoadedFile(force: false)
            }
        }
        .onChange(of: store.ui.filePreviewsByKey[rawDraftKey]) { _, updated in
            if let updated, matchesCurrentPath(updated) {
                loadedFile = updated
                hydrateFromLoadedFile(force: false)
            }
        }
        .onChange(of: matchingTab?.focusNonce) { _, _ in
            applyPendingFocusTargetIfNeeded()
        }
        .onChange(of: matchingTab?.focusLine) { _, _ in
            applyPendingFocusTargetIfNeeded()
        }
        .onChange(of: focusNonce) { _, _ in
            applyPendingFocusTargetIfNeeded()
        }
        .onChange(of: store.workbench.editorSaveFileNonce) { _, _ in
            guard isFocusedFilePane else { return }
            saveFile(forceOverwrite: false)
        }
        .onChange(of: store.workbench.editorToggleEditNonce) { _, _ in
            guard isFocusedFilePane else { return }
            toggleEditModeFromShortcut()
        }
        .onChange(of: store.workbench.inspectorFindFocusNonce) { _, _ in
            guard isFocusedFilePane else { return }
            handleInspectorFindShortcut()
        }
        .onChange(of: store.ui.staleFileKeys.contains(draftKey)) { _, isStale in
            if isStale && !isDirty {
                silentlyRevalidateIfClean()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            silentlyRevalidateIfClean()
        }
        .onChange(of: isAnsiTailFollow) { _, enabled in
            updateAnsiTailPolling(enabled: enabled)
        }
        .onDisappear {
            flushDirtyDraftImmediatelyIfNeeded()
            cancelAllTasks()
            teardownAVPlayer()
        }
    }

    // MARK: - Single Crisp 36pt Quiet Header (`OrbitInspectorPaneHeader`)

    @ViewBuilder
    private func editorHeader(
        file: FfiWorkspaceFile?,
        modality: OrbitFileViewerModality,
        scope: OrbitInspectorTabScopeContext,
        palette: OrbitPalette
    ) -> some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(forPath: normalizedRelPath, isDirectory: false)
        let supportsTextEditing = (modality == .code || modality == .markdown || modality == .ansiLog) && (file?.writable == true)

        OrbitInspectorPaneHeader(palette: palette) {
            Image(systemName: iconInfo.symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(iconInfo.tone.color(in: palette))

            clickablePathBreadcrumbs(palette: palette)
                .layoutPriority(2)

            if isDirty {
                Circle()
                    .fill(palette.warning)
                    .frame(width: 6, height: 6)
                    .help(OrbitL10n.tr("Unsaved changes"))
            }

            if errorCount > 0 || warningCount > 0 {
                Button {
                    OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
                        isDiagnosticsDrawerOpen.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(errorCount > 0 ? palette.danger : palette.warning)
                            .frame(width: 5, height: 5)
                        Text("\(errorCount > 0 ? errorCount : warningCount)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(errorCount > 0 ? palette.danger : palette.warning)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 20)
                    .background(
                        (errorCount > 0 ? palette.danger : palette.warning).opacity(0.12),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Toggle LSP Diagnostics"))
            }

            Spacer(minLength: 4)

            if file != nil && (modality == .markdown || modality == .ansiLog || modality == .code) {
                modeToggleControl(
                    modality: modality,
                    writable: file?.writable == true,
                    palette: palette
                )
            }

            if supportsTextEditing && isDirty {
                Button {
                    saveFile(forceOverwrite: false)
                } label: {
                    Text(isSaving ? OrbitL10n.tr("Saving…") : OrbitL10n.tr("Save"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(palette.primary, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isSaving)
                .help(OrbitL10n.tr("Save (⌘S)"))
            }

            moreActionsMenu(
                file: file,
                scope: scope,
                supportsTextEditing: supportsTextEditing,
                palette: palette
            )
        }
    }

    @ViewBuilder
    private func clickablePathBreadcrumbs(palette: OrbitPalette) -> some View {
        let segments = OrbitCodeEditorLogic.breadcrumbSegments(for: normalizedRelPath)
        let dirSegments = segments.filter(\.isDirectory)
        let fileName = segments.last?.name ?? OrbitPathLogic.basename(normalizedRelPath)

        HStack(spacing: 3) {
            if !dirSegments.isEmpty {
                Menu {
                    ForEach(dirSegments) { segment in
                        Button {
                            revealDirectoryInFilesExplorer(segment.fullPath)
                        } label: {
                            Label(segment.fullPath, systemImage: "folder")
                        }
                    }
                } label: {
                    HStack(spacing: 2) {
                        Text(dirSegments.count == 1 ? dirSegments[0].name : "…/\(dirSegments.last?.name ?? "")")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.fgMuted)
                            .lineLimit(1)
                            .frame(maxWidth: 86, alignment: .trailing)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(palette.fgFaint)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(OrbitL10n.tr("Reveal Folder in Files"))
            }

            Text(fileName.isEmpty ? normalizedRelPath : fileName)
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(3)
        }
        .frame(minWidth: 64, alignment: .leading)
    }

    private func revealDirectoryInFilesExplorer(_ folderPath: String) {
        store.workbench.filesRevealDirectoryPath = folderPath
        store.openInspectorTab(.files, title: OrbitL10n.tr("Files"))
    }

    @ViewBuilder
    private func modeToggleControl(
        modality: OrbitFileViewerModality,
        writable: Bool,
        palette: OrbitPalette
    ) -> some View {
        if modality == .markdown {
            let segments: [OrbitInspectorSegmentedControl<OrbitMarkdownViewMode>.Segment] = writable
                ? [
                    .init(value: .preview, label: OrbitL10n.tr("Preview")),
                    .init(value: .edit, label: OrbitL10n.tr("Edit")),
                ]
                : [
                    .init(value: .preview, label: OrbitL10n.tr("Preview")),
                    .init(value: .source, label: OrbitL10n.tr("Code")),
                ]
            OrbitInspectorSegmentedControl(
                segments: segments,
                selection: Binding(
                    get: {
                        if !writable && markdownViewMode == .edit { return .source }
                        if markdownViewMode == .split || markdownViewMode == .source {
                            return writable ? .edit : .source
                        }
                        return markdownViewMode
                    },
                    set: { setMarkdownViewMode($0) }
                ),
                palette: palette
            )
            .help(OrbitL10n.tr("Toggle View / Edit (⌘E)"))
        } else if writable {
            let viewLabel = (modality == .ansiLog) ? OrbitL10n.tr("Log") : OrbitL10n.tr("View")
            OrbitInspectorSegmentedControl(
                segments: [
                    .init(value: false, label: viewLabel),
                    .init(value: true, label: OrbitL10n.tr("Edit")),
                ],
                selection: Binding(
                    get: { isEditingMode },
                    set: { setEditingMode($0) }
                ),
                palette: palette
            )
            .help(OrbitL10n.tr("Toggle View / Edit (⌘E)"))
        } else {
            Text(OrbitL10n.tr("Read-only"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgFaint)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(palette.subtleFill, in: Capsule())
        }
    }

    @ViewBuilder
    private func moreActionsMenu(
        file: FfiWorkspaceFile?,
        scope: OrbitInspectorTabScopeContext,
        supportsTextEditing: Bool,
        palette: OrbitPalette
    ) -> some View {
        Menu {
            if modality == .code || modality == .markdown || modality == .ansiLog {
                Section(
                    "Ln \(cursorState.line), Col \(cursorState.column) · \(detectedLineEnding.rawValue) · \(OrbitCodeEditorLogic.formatByteCount(file?.sizeBytes ?? UInt64(documentBox.text.utf8.count)))"
                ) {
                    Button {
                        handleInspectorFindShortcut()
                    } label: {
                        Label(OrbitL10n.tr("Find in File… (⌘F)"), systemImage: "magnifyingglass")
                    }
                    Button {
                        openGoToLineBar()
                    } label: {
                        Label(OrbitL10n.tr("Go to Line… (⌃G)"), systemImage: "arrow.right.to.line")
                    }
                    if modality == .code || modality == .markdown {
                        Button {
                            openSymbolOutline()
                        } label: {
                            Label(OrbitL10n.tr("Document Symbols… (⌘⇧O)"), systemImage: "list.bullet.indent")
                        }
                    }
                    if modality == .markdown {
                        Button {
                            setMarkdownViewMode(markdownViewMode == .split ? .preview : .split)
                        } label: {
                            Label(
                                markdownViewMode == .split
                                    ? OrbitL10n.tr("Exit Split Preview")
                                    : OrbitL10n.tr("Side-by-Side Markdown Split"),
                                systemImage: "rectangle.split.2x1"
                            )
                        }
                    }
                    Button {
                        preferences.editorWordWrap.toggle()
                    } label: {
                        Label(
                            preferences.editorWordWrap ? OrbitL10n.tr("Disable Word Wrap") : OrbitL10n.tr("Enable Word Wrap"),
                            systemImage: preferences.editorWordWrap ? "checkmark.circle" : "text.word.spacing"
                        )
                    }
                }
            }

            if isFileInGitDiff {
                Button {
                    store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: normalizedRelPath)
                } label: {
                    Label(OrbitL10n.tr("View Git Diff"), systemImage: "arrow.left.arrow.right")
                }
            }

            if isCodeCanvasVisible {
                Divider()
                if supportsTextEditing {
                    Button {
                        if !isEditingMode {
                            setEditingMode(true)
                        }
                        openInlineAiEdit()
                    } label: {
                        Label(OrbitL10n.tr("Inline AI Edit… (⌘⇧E)"), systemImage: "sparkles")
                    }
                }

                Menu(OrbitL10n.tr("Language Server (LSP)")) {
                    Button {
                        triggerLspHover(line: cursorState.line, col: cursorState.column)
                    } label: {
                        Label(OrbitL10n.tr("Hover Documentation (⌘I)"), systemImage: "info.circle")
                    }
                    Button {
                        triggerLspDefinition(line: cursorState.line, col: cursorState.column)
                    } label: {
                        Label(OrbitL10n.tr("Go to Definition (F12)"), systemImage: "arrow.turn.down.right")
                    }
                    Button {
                        triggerLspReferences(line: cursorState.line, col: cursorState.column)
                    } label: {
                        Label(OrbitL10n.tr("Find References (⇧F12)"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    if isCurrentBufferEditable {
                        Button {
                            triggerLspCodeActions(line: cursorState.line, col: cursorState.column)
                        } label: {
                            Label(OrbitL10n.tr("Quick Fix / Refactor… (⌘.)"), systemImage: "lightbulb")
                        }
                        Button {
                            triggerLspCompletions(line: cursorState.line, col: cursorState.column)
                        } label: {
                            Label(OrbitL10n.tr("Code Completions (⌃Space)"), systemImage: "text.badge.star")
                        }
                        Button {
                            beginLspRename(line: cursorState.line, col: cursorState.column)
                        } label: {
                            Label(OrbitL10n.tr("Rename Symbol… (F2)"), systemImage: "pencil.line")
                        }
                        Button {
                            triggerLspFormat()
                        } label: {
                            Label(OrbitL10n.tr("Format Document (⇧⌥F)"), systemImage: "text.alignleft")
                        }
                    }
                    Divider()
                    Button {
                        refreshDiagnostics()
                        isDiagnosticsDrawerOpen = true
                    } label: {
                        Label(
                            diagnostics.isEmpty
                                ? OrbitL10n.tr("Check Diagnostics")
                                : OrbitL10n.fmt("Diagnostics (%d)", diagnostics.count),
                            systemImage: "stethoscope"
                        )
                    }
                    Button {
                        isLspServersPopoverPresented = true
                        refreshLspServers()
                    } label: {
                        Label(OrbitL10n.tr("LSP Server Status…"), systemImage: "server.rack")
                    }
                }

                Button {
                    isFimSettingsPresented = true
                    loadFimSettingsFromHost()
                } label: {
                    Label(OrbitL10n.tr("FIM Autocomplete Settings…"), systemImage: "wand.and.stars")
                }
            }

            Divider()

            Button {
                askSideQuestionAboutFile()
            } label: {
                Label(
                    cursorState.selectedCharCount > 0
                        ? OrbitL10n.tr("Ask /btw About Selection")
                        : OrbitL10n.tr("Ask /btw About File"),
                    systemImage: "bubble.left.and.text.bubble.right"
                )
            }

            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(normalizedRelPath, forType: .string)
                store.showToast(OrbitL10n.tr("Copied relative path"), style: .info)
            } label: {
                Label(OrbitL10n.tr("Copy Relative Path"), systemImage: "doc.on.doc")
            }

            if modality == .code || modality == .markdown || modality == .ansiLog {
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(documentBox.text, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied file content"), style: .info)
                } label: {
                    Label(OrbitL10n.tr("Copy File Content"), systemImage: "doc.on.clipboard")
                }
            }

            Divider()

            Button {
                saveFileAsWithPanel(scope: scope)
            } label: {
                Label(OrbitL10n.tr("Save As…"), systemImage: "square.and.arrow.down.on.square")
            }

            Button {
                openCurrentFileExternally(scope: scope)
            } label: {
                Label(OrbitL10n.tr("Open in External Editor"), systemImage: "arrow.up.right.square")
            }

            if scope.isLocalHost,
               OrbitInspectorTabScopeContext.localFilesystemPath(for: path, tab: tab, store: store) != nil {
                Button {
                    revealCurrentFileInFinder()
                } label: {
                    Label(OrbitL10n.tr("Reveal in Finder"), systemImage: "folder")
                }
            }

            Divider()

            Button {
                reloadFileFromDisk()
            } label: {
                Label(OrbitL10n.tr("Reload from Disk"), systemImage: "arrow.clockwise")
            }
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
        .help(OrbitL10n.tr("File Actions"))
    }

    // MARK: - Conflict Banner & Inline AI Edit Bar

    @ViewBuilder
    private func conflictBannerStrip(message: String, palette: OrbitPalette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(palette.warning)
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(2)
            Spacer(minLength: 6)
            Button(OrbitL10n.tr("Copy Mine")) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(
                    OrbitCodeEditorLogic.applyLineEnding(documentBox.text, lineEnding: detectedLineEnding),
                    forType: .string
                )
                store.showToast(OrbitL10n.tr("Copied your edits to clipboard"), style: .info)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Reload")) {
                self.conflictBanner = nil
                Task { @MainActor in
                    await performReloadFromDisk()
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button(OrbitL10n.tr("Overwrite")) {
                saveFile(forceOverwrite: true)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.warning)
            .controlSize(.mini)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.warning.opacity(0.11))
    }

    @ViewBuilder
    private func inlineAiEditBar(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(
                    inlineAiStartLine == inlineAiEndLine
                        ? OrbitL10n.fmt("Inline AI Edit · Line %d", inlineAiStartLine)
                        : OrbitL10n.fmt("Inline AI Edit · Lines %d–%d", inlineAiStartLine, inlineAiEndLine)
                )
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(
                    systemName: "xmark",
                    palette: palette,
                    size: 18,
                    iconSize: 9,
                    tooltip: OrbitL10n.tr("Close")
                ) {
                    closeInlineAiEdit()
                }
            }

            HStack(spacing: 8) {
                TextField(OrbitL10n.tr("Describe edit for selected code…"), text: $inlineAiInstruction)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
                    .focused($inlineAiInputFocused)
                    .onSubmit { executeInlineAiEdit() }
                    .onExitCommand { closeInlineAiEdit() }
                    .disabled(isInlineAiRunning)

                Button {
                    executeInlineAiEdit()
                } label: {
                    if isInlineAiRunning {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(OrbitL10n.tr("Generate"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isInlineAiRunning || inlineAiInstruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let proposed = inlineAiProposedCode {
                let diffRows = OrbitInlineEditDiffRow.compute(original: inlineAiOriginalCode, proposed: proposed)
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(diffRows) { row in
                            HStack(spacing: 6) {
                                Text(row.kind == .removed ? "-" : (row.kind == .added ? "+" : " "))
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(
                                        row.kind == .removed ? palette.removed
                                            : (row.kind == .added ? palette.added : palette.fgFaint)
                                    )
                                    .frame(width: 12)
                                Text(row.text.isEmpty ? " " : row.text)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 1)
                            .background(
                                row.kind == .removed ? palette.removed.opacity(0.14)
                                    : (row.kind == .added ? palette.added.opacity(0.14) : Color.clear)
                            )
                        }
                    }
                }
                .frame(maxHeight: 160)
                .background(palette.code, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.hairline, lineWidth: 0.5)
                )

                HStack(spacing: 8) {
                    Spacer()
                    Button(OrbitL10n.tr("Reject")) {
                        inlineAiProposedCode = nil
                    }
                    .controlSize(.small)

                    Button(OrbitL10n.tr("Accept Edit")) {
                        acceptInlineAiProposal(proposed)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        .padding(10)
        .background(palette.drawer)
    }

    // MARK: - Multi-Modality Main Viewport (`P1-INSP-05` Error + Retry Handling)

    @ViewBuilder
    private func mainViewport(
        file: FfiWorkspaceFile?,
        modality: OrbitFileViewerModality,
        palette: OrbitPalette
    ) -> some View {
        switch modality {
        case .image:
            imageViewport(palette: palette)
        case .pdf:
            pdfViewport(palette: palette)
        case .video, .audio:
            avMediaViewport(isVideo: modality == .video, palette: palette)
        case .binary:
            binaryMetadataViewport(file: file, palette: palette)
        case .markdown:
            if file == nil {
                loadingOrErrorPlaceholder(palette: palette)
            } else {
                switch markdownViewMode {
                case .preview:
                    markdownPreviewViewport(palette: palette)
                case .split:
                    HStack(spacing: 0) {
                        codeEditorViewport(file: file, palette: palette)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        OrbitMacHairline(axis: .vertical)
                        markdownPreviewViewport(palette: palette)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                case .source, .edit:
                    codeEditorViewport(file: file, palette: palette)
                }
            }
        case .ansiLog:
            if file == nil {
                loadingOrErrorPlaceholder(palette: palette)
            } else if !isEditingMode {
                OrbitMacAnsiLogViewerView(
                    rawText: documentBox.text,
                    isDark: palette.isDark,
                    palette: palette,
                    fontSize: preferences.density.codeFontSize,
                    isTailFollowEnabled: $isAnsiTailFollow,
                    onRefreshNow: { pollAnsiTailOnce() }
                )
            } else {
                codeEditorViewport(file: file, palette: palette)
            }
        case .code:
            if file == nil {
                loadingOrErrorPlaceholder(palette: palette)
            } else {
                codeEditorViewport(file: file, palette: palette)
            }
        }
    }

    @ViewBuilder
    private func loadingOrErrorPlaceholder(palette: OrbitPalette) -> some View {
        if let err = activeFileLoadError, !err.isEmpty {
            OrbitInspectorStateView(
                kind: .error,
                title: OrbitL10n.tr("Unable to open file"),
                detail: err,
                retryTitle: OrbitL10n.tr("Retry"),
                palette: palette,
                onRetry: {
                    Task { @MainActor in
                        await initializeForCurrentPath()
                    }
                }
            )
        } else {
            OrbitInspectorStateView(
                kind: .loading,
                title: OrbitL10n.tr("Loading file…"),
                detail: OrbitPathLogic.basename(normalizedRelPath),
                palette: palette
            )
        }
    }

    @ViewBuilder
    private func codeEditorViewport(file: FfiWorkspaceFile?, palette: OrbitPalette) -> some View {
        let canEdit = isCurrentBufferEditable
        OrbitCodeEditorTextViewBridge(
            documentBox: documentBox,
            externalDocumentVersion: externalDocumentVersion,
            cursorState: cursorState,
            cursorRequest: cursorRequest,
            findBarRequestNonce: findBarRequestNonce,
            focusEditorNonce: focusEditorNonce,
            palette: palette,
            density: preferences.density,
            isWritable: canEdit,
            wordWrap: preferences.editorWordWrap,
            languageIdentifier: resolvedLanguageIdentifier(),
            filePath: normalizedRelPath,
            focusLineRange: activeFocusRange,
            diagnostics: diagnostics,
            gitMarkersByLine: gitMarkersByLine,
            highlightedLines: highlightedLines,
            highlightRevision: highlightRevision,
            ghostText: fimGhostText,
            ghostAnchorOffset: fimGhostAnchorOffset,
            onTextEdited: { handleEditorTextChanged() },
            onSave: { saveFile(forceOverwrite: false) },
            onToggleEdit: { toggleEditModeFromShortcut() },
            onInlineAiEdit: {
                if file?.writable == true {
                    if !isEditingMode { setEditingMode(true) }
                    openInlineAiEdit()
                }
            },
            onLspQuickFix: { line, col in
                triggerLspCodeActions(line: line, col: col)
            },
            onGoToLine: { openGoToLineBar() },
            onSymbolOutline: { openSymbolOutline() },
            onAcceptFimAll: { acceptFimSuggestion(wordOnly: false) },
            onAcceptFimWord: { acceptFimSuggestion(wordOnly: true) },
            onDismissFimOrPopover: { dismissActiveInlineOverlayOrFim() },
            onTypeThrough: { typed in handleFimTypeThrough(typed) },
            onCursorMovedAwayFromGhost: {
                if !preserveFimGhostOnNextEdit {
                    clearFimGhost()
                }
            },
            onLspHover: { line, col in triggerLspHover(line: line, col: col) },
            onLspDefinition: { line, col in triggerLspDefinition(line: line, col: col) },
            onLspReferences: { line, col in triggerLspReferences(line: line, col: col) },
            onLspCompletions: { line, col in triggerLspCompletions(line: line, col: col) },
            onLspRename: { line, col in beginLspRename(line: line, col: col) },
            onLspFormat: { triggerLspFormat() },
            onGutterDiagnosticClicked: { line, items in
                gutterDiagnosticPopover = (line: line, items: items)
            },
            onVisibleLinesChanged: { visibleLines in
                handleScrolledVisibleLines(visibleLines)
            }
        )
    }

    @ViewBuilder
    private func markdownPreviewViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            if isMarkdownFindBarOpen {
                markdownFindBar(palette: palette)
                OrbitMacHairline()
            }
            ScrollView {
                OrbitMacStageMarkdownView(
                    blocks: markdownBlocks,
                    fallbackText: documentBox.text,
                    density: preferences.density,
                    compact: markdownViewMode == .split,
                    highlightQuery: isMarkdownFindBarOpen ? markdownFindQuery : "",
                    router: markdownRouter
                )
                .equatable()
                .padding(markdownViewMode == .split ? 14 : 18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(palette.canvas)
        }
    }

    @ViewBuilder
    private func markdownFindBar(palette: OrbitPalette) -> some View {
        let matchCount = OrbitCodeEditorLogic.countOccurrences(of: markdownFindQuery, in: documentBox.text)
        HStack(spacing: 6) {
            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Find in preview…"),
                text: $markdownFindQuery,
                palette: palette,
                isFocused: $markdownFindFieldFocused,
                onEscape: {
                    isMarkdownFindBarOpen = false
                    markdownFindQuery = ""
                }
            )

            if !markdownFindQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(matchCount == 1 ? OrbitL10n.tr("1") : "\(matchCount)")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(matchCount > 0 ? palette.fgMuted : palette.warning)
            }

            OrbitInspectorIconButton(
                systemName: "xmark",
                palette: palette,
                size: 20,
                iconSize: 10,
                tooltip: OrbitL10n.tr("Close Find Bar")
            ) {
                isMarkdownFindBarOpen = false
                markdownFindQuery = ""
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(palette.drawer)
        .onAppear {
            markdownFindFieldFocused = true
        }
    }

    @ViewBuilder
    private func imageViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                OrbitInspectorIconButton(systemName: "minus.magnifyingglass", palette: palette, isDisabled: imageZoom <= 0.25) {
                    imageZoom = max(0.25, imageZoom - 0.25)
                }
                Text("\(Int((imageZoom * 100).rounded()))%")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgMuted)
                    .frame(minWidth: 38)
                OrbitInspectorIconButton(systemName: "plus.magnifyingglass", palette: palette, isDisabled: imageZoom >= 4.0) {
                    imageZoom = min(4.0, imageZoom + 0.25)
                }
                Button(OrbitL10n.tr("Fit")) { imageZoom = 1.0 }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.fgSecondary)

                Spacer()

                OrbitMacPillButton(title: OrbitL10n.tr("Lightbox"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    store.openMediaPreview(
                        pathOrUrl: normalizedRelPath,
                        alt: OrbitPathLogic.basename(normalizedRelPath),
                        mediaKind: "image"
                    )
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                OrbitInspectorStateView(kind: .loading, title: OrbitL10n.tr("Loading image…"), palette: palette)
            } else if let img = loadedImage {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .scaleEffect(imageZoom)
                        .frame(
                            minWidth: max(200, img.size.width * imageZoom),
                            minHeight: max(160, img.size.height * imageZoom)
                        )
                        .padding(16)
                        .onTapGesture(count: 2) {
                            store.openMediaPreview(
                                pathOrUrl: normalizedRelPath,
                                alt: OrbitPathLogic.basename(normalizedRelPath),
                                mediaKind: "image"
                            )
                        }
                }
                .background(palette.canvas)
            } else {
                mediaErrorPlaceholder(message: mediaLoadError ?? OrbitL10n.tr("Unable to preview image"), palette: palette)
            }
        }
    }

    @ViewBuilder
    private func pdfViewport(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                OrbitInspectorIconButton(systemName: "chevron.left", palette: palette, isDisabled: pdfCurrentPage <= 1) {
                    pdfNavDelta = -1
                    pdfNavToken &+= 1
                }

                Text(pdfPageCount > 0 ? "\(pdfCurrentPage) / \(pdfPageCount)" : "PDF")
                    .font(.system(size: 11, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)

                OrbitInspectorIconButton(systemName: "chevron.right", palette: palette, isDisabled: pdfPageCount == 0 || pdfCurrentPage >= pdfPageCount) {
                    pdfNavDelta = 1
                    pdfNavToken &+= 1
                }

                Spacer()

                OrbitMacPillButton(
                    title: OrbitL10n.fmt("Cite p.%d", max(1, pdfCurrentPage)),
                    systemImage: "quote.bubble"
                ) {
                    store.citePdfPageInComposer(path: normalizedRelPath, pageNumber: max(1, pdfCurrentPage))
                }
                .disabled(loadedPDF == nil)

                OrbitMacPillButton(title: OrbitL10n.tr("Lightbox"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    store.openMediaPreview(pathOrUrl: normalizedRelPath, alt: OrbitPathLogic.basename(normalizedRelPath), mediaKind: "pdf")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                OrbitInspectorStateView(kind: .loading, title: OrbitL10n.tr("Loading PDF…"), palette: palette)
            } else if let pdfDoc = loadedPDF {
                OrbitEditorPDFKitView(
                    document: pdfDoc,
                    currentPage: $pdfCurrentPage,
                    pageCount: $pdfPageCount,
                    pageNavToken: $pdfNavToken,
                    pageNavDelta: $pdfNavDelta
                )
                .background(palette.canvas)
            } else {
                mediaErrorPlaceholder(message: mediaLoadError ?? OrbitL10n.tr("Unable to load PDF"), palette: palette)
            }
        }
    }

    @ViewBuilder
    private func avMediaViewport(isVideo: Bool, palette: OrbitPalette) -> some View {
        let formattedTime = OrbitMacMediaURLHelper.formatDuration(avPlaybackSeconds)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isVideo ? "film" : "waveform")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                Text(formattedTime)
                    .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    .foregroundStyle(palette.fgSecondary)
                Spacer()
                OrbitMacPillButton(
                    title: OrbitL10n.fmt("Cite [%@]", formattedTime),
                    systemImage: "quote.bubble"
                ) {
                    store.citeMediaTimestampInComposer(path: normalizedRelPath, timestampSeconds: avPlaybackSeconds)
                }
                .disabled(avPlayer == nil)

                OrbitMacPillButton(title: OrbitL10n.tr("Lightbox"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    store.openMediaPreview(
                        pathOrUrl: normalizedRelPath,
                        alt: OrbitPathLogic.basename(normalizedRelPath),
                        mediaKind: isVideo ? "video" : "audio"
                    )
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(palette.drawer)
            OrbitMacHairline()

            if isLoadingMedia {
                OrbitInspectorStateView(kind: .loading, title: OrbitL10n.tr("Loading media…"), palette: palette)
            } else if let player = avPlayer {
                if isVideo {
                    OrbitEditorAVPlayerView(player: player)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "waveform.circle")
                            .font(.system(size: 40, weight: .light))
                            .foregroundStyle(palette.fgMuted)
                        Text(OrbitPathLogic.basename(normalizedRelPath))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.fgPrimary)
                        OrbitEditorAVPlayerView(player: player)
                            .frame(maxWidth: 280, maxHeight: 56)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(palette.canvas)
                }
            } else {
                mediaErrorPlaceholder(message: mediaLoadError ?? OrbitL10n.tr("Unable to load media stream"), palette: palette)
            }
        }
    }

    @ViewBuilder
    private func binaryMetadataViewport(file: FfiWorkspaceFile?, palette: OrbitPalette) -> some View {
        let iconInfo = OrbitMacFilesExplorerTreeLogic.semanticIcon(forPath: normalizedRelPath, isDirectory: false)
        let sc = scope
        VStack(spacing: 14) {
            Image(systemName: iconInfo.symbol)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(palette.fgMuted)

            VStack(spacing: 4) {
                Text(OrbitPathLogic.basename(normalizedRelPath))
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                Text(OrbitL10n.tr("Binary file cannot be edited as plain text"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
            }

            OrbitMacSurfaceCard(cornerRadius: 10, fill: palette.elevated) {
                VStack(alignment: .leading, spacing: 6) {
                    binaryMetaRow(OrbitL10n.tr("Size"), value: OrbitCodeEditorLogic.formatByteCount(file?.sizeBytes ?? 0), palette: palette)
                    binaryMetaRow(OrbitL10n.tr("Type"), value: file?.mimeType ?? (file?.contentKind ?? "binary"), palette: palette)
                    binaryMetaRow(OrbitL10n.tr("Path"), value: normalizedRelPath, palette: palette)
                }
                .padding(12)
            }
            .frame(maxWidth: 280)

            HStack(spacing: 8) {
                OrbitMacPillButton(title: OrbitL10n.tr("Save As…"), systemImage: "square.and.arrow.down") {
                    saveFileAsWithPanel(scope: sc)
                }
                OrbitMacPillButton(title: OrbitL10n.tr("Open Externally"), systemImage: "arrow.up.right.square") {
                    openCurrentFileExternally(scope: sc)
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvas)
    }

    private func binaryMetaRow(_ label: String, value: String, palette: OrbitPalette) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(palette.fgMuted)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.fgPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private func mediaErrorPlaceholder(message: String, palette: OrbitPalette) -> some View {
        let sc = scope
        OrbitInspectorStateView(
            kind: .error,
            title: message,
            retryTitle: OrbitL10n.tr("Open Externally"),
            palette: palette,
            onRetry: {
                openCurrentFileExternally(scope: sc)
            }
        )
    }

    // MARK: - Responsive `<= 280pt` Floating Overlays (Zero Clipping at `320pt` Inspector Width!)

    @ViewBuilder
    private func goToLineFloatingBar(palette: OrbitPalette) -> some View {
        let totalLines = max(1, documentBox.lineStartOffsets.count)
        let parsedTarget = OrbitCodeEditorLogic.parseGoToLineSpec(goToLineDraft, maxLine: totalLines)
        HStack(spacing: 6) {
            Image(systemName: "arrow.right.to.line")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("Line[:col]"), text: $goToLineDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: .monospaced))
                .focused($goToLineFieldFocused)
                .onSubmit { commitGoToLine() }
                .onExitCommand { isGoToLineOpen = false }
                .frame(width: 110)

            Text("/ \(totalLines)")
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(palette.fgFaint)

            Button(OrbitL10n.tr("Go")) {
                commitGoToLine()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
            .disabled(parsedTarget == nil)

            OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                isGoToLineOpen = false
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .onAppear {
            goToLineFieldFocused = true
        }
    }

    @ViewBuilder
    private func symbolOutlineOverlayCard(palette: OrbitPalette) -> some View {
        let filtered = OrbitCodeEditorSymbolOutlineLogic.filterSymbols(symbolOutlineItems, query: symbolOutlineQuery)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgSecondary)
                Text(OrbitL10n.fmt("Symbols (%d)", filtered.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                if symbolOutlineIsFromLsp {
                    Text("LSP")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                }
                if isLoadingSymbols {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isSymbolOutlineOpen = false
                }
            }

            OrbitInspectorFilterBar(
                placeholder: OrbitL10n.tr("Filter symbols…"),
                text: $symbolOutlineQuery,
                palette: palette,
                isFocused: $symbolOutlineFieldFocused,
                onSubmit: {
                    if let first = filtered.first {
                        jumpToDocumentSymbol(first)
                    }
                },
                onEscape: {
                    isSymbolOutlineOpen = false
                }
            )

            if filtered.isEmpty {
                Text(OrbitL10n.tr("No symbols found in this file"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered) { sym in
                            Button {
                                jumpToDocumentSymbol(sym)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(sym.kindAbbreviation)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.fgSecondary)
                                        .frame(width: 22, height: 18)
                                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))

                                    Text(sym.name)
                                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)

                                    Spacer(minLength: 4)

                                    Text("L\(sym.line)")
                                        .font(.system(size: 11, design: .monospaced).monospacedDigit())
                                        .foregroundStyle(palette.fgMuted)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
        .onAppear {
            symbolOutlineFieldFocused = true
        }
    }

    @ViewBuilder
    private func lspCodeActionsOverlayCard(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lightbulb.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.warning)
                Text(OrbitL10n.fmt("Quick Fixes (%d)", lspCodeActions.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                if isApplyingCodeAction {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isCodeActionsOpen = false
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(lspCodeActions) { action in
                        Button {
                            applyLspCodeAction(action)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: action.isPreferred ? "bolt.fill" : "wand.and.stars")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(action.isPreferred ? palette.warning : palette.fgMuted)
                                    .frame(width: 14)

                                Text(action.title)
                                    .font(.system(size: 13, weight: action.isPreferred ? .medium : .regular))
                                    .foregroundStyle(action.hasWorkspaceEdit ? palette.fgPrimary : palette.fgMuted)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!action.hasWorkspaceEdit || isApplyingCodeAction)
                    }
                }
            }
            .frame(maxHeight: 200)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func lspHoverOverlayCard(hover: OrbitLspHoverResult, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.tr("Documentation"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "doc.on.doc", palette: palette, size: 18, iconSize: 10) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(hover.contents, forType: .string)
                    store.showToast(OrbitL10n.tr("Copied hover documentation"), style: .info)
                }
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    lspHoverResult = nil
                }
            }
            ScrollView {
                Text(hover.contents)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 165)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func lspDefinitionsPickerCard(locations: [OrbitLspLocationResult], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Definitions (%d)", locations.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    lspDefinitions = []
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(locations) { loc in
                        Button {
                            lspDefinitions = []
                            jumpToLspLocation(loc)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(OrbitPathLogic.basename(loc.path)):\(loc.line):\(loc.col)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgPrimary)
                                if let preview = loc.preview, !preview.isEmpty {
                                    Text(preview)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 180)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func lspCompletionsOverlayCard(items: [OrbitLspCompletionResult], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Completions (%d)", items.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isCompletionsOverlayOpen = false
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { item in
                        Button {
                            applyLspCompletion(item)
                        } label: {
                            HStack(spacing: 6) {
                                Text(item.kindAbbreviation)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.fgSecondary)
                                    .frame(width: 22, height: 18)
                                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.label)
                                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                        .lineLimit(1)
                                    if let detail = item.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.fgMuted)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 200)
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func gutterDiagnosticOverlayCard(line: Int, items: [OrbitEditorDiagnostic], palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(OrbitL10n.fmt("Line %d", line))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                if isCurrentBufferEditable {
                    Button(OrbitL10n.tr("Quick Fix")) {
                        let firstCol = items.first?.col ?? 1
                        gutterDiagnosticPopover = nil
                        triggerLspCodeActions(line: line, col: firstCol, diagnosticsForRange: items)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    gutterDiagnosticPopover = nil
                }
            }
            ForEach(items) { diag in
                HStack(alignment: .top, spacing: 6) {
                    Circle()
                        .fill(diag.isError ? palette.danger : palette.warning)
                        .frame(width: 6, height: 6)
                        .padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(diag.message)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgPrimary)
                        if let source = diag.source {
                            Text("\(source)\(diag.code.map { " (\($0))" } ?? "")")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(palette.fgMuted)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func multilineFimHintCard(ghost: String, palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(OrbitL10n.tr("Suggestion"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                Button(OrbitL10n.tr("Word")) { _ = acceptFimSuggestion(wordOnly: true) }
                    .controlSize(.mini)
                Button(OrbitL10n.tr("Tab")) { _ = acceptFimSuggestion(wordOnly: false) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    clearFimGhost()
                }
            }
            ScrollView {
                Text(ghost)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.fgSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 100)
        }
        .padding(9)
        .frame(width: 280)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.hairline, lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func lspReferencesDrawer(palette: OrbitPalette) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(OrbitL10n.fmt("References (%d)", lspReferences.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)
                Spacer()
                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isReferencesOverlayOpen = false
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(palette.drawer)

            OrbitMacHairline()

            if lspReferences.isEmpty {
                Text(OrbitL10n.tr("No references found"))
                    .font(.system(size: 11))
                    .foregroundStyle(palette.fgMuted)
                    .padding(10)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(lspReferences) { ref in
                            Button {
                                jumpToLspLocation(ref)
                            } label: {
                                HStack(spacing: 8) {
                                    Text("\(OrbitPathLogic.basename(ref.path)):\(ref.line):\(ref.col)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgPrimary)
                                    Text(ref.preview ?? ref.path)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 130)
                .background(palette.drawer)
            }
        }
    }

    @ViewBuilder
    private func lspDiagnosticsDrawer(palette: OrbitPalette) -> some View {
        let filtered: [OrbitEditorDiagnostic] = {
            switch diagnosticsSeverityFilter {
            case "error": return diagnostics.filter(\.isError)
            case "warning": return diagnostics.filter(\.isWarning)
            default: return diagnostics
            }
        }()

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(OrbitL10n.fmt("Diagnostics (%d)", diagnostics.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.fgPrimary)

                OrbitInspectorSegmentedControl(
                    segments: [
                        .init(value: "all", label: OrbitL10n.tr("All")),
                        .init(value: "error", label: OrbitL10n.tr("Errors"), countBadge: errorCount > 0 ? "\(errorCount)" : nil),
                        .init(value: "warning", label: OrbitL10n.tr("Warnings"), countBadge: warningCount > 0 ? "\(warningCount)" : nil),
                    ],
                    selection: $diagnosticsSeverityFilter,
                    palette: palette
                )

                Spacer()

                OrbitInspectorIconButton(systemName: "xmark", palette: palette, size: 18, iconSize: 9) {
                    isDiagnosticsDrawerOpen = false
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(palette.drawer)

            OrbitMacHairline()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(filtered) { diag in
                        HStack(spacing: 7) {
                            Button {
                                applyFocusTarget(line: diag.line, endLine: diag.endLine, col: diag.col)
                            } label: {
                                HStack(spacing: 7) {
                                    Circle()
                                        .fill(diag.isError ? palette.danger : palette.warning)
                                        .frame(width: 6, height: 6)
                                    Text("L\(diag.line):\(diag.col)")
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(palette.fgMuted)
                                        .frame(minWidth: 46, alignment: .leading)
                                    Text(diag.message)
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.fgSecondary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if isCurrentBufferEditable {
                                OrbitInspectorIconButton(
                                    systemName: "lightbulb",
                                    palette: palette,
                                    size: 20,
                                    iconSize: 10,
                                    tooltip: OrbitL10n.tr("Quick Fix (⌘.)")
                                ) {
                                    triggerLspCodeActions(line: diag.line, col: diag.col, diagnosticsForRange: [diag])
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 130)
            .background(palette.drawer)
        }
    }

    @ViewBuilder
    private func renameSymbolSheet(palette: OrbitPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(OrbitL10n.tr("Rename Symbol"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(palette.fgPrimary)

            Text(OrbitL10n.fmt("Rename symbol at %@:%d:%d across workspace:", OrbitPathLogic.basename(normalizedRelPath), Int(renameTargetLine), Int(renameTargetCol)))
                .font(.system(size: 13))
                .foregroundStyle(palette.fgMuted)

            TextField(OrbitL10n.tr("New symbol name"), text: $renameSymbolDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
                .onSubmit { executeLspRename() }

            HStack {
                Spacer()
                Button(OrbitL10n.tr("Cancel")) {
                    isRenameSheetPresented = false
                }
                .keyboardShortcut(.cancelAction)

                Button(OrbitL10n.tr("Rename")) {
                    executeLspRename()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(renameSymbolDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(18)
        .frame(width: 340)
    }

    // MARK: - Lifecycle, Hydration & Progressive 250-Line Chunk Syntax Highlighting

    private func initializeForCurrentPath() async {
        cancelAllTasks()
        teardownAVPlayer()

        let sc = scope
        let targetPath = path
        documentBox.activePath = targetPath
        documentBox.preserveUndoOnNextReplace = false
        documentBox.text = ""
        documentBox.lineStartOffsets = [0]
        documentBox.syntaxHighlightGeneration &+= 1
        externalDocumentVersion &+= 1
        loadedFile = nil
        loadedEtag = nil
        hydratedFileSignature = ""
        detectedLineEnding = .lf
        isDirty = false
        isSaving = false
        isEditingMode = false
        conflictBanner = nil
        showReloadDiscardConfirm = false
        diagnostics = []
        highlightedLines = []
        highlightedByLineNumber = [:]
        completedHighlightChunks = []
        inFlightHighlightChunks = []
        highlightRevision &+= 1
        markdownBlocks = []
        markdownViewMode = .preview
        isMarkdownFindBarOpen = false
        markdownFindQuery = ""
        isGoToLineOpen = false
        goToLineDraft = ""
        isSymbolOutlineOpen = false
        symbolOutlineQuery = ""
        symbolOutlineItems = []
        lspCodeActions = []
        isCodeActionsOpen = false
        clearFimGhost()
        lspHoverResult = nil
        lspDefinitions = []
        lspReferences = []
        isReferencesOverlayOpen = false
        lspCompletions = []
        isCompletionsOverlayOpen = false
        gutterDiagnosticPopover = nil
        isInlineAiEditOpen = false
        inlineAiProposedCode = nil
        activeFocusRange = nil
        lastHandledFocusSignature = ""
        isAnsiTailFollow = false
        resolvedMediaURL = nil
        loadedImage = nil
        loadedPDF = nil
        mediaLoadError = nil
        imageZoom = 1.0
        cursorState.line = 1
        cursorState.column = 1
        cursorState.selectedCharCount = 0
        cursorState.utf16Offset = 0
        cursorState.selectionLength = 0

        configureMarkdownRouter()
        loadFimSettingsFromHost()

        let initialModality = OrbitCodeEditorLogic.classifyModality(path: normalizedRelPath, file: nil)
        if initialModality == .image || initialModality == .pdf || initialModality == .video || initialModality == .audio {
            isEditingMode = false
            await loadRichMediaAsset(for: initialModality)
            return
        }

        if let existing = activeFile {
            loadedFile = existing
            hydrateFromLoadedFile(force: true)
        }

        if let fetched = await store.loadFilePreviewReturning(
            path: targetPath,
            hostId: sc.hostId.isEmpty ? nil : sc.hostId,
            cwd: sc.validCwd,
            updateActiveSingleton: paneSlot == 0
        ) {
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            loadedFile = fetched
            hydrateFromLoadedFile(force: hydratedFileSignature.isEmpty)
        } else {
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            if let fallback = activeFile {
                loadedFile = fallback
                hydrateFromLoadedFile(force: hydratedFileSignature.isEmpty)
            }
        }

        let resolvedModality = modality
        if resolvedModality == .image || resolvedModality == .pdf || resolvedModality == .video || resolvedModality == .audio {
            isEditingMode = false
            await loadRichMediaAsset(for: resolvedModality)
        } else if activeFile != nil && (resolvedModality == .code || resolvedModality == .markdown || resolvedModality == .ansiLog) {
            refreshDiagnostics()
        }
    }

    private func configureMarkdownRouter() {
        markdownRouter.store = store
        markdownRouter.onOpenFile = { target in
            store.openInspectorTab(.fileViewer, title: OrbitPathLogic.basename(target), targetId: target)
        }
        markdownRouter.onOpenFileAtLine = { target, startLine, endLine, col in
            openWorkspaceFileAtLine(path: target, line: startLine ?? 1, endLine: endLine, col: col ?? 1)
        }
        markdownRouter.onOpenDiff = { target in
            store.openInspectorTab(.review, title: OrbitL10n.tr("Review"), targetId: target)
        }
        markdownRouter.onOpenMedia = { target, alt, mediaKind in
            store.openMediaPreview(pathOrUrl: target, alt: alt, mediaKind: mediaKind)
        }
        markdownRouter.onOpenLink = { urlStr in
            store.openStageLink(urlStr)
        }
        markdownRouter.onResolveMediaURL = { target in
            await store.resolveMediaURLAsync(pathOrUrl: target)
        }
    }

    private func hydrateFromLoadedFile(force: Bool) {
        guard let file = activeFile else { return }
        let sig = "\(file.path)::\(file.etag ?? "")::\(file.content.utf8.count)::\(file.contentKind)"
        guard force || (!isDirty && hydratedFileSignature != sig) else { return }

        detectedLineEnding = OrbitCodeEditorLogic.detectLineEnding(in: file.content, serverHint: file.lineEnding)
        let normalizedDiskText = OrbitCodeEditorLogic.normalizeToLF(file.content)

        // Restore any in-memory unsaved draft (checking both normalized and raw keys)
        let restoredDraft = store.ui.dirtyFileDraftsByKey[draftKey]
            ?? (rawDraftKey != draftKey ? store.ui.dirtyFileDraftsByKey[rawDraftKey] : nil)
        let hasUnsavedDraft = (restoredDraft != nil && restoredDraft != normalizedDiskText)
        let effectiveText = restoredDraft ?? normalizedDiskText
        let resolvedModality = OrbitCodeEditorLogic.classifyModality(path: normalizedRelPath, file: file)

        if force {
            // Calm Read-Only View Mode by default; dirty drafts stay in Edit mode automatically!
            switch resolvedModality {
            case .markdown:
                markdownViewMode = (hasUnsavedDraft && file.writable) ? .edit : .preview
                isEditingMode = hasUnsavedDraft && file.writable
            case .code, .ansiLog:
                isEditingMode = hasUnsavedDraft && file.writable
            default:
                isEditingMode = false
            }
        }

        let starts = OrbitCodeEditorLogic.computeLineStartOffsets(in: effectiveText as NSString)
        documentBox.activePath = path
        documentBox.preserveUndoOnNextReplace = false
        documentBox.text = effectiveText
        documentBox.lineStartOffsets = starts
        documentBox.syntaxHighlightGeneration &+= 1
        externalDocumentVersion &+= 1
        loadedEtag = file.etag
        hydratedFileSignature = sig
        isDirty = hasUnsavedDraft
        conflictBanner = nil
        clearFimGhost()
        store.ui.staleFileKeys.remove(draftKey)
        store.ui.staleFileKeys.remove(rawDraftKey)

        highlightedByLineNumber.removeAll(keepingCapacity: true)
        completedHighlightChunks.removeAll()
        inFlightHighlightChunks.removeAll()
        progressiveChunksTask?.cancel()

        if !hasUnsavedDraft && !file.highlightedLines.isEmpty {
            var maxPreHighlightedLine = 0
            for line in file.highlightedLines {
                let ln = Int(line.lineNumber)
                highlightedByLineNumber[ln] = line
                if ln > maxPreHighlightedLine { maxPreHighlightedLine = ln }
            }
            let chunkSize = OrbitCodeEditorLogic.syntaxHighlightChunkSize
            if maxPreHighlightedLine >= 1 {
                let coveredChunks = max(1, maxPreHighlightedLine / chunkSize)
                for c in 0..<coveredChunks {
                    completedHighlightChunks.insert(c)
                }
            }
            highlightedLines = file.highlightedLines
            highlightRevision &+= 1

            // Progressively / lazily highlight lines 251..EOF in 250-line chunks!
            let totalLines = starts.count
            if totalLines > maxPreHighlightedLine && (resolvedModality == .code || resolvedModality == .markdown) {
                let priorityLine = effectiveFocusTarget?.line ?? 1
                startProgressiveChunkHighlighting(priorityLine: priorityLine)
            }
        } else if resolvedModality == .code || resolvedModality == .markdown {
            if hasUnsavedDraft {
                scheduleSyntaxHighlight(immediate: true)
            } else {
                startProgressiveChunkHighlighting(priorityLine: effectiveFocusTarget?.line ?? 1)
            }
        }

        if resolvedModality == .markdown {
            if !hasUnsavedDraft && !file.markdownBlocks.isEmpty {
                markdownBlocks = file.markdownBlocks
            } else {
                refreshMarkdownPreviewBlocks(from: effectiveText)
            }
        }

        applyPendingFocusTargetIfNeeded()
    }

    // MARK: - Progressive & Lazy On-Scroll 250-Line Chunk Syntax Highlighting (`Lines 251..EOF`)

    private func handleScrolledVisibleLines(_ visibleLines: ClosedRange<Int>) {
        guard !isDirty,
              (modality == .code || modality == .markdown) else { return }
        let chunkSize = OrbitCodeEditorLogic.syntaxHighlightChunkSize
        let totalLines = documentBox.lineStartOffsets.count
        guard totalLines > chunkSize else { return }

        let firstChunk = max(0, (visibleLines.lowerBound - 1) / chunkSize)
        let lastChunk = min((totalLines - 1) / chunkSize, (visibleLines.upperBound - 1) / chunkSize + 1)
        guard firstChunk <= lastChunk else { return }
        for chunkIdx in firstChunk...lastChunk {
            if !completedHighlightChunks.contains(chunkIdx) && !inFlightHighlightChunks.contains(chunkIdx) {
                highlightSingle250LineChunk(chunkIndex: chunkIdx)
            }
        }
    }

    private func startProgressiveChunkHighlighting(priorityLine: Int) {
        let chunkSize = OrbitCodeEditorLogic.syntaxHighlightChunkSize
        let totalLines = documentBox.lineStartOffsets.count
        guard totalLines > 0 else { return }
        let maxAutoBackgroundLines = 6_000
        let cappedLines = min(totalLines, maxAutoBackgroundLines)
        let totalChunks = (cappedLines + chunkSize - 1) / chunkSize
        let priorityChunk = min(max(0, (priorityLine - 1) / chunkSize), max(0, (totalLines - 1) / chunkSize))

        var orderedChunks: [Int] = []
        if !completedHighlightChunks.contains(priorityChunk) {
            orderedChunks.append(priorityChunk)
        }
        if priorityChunk + 1 <= (totalLines - 1) / chunkSize,
           !completedHighlightChunks.contains(priorityChunk + 1) {
            orderedChunks.append(priorityChunk + 1)
        }
        for c in 0..<totalChunks where !completedHighlightChunks.contains(c) && !orderedChunks.contains(c) {
            orderedChunks.append(c)
        }
        guard !orderedChunks.isEmpty else { return }

        let gen = documentBox.syntaxHighlightGeneration
        let targetPath = path
        progressiveChunksTask?.cancel()
        progressiveChunksTask = Task { @MainActor in
            for chunkIdx in orderedChunks {
                guard !Task.isCancelled,
                      documentBox.activePath == targetPath,
                      documentBox.syntaxHighlightGeneration == gen else {
                    return
                }
                if completedHighlightChunks.contains(chunkIdx) || inFlightHighlightChunks.contains(chunkIdx) {
                    continue
                }
                await highlightChunkAsync(chunkIndex: chunkIdx, expectedGen: gen)
            }
        }
    }

    private func highlightSingle250LineChunk(chunkIndex: Int) {
        let gen = documentBox.syntaxHighlightGeneration
        Task { @MainActor in
            await highlightChunkAsync(chunkIndex: chunkIndex, expectedGen: gen)
        }
    }

    private func highlightChunkAsync(chunkIndex: Int, expectedGen: UInt64) async {
        guard let core = store.session?.core else { return }
        guard !completedHighlightChunks.contains(chunkIndex),
              !inFlightHighlightChunks.contains(chunkIndex) else {
            return
        }
        let starts = documentBox.lineStartOffsets
        let totalLines = starts.count
        let chunkSize = OrbitCodeEditorLogic.syntaxHighlightChunkSize
        let startLine = chunkIndex * chunkSize + 1
        guard startLine <= totalLines else { return }
        let endLine = min(totalLines, startLine + chunkSize - 1)
        let chunkCode = OrbitCodeEditorLogic.sliceLines(
            in: documentBox.text as NSString,
            lineStarts: starts,
            startLine: startLine,
            endLine: endLine
        )
        guard !chunkCode.isEmpty else {
            completedHighlightChunks.insert(chunkIndex)
            return
        }

        let targetPath = path
        let language = resolvedLanguageIdentifier()
        let lineCount = max(1, endLine - startLine + 1)
        inFlightHighlightChunks.insert(chunkIndex)
        defer { inFlightHighlightChunks.remove(chunkIndex) }

        let highlighted: FfiHighlightedCode = await OrbitCoreExecutor.shared.run(lane: .utility) {
            core.highlightWorkspaceCode(
                req: FfiHighlightWorkspaceCodeRequest(
                    language: language,
                    code: chunkCode,
                    maxLines: UInt32(lineCount),
                    plainLineNumbers: []
                )
            )
        }
        guard !Task.isCancelled,
              documentBox.activePath == targetPath,
              documentBox.syntaxHighlightGeneration == expectedGen else {
            return
        }

        let offset = UInt32(startLine - 1)
        for line in highlighted.lines {
            let shiftedNum = offset + line.lineNumber
            let shiftedLine = FfiHighlightedLine(lineNumber: shiftedNum, tokens: line.tokens)
            highlightedByLineNumber[Int(shiftedNum)] = shiftedLine
        }
        completedHighlightChunks.insert(chunkIndex)
        highlightedLines = highlightedByLineNumber.keys.sorted().compactMap { highlightedByLineNumber[$0] }
        highlightRevision &+= 1
    }

    private func silentlyRevalidateIfClean() {
        guard !isDirty, !isSaving else { return }
        let currentModality = modality
        guard currentModality == .code || currentModality == .markdown || currentModality == .ansiLog else { return }
        let targetPath = path
        let sc = scope
        Task { @MainActor in
            let refreshed = await store.loadFilePreviewReturning(
                path: targetPath,
                hostId: sc.hostId.isEmpty ? nil : sc.hostId,
                cwd: sc.validCwd,
                updateActiveSingleton: paneSlot == 0
            )
            guard documentBox.activePath == targetPath, !isDirty else { return }
            if let refreshed {
                loadedFile = refreshed
                hydrateFromLoadedFile(force: false)
            }
        }
    }

    private func setEditingMode(_ editing: Bool) {
        if modality == .markdown {
            setMarkdownViewMode(editing ? .edit : .preview)
            return
        }
        guard isEditingMode != editing else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            isEditingMode = editing
        }
        if editing {
            focusEditorNonce &+= 1
        } else {
            clearFimGhost()
        }
    }

    private func setMarkdownViewMode(_ mode: OrbitMarkdownViewMode) {
        guard markdownViewMode != mode else { return }
        OrbitMotion.withResolvedAnimation(OrbitMotion.fast, reduceMotion: reduceMotion) {
            markdownViewMode = mode
            isEditingMode = (mode == .edit || mode == .split)
        }
        if mode == .preview || mode == .split {
            refreshMarkdownPreviewBlocks(from: documentBox.text)
        }
        if mode == .edit || mode == .split {
            focusEditorNonce &+= 1
        }
    }

    private func toggleEditModeFromShortcut() {
        let writable = activeFile?.writable == true
        switch modality {
        case .markdown:
            if writable {
                setMarkdownViewMode(markdownViewMode == .edit ? .preview : .edit)
            } else {
                setMarkdownViewMode(markdownViewMode == .preview ? .source : .preview)
            }
        case .code, .ansiLog:
            if writable {
                setEditingMode(!isEditingMode)
            }
        default:
            break
        }
    }

    private func handleInspectorFindShortcut() {
        switch modality {
        case .markdown:
            if markdownViewMode == .preview {
                isMarkdownFindBarOpen = true
                markdownFindFieldFocused = true
            } else {
                findBarRequestNonce &+= 1
            }
        case .code, .ansiLog:
            if isCodeCanvasVisible {
                findBarRequestNonce &+= 1
            }
        default:
            break
        }
    }

    // MARK: - Focus Line / Range Jump, Go-to-Line (`⌃G`) & Symbol Outline (`⌘⇧O`)

    private func applyPendingFocusTargetIfNeeded() {
        guard activeFile != nil, let focus = effectiveFocusTarget else { return }
        let sig = "\(normalizedRelPath)::\(focus.line)::\(focus.endLine)::\(focus.col)::\(focus.nonce)"
        guard sig != lastHandledFocusSignature else { return }
        lastHandledFocusSignature = sig
        applyFocusTarget(line: focus.line, endLine: focus.endLine, col: focus.col)
    }

    private func applyFocusTarget(line: Int, endLine: Int, col: Int) {
        if modality == .markdown && markdownViewMode == .preview {
            setMarkdownViewMode(activeFile?.writable == true ? .split : .source)
        }
        let ns = documentBox.text as NSString
        let starts = documentBox.lineStartOffsets.isEmpty
            ? OrbitCodeEditorLogic.computeLineStartOffsets(in: ns)
            : documentBox.lineStartOffsets
        let offset = OrbitCodeEditorLogic.utf16Offset(
            line: line,
            column: col,
            lineStarts: starts,
            textLength: ns.length
        )
        requestCursorMove(to: offset, endOffset: nil, centerScroll: true)

        let lo = max(1, line)
        let hi = max(lo, endLine)
        activeFocusRange = lo...hi
        handleScrolledVisibleLines(max(1, lo - 20)...min(max(1, starts.count), hi + 40))

        focusClearTask?.cancel()
        focusClearTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 2_600_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            activeFocusRange = nil
        }
    }

    private func openGoToLineBar() {
        guard modality == .code || modality == .markdown || modality == .ansiLog else { return }
        goToLineDraft = "\(cursorState.line)"
        isGoToLineOpen = true
        goToLineFieldFocused = true
    }

    private func commitGoToLine() {
        let totalLines = max(1, documentBox.lineStartOffsets.count)
        guard let parsed = OrbitCodeEditorLogic.parseGoToLineSpec(goToLineDraft, maxLine: totalLines) else {
            return
        }
        isGoToLineOpen = false
        applyFocusTarget(line: parsed.line, endLine: parsed.line, col: parsed.column)
    }

    private func openSymbolOutline() {
        guard modality == .code || modality == .markdown else { return }
        symbolOutlineQuery = ""
        isSymbolOutlineOpen = true
        symbolOutlineFieldFocused = true

        let snapshotText = documentBox.text
        let targetPath = normalizedRelPath
        let lang = resolvedLanguageIdentifier()
        symbolOutlineItems = OrbitCodeEditorSymbolOutlineLogic.extractFallbackSymbols(
            from: snapshotText,
            path: targetPath,
            language: lang
        )
        symbolOutlineIsFromLsp = false

        isLoadingSymbols = true
        symbolOutlineTask?.cancel()
        let activeDocPath = path
        symbolOutlineTask = Task { @MainActor in
            defer { isLoadingSymbols = false }
            guard let json = await store.queryLspDocumentSymbolsJson(path: targetPath) else { return }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let lspSymbols = OrbitCodeEditorSymbolOutlineLogic.parseLspSymbols(fromJson: json, currentPath: targetPath)
            if !lspSymbols.isEmpty {
                symbolOutlineItems = lspSymbols
                symbolOutlineIsFromLsp = true
            }
        }
    }

    private func jumpToDocumentSymbol(_ symbol: OrbitDocumentSymbolItem) {
        isSymbolOutlineOpen = false
        applyFocusTarget(line: symbol.line, endLine: symbol.endLine, col: symbol.col)
    }

    private func requestCursorMove(to offset: Int, endOffset: Int? = nil, centerScroll: Bool = false) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitCodeEditorCursorRequest(
            nonce: nextNonce,
            offset: offset,
            endOffset: endOffset,
            centerScroll: centerScroll
        )
    }

    // MARK: - Edit Handling, Dirty Draft Sync & Syntax Highlighting

    private func applyUndoableProgrammaticEdit(_ nextText: String) {
        if !isEditingMode && activeFile?.writable == true {
            isEditingMode = true
        }
        documentBox.preserveUndoOnNextReplace = true
        documentBox.text = nextText
        documentBox.lineStartOffsets = OrbitCodeEditorLogic.computeLineStartOffsets(in: nextText as NSString)
        externalDocumentVersion &+= 1
    }

    private func handleEditorTextChanged() {
        if !isDirty {
            isDirty = true
        }
        progressiveChunksTask?.cancel()
        if preserveFimGhostOnNextEdit {
            preserveFimGhostOnNextEdit = false
        } else {
            clearFimGhost()
        }
        scheduleDirtyDraftSync()
        scheduleSyntaxHighlight(immediate: false)
        scheduleDebouncedFimIfEnabled()
        if modality == .markdown && markdownViewMode == .split {
            scheduleDebouncedMarkdownPreviewRefresh()
        }
    }

    private func scheduleDebouncedMarkdownPreviewRefresh() {
        let snapshot = documentBox.text
        let targetPath = path
        markdownPreviewRefreshTask?.cancel()
        markdownPreviewRefreshTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            refreshMarkdownPreviewBlocks(from: snapshot)
        }
    }

    private func scheduleDirtyDraftSync() {
        let key = draftKey
        draftSyncTask?.cancel()
        draftSyncTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isDirty else { return }
            store.ui.setDirtyFileDraft(documentBox.text, forKey: key)
        }
    }

    private func flushDirtyDraftImmediatelyIfNeeded() {
        draftSyncTask?.cancel()
        if isDirty {
            store.ui.setDirtyFileDraft(documentBox.text, forKey: draftKey)
        }
    }

    private func scheduleSyntaxHighlight(immediate: Bool) {
        guard let core = store.session?.core else { return }
        let targetPath = path
        let language = resolvedLanguageIdentifier()
        let codeSnapshot = documentBox.text
        documentBox.syntaxHighlightGeneration &+= 1
        let gen = documentBox.syntaxHighlightGeneration

        highlightTask?.cancel()
        highlightTask = Task { @MainActor in
            if !immediate {
                do {
                    try await Task.sleep(nanoseconds: 160_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  documentBox.syntaxHighlightGeneration == gen else { return }

            let highlighted: FfiHighlightedCode = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.highlightWorkspaceCode(
                    req: FfiHighlightWorkspaceCodeRequest(
                        language: language,
                        code: codeSnapshot,
                        maxLines: 5_000,
                        plainLineNumbers: []
                    )
                )
            }
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  documentBox.syntaxHighlightGeneration == gen else { return }

            highlightedByLineNumber.removeAll(keepingCapacity: true)
            for line in highlighted.lines {
                highlightedByLineNumber[Int(line.lineNumber)] = line
            }
            highlightedLines = highlighted.lines
            highlightRevision &+= 1
        }
    }

    private func refreshMarkdownPreviewBlocks(from markdown: String) {
        let targetPath = path
        Task { @MainActor in
            let blocks: [FfiRichBlock] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                parseMarkdownPreview(markdown: markdown, streaming: false)
            }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            markdownBlocks = blocks
        }
    }

    private func resolvedLanguageIdentifier() -> String {
        if let lang = activeFile?.language, !lang.isEmpty {
            return lang
        }
        let ext = OrbitPathLogic.pathExtension(normalizedRelPath).lowercased()
        return ext.isEmpty ? "text" : ext
    }

    // MARK: - Scoped ETag Optimistic Concurrency Save

    private func saveFile(forceOverwrite: Bool) {
        let isWritable = activeFile?.writable == true
        guard isWritable, isDirty || forceOverwrite, !isSaving else { return }
        isSaving = true
        let sc = scope
        let targetPath = path
        let wirePath = normalizedRelPath
        let targetDraftKey = draftKey
        let targetRawDraftKey = rawDraftKey
        let lfSnapshot = documentBox.text
        let wireContent = OrbitCodeEditorLogic.applyLineEnding(lfSnapshot, lineEnding: detectedLineEnding)
        let expectedEtag = forceOverwrite ? nil : loadedEtag

        saveTask?.cancel()
        saveTask = Task { @MainActor in
            defer {
                if documentBox.activePath == targetPath {
                    isSaving = false
                }
            }
            let result = await OrbitInspectorTabScopeContext.saveWorkspaceFileScoped(
                store: store,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd,
                path: wirePath,
                content: wireContent,
                expectedEtag: expectedEtag
            )
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            switch result {
            case let .success(savedFile):
                if savedFile.etagMismatch {
                    conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
                    return
                }
                loadedFile = savedFile
                loadedEtag = savedFile.etag
                hydratedFileSignature = "\(savedFile.path)::\(savedFile.etag ?? "")::\(wireContent.utf8.count)::\(savedFile.contentKind)"
                if documentBox.text == lfSnapshot {
                    isDirty = false
                    store.ui.removeDirtyFileDraft(forKey: targetDraftKey)
                    if targetRawDraftKey != targetDraftKey {
                        store.ui.removeDirtyFileDraft(forKey: targetRawDraftKey)
                    }
                }
                conflictBanner = nil
                if modality == .markdown {
                    refreshMarkdownPreviewBlocks(from: lfSnapshot)
                }
                refreshDiagnostics()
                store.requestGitReview(hostId: sc.hostId, cwd: sc.validCwd, staged: false)

            case let .failure(error):
                if case .etagConflict = error as? OrbitWorkbenchFileError {
                    conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
                } else {
                    let desc = error.localizedDescription
                    let lower = desc.lowercased()
                    if lower.contains("etag") || lower.contains("conflict") || lower.contains("mismatch") || lower.contains("changed on disk") {
                        conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
                    } else {
                        store.showToast(desc, style: .error)
                    }
                }
            }
        }
    }

    // MARK: - Interactive LSP Suite

    private func refreshDiagnostics() {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { @MainActor in
            guard let json = await store.fetchLspDiagnosticsJson(path: wirePath) else { return }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            diagnostics = OrbitEditorDiagnostic.parse(fromLspJson: json)
        }
    }

    private func refreshLspServers() {
        isLoadingLspServers = true
        lspServersTask?.cancel()
        lspServersTask = Task { @MainActor in
            defer { isLoadingLspServers = false }
            guard let json = await store.fetchLspServersJson() else { return }
            guard !Task.isCancelled else { return }
            lspServers = OrbitLspServerStatusItem.parse(fromJson: json)
        }
    }

    private func restartLspServer(serverId: String) {
        guard !restartingServerIds.contains(serverId) else { return }
        restartingServerIds.insert(serverId)
        Task { @MainActor in
            defer { restartingServerIds.remove(serverId) }
            let ok = await store.restartLspServerJson(serverId: serverId)
            refreshLspServers()
            if ok {
                refreshDiagnostics()
            }
        }
    }

    private func triggerLspCodeActions(
        line: Int,
        col: Int,
        endLine: Int? = nil,
        endCol: Int? = nil,
        diagnosticsForRange explicitDiags: [OrbitEditorDiagnostic]? = nil
    ) {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        let resolvedEndLine = max(line, endLine ?? line)
        let resolvedEndCol = max(1, endCol ?? col)
        let relevantDiags = explicitDiags ?? diagnostics.filter { $0.line <= resolvedEndLine && $0.endLine >= line }
        let diagsJson = OrbitLspCodeActionItem.encodeDiagnosticsJson(relevantDiags, path: wirePath)

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspCodeActionsJson(
                path: wirePath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                endLine: UInt32(max(1, resolvedEndLine)),
                endCol: UInt32(max(1, resolvedEndCol)),
                diagnosticsJson: diagsJson,
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let actions = json.map(OrbitLspCodeActionItem.parse(fromJson:)) ?? []
            lspCodeActions = actions
            if actions.isEmpty {
                isCodeActionsOpen = false
                store.showToast(OrbitL10n.tr("No quick fixes available at cursor"), style: .info)
            } else {
                isCodeActionsOpen = true
            }
        }
    }

    private func applyLspCodeAction(_ action: OrbitLspCodeActionItem) {
        guard let editJson = action.editJson, !isApplyingCodeAction else { return }
        let activeDocPath = path
        isApplyingCodeAction = true
        Task { @MainActor in
            defer { isApplyingCodeAction = false }
            let ok = await store.applyLspWorkspaceEditJson(editJson)
            guard documentBox.activePath == activeDocPath else { return }
            if ok {
                isCodeActionsOpen = false
                lspCodeActions = []
                await performReloadFromDisk()
            }
        }
    }

    private func triggerLspHover(line: Int, col: Int) {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspHoverJson(
                path: wirePath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            if let json, let parsed = OrbitLspHoverResult.parse(fromJson: json) {
                lspHoverResult = parsed
            } else {
                lspHoverResult = nil
                store.showToast(OrbitL10n.tr("No hover documentation at cursor"), style: .info)
            }
        }
    }

    private func triggerLspDefinition(line: Int, col: Int) {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspDefinitionJson(
                path: wirePath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let locations = json.map(OrbitLspLocationResult.parseLocations(fromJson:)) ?? []
            if locations.isEmpty {
                store.showToast(OrbitL10n.tr("No definition found"), style: .info)
            } else if locations.count == 1, let single = locations.first {
                jumpToLspLocation(single)
            } else {
                lspDefinitions = locations
            }
        }
    }

    private func triggerLspReferences(line: Int, col: Int) {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspReferencesJson(
                path: wirePath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            lspReferences = json.map(OrbitLspLocationResult.parseLocations(fromJson:)) ?? []
            isReferencesOverlayOpen = true
        }
    }

    private func triggerLspCompletions(line: Int, col: Int) {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspCompletionsJson(
                path: wirePath,
                line: UInt32(max(1, line)),
                col: UInt32(max(1, col)),
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let items = json.map(OrbitLspCompletionResult.parse(fromJson:)) ?? []
            lspCompletions = items
            if items.isEmpty {
                isCompletionsOverlayOpen = false
                store.showToast(OrbitL10n.tr("No completions at cursor"), style: .info)
            } else {
                isCompletionsOverlayOpen = true
            }
        }
    }

    private func applyLspCompletion(_ item: OrbitLspCompletionResult) {
        isCompletionsOverlayOpen = false
        let ns = documentBox.text as NSString
        let offset = min(max(0, cursorState.utf16Offset), ns.length)
        let wordRange = OrbitCodeEditorLogic.identifierRange(in: ns, around: offset)
        let replaceRange = NSRange(
            location: wordRange.location,
            length: max(0, offset - wordRange.location)
        )
        applyUndoableProgrammaticEdit(ns.replacingCharacters(in: replaceRange, with: item.insertText))
        let nextOffset = replaceRange.location + (item.insertText as NSString).length
        cursorState.utf16Offset = nextOffset
        requestCursorMove(to: nextOffset)
        handleEditorTextChanged()
    }

    private func beginLspRename(line: Int, col: Int) {
        renameTargetLine = UInt32(max(1, line))
        renameTargetCol = UInt32(max(1, col))
        let ns = documentBox.text as NSString
        let offset = OrbitCodeEditorLogic.utf16Offset(in: ns, line: line, column: col)
        let identRange = OrbitCodeEditorLogic.identifierRange(in: ns, around: offset)
        renameSymbolDraft = identRange.length > 0 ? ns.substring(with: identRange) : ""
        isRenameSheetPresented = true
    }

    private func executeLspRename() {
        let newName = renameSymbolDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        isRenameSheetPresented = false
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let line = renameTargetLine
        let col = renameTargetCol
        let content = documentBox.text

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspRenameJson(
                path: wirePath,
                line: line,
                col: col,
                newName: newName,
                content: content
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            guard let json, let result = OrbitLspRenameResult.parse(fromJson: json, currentPath: wirePath) else {
                store.showToast(OrbitL10n.tr("Symbol rename did not produce edits"), style: .warning)
                return
            }
            if result.applied {
                await performReloadFromDisk()
                store.showToast(
                    OrbitL10n.fmt("Renamed across %d file(s)", max(1, result.modifiedFiles.count)),
                    style: .success
                )
            } else if !result.localFileEdits.isEmpty {
                applyUndoableProgrammaticEdit(OrbitLspFormatResult.applyEdits(result.localFileEdits, to: documentBox.text))
                handleEditorTextChanged()
                store.showToast(OrbitL10n.tr("Applied symbol rename edits"), style: .success)
            } else {
                store.showToast(OrbitL10n.tr("No rename edits applied"), style: .info)
            }
        }
    }

    private func triggerLspFormat() {
        guard activeFile?.writable == true else { return }
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        let savedLine = cursorState.line
        let savedCol = cursorState.column

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspFormatJson(path: wirePath, content: content)
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            guard let json, let parsed = OrbitLspFormatResult.parse(fromJson: json, currentPath: wirePath) else {
                store.showToast(OrbitL10n.tr("No LSP formatter available for this file"), style: .info)
                return
            }

            if parsed.appliedOnDisk {
                await performReloadFromDisk()
                store.showToast(OrbitL10n.tr("Formatted document"), style: .success)
                return
            }

            let nextText: String
            if let formatted = parsed.formattedText {
                nextText = OrbitCodeEditorLogic.normalizeToLF(formatted)
            } else if !parsed.edits.isEmpty {
                nextText = OrbitLspFormatResult.applyEdits(parsed.edits, to: content)
            } else {
                store.showToast(OrbitL10n.tr("Document already formatted"), style: .info)
                return
            }

            guard nextText != documentBox.text else {
                store.showToast(OrbitL10n.tr("Document already formatted"), style: .info)
                return
            }
            applyUndoableProgrammaticEdit(nextText)
            let nextOffset = OrbitCodeEditorLogic.utf16Offset(in: nextText as NSString, line: savedLine, column: savedCol)
            requestCursorMove(to: nextOffset)
            handleEditorTextChanged()
            store.showToast(OrbitL10n.tr("Formatted document"), style: .success)
        }
    }

    private func jumpToLspLocation(_ loc: OrbitLspLocationResult) {
        let sc = scope
        if OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
            requestedPath: path,
            candidatePath: loc.path,
            cwd: sc.effectiveCwd
        ) {
            applyFocusTarget(line: loc.line, endLine: loc.endLine, col: loc.col)
        } else {
            openWorkspaceFileAtLine(path: loc.path, line: loc.line, endLine: loc.endLine, col: loc.col)
        }
    }

    private func openWorkspaceFileAtLine(path targetPath: String, line: Int, endLine: Int?, col: Int) {
        let sc = scope
        let relPath = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(targetPath, cwd: sc.effectiveCwd)
        let resolvedPath = relPath.isEmpty ? targetPath : relPath
        store.openInspectorTab(
            .fileViewer,
            title: OrbitPathLogic.basename(resolvedPath),
            targetId: resolvedPath,
            focusLine: line,
            focusEndLine: endLine ?? line,
            focusColumn: col
        )
    }

    // MARK: - Inline AI Edit (`⌘⇧E`)

    private func openInlineAiEdit() {
        let ns = documentBox.text as NSString
        let selStart = min(max(0, cursorState.utf16Offset), ns.length)
        let selEnd = min(max(selStart, selStart + cursorState.selectionLength), ns.length)
        let startLoc = OrbitCodeEditorLogic.lineAndColumn(in: ns, utf16Offset: selStart)
        let endLoc = OrbitCodeEditorLogic.lineAndColumn(in: ns, utf16Offset: selEnd)
        inlineAiStartLine = startLoc.line
        inlineAiEndLine = max(startLoc.line, endLoc.line)
        let range = OrbitCodeEditorLogic.utf16LineRange(in: ns, startLine: inlineAiStartLine, endLine: inlineAiEndLine)
        inlineAiOriginalCode = ns.substring(with: range)
        inlineAiProposedCode = nil
        inlineAiInstruction = ""
        isInlineAiEditOpen = true
        inlineAiInputFocused = true
    }

    private func closeInlineAiEdit() {
        inlineAiTask?.cancel()
        isInlineAiRunning = false
        isInlineAiEditOpen = false
        inlineAiProposedCode = nil
    }

    private func executeInlineAiEdit() {
        let instruction = inlineAiInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !isInlineAiRunning else { return }
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let code = inlineAiOriginalCode
        let startLine = inlineAiStartLine
        let endLine = inlineAiEndLine

        isInlineAiRunning = true
        inlineAiTask?.cancel()
        inlineAiTask = Task { @MainActor in
            defer { isInlineAiRunning = false }
            let response = await store.runInlineAiEdit(
                path: wirePath,
                selectedCode: code,
                instruction: instruction,
                startLine: startLine,
                endLine: endLine
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            if let response, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inlineAiProposedCode = OrbitCodeEditorLogic.unwrapInlineAiCodeResponse(response)
            } else {
                store.showToast(OrbitL10n.tr("Inline AI edit returned no changes"), style: .warning)
            }
        }
    }

    private func acceptInlineAiProposal(_ proposed: String) {
        let ns = documentBox.text as NSString
        let range = OrbitCodeEditorLogic.utf16LineRange(in: ns, startLine: inlineAiStartLine, endLine: inlineAiEndLine)
        let normalizedProposal = OrbitCodeEditorLogic.normalizeToLF(proposed)
        applyUndoableProgrammaticEdit(ns.replacingCharacters(in: range, with: normalizedProposal))
        let nextOffset = range.location + (normalizedProposal as NSString).length
        cursorState.utf16Offset = nextOffset
        requestCursorMove(to: nextOffset)
        handleEditorTextChanged()
        closeInlineAiEdit()
        store.showToast(OrbitL10n.tr("Applied inline AI edit"), style: .success)
    }

    // MARK: - FIM Ghost Text Engine

    private func loadFimSettingsFromHost() {
        Task { @MainActor in
            guard let json = await store.fetchFimSettings() else { return }
            fimSettings = OrbitFimSettingsModel.parse(fromJson: json, localDebounceMs: fimSettings.debounceMs)
        }
    }

    private func saveFimSettings(_ next: OrbitFimSettingsModel) {
        guard let json = next.toWireJson() else { return }
        isSavingFimSettings = true
        Task { @MainActor in
            defer { isSavingFimSettings = false }
            let ok = await store.updateFimSettingsJson(json)
            if ok {
                fimSettings = next
                if !next.isEnabled {
                    clearFimGhost()
                }
            }
        }
    }

    private func scheduleDebouncedFimIfEnabled() {
        guard fimSettings.isEnabled, isCurrentBufferEditable else { return }
        let debounceNs = UInt64(fimSettings.effectiveDebounceMs) * 1_000_000
        let activeDocPath = path
        let expectedOffset = cursorState.utf16Offset
        fimTask?.cancel()
        fimTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: debounceNs)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  documentBox.activePath == activeDocPath,
                  cursorState.utf16Offset == expectedOffset else { return }
            requestFimCompletion(manual: false)
        }
    }

    private func requestFimCompletion(manual: Bool) {
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let language = resolvedLanguageIdentifier()
        let content = documentBox.text
        let line = cursorState.line
        let col = cursorState.column
        let anchor = cursorState.utf16Offset

        fimTask?.cancel()
        fimTask = Task { @MainActor in
            let raw = await store.requestFimCompletion(
                path: wirePath,
                language: language,
                content: content,
                cursorLine: line,
                cursorCol: col
            )
            guard !Task.isCancelled,
                  documentBox.activePath == activeDocPath,
                  documentBox.text == content,
                  cursorState.utf16Offset == anchor else { return }
            if let raw, let telemetry = OrbitFimResponseParser.extractTelemetry(fromRaw: raw), !telemetry.completion.isEmpty {
                lastFimTelemetry = telemetry
                fimGhostAnchorOffset = anchor
                fimGhostText = telemetry.completion
            } else if manual {
                store.showToast(OrbitL10n.tr("No inline edit suggestion available"), style: .info)
            }
        }
    }

    private func clearFimGhost() {
        fimGhostText = nil
        fimGhostAnchorOffset = nil
    }

    private func acceptFimSuggestion(wordOnly: Bool) -> Bool {
        guard isCurrentBufferEditable, let ghost = fimGhostText, !ghost.isEmpty else { return false }
        let chunk = wordOnly ? OrbitCodeEditorLogic.nextWordPrefix(of: ghost) : ghost
        guard !chunk.isEmpty else { return false }

        let remaining = wordOnly ? String(ghost.dropFirst(chunk.count)) : ""
        let ns = documentBox.text as NSString
        let safeLoc = min(max(0, cursorState.utf16Offset), ns.length)
        applyUndoableProgrammaticEdit(ns.replacingCharacters(in: NSRange(location: safeLoc, length: 0), with: chunk))

        let nextPos = safeLoc + (chunk as NSString).length
        cursorState.utf16Offset = nextPos
        requestCursorMove(to: nextPos)
        isDirty = true
        scheduleDirtyDraftSync()
        scheduleSyntaxHighlight(immediate: false)

        if !remaining.isEmpty {
            fimGhostAnchorOffset = nextPos
            fimGhostText = remaining
        } else {
            clearFimGhost()
        }
        return true
    }

    private func handleFimTypeThrough(_ typed: String) -> Bool {
        guard let ghost = fimGhostText, ghost.hasPrefix(typed) else {
            preserveFimGhostOnNextEdit = false
            clearFimGhost()
            return false
        }
        let nextRemaining = String(ghost.dropFirst(typed.count))
        if nextRemaining.isEmpty {
            preserveFimGhostOnNextEdit = false
            clearFimGhost()
        } else {
            preserveFimGhostOnNextEdit = true
            fimGhostAnchorOffset = (fimGhostAnchorOffset ?? cursorState.utf16Offset) + (typed as NSString).length
            fimGhostText = nextRemaining
        }
        return true
    }

    private func dismissActiveInlineOverlayOrFim() -> Bool {
        if fimGhostText != nil {
            clearFimGhost()
            return true
        }
        if isGoToLineOpen {
            isGoToLineOpen = false
            return true
        }
        if isSymbolOutlineOpen {
            isSymbolOutlineOpen = false
            return true
        }
        if isCodeActionsOpen {
            isCodeActionsOpen = false
            return true
        }
        if isCompletionsOverlayOpen {
            isCompletionsOverlayOpen = false
            return true
        }
        if lspHoverResult != nil {
            lspHoverResult = nil
            return true
        }
        if !lspDefinitions.isEmpty {
            lspDefinitions = []
            return true
        }
        if gutterDiagnosticPopover != nil {
            gutterDiagnosticPopover = nil
            return true
        }
        if isInlineAiEditOpen {
            closeInlineAiEdit()
            return true
        }
        if isMarkdownFindBarOpen {
            isMarkdownFindBarOpen = false
            markdownFindQuery = ""
            return true
        }
        return false
    }

    // MARK: - Rich Media & ANSI Log Tail Helpers

    private func loadRichMediaAsset(for modality: OrbitFileViewerModality) async {
        isLoadingMedia = true
        mediaLoadError = nil
        let activeDocPath = path
        let wirePath = normalizedRelPath

        guard let url = await store.resolveMediaURLAsync(pathOrUrl: wirePath) else {
            isLoadingMedia = false
            mediaLoadError = OrbitL10n.tr("Could not resolve media URL for this workspace file")
            return
        }
        guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
        resolvedMediaURL = url

        switch modality {
        case .image:
            let fetchURL = OrbitMacMediaURLHelper.imagePreviewURL(from: url, maxEdge: 1920) ?? url
            do {
                let (data, _) = try await URLSession.shared.data(from: fetchURL)
                guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
                if let img = NSImage(data: data) {
                    loadedImage = img
                } else {
                    mediaLoadError = OrbitL10n.tr("Unsupported image format")
                }
            } catch {
                if !Task.isCancelled {
                    mediaLoadError = error.localizedDescription
                }
            }

        case .pdf:
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
                if let doc = PDFDocument(data: data) {
                    loadedPDF = doc
                    pdfPageCount = doc.pageCount
                    pdfCurrentPage = doc.pageCount > 0 ? 1 : 0
                } else {
                    mediaLoadError = OrbitL10n.tr("Unable to parse PDF document")
                }
            } catch {
                if !Task.isCancelled {
                    mediaLoadError = error.localizedDescription
                }
            }

        case .video, .audio:
            teardownAVPlayer()
            let player = AVPlayer(url: url)
            avPlayer = player
            avPlaybackSeconds = 0
            let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
            avTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
                let secs = CMTimeGetSeconds(time)
                if secs.isFinite && secs >= 0 {
                    Task { @MainActor in
                        avPlaybackSeconds = secs
                    }
                }
            }

        default:
            break
        }
        isLoadingMedia = false
    }

    private func teardownAVPlayer() {
        if let player = avPlayer, let observer = avTimeObserver {
            player.removeTimeObserver(observer)
        }
        avTimeObserver = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
        avPlaybackSeconds = 0
    }

    private func updateAnsiTailPolling(enabled: Bool) {
        ansiTailTask?.cancel()
        ansiTailTask = nil
        guard enabled else { return }
        let activeDocPath = path
        ansiTailTask = Task { @MainActor in
            while !Task.isCancelled && isAnsiTailFollow && documentBox.activePath == activeDocPath {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled, isAnsiTailFollow, documentBox.activePath == activeDocPath else { return }
                pollAnsiTailOnce()
            }
        }
    }

    private func pollAnsiTailOnce() {
        let sc = scope
        guard let core = store.session?.core, !sc.hostId.isEmpty, let validCwd = sc.validCwd else { return }
        let activeDocPath = path
        let wirePath = normalizedRelPath
        Task { @MainActor in
            let fetched: FfiWorkspaceFile? = await OrbitCoreExecutor.shared.run(lane: .utility) {
                try? core.readWorkspaceFileRequest(
                    req: FfiReadWorkspaceFileRequest(
                        hostId: sc.hostId,
                        cwd: validCwd,
                        path: wirePath,
                        offsetBytes: nil,
                        maxBytes: 512_000,
                        expectedEtag: nil
                    )
                )
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath, let fetched else { return }
            loadedFile = fetched
            let normalized = OrbitCodeEditorLogic.normalizeToLF(fetched.content)
            if documentBox.text != normalized {
                documentBox.preserveUndoOnNextReplace = false
                documentBox.text = normalized
                documentBox.lineStartOffsets = OrbitCodeEditorLogic.computeLineStartOffsets(in: normalized as NSString)
                externalDocumentVersion &+= 1
                loadedEtag = fetched.etag
            }
        }
    }

    // MARK: - Secondary File Actions

    private func askSideQuestionAboutFile() {
        let snippet = OrbitCodeEditorLogic.sideQuestionContextSnippet(
            path: normalizedRelPath,
            text: documentBox.text,
            selectionStart: cursorState.utf16Offset,
            selectionLength: cursorState.selectionLength,
            lineStarts: documentBox.lineStartOffsets
        )
        store.openSideQuestionWithContext(
            title: "/btw · \(OrbitPathLogic.basename(normalizedRelPath))",
            contextSnippet: snippet,
            seedQuestion: nil
        )
    }

    private func saveFileAsWithPanel(scope: OrbitInspectorTabScopeContext) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = OrbitPathLogic.basename(normalizedRelPath)
        panel.canCreateDirectories = true
        if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            panel.directoryURL = downloads
        }
        guard let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) else {
            return
        }
        let currentModality = modality
        let textSnapshot = documentBox.text
        let lineEndingSnapshot = detectedLineEnding
        let wirePath = normalizedRelPath

        panel.beginSheetModal(for: hostWindow) { response in
            guard response == .OK, let destinationURL = panel.url else { return }
            Task { @MainActor in
                if currentModality == .code || currentModality == .markdown || currentModality == .ansiLog {
                    let content = OrbitCodeEditorLogic.applyLineEnding(textSnapshot, lineEnding: lineEndingSnapshot)
                    do {
                        try content.write(to: destinationURL, atomically: true, encoding: .utf8)
                        store.showToast(OrbitL10n.fmt("Saved to %@", destinationURL.lastPathComponent), style: .success)
                    } catch {
                        store.showToast(error.localizedDescription, style: .error)
                    }
                    return
                }

                guard let desktop = store.desktopBridge, !scope.hostId.isEmpty else {
                    store.showToast(OrbitL10n.tr("Connect a host to download remote media"), style: .warning)
                    return
                }
                let cwd = scope.effectiveCwd
                let destPath = destinationURL.path
                do {
                    _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try desktop.saveMediaFile(hostId: scope.hostId, cwd: cwd, path: wirePath, destinationPath: destPath)
                    }
                    store.showToast(OrbitL10n.fmt("Saved to %@", destinationURL.lastPathComponent), style: .success)
                } catch {
                    store.showToast(error.localizedDescription, style: .error)
                }
            }
        }
    }

    private func openCurrentFileExternally(scope: OrbitInspectorTabScopeContext) {
        if let localPath = OrbitInspectorTabScopeContext.localFilesystemPath(for: path, tab: tab, store: store) {
            let preferred = preferences.preferredExternalEditor
            if OrbitExternalEditorService.open(
                path: localPath,
                line: cursorState.line,
                preferredEditorId: preferred.isEmpty ? nil : preferred
            ) {
                return
            }
            if OrbitExternalEditorService.openLocalFileExternally(localPath) {
                return
            }
        }
        guard let desktop = store.desktopBridge, !scope.hostId.isEmpty else {
            store.showToast(OrbitL10n.tr("Unable to open file externally"), style: .warning)
            return
        }
        let cwd = scope.effectiveCwd
        let wirePath = normalizedRelPath
        Task { @MainActor in
            do {
                try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                    try desktop.openLocalFileExternally(hostId: scope.hostId, cwd: cwd, rawPath: wirePath)
                }
            } catch {
                store.showToast(error.localizedDescription, style: .error)
            }
        }
    }

    private func revealCurrentFileInFinder() {
        guard let localPath = OrbitInspectorTabScopeContext.localFilesystemPath(for: path, tab: tab, store: store) else {
            return
        }
        if !OrbitExternalEditorService.revealInFinder(localPath) {
            store.showToast(OrbitL10n.tr("File not found on local disk"), style: .warning)
        }
    }

    private func reloadFileFromDisk() {
        if isDirty {
            showReloadDiscardConfirm = true
            return
        }
        Task { @MainActor in
            await performReloadFromDisk()
        }
    }

    private func performReloadFromDisk() async {
        let sc = scope
        let activeDocPath = path
        store.ui.removeDirtyFileDraft(forKey: draftKey)
        if rawDraftKey != draftKey {
            store.ui.removeDirtyFileDraft(forKey: rawDraftKey)
        }
        let reloaded = await store.loadFilePreviewReturning(
            path: activeDocPath,
            hostId: sc.hostId.isEmpty ? nil : sc.hostId,
            cwd: sc.validCwd,
            updateActiveSingleton: paneSlot == 0
        )
        guard documentBox.activePath == activeDocPath else { return }
        if let reloaded {
            loadedFile = reloaded
        }
        hydrateFromLoadedFile(force: true)
        refreshDiagnostics()
    }

    private func cancelAllTasks() {
        diagnosticsTask?.cancel()
        fimTask?.cancel()
        saveTask?.cancel()
        highlightTask?.cancel()
        progressiveChunksTask?.cancel()
        draftSyncTask?.cancel()
        lspActionTask?.cancel()
        inlineAiTask?.cancel()
        focusClearTask?.cancel()
        ansiTailTask?.cancel()
        symbolOutlineTask?.cancel()
        lspServersTask?.cancel()
        markdownPreviewRefreshTask?.cancel()
    }
}
