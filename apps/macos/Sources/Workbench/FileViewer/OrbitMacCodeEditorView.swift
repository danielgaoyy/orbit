import AppKit
import AVFoundation
import AVKit
import Foundation
import OrbitAppleLogic
import PDFKit
import SwiftUI

// MARK: - Markdown View Mode

enum OrbitMarkdownViewMode: String, CaseIterable, Equatable {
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

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    // Core buffer & editing state (Calm Read-Only View Mode by default!)
    @State var activeHostId: String = ""
    @State var activeCwd: String = ""
    @State var loadedFile: FfiWorkspaceFile? = nil
    @State var documentBox = OrbitCodeEditorDocumentBox()
    @State var externalDocumentVersion: Int = 0
    @State var cursorState = OrbitCodeEditorCursorState()
    @State var loadedEtag: String?
    @State var hydratedFileSignature: String = ""
    @State var detectedLineEnding: OrbitLineEnding = .lf
    @State var isDirty: Bool = false
    @State var isSaving: Bool = false
    @State var isEditingMode: Bool = false
    @State var markdownViewMode: OrbitMarkdownViewMode = .preview
    @State var conflictBanner: String?
    @State var showReloadDiscardConfirm: Bool = false
    @State var cursorRequest: OrbitCodeEditorCursorRequest?
    @State var findBarRequestNonce: UInt64 = 0
    @State var focusEditorNonce: UInt64 = 0
    @State var activeFocusRange: ClosedRange<Int>? = nil
    @State var lastHandledFocusSignature: String = ""

    // Progressive / Lazy & Incremental Dirty Syntax Highlighting State
    // (Highlighted arrays & chunk sets live on non-observable `documentBox` so offscreen chunks never re-render SwiftUI.)
    @State var highlightRevision: UInt64 = 0
    @State var lastVisibleLineRange: ClosedRange<Int> = 1...120

    // Markdown preview cache + Debounced Find bar
    @State var markdownBlocks: [FfiRichBlock] = []
    @State var markdownBlocksRevision: UInt64 = 0
    @State var markdownFallbackDirectivesText: String = ""
    @State var isParsingMarkdownPreview: Bool = false
    @State var hasStartedMarkdownCodeHighlighting: Bool = false
    @State var markdownRouter = OrbitMacStageActionRouter()
    @State var isMarkdownFindBarOpen: Bool = false
    @State var markdownFindQuery: String = ""
    @State var debouncedMarkdownFindQuery: String = ""
    @State var markdownFindMatchCount: Int = 0
    @State var markdownFindTask: Task<Void, Never>? = nil
    @FocusState var markdownFindFieldFocused: Bool

    // Go-to-Line (`⌃G`) & Document Symbol Outline (`⌘⇧O`)
    @State var isGoToLineOpen: Bool = false
    @State var goToLineDraft: String = ""
    @FocusState var goToLineFieldFocused: Bool
    @State var isSymbolOutlineOpen: Bool = false
    @State var symbolOutlineQuery: String = ""
    @State var symbolOutlineItems: [OrbitDocumentSymbolItem] = []
    @State var symbolOutlineIsFromLsp: Bool = false
    @State var isLoadingSymbols: Bool = false
    @FocusState var symbolOutlineFieldFocused: Bool

    // Multi-modality asset state (Image / PDF / AVKit / ANSI Log)
    @State var resolvedMediaURL: URL? = nil
    @State var loadedImage: NSImage? = nil
    @State var imageZoom: CGFloat = 1.0
    @State var loadedPDF: PDFDocument? = nil
    @State var pdfCurrentPage: Int = 1
    @State var pdfPageCount: Int = 0
    @State var pdfNavToken: Int = 0
    @State var pdfNavDelta: Int = 0
    @State var avPlayer: AVPlayer? = nil
    @State var avPlaybackSeconds: Double = 0
    @State var avTimeObserver: Any? = nil
    @State var mediaLoadError: String? = nil
    @State var isLoadingMedia: Bool = false
    @State var isAnsiTailFollow: Bool = false
    @State var ansiTailTask: Task<Void, Never>? = nil

    // Full Interactive LSP state
    @State var diagnostics: [OrbitEditorDiagnostic] = []
    @State var isDiagnosticsDrawerOpen: Bool = false
    @State var diagnosticsSeverityFilter: String = "all"
    @State var gutterDiagnosticPopover: (line: Int, items: [OrbitEditorDiagnostic])? = nil
    @State var lspHoverResult: OrbitLspHoverResult? = nil
    @State var lspDefinitions: [OrbitLspLocationResult] = []
    @State var lspReferences: [OrbitLspLocationResult] = []
    @State var isReferencesOverlayOpen: Bool = false
    @State var lspCompletions: [OrbitLspCompletionResult] = []
    @State var isCompletionsOverlayOpen: Bool = false
    @State var lspCodeActions: [OrbitLspCodeActionItem] = []
    @State var isCodeActionsOpen: Bool = false
    @State var isApplyingCodeAction: Bool = false
    @State var lspServers: [OrbitLspServerStatusItem] = []
    @State var isLspServersPopoverPresented: Bool = false
    @State var isLoadingLspServers: Bool = false
    @State var restartingServerIds: Set<String> = []
    @State var isRenameSheetPresented: Bool = false
    @State var renameSymbolDraft: String = ""
    @State var renameTargetLine: UInt32 = 1
    @State var renameTargetCol: UInt32 = 1
    @State var isLspBusy: Bool = false

