import AppKit
import AVFoundation
import Foundation
import OrbitAppleLogic
import PDFKit
import SwiftUI

// MARK: - Scoped ETag Optimistic Concurrency Save, Media Asset Loading & Secondary Actions

extension OrbitMacCodeEditorView {

    func saveFile(forceOverwrite: Bool) {
        let isWritable = isCurrentFileWritableAndComplete
        guard isWritable, isDirty || forceOverwrite, !isSaving else { return }
        if !forceOverwrite && loadedEtag == nil {
            conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
            return
        }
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

    /// Flushes a guarded ETag save before disk-mutating LSP operations (`applyLspWorkspaceEditJson` /
    /// `requestLspRenameJson`) so unsaved buffer edits are never silently overwritten or lost.
    /// Returns `false` and surfaces the conflict banner on ETag mismatch or missing ETag.
    func flushGuardedSaveBeforeDiskMutation() async -> Bool {
        guard isDirty else { return true }
        guard isCurrentFileWritableAndComplete else {
            store.showToast(OrbitL10n.tr("Read-only or truncated file cannot be modified"), style: .warning)
            return false
        }
        guard let expectedEtag = loadedEtag ?? activeFile?.etag, !expectedEtag.isEmpty else {
            conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
            store.showToast(OrbitL10n.tr("Resolve file conflict before applying refactoring"), style: .warning)
            return false
        }
        let sc = scope
        let targetPath = path
        let wirePath = normalizedRelPath
        let targetDraftKey = draftKey
        let targetRawDraftKey = rawDraftKey
        let lfSnapshot = documentBox.text
        let wireContent = OrbitCodeEditorLogic.applyLineEnding(lfSnapshot, lineEnding: detectedLineEnding)

        isSaving = true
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
        guard !Task.isCancelled, documentBox.activePath == targetPath else { return false }
        switch result {
        case let .success(savedFile):
            if savedFile.etagMismatch {
                conflictBanner = OrbitL10n.tr("File changed on disk — Copy Mine, Reload, or Overwrite.")
                return false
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
            return true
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
            return false
        }
    }

    // MARK: - Rich Media, Visibility-Gated ANSI Log Tail & Secondary File Actions

    func loadRichMediaAsset(for modality: OrbitFileViewerModality) async {
        isLoadingMedia = true
        mediaLoadError = nil
        let sc = scope
        let activeDocPath = path
        let wirePath = normalizedRelPath

        guard let url = await store.resolveMediaURLAsync(
            pathOrUrl: wirePath,
            hostId: sc.hostId,
            cwd: sc.effectiveCwd
        ) else {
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
                    MainActor.assumeIsolated {
                        avPlaybackSeconds = secs
                    }
                }
            }

        default:
            break
        }
        isLoadingMedia = false
    }

    func teardownAVPlayer() {
        if let player = avPlayer, let observer = avTimeObserver {
            player.removeTimeObserver(observer)
        }
        avTimeObserver = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
        avPlaybackSeconds = 0
    }

    func updateAnsiTailPolling(enabled: Bool) {
        ansiTailTask?.cancel()
        ansiTailTask = nil
        guard enabled, OrbitMacAppVisibilityState.shared.isVisible else { return }
        let activeDocPath = path
        ansiTailTask = Task { @MainActor in
            while !Task.isCancelled && isAnsiTailFollow && documentBox.activePath == activeDocPath {
                do {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      isAnsiTailFollow,
                      OrbitMacAppVisibilityState.shared.isVisible,
                      documentBox.activePath == activeDocPath else { return }
                pollAnsiTailOnce()
            }
        }
    }

    func pollAnsiTailOnce() {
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

    func askSideQuestionAboutFile() {
        let snippet = OrbitCodeEditorLogic.sideQuestionContextSnippet(
            path: normalizedRelPath,
            text: documentBox.text,
            selectionStart: cursorState.utf16Offset,
            selectionLength: cursorState.selectionLength,
            lineStarts: documentBox.lineStartOffsets
        )
        scope.openSideQuestionWithContext(
            title: "/btw · \(OrbitPathLogic.basename(normalizedRelPath))",
            contextSnippet: snippet,
            seedQuestion: nil,
            store: store
        )
    }

    func saveFileAsWithPanel(scope: OrbitInspectorTabScopeContext) {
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
        let isTruncatedFile = activeFile?.truncated == true
        let textSnapshot = documentBox.text
        let lineEndingSnapshot = detectedLineEnding
        let wirePath = normalizedRelPath

        panel.beginSheetModal(for: hostWindow) { response in
            guard response == .OK, let destinationURL = panel.url else { return }
            Task { @MainActor in
                // Stream truncated large files directly from the host via `saveMediaFile` so the full
                // un-truncated file is saved rather than the truncated preview buffer.
                if !isTruncatedFile && (currentModality == .code || currentModality == .markdown || currentModality == .ansiLog) {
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
                    store.showToast(OrbitL10n.tr("Connect a host to download remote file"), style: .warning)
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

    func openCurrentFileExternally(scope: OrbitInspectorTabScopeContext) {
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

    func revealCurrentFileInFinder() {
        guard let localPath = OrbitInspectorTabScopeContext.localFilesystemPath(for: path, tab: tab, store: store) else {
            return
        }
        if !OrbitExternalEditorService.revealInFinder(localPath) {
            store.showToast(OrbitL10n.tr("File not found on local disk"), style: .warning)
        }
    }

    func reloadFileFromDisk() {
        if isDirty {
            showReloadDiscardConfirm = true
            return
        }
        Task { @MainActor in
            await performReloadFromDisk()
        }
    }

    func performReloadFromDisk() async {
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
        if modality == .code || isCodeCanvasVisible {
            refreshDiagnostics()
        }
    }

    func cancelAllTasks() {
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
        markdownPreviewParseTask?.cancel()
        markdownFindTask?.cancel()
    }
}
