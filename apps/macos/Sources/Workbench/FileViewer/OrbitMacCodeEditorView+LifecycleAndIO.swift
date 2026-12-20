import AppKit
import AVFoundation
import Foundation
import OrbitAppleLogic
import PDFKit
import SwiftUI

// MARK: - Lifecycle, Hydration, Incremental Dirty Highlighting, Scoped Save & Media Loading

extension OrbitMacCodeEditorView {

    /// Synchronously persists any pending dirty draft against the PREVIOUS `(activeHostId, activeCwd, documentBox.activePath)`
    /// before cancelling `draftSyncTask` or resetting `documentBox` during rapid file switches (`< 250ms` keystroke safety).
    func flushDirtyDraftForActiveBuffer() {
        draftSyncTask?.cancel()
        draftSyncTask = nil
        guard isDirty, !activeHostId.isEmpty, !documentBox.activePath.isEmpty else { return }
        let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            documentBox.activePath,
            cwd: activeCwd
        )
        let normalized = rel.isEmpty ? documentBox.activePath : rel
        let key = OrbitMacAppStore.filePreviewCacheKey(
            hostId: activeHostId,
            cwd: activeCwd,
            path: normalized
        )
        store.ui.setDirtyFileDraft(documentBox.text, forKey: key)
    }

    func initializeForCurrentPath() async {
        flushDirtyDraftForActiveBuffer()
        cancelAllTasks()
        teardownAVPlayer()

        let sc = scope
        let targetPath = path
        activeHostId = sc.hostId
        activeCwd = sc.effectiveCwd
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
        isDiagnosticsDrawerOpen = false
        highlightedLines = []
        highlightedByLineNumber = [:]
        completedHighlightChunks = []
        inFlightHighlightChunks = []
        highlightRevision &+= 1
        lastVisibleLineRange = 1...120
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

    func configureMarkdownRouter() {
        let sc = scope
        markdownRouter.store = store
        markdownRouter.onOpenFile = { target in
            sc.openFileAtLocation(path: target, store: store)
        }
        markdownRouter.onOpenFileAtLine = { target, startLine, endLine, col in
            openWorkspaceFileAtLine(path: target, line: startLine ?? 1, endLine: endLine, col: col ?? 1)
        }
        markdownRouter.onOpenDiff = { target in
            let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(target, cwd: sc.effectiveCwd)
            sc.openInspectorTab(
                .review,
                title: OrbitL10n.tr("Review"),
                targetId: rel.isEmpty ? target : rel,
                store: store
            )
        }
        markdownRouter.onOpenBrowser = { urlStr in
            sc.openInspectorTab(.browser, title: OrbitL10n.tr("Browser"), targetId: urlStr, store: store)
        }
        markdownRouter.onOpenMedia = { target, alt, mediaKind in
            store.openMediaPreview(
                pathOrUrl: target,
                alt: alt,
                mediaKind: mediaKind,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
        }
        markdownRouter.onOpenLink = { urlStr in
            store.openStageLink(urlStr)
        }
        markdownRouter.onResolveMediaURL = { target in
            await store.resolveMediaURLAsync(
                pathOrUrl: target,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
        }
    }

    func hydrateFromLoadedFile(force: Bool) {
        guard let file = activeFile else { return }
        let sig = "\(file.path)::\(file.etag ?? "")::\(file.content.utf8.count)::\(file.contentKind)"
        guard force || (!isDirty && hydratedFileSignature != sig) else { return }

        detectedLineEnding = OrbitCodeEditorLogic.detectLineEnding(in: file.content, serverHint: file.lineEnding)
        let normalizedDiskText = OrbitCodeEditorLogic.normalizeToLF(file.content)

        let restoredDraft = store.ui.dirtyFileDraft(forKey: draftKey)
            ?? (rawDraftKey != draftKey ? store.ui.dirtyFileDraft(forKey: rawDraftKey) : nil)
        let hasUnsavedDraft = (restoredDraft != nil && restoredDraft != normalizedDiskText)
        let effectiveText = restoredDraft ?? normalizedDiskText
        let resolvedModality = OrbitCodeEditorLogic.classifyModality(path: normalizedRelPath, file: file)

        if force {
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

        let sc = scope
        activeHostId = sc.hostId
        activeCwd = sc.effectiveCwd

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

    // MARK: - Progressive & Lazy On-Scroll 250-Line Chunk & Incremental Dirty Window Highlighting

    func handleScrolledVisibleLines(_ visibleLines: ClosedRange<Int>) {
        lastVisibleLineRange = visibleLines
        guard modality == .code || modality == .markdown else { return }
        let totalLines = documentBox.lineStartOffsets.count

        if isDirty {
            guard totalLines > OrbitCodeEditorLogic.largeFileLineThreshold else { return }
            let missingVisible = !highlightedByLineNumber.keys.contains(visibleLines.lowerBound)
                || !highlightedByLineNumber.keys.contains(min(totalLines, visibleLines.upperBound))
            if missingVisible {
                scheduleSyntaxHighlight(immediate: false)
            }
            return
        }

        let chunkSize = OrbitCodeEditorLogic.syntaxHighlightChunkSize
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

    func startProgressiveChunkHighlighting(priorityLine: Int) {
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

    func highlightSingle250LineChunk(chunkIndex: Int) {
        let gen = documentBox.syntaxHighlightGeneration
        Task { @MainActor in
            await highlightChunkAsync(chunkIndex: chunkIndex, expectedGen: gen)
        }
    }

    func highlightChunkAsync(chunkIndex: Int, expectedGen: UInt64) async {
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

    func silentlyRevalidateIfClean() {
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

    func setEditingMode(_ editing: Bool) {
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

    func setMarkdownViewMode(_ mode: OrbitMarkdownViewMode) {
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

    func toggleEditModeFromShortcut() {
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

    func handleInspectorFindShortcut() {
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

    func applyPendingFocusTargetIfNeeded() {
        guard activeFile != nil, let focus = effectiveFocusTarget else { return }
        let sig = "\(normalizedRelPath)::\(focus.line)::\(focus.endLine)::\(focus.col)::\(focus.nonce)"
        guard sig != lastHandledFocusSignature else { return }
        lastHandledFocusSignature = sig
        applyFocusTarget(line: focus.line, endLine: focus.endLine, col: focus.col)
    }

    func applyFocusTarget(line: Int, endLine: Int, col: Int) {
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

    func openGoToLineBar() {
        guard modality == .code || modality == .markdown || modality == .ansiLog else { return }
        goToLineDraft = "\(cursorState.line)"
        isGoToLineOpen = true
        goToLineFieldFocused = true
    }

    func commitGoToLine() {
        let totalLines = max(1, documentBox.lineStartOffsets.count)
        guard let parsed = OrbitCodeEditorLogic.parseGoToLineSpec(goToLineDraft, maxLine: totalLines) else {
            return
        }
        isGoToLineOpen = false
        applyFocusTarget(line: parsed.line, endLine: parsed.line, col: parsed.column)
    }

    func openSymbolOutline() {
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
        let sc = scope
        symbolOutlineTask = Task { @MainActor in
            defer { isLoadingSymbols = false }
            guard let json = await store.queryLspDocumentSymbolsJson(
                path: targetPath,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            ) else { return }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let lspSymbols = OrbitCodeEditorSymbolOutlineLogic.parseLspSymbols(fromJson: json, currentPath: targetPath)
            if !lspSymbols.isEmpty {
                symbolOutlineItems = lspSymbols
                symbolOutlineIsFromLsp = true
            }
        }
    }

    func jumpToDocumentSymbol(_ symbol: OrbitDocumentSymbolItem) {
        isSymbolOutlineOpen = false
        applyFocusTarget(line: symbol.line, endLine: symbol.endLine, col: symbol.col)
    }

    func requestCursorMove(to offset: Int, endOffset: Int? = nil, centerScroll: Bool = false) {
        let nextNonce = (cursorRequest?.nonce ?? 0) &+ 1
        cursorRequest = OrbitCodeEditorCursorRequest(
            nonce: nextNonce,
            offset: offset,
            endOffset: endOffset,
            centerScroll: centerScroll
        )
    }

    // MARK: - Edit Handling, Dirty Draft Sync & Incremental Window Syntax Highlighting

    func applyUndoableProgrammaticEdit(_ nextText: String) {
        if !isEditingMode && activeFile?.writable == true {
            isEditingMode = true
        }
        documentBox.preserveUndoOnNextReplace = true
        documentBox.text = nextText
        documentBox.lineStartOffsets = OrbitCodeEditorLogic.computeLineStartOffsets(in: nextText as NSString)
        externalDocumentVersion &+= 1
    }

    func handleEditorTextChanged() {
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

    func scheduleDebouncedMarkdownPreviewRefresh() {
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

    func scheduleDirtyDraftSync() {
        let targetHost = activeHostId.isEmpty ? scope.hostId : activeHostId
        let targetCwd = activeCwd.isEmpty ? scope.effectiveCwd : activeCwd
        let targetDocPath = documentBox.activePath.isEmpty ? path : documentBox.activePath
        let rel = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(targetDocPath, cwd: targetCwd)
        let key = OrbitMacAppStore.filePreviewCacheKey(
            hostId: targetHost,
            cwd: targetCwd,
            path: rel.isEmpty ? targetDocPath : rel
        )
        draftSyncTask?.cancel()
        draftSyncTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, isDirty, documentBox.activePath == targetDocPath else { return }
            store.ui.setDirtyFileDraft(documentBox.text, forKey: key)
        }
    }

    func scheduleSyntaxHighlight(immediate: Bool) {
        guard let core = store.session?.core else { return }
        let targetPath = path
        let language = resolvedLanguageIdentifier()
        let codeSnapshot = documentBox.text
        let startsSnapshot = documentBox.lineStartOffsets
        let totalLines = max(1, startsSnapshot.count)
        let curLine = min(max(1, cursorState.line), totalLines)
        let visRange = lastVisibleLineRange
        documentBox.syntaxHighlightGeneration &+= 1
        let gen = documentBox.syntaxHighlightGeneration

        let useIncrementalWindow = totalLines > OrbitCodeEditorLogic.largeFileLineThreshold
        let targetWindow: ClosedRange<Int> = {
            if useIncrementalWindow {
                let mergedLo = min(max(1, visRange.lowerBound), curLine)
                let mergedHi = min(totalLines, max(visRange.upperBound, curLine))
                return OrbitCodeEditorLogic.highlightLineWindow(
                    visibleLines: mergedLo...max(mergedLo, mergedHi),
                    totalLineCount: totalLines,
                    overscan: OrbitCodeEditorLogic.highlightViewportOverscanLines
                )
            } else {
                return 1...totalLines
            }
        }()

        let sliceCode: String = useIncrementalWindow
            ? OrbitCodeEditorLogic.sliceLines(
                in: codeSnapshot as NSString,
                lineStarts: startsSnapshot,
                startLine: targetWindow.lowerBound,
                endLine: targetWindow.upperBound
            )
            : codeSnapshot
        let maxLinesToTokenize = UInt32(max(1, targetWindow.upperBound - targetWindow.lowerBound + 1))

        highlightTask?.cancel()
        highlightTask = Task { @MainActor in
            if !immediate {
                do {
                    try await Task.sleep(nanoseconds: 140_000_000)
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
                        code: sliceCode,
                        maxLines: min(5_000, maxLinesToTokenize),
                        plainLineNumbers: []
                    )
                )
            }
            guard !Task.isCancelled,
                  documentBox.activePath == targetPath,
                  documentBox.syntaxHighlightGeneration == gen else { return }

            if useIncrementalWindow {
                for staleKey in highlightedByLineNumber.keys where staleKey > totalLines || targetWindow.contains(staleKey) {
                    highlightedByLineNumber.removeValue(forKey: staleKey)
                }
                let lineOffset = UInt32(targetWindow.lowerBound - 1)
                for line in highlighted.lines {
                    let shiftedNum = lineOffset + line.lineNumber
                    highlightedByLineNumber[Int(shiftedNum)] = FfiHighlightedLine(
                        lineNumber: shiftedNum,
                        tokens: line.tokens
                    )
                }
                highlightedLines = highlightedByLineNumber.keys.sorted().compactMap { highlightedByLineNumber[$0] }
            } else {
                highlightedByLineNumber.removeAll(keepingCapacity: true)
                for line in highlighted.lines {
                    highlightedByLineNumber[Int(line.lineNumber)] = line
                }
                highlightedLines = highlighted.lines
            }
            highlightRevision &+= 1
        }
    }

    func refreshMarkdownPreviewBlocks(from markdown: String) {
        let targetPath = path
        Task { @MainActor in
            let blocks: [FfiRichBlock] = await OrbitCoreExecutor.shared.run(lane: .utility) {
                parseMarkdownPreview(markdown: markdown, streaming: false)
            }
            guard !Task.isCancelled, documentBox.activePath == targetPath else { return }
            markdownBlocks = blocks
        }
    }

    func resolvedLanguageIdentifier() -> String {
        if let lang = activeFile?.language, !lang.isEmpty {
            return lang
        }
        let ext = OrbitPathLogic.pathExtension(normalizedRelPath).lowercased()
        return ext.isEmpty ? "text" : ext
    }
}
