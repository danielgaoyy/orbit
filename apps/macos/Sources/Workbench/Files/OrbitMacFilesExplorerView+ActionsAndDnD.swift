import AppKit
import Foundation
import OrbitAppleLogic
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Persistence, Keyboard Navigation, Drag-and-Drop & Scoped File Mutations

extension OrbitMacFilesExplorerView {
    func restoreExpandedDirsAndRebuild() {
        let wsKey = scopedWorkspaceKey
        if let persisted = store.workbench.expandedDirsByWorkspaceKey[wsKey] {
            expandedDirs = persisted
            rebuildTreeAndRows(autoExpandTopLevel: false)
        } else {
            expandedDirs.removeAll()
            rebuildTreeAndRows(autoExpandTopLevel: true)
        }
    }

    func persistExpandedDirs() {
        let wsKey = scopedWorkspaceKey
        guard !wsKey.isEmpty else { return }
        if store.workbench.expandedDirsByWorkspaceKey[wsKey] != expandedDirs {
            store.workbench.expandedDirsByWorkspaceKey[wsKey] = expandedDirs
        }
    }

    func applyPendingDirectoryRevealIfNeeded() {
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

    func handleTreeKey(_ command: OrbitMacFilesExplorerTreeLogic.KeyboardCommand) -> KeyPress.Result {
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

    func handleDrop(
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
                if let resolved = await OrbitClipboardAndDropExtractor.loadFileURL(from: provider),
                   resolved.isFileURL
                {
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

    // MARK: - Row Tap, Editor Open, Mentions, External Open & Mutations

    func handleRowTap(_ row: OrbitFileExplorerRow) {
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

    func openFileInEditor(_ path: String) {
        let title = OrbitPathLogic.basename(path)
        scope.openInspectorTab(
            .fileViewer,
            title: title.isEmpty ? path : title,
            targetId: path,
            store: store
        )
    }

    /// Adds a structured `OrbitMacRichAttachment` file chip AND inserts a properly quoted `@mention` token.
    func insertMentionInComposer(_ path: String) {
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

    func copyToPasteboard(_ value: String, label: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        store.showToast(label, style: .info)
    }

    func openInExternalEditor(relativePath: String, scope: OrbitInspectorTabScopeContext) {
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
              let validCwd = scope.validCwd else
        {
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

    func revealInFinder(relativePath: String, scope: OrbitInspectorTabScopeContext) {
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

    func beginInlineAction(_ action: OrbitExplorerInlineAction) {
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

    func cancelInlineAction() {
        inlineAction = nil
        inlineDraftText = ""
        inlineErrorText = nil
    }

    private func createEntryScoped(
        relativePath: String,
        isDirectory: Bool,
        scope: OrbitInspectorTabScopeContext
    ) async -> Bool {
        guard !scope.hostId.isEmpty, let validCwd = scope.validCwd else { return false }
        let ok = await store.createWorkspaceFileOrFolder(
            relativePath: relativePath,
            isDirectory: isDirectory,
            hostId: scope.hostId,
            cwd: validCwd
        )
        if ok { reloadScopedFiles(scope: scope) }
        return ok
    }

    private func renameEntryScoped(
        oldPath: String,
        newPath: String,
        scope: OrbitInspectorTabScopeContext
    ) async -> Bool {
        guard !scope.hostId.isEmpty, let validCwd = scope.validCwd else { return false }
        let ok = await store.renameWorkspaceEntry(
            oldPath: oldPath,
            newPath: newPath,
            hostId: scope.hostId,
            cwd: validCwd
        )
        if ok { reloadScopedFiles(scope: scope) }
        return ok
    }

    private func deleteEntryScoped(
        relativePath: String,
        scope: OrbitInspectorTabScopeContext
    ) async -> Bool {
        guard !scope.hostId.isEmpty, let validCwd = scope.validCwd else { return false }
        let ok = await store.deleteWorkspaceEntry(
            relativePath: relativePath,
            hostId: scope.hostId,
            cwd: validCwd
        )
        if ok { reloadScopedFiles(scope: scope) }
        return ok
    }

    func commitInlineAction(scope: OrbitInspectorTabScopeContext) {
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

    func expandAncestors(of path: String) {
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
           let mappedSel = OrbitMacFilesExplorerTreeLogic.remapPathAfterRename(sel, oldPath: oldPath, newPath: newPath, isDirectory: isDirectory)
        {
            selectedDirectoryPath = mappedSel
        }
        if let rowSel = selectedRowPath,
           let mappedRow = OrbitMacFilesExplorerTreeLogic.remapPathAfterRename(rowSel, oldPath: oldPath, newPath: newPath, isDirectory: isDirectory)
        {
            selectedRowPath = mappedRow
        }
    }

    func performDelete(_ row: OrbitFileExplorerRow, scope: OrbitInspectorTabScopeContext) async {
        let ok = await deleteEntryScoped(relativePath: row.path, scope: scope)
        guard ok else { return }

        let tabBelongsToDeletedWorkspace: (OrbitSidePanelTab) -> Bool = { openTab in
            let tabScope = OrbitInspectorTabScopeContext.resolve(tab: openTab, store: store)
            return tabScope.hostId == scope.hostId
                && OrbitPathLogic.areCanonicalPathsEqual(tabScope.effectiveCwd, scope.effectiveCwd)
        }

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
            for openTab in store.sidePanel.tabs where openTab.kind == .fileViewer && tabBelongsToDeletedWorkspace(openTab) {
                if let target = openTab.targetId {
                    let normTarget = OrbitInspectorTabScopeContext.normalizeWorkspaceRelativePath(
                        target,
                        cwd: scope.validCwd,
                        allowLocalSymlinkResolution: scope.isLocalHost
                    )
                    if normTarget == row.path || normTarget.hasPrefix(deletedDirPrefix) {
                        store.sidePanel.closeTab(id: openTab.id)
                    }
                }
            }
        } else {
            if selectedRowPath == row.path {
                selectedRowPath = nil
            }
            for openTab in store.sidePanel.tabs where openTab.kind == .fileViewer && tabBelongsToDeletedWorkspace(openTab) {
                if let target = openTab.targetId,
                   OrbitInspectorTabScopeContext.pathsMatchWorkspaceFile(
                       requestedPath: target,
                       candidatePath: row.path,
                       cwd: scope.validCwd,
                       allowLocalSymlinkResolution: scope.isLocalHost
                   )
                {
                    store.sidePanel.closeTab(id: openTab.id)
                }
            }
        }

        reloadScopedFiles(scope: scope)
        rebuildTreeAndRows(autoExpandTopLevel: false)
    }
}
