import Foundation
import os

// MARK: - Scoped Files Explorer CRUD, ETag Save, All LSP Endpoints & Inline AI Edit (`P2-INSP-01`)

extension OrbitMacAppStore {
    public func readWorkspaceFileText(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let cacheKey = Self.filePreviewCacheKey(hostId: targetHostId, cwd: targetCwd, path: path)
        if let cached = ui.filePreviewsByKey[cacheKey], !cached.content.isEmpty {
            return cached.content
        }
        do {
            let file: FfiWorkspaceFile = try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try core.readWorkspaceFile(hostId: targetHostId, cwd: targetCwd, path: path)
            }
            return file.content
        } catch {
            return nil
        }
    }

    @discardableResult
    public func createWorkspaceFileOrFolder(
        relativePath: String,
        isDirectory: Bool,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            showToast(OrbitL10n.tr("Path cannot be empty"), style: .warning)
            return false
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.createWorkspaceEntry(
                    req: FfiCreateWorkspaceEntryRequest(
                        hostId: targetHostId,
                        cwd: targetCwd,
                        path: trimmed,
                        isDir: isDirectory,
                        initialContent: isDirectory ? nil : ""
                    )
                )
            }
            requestWorkspaceFiles(hostId: targetHostId, cwd: targetCwd, force: true)
            showToast(
                isDirectory
                    ? OrbitL10n.fmt("Created folder %@", OrbitPathLogic.basename(trimmed))
                    : OrbitL10n.fmt("Created %@", OrbitPathLogic.basename(trimmed)),
                style: .success
            )
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    @discardableResult
    public func renameWorkspaceEntry(
        oldPath: String,
        newPath: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let cleanOld = oldPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanNew = newPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanOld.isEmpty, !cleanNew.isEmpty, cleanOld != cleanNew else { return false }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.renameWorkspaceEntry(
                    req: FfiRenameWorkspaceEntryRequest(
                        hostId: targetHostId,
                        cwd: targetCwd,
                        oldPath: cleanOld,
                        newPath: cleanNew
                    )
                )
            }
            let oldKey = Self.filePreviewCacheKey(hostId: targetHostId, cwd: targetCwd, path: cleanOld)
            let newKey = Self.filePreviewCacheKey(hostId: targetHostId, cwd: targetCwd, path: cleanNew)
            ui.remapDirtyFileDrafts(fromPrefix: oldKey, toPrefix: newKey)
            ui.remapStaleFileKeys(fromPrefix: oldKey, toPrefix: newKey)
            ui.remapFilePreviews(
                fromPrefix: oldKey,
                toPrefix: newKey,
                oldRelPath: cleanOld,
                newRelPath: cleanNew
            )
            workbench.remapFilePreviewErrors(fromPrefix: oldKey, toPrefix: newKey)
            remapActiveFilePreviewAfterRename(
                hostId: targetHostId,
                cwd: targetCwd,
                oldPath: cleanOld,
                newPath: cleanNew
            )
            remapOpenFileViewerTabs(
                hostId: targetHostId,
                cwd: targetCwd,
                oldPath: cleanOld,
                newPath: cleanNew
            )
            requestWorkspaceFiles(hostId: targetHostId, cwd: targetCwd, force: true)
            showToast(OrbitL10n.fmt("Renamed to %@", OrbitPathLogic.basename(cleanNew)), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    private func remapOpenFileViewerTabs(hostId: String, cwd: String, oldPath: String, newPath: String) {
        let cleanOld = oldPath.hasSuffix("/") ? String(oldPath.dropLast()) : oldPath
        let cleanNew = newPath.hasSuffix("/") ? String(newPath.dropLast()) : newPath
        guard !cleanOld.isEmpty, cleanOld != cleanNew else { return }

        for scope in Array(sidePanel.model.scopes.keys) {
            let state = sidePanel.state(for: scope)
            let matchingTabs = state.tabs.filter { tab in
                guard tab.kind == .fileViewer, let target = tab.targetId else { return false }
                let tabHost = Self.nonEmptyTrimmed(tab.hostId) ?? scope.hostId
                guard tabHost == hostId else { return false }
                let tabCwd: String = {
                    if let explicitCwd = Self.nonEmptyPath(tab.cwd) {
                        return explicitCwd
                    }
                    if scope.isDraftScope {
                        return (scope.hostId == fleet.selectedHostId) ? draftCwd : ""
                    }
                    return resolvedConversationCwd(hostId: scope.hostId, agentId: scope.agentId) ?? ""
                }()
                guard !tabCwd.isEmpty,
                      OrbitPathLogic.areCanonicalPathsEqual(tabCwd, cwd) else {
                    return false
                }
                return target == cleanOld || target.hasPrefix(cleanOld + "/")
            }
            guard !matchingTabs.isEmpty else { continue }

            let wasOpen = state.isOpen
            let previousActiveId = state.activeTabId
            let previousSplitId = state.splitSecondaryTabId
            var remappedActiveId = previousActiveId
            var remappedSplitId = previousSplitId

            for tab in matchingTabs {
                guard let target = tab.targetId else { continue }
                let suffix = String(target.dropFirst(cleanOld.count))
                let newTarget = cleanNew + suffix
                let newTabId = "\(OrbitSidePanelTabKind.fileViewer.rawValue):\(newTarget)"
                let newTitle = OrbitPathLogic.basename(newTarget)
                let replacement = OrbitSidePanelTab(
                    id: newTabId,
                    kind: .fileViewer,
                    title: newTitle.isEmpty ? newTarget : newTitle,
                    targetId: newTarget,
                    isPinned: tab.isPinned,
                    focusLine: tab.focusLine,
                    focusEndLine: tab.focusEndLine,
                    focusColumn: tab.focusColumn,
                    focusNonce: tab.focusNonce,
                    providerSubagentId: tab.providerSubagentId,
                    parentAgentId: tab.parentAgentId,
                    threadKey: tab.threadKey,
                    hostId: tab.hostId ?? hostId,
                    cwd: tab.cwd ?? cwd,
                    parentHostId: tab.parentHostId
                )
                sidePanel.openTab(replacement, in: scope, source: .auto, activate: false)
                sidePanel.reorderTabs(sourceId: replacement.id, targetId: tab.id, insertAfter: true, in: scope)
                sidePanel.closeTab(id: tab.id, in: scope)
                if previousActiveId == tab.id {
                    remappedActiveId = replacement.id
                }
                if previousSplitId == tab.id {
                    remappedSplitId = replacement.id
                }
            }

            if let remappedActiveId {
                sidePanel.selectTab(id: remappedActiveId, in: scope)
            }
            if let remappedSplitId, remappedSplitId != remappedActiveId {
                sidePanel.setSplitSecondaryTab(id: remappedSplitId, in: scope)
            }
            if wasOpen {
                sidePanel.markAllTabsSeen(in: scope)
            } else {
                sidePanel.setOpen(false, in: scope)
            }
        }
    }

    @discardableResult
    public func deleteWorkspaceEntry(
        relativePath: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.deleteWorkspaceEntry(
                    req: FfiDeleteWorkspaceEntryRequest(
                        hostId: targetHostId,
                        cwd: targetCwd,
                        path: trimmed
                    )
                )
            }
            let key = Self.filePreviewCacheKey(hostId: targetHostId, cwd: targetCwd, path: trimmed)
            ui.removeDirtyFileDrafts(matchingPrefix: key)
            ui.removeStaleFileKeys(matchingPrefix: key)
            ui.removeFilePreviews(matchingPrefix: key)
            workbench.removeFilePreviewErrors(matchingPrefix: key)
            let cleanTrimmed = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            if (fleet.selectedHostId ?? fleet.hosts.first?.hostId) == targetHostId,
               OrbitPathLogic.areCanonicalPathsEqual(activeCwd, targetCwd),
               let curPreviewPath = activeFilePreviewPath,
               (curPreviewPath == cleanTrimmed || curPreviewPath.hasPrefix(cleanTrimmed + "/")) {
                clearFilePreview()
            }
            requestWorkspaceFiles(hostId: targetHostId, cwd: targetCwd, force: true)
            showToast(OrbitL10n.fmt("Deleted %@", OrbitPathLogic.basename(trimmed)), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func writeWorkspaceFile(
        path: String,
        content: String,
        expectedEtag: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> OrbitFileSaveOutcome {
        let outcome = await saveWorkspaceFileWithEtag(
            path: path,
            content: content,
            expectedEtag: expectedEtag,
            hostId: hostId,
            cwd: cwd
        )
        switch outcome {
        case let .success(file):
            return .saved(etag: file.etag ?? "")
        case let .failure(error):
            if case .etagConflict = error as? OrbitWorkbenchFileError {
                return .conflict(message: error.localizedDescription)
            }
            return .failed(message: error.localizedDescription)
        }
    }

    public func saveWorkspaceFileWithEtag(
        path: String,
        content: String,
        expectedEtag: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Result<FfiWorkspaceFile, Error> {
        guard let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            return .failure(OrbitWorkbenchFileError.disconnected)
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            let result: FfiWorkspaceFileWriteResult = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try core.writeWorkspaceFile(
                    req: FfiWriteWorkspaceFileRequest(
                        hostId: targetHostId,
                        cwd: targetCwd,
                        path: path,
                        content: content,
                        expectedEtag: expectedEtag,
                        force: expectedEtag == nil
                    )
                )
            }
            if let conflict = result.conflict {
                return .failure(
                    OrbitWorkbenchFileError.etagConflict(
                        currentEtag: conflict.currentEtag,
                        currentContent: conflict.currentContent
                    )
                )
            }
            let fileKey = Self.filePreviewCacheKey(hostId: targetHostId, cwd: targetCwd, path: path)
            ui.removeDirtyFileDraft(forKey: fileKey)
            ui.staleFileKeys.remove(fileKey)
            let rawKey = "\(targetHostId)::\(targetCwd)::\(path)"
            if rawKey != fileKey {
                ui.removeDirtyFileDraft(forKey: rawKey)
                ui.staleFileKeys.remove(rawKey)
            }

            let refreshedFile: FfiWorkspaceFile = await OrbitCoreExecutor.shared.run(lane: .utility) {
                core.fetchGitStatus(hostId: targetHostId, cwd: targetCwd)
                if let reloaded = try? core.readWorkspaceFile(hostId: targetHostId, cwd: targetCwd, path: path) {
                    return reloaded
                }
                return FfiWorkspaceFile(
                    hostId: result.hostId,
                    cwd: result.cwd,
                    path: result.path,
                    resolvedPath: result.path,
                    language: OrbitFimProtocol.inferLanguage(forPath: result.path),
                    contentKind: "text",
                    mimeType: nil,
                    content: content,
                    sizeBytes: result.sizeBytes,
                    truncated: false,
                    etag: result.etag,
                    mtimeUnixMs: result.mtimeUnixMs,
                    writable: true,
                    lineEnding: content.contains("\r\n") ? "crlf" : "lf",
                    highlightedLines: [],
                    markdownBlocks: []
                )
            }
            applyFilePreviewAfterSave(refreshedFile, hostId: targetHostId, cwd: targetCwd, path: path)
            showToast("\(OrbitL10n.tr("Saved")) \(OrbitPathLogic.basename(path))", style: .success)
            return .success(refreshedFile)
        } catch {
            lastActionError = error.localizedDescription
            return .failure(error)
        }
    }

    // MARK: - All Scoped LSP Endpoints (`P2-INSP-01`)

    public func queryLspDocumentSymbolsJson(
        path: String,
        query: String = "",
        limit: UInt32 = 120,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspQuerySymbolsJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    query: query,
                    path: path,
                    limit: limit
                )
            }
        } catch {
            return nil
        }
    }

    public func fetchLspDiagnostics(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> [OrbitEditorDiagnostic] {
        guard let json = await fetchLspDiagnosticsJson(path: path, hostId: hostId, cwd: cwd) else {
            return []
        }
        return OrbitEditorDiagnostic.parse(fromLspJson: json)
    }

    public func fetchLspDiagnosticsJson(
        path: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.lspGetDiagnosticsJson(hostId: targetHostId, cwd: targetCwd, path: path)
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspHoverJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspHoverJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: line,
                    col: col,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspDefinitionJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content _: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspGotoDefinitionJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: line,
                    col: col
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .warning)
            return nil
        }
    }

    public func requestLspReferencesJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspReferencesJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: line,
                    col: col,
                    includeDeclaration: true,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .warning)
            return nil
        }
    }

    public func requestLspCompletionsJson(
        path: String,
        line: UInt32,
        col: UInt32,
        content: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspCompletionJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: line,
                    col: col,
                    triggerCharacter: nil,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspRenameJson(
        path: String,
        line: UInt32,
        col: UInt32,
        newName: String,
        content: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let cleanName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspRenameJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: line,
                    col: col,
                    newName: cleanName,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }

    public static func extractFormattingEditJson(fromCodeActionsJson rawJson: String) -> String? {
        let trimmed = rawJson.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        let actions: [[String: Any]]
        if let list = parsed as? [[String: Any]] {
            actions = list
        } else if let obj = parsed as? [String: Any], let list = obj["actions"] as? [[String: Any]] {
            actions = list
        } else {
            return nil
        }

        var bestCandidate: (rank: Int, edit: [String: Any])?
        for action in actions {
            let kind = (action["kind"] as? String)?.lowercased() ?? ""
            let isFormat = kind.contains("format")
            let isSource = kind.contains("source")
            guard isFormat || isSource else { continue }
            guard let edit = action["edit"] as? [String: Any],
                  let fileEdits = edit["file_edits"] as? [[String: Any]],
                  !fileEdits.isEmpty else {
                continue
            }
            let isPreferred = (action["is_preferred"] as? Bool) ?? false
            let rank = (isFormat ? 2 : 0) + (isPreferred ? 1 : 0)
            if bestCandidate == nil || rank > (bestCandidate?.rank ?? -1) {
                bestCandidate = (rank, edit)
            }
        }

        guard let edit = bestCandidate?.edit,
              let editData = try? JSONSerialization.data(withJSONObject: edit),
              let editJson = String(data: editData, encoding: .utf8) else {
            return nil
        }
        return editJson
    }

    public func requestLspFormatJson(
        path: String,
        content: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        let lineCount: UInt32 = {
            guard let content, !content.isEmpty else { return 1 }
            var count: UInt32 = 1
            for scalar in content.unicodeScalars where scalar == "\n" {
                if count < UInt32.max { count += 1 }
            }
            return max(1, count)
        }()
        do {
            let rawActionsJson = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspCodeActionJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: 1,
                    col: 1,
                    endLine: lineCount,
                    endCol: 1,
                    diagnosticsJson: "[]",
                    content: content
                )
            }
            return Self.extractFormattingEditJson(fromCodeActionsJson: rawActionsJson)
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    public func requestLspCodeActionsJson(
        path: String,
        line: UInt32,
        col: UInt32,
        endLine: UInt32,
        endCol: UInt32,
        diagnosticsJson: String = "[]",
        content: String?,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspCodeActionJson(
                    hostId: targetHostId,
                    cwd: targetCwd,
                    path: path,
                    line: line,
                    col: col,
                    endLine: endLine,
                    endCol: endCol,
                    diagnosticsJson: diagnosticsJson,
                    content: content
                )
            }
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .warning)
            return nil
        }
    }

    @discardableResult
    public func applyLspWorkspaceEditJson(
        _ editJson: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return false
        }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.lspApplyWorkspaceEditJson(hostId: targetHostId, cwd: targetCwd, editJson: editJson)
            }
            showToast(OrbitL10n.tr("Applied workspace refactor"), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    public func fetchLspServersJson(
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return nil }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            return try await OrbitCoreExecutor.shared.runThrowing(lane: .utility) {
                try desktop.listLspServersJson(hostId: targetHostId, cwd: targetCwd)
            }
        } catch {
            lastActionError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func restartLspServerJson(
        serverId: String,
        hostId: String? = nil,
        cwd: String? = nil
    ) async -> Bool {
        guard let desktop = session?.desktop,
              let targetHostId = resolvedWorkbenchHostId(hostId) else { return false }
        let targetCwd = Self.nonEmptyPath(cwd) ?? activeCwd
        do {
            _ = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                try desktop.restartLspServerJson(hostId: targetHostId, cwd: targetCwd, serverId: serverId)
            }
            showToast(OrbitL10n.fmt("Restarted LSP server %@", serverId), style: .success)
            return true
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return false
        }
    }

    // MARK: - Scoped Inline AI Code Rewrite (`P2-INSP-01`)

    public func runInlineAiEdit(
        path: String,
        selectedCode: String,
        instruction: String,
        startLine: Int,
        endLine: Int,
        hostId: String? = nil,
        agentId: String? = nil,
        cwd: String? = nil
    ) async -> String? {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let desktop = session?.desktop,
              let core = session?.core,
              let targetHostId = resolvedWorkbenchHostId(hostId) else {
            showToast(OrbitL10n.tr("Connect a host first"), style: .warning)
            return nil
        }
        let sLine = max(1, startLine)
        let eLine = max(sLine, endLine)
        let rangeLabel = sLine == eLine ? "L\(sLine)" : "L\(sLine)-L\(eLine)"
        let lang = OrbitFimProtocol.inferLanguage(forPath: path)
        let wireAgentId = Self.normalizedSideQuestionWireAgentId(agentId)
            ?? (activeScope?.hostId == targetHostId
                ? Self.normalizedSideQuestionWireAgentId(activeScope?.agentId)
                : nil)
        let targetCwd: String = {
            if let explicitCwd = Self.nonEmptyPath(cwd) {
                return explicitCwd
            }
            if let wireAgentId {
                return resolvedCwd(hostId: targetHostId, agentId: wireAgentId)
            }
            return activeCwd
        }()
        let targetAgent = wireAgentId.flatMap { aid in
            fleet.hostDetailsById[targetHostId]?.agents.first(where: { $0.agentId == aid })
        }
        let provider = targetAgent?.provider ?? effectiveComposerProvider
        let model = targetAgent?.model ?? effectiveComposerModelId
        let threadKey = "inline-edit-\(UUID().uuidString)"
        let entryId = UUID().uuidString

        let question = """
        Rewrite lines \(rangeLabel) of `\(path)` to satisfy this instruction:
        \(trimmed)

        Return ONLY the replacement code for those lines inside a single fenced ```\(lang) code block, with no surrounding prose or commentary.
        """
        var payload: [String: Any] = [
            "host_id": targetHostId,
            "cwd": targetCwd,
            "provider": OrbitStageFailoverLogic.wireProviderSlug(for: provider),
            "question": question,
            "force_fresh_fork": false,
            "entry_id": entryId,
            "thread_key": threadKey,
            "quotes": [
                [
                    "label": "\(path):\(rangeLabel)",
                    "content": selectedCode,
                    "path": path,
                    "start_line": sLine,
                    "end_line": eLine,
                ]
            ],
        ]
        if let wireAgentId {
            payload["agent_id"] = wireAgentId
        }
        if let model, !model.isEmpty {
            payload["model"] = model
        }

        let reqJson: String
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            guard let serialized = String(data: data, encoding: .utf8) else { return nil }
            reqJson = serialized
        } catch {
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }

        final class InlineEditCollector: @unchecked Sendable {
            let state = OSAllocatedUnfairLock<(
                accumulated: String,
                continuation: CheckedContinuation<Result<String, Error>, Never>?,
                finished: Bool,
                requestId: String?
            )>(initialState: ("", nil, false, nil))
        }
        let collector = InlineEditCollector()

        let adapter = OrbitSideQuestionStreamAdapter { event in
            switch event {
            case let .delta(_, textDelta):
                guard !textDelta.isEmpty else { return }
                collector.state.withLock { st in
                    st.accumulated.append(textDelta)
                }
            case let .done(_, fullText, error, cancelled):
                let continuation: CheckedContinuation<Result<String, Error>, Never>? = collector.state.withLock { st in
                    guard !st.finished else { return nil }
                    st.finished = true
                    let cont = st.continuation
                    st.continuation = nil
                    if !fullText.isEmpty {
                        st.accumulated = fullText
                    }
                    return cont
                }
                if let continuation {
                    if let error, !error.isEmpty {
                        continuation.resume(returning: .failure(OrbitWorkbenchFileError.operationFailed(error)))
                    } else if cancelled {
                        continuation.resume(returning: .success(""))
                    } else {
                        let resolved = collector.state.withLock { $0.accumulated }
                        continuation.resume(returning: .success(resolved))
                    }
                }
            case .rich:
                break
            }
        }

        let outcome: Result<String, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                collector.state.withLock { st in
                    st.continuation = continuation
                }
                Task {
                    do {
                        let reqId = try await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                            try desktop.askSideQuestionJson(reqJson: reqJson, listener: adapter)
                        }
                        let alreadyFinished: Bool = collector.state.withLock { st in
                            st.requestId = reqId
                            return st.finished
                        }
                        if alreadyFinished {
                            _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                                try core.cancelSideQuestion(hostId: targetHostId, requestId: reqId)
                            }
                        }
                    } catch {
                        let cont: CheckedContinuation<Result<String, Error>, Never>? = collector.state.withLock { st in
                            guard !st.finished else { return nil }
                            st.finished = true
                            let c = st.continuation
                            st.continuation = nil
                            return c
                        }
                        cont?.resume(returning: .failure(error))
                    }
                }
            }
        } onCancel: {
            let (cont, reqId): (CheckedContinuation<Result<String, Error>, Never>?, String?) = collector.state.withLock { st in
                let r = st.requestId
                guard !st.finished else { return (nil, r) }
                st.finished = true
                let c = st.continuation
                st.continuation = nil
                return (c, r)
            }
            cont?.resume(returning: .success(""))
            if let reqId {
                Task {
                    _ = try? await OrbitCoreExecutor.shared.runThrowing(lane: .userInitiated) {
                        try core.cancelSideQuestion(hostId: targetHostId, requestId: reqId)
                    }
                }
            }
        }

        switch outcome {
        case let .success(text):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : text
        case let .failure(error):
            lastActionError = error.localizedDescription
            showToast(error.localizedDescription, style: .error)
            return nil
        }
    }
}