    // Inline AI Edit state (`⌘⇧E`)
    @State var isInlineAiEditOpen: Bool = false
    @State var inlineAiInstruction: String = ""
    @State var inlineAiStartLine: Int = 1
    @State var inlineAiEndLine: Int = 1
    @State var inlineAiOriginalCode: String = ""
    @State var inlineAiProposedCode: String? = nil
    @State var inlineAiDiffRows: [OrbitInlineEditDiffRow] = []
    @State var isInlineAiRunning: Bool = false
    @FocusState var inlineAiInputFocused: Bool

    // FIM Ghost Text & Settings state
    @State var fimSettings = OrbitFimSettingsModel()
    @State var isFimSettingsPresented: Bool = false
    @State var isSavingFimSettings: Bool = false
    @State var fimGhostText: String? = nil
    @State var fimGhostAnchorOffset: Int? = nil
    @State var preserveFimGhostOnNextEdit: Bool = false
    @State var lastFimTelemetry: OrbitFimTelemetry? = nil

    // Background Tasks
    @State var diagnosticsTask: Task<Void, Never>? = nil
    @State var fimTask: Task<Void, Never>? = nil
    @State var saveTask: Task<Void, Never>? = nil
    @State var highlightTask: Task<Void, Never>? = nil
    @State var progressiveChunksTask: Task<Void, Never>? = nil
    @State var draftSyncTask: Task<Void, Never>? = nil
    @State var lspActionTask: Task<Void, Never>? = nil
    @State var inlineAiTask: Task<Void, Never>? = nil
    @State var focusClearTask: Task<Void, Never>? = nil
    @State var symbolOutlineTask: Task<Void, Never>? = nil
    @State var lspServersTask: Task<Void, Never>? = nil
    @State var markdownPreviewRefreshTask: Task<Void, Never>? = nil
    @State var markdownPreviewParseTask: Task<Void, Never>? = nil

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

    var scope: OrbitInspectorTabScopeContext {
        OrbitInspectorTabScopeContext.resolve(tab: tab, paneSlot: paneSlot, store: store)
    }

