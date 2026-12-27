import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI

// MARK: - Scoped Interactive LSP, Inline AI Edit & FIM Ghost Text Engine (`P2-INSP-01`)

extension OrbitMacCodeEditorView {

    // MARK: - Interactive LSP Suite (Strictly Scoped to `(scope.hostId, scope.effectiveCwd)`)

    func refreshDiagnostics() {
        let sc = scope
        let activeDocPath = path
        let wirePath = normalizedRelPath
        diagnosticsTask?.cancel()
        diagnosticsTask = Task { @MainActor in
            guard let json = await store.fetchLspDiagnosticsJson(
                path: wirePath,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            ) else { return }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let parsed = await OrbitCoreExecutor.shared.run(lane: .utility) {
                OrbitEditorDiagnostic.parse(fromLspJson: json)
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            diagnostics = parsed
        }
    }

    func refreshLspServers() {
        let sc = scope
        isLoadingLspServers = true
        lspServersTask?.cancel()
        lspServersTask = Task { @MainActor in
            defer { isLoadingLspServers = false }
            guard let json = await store.fetchLspServersJson(
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            ) else { return }
            guard !Task.isCancelled else { return }
            let parsed = await OrbitCoreExecutor.shared.run(lane: .utility) {
                OrbitLspServerStatusItem.parse(fromJson: json)
            }
            guard !Task.isCancelled else { return }
            lspServers = parsed
        }
    }

    func restartLspServer(serverId: String) {
        guard !restartingServerIds.contains(serverId) else { return }
        let sc = scope
        restartingServerIds.insert(serverId)
        Task { @MainActor in
            defer { restartingServerIds.remove(serverId) }
            let ok = await store.restartLspServerJson(
                serverId: serverId,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            refreshLspServers()
            if ok {
                refreshDiagnostics()
            }
        }
    }

    func triggerLspCodeActions(
        line: Int,
        col: Int,
        endLine: Int? = nil,
        endCol: Int? = nil,
        diagnosticsForRange explicitDiags: [OrbitEditorDiagnostic]? = nil
    ) {
        let sc = scope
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
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let actions: [OrbitLspCodeActionItem]
            if let json {
                actions = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    OrbitLspCodeActionItem.parse(fromJson: json)
                }
            } else {
                actions = []
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            lspCodeActions = actions
            if actions.isEmpty {
                isCodeActionsOpen = false
                store.showToast(OrbitL10n.tr("No quick fixes available at cursor"), style: .info)
            } else {
                isCodeActionsOpen = true
            }
        }
    }

    func applyLspCodeAction(_ action: OrbitLspCodeActionItem) {
        guard let editJson = action.editJson, !isApplyingCodeAction else { return }
        let sc = scope
        let activeDocPath = path
        isApplyingCodeAction = true
        Task { @MainActor in
            defer { isApplyingCodeAction = false }
            if isDirty {
                guard await flushGuardedSaveBeforeDiskMutation() else { return }
                guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            }
            let ok = await store.applyLspWorkspaceEditJson(
                editJson,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            guard documentBox.activePath == activeDocPath else { return }
            if ok {
                isCodeActionsOpen = false
                lspCodeActions = []
                await performReloadFromDisk()
            }
        }
    }

    func triggerLspHover(line: Int, col: Int) {
        let sc = scope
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
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let parsed: OrbitLspHoverResult?
            if let json {
                parsed = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    OrbitLspHoverResult.parse(fromJson: json)
                }
            } else {
                parsed = nil
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            if let parsed {
                lspHoverResult = parsed
            } else {
                lspHoverResult = nil
                store.showToast(OrbitL10n.tr("No hover documentation at cursor"), style: .info)
            }
        }
    }

    func triggerLspDefinition(line: Int, col: Int) {
        let sc = scope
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
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let locations: [OrbitLspLocationResult]
            if let json {
                locations = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    OrbitLspLocationResult.parseLocations(fromJson: json)
                }
            } else {
                locations = []
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            if locations.isEmpty {
                store.showToast(OrbitL10n.tr("No definition found"), style: .info)
            } else if locations.count == 1, let single = locations.first {
                jumpToLspLocation(single)
            } else {
                lspDefinitions = locations
            }
        }
    }

    func triggerLspReferences(line: Int, col: Int) {
        let sc = scope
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
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let refs: [OrbitLspLocationResult]
            if let json {
                refs = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    OrbitLspLocationResult.parseLocations(fromJson: json)
                }
            } else {
                refs = []
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            lspReferences = refs
            isReferencesOverlayOpen = true
        }
    }

    func triggerLspCompletions(line: Int, col: Int) {
        let sc = scope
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
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            let items: [OrbitLspCompletionResult]
            if let json {
                items = await OrbitCoreExecutor.shared.run(lane: .utility) {
                    OrbitLspCompletionResult.parse(fromJson: json)
                }
            } else {
                items = []
            }
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            lspCompletions = items
            if items.isEmpty {
                isCompletionsOverlayOpen = false
                store.showToast(OrbitL10n.tr("No completions at cursor"), style: .info)
            } else {
                isCompletionsOverlayOpen = true
            }
        }
    }

    func applyLspCompletion(_ item: OrbitLspCompletionResult) {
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

    func beginLspRename(line: Int, col: Int) {
        renameTargetLine = UInt32(max(1, line))
        renameTargetCol = UInt32(max(1, col))
        let ns = documentBox.text as NSString
        let offset = OrbitCodeEditorLogic.utf16Offset(in: ns, line: line, column: col)
        let identRange = OrbitCodeEditorLogic.identifierRange(in: ns, around: offset)
        renameSymbolDraft = identRange.length > 0 ? ns.substring(with: identRange) : ""
        isRenameSheetPresented = true
    }

    func executeLspRename() {
        let newName = renameSymbolDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty else { return }
        isRenameSheetPresented = false
        let sc = scope
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let line = renameTargetLine
        let col = renameTargetCol

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            if isDirty {
                guard await flushGuardedSaveBeforeDiskMutation() else { return }
                guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            }
            let content = documentBox.text
            let json = await store.requestLspRenameJson(
                path: wirePath,
                line: line,
                col: col,
                newName: newName,
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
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

    func triggerLspFormat() {
        guard isCurrentFileWritableAndComplete else { return }
        let sc = scope
        let activeDocPath = path
        let wirePath = normalizedRelPath
        let content = documentBox.text
        let savedLine = cursorState.line
        let savedCol = cursorState.column

        isLspBusy = true
        lspActionTask?.cancel()
        lspActionTask = Task { @MainActor in
            defer { isLspBusy = false }
            let json = await store.requestLspFormatJson(
                path: wirePath,
                content: content,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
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

    func jumpToLspLocation(_ loc: OrbitLspLocationResult) {
        let sc = scope
        if OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
            requestedPath: path,
            candidatePath: loc.path,
            cwd: sc.effectiveCwd,
            allowLocalSymlinkResolution: sc.isLocalHost
        ) {
            applyFocusTarget(line: loc.line, endLine: loc.endLine, col: loc.col)
        } else {
            openWorkspaceFileAtLine(path: loc.path, line: loc.line, endLine: loc.endLine, col: loc.col)
        }
    }

    func openWorkspaceFileAtLine(path targetPath: String, line: Int, endLine: Int?, col: Int) {
        let sc = scope
        let relPath = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
            targetPath,
            cwd: sc.effectiveCwd,
            allowLocalSymlinkResolution: sc.isLocalHost
        )
        let resolvedPath = relPath.isEmpty ? targetPath : relPath
        if store.openImagePreviewIfImage(path: resolvedPath, hostId: sc.hostId, cwd: sc.effectiveCwd) {
            return
        }
        sc.openInspectorTab(
            .fileViewer,
            title: OrbitPathLogic.basename(resolvedPath),
            targetId: resolvedPath,
            focusLine: line,
            focusEndLine: endLine ?? line,
            focusColumn: col,
            store: store
        )
    }

    // MARK: - Inline AI Edit (`⌘⇧E`)

    func openInlineAiEdit() {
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
        inlineAiDiffRows = []
        inlineAiInstruction = ""
        isInlineAiEditOpen = true
        inlineAiInputFocused = true
    }

    func closeInlineAiEdit() {
        inlineAiTask?.cancel()
        isInlineAiRunning = false
        isInlineAiEditOpen = false
        inlineAiProposedCode = nil
        inlineAiDiffRows = []
    }

    func executeInlineAiEdit() {
        let instruction = inlineAiInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !isInlineAiRunning else { return }
        let sc = scope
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
                endLine: endLine,
                hostId: sc.hostId,
                agentId: sc.agentId.isEmpty ? nil : sc.agentId,
                cwd: sc.effectiveCwd
            )
            guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
            if let response, !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let unwrapped = OrbitCodeEditorLogic.unwrapInlineAiCodeResponse(response)
                let diffRows = await Task.detached(priority: .userInitiated) {
                    OrbitInlineEditDiffRow.compute(original: code, proposed: unwrapped)
                }.value
                guard !Task.isCancelled, documentBox.activePath == activeDocPath else { return }
                inlineAiProposedCode = unwrapped
                inlineAiDiffRows = diffRows
            } else {
                store.showToast(OrbitL10n.tr("Inline AI edit returned no changes"), style: .warning)
            }
        }
    }

    func acceptInlineAiProposal(_ proposed: String) {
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

    // MARK: - Scoped FIM Ghost Text Engine

    func loadFimSettingsFromHost() {
        let sc = scope
        Task { @MainActor in
            guard let json = await store.fetchFimSettings(
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            ) else { return }
            fimSettings = OrbitFimSettingsModel.parse(fromJson: json, localDebounceMs: fimSettings.debounceMs)
        }
    }

    func saveFimSettings(_ next: OrbitFimSettingsModel) {
        guard let json = next.toWireJson() else { return }
        let sc = scope
        isSavingFimSettings = true
        Task { @MainActor in
            defer { isSavingFimSettings = false }
            let ok = await store.updateFimSettingsJson(
                json,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
            )
            if ok {
                fimSettings = next
                if !next.isEnabled {
                    clearFimGhost()
                }
            }
        }
    }

    func scheduleDebouncedFimIfEnabled() {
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

    func requestFimCompletion(manual: Bool) {
        let sc = scope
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
                cursorCol: col,
                hostId: sc.hostId,
                cwd: sc.effectiveCwd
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

    func clearFimGhost() {
        fimGhostText = nil
        fimGhostAnchorOffset = nil
    }

    func acceptFimSuggestion(wordOnly: Bool) -> Bool {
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

    func handleFimTypeThrough(_ typed: String) -> Bool {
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

    func dismissActiveInlineOverlayOrFim() -> Bool {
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
}