    var normalizedRelPath: String {
        let sc = scope
        let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            path,
            cwd: sc.effectiveCwd,
            allowLocalSymlinkResolution: sc.isLocalHost
        )
        return rel.isEmpty ? path : rel
    }

    var isFocusedFilePane: Bool {
        OrbitInspectorTabScopeContext.isSlotFocused(paneSlot: paneSlot, store: store)
    }

    var draftKey: String {
        let sc = scope
        return OrbitMacAppStore.filePreviewCacheKey(
            hostId: sc.hostId,
            cwd: sc.effectiveCwd,
            path: normalizedRelPath
        )
    }

    var rawDraftKey: String {
        let sc = scope
        return OrbitMacAppStore.filePreviewCacheKey(
            hostId: sc.hostId,
            cwd: sc.effectiveCwd,
            path: path
        )
    }

    var matchingTab: OrbitSidePanelTab? {
        if let tab { return tab }
        let sc = scope
        if let active = store.sidePanel.activeTab,
           active.kind == .fileViewer,
           let target = active.targetId,
           OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
               requestedPath: path,
               candidatePath: target,
               cwd: sc.effectiveCwd,
               allowLocalSymlinkResolution: sc.isLocalHost
           ) {
            return active
        }
        return store.sidePanel.tabs.first(where: {
            guard $0.kind == .fileViewer, let target = $0.targetId else { return false }
            return OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: path,
                candidatePath: target,
                cwd: sc.effectiveCwd,
                allowLocalSymlinkResolution: sc.isLocalHost
            )
        })
    }

    var effectiveFocusTarget: (line: Int, endLine: Int, col: Int, nonce: UInt64)? {
        if let currentTab = matchingTab, let tabLine = currentTab.focusLine, tabLine > 0 {
            let nonce = max(focusNonce, currentTab.focusNonce)
            return (tabLine, max(tabLine, currentTab.focusEndLine ?? tabLine), max(1, currentTab.focusColumn ?? 1), nonce)
        }
        if let explicitLine = focusLine, explicitLine > 0 {
            return (explicitLine, max(explicitLine, focusEndLine ?? explicitLine), max(1, focusColumn ?? 1), focusNonce)
        }
        return nil
    }

    func matchesCurrentPath(_ candidate: FfiWorkspaceFile) -> Bool {
        let sc = scope
        return OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
            requestedPath: path,
            candidatePath: candidate.path,
            resolvedCandidatePath: candidate.resolvedPath,
            cwd: sc.effectiveCwd,
            allowLocalSymlinkResolution: sc.isLocalHost
        )
    }

    var activeFile: FfiWorkspaceFile? {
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

    var activeFileLoadError: String? {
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

    var modality: OrbitFileViewerModality {
        OrbitCodeEditorLogic.classifyModality(path: normalizedRelPath, file: activeFile)
    }

    var isCodeCanvasVisible: Bool {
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

    var isCurrentFileWritableAndComplete: Bool {
        activeFile?.writable == true && activeFile?.truncated == false
    }

    var isCurrentBufferEditable: Bool {
        guard isCurrentFileWritableAndComplete else { return false }
        switch modality {
        case .markdown:
            return markdownViewMode == .edit || markdownViewMode == .split
        case .code, .ansiLog:
            return isEditingMode
        default:
            return false
        }
    }

    var scopedGitReview: FfiGitReview? {
        let sc = scope
        return store.gitReview(hostId: sc.hostId, cwd: sc.validCwd, staged: false)
    }

    var isFileInGitDiff: Bool {
        guard let review = scopedGitReview else { return false }
        let sc = scope
        let normalizedTarget = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            path,
            cwd: sc.effectiveCwd,
            allowLocalSymlinkResolution: sc.isLocalHost
        )
        return review.changedFiles.contains {
            if $0.path == path || (!normalizedTarget.isEmpty && $0.path == normalizedTarget) {
                return true
            }
            return OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                requestedPath: normalizedTarget.isEmpty ? path : normalizedTarget,
                candidatePath: $0.path,
                cwd: sc.effectiveCwd,
                allowLocalSymlinkResolution: sc.isLocalHost
            )
        }
    }

    var gitMarkersByLine: [Int: OrbitGutterGitMarker] {
        guard let review = scopedGitReview else { return [:] }
        let sc = scope
        let key = "\(sc.hostId)::\(sc.effectiveCwd)::\(path)::\(review.diffRevision)::\(review.revision)"
        if documentBox.cachedGitMarkersKey == key {
            return documentBox.cachedGitMarkersByLine
        }
        let computed = OrbitCodeEditorLogic.extractGitGutterMarkers(
            path: path,
            cwd: sc.effectiveCwd,
            review: review,
            allowLocalSymlinkResolution: sc.isLocalHost
        )
        documentBox.cachedGitMarkersKey = key
        documentBox.cachedGitMarkersByLine = computed
        return computed
    }

    var errorCount: Int {
        diagnostics.filter(\.isError).count
    }

    var warningCount: Int {
        diagnostics.filter(\.isWarning).count
    }

    var effectiveFimLatencyMs: Int? {
        store.workbench.lastFimLatencyMs ?? lastFimTelemetry?.latencyMs
    }

    var effectiveFimSource: String? {
        store.workbench.lastFimSource ?? lastFimTelemetry?.source
    }

    public var body: some View {
        let palette = preferences.resolvedPalette(for: colorScheme)
        let sc = scope
        let file = activeFile
        let currentModality = modality
        let isAppVisible = OrbitMacAppVisibilityState.shared.isVisible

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

            if let file, file.truncated,
               (currentModality == .code || currentModality == .markdown || currentModality == .ansiLog) {
                truncatedReadOnlyBanner(file: file, scope: sc, palette: palette)
                OrbitMacHairline()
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
        .onChange(of: store.ui.staleFileKeys.contains(draftKey) || store.ui.staleFileKeys.contains(rawDraftKey)) { _, isStale in
            guard isStale else { return }
            if !isDirty {
                silentlyRevalidateIfClean()
            } else if conflictBanner == nil {
                conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
            }
        }
        .onChange(of: markdownFindQuery) { _, nextQuery in
            scheduleDebouncedMarkdownFindCount(query: nextQuery)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            silentlyRevalidateIfClean()
        }
        .onChange(of: isAnsiTailFollow) { _, enabled in
            updateAnsiTailPolling(enabled: enabled)
        }
        .onChange(of: isAppVisible) { _, visibleNow in
            if isAnsiTailFollow {
                updateAnsiTailPolling(enabled: visibleNow)
            }
        }
        .onDisappear {
            flushDirtyDraftForActiveBuffer()
            cancelAllTasks()
            teardownAVPlayer()
        }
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
                    contentRevisionKey: "\(file?.etag ?? "")::\(documentBox.text.utf8.count)::\(externalDocumentVersion)",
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
            highlightRevision: highlightRevision,
            ghostText: fimGhostText,
            ghostAnchorOffset: fimGhostAnchorOffset,
            onTextEdited: { handleEditorTextChanged() },
            onSave: { saveFile(forceOverwrite: false) },
            onToggleEdit: { toggleEditModeFromShortcut() },
            onInlineAiEdit: {
                if file?.writable == true && file?.truncated == false {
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
}
